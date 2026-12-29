//
//  HelperModel.swift
//  SideHub Helper
//

import AppKit
import Foundation
import ServiceManagement

@MainActor
final class HelperModel: ObservableObject {
    static let shared = HelperModel()
    private var started = false
    @Published private(set) var phone: PhoneDevice?
    @Published private(set) var hubInstalled = false
    @Published private(set) var status: HubStatus?
    @Published private(set) var busy: String?
    @Published private(set) var lastMessage = "Starting…"
    @Published var autoReinstall: Bool {
        didSet { UserDefaults.standard.set(autoReinstall, forKey: "autoReinstall") }
    }
    @Published private(set) var openAtLogin = false
    /// a Dock icon: click it to bring the window up (handy when the menu bar is full)
    @Published var showInDock: Bool {
        didSet { UserDefaults.standard.set(showInDock, forKey: "showInDock"); applyDock() }
    }

    @Published private(set) var projectRoot: URL
    private var timer: Timer?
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
        UserDefaults.standard.register(defaults: ["autoReinstall": true, "showInDock": true])
        autoReinstall = UserDefaults.standard.bool(forKey: "autoReinstall")
        showInDock = UserDefaults.standard.bool(forKey: "showInDock")
        projectRoot = Self.findProjectRoot()
        openAtLogin = SMAppService.mainApp.status == .enabled
        log("SideHub Helper started. Project: \(projectRoot.path)")
    }

    // MARK: Project folder

    static func isProject(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.appendingPathComponent("App/LiveContainer.xcodeproj").path)
    }

    /// The SideHub project folder: the one chosen in the menu (or set by the installer),
    /// else the one this app was built from, else the usual places on any Mac.
    static func findProjectRoot() -> URL {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        var candidates: [URL] = []
        if let saved = UserDefaults.standard.string(forKey: "projectRoot") { candidates.append(URL(fileURLWithPath: saved)) }
        if let built = Bundle.main.object(forInfoDictionaryKey: "SHProjectRoot") as? String { candidates.append(URL(fileURLWithPath: built)) }
        candidates.append(home.appendingPathComponent("Documents/GitHub/SideHub"))
        // the known places first: listing Desktop/Documents/Downloads makes macOS ask for permission and
        // the helper waits on that question, so only look around when the project isn't where it was
        if let known = candidates.first(where: isProject) { return known }
        for dir in ["Desktop", "Documents", "Downloads", ""] {
            let base = dir.isEmpty ? home : home.appendingPathComponent(dir)
            candidates.append(base.appendingPathComponent("SideHub"))
            let children = (try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)) ?? []
            for child in children where child.lastPathComponent.localizedCaseInsensitiveContains("SideHub") {
                candidates.append(child)
                candidates.append(child.appendingPathComponent("SideHub"))
            }
        }
        return candidates.first(where: isProject) ?? home.appendingPathComponent("Documents/GitHub/SideHub")
    }

    var projectFound: Bool { Self.isProject(projectRoot) }

    func chooseProjectFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Choose the SideHub folder (the one with the App folder inside)."
        panel.prompt = "Use This Folder"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, var url = panel.url else { return }
        if !Self.isProject(url), Self.isProject(url.appendingPathComponent("SideHub")) { url = url.appendingPathComponent("SideHub") }
        if !Self.isProject(url), Self.isProject(url.deletingLastPathComponent().deletingLastPathComponent()) {
            url = url.deletingLastPathComponent().deletingLastPathComponent()
        }
        guard Self.isProject(url) else {
            lastMessage = "That folder isn't the SideHub project."
            return
        }
        UserDefaults.standard.set(url.path, forKey: "projectRoot")
        projectRoot = url
        lastMessage = "SideHub project: \(url.path)"
        log("Project folder set to \(url.path)")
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
        guard !started else { return }      // the app delegate and the menu bar icon both call this
        started = true
        log("Watching for the iPhone (checks every 10 minutes)")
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

    /// Hands SideHub the Apple Development certificate (free accounts get only one).
    private func provisionIfNeeded(device: PhoneDevice, bundleID: String) async {
        guard let status else { return }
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
        // Always the team saved by setup.sh: the project file itself may name another team (an old edit did once).
        guard let team = teamID, team.count == 10, team.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) else {
            lastMessage = "Reinstall failed: no team saved. Run scripts/setup.sh in the SideHub folder once."
            notify("SideHub reinstall failed", "No Apple developer team saved for SideHub. Run scripts/setup.sh once.")
            log(lastMessage)
            return
        }
        busy = "Building SideHub…"
        let derived = projectRoot.appendingPathComponent("build/dd-install")
        var errors: [String] = []
        var installing = false
        // Xcode reuses a signing profile until it runs out, so a reinstall would keep the old date:
        // profiles with under 3 days left are set aside, and Xcode makes fresh 7-day ones (put back if that fails)
        let aside = Self.setAsideOldProfiles(team: team)
        if !aside.isEmpty { log("Renewing \(aside.count) signing profiles that expire soon") }
        do {
            log("Building SideHub for \(device.name) (team \(team))")
            try await Shell.run("/usr/bin/xcrun", [
                "xcodebuild", "build",
                "-project", projectRoot.appendingPathComponent("App/LiveContainer.xcodeproj").path,
                "-scheme", "LiveContainer", "-configuration", "Release",
                "-destination", "id=\(device.udid)",
                "-derivedDataPath", derived.path,
                "-allowProvisioningUpdates", "-allowProvisioningDeviceRegistration",
                "DEVELOPMENT_TEAM=\(team)",
            ], timeout: 1800, onLine: { line in
                if line.contains("error:") { Task { @MainActor in self.log(line); errors.append(line) } }
            })
            Self.dropAside(aside)
            busy = "Installing on \(device.name)…"; installing = true
            let app = derived.appendingPathComponent("Build/Products/Release-iphoneos/LiveContainer.app")
            try await DeviceControl.install(app: app, device: device)
            let until = Self.profileExpiry(app.appendingPathComponent("embedded.mobileprovision"))
            let done = "SideHub reinstalled on \(device.name)" + (until.map { " — signed until \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "")
            notify("SideHub refreshed", "Reinstalled on \(device.name). Your apps and saves were kept.")
            log(done)
            // Not busy any more, or tick() would skip the status check it's here for.
            busy = nil
            await tick()
            lastMessage = done
        } catch {
            busy = nil
            if !installing { Self.putBack(aside) }
            let why = Self.reason(errors: errors, error: error, team: team, installing: installing)
            lastMessage = "Reinstall failed: \(why)"
            notify("SideHub reinstall failed", why)
            log(lastMessage)
        }
    }

    static let profilesDir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Developer/Xcode/UserData/Provisioning Profiles")
    static let asideDir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/SideHub Helper/Old Profiles")

    /// what a .mobileprovision says: its name and when it runs out
    static func profileInfo(_ url: URL) -> (name: String, team: String, expires: Date)? {
        guard let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)), let end = data.range(of: Data("</plist>".utf8)),
              let plist = try? PropertyListSerialization.propertyList(from: data[start.lowerBound..<end.upperBound], format: nil) as? [String: Any],
              let expires = plist["ExpirationDate"] as? Date else { return nil }
        return (plist["Name"] as? String ?? "", (plist["TeamIdentifier"] as? [String])?.first ?? "", expires)
    }

    static func profileExpiry(_ url: URL) -> Date? { profileInfo(url)?.expires }

    /// SideHub's profiles for this team with under 3 days left, moved out of Xcode's folder
    static func setAsideOldProfiles(team: String) -> [(from: URL, to: URL)] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: profilesDir, includingPropertiesForKeys: nil) else { return [] }
        let soon = Date().addingTimeInterval(3 * 86400)
        var moved: [(URL, URL)] = []
        try? fm.createDirectory(at: asideDir, withIntermediateDirectories: true)
        for f in files where f.pathExtension == "mobileprovision" {
            guard let info = profileInfo(f), info.team == team, info.name.contains("com.sidehub.app."), info.expires < soon else { continue }
            let to = asideDir.appendingPathComponent(f.lastPathComponent)
            try? fm.removeItem(at: to)
            if (try? fm.moveItem(at: f, to: to)) != nil { moved.append((f, to)) }
        }
        return moved
    }

    static func putBack(_ moved: [(from: URL, to: URL)]) {
        for m in moved { try? FileManager.default.moveItem(at: m.to, to: m.from) }
    }

    /// the build made fresh ones: the old copies aren't needed
    static func dropAside(_ moved: [(from: URL, to: URL)]) {
        for m in moved { try? FileManager.default.removeItem(at: m.to) }
    }

    /// A plain reason for a failed reinstall, instead of xcodebuild's output
    static func reason(errors: [String], error: Error, team: String, installing: Bool) -> String {
        let all = (errors + [error.localizedDescription]).joined(separator: "\n")
        if all.contains("No Accounts") {
            return "Xcode isn't signed in to your Apple ID. Open Xcode ▸ Settings ▸ Accounts, add it, then try again."
        }
        if all.contains("No profiles for") || all.contains("provisioning profile") {
            return "No signing profile for team \(team). Sign in to Xcode ▸ Settings ▸ Accounts with that Apple ID, then try again."
        }
        if all.contains("certificate") {
            return "Your Apple Development certificate is missing or expired. Open Xcode ▸ Settings ▸ Accounts ▸ Manage Certificates."
        }
        let text = error.localizedDescription
        if installing {
            return "Built, but couldn't install. Unlock your iPhone, keep it on the same Wi-Fi as this Mac, then try again."
        }
        if let first = errors.first {
            return String(first.split(separator: ":").dropFirst(2).joined(separator: ":").trimmingCharacters(in: .whitespaces).prefix(200))
        }
        return String(text.prefix(200))
    }

    func applyDock() {
        NSApp.setActivationPolicy(showInDock ? .regular : .accessory)
        if showInDock { NSApp.applicationIconImage = Self.dockIcon() }
    }

    /// a simple icon (the app bundle has none): the iPhone symbol on a rounded square
    static func dockIcon() -> NSImage {
        let size = NSSize(width: 512, height: 512)
        return NSImage(size: size, flipped: false) { rect in
            let bg = NSBezierPath(roundedRect: rect.insetBy(dx: 40, dy: 40), xRadius: 96, yRadius: 96)
            NSGradient(starting: NSColor(calibratedRed: 0.20, green: 0.55, blue: 1.0, alpha: 1),
                       ending: NSColor(calibratedRed: 0.10, green: 0.25, blue: 0.75, alpha: 1))?.draw(in: bg, angle: -90)
            let cfg = NSImage.SymbolConfiguration(pointSize: 250, weight: .regular).applying(.init(paletteColors: [.white, .white]))
            if let sym = NSImage(systemSymbolName: "iphone.gen3.badge.checkmark", accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
                let s = sym.size
                sym.draw(in: NSRect(x: (rect.width - s.width) / 2, y: (rect.height - s.height) / 2, width: s.width, height: s.height))
            }
            return true
        }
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
