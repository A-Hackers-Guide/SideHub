//
//  TunnelManager.swift
//  StikDebug
//

import Darwin
import Foundation
import Network
import UIKit

final class TunnelManager: ObservableObject {
    static let shared = TunnelManager()

    @Published private(set) var isConnected = false
    @Published private(set) var hasConnectedThisSession = false

    @Published private(set) var isStarting = false
    @Published private(set) var isRetrying = false
    @Published private(set) var lastError: NSError?
    @Published private(set) var lastDiagnosis: ConnectionDiagnosis?
    @Published private(set) var connectionNotice: String?
    /// True while an automatic connect was skipped because cellular is the only network. iOS's
    /// developer service refuses connections that ride on cellular ("prohibited types: cellular"),
    /// so trying only fails; the tunnel connects by itself once Wi-Fi or Airplane Mode is on.
    @Published private(set) var isWaitingForNonCellular = false
    /// Set while a JIT launch the user started is connecting: it tries even on cellular, so iOS's
    /// real answer is logged and the Airplane Mode advice (and automatic retry) can follow.
    private var userRequestedAttempt = false
    private var noticeDismissal: DispatchWorkItem?
    private var restartPending = false
    private var isRefreshingDiagnosis = false
    private(set) var connectedConfiguration: DeviceConnectionContext.Configuration?
    private(set) var connectionID: UUID?

    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "sidehub.tunnel.path")
    private var lastPathState: PathState?

    private struct PathState: Equatable, CustomStringConvertible {
        let wifi: Bool
        let cellular: Bool
        let vpn: Set<String>
        var description: String { "wifi=\(wifi) cellular=\(cellular) vpn=[\(vpn.sorted().joined(separator: ","))]" }
    }
    private var pathChangeWork: DispatchWorkItem?
    private static let invalidationQueue = DispatchQueue(label: "sidehub.tunnel.invalidate", qos: .userInitiated)

    private init() {
        startMonitoringNetwork()
    }

    /// Marks the shared tunnel dead: status stops saying "ready" right away and the handles are
    /// released (off the main thread, since a running device request holds them), so the next
    /// connect builds a fresh tunnel instead of reusing a stale one.
    func markDisconnected(reason: String = "marked disconnected") {
        // Read without waiting for the tunnel lock; only this tunnel gets invalidated, never one
        // that a reconnect installs afterwards.
        let generation = JITEnableContext.shared.currentTunnelGeneration
        Self.invalidationQueue.async {
            JITEnableContext.shared.invalidateTunnel(generation: generation, reason: reason)
        }
        runOnMain {
            self.setConnectionNotice(nil)
            self.isConnected = false
            self.connectedConfiguration = nil
            self.connectionID = nil
        }
    }

    /// Drops the current tunnel and connects again without error UI. Used after returning from the
    /// background, network changes and connection-type failures.
    func reconnect(reason: String) {
        runOnMain {
            guard FileManager.default.fileExists(atPath: DeviceConnectionContext.Configuration().pairingFileURL.path) else { return }
            SideHubNetLog.log("Reconnecting: \(reason)")
            self.markDisconnected(reason: reason)
            if self.isStarting {
                self.restartPending = true
            } else {
                self.start(showErrorUI: false, reconnect: true)
            }
        }
    }

    // MARK: Network changes

    private func startMonitoringNetwork() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            self?.pathDidChange(path)
        }
        pathMonitor.start(queue: pathQueue)
    }

    /// Wi-Fi / cellular / VPN (utun interfaces with an IPv4 address).
    private static func pathState(_ path: NWPath) -> PathState {
        // What the path uses, not what exists: with Cellular Data off the cellular interface can
        // still be listed, but nothing runs over it, and JIT works.
        PathState(wifi: path.usesInterfaceType(.wifi),
                  cellular: path.usesInterfaceType(.cellular),
                  vpn: Set(vpnInterfaces()))
    }

    private static func vpnInterfaces() -> [String] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var names = Set<String>()
        var current = first
        while let interface = current {
            defer { current = interface.pointee.ifa_next }
            let name = String(cString: interface.pointee.ifa_name)
            if name.hasPrefix("utun"), interface.pointee.ifa_flags & UInt32(IFF_UP) != 0,
               interface.pointee.ifa_addr?.pointee.sa_family == UInt8(AF_INET) {
                names.insert(name)
            }
        }
        return names.sorted()
    }

    private func pathDidChange(_ path: NWPath) {
        let state = Self.pathState(path)
        let previous = lastPathState
        lastPathState = state
        guard let previous, previous != state else { return }
        // Only a utun appearing (another VPN or a system tunnel) doesn't affect a working loopback tunnel.
        let onlyAddedVPN = previous.wifi == state.wifi && previous.cellular == state.cellular
            && previous.vpn.isSubset(of: state.vpn)
        // Cellular coming and going while Wi-Fi stays up doesn't move LocalDevVPN (it rides on Wi-Fi):
        // keep the working tunnel instead of rebuilding it (seen on device: a rebuild on every toggle).
        let onlyCellularChangedOnWiFi = previous.wifi && state.wifi && previous.vpn == state.vpn
            && previous.cellular != state.cellular
        SideHubNetLog.log("Network changed: \(previous) → \(state)")
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if (onlyAddedVPN || onlyCellularChangedOnWiFi) && self.isConnected { return }
            // Debounced: interfaces often change several times in a row.
            self.pathChangeWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pathChangeWork = nil
                guard self.isConnected || self.isStarting || self.isRetrying || self.lastError != nil
                        || self.isWaitingForNonCellular else { return }
                if UIApplication.shared.applicationState == .active {
                    self.reconnect(reason: "network interfaces changed")
                } else {
                    // Reconnect when the app becomes active again.
                    self.markDisconnected(reason: "network interfaces changed in the background")
                }
            }
            self.pathChangeWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
        }
    }

    func restart() {
        runOnMain {
            self.setConnectionNotice(nil)
            self.isConnected = false
            if self.isStarting {
                self.restartPending = true
            } else {
                self.start()
            }
        }
    }

    func start(showErrorUI: Bool = true, reconnect: Bool = false) {
        start(showErrorUI: showErrorUI, reconnect: reconnect, allowsDelayedRetry: true)
    }

    private func start(showErrorUI: Bool, reconnect: Bool, allowsDelayedRetry: Bool) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async {
                self.start(showErrorUI: showErrorUI, reconnect: reconnect, allowsDelayedRetry: allowsDelayedRetry)
            }
            return
        }

        guard !isStarting else { return }
        let configuration = DeviceConnectionContext.Configuration()
        let targetIP = configuration.targetIPAddress
        let pairingFileURL = configuration.pairingFileURL
        guard FileManager.default.fileExists(atPath: pairingFileURL.path) else {
            finishMissingPairingFile(targetIP: targetIP, showErrorUI: showErrorUI)
            return
        }
        guard reconnect || !isConnected || connectedConfiguration != configuration else {
            SideHubNetLog.log("Tunnel already connected; not reconnecting")
            return
        }
        // Automatic connects only (launch, returning to the app, network changes): on cellular alone
        // iOS always refuses, so don't try. A JIT launch the user starts still tries and explains.
        if !showErrorUI, !userRequestedAttempt, targetIP == DeviceConnectionContext.defaultTargetIPAddress,
           case let state = Self.pathState(pathMonitor.currentPath), state.cellular, !state.wifi {
            if !isWaitingForNonCellular {
                SideHubNetLog.log("Cellular is the only network; JIT connection waits for Cellular Data off, Wi-Fi or Airplane Mode")
            }
            isConnected = false
            isWaitingForNonCellular = true
            return
        }
        isWaitingForNonCellular = false
        SideHubNetLog.log("Starting tunnel to \(targetIP) (reconnect=\(reconnect))")

        lastError = nil
        lastDiagnosis = nil
        setConnectionNotice(nil)
        isConnected = false
        isStarting = true

        DispatchQueue.global(qos: .userInteractive).async { [showErrorUI] in
            let result: Result<Void, NSError>
            let diagnosis: ConnectionDiagnosis?
            let notice: String?
            let settingsChanged: Bool
            do {
                try JITEnableContext.shared.startTunnel(configuration: configuration)
                result = .success(())
                diagnosis = nil
                settingsChanged = false
                let conditions = targetIP == DeviceConnectionContext.defaultTargetIPAddress ? ConnectionDiagnostics.networkConditions() : nil
                notice = ConnectionDiagnostics.connectedNotice(targetIP: targetIP, conditions: conditions)
            } catch {
                result = .failure(error as NSError)
                settingsChanged = error is CancellationError
                diagnosis = settingsChanged ? nil : ConnectionDiagnostics.diagnose(error as NSError, targetIP: targetIP)
                notice = nil
            }

            DispatchQueue.main.async {
                let current = DeviceConnectionContext.Configuration()
                if !FileManager.default.fileExists(atPath: current.pairingFileURL.path) {
                    self.finishMissingPairingFile(targetIP: current.targetIPAddress, showErrorUI: showErrorUI)
                } else if current != configuration || settingsChanged || self.restartPending {
                    self.isStarting = false
                    self.restartPending = false
                    self.start(showErrorUI: showErrorUI, reconnect: true)
                } else if allowsDelayedRetry, diagnosis?.problem == .loopbackInterrupted {
                    SideHubNetLog.log("Tunnel failed (\(SideHubNetLog.describe(error(result)))); loopback interrupted, retrying in 3 s")
                    self.isRetrying = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                        let settingsChanged = DeviceConnectionContext.Configuration() != configuration || self.restartPending
                        self.restartPending = false
                        self.isStarting = false
                        self.start(showErrorUI: showErrorUI, reconnect: true, allowsDelayedRetry: settingsChanged)
                    }
                } else {
                    if case .success = result {
                        self.connectedConfiguration = configuration
                        self.connectionID = UUID()
                    }
                    self.finishStart(result, targetIP: targetIP, diagnosis: diagnosis, notice: notice, showErrorUI: showErrorUI)
                }
            }
        }
    }

    func refreshDiagnosis() {
        guard !isStarting, !isConnected, !isRefreshingDiagnosis,
              let error = lastError, lastDiagnosis?.isLocal == true else { return }
        let configuration = DeviceConnectionContext.Configuration()
        let targetIP = configuration.targetIPAddress
        guard targetIP == DeviceConnectionContext.defaultTargetIPAddress else { return }
        isRefreshingDiagnosis = true
        DispatchQueue.global(qos: .userInitiated).async {
            let diagnosis = ConnectionDiagnostics.diagnose(error, targetIP: targetIP)
            DispatchQueue.main.async {
                self.isRefreshingDiagnosis = false
                guard !self.isStarting, !self.isConnected, self.lastError === error,
                      DeviceConnectionContext.Configuration() == configuration else { return }
                self.lastDiagnosis = diagnosis
            }
        }
    }

    private func finishStart(_ result: Result<Void, NSError>, targetIP: String, diagnosis: ConnectionDiagnosis?,
                             notice: String? = nil, showErrorUI: Bool) {
        isRetrying = false
        isStarting = false
        if restartPending {
            restartPending = false
            start(showErrorUI: showErrorUI, reconnect: true)
            return
        }
        userRequestedAttempt = false

        switch result {
        case .success:
            SideHubNetLog.log("Tunnel connected" + (notice.map { " (\($0))" } ?? ""))
        case .failure(let error):
            SideHubNetLog.log("Tunnel failed: \(SideHubNetLog.describe(error)); diagnosis: \(diagnosis.map { "\($0.problem)" } ?? "none")")
        }
        switch result {
        case .success:
            DeviceConnectionContext.recordSuccessfulLoopbackConnection(to: targetIP)
            lastError = nil
            lastDiagnosis = nil
            hasConnectedThisSession = true
            isConnected = true
            setConnectionNotice(notice)
            LogManager.shared.addInfoLog("Tunnel connected successfully")
            MountingProgress.shared.pubMount()
        case .failure(let error):
            setConnectionNotice(nil)
            hasConnectedThisSession = false
            lastDiagnosis = diagnosis
            lastError = error
            isConnected = false
            handleStartFailure(error, showErrorUI: showErrorUI)
        }
    }

    private func finishMissingPairingFile(targetIP: String, showErrorUI: Bool) {
        JITEnableContext.shared.stopSyslogRelay()
        if LocationSimulationSession.shared.isActive {
            LocationSimulationSession.shared.stop()
            LocationSimulationCommandQueue.shared.async {
                _ = clear_simulated_location()
            }
        }
        let error = ConnectionDiagnostics.annotate(NSError(domain: "StikDebug", code: -17, userInfo: [NSLocalizedDescriptionKey: "Pairing file not found."]), stage: .pairingFile, targetIP: targetIP)
        finishStart(.failure(error), targetIP: targetIP,
                    diagnosis: ConnectionDiagnosis(problem: .pairingFile, isLocal: targetIP == DeviceConnectionContext.defaultTargetIPAddress),
                    showErrorUI: showErrorUI)
    }

    private func setConnectionNotice(_ notice: String?) {
        noticeDismissal?.cancel()
        noticeDismissal = nil
        connectionNotice = notice
        guard notice != nil else { return }
        let dismissal = DispatchWorkItem { [weak self] in
            self?.connectionNotice = nil
        }
        noticeDismissal = dismissal
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: dismissal)
    }

    private func handleStartFailure(_ error: NSError, showErrorUI: Bool) {
        LogManager.shared.addErrorLog(tunnelConnectionLogMessage(for: error))
        guard showErrorUI else {
            return
        }

        if lastDiagnosis?.problem == .pairingRejected {
            handleInvalidPairingFile(error)
            return
        }

        showAlert(
            title: "Connection Error".localized,
            message: tunnelConnectionAlertMessage(for: error, diagnosis: lastDiagnosis),
            showOk: false,
            showTryAgain: true
        ) { shouldTryAgain in
            if shouldTryAgain {
                startTunnelInBackground()
            }
        }
    }

    private func handleInvalidPairingFile(_ error: NSError) {
        LogManager.shared.addInfoLog("Pairing file reported invalid; keeping existing file")

        showAlert(
            title: "Invalid Pairing File".localized,
            message: tunnelConnectionAlertMessage(for: error, diagnosis: lastDiagnosis),
            showOk: true,
            showTryAgain: false,
            primaryButtonText: String(localized: "Select New File")
        ) { _ in
            NotificationCenter.default.post(name: NSNotification.Name("ShowPairingFilePicker"), object: nil)
        }
    }

    private func runOnMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }
}

private func error(_ result: Result<Void, NSError>) -> Error {
    if case .failure(let e) = result { return e }
    return NSError(domain: "SideHub", code: 0)
}

func startTunnelInBackground(showErrorUI: Bool = true, reconnect: Bool = false) {
    TunnelManager.shared.start(showErrorUI: showErrorUI, reconnect: reconnect)
}

extension TunnelManager {
    /// Connects for a JIT launch the user started: unlike automatic connects, this one also tries on
    /// cellular. Call on the main thread.
    func startForUserJIT() {
        if !isStarting && !isConnected { userRequestedAttempt = true }
        start(showErrorUI: false, reconnect: false)
    }
}

func markTunnelDisconnected() {
    TunnelManager.shared.markDisconnected()
}

/// True for failures reaching the device (tunnel/socket/VPN), as opposed to errors from the app
/// or script. Those are worth one retry with a fresh tunnel.
func isTunnelConnectionFailure(_ error: Error) -> Bool {
    if error is CancellationError { return false }
    let nsError = error as NSError
    if nsError.domain == "StikDebug",
       nsError.code == JITEnableContext.tunnelNotConnectedCode || nsError.code == JITEnableContext.tunnelWaitTimeoutCode {
        return true
    }
    if nsError.userInfo["ConnectionStage"] as? String == ConnectionDiagnostics.Stage.tunnel.rawValue { return true }
    if nsError.domain == NSPOSIXErrorDomain { return true }
    let text = nsError.localizedDescription.lowercased()
    return ["socket", "connection reset", "broken pipe", "not connected", "timed out", "timedout",
            "connection refused", "network is unreachable", "host is down", "unexpectedeof", "unexpected eof",
            "failed to connect"].contains { text.contains($0) }
}

private func tunnelConnectionLogMessage(for error: NSError) -> String {
    let target = RemotePairingPortResolver.lastAttemptDescription
    return "Tunnel connection failed for \(target): \(error.localizedDescription) (Domain: \(error.domain), Code: \(error.code), Raw: \(String(describing: error)))"
}

private func tunnelConnectionAlertMessage(for error: NSError, diagnosis: ConnectionDiagnosis?) -> String {
    let summary = diagnosis.map { "\($0.title)\n\($0.message)" } ?? "Unlock the target device and try again."
    let detail = diagnosis?.hasSimpleError == true ? "" : "\n\nCode \(error.code): \(error.localizedDescription)"
    return """
    \(summary)\(detail)

    \(connectionDiagnosticDetails())
    """
}

func connectionDiagnosticDetails() -> String {
    let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown"
    var systemInfo = utsname()
    uname(&systemInfo)
    let model = withUnsafePointer(to: &systemInfo.machine) {
        $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
    }

    return """
    \(version)
    \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)
    \(DeviceModelName.name(for: model))
    """
}
