// The scales of a chart: one for x, one for y and one for each of colour, size, shape and
// opacity that a field is shown by, shared by all layers. Which type a scale has, what its
// domain and range are, whether it includes zero and is made nice follows Vega-Lite 6.5.0
// (BSD-3-Clause, Copyright 2015-2025 University of Washington Interactive Data Lab):
// src/compile/scale/type.ts, domain.ts, range.ts, properties.ts; setting the scale up from
// those follows Vega 6.4.0, packages/vega-encode/src/Scale.js.
import Foundation

struct ChartScale {
    var channel: Channel
    var kind: ScaleKind
    var type: FieldType
    /// Positions, sizes and opacities of numbers and times; for a continuous colour its domain (the range is 0...1).
    var continuous: ContinuousScale?
    var band: BandScale?
    /// The values of a discrete scale, in order.
    var domain: [DataValue] = [] {
        didSet {
            places = [:]
            for (i, value) in domain.enumerated() where places[value] == nil { places[value] = i }
        }
    }
    /// Where each value is in `domain` (a colour or a shape is looked up for every row).
    private var places: [DataValue: Int] = [:]
    func place(of value: DataValue) -> Int? { places[value] }
    /// What a discrete colour or shape scale gives for each value of the domain (cycled).
    var outputs: [String] = []
    var ramp: (@Sendable (Double) -> ChartColor)?
    var title = ""
    var timeUnit: TimeUnit?
    /// The mark the scale was first used by: decides the legend's symbols.
    var mark: MarkKind = .point

    var isDiscrete: Bool { kind.isDiscrete }

    /// Where a value is along x or y (for a band scale the beginning of its band).
    func position(_ value: DataValue?) -> Double? {
        guard let value else { return nil }
        if let band { return band(value) }
        guard let continuous, let n = value.number, !n.isNaN else { return nil }
        let p = continuous(n)
        return p.isFinite ? p : nil
    }

    func number(_ value: DataValue?) -> Double? {
        guard let continuous, let n = value?.number, !n.isNaN else { return nil }
        // (A value the scale has no place for, as zero on a logarithmic one: no number, and not one that is none.)
        let size = continuous(n)
        return size.isFinite ? size : nil
    }

    func color(_ value: DataValue?) -> String? {
        guard let value else { return nil }
        if let ramp, let continuous {
            guard let n = value.number, !n.isNaN else { return nil }
            return ramp(continuous.fraction(n)).css
        }
        guard !outputs.isEmpty, let i = place(of: value) else { return nil }
        return outputs[i % outputs.count]
    }

    var bandwidth: Double { band?.bandwidth ?? 0 }
}

struct ScaleBuilder {
    var units: [Unit]
    var options: ChartOptions
    var date: JSDate
    var theme: ChartTheme { options.theme }

    static let step = 20.0

    /// Every use of a channel by a layer.
    func uses(_ channel: Channel) -> [(unit: Unit, resolved: ResolvedChannel)] {
        units.compactMap { u in u[channel].map { (u, $0) } }.filter { !$0.resolved.isValue }
    }

    func scaleKind(_ channel: Channel) -> (ScaleKind, FieldType)? {
        let all = uses(channel)
        // A layer that only places a rule or a label at a data value goes by the other layers.
        guard let first = all.first(where: { $0.resolved.hasField }) ?? all.first else { return nil }
        let type = first.resolved.type
        if let explicit = all.compactMap({ $0.resolved.def.scale?.type }).first { return (explicit, type) }
        switch type {
        case .quantitative: return (.linear, type)
        case .temporal: return (.time, type)
        case .nominal, .ordinal:
            if channel != .x && channel != .y { return (.ordinal, type) }
            let banded = all.contains { [.rect, .bar, .rule, .tick].contains($0.unit.mark.kind) }
            return (banded ? .band : .point, type)
        }
    }

    /// The values of the fields a continuous scale has to cover.
    func extent(_ channel: Channel) -> (lo: Double, hi: Double, bins: BinParameters?)? {
        var lo = Double.infinity, hi = -Double.infinity
        var bins: BinParameters?
        // A logarithmic scale has no place for zero, and none for both signs at once: it covers
        // the values above zero, or else those below.
        let isLog = scaleKind(channel)?.0 == .log
        var lowBelow = Double.infinity, highBelow = -Double.infinity
        func add(_ v: Double?) {
            guard let v, v.isFinite else { return }
            if isLog, v <= 0 {
                if v < 0 { lowBelow = min(lowBelow, v); highBelow = max(highBelow, v) }
                return
            }
            lo = min(lo, v); hi = max(hi, v)
        }
        let second: Channel? = channel == .x ? .x2 : channel == .y ? .y2 : nil
        for (unit, r) in uses(channel) {
            if r.isDatum { add(datumNumber(r)); continue }
            var fields = [r.field]
            if let stack = unit.stack, stack.channel == channel { fields = [stack.start, stack.end] }
            else if r.isBinned, let b = unit.bins[r.field] {
                add(b.start); add(b.stop)
                bins = b
                fields = []
            } else if r.hasTimeUnit, let end = r.fieldEnd, usesTimeUnitBand(unit, channel) { fields = [r.field, end] }
            if let second, let r2 = unit[second] {
                if r2.isDatum { add(datumNumber(r2)) } else { fields.append(r2.field) }
            }
            for row in unit.rows { for f in fields { add(InMemoryTransformer.valid(row[f])) } }
        }
        if isLog, lo > hi { lo = lowBelow; hi = highBelow }
        guard lo <= hi else { return nil }
        return (lo, hi, bins)
    }

    func datumNumber(_ r: ResolvedChannel) -> Double? {
        guard let d = r.def.datum else { return nil }
        if r.type == .temporal, case .string(let s) = d { return date.parse(s) }
        return d.number
    }

    /// A bar or rect over a time unit spans the unit: from its beginning to its end.
    func usesTimeUnitBand(_ unit: Unit, _ channel: Channel) -> Bool {
        guard let r = unit[channel], r.hasTimeUnit, r.type == .temporal else { return false }
        guard unit[channel == .x ? .x2 : .y2] == nil else { return false }
        return unit.mark.kind == .bar || unit.mark.kind == .rect
    }

    /// The values of a discrete scale, ordered as the first layer's sort says.
    func discreteDomain(_ channel: Channel, sortKeys: [DataValue: Double]?) -> [DataValue] {
        let all = uses(channel)
        guard let first = all.first else { return [] }
        if let explicit = all.compactMap({ $0.resolved.def.scale?.domain }).first { return explicit }
        var seen = Set<DataValue>(), values: [DataValue] = []
        for (unit, r) in all {
            if r.isDatum { if let d = r.def.datum, seen.insert(d).inserted { values.append(d) }; continue }
            for row in unit.rows {
                let v = row[r.field] ?? .null
                if seen.insert(v).inserted { values.append(v) }
            }
        }
        // Vega leaves null out of a domain.
        values.removeAll { $0.isNull }
        switch first.resolved.def.sort {
        case .some(.none):
            return values
        case .some(.descending):
            return values.sorted(by: DataValue.ascending).reversed()
        case .some(.values(let order)):
            let index = Dictionary(order.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { a, _ in a })
            return values.enumerated().sorted { a, b in
                let x = index[a.element] ?? order.count, y = index[b.element] ?? order.count
                return x != y ? x < y : a.offset < b.offset
            }.map(\.element)
        case .some(.channel(_, let descending)), .some(.field(_, _, let descending)):
            guard let sortKeys else { return values.sorted(by: DataValue.ascending) }
            return values.enumerated().sorted { a, b in
                let x = sortKeys[a.element] ?? .nan, y = sortKeys[b.element] ?? .nan
                if x == y || (x.isNaN && y.isNaN) { return a.offset < b.offset }
                if x.isNaN { return !descending }
                if y.isNaN { return descending }
                return descending ? x > y : x < y
            }.map(\.element)
        default:
            return values.sorted(by: DataValue.ascending)
        }
    }

    /// The padding of a band scale: by the first layer whose mark takes a band.
    func bandPadding(_ channel: Channel) -> Double {
        for (unit, _) in uses(channel) {
            switch unit.mark.kind {
            case .bar: return 0.1
            case .tick: return 0.25
            case .rect, .rule: return 0
            default: continue
            }
        }
        return 0
    }

    func isReversed(_ channel: Channel) -> Bool {
        uses(channel).compactMap { $0.resolved.def.scale?.reverse }.first ?? false
    }

    /// The plot's width or height when the spec gives none: a step for each value of a discrete
    /// scale, 300 for a continuous one, one step when nothing is shown along it.
    func defaultSize(_ channel: Channel, kind: ScaleKind?, count: Int) -> Double {
        guard let kind else { return ScaleBuilder.step }
        switch kind {
        case .band:
            let inner = bandPadding(channel)
            return bandSpace(count, inner, inner / 2) * ScaleBuilder.step
        case .point:
            return bandSpace(count, 1, 0.5) * ScaleBuilder.step
        default:
            return 300
        }
    }

    // properties.ts: zero()
    func zero(_ channel: Channel, kind: ScaleKind, explicitDomain: [DataValue]?) -> Bool {
        let all = uses(channel)
        if let z = all.compactMap({ $0.resolved.def.scale?.zero }).first { return z }
        guard kind == .linear || kind == .sqrt || kind == .pow else { return false }
        if let explicitDomain {
            if let a = explicitDomain.first?.number, let b = explicitDomain.last?.number, a <= 0, b >= 0 { return true }
            return false
        }
        guard let (unit, r) = all.first(where: { $0.resolved.hasField }) ?? all.first else { return false }
        if channel == .size, r.type == .quantitative { return true }
        guard channel == .x || channel == .y, !r.isBinned else { return false }
        let kind = unit.mark.kind
        if [.bar, .area, .line].contains(kind) {
            if (unit.orient == "horizontal" && channel == .y) || (unit.orient == "vertical" && channel == .x) { return false }
        }
        return true
    }

    func position(_ channel: Channel, size: Double, sortKeys: [DataValue: Double]?) -> ChartScale? {
        guard let (kind, type) = scaleKind(channel) else { return nil }
        let all = uses(channel)
        let first = all.first(where: { $0.resolved.hasField }) ?? all[0]
        var scale = ChartScale(channel: channel, kind: kind, type: type)
        scale.timeUnit = first.resolved.def.timeUnit
        scale.mark = first.unit.mark.kind
        let reversed = isReversed(channel)
        if kind.isDiscrete {
            scale.domain = discreteDomain(channel, sortKeys: sortKeys)
            var range = [0, size]
            if reversed { range.reverse() }
            let inner = kind == .point ? 1 : bandPadding(channel)
            let outer = kind == .point ? 0.5 : inner / 2
            scale.band = BandScale(domain: scale.domain, range: range, paddingInner: inner, paddingOuter: outer)
            return scale
        }
        var range = channel == .x ? [0, size] : [size, 0]
        if reversed { range.reverse() }
        let explicit = all.compactMap { $0.resolved.def.scale?.domain }.first
        var domain: [Double]
        var bins: BinParameters?
        if let explicit {
            domain = explicit.compactMap { v -> Double? in
                if kind == .time, case .string(let s) = v { return date.parse(s) }
                return v.number
            }
            if domain.count < 2 { domain = [0, 1] }
            domain = [domain[0], domain[domain.count - 1]]
        } else if let e = extent(channel) {
            domain = [e.lo, e.hi]
            bins = e.bins
        } else {
            domain = kind == .log ? [1, 10] : [0, 0]
        }
        // Scale.js: configureDomain
        if zero(channel, kind: kind, explicitDomain: explicit) {
            if domain[0] > 0 { domain[0] = 0 }
            if domain[1] < 0 { domain[1] = 0 }
        }
        // A bar on a continuous scale that is neither binned nor a time unit is 5 wide: room for half of it at either end.
        if kind == .linear || kind == .time, domain[0] != domain[1], let pad = continuousBarPadding(channel), size > 2 * pad {
            let frac = size / (size - 2 * pad)
            let mid = (domain[0] + domain[1]) / 2
            domain = [mid + (domain[0] - mid) * frac, mid + (domain[1] - mid) * frac]
        }
        var c = ContinuousScale(kind: kind, domain: domain, range: range, date: date)
        if let bins { c.bins = bins.boundaries }
        let nice = all.compactMap { $0.resolved.def.scale?.nice }.first ?? (bins == nil && explicit == nil && kind != .time)
        if nice { c.nice() }
        scale.continuous = c
        return scale
    }

    func continuousBarPadding(_ channel: Channel) -> Double? {
        for (unit, r) in uses(channel) where unit.mark.kind == .bar && !r.isBinned && !r.hasTimeUnit {
            if (unit.orient == "vertical" && channel == .x) || (unit.orient == "horizontal" && channel == .y) { return 5 }
        }
        return nil
    }

    func color() -> ChartScale? {
        guard let (kind, type) = scaleKind(.color) else { return nil }
        let all = uses(.color)
        let first = all[0]
        var scale = ChartScale(channel: .color, kind: kind, type: type)
        scale.timeUnit = first.resolved.def.timeUnit
        scale.mark = first.unit.mark.kind
        let def = all.compactMap { $0.resolved.def.scale }.first
        let reversed = def?.reverse ?? false
        if kind == .ordinal {
            scale.domain = discreteDomain(.color, sortKeys: nil)
            let n = max(1, scale.domain.count)
            var colors: [String]
            if let range = def?.range { colors = range.map(\.text) }
            else if let name = def?.scheme {
                if let list = ColorScheme.discrete(name) { colors = list }
                else { colors = ColorScheme.quantize(ColorScheme.continuous(name)!, n) }
            } else if type == .ordinal {
                colors = ColorScheme.quantize(ColorScheme.continuous("blues")!, n)
            } else {
                colors = ColorScheme.discrete("tableau10")!
            }
            if reversed { colors.reverse() }
            scale.outputs = colors
            return scale
        }
        var domain: [Double]
        if let explicit = def?.domain, explicit.count >= 2, let a = explicit.first?.number, let b = explicit.last?.number { domain = [a, b] }
        else if let e = extent(.color) { domain = [e.lo, e.hi] }
        else { domain = [0, 1] }
        if def?.zero == true {
            if domain[0] > 0 { domain[0] = 0 }
            if domain[1] < 0 { domain[1] = 0 }
        }
        var c = ContinuousScale(kind: kind, domain: domain, range: [0, 1], date: date)
        if def?.nice == true { c.nice() }
        scale.continuous = c
        var ramp: @Sendable (Double) -> ChartColor
        if let range = def?.range {
            ramp = D3Interpolate.piecewise(range.compactMap { ChartColor($0.text) }, .hcl)
        } else if let name = def?.scheme, let f = ColorScheme.continuous(name) {
            ramp = f
        } else if let name = def?.scheme, let list = ColorScheme.discrete(name) {
            ramp = D3Interpolate.piecewise(list.compactMap(ChartColor.init))
        } else {
            ramp = ColorScheme.continuous(first.unit.mark.kind == .rect ? "yellowgreenblue" : "blues")!
        }
        if reversed { let f = ramp; ramp = { f(1 - $0) } }
        scale.ramp = ramp
        return scale
    }

    func quantity(_ channel: Channel) -> ChartScale? {
        guard let (kind, type) = scaleKind(channel) else { return nil }
        let all = uses(channel)
        let first = all[0]
        var scale = ChartScale(channel: channel, kind: kind, type: type)
        scale.mark = first.unit.mark.kind
        let def = all.compactMap { $0.resolved.def.scale }.first
        var domain: [Double]
        if let explicit = def?.domain, let a = explicit.first?.number, let b = explicit.last?.number { domain = [a, b] }
        else if let e = extent(channel) { domain = [e.lo, e.hi] }
        else { domain = [0, 1] }
        if zero(channel, kind: kind, explicitDomain: def?.domain) {
            if domain[0] > 0 { domain[0] = 0 }
            if domain[1] < 0 { domain[1] = 0 }
        }
        var range: [Double]
        if let r = def?.range, r.count == 2, let a = r[0].number, let b = r[1].number { range = [a, b] }
        else if channel == .opacity { range = [0.3, 0.8] }
        else if first.unit.mark.kind == .text { range = [8, 40] }
        else { range = [4, pow(0.95 * ScaleBuilder.step, 2)] }
        if def?.reverse == true { range.reverse() }
        var c = ContinuousScale(kind: kind, domain: domain, range: range, date: date)
        if def?.nice == true { c.nice() }
        scale.continuous = c
        return scale
    }

    static let symbols = ["circle", "square", "triangle-up", "cross", "diamond", "triangle-right", "triangle-down", "triangle-left"]

    func shape() -> ChartScale? {
        guard let (kind, type) = scaleKind(.shape) else { return nil }
        let all = uses(.shape)
        var scale = ChartScale(channel: .shape, kind: kind, type: type)
        scale.mark = all[0].unit.mark.kind
        scale.domain = discreteDomain(.shape, sortKeys: nil)
        scale.outputs = all.compactMap { $0.resolved.def.scale?.range }.first?.map(\.text) ?? ScaleBuilder.symbols
        return scale
    }
}
