//
//  SideHubRefresh.swift
//  SideHub
//
//  Keeps SideHub signed on its own: refreshes when the app opens and in the background
//  (iOS background app refresh), and from the sidehub://refresh link for Siri/Shortcuts.
//  A refresh installs fresh 7-day profiles over LocalDevVPN, so LocalDevVPN must be on.
//

import Foundation
import BackgroundTasks
import SideHubJIT

enum SideHubRefresh {
    static let taskID = "com.sidehub.refresh"
    static let autoKey = "SHAutoRefresh"

    static var bundleID: String { Bundle.main.bundleIdentifier ?? "" }

    static var autoRefreshEnabled: Bool {
        get { UserDefaults.standard.object(forKey: autoKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: autoKey); if newValue { schedule() } else { cancel() } }
    }

    /// Call from application(_:didFinishLaunchingWithOptions:).
    static func registerAtLaunch() {
        SideHubJIT.removeUnusablePairingFile()   // an earlier helper sent a USB pair record
        Task { @MainActor in SideHubTwoFactorPresenter.shared.start() }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskID, using: nil) { task in
            guard let task = task as? BGAppRefreshTask else { task.setTaskCompleted(success: false); return }
            handle(task)
        }
        Task { @MainActor in connectAccount() }
        schedule()
    }

    @MainActor static func connectAccount() {
        SideHubAccount.shared.onCertificate = { result in
            SideHubStatus.shared.installCertificate(p12: result.p12, password: result.password)
        }
    }

    static func schedule() {
        guard autoRefreshEnabled else { return }
        let request = BGAppRefreshTaskRequest(identifier: taskID)
        request.earliestBeginDate = Date().addingTimeInterval(6 * 3600)
        do { try BGTaskScheduler.shared.submit(request) }
        catch { SideHubLog.log("refresh", "Couldn't schedule background refresh: \(error.localizedDescription)") }
    }

    private final class TaskCompletion: @unchecked Sendable {
        private let task: BGTask
        private let lock = NSLock()
        private var done = false
        init(_ task: BGTask) { self.task = task }
        func finish(_ success: Bool) {
            lock.lock(); defer { lock.unlock() }
            guard !done else { return }
            done = true
            task.setTaskCompleted(success: success)
        }
    }

    static func cancel() { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: taskID) }

    private static func handle(_ task: BGAppRefreshTask) {
        schedule()
        // Complete exactly once: either when the work ends or when iOS says time is up.
        // An uncompleted task gets SideHub killed and future background refreshes throttled.
        let completion = TaskCompletion(task)
        let work = Task { @MainActor in
            SideHubLog.log("refresh", "Background refresh started")
            let ok = await refreshIfNeeded(interactive: false)
            SideHubLog.log("refresh", "Background refresh \(ok ? "finished" : "didn't finish")")
            completion.finish(ok)
        }
        task.expirationHandler = {
            SideHubLog.log("refresh", "Background time ran out; will try again later or when SideHub opens")
            work.cancel()
            completion.finish(false)
        }
    }

    @MainActor private static var inFlight: (task: Task<Bool, Never>, interactive: Bool)?

    /// Refreshes when signing has less than 3 days left (or always, with `force`).
    /// A refresh the user asked for waits for a background one already running instead of being dropped,
    /// then runs itself if the background one didn't succeed (it may have needed a two-factor code).
    @MainActor @discardableResult
    static func refreshIfNeeded(force: Bool = false, interactive: Bool) async -> Bool {
        let account = SideHubAccount.shared
        guard account.isSignedIn else {
            if interactive { SideHubLog.log("refresh", "Refresh asked for, but no Apple ID is signed in") }
            return false
        }
        if let running = inFlight {
            let ok = await running.task.value
            if ok || !interactive || running.interactive { return ok }
        }
        if !force, let expiry = SideHubStatus.shared.expiry, expiry.timeIntervalSinceNow > 3 * 86_400 {
            return true
        }
        let task = Task { @MainActor in await account.refresh(bundleID: bundleID, interactive: interactive) }
        inFlight = (task, interactive)
        // Pass cancellation (e.g. iOS ending background time) through to the refresh itself.
        let ok = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        inFlight = nil
        SideHubStatus.shared.refresh()
        return ok
    }
}
