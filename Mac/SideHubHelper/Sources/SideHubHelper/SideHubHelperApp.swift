//
//  SideHubHelperApp.swift
//  SideHub Helper — menu bar companion for SideHub on your iPhone.
//

import SwiftUI

/// Starts the helper's work as soon as it opens, even if macOS hides the menu bar icon
final class HelperAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // opened by you (not at login): show the window, in case the menu bar has no room for the icon
        let event = NSAppleEventManager.shared().currentAppleEvent
        let atLogin = event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        Task { @MainActor in
            HelperModel.shared.applyDock()
            HelperModel.shared.start()
            if !atLogin { HelperWindow.show() }
        }
    }

    /// double-clicking the app while it's running opens the window
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        Task { @MainActor in HelperWindow.show() }
        return true
    }
}

@main
struct SideHubHelperApp: App {
    @NSApplicationDelegateAdaptor(HelperAppDelegate.self) private var delegate
    @StateObject private var model = HelperModel.shared

    var body: some Scene {
        MenuBarExtra {
            HelperMenu(model: model)
        } label: {
            Image(systemName: model.busy != nil ? "arrow.triangle.2.circlepath" :
                    (model.hubInstalled ? "iphone.gen3.badge.checkmark" : "iphone.gen3"))
                .task { model.start() }
        }
    }
}

struct HelperMenu: View {
    @ObservedObject var model: HelperModel

    var body: some View {
        if let phone = model.phone {
            Text("\(phone.name) · \(phone.connectionText)")
        } else {
            Text("No iPhone connected")
        }
        if model.hubInstalled {
            Text(model.expiryText)
            if let s = model.status {
                Text(s.jitReady ? "JIT: ready" : "JIT: not connected")
                if !s.certificateReady { Text("Apple ID: not signed in yet") }
            }
        }
        if let busy = model.busy { Text(busy) }
        Text(model.lastMessage)

        Divider()
        Button("Open Window…") { HelperWindow.show() }
        Button("Check Now") { Task { await model.tick() } }
            .keyboardShortcut("r")
            .disabled(model.busy != nil)
        Button("Send Signing Certificate to iPhone") { model.sendSigningCertificate() }
            .disabled(model.busy != nil || !model.hubInstalled)
        Button(model.hubInstalled ? "Reinstall SideHub Now (keeps apps & saves)" : "Install SideHub on iPhone") {
            Task { await model.reinstall() }
        }
        .disabled(model.busy != nil || model.phone == nil)

        Divider()
        Toggle("Auto-reinstall Before Expiry", isOn: $model.autoReinstall)
        Toggle("Show in Dock", isOn: $model.showInDock)
        Toggle("Open at Login", isOn: Binding(get: { model.openAtLogin }, set: { model.setOpenAtLogin($0) }))
        Button("Open SideHub Project in Xcode") { model.openProject() }
            .disabled(!model.projectFound)
        Button(model.projectFound ? "Choose SideHub Folder…" : "Choose SideHub Folder… (not found)") { model.chooseProjectFolder() }
        Button("Show Log") { model.openLog() }
        Divider()
        Button("Quit SideHub Helper") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
