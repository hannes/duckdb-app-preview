// Ported from d3-array 3.2.4 (ISC, Copyright 2010-2023 Mike Bostock): src/ticks.js, nice.js,
// and the small pieces of bisector.js, quantile.js and range.js that the scales use.
import Foundation

public enum D3Array {
    static let e10 = 50.0.squareRoot(), e5 = 10.0.squareRoot(), e2 = 2.0.squareRoot()

    static func tickSpec(_ start: Double, _ stop: Double, _ count: Double) -> (Double, Double, Double) {
        let step = (stop - start) / max(0, count)
        let power = log10(step).rounded(.down)
        let error = step / pow(10, power)
        let factor: Double = error >= e10 ? 10 : error >= e5 ? 5 : error >= e2 ? 2 : 1
        var i1: Double, i2: Double, inc: Double
        if power < 0 {
            inc = pow(10, -power) / factor
            i1 = jsRound(start * inc)
            i2 = jsRound(stop * inc)
            if i1 / inc < start { i1 += 1 }
            if i2 / inc > stop { i2 -= 1 }
            inc = -inc
        } else {
            inc = pow(10, power) * factor
            i1 = jsRound(start / inc)
            i2 = jsRound(stop / inc)
            if i1 * inc < start { i1 += 1 }
            if i2 * inc > stop { i2 -= 1 }
        }
        if i2 < i1, 0.5 <= count, count < 2 { return tickSpec(start, stop, count * 2) }
        return (i1, i2, inc)
    }

    /// `Math.round`: halves go up.
    static func jsRound(_ x: Double) -> Double { (x + 0.5).rounded(.down) }

    public static func ticks(_ start: Double, _ stop: Double, _ count: Double) -> [Double] {
        guard count > 0 else { return [] }
        if start == stop { return [start] }
        let reverse = stop < start
        let (i1, i2, inc) = reverse ? tickSpec(stop, start, count) : tickSpec(start, stop, count)
        guard i2 >= i1, (i2 - i1).isFinite else { return [] }
        let n = Int(i2 - i1 + 1)
        var out = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let k = reverse ? i2 - Double(i) : i1 + Double(i)
            out[i] = inc < 0 ? k / -inc : k * inc
        }
        return out
    }

    public static func tickIncrement(_ start: Double, _ stop: Double, _ count: Double) -> Double {
        tickSpec(start, stop, count).2
    }

    public static func tickStep(_ start: Double, _ stop: Double, _ count: Double) -> Double {
        let reverse = stop < start
        let inc = reverse ? tickIncrement(stop, start, count) : tickIncrement(start, stop, count)
        return (reverse ? -1 : 1) * (inc < 0 ? 1 / -inc : inc)
    }

    /// `d3.range(start, stop, step)`.
    public static func range(_ start: Double, _ stop: Double, _ step: Double) -> [Double] {
        // (A count that is no number, or more values than any picture has places for: none.)
        let count = ((stop - start) / step).rounded(.up)
        guard count.isFinite, count < 1e7 else { return [] }
        let n = max(0, Int(count))
        return (0..<n).map { start + Double($0) * step }
    }

    /// `d3.bisectRight` on ascending numbers.
    public static func bisectRight(_ a: [Double], _ x: Double) -> Int {
        var lo = 0, hi = a.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if a[mid] <= x { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    /// `d3.quantileSorted` (the R-7 method), on ascending numbers.
    public static func quantileSorted(_ values: [Double], _ p: Double) -> Double? {
        let n = values.count
        guard n > 0 else { return nil }
        if p <= 0 || n < 2 { return values[0] }
        if p >= 1 { return values[n - 1] }
        let i = Double(n - 1) * p
        let i0 = Int(i.rounded(.down))
        return values[i0] + (values[i0 + 1] - values[i0]) * (i - Double(i0))
    }
}
