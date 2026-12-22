//
//  SideHubLogView.swift
//  SideHub
//

import Combine
import SwiftUI
import SideHubJIT

struct SideHubLogView: View {
    @State private var text = ""
    @State private var confirmClear = false

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(text.isEmpty ? "The log is empty." : text)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(text.isEmpty ? .secondary : .primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                Color.clear.frame(height: 1).id("end")
            }
            .onAppear {
                load { proxy.scrollTo("end") }
            }
            .onReceive(NotificationCenter.default.publisher(for: SideHubLog.didChange)
                        .debounce(for: .milliseconds(500), scheduler: RunLoop.main)) { _ in
                load { proxy.scrollTo("end") }
            }
        }
        .navigationTitle("Log")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                ShareLink(item: SideHubLog.fileURL) { Image(systemName: "square.and.arrow.up") }
                    .disabled(text.isEmpty)
                Button(role: .destructive) { confirmClear = true } label: { Image(systemName: "trash") }
                    .disabled(text.isEmpty)
            }
        }
        .confirmationDialog("Clear the log?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear Log", role: .destructive) { SideHubLog.clear(); load() }
        }
    }

    /// Reads off the main thread and shows only the newest part, so a long log never stalls the UI.
    private func load(then done: (() -> Void)? = nil) {
        DispatchQueue.global(qos: .userInitiated).async {
            let full = SideHubLog.read()
            let tail = full.count > 150_000 ? "…older lines are in the shared file…\n" + full.suffix(150_000) : full
            DispatchQueue.main.async {
                text = String(tail)
                done?()
            }
        }
    }
}
