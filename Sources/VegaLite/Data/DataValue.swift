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
        case (.string(let x), .string(let y)): return x.utf16.lexicographicallyPrecedes(y.utf16)
        default:
            if let x = a.number, let y = b.number { return x < y }
            return a.text.utf16.lexicographicallyPrecedes(b.text.utf16)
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
                case .number: out[column.name] = Double(cell).map(DataValue.number) ?? .null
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
