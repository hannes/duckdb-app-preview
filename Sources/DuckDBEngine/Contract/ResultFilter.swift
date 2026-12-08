// Filtering a result: conditions on columns (and on places inside nested columns) that the
// engine applies to the stored rows, never to a page. A value type that can be kept with a
// result and written out as a WHERE clause.
import Foundation

/// A value to compare with: NULL, or the value as text (what a cell shows). The text is read
/// as the type of what it is compared with, as DuckDB reads a string beside a column: "42"
/// for a number, "2026-01-31" for a date. It is always written as a literal, never as SQL.
public enum FilterValue: Codable, Sendable, Equatable, Hashable {
    case null
    case value(String)
    /// A point in time as seconds since 1970 (what `ColumnHistogram` has for the bounds of
    /// its bins of dates and timestamps).
    case epochSeconds(Double)
    public init(_ text: String?) { self = text.map { .value($0) } ?? .null }
}

public struct ResultFilter: Codable, Sendable, Equatable {
    /// A step from a nested value to something inside it.
    public enum PathStep: Codable, Sendable, Equatable {
        /// A field of a STRUCT, by name.
        case field(String)
        /// An element of a LIST or ARRAY, counted from 1.
        case element(Int)
        /// The value of a key of a MAP.
        case key(String)
    }
    public enum Test: Codable, Sendable, Equatable {
        /// The same value; `.null` finds NULLs (IS NOT DISTINCT FROM).
        case equals(FilterValue)
        /// Another value, NULL included (IS DISTINCT FROM).
        case notEquals(FilterValue)
        /// One of these; a `.null` among them finds NULLs as well.
        case isIn([FilterValue])
        case less(FilterValue), lessOrEqual(FilterValue), greater(FilterValue), greaterOrEqual(FilterValue)
        /// Both ends included.
        case between(FilterValue, FilterValue)
        /// On the value as text, whatever its type. Nothing in the text is a wildcard.
        case contains(String, caseSensitive: Bool)
        case startsWith(String, caseSensitive: Bool)
        case endsWith(String, caseSensitive: Bool)
        /// A regular expression (RE2, as DuckDB's `regexp_matches`) found anywhere in the value's text.
        case matches(String, caseSensitive: Bool)
        case isNull, isNotNull
        case isTrue, isFalse
        /// For a LIST or ARRAY: one of its elements is this value.
        case listContains(FilterValue)
    }
    public struct Condition: Codable, Sendable, Equatable {
        /// The index of the column in `ResultHandle.columns`.
        public var column: Int
        /// Into a nested column: `[.field("address"), .field("city")]`, `[.element(1)]`, `[.key("lang")]`. Empty for the column itself.
        public var path: [PathStep]
        public var test: Test
        public init(column: Int, path: [PathStep] = [], test: Test) { self.column = column; self.path = path; self.test = test }
    }

    /// All of them must hold.
    public var conditions: [Condition]
    /// Text to find anywhere in the row: in the text of any column, whatever its case.
    /// Costs a cast of every value of every row to text (measured: see `ResultHandle.filtered`).
    public var search: String?

    public init(conditions: [Condition] = [], search: String? = nil) { self.conditions = conditions; self.search = search }
    public var isEmpty: Bool { conditions.isEmpty && (search ?? "").isEmpty }

    /// The filter as the condition of a WHERE clause over the result's columns by name
    /// (quoted names, exact literals), for "Copy as WHERE" and "Apply to query": the same
    /// text the engine itself filters with. "true" for an empty filter. Conditions on columns
    /// that are not there are left out.
    public func sqlPredicate(columns: [ResultColumn]) -> String {
        let parts = sqlParts(names: columns.map { ResultFilter.identifier($0.name) }, columns: columns)
        let all = parts.conditions.compactMap { $0 } + (parts.search.map { [$0] } ?? [])
        return all.isEmpty ? "true" : all.joined(separator: " AND ")
    }

    // MARK: rendering (shared with the engine, which gives its own names for the columns)

    static func identifier(_ name: String) -> String { "\"" + name.replacingOccurrences(of: "\"", with: "\"\"", options: .literal) + "\"" }
    static func literal(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "''", options: .literal) + "'" }
    /// A LIKE pattern in which nothing of `text` is a wildcard (the escape character is the backslash).
    static func likePattern(_ text: String, before: Bool, after: Bool) -> String {
        var escaped = ""
        for character in text {
            if character == "\\" || character == "%" || character == "_" { escaped.append("\\") }
            escaped.append(character)
        }
        return literal((before ? "%" : "") + escaped + (after ? "%" : "")) + " ESCAPE '\\'"
    }

    /// Each condition as SQL (`nil` for one whose column does not exist), and the search.
    /// `names` are the columns as SQL expressions, by index.
    func sqlParts(names: [String], columns: [ResultColumn]) -> (conditions: [String?], search: String?) {
        let rendered = conditions.map { condition -> String? in
            guard names.indices.contains(condition.column), columns.indices.contains(condition.column) else { return nil }
            var expression = names[condition.column]
            for step in condition.path {
                switch step {
                case .field(let name): expression = "struct_extract(\(expression), \(ResultFilter.literal(name)))"
                case .element(let index): expression = "\(expression)[\(index)]"
                case .key(let key): expression = "map_extract_value(\(expression), \(ResultFilter.literal(key)))"
                }
            }
            let column = columns[condition.column]
            // A number is written as one where the column is one; everything else as a string, which DuckDB reads as the other side's type.
            func literal(_ value: FilterValue) -> String {
                switch value {
                case .null: return "NULL"
                case .value(let text):
                    if condition.path.isEmpty, column.typeClass == .number, let number = Double(text), number.isFinite, !text.contains(where: { $0.isLetter && $0 != "e" && $0 != "E" }) { return text }
                    return ResultFilter.literal(text)
                case .epochSeconds(let seconds):
                    let micros = "\(Int64((seconds * 1_000_000).rounded()))"
                    let type = column.typeName.uppercased()
                    if type == "DATE" { return "CAST(make_timestamp(\(micros)) AS DATE)" }
                    return type.contains("TIME ZONE") || type.hasPrefix("TIMESTAMPTZ") ? "make_timestamptz(\(micros))" : "make_timestamp(\(micros))"
                }
            }
            let text = "CAST(\(expression) AS VARCHAR)"
            func like(_ needle: String, _ caseSensitive: Bool, before: Bool, after: Bool) -> String {
                "\(text) \(caseSensitive ? "LIKE" : "ILIKE") \(ResultFilter.likePattern(needle, before: before, after: after))"
            }
            switch condition.test {
            case .equals(let value): return value == .null ? "\(expression) IS NULL" : "\(expression) IS NOT DISTINCT FROM \(literal(value))"
            case .notEquals(let value): return value == .null ? "\(expression) IS NOT NULL" : "\(expression) IS DISTINCT FROM \(literal(value))"
            case .isIn(let values):
                let present = values.filter { $0 != .null }
                var parts: [String] = []
                if !present.isEmpty { parts.append("\(expression) IN (\(present.map(literal).joined(separator: ", ")))") }
                if values.contains(.null) { parts.append("\(expression) IS NULL") }
                return parts.isEmpty ? "false" : "(" + parts.joined(separator: " OR ") + ")"
            case .less(let value): return "\(expression) < \(literal(value))"
            case .lessOrEqual(let value): return "\(expression) <= \(literal(value))"
            case .greater(let value): return "\(expression) > \(literal(value))"
            case .greaterOrEqual(let value): return "\(expression) >= \(literal(value))"
            case .between(let low, let high): return "\(expression) BETWEEN \(literal(low)) AND \(literal(high))"
            case .contains(let needle, let caseSensitive): return like(needle, caseSensitive, before: true, after: true)
            case .startsWith(let needle, let caseSensitive): return like(needle, caseSensitive, before: false, after: true)
            case .endsWith(let needle, let caseSensitive): return like(needle, caseSensitive, before: true, after: false)
            case .matches(let pattern, let caseSensitive):
                return "regexp_matches(\(text), \(ResultFilter.literal(pattern))\(caseSensitive ? "" : ", 'i'"))"
            case .isNull: return "\(expression) IS NULL"
            case .isNotNull: return "\(expression) IS NOT NULL"
            case .isTrue: return "\(expression) IS NOT DISTINCT FROM true"
            case .isFalse: return "\(expression) IS NOT DISTINCT FROM false"
            case .listContains(let value): return "list_contains(\(expression), \(literal(value)))"
            }
        }
        var anywhere: String?
        if let search, !search.isEmpty, !names.isEmpty {
            let pattern = ResultFilter.likePattern(search, before: true, after: true)
            anywhere = "(" + names.map { "CAST(\($0) AS VARCHAR) ILIKE \(pattern)" }.joined(separator: " OR ") + ")"
        }
        return (rendered, anywhere)
    }
}

/// Why a filter cannot be applied: which condition, and what is wrong with it.
public struct ResultFilterError: Error, Sendable, Equatable, CustomStringConvertible {
    public enum Reason: String, Sendable {
        /// The condition names a column the result does not have.
        case noSuchColumn
        /// The path does not lead anywhere in the column's type (no such field; not a list).
        case badPath
        /// The value cannot be read as the column's type ("abc" for a number).
        case badValue
        /// The test does not make sense for the type (true/false of a column that is not a boolean).
        case wrongType
        /// The regular expression is not one.
        case badPattern
    }
    /// The index in `ResultFilter.conditions`; `nil` when it is the search.
    public var condition: Int?
    public var reason: Reason
    /// DuckDB's words, for a tooltip.
    public var message: String
    public init(condition: Int?, reason: Reason, message: String) { self.condition = condition; self.reason = reason; self.message = message }
    public var description: String { message }
}

public extension ColumnTopValues {
    /// The condition that finds the rows of one entry: its value, or NULL.
    func condition(forEntry index: Int) -> ResultFilter.Condition? {
        guard entries.indices.contains(index) else { return nil }
        return ResultFilter.Condition(column: column, test: .equals(FilterValue(entries[index].value)))
    }
}

public extension ColumnHistogram {
    /// The conditions that find the rows of one bin: above the bin before it, up to its own
    /// upper bound (the first bin: everything up to its bound). `column` says whether the
    /// bounds are numbers or points in time.
    func conditions(forBin index: Int, of column: ResultColumn) -> [ResultFilter.Condition] {
        guard bins.indices.contains(index) else { return [] }
        func value(_ bound: Double) -> FilterValue { column.typeClass == .temporal ? .epochSeconds(bound) : .value("\(bound)") }
        var out = [ResultFilter.Condition(column: self.column, test: .lessOrEqual(value(bins[index].upperBound)))]
        if index > 0 { out.insert(ResultFilter.Condition(column: self.column, test: .greater(value(bins[index - 1].upperBound))), at: 0) }
        return out
    }
}
