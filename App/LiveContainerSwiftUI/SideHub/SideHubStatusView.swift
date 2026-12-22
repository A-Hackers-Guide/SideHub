//
//  SideHubStatusView.swift
//  SideHub
//
//  The Status tab: signing, JIT connection, Refresh and Reconnect, all in one place.
//

import AppIntents
import SwiftUI
import SideHubJIT

struct SideHubStatusView: View {
    @EnvironmentObject private var sharedModel: SharedModel
    @ObservedObject private var status = SideHubStatus.shared
    @ObservedObject private var account = SideHubAccount.shared

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 16) {
                    SideHubStatusCard(openSettings: { sharedModel.selectedTab = .settings })

                    HStack(spacing: 12) {
                        tile("Signed", signedValue, "signature",
                             status.expiry == nil ? .gray : (status.expiryIsUrgent ? .orange : .green))
                        tile("JIT", status.jit.isReady ? "Ready" : (status.jit.isConnecting ? "Connecting" : "Off"),
                             "bolt.fill", status.jit.isReady ? .green : .gray)
                    }
                    HStack(spacing: 12) {
                        tile("Account", account.isSignedIn ? "Signed in" : "Signed out", "person.crop.circle.fill",
                             account.isSignedIn ? .blue : .gray)
                        tile("Apps", "\(sharedModel.apps.count)", "square.grid.2x2.fill", .purple)
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Label("Siri", systemImage: "mic.fill").font(.headline)
                        Text("Say \u{201C}Hey Siri, refresh my apps in SideHub\u{201D} and SideHub re-signs everything.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text("Want just \u{201C}Refresh my apps\u{201D}? In Shortcuts, add SideHub's Refresh My Apps action to a new shortcut and name it Refresh my apps.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        ShortcutsLink()
                            .shortcutsLinkStyle(.automaticOutline)
                            .frame(maxWidth: .infinity)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(.secondarySystemBackground)))

                    if let expiry = status.expiry {
                        Label("Apps stay signed until \(expiry.formatted(date: .abbreviated, time: .shortened)).",
                              systemImage: "calendar")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding()
            }
            .navigationTitle("Status")
            .refreshable { status.refresh() }
            .onAppear { status.refresh() }
        }
        .navigationViewStyle(.stack)
    }

    private var signedValue: String {
        guard let expiry = status.expiry else { return "—" }
        let days = expiry.timeIntervalSinceNow / 86_400
        if days <= 0 { return "Expired" }
        return days < 1 ? "<1 day" : "\(Int(days)) days"
    }

    private func tile(_ title: String, _ value: String, _ symbol: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: symbol).foregroundStyle(color).font(.headline)
            Text(value).font(.title3.bold()).lineLimit(1).minimumScaleFactor(0.6)
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(.secondarySystemBackground)))
    }
}
