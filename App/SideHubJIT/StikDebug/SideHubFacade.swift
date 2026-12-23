//
//  SideHubFacade.swift
//  SideHubJIT
//
//  The public surface SideHub uses. Everything behind it is StikDebug's engine, unchanged
//  apart from loading its bundled scripts from this package.
//

import Foundation
import Darwin
import Combine

public enum SideHubJIT {

    public enum Status: Equatable, Sendable {
        case noPairingFile
        case disconnected(String?)      // optional reason from the last attempt
        case connecting
        case preparing                  // tunnel up, mounting the Developer Disk Image
        case ready

        public var isReady: Bool { self == .ready }
        public var isConnecting: Bool { self == .connecting || self == .preparing }

        public var title: String {
            switch self {
            case .noPairingFile: return "Pairing file needed"
            case .disconnected: return "Not connected"
            case .connecting: return "Connecting…"
            case .preparing: return "Preparing device…"
            case .ready: return "JIT ready"
            }
        }
    }

    /// Call once at launch.
    @MainActor public static func bootstrap() {
        guard !didBootstrap else { return }
        didBootstrap = true
        IdeviceLogFileManager.shared.prepareForLogging()
        UserDefaults.standard.register(defaults: [
            UserDefaults.Keys.txmOverride: false,
            UserDefaults.Keys.confirmExternalJITRequests: false,
        ])
    }
    @MainActor private static var didBootstrap = false

    // MARK: Pairing file

    public static var hasPairingFile: Bool {
        FileManager.default.fileExists(atPath: PairingFileStore.prepareURL().path)
    }

    /// Accepts a .plist / .mobiledevicepairing from the file picker, Files, AirDrop or the Mac helper.
    public static func importPairingFile(from url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if let data = try? Data(contentsOf: url), isUSBPairRecord(data) {
            SideHubLog.log("jit", "Ignored a USB pairing record; SideHub needs the iPhone's own pairing")
            throw NSError(domain: "SideHub", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "That's a USB pairing record, which iOS 27 JIT can't use. Pair on this iPhone instead (Settings ▸ Connection & JIT ▸ Pair This iPhone)."])
        }
        try PairingFileStore.importFromPicker(url)
    }

    /// Lockdown pair records (from a Mac's usbmuxd, iloader, jitterbugpair) have HostID/DeviceCertificate;
    /// the RemotePairing files this JIT engine reads don't.
    static func isUSBPairRecord(_ data: Data) -> Bool {
        guard let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else { return false }
        return plist["DeviceCertificate"] != nil && plist["HostID"] != nil
    }

    /// Removes a stored USB pair record (an earlier SideHub Helper sent one) so setup asks to pair again.
    @discardableResult
    public static func removeUnusablePairingFile() -> Bool {
        let url = PairingFileStore.prepareURL()
        guard let data = try? Data(contentsOf: url), isUSBPairRecord(data) else { return false }
        try? PairingFileStore.remove()
        SideHubLog.log("jit", "Removed a USB pairing record that JIT can't use; pair on this iPhone again")
        return true
    }

    public static func removePairingFile() throws {
        try PairingFileStore.remove()
    }

    // MARK: Connection

    /// Starts (or restarts) the loopback tunnel and Developer Disk Image mount. Safe to call often.
    @MainActor public static func connect(reconnect: Bool = false) {
        guard hasPairingFile else { return }
        if reconnect {
            // Drop the old tunnel first so nothing keeps using its (likely dead) handles.
            TunnelManager.shared.reconnect(reason: "requested by SideHub")
        } else {
            startTunnelInBackground(showErrorUI: false, reconnect: false)
        }
    }

    @MainActor public static var status: Status {
        guard hasPairingFile else { return .noPairingFile }
        let tunnel = TunnelManager.shared
        // A (re)connect in progress means the old tunnel is being replaced: never report it ready.
        if tunnel.isStarting || tunnel.isRetrying { return .connecting }
        if MountingProgress.shared.coolisMounted { return .ready }
        if tunnel.isConnected { return .preparing }
        if tunnel.isWaitingForNonCellular {
            return .disconnected("On cellular. iOS doesn't allow JIT over cellular: turn off Cellular Data (or join Wi-Fi) and SideHub connects by itself.")
        }
        return .disconnected(tunnel.lastError?.localizedDescription)
    }

    /// Fires whenever the connection status may have changed.
    @MainActor public static var statusChanges: AnyPublisher<Void, Never> {
        Publishers.Merge(
            TunnelManager.shared.objectWillChange.map { _ in () },
            MountingProgress.shared.objectWillChange.map { _ in () }
        )
        .receive(on: DispatchQueue.main)
        .eraseToAnyPublisher()
    }

    /// What the user can do about a failed connection, in SideHub's words. Runs quick network checks,
    /// so call it off the main thread.
    public struct ConnectionAdvice: Sendable {
        public let title: String
        public let message: String
        /// A short note for the log, e.g. "cellular, VPN on".
        public let detail: String
        /// True when the fix is "turn on Airplane Mode" (cellular-only, VPN fine).
        public var needsAirplaneMode: Bool = false
    }

    public static func connectionAdvice(for error: Error) -> ConnectionAdvice {
        let nsError = error as NSError
        let target = DeviceConnectionContext.targetIPAddress
        // "Not ready in time" is a timeout while SideHub was still connecting or mounting the disk
        // image, not evidence of a network problem: don't run it through the network diagnosis.
        if nsError.domain == "SideHub", nsError.code == JITExecution.deviceNotReadyCode {
            let reason = nsError.userInfo["SideHubNotReadyReason"] as? String ?? "not ready"
            let mounting = reason.contains("Disk Image")
            return ConnectionAdvice(
                title: mounting ? "Developer Disk Image isn't ready" : "SideHub is still connecting",
                message: mounting
                    ? "SideHub reached the iPhone but couldn't finish preparing its developer disk image. Check Settings ▸ Connection & JIT, then open the app again."
                    : "The connection to the iPhone's developer services wasn't ready in time. Keep LocalDevVPN on, wait a few seconds, then open the app again in SideHub.",
                detail: "timed out waiting: \(reason); tried \(RemotePairingPortResolver.lastAttemptDescription)")
        }
        let diagnosis = ConnectionDiagnostics.diagnose(nsError, targetIP: target)
        let conditions = ConnectionDiagnostics.networkConditions()
        let onCellularOnly = conditions.map { $0.cellular && !$0.wifi } ?? false
        let network = conditions.map { $0.wifi ? "Wi-Fi" : ($0.cellular ? "cellular" : "no network") } ?? "network unknown"
        let vpn = hasVPNInterface() ? "VPN up" : "no VPN"
        let found = RemotePairingPortResolver.discover(targetIPAddress: target, timeout: 3)
        let answers = ConnectionDiagnostics.serviceAnswers(targetIP: target, port: found.port)
        let detail = "\(network), \(vpn); tried \(RemotePairingPortResolver.lastAttemptDescription); "
            + "advertised now: \(found.source == "Bonjour" ? "yes, port \(found.port)" : "no (Bonjour found nothing)"); "
            + "port \(found.port) answers: \(answers ? "yes" : "no"); diagnosis: \(diagnosis.problem)"

        let airplane = """
        iOS doesn't allow JIT over cellular data.
        1. Keep LocalDevVPN on.
        2. Turn off Cellular Data in Control Center (calls and texts keep working). Airplane Mode or Wi-Fi works too.
        3. Open the app again in SideHub.
        Once JIT is on, you can turn Cellular Data back on. The app keeps JIT until it's closed.
        """
        let cellularProblems: [ConnectionDiagnosis.Problem] = [.cellular, .loopbackInterrupted, .serviceUnreachable, .unknown]
        if diagnosis.problem == .cellular || (onCellularOnly && cellularProblems.contains(diagnosis.problem)) {
            return ConnectionAdvice(title: "Turn off Cellular Data for a moment", message: airplane, detail: detail, needsAirplaneMode: true)
        }
        switch diagnosis.problem {
        case .noVPN:
            return ConnectionAdvice(title: "LocalDevVPN is off",
                                    message: "Open LocalDevVPN and turn it on, then open the app again in SideHub.", detail: detail)
        case .vpnUnresponsive, .loopbackInterrupted:
            return ConnectionAdvice(title: "LocalDevVPN isn't answering",
                                    message: "Turn LocalDevVPN off and on again, then open the app again in SideHub.", detail: detail)
        case .networkUnavailable:
            return ConnectionAdvice(title: "No network", message: diagnosis.message, detail: detail)
        default:
            return ConnectionAdvice(title: diagnosis.title, message: diagnosis.message, detail: detail)
        }
    }

    private static func hasVPNInterface() -> Bool {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return false }
        defer { freeifaddrs(first) }
        var current = first
        while let interface = current {
            defer { current = interface.pointee.ifa_next }
            if String(cString: interface.pointee.ifa_name).hasPrefix("utun"),
               interface.pointee.ifa_flags & UInt32(IFF_UP) != 0,
               interface.pointee.ifa_addr?.pointee.sa_family == UInt8(AF_INET) { return true }
        }
        return false
    }

    /// True while cellular is the only network (no Wi-Fi); nil if the network state couldn't be read.
    public static var isOnCellularOnly: Bool? {
        ConnectionDiagnostics.networkConditions().map { $0.cellular && !$0.wifi }
    }

    /// Waits until cellular stops being the only network (Airplane Mode on, or Wi-Fi joined).
    /// An unreadable network state counts as "still waiting". Returns false on timeout or cancellation.
    public static func waitUntilOffCellular(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, !Task.isCancelled {
            let state = await Task.detached(priority: .utility) { isOnCellularOnly }.value
            if state == false { return true }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        return false
    }

    /// iOS 26+ devices with Apple's Trusted Execution Monitor only grant JIT to apps that
    /// cooperate through a StikDebug script.
    public static var deviceNeedsJITScripts: Bool { ProcessInfo.processInfo.hasTXM }

    // MARK: JIT

    /// The script StikDebug ships for a known app (emulators etc.), if any.
    public static func bundledScript(forAppNamed name: String) -> Data? {
        guard let resource = ScriptStore.autoScriptResource(for: name),
              let url = SideHubJITResources.scriptURL(resource.resourceName)
        else { return nil }
        return try? Data(contentsOf: url)
    }

    /// Attaches the debugger to `pid`, enables JIT (running `script` on TXM devices) and detaches.
    /// Waits for the tunnel and disk image while they are still coming up (up to ~45–90 s).
    public static func enableJIT(pid: Int, bundleID: String?, appName: String?, script: Data?,
                                 log: (@Sendable (String) -> Void)? = nil) async throws {
        let script = script ?? appName.flatMap(bundledScript(forAppNamed:))
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInteractive).async {
                log?("Enabling JIT for PID \(pid)…")
                let outcome = JITExecution.run(
                    bundleID: bundleID,
                    pid: pid,
                    scriptData: script,
                    scriptName: appName,
                    usesBackgroundRuntime: false,
                    onScriptReady: { _ in log?("Running JIT script…") }
                )
                if let error = outcome.error {
                    log?("JIT failed: \(error.localizedDescription)")
                    continuation.resume(throwing: error)
                } else {
                    log?("JIT enabled")
                    continuation.resume()
                }
            }
        }
    }
}

// MARK: - On-device pairing (iOS 27+): make the pairing file on the iPhone itself, no computer.

@MainActor
public enum SideHubPairing {
    public static var isSupported: Bool {
        if #available(iOS 27.0, *) { return true } else { return false }
    }

    public enum Phase: Equatable {
        case idle, waitingForSettings, confirming, success, failed(String)
    }

    public static var phase: Phase {
        switch OnDevicePairingService.shared.phase {
        case .idle: return .idle
        case .discovering: return .waitingForSettings
        case .waiting, .appleTVPIN: return .confirming
        case .success: return .success
        case .failed(let message): return .failed(message)
        }
    }

    public static var changes: AnyPublisher<Void, Never> {
        OnDevicePairingService.shared.objectWillChange.map { _ in () }
            .receive(on: DispatchQueue.main).eraseToAnyPublisher()
    }

    /// Advertises this iPhone for pairing; then the user taps "Pair with SideHub" in
    /// Settings ▸ Privacy & Security ▸ Developer Mode. The file is saved automatically.
    public static func start() {
        let service = OnDevicePairingService.shared
        if case .idle = service.phase {} else { service.reset() }
        service.start(discoverAppleTVs: false, advertisePhone: true)
    }

    public static func didOpenSettings() { OnDevicePairingService.shared.didOpenPairingSettings() }
    public static func cancel() { OnDevicePairingService.shared.cancel() }
}
