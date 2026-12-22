//
//  SideHubWidgetSync.swift
//  SideHub
//
//  Keeps the widget extension's view of SideHub up to date (apps, icons, play time, signing)
//  and tracks how long each app has been played.
//

import SwiftUI
import UIKit
import WidgetKit
import SideHubJIT

/// Play time per app, measured from when its window opens to when it closes.
enum SideHubPlayStats {
    private static let totalsKey = "SHPlaySeconds"        // container folder → seconds
    private static let sessionsKey = "SHPlaySessions"     // container folder → launch count
    private static var started: [String: Date] = [:]

    static func started(container: String) {
        DispatchQueue.main.async {
            started[container] = Date()
            var counts = UserDefaults.standard.dictionary(forKey: sessionsKey) as? [String: Int] ?? [:]
            counts[container, default: 0] += 1
            UserDefaults.standard.set(counts, forKey: sessionsKey)
        }
    }

    static func stopped(container: String) {
        DispatchQueue.main.async {
            guard let start = started.removeValue(forKey: container) else { return }
            var totals = UserDefaults.standard.dictionary(forKey: totalsKey) as? [String: Double] ?? [:]
            totals[container, default: 0] += Date().timeIntervalSince(start)
            UserDefaults.standard.set(totals, forKey: totalsKey)
            NotificationCenter.default.post(name: .sideHubPlayStatsChanged, object: nil)
        }
    }

    static func seconds(for app: LCAppModel) -> Double {
        let totals = UserDefaults.standard.dictionary(forKey: totalsKey) as? [String: Double] ?? [:]
        let live = app.uiContainers.compactMap { started[$0.folderName] }.map { Date().timeIntervalSince($0) }.reduce(0, +)
        return app.uiContainers.compactMap { totals[$0.folderName] }.reduce(0, +) + live
    }

    static func launches(for app: LCAppModel) -> Int {
        let counts = UserDefaults.standard.dictionary(forKey: sessionsKey) as? [String: Int] ?? [:]
        return app.uiContainers.compactMap { counts[$0.folderName] }.reduce(0, +)
    }

    static func isPlaying(_ app: LCAppModel) -> Bool {
        app.uiContainers.contains { started[$0.folderName] != nil }
    }

    static func format(_ seconds: Double) -> String {
        let minutes = Int(seconds / 60)
        if minutes < 1 { return "New" }
        if minutes < 60 { return "\(minutes)m" }
        let hours = Double(minutes) / 60
        return hours < 10 ? String(format: "%.1fh", hours) : "\(Int(hours))h"
    }
}

extension Notification.Name {
    static let sideHubPlayStatsChanged = Notification.Name("SideHubPlayStatsChanged")
}

enum SideHubWidgetSync {
    /// SideHub's launch link for an app; `jit` forces JIT on (or off) for launches from widgets.
    static func launchURL(for app: LCAppModel, jit: Bool?) -> String {
        var s = SideHubAppGrid.launchURL(for: app)
        if let jit { s += "&jit=\(jit ? "true" : "false")" }
        return s
    }

    /// Writes apps, icons and hub status for the widget, then asks widgets to redraw.
    @MainActor
    static func publish(apps: [LCAppModel], reload: Bool = true) {
        let snapshots = apps.compactMap { app -> SHAppSnapshot? in
            guard let path = app.appInfo.relativeBundlePath else { return nil }
            return SHAppSnapshot(name: app.appInfo.displayName() ?? path, bundlePath: path,
                                 bundleID: app.appInfo.bundleIdentifier(), version: app.appInfo.version(),
                                 lastLaunched: app.appInfo.lastLaunched, installed: app.appInfo.installationDate,
                                 playSeconds: SideHubPlayStats.seconds(for: app), jit: app.uiIsJITNeeded,
                                 launchURL: launchURL(for: app, jit: app.uiIsJITNeeded ? true : nil))
        }
        let icons: [(String, UIImage)] = apps.compactMap { app in
            guard let path = app.appInfo.relativeBundlePath else { return nil }
            guard let icon = app.appInfo.iconIsDarkIcon(false) else { return nil }
            return (path, icon)
        }
        let status = SideHubStatus.shared
        let hub = SHHubSnapshot(signedUntil: status.expiry, jitReady: status.jit.isReady, appCount: apps.count, updated: Date())

        // Keep widgets' links current if an app moved or its JIT setting changed.
        var widgets = SHWidgetStore.loadWidgets()
        var changed = false
        for i in widgets.indices {
            guard let path = widgets[i].appBundlePath, let app = apps.first(where: { $0.appInfo.relativeBundlePath == path }) else { continue }
            let url = launchURL(for: app, jit: widgets[i].useJIT)
            if widgets[i].launchURL != url { widgets[i].launchURL = url; changed = true }
        }

        Task.detached(priority: .utility) {
            SHWidgetStore.saveApps(snapshots)
            SHWidgetStore.saveHub(hub)
            if changed { SHWidgetStore.saveWidgets(widgets) }
            for (path, image) in icons {
                guard let url = SHWidgetStore.iconURL(forBundlePath: path),
                      !FileManager.default.fileExists(atPath: url.path) || isStale(url) else { continue }
                let size = CGSize(width: 120, height: 120)
                let small = UIGraphicsImageRenderer(size: size).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
                try? small.pngData()?.write(to: url, options: .atomic)
            }
            if reload { WidgetCenter.shared.reloadAllTimelines() }
        }
    }

    private static func isStale(_ url: URL) -> Bool {
        let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        return Date().timeIntervalSince(date) > 7 * 24 * 3600
    }
}
