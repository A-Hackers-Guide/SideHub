//
//  SideHubJITBridge.swift
//  SideHub
//
//  Connects LiveContainer's launch flow to the built-in StikDebug engine (SideHubJIT package).
//

import Foundation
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
    private static func finishOnAirplaneMode(pid: Int, appName: String, script: Data?,
                                             onError: @MainActor (String) -> Void) async {
        SideHubLog.log("jit", "\(appName): on cellular; waiting for Airplane Mode to finish JIT")
        await notify("Turn on Airplane Mode", "Keep LocalDevVPN on. SideHub will turn on JIT for \(appName) by itself as soon as Airplane Mode is on.")
        await onError("Turn on Airplane Mode now (swipe down from the top right, tap the airplane). Keep LocalDevVPN on.\n\nSideHub is waiting and will turn on JIT for \(appName) by itself. You don't need to reopen it.")
        guard await SideHubJIT.waitUntilOffCellular(timeout: 120) else {
            SideHubLog.log("jit", "\(appName): Airplane Mode wasn't turned on within 2 minutes; running without JIT")
            await MainActor.run { SideHubStatus.shared.lastJITResult = "\(appName) ran without JIT (on cellular)" }
            return
        }
        SideHubLog.log("jit", "\(appName): off cellular now; retrying JIT")
        try? await Task.sleep(nanoseconds: 2_000_000_000)   // let LocalDevVPN settle on the new route
        await MainActor.run { SideHubJIT.connect(reconnect: true) }
        do {
            try await SideHubJIT.enableJIT(pid: pid, bundleID: nil, appName: appName, script: script,
                                           log: { SideHubLog.log("jit", "\(appName): \($0)") })
            await MainActor.run { SideHubStatus.shared.lastJITResult = "JIT enabled for \(appName)" }
            SideHubLog.log("jit", "\(appName): JIT enabled after Airplane Mode")
            await notify("JIT is on for \(appName)", "You can turn Airplane Mode off now. \(appName) keeps JIT until you close it.")
        } catch {
            SideHubLog.log("jit", "\(appName): retry after Airplane Mode failed: \(error.localizedDescription)")
            let advice = SideHubJIT.connectionAdvice(for: error)
            await notify("JIT still couldn't connect", advice.title)
            await onError("JIT still couldn't be enabled for \(appName).\n\n\(advice.title)\n\(advice.message)")
        }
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
