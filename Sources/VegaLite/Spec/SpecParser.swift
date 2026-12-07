// Reading a Vega-Lite spec. Every member is either understood or reported: an unknown name
// with the names that are possible there, a part of Vega-Lite that is not drawn yet with what
// to write instead. All problems of a spec are collected and thrown together, so that one
// repair can fix them all.
import Foundation

extension VegaLiteSpec {
    /// Reads a spec from JSON text. Throws `SpecError` with every problem found.
    public init(json text: String) throws {
        let value: JSONValue
        do { value = try JSONValue(parsing: text) } catch let e as JSONValue.ParseError {
            throw SpecError([.init(path: "", message: "the spec is not valid JSON: \(e.description)")])
        }
        try self.init(json: value)
    }

    public init(json value: JSONValue) throws {
        var reader = SpecReader()
        let spec = reader.spec(value)
        if !reader.issues.isEmpty { throw SpecError(reader.issues) }
        self = spec!
    }
}

func listed(_ names: [String]) -> String { names.joined(separator: ", ") }

/// The candidate nearest to `name` when it is near enough to be a slip of the pen.
func nearest(_ name: String, in candidates: [String]) -> String? {
    // Edits to get from one to the other; two neighbouring letters swapped count as one.
    func distance(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var d = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in 0...a.count { d[i][0] = i }
        for j in 0...b.count { d[0][j] = j }
        for i in 1...a.count {
            for j in 1...b.count {
                d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] { d[i][j] = min(d[i][j], d[i - 2][j - 2] + 1) }
            }
        }
        return d[a.count][b.count]
    }
    let n = Array(name.lowercased())
    var best: (String, Int)?
    for c in candidates {
        let d = distance(n, Array(c.lowercased()))
        if best == nil || d < best!.1 { best = (c, d) }
    }
    guard let best, best.1 <= max(1, n.count / 3) else { return nil }
    return best.0
}

func unknownName(_ what: String, _ name: String, _ plural: String, _ candidates: [String]) -> String {
    var message = "unknown \(what) '\(name)'"
    if let near = nearest(name, in: candidates), near != name { message += " (did you mean '\(near)'?)" }
    return message + "; \(plural) are \(listed(candidates))"
}

struct SpecReader {
    var issues: [SpecError.Issue] = []
    var notes: [String] = []
    /// A channel could not be read: what the encoding lacks is not said on top of that.
    var hasUnreadChannel = false

    mutating func fail(_ path: String, _ message: String) {
        issues.append(.init(path: path, message: message))
    }

    static let notDrawn: [String: String] = [
        "transform": "transforms are not supported yet; use aggregate, bin and timeUnit inside the encoding, or compute the rows in SQL first",
        "facet": "facets (small multiples) are not supported yet; draw one chart, or use color to tell groups apart",
        "repeat": "repeat is not supported yet; draw one chart per field",
        "concat": "concatenated charts are not supported yet; draw one chart, or use layer to draw marks over each other",
        "hconcat": "concatenated charts are not supported yet; draw one chart, or use layer to draw marks over each other",
        "vconcat": "concatenated charts are not supported yet; draw one chart, or use layer to draw marks over each other",
        "params": "parameters and selections are not supported yet; leave them out",
        "selection": "selections are not supported yet; leave them out",
        "projection": "map projections are not supported yet",
        "resolve": "resolve is not supported yet; layers share their scales",
        "datasets": "datasets is not supported; put the rows in data.values, or name a result with data.name",
        "autosize": "autosize is not supported; set width and height, as numbers or \"container\"",
        "spec": "a nested spec (as under facet or repeat) is not supported yet",
        "view": "view is not supported; leave it out",
        "bounds": "bounds is not supported; leave it out",
        "align": "align belongs to concatenated charts, which are not supported yet",
        "center": "center belongs to concatenated charts, which are not supported yet",
        "spacing": "spacing belongs to concatenated charts, which are not supported yet",
    ]
    static let topLevel = ["$schema", "title", "description", "name", "width", "height", "data", "mark", "encoding", "layer", "config", "background", "padding", "usermeta"]
    static let otherMarks: [String: String] = [
        "arc": "pie and donut charts (arc) are not supported yet; a bar chart shows the same shares",
        "boxplot": "box plots are not supported yet; a histogram (bar with a binned x and a count on y) shows a distribution",
        "errorbar": "error bars are not supported yet", "errorband": "error bands are not supported yet",
        "geoshape": "maps (geoshape) are not supported yet", "image": "image marks are not supported",
        "trail": "trail is not supported yet; use line",
    ]
    static let otherChannels: [String: String] = [
        "row": "facets (row) are not supported yet; use color to tell groups apart", "column": "facets (column) are not supported yet; use color to tell groups apart",
        "facet": "facets are not supported yet; use color to tell groups apart",
        "fill": "the fill channel is not supported; use color", "stroke": "the stroke channel is not supported; use color",
        "theta": "theta belongs to arc marks (pie charts), which are not supported yet", "radius": "radius belongs to arc marks, which are not supported yet",
        "theta2": "theta2 belongs to arc marks, which are not supported yet", "radius2": "radius2 belongs to arc marks, which are not supported yet",
        "xOffset": "xOffset (grouped bars) is not supported yet; stack the bars with color", "yOffset": "yOffset (grouped bars) is not supported yet; stack the bars with color",
        "strokeWidth": "the strokeWidth channel is not supported; set strokeWidth in the mark", "strokeDash": "the strokeDash channel is not supported; use color to tell lines apart",
        "fillOpacity": "the fillOpacity channel is not supported; use opacity", "strokeOpacity": "the strokeOpacity channel is not supported; use opacity",
        "angle": "the angle channel is not supported; set angle in the mark", "href": "links are not supported", "url": "image marks are not supported",
        "key": "key is not supported; leave it out", "latitude": "maps are not supported yet", "longitude": "maps are not supported yet",
        "latitude2": "maps are not supported yet", "longitude2": "maps are not supported yet", "xError": "error bars are not supported yet", "yError": "error bars are not supported yet",
        "xError2": "error bars are not supported yet", "yError2": "error bars are not supported yet", "description": "the description channel is not supported; leave it out",
    ]

    mutating func spec(_ value: JSONValue) -> VegaLiteSpec? {
        guard let members = value.members else {
            fail("", "a spec is a JSON object with \"mark\" and \"encoding\" (or \"layer\"); this is \(value.kindName)")
            return nil
        }
        var title: String?
        var width: SizeSpec?, height: SizeSpec?
        var data = DataSpec.supplied
        var sharedEncoding: JSONValue?
        var mark: JSONValue?
        var layer: JSONValue?
        for (key, v) in members {
            switch key {
            case "$schema", "description", "name", "usermeta": break
            case "title": title = self.title(v, "title")
            case "width": width = size(v, "width")
            case "height": height = size(v, "height")
            case "data": data = self.data(v)
            case "mark": mark = v
            case "encoding": sharedEncoding = v
            case "layer": layer = v
            case "config": notes.append("config is not used: the chart is drawn in the app's own style")
            case "background": notes.append("background is not used: the chart is drawn on the window's background")
            case "padding": notes.append("padding is not used")
            default:
                if let why = SpecReader.notDrawn[key] { fail(key, why) }
                else { fail(key, unknownName("member", key, "the members of a spec", ["data", "mark", "encoding", "layer", "title", "width", "height"])) }
            }
        }
        var layers: [ViewSpec] = []
        if let layer {
            if mark != nil { fail("mark", "a spec has either \"mark\" or \"layer\", not both; put this mark into the layer list") }
            guard let items = layer.array else { fail("layer", "layer is a list of views, each with a mark and an encoding; this is \(layer.kindName)"); return nil }
            if items.isEmpty { fail("layer", "layer is empty; give at least one view with a mark") }
            for (i, item) in items.enumerated() {
                let path = "layer[\(i)]"
                guard let m = item.members else { fail(path, "a layer is an object with a mark and an encoding; this is \(item.kindName)"); continue }
                var layerMark: JSONValue?, layerEncoding: JSONValue?
                for (key, v) in m {
                    switch key {
                    case "mark": layerMark = v
                    case "encoding": layerEncoding = v
                    case "name", "description": break
                    case "data": fail("\(path).data", "a layer with data of its own is not supported yet; all layers draw the spec's data")
                    case "layer": fail("\(path).layer", "layers inside layers are not supported; put all views into one layer list")
                    case "title", "width", "height": fail("\(path).\(key)", "\(key) belongs to the spec, not to a layer")
                    default:
                        if let why = SpecReader.notDrawn[key] { fail("\(path).\(key)", why) }
                        else { fail("\(path).\(key)", unknownName("member", key, "the members of a layer", ["mark", "encoding"])) }
                    }
                }
                guard let layerMark else { fail(path, "this layer has no mark; marks are \(listed(MarkKind.allCases.map(\.rawValue)))"); continue }
                guard let m = self.mark(layerMark, "\(path).mark") else { continue }
                var encoding = sharedEncoding.map { self.encoding($0, "encoding", m.kind) } ?? [:]
                if let layerEncoding {
                    for (channel, defs) in self.encoding(layerEncoding, "\(path).encoding", m.kind) { encoding[channel] = defs }
                }
                layers.append(ViewSpec(mark: m, encoding: encoding))
            }
        } else if let mark {
            if let m = self.mark(mark, "mark") {
                let encoding = sharedEncoding.map { self.encoding($0, "encoding", m.kind) } ?? [:]
                layers.append(ViewSpec(mark: m, encoding: encoding))
            }
        } else {
            fail("", "the spec has no mark; add \"mark\" (one of \(listed(MarkKind.allCases.map(\.rawValue)))) and \"encoding\"")
        }
        for (i, view) in layers.enumerated() {
            check(view, layers.count > 1 || layer != nil ? "layer[\(i)]." : "")
        }
        guard issues.isEmpty else { return nil }
        return VegaLiteSpec(title: title, width: width, height: height, data: data, layers: layers, notes: notes, json: value)
    }

    mutating func title(_ v: JSONValue, _ path: String) -> String? {
        if let s = v.string { return s }
        if v.isNull { return nil }
        if let m = v.members {
            var text: String?
            for (key, value) in m {
                if key == "text", let s = value.string { text = s }
                else if key == "text" { fail("\(path).text", "the title's text is text; this is \(value.kindName)") }
                else { fail("\(path).\(key)", "only the title's text is supported; write \"title\": \"…\"") }
            }
            return text
        }
        fail(path, "title is text; this is \(v.kindName)")
        return nil
    }

    mutating func size(_ v: JSONValue, _ path: String) -> SizeSpec? {
        if let n = v.number {
            if n > 0, n <= 10_000 { return .points(n) }
            fail(path, "\(path) is a number of points above 0, or \"container\"; this is \(JSNumber.string(n))")
            return nil
        }
        if v.string == "container" { return .container }
        if v.members != nil { fail(path, "\(path) as an object (a step per category) is not supported; give a number, or \"container\", or leave it out") }
        else { fail(path, "\(path) is a number, or \"container\"; this is \(v.kindName)") }
        return nil
    }

    static func dataValue(_ v: JSONValue) -> DataValue? {
        switch v {
        case .null: return .null
        case .bool(let b): return .bool(b)
        case .number(let n): return .number(n)
        case .string(let s): return .string(s)
        default: return nil
        }
    }

    mutating func data(_ v: JSONValue) -> DataSpec {
        guard let m = v.members else {
            fail("data", "data is an object: {\"values\": [rows]} or {\"name\": \"a result's name\"}; this is \(v.kindName)")
            return .supplied
        }
        var out = DataSpec.supplied
        for (key, value) in m {
            switch key {
            case "values":
                guard let rows = value.array else { fail("data.values", "data.values is a list of rows, each an object of column names and values; this is \(value.kindName)"); continue }
                var columns: [String] = [], seen = Set<String>()
                var parsed: [DataRow] = []
                parsed.reserveCapacity(rows.count)
                for (i, row) in rows.enumerated() {
                    guard let cells = row.members else {
                        fail("data.values[\(i)]", "a row is an object of column names and values, like {\"region\": \"North\", \"revenue\": 12}; this is \(row.kindName)")
                        break
                    }
                    var r = DataRow(minimumCapacity: cells.count)
                    for (name, cell) in cells {
                        if seen.insert(name).inserted { columns.append(name) }
                        if let d = SpecReader.dataValue(cell) { r[name] = d }
                        else { r[name] = .string(cell.text()) }
                    }
                    parsed.append(r)
                }
                out = .values(parsed, columns: columns)
            case "name":
                if let s = value.string { out = .named(s) } else { fail("data.name", "data.name is the name of a result, as text; this is \(value.kindName)") }
            case "url":
                fail("data.url", "a chart cannot read a file or an address; put the rows in data.values, or name a result with data.name")
            case "format":
                fail("data.format", "data.format is not supported; rows are given as they are in data.values")
            default:
                fail("data.\(key)", unknownName("member", key, "the members of data", ["values", "name"]))
            }
        }
        return out
    }

    // MARK: mark

    static let markProperties = ["type", "color", "fill", "stroke", "opacity", "fillOpacity", "strokeOpacity", "size", "strokeWidth", "strokeDash", "interpolate", "filled", "orient",
                                 "shape", "align", "baseline", "dx", "dy", "fontSize", "fontWeight", "angle", "text", "cornerRadius", "thickness", "tooltip", "point", "clip"]

    mutating func mark(_ v: JSONValue, _ path: String) -> MarkDef? {
        func kind(_ name: String, _ path: String, _ me: inout SpecReader) -> MarkKind? {
            if let k = MarkKind(rawValue: name) { return k }
            if let why = SpecReader.otherMarks[name] { me.fail(path, "\(why); marks are \(listed(MarkKind.allCases.map(\.rawValue)))") }
            else { me.fail(path, unknownName("mark", name, "marks", MarkKind.allCases.map(\.rawValue))) }
            return nil
        }
        if let name = v.string { return kind(name, path, &self).map { MarkDef(kind: $0) } }
        guard let m = v.members else {
            fail(path, "mark is a name (one of \(listed(MarkKind.allCases.map(\.rawValue)))) or an object with \"type\"; this is \(v.kindName)")
            return nil
        }
        guard let type = v["type"]?.string else {
            fail(path, "the mark has no \"type\"; marks are \(listed(MarkKind.allCases.map(\.rawValue)))")
            return nil
        }
        guard let k = kind(type, "\(path).type", &self) else { return nil }
        var def = MarkDef(kind: k)
        for (key, value) in m {
            let p = "\(path).\(key)"
            switch key {
            case "type": break
            case "color": def.color = color(value, p)
            case "fill": def.fill = color(value, p)
            case "stroke": def.stroke = color(value, p)
            case "opacity": def.opacity = number(value, p, 0...1)
            case "fillOpacity": def.fillOpacity = number(value, p, 0...1)
            case "strokeOpacity": def.strokeOpacity = number(value, p, 0...1)
            case "size": def.size = number(value, p, 0...1_000_000)
            case "strokeWidth": def.strokeWidth = number(value, p, 0...1000)
            case "strokeDash":
                if let a = value.array, a.allSatisfy({ $0.number != nil }) { def.strokeDash = a.compactMap(\.number) }
                else { fail(p, "strokeDash is a list of numbers, like [4, 2]") }
            case "interpolate":
                if let s = value.string, let i = Interpolation(rawValue: s) { def.interpolate = i }
                else { fail(p, unknownName("interpolation", value.string ?? value.text(), "interpolations", Interpolation.allCases.map(\.rawValue))) }
            case "filled": def.filled = bool(value, p)
            case "orient":
                if let s = value.string, s == "horizontal" || s == "vertical" { def.orient = s } else { fail(p, "orient is \"horizontal\" or \"vertical\"") }
            case "shape":
                if let s = value.string, SymbolShape.names.contains(s) { def.shape = s }
                else { fail(p, unknownName("shape", value.string ?? value.text(), "shapes", SymbolShape.names)) }
            case "align":
                if let s = value.string, ["left", "center", "right"].contains(s) { def.align = s } else { fail(p, "align is \"left\", \"center\" or \"right\"") }
            case "baseline":
                if let s = value.string, ["top", "middle", "bottom", "alphabetic"].contains(s) { def.baseline = s } else { fail(p, "baseline is \"top\", \"middle\", \"bottom\" or \"alphabetic\"") }
            case "dx": def.dx = number(value, p, -10_000...10_000)
            case "dy": def.dy = number(value, p, -10_000...10_000)
            case "fontSize": def.fontSize = number(value, p, 1...500)
            case "fontWeight":
                if let s = value.string, s == "bold" || s == "normal" { def.fontWeight = s }
                else if let n = value.number { def.fontWeight = n >= 600 ? "bold" : "normal" }
                else { fail(p, "fontWeight is \"normal\" or \"bold\"") }
            case "angle": def.angle = number(value, p, -360...360)
            case "text":
                if let s = value.string { def.text = s } else { fail(p, "text is text; this is \(value.kindName)") }
            case "cornerRadius": def.cornerRadius = number(value, p, 0...1000)
            case "thickness": def.thickness = number(value, p, 0...1000)
            case "tooltip": break  // a pointer over a mark always reads it out
            case "clip": if bool(value, p) == true { fail(p, "clip is not supported; set the scale's domain so that the marks fit") }
            case "point":
                if value.bool == false || value.isNull { break }
                fail(p, "points on a line are drawn as a layer: \"layer\": [{\"mark\": \"line\"}, {\"mark\": \"point\"}] with the encoding beside the layer list")
            default:
                fail(p, unknownName("mark property", key, "the properties of a mark that are supported", SpecReader.markProperties.filter { $0 != "point" && $0 != "clip" }))
            }
        }
        return def
    }

    mutating func color(_ v: JSONValue, _ path: String) -> String? {
        guard let s = v.string else { fail(path, "a colour is text, like \"steelblue\" or \"#4c78a8\"; this is \(v.kindName)"); return nil }
        guard ChartColor(s) != nil else { fail(path, "'\(s)' is not a colour; write a CSS colour name or #rrggbb"); return nil }
        return s
    }

    mutating func number(_ v: JSONValue, _ path: String, _ range: ClosedRange<Double>) -> Double? {
        guard let n = v.number else { fail(path, "this is a number; it is \(v.kindName)"); return nil }
        guard range.contains(n) else { fail(path, "this is a number from \(JSNumber.string(range.lowerBound)) to \(JSNumber.string(range.upperBound)); it is \(JSNumber.string(n))"); return nil }
        return n
    }

    mutating func bool(_ v: JSONValue, _ path: String) -> Bool? {
        guard let b = v.bool else { fail(path, "this is true or false; it is \(v.kindName)"); return nil }
        return b
    }

    // MARK: encoding

    mutating func encoding(_ v: JSONValue, _ path: String, _ mark: MarkKind) -> [Channel: [ChannelDef]] {
        guard let m = v.members else {
            fail(path, "encoding is an object of channels (\(listed(Channel.allCases.map(\.rawValue)))); this is \(v.kindName)")
            return [:]
        }
        var out: [Channel: [ChannelDef]] = [:]
        for (key, value) in m {
            let p = "\(path).\(key)"
            guard let channel = Channel(rawValue: key) else {
                if let why = SpecReader.otherChannels[key] { fail(p, why) }
                else { fail(p, unknownName("channel", key, "channels", Channel.allCases.map(\.rawValue))) }
                continue
            }
            if let list = value.array {
                guard channel == .tooltip || channel == .detail || channel == .order else {
                    fail(p, "\(key) takes one definition, not a list")
                    continue
                }
                let defs = list.enumerated().compactMap { channelDef($0.element, "\(p)[\($0.offset)]", channel) }
                if defs.count < list.count { hasUnreadChannel = true }
                out[channel] = defs
            } else if value.isNull {
                if channel != .tooltip { fail(p, "\(key) is null; leave the channel out instead") }
            } else if let def = channelDef(value, p, channel) {
                out[channel] = [def]
            } else {
                hasUnreadChannel = true
            }
        }
        return out
    }

    static let channelProperties = ["field", "type", "aggregate", "bin", "timeUnit", "sort", "stack", "scale", "axis", "legend", "title", "value", "datum"]

    mutating func channelDef(_ v: JSONValue, _ path: String, _ channel: Channel) -> ChannelDef? {
        guard let m = v.members else {
            fail(path, "a channel is an object like {\"field\": \"revenue\", \"type\": \"quantitative\"}; this is \(v.kindName)")
            return nil
        }
        var def = ChannelDef()
        var ok = true
        for (key, value) in m {
            let p = "\(path).\(key)"
            switch key {
            case "field":
                if let s = value.string { def.field = s }
                else if value.members != nil { fail(p, "a field is a column's name as text; repeat is not supported") ; ok = false }
                else { fail(p, "a field is a column's name as text; this is \(value.kindName)"); ok = false }
            case "type":
                if let s = value.string, let t = FieldType(rawValue: s) { def.type = t }
                else {
                    let short = ["q": "quantitative", "t": "temporal", "n": "nominal", "o": "ordinal"]
                    if let s = value.string, let full = short[s.lowercased()] { fail(p, "write the type in full: '\(full)'") }
                    else if value.string == "geojson" { fail(p, "maps are not supported yet; types are \(listed(FieldType.allCases.map(\.rawValue)))") }
                    else { fail(p, unknownName("type", value.string ?? value.text(), "types", FieldType.allCases.map(\.rawValue))) }
                    ok = false
                }
            case "aggregate":
                if let s = value.string, let op = AggregateOp(rawValue: s == "average" ? "mean" : s) { def.aggregate = op }
                else if value.members != nil { fail(p, "argmin and argmax are not supported; aggregates are \(listed(AggregateOp.allCases.map(\.rawValue)))"); ok = false }
                else {
                    let names = AggregateOp.allCases.map(\.rawValue)
                    let known = ["distinct", "valid", "missing", "variance", "variancep", "stdev", "stdevp", "stderr", "q1", "q3", "ci0", "ci1", "product", "values", "exponential"]
                    if let s = value.string, known.contains(s) { fail(p, "the aggregate '\(s)' is not supported yet; aggregates are \(listed(names)). Compute it in SQL and chart the result") }
                    else { fail(p, unknownName("aggregate", value.string ?? value.text(), "aggregates", names)) }
                    ok = false
                }
            case "bin":
                if value.bool == true { def.bin = BinDef() }
                else if value.bool == false || value.isNull { break }
                else if let bm = value.members {
                    var bin = BinDef()
                    for (bk, bv) in bm {
                        switch bk {
                        case "maxbins":
                            if let n = number(bv, "\(p).maxbins", 1...1000) { bin.maxbins = Int(n) }
                        case "step":
                            if let n = number(bv, "\(p).step", Double.leastNonzeroMagnitude...Double.greatestFiniteMagnitude) { bin.step = n }
                        default: fail("\(p).\(bk)", unknownName("bin property", bk, "the properties of bin that are supported", ["maxbins", "step"]))
                        }
                    }
                    def.bin = bin
                } else if value.string == "binned" {
                    fail(p, "\"binned\" (data that is binned already) is not supported; draw bars with x and x2 instead"); ok = false
                } else { fail(p, "bin is true, or an object like {\"maxbins\": 20}"); ok = false }
            case "timeUnit":
                if let s = value.string, let unit = TimeUnit(s) { def.timeUnit = unit }
                else if let s = value.string, s.hasPrefix("utc") { fail(p, "UTC time units are not supported; times are shown in local time, so write '\(s.dropFirst(3))'"); ok = false }
                else if value.members != nil { fail(p, "timeUnit as an object is not supported; write a name such as \"yearmonth\""); ok = false }
                else { fail(p, unknownName("time unit", value.string ?? value.text(), "time units", TimeUnit.names)); ok = false }
            case "sort": def.sort = sort(value, p)
            case "stack":
                if value.isNull || value.bool == false { def.stack = StackMode.none }
                else if value.bool == true || value.string == "zero" { def.stack = .zero }
                else if value.string == "normalize" { def.stack = .normalize }
                else if value.string == "center" { fail(p, "stack \"center\" (a streamgraph) is not supported yet; stack is \"zero\", \"normalize\" or null") }
                else { fail(p, "stack is \"zero\", \"normalize\" or null") }
            case "scale": def.scale = scale(value, p, channel)
            case "axis": def.axis = axis(value, p, channel)
            case "legend": def.legend = legend(value, p, channel)
            case "title":
                if let s = value.string { def.title = .some(s) }
                else if value.isNull { def.title = .some(nil) }
                else { fail(p, "title is text or null; this is \(value.kindName)") }
            case "value":
                if let d = SpecReader.dataValue(value), !d.isNull { def.value = d } else { fail(p, "value is a number or text") }
            case "datum":
                if let d = SpecReader.dataValue(value), !d.isNull { def.datum = d }
                else { fail(p, "datum is a number or text (a date as \"2024-03-01\")") }
            case "condition": fail(p, "conditions belong to selections, which are not supported yet; leave it out")
            case "impute": fail(p, "impute is not supported; fill the gaps in SQL")
            case "format":
                if channel == .text || channel == .tooltip { fail(p, "format on \(channel.rawValue) is not supported yet; round the values in SQL") }
                else { fail(p, "format belongs to the axis: \"axis\": {\"format\": \"…\"}") }
            case "bandPosition", "band": fail(p, "\(key) is not supported; leave it out")
            default: fail(p, unknownName("member", key, "the members of a channel", SpecReader.channelProperties))
            }
        }
        return ok ? def : nil
    }

    mutating func sort(_ v: JSONValue, _ path: String) -> SortDef? {
        if v.isNull { return SortDef.none }
        if let s = v.string {
            if s == "ascending" { return .ascending }
            if s == "descending" { return .descending }
            let descending = s.hasPrefix("-")
            if let c = Channel(rawValue: descending ? String(s.dropFirst()) : s), c == .x || c == .y || c == .color || c == .size || c == .opacity { return .channel(c, descending: descending) }
            fail(path, "sort is \"ascending\", \"descending\", a channel (\"x\", \"-y\", \"color\"), a list of values in the order wanted, or null for the order of the data; this is '\(s)'")
            return nil
        }
        if let a = v.array {
            let values = a.compactMap(SpecReader.dataValue)
            if values.count == a.count { return .values(values) }
            fail(path, "a sort list holds the values in the order wanted (numbers or text)")
            return nil
        }
        if let m = v.members {
            var field: String?, op: AggregateOp?, descending = false, encoding: Channel?
            for (key, value) in m {
                switch key {
                case "field": field = value.string
                case "op":
                    if let s = value.string, let o = AggregateOp(rawValue: s == "average" ? "mean" : s) { op = o }
                    else { fail("\(path).op", unknownName("aggregate", value.string ?? value.text(), "aggregates", AggregateOp.allCases.map(\.rawValue))) }
                case "order":
                    if value.string == "descending" { descending = true }
                    else if value.string != "ascending", !value.isNull { fail("\(path).order", "order is \"ascending\" or \"descending\"") }
                case "encoding":
                    if let s = value.string, let c = Channel(rawValue: s) { encoding = c } else { fail("\(path).encoding", "encoding names a channel, like \"y\"") }
                default: fail("\(path).\(key)", unknownName("member", key, "the members of sort", ["field", "op", "order", "encoding"]))
                }
            }
            if let encoding { return .channel(encoding, descending: descending) }
            if let field { return .field(field, op: op, descending: descending) }
            if op == .count { return .field("", op: .count, descending: descending) }
            fail(path, "a sort object names a field: {\"field\": \"revenue\", \"op\": \"sum\", \"order\": \"descending\"}")
            return nil
        }
        fail(path, "sort is \"ascending\", \"descending\", a channel (\"x\", \"-y\"), a list of values, or null")
        return nil
    }

    mutating func scale(_ v: JSONValue, _ path: String, _ channel: Channel) -> ScaleDef? {
        guard let m = v.members else {
            if v.isNull { fail(path, "\"scale\": null (unscaled values) is not supported; use \"value\" for one colour or size for all marks") }
            else { fail(path, "scale is an object like {\"type\": \"log\"} or {\"zero\": false}; this is \(v.kindName)") }
            return nil
        }
        guard channel.hasScale else { fail(path, "\(channel.rawValue) has no scale"); return nil }
        var def = ScaleDef()
        for (key, value) in m {
            let p = "\(path).\(key)"
            switch key {
            case "type":
                let names = ScaleKind.allCases.map(\.rawValue).filter { $0 != "pow" }
                if let s = value.string, let k = ScaleKind(rawValue: s), k != .pow { def.type = k }
                else if let s = value.string, ["symlog", "utc", "quantile", "quantize", "threshold", "bin-ordinal", "pow"].contains(s) { fail(p, "the scale type '\(s)' is not supported yet; scale types are \(listed(names))") }
                else { fail(p, unknownName("scale type", value.string ?? value.text(), "scale types", names)) }
            case "domain":
                if let a = value.array {
                    let values = a.compactMap(SpecReader.dataValue)
                    if values.count == a.count, !values.isEmpty { def.domain = values }
                    else { fail(p, "a domain is a list of values: [min, max] for numbers and dates, the categories for the others") }
                } else { fail(p, "a domain is a list of values: [min, max] for numbers and dates, the categories for the others") }
            case "zero": def.zero = bool(value, p)
            case "nice":
                if let b = value.bool { def.nice = b } else { fail(p, "nice is true or false") }
            case "scheme":
                let name = value.string ?? value["name"]?.string
                if let name {
                    if ColorScheme.discrete(name) != nil || ColorScheme.continuous(name) != nil { def.scheme = name }
                    else { fail(p, unknownName("colour scheme", name, "schemes", ColorScheme.discreteNames + ["blues", "greens", "oranges", "reds", "purples", "greys", "viridis", "magma", "inferno", "plasma", "turbo", "yellowgreenblue", "redyellowblue", "blueorange"])) }
                    if value.members != nil, value.members!.contains(where: { $0.key != "name" }) { fail(p, "only the scheme's name is supported") }
                } else { fail(p, "scheme is the name of a colour scheme, like \"tableau10\" or \"viridis\"") }
                if channel != .color { fail(p, "a scheme belongs to the color channel") }
            case "range":
                if let a = value.array, !a.isEmpty {
                    if channel == .color {
                        let colors = a.compactMap { color($0, p) }
                        if colors.count == a.count { def.range = colors.map(DataValue.string) }
                    } else if channel == .size || channel == .opacity, a.count == 2, a.allSatisfy({ $0.number != nil }) {
                        def.range = a.compactMap { $0.number.map(DataValue.number) }
                    } else if channel == .shape, a.allSatisfy({ $0.string.map(SymbolShape.names.contains) == true }) {
                        def.range = a.compactMap { $0.string.map(DataValue.string) }
                    } else if channel == .x || channel == .y {
                        fail(p, "the range of \(channel.rawValue) is the chart's width or height; set those instead")
                    } else { fail(p, "the range of \(channel.rawValue) is [smallest, largest] as numbers" + (channel == .shape ? " or a list of shapes (\(listed(SymbolShape.names)))" : "")) }
                } else { fail(p, "range is a list: colours for color, [smallest, largest] for size and opacity") }
            case "reverse": def.reverse = bool(value, p)
            default: fail(p, unknownName("scale property", key, "the properties of a scale that are supported", ["type", "domain", "zero", "nice", "scheme", "range", "reverse"]))
            }
        }
        return def
    }

    mutating func axis(_ v: JSONValue, _ path: String, _ channel: Channel) -> AxisDef? {
        guard channel == .x || channel == .y else { fail(path, "only x and y have an axis" + (channel.hasScale ? "; \(channel.rawValue) has a legend" : "")); return nil }
        var def = AxisDef()
        if v.isNull { def.hidden = true; return def }
        guard let m = v.members else { fail(path, "axis is an object like {\"title\": \"Revenue\"}, or null for no axis; this is \(v.kindName)"); return nil }
        for (key, value) in m {
            let p = "\(path).\(key)"
            switch key {
            case "title":
                if let s = value.string { def.title = .some(s) } else if value.isNull { def.title = .some(nil) } else { fail(p, "title is text or null") }
            case "format":
                if let s = value.string { def.format = s } else { fail(p, "format is a d3 format as text, like \".1f\", \"$,.0f\", \"%\" or, for dates, \"%b %Y\"") }
            case "grid": def.grid = bool(value, p)
            case "labelAngle": def.labelAngle = number(value, p, -360...360)
            case "tickCount":
                if let n = number(value, p, 0...200) { def.tickCount = Int(n) }
            case "labels": def.labels = bool(value, p)
            case "ticks": def.ticks = bool(value, p)
            case "domain": def.domain = bool(value, p)
            default: fail(p, unknownName("axis property", key, "the properties of an axis that are supported", ["title", "format", "grid", "labelAngle", "tickCount", "labels", "ticks", "domain"]))
            }
        }
        return def
    }

    mutating func legend(_ v: JSONValue, _ path: String, _ channel: Channel) -> LegendDef? {
        guard channel.hasScale, channel != .x, channel != .y else { fail(path, "only color, size, shape and opacity have a legend"); return nil }
        var def = LegendDef()
        if v.isNull { def.hidden = true; return def }
        guard let m = v.members else { fail(path, "legend is an object like {\"title\": \"Region\"}, or null for no legend; this is \(v.kindName)"); return nil }
        for (key, value) in m {
            let p = "\(path).\(key)"
            switch key {
            case "title":
                if let s = value.string { def.title = .some(s) } else if value.isNull { def.title = .some(nil) } else { fail(p, "title is text or null") }
            default: fail(p, unknownName("legend property", key, "the properties of a legend that are supported", ["title"]))
            }
        }
        return def
    }

    // MARK: what the parts mean together

    mutating func check(_ view: ViewSpec, _ prefix: String) {
        let mark = view.mark.kind
        for (channel, defs) in view.encoding {
            for def in defs {
                let p = "\(prefix)encoding.\(channel.rawValue)"
                let sources = [def.field != nil || def.aggregate == .count, def.value != nil, def.datum != nil].filter { $0 }.count
                if sources == 0 {
                    if def.aggregate != nil { fail(p, "aggregate '\(def.aggregate!.rawValue)' needs a field to aggregate") }
                    else { fail(p, "\(channel.rawValue) has no field; write {\"field\": \"a column\", \"type\": \"…\"}" + (channel.isPosition ? "" : " or {\"value\": …}")) }
                    continue
                }
                if sources > 1 { fail(p, "\(channel.rawValue) has more than one of field, value and datum; keep one") }
                if def.value != nil {
                    switch channel {
                    case .color:
                        if def.value?.number != nil || ChartColor(def.value!.text) == nil { fail("\(p).value", "the value of color is a colour, like \"steelblue\" or \"#4c78a8\"") }
                    case .size, .opacity:
                        if case .number = def.value! {} else { fail("\(p).value", "the value of \(channel.rawValue) is a number") }
                    case .shape:
                        if !SymbolShape.names.contains(def.value!.text) { fail("\(p).value", unknownName("shape", def.value!.text, "shapes", SymbolShape.names)) }
                    case .text: break
                    default: fail("\(p).value", "\(channel.rawValue) cannot have a fixed value; for the number of rows write {\"aggregate\": \"count\"}, for a position at one data value use \"datum\"")
                    }
                }
                if def.datum != nil, !channel.isPosition { fail("\(p).datum", "datum places a mark at one data value and belongs to x, y, x2 or y2; use \"value\" here") }
                if def.aggregate != nil, def.bin != nil { fail(p, "a field is either aggregated or binned, not both") }
                if def.aggregate != nil, def.timeUnit != nil { fail(p, "a field is either aggregated or cut to a time unit, not both") }
                if def.bin != nil, def.timeUnit != nil { fail(p, "a field is either binned or cut to a time unit, not both") }
                if let type = def.type {
                    if def.bin != nil, type == .temporal || type == .nominal { fail("\(p).bin", "bin is for numbers: the type is quantitative (for dates use timeUnit)") }
                    if def.timeUnit != nil, type == .quantitative { fail("\(p).timeUnit", "timeUnit is for dates: the type is temporal (or ordinal, for one bar per unit)") }
                    if let op = def.aggregate, op != .count, type != .quantitative, !(type == .temporal && (op == .min || op == .max)) {
                        fail("\(p).type", "an aggregated field (\(op.rawValue)) is a number: its type is quantitative")
                    }
                }
                if def.stack != nil, channel != .x, channel != .y { fail("\(p).stack", "stack belongs to x or y") }
                if (channel == .x2 || channel == .y2), def.type != nil || def.scale != nil || def.axis != nil || def.sort != nil || def.bin != nil {
                    fail(p, "\(channel.rawValue) takes its type, scale and axis from \(channel == .x2 ? "x" : "y"); give only the field (and aggregate)")
                }
                if channel == .order || channel == .detail || channel == .tooltip || channel == .text {
                    if def.scale != nil { fail("\(p).scale", "\(channel.rawValue) has no scale") }
                }
                if let scale = def.scale, let kind = scale.type, let type = def.type {
                    let wanted: [ScaleKind]
                    switch type {
                    case .quantitative: wanted = def.bin != nil ? [.linear] : [.linear, .log, .sqrt]
                    case .temporal: wanted = [.time]
                    case .nominal, .ordinal: wanted = channel == .x || channel == .y ? [.band, .point] : [.ordinal]
                    }
                    if !wanted.contains(kind) {
                        fail("\(p).scale.type", "a \(type.rawValue) field on \(channel.rawValue) takes the scale type \(wanted.map(\.rawValue).joined(separator: " or ")), not '\(kind.rawValue)'")
                    }
                }
            }
        }
        if hasUnreadChannel { return }
        let x = view.def(.x), y = view.def(.y)
        if view.def(.x2) != nil, x == nil { fail("\(prefix)encoding.x2", "x2 is the other end of x; give x as well") }
        if view.def(.y2) != nil, y == nil { fail("\(prefix)encoding.y2", "y2 is the other end of y; give y as well") }
        switch mark {
        case .text:
            if view.def(.text) == nil, view.mark.text == nil { fail("\(prefix)encoding", "a text mark needs the text channel: \"text\": {\"field\": \"a column\"}") }
        case .line, .area:
            if x == nil || y == nil { fail("\(prefix)encoding", "a \(mark.rawValue) needs both x and y") }
        case .rule:
            break
        default:
            if x == nil, y == nil { fail("\(prefix)encoding", "a \(mark.rawValue) needs x or y") }
        }
        if mark != .text, view.def(.text) != nil { fail("\(prefix)encoding.text", "the text channel belongs to the text mark") }
        if view.def(.shape) != nil, mark != .point { fail("\(prefix)encoding.shape", "shape belongs to the point mark" + (mark == .circle || mark == .square ? "; write \"mark\": \"point\"" : "")) }
        if let shape = view.def(.shape), let type = shape.type, type == .quantitative || type == .temporal, shape.bin == nil {
            fail("\(prefix)encoding.shape.type", "shape tells categories apart: its type is nominal")
        }
        if view.def(.size) != nil, mark == .area || mark == .rect { fail("\(prefix)encoding.size", "size has no meaning for \(mark.rawValue)") }
    }
}
