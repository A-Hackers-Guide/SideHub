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
        let failure: Error?
        do {
            let waitStarted = DispatchTime.now()
            let configuration = try waitForDevice()
            SideHubNetLog.log("Device ready for JIT after \(SideHubNetLog.ms(since: waitStarted)) (tunnel up, disk image mounted)")
            let script = scriptData.map { (data: $0, name: scriptName ?? bundleID ?? "Script") }
                ?? bundleID.flatMap { ScriptStore.preferredScript(for: $0) }
            let callback: DebugAppCallback? = if ProcessInfo.processInfo.hasTXM, let script {
                scriptCallback(data: script.data, name: script.name, resumeBundleID: pid == nil ? nil : bundleID,
                               keepAlive: keepAlive, onScriptReady: onScriptReady)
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
            LogManager.shared.addErrorLog(error.localizedDescription)
            failure = error
        }
        let (work, activityEnd) = keepAlive.complete(error: failure)
        return Outcome(work: work, error: failure, activityEnd: activityEnd)
    }

    private static func scriptCallback(data: Data, name: String, resumeBundleID: String?,
                                       keepAlive: DebugKeepAliveLease,
                                       onScriptReady: @escaping (RunJSViewModel) -> Void) -> DebugAppCallback {
        { pid, debugProxy, remoteServer, semaphore in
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

    private static func waitForDevice() throws -> DeviceConnectionContext.Configuration {
        let configuration = DispatchQueue.main.sync {
            let configuration = DeviceConnectionContext.Configuration()
            startTunnelInBackground(showErrorUI: false)
            return configuration
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        repeat {
            let state = DispatchQueue.main.sync {
                let tunnel = TunnelManager.shared
                return (ready: MountingProgress.shared.coolisMounted && tunnel.connectedConfiguration == configuration,
                        error: tunnel.lastError)
            }
            guard configuration == .init() else { throw CancellationError() }
            if let error = state.error {
                SideHubNetLog.log("Waiting for device: tunnel reported error: \(SideHubNetLog.describe(error))")
                throw error
            }
            if state.ready { return configuration }
            Thread.sleep(forTimeInterval: 0.2)
        } while ContinuousClock.now < deadline
        SideHubNetLog.log("Waiting for device: timed out after 20 s (tunnel or disk image not ready)")
        throw NSError(domain: "StikDebug", code: -1, userInfo: [
            NSLocalizedDescriptionKey: "The device connection or Developer Disk Image wasn’t ready in time. Wait for StikDebug to finish connecting, then try again.".localized
        ])
    }
}
