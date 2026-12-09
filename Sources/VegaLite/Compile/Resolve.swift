// From a view of the spec and the columns of the data to what will be drawn: every channel
// with its type settled, the name its values have after the transforms, and its title; the
// mark's orientation; whether and how it stacks. Follows Vega-Lite 6.5.0 (BSD-3-Clause,
// Copyright 2015-2025 University of Washington Interactive Data Lab): src/channeldef.ts
// (vgField, titles), src/compile/mark/init.ts (orient, filled, opacity), src/stack.ts.
import Foundation

struct ResolvedChannel {
    var channel: Channel
    var def: ChannelDef
    var type: FieldType
    /// The values' name in the transformed rows: "sum_revenue", "bin_maxbins_10_x", "yearmonth_day", "__count", or the column.
    var field: String
    /// For a binned field or a time unit: the name of the bin's (or unit's) end.
    var fieldEnd: String?
    var title: String

    var isBinned: Bool { def.bin != nil }
    var hasTimeUnit: Bool { def.timeUnit != nil }
    /// A number that is not binned: what stacks, and what a bar grows along.
    var isUnbinnedQuantitative: Bool { type == .quantitative && def.bin == nil }
    var isDatum: Bool { def.datum != nil }
    var isValue: Bool { def.value != nil }
    var hasField: Bool { !isDatum && !isValue }
}

struct StackPlan {
    /// The channel whose values are stacked (x or y).
    var channel: Channel
    var field: String
    var groupby: [String]
    /// The fields the pieces of one stack are ordered by.
    var sortFields: [String]
    var sortDescending: [Bool]
    var mode: StackMode
    var start: String
    var end: String
    /// Missing combinations are filled with 0 before stacking (areas).
    var impute: (key: String, groupby: [String])?
}

struct Unit {
    var index: Int
    var name: String
    var mark: MarkDef
    var channels: [Channel: ResolvedChannel]
    var tooltips: [ResolvedChannel]
    var details: [ResolvedChannel]
    var orders: [ResolvedChannel]
    var orient: String?
    var filled: Bool
    var stack: StackPlan?
    var isAggregated: Bool
    var rows: [DataRow] = []
    var bins: [String: BinParameters] = [:]

    subscript(_ channel: Channel) -> ResolvedChannel? { channels[channel] }

    /// Line and area: one path per group of rows.
    var isPath: Bool { mark.kind == .line || mark.kind == .area }

    var allFieldChannels: [ResolvedChannel] {
        Channel.allCases.compactMap { channels[$0] }.filter(\.hasField) + tooltips + details + orders
    }
}

enum Resolver {
    static func kindName(_ kind: ColumnKind) -> String {
        switch kind {
        case .number: return "numbers"
        case .date: return "dates"
        case .text: return "text"
        case .boolean: return "true/false"
        case .other: return "values"
        }
    }

    static func vgField(_ def: ChannelDef, _ channel: Channel) -> (String, String?) {
        let field = def.field ?? ""
        if let op = def.aggregate { return (op == .count ? "__count" : "\(op.rawValue)_\(field)", nil) }
        if let bin = def.bin {
            let name: String
            if let step = bin.step { name = "bin_step_\(JSNumber.string(step))_\(field)" }
            else { name = "bin_maxbins_\(bin.maxbins ?? (channel == .x || channel == .y ? 10 : 6))_\(field)" }
            return (name, name + "_end")
        }
        if let unit = def.timeUnit { return ("\(unit.name)_\(field)", "\(unit.name)_\(field)_end") }
        return (field, nil)
    }

    static func defaultTitle(_ def: ChannelDef) -> String {
        let field = def.field ?? ""
        if let op = def.aggregate { return op == .count ? op.titlePrefix : "\(op.titlePrefix) \(field)" }
        if def.bin != nil { return "\(field) (binned)" }
        if let unit = def.timeUnit { return "\(field) (\(unit.titleName))" }
        return field
    }

    static func resolve(_ view: ViewSpec, index: Int, count: Int, columns: [DataTable.Column], issues: inout [SpecError.Issue]) -> Unit? {
        let prefix = count > 1 ? "layer[\(index)]." : ""
        let names = columns.map(\.name)
        func column(_ name: String) -> DataTable.Column? { columns.first { $0.name == name } }

        func resolve(_ channel: Channel, _ def: ChannelDef, _ path: String) -> ResolvedChannel? {
            var type = def.type
            if let field = def.field {
                guard let c = column(field) else {
                    var message = "field '\(field)' is not a column"
                    if let near = nearest(field, in: names), near != field { message += " (did you mean '\(near)'?)" }
                    issues.append(.init(path: "\(path).field", message: message + "; columns are \(listed(names))"))
                    return nil
                }
                if type == nil {
                    if def.aggregate != nil || def.bin != nil { type = .quantitative }
                    else if def.timeUnit != nil { type = .temporal }
                    else { type = c.kind == .number ? .quantitative : c.kind == .date ? .temporal : .nominal }
                }
                // What the column holds against what is asked of it.
                let needsNumber = (def.aggregate != nil && def.aggregate != .count && def.aggregate != .min && def.aggregate != .max) || def.bin != nil
                    || (type == .quantitative && def.aggregate == nil)
                if needsNumber, c.kind == .text || c.kind == .boolean || c.kind == .date {
                    let what = def.aggregate.map { "aggregate '\($0.rawValue)'" } ?? (def.bin != nil ? "bin" : "the type quantitative")
                    issues.append(.init(path: path, message: "\(what) needs numbers, and the column '\(field)' holds \(kindName(c.kind)); " +
                        (c.kind == .date ? "use the type temporal (and a timeUnit to group)" : "use the type nominal, or count the rows with {\"aggregate\": \"count\"}")))
                    return nil
                }
                if type == .temporal || def.timeUnit != nil, c.kind == .number || c.kind == .boolean, def.aggregate == nil {
                    // Numbers as times are milliseconds since 1970: almost never what a result's number column means.
                    if c.kind == .boolean {
                        issues.append(.init(path: path, message: "the column '\(field)' holds true/false, not dates; use the type nominal"))
                        return nil
                    }
                }
            } else if def.aggregate == .count {
                type = .quantitative
            } else if let datum = def.datum {
                if type == nil { if case .number = datum { type = .quantitative } else { type = .nominal } }
            } else {
                type = type ?? .nominal
            }
            let (field, end) = vgField(def, channel)
            var title = defaultTitle(def)
            if case .some(let t) = def.title { title = t ?? "" }
            return ResolvedChannel(channel: channel, def: def, type: type ?? .nominal, field: field, fieldEnd: end, title: title)
        }

        var channels: [Channel: ResolvedChannel] = [:]
        var tooltips: [ResolvedChannel] = [], details: [ResolvedChannel] = [], orders: [ResolvedChannel] = []
        for channel in Channel.allCases {
            guard let defs = view.encoding[channel] else { continue }
            for (i, def) in defs.enumerated() {
                let path = "\(prefix)encoding.\(channel.rawValue)" + (defs.count > 1 ? "[\(i)]" : "")
                guard var r = resolve(channel, def, path) else { continue }
                switch channel {
                case .tooltip: tooltips.append(r)
                case .detail: details.append(r)
                case .order: orders.append(r)
                case .x2, .y2:
                    // The other end takes its type from x or y.
                    if let first = channels[channel == .x2 ? .x : .y] { r.type = first.type }
                    channels[channel] = r
                default: channels[channel] = r
                }
            }
        }
        let mark = view.mark
        // What a channel can show, now that the types are known.
        for channel in [Channel.size, .opacity] {
            if let c = channels[channel], c.hasField, c.type != .quantitative {
                issues.append(.init(path: "\(prefix)encoding.\(channel.rawValue).type", message: "\(channel.rawValue) shows numbers: its type is quantitative; use color to tell categories apart"))
            }
        }
        if let c = channels[.size], c.hasField, ![.point, .circle, .square, .text].contains(mark.kind) {
            issues.append(.init(path: "\(prefix)encoding.size", message: "size by a field is supported for point, circle, square and text marks, not for \(mark.kind.rawValue)"))
        }
        if let c = channels[.color], c.hasField {
            if c.type == .temporal { issues.append(.init(path: "\(prefix)encoding.color.type", message: "colour by a date is not supported; give a timeUnit and the type ordinal (\"timeUnit\": \"year\", \"type\": \"ordinal\")")) }
            if c.isBinned { issues.append(.init(path: "\(prefix)encoding.color.bin", message: "a binned colour is not supported yet; leave bin out for a continuous colour")) }
        }
        for channel in [Channel.size, .opacity, .shape] {
            if let c = channels[channel], c.isBinned || c.hasTimeUnit {
                issues.append(.init(path: "\(prefix)encoding.\(channel.rawValue)", message: "bin and timeUnit are supported on x, y" + (channel == .shape ? "" : ", color (timeUnit)") + " and not on \(channel.rawValue)"))
            }
        }
        for channel in [Channel.x, .y] {
            if let c = channels[channel], c.isBinned, c.type != .quantitative {
                issues.append(.init(path: "\(prefix)encoding.\(channel.rawValue).type", message: "a binned field is quantitative"))
            }
        }
        let isAggregated = (Channel.allCases.compactMap { channels[$0] } + tooltips + details + orders).contains { $0.def.aggregate != nil }
        let orient = self.orient(mark, channels)
        let filled = mark.filled ?? (mark.kind != .point && mark.kind != .line && mark.kind != .rule)
        var unit = Unit(index: index, name: count > 1 ? "layer_\(index)_marks" : "marks", mark: mark, channels: channels, tooltips: tooltips, details: details, orders: orders,
                        orient: orient, filled: filled, stack: nil, isAggregated: isAggregated)
        unit.stack = stack(unit)
        if let stacked = unit.stack, let c = channels[stacked.channel], let kind = c.def.scale?.type, kind != .linear, c.def.stack != nil {
            issues.append(.init(path: "\(prefix)encoding.\(stacked.channel.rawValue).scale.type", message: "stacked values need a linear scale; write \"stack\": null to draw them unstacked on a \(kind.rawValue) scale"))
        }
        return unit
    }

    // compile/mark/init.ts: orient()
    static func orient(_ mark: MarkDef, _ c: [Channel: ResolvedChannel]) -> String? {
        let kind = mark.kind
        if [.point, .circle, .square, .rect].contains(kind) { return nil }
        let x = c[.x], y = c[.y], x2 = c[.x2], y2 = c[.y2]
        let specified = mark.orient
        func measure(_ r: ResolvedChannel?) -> Bool {
            guard let r else { return false }
            if r.isDatum { if case .number = r.def.datum! { return true }; return false }
            return r.hasField && r.isUnbinnedQuantitative
        }
        if kind == .text || kind == .bar {
            if let x, let y, x.hasField, y.hasField {
                if y.def.aggregate != nil, x.def.aggregate == nil { return "vertical" }
                if x.def.aggregate != nil, y.def.aggregate == nil { return "horizontal" }
            }
            if y2 != nil || x2 != nil {
                if let specified { return specified }
                if x2 == nil { return "vertical" }
                if y2 == nil { return "horizontal" }
            }
        }
        if kind == .text || kind == .bar || kind == .rule {
            if x2 != nil, y2 != nil { return nil }
        }
        if kind == .text || kind == .bar || kind == .rule || kind == .area {
            if y2 != nil { return "vertical" }
            if x2 != nil { return "horizontal" }
            if kind == .rule {
                if x != nil, y == nil { return "vertical" }
                if y != nil, x == nil { return "horizontal" }
            }
        }
        let xIsMeasure = measure(x), yIsMeasure = measure(y)
        if let specified { return specified }
        if xIsMeasure, !yIsMeasure { return kind != .tick ? "horizontal" : "vertical" }
        if !xIsMeasure, yIsMeasure { return kind != .tick ? "vertical" : "horizontal" }
        if xIsMeasure, yIsMeasure { return "vertical" }
        let xTemporal = x?.type == .temporal, yTemporal = y?.type == .temporal
        if xTemporal, !yTemporal { return "vertical" }
        if !xTemporal, yTemporal { return "horizontal" }
        return nil
    }

    // stack.ts
    static func stack(_ unit: Unit) -> StackPlan? {
        let kind = unit.mark.kind
        guard kind != .rect else { return nil }
        let x = unit[.x], y = unit[.y]
        func unbinnedQ(_ r: ResolvedChannel?) -> Bool { r.map { $0.hasField && $0.isUnbinnedQuantitative } ?? false }
        let barOrArea = kind == .bar || kind == .area
        var fieldChannel: Channel?
        if let x, let y, x.hasField, y.hasField {
            if unbinnedQ(x), unbinnedQ(y) {
                if let s = x.def.stack, s != StackMode.none { fieldChannel = .x }
                else if let s = y.def.stack, s != StackMode.none { fieldChannel = .y }
                else {
                    let xAgg = x.def.aggregate != nil, yAgg = y.def.aggregate != nil
                    if xAgg != yAgg { fieldChannel = xAgg ? .x : .y }
                    else if barOrArea {
                        if unit.orient == "vertical" { fieldChannel = .y } else if unit.orient == "horizontal" { fieldChannel = .x }
                    }
                }
            } else if unbinnedQ(x) { fieldChannel = .x }
            else if unbinnedQ(y) { fieldChannel = .y }
        } else if unbinnedQ(x) {
            if !(barOrArea && unit.orient == "vertical") { fieldChannel = .x }
        } else if unbinnedQ(y) {
            if !(barOrArea && unit.orient == "horizontal") { fieldChannel = .y }
        }
        guard let fieldChannel, let stacked = unit[fieldChannel] else { return nil }
        let dimensionChannel: Channel = fieldChannel == .x ? .y : .x
        var groupby: [String] = []
        if let d = unit[dimensionChannel], d.hasField, d.field != stacked.field { groupby.append(d.field) }
        // What the pieces of a stack are told apart by.
        var stackBy: [String] = []
        for r in [unit[.color], unit[.opacity], unit[.size], unit[.shape]].compactMap({ $0 }) + unit.details + unit.orders {
            guard r.hasField, r.def.aggregate == nil, !groupby.contains(r.field), !stackBy.contains(r.field) else { continue }
            if r.channel == .order { continue }
            stackBy.append(r.field)
        }
        var mode: StackMode?
        if let s = stacked.def.stack { mode = s } else if barOrArea { mode = .zero }
        guard let mode, mode != StackMode.none else { return nil }
        // (stack.ts: nothing is stacked on a scale that is not linear, where a sum has no length. Asked for in words, it is said.)
        if stacked.def.stack == nil, let scale = stacked.def.scale?.type, scale != .linear { return nil }
        if unit.isAggregated, stackBy.isEmpty { return nil }
        if unit[fieldChannel == .x ? .x2 : .y2] != nil { return nil }
        var sortFields = stackBy, descending = stackBy.map { _ in true }
        if !unit.orders.isEmpty {
            sortFields = unit.orders.map(\.field)
            descending = unit.orders.map { if case .descending = $0.def.sort { return true }; return false }
        }
        var impute: (key: String, groupby: [String])?
        if unit.isPath, let d = unit[dimensionChannel], d.hasField {
            impute = (d.field, stackBy)
        }
        return StackPlan(channel: fieldChannel, field: stacked.field, groupby: groupby, sortFields: sortFields, sortDescending: descending, mode: mode,
                         start: stacked.field + "_start", end: stacked.field + "_end", impute: impute)
    }
}
