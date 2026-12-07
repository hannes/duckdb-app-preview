// Scales. Ported from d3-scale 4.0.2 (ISC, Copyright 2010-2021 Mike Bostock): src/continuous.js,
// linear.js, log.js, pow.js, time.js, nice.js, band.js, ordinal.js; and from Vega 6.4.0
// (BSD-3-Clause, Copyright 2015-2025 University of Washington Interactive Data Lab):
// packages/vega-scale/src/scales/scaleBand.js, ticks.js, and the parts of
// packages/vega-encode/src/Scale.js that set a scale up (zero, nice, bins, schemes).
// Domains of two values only; no piecewise, clamped or symlog scales.
import Foundation

public enum ScaleKind: String, Sendable, CaseIterable {
    case linear, log, sqrt, pow, time, band, point, ordinal
    public var isContinuous: Bool { self != .band && self != .point && self != .ordinal }
    public var isDiscrete: Bool { !isContinuous }
}

/// A scale from numbers (or times) to numbers: positions, sizes, opacities.
public struct ContinuousScale: Sendable {
    public var kind: ScaleKind
    public var domain: [Double]
    public var range: [Double]
    public var base = 10.0
    public var exponent = 1.0
    /// Bin boundaries, when the field was binned: ticks are put on them.
    public var bins: [Double]?
    public var date: JSDate

    public init(kind: ScaleKind, domain: [Double], range: [Double], date: JSDate = JSDate()) {
        self.kind = kind
        self.domain = domain
        self.range = range
        self.date = date
        if kind == .sqrt { exponent = 0.5 }
    }

    func transform(_ x: Double) -> Double {
        switch kind {
        case .log: return (domain.first ?? 1) < 0 ? -log(-x) : log(x)
        case .sqrt: return x < 0 ? -(-x).squareRoot() : x.squareRoot()
        case .pow: return exponent == 1 ? x : x < 0 ? -pow(-x, exponent) : pow(x, exponent)
        default: return x
        }
    }

    /// Where `x` is between the ends of the domain: 0 at the first, 1 at the last.
    public func fraction(_ x: Double) -> Double {
        guard domain.count >= 2 else { return 0.5 }
        let a = transform(domain[0]), b = transform(domain[domain.count - 1])
        let d = b - a
        if d == 0 { return 0.5 }
        return (transform(x) - a) / d
    }

    public func callAsFunction(_ x: Double) -> Double {
        guard range.count >= 2 else { return .nan }
        let t = fraction(x)
        return range[0] * (1 - t) + range[range.count - 1] * t
    }

    // linear.js, log.js, time.js: nice()

    public mutating func nice(count: Double = 10) {
        guard domain.count >= 2 else { return }
        var i0 = 0, i1 = domain.count - 1
        var start = domain[i0], stop = domain[i1]
        if stop < start { swap(&start, &stop); swap(&i0, &i1) }
        switch kind {
        case .log:
            let logs = logFunction, pows = powFunction
            domain[i0] = pows(logs(start).rounded(.down))
            domain[i1] = pows(logs(stop).rounded(.up))
        case .time:
            guard let interval = D3Time(date).tickInterval(start, stop, count) else { return }
            domain[i0] = interval.floor(start)
            domain[i1] = interval.ceil(stop)
        default:
            var prestep = Double.nan
            for _ in 0..<10 {
                let step = D3Array.tickIncrement(start, stop, count)
                if step == prestep {
                    domain[i0] = start
                    domain[i1] = stop
                    return
                } else if step > 0 {
                    start = (start / step).rounded(.down) * step
                    stop = (stop / step).rounded(.up) * step
                } else if step < 0 {
                    start = (start * step).rounded(.up) / step
                    stop = (stop * step).rounded(.down) / step
                } else {
                    break
                }
                prestep = step
            }
        }
    }

    var logFunction: (Double) -> Double {
        let negative = (domain.first ?? 1) < 0
        let b = base
        let f: (Double) -> Double = b == 10 ? { log10($0) } : b == 2 ? { log2($0) } : { log($0) / log(b) }
        return negative ? { -f(-$0) } : f
    }

    var powFunction: (Double) -> Double {
        let negative = (domain.first ?? 1) < 0
        let b = base
        // d3's pow10 goes through the text "1e<x>" so that powers of ten are exact.
        let f: (Double) -> Double = b == 10 ? { $0.isFinite ? ($0 == $0.rounded() ? Double("1e\(Int($0))") ?? pow(10, $0) : pow(10, $0)) : ($0 < 0 ? 0 : $0) } : { pow(b, $0) }
        return negative ? { -f(-$0) } : f
    }

    // linear.js, log.js, time.js: ticks()

    public func ticks(count: Double = 10) -> [Double] {
        guard domain.count >= 2 else { return domain }
        let d0 = domain[0], d1 = domain[domain.count - 1]
        switch kind {
        case .time:
            return D3Time(date).ticks(d0, d1, count)
        case .log:
            var u = d0, v = d1
            let r = v < u
            if r { swap(&u, &v) }
            let logs = logFunction, pows = powFunction
            var i = logs(u), j = logs(v)
            var z: [Double] = []
            if base.truncatingRemainder(dividingBy: 1) == 0, j - i < count {
                i = i.rounded(.down); j = j.rounded(.up)
                if u > 0 {
                    while i <= j {
                        var k = 1.0
                        while k < base {
                            let t = i < 0 ? k / pows(-i) : k * pows(i)
                            k += 1
                            if t < u { continue }
                            if t > v { break }
                            z.append(t)
                        }
                        i += 1
                    }
                } else {
                    while i <= j {
                        var k = base - 1
                        while k >= 1 {
                            let t = i > 0 ? k / pows(-i) : k * pows(i)
                            k -= 1
                            if t < u { continue }
                            if t > v { break }
                            z.append(t)
                        }
                        i += 1
                    }
                }
                if Double(z.count * 2) < count { z = D3Array.ticks(u, v, count) }
            } else {
                z = D3Array.ticks(i, j, min(j - i, count)).map(pows)
            }
            return r ? z.reversed() : z
        default:
            return D3Array.ticks(d0, d1, count)
        }
    }

    // vega-scale ticks.js

    /// `tickCount(scale, count, minStep)`: fewer ticks when they would be closer than `minStep`.
    public func tickCount(_ count: Double, minStep: Double? = nil) -> Double {
        var count = count
        if let bins { count = max(count, Double(bins.count)) }
        if let minStep, let first = domain.first, let last = domain.last {
            let lo = min(first, last), hi = max(first, last)
            let steps = ((hi - lo) / minStep).rounded(.down)
            count = min(count, (steps == 0 || steps.isNaN ? 1 : steps) + 1)
            if bins == nil, kind != .log, kind != .time, lo < hi {
                while count > 1, D3Array.tickStep(lo, hi, count) < minStep { count -= 1 }
            }
        }
        return count
    }

    /// `validTicks`: the candidates that fall inside the range, in the range's order, thinned
    /// to about `count`.
    public func validTicks(_ candidates: [Double], count: Double) -> [Double] {
        guard let r0 = range.first, let r1 = range.last else { return [] }
        let lo = min(r0, r1).rounded(.down), hi = max(r0, r1).rounded(.up)
        var ticks = candidates.map { ($0, self($0)) }.filter { lo <= $0.1 && $0.1 <= hi }
        ticks.sort { r0 > r1 ? $0.1 > $1.1 : $0.1 < $1.1 }
        var out = ticks.map(\.0)
        if count > 0, out.count > 1 {
            let endpoints = [out[0], out[out.count - 1]]
            while Double(out.count) > count, out.count >= 3 {
                out = out.enumerated().filter { $0.offset % 2 == 0 }.map(\.element)
            }
            if out.count < 3 { out = endpoints }
        }
        return out
    }

    /// `tickValues(scale, count)`.
    public func tickValues(count: Double) -> [Double] {
        if let bins { return validTicks(bins, count: count) }
        return ticks(count: count)
    }

    /// `tickLog`: which ticks of a log scale get a label.
    public func logTickFilter(count: Double) -> (Double) -> Bool {
        let n = Double(tickValues(count: count).count)
        let b = base, logb = log(base)
        let k = max(1, b * count / n)
        return { d in
            var i = d / pow(b, D3Array.jsRound(log(d) / logb))
            if i * b < b - 0.5 { i *= b }
            return i <= k
        }
    }
}

/// vega-scale's `bandSpace`: how many steps a band scale of `count` values takes.
public func bandSpace(_ count: Int, _ paddingInner: Double, _ paddingOuter: Double) -> Double {
    let space = Double(count) - paddingInner + paddingOuter * 2
    return count > 0 ? (space > 0 ? space : 1) : 0
}

/// A scale from distinct values to bands (bars) or points along a range.
public struct BandScale: Sendable {
    public var domain: [DataValue]
    public var range: [Double]
    public var paddingInner: Double
    public var paddingOuter: Double
    public var align = 0.5
    public var round = false
    public private(set) var step = 0.0
    public private(set) var bandwidth = 0.0
    private var index: [DataValue: Int] = [:]
    private var start = 0.0

    public init(domain: [DataValue], range: [Double], paddingInner: Double, paddingOuter: Double, align: Double = 0.5, round: Bool = false) {
        var seen: [DataValue: Int] = [:]
        var unique: [DataValue] = []
        for v in domain where seen[v] == nil { seen[v] = unique.count; unique.append(v) }
        self.domain = unique
        self.index = seen
        self.range = range
        self.paddingInner = max(0, min(1, paddingInner))
        self.paddingOuter = max(0, min(1, paddingOuter))
        self.align = align
        self.round = round
        rescale()
    }

    private mutating func rescale() {
        let n = domain.count
        let reverse = range[1] < range[0]
        let stop = reverse ? range[0] : range[1]
        var start = reverse ? range[1] : range[0]
        let space = bandSpace(n, paddingInner, paddingOuter)
        step = (stop - start) / (space == 0 ? 1 : space)
        if round { step = step.rounded(.down) }
        start += (stop - start - step * (Double(n) - paddingInner)) * align
        bandwidth = step * (1 - paddingInner)
        if round { start = D3Array.jsRound(start); bandwidth = D3Array.jsRound(bandwidth) }
        self.start = start
    }

    /// The beginning of the value's band; `nil` for a value that is not in the domain.
    public func callAsFunction(_ value: DataValue) -> Double? {
        guard let i = index[value] else { return nil }
        let reverse = range[1] < range[0]
        return start + step * Double(reverse ? domain.count - 1 - i : i)
    }
}
