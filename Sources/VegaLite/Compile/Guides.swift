// Axes and legends as scene marks. What an axis and a legend are made of, where their parts
// go and which labels give way when they would overlap is Vega's: ported from Vega 6.4.0
// (BSD-3-Clause, Copyright 2015-2025 University of Washington Interactive Data Lab),
// packages/vega-parser/src/parsers/axis.js, legend.js and guides/*.js, packages/vega-encode/src/
// AxisTicks.js and LegendEntries.js, packages/vega-scale/src/ticks.js and labels.js,
// packages/vega-view-transforms/src/Overlap.js and layout/axis.js, legend.js, grid.js. Which
// properties an axis or legend has by default is Vega-Lite's (src/compile/axis/properties.ts,
// src/compile/legend/properties.ts). Vertical legends at the right only.
import Foundation

struct AxisPlan {
    var scale: ChartScale
    var channel: Channel
    /// "bottom" for x, "left" for y.
    var orient: String
    var title: String?
    var format: String?
    var grid: Bool
    var gridScale: ChartScale?
    var labelAngle: Double?
    var tickCount: Double?
    var tickMinStep: Double?
    var labels = true
    var ticks = true
    var domain = true
    var zindex = 0.0
    /// The length of the other side of the plot: how long grid lines are.
    var cross: Double
    var length: Double
}

struct GuideBuilder {
    var geometry: SceneGeometry
    var theme: ChartTheme
    var date: JSDate
    var separation = 0.0

    struct Tick {
        var value: DataValue
        var label: String
        var index: Double
    }

    // AxisTicks.js
    func ticks(_ plan: AxisPlan) -> [Tick] {
        let scale = plan.scale
        var values: [DataValue]
        var format: (DataValue) -> String
        if let c = scale.continuous {
            let count = c.tickCount(plan.tickCount ?? 10, minStep: plan.tickMinStep)
            let numbers = c.tickValues(count: count)
            values = numbers.map { scale.kind == .time ? .date($0) : .number($0) }
            format = labelFormat(scale, count: count, specifier: plan.format, skipLog: false)
        } else {
            values = scale.domain
            format = labelFormat(scale, count: 0, specifier: plan.format, skipLog: false)
        }
        let n = Double(max(1, values.count - 1))
        return values.enumerated().map { Tick(value: $0.element, label: format($0.element), index: Double($0.offset) / n) }
    }

    // vega-scale ticks.js: tickFormat
    func labelFormat(_ scale: ChartScale, count: Double, specifier: String?, skipLog: Bool) -> (DataValue) -> String {
        let timeFormat = D3TimeFormat(date)
        let temporal = scale.kind == .time || scale.type == .temporal || scale.timeUnit != nil
        if temporal {
            let spec = specifier ?? scale.timeUnit.map { VegaTime.specifier($0.parts, ["year-month": "%b %Y ", "year-month-date": "%b %d, %Y "]) }
            if let spec { return { $0.number.map { timeFormat.string($0, spec) } ?? $0.text } }
            if scale.kind == .time {
                let multi = VegaTime(date).multiFormat()
                return { $0.number.map(multi) ?? $0.text }
            }
            return { $0.number.map { timeFormat.string($0, "%b %d, %Y") } ?? $0.text }
        }
        guard let c = scale.continuous else {
            if let specifier, let f = D3Format.format(specifier) { return { $0.number.map(f) ?? $0.text } }
            return { $0.text }
        }
        if scale.kind == .log {
            let f = VegaFormat.formatFloat(specifier) ?? { JSNumber.string($0) }
            if skipLog || c.bins != nil { return { $0.number.map(f) ?? "" } }
            let test = c.logTickFilter(count: count)
            return { v in v.number.map { test($0) ? f($0) : "" } ?? "" }
        }
        let f = VegaFormat.formatSpan(c.domain[0], c.domain[c.domain.count - 1], count, specifier) ?? { JSNumber.string($0) }
        return { $0.number.map(f) ?? $0.text }
    }

    /// Where a tick's value is along the axis; `band` is how far into a band (0.5: its middle).
    func tickPosition(_ scale: ChartScale, _ value: DataValue, band: Double) -> Double {
        (scale.position(value) ?? 0) + scale.bandwidth * band
    }

    // Overlap.js
    func removeOverlap(_ items: inout [SceneItem], greedy: Bool) {
        let boxes = items.map { geometry.textBounds($0) }
        var source = items.indices.filter { boxes[$0].width > 1 && boxes[$0].height > 1 }
        guard !source.isEmpty else { return }
        for i in source { items[i].opacity = 1 }
        let separation = self.separation
        func intersect(_ a: Bounds, _ b: Bounds) -> Bool { separation > max(b.x1 - a.x2, a.x1 - b.x2, b.y1 - a.y2, a.y1 - b.y2) }
        func hasOverlap(_ list: [Int]) -> Bool {
            guard list.count > 1 else { return false }
            for k in 1..<list.count where intersect(boxes[list[k - 1]], boxes[list[k]]) { return true }
            return false
        }
        func reduce(_ list: [Int]) -> [Int] {
            if greedy {
                var kept: [Int] = []
                for i in list {
                    if let last = kept.last, intersect(boxes[last], boxes[i]) { items[i].opacity = 0 } else { kept.append(i) }
                }
                return kept
            }
            var kept: [Int] = []
            for (k, i) in list.enumerated() {
                if k % 2 == 1 { items[i].opacity = 0 } else { kept.append(i) }
            }
            return kept
        }
        let all = source
        if source.count >= 3, hasOverlap(source) {
            repeat { source = reduce(source) } while source.count >= 3 && hasOverlap(source)
            if source.count < 3, let last = all.last, items[last].opacity == 0 {
                if source.count > 1 { items[source[source.count - 1]].opacity = 0 }
                items[last].opacity = 1
            }
        }
    }

    struct BuiltAxis {
        var mark: SceneMark
        /// The axis' box in the plot's coordinates, title included.
        var bounds: Bounds
    }

    /// The grid lines of an axis: a group of its own, under everything else.
    func gridAxis(_ plan: AxisPlan, width: Double, height: Double) -> BuiltAxis {
        let isX = plan.orient == "bottom" || plan.orient == "top"
        let sign: Double = plan.orient == "left" || plan.orient == "top" ? 1 : -1
        let band = plan.scale.kind == .band
        var items: [SceneItem] = []
        for tick in ticks(plan) {
            let p = D3Array.jsRound(tickPosition(plan.scale, tick.value, band: 0.5) + (band ? -0.5 : 0))
            var item = SceneItem()
            // From the other scale's range start to its end, on the side the plot is.
            let range = plan.gridScale?.continuous?.range ?? plan.gridScale?.band?.range ?? [0, plan.cross]
            let r0 = sign * range[0] + 0, r1 = sign * range[range.count - 1] + 0
            if isX { item.x = p; item.y = r0; item.y2 = r1 } else { item.y = p; item.x = r0; item.x2 = r1 }
            item.opacity = 1
            item.stroke = .color(theme.grid)
            item.strokeWidth = 1
            items.append(item)
        }
        var group = SceneItem()
        group.x = 0.5
        group.y = (plan.orient == "bottom" ? height : 0) + 0.5
        group.marks = [SceneMark(type: .rule, role: "axis-grid", items: items)]
        var mark = SceneMark(type: .group, role: "axis", items: [group])
        mark.orient = plan.orient
        mark.zindex = 0
        var bounds = Bounds(0, 0, isX ? plan.length : 0, isX ? 0 : plan.length)
        bounds.translate(0, plan.orient == "bottom" ? height : 0)
        return BuiltAxis(mark: mark, bounds: bounds)
    }

    func axis(_ plan: AxisPlan, width: Double, height: Double) -> BuiltAxis {
        let orient = plan.orient
        let isX = orient == "bottom" || orient == "top"
        let sign: Double = orient == "left" || orient == "top" ? -1 : 1
        let band = plan.scale.kind == .band
        let offset = band ? -0.5 : 0.0
        let tickSize = 5.0, labelPadding = 2.0, titlePadding = 4.0
        let all = ticks(plan)
        var children: [SceneMark] = []
        var tickBounds = Bounds(), labelBounds = Bounds()

        if plan.ticks {
            var items: [SceneItem] = []
            for tick in all {
                let p = D3Array.jsRound(tickPosition(plan.scale, tick.value, band: 0.5) + offset)
                var item = SceneItem()
                if isX { item.x = p; item.y = 0; item.y2 = sign * tickSize } else { item.y = p; item.x = 0; item.x2 = sign * tickSize }
                item.opacity = 1
                item.stroke = .color(theme.axis)
                item.strokeWidth = 1
                items.append(item)
            }
            let mark = SceneMark(type: .rule, role: "axis-tick", items: items)
            tickBounds = geometry.bounds(of: mark)
            children.append(mark)
        }

        if plan.labels {
            let range = plan.scale.continuous?.range ?? plan.scale.band?.range ?? [0, plan.length]
            let size = plan.ticks ? tickSize : 0
            // Vega-Lite: the labels of a discrete x axis stand upright; a quantity's or a date's first and last label stay inside the axis.
            var angle = plan.labelAngle
            if angle == nil, isX, plan.scale.type.isDiscrete, plan.scale.timeUnit == nil { angle = 270 }
            let normalized = angle.map { (($0.truncatingRemainder(dividingBy: 360)) + 360).truncatingRemainder(dividingBy: 360) }
            var align: String?, baseline: String?
            if let a = normalized {
                if isX {
                    baseline = (45 < a && a < 135) || (225 < a && a < 315) ? "middle" : ((a <= 45 || 315 <= a) == (orient == "top") ? "bottom" : "top")
                    align = a.truncatingRemainder(dividingBy: 180) == 0 ? nil : ((0 < a && a < 180) == (orient == "bottom") ? "left" : "right")
                } else {
                    baseline = a <= 45 || 315 <= a || (135 <= a && a <= 225) ? nil : ((45 <= a && a <= 135) == (orient == "left") ? "top" : "bottom")
                    align = (a + 90).truncatingRemainder(dividingBy: 180) == 0 ? "center" : ((90 < a && a < 270) == (orient == "left") ? "left" : "right")
                }
            }
            let flush = isX && !plan.scale.isDiscrete && align == nil
            var items: [SceneItem] = []
            for tick in all {
                let p = tickPosition(plan.scale, tick.value, band: 0.5) + offset
                var item = SceneItem()
                let away = sign * (size + labelPadding)
                if isX { item.x = p; item.y = away } else { item.y = p; item.x = away }
                if isX {
                    if let align { item.align = align }
                    else if flush {
                        // vega-util flush(): the label at an end of the axis is set against the end.
                        let a = min(range[0], range[range.count - 1]), b = max(range[0], range[range.count - 1])
                        let raw = tickPosition(plan.scale, tick.value, band: 0)
                        let l = abs(raw - a), r = abs(b - raw)
                        item.align = l < r && l <= 1 ? "left" : r <= 1 ? "right" : "center"
                    } else { item.align = "center" }
                    item.baseline = baseline ?? (orient == "top" ? "bottom" : "top")
                } else {
                    item.align = align ?? (orient == "right" ? "left" : "right")
                    item.baseline = baseline ?? "middle"
                }
                item.fill = .color(theme.text)
                item.opacity = 1
                item.text = tick.label
                item.angle = normalized ?? 0
                item.limit = 180
                item.font = "sans-serif"
                item.fontSize = 10
                items.append(item)
            }
            // Vega-Lite: labels of anything but a nominal field give way to each other.
            if plan.scale.type != .nominal {
                removeOverlap(&items, greedy: plan.scale.kind == .log)
            }
            let mark = SceneMark(type: .text, role: "axis-label", items: items)
            labelBounds = geometry.bounds(of: mark)
            children.append(mark)
        }

        if plan.domain {
            var item = SceneItem()
            let range = plan.scale.continuous?.range ?? plan.scale.band?.range ?? [0, plan.length]
            if isX { item.x = range[0]; item.y = 0; item.x2 = range[range.count - 1] } else { item.x = 0; item.y = range[0]; item.y2 = range[range.count - 1] }
            item.opacity = 1
            item.stroke = .color(theme.axis)
            item.strokeWidth = 1
            children.append(SceneMark(type: .rule, role: "axis-domain", items: [item]))
        }

        // layout/axis.js
        var bounds = Bounds()
        bounds.union(tickBounds)
        bounds.union(labelBounds)
        let extent: Double
        switch orient {
        case "left": extent = max(0, min(200, bounds.isEmpty ? 0 : -bounds.x1)); bounds.add(-extent, 0); bounds.add(0, plan.length)
        case "top": extent = max(0, min(200, bounds.isEmpty ? 0 : -bounds.y1)); bounds.add(0, -extent); bounds.add(plan.length, 0)
        case "right": extent = max(0, min(200, bounds.isEmpty ? 0 : bounds.x2)); bounds.add(0, 0); bounds.add(extent, plan.length)
        default: extent = max(0, min(200, bounds.isEmpty ? 0 : bounds.y2)); bounds.add(0, 0); bounds.add(plan.length, extent)
        }

        if let title = plan.title, !title.isEmpty {
            var item = SceneItem()
            let mid = plan.length / 2
            let v = sign * (extent + titlePadding)
            if isX {
                item.x = mid; item.y = v
                item.baseline = orient == "top" ? "bottom" : "top"
                item.angle = 0
            } else {
                item.x = v; item.y = mid
                item.baseline = "bottom"
                item.angle = sign * 90
            }
            item.align = "center"
            item.fill = .color(theme.text)
            item.opacity = 1
            item.text = title
            item.font = "sans-serif"
            item.fontSize = 11
            item.fontWeight = "bold"
            // Vega bounds the title before it is moved out to its place, then moves the box.
            var unplaced = item
            if isX { unplaced.y = 0 } else { unplaced.x = 0 }
            bounds.union(geometry.textBounds(unplaced).translated(isX ? 0 : v, isX ? v : 0))
            children.append(SceneMark(type: .text, role: "axis-title", items: [item]))
        }

        let x = orient == "right" ? width : 0.0, y = orient == "bottom" ? height : 0.0
        var group = SceneItem()
        group.x = x + 0.5
        group.y = y + 0.5
        group.marks = children
        var mark = SceneMark(type: .group, role: "axis", items: [group])
        mark.orient = orient
        mark.zindex = plan.zindex
        return BuiltAxis(mark: mark, bounds: bounds.translated(x, y))
    }

    // MARK: legends

    struct LegendPlan {
        var title: String?
        /// The scales the legend shows: colour, size, shape and opacity that show the same field are one legend.
        var color: ChartScale?
        var size: ChartScale?
        var shape: ChartScale?
        var opacity: ChartScale?
        var symbolType: String
        /// The mark's own look, for what the legend's scales do not say.
        var symbolFill: String?
        var symbolStroke: String?
        var symbolOpacity: Double?
        var filled: Bool
        var gradientOpacity: Double?
        var plotHeight: Double

        var main: ChartScale { color ?? size ?? shape ?? opacity! }
        var isGradient: Bool { size == nil && shape == nil && opacity == nil && color?.ramp != nil }
    }

    struct BuiltLegend {
        var item: SceneItem
        var width: Double
        var height: Double
    }

    func legend(_ plan: LegendPlan) -> BuiltLegend {
        var entry = SceneItem()
        var entryBounds = Bounds()
        if plan.isGradient, let scale = plan.color, let c = scale.continuous, let ramp = scale.ramp {
            let length = max(64, min(200, plan.plotHeight)), thickness = 16.0
            // scale-gradient.js: a stop at each of about fifteen ticks and at both ends.
            var stops = c.ticks(count: 15)
            let lo = c.domain[0], hi = c.domain[c.domain.count - 1]
            if stops.first != lo { stops.insert(lo, at: 0) }
            if stops.last != hi { stops.append(hi) }
            var rect = SceneItem()
            rect.width = thickness
            rect.height = length
            rect.fill = .gradient(LinearGradient(x1: 0, y1: 1, x2: 0, y2: 0, stops: stops.map { .init(offset: c.fraction($0), color: ramp(c.fraction($0)).css) }))
            rect.opacity = plan.gradientOpacity ?? 1
            rect.stroke = .color(theme.grid)
            rect.strokeWidth = 0
            // LegendEntries.js, the gradient case.
            let count = c.tickCount(Double(max(2, 2 * Int(length / 100))))
            var values = c.tickValues(count: count)
            if values.count < 3, lo != hi { values = [lo, hi] }
            let format = labelFormat(scale, count: count, specifier: nil, skipLog: false)
            var labels: [SceneItem] = values.map { v in
                let perc = c.fraction(v)
                var item = SceneItem()
                item.x = thickness + 2
                item.y = (1 - perc) * length
                item.align = "left"
                item.baseline = perc <= 0 ? "bottom" : perc >= 1 ? "top" : "middle"
                item.fill = .color(theme.text)
                item.opacity = 1
                item.text = format(.number(v))
                item.font = "sans-serif"
                item.fontSize = 10
                return item
            }
            removeOverlap(&labels, greedy: false)
            let gradient = SceneMark(type: .rect, role: "legend-gradient", items: [rect])
            let labelMark = SceneMark(type: .text, role: "legend-label", items: labels)
            entry.marks = [gradient, labelMark]
            entryBounds.union(Bounds(0, 0, thickness, length))
            entryBounds.union(geometry.bounds(of: labelMark))
        } else {
            let scale = plan.main
            // LegendEntries.js, the symbol case.
            var values: [DataValue]
            var format: (DataValue) -> String
            if let c = scale.continuous, scale.ramp == nil {
                let count = c.tickCount(5)
                var numbers = scale.kind == .log ? c.tickValues(count: count).filter(c.logTickFilter(count: count)) : c.tickValues(count: count)
                if plan.size != nil, let first = numbers.first, c(first) == 0 { numbers.removeFirst() }
                values = numbers.map(DataValue.number)
                format = labelFormat(scale, count: count, specifier: nil, skipLog: true)
            } else {
                values = scale.domain
                format = labelFormat(scale, count: 0, specifier: nil, skipLog: true)
            }
            var ellipsis: String?
            if values.count > 30 {
                ellipsis = "\u{2026}\(values.count - 29) entries"
                values = Array(values.prefix(30))
            }
            let strokeWidth = 1.5, fontSize = 10.0
            func symbolSize(_ v: DataValue) -> Double { plan.size?.number(v) ?? 100 }
            func entrySize(_ v: DataValue) -> Double { max((symbolSize(v).squareRoot() + strokeWidth).rounded(.up), fontSize) }
            let offset = values.map(entrySize).max() ?? 8
            var groups: [SceneItem] = []
            var boxes: [Bounds] = []
            for (i, v) in values.enumerated() {
                let size = entrySize(v)
                var symbol = SceneItem()
                symbol.x = offset * 0.5
                symbol.y = size * 0.5
                // Without a colour scale the symbols are drawn in the mark's own colour.
                if let color = plan.color?.color(v) {
                    if plan.filled { symbol.fill = .color(color) } else { symbol.fill = .color("transparent"); symbol.stroke = .color(color) }
                } else {
                    symbol.fill = .color(plan.symbolFill ?? "transparent")
                    symbol.stroke = .color(plan.symbolStroke ?? theme.axis)
                }
                symbol.opacity = plan.opacity?.number(v) ?? plan.symbolOpacity ?? 1
                symbol.strokeWidth = strokeWidth
                symbol.size = symbolSize(v)
                symbol.shape = plan.shape.flatMap { s in s.domain.firstIndex(of: v).map { s.outputs[$0 % s.outputs.count] } } ?? plan.symbolType
                var label = SceneItem()
                label.x = offset + 4
                label.y = size * 0.5
                label.align = "left"
                label.baseline = "middle"
                label.fill = .color(theme.text)
                label.opacity = 1
                label.text = i == 29 && ellipsis != nil ? ellipsis : format(v)
                label.limit = 160
                label.font = "sans-serif"
                label.fontSize = fontSize
                var group = SceneItem()
                group.opacity = 1
                group.marks = [SceneMark(type: .symbol, role: "legend-symbol", items: [symbol]), SceneMark(type: .text, role: "legend-label", items: [label])]
                var box = geometry.bounds(of: symbol, type: .symbol)
                box.union(geometry.textBounds(label))
                boxes.append(box)
                groups.append(group)
            }
            // grid.js with one column: each entry below the one before, two points apart.
            var y = 0.0
            var widest = 0.0
            for i in groups.indices {
                if i > 0 { y += 2 + (boxes[i].y1 < 0 ? (-boxes[i].y1).rounded(.up) : 0) + boxes[i - 1].y2.rounded(.up) }
                groups[i].x = 0
                groups[i].y = y
                widest = max(widest, boxes[i].x2)
            }
            for i in groups.indices {
                groups[i].width = widest
                groups[i].height = boxes[i].y2
                entryBounds.union(boxes[i].translated(0, groups[i].y))
            }
            entry.marks = [SceneMark(type: .group, role: "scope", items: groups)]
        }

        var marks: [SceneMark] = []
        var bounds = Bounds()
        var entryY = 0.0
        var titleMark: SceneMark?
        if let title = plan.title, !title.isEmpty {
            var item = SceneItem()
            item.align = "left"
            item.baseline = "top"
            item.fill = .color(theme.text)
            item.opacity = 1
            item.orient = "top"
            item.text = title
            item.angle = 0
            item.limit = 180
            item.font = "sans-serif"
            item.fontSize = 11
            item.fontWeight = "bold"
            let b = geometry.textBounds(item)
            entryY = b.height + 5
            bounds.union(b)
            titleMark = SceneMark(type: .text, role: "legend-title", items: [item])
        }
        entry.x = 0
        entry.y = entryY
        bounds.union(entryBounds.translated(0, entryY))
        marks.append(SceneMark(type: .group, role: "legend-entry", items: [entry]))
        if let titleMark { marks.append(titleMark) }
        // legendBounds(): from the legend's own corner.
        bounds.x1 = 0
        bounds.y1 = 0
        var item = SceneItem()
        item.width = bounds.isEmpty ? 0 : bounds.width.rounded(.up)
        item.height = bounds.isEmpty ? 0 : bounds.height.rounded(.up)
        item.orient = "right"
        item.marks = marks
        return BuiltLegend(item: item, width: item.width ?? 0, height: item.height ?? 0)
    }
}
