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

    static func containerURL(for model: LCAppModel) -> URL? {
        guard let folder = model.uiSelectedContainer?.folderName else { return nil }
        let base = model.uiIsShared ? LCPath.lcGroupDataPath : LCPath.dataPath
        let url = base.appendingPathComponent(folder, isDirectory: true)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Zips the app's data container into a temporary file named after the app.
    static func makeBackup(for model: LCAppModel) throws -> URL {
        guard let container = containerURL(for: model) else { throw BackupError.noContainer }
        let stamp = Date().formatted(.iso8601.year().month().day())
        let safeName = model.appInfo.displayName().replacingOccurrences(of: "/", with: "-")
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("\(safeName) saves \(stamp).zip")
        try zip(directory: container, to: dest)
        return dest
    }

    /// Zips the whole hub: every app, every save, tweaks and settings.
    static func makeFullBackup() throws -> URL {
        let stamp = Date().formatted(.iso8601.year().month().day())
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("SideHub backup \(stamp).zip")
        try zip(directory: LCPath.docPath, to: dest)
        return dest
    }

    static func restore(backup zipURL: URL, into model: LCAppModel) throws {
        guard let container = containerURL(for: model) else { throw BackupError.noContainer }
        let accessing = zipURL.startAccessingSecurityScopedResource()
        defer { if accessing { zipURL.stopAccessingSecurityScopedResource() } }

        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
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
    static func isInUse(_ model: LCAppModel) -> Bool {
        guard let folder = model.uiSelectedContainer?.folderName ?? model.appInfo.dataUUID else { return false }
        return LCSharedUtils.getContainerUsingLCScheme(withFolderName: folder) != nil
    }

    private static func zip(directory: URL, to dest: URL) throws {
        let fm = FileManager.default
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
        vc.popoverPresentationController?.sourceView = top.view
        vc.popoverPresentationController?.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
        top.present(vc, animated: true)
    }
}
