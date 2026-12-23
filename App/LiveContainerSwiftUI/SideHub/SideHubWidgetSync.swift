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

    /// Adds the last session of an app that ran in SideHub's own process (recorded by LCBootstrap).
    static func foldGuestSession() {
        let defaults = UserDefaults.standard
        guard let session = defaults.dictionary(forKey: "SHGuestSession") else { return }
        defaults.removeObject(forKey: "SHGuestSession")
        guard let container = session["container"] as? String,
              let start = session["start"] as? Date, let seen = session["seen"] as? Date else { return }
        // Up to 30 s after the last heartbeat may be missing; add half of that on average.
        let played = min(max(seen.timeIntervalSince(start) + 15, 0), 24 * 3600)
        var totals = defaults.dictionary(forKey: totalsKey) as? [String: Double] ?? [:]
        totals[container, default: 0] += played
        defaults.set(totals, forKey: totalsKey)
        NotificationCenter.default.post(name: .sideHubPlayStatsChanged, object: nil)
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
        let iconSources: [(String, LCAppInfo)] = apps.compactMap { app in
            guard let path = app.appInfo.relativeBundlePath else { return nil }
            return (path, app.appInfo)
        }
        let status = SideHubStatus.shared
        let hub = SHHubSnapshot(signedUntil: status.expiry, jitReady: status.jit.isReady, appCount: apps.count, updated: Date())

        // Keep widgets' links current if an app moved or its JIT setting changed. The library owns
        // widgets.json, so this goes through it (one writer, no lost updates).
        SideHubWidgetLibrary.shared.updateLaunchURLs { widget in
            guard let path = widget.appBundlePath,
                  let app = apps.first(where: { $0.appInfo.relativeBundlePath == path }) else { return nil }
            return launchURL(for: app, jit: widget.useJIT)
        }

        Task.detached(priority: .utility) {
            SHWidgetStore.saveApps(snapshots)
            SHWidgetStore.saveHub(hub)
            // Only missing or week-old icons are redrawn; disk checks and drawing happen off the main actor.
            var wroteIcon = false
            for (path, info) in iconSources {
                guard let url = SHWidgetStore.iconURL(forBundlePath: path),
                      !FileManager.default.fileExists(atPath: url.path) || isStale(url) else { continue }
                // LCAppInfo caches icons in unsynchronized ivars, so fetch on the main actor (only when needed).
                let (image, name, hasIcon) = await MainActor.run { () -> (UIImage?, String, Bool) in
                    let has = SideHubAppIcon.hasIcon(info.bundlePath())
                    return (has ? info.iconIsDarkIcon(false) : nil, info.displayName() ?? "?", has)
                }
                let size = CGSize(width: 120, height: 120)
                let small: UIImage
                if hasIcon, let image {
                    small = UIGraphicsImageRenderer(size: size).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
                } else {
                    small = letterIcon(name, size: size)
                }
                try? small.pngData()?.write(to: url, options: .atomic)
                wroteIcon = true
            }
            if wroteIcon { await MainActor.run { SHIconCache.removeAll() } }
            if reload { WidgetCenter.shared.reloadAllTimelines() }
        }
    }

    /// Matches SideHubAppIcon's fallback: a coloured tile with the app's first letter.
    nonisolated static func letterIcon(_ name: String, size: CGSize) -> UIImage {
        let palette: [UIColor] = [.systemBlue, .systemPurple, .systemPink, .systemOrange, .systemTeal, .systemIndigo, .systemGreen, .systemRed]
        let sum = name.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }
        let color = palette[abs(sum) % palette.count]
        return UIGraphicsImageRenderer(size: size).image { ctx in
            color.setFill(); ctx.fill(CGRect(origin: .zero, size: size))
            let letter = String(name.prefix(1)).uppercased() as NSString
            let font = UIFont.systemFont(ofSize: size.height * 0.45, weight: .bold)
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.white]
            let t = letter.size(withAttributes: attrs)
            letter.draw(at: CGPoint(x: (size.width - t.width) / 2, y: (size.height - t.height) / 2), withAttributes: attrs)
        }
    }

    private static func isStale(_ url: URL) -> Bool {
        let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        return Date().timeIntervalSince(date) > 7 * 24 * 3600
    }
}
