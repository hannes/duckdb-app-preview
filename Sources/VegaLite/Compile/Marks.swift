// The marks of one layer as scene items: where each row's bar, point, line or label is.
// Follows Vega-Lite 6.5.0 (BSD-3-Clause, Copyright 2015-2025 University of Washington
// Interactive Data Lab): src/compile/mark/bar.ts, point.ts, line.ts, area.ts, rect.ts, rule.ts,
// tick.ts, text.ts and encode/position-point.ts, position-rect.ts, position-range.ts, color.ts,
// nonposition.ts, defined.ts, and the grouping of lines in src/compile/mark/mark.ts.
import Foundation

struct MarkBuilder {
    var unit: Unit
    var x: ChartScale?
    var y: ChartScale?
    var color: ChartScale?
    var size: ChartScale?
    var shape: ChartScale?
    var opacity: ChartScale?
    var width: Double
    var height: Double
    var theme: ChartTheme
    var date: JSDate

    var kind: MarkKind { unit.mark.kind }

    func scale(_ channel: Channel) -> ChartScale? { channel == .x || channel == .x2 ? x : y }
    func length(_ channel: Channel) -> Double { channel == .x || channel == .x2 ? width : height }

    func value(_ r: ResolvedChannel, _ row: DataRow, field: String? = nil) -> DataValue? {
        if r.isDatum {
            guard let d = r.def.datum else { return nil }
            if r.type == .temporal, case .string(let s) = d { return date.parse(s).map(DataValue.date) }
            return d
        }
        return row[field ?? r.field]
    }

    /// position-point.ts: where a point-like mark is along x or y; the middle when the channel shows nothing.
    func point(_ channel: Channel, _ row: DataRow) -> Double? {
        guard let r = unit[channel], let scale = scale(channel) else { return length(channel) / 2 }
        if let stack = unit.stack, stack.channel == channel { return scale.position(row[stack.end]) }
        if r.isBinned, let end = r.fieldEnd, let a = row[r.field]?.number, let b = row[end]?.number, scale.continuous != nil {
            return scale.position(.number(0.5 * a + 0.5 * b))
        }
        guard let p = scale.position(value(r, row)) else { return nil }
        return p + scale.bandwidth * 0.5
    }

    /// scaledZeroOrMinOrMax.ts: where zero is, or the low end of the axis when the scale has no zero.
    func zeroOrMin(_ channel: Channel) -> Double {
        if let c = scale(channel)?.continuous, c.kind != .log, c.kind != .time {
            let lo = min(c.domain[0], c.domain[c.domain.count - 1]), hi = max(c.domain[0], c.domain[c.domain.count - 1])
            if lo <= 0, hi >= 0 { return c(0) }
        }
        return channel == .x ? 0 : height
    }

    func zeroOrMax(_ channel: Channel) -> Double {
        if let c = scale(channel)?.continuous, c.kind != .log, c.kind != .time {
            let lo = min(c.domain[0], c.domain[c.domain.count - 1]), hi = max(c.domain[0], c.domain[c.domain.count - 1])
            if lo <= 0, hi >= 0 { return c(0) }
        }
        return channel == .x ? width : 0
    }

    /// position-rect.ts: the two ends of a bar, rect or tick along x or y; `nil` when the row has no place.
    func span(_ channel: Channel, _ row: DataRow) -> (Double, Double)? {
        let second: Channel = channel == .x ? .x2 : .y2
        let r = unit[channel], r2 = unit[second]
        let scale = scale(channel)
        let orient = unit.orient
        let isBarOrTickBand = (kind == .bar && (channel == .x ? orient == "vertical" : orient == "horizontal"))
            || (kind == .tick && (channel == .y ? orient == "vertical" : orient == "horizontal"))
        let bandPadding: Double = kind == .bar ? 0.1 : kind == .tick ? 0.25 : 0

        if let r, r.hasField, let scale, !scale.isDiscrete, r.isBinned || (r.hasTimeUnit && r2 == nil), let end = r.fieldEnd, row[end] != nil {
            // A bin or a time unit: from its beginning to its end, a point apart from its neighbours for bars.
            guard let a = scale.position(row[r.field]), let b = scale.position(row[end]) else { return nil }
            let spacing: Double = kind == .bar ? 1 : 0
            let size = abs(b - a)
            func offset(isEnd: Bool) -> Double {
                let spacingOffset = isEnd ? -spacing / 2 : spacing / 2
                return 0.5 + (size < 0.25 ? (isEnd ? 1 : -1) * 0.5 * (0.25 - size) : spacingOffset)
            }
            // x and y2 are "ends" in Vega-Lite's sense; x holds the unit's end, y2 its beginning.
            let endOffset = offset(isEnd: channel == .x), startOffset = offset(isEnd: channel != .x)
            return (a + startOffset, b + endOffset)
        }
        if ((r != nil && (scale?.isDiscrete ?? false)) || isBarOrTickBand) && r2 == nil {
            guard let r, let scale else {
                // Nothing along this axis: one bar in the middle.
                let size = (1 - bandPadding) * length(channel)
                return (length(channel) / 2 - size / 2, length(channel) / 2 + size / 2)
            }
            guard let p = scale.position(value(r, row)) else { return nil }
            if scale.kind == .band {
                return (p, p + max(0.25, scale.bandwidth))
            }
            // A bar on a continuous scale or on points: 5 wide (or a step less 2), about its value.
            let size: Double = scale.isDiscrete ? ScaleBuilder.step - 2 : 5
            return (p - size / 2, p + size / 2)
        }
        // From the value to the other end, or to zero.
        let a: Double?
        if let r {
            if let stack = unit.stack, stack.channel == channel { a = scale?.position(row[stack.end]) }
            else if let p = scale?.position(value(r, row)) { a = p + (scale?.bandwidth ?? 0) * 0.5 }
            else { a = nil }
        } else {
            a = zeroOrMax(channel)
        }
        let b: Double?
        if let r2 { b = scale?.position(value(r2, row)) }
        else if let stack = unit.stack, stack.channel == channel { b = scale?.position(row[stack.start]) }
        else { b = zeroOrMin(channel) }
        guard let a, let b else { return nil }
        return (a, b)
    }

    // MARK: what a mark looks like

    func colorValue(_ row: DataRow) -> String {
        if let c = unit[.color] {
            if let v = c.def.value { return v.text }
            if let color = color?.color(row[c.field]) { return color }
        }
        let mark = unit.mark
        if unit.filled { return mark.fill ?? mark.color ?? defaultColor } else { return mark.stroke ?? mark.color ?? defaultColor }
    }

    var defaultColor: String { kind == .rule || kind == .text ? theme.text : theme.mark }

    func style(_ item: inout SceneItem, _ row: DataRow) {
        let mark = unit.mark
        let c = colorValue(row)
        if unit.filled {
            item.fill = .color(c)
            if let stroke = mark.stroke { item.stroke = .color(stroke) }
        } else {
            item.stroke = .color(c)
            if let fill = mark.fill { item.fill = .color(fill) }
            else if kind == .point || kind == .circle || kind == .square || kind == .bar { item.fill = .color("transparent") }
        }
        if let o = unit[.opacity] {
            if let v = o.def.value?.number { item.opacity = v } else if let v = opacity?.number(row[o.field]) { item.opacity = v }
        } else if let o = mark.opacity {
            item.opacity = o
        } else if [.point, .tick, .circle, .square].contains(kind), !unit.isAggregated {
            item.opacity = 0.7
        }
        item.fillOpacity = mark.fillOpacity
        item.strokeOpacity = mark.strokeOpacity
        item.strokeDash = mark.strokeDash
        if let w = mark.strokeWidth { item.strokeWidth = w }
        else if kind == .line || ((kind == .point || kind == .circle || kind == .square) && item.stroke != nil) { item.strokeWidth = 2 }
        if let radius = mark.cornerRadius, kind == .bar || kind == .rect { item.cornerRadius = radius }
    }

    func text(_ r: ResolvedChannel, _ v: DataValue?) -> String {
        guard let v, !v.isNull else { return "null" }
        if r.type == .temporal || r.hasTimeUnit, let t = v.number, t.isFinite {
            let spec = r.def.timeUnit.map { VegaTime.specifier($0.parts, ["year-month": "%b %Y ", "year-month-date": "%b %d, %Y "]) } ?? "%b %d, %Y"
            return D3TimeFormat(date).string(t, spec)
        }
        if r.type == .quantitative, let n = v.number { return D3Format.format("")!(n) }
        return v.text
    }

    /// "day: Mon; orders: 31": the fields a mark shows, for the readout and for accessibility.
    func describe(_ row: DataRow) -> String {
        var parts: [String] = []
        var seen = Set<String>()
        let shown = unit.tooltips.isEmpty
            ? [Channel.x, .y, .x2, .y2, .color, .size, .shape, .opacity, .text].compactMap { unit[$0] }.filter(\.hasField) + unit.details
            : unit.tooltips
        for r in shown {
            let title = r.title.isEmpty ? r.field : r.title
            guard seen.insert(title).inserted else { continue }
            if r.isBinned, let end = r.fieldEnd, let a = row[r.field]?.number, let b = row[end]?.number {
                let f = D3Format.format("")!
                parts.append("\(title): \(f(a)) \u{2013} \(f(b))")
            } else {
                parts.append("\(title): \(text(r, row[r.field]))")
            }
        }
        return parts.joined(separator: "; ")
    }

    // MARK: the marks

    func build() -> SceneMark {
        switch kind {
        case .bar, .rect, .tick: return rects()
        case .point, .circle, .square: return symbols()
        case .rule: return rules()
        case .text: return texts()
        case .line, .area: return paths()
        }
    }

    func rects() -> SceneMark {
        var items: [SceneItem] = []
        items.reserveCapacity(unit.rows.count)
        for row in unit.rows {
            var xs: (Double, Double)?, ys: (Double, Double)?
            if kind == .tick {
                // A tick is as long as its band and one point thick, about its value.
                let thickness = unit.mark.thickness ?? 1
                if unit.orient == "horizontal" {
                    xs = span(.x, row)
                    ys = point(.y, row).map { ($0 - thickness / 2, $0 + thickness / 2) }
                } else {
                    ys = span(.y, row)
                    xs = point(.x, row).map { ($0 - thickness / 2, $0 + thickness / 2) }
                }
            } else {
                xs = span(.x, row)
                ys = span(.y, row)
            }
            guard let xs, let ys else { continue }
            var item = SceneItem(x: min(xs.0, xs.1), y: min(ys.0, ys.1))
            item.width = abs(xs.1 - xs.0)
            item.height = abs(ys.1 - ys.0)
            style(&item, row)
            item.datum = row
            item.description = describe(row)
            items.append(item)
        }
        return SceneMark(type: .rect, role: "mark", name: unit.name, items: items)
    }

    func symbols() -> SceneMark {
        var items: [SceneItem] = []
        items.reserveCapacity(unit.rows.count)
        let fixedShape: String? = kind == .circle ? "circle" : kind == .square ? "square" : unit.mark.shape
        for row in unit.rows {
            guard let px = point(.x, row), let py = point(.y, row) else { continue }
            var item = SceneItem(x: px, y: py)
            style(&item, row)
            if let s = unit[.size] {
                if let v = s.def.value?.number { item.size = v } else if let v = size?.number(row[s.field]) { item.size = v }
            } else { item.size = unit.mark.size ?? 30 }
            if let s = unit[.shape] {
                if let v = s.def.value { item.shape = v.text }
                else if let scale = shape, let i = scale.domain.firstIndex(of: row[s.field] ?? .null) { item.shape = scale.outputs[i % scale.outputs.count] }
            } else { item.shape = fixedShape ?? "circle" }
            item.datum = row
            item.description = describe(row)
            items.append(item)
        }
        return SceneMark(type: .symbol, role: "mark", name: unit.name, items: items)
    }

    func rules() -> SceneMark {
        var items: [SceneItem] = []
        let orient = unit.orient
        guard unit[.x] != nil || unit[.y] != nil else { return SceneMark(type: .rule, role: "mark", name: unit.name, items: []) }
        for row in unit.rows {
            // position-range.ts: a rule runs across the plot where it has no second end.
            let px: Double? = unit[.x] != nil ? point(.x, row) : (orient == "horizontal" ? zeroOrMax(.x) : width / 2)
            let py: Double? = unit[.y] != nil ? point(.y, row) : (orient == "vertical" ? zeroOrMax(.y) : height / 2)
            guard let px, let py else { continue }
            var item = SceneItem(x: px, y: py)
            if orient != "vertical" {
                if let r2 = unit[.x2] { item.x2 = x?.position(value(r2, row)) } else if orient == "horizontal" { item.x2 = zeroOrMin(.x) }
            }
            if orient != "horizontal" {
                if let r2 = unit[.y2] { item.y2 = y?.position(value(r2, row)) } else if orient == "vertical" { item.y2 = zeroOrMin(.y) }
            }
            style(&item, row)
            if let s = unit.mark.size, unit.mark.strokeWidth == nil { item.strokeWidth = s }
            item.datum = row
            item.description = describe(row)
            items.append(item)
        }
        return SceneMark(type: .rule, role: "mark", name: unit.name, items: items)
    }

    func texts() -> SceneMark {
        var items: [SceneItem] = []
        let mark = unit.mark
        for row in unit.rows {
            guard let px = point(.x, row), let py = point(.y, row) else { continue }
            var item = SceneItem(x: px, y: py)
            item.align = mark.align ?? "center"
            item.baseline = mark.baseline ?? "middle"
            item.fill = .color(unit[.color] != nil || mark.color != nil || mark.fill != nil ? colorValue(row) : theme.text)
            if let o = unit[.opacity] {
                if let v = o.def.value?.number { item.opacity = v } else if let v = opacity?.number(row[o.field]) { item.opacity = v }
            } else if let o = mark.opacity { item.opacity = o }
            if let t = unit[.text] {
                item.text = t.def.value.map(\.text) ?? text(t, row[t.field])
            } else { item.text = mark.text ?? "" }
            item.dx = mark.dx
            item.dy = mark.dy
            item.angle = mark.angle
            item.font = "sans-serif"
            if let s = unit[.size] {
                if let v = s.def.value?.number { item.fontSize = v } else if let v = size?.number(row[s.field]) { item.fontSize = v }
            } else { item.fontSize = mark.fontSize ?? mark.size ?? 11 }
            item.fontWeight = mark.fontWeight
            item.datum = row
            item.description = describe(row)
            items.append(item)
        }
        return SceneMark(type: .text, role: "mark", name: unit.name, items: items)
    }

    /// The fields that tell one line or area from the next.
    var pathGrouping: [String] {
        var fields: [String] = []
        for r in [unit[.color], unit[.size], unit[.opacity], unit[.shape]].compactMap({ $0 }) + unit.details where r.hasField && r.def.aggregate == nil {
            if !fields.contains(r.field) { fields.append(r.field) }
        }
        return fields
    }

    func paths() -> SceneMark {
        let grouping = pathGrouping
        var groups: [[DataRow]] = [], index: [[DataValue]: Int] = [:]
        for row in unit.rows {
            let key = grouping.map { row[$0] ?? .null }
            if let i = index[key] { groups[i].append(row) } else {
                index[key] = groups.count
                groups.append([row])
            }
        }
        if groups.isEmpty { groups = [[]] }
        let horizontal = unit.orient == "horizontal"
        let type: MarkType = kind == .line ? .line : .area
        // What has to be a number for a point of the path to count (defined.ts).
        let required = [Channel.x, .y].compactMap { unit[$0] }.filter { $0.hasField && !$0.type.isDiscrete }.map(\.field)
        let marks: [SceneMark] = groups.map { rows in
            var items: [SceneItem] = []
            for row in rows {
                let defined = required.allSatisfy { InMemoryTransformer.valid(row[$0]) != nil }
                var item = SceneItem()
                if kind == .line {
                    item.x = point(.x, row) ?? 0
                    item.y = point(.y, row) ?? 0
                } else if horizontal {
                    let xs = span(.x, row) ?? (0, 0)
                    item.x = xs.1
                    item.width = xs.0 - xs.1
                    item.y = point(.y, row) ?? 0
                } else {
                    let ys = span(.y, row) ?? (0, 0)
                    item.y = ys.0
                    item.height = ys.1 - ys.0
                    item.x = point(.x, row) ?? 0
                }
                style(&item, row)
                if kind == .area { item.orient = horizontal ? "horizontal" : "vertical" }
                if let i = unit.mark.interpolate { item.interpolate = i.rawValue }
                item.defined = defined
                item.datum = row
                item.description = describe(row)
                items.append(item)
            }
            // The points of a path go along its dimension (a stable sort, as JavaScript's), unless an order is given.
            if unit.orders.isEmpty {
                items = items.enumerated().sorted { a, b in
                    let p = horizontal ? a.element.y : a.element.x, q = horizontal ? b.element.y : b.element.x
                    return p != q ? p < q : a.offset < b.offset
                }.map(\.element)
            } else {
                let orders = unit.orders
                items = items.enumerated().sorted { a, b in
                    for o in orders {
                        let p = a.element.datum?[o.field] ?? .null, q = b.element.datum?[o.field] ?? .null
                        if p == q { continue }
                        let less = DataValue.ascending(p, q)
                        if case .descending = o.def.sort { return !less }
                        return less
                    }
                    return a.offset < b.offset
                }.map(\.element)
            }
            return SceneMark(type: type, role: "mark", name: unit.name, items: items)
        }
        if grouping.isEmpty { return marks[0] }
        let items: [SceneItem] = marks.map { mark in
            var g = SceneItem()
            g.width = width
            g.height = height
            g.marks = [mark]
            return g
        }
        return SceneMark(type: .group, role: "scope", name: unit.index == 0 && unit.name == "marks" ? "pathgroup" : "\(unit.name.replacingOccurrences(of: "_marks", with: ""))_pathgroup", items: items)
    }
}
