// A scene as SVG text: every mark maps to an element directly, groups to <g> with a
// translation. Text is placed as Vega's SVG renderer places it (packages/vega-scenegraph,
// src/marks/text.js): turned about its anchor, the baseline worked out by us rather than left
// to the viewer. Our own code; Foundation only.
import Foundation

public struct SceneSVG {
    public var geometry: SceneGeometry
    /// Drawn behind the chart when the scene has no background of its own.
    public var background: String?

    public init(geometry: SceneGeometry = SceneGeometry(), background: String? = nil) {
        self.geometry = geometry
        self.background = background
    }

    private final class State {
        var out = ""
        var nextID = 0
        func id(_ prefix: String) -> String { nextID += 1; return "\(prefix)\(nextID)" }
    }

    static func n(_ v: Double) -> String {
        guard v.isFinite else { return "0" }
        let r = (v * 1000).rounded() / 1000
        return JSNumber.string(r == 0 ? 0 : r)
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;", options: .literal).replacingOccurrences(of: "<", with: "&lt;", options: .literal)
            .replacingOccurrences(of: ">", with: "&gt;", options: .literal).replacingOccurrences(of: "\"", with: "&quot;", options: .literal)
    }

    /// The d attribute of a path.
    public static func pathData(_ commands: [PathCommand]) -> String {
        var d = ""
        for c in commands {
            switch c {
            case .move(let x, let y): d += "M\(n(x)),\(n(y))"
            case .line(let x, let y): d += "L\(n(x)),\(n(y))"
            case .curve(let a, let b, let c, let e, let x, let y): d += "C\(n(a)),\(n(b)),\(n(c)),\(n(e)),\(n(x)),\(n(y))"
            case .circle(let cx, let cy, let r):
                d += "M\(n(cx + r)),\(n(cy))A\(n(r)),\(n(r)),0,1,1,\(n(cx - r)),\(n(cy))A\(n(r)),\(n(r)),0,1,1,\(n(cx + r)),\(n(cy))Z"
            case .close: d += "Z"
            }
        }
        return d
    }

    public func text(_ scene: Scene) -> String {
        let state = State()
        state.out += "<svg xmlns=\"http://www.w3.org/2000/svg\" version=\"1.1\" width=\"\(SceneSVG.n(scene.width))\" height=\"\(SceneSVG.n(scene.height))\" viewBox=\"0 0 \(SceneSVG.n(scene.width)) \(SceneSVG.n(scene.height))\">\n"
        if let bg = scene.background ?? background {
            state.out += "<rect width=\"\(SceneSVG.n(scene.width))\" height=\"\(SceneSVG.n(scene.height))\" fill=\"\(SceneSVG.escape(bg))\"/>\n"
        }
        state.out += "<g transform=\"translate(\(SceneSVG.n(scene.originX)),\(SceneSVG.n(scene.originY)))\">\n"
        write(scene.root, state)
        state.out += "</g>\n</svg>\n"
        return state.out
    }

    private func paint(_ name: String, _ paint: Paint?, _ state: State) -> String {
        switch paint {
        case nil: return " \(name)=\"none\""
        case .color(let c): return " \(name)=\"\(SceneSVG.escape(c))\""
        case .gradient(let g):
            let id = state.id("gradient")
            state.out += "<defs><linearGradient id=\"\(id)\" x1=\"\(SceneSVG.n(g.x1))\" y1=\"\(SceneSVG.n(g.y1))\" x2=\"\(SceneSVG.n(g.x2))\" y2=\"\(SceneSVG.n(g.y2))\">"
            for s in g.stops { state.out += "<stop offset=\"\(SceneSVG.n(s.offset))\" stop-color=\"\(SceneSVG.escape(s.color))\"/>" }
            state.out += "</linearGradient></defs>\n"
            return " \(name)=\"url(#\(id))\""
        }
    }

    private func style(_ item: SceneItem, _ state: State, fill: Bool = true, stroke: Bool = true) -> String {
        var s = ""
        s += fill ? paint("fill", item.fill, state) : " fill=\"none\""
        if stroke, item.stroke != nil {
            s += paint("stroke", item.stroke, state)
            s += " stroke-width=\"\(SceneSVG.n(item.strokeWidth ?? 1))\""
            if let dash = item.strokeDash, !dash.isEmpty { s += " stroke-dasharray=\"\(dash.map(SceneSVG.n).joined(separator: ","))\"" }
            if let cap = item.strokeCap { s += " stroke-linecap=\"\(SceneSVG.escape(cap))\"" }
            if let o = item.strokeOpacity { s += " stroke-opacity=\"\(SceneSVG.n(o))\"" }
        }
        if let o = item.opacity, o != 1 { s += " opacity=\"\(SceneSVG.n(o))\"" }
        if let o = item.fillOpacity { s += " fill-opacity=\"\(SceneSVG.n(o))\"" }
        return s
    }

    private func write(_ mark: SceneMark, _ state: State) {
        let cls = "mark-\(mark.type.rawValue) role-\(mark.role)" + (mark.name.map { " \(SceneSVG.escape($0))" } ?? "")
        state.out += "<g class=\"\(cls)\">\n"
        switch mark.type {
        case .group:
            for item in mark.items {
                var clipAttr = ""
                if item.clip ?? mark.clip {
                    let id = state.id("clip")
                    state.out += "<defs><clipPath id=\"\(id)\"><rect width=\"\(SceneSVG.n(item.width ?? 0))\" height=\"\(SceneSVG.n(item.height ?? 0))\"/></clipPath></defs>\n"
                    clipAttr = " clip-path=\"url(#\(id))\""
                }
                state.out += "<g transform=\"translate(\(SceneSVG.n(item.x)),\(SceneSVG.n(item.y)))\"\(clipAttr)>\n"
                if item.fill != nil || item.stroke != nil, let w = item.width, let h = item.height {
                    let attrs = style(item, state)
                    state.out += "<rect class=\"background\" width=\"\(SceneSVG.n(w))\" height=\"\(SceneSVG.n(h))\"\(attrs)/>\n"
                }
                for (_, child) in item.marks.enumerated().sorted(by: { ($0.element.zindex, $0.offset) < ($1.element.zindex, $1.offset) }) {
                    write(child, state)
                }
                state.out += "</g>\n"
            }
        case .rect:
            for item in mark.items {
                let attrs = style(item, state)
                var r = ""
                if let c = item.cornerRadius, c > 0 { r = " rx=\"\(SceneSVG.n(c))\" ry=\"\(SceneSVG.n(c))\"" }
                state.out += "<rect x=\"\(SceneSVG.n(item.x))\" y=\"\(SceneSVG.n(item.y))\" width=\"\(SceneSVG.n(item.width ?? 0))\" height=\"\(SceneSVG.n(item.height ?? 0))\"\(r)\(attrs)/>\n"
            }
        case .rule:
            for item in mark.items {
                let attrs = style(item, state, fill: false)
                state.out += "<line x1=\"\(SceneSVG.n(item.x))\" y1=\"\(SceneSVG.n(item.y))\" x2=\"\(SceneSVG.n(item.x2 ?? item.x))\" y2=\"\(SceneSVG.n(item.y2 ?? item.y))\"\(attrs)/>\n"
            }
        case .symbol:
            for item in mark.items {
                let attrs = style(item, state)
                let d = SceneSVG.pathData(SymbolShape.path(item.shape ?? "circle", size: item.size ?? 64, x: item.x, y: item.y))
                state.out += "<path d=\"\(d)\"\(attrs)/>\n"
            }
        case .line:
            guard let first = mark.items.first else { break }
            let attrs = style(first, state, fill: first.fill != nil)
            let d = SceneSVG.pathData(PathShape.line(mark.items, interpolate: Interpolation(rawValue: first.interpolate ?? "linear") ?? .linear))
            state.out += "<path d=\"\(d)\"\(attrs)/>\n"
        case .area:
            guard let first = mark.items.first else { break }
            let attrs = style(first, state)
            let d = SceneSVG.pathData(PathShape.area(mark.items, interpolate: Interpolation(rawValue: first.interpolate ?? "linear") ?? .linear, horizontal: first.orient == "horizontal"))
            state.out += "<path d=\"\(d)\"\(attrs)/>\n"
        case .text:
            for item in mark.items {
                if item.opacity == 0 { continue }
                let value = geometry.textValue(item)
                if value.isEmpty { continue }
                let dx = item.dx ?? 0, dy = (item.dy ?? 0) + SceneGeometry.baselineOffset(item)
                var transform = "translate(\(SceneSVG.n(item.x)),\(SceneSVG.n(item.y)))"
                if let a = item.angle, a != 0 { transform += " rotate(\(SceneSVG.n(a)))" }
                if dx != 0 || dy != 0 { transform += " translate(\(SceneSVG.n(dx)),\(SceneSVG.n(dy)))" }
                let anchor = item.align == "center" ? "middle" : item.align == "right" ? "end" : "start"
                var attrs = " text-anchor=\"\(anchor)\" font-family=\"\(SceneSVG.escape(item.font ?? "sans-serif"))\" font-size=\"\(SceneSVG.n(item.fontSize ?? 11))px\""
                if let w = item.fontWeight { attrs += " font-weight=\"\(SceneSVG.escape(w))\"" }
                if let s = item.fontStyle { attrs += " font-style=\"\(SceneSVG.escape(s))\"" }
                attrs += paint("fill", item.fill ?? .color("#000"), state)
                if let o = item.opacity, o != 1 { attrs += " opacity=\"\(SceneSVG.n(o))\"" }
                if let o = item.fillOpacity { attrs += " fill-opacity=\"\(SceneSVG.n(o))\"" }
                state.out += "<text transform=\"\(transform)\"\(attrs)>\(SceneSVG.escape(value))</text>\n"
            }
        }
        state.out += "</g>\n"
    }
}
