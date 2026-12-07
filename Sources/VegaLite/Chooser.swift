// A chart for a result without anyone asking for a particular one: from the result's columns
// (their names, what they hold, how many different values) a spec that is a sensible first
// look, or none when no chart would say more than the table. No model is involved; this is
// what a "Chart" switch on a result uses.
import Foundation

public enum ChartChooser {
    /// What was chosen, in words and as a spec.
    public struct Choice: Equatable, Sendable {
        /// "line", "bar", "scatter", "histogram", "lines", "heat map".
        public var kind: String
        /// The spec as JSON text: without data (the result's rows are passed to `Chart.compile`), as wide as its container.
        public var json: String
        public var spec: VegaLiteSpec
    }

    /// The most values a column may have to be drawn as categories.
    public static let categoryLimit = 30
    /// The most categories that are told apart by colour.
    public static let colorLimit = 10

    /// A chart for a table: the distinct counts the columns do not carry are counted from the rows.
    /// `preferring`: names of columns to measure when there are several numbers, the first that is one wins
    /// (the column the question names, the one the statement orders by).
    public static func choose(for table: DataTable, preferring: [String] = []) -> Choice? {
        var columns = table.columns
        for i in columns.indices where columns[i].distinct == nil {
            var seen = Set<DataValue>()
            for row in table.rows {
                if let v = row[columns[i].name], !v.isNull { seen.insert(v) }
                if seen.count > 1000 { break }
            }
            columns[i].distinct = seen.count
        }
        return choose(columns: columns, rowCount: table.rows.count, preferring: preferring)
    }

    /// A chart for a result of `rowCount` rows with these columns; `nil` when there is none worth drawing
    /// (a single value, a single row, nothing to measure and nothing to count).
    ///
    /// Of several numbers beside a category or a date, the one that is drawn: a preferred one; else the last column
    /// when it is a number and no key by its name (a statement ends with what it is about: country, orders, revenue);
    /// else the first.
    public static func choose(columns: [DataTable.Column], rowCount: Int, preferring: [String] = []) -> Choice? {
        guard rowCount > 1 else { return nil }
        // Two columns of the same name cannot be told apart in a spec.
        var names = Set<String>()
        let unique = columns.filter { names.insert($0.name).inserted }
        let numbers = unique.filter { $0.kind == .number && !looksLikeKey($0, rowCount) }
        let measured: DataTable.Column? = {
            for name in preferring {
                if let named = numbers.first(where: { $0.name.lowercased() == name.lowercased() }) { return named }
            }
            if numbers.count > 1, let last = unique.last, !isNamedLikeKey(last.name), numbers.contains(where: { $0.name == last.name }) { return last }
            return numbers.first
        }()
        let dates = unique.filter { $0.kind == .date && ($0.distinct ?? 2) > 1 }
        let categories = unique.filter { c in
            guard c.kind == .text || c.kind == .boolean else { return false }
            guard let d = c.distinct else { return rowCount <= categoryLimit }
            return d >= 1 && d <= categoryLimit
        }
        func repeats(_ columns: [DataTable.Column]) -> Bool {
            // Fewer combinations than rows: several rows fall on one mark, so they are added up.
            let combinations = columns.reduce(1) { $0 * max(1, $1.distinct ?? rowCount) }
            return combinations < rowCount
        }
        func field(_ c: DataTable.Column, _ type: String, _ more: [(String, JSONValue)] = []) -> JSONValue {
            .object([("field", .string(c.name)), ("type", .string(type))] + more)
        }
        func measure(_ c: DataTable.Column, sum: Bool) -> JSONValue {
            field(c, "quantitative", sum ? [("aggregate", .string("sum"))] : [])
        }
        func make(_ kind: String, _ mark: JSONValue, _ encoding: [(String, JSONValue)], height: Double?) -> Choice? {
            var members: [(key: String, value: JSONValue)] = [("width", .string("container"))]
            if let height { members.append(("height", .number(height))) }
            members.append(("mark", mark))
            members.append(("encoding", .object(encoding.map { (key: $0.0, value: $0.1) })))
            let json = JSONValue.object(members)
            guard let spec = try? VegaLiteSpec(json: json) else { return nil }
            return Choice(kind: kind, json: json.text(pretty: true), spec: spec)
        }
        let unsorted: [(String, JSONValue)] = [("sort", .null)]

        if let date = dates.first, let number = measured {
            // A date and a number: a line; with a category of few values, one line for each.
            if let category = categories.first(where: { ($0.distinct ?? 99) <= colorLimit && ($0.distinct ?? 0) > 1 }) {
                return make("lines", .string("line"), [("x", field(date, "temporal")), ("y", measure(number, sum: repeats([date, category]))),
                                                        ("color", field(category, "nominal"))], height: 240)
            }
            return make("line", .string("line"), [("x", field(date, "temporal")), ("y", measure(number, sum: repeats([date])))], height: 240)
        }
        if categories.count >= 2, let number = measured, dates.isEmpty {
            // Two categories and a number: a heat map, the one with more values across.
            let pair = Array(categories.prefix(2)).sorted { ($0.distinct ?? 0) > ($1.distinct ?? 0) }
            return make("heat map", .string("rect"), [("x", field(pair[0], "nominal", unsorted)), ("y", field(pair[1], "nominal", unsorted)),
                                                      ("color", measure(number, sum: repeats(pair)))], height: nil)
        }
        if let category = categories.first, let number = measured {
            // A category and a number: bars, in the result's order; lying when there are many or their names are long.
            let sum = repeats([category])
            let many = (category.distinct ?? rowCount) > 12
            if many {
                return make("bar", .string("bar"), [("y", field(category, "nominal", unsorted)), ("x", measure(number, sum: sum))], height: nil)
            }
            return make("bar", .string("bar"), [("x", field(category, "nominal", unsorted + [("axis", .object([("labelAngle", .number(0))]))])),
                                                ("y", measure(number, sum: sum))], height: 240)
        }
        if numbers.count >= 2 {
            var encoding = [("x", field(numbers[0], "quantitative")), ("y", field(numbers[1], "quantitative"))]
            if let category = categories.first(where: { ($0.distinct ?? 99) <= colorLimit && ($0.distinct ?? 0) > 1 }) { encoding.append(("color", field(category, "nominal"))) }
            return make("scatter", .string("point"), encoding, height: 240)
        }
        if let number = numbers.first, rowCount >= 8, (number.distinct ?? rowCount) > 2 {
            // One number: how its values are spread.
            return make("histogram", .string("bar"), [("x", field(number, "quantitative", [("bin", .object([("maxbins", .number(30))]))])),
                                                      ("y", .object([("aggregate", .string("count")), ("type", .string("quantitative"))]))], height: 240)
        }
        if let category = categories.first, repeats([category]) {
            // Only categories: how often each occurs.
            return make("bar", .string("bar"), [("x", field(category, "nominal", unsorted + [("axis", .object([("labelAngle", .number(0))]))])),
                                                ("y", .object([("aggregate", .string("count")), ("type", .string("quantitative"))]))], height: 240)
        }
        return nil
    }

    /// A number column that names its rows rather than measures them: every value different
    /// and a name that says so ("id", "order_id", "key").
    static func looksLikeKey(_ c: DataTable.Column, _ rowCount: Int) -> Bool {
        isNamedLikeKey(c.name) && (c.distinct ?? rowCount) >= rowCount
    }

    static func isNamedLikeKey(_ name: String) -> Bool {
        let name = name.lowercased()
        return name == "id" || name.hasSuffix("_id") || name.hasSuffix("id") && name.count <= 8 || name == "key" || name.hasSuffix("_key") || name == "rowid"
    }
}
