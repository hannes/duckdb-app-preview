// Draws a compiled chart (VegaLite's Scene) with Core Graphics: on screen, into a bitmap, into
// a PDF. The context is expected with y pointing down and one unit a point; positions are
// taken as the scene has them (Vega offsets axes by half a pixel itself, so hairlines are
// crisp at any scale).
import AppKit
import CoreText
import VegaLite

/// Text measured with the fonts the renderer draws with: the system font, regular or bold.
public struct AppKitTextMeasurer: TextMeasurer {
    public init() {}

    public static func font(size: Double, bold: Bool, italic: Bool = false) -> NSFont {
        let font = NSFont.systemFont(ofSize: CGFloat(size), weight: bold ? .bold : .regular)
        guard italic else { return font }
        return NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
    }

    public func width(of text: String, fontSize: Double, bold: Bool) -> Double {
        guard !text.isEmpty, fontSize > 0 else { return 0 }
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: AppKitTextMeasurer.font(size: fontSize, bold: bold)]))
        return Double(CTLineGetTypographicBounds(line, nil, nil, nil))
    }
}

extension ChartTheme {
    /// The system's colours for a chart's furniture in a window of the given appearance.
    public static func system(for appearance: NSAppearance) -> ChartTheme {
        var theme = ChartTheme()
        appearance.performAsCurrentDrawingAppearance {
            theme.text = css(.labelColor)
            theme.axis = css(.tertiaryLabelColor)
            theme.grid = css(.separatorColor)
        }
        return theme
    }

    static func css(_ color: NSColor) -> String {
        guard let c = color.usingColorSpace(.sRGB) else { return "#888" }
        let r = Int((c.redComponent * 255).rounded()), g = Int((c.greenComponent * 255).rounded()), b = Int((c.blueComponent * 255).rounded())
        if c.alphaComponent >= 0.999 { return String(format: "#%02x%02x%02x", r, g, b) }
        return "rgba(\(r), \(g), \(b), \(String(format: "%.3f", Double(c.alphaComponent))))"
    }
}

public struct SceneRenderer {
    public var geometry: SceneGeometry

    public init(measurer: any TextMeasurer = AppKitTextMeasurer()) {
        geometry = SceneGeometry(measurer: measurer)
    }

    static let space = CGColorSpace(name: CGColorSpace.sRGB)!

    static func cgColor(_ text: String, opacity: Double = 1) -> CGColor? {
        guard let c = ChartColor(text) else { return nil }
        let a = (c.opacity.isNaN ? 1 : c.opacity) * opacity
        guard a > 0 else { return nil }
        func u(_ v: Double) -> CGFloat { CGFloat(max(0, min(255, v.isNaN ? 0 : v)) / 255) }
        return CGColor(colorSpace: space, components: [u(c.r), u(c.g), u(c.b), CGFloat(min(1, a))])
    }

    /// Draws the whole scene with its corner at the context's origin; `background` is filled
    /// first when the scene has none of its own.
    public func draw(_ scene: Scene, in context: CGContext, background: String? = nil) {
        context.saveGState()
        if let bg = scene.background ?? background, let color = SceneRenderer.cgColor(bg) {
            context.setFillColor(color)
            context.fill(CGRect(x: 0, y: 0, width: scene.width, height: scene.height))
        }
        context.translateBy(x: scene.originX, y: scene.originY)
        draw(scene.root, in: context)
        context.restoreGState()
    }

    public static func cgPath(_ commands: [PathCommand]) -> CGPath {
        let path = CGMutablePath()
        for c in commands {
            switch c {
            case .move(let x, let y): path.move(to: CGPoint(x: x, y: y))
            case .line(let x, let y): path.addLine(to: CGPoint(x: x, y: y))
            case .curve(let a, let b, let c, let d, let x, let y):
                path.addCurve(to: CGPoint(x: x, y: y), control1: CGPoint(x: a, y: b), control2: CGPoint(x: c, y: d))
            case .circle(let cx, let cy, let r): path.addEllipse(in: CGRect(x: cx - r, y: cy - r, width: 2 * r, height: 2 * r))
            case .close: path.closeSubpath()
            }
        }
        return path
    }

    private func fill(_ path: CGPath, _ item: SceneItem, box: CGRect, in context: CGContext) {
        let opacity = (item.opacity ?? 1) * (item.fillOpacity ?? 1)
        guard opacity > 0 else { return }
        switch item.fill {
        case nil: return
        case .color(let text):
            guard let color = SceneRenderer.cgColor(text, opacity: opacity) else { return }
            context.addPath(path)
            context.setFillColor(color)
            context.fillPath()
        case .gradient(let g):
            var colors: [CGColor] = [], locations: [CGFloat] = []
            for stop in g.stops {
                guard let c = SceneRenderer.cgColor(stop.color, opacity: opacity) ?? SceneRenderer.cgColor("#000", opacity: 0.0001) else { continue }
                colors.append(c)
                locations.append(CGFloat(stop.offset))
            }
            guard let gradient = CGGradient(colorsSpace: SceneRenderer.space, colors: colors as CFArray, locations: locations) else { return }
            context.saveGState()
            context.addPath(path)
            context.clip()
            context.drawLinearGradient(gradient,
                                       start: CGPoint(x: box.minX + g.x1 * box.width, y: box.minY + g.y1 * box.height),
                                       end: CGPoint(x: box.minX + g.x2 * box.width, y: box.minY + g.y2 * box.height),
                                       options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            context.restoreGState()
        }
    }

    private func stroke(_ path: CGPath, _ item: SceneItem, in context: CGContext) {
        let opacity = (item.opacity ?? 1) * (item.strokeOpacity ?? 1)
        let width = item.strokeWidth ?? 1
        guard opacity > 0, width > 0, let text = item.stroke?.colorText, let color = SceneRenderer.cgColor(text, opacity: opacity) else { return }
        context.saveGState()
        context.addPath(path)
        context.setStrokeColor(color)
        context.setLineWidth(CGFloat(width))
        if let dash = item.strokeDash, !dash.isEmpty { context.setLineDash(phase: 0, lengths: dash.map { CGFloat($0) }) }
        switch item.strokeCap {
        case "round": context.setLineCap(.round)
        case "square": context.setLineCap(.square)
        default: context.setLineCap(.butt)
        }
        context.setLineJoin(.miter)
        context.setMiterLimit(4)
        context.strokePath()
        context.restoreGState()
    }

    static func interpolation(_ item: SceneItem) -> Interpolation {
        Interpolation(rawValue: item.interpolate ?? "linear") ?? .linear
    }

    func draw(_ mark: SceneMark, in context: CGContext) {
        switch mark.type {
        case .group:
            for item in mark.items {
                context.saveGState()
                context.translateBy(x: item.x, y: item.y)
                let box = CGRect(x: 0, y: 0, width: item.width ?? 0, height: item.height ?? 0)
                if item.fill != nil || item.stroke != nil, item.width != nil, item.height != nil {
                    let path = CGPath(rect: box, transform: nil)
                    fill(path, item, box: box, in: context)
                    stroke(path, item, in: context)
                }
                if item.clip ?? mark.clip { context.clip(to: box) }
                // Lower zindex first; marks of the same zindex in the order they come.
                let ordered = item.marks.enumerated().sorted { ($0.element.zindex, $0.offset) < ($1.element.zindex, $1.offset) }
                for (_, child) in ordered { draw(child, in: context) }
                context.restoreGState()
            }
        case .rect:
            for item in mark.items {
                let box = CGRect(x: item.x, y: item.y, width: item.width ?? 0, height: item.height ?? 0)
                let path: CGPath
                if let r = item.cornerRadius, r > 0 {
                    let radius = min(CGFloat(r), box.width / 2, box.height / 2)
                    path = CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil)
                } else {
                    path = CGPath(rect: box, transform: nil)
                }
                fill(path, item, box: box, in: context)
                stroke(path, item, in: context)
            }
        case .rule:
            for item in mark.items {
                let path = CGMutablePath()
                path.move(to: CGPoint(x: item.x, y: item.y))
                path.addLine(to: CGPoint(x: item.x2 ?? item.x, y: item.y2 ?? item.y))
                stroke(path, item, in: context)
            }
        case .symbol:
            for item in mark.items {
                let path = SceneRenderer.cgPath(SymbolShape.path(item.shape ?? "circle", size: item.size ?? 64, x: item.x, y: item.y))
                fill(path, item, box: path.boundingBoxOfPath, in: context)
                stroke(path, item, in: context)
            }
        case .line:
            guard let first = mark.items.first else { return }
            let path = SceneRenderer.cgPath(PathShape.line(mark.items, interpolate: SceneRenderer.interpolation(first)))
            fill(path, first, box: path.boundingBoxOfPath, in: context)
            stroke(path, first, in: context)
        case .area:
            guard let first = mark.items.first else { return }
            let path = SceneRenderer.cgPath(PathShape.area(mark.items, interpolate: SceneRenderer.interpolation(first), horizontal: first.orient == "horizontal"))
            fill(path, first, box: path.boundingBoxOfPath, in: context)
            stroke(path, first, in: context)
        case .text:
            for item in mark.items { drawText(item, in: context) }
        }
    }

    private func drawText(_ item: SceneItem, in context: CGContext) {
        let opacity = (item.opacity ?? 1) * (item.fillOpacity ?? 1)
        let size = item.fontSize ?? 11
        guard opacity > 0, size > 0 else { return }
        let value = geometry.textValue(item)
        guard !value.isEmpty, let color = SceneRenderer.cgColor(item.fill?.colorText ?? "#000", opacity: opacity) else { return }
        let font = AppKitTextMeasurer.font(size: size, bold: item.fontWeight == "bold", italic: item.fontStyle == "italic")
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: value, attributes: [.font: font, .foregroundColor: NSColor(cgColor: color) ?? .labelColor]))
        let width = Double(CTLineGetTypographicBounds(line, nil, nil, nil))
        var dx = item.dx ?? 0
        if item.align == "center" { dx -= width / 2 } else if item.align == "right" { dx -= width }
        let dy = (item.dy ?? 0) + SceneGeometry.baselineOffset(item)
        context.saveGState()
        context.translateBy(x: item.x, y: item.y)
        if let angle = item.angle, angle != 0 { context.rotate(by: CGFloat(angle * .pi / 180)) }
        // The context's y points down; glyphs are drawn y up.
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(x: dx, y: dy)
        CTLineDraw(line, context)
        context.restoreGState()
    }
}

/// A chart as a file's bytes.
public enum ChartExport {
    /// A PNG of `scale` pixels to the point. `background` (CSS text) is filled first when the
    /// scene has none; without either the picture is transparent.
    public static func png(_ scene: Scene, scale: Double = 2, background: String? = nil, renderer: SceneRenderer = SceneRenderer()) -> Data? {
        guard let image = image(scene, scale: scale, background: background, renderer: renderer) else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    public static func image(_ scene: Scene, scale: Double = 2, background: String? = nil, renderer: SceneRenderer = SceneRenderer()) -> CGImage? {
        let w = max(1, Int((scene.width * scale).rounded(.up))), h = max(1, Int((scene.height * scale).rounded(.up)))
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: SceneRenderer.space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.translateBy(x: 0, y: CGFloat(h))
        context.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
        renderer.draw(scene, in: context, background: background)
        return context.makeImage()
    }

    /// A one-page PDF of the scene's size, drawn as vectors.
    public static func pdf(_ scene: Scene, background: String? = nil, renderer: SceneRenderer = SceneRenderer()) -> Data? {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: max(1, scene.width), height: max(1, scene.height))
        guard let consumer = CGDataConsumer(data: data as CFMutableData), let context = CGContext(consumer: consumer, mediaBox: &box, nil) else { return nil }
        context.beginPDFPage(nil)
        context.translateBy(x: 0, y: box.height)
        context.scaleBy(x: 1, y: -1)
        renderer.draw(scene, in: context, background: background)
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }
}
