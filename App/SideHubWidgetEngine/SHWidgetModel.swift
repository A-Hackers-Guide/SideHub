//
//  SHWidgetModel.swift
//  SideHub widget engine (built into the app AND the widget extension)
//
//  Widget definitions, app snapshots and the render tree, stored in the App Group so the
//  app (which edits them) and the widget extension (which draws them) see the same data.
//

import Foundation

/// One widget the user made: a script, and the app it opens when tapped.
struct SHWidgetDefinition: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var script: String
    var appName: String?
    var appBundlePath: String?
    /// Ready-made link that opens the app inside SideHub (with `jit=true` when `useJIT`).
    var launchURL: String?
    var useJIT = true
    var updatedAt = Date()
}

/// What the widget extension knows about each app in SideHub.
struct SHAppSnapshot: Codable, Hashable {
    var name: String
    var bundlePath: String
    var bundleID: String?
    var version: String?
    var lastLaunched: Date?
    var installed: Date?
    var playSeconds: Double
    var jit: Bool
    var launchURL: String
}

/// Facts about SideHub itself that scripts can show.
struct SHHubSnapshot: Codable, Hashable {
    var signedUntil: Date?
    var jitReady: Bool
    var appCount: Int
    var updated: Date
}

// MARK: - Render tree (what a script produces)

struct SHFill: Codable, Hashable {
    var color: String?
    var gradient: [String]?
    var angle: Double?
    var imageURL: String?
    var imageData: Data?
}

struct SHFont: Codable, Hashable {
    var size: Double?
    var weight: String?
    var design: String?
}

struct SHNode: Codable, Hashable {
    /// vstack, hstack, zstack, text, image, symbol, appicon, spacer, date, progress
    var type: String
    var text: String?
    var children: [SHNode]?
    var font: SHFont?
    var color: String?
    var opacity: Double?
    var lineLimit: Int?
    var minScale: Double?
    var align: String?
    var spacing: Double?
    var padding: [Double]?          // top, leading, bottom, trailing
    var background: SHFill?
    var cornerRadius: Double?
    var symbol: String?
    var imageURL: String?
    var imageData: Data?
    var appBundlePath: String?
    var width: Double?
    var height: Double?
    var length: Double?
    var value: Double?
    var date: Double?               // seconds since 1970
    var dateStyle: String?          // time, date, relative, offset, timer
    var url: String?
    var contentMode: String?        // fit, fill
}

struct SHRendered: Codable, Hashable {
    var root: SHNode
    var background: SHFill?
    var url: String?
    var refreshMinutes: Double?
    var logs: [String] = []
    var error: String?
}

// MARK: - Storage

enum SHWidgetStore {
    static let folderName = "SideHubWidgets"

    /// The App Group shared by SideHub and its widget. Both Info.plists list the candidates
    /// (SHAppGroups); the one already holding widget data wins, so both sides agree.
    static var groupURL: URL? {
        let groups = (Bundle.main.object(forInfoDictionaryKey: "SHAppGroups") as? [String]) ?? []
        let urls = groups.compactMap { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }
        return urls.first { FileManager.default.fileExists(atPath: $0.appendingPathComponent(folderName).path) } ?? urls.first
    }

    static var folder: URL? {
        guard let base = groupURL else { return nil }
        let url = base.appendingPathComponent(folderName, isDirectory: true)
        try? FileManager.default.createDirectory(at: url.appendingPathComponent("icons"), withIntermediateDirectories: true)
        return url
    }

    private static func read<T: Decodable>(_ name: String, as type: T.Type) -> T? {
        guard let url = folder?.appendingPathComponent(name), let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode(T.self, from: data)
    }

    private static func write<T: Encodable>(_ value: T, _ name: String) {
        guard let url = folder?.appendingPathComponent(name) else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        if let data = try? encoder.encode(value) { try? data.write(to: url, options: .atomic) }
    }

    static func loadWidgets() -> [SHWidgetDefinition] { read("widgets.json", as: [SHWidgetDefinition].self) ?? [] }
    static func saveWidgets(_ widgets: [SHWidgetDefinition]) { write(widgets, "widgets.json") }
    static func loadApps() -> [SHAppSnapshot] { read("apps.json", as: [SHAppSnapshot].self) ?? [] }
    static func saveApps(_ apps: [SHAppSnapshot]) { write(apps, "apps.json") }
    static func loadHub() -> SHHubSnapshot? { read("hub.json", as: SHHubSnapshot.self) }
    static func saveHub(_ hub: SHHubSnapshot) { write(hub, "hub.json") }

    static func iconURL(forBundlePath path: String) -> URL? {
        let safe = path.replacingOccurrences(of: "/", with: "_")
        return folder?.appendingPathComponent("icons/\(safe).png")
    }

    /// Last good render per widget and size, shown if a later run fails or times out.
    static func cacheRendered(_ rendered: SHRendered, widget: UUID, family: String) {
        write(rendered, "cache-\(widget.uuidString)-\(family).json")
    }

    static func cachedRendered(widget: UUID, family: String) -> SHRendered? {
        read("cache-\(widget.uuidString)-\(family).json", as: SHRendered.self)
    }
}
