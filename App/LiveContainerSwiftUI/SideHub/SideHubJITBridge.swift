//
//  SideHubJITBridge.swift
//  SideHub
//
//  Connects LiveContainer's launch flow to the built-in StikDebug engine (SideHubJIT package).
//

import Foundation
import UIKit
import UserNotifications
import SideHubJIT

enum SideHubJITBridge {
    static let builtInRawValue = JITEnablerType.BuiltIn.rawValue

    static var isBuiltInEnabler: Bool {
        JITEnablerType(rawValue: LCUtils.appGroupUserDefault.integer(forKey: "LCJITEnablerType")) == .BuiltIn
    }

    /// First launch: make the built-in engine the JIT enabler (users can still pick another one in Settings).
    static func registerDefaults() {
        let defaults = LCUtils.appGroupUserDefault
        if defaults.object(forKey: "LCJITEnablerType") == nil || !defaults.bool(forKey: "SHDidSetDefaultJITEnabler") {
            defaults.set(builtInRawValue, forKey: "LCJITEnablerType")
            defaults.set(true, forKey: "SHDidSetDefaultJITEnabler")
        }
    }

    /// Called with the PID of an app LiveContainer just started in its own process.
    /// `script` is LiveContainer's per-app JIT script (base64), if the user set one.
    static func enableJIT(pid: Int, script: String?, appName: String,
                          onError: @MainActor (String) -> Void) async {
        let scriptData = script.flatMap { Data(base64Encoded: $0) }
        let status = await MainActor.run { () -> SideHubJIT.Status in
            SideHubJIT.connect()
            return SideHubJIT.status
        }
        SideHubLog.log("jit", "\(appName) started (PID \(pid)); connection: \(status.title)")
        if status == .noPairingFile {
            SideHubLog.log("jit", "\(appName): no pairing file, running without JIT")
            await MainActor.run { SideHubStatus.shared.lastJITResult = "\(appName) ran without JIT (not paired yet)" }
            // Tell the user once per session, not on every launch.
            if await noteOnce("nopairing") {
                await onError("\(appName) is running without JIT because this iPhone isn't paired yet. Pair it in Settings ▸ Connection & JIT. Apps still work, just without JIT.")
            }
            return
        }
        if SideHubJIT.deviceNeedsJITScripts && scriptData == nil && SideHubJIT.bundledScript(forAppNamed: appName) == nil {
            // Apple only grants JIT on this iPhone to apps with a JIT script; trying just fails.
            SideHubLog.log("jit", "\(appName): no JIT script for this app; running without JIT")
            await MainActor.run { SideHubStatus.shared.lastJITResult = "\(appName) ran without JIT (no JIT script)" }
            if await noteOnce("noscript-\(appName)") {
                await onError("\(appName) is running without JIT. On this iPhone, Apple only allows JIT for apps that come with a JIT script (emulators and similar). Most apps don't need JIT. You can turn JIT off for \(appName) in its options.")
            }
            return
        }
        do {
            try await SideHubJIT.enableJIT(pid: pid, bundleID: nil, appName: appName, script: scriptData,
                                           log: { SideHubLog.log("jit", "\(appName): \($0)") })
            await MainActor.run { SideHubStatus.shared.lastJITResult = "JIT enabled for \(appName)" }
        } catch {
            var message = "\(appName) is running, but JIT couldn't be enabled."
            if isConnectionError(error) {
                let advice = SideHubJIT.connectionAdvice(for: error)
                SideHubLog.log("jit", "\(appName): connection check: \(advice.detail)")
                if advice.needsAirplaneMode {
                    await finishOnAirplaneMode(pid: pid, appName: appName, script: scriptData, onError: onError)
                    return
                }
                message += "\n\n\(advice.title)\n\(advice.message)"
            } else {
                message += "\n\(error.localizedDescription)\n\nMake sure LocalDevVPN is on, then try again."
            }
            await onError(message)
        }
    }

    /// On cellular, iOS hides the debug service. Ask for Airplane Mode, wait for it, then retry JIT for
    /// the app that is already running, so the user doesn't have to relaunch anything.
    /// One shared wait serves every app launched meanwhile; each then retries only if it is still running.
    @MainActor private static var offCellularWait: Task<Bool, Never>?

    private static func finishOnAirplaneMode(pid: Int, appName: String, script: Data?,
                                             onError: @MainActor (String) -> Void) async {
        SideHubLog.log("jit", "\(appName): on cellular; waiting for Cellular Data off (or Airplane Mode / Wi-Fi) to finish JIT")
        let wait: Task<Bool, Never> = await MainActor.run {
            if let running = offCellularWait { return running }
            let task = Task { await SideHubJIT.waitUntilOffCellular(timeout: 180) }
            offCellularWait = task
            return task
        }
        await tell("Turn off Cellular Data for a moment",
                   "iOS doesn't allow JIT over cellular. Keep LocalDevVPN on and turn off Cellular Data in Control Center (calls and texts keep working). SideHub turns on JIT for \(appName) by itself, then you can turn Cellular Data back on. Airplane Mode or Wi-Fi works too.",
                   onError: onError)
        let offCellular = await wait.value
        await MainActor.run { if offCellularWait == wait { offCellularWait = nil } }
        guard offCellular else {
            SideHubLog.log("jit", "\(appName): still on cellular after 3 minutes; running without JIT")
            await MainActor.run { SideHubStatus.shared.lastJITResult = "\(appName) ran without JIT (on cellular)" }
            await notify("JIT wasn't turned on for \(appName)", "Cellular Data was still on after 3 minutes. Close \(appName), turn off Cellular Data, then open it again.")
            return
        }
        guard isRunning(pid) else {
            SideHubLog.log("jit", "\(appName) closed while waiting for Cellular Data to be turned off")
            return
        }
        SideHubLog.log("jit", "\(appName): off cellular now; retrying JIT")
        // The tunnel restarts by itself on the network change; give LocalDevVPN a moment on the new route.
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        await MainActor.run { SideHubJIT.connect() }
        do {
            try await SideHubJIT.enableJIT(pid: pid, bundleID: nil, appName: appName, script: script,
                                           log: { SideHubLog.log("jit", "\(appName): \($0)") })
            await MainActor.run { SideHubStatus.shared.lastJITResult = "JIT enabled for \(appName)" }
            SideHubLog.log("jit", "\(appName): JIT enabled after leaving cellular")
            await notify("JIT is on for \(appName)", "You can turn Cellular Data back on. \(appName) keeps JIT until you close it.")
        } catch {
            guard isRunning(pid) else { return }
            SideHubLog.log("jit", "\(appName): retry after leaving cellular failed: \(error.localizedDescription)")
            let advice = SideHubJIT.connectionAdvice(for: error)
            await tell("JIT still couldn't connect", "\(appName): \(advice.title)\n\(advice.message)", onError: onError)
        }
    }

    private static func isRunning(_ pid: Int) -> Bool {
        pid > 0 && (kill(pid_t(pid), 0) == 0 || errno == EPERM)
    }

    /// An alert while SideHub is on screen, otherwise a notification banner (never both).
    private static func tell(_ title: String, _ body: String, onError: @MainActor (String) -> Void) async {
        let active = await MainActor.run { UIApplication.shared.applicationState == .active }
        if active { await onError("\(title)\n\n\(body)") } else { await notify(title, body) }
    }

    /// A banner, so the message shows even while the app covers SideHub.
    private static func notify(_ title: String, _ body: String) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: "sidehub.jit.\(UUID().uuidString)", content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }

    @MainActor private static var noted = Set<String>()
    @MainActor private static func noteOnce(_ key: String) -> Bool { noted.insert(key).inserted }

    /// Errors from reaching the iPhone's debug service (tunnel / LocalDevVPN), not from the app itself.
    private static func isConnectionError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.userInfo["ConnectionStage"] != nil { return true }
        let text = nsError.localizedDescription.lowercased()
        return text.contains("tunnel") || text.contains("socket") || text.contains("connect")
    }
}
