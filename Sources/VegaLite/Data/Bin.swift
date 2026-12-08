// Ported from Vega 6.4.0 (BSD-3-Clause, Copyright 2015-2025 University of Washington Interactive
// Data Lab): packages/vega-statistics/src/bin.js and the value-to-bin step of
// packages/vega-transforms/src/Bin.js.
import Foundation

public struct BinParameters: Equatable, Sendable {
    public var start: Double
    public var stop: Double
    public var step: Double

    /// Bins of a round width for values from `lo` to `hi`, at most `maxbins` of them.
    public init(extent lo: Double, _ hi: Double, maxbins: Int = 20, step explicit: Double? = nil, nice: Bool = true) {
        let maxb = Double(max(1, maxbins)), base = 10.0, logb = log(base)
        var lo = lo, hi = hi
        let d = hi - lo
        let span = d != 0 ? d : (abs(lo) != 0 ? abs(lo) : 1)
        var step: Double
        // (A step that would make more bins than can be asked for by their number is not taken: one bar per bin, by the million.)
        if let explicit, explicit > 0, span / explicit <= 1000 {
            step = explicit
        } else {
            let level = (log(maxb) / logb).rounded(.up)
            step = pow(base, D3Array.jsRound(log(span) / logb) - level)
            // (Values the smallest numbers apart: the power is too small to be a number, and no multiple of nothing ends the loop below.)
            if !(step > 0) || !step.isFinite { step = span.isFinite && span > 0 ? max(span / maxb, .leastNonzeroMagnitude) : 1 }
            while (span / step).rounded(.up) > maxb { step *= base }
            for div in [5.0, 2.0] {
                let v = step / div
                if v >= 0, span / v <= maxb { step = v }
            }
        }
        let v = log(step)
        let precision = v >= 0 ? 0 : Int(-v / logb) + 1
        let eps = pow(base, Double(-precision - 1))
        if nice {
            let f = (lo / step + eps).rounded(.down) * step
            lo = lo < f ? f - step : f
            hi = (hi / step).rounded(.up) * step
        }
        self.start = lo
        self.stop = hi == lo ? lo + step : hi
        self.step = step
    }

    /// The beginning of the bin `value` falls into; the last bin takes its upper end as well.
    public func bin(_ value: Double) -> Double {
        var v = max(start, min(value, stop - step))
        v = start + step * ((1e-14 + (v - start) / step).rounded(.down))
        return v
    }

    /// The boundaries: start, start + step, …, stop.
    public var boundaries: [Double] {
        D3Array.range(start, stop + step / 2, step)
    }
}
