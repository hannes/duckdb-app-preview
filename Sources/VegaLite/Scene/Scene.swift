// What a chart is once it is compiled: a tree of marks with their items, every position worked
// out, nothing left to compute. The structure is Vega's scenegraph (packages/vega-scenegraph):
// a mark has a type, a role ("axis-tick", "legend-label", "mark") and items; a group's items
// hold further marks and are drawn translated to their x and y. Plain values: drawing, hit
// testing and export read it, nothing writes back.
import Foundation

public enum MarkType: String, Sendable, Codable {
    case group, rect, rule, symbol, text, line, area
}

/// A fill or stroke: one colour as CSS text, or a gradient along a line across the item's box.
public enum Paint: Equatable, Sendable {
    case color(String)
    case gradient(LinearGradient)

    public var colorText: String? { if case .color(let c) = self { return c }; return nil }
}

public struct LinearGradient: Equatable, Sendable {
    public struct Stop: Equatable, Sendable {
        public var offset: Double
        public var color: String
        public init(offset: Double, color: String) { self.offset = offset; self.color = color }
    }
    /// From (x1, y1) to (x2, y2), in fractions of the item's width and height.
    public var x1: Double, y1: Double, x2: Double, y2: Double
    public var stops: [Stop]
    public init(x1: Double, y1: Double, x2: Double, y2: Double, stops: [Stop]) {
        self.x1 = x1; self.y1 = y1; self.x2 = x2; self.y2 = y2; self.stops = stops
    }
}

public struct Bounds: Equatable, Sendable {
    public var x1: Double, y1: Double, x2: Double, y2: Double

    public init() { x1 = .greatestFiniteMagnitude; y1 = .greatestFiniteMagnitude; x2 = -.greatestFiniteMagnitude; y2 = -.greatestFiniteMagnitude }
    public init(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double) {
        self.x1 = min(x1, x2); self.y1 = min(y1, y2); self.x2 = max(x1, x2); self.y2 = max(y1, y2)
    }

    public var isEmpty: Bool { x1 > x2 || y1 > y2 }
    public var width: Double { x2 - x1 }
    public var height: Double { y2 - y1 }

    public mutating func add(_ x: Double, _ y: Double) {
        if x < x1 { x1 = x }
        if y < y1 { y1 = y }
        if x > x2 { x2 = x }
        if y > y2 { y2 = y }
    }

    public mutating func union(_ b: Bounds) {
        if b.isEmpty { return }
        if b.x1 < x1 { x1 = b.x1 }
        if b.y1 < y1 { y1 = b.y1 }
        if b.x2 > x2 { x2 = b.x2 }
        if b.y2 > y2 { y2 = b.y2 }
    }

    public mutating func expand(_ d: Double) {
        x1 -= d; y1 -= d; x2 += d; y2 += d
    }

    public mutating func translate(_ dx: Double, _ dy: Double) {
        if isEmpty { return }
        x1 += dx; x2 += dx; y1 += dy; y2 += dy
    }

    public func translated(_ dx: Double, _ dy: Double) -> Bounds {
        var b = self
        b.translate(dx, dy)
        return b
    }

    /// The box around this one turned by `angle` (radians) about (x, y).
    public mutating func rotate(_ angle: Double, _ x: Double, _ y: Double) {
        let c = cos(angle), s = sin(angle)
        let cx = x - x * c + y * s, cy = y - x * s - y * c
        let corners = [(x1, y1), (x2, y1), (x1, y2), (x2, y2)].map { (c * $0.0 - s * $0.1 + cx, s * $0.0 + c * $0.1 + cy) }
        self = Bounds()
        for p in corners { add(p.0, p.1) }
    }

    public func contains(_ x: Double, _ y: Double) -> Bool {
        x >= x1 && x <= x2 && y >= y1 && y <= y2
    }
}

/// One drawn thing. Which members mean something depends on the mark's type, as in Vega: a
/// rect has x, y, width and height; a rule x, y and x2 or y2; a symbol x, y, size and shape; a
/// text x, y, text and its font; every item of a line or area mark is one point of the path
/// (drawn with the first item's colours); a group's item has a size and marks of its own.
public struct SceneItem: Equatable, Sendable {
    public var x = 0.0
    public var y = 0.0
    public var x2: Double?
    public var y2: Double?
    public var width: Double?
    public var height: Double?
    public var fill: Paint?
    public var stroke: Paint?
    public var opacity: Double?
    public var fillOpacity: Double?
    public var strokeOpacity: Double?
    public var strokeWidth: Double?
    public var strokeDash: [Double]?
    public var strokeCap: String?
    public var cornerRadius: Double?
    // symbol
    public var size: Double?
    public var shape: String?
    // text
    public var text: String?
    public var align: String?
    public var baseline: String?
    public var angle: Double?
    public var dx: Double?
    public var dy: Double?
    public var font: String?
    public var fontSize: Double?
    public var fontWeight: String?
    public var fontStyle: String?
    public var limit: Double?
    // line and area
    public var interpolate: String?
    public var orient: String?
    public var defined: Bool?
    // group
    public var clip: Bool?
    public var marks: [SceneMark] = []
    /// The row of (transformed) data the item was drawn from: what a pointer over it reads out.
    public var datum: DataRow?
    /// What the item says about itself to someone who cannot see it ("day: Mon; orders: 31").
    public var description: String?
    /// The parts of `description`, each a line of the readout (a value can have "; " in it).
    public var descriptionLines: [String]?

    public init() {}

    public mutating func say(_ parts: [String]) {
        description = parts.joined(separator: "; ")
        descriptionLines = parts
    }
    public init(x: Double, y: Double) { self.x = x; self.y = y }
}

public struct SceneMark: Equatable, Sendable {
    public var type: MarkType
    public var role: String
    public var name: String?
    public var clip = false
    public var interactive = false
    public var zindex = 0.0
    public var items: [SceneItem]
    /// For an axis or legend group: "bottom", "left", "right", …
    public var orient: String?

    public init(type: MarkType, role: String, name: String? = nil, items: [SceneItem] = []) {
        self.type = type
        self.role = role
        self.name = name
        self.items = items
    }
}

/// A compiled chart.
public struct Scene: Equatable, Sendable {
    /// The whole picture, padding included.
    public var width: Double
    public var height: Double
    /// Where the plot's own corner is inside the picture: the root group is drawn from here.
    public var originX: Double
    public var originY: Double
    /// The root: a group mark with one item, the plot, of the plot's width and height.
    public var root: SceneMark
    public var background: String?
    /// One line for someone who cannot see the chart, and for a program without a screen:
    /// "bar, x = region, y = revenue, 12 marks".
    public var summary: String
    /// What was left out or changed on the way, in words ("3 rows without a value for revenue were left out").
    public var notes: [String]
    /// The fields behind x and y, where the compile step can tell them (HitTest.swift).
    public var encoding: SceneEncoding? = nil

    public init(width: Double, height: Double, originX: Double, originY: Double, root: SceneMark, background: String? = nil, summary: String = "", notes: [String] = []) {
        self.width = width
        self.height = height
        self.originX = originX
        self.originY = originY
        self.root = root
        self.background = background
        self.summary = summary
        self.notes = notes
    }

    /// The plot's width and height (without axes, legends and padding).
    public var plotSize: (width: Double, height: Double) {
        (root.items.first?.width ?? 0, root.items.first?.height ?? 0)
    }
}

// MARK: measuring text

/// How wide a text is. The app measures with the fonts it draws with; tests and programs
/// without a screen use `EstimatedTextMeasurer`.
public protocol TextMeasurer: Sendable {
    func width(of text: String, fontSize: Double, bold: Bool) -> Double
}

/// Vega's own estimate where there is no canvas to measure on (packages/vega-scenegraph,
/// src/util/text.js): 0.8 × characters × size, cut to a whole number. The reference
/// comparison runs Vega with the same estimate, so both lay out with the same widths.
public struct EstimatedTextMeasurer: TextMeasurer {
    public init() {}
    public func width(of text: String, fontSize: Double, bold: Bool) -> Double {
        // (A size that is no number, or beyond every number: no width, and no conversion that cannot be made.)
        let width = 0.8 * Double(text.utf16.count) * fontSize
        return width.isFinite && abs(width) < 1e15 ? Double(Int(width)) : 0
    }
}

// MARK: bounds of items (ported from Vega 6.4.0, packages/vega-scenegraph/src/marks/*.js,
// src/util/text.js and src/bound/boundStroke.js)

public struct SceneGeometry: Sendable {
    public var measurer: any TextMeasurer
    public init(measurer: any TextMeasurer = EstimatedTextMeasurer()) { self.measurer = measurer }

    /// The text as it is drawn: trimmed, and cut with an ellipsis where it is wider than `limit`.
    public func textValue(_ item: SceneItem) -> String {
        let text = (item.text ?? "").trimmingCharacters(in: .whitespaces)
        guard let limit = item.limit, limit > 0, !text.isEmpty else { return text }
        let size = item.fontSize ?? 11, bold = item.fontWeight == "bold"
        func w(_ s: String) -> Double { measurer.width(of: s, fontSize: size, bold: bold) }
        if w(text) < limit { return text }
        let ellipsis = "\u{2026}"
        let room = limit - w(ellipsis)
        let chars = Array(text)
        var lo = 0, hi = chars.count
        while lo < hi {
            let mid = 1 + (lo + hi) / 2
            if w(String(chars[..<mid])) < room { lo = mid } else { hi = mid - 1 }
        }
        return String(chars[..<lo]) + ellipsis
    }

    public func textWidth(_ item: SceneItem) -> Double {
        measurer.width(of: textValue(item), fontSize: item.fontSize ?? 11, bold: item.fontWeight == "bold")
    }

    /// How far below `y` the text's baseline is, for its `baseline`.
    public static func baselineOffset(_ item: SceneItem) -> Double {
        let h = item.fontSize ?? 11
        let offset: Double
        switch item.baseline {
        case "top": offset = 0.79 * h
        case "middle": offset = 0.30 * h
        case "bottom": offset = -0.21 * h
        case "line-top": offset = 0.29 * h + 0.5 * (h + 2)
        case "line-bottom": offset = 0.29 * h - 0.5 * (h + 2)
        default: offset = 0
        }
        return D3Array.jsRound(offset)
    }

    public func textBounds(_ item: SceneItem) -> Bounds {
        let h = item.fontSize ?? 11
        let w = textWidth(item)
        var dx = item.dx ?? 0
        let dy = (item.dy ?? 0) + SceneGeometry.baselineOffset(item) - D3Array.jsRound(0.8 * h)
        if item.align == "center" { dx -= w / 2 } else if item.align == "right" { dx -= w }
        var b = Bounds(item.x + dx, item.y + dy, item.x + dx + w, item.y + dy + h)
        if let angle = item.angle, angle != 0 { b.rotate(angle * (Double.pi / 180), item.x, item.y) }
        return b
    }

    static func strokeExpansion(_ item: SceneItem, miter: Bool) -> Double {
        guard item.stroke != nil, item.opacity != 0, item.strokeOpacity != 0 else { return 0 }
        let sw = item.strokeWidth ?? 1
        var e = (item.strokeCap == "square" ? 2.0.squareRoot() : 1) * sw / 2
        if miter { e = max(e, 4 * sw / 2) }
        return e
    }

    /// The box around one item of a mark of the given type, in the coordinates of its group.
    public func bounds(of item: SceneItem, type: MarkType) -> Bounds {
        switch type {
        case .text:
            return textBounds(item)
        case .rect:
            var b = Bounds(item.x, item.y, item.x + (item.width ?? 0), item.y + (item.height ?? 0))
            b.expand(SceneGeometry.strokeExpansion(item, miter: false))
            return b
        case .rule:
            var b = Bounds(item.x, item.y, item.x2 ?? item.x, item.y2 ?? item.y)
            b.expand(SceneGeometry.strokeExpansion(item, miter: false))
            return b
        case .symbol:
            var b = Bounds()
            for p in SymbolShape.extent(item.shape ?? "circle", size: item.size ?? 64) { b.add(item.x + p.0, item.y + p.1) }
            b.expand(SceneGeometry.strokeExpansion(item, miter: true))
            return b
        case .line, .area:
            var b = Bounds(item.x, item.y, item.x2 ?? item.x, item.y2 ?? item.y)
            if let w = item.width { b.add(item.x + w, item.y) }
            if let h = item.height { b.add(item.x, item.y + h) }
            return b
        case .group:
            var b = Bounds(item.x, item.y, item.x + (item.width ?? 0), item.y + (item.height ?? 0))
            for mark in item.marks {
                b.union(bounds(of: mark).translated(item.x, item.y))
            }
            return b
        }
    }

    /// The box around all items of a mark that are drawn.
    public func bounds(of mark: SceneMark) -> Bounds {
        var b = Bounds()
        for item in mark.items {
            if mark.type == .text, item.opacity == 0 { continue }
            b.union(bounds(of: item, type: mark.type))
        }
        if mark.type == .line, let first = mark.items.first {
            b.expand(SceneGeometry.strokeExpansion(first, miter: true))
        }
        return b
    }
}
