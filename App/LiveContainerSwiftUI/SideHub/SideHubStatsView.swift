//
//  SideHubLibraryView.swift
//  SideHub
//
//  The Stats tab: play time and launches per app.
//

import SwiftUI
import SideHubJIT

// MARK: - Stats tab

struct SideHubStatsView: View {
    @EnvironmentObject private var sharedModel: SharedModel
    @Environment(\.colorScheme) private var colorScheme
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
                Section("Play Time") {
                    if total < 60 {
                        Text("Play something and your stats show up here.").foregroundStyle(.secondary)
                    }
                    ForEach(data.filter { $0.seconds >= 60 }, id: \.app) { row in
                        HStack(spacing: 12) {
                            Image(uiImage: row.app.appInfo.iconIsDarkIcon(colorScheme == .dark))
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
