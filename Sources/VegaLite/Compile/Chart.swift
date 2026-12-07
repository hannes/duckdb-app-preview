// From a spec and rows to a scene: the one way in. The steps are those of Vega-Lite's compiler
// and Vega's runtime for the part of the grammar that is drawn, without their machinery (no
// dataflow, no expressions, no signals): the rows are transformed, the scales made, axes,
// marks and legends built, and everything laid out the way Vega's view layout does it
// (packages/vega-view-transforms/src/ViewLayout.js and layout/*.js, Vega 6.4.0, BSD-3-Clause,
// Copyright 2015-2025 University of Washington Interactive Data Lab).
import Foundation

public enum ChartError: Error, Equatable, Sendable {
    /// The spec cannot be drawn as it is: what is wrong and how to repair it.
    case spec(SpecError)
    /// More rows than a chart draws.
    case tooManyRows(count: Int, limit: Int)
    /// The spec names a result (or has no data) and no rows were given.
    case noData(String)
}

extension ChartError: LocalizedError, CustomStringConvertible {
    public var description: String {
        switch self {
        case .spec(let e): return e.description
        case .tooManyRows(let count, let limit):
            return "\(count) rows are too many to draw (a chart draws up to \(limit)); aggregate them first, in SQL or with aggregate, bin or timeUnit on fewer rows"
        case .noData(let why): return why
        }
    }
    public var errorDescription: String? { description }
}

public enum Chart {
    /// Compiles a spec given as JSON text.
    public static func compile(json: String, data: DataTable? = nil, options: ChartOptions = ChartOptions(), transformer: any ChartTransformer = InMemoryTransformer()) throws -> Scene {
        let spec: VegaLiteSpec
        do { spec = try VegaLiteSpec(json: json) } catch let e as SpecError { throw ChartError.spec(e) }
        return try compile(spec: spec, data: data, options: options, transformer: transformer)
    }

    /// Compiles a spec to a scene. `data` are the rows of the result the spec names (or of the
    /// one result there is, when the spec has no `data`); a spec with inline values needs none.
    public static func compile(spec: VegaLiteSpec, data: DataTable? = nil, options: ChartOptions = ChartOptions(), transformer: any ChartTransformer = InMemoryTransformer()) throws -> Scene {
        let table: DataTable
        switch spec.data {
        case .values(let rows, let columns):
            table = DataTable(columns: columns.map { DataTable.Column(name: $0, kind: inferKind($0, rows)) }, rows: rows)
        case .named(let name):
            guard let data else { throw ChartError.noData("the spec draws the result '\(name)', and no rows of that name were given") }
            table = data
        case .supplied:
            guard let data else { throw ChartError.noData("the spec has no data; add \"data\": {\"values\": [rows]} or {\"name\": \"a result's name\"}") }
            table = data
        }
        if table.rows.count > options.maxRows { throw ChartError.tooManyRows(count: table.rows.count, limit: options.maxRows) }

        var issues: [SpecError.Issue] = []
        var units: [Unit] = []
        for (i, view) in spec.layers.enumerated() {
            if let unit = Resolver.resolve(view, index: i, count: spec.layers.count, columns: table.columns, issues: &issues) { units.append(unit) }
        }
        if !issues.isEmpty { throw ChartError.spec(SpecError(issues)) }

        let date = JSDate(timeZone: options.timeZone)
        var notes = spec.notes
        var dropped = 0
        var sortKeys: [Channel: [DataValue: Double]] = [:]
        for i in units.indices {
            let plan = transformPlan(units[i], table)
            let result = try transformer.transform(table.rows, plan: plan, timeZone: options.timeZone)
            units[i].rows = result.rows
            units[i].bins = result.bins
            dropped += result.dropped
            for channel in [Channel.x, .y] where sortKeys[channel] == nil {
                if let keys = try sortKeysFor(units[i], channel, table, transformer, options.timeZone) { sortKeys[channel] = keys }
            }
        }
        if dropped > 0 { notes.append("\(dropped) row\(dropped == 1 ? "" : "s") without a value \(dropped == 1 ? "was" : "were") left out") }
        if units.allSatisfy({ $0.rows.isEmpty }) { notes.append("there are no rows to draw") }

        // The plot's size; a size of "container" takes what is left of the place once the axes and legends have theirs.
        var attempt = Layout(units: units, spec: spec, options: options, date: date, sortKeys: sortKeys, notes: notes)
        var scene = attempt.scene(width: nil, height: nil)
        if spec.width == .container || spec.height == .container {
            for _ in 0..<3 {
                let plot = scene.plotSize
                var width: Double?, height: Double?
                if spec.width == .container, let available = options.containerWidth {
                    width = max(40, (available - (scene.width - plot.width)).rounded(.down))
                }
                if spec.height == .container, let available = options.containerHeight {
                    height = max(40, (available - (scene.height - plot.height)).rounded(.down))
                }
                if (width ?? plot.width) == plot.width, (height ?? plot.height) == plot.height { break }
                attempt = Layout(units: units, spec: spec, options: options, date: date, sortKeys: sortKeys, notes: notes)
                scene = attempt.scene(width: width ?? (spec.width == .container ? plot.width : nil), height: height ?? (spec.height == .container ? plot.height : nil))
            }
        }
        return scene
    }

    static func inferKind(_ name: String, _ rows: [DataRow]) -> ColumnKind {
        var kind: ColumnKind?
        for row in rows {
            let k: ColumnKind
            switch row[name] {
            case .number: k = .number
            case .string: k = .text
            case .bool: k = .boolean
            case .date: k = .date
            case .null, .none: continue
            }
            if kind == nil { kind = k } else if kind != k { return .text }
        }
        // Text that reads as dates all through is a column of dates.
        if kind == .text {
            let date = JSDate()
            var some = false
            for row in rows {
                guard case .string(let s) = row[name] else { continue }
                guard s.utf8.count >= 8, s.utf8.count <= 35, s.utf8.first.map({ $0 >= 48 && $0 <= 57 }) == true, date.parse(s) != nil else { return .text }
                some = true
            }
            if some { return .date }
        }
        return kind ?? .other
    }

    static func transformPlan(_ unit: Unit, _ table: DataTable) -> TransformPlan {
        var plan = TransformPlan()
        let all = unit.allFieldChannels
        for r in all {
            guard let field = r.def.field else { continue }
            if r.type == .temporal || r.hasTimeUnit, !plan.dates.contains(field) { plan.dates.append(field) }
            if let unitDef = r.def.timeUnit, let end = r.fieldEnd, !plan.timeUnits.contains(where: { $0.start == r.field }) {
                plan.timeUnits.append(.init(field: field, units: unitDef.parts, start: r.field, end: end))
            }
            if let bin = r.def.bin, let end = r.fieldEnd, !plan.bins.contains(where: { $0.start == r.field }) {
                plan.bins.append(.init(field: field, maxbins: bin.maxbins ?? (r.channel == .x || r.channel == .y ? 10 : 6), step: bin.step, start: r.field, end: end))
            }
        }
        if unit.isAggregated {
            var groupby: [String] = [], measures: [TransformPlan.Measure] = []
            for r in all {
                if let op = r.def.aggregate {
                    if !measures.contains(where: { $0.name == r.field }) { measures.append(.init(op: op, field: r.def.field ?? "", name: r.field)) }
                } else {
                    if !groupby.contains(r.field) { groupby.append(r.field) }
                    if let end = r.fieldEnd, r.channel == .x || r.channel == .y, !groupby.contains(end) {
                        let band = r.isBinned || ((unit.mark.kind == .bar || unit.mark.kind == .rect) && r.type == .temporal)
                        if band { groupby.append(end) }
                    }
                }
            }
            plan.aggregate = .init(groupby: groupby, measures: measures)
        }
        if let stack = unit.stack {
            if let impute = stack.impute { plan.impute = .init(field: stack.field, key: impute.key, groupby: impute.groupby) }
            plan.stack = .init(groupby: stack.groupby, field: stack.field, sortFields: stack.sortFields, sortDescending: stack.sortDescending,
                               normalize: stack.mode == .normalize, start: stack.start, end: stack.end)
        }
        if !unit.isPath {
            // Rows that have no place on a continuous scale are left out.
            for channel in [Channel.x, .y, .size, .color, .opacity] {
                guard let r = unit[channel], r.hasField, r.type == .quantitative || r.type == .temporal else { continue }
                if !plan.required.contains(r.field) { plan.required.append(r.field) }
            }
        }
        return plan
    }

    /// For a discrete x or y that is sorted by another field: that field's value for each category.
    static func sortKeysFor(_ unit: Unit, _ channel: Channel, _ table: DataTable, _ transformer: any ChartTransformer, _ timeZone: TimeZone) throws -> [DataValue: Double]? {
        guard let r = unit[channel], r.hasField, r.type.isDiscrete, let sort = r.def.sort else { return nil }
        var field: String, op: AggregateOp?
        switch sort {
        case .channel(let other, _):
            guard let o = unit[other], o.hasField else { return nil }
            field = o.def.field ?? ""
            op = o.def.aggregate
        case .field(let f, let o, _):
            field = f
            op = o
        default: return nil
        }
        if op == nil {
            let stackDimensions = unit.stack.map { Set($0.groupby + $0.sortFields) }
            let isStackedMeasure = stackDimensions.map { !$0.contains(field) } ?? false
            op = isStackedMeasure ? .sum : .min
        }
        var plan = TransformPlan()
        let full = transformPlan(unit, table)
        plan.dates = full.dates
        plan.timeUnits = full.timeUnits
        plan.bins = full.bins
        plan.aggregate = .init(groupby: [r.field], measures: [.init(op: op!, field: field, name: "__sort")])
        let rows = try transformer.transform(table.rows, plan: plan, timeZone: timeZone).rows
        var keys: [DataValue: Double] = [:]
        for row in rows { keys[row[r.field] ?? .null] = row["__sort"]?.number ?? .nan }
        return keys
    }
}

struct Layout {
    var units: [Unit]
    var spec: VegaLiteSpec
    var options: ChartOptions
    var date: JSDate
    var sortKeys: [Channel: [DataValue: Double]]
    var notes: [String]

    static let padding = 5.0

    func scene(width fixedWidth: Double?, height fixedHeight: Double?) -> Scene {
        let theme = options.theme
        let geometry = SceneGeometry(measurer: options.measurer)
        let builder = ScaleBuilder(units: units, options: options, date: date)
        let guides = GuideBuilder(geometry: geometry, theme: theme, date: date, separation: options.labelSeparation)

        // Sizes: what the spec says, or a step for each value of a discrete scale, or 300.
        func size(_ channel: Channel, _ spec: SizeSpec?, _ fixed: Double?, _ container: Double?) -> Double {
            if let fixed { return fixed }
            if case .points(let p) = spec { return p }
            if spec == .container { return container ?? 300 }
            let kind = builder.scaleKind(channel)?.0
            let count = kind.map { $0.isDiscrete ? builder.discreteDomain(channel, sortKeys: sortKeys[channel]).count : 0 } ?? 0
            return builder.defaultSize(channel, kind: kind, count: count)
        }
        let width = size(.x, spec.width, fixedWidth, options.containerWidth)
        let height = size(.y, spec.height, fixedHeight, options.containerHeight)

        let x = builder.position(.x, size: width, sortKeys: sortKeys[.x])
        let y = builder.position(.y, size: height, sortKeys: sortKeys[.y])
        let color = builder.color(), sizeScale = builder.quantity(.size), opacity = builder.quantity(.opacity), shape = builder.shape()

        // Axes.
        var axisMarks: [SceneMark] = [], gridMarks: [SceneMark] = []
        var xBounds = Bounds(0, 0, width, height), yBounds = xBounds, viewBounds = xBounds
        for (channel, scale, cross, length) in [(Channel.x, x, height, width), (.y, y, width, height)] {
            guard let scale, let plan = axisPlan(channel, scale, cross: cross, length: length, gridScale: channel == .x ? y : x) else { continue }
            if plan.grid {
                let grid = guides.gridAxis(plan, width: width, height: height)
                gridMarks.append(grid.mark)
                if channel == .y { xBounds.union(grid.bounds) } else { yBounds.union(grid.bounds) }
            }
            let axis = guides.axis(plan, width: width, height: height)
            axisMarks.append(axis.mark)
            if channel == .y { xBounds.union(axis.bounds) } else { yBounds.union(axis.bounds) }
        }

        // Marks.
        var marks: [SceneMark] = []
        for unit in units {
            let mark = MarkBuilder(unit: unit, x: x, y: y, color: color, size: sizeScale, shape: shape, opacity: opacity, width: width, height: height, theme: theme, date: date).build()
            let b = geometry.bounds(of: mark)
            if mark.type == .group { xBounds.union(b); yBounds.union(b) } else { viewBounds.union(b) }
            marks.append(mark)
        }

        // Legends: at the right, one under the other.
        var legendItems: [SceneItem] = []
        var legendY = 0.0
        let legendX = xBounds.x2.rounded(.up) + 18
        for plan in legendPlans(color: color, size: sizeScale, shape: shape, opacity: opacity, plotHeight: height) {
            var built = guides.legend(plan)
            built.item.x = legendX
            built.item.y = legendY
            viewBounds.union(Bounds(legendX, legendY, legendX + built.width, legendY + built.height))
            legendY += built.height + 8
            legendItems.append(built.item)
        }
        viewBounds.union(xBounds)
        viewBounds.union(yBounds)

        var titleMark: SceneMark?
        if let title = spec.title, !title.isEmpty {
            var text = SceneItem()
            text.align = "center"
            text.baseline = "top"
            text.fill = .color(theme.text)
            text.opacity = 1
            text.text = title
            text.angle = 0
            text.font = "sans-serif"
            text.fontSize = 13
            text.fontWeight = "bold"
            let b = geometry.textBounds(text)
            var group = SceneItem(x: width / 2, y: viewBounds.y1 - b.height - 4)
            group.align = "center"
            group.orient = "top"
            group.angle = 0
            group.marks = [SceneMark(type: .text, role: "title-text", items: [text])]
            viewBounds.union(b.translated(group.x, group.y))
            titleMark = SceneMark(type: .group, role: "title", items: [group])
        }

        // viewSizeLayout(): room around the plot for what sticks out of it.
        let left = max(0, (-viewBounds.x1).rounded(.up)), top = max(0, (-viewBounds.y1).rounded(.up))
        let right = max(0, (viewBounds.x2 - width).rounded(.up)), bottom = max(0, (viewBounds.y2 - height).rounded(.up))

        var root = SceneItem()
        root.width = width
        root.height = height
        root.fill = .color("transparent")
        root.stroke = .color(theme.grid)
        root.marks = gridMarks + axisMarks + marks
        for item in legendItems {
            var mark = SceneMark(type: .group, role: "legend", items: [item])
            mark.orient = "right"
            root.marks.append(mark)
        }
        if let titleMark { root.marks.append(titleMark) }
        var frame = SceneMark(type: .group, role: "frame", name: "root", items: [root])
        frame.interactive = true

        var scene = Scene(width: width + left + right + 2 * Layout.padding, height: height + top + bottom + 2 * Layout.padding,
                          originX: left + Layout.padding, originY: top + Layout.padding, root: frame, background: theme.background,
                          summary: summary(marks), notes: notes)
        scene.encoding = SceneEncoding(x: encodingChannel(.x, x), y: encodingChannel(.y, y))
        return scene
    }

    func encodingChannel(_ channel: Channel, _ scale: ChartScale?) -> SceneEncoding.Channel? {
        guard let scale, let r = units.compactMap({ $0[channel] }).first(where: \.hasField) else { return nil }
        let stacked = units.first { $0.stack?.channel == channel }?.stack
        return .init(field: stacked?.field ?? r.field, title: axisTitle(channel) ?? r.title, isNumeric: !scale.isDiscrete && scale.kind != .time)
    }

    /// The titles of everything shown along x (or y), each once.
    func axisTitle(_ channel: Channel) -> String? {
        var titles: [String] = []
        for unit in units {
            for c in [channel, channel == .x ? Channel.x2 : .y2] {
                guard let r = unit[c], r.hasField, !r.title.isEmpty, !titles.contains(r.title) else { continue }
                titles.append(r.title)
            }
        }
        return titles.isEmpty ? nil : titles.joined(separator: ", ")
    }

    func axisPlan(_ channel: Channel, _ scale: ChartScale, cross: Double, length: Double, gridScale: ChartScale?) -> AxisPlan? {
        let uses = units.compactMap { u in u[channel].map { (u, $0) } }
        guard let (_, first) = uses.first(where: { $0.1.hasField }) ?? uses.first else { return nil }
        let defs = uses.compactMap { $0.1.def.axis }
        if defs.contains(where: \.hidden) { return nil }
        var title = axisTitle(channel)
        if let explicit = defs.compactMap({ $0.title }).first { title = explicit }
        else if case .some(.none) = first.def.title { title = nil }
        // A stack normalized to 1 is read in per cent.
        let normalized = units.contains { $0.stack?.channel == channel && $0.stack?.mode == .normalize }
        var plan = AxisPlan(scale: scale, channel: channel, orient: channel == .x ? "bottom" : "left", title: title, format: defs.compactMap(\.format).first ?? (normalized ? ".0%" : nil),
                            grid: defs.compactMap(\.grid).first ?? (!scale.isDiscrete && !first.isBinned), gridScale: gridScale,
                            labelAngle: defs.compactMap(\.labelAngle).first, cross: cross, length: length)
        if let count = defs.compactMap(\.tickCount).first { plan.tickCount = Double(count) }
        else if !scale.isDiscrete, scale.kind != .log {
            let single = first.def.timeUnit?.parts.count == 1 ? first.def.timeUnit?.parts.first : nil
            if single != .month, single != .hours, single != .day, single != .quarter {
                plan.tickCount = (length / (first.isBinned ? 10 : 40)).rounded(.up)
            }
        }
        if let unit = first.def.timeUnit, let smallest = unit.parts.last, !scale.isDiscrete {
            // The smallest step the labels can tell apart: one of the time unit's smallest part.
            switch smallest {
            case .year: plan.tickMinStep = date.make(2002, 0, 1) - date.make(2001, 0, 1)
            case .quarter: plan.tickMinStep = date.make(2001, 3, 1) - date.make(2001, 0, 1)
            case .month: plan.tickMinStep = date.make(2001, 1, 1) - date.make(2001, 0, 1)
            case .week: plan.tickMinStep = date.make(2001, 0, 8) - date.make(2001, 0, 1)
            case .date, .day: plan.tickMinStep = date.make(2001, 0, 2) - date.make(2001, 0, 1)
            case .hours: plan.tickMinStep = 3_600_000
            case .minutes: plan.tickMinStep = 60_000
            case .seconds: plan.tickMinStep = 1000
            case .milliseconds: plan.tickMinStep = 1
            }
        }
        plan.labels = defs.compactMap(\.labels).first ?? true
        plan.ticks = defs.compactMap(\.ticks).first ?? true
        plan.domain = defs.compactMap(\.domain).first ?? true
        if uses.contains(where: { $0.0.mark.kind == .rect && ($0.1.type.isDiscrete || $0.1.isBinned) }) { plan.zindex = 1 }
        return plan
    }

    func legendPlans(color: ChartScale?, size: ChartScale?, shape: ChartScale?, opacity: ChartScale?, plotHeight: Double) -> [GuideBuilder.LegendPlan] {
        var plans: [(key: String, plan: GuideBuilder.LegendPlan)] = []
        for (channel, scale) in [(Channel.color, color), (.size, size), (.shape, shape), (.opacity, opacity)] {
            guard let scale else { continue }
            let uses = units.compactMap { u in u[channel].map { (u, $0) } }.filter { $0.1.hasField }
            guard let (unit, r) = uses.first else { continue }
            let defs = uses.compactMap { $0.1.def.legend }
            if defs.contains(where: \.hidden) { continue }
            var title: String? = r.title
            if let explicit = defs.compactMap({ $0.title }).first { title = explicit }
            let mark = unit.mark
            var symbolType: String
            switch mark.kind {
            case .bar, .rect, .square: symbolType = "square"
            case .line, .rule: symbolType = "stroke"
            default: symbolType = "circle"
            }
            if channel != .shape, let fixed = unit[.shape]?.def.value?.text ?? mark.shape { symbolType = fixed }
            let markColor = (unit.filled ? mark.fill : mark.stroke) ?? mark.color ?? (mark.kind == .rule || mark.kind == .text ? options.theme.text : options.theme.mark)
            let markOpacity = mark.opacity ?? ([.point, .tick, .circle, .square].contains(mark.kind) && !unit.isAggregated ? 0.7 : nil)
            let key = (title ?? "") + "\u{1}" + r.field
            // Channels that show the same field share a legend, unless one of them is a gradient.
            if let i = plans.firstIndex(where: { $0.key == key && !$0.plan.isGradient }), !(channel == .color && scale.ramp != nil) {
                switch channel {
                case .color: plans[i].plan.color = scale
                case .size: plans[i].plan.size = scale
                case .shape: plans[i].plan.shape = scale
                default: plans[i].plan.opacity = scale
                }
                continue
            }
            var plan = GuideBuilder.LegendPlan(title: title, symbolType: symbolType, symbolFill: unit.filled ? markColor : "transparent",
                                               symbolStroke: unit.filled ? "transparent" : markColor, symbolOpacity: markOpacity, filled: unit.filled,
                                               gradientOpacity: markOpacity, plotHeight: plotHeight)
            switch channel {
            case .color: plan.color = scale
            case .size: plan.size = scale
            case .shape: plan.shape = scale
            default: plan.opacity = scale
            }
            plans.append((key, plan))
        }
        return plans.map(\.plan)
    }

    /// "bar, x = region, y = revenue, 12 marks".
    func summary(_ marks: [SceneMark]) -> String {
        var kinds: [String] = []
        for unit in units where !kinds.contains(unit.mark.kind.rawValue) { kinds.append(unit.mark.kind.rawValue) }
        var parts = [kinds.joined(separator: " + ")]
        for channel in [Channel.x, .y, .color, .size, .shape, .opacity] {
            var titles: [String] = []
            for unit in units {
                guard let r = unit[channel], r.hasField else { continue }
                let t = r.title.isEmpty ? r.field : r.title
                if !titles.contains(t) { titles.append(t) }
            }
            if !titles.isEmpty { parts.append("\(channel.rawValue) = \(titles.joined(separator: " and "))") }
        }
        var count = 0, lines = 0
        for mark in marks {
            if mark.type == .group { lines += mark.items.count; count += mark.items.reduce(0) { $0 + ($1.marks.first?.items.count ?? 0) } }
            else if mark.type == .line || mark.type == .area { lines += 1; count += mark.items.count }
            else { count += mark.items.count }
        }
        if lines > 0 { parts.append("\(lines) \(units.contains { $0.mark.kind == .area } ? "area" : "line")\(lines == 1 ? "" : "s") through \(count) points") }
        else { parts.append("\(count) mark\(count == 1 ? "" : "s")") }
        return parts.joined(separator: ", ")
    }
}
