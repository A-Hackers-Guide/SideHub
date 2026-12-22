//
//  HelperModel.swift
//  SideHub Helper
//

import AppKit
import Foundation
import ServiceManagement

@MainActor
final class HelperModel: ObservableObject {
    @Published private(set) var phone: PhoneDevice?
    @Published private(set) var hubInstalled = false
    @Published private(set) var status: HubStatus?
    @Published private(set) var busy: String?
    @Published private(set) var lastMessage = "Starting…"
    @Published var autoReinstall: Bool {
        didSet { UserDefaults.standard.set(autoReinstall, forKey: "autoReinstall") }
    }
    @Published private(set) var openAtLogin = false

    let projectRoot: URL
    private var timer: Timer?
    private var sentPairing = Set<String>()
    private var lastCertificateAttempt: Date? {
        get { UserDefaults.standard.object(forKey: "lastCertificateAttempt") as? Date }
        set { UserDefaults.standard.set(newValue, forKey: "lastCertificateAttempt") }
    }
    private var lastReinstallAttempt: Date? {
        get { UserDefaults.standard.object(forKey: "lastReinstallAttempt") as? Date }
        set { UserDefaults.standard.set(newValue, forKey: "lastReinstallAttempt") }
    }
    private var notifiedThresholds: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "notified") ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: "notified") }
    }

    init() {
        UserDefaults.standard.register(defaults: ["autoReinstall": true])
        autoReinstall = UserDefaults.standard.bool(forKey: "autoReinstall")
        let configured = Bundle.main.object(forInfoDictionaryKey: "SHProjectRoot") as? String
        projectRoot = URL(fileURLWithPath: configured ?? (NSHomeDirectory() + "/Documents/GitHub/SideHub"))
        openAtLogin = SMAppService.mainApp.status == .enabled
        log("SideHub Helper started. Project: \(projectRoot.path)")
    }

    // MARK: Config

    var teamID: String? {
        let file = projectRoot.appendingPathComponent("SideHub.local.xcconfig")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, parts[0] == "DEVELOPMENT_TEAM", !parts[1].isEmpty { return parts[1] }
        }
        return nil
    }

    var bundleID: String? { teamID.map { "com.sidehub.app.\($0)" } }

    // MARK: Loop

    func start() {
        if !openAtLogin && !UserDefaults.standard.bool(forKey: "askedLoginItem") {
            UserDefaults.standard.set(true, forKey: "askedLoginItem")
            setOpenAtLogin(true)
        }
        timer = Timer.scheduledTimer(withTimeInterval: 10 * 60, repeats: true) { [weak self] _ in
            Task { await self?.tick() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { await self?.tick() }
        }
        Task { await tick() }
    }

    func tick() async {
        guard busy == nil else { return }
        guard let bundleID else {
            lastMessage = "Run scripts/setup.sh to set your Team ID"
            return
        }
        do {
            let phones = try await DeviceControl.listPhones()
            var found: PhoneDevice?
            for p in phones where await DeviceControl.isInstalled(bundleID: bundleID, on: p) {
                found = p
                break
            }
            phone = found ?? phones.first
            hubInstalled = found != nil
            guard let device = found else {
                status = nil
                lastMessage = phones.isEmpty ? "No iPhone nearby (plug in or join the same Wi-Fi)" : "SideHub isn't installed on \(phones[0].name)"
                return
            }
            try? await DeviceControl.writeHeartbeat(bundleID: bundleID, device: device)
            if let s = try? await DeviceControl.readStatus(bundleID: bundleID, device: device) {
                status = s
            }
            lastMessage = "Checked \(device.name) over \(device.connectionText) at \(Date().formatted(date: .omitted, time: .shortened))"
            await provisionIfNeeded(device: device, bundleID: bundleID)
            await checkExpiry(device: device)
        } catch {
            lastMessage = "Couldn't reach devices: \(error.localizedDescription)"
            log(lastMessage)
        }
    }

    /// Hands SideHub what it can't get on its own: this Mac's pairing with the iPhone (for JIT and
    /// installing profiles) and the Apple Development certificate (free accounts get only one).
    private func provisionIfNeeded(device: PhoneDevice, bundleID: String) async {
        guard let status else { return }
        if !status.jitReady, !sentPairing.contains(device.udid) {
            do {
                try await DeviceControl.sendMacPairing(udid: device.udid, bundleID: bundleID, device: device)
                sentPairing.insert(device.udid)
                log("Sent this Mac's pairing to \(device.name)")
            } catch {
                log("Couldn't send pairing: \(error.localizedDescription)")
            }
        }
        if !status.certificateReady, let teamID,
           lastCertificateAttempt.map({ Date().timeIntervalSince($0) > 6 * 3600 }) ?? true {
            lastCertificateAttempt = Date()
            do {
                NSApp.activate(ignoringOtherApps: true)
                let export = try SigningCertificate.exportIdentity(teamID: teamID)
                try await DeviceControl.sendSigningCertificate(export, bundleID: bundleID, device: device)
                log("Sent signing certificate (\(export.name)) to \(device.name)")
                notify("SideHub is set up", "Open SideHub on \(device.name) to finish.")
            } catch {
                log("Couldn't send certificate: \(error.localizedDescription)")
            }
        }
    }

    private func checkExpiry(device: PhoneDevice) async {
        guard let expiry = status?.expiry else { return }
        let left = expiry.timeIntervalSinceNow
        for (key, limit, text) in [("48h", 48.0, "in 2 days"), ("24h", 24.0, "tomorrow"), ("2h", 2.0, "in 2 hours")] {
            let id = "\(Int(expiry.timeIntervalSince1970))-\(key)"
            if left < limit * 3600, left > 0, !notifiedThresholds.contains(id) {
                notifiedThresholds.insert(id)
                notify("SideHub expires \(text)", "Open SideHub and tap Refresh, or let SideHub Helper reinstall it.")
            }
        }
        let recentlyTried = lastReinstallAttempt.map { Date().timeIntervalSince($0) < 6 * 3600 } ?? false
        if autoReinstall, left < 12 * 3600, !recentlyTried {
            log("SideHub expires soon (\(Int(left / 3600))h) – reinstalling automatically")
            await reinstall()
        }
    }

    // MARK: Actions

    func sendPairingFile() {
        guard let device = phone, hubInstalled, let bundleID else {
            lastMessage = "Connect your iPhone with SideHub installed first"
            return
        }
        Task {
            busy = "Sending pairing…"
            defer { busy = nil }
            do {
                try await DeviceControl.sendMacPairing(udid: device.udid, bundleID: bundleID, device: device)
                sentPairing.insert(device.udid)
                lastMessage = "Pairing sent. Open SideHub to finish."
            } catch {
                lastMessage = "Couldn't send pairing: \(error.localizedDescription)"
            }
            log(lastMessage)
        }
    }

    func sendSigningCertificate() {
        guard let device = phone, hubInstalled, let bundleID, let teamID else {
            lastMessage = "Connect your iPhone with SideHub installed first"
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        Task {
            busy = "Sending signing certificate…"
            defer { busy = nil }
            do {
                let export = try SigningCertificate.exportIdentity(teamID: teamID)
                try await DeviceControl.sendSigningCertificate(export, bundleID: bundleID, device: device)
                lastMessage = "Signing certificate sent. Open SideHub to finish."
                notify("Signing certificate sent", "Open SideHub on \(device.name); it imports the certificate automatically.")
            } catch {
                lastMessage = "Couldn't send certificate: \(error.localizedDescription)"
            }
            log(lastMessage)
        }
    }

    /// Rebuilds SideHub with Xcode's signing for your Apple ID and installs it over the existing
    /// copy. Same bundle ID, so every app and save inside SideHub is kept.
    func reinstall() async {
        guard busy == nil else { return }
        guard let device = phone else {
            lastMessage = "No iPhone connected"
            return
        }
        lastReinstallAttempt = Date()
        busy = "Building SideHub…"
        defer { busy = nil }
        let derived = projectRoot.appendingPathComponent("build/dd-install")
        do {
            log("Building SideHub for \(device.name)")
            try await Shell.run("/usr/bin/xcrun", [
                "xcodebuild", "build",
                "-project", projectRoot.appendingPathComponent("App/LiveContainer.xcodeproj").path,
                "-scheme", "LiveContainer", "-configuration", "Release",
                "-destination", "id=\(device.udid)",
                "-derivedDataPath", derived.path,
                "-allowProvisioningUpdates", "-allowProvisioningDeviceRegistration",
            ], timeout: 1800, onLine: { line in
                if line.contains("error:") { Task { @MainActor in self.log(line) } }
            })
            busy = "Installing on \(device.name)…"
            let app = derived.appendingPathComponent("Build/Products/Release-iphoneos/LiveContainer.app")
            try await DeviceControl.install(app: app, device: device)
            lastMessage = "SideHub reinstalled on \(device.name) — signed for 7 more days"
            notify("SideHub refreshed", "Reinstalled on \(device.name). Your apps and saves were kept.")
            await tick()
        } catch {
            lastMessage = "Reinstall failed: \(error.localizedDescription)"
            notify("SideHub reinstall failed", "Open Xcode ▸ Settings ▸ Accounts and check you're signed in, then try again.")
        }
        log(lastMessage)
    }

    func setOpenAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            log("Login item: \(error.localizedDescription)")
        }
        openAtLogin = SMAppService.mainApp.status == .enabled
    }

    func openProject() {
        NSWorkspace.shared.open(projectRoot.appendingPathComponent("App/LiveContainer.xcodeproj"))
    }

    func openLog() {
        NSWorkspace.shared.open(Self.logURL)
    }

    // MARK: Helpers

    var expiryText: String {
        guard let expiry = status?.expiry else { return "Signing: unknown" }
        let left = expiry.timeIntervalSinceNow
        if left <= 0 { return "Signing: EXPIRED" }
        let d = Int(left / 86_400), h = Int(left.truncatingRemainder(dividingBy: 86_400) / 3600)
        return "Signed for \(d)d \(h)h"
    }

    static let logURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/SideHubHelper.log")

    func log(_ message: String) {
        let line = "[\(Date().formatted(date: .numeric, time: .standard))] \(message)\n"
        if let handle = try? FileHandle(forWritingTo: Self.logURL) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: Self.logURL)
        }
    }

    private func notify(_ title: String, _ body: String) {
        // osascript works for an ad-hoc signed helper without notification entitlements
        let escape = { (s: String) in s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
        let script = "display notification \"\(escape(body))\" with title \"\(escape(title))\""
        Task.detached { try? await Shell.run("/usr/bin/osascript", ["-e", script], timeout: 10) }
    }
}
