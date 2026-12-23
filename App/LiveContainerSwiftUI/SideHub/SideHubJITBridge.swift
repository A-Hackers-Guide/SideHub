//
//  SideHubJITBridge.swift
//  SideHub
//
//  Connects LiveContainer's launch flow to the built-in StikDebug engine (SideHubJIT package).
//

import Foundation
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
                message += "\n\n\(advice.title)\n\(advice.message)"
            } else {
                message += "\n\(error.localizedDescription)\n\nMake sure LocalDevVPN is on, then try again."
            }
            await onError(message)
        }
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
