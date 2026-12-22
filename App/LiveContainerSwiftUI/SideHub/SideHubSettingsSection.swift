//
//  SideHubSettingsSection.swift
//  SideHub
//

import SwiftUI
import SideHubJIT

struct SideHubSettingsSection: View {
    @ObservedObject private var status = SideHubStatus.shared
    @AppStorage("SHSimpleGrid") private var simpleGrid = true
    @AppStorage("SHJITByDefault") private var jitByDefault = true
    @State private var showSetup = false
    @State private var working = false
    @State private var errorText: String?

    var body: some View {
        Section {
            Button { showSetup = true } label: { Label("SideHub Setup", systemImage: "checklist") }
            Toggle(isOn: $simpleGrid) { Label("Simple app grid", systemImage: "square.grid.3x3") }
            Toggle(isOn: $jitByDefault) { Label("New apps launch with JIT", systemImage: "bolt.fill") }
            LabeledContent("Signing", value: status.expiryText)
            LabeledContent("JIT", value: status.jit.title)
            Button {
                working = true
                Task.detached {
                    let result = Result { try SideHubBackup.makeFullBackup() }
                    await MainActor.run {
                        working = false
                        switch result {
                        case .success(let url): SideHubBackup.share(url)
                        case .failure(let e): errorText = e.localizedDescription
                        }
                    }
                }
            } label: {
                HStack {
                    Label("Back up everything", systemImage: "externaldrive.fill.badge.plus")
                    if working { Spacer(); ProgressView() }
                }
            }
            .disabled(working)
            if let errorText { Text(errorText).font(.caption).foregroundStyle(.red) }
        } header: {
            Text("SideHub")
        } footer: {
            Text("Apps, their code and their saves live in SideHub's own folder on this iPhone. Built-in JIT uses StikDebug's engine; on iOS 26+ newer iPhones only apps that support StikDebug's JIT scripts can get JIT.")
        }
        .fullScreenCover(isPresented: $showSetup) { SideHubSetupView() }
    }
}
