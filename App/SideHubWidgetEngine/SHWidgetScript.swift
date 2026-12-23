//
//  SHWidgetScript.swift
//  SideHub widget engine
//
//  Runs a widget's JavaScript in JavaScriptCore and turns what it returns into a render tree.
//
//  Two ways to write a widget:
//   • Simple: return { title, subtitle, symbol, icon: "app", value, footer, progress, color, background }
//   • Builder (Scriptable-style): let w = new ListWidget(); w.addText("Hi"); … ; return w   (or Script.setWidget(w))
//
//  Scripts may `await fetch(url)` / `new Request(url).loadJSON()`; images can come from URLs.
//

import Foundation
import ImageIO
import JavaScriptCore
import UniformTypeIdentifiers

enum SHWidgetFamily: String, CaseIterable, Identifiable {
    case small, medium, large
    case accessoryCircular, accessoryRectangular, accessoryInline
    var id: String { rawValue }
    var title: String {
        switch self {
        case .small: return "Small"
        case .medium: return "Medium"
        case .large: return "Large"
        case .accessoryCircular: return "Lock ◯"
        case .accessoryRectangular: return "Lock ▭"
        case .accessoryInline: return "Inline"
        }
    }
    var isAccessory: Bool { rawValue.hasPrefix("accessory") }
}

enum SHWidgetScript {
    struct Context {
        var family: SHWidgetFamily
        var widget: SHWidgetDefinition
        var apps: [SHAppSnapshot]
        var hub: SHHubSnapshot?
        var inWidget: Bool
    }

    /// Script runs happen on this queue, never on Swift's cooperative pool (fetches block the thread).
    private static let queue = DispatchQueue(label: "SideHub.widgetScript", qos: .userInitiated, attributes: .concurrent)
    private static let slots = DispatchSemaphore(value: 3)

    /// Runs the script on the script queue and resumes when it's done. `makeContext` runs there too,
    /// so callers can read snapshots from disk without blocking the main thread.
    static func render(_ makeContext: @escaping () -> Context) async -> SHRendered {
        await withCheckedContinuation { continuation in
            queue.async {
                slots.wait()
                defer { slots.signal() }
                continuation.resume(returning: run(makeContext()))
            }
        }
    }

    // JavaScriptCore's watchdog is SPI-free C API but not in the Swift headers, so look it up.
    private typealias ShouldTerminate = @convention(c) (JSContextRef?, UnsafeMutableRawPointer?) -> Bool
    private typealias SetTimeLimit = @convention(c) (JSContextGroupRef?, Double, ShouldTerminate?, UnsafeMutableRawPointer?) -> Void
    private static let setTimeLimit: SetTimeLimit? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "JSContextGroupSetExecutionTimeLimit") else { return nil }
        return unsafeBitCast(sym, to: SetTimeLimit.self)
    }()
    /// Ends scripts that spend more than `limit` seconds running JavaScript (wall clock, not counting
    /// time blocked in fetches or timer waits). JSC checks in every `tick` seconds of CPU.
    /// Called by JSC every `tick` of CPU. Returning false doesn't re-arm the limit, so it re-arms itself.
    private static let watchdogCallback: ShouldTerminate = { ctx, info in
        guard let info else { return true }
        let watchdog = Unmanaged<Watchdog>.fromOpaque(info).takeUnretainedValue()
        if watchdog.shouldTerminate() { return true }
        SHWidgetScript.setTimeLimit?(JSContextGetGroup(ctx), watchdog.tick, SHWidgetScript.watchdogCallback, info)
        return false
    }
    private final class Watchdog {
        let limit: Double
        let tick = 0.25
        let started = Date()
        var waited: TimeInterval = 0
        var fired = false
        init(limit: Double) { self.limit = limit }
        func shouldTerminate() -> Bool {
            if Date().timeIntervalSince(started) - waited > limit { fired = true }
            return fired
        }
        func waiting<T>(_ body: () -> T) -> T {
            let t = Date(); defer { waited += Date().timeIntervalSince(t) }
            return body()
        }
    }

    /// Runs the script (blocks the calling thread on network requests; prefer `render`).
    static func run(_ ctx: Context) -> SHRendered {
        let started = Date()
        let scriptDeadline = started.addingTimeInterval(ctx.inWidget ? 20 : 30)
        let cpuLimit: Double = ctx.inWidget ? 5 : 10
        guard let js = JSContext() else { return failure("JavaScript isn't available", ctx) }
        let watchdog = Watchdog(limit: cpuLimit)
        setTimeLimit?(JSContextGetGroup(js.jsGlobalContextRef), watchdog.tick, watchdogCallback,
                      Unmanaged.passUnretained(watchdog).toOpaque())
        let tooLong = "Script took too long (over \(Int(cpuLimit)) s of JavaScript). Look for an endless loop."
        var exceptions: [String] = []
        let scriptURL = URL(string: "sidehub://widget.js")!
        js.exceptionHandler = { _, value in
            var message = value?.toString() ?? "error"
            // Line numbers only for the user's script (its wrapper adds one line before it).
            if let line = value?.objectForKeyedSubscript("line"), line.isNumber, line.toInt32() > 1,
               value?.objectForKeyedSubscript("sourceURL")?.toString() == scriptURL.absoluteString {
                message += " (line \(line.toInt32() - 1))"
            }
            exceptions.append(message)
        }

        // Native helpers
        let nativeFetch: @convention(block) (String, String, String, JSValue) -> String = { url, method, headers, body in
            watchdog.waiting {
                Self.fetch(url: url, method: method, headersJSON: headers,
                           body: body.isNull || body.isUndefined ? nil : body.toString(), deadline: scriptDeadline)
            }
        }
        js.setObject(nativeFetch, forKeyedSubscript: "__nativeFetch" as NSString)
        js.setObject(ctx.family.rawValue, forKeyedSubscript: "__family" as NSString)
        js.setObject(ctx.inWidget, forKeyedSubscript: "__inWidget" as NSString)
        js.setObject(jsonString(appsForScript(ctx.apps)), forKeyedSubscript: "__appsJSON" as NSString)
        js.setObject(jsonString(appForScript(ctx)), forKeyedSubscript: "__appJSON" as NSString)
        js.setObject(jsonString(hubForScript(ctx.hub)), forKeyedSubscript: "__hubJSON" as NSString)
        js.setObject(ctx.widget.name, forKeyedSubscript: "__widgetName" as NSString)

        js.evaluateScript(prelude, withSourceURL: URL(string: "sidehub://prelude.js"))
        if let e = exceptions.first { return failure("Widget library failed: \(e)", ctx) }

        func logs() -> [String] { (js.objectForKeyedSubscript("__logs")?.toArray() as? [String]) ?? [] }
        func isDone() -> Bool { js.objectForKeyedSubscript("__done")?.toBool() == true }

        let wrapped = "(async () => {\n\(ctx.widget.script)\n})().then(v => { __done = true; __value = v; }, e => { __done = true; __error = (e && e.message) ? (e.message + (e.line > 1 && e.sourceURL === '\(scriptURL.absoluteString)' ? ` (line ${e.line - 1})` : '')) : String(e); });"
        js.evaluateScript(wrapped, withSourceURL: scriptURL)

        // Timers: run queued setTimeout callbacks in due order (really waiting) until the script finishes.
        var spins = 0
        while !isDone(), exceptions.isEmpty, !watchdog.fired, spins < 10_000 {
            guard let wait = js.evaluateScript("__nextTimer()")?.toDouble(), wait >= 0 else { break }
            if wait / 1000 > scriptDeadline.timeIntervalSinceNow { break }
            if wait > 0 { watchdog.waiting { Thread.sleep(forTimeInterval: wait / 1000) } }
            js.evaluateScript("__runTimer()")
            spins += 1
        }

        if watchdog.fired { return failure(tooLong, ctx, logs: logs()) }
        if let e = exceptions.first { return failure(e, ctx, logs: logs()) }
        guard isDone() else {
            return failure("The script didn't finish. Use await for every fetch/Request, and keep timers short.", ctx, logs: logs())
        }
        if let err = js.objectForKeyedSubscript("__error"), !err.isUndefined, !err.isNull {
            return failure(err.toString(), ctx, logs: logs())
        }
        let output = js.evaluateScript("__finish()")?.toString()
        if watchdog.fired { return failure(tooLong, ctx, logs: logs()) }
        if let e = exceptions.first { return failure("Couldn't build the widget: \(e)", ctx, logs: logs()) }
        let logLines = logs()
        guard let output, let data = output.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return failure("The script returned something SideHub can't show.", ctx, logs: logLines)
        }

        var rendered: SHRendered
        if obj["kind"] as? String == "tree" {
            do {
                let treeData = try JSONSerialization.data(withJSONObject: obj["widget"] ?? [:])
                rendered = try JSONDecoder().decode(SHRendered.self, from: treeData)
            } catch {
                return failure("The widget couldn't be drawn: \(describe(error))", ctx, logs: logLines)
            }
        } else {
            rendered = SHSimpleTemplate.build(obj["simple"] as? [String: Any] ?? [:], ctx: ctx)
        }
        rendered.logs = logLines
        if let m = rendered.refreshMinutes { rendered.refreshMinutes = m.isFinite ? max(15, m) : 15 }
        if rendered.url == nil { rendered.url = ctx.widget.launchURL }
        loadImages(&rendered, deadline: started.addingTimeInterval(ctx.inWidget ? 25 : 35),
                   maxPixels: maxImagePixels(ctx.family))
        return rendered
    }

    private static func describe(_ error: Error) -> String {
        func path(_ c: DecodingError.Context) -> String {
            let p = c.codingPath.map { $0.intValue.map { "[\($0)]" } ?? ".\($0.stringValue)" }.joined()
            return p.isEmpty ? "widget" : p
        }
        switch error as? DecodingError {
        case .typeMismatch(let type, let c)?: return "\(path(c)) should be \(type)"
        case .valueNotFound(let type, let c)?: return "\(path(c)) is missing (\(type))"
        case .keyNotFound(let key, let c)?: return "\(path(c)).\(key.stringValue) is missing"
        case .dataCorrupted(let c)?: return "\(path(c)): \(c.debugDescription)"
        default: return error.localizedDescription
        }
    }

    static func failure(_ message: String, _ ctx: Context, logs: [String] = []) -> SHRendered {
        var root = SHNode(type: "vstack")
        root.align = "leading"
        root.spacing = 4
        var icon = SHNode(type: "symbol"); icon.symbol = "exclamationmark.triangle.fill"; icon.color = "#FF9F0A"
        icon.font = SHFont(size: 18, weight: "bold", design: nil)
        var title = SHNode(type: "text"); title.text = ctx.widget.name; title.font = SHFont(size: 13, weight: "bold", design: nil)
        var body = SHNode(type: "text"); body.text = message; body.font = SHFont(size: 11, weight: nil, design: "monospaced")
        body.color = "secondary"; body.lineLimit = ctx.family == .small ? 5 : 8; body.minScale = 0.6
        root.children = ctx.family.isAccessory ? [body] : [icon, title, body]
        return SHRendered(root: root, background: SHFill(color: "#1C1C1E"), url: ctx.widget.launchURL,
                          refreshMinutes: 15, logs: logs, error: message)
    }

    // MARK: Script data

    private static func appsForScript(_ apps: [SHAppSnapshot]) -> [[String: Any]] {
        apps.map(appDict)
    }

    private static func appDict(_ a: SHAppSnapshot) -> [String: Any] {
        var d: [String: Any] = ["name": a.name, "bundlePath": a.bundlePath, "playMinutes": Int(a.playSeconds / 60),
                                "jit": a.jit, "url": a.launchURL]
        if let id = a.bundleID { d["bundleID"] = id }
        if let v = a.version { d["version"] = v }
        if let l = a.lastLaunched { d["lastPlayed"] = l.timeIntervalSince1970 * 1000 }
        if let i = a.installed { d["installed"] = i.timeIntervalSince1970 * 1000 }
        return d
    }

    private static func appForScript(_ ctx: Context) -> [String: Any] {
        if let path = ctx.widget.appBundlePath, let app = ctx.apps.first(where: { $0.bundlePath == path }) {
            return appDict(app)
        }
        return ["name": ctx.widget.appName ?? "SideHub", "bundlePath": ctx.widget.appBundlePath ?? "", "playMinutes": 0,
                "jit": ctx.widget.useJIT, "url": ctx.widget.launchURL ?? ""]
    }

    private static func hubForScript(_ hub: SHHubSnapshot?) -> [String: Any] {
        var d: [String: Any] = ["jitReady": hub?.jitReady ?? false, "appCount": hub?.appCount ?? 0]
        if let s = hub?.signedUntil { d["signedUntil"] = s.timeIntervalSince1970 * 1000 }
        return d
    }

    private static func jsonString(_ obj: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return "null" }
        return String(data: data, encoding: .utf8) ?? "null"
    }

    // MARK: Network

    /// Largest response body a script can fetch (the widget extension has ~30 MB in total).
    static let maxFetchBytes = 2_000_000
    /// Largest image file downloaded (it goes to disk, and only a thumbnail is decoded).
    static let maxImageBytes: Int64 = 15_000_000

    private static func fetch(url: String, method: String, headersJSON: String, body: String?, deadline: Date) -> String {
        func reply(_ obj: [String: Any]) -> String { jsonString(obj) }
        guard let u = URL(string: url), ["http", "https"].contains(u.scheme?.lowercased() ?? "") else {
            return reply(["error": "Invalid URL: \(url)"])
        }
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 1 else { return reply(["error": "Out of time for network requests"]) }
        var request = URLRequest(url: u, timeoutInterval: min(15, remaining))
        request.httpMethod = method.uppercased()
        if let data = headersJSON.data(using: .utf8),
           let headers = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for (k, v) in headers { request.setValue("\(v)", forHTTPHeaderField: k) }
        }
        if let body { request.httpBody = Data(body.utf8) }
        let result = SHCappedLoader(cap: maxFetchBytes).load(request, wait: min(16, remaining))
        if let error = result.error { return reply(["error": error]) }
        let http = result.response as? HTTPURLResponse
        var headers: [String: String] = [:]
        http?.allHeaderFields.forEach { headers["\($0.key)".lowercased()] = "\($0.value)" }
        return reply(["status": http?.statusCode ?? 0, "headers": headers,
                      "body": String(data: result.data, encoding: .utf8) ?? String(decoding: result.data, as: UTF8.self)])
    }

    static func maxImagePixels(_ family: SHWidgetFamily) -> Int {
        switch family {
        case .accessoryCircular, .accessoryRectangular, .accessoryInline: return 160
        case .small: return 340
        case .medium, .large: return 500
        }
    }

    /// Downloads every image the tree points at, shrunk to widget size (widgets get ~30 MB of memory).
    private static func loadImages(_ rendered: inout SHRendered, deadline: Date, maxPixels: Int) {
        var budget = 8
        func load(_ urlString: String) -> Data? {
            let remaining = deadline.timeIntervalSinceNow
            guard budget > 0, remaining > 1, let url = URL(string: urlString) else { return nil }
            budget -= 1
            let wait = min(11, remaining)
            let lock = NSLock()
            var out: Data?
            let semaphore = DispatchSemaphore(value: 0)
            let task = URLSession.shared.downloadTask(with: URLRequest(url: url, timeoutInterval: wait)) { file, response, _ in
                // Decoded straight from the downloaded file at thumbnail size; the full image never sits in memory.
                let size = (try? file?.resourceValues(forKeys: [.fileSizeKey]))??.fileSize ?? 0
                if let file, (response?.expectedContentLength ?? 0) <= maxImageBytes, Int64(size) <= maxImageBytes {
                    let small = thumbnail(CGImageSourceCreateWithURL(file as CFURL, nil), maxPixels: maxPixels)
                    lock.lock(); out = small; lock.unlock()
                }
                semaphore.signal()
            }
            task.resume()
            if semaphore.wait(timeout: .now() + wait) == .timedOut { task.cancel() }
            lock.lock(); defer { lock.unlock() }
            return out
        }
        func walk(_ node: inout SHNode) {
            if let u = node.imageURL, node.imageData == nil { node.imageData = load(u); node.imageURL = nil }
            if let u = node.background?.imageURL, node.background?.imageData == nil {
                node.background?.imageData = load(u); node.background?.imageURL = nil
            }
            if var kids = node.children {
                for i in kids.indices { walk(&kids[i]) }
                node.children = kids
            }
        }
        walk(&rendered.root)
        if let u = rendered.background?.imageURL, rendered.background?.imageData == nil {
            rendered.background?.imageData = load(u)
            rendered.background?.imageURL = nil
        }
    }

    static func downscale(_ data: Data, maxPixels: Int) -> Data? {
        thumbnail(CGImageSourceCreateWithData(data as CFData, nil), maxPixels: maxPixels)
    }

    /// A thumbnail at most `maxPixels` on its long side: JPEG (0.8), or PNG when it has transparency.
    static func thumbnail(_ source: CGImageSource?, maxPixels: Int) -> Data? {
        guard let source else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let hasAlpha: Bool
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: hasAlpha = false
        default: hasAlpha = true
        }
        let type = hasAlpha ? UTType.png : UTType.jpeg
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, hasAlpha ? nil : [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    // MARK: JavaScript library

    static let prelude = #"""
    var __logs = [], __done = false, __value, __error, __widgetResult;
    var console = {
      log: (...a) => {
        if (__logs.length > 200) return;
        if (__logs.length === 200) { __logs.push('… more output was cut off'); return; }
        __logs.push(a.map(x => typeof x === 'object' ? JSON.stringify(x) : String(x)).join(' ').slice(0, 2000));
      },
      warn: (...a) => console.log('⚠️', ...a), error: (...a) => console.log('❌', ...a)
    };
    function log(...a) { console.log(...a); }
    // Timers: SideHub runs queued callbacks in due order after the script's synchronous work.
    var __timers = [], __timerSeq = 0;
    function setTimeout(fn, ms, ...a) {
      const id = ++__timerSeq;
      __timers.push({ id: id, due: Date.now() + Math.max(0, Number(ms) || 0), fn: fn, a: a });
      return id;
    }
    function clearTimeout(id) { __timers = __timers.filter(t => t.id !== id); }
    function __earliestTimer() {
      let i = -1;
      for (let j = 0; j < __timers.length; j++) if (i < 0 || __timers[j].due < __timers[i].due) i = j;
      return i;
    }
    function __nextTimer() { const i = __earliestTimer(); return i < 0 ? -1 : Math.max(0, __timers[i].due - Date.now()); }
    function __runTimer() {
      const i = __earliestTimer(); if (i < 0) return;
      const t = __timers.splice(i, 1)[0];
      if (typeof t.fn === 'function') t.fn(...t.a);
    }

    class Color {
      // "#RGB", "RRGGBB", "#RRGGBBAA"… with or without "#"; alpha (0–1) multiplies any alpha in the hex.
      constructor(hex, alpha) {
        let h = String(hex == null ? '000000' : hex).trim(), a = 1;
        if (h[0] === '#') h = h.slice(1);
        if (/^[0-9a-f]{3,4}$/i.test(h)) h = h.split('').map(c => c + c).join('');
        if (/^[0-9a-f]{8}$/i.test(h)) { a = parseInt(h.slice(6), 16) / 255; h = h.slice(0, 6); }
        this.hex = /^[0-9a-f]{6}$/i.test(h) ? '#' + h.toUpperCase() : String(hex);
        const n = alpha == null ? 1 : Number(alpha);
        this.alpha = Math.max(0, Math.min(1, (isNaN(n) ? 1 : n) * a));
      }
      static white() { return new Color('#FFFFFF'); } static black() { return new Color('#000000'); }
      static red() { return new Color('#FF3B30'); } static orange() { return new Color('#FF9500'); }
      static yellow() { return new Color('#FFCC00'); } static green() { return new Color('#34C759'); }
      static blue() { return new Color('#007AFF'); } static purple() { return new Color('#AF52DE'); }
      static pink() { return new Color('#FF2D55'); } static gray() { return new Color('#8E8E93'); }
      static clear() { return new Color('#000000', 0); }
      static dynamic(light, dark) { return dark || light; }
    }
    function __lines(n) { return n ? Math.max(1, Math.round(Number(n))) || undefined : undefined; }
    function __hex(c) {
      if (c == null) return undefined;
      if (c instanceof Color) {
        if (c.alpha >= 1) return c.hex;
        const a = Math.round(Math.max(0, Math.min(1, c.alpha)) * 255).toString(16).padStart(2, '0');
        return c.hex.length === 7 ? c.hex + a : c.hex;
      }
      return String(c);
    }

    class Font {
      constructor(name, size) { this.size = size; this.weight = 'regular'; this.design = undefined; }
      static __m(size, weight, design) { const f = new Font('', size); f.weight = weight; f.design = design; return f; }
      static systemFont(s) { return Font.__m(s, 'regular'); }
      static ultraLightSystemFont(s) { return Font.__m(s, 'ultralight'); }
      static thinSystemFont(s) { return Font.__m(s, 'thin'); }
      static lightSystemFont(s) { return Font.__m(s, 'light'); }
      static regularSystemFont(s) { return Font.__m(s, 'regular'); }
      static mediumSystemFont(s) { return Font.__m(s, 'medium'); }
      static semiboldSystemFont(s) { return Font.__m(s, 'semibold'); }
      static boldSystemFont(s) { return Font.__m(s, 'bold'); }
      static heavySystemFont(s) { return Font.__m(s, 'heavy'); }
      static blackSystemFont(s) { return Font.__m(s, 'black'); }
      static italicSystemFont(s) { return Font.__m(s, 'regular'); }
      static roundedSystemFont(s) { return Font.__m(s, 'regular', 'rounded'); }
      static boldRoundedSystemFont(s) { return Font.__m(s, 'bold', 'rounded'); }
      static monospacedSystemFont(s) { return Font.__m(s, 'regular', 'monospaced'); }
      static boldMonospacedSystemFont(s) { return Font.__m(s, 'bold', 'monospaced'); }
      static largeTitle() { return Font.__m(34, 'bold'); } static title1() { return Font.__m(28, 'bold'); }
      static title2() { return Font.__m(22, 'bold'); } static title3() { return Font.__m(20, 'semibold'); }
      static headline() { return Font.__m(17, 'semibold'); } static body() { return Font.__m(17, 'regular'); }
      static callout() { return Font.__m(16, 'regular'); } static subheadline() { return Font.__m(15, 'regular'); }
      static footnote() { return Font.__m(13, 'regular'); } static caption1() { return Font.__m(12, 'regular'); }
      static caption2() { return Font.__m(11, 'regular'); }
    }
    function __font(f) { return f ? { size: f.size, weight: f.weight, design: f.design } : undefined; }

    class LinearGradient { constructor() { this.colors = []; this.locations = []; this.angle = 90; } }
    class Size { constructor(w, h) { this.width = w; this.height = h; } }
    class Point { constructor(x, y) { this.x = x; this.y = y; } }

    class Image {
      static fromURL(url) { const i = new Image(); i.__url = String(url); return i; }
      static symbol(name) { const i = new Image(); i.__symbol = String(name); return i; }
      static appIcon(bundlePath) { const i = new Image(); i.__appicon = bundlePath || SideHub.app.bundlePath; return i; }
    }
    class SFSymbol {
      constructor(name) { this.name = name; this.image = Image.symbol(name); }
      static named(name) { return new SFSymbol(name); }
      applyFont(f) { this.image.__font = f; } applyBoldWeight() {} applyRegularWeight() {}
    }

    function __fill(c, g, img) {
      if (img) return { imageURL: img.__url };
      if (g) return { gradient: g.colors.map(__hex), angle: g.angle };
      if (c != null) return { color: __hex(c) };
      return undefined;
    }

    class WidgetText {
      constructor(t) { this.text = String(t); }
      leftAlignText() { this.__align = 'leading'; } centerAlignText() { this.__align = 'center'; }
      rightAlignText() { this.__align = 'trailing'; }
      __node() {
        return { type: 'text', text: String(this.text == null ? '' : this.text), font: __font(this.font),
                 color: __hex(this.textColor), opacity: this.textOpacity, lineLimit: __lines(this.lineLimit),
                 minScale: this.minimumScaleFactor, align: this.__align, url: this.url };
      }
    }
    class WidgetDate {
      constructor(d) { this.date = d instanceof Date ? d : new Date(d); this.__style = 'time'; }
      applyTimeStyle() { this.__style = 'time'; } applyDateStyle() { this.__style = 'date'; }
      applyRelativeStyle() { this.__style = 'relative'; } applyOffsetStyle() { this.__style = 'offset'; }
      applyTimerStyle() { this.__style = 'timer'; }
      leftAlignText() { this.__align = 'leading'; } centerAlignText() { this.__align = 'center'; }
      rightAlignText() { this.__align = 'trailing'; }
      __node() {
        return { type: 'date', date: this.date.getTime() / 1000, dateStyle: this.__style, font: __font(this.font),
                 color: __hex(this.textColor), opacity: this.textOpacity, lineLimit: __lines(this.lineLimit),
                 minScale: this.minimumScaleFactor, align: this.__align, url: this.url };
      }
    }
    class WidgetImage {
      constructor(img) { this.image = img; }
      applyFittingContentMode() { this.__mode = 'fit'; } applyFillingContentMode() { this.__mode = 'fill'; }
      leftAlignImage() {} centerAlignImage() {} rightAlignImage() {}
      __node() {
        const i = this.image || {}, s = this.imageSize || {};
        const base = { width: s.width, height: s.height, color: __hex(this.tintColor), opacity: this.imageOpacity,
                       cornerRadius: this.cornerRadius, url: this.url, contentMode: this.__mode };
        if (i.__symbol) return Object.assign(base, { type: 'symbol', symbol: i.__symbol, font: __font(i.__font || this.font) });
        if (i.__appicon !== undefined) return Object.assign(base, { type: 'appicon', appBundlePath: i.__appicon });
        return Object.assign(base, { type: 'image', imageURL: i.__url });
      }
    }
    class WidgetSpacer { constructor(l) { this.length = l; } __node() { return { type: 'spacer', length: this.length }; } }
    class WidgetProgress {
      constructor(v, c) { this.value = v; this.color = c; }
      __node() { return { type: 'progress', value: Math.max(0, Math.min(1, Number(this.value) || 0)), color: __hex(this.color) }; }
    }

    class WidgetStack {
      constructor() { this.__items = []; this.__layout = 'vstack'; this.__align = 'leading'; }
      layoutHorizontally() { this.__layout = 'hstack'; } layoutVertically() { this.__layout = 'vstack'; }
      layoutOverlapping() { this.__layout = 'zstack'; }
      topAlignContent() { this.__align = this.__layout === 'hstack' ? 'top' : 'leading'; }
      centerAlignContent() { this.__align = 'center'; }
      bottomAlignContent() { this.__align = this.__layout === 'hstack' ? 'bottom' : 'trailing'; }
      // One value pads every side; otherwise top, leading, bottom, trailing (missing ones use the first).
      setPadding(t, l, b, r) {
        const first = Number(t) || 0, v = x => x == null ? first : (Number(x) || 0);
        this.__padding = [first, v(l), v(b), v(r)];
      }
      useDefaultPadding() { this.__padding = undefined; }
      __add(x) { this.__items.push(x); return x; }
      addText(t) { return this.__add(new WidgetText(t)); }
      addDate(d) { return this.__add(new WidgetDate(d)); }
      addImage(img) { return this.__add(new WidgetImage(img)); }
      addSymbol(name) { return this.__add(new WidgetImage(Image.symbol(name))); }
      addAppIcon(bundlePath) { return this.__add(new WidgetImage(Image.appIcon(bundlePath))); }
      addSpacer(l) { return this.__add(new WidgetSpacer(l)); }
      addProgress(v, c) { return this.__add(new WidgetProgress(v, c)); }
      addStack() { return this.__add(new WidgetStack()); }
      __node() {
        return { type: this.__layout, align: this.__align, spacing: this.spacing, padding: this.__padding,
                 background: __fill(this.backgroundColor, this.backgroundGradient, this.backgroundImage),
                 cornerRadius: this.cornerRadius, width: this.size && this.size.width || undefined,
                 height: this.size && this.size.height || undefined, url: this.url,
                 children: this.__items.map(i => i.__node()) };
      }
    }
    class ListWidget extends WidgetStack {
      constructor() { super(); }
      presentSmall() { __widgetResult = this; return Promise.resolve(); }
      presentMedium() { __widgetResult = this; return Promise.resolve(); }
      presentLarge() { __widgetResult = this; return Promise.resolve(); }
    }

    var Script = { setWidget(w) { __widgetResult = w; }, complete() {}, name() { return __widgetName; } };
    var config = { widgetFamily: __family, runsInWidget: __inWidget, runsInApp: !__inWidget,
                   runsInAccessoryWidget: __family.startsWith('accessory') };
    var SideHub = { apps: JSON.parse(__appsJSON), app: JSON.parse(__appJSON), hub: JSON.parse(__hubJSON),
                    family: __family, widgetName: __widgetName };
    var args = { widgetParameter: null };

    async function fetch(url, opts) {
      opts = opts || {};
      const r = JSON.parse(__nativeFetch(String(url), opts.method || 'GET', JSON.stringify(opts.headers || {}),
                                         opts.body == null ? null : (typeof opts.body === 'string' ? opts.body : JSON.stringify(opts.body))));
      if (r.error) throw new Error(r.error);
      return { status: r.status, ok: r.status >= 200 && r.status < 300, headers: r.headers || {},
               text: async () => r.body, json: async () => JSON.parse(r.body) };
    }
    class Request {
      constructor(url) { this.url = url; this.method = 'GET'; this.headers = {}; this.body = null; }
      async __load() { return fetch(this.url, { method: this.method, headers: this.headers, body: this.body }); }
      async loadString() { return (await this.__load()).text(); }
      async loadJSON() { return (await this.__load()).json(); }
      async loadImage() { return Image.fromURL(this.url); }
    }

    function __finish() {
      const w = __widgetResult || __value;
      if (w instanceof WidgetStack) {
        const root = w.__node();
        const out = { root: root, background: root.background, url: w.url, logs: [] };
        root.background = undefined; root.url = undefined;
        if (w.refreshAfterDate instanceof Date) out.refreshMinutes = Math.max(15, (w.refreshAfterDate - Date.now()) / 60000);
        if (typeof w.refreshMinutes === 'number') out.refreshMinutes = w.refreshMinutes;
        if (!root.padding) root.padding = undefined;
        return JSON.stringify({ kind: 'tree', widget: out });
      }
      let simple = w;
      if (simple == null) simple = { title: SideHub.app.name, subtitle: 'Return a widget or an object' };
      if (typeof simple !== 'object') simple = { title: String(simple) };
      else {
        // Color / LinearGradient objects become hex strings.
        const conv = v => v instanceof Color ? __hex(v) : v instanceof LinearGradient ? v.colors.map(__hex)
                        : Array.isArray(v) ? v.map(conv) : v;
        simple = Object.assign({}, simple, { color: conv(simple.color), background: conv(simple.background) });
      }
      return JSON.stringify({ kind: 'simple', simple: simple });
    }
    """#
}

// MARK: - Capped network loader

/// One request that gives up (instead of buffering) once the body passes `cap` bytes,
/// and is cancelled if it outlives its wait. Results are guarded by a lock.
private final class SHCappedLoader: NSObject, URLSessionDataDelegate {
    private let cap: Int
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    private var data = Data()
    private var response: URLResponse?
    private var error: String?

    init(cap: Int) { self.cap = cap }

    private var tooLarge: String { "Response is too large (over \(cap / 1_000_000) MB)" }

    func load(_ request: URLRequest, wait: TimeInterval) -> (data: Data, response: URLResponse?, error: String?) {
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        let task = session.dataTask(with: request)
        task.resume()
        if done.wait(timeout: .now() + wait) == .timedOut {
            fail("The request timed out")
            task.cancel()
        }
        session.invalidateAndCancel()
        lock.lock(); defer { lock.unlock() }
        return (data, response, error)
    }

    private func fail(_ message: String) {
        lock.lock(); if error == nil { error = message }; lock.unlock()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock(); self.response = response; lock.unlock()
        if response.expectedContentLength > Int64(cap) {
            fail(tooLarge)
            completionHandler(.cancel)
        } else {
            completionHandler(.allow)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        self.data.append(data)
        let over = self.data.count > cap
        if over { self.data = Data(); if error == nil { error = tooLarge } }
        lock.unlock()
        if over { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { fail(error.localizedDescription) }
        done.signal()
    }
}

// MARK: - Simple template

enum SHSimpleTemplate {
    /// Turns { title, subtitle, symbol, icon, value, footer, progress, color, background, url } into a tree.
    static func build(_ s: [String: Any], ctx: SHWidgetScript.Context) -> SHRendered {
        let title = (s["title"] as? CustomStringConvertible).map { "\($0)" } ?? ctx.widget.appName ?? ctx.widget.name
        let subtitle = (s["subtitle"] as? CustomStringConvertible).map { "\($0)" }
        let value = (s["value"] as? CustomStringConvertible).map { "\($0)" }
        let footer = (s["footer"] as? CustomStringConvertible).map { "\($0)" }
        let accent = s["color"] as? String ?? "#FFFFFF"
        let symbolName = s["symbol"] as? String
        let showAppIcon = (s["icon"] as? String) == "app" || (symbolName == nil && s["icon"] == nil)
        let progress = (s["progress"] as? NSNumber).map { $0.doubleValue.isFinite ? max(0, min(1, $0.doubleValue)) : 0 }

        var background: SHFill?
        if let colors = s["background"] as? [String] { background = SHFill(gradient: colors, angle: 135) }
        else if let color = s["background"] as? String { background = SHFill(color: color) }
        else if let image = s["image"] as? String { background = SHFill(imageURL: image) }
        else { background = SHFill(gradient: ["#3A1C71", "#D76D77"], angle: 135) }

        func text(_ t: String, _ size: Double, _ weight: String? = nil, color: String? = nil, lines: Int? = nil, design: String? = nil) -> SHNode {
            var n = SHNode(type: "text"); n.text = t
            n.font = SHFont(size: size, weight: weight, design: design); n.color = color ?? accent
            n.lineLimit = lines; n.minScale = 0.5
            return n
        }
        func icon(_ size: Double) -> SHNode {
            if showAppIcon, let path = ctx.widget.appBundlePath {
                var n = SHNode(type: "appicon"); n.appBundlePath = path; n.width = size; n.height = size
                n.cornerRadius = size * 0.225
                return n
            }
            var n = SHNode(type: "symbol"); n.symbol = symbolName ?? "gamecontroller.fill"
            n.font = SHFont(size: size * 0.8, weight: "semibold", design: nil); n.color = accent
            return n
        }
        func bar() -> SHNode? {
            guard let progress else { return nil }
            var n = SHNode(type: "progress"); n.value = progress; n.color = accent
            return n
        }
        var spacer = SHNode(type: "spacer")
        spacer.length = nil

        var root: SHNode
        switch ctx.family {
        case .accessoryInline:
            root = text([title, value].compactMap { $0 }.joined(separator: " · "), 14)
        case .accessoryCircular:
            root = SHNode(type: "zstack")
            if let progress {
                var gauge = SHNode(type: "progress"); gauge.value = progress; gauge.dateStyle = "circular"
                root.children = [gauge, value.map { text($0, 16, "bold") } ?? icon(22)]
            } else {
                root.children = [value.map { text($0, 18, "bold") } ?? icon(26)]
            }
        case .accessoryRectangular:
            root = SHNode(type: "vstack"); root.align = "leading"; root.spacing = 1
            root.children = [text(title, 15, "bold", lines: 1), subtitle.map { text($0, 13, lines: 2) }, bar()].compactMap { $0 }
        case .medium:
            var info = SHNode(type: "vstack"); info.align = "leading"; info.spacing = 3
            info.children = [text(title, 20, "bold", lines: 2), subtitle.map { text($0, 14, color: opacityColor(accent)) },
                             footer.map { text($0, 12, "medium", color: opacityColor(accent, 0.7)) }].compactMap { $0 }
            var row = SHNode(type: "hstack"); row.spacing = 14; row.align = "center"
            row.children = [icon(64), info, spacer, value.map { text($0, 34, "heavy", design: "rounded") }].compactMap { $0 }
            root = SHNode(type: "vstack"); root.align = "leading"; root.spacing = 10
            root.children = [row, bar()].compactMap { $0 }
        case .small, .large:
            let big = ctx.family == .large
            var top = SHNode(type: "hstack"); top.align = "top"
            top.children = [icon(big ? 64 : 44), spacer, value.map { text($0, big ? 40 : 28, "heavy", design: "rounded") }].compactMap { $0 }
            root = SHNode(type: "vstack"); root.align = "leading"; root.spacing = big ? 8 : 4
            root.children = [top, spacer, text(title, big ? 26 : 16, "bold", lines: 2),
                             subtitle.map { text($0, big ? 16 : 12, color: opacityColor(accent), lines: big ? 4 : 2) },
                             bar(), footer.map { text($0, big ? 13 : 10, "medium", color: opacityColor(accent, 0.7), lines: 1) }].compactMap { $0 }
        }
        return SHRendered(root: root, background: ctx.family.isAccessory ? nil : background,
                          url: s["url"] as? String, refreshMinutes: (s["refreshMinutes"] as? NSNumber)?.doubleValue)
    }

    private static func opacityColor(_ hex: String, _ alpha: Double = 0.8) -> String {
        guard hex.hasPrefix("#"), hex.count == 7 else { return hex }
        return hex + String(format: "%02X", Int(alpha * 255))
    }
}
