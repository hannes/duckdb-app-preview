// The part of Vega-Lite's grammar that is drawn, as values: one view or layers of views, each
// a mark and its encoding. `VegaLiteSpec(json:)` reads a spec and says, for everything it does
// not draw, which member that is and what can be written instead (SpecParser.swift); nothing
// in a spec is silently ignored. A spec never names a file or an address to read: its data is
// inline values or the name of a result the app supplies.
import Foundation

public enum MarkKind: String, CaseIterable, Sendable, Codable {
    case bar, line, area, point, circle, square, rect, rule, tick, text
}

public enum Channel: String, CaseIterable, Sendable, Codable {
    case x, y, x2, y2, color, size, shape, opacity, order, tooltip, detail, text

    public var isPosition: Bool { self == .x || self == .y || self == .x2 || self == .y2 }
    /// Channels that get a scale of their own (and, apart from x and y, a legend).
    public var hasScale: Bool { self == .x || self == .y || self == .color || self == .size || self == .shape || self == .opacity }
}

public enum FieldType: String, CaseIterable, Sendable, Codable {
    case quantitative, temporal, nominal, ordinal
    public var isDiscrete: Bool { self == .nominal || self == .ordinal }
}

public enum AggregateOp: String, CaseIterable, Sendable, Codable {
    case count, sum, mean, median, min, max

    /// "Sum of", "Mean of", …: how Vega-Lite begins the title of an aggregated field.
    public var titlePrefix: String {
        switch self {
        case .count: return "Count of Records"
        case .sum: return "Sum of"
        case .mean: return "Mean of"
        case .median: return "Median of"
        case .min: return "Min of"
        case .max: return "Max of"
        }
    }
}

public struct BinDef: Equatable, Sendable {
    public var maxbins: Int?
    public var step: Double?
    public init(maxbins: Int? = nil, step: Double? = nil) { self.maxbins = maxbins; self.step = step }
}

/// A time unit such as "yearmonth": the units a time is cut down to.
public struct TimeUnit: Equatable, Sendable {
    public var name: String
    public var parts: [TimeUnitPart]

    static let table: [(String, [TimeUnitPart])] = [
        ("year", [.year]), ("quarter", [.quarter]), ("month", [.month]), ("week", [.week]), ("day", [.day]), ("date", [.date]),
        ("hours", [.hours]), ("minutes", [.minutes]), ("seconds", [.seconds]),
        ("yearquarter", [.year, .quarter]), ("yearquartermonth", [.year, .quarter, .month]), ("yearmonth", [.year, .month]),
        ("yearmonthdate", [.year, .month, .date]), ("yearmonthdatehours", [.year, .month, .date, .hours]),
        ("yearmonthdatehoursminutes", [.year, .month, .date, .hours, .minutes]),
        ("yearmonthdatehoursminutesseconds", [.year, .month, .date, .hours, .minutes, .seconds]),
        ("yearweek", [.year, .week]), ("quartermonth", [.quarter, .month]), ("monthdate", [.month, .date]),
        ("monthdatehours", [.month, .date, .hours]), ("weekday", [.week, .day]), ("dayhours", [.day, .hours]),
        ("hoursminutes", [.hours, .minutes]), ("hoursminutesseconds", [.hours, .minutes, .seconds]), ("minutesseconds", [.minutes, .seconds]),
    ]
    public static var names: [String] { table.map(\.0) }

    public init?(_ name: String) {
        guard let entry = TimeUnit.table.first(where: { $0.0 == name }) else { return nil }
        self.name = name
        self.parts = entry.1
    }

    /// "year-month", "month", …: how Vega-Lite names the unit in a title.
    public var titleName: String { parts.map(\.rawValue).joined(separator: "-") }
}

public enum SortDef: Equatable, Sendable {
    case ascending, descending
    /// `"sort": null`: the order of the data.
    case none
    case values([DataValue])
    /// `"sort": "-y"`: by what another channel shows.
    case channel(Channel, descending: Bool)
    /// `"sort": {"field": …, "op": …, "order": …}`.
    case field(String, op: AggregateOp?, descending: Bool)
}

public enum StackMode: String, Equatable, Sendable {
    case zero, normalize, none
}

public struct ScaleDef: Equatable, Sendable {
    public var type: ScaleKind?
    public var domain: [DataValue]?
    public var zero: Bool?
    public var nice: Bool?
    public var scheme: String?
    /// Colours as text for a colour scale, numbers (as text) for size and opacity.
    public var range: [DataValue]?
    public var reverse: Bool?
    public init() {}
}

public struct AxisDef: Equatable, Sendable {
    /// `"axis": null`: no axis.
    public var hidden = false
    /// `.some(nil)` is `"title": null`: no title.
    public var title: String??
    public var format: String?
    public var grid: Bool?
    public var labelAngle: Double?
    public var tickCount: Int?
    public var labels: Bool?
    public var ticks: Bool?
    public var domain: Bool?
    public init() {}
}

public struct LegendDef: Equatable, Sendable {
    public var hidden = false
    public var title: String??
    public init() {}
}

/// What one channel shows: a field of the data (perhaps aggregated, binned or cut to a time
/// unit), or one value for all marks.
public struct ChannelDef: Equatable, Sendable {
    public var field: String?
    public var type: FieldType?
    public var aggregate: AggregateOp?
    public var bin: BinDef?
    public var timeUnit: TimeUnit?
    public var sort: SortDef?
    /// `nil`: Vega-Lite's rule decides (bars and areas stack).
    public var stack: StackMode?
    public var scale: ScaleDef?
    public var axis: AxisDef?
    public var legend: LegendDef?
    public var title: String??
    /// `"value"`: a colour, size, opacity or shape for every mark; not scaled.
    public var value: DataValue?
    /// `"datum"`: one data value for every mark, placed by the scale (a rule at y = 50).
    public var datum: DataValue?
    public init() {}
}

public struct MarkDef: Equatable, Sendable {
    public var kind: MarkKind
    public var color: String?
    public var fill: String?
    public var stroke: String?
    public var opacity: Double?
    public var fillOpacity: Double?
    public var strokeOpacity: Double?
    public var size: Double?
    public var strokeWidth: Double?
    public var strokeDash: [Double]?
    public var interpolate: Interpolation?
    public var filled: Bool?
    public var orient: String?
    public var shape: String?
    public var align: String?
    public var baseline: String?
    public var dx: Double?
    public var dy: Double?
    public var fontSize: Double?
    public var fontWeight: String?
    public var angle: Double?
    public var text: String?
    public var cornerRadius: Double?
    public var thickness: Double?
    public init(kind: MarkKind) { self.kind = kind }
}

/// One mark with its encoding. A spec without `layer` is one of these.
public struct ViewSpec: Equatable, Sendable {
    public var mark: MarkDef
    /// One definition for most channels; `tooltip`, `detail` and `order` may have several.
    public var encoding: [Channel: [ChannelDef]]
    public init(mark: MarkDef, encoding: [Channel: [ChannelDef]]) {
        self.mark = mark
        self.encoding = encoding
    }

    public func def(_ channel: Channel) -> ChannelDef? { encoding[channel]?.first }
}

public enum SizeSpec: Equatable, Sendable {
    case points(Double)
    /// `"container"`: as wide (or high) as the place the chart is drawn into.
    case container
}

public enum DataSpec: Equatable, Sendable {
    /// `{"values": [...]}`: the rows are in the spec.
    case values([DataRow], columns: [String])
    /// `{"name": "r3"}`: the rows of a result the app has; they are passed to `Chart.compile`.
    case named(String)
    /// No `data`: the rows passed to `Chart.compile`.
    case supplied
}

public struct VegaLiteSpec: Equatable, Sendable {
    public var title: String?
    public var width: SizeSpec?
    public var height: SizeSpec?
    public var data: DataSpec
    public var layers: [ViewSpec]
    /// Things in the spec that are accepted and have no effect ("config is not used").
    public var notes: [String]
    /// The spec as it was written.
    public var json: JSONValue

    public init(title: String? = nil, width: SizeSpec? = nil, height: SizeSpec? = nil, data: DataSpec = .supplied, layers: [ViewSpec], notes: [String] = [], json: JSONValue = .null) {
        self.title = title
        self.width = width
        self.height = height
        self.data = data
        self.layers = layers
        self.notes = notes
        self.json = json
    }
}

/// What is wrong with a spec, said so that whoever wrote it can repair it: where, what, and
/// what is possible there.
public struct SpecError: Error, Equatable, Sendable, CustomStringConvertible {
    public struct Issue: Equatable, Sendable {
        /// "encoding.x.type", "layer[1].mark"; empty for the spec as a whole.
        public var path: String
        public var message: String
        public init(path: String, message: String) { self.path = path; self.message = message }
    }
    public var issues: [Issue]
    public init(_ issues: [Issue]) { self.issues = issues }

    public var description: String {
        issues.map { $0.path.isEmpty ? $0.message : "\($0.path): \($0.message)" }.joined(separator: "\n")
    }
}

extension SpecError: LocalizedError {
    public var errorDescription: String? { description }
}
