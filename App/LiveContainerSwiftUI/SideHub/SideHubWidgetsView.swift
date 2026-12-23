//
//  SideHubWidgetsView.swift
//  SideHub
//
//  The Widgets tab: make Home Screen / Lock Screen widgets with JavaScript. Each widget opens
//  an app of your choice with JIT when tapped.
//

import SwiftUI
import UIKit
import WidgetKit
import SideHubJIT

@MainActor
final class SideHubWidgetLibrary: ObservableObject {
    static let shared = SideHubWidgetLibrary()
    @Published var widgets: [SHWidgetDefinition] = []
    /// Every widgets.json write goes through this queue, in order (the app's only writer).
    private static let writeQueue = DispatchQueue(label: "SideHub.widgets.write", qos: .utility)
    /// False if widgets.json couldn't be read and couldn't be backed up: then it's never overwritten.
    private var canWrite = true

    init() {
        let loaded = SHWidgetStore.loadWidgetsChecked()
        widgets = loaded.widgets
        if loaded.damaged {
            // Keep the unreadable file before anything overwrites it.
            canWrite = SHWidgetStore.backUpWidgetsFile()
            SideHubLog.log("widgets", canWrite ? "widgets.json was damaged; kept a widgets.bad-… copy"
                                               : "widgets.json is damaged and couldn't be backed up; not saving widgets")
        }
    }

    /// Keeps widgets' launch links current (called by SideHubWidgetSync.publish).
    func updateLaunchURLs(_ url: (SHWidgetDefinition) -> String?) {
        var changed = false
        for i in widgets.indices {
            guard let new = url(widgets[i]), widgets[i].launchURL != new else { continue }
            widgets[i].launchURL = new
            changed = true
        }
        if changed { persist(reload: false) }
    }

    func save(_ widget: SHWidgetDefinition) {
        var w = widget
        w.updatedAt = Date()
        if let i = widgets.firstIndex(where: { $0.id == w.id }) { widgets[i] = w } else { widgets.append(w) }
        persist()
        SideHubLog.log("widgets", "Saved widget \(w.name)")
    }

    func delete(_ ids: [UUID]) {
        widgets.removeAll { ids.contains($0.id) }
        persist()
    }

    func move(from: IndexSet, to: Int) {
        widgets.move(fromOffsets: from, toOffset: to)
        persist()
    }

    private func persist(reload: Bool = true) {
        guard canWrite else { return }
        let snapshot = widgets
        Self.writeQueue.async {
            SHWidgetStore.saveWidgets(snapshot)
            if reload { WidgetCenter.shared.reloadAllTimelines() }
        }
    }
}

struct SideHubWidgetsView: View {
    @EnvironmentObject private var sharedModel: SharedModel
    @ObservedObject private var library = SideHubWidgetLibrary.shared
    @State private var editing: SHWidgetDefinition?
    @State private var showingHelp = false

    var body: some View {
        NavigationView {
            List {
                if library.widgets.isEmpty {
                    Section {
                        VStack(alignment: .leading, spacing: 10) {
                            Label("Script your own widgets", systemImage: "wand.and.stars")
                                .font(.headline)
                            Text("Write a little JavaScript, pick an app, and add it to your Home Screen or Lock Screen. Tapping the widget launches that app with JIT.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 6)
                    }
                } else {
                    Section("Your Widgets") {
                        ForEach(library.widgets) { widget in
                            Button { editing = widget } label: { SideHubWidgetRow(widget: widget) }
                                .buttonStyle(.plain)
                        }
                        .onDelete { offsets in library.delete(offsets.map { library.widgets[$0].id }) }
                        .onMove { library.move(from: $0, to: $1) }
                    }
                }

                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(SideHubWidgetTemplates.all) { template in
                                Button { start(from: template) } label: { SideHubTemplateCard(template: template) }
                                    .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                } header: {
                    Text("New From Template")
                } footer: {
                    Text("Then long-press your Home Screen → Edit → Add Widget → SideHub, and pick the widget by long-pressing it → Edit Widget.")
                }
            }
            .navigationTitle("Widgets")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showingHelp = true } label: { Image(systemName: "questionmark.circle") }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { start(from: SideHubWidgetTemplates.quickLaunch) } label: { Image(systemName: "plus").accessibilityLabel("New Widget") }
                }
            }
            .sheet(item: $editing) { widget in
                SideHubWidgetEditor(widget: widget, apps: DataManager.shared.model.apps) { saved in
                    library.save(saved)
                }
            }
            .sheet(isPresented: $showingHelp) { SideHubWidgetHelp() }
        }
        .navigationViewStyle(.stack)
    }

    private func start(from template: SideHubWidgetTemplate) {
        let apps = DataManager.shared.model.apps
        let app = apps.max { ($0.appInfo.lastLaunched ?? .distantPast) < ($1.appInfo.lastLaunched ?? .distantPast) }
        var widget = SHWidgetDefinition(name: template.name, script: template.script)
        if let app {
            widget.appName = app.appInfo.displayName()
            widget.appBundlePath = app.appInfo.relativeBundlePath
            widget.launchURL = SideHubWidgetSync.launchURL(for: app, jit: true)
        }
        editing = widget
    }
}

private struct SideHubWidgetRow: View {
    let widget: SHWidgetDefinition

    var body: some View {
        HStack(spacing: 12) {
            SideHubLivePreview(widget: widget, family: .small, scale: 0.42)
            VStack(alignment: .leading, spacing: 3) {
                Text(widget.name).font(.headline)
                Label(widget.appName ?? "Opens SideHub", systemImage: widget.useJIT ? "bolt.fill" : "play.fill")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text("Edited \(widget.updatedAt.formatted(.relative(presentation: .named)))")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }
}

private struct SideHubTemplateCard: View {
    let template: SideHubWidgetTemplate

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: template.symbol)
                .font(.title2)
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.accentColor.gradient))
            Text(template.name).font(.subheadline.weight(.semibold)).lineLimit(1)
            Text(template.blurb).font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
        .frame(width: 130, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
    }
}

// MARK: - Live preview

/// Runs the script and draws it at real widget size.
struct SideHubLivePreview: View {
    let widget: SHWidgetDefinition
    let family: SHWidgetFamily
    var scale: CGFloat = 1
    var runToken = 0
    var onResult: ((SHRendered) -> Void)?

    @State private var rendered: SHRendered?
    @State private var running = false

    static func size(_ family: SHWidgetFamily) -> CGSize {
        switch family {
        case .small: return CGSize(width: 170, height: 170)
        case .medium: return CGSize(width: 364, height: 170)
        case .large: return CGSize(width: 364, height: 382)
        case .accessoryCircular: return CGSize(width: 76, height: 76)
        case .accessoryRectangular: return CGSize(width: 172, height: 76)
        case .accessoryInline: return CGSize(width: 260, height: 26)
        }
    }

    var body: some View {
        let size = Self.size(family)
        ZStack {
            if let rendered {
                SHRenderedView(rendered: rendered, family: family)
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: family == .accessoryCircular ? .center : .topLeading)
                    .padding(family.isAccessory ? 4 : 16)
                    .foregroundStyle(family.isAccessory ? .white : .primary)
                    .environment(\.colorScheme, .dark)
            }
            if running {
                ProgressView().tint(.white)
            }
        }
        .frame(width: size.width, height: size.height)
        .background {
            if family.isAccessory {
                Color.black.opacity(0.85)
            } else {
                SHFillView(fill: rendered?.background ?? SHFill(color: "#1C1C1E"))
            }
        }
        .clipShape(family == .accessoryCircular ? AnyShape(Circle())
                   : AnyShape(RoundedRectangle(cornerRadius: family.isAccessory ? 12 : 22, style: .continuous)))
        .scaleEffect(scale)
        .frame(width: size.width * scale, height: size.height * scale)
        .task(id: "\(widget.id)-\(widget.updatedAt.timeIntervalSince1970)-\(family.rawValue)-\(runToken)") { await run() }
    }

    private func run() async {
        running = true
        let widget = widget, family = family
        let result = await SHWidgetScript.render {
            SHWidgetScript.Context(family: family, widget: widget, apps: SHWidgetStore.loadApps(),
                                   hub: SHWidgetStore.loadHub(), inWidget: false)
        }
        guard !Task.isCancelled else { return }
        rendered = result
        running = false
        onResult?(result)
    }
}

// MARK: - Editor

struct SideHubWidgetEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var widget: SHWidgetDefinition
    let apps: [LCAppModel]
    var onSave: (SHWidgetDefinition) -> Void

    @State private var family: SHWidgetFamily = .small
    @State private var draft: SHWidgetDefinition?
    @State private var runToken = 0
    @State private var result: SHRendered?
    @State private var showingTemplates = false

    var body: some View {
        NavigationView {
            Form {
                Section {
                    VStack(spacing: 12) {
                        Picker("Size", selection: $family) {
                            ForEach(SHWidgetFamily.allCases) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        SideHubLivePreview(widget: draft ?? widget, family: family,
                                           scale: family == .large ? 0.8 : (family == .medium ? 0.85 : 1),
                                           runToken: runToken, onResult: { result = $0 })
                            .frame(maxWidth: .infinity)
                        Button {
                            draft = widget
                            runToken += 1
                        } label: {
                            Label("Run", systemImage: "play.fill").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(.vertical, 6)
                }
                if let result, result.error != nil || !result.logs.isEmpty {
                    Section(result.error != nil ? "Error" : "Console") {
                        if let error = result.error {
                            Text(error).font(.caption.monospaced()).foregroundStyle(.red).textSelection(.enabled)
                        }
                        ForEach(Array(result.logs.suffix(30).enumerated()), id: \.offset) { _, line in
                            Text(line).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                }

                Section("Widget") {
                    TextField("Name", text: $widget.name)
                    Picker("Opens", selection: Binding(get: { widget.appBundlePath ?? "" }, set: { choose(app: $0) })) {
                        Text("SideHub").tag("")
                        ForEach(apps, id: \.self) { app in
                            Text(app.appInfo.displayName() ?? "App").tag(app.appInfo.relativeBundlePath ?? "")
                        }
                    }
                    Toggle(isOn: Binding(get: { widget.useJIT }, set: { widget.useJIT = $0; refreshURL() })) {
                        Label("Launch with JIT", systemImage: "bolt.fill")
                    }
                    .disabled(widget.appBundlePath == nil)
                }

                Section {
                    SideHubCodeEditor(text: $widget.script)
                        .frame(minHeight: 340)
                        .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4))
                } header: {
                    HStack {
                        Text("JavaScript")
                        Spacer()
                        Menu {
                            ForEach(SideHubWidgetTemplates.all) { t in
                                Button(t.name) { widget.script = t.script; draft = widget; runToken += 1 }
                            }
                        } label: { Label("Template", systemImage: "doc.on.doc").font(.caption) }
                    }
                } footer: {
                    Text("Return { title, subtitle, value, symbol, background } or a ListWidget. Tap ? on the Widgets tab for the full API.")
                }
            }
            .navigationTitle(widget.name.isEmpty ? "Widget" : widget.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        refreshURL()
                        if widget.name.trimmingCharacters(in: .whitespaces).isEmpty { widget.name = "Widget" }
                        onSave(widget)
                        Task { SideHubWidgetSync.publish(apps: apps) }
                        dismiss()
                    }
                    .bold()
                }
            }
            .onAppear { draft = widget }
        }
    }

    private func choose(app path: String) {
        if path.isEmpty {
            widget.appBundlePath = nil
            widget.appName = nil
            widget.launchURL = nil
        } else if let app = apps.first(where: { $0.appInfo.relativeBundlePath == path }) {
            widget.appBundlePath = path
            widget.appName = app.appInfo.displayName()
            refreshURL()
        }
    }

    private func refreshURL() {
        guard let path = widget.appBundlePath, let app = apps.first(where: { $0.appInfo.relativeBundlePath == path }) else { return }
        widget.launchURL = SideHubWidgetSync.launchURL(for: app, jit: widget.useJIT)
    }
}

/// A plain-text code editor: no smart quotes, autocorrect or capitalisation (they break JavaScript).
struct SideHubCodeEditor: UIViewRepresentable {
    @Binding var text: String

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        view.spellCheckingType = .no
        view.keyboardType = .asciiCapable
        view.backgroundColor = .clear
        view.alwaysBounceVertical = true
        view.delegate = context.coordinator
        view.text = text
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        if view.text != text { view.text = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, UITextViewDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }

        func textViewDidChange(_ textView: UITextView) { text.wrappedValue = textView.text }

        // Keep the indentation of the previous line when pressing Return.
        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText replacement: String) -> Bool {
            guard replacement == "\n", let current = textView.text as NSString? else { return true }
            let lineStart = current.lineRange(for: NSRange(location: range.location, length: 0)).location
            let line = current.substring(with: NSRange(location: lineStart, length: range.location - lineStart))
            var indent = String(line.prefix { $0 == " " || $0 == "\t" })
            if line.trimmingCharacters(in: .whitespaces).hasSuffix("{") { indent += "  " }
            textView.replace(textView.textRange(from: range) ?? UITextRange(), withText: "\n" + indent)
            text.wrappedValue = textView.text
            return false
        }
    }
}

private extension UITextView {
    func textRange(from range: NSRange) -> UITextRange? {
        guard let start = position(from: beginningOfDocument, offset: range.location),
              let end = position(from: start, offset: range.length) else { return nil }
        return textRange(from: start, to: end)
    }
}

// MARK: - Help

struct SideHubWidgetHelp: View {
    @Environment(\.dismiss) private var dismiss

    private let sections: [(String, String)] = [
        ("Simple mode", """
        return {
          title, subtitle, value, footer,
          symbol: "gamecontroller.fill", icon: "app",
          progress: 0.5, color: "#FFFFFF",
          background: ["#1D2671", "#C33764"],
          refreshMinutes: 30
        }
        """),
        ("Builder mode", """
        const w = new ListWidget()
        w.backgroundColor = new Color("#222")
        const t = w.addText("Hi")
        t.font = Font.boldSystemFont(20)
        t.textColor = Color.white()
        const row = w.addStack()
        row.layoutHorizontally()
        row.addAppIcon()          // this widget's app
        row.addSymbol("bolt.fill")
        row.addSpacer()
        row.addDate(new Date()).applyTimerStyle()
        w.addProgress(0.4, Color.green())
        w.addImage(Image.fromURL("https://…/pic.png"))
        return w
        """),
        ("Internet", """
        const r = await fetch(url, { method, headers, body })
        const json = await r.json()   // or r.text()
        const data = await new Request(url).loadJSON()
        """),
        ("Data", """
        SideHub.app   // name, bundlePath, playMinutes,
                      // lastPlayed, jit, url, version
        SideHub.apps  // every app in SideHub
        SideHub.hub   // signedUntil, jitReady, appCount
        config.widgetFamily  // small, medium, large,
          // accessoryCircular, accessoryRectangular,
          // accessoryInline
        console.log(…)  // shows under the preview
        """),
        ("Taps", """
        Tapping the widget opens its app with JIT.
        Set stack.url = app.url on rows to open
        other apps (Medium and Large widgets).
        """),
    ]

    var body: some View {
        NavigationView {
            List(sections, id: \.0) { section in
                Section(section.0) {
                    Text(section.1).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
            .navigationTitle("Widget Scripting")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
