//
//  HelperWindow.swift
//  SideHub Helper — a small window with everything the menu bar icon has, for when the menu bar is full.
//

import AppKit
import SwiftUI

@MainActor
enum HelperWindow {
    private static var window: NSWindow?

    static func show() {
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: HelperWindowView(model: .shared)))
            w.title = "SideHub Helper"
            w.styleMask = [.titled, .closable, .miniaturizable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        // to the front, above whatever you're working in
        NSApp.unhide(nil)
        if #available(macOS 14.0, *) { NSApp.activate() } else { NSApp.activate(ignoringOtherApps: true) }
        window?.deminiaturize(nil)
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
    }
}

struct HelperWindowView: View {
    @ObservedObject var model: HelperModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: model.hubInstalled ? "iphone.gen3.badge.checkmark" : "iphone.gen3")
                    .font(.system(size: 30))
                    .foregroundStyle(model.hubInstalled ? .green : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.phone.map { "\($0.name)" } ?? "No iPhone connected").font(.headline)
                    if let phone = model.phone { Text(phone.connectionText).font(.subheadline).foregroundStyle(.secondary) }
                }
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 6) {
                    if model.hubInstalled {
                        row("Signed", model.expiryText)
                        if let s = model.status {
                            row("JIT", s.jitReady ? "ready" : "not connected")
                            row("Apple ID", s.certificateReady ? "signed in" : "not signed in yet")
                        }
                    } else {
                        Text(model.phone == nil ? "Connect your iPhone (same Wi-Fi, or a cable)." : "SideHub isn't on this iPhone yet.")
                            .foregroundStyle(.secondary)
                    }
                    if let busy = model.busy {
                        HStack(spacing: 8) { ProgressView().controlSize(.small); Text(busy) }
                    }
                    Text(model.lastMessage).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }

            HStack {
                Button(model.hubInstalled ? "Reinstall Now" : "Install SideHub") { Task { await model.reinstall() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.busy != nil || model.phone == nil)
                Button("Check Now") { Task { await model.tick() } }
                    .disabled(model.busy != nil)
                Button("Send Certificate") { model.sendSigningCertificate() }
                    .disabled(model.busy != nil || !model.hubInstalled)
            }

            VStack(alignment: .leading, spacing: 4) {
                Toggle("Reinstall automatically before it expires", isOn: $model.autoReinstall)
                Toggle("Open at login", isOn: Binding(get: { model.openAtLogin }, set: { model.setOpenAtLogin($0) }))
                Toggle("Show in Dock (click it to open this window)", isOn: $model.showInDock)
            }

            HStack {
                Button("Show Log") { model.openLog() }
                Button("Open Project in Xcode") { model.openProject() }.disabled(!model.projectFound)
                Button("Choose Folder…") { model.chooseProjectFolder() }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
            .controlSize(.small)

            Text("Can't see the iPhone icon in the menu bar? macOS hides icons when the menu bar is full. Click SideHub Helper in the Dock, or double-click it in Applications, to open this window.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(width: 440)
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary).frame(width: 70, alignment: .leading)
            Text(value)
        }
    }
}
