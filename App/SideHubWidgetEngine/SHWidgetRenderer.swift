//
//  SHWidgetRenderer.swift
//  SideHub widget engine
//
//  Draws a script's render tree with SwiftUI. Used by the widget extension and by the app's
//  live preview, so what you see while editing is what lands on the Home Screen.
//

import SwiftUI
import UIKit

struct SHRenderedView: View {
    let rendered: SHRendered
    let family: SHWidgetFamily

    var body: some View {
        SHNodeView(node: rendered.root, family: family)
    }
}

/// The widget's background (color, gradient or image).
struct SHFillView: View {
    let fill: SHFill?

    var body: some View {
        if let fill {
            if let data = fill.imageData, let image = UIImage(data: data) {
                Image(uiImage: image).resizable().scaledToFill()
            } else if let colors = fill.gradient, colors.count > 1 {
                LinearGradient(colors: colors.map { SHColor.parse($0) }, startPoint: SHColor.start(fill.angle),
                               endPoint: SHColor.end(fill.angle))
            } else if let c = fill.gradient?.first ?? fill.color {
                SHColor.parse(c)
            } else {
                Color.clear
            }
        } else {
            Color.clear
        }
    }
}

struct SHNodeView: View {
    let node: SHNode
    let family: SHWidgetFamily

    var body: some View {
        content
            .modifier(SHFrame(node: node))
            .modifier(SHPadding(padding: node.padding))
            .background { if node.background != nil { SHFillView(fill: node.background) } }
            .clipShape(RoundedRectangle(cornerRadius: node.cornerRadius ?? 0, style: .continuous))
            .opacity(node.type == "text" || node.type == "date" ? 1 : (node.opacity ?? 1))
            .modifier(SHLink(url: node.url))
    }

    @ViewBuilder private var content: some View {
        switch node.type {
        case "vstack":
            VStack(alignment: SHAlign.horizontal(node.align), spacing: node.spacing.map { CGFloat($0) }) { children }
        case "hstack":
            HStack(alignment: SHAlign.vertical(node.align), spacing: node.spacing.map { CGFloat($0) }) { children }
        case "zstack":
            ZStack(alignment: SHAlign.both(node.align)) { children }
        case "text":
            styled(Text(node.text ?? ""))
        case "date":
            styled(dateText)
        case "symbol":
            Image(systemName: node.symbol ?? "questionmark")
                .font(SHFontMap.font(node.font, fallback: 20))
                .foregroundStyle(node.color.map { SHColor.parse($0) } ?? .primary)
                .modifier(SHSymbolSize(node: node))
        case "image":
            if let data = node.imageData, let image = UIImage(data: data) {
                imageView(Image(uiImage: image))
            } else {
                Image(systemName: "photo").foregroundStyle(.secondary)
            }
        case "appicon":
            if let path = node.appBundlePath, let image = SHIconCache.image(forBundlePath: path) {
                imageView(Image(uiImage: image))
            } else {
                Image(systemName: "app.dashed").resizable().scaledToFit().foregroundStyle(.secondary)
                    .frame(width: node.width ?? 40, height: node.height ?? 40)
            }
        case "spacer":
            if let length = node.length { Spacer().frame(width: length, height: length) } else { Spacer(minLength: 0) }
        case "progress":
            if node.dateStyle == "circular" {
                Gauge(value: progressValue) { EmptyView() }
                    .gaugeStyle(.accessoryCircularCapacity)
                    .tint(node.color.map { SHColor.parse($0) } ?? .accentColor)
            } else {
                ProgressView(value: progressValue)
                    .tint(node.color.map { SHColor.parse($0) } ?? .accentColor)
            }
        default:
            EmptyView()
        }
    }

    private var progressValue: Double {
        guard let v = node.value, v.isFinite else { return 0 }
        return max(0, min(1, v))
    }

    @ViewBuilder private var children: some View {
        ForEach(Array((node.children ?? []).enumerated()), id: \.offset) { _, child in
            SHNodeView(node: child, family: family)
        }
    }

    private var dateText: Text {
        let date = Date(timeIntervalSince1970: node.date ?? Date().timeIntervalSince1970)
        switch node.dateStyle {
        case "date": return Text(date, style: .date)
        case "relative": return Text(date, style: .relative)
        case "offset": return Text(date, style: .offset)
        case "timer": return Text(date, style: .timer)
        default: return Text(date, style: .time)
        }
    }

    private func styled(_ text: Text) -> some View {
        text
            .font(SHFontMap.font(node.font, fallback: family.isAccessory ? 14 : 15))
            .foregroundStyle((node.color.map { SHColor.parse($0) } ?? .primary).opacity(node.opacity ?? 1))
            .lineLimit(node.lineLimit)
            .minimumScaleFactor(node.minScale ?? 1)
            .multilineTextAlignment(SHAlign.text(node.align))
    }

    private func imageView(_ image: Image) -> some View {
        let fill = node.contentMode == "fill"
        return image
            .resizable()
            .aspectRatio(contentMode: fill ? .fill : .fit)
            .frame(width: node.width.map { CGFloat($0) }, height: node.height.map { CGFloat($0) })
            .clipShape(RoundedRectangle(cornerRadius: node.cornerRadius ?? 0, style: .continuous))
    }
}

// MARK: - App icons

/// App icons read from the App Group once, not on every redraw.
enum SHIconCache {
    private static let cache = NSCache<NSString, UIImage>()

    static func image(forBundlePath path: String) -> UIImage? {
        if let image = cache.object(forKey: path as NSString) { return image }
        guard let url = SHWidgetStore.iconURL(forBundlePath: path), let image = UIImage(contentsOfFile: url.path) else { return nil }
        cache.setObject(image, forKey: path as NSString)
        return image
    }

    /// Call after rewriting icon files.
    static func removeAll() { cache.removeAllObjects() }
}

// MARK: - Modifiers

private struct SHFrame: ViewModifier {
    let node: SHNode
    func body(content: Content) -> some View {
        if ["image", "appicon", "symbol", "spacer"].contains(node.type) || (node.width == nil && node.height == nil) {
            content
        } else {
            content.frame(width: node.width.map { CGFloat($0) }, height: node.height.map { CGFloat($0) })
        }
    }
}

private struct SHSymbolSize: ViewModifier {
    let node: SHNode
    func body(content: Content) -> some View {
        if node.width != nil || node.height != nil {
            content.frame(width: node.width.map { CGFloat($0) }, height: node.height.map { CGFloat($0) })
        } else {
            content
        }
    }
}

private struct SHPadding: ViewModifier {
    let padding: [Double]?
    func body(content: Content) -> some View {
        if let p = padding, p.count == 4 {
            content.padding(EdgeInsets(top: p[0], leading: p[1], bottom: p[2], trailing: p[3]))
        } else {
            content
        }
    }
}

private struct SHLink: ViewModifier {
    let url: String?
    func body(content: Content) -> some View {
        if let url, let u = URL(string: url) { Link(destination: u) { content } } else { content }
    }
}

// MARK: - Mapping helpers

enum SHAlign {
    static func horizontal(_ a: String?) -> HorizontalAlignment {
        switch a { case "center": return .center; case "trailing": return .trailing; default: return .leading }
    }
    static func vertical(_ a: String?) -> VerticalAlignment {
        switch a { case "top": return .top; case "bottom": return .bottom; default: return .center }
    }
    static func both(_ a: String?) -> Alignment {
        switch a {
        case "leading": return .leading; case "trailing": return .trailing
        case "top": return .top; case "bottom": return .bottom
        default: return .center
        }
    }
    static func text(_ a: String?) -> TextAlignment {
        switch a { case "center": return .center; case "trailing": return .trailing; default: return .leading }
    }
}

enum SHFontMap {
    static func font(_ f: SHFont?, fallback: Double) -> Font {
        let size = CGFloat(f?.size ?? fallback)
        let weight: Font.Weight
        switch f?.weight {
        case "ultralight": weight = .ultraLight
        case "thin": weight = .thin
        case "light": weight = .light
        case "medium": weight = .medium
        case "semibold": weight = .semibold
        case "bold": weight = .bold
        case "heavy": weight = .heavy
        case "black": weight = .black
        default: weight = .regular
        }
        let design: Font.Design
        switch f?.design {
        case "rounded": design = .rounded
        case "monospaced": design = .monospaced
        case "serif": design = .serif
        default: design = .default
        }
        return .system(size: size, weight: weight, design: design)
    }
}

enum SHColor {
    static func parse(_ s: String) -> Color {
        switch s.lowercased() {
        case "primary": return .primary
        case "secondary": return .secondary
        case "accent": return .accentColor
        case "white": return .white
        case "black": return .black
        case "red": return .red
        case "orange": return .orange
        case "yellow": return .yellow
        case "green": return .green
        case "mint": return .mint
        case "teal": return .teal
        case "cyan": return .cyan
        case "blue": return .blue
        case "indigo": return .indigo
        case "purple": return .purple
        case "pink": return .pink
        case "brown": return .brown
        case "gray", "grey": return .gray
        case "clear": return .clear
        default: break
        }
        var hex = s.trimmingCharacters(in: .whitespaces)
        if hex.hasPrefix("#") { hex.removeFirst() }
        if hex.count == 3 { hex = hex.map { "\($0)\($0)" }.joined() }
        guard hex.count == 6 || hex.count == 8, let v = UInt64(hex, radix: 16) else { return .primary }
        let hasAlpha = hex.count == 8
        let r = Double((v >> (hasAlpha ? 24 : 16)) & 0xFF) / 255
        let g = Double((v >> (hasAlpha ? 16 : 8)) & 0xFF) / 255
        let b = Double((v >> (hasAlpha ? 8 : 0)) & 0xFF) / 255
        let a = hasAlpha ? Double(v & 0xFF) / 255 : 1
        return Color(.sRGB, red: r, green: g, blue: b, opacity: a)
    }

    static func start(_ angle: Double?) -> UnitPoint {
        let a = (angle ?? 90) * .pi / 180
        return UnitPoint(x: 0.5 - cos(a) / 2, y: 0.5 - sin(a) / 2)
    }

    static func end(_ angle: Double?) -> UnitPoint {
        let a = (angle ?? 90) * .pi / 180
        return UnitPoint(x: 0.5 + cos(a) / 2, y: 0.5 + sin(a) / 2)
    }
}
