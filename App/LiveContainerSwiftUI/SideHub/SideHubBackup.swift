//
//  SideHubBackup.swift
//  SideHub
//
//  Back up / restore an app's saves (its LiveContainer data container) as a .zip.
//

import Foundation
import UIKit

enum SideHubBackup {
    enum BackupError: LocalizedError {
        case noContainer, zipFailed(String), restoreFailed(String)
        var errorDescription: String? {
            switch self {
            case .noContainer: return "This app has no saved data yet. Open it once first."
            case .zipFailed(let s): return "Couldn't create the backup: \(s)"
            case .restoreFailed(let s): return "Couldn't restore the backup: \(s)"
            }
        }
    }

    /// What a backup or restore needs, read from the app model on the main thread so the slow
    /// file work can run in the background without touching the model.
    struct Target: Sendable {
        let container: URL?
        let name: String
        let folder: String?
    }

    @MainActor static func target(for model: LCAppModel) -> Target {
        let folder = model.uiSelectedContainer?.folderName ?? model.appInfo.dataUUID
        var container: URL?
        if let folder {
            let base = model.uiIsShared ? LCPath.lcGroupDataPath : LCPath.dataPath
            let url = base.appendingPathComponent(folder, isDirectory: true)
            container = FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
        return Target(container: container, name: model.appInfo.displayName() ?? "App", folder: folder)
    }

    /// Zips the app's data container into a temporary file named after the app.
    static func makeBackup(_ target: Target) throws -> URL {
        guard let container = target.container else { throw BackupError.noContainer }
        let stamp = Date().formatted(.iso8601.year().month().day())
        let safeName = target.name.replacingOccurrences(of: "/", with: "-")
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("\(safeName) saves \(stamp).zip")
        removeTmpLink(in: container)
        try zip(directory: container, to: dest)
        return dest
    }

    /// Zips the whole hub: every app, every save, tweaks and settings.
    static func makeFullBackup() throws -> URL {
        let stamp = Date().formatted(.iso8601.year().month().day())
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("SideHub backup \(stamp).zip")
        removeStaleLinksInHub(LCPath.docPath)
        try zip(directory: LCPath.docPath, to: dest)
        return dest
    }

    static func restore(backup zipURL: URL, into target: Target) throws {
        guard let container = target.container else { throw BackupError.noContainer }
        let accessing = zipURL.startAccessingSecurityScopedResource()
        defer { if accessing { zipURL.stopAccessingSecurityScopedResource() } }

        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: fm.temporaryDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let localZip = work.appendingPathComponent("backup.zip")
        try fm.copyItem(at: zipURL, to: localZip)
        let out = work.appendingPathComponent("out", isDirectory: true)
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        guard extract(localZip.path, out.path, Progress(totalUnitCount: 100)) == 0 else {
            throw BackupError.restoreFailed("the file isn't a SideHub backup .zip")
        }
        // The archive contains the container folder itself; accept either layout.
        var root = out
        let top = try fm.contentsOfDirectory(at: out, includingPropertiesForKeys: [.isDirectoryKey])
            .filter { $0.lastPathComponent != "__MACOSX" }
        if top.count == 1, (try? top[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            root = top[0]
        }
        guard fm.fileExists(atPath: root.appendingPathComponent("Documents").path)
           || fm.fileExists(atPath: root.appendingPathComponent("Library").path) else {
            throw BackupError.restoreFailed("no Documents or Library folder inside")
        }
        // Keep LiveContainer's container metadata (keychain group etc.) from the current container.
        // Current saves are moved aside first and put back if anything fails, so a failed restore
        // never leaves half-deleted saves.
        let keep = ["LCContainerInfo.plist"]
        let aside = work.appendingPathComponent("previous", isDirectory: true)
        try fm.createDirectory(at: aside, withIntermediateDirectories: true)
        var movedAside: [String] = []
        var movedIn: [String] = []
        do {
            for item in try fm.contentsOfDirectory(at: container, includingPropertiesForKeys: nil)
            where !keep.contains(item.lastPathComponent) {
                try fm.moveItem(at: item, to: aside.appendingPathComponent(item.lastPathComponent))
                movedAside.append(item.lastPathComponent)
            }
            for item in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            where !keep.contains(item.lastPathComponent) {
                try fm.moveItem(at: item, to: container.appendingPathComponent(item.lastPathComponent))
                movedIn.append(item.lastPathComponent)
            }
        } catch {
            for name in movedIn { try? fm.removeItem(at: container.appendingPathComponent(name)) }
            for name in movedAside {
                try? fm.moveItem(at: aside.appendingPathComponent(name), to: container.appendingPathComponent(name))
            }
            throw BackupError.restoreFailed("couldn't replace the saves (\(error.localizedDescription)); your old saves were kept")
        }
    }

    /// True while the app's saves are open in a running copy of the app.
    static func isInUse(_ target: Target) -> Bool {
        guard let folder = target.folder else { return false }
        return LCSharedUtils.getContainerUsingLCScheme(withFolderName: folder) != nil
    }

    /// Each container has a `tmp` symlink into SideHub's own temp folder, made fresh every time the app
    /// starts. After SideHub is reinstalled or updated it points nowhere, and zipping a dangling link fails.
    /// Only that link (and the TweakLoader link, also recreated at launch) is removed, and only when dangling;
    /// apps' own symlinks are never touched.
    static func removeTmpLink(in container: URL) {
        removeIfDangling(container.appendingPathComponent("tmp"))
    }

    /// The same cleanup for every container and tweak folder in the hub, before a full backup.
    static func removeStaleLinksInHub(_ root: URL) {
        let fm = FileManager.default
        for dataRoot in [root.appendingPathComponent("Data/Application"), LCPath.lcGroupDataPath] {
            for folder in (try? fm.contentsOfDirectory(at: dataRoot, includingPropertiesForKeys: nil)) ?? [] {
                removeIfDangling(folder.appendingPathComponent("tmp"))
            }
        }
        for tweaks in [root.appendingPathComponent("Tweaks"), LCPath.tweakPath] {
            removeIfDangling(tweaks.appendingPathComponent("TweakLoader.dylib"))
        }
    }

    private static func removeIfDangling(_ link: URL) {
        let fm = FileManager.default
        guard let target = try? fm.destinationOfSymbolicLink(atPath: link.path) else { return }
        let resolved = target.hasPrefix("/") ? target : link.deletingLastPathComponent().appendingPathComponent(target).path
        if !fm.fileExists(atPath: resolved) { try? fm.removeItem(at: link) }
    }

    private static func zip(directory: URL, to dest: URL) throws {
        let fm = FileManager.default
        // Running apps can clear SideHub's tmp folder, so make sure it is there before writing into it.
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: dest)
        var coordError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: directory, options: .forUploading, error: &coordError) { zipped in
            do { try fm.copyItem(at: zipped, to: dest) } catch { copyError = error }
        }
        if let e = coordError ?? (copyError as NSError?) { throw BackupError.zipFailed(e.localizedDescription) }
    }

    @MainActor static func share(_ url: URL) {
        guard let root = UIApplication.shared.connectedScenes
            .compactMap({ ($0 as? UIWindowScene)?.keyWindow?.rootViewController }).first else { return }
        var top = root
        while let presented = top.presentedViewController { top = presented }
        let vc = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        // The zip is a temporary copy; remove it once the share sheet is done with it.
        vc.completionWithItemsHandler = { _, _, _, _ in try? FileManager.default.removeItem(at: url) }
        vc.popoverPresentationController?.sourceView = top.view
        vc.popoverPresentationController?.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
        top.present(vc, animated: true)
    }
}
