//
//  SideHubHome.swift
//  SideHub
//
//  The simple home screen: a status card and a grid of apps. Tap to launch (with JIT when
//  it's on for that app); long-press for options.
//

import SwiftUI
import UniformTypeIdentifiers
import SideHubJIT

struct SideHubStatusCard: View {
    @ObservedObject var status = SideHubStatus.shared
    @ObservedObject var account = SideHubAccount.shared
    var openSettings: () -> Void
    @State private var signingIn = false

    @ViewBuilder private var pills: some View {
        pill(icon: "signature", text: status.expiryText,
             color: status.expiry == nil ? .secondary : (status.expiryIsUrgent ? .orange : .green))
        pill(icon: status.jit.isReady ? "bolt.fill" : "bolt.slash", text: status.jit.title,
             color: status.jit.isReady ? .green : (status.jit == .noPairingFile ? .secondary : .orange))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Side by side when they fit, stacked on small screens or with large text.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { pills }
                VStack(alignment: .leading, spacing: 8) { pills }
            }
            HStack(spacing: 10) {
                Button {
                    if account.isSignedIn {
                        Task { await SideHubRefresh.refreshIfNeeded(force: true, interactive: true) }
                    } else {
                        signingIn = true
                    }
                } label: {
                    HStack(spacing: 6) {
                        if account.stage.isWorking { ProgressView().tint(.white) }
                        else { Image(systemName: account.isSignedIn ? "arrow.clockwise" : "person.crop.circle.badge.plus") }
                        Text(account.isSignedIn ? "Refresh" : "Sign In")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(account.stage.isWorking)

                Button {
                    SideHubLog.log("jit", "Reconnect requested")
                    SideHubJIT.connect(reconnect: true)
                    status.refresh()
                } label: {
                    Label(status.jit.isConnecting ? "Connecting…" : "Reconnect", systemImage: "antenna.radiowaves.left.and.right")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(status.jit.isConnecting)
                .disabled(!SideHubJIT.hasPairingFile)

            }
            switch account.stage {
            case .working, .failed: SideHubStageText(stage: account.stage)
            default: EmptyView()
            }
            if let result = status.lastJITResult {
                Text(result).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color(.secondarySystemBackground)))
        .sheet(isPresented: $signingIn) {
            NavigationView {
                SideHubSignInView()
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { signingIn = false } } }
            }
            .sideHubTwoFactorSheet()
        }
    }

    private func pill(icon: String, text: String, color: Color) -> some View {
        Label(text, systemImage: icon)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(color)
            .lineLimit(1)
            .padding(.vertical, 6)
            .padding(.horizontal, 10)
            .background(Capsule().fill(color.opacity(0.12)))
    }
}

struct SideHubAppGrid: View {
    let apps: [LCAppModel]
    var onLaunch: (LCAppModel) async -> Void
    var onSettings: (LCAppModel) -> Void
    var onError: (String) -> Void

    @State private var restoreTarget: LCAppModel?
    @State private var pickingRestore = false

    private let columns = [GridItem(.adaptive(minimum: 78, maximum: 100), spacing: 18)]

    var body: some View {
        LazyVGrid(columns: columns, spacing: 22) {
            ForEach(apps, id: \.self) { app in
                Button { Task { await onLaunch(app) } } label: { SideHubAppTile(model: app) }
                    .buttonStyle(SideHubTileButtonStyle())
                    .contextMenu { menu(for: app) }
            }
        }
        .fileImporter(isPresented: $pickingRestore, allowedContentTypes: [.zip]) { result in
            guard case .success(let url) = result, let model = restoreTarget else { return }
            let target = SideHubBackup.target(for: model)
            guard !SideHubBackup.isInUse(target) else {
                onError("Close \(target.name) first (hold three fingers on it), then restore.")
                return
            }
            SideHubLog.log("apps", "\(target.name): restoring saves")
            Task.detached(priority: .userInitiated) {
                do {
                    try SideHubBackup.restore(backup: url, into: target)
                    SideHubLog.log("apps", "\(target.name): saves restored")
                    await MainActor.run { onError("Saves restored for \(target.name).") }
                } catch {
                    SideHubLog.log("apps", "\(target.name): restore failed: \(error.localizedDescription)")
                    await MainActor.run { onError(error.localizedDescription) }
                }
            }
        }
    }

    @ViewBuilder
    private func menu(for app: LCAppModel) -> some View {
        Button { Task { await onLaunch(app) } } label: { Label("Open", systemImage: "play.fill") }
        Toggle(isOn: Binding(get: { app.uiIsJITNeeded }, set: { app.uiIsJITNeeded = $0 })) {
            Label("Launch with JIT", systemImage: "bolt.fill")
        }
        Button {
            SideHubHomeScreenIcon.add(app)
        } label: { Label("Add to Home Screen", systemImage: "plus.app") }
        Button {
            UIPasteboard.general.string = SideHubAppGrid.launchURL(for: app)
        } label: { Label("Copy Link", systemImage: "link") }
        Divider()
        Button {
            let target = SideHubBackup.target(for: app)
            Task.detached(priority: .userInitiated) {
                do {
                    let url = try SideHubBackup.makeBackup(target)
                    await MainActor.run { SideHubBackup.share(url) }
                } catch { await MainActor.run { onError(error.localizedDescription) } }
            }
        } label: { Label("Back up saves", systemImage: "externaldrive.badge.plus") }
        Button {
            restoreTarget = app
            pickingRestore = true
        } label: { Label("Restore saves…", systemImage: "externaldrive.badge.timemachine") }
        Divider()
        Button { onSettings(app) } label: { Label("Options", systemImage: "slider.horizontal.3") }
    }

    /// Opening this URL (e.g. from a Shortcuts "Open URL" home-screen icon) launches the app through
    /// SideHub, so per-app JIT applies on every launch.
    static func launchURL(for app: LCAppModel) -> String {
        var c = URLComponents()
        c.scheme = "sidehub"
        c.host = "livecontainer-launch"
        var items = [URLQueryItem(name: "bundle-name", value: app.appInfo.relativeBundlePath ?? "")]
        if let folder = app.uiSelectedContainer?.folderName { items.append(URLQueryItem(name: "container-folder-name", value: folder)) }
        c.queryItems = items
        return c.url?.absoluteString ?? ""
    }
}

private struct SideHubAppTile: View {
    @ObservedObject var model: LCAppModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 6) {
            ZStack(alignment: .topTrailing) {
                SideHubAppIcon(model: model, size: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous).stroke(.black.opacity(0.08)))
                    .shadow(color: .black.opacity(0.12), radius: 3, y: 2)
                    .opacity(model.isAppRunning || model.isSigningInProgress ? 0.5 : 1)
                if model.uiIsJITNeeded {
                    Image(systemName: "bolt.circle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color.orange)
                        .font(.system(size: 18))
                        .offset(x: 6, y: -6)
                }
                if model.isSigningInProgress {
                    ProgressView(value: model.signProgress)
                        .progressViewStyle(.circular)
                        .frame(width: 64, height: 64)
                }
            }
            Text(model.appInfo.displayName())
                .font(.caption)
                .lineLimit(1)
                .frame(maxWidth: 84)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(model.appInfo.displayName() ?? "App")
        .accessibilityHint(model.uiIsJITNeeded ? "Opens with JIT. Touch and hold for options." : "Touch and hold for options.")
    }
}

/// Shrinks a tile slightly while pressed, like the Home Screen.
struct SideHubTileButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// An app's icon, or a coloured tile with its first letter when the app ships without one.
struct SideHubAppIcon: View {
    @ObservedObject var model: LCAppModel
    var size: CGFloat
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Group {
            if Self.hasIcon(model.appInfo.bundlePath()) {
                Image(uiImage: model.appInfo.iconIsDarkIcon(scheme == .dark))
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                let name = model.appInfo.displayName() ?? "?"
                ZStack {
                    LinearGradient(colors: [Self.color(for: name), Self.color(for: name).opacity(0.7)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    Text(String(name.prefix(1)).uppercased())
                        .font(.system(size: size * 0.45, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: size, height: size)
    }

    private static var iconCache: [String: Bool] = [:]

    static func hasIcon(_ bundlePath: String?) -> Bool {
        guard let bundlePath else { return false }
        if let known = iconCache[bundlePath] { return known }
        let info = NSDictionary(contentsOfFile: (bundlePath as NSString).appendingPathComponent("Info.plist")) as? [String: Any] ?? [:]
        var has = info["CFBundleIcons"] != nil || info["CFBundleIconFiles"] != nil || info["CFBundleIconFile"] != nil
            || info["CFBundleIcons~ipad"] != nil
        if !has, let files = try? FileManager.default.contentsOfDirectory(atPath: bundlePath) {
            has = files.contains { ($0.hasPrefix("AppIcon") || $0.hasPrefix("Icon")) && $0.lowercased().hasSuffix(".png") }
        }
        iconCache[bundlePath] = has
        return has
    }

    static func color(for name: String) -> Color {
        let palette: [Color] = [.blue, .purple, .pink, .orange, .teal, .indigo, .green, .red]
        let sum = name.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }
        return palette[abs(sum) % palette.count]
    }
}
