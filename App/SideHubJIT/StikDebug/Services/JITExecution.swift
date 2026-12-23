import Foundation

enum JITExecution {
    struct Outcome {
        let work: KeepAliveLiveActivity.Work
        let error: Error?
        let activityEnd: Task<Void, Never>?
    }

    static func run(
        bundleID: String?,
        pid: Int? = nil,
        scriptData: Data? = nil,
        scriptName: String? = nil,
        usesBackgroundRuntime: Bool = true,
        onScriptReady: @escaping (RunJSViewModel) -> Void
    ) -> Outcome {
        let keepAlive = DebugKeepAliveLease(usesBackgroundRuntime: usesBackgroundRuntime)
        defer { keepAlive.invalidate() }
        var failure: Error?
        var scriptStarted = false
        var deviceWasReady = false
        for attempt in 0..<2 {
            failure = runOnce(bundleID: bundleID, pid: pid, scriptData: scriptData, scriptName: scriptName,
                              keepAlive: keepAlive, scriptStarted: &scriptStarted, deviceWasReady: &deviceWasReady,
                              onScriptReady: onScriptReady)
            // Retry only when the tunnel looked ready but the device link failed (a stale tunnel),
            // never after a script started or when the tunnel couldn't be built at all.
            guard attempt == 0, let error = failure, deviceWasReady, !scriptStarted,
                  isTunnelConnectionFailure(error) else { break }
            // The tunnel or VPN went stale (e.g. after the app was in the background): rebuild it once.
            SideHubNetLog.log("JIT run hit a connection error; reconnecting and trying once more")
            TunnelManager.shared.reconnect(reason: "JIT run failed with a connection error")
        }
        if let failure { LogManager.shared.addErrorLog(failure.localizedDescription) }
        let (work, activityEnd) = keepAlive.complete(error: failure)
        return Outcome(work: work, error: failure, activityEnd: activityEnd)
    }

    private static func runOnce(
        bundleID: String?,
        pid: Int?,
        scriptData: Data?,
        scriptName: String?,
        keepAlive: DebugKeepAliveLease,
        scriptStarted: inout Bool,
        deviceWasReady: inout Bool,
        onScriptReady: @escaping (RunJSViewModel) -> Void
    ) -> Error? {
        let failure: Error?
        let started = ScriptStartFlag()
        defer { scriptStarted = started.value }
        do {
            let waitStarted = DispatchTime.now()
            deviceWasReady = false
            let configuration = try waitForDevice()
            deviceWasReady = true
            SideHubNetLog.log("Device ready for JIT after \(SideHubNetLog.ms(since: waitStarted)) (tunnel up, disk image mounted)")
            let script = scriptData.map { (data: $0, name: scriptName ?? bundleID ?? "Script") }
                ?? bundleID.flatMap { ScriptStore.preferredScript(for: $0) }
            let callback: DebugAppCallback? = if ProcessInfo.processInfo.hasTXM, let script {
                scriptCallback(data: script.data, name: script.name, resumeBundleID: pid == nil ? nil : bundleID,
                               keepAlive: keepAlive, started: started, onScriptReady: onScriptReady)
            } else {
                nil
            }
            let logger: LogFunc = { message in
                if let message { LogManager.shared.addInfoLog(message) }
            }
            if let pid {
                guard let targetPID = Int32(exactly: pid), targetPID > 0 else {
                    throw NSError(domain: "StikDebug", code: -1, userInfo: [
                        NSLocalizedDescriptionKey: String(localized: "Enter a valid process ID.")
                    ])
                }
                try JITEnableContext.shared.debugApp(withPID: targetPID, configuration: configuration,
                                                     logger: logger, jsCallback: callback)
            } else if let bundleID {
                try JITEnableContext.shared.debugApp(withBundleID: bundleID, configuration: configuration,
                                                     logger: logger, jsCallback: callback)
            } else {
                throw NSError(domain: "StikDebug", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: String(localized: "Select an app or enter a valid PID.")
                ])
            }
            failure = nil
            SideHubNetLog.log("JIT run finished without error")
        } catch is CancellationError {
            SideHubNetLog.log("JIT run cancelled: connection settings changed")
            failure = NSError(domain: "StikDebug", code: -1, userInfo: [
                NSLocalizedDescriptionKey: String(localized: "The device connection settings changed. Try again.")
            ])
        } catch {
            SideHubNetLog.log("JIT run failed: \(SideHubNetLog.describe(error))")
            failure = error
        }
        return failure
    }

    private final class ScriptStartFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var started = false
        var value: Bool { lock.lock(); defer { lock.unlock() }; return started }
        func set() { lock.lock(); started = true; lock.unlock() }
    }

    private static func scriptCallback(data: Data, name: String, resumeBundleID: String?,
                                       keepAlive: DebugKeepAliveLease, started: ScriptStartFlag,
                                       onScriptReady: @escaping (RunJSViewModel) -> Void) -> DebugAppCallback {
        { pid, debugProxy, remoteServer, semaphore in
            started.set()
            let model = RunJSViewModel(pid: Int(pid), debugProxy: debugProxy, remoteServer: remoteServer,
                                       semaphore: semaphore, resumeBundleID: resumeBundleID)
            var succeeded = false
            keepAlive.scriptDidStart(model, name: name)
            defer {
                keepAlive.scriptDidFinish(succeeded: succeeded, output: model.activityOutput,
                                           attachUnconfirmed: model.attachUnconfirmed)
            }
            DispatchQueue.main.async { onScriptReady(model) }
            do {
                succeeded = try model.runScript(data: data, name: name,
                                               onOutput: KeepAliveLiveActivity.isEnabled ? keepAlive.scriptDidLog : nil)
            } catch {
                semaphore.signal()
                SideHubNetLog.log("JIT script threw: \(SideHubNetLog.describe(error))")
                LogManager.shared.addErrorLog("Script error: \(error.localizedDescription)")
            }
            SideHubNetLog.log("JIT script \(name) for PID \(pid): succeeded=\(succeeded) detachConfirmed=\(model.didConfirmDetach) attachUnconfirmed=\(model.attachUnconfirmed)")
            return model.didConfirmDetach
        }
    }

    /// Distinct code for "the tunnel / disk image wasn't ready in time".
    static let deviceNotReadyCode = -30

    private static func waitForDevice() throws -> DeviceConnectionContext.Configuration {
        let configuration = DispatchQueue.main.sync {
            let configuration = DeviceConnectionContext.Configuration()
            startTunnelInBackground(showErrorUI: false)
            return configuration
        }
        // A tunnel attempt with all its retries can take ~45 s, so wait while it is still working
        // (up to 90 s) and stop as soon as it has finished without a usable connection.
        let started = ContinuousClock.now
        let softDeadline = started.advanced(by: .seconds(45))
        let hardDeadline = started.advanced(by: .seconds(90))
        var idleSince: ContinuousClock.Instant?
        var reason = "tunnel not connected"
        while true {
            let state = DispatchQueue.main.sync {
                let tunnel = TunnelManager.shared
                let mount = MountingProgress.shared
                return (ready: mount.coolisMounted && tunnel.connectedConfiguration == configuration,
                        error: tunnel.lastError,
                        working: tunnel.isStarting || tunnel.isRetrying || mount.isMounting,
                        connected: tunnel.isConnected)
            }
            guard configuration == .init() else { throw CancellationError() }
            if let error = state.error {
                SideHubNetLog.log("Waiting for device: tunnel reported error: \(SideHubNetLog.describe(error))")
                throw error
            }
            if state.ready { return configuration }
            let now = ContinuousClock.now
            if state.working {
                idleSince = nil
            } else {
                // Finished without a usable connection (e.g. the disk image mount failed or the
                // tunnel was dropped): give it a few seconds to start the next step, then stop.
                reason = state.connected ? "Developer Disk Image not mounted" : "tunnel not connected"
                let since = idleSince ?? now
                idleSince = since
                if since.duration(to: now) > .seconds(5) { break }
            }
            if now >= hardDeadline || (now >= softDeadline && !state.working) { break }
            Thread.sleep(forTimeInterval: 0.2)
        }
        SideHubNetLog.log("Waiting for device: gave up after \(started.duration(to: .now)) (\(reason))")
        throw NSError(domain: "SideHub", code: deviceNotReadyCode, userInfo: [
            NSLocalizedDescriptionKey: "The device connection or Developer Disk Image wasn’t ready in time. Wait for SideHub to finish connecting, then try again.",
            "SideHubNotReadyReason": reason,
        ])
    }
}
