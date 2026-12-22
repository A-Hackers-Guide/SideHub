//
//  SideHubLibraryView.swift
//  SideHub
//
//  The Apps tab's library: a "Continue Playing" card, carousels (Recently Played, Most Played,
//  JIT, Recently Added) and the full grid underneath.
//

import SwiftUI
import SideHubJIT

struct SideHubLibraryView: View {
    let apps: [LCAppModel]
    var onLaunch: (LCAppModel) async -> Void
    var onSettings: (LCAppModel) -> Void
    var onError: (String) -> Void

    @AppStorage("SHShowCarousels") private var showCarousels = true
    @State private var statsTick = 0

    private var recent: [LCAppModel] {
        apps.filter { $0.appInfo.lastLaunched != nil }
            .sorted { $0.appInfo.lastLaunched! > $1.appInfo.lastLaunched! }
    }

    private var mostPlayed: [LCAppModel] {
        _ = statsTick
        return apps.map { ($0, SideHubPlayStats.seconds(for: $0)) }
            .filter { $0.1 >= 60 }
            .sorted { $0.1 > $1.1 }
            .map(\.0)
    }

    private var newest: [LCAppModel] {
        apps.sorted { ($0.appInfo.installationDate ?? .distantPast) > ($1.appInfo.installationDate ?? .distantPast) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            if showCarousels && apps.count > 1 {
                if let hero = recent.first ?? apps.first {
                    SideHubHeroCard(app: hero, tick: statsTick, onLaunch: onLaunch, onSettings: onSettings,
                                    onSurprise: surprise)
                }
                carousel("Recently Played", "clock.arrow.circlepath", Array(recent.dropFirst().prefix(12))) { app in
                    app.appInfo.lastLaunched.map { $0.formatted(.relative(presentation: .named)) }
                }
                carousel("Most Played", "flame.fill", Array(mostPlayed.prefix(12))) { app in
                    SideHubPlayStats.format(SideHubPlayStats.seconds(for: app))
                }
                carousel("JIT Apps", "bolt.fill", apps.filter(\.uiIsJITNeeded)) { _ in "JIT" }
                if apps.count > 3 {
                    carousel("Recently Added", "sparkles", Array(newest.prefix(8))) { app in
                        app.appInfo.installationDate.map { $0.formatted(date: .abbreviated, time: .omitted) }
                    }
                }
                HStack {
                    Label("All Apps", systemImage: "square.grid.2x2.fill").font(.title3.bold())
                    Spacer()
                    Text("\(apps.count)").foregroundStyle(.secondary)
                }
            }
            SideHubAppGrid(apps: apps, onLaunch: onLaunch, onSettings: onSettings, onError: onError)
        }
        .onReceive(NotificationCenter.default.publisher(for: .sideHubPlayStatsChanged)) { _ in statsTick += 1 }
    }

    @ViewBuilder
    private func carousel(_ title: String, _ symbol: String, _ list: [LCAppModel],
                          caption: @escaping (LCAppModel) -> String?) -> some View {
        if !list.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Label(title, systemImage: symbol).font(.title3.bold())
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 14) {
                        ForEach(list, id: \.self) { app in
                            SideHubCarouselTile(model: app, caption: caption(app))
                                .onTapGesture { Task { await onLaunch(app) } }
                                .contextMenu {
                                    Button { Task { await onLaunch(app) } } label: { Label("Open", systemImage: "play.fill") }
                                    Button { onSettings(app) } label: { Label("Options", systemImage: "slider.horizontal.3") }
                                }
                        }
                    }
                    .padding(.horizontal, 2)
                    .padding(.bottom, 4)
                }
            }
        }
    }

    private func surprise() {
        guard let app = apps.randomElement() else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        SideHubLog.log("apps", "Surprise pick: \(app.appInfo.displayName() ?? "app")")
        Task { await onLaunch(app) }
    }
}

private struct SideHubHeroCard: View {
    @ObservedObject var app: LCAppModel
    let tick: Int
    var onLaunch: (LCAppModel) async -> Void
    var onSettings: (LCAppModel) -> Void
    var onSurprise: () -> Void

    var body: some View {
        let icon = app.appInfo.iconIsDarkIcon(false) ?? UIImage()
        let played = SideHubPlayStats.seconds(for: app)
        ZStack(alignment: .bottomLeading) {
            Image(uiImage: icon)
                .resizable()
                .scaledToFill()
                .frame(height: 190)
                .blur(radius: 40)
                .saturation(1.6)
                .overlay(LinearGradient(colors: [.black.opacity(0.05), .black.opacity(0.65)], startPoint: .top, endPoint: .bottom))
                .clipped()

            HStack(alignment: .bottom, spacing: 14) {
                Image(uiImage: icon)
                    .resizable()
                    .frame(width: 84, height: 84)
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
                VStack(alignment: .leading, spacing: 4) {
                    Text(app.appInfo.lastLaunched == nil ? "START PLAYING" : "CONTINUE PLAYING")
                        .font(.caption2.weight(.heavy))
                        .foregroundStyle(.white.opacity(0.75))
                    Text(app.appInfo.displayName() ?? "App")
                        .font(.title2.bold())
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    HStack(spacing: 8) {
                        if played >= 60 { Label(SideHubPlayStats.format(played), systemImage: "hourglass") }
                        if app.uiIsJITNeeded { Label("JIT", systemImage: "bolt.fill") }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
                }
                Spacer(minLength: 0)
            }
            .padding(16)

            VStack {
                HStack {
                    Spacer()
                    Button(action: onSurprise) {
                        Image(systemName: "dice.fill")
                            .font(.headline)
                            .foregroundStyle(.white)
                            .padding(10)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .accessibilityLabel("Surprise me")
                }
                Spacer()
                HStack {
                    Spacer()
                    Button { Task { await onLaunch(app) } } label: {
                        Label("Play", systemImage: "play.fill")
                            .font(.headline)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                            .background(.white, in: Capsule())
                            .foregroundStyle(.black)
                    }
                }
            }
            .padding(14)
        }
        .frame(height: 190)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .contextMenu {
            Button { onSettings(app) } label: { Label("Options", systemImage: "slider.horizontal.3") }
        }
        .opacity(app.isAppRunning ? 0.7 : 1)
    }
}

private struct SideHubCarouselTile: View {
    @ObservedObject var model: LCAppModel
    let caption: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(uiImage: model.appInfo.iconIsDarkIcon(false))
                .resizable()
                .frame(width: 92, height: 92)
                .clipShape(RoundedRectangle(cornerRadius: 21, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 21, style: .continuous).stroke(.black.opacity(0.08)))
                .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
                .opacity(model.isAppRunning ? 0.5 : 1)
            Text(model.appInfo.displayName() ?? "App")
                .font(.footnote.weight(.semibold))
                .lineLimit(1)
            if let caption {
                Text(caption).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(width: 92, alignment: .leading)
        .contentShape(Rectangle())
    }
}

// MARK: - Stats tab

struct SideHubStatsView: View {
    @EnvironmentObject private var sharedModel: SharedModel
    @ObservedObject private var status = SideHubStatus.shared
    @State private var tick = 0

    private var rows: [(app: LCAppModel, seconds: Double, launches: Int)] {
        _ = tick
        return sharedModel.apps
            .map { ($0, SideHubPlayStats.seconds(for: $0), SideHubPlayStats.launches(for: $0)) }
            .sorted { $0.1 > $1.1 }
    }

    var body: some View {
        NavigationView {
            List {
                let data = rows
                let total = data.map(\.seconds).reduce(0, +)
                let top = data.first?.seconds ?? 0
                Section {
                    HStack(spacing: 12) {
                        stat("Played", SideHubPlayStats.format(total), "hourglass", .orange)
                        stat("Launches", "\(data.map(\.launches).reduce(0, +))", "play.fill", .blue)
                        stat("Apps", "\(data.count)", "square.grid.2x2.fill", .purple)
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
                Section {
                    HStack(spacing: 12) {
                        stat("Signed", status.expiry.map { daysLeft($0) } ?? "—", "signature",
                             status.expiryIsUrgent ? .red : .green)
                        stat("JIT", status.jit.isReady ? "Ready" : "Off", "bolt.fill", status.jit.isReady ? .green : .gray)
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
                Section("Play Time") {
                    if total < 60 {
                        Text("Play something and your stats show up here.").foregroundStyle(.secondary)
                    }
                    ForEach(data.filter { $0.seconds >= 60 }, id: \.app) { row in
                        HStack(spacing: 12) {
                            Image(uiImage: row.app.appInfo.iconIsDarkIcon(false))
                                .resizable()
                                .frame(width: 36, height: 36)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(row.app.appInfo.displayName() ?? "App").font(.subheadline.weight(.semibold))
                                    Spacer()
                                    Text(SideHubPlayStats.format(row.seconds)).font(.subheadline.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                GeometryReader { geo in
                                    Capsule().fill(Color.accentColor.gradient)
                                        .frame(width: max(6, geo.size.width * row.seconds / max(top, 1)))
                                }
                                .frame(height: 6)
                                Text("\(row.launches) launch\(row.launches == 1 ? "" : "es")")
                                    .font(.caption2).foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .navigationTitle("Stats")
            .onReceive(NotificationCenter.default.publisher(for: .sideHubPlayStatsChanged)) { _ in tick += 1 }
            .refreshable { tick += 1 }
        }
        .navigationViewStyle(.stack)
    }

    private func daysLeft(_ date: Date) -> String {
        let days = date.timeIntervalSinceNow / 86400
        if days <= 0 { return "Expired" }
        return days < 1 ? "<1 day" : "\(Int(days))d"
    }

    private func stat(_ title: String, _ value: String, _ symbol: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: symbol).foregroundStyle(color).font(.headline)
            Text(value).font(.title2.bold()).lineLimit(1).minimumScaleFactor(0.6)
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
    }
}
