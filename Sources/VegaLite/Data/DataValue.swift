// One value of a row a chart is drawn from, and a table of rows.
import Foundation

public enum DataValue: Hashable, Sendable {
    case null
    case number(Double)
    case string(String)
    case bool(Bool)
    /// Milliseconds since 1970 (UTC), as a JavaScript Date.
    case date(Double)

    public var isNull: Bool { if case .null = self { return true }; return false }

    /// The value as a number, as JavaScript's unary plus: dates are their milliseconds, text is
    /// read as a number, `nil` when it is none.
    public var number: Double? {
        switch self {
        case .number(let v): return v
        case .date(let v): return v
        case .bool(let b): return b ? 1 : 0
        case .string(let s): return Double(s.trimmingCharacters(in: .whitespaces))
        case .null: return nil
        }
    }

    /// The value as text, as JavaScript's `String(value)` (a date as its milliseconds).
    public var text: String {
        switch self {
        case .null: return "null"
        case .number(let v): return JSNumber.string(v)
        case .string(let s): return s
        case .bool(let b): return b ? "true" : "false"
        case .date(let v): return JSNumber.string(v)
        }
    }

    /// The order Vega sorts a domain in (`ascending` of vega-util: numbers by value, text by
    /// code unit, nulls first).
    public static func ascending(_ a: DataValue, _ b: DataValue) -> Bool {
        switch (a, b) {
        case (.null, .null): return false
        case (.null, _): return true
        case (_, .null): return false
        case (.string(let x), .string(let y)):
            // (Two whole numbers too long for a Double, kept as their digits: in their order as numbers.)
            if let p = wholeNumber(x), let q = wholeNumber(y) {
                if p.negative != q.negative { return p.negative }
                let before = p.digits.count != q.digits.count ? p.digits.count < q.digits.count : p.digits.lexicographicallyPrecedes(q.digits)
                return p.negative ? (!p.digits.elementsEqual(q.digits) && !before) : before
            }
            return x.utf16.lexicographicallyPrecedes(y.utf16)
        default:
            if let x = a.number, let y = b.number { return x < y }
            return a.text.utf16.lexicographicallyPrecedes(b.text.utf16)
        }
    }
}

extension DataValue {
    /// The digits of a whole number of 16 digits or more (what `init(columns:cells:)` keeps as text), without
    /// leading zeros.
    static func wholeNumber(_ text: String) -> (negative: Bool, digits: Substring.UTF8View)? {
        var digits = Substring(text)
        let negative = digits.hasPrefix("-")
        if negative { digits = digits.dropFirst() }
        guard digits.utf8.count >= 16, digits.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
        while digits.utf8.count > 1, digits.hasPrefix("0") { digits = digits.dropFirst() }
        return (negative, digits.utf8)
    }

    /// A cell of a column of numbers. A whole number that a Double does not hold exactly (an identifier of
    /// 16 digits and more, most of all) stays its digits: as a category it is itself and not its neighbour,
    /// and where a number is asked for it is read as one.
    static func ofNumber(_ cell: String) -> DataValue {
        guard let value = Double(cell) else { return .null }
        if let whole = wholeNumber(cell), value.isFinite, !String(format: "%.0f", abs(value)).utf8.elementsEqual(whole.digits) { return .string(cell) }
        return .number(value)
    }

    // Values that are no number are one value, as a category and as a group (they are not equal to themselves
    // as numbers, and every row would be a category of its own).
    public static func == (a: DataValue, b: DataValue) -> Bool {
        switch (a, b) {
        case (.null, .null): return true
        case (.number(let x), .number(let y)), (.date(let x), .date(let y)): return x == y || (x.isNaN && y.isNaN)
        case (.string(let x), .string(let y)): return x == y
        case (.bool(let x), .bool(let y)): return x == y
        default: return false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .null: hasher.combine(0)
        case .number(let x): hasher.combine(1); hasher.combine(x.isNaN ? Double.nan.bitPattern : (x == 0 ? 0 : x.bitPattern))
        case .string(let x): hasher.combine(2); hasher.combine(x)
        case .bool(let x): hasher.combine(3); hasher.combine(x)
        case .date(let x): hasher.combine(4); hasher.combine(x.isNaN ? Double.nan.bitPattern : (x == 0 ? 0 : x.bitPattern))
        }
    }
}

public typealias DataRow = [String: DataValue]

/// What a column holds, as far as a chart needs to know.
public enum ColumnKind: String, Sendable, Codable {
    case number, date, text, boolean, other
}

/// The rows a chart is drawn from: a result's, or a spec's inline values.
public struct DataTable: Sendable, Equatable {
    public struct Column: Sendable, Equatable {
        public var name: String
        public var kind: ColumnKind
        /// How many different values the column has, where that is known.
        public var distinct: Int?
        public init(name: String, kind: ColumnKind, distinct: Int? = nil) {
            self.name = name
            self.kind = kind
            self.distinct = distinct
        }
    }
    public var columns: [Column]
    public var rows: [DataRow]

    public init(columns: [Column], rows: [DataRow]) {
        self.columns = columns
        self.rows = rows
    }

    /// A table of text cells as a result grid has them, read by the columns' kinds: numbers as
    /// numbers, dates and timestamps as times, an empty cell or `nil` as null.
    public init(columns: [Column], cells: [[String?]], timeZone: TimeZone = .current) {
        let date = JSDate(timeZone: timeZone)
        self.columns = columns
        self.rows = cells.map { row in
            var out = DataRow(minimumCapacity: columns.count)
            for (i, column) in columns.enumerated() {
                guard i < row.count, let cell = row[i] else { out[column.name] = .null; continue }
                switch column.kind {
                case .number: out[column.name] = DataValue.ofNumber(cell)
                case .date: out[column.name] = date.parseLocal(cell).map(DataValue.date) ?? .string(cell)
                case .boolean: out[column.name] = .bool(cell == "true")
                case .text, .other: out[column.name] = .string(cell)
                }
            }
            return out
        }
    }

    public var columnNames: [String] { columns.map(\.name) }
}

extension JSDate {
    /// A date or timestamp of a result: as `parse`, except that a date alone is midnight in
    /// local time (not UTC, which is what JavaScript makes of it and which shows the day
    /// before west of Greenwich).
    public func parseLocal(_ text: String) -> Double? {
        let t = text.trimmingCharacters(in: .whitespaces)
        if t.utf8.count == 10 { return parse(t + "T00:00:00") }
        return parse(t)
    }
}
