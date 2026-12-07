// Colours as text, the way CSS and d3 write them, and the two interpolations colour scales
// use. Ported from d3-color 3.1.0 (ISC, Copyright 2010-2022 Mike Bostock): src/color.js (reading
// "#rgb", "#rrggbb", "#rrggbbaa", "rgb(…)", "rgba(…)" and the names), src/lab.js (CIELAB and
// HCL); and from d3-interpolate 3.0.1 (ISC, Copyright 2010-2021 Mike Bostock): src/rgb.js,
// src/hcl.js, src/color.js, src/piecewise.js.
import Foundation

public struct ChartColor: Equatable, Sendable {
    /// 0...255, not rounded.
    public var r: Double, g: Double, b: Double
    /// 0...1.
    public var opacity: Double

    public init(r: Double, g: Double, b: Double, opacity: Double = 1) {
        self.r = r; self.g = g; self.b = b; self.opacity = opacity
    }

    /// `nil` for text that is not a colour. "transparent" is black with no opacity.
    public init?(_ text: String) {
        let s = text.trimmingCharacters(in: .whitespaces).lowercased()
        if s.hasPrefix("#") {
            let hex = s.dropFirst()
            guard let v = UInt32(hex, radix: 16) else { return nil }
            switch hex.count {
            case 6: self.init(r: Double(v >> 16 & 0xff), g: Double(v >> 8 & 0xff), b: Double(v & 0xff))
            case 3: self.init(r: Double((v >> 8 & 0xf) * 17), g: Double((v >> 4 & 0xf) * 17), b: Double((v & 0xf) * 17))
            case 8: self.init(r: Double(v >> 24 & 0xff), g: Double(v >> 16 & 0xff), b: Double(v >> 8 & 0xff), opacity: Double(v & 0xff) / 255)
            case 4: self.init(r: Double((v >> 12 & 0xf) * 17), g: Double((v >> 8 & 0xf) * 17), b: Double((v >> 4 & 0xf) * 17), opacity: Double((v & 0xf) * 17) / 255)
            default: return nil
            }
            return
        }
        if s.hasPrefix("rgb"), let open = s.firstIndex(of: "("), s.hasSuffix(")") {
            let parts = s[s.index(after: open)..<s.index(before: s.endIndex)].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 3 || parts.count == 4 else { return nil }
            var v: [Double] = []
            for (i, p) in parts.enumerated() {
                if p.hasSuffix("%"), let n = Double(p.dropLast()) { v.append(i < 3 ? n * 255 / 100 : n / 100) }
                else if let n = Double(p) { v.append(n) }
                else { return nil }
            }
            self.init(r: v[0], g: v[1], b: v[2], opacity: v.count == 4 ? v[3] : 1)
            return
        }
        if s == "transparent" { self.init(r: 0, g: 0, b: 0, opacity: 0); return }
        guard let v = NamedColors.table[s] else { return nil }
        self.init(r: Double(v >> 16 & 0xff), g: Double(v >> 8 & 0xff), b: Double(v & 0xff))
    }

    static func clampi(_ v: Double) -> Int {
        v.isNaN ? 0 : max(0, min(255, Int(D3Array.jsRound(v))))
    }

    /// d3's `rgb.toString()`: "rgb(76, 120, 168)", or "rgba(…)" when not opaque.
    public var css: String {
        let a = opacity.isNaN ? 1 : max(0, min(1, opacity))
        let head = "\(ChartColor.clampi(r)), \(ChartColor.clampi(g)), \(ChartColor.clampi(b))"
        return a == 1 ? "rgb(\(head))" : "rgba(\(head), \(JSNumber.string(a)))"
    }

    // CIELAB (D50) and its polar form.
    static let Xn = 0.96422, Yn = 1.0, Zn = 0.82521
    static let t0 = 4.0 / 29, t1 = 6.0 / 29, t2 = 3 * t1 * t1, t3 = t1 * t1 * t1

    var hcl: (h: Double, c: Double, l: Double) {
        func lrgb(_ x: Double) -> Double { let x = x / 255; return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
        func f(_ t: Double) -> Double { t > ChartColor.t3 ? pow(t, 1.0 / 3) : t / ChartColor.t2 + ChartColor.t0 }
        let r = lrgb(self.r), g = lrgb(self.g), b = lrgb(self.b)
        let y = f((0.2225045 * r + 0.7168786 * g + 0.0606169 * b) / ChartColor.Yn)
        var x = y, z = y
        if !(r == g && g == b) {
            x = f((0.4360747 * r + 0.3850649 * g + 0.1430804 * b) / ChartColor.Xn)
            z = f((0.0139322 * r + 0.0971045 * g + 0.7141733 * b) / ChartColor.Zn)
        }
        let l = 116 * y - 16, a = 500 * (x - y), bb = 200 * (y - z)
        if a == 0, bb == 0 { return (.nan, 0 < l && l < 100 ? 0 : .nan, l) }
        let h = atan2(bb, a) * 180 / .pi
        return (h < 0 ? h + 360 : h, (a * a + bb * bb).squareRoot(), l)
    }

    init(h: Double, c: Double, l: Double, opacity: Double) {
        let hr = (h.isNaN ? 0 : h) * .pi / 180
        let c = c.isNaN ? 0 : c
        let a = cos(hr) * c, b = sin(hr) * c
        func inv(_ t: Double) -> Double { t > ChartColor.t1 ? t * t * t : ChartColor.t2 * (t - ChartColor.t0) }
        func rgb(_ x: Double) -> Double { 255 * (x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055) }
        var y = (l + 16) / 116
        var x = a.isNaN ? y : y + a / 500
        var z = b.isNaN ? y : y - b / 200
        x = ChartColor.Xn * inv(x); y = ChartColor.Yn * inv(y); z = ChartColor.Zn * inv(z)
        self.init(r: rgb(3.1338561 * x - 1.6168667 * y - 0.4906146 * z),
                  g: rgb(-0.9787684 * x + 1.9161415 * y + 0.0334540 * z),
                  b: rgb(0.0719453 * x - 0.2289914 * y + 1.4052427 * z), opacity: opacity)
    }
}

public enum ColorInterpolation: String, Sendable { case rgb, hcl }

public enum D3Interpolate {
    static func linear(_ a: Double, _ b: Double) -> @Sendable (Double) -> Double {
        let d = b - a
        if d == 0 || d.isNaN { let v = a.isNaN ? b : a; return { _ in v } }
        return { a + $0 * d }
    }

    static func hue(_ a: Double, _ b: Double) -> @Sendable (Double) -> Double {
        let d = b - a
        if d == 0 || d.isNaN { let v = a.isNaN ? b : a; return { _ in v } }
        let span = d > 180 || d < -180 ? d - 360 * D3Array.jsRound(d / 360) : d
        return { a + $0 * span }
    }

    public static func rgb(_ start: ChartColor, _ end: ChartColor) -> @Sendable (Double) -> ChartColor {
        let r = linear(start.r, end.r), g = linear(start.g, end.g), b = linear(start.b, end.b), o = linear(start.opacity, end.opacity)
        return { ChartColor(r: r($0), g: g($0), b: b($0), opacity: o($0)) }
    }

    public static func hcl(_ start: ChartColor, _ end: ChartColor) -> @Sendable (Double) -> ChartColor {
        let s = start.hcl, e = end.hcl
        let h = hue(s.h, e.h), c = linear(s.c, e.c), l = linear(s.l, e.l), o = linear(start.opacity, end.opacity)
        return { ChartColor(h: h($0), c: c($0), l: l($0), opacity: o($0)) }
    }

    /// `d3.piecewise(interpolate, colors)`: from the first colour at 0 to the last at 1.
    public static func piecewise(_ colors: [ChartColor], _ type: ColorInterpolation = .rgb) -> @Sendable (Double) -> ChartColor {
        let n = colors.count - 1
        guard n > 0 else { let c = colors.first ?? ChartColor(r: 0, g: 0, b: 0); return { _ in c } }
        let parts = (0..<n).map { type == .rgb ? rgb(colors[$0], colors[$0 + 1]) : hcl(colors[$0], colors[$0 + 1]) }
        return { t in
            let scaled = t * Double(n)
            let i = max(0, min(n - 1, Int(scaled.isNaN ? 0 : scaled.rounded(.down))))
            return parts[i](scaled - Double(i))
        }
    }
}

/// Vega's named colour schemes (packages/vega-scale/src/schemes.js).
public enum ColorScheme {
    static func colors(_ packed: String) -> [String] {
        let c = Array(packed)
        return stride(from: 0, to: c.count - 5, by: 6).map { "#" + String(c[$0..<$0 + 6]) }
    }

    /// The colours of a categorical scheme ("tableau10"); `nil` when there is none of that name.
    public static func discrete(_ name: String) -> [String]? {
        SchemeTables.discrete[name.lowercased()].map(colors)
    }

    /// A continuous scheme ("viridis") as a function from 0...1 to a colour.
    public static func continuous(_ name: String) -> (@Sendable (Double) -> ChartColor)? {
        SchemeTables.continuous[name.lowercased()].map { D3Interpolate.piecewise(colors($0).compactMap(ChartColor.init)) }
    }

    public static var discreteNames: [String] { SchemeTables.discrete.keys.sorted() }
    public static var continuousNames: [String] { SchemeTables.continuous.keys.sorted() }

    /// `quantizeInterpolator`: `count` colours out of a continuous scheme, the ends left out.
    public static func quantize(_ interpolator: (Double) -> ChartColor, _ count: Int) -> [String] {
        (1...max(1, count)).map { interpolator(Double($0) / Double(count + 1)).css }
    }
}
