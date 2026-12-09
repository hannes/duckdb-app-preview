// What is computed over the rows before anything is drawn: dates read, times cut to a unit,
// numbers binned, groups aggregated, gaps filled, values stacked, rows without a value left
// out. `TransformPlan` says what is to be done, as values; `InMemoryTransformer` does it over
// rows in hand, which is right for a few thousand rows. The plan is the seam for larger data:
// a transformer that writes the same plan as one DuckDB query (read-only, through the app's
// gate) can take its place without the compile step knowing.
//
// The steps and their order are Vega-Lite's (src/compile/data/*.ts) and their results Vega's:
// ported from Vega 6.4.0 (BSD-3-Clause, Copyright 2015-2025 University of Washington Interactive
// Data Lab), packages/vega-transforms/src/Aggregate.js (the measures), Bin.js, TimeUnit.js,
// Impute.js and packages/vega-encode/src/Stack.js.
import Foundation

public struct TransformPlan: Equatable, Sendable {
    public struct TimeUnitStep: Equatable, Sendable {
        public var field: String
        public var units: [TimeUnitPart]
        public var start: String
        public var end: String
    }
    public struct BinStep: Equatable, Sendable {
        public var field: String
        public var maxbins: Int
        public var step: Double?
        public var start: String
        public var end: String
    }
    public struct Measure: Equatable, Sendable {
        public var op: AggregateOp
        /// Empty for a count of rows.
        public var field: String
        public var name: String
    }
    public struct Aggregate: Equatable, Sendable {
        public var groupby: [String]
        public var measures: [Measure]
    }
    public struct Impute: Equatable, Sendable {
        public var field: String
        public var key: String
        public var groupby: [String]
    }
    public struct Stack: Equatable, Sendable {
        public var groupby: [String]
        public var field: String
        public var sortFields: [String]
        public var sortDescending: [Bool]
        public var normalize: Bool
        public var start: String
        public var end: String
    }

    /// Fields read as dates: text as JavaScript's `Date.parse` reads it, numbers as milliseconds.
    public var dates: [String] = []
    public var timeUnits: [TimeUnitStep] = []
    public var bins: [BinStep] = []
    public var aggregate: Aggregate?
    public var impute: Impute?
    public var stack: Stack?
    /// Rows where one of these is not a number (or date) are left out.
    public var required: [String] = []

    public init() {}
}

public struct TransformResult: Sendable {
    public var rows: [DataRow]
    /// The bins that were made, by the name of the bin's start field.
    public var bins: [String: BinParameters]
    /// How many rows were left out for want of a value.
    public var dropped: Int
}

public protocol ChartTransformer: Sendable {
    func transform(_ rows: [DataRow], plan: TransformPlan, timeZone: TimeZone) throws -> TransformResult
}

public struct InMemoryTransformer: ChartTransformer {
    public init() {}

    static func valid(_ v: DataValue?) -> Double? {
        guard let v, let n = v.number, n.isFinite else { return nil }
        return n
    }

    public func transform(_ input: [DataRow], plan: TransformPlan, timeZone: TimeZone) throws -> TransformResult {
        var rows = input
        let date = JSDate(timeZone: timeZone)
        let time = VegaTime(date)
        var bins: [String: BinParameters] = [:]

        if !plan.dates.isEmpty {
            for i in rows.indices {
                for field in plan.dates {
                    switch rows[i][field] {
                    case .string(let s): rows[i][field] = date.parse(s).map(DataValue.date) ?? .number(.nan)
                    case .number(let n): rows[i][field] = .date(n)
                    case .bool(let b): rows[i][field] = .date(b ? 1 : 0)
                    case .date, .null, .none: break
                    }
                }
            }
        }
        for step in plan.timeUnits {
            let floor = time.floor(step.units)
            let interval = time.interval(step.units.last ?? .year)
            // Many rows share few days: the calendar is asked once for each.
            var cache: [Double: (Double, Double)] = [:]
            for i in rows.indices {
                guard let v = InMemoryTransformer.valid(rows[i][step.field]) else {
                    rows[i][step.start] = .null
                    rows[i][step.end] = .null
                    continue
                }
                let pair: (Double, Double)
                if let hit = cache[v] { pair = hit } else {
                    let a = floor(v)
                    pair = (a, interval.offset(a, 1))
                    cache[v] = pair
                }
                rows[i][step.start] = .date(pair.0)
                rows[i][step.end] = .date(pair.1)
            }
        }
        for step in plan.bins {
            var lo = Double.infinity, hi = -Double.infinity
            for row in rows {
                if let v = InMemoryTransformer.valid(row[step.field]) { lo = min(lo, v); hi = max(hi, v) }
            }
            guard lo <= hi else {
                for i in rows.indices { rows[i][step.start] = .null; rows[i][step.end] = .null }
                continue
            }
            let b = BinParameters(extent: lo, hi, maxbins: step.maxbins, step: step.step)
            bins[step.start] = b
            for i in rows.indices {
                guard let v = InMemoryTransformer.valid(rows[i][step.field]) else {
                    rows[i][step.start] = .null
                    rows[i][step.end] = .null
                    continue
                }
                let start = b.bin(v)
                rows[i][step.start] = .number(start)
                rows[i][step.end] = .number(b.start + b.step * (1 + (start - b.start) / b.step))
            }
        }
        if let aggregate = plan.aggregate {
            rows = InMemoryTransformer.aggregate(rows, aggregate)
        }
        if let impute = plan.impute {
            rows = try InMemoryTransformer.impute(rows, impute)
        }
        if let stack = plan.stack {
            InMemoryTransformer.stack(&rows, stack)
        }
        var dropped = 0
        if !plan.required.isEmpty {
            let before = rows.count
            rows = rows.filter { row in plan.required.allSatisfy { InMemoryTransformer.valid(row[$0]) != nil } }
            dropped = before - rows.count
        }
        return TransformResult(rows: rows, bins: bins, dropped: dropped)
    }

    static func aggregate(_ rows: [DataRow], _ plan: TransformPlan.Aggregate) -> [DataRow] {
        struct Cell {
            var key: [DataValue]
            var count = 0
            var values: [[Double]]
        }
        var cells: [Cell] = []
        var index: [[DataValue]: Int] = [:]
        for row in rows {
            let key = plan.groupby.map { row[$0] ?? .null }
            let at: Int
            if let i = index[key] { at = i } else {
                at = cells.count
                index[key] = at
                cells.append(Cell(key: key, values: Array(repeating: [], count: plan.measures.count)))
            }
            cells[at].count += 1
            for (m, measure) in plan.measures.enumerated() where measure.op != .count {
                if let v = valid(row[measure.field]) { cells[at].values[m].append(v) }
            }
        }
        return cells.map { cell in
            var out = DataRow(minimumCapacity: plan.groupby.count + plan.measures.count)
            for (k, name) in plan.groupby.enumerated() { out[name] = cell.key[k] }
            for (m, measure) in plan.measures.enumerated() {
                let v = cell.values[m]
                switch measure.op {
                case .count: out[measure.name] = .number(Double(cell.count))
                case .sum: out[measure.name] = .number(v.reduce(0, +))
                case .mean:
                    // Vega's running mean: mean += (v - mean) / n.
                    var mean = 0.0
                    for (n, x) in v.enumerated() { mean += (x - mean) / Double(n + 1) }
                    out[measure.name] = v.isEmpty ? .null : .number(mean)
                case .median: out[measure.name] = D3Array.quantileSorted(v.sorted(), 0.5).map(DataValue.number) ?? .null
                case .min: out[measure.name] = v.min().map(DataValue.number) ?? .null
                case .max: out[measure.name] = v.max().map(DataValue.number) ?? .null
                }
            }
            return out
        }
    }

    /// For every group, a row with 0 for each key value the group has none for.
    /// The most places that stacked lines or areas are filled in for: every group has one at every key.
    static let mostImputed = 50_000

    static func impute(_ rows: [DataRow], _ plan: TransformPlan.Impute) throws -> [DataRow] {
        var keys: [DataValue] = [], seenKeys = Set<DataValue>()
        var groups: [[DataValue]] = [], groupIndex: [[DataValue]: Int] = [:]
        var have: [Set<DataValue>] = []
        for row in rows {
            let key = row[plan.key] ?? .null
            if seenKeys.insert(key).inserted { keys.append(key) }
            let g = plan.groupby.map { row[$0] ?? .null }
            if let i = groupIndex[g] { have[i].insert(key) } else {
                groupIndex[g] = groups.count
                groups.append(g)
                have.append([key])
            }
        }
        // (Thousands of groups at thousands of keys are millions of rows, and none of them is to be seen.)
        guard groups.count * keys.count <= mostImputed else { throw ChartError.tooManyRows(count: groups.count * keys.count, limit: mostImputed) }
        var out = rows
        for (i, g) in groups.enumerated() {
            for key in keys where !have[i].contains(key) {
                var row = DataRow()
                for (k, name) in plan.groupby.enumerated() { row[name] = g[k] }
                row[plan.key] = key
                row[plan.field] = .number(0)
                out.append(row)
            }
        }
        return out
    }

    static func stack(_ rows: inout [DataRow], _ plan: TransformPlan.Stack) {
        var groups: [[Int]] = [], index: [[DataValue]: Int] = [:]
        for (i, row) in rows.enumerated() {
            let key = plan.groupby.map { row[$0] ?? .null }
            if let g = index[key] { groups[g].append(i) } else {
                index[key] = groups.count
                groups.append([i])
            }
        }
        for var group in groups {
            if !plan.sortFields.isEmpty {
                // A stable sort, as JavaScript's.
                let order = group.enumerated().sorted { a, b in
                    for (k, field) in plan.sortFields.enumerated() {
                        let x = rows[a.element][field] ?? .null, y = rows[b.element][field] ?? .null
                        if x == y { continue }
                        let less = DataValue.ascending(x, y)
                        return plan.sortDescending[k] ? !less : less
                    }
                    return a.offset < b.offset
                }
                group = order.map(\.element)
            }
            func value(_ i: Int) -> Double { valid(rows[i][plan.field]) ?? 0 }
            if plan.normalize {
                let total = group.reduce(0.0) { $0 + abs(value($1)) }
                let scale = 1 / total
                var last = 0.0, v = 0.0
                for i in group {
                    rows[i][plan.start] = .number(last)
                    v += abs(value(i))
                    last = scale * v
                    rows[i][plan.end] = .number(last)
                }
            } else {
                var lastPos = 0.0, lastNeg = 0.0
                for i in group {
                    let v = value(i)
                    if v < 0 {
                        rows[i][plan.start] = .number(lastNeg)
                        lastNeg += v
                        rows[i][plan.end] = .number(lastNeg)
                    } else {
                        rows[i][plan.start] = .number(lastPos)
                        lastPos += v
                        rows[i][plan.end] = .number(lastPos)
                    }
                }
            }
        }
    }
}
