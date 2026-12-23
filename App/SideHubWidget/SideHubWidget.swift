//
//  SideHubWidget.swift
//  SideHub's Home Screen and Lock Screen widgets.
//
//  Each widget runs one of the user's JavaScript widgets (made in SideHub's Widgets tab) and,
//  when tapped, opens the app chosen for it inside SideHub, with JIT.
//

import AppIntents
import SwiftUI
import WidgetKit

// MARK: - Choosing which widget to show

struct SHWidgetEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "SideHub Widget"
    static var defaultQuery = SHWidgetQuery()

    var id: String
    var name: String
    var appName: String?

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: appName.map { "Opens \($0)" } ?? "Opens SideHub")
    }

    init(_ d: SHWidgetDefinition) {
        id = d.id.uuidString
        name = d.name
        appName = d.appName
    }
}

struct SHWidgetQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [SHWidgetEntity] {
        SHWidgetStore.loadWidgets().filter { identifiers.contains($0.id.uuidString) }.map(SHWidgetEntity.init)
    }

    func suggestedEntities() async throws -> [SHWidgetEntity] {
        SHWidgetStore.loadWidgets().map(SHWidgetEntity.init)
    }

    func defaultResult() async -> SHWidgetEntity? {
        SHWidgetStore.loadWidgets().first.map(SHWidgetEntity.init)
    }
}

struct SHChooseWidgetIntent: WidgetConfigurationIntent {
    static var title: LocalizedStringResource = "Choose Widget"
    static var description = IntentDescription("Pick one of the widgets you made in SideHub.")

    @Parameter(title: "Widget")
    var widget: SHWidgetEntity?
}

// MARK: - Timeline

struct SHEntry: TimelineEntry {
    let date: Date
    let rendered: SHRendered
    let family: SHWidgetFamily
}

struct SHProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> SHEntry {
        SHEntry(date: Date(), rendered: Self.message("SideHub", "Your widget", context), family: Self.family(context))
    }

    func snapshot(for configuration: SHChooseWidgetIntent, in context: Context) async -> SHEntry {
        if context.isPreview, configuration.widget == nil, SHWidgetStore.loadWidgets().isEmpty {
            return SHEntry(date: Date(), rendered: Self.message("SideHub", "Make widgets in SideHub's Widgets tab", context),
                           family: Self.family(context))
        }
        return await entry(for: configuration, in: context)
    }

    func timeline(for configuration: SHChooseWidgetIntent, in context: Context) async -> Timeline<SHEntry> {
        let e = await entry(for: configuration, in: context)
        let minutes = max(15, e.rendered.refreshMinutes ?? 15)
        let refresh = e.date.addingTimeInterval(minutes * 60)
        // A clock showing "now" would freeze at the run time: add one entry per minute for the next hour.
        guard e.rendered.error == nil, e.rendered.showsLiveDate(around: e.date) else {
            return Timeline(entries: [e], policy: .after(refresh))
        }
        let firstMinute = Calendar.current.dateInterval(of: .minute, for: e.date)?.end ?? e.date.addingTimeInterval(60)
        let later = (0..<60).map { i -> SHEntry in
            let date = firstMinute.addingTimeInterval(Double(i) * 60)
            return SHEntry(date: date, rendered: e.rendered.shiftingNowDates(from: e.date, to: date), family: e.family)
        }
        return Timeline(entries: [e] + later, policy: .after(min(refresh, later.last?.date ?? refresh)))
    }

    private func entry(for configuration: SHChooseWidgetIntent, in context: Context) async -> SHEntry {
        let family = Self.family(context)
        let widgets = SHWidgetStore.loadWidgets()
        let chosen = configuration.widget.flatMap { c in widgets.first { $0.id.uuidString == c.id } } ?? widgets.first
        guard let chosen else {
            return SHEntry(date: Date(), rendered: Self.message("No widgets yet", "Open SideHub → Widgets to make one", context),
                           family: family)
        }
        let runDate = Date()
        var rendered = await SHWidgetScript.render {
            SHWidgetScript.Context(family: family, widget: chosen, apps: SHWidgetStore.loadApps(),
                                   hub: SHWidgetStore.loadHub(), inWidget: true)
        }
        if rendered.error != nil, let cached = SHWidgetStore.cachedRendered(widget: chosen.id, family: family.rawValue) {
            rendered = cached   // keep showing the last good result if this run failed (e.g. offline)
            rendered.refreshMinutes = 15
        } else if rendered.error == nil {
            SHWidgetStore.cacheRendered(rendered, widget: chosen.id, family: family.rawValue)
        }
        return SHEntry(date: runDate, rendered: rendered, family: family)
    }

    static func family(_ context: Context) -> SHWidgetFamily {
        switch context.family {
        case .systemMedium: return .medium
        case .systemLarge, .systemExtraLarge: return .large
        case .accessoryCircular: return .accessoryCircular
        case .accessoryRectangular: return .accessoryRectangular
        case .accessoryInline: return .accessoryInline
        default: return .small
        }
    }

    static func message(_ title: String, _ body: String, _ context: Context) -> SHRendered {
        var t = SHNode(type: "text"); t.text = title; t.font = SHFont(size: 15, weight: "bold", design: "rounded"); t.color = "white"
        var b = SHNode(type: "text"); b.text = body; b.font = SHFont(size: 12, weight: nil, design: nil); b.color = "#FFFFFFCC"
        var s = SHNode(type: "symbol"); s.symbol = "square.grid.2x2.fill"; s.color = "white"
        s.font = SHFont(size: 22, weight: "semibold", design: nil)
        var root = SHNode(type: "vstack"); root.align = "leading"; root.spacing = 4
        let spacer = SHNode(type: "spacer")
        let accessory = family(context).isAccessory
        root.children = accessory ? [t, b] : [s, spacer, t, b]
        return SHRendered(root: root, background: SHFill(gradient: ["#5E5CE6", "#BF5AF2"], angle: 135), url: nil)
    }
}

// MARK: - View

struct SHWidgetEntryView: View {
    let entry: SHEntry

    var body: some View {
        SHRenderedView(rendered: entry.rendered, family: entry.family)
            .frame(maxWidth: .infinity, maxHeight: .infinity,
                   alignment: entry.family == .accessoryCircular ? .center : .topLeading)
            .widgetURL(entry.rendered.url.flatMap(URL.init(string:)))
            .containerBackground(for: .widget) {
                if entry.family.isAccessory {
                    AccessoryWidgetBackground()
                } else {
                    SHFillView(fill: entry.rendered.background ?? SHFill(color: "#1C1C1E"))
                }
            }
    }
}

struct SideHubScriptWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "SideHubScriptWidget", intent: SHChooseWidgetIntent.self, provider: SHProvider()) { entry in
            SHWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("SideHub Widget")
        .description("Shows a widget you scripted in SideHub. Tap it to launch its app with JIT.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge,
                            .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

@main
struct SideHubWidgetBundle: WidgetBundle {
    var body: some Widget {
        SideHubScriptWidget()
    }
}
