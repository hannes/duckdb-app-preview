// The outlines of marks as path commands: lines and areas through their points with the
// interpolation asked for, and the symbols of point marks. Ported from d3-shape 3.2.0 (ISC,
// Copyright 2010-2022 Mike Bostock): src/line.js, area.js, curve/linear.js, step.js,
// monotone.js, basis.js, cardinal.js, natural.js; and from Vega 6.4.0 (BSD-3-Clause, Copyright
// 2015-2025 University of Washington Interactive Data Lab): packages/vega-scenegraph/src/path/symbols.js.
import Foundation

public enum PathCommand: Equatable, Sendable {
    case move(Double, Double)
    case line(Double, Double)
    case curve(Double, Double, Double, Double, Double, Double)
    /// A whole circle about (cx, cy).
    case circle(Double, Double, Double)
    case close
}

public enum Interpolation: String, Sendable, CaseIterable {
    case linear, step, stepBefore = "step-before", stepAfter = "step-after", monotone, basis, cardinal, natural
    case linearClosed = "linear-closed"
}

/// d3's curve objects: points go in, path commands come out.
struct Curve {
    var kind: Interpolation
    var out: [PathCommand] = []
    /// 0 inside an area's first edge, 1 inside its second, NaN for a plain line (d3's `_line`).
    var line = Double.nan
    var point = 0
    var x0 = Double.nan, y0 = Double.nan, x1 = Double.nan, y1 = Double.nan, x2 = Double.nan, y2 = Double.nan
    var t0 = Double.nan
    var t: Double
    var xs: [Double] = [], ys: [Double] = []

    init(_ kind: Interpolation) {
        self.kind = kind
        t = kind == .stepBefore ? 0 : kind == .stepAfter ? 1 : 0.5
    }

    mutating func areaStart() { line = 0 }
    mutating func areaEnd() { line = .nan }

    mutating func lineStart() {
        x0 = .nan; y0 = .nan; x1 = .nan; y1 = .nan; x2 = .nan; y2 = .nan; t0 = .nan
        point = 0
        xs = []; ys = []
    }

    private mutating func first(_ x: Double, _ y: Double) {
        if line == 1 { out.append(.line(x, y)) } else { out.append(.move(x, y)) }
    }

    private var closes: Bool { line == 1 || (line != 0 && point == 1) }

    mutating func lineEnd() {
        switch kind {
        case .linear, .linearClosed:
            if closes || (kind == .linearClosed && point > 0) { out.append(.close) }
            line = 1 - line
        case .step, .stepBefore, .stepAfter:
            if 0 < t, t < 1, point == 2 { out.append(.line(x1, y1)) }
            if closes { out.append(.close) }
            if line >= 0 { t = 1 - t; line = 1 - line }
        case .monotone:
            switch point {
            case 2: out.append(.line(x1, y1))
            case 3: monotonePoint(t0, slope2(t0))
            default: break
            }
            if closes { out.append(.close) }
            line = 1 - line
        case .basis:
            if point == 3 { basisPoint(x1, y1) }
            if point == 3 || point == 2 { out.append(.line(x1, y1)) }
            if closes { out.append(.close) }
            line = 1 - line
        case .cardinal:
            switch point {
            case 2: out.append(.line(x2, y2))
            case 3: cardinalPoint(x1, y1)
            default: break
            }
            if closes { out.append(.close) }
            line = 1 - line
        case .natural:
            let n = xs.count
            if n > 0 {
                first(xs[0], ys[0])
                if n == 2 {
                    out.append(.line(xs[1], ys[1]))
                } else if n > 2 {
                    let px = Curve.controlPoints(xs), py = Curve.controlPoints(ys)
                    for i in 0..<(n - 1) { out.append(.curve(px.0[i], py.0[i], px.1[i], py.1[i], xs[i + 1], ys[i + 1])) }
                }
            }
            if line == 1 || (line != 0 && n == 1) { out.append(.close) }
            line = 1 - line
        }
    }

    mutating func add(_ x: Double, _ y: Double) {
        switch kind {
        case .linear, .linearClosed:
            if point == 0 { point = 1; first(x, y) } else { point = 2; out.append(.line(x, y)) }
        case .step, .stepBefore, .stepAfter:
            if point == 0 { point = 1; first(x, y) } else {
                point = 2
                if t <= 0 {
                    out.append(.line(x1, y)); out.append(.line(x, y))
                } else {
                    let xm = x1 * (1 - t) + x * t
                    out.append(.line(xm, y1)); out.append(.line(xm, y))
                }
            }
            x1 = x; y1 = y
        case .monotone:
            var t1 = Double.nan
            if x == x1, y == y1 { return }
            switch point {
            case 0: point = 1; first(x, y)
            case 1: point = 2
            case 2: point = 3; t1 = slope3(x, y); monotonePoint(slope2(t1), t1)
            default: t1 = slope3(x, y); monotonePoint(t0, t1)
            }
            x0 = x1; x1 = x; y0 = y1; y1 = y; t0 = t1
        case .basis:
            switch point {
            case 0: point = 1; first(x, y)
            case 1: point = 2
            case 2: point = 3; out.append(.line((5 * x0 + x1) / 6, (5 * y0 + y1) / 6)); basisPoint(x, y)
            default: basisPoint(x, y)
            }
            x0 = x1; x1 = x; y0 = y1; y1 = y
        case .cardinal:
            switch point {
            case 0: point = 1; first(x, y)
            case 1: point = 2; x1 = x; y1 = y
            case 2: point = 3; cardinalPoint(x, y)
            default: cardinalPoint(x, y)
            }
            x0 = x1; x1 = x2; x2 = x; y0 = y1; y1 = y2; y2 = y
        case .natural:
            xs.append(x); ys.append(y)
        }
    }

    // monotone.js
    private func sign(_ v: Double) -> Double { v < 0 ? -1 : 1 }

    private func slope3(_ x2: Double, _ y2: Double) -> Double {
        let h0 = x1 - x0, h1 = x2 - x1
        let s0 = (y1 - y0) / (h0 != 0 ? h0 : (h1 < 0 ? -0.0 : 0.0))
        let s1 = (y2 - y1) / (h1 != 0 ? h1 : (h0 < 0 ? -0.0 : 0.0))
        let p = (s0 * h1 + s1 * h0) / (h0 + h1)
        let v = (sign(s0) + sign(s1)) * min(abs(s0), abs(s1), 0.5 * abs(p))
        return v.isNaN ? 0 : v
    }

    private func slope2(_ t: Double) -> Double {
        let h = x1 - x0
        return h != 0 ? (3 * (y1 - y0) / h - t) / 2 : t
    }

    private mutating func monotonePoint(_ t0: Double, _ t1: Double) {
        let dx = (x1 - x0) / 3
        out.append(.curve(x0 + dx, y0 + dx * t0, x1 - dx, y1 - dx * t1, x1, y1))
    }

    private mutating func basisPoint(_ x: Double, _ y: Double) {
        out.append(.curve((2 * x0 + x1) / 3, (2 * y0 + y1) / 3, (x0 + 2 * x1) / 3, (y0 + 2 * y1) / 3, (x0 + 4 * x1 + x) / 6, (y0 + 4 * y1 + y) / 6))
    }

    private mutating func cardinalPoint(_ x: Double, _ y: Double) {
        let k = 1.0 / 6
        out.append(.curve(x1 + k * (x2 - x0), y1 + k * (y2 - y0), x2 + k * (x1 - x), y2 + k * (y1 - y), x2, y2))
    }

    static func controlPoints(_ x: [Double]) -> ([Double], [Double]) {
        let n = x.count - 1
        var a = [Double](repeating: 0, count: n), b = [Double](repeating: 0, count: n), r = [Double](repeating: 0, count: n)
        a[0] = 0; b[0] = 2; r[0] = x[0] + 2 * x[1]
        if n > 2 { for i in 1..<(n - 1) { a[i] = 1; b[i] = 4; r[i] = 4 * x[i] + 2 * x[i + 1] } }
        a[n - 1] = 2; b[n - 1] = 7; r[n - 1] = 8 * x[n - 1] + x[n]
        for i in 1..<n { let m = a[i] / b[i - 1]; b[i] -= m; r[i] -= m * r[i - 1] }
        a[n - 1] = r[n - 1] / b[n - 1]
        if n > 1 { for i in stride(from: n - 2, through: 0, by: -1) { a[i] = (r[i] - a[i + 1]) / b[i] } }
        b[n - 1] = (x[n] + a[n - 1]) / 2
        if n > 1 { for i in 0..<(n - 1) { b[i] = 2 * x[i + 1] - a[i + 1] } }
        return (a, b)
    }
}

public enum PathShape {
    /// The path of a line mark through its items; an item that is not `defined` breaks the line.
    public static func line(_ items: [SceneItem], interpolate: Interpolation = .linear) -> [PathCommand] {
        var curve = Curve(interpolate)
        var inside = false
        for item in items {
            let defined = item.defined ?? true
            if defined != inside {
                inside = defined
                if inside { curve.lineStart() } else { curve.lineEnd() }
            }
            if defined { curve.add(item.x, item.y) }
        }
        if inside { curve.lineEnd() }
        return curve.out
    }

    /// The path of an area mark: along its items' (x, y), and back along (x, y + height) for a
    /// vertical area or (x + width, y) for a horizontal one.
    public static func area(_ items: [SceneItem], interpolate: Interpolation = .linear, horizontal: Bool = false) -> [PathCommand] {
        var curve = Curve(interpolate)
        var run: [SceneItem] = []
        func flush(_ curve: inout Curve) {
            guard !run.isEmpty else { return }
            curve.areaStart()
            curve.lineStart()
            for p in run {
                if horizontal { curve.add(p.x + (p.width ?? 0), p.y) } else { curve.add(p.x, p.y) }
            }
            curve.lineEnd()
            curve.lineStart()
            for p in run.reversed() {
                if horizontal { curve.add(p.x, p.y) } else { curve.add(p.x, p.y + (p.height ?? 0)) }
            }
            curve.lineEnd()
            curve.areaEnd()
            run = []
        }
        for item in items {
            if item.defined ?? true { run.append(item) } else { flush(&curve) }
        }
        flush(&curve)
        return curve.out
    }
}

public enum SymbolShape {
    public static let names = ["circle", "square", "cross", "diamond", "triangle-up", "triangle-down", "triangle-right", "triangle-left", "triangle", "arrow", "wedge", "stroke"]

    static let halfSqrt3 = 0.8660254037844386, tan30 = 0.5773502691896257

    /// The corners of the shape about (0, 0), for the shapes made of straight lines.
    static func polygon(_ shape: String, size: Double) -> [(Double, Double)]? {
        let r = size.squareRoot() / 2
        let h = halfSqrt3 * r
        switch shape {
        case "square": return [(-r, -r), (r, -r), (r, r), (-r, r)]
        case "cross":
            let s = r / 2.5
            return [(-r, -s), (-r, s), (-s, s), (-s, r), (s, r), (s, s), (r, s), (r, -s), (s, -s), (s, -r), (-s, -r), (-s, -s)]
        case "diamond": return [(-r, 0), (0, -r), (r, 0), (0, r)]
        case "arrow":
            let s = r / 7, t = r / 2.5, v = r / 8
            return [(-s, r), (s, r), (s, -v), (t, -v), (0, -r), (-t, -v), (-s, -v)]
        case "wedge":
            let o = h - r * tan30, b = r / 4
            return [(0, -h - o), (-b, h - o), (b, h - o)]
        case "triangle":
            let o = h - r * tan30
            return [(0, -h - o), (-r, h - o), (r, h - o)]
        case "triangle-up": return [(0, -h), (-r, h), (r, h)]
        case "triangle-down": return [(0, h), (-r, -h), (r, -h)]
        case "triangle-right": return [(h, 0), (-h, -r), (-h, r)]
        case "triangle-left": return [(-h, 0), (h, -r), (h, r)]
        case "stroke": return [(-r, 0), (r, 0)]
        default: return nil
        }
    }

    /// The symbol's outline with its middle at (x, y). A name that is not a shape is a circle.
    public static func path(_ shape: String, size: Double, x: Double = 0, y: Double = 0) -> [PathCommand] {
        guard let points = polygon(shape, size: size) else { return [.circle(x, y, size.squareRoot() / 2)] }
        var out: [PathCommand] = [.move(x + points[0].0, y + points[0].1)]
        for p in points.dropFirst() { out.append(.line(x + p.0, y + p.1)) }
        if shape != "stroke" { out.append(.close) }
        return out
    }

    /// Points whose box is the shape's box.
    static func extent(_ shape: String, size: Double) -> [(Double, Double)] {
        if let points = polygon(shape, size: size) { return points }
        let r = size.squareRoot() / 2
        return [(-r, -r), (r, r)]
    }
}
