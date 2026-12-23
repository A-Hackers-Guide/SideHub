//
//  SideHubAppOptionsView.swift
//  SideHub
//
//  Per-app options, opened by long-pressing an app ▸ Options.
//

import SwiftUI
import UniformTypeIdentifiers
import SideHubJIT

struct SideHubAppOptionsView: View {
    @ObservedObject var model: LCAppModel
    var onDeleted: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    private enum Picking { case script, restore }
    @State private var picking: Picking?
    @State private var showingPicker = false
    @State private var confirmDelete = false
    @State private var message: String?

    var body: some View {
        NavigationView {
            Form {
                Section {
                    HStack(spacing: 14) {
                        Image(uiImage: model.appInfo.iconIsDarkIcon(scheme == .dark))
                            .resizable().frame(width: 56, height: 56)
                            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.appInfo.displayName() ?? "").font(.headline)
                            Text("\(model.appInfo.bundleIdentifier() ?? "") · \(model.appInfo.version() ?? "")")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }

                Section {
                    Toggle(isOn: $model.uiIsJITNeeded) { Label("Launch with JIT", systemImage: "bolt.fill") }
                    LabeledContent("JIT script", value: scriptDescription)
                    Button { picking = .script; showingPicker = true } label: { Label("Use Custom Script…", systemImage: "doc.text") }
                    if model.jitLaunchScriptJs != nil {
                        Button("Use Automatic Script") { model.jitLaunchScriptJs = nil; log("JIT script set to automatic") }
                    }
                } header: {
                    Text("JIT")
                } footer: {
                    Text(SideHubJIT.deviceNeedsJITScripts
                         ? "This iPhone only gives JIT to apps that come with a JIT script. SideHub picks the right one automatically for known apps."
                         : "Apps that need JIT (emulators, etc.) run faster or only work with it on.")
                }

                Section {
                    Button { backUp() } label: { Label("Back Up Saves", systemImage: "externaldrive.badge.plus") }
                    Button { picking = .restore; showingPicker = true } label: { Label("Restore Saves…", systemImage: "externaldrive.badge.timemachine") }
                    Button {
                        UIPasteboard.general.string = SideHubAppGrid.launchURL(for: model)
                        message = "Link copied. In Shortcuts, make a shortcut that opens it and add it to your Home Screen."
                    } label: { Label("Copy Home Screen Link", systemImage: "plus.app") }
                } header: {
                    Text("Saves & shortcuts")
                }

                Section {
                    Toggle("Fix file picker (iCloud Drive)", isOn: $model.uiFixFilePickerNew)
                    Toggle("Fix local notifications", isOn: $model.uiFixLocalNotification)
                    Toggle("Fix background tasks", isOn: $model.uiFixBackgroundTaskIdentifiers)
                    Toggle("Pretend to be built for this iOS", isOn: $model.uiSpoofSDKVersion)
                    Picker("Orientation", selection: $model.uiOrientationLock) {
                        Text("Automatic").tag(LCOrientationLock.Disabled)
                        Text("Portrait").tag(LCOrientationLock.Portrait)
                        Text("Landscape").tag(LCOrientationLock.Landscape)
                    }
                } header: {
                    Text("Compatibility")
                } footer: {
                    Text("Turn these on only if the app has trouble picking files, showing notifications, running in the background or opening at all.")
                }

                Section {
                    Button("Delete App", role: .destructive) { confirmDelete = true }
                }

                if let message {
                    Section { Text(message).font(.callout).foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("Options")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .fileImporter(isPresented: $showingPicker,
                          allowedContentTypes: picking == .restore ? [.zip] : [UTType(filenameExtension: "js") ?? .plainText, .plainText]) { result in
                guard case .success(let url) = result else { return }
                if picking == .restore { restore(from: url) } else { useScript(url) }
            }
            .confirmationDialog("Delete \(model.appInfo.displayName() ?? "this app")?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete App, Keep Saves", role: .destructive) { delete(removeSaves: false) }
                Button("Delete App and Saves", role: .destructive) { delete(removeSaves: true) }
            } message: {
                Text("Keeping saves lets you reinstall the app later and pick up where you left off.")
            }
        }
    }

    private var scriptDescription: String {
        if model.jitLaunchScriptJs != nil { return "Custom" }
        if SideHubJIT.bundledScript(forAppNamed: model.appInfo.displayName() ?? "") != nil { return "Automatic" }
        return SideHubJIT.deviceNeedsJITScripts ? "None available" : "Not needed"
    }

    private func log(_ text: String) {
        SideHubLog.log("apps", "\(model.appInfo.displayName() ?? "app"): \(text)")
    }

    private func useScript(_ url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            message = "Couldn't read \(url.lastPathComponent)."
            return
        }
        model.jitLaunchScriptJs = data.base64EncodedString()
        log("Custom JIT script set (\(url.lastPathComponent))")
        message = "Using \(url.lastPathComponent)"
    }

    private func restore(from url: URL) {
        let target = SideHubBackup.target(for: model)
        guard !SideHubBackup.isInUse(target) else {
            message = "Close \(target.name) first (hold three fingers on it), then restore."
            return
        }
        message = "Restoring…"
        Task.detached(priority: .userInitiated) {
            do {
                try SideHubBackup.restore(backup: url, into: target)
                await MainActor.run { log("Saves restored"); message = "Saves restored." }
            } catch {
                await MainActor.run { log("Restore failed: \(error.localizedDescription)"); message = error.localizedDescription }
            }
        }
    }

    private func backUp() {
        message = "Backing up…"
        let target = SideHubBackup.target(for: model)
        Task.detached(priority: .userInitiated) {
            do {
                let url = try SideHubBackup.makeBackup(target)
                await MainActor.run { log("Saves backed up"); message = nil; SideHubBackup.share(url) }
            } catch {
                await MainActor.run { log("Backup failed: \(error.localizedDescription)"); message = error.localizedDescription }
            }
        }
    }

    private func delete(removeSaves: Bool) {
        let appInfo = model.appInfo
        do {
            guard let bundlePath = appInfo.bundlePath() else { throw CocoaError(.fileNoSuchFile) }
            try FileManager.default.removeItem(atPath: bundlePath)
            if removeSaves {
                for container in appInfo.containers {
                    let folder = container.folderName
                    try? FileManager.default.removeItem(at: LCPath.dataPath.appendingPathComponent(folder))
                    LCUtils.removeAppKeychain(dataUUID: folder)
                    DataManager.shared.model.appDataFolderNames.removeAll { $0 == folder }
                }
            }
            log(removeSaves ? "Deleted with saves" : "Deleted, saves kept")
            DataManager.shared.model.apps.removeAll { $0 == model }
            DataManager.shared.model.hiddenApps.removeAll { $0 == model }
            onDeleted()
            dismiss()
        } catch {
            log("Delete failed: \(error.localizedDescription)")
            message = error.localizedDescription
        }
    }
}
