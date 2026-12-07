// Holding our scene against Vega's scenegraph (as JSON): both are flattened to the same list
// of marks, each with its items in the plot's coordinates, and compared item by item: the same
// marks, as many items, the same positions and sizes within a tolerance, the same texts,
// colours and opacities.
import Foundation
import VegaLite

struct FlatItem {
    var numbers: [String: Double] = [:]
    var strings: [String: String] = [:]
}

struct FlatMark {
    var path: String
    var type: String
    var items: [FlatItem]
}

enum SceneFlattener {
    static let numberKeys = ["x", "y", "x2", "y2", "width", "height", "size", "angle", "fontSize", "opacity", "strokeWidth", "dx", "dy", "limit"]

    /// The members of an item that are compared, by the mark's type.
    static func keys(_ type: String) -> (numbers: [String], strings: [String]) {
        switch type {
        case "rule": return (["x", "y", "x2", "y2", "opacity", "strokeWidth"], ["stroke"])
        case "text": return (["x", "y", "angle", "fontSize", "opacity", "dx", "dy", "limit"], ["text", "align", "baseline", "fill", "fontWeight"])
        case "rect": return (["x", "y", "width", "height", "opacity"], ["fill"])
        case "symbol": return (["x", "y", "size", "opacity"], ["shape", "fill", "stroke"])
        case "line": return (["x", "y"], ["stroke", "defined"])
        case "area": return (["x", "y", "width", "height"], ["fill", "defined"])
        default: return (["x", "y", "width", "height"], [])
        }
    }

    static func color(_ text: String?) -> String {
        guard let text else { return "none" }
        guard let c = ChartColor(text) else { return text }
        if c.opacity == 0 { return "transparent" }
        return c.css
    }

    // Vega's JSON.

    static func flatten(vega root: JSONValue) -> [FlatMark] {
        var out: [FlatMark] = []
        visit(vega: root, path: "", dx: 0, dy: 0, into: &out)
        return out
    }

    static func visit(vega mark: JSONValue, path: String, dx: Double, dy: Double, into out: inout [FlatMark]) {
        let type = mark["marktype"]?.string ?? "?"
        let items = mark["items"]?.array ?? []
        let (numbers, strings) = keys(type)
        var flat: [FlatItem] = []
        for item in items {
            var f = FlatItem()
            for key in numbers {
                // An item without x or y is at its group's corner.
                guard let v = item[key]?.number ?? (key == "x" || key == "y" ? 0 : nil) else { continue }
                f.numbers[key] = v + (key == "x" || key == "x2" ? dx : key == "y" || key == "y2" ? dy : 0)
            }
            for key in strings {
                if key == "fill" || key == "stroke" {
                    if let s = item[key]?.string { f.strings[key] = color(s) } else if item[key]?.members != nil { f.strings[key] = "gradient" }
                } else if key == "defined" {
                    if let b = item[key]?.bool { f.strings[key] = b ? "true" : "false" }
                } else if let s = item[key]?.string { f.strings[key] = s }
                else if let n = item[key]?.number { f.strings[key] = "\(n)" }
            }
            flat.append(f)
        }
        out.append(FlatMark(path: path.isEmpty ? "root" : path, type: type, items: flat))
        guard type == "group" else { return }
        for (i, item) in items.enumerated() {
            let x = dx + (item["x"]?.number ?? 0), y = dy + (item["y"]?.number ?? 0)
            var counts: [String: Int] = [:]
            for child in item["items"]?.array ?? [] {
                let role = child["role"]?.string ?? "?"
                let n = counts[role, default: 0]
                counts[role] = n + 1
                let orient = child["items"]?.array?.first?["orient"]?.string
                let label = role == "axis" ? "axis(\(orient ?? "?"))#\(n)" : "\(role)#\(n)"
                visit(vega: child, path: (path.isEmpty ? "" : path + "[\(i)]/") + label, dx: x, dy: y, into: &out)
            }
        }
    }

    // Our scene.

    static func flatten(scene: Scene) -> [FlatMark] {
        var out: [FlatMark] = []
        visit(ours: scene.root, path: "", dx: 0, dy: 0, into: &out)
        return out
    }

    static func visit(ours mark: SceneMark, path: String, dx: Double, dy: Double, into out: inout [FlatMark]) {
        let type = mark.type.rawValue
        let (numbers, strings) = keys(type)
        var flat: [FlatItem] = []
        for item in mark.items {
            var f = FlatItem()
            let all: [String: Double?] = ["x": item.x + dx, "y": item.y + dy, "x2": item.x2.map { $0 + dx }, "y2": item.y2.map { $0 + dy }, "width": item.width, "height": item.height,
                                          "size": item.size, "angle": item.angle, "fontSize": item.fontSize, "opacity": item.opacity, "strokeWidth": item.strokeWidth,
                                          "dx": item.dx, "dy": item.dy, "limit": item.limit]
            for key in numbers { if let v = all[key] ?? nil { f.numbers[key] = v } }
            for key in strings {
                switch key {
                case "fill":
                    if case .gradient = item.fill { f.strings[key] = "gradient" } else if let c = item.fill?.colorText { f.strings[key] = color(c) }
                case "stroke": if let c = item.stroke?.colorText { f.strings[key] = color(c) }
                case "text": if let t = item.text { f.strings[key] = t }
                case "align": if let t = item.align { f.strings[key] = t }
                case "baseline": if let t = item.baseline { f.strings[key] = t }
                case "fontWeight": if let t = item.fontWeight { f.strings[key] = t }
                case "shape": if let t = item.shape { f.strings[key] = t }
                case "defined": if let d = item.defined { f.strings[key] = d ? "true" : "false" }
                default: break
                }
            }
            flat.append(f)
        }
        out.append(FlatMark(path: path.isEmpty ? "root" : path, type: type, items: flat))
        guard mark.type == .group else { return }
        for (i, item) in mark.items.enumerated() {
            var counts: [String: Int] = [:]
            for child in item.marks {
                let n = counts[child.role, default: 0]
                counts[child.role] = n + 1
                let label = child.role == "axis" ? "axis(\(child.orient ?? "?"))#\(n)" : "\(child.role)#\(n)"
                visit(ours: child, path: (path.isEmpty ? "" : path + "[\(i)]/") + label, dx: dx + item.x, dy: dy + item.y, into: &out)
            }
        }
    }

    // The comparison.

    static let defaults: [String: Double] = ["opacity": 1, "angle": 0, "dx": 0, "dy": 0, "strokeWidth": 1]

    static func compare(ours: [FlatMark], vega: [FlatMark], tolerance: Double = 0.05) -> [String] {
        var differences: [String] = []
        let oursByPath = Dictionary(ours.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        let vegaByPath = Dictionary(vega.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        for v in vega where oursByPath[v.path] == nil { differences.append("missing mark \(v.path) (\(v.type), \(v.items.count) items)") }
        for o in ours where vegaByPath[o.path] == nil { differences.append("extra mark \(o.path) (\(o.type), \(o.items.count) items)") }
        for v in vega {
            guard let o = oursByPath[v.path] else { continue }
            if o.type != v.type { differences.append("\(v.path): type \(o.type), Vega's is \(v.type)"); continue }
            if o.items.count != v.items.count { differences.append("\(v.path): \(o.items.count) items, Vega has \(v.items.count)"); continue }
            let (numbers, strings) = keys(v.type)
            var reported = 0
            for (i, (a, b)) in zip(o.items, v.items).enumerated() {
                for key in numbers {
                    // A rule's missing end is its beginning; a text's missing limit is none.
                    var x = a.numbers[key], y = b.numbers[key]
                    if key == "x2" { x = x ?? a.numbers["x"]; y = y ?? b.numbers["x"] }
                    if key == "y2" { x = x ?? a.numbers["y"]; y = y ?? b.numbers["y"] }
                    if let d = defaults[key] { x = x ?? d; y = y ?? d }
                    if key == "fontSize" { x = x ?? 11; y = y ?? 11 }
                    if v.type == "symbol", key == "size" { x = x ?? 64; y = y ?? 64 }
                    if v.type == "group", key == "x" || key == "y" { x = x ?? 0; y = y ?? 0 }
                    if x == nil, y == nil { continue }
                    // Hidden labels need not agree on anything but being hidden.
                    if v.type == "text", key != "opacity", (a.numbers["opacity"] ?? 1) == 0, (b.numbers["opacity"] ?? 1) == 0 { continue }
                    guard let x, let y, abs(x - y) <= tolerance + 1e-6 * max(abs(x), abs(y)) else {
                        if reported < 3 { differences.append("\(v.path)[\(i)].\(key): \(x.map { "\($0)" } ?? "none"), Vega's is \(y.map { "\($0)" } ?? "none")") }
                        reported += 1
                        continue
                    }
                }
                for key in strings {
                    var x = a.strings[key], y = b.strings[key]
                    if key == "fontWeight" { x = x ?? "normal"; y = y ?? "normal" }
                    if key == "defined" { x = x ?? "true"; y = y ?? "true" }
                    if key == "shape" { x = x ?? "circle"; y = y ?? "circle" }
                    if key == "fill" || key == "stroke" {
                        x = x ?? "none"; y = y ?? "none"
                        // Not drawn either way.
                        if x == "transparent" { x = "none" }
                        if y == "transparent" { y = "none" }
                        // Only the first point of a line or area carries what is drawn.
                        if v.type == "line" || v.type == "area", i > 0 { continue }
                    }
                    if key == "align", v.type == "text" { x = x ?? "left"; y = y ?? "left" }
                    if key == "baseline", v.type == "text" { x = x ?? "alphabetic"; y = y ?? "alphabetic" }
                    if x != y {
                        if reported < 3 { differences.append("\(v.path)[\(i)].\(key): \(x ?? "none"), Vega's is \(y ?? "none")") }
                        reported += 1
                    }
                }
            }
            if reported > 3 { differences.append("\(v.path): \(reported - 3) more differences") }
        }
        return differences
    }
}
