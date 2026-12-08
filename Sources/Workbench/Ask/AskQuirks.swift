// What a file is like beyond its columns, said with the file's facts when a question names it: the things an export
// has that a statement written from the column names alone gets wrong (evaluation, the turns with wrong
// logic sorted by kind): every row there several times (rows counted as venues), a last row that holds the totals (counted
// as a seventh department, or added to the sums), a text column that holds numbers and a placeholder (sorted by letters,
// or avoided for another column), a number that is a time counted since 1970, a column for each month side by side.
// One statement over the file's first 100,000 rows finds them, and a second one over the same rows looks closer at what
// the first found (never for a clean file); a line is written only for what is there, so a clean file costs nothing in
// the prompt. Later (the trace of six generated sets, on which these facts said nothing): rows that are no data anywhere
// in a file or in every file of a series (a total after every week, a closing balance ending every month's statement);
// some rows twice (an export appended twice in part) in a file whose rows have an identifier; numbers written with a
// currency sign, a unit or separators between the thousands ("€32.50", "30 min", "23,760"), which are text; one value
// in several spellings ("completed", "Completed", "COMPLETED"); a number that is a code for "no answer" beside a small
// scale (99 among 1 to 5); dates in two notations in one column (day.month.year until a day, year-month-day after),
// which the hint from the first twenty rows told to read with one dateformat; and the columns in which the placeholder
// of the others is the majority (Sat and Sun of a timesheet) are named with them, with what NULL means when adding.
import Foundation

public enum AskQuirks {
    public struct Column: Equatable, Sendable {
        public var name: String
        public var type: String
        public init(name: String, type: String) { self.name = name; self.type = type }
    }

    static let rows = 100_000
    static let rowColumn = "__row"

    static func isText(_ type: String) -> Bool { type.uppercased().hasPrefix("VARCHAR") }
    static func isNumber(_ type: String) -> Bool {
        let upper = type.uppercased()
        return ["TINYINT", "SMALLINT", "INTEGER", "BIGINT", "HUGEINT", "UTINYINT", "USMALLINT", "UINTEGER", "UBIGINT", "UHUGEINT", "FLOAT", "DOUBLE"].contains(upper) || upper.hasPrefix("DECIMAL")
    }
    static func isWhole(_ type: String) -> Bool { ["INTEGER", "BIGINT", "HUGEINT", "UINTEGER", "UBIGINT"].contains(type.uppercased()) }
    /// A whole number of any width.
    static func isInteger(_ type: String) -> Bool { isWhole(type) || ["TINYINT", "SMALLINT", "UTINYINT", "USMALLINT", "UHUGEINT"].contains(type.uppercased()) }

    /// The rules that speak. An evaluation drops one alone by taking it out of `said`.
    enum Rule: CaseIterable { case marker, copies, units, spell, code, dates, placeholder }
    static let said = Set(Rule.allCases)

    /// Which columns are looked at for what (the statement stays small for a wide file).
    struct Plan: Equatable {
        var texts: [String] = []
        var numbers: [String] = []
        var times: [String] = []
        var columns = 0
        /// Every column (the first sixty), for how many rows fill it.
        var all: [Column] = []
        /// The number columns that hold whole numbers.
        var integers: Set<String> = []
    }

    static func plan(_ columns: [Column]) -> Plan {
        Plan(texts: Array(columns.filter { isText($0.type) }.map(\.name).prefix(16)),
             numbers: Array(columns.filter { isNumber($0.type) }.map(\.name).prefix(40)),
             times: Array(columns.filter { isWhole($0.type) && AskResultCheck.namesATime($0.name) }.map(\.name).prefix(6)),
             columns: columns.count, all: Array(columns.prefix(60)), integers: Set(columns.filter { isInteger($0.type) }.map(\.name)))
    }

    private static func quoted(_ name: String) -> String { "\"" + name.replacingOccurrences(of: "\"", with: "\"\"", options: .literal) + "\"" }
    static let fileColumn = "__file"

    /// The first rows of what is read, as the table `t` of both statements. Of a series of files each row knows its file.
    private static func sample(_ source: String, series: Bool) -> String {
        series ? "SELECT *, filename AS \(quoted(fileColumn)) FROM \(source) LIMIT \(rows + 1)" : "FROM \(source) LIMIT \(rows + 1)"
    }

    /// How many rows fill a column: text that is empty fills nothing.
    private static func filled(_ column: Column, in table: String = "t") -> String {
        isText(column.type) ? "count(nullif(trim(\(table).\(quoted(column.name))), ''))" : "count(\(table).\(quoted(column.name)))"
    }

    /// Whether a text reads like the label of a row that sums up other rows. The list is short on purpose: the words an
    /// export writes into such a row (total and subtotal, also inside a few words: "Grand Total", "Week total"; balance:
    /// "CLOSING BALANCE"), and all, sum, mean, average, overall only as the whole value (inside other words they are
    /// ordinary text). A label alone decides nothing: `marker` also wants a column that is empty in exactly these rows.
    static func isLabel(_ column: String) -> String {
        "(length(\(column)) <= 40 AND regexp_matches(lower(\(column)), '^\\s*(all|sum|mean|average|overall)\\s*:?\\s*$|(^|[^a-z])(sub-?)?totals?([^a-z]|$)|(^|[^a-z])balance([^a-z]|$)'))"
    }

    /// Whether a text is a number as a person writes it: an optional currency sign (or three capitals and a space: "EUR 12.50"),
    /// digits with "," between groups of three and "." before decimals, an optional short unit ("30 min", "12%", "5kg").
    /// A plain number is one too. Not: a decimal comma ("32,50": the comma must stand before three digits), dates, times,
    /// phone numbers, ids with dashes, ISO weeks ("2025-W01"), codes that begin with letters ("DR02").
    static func isWrittenNumber(_ column: String) -> String {
        "regexp_full_match(\(column), '\\s*([$€£¥₹]\\s?|[A-Z]{3} )?[-+]?([1-9]\\d{0,2}(,\\d{3})+|\\d+)(\\.\\d+)?\\s?([a-zA-Z%°/µ²³$€£¥₹]{1,6})?\\s*')"
    }
    /// What is written around the number: the sign or the unit, in small letters ("" for separators alone).
    static func unitOf(_ column: String) -> String { "lower(regexp_replace(\(column), '[0-9.,+\\s-]', '', 'g'))" }
    /// The expression that makes the number of such a text.
    static func writtenNumber(_ column: String) -> String { "TRY_CAST(regexp_replace(\(column), '[^0-9.-]', '', 'g') AS DOUBLE)" }

    /// The notation of a text that is a date, as the format that reads it (NULL: no date). Numbers with / or - between
    /// them say which comes first only where one of them is above 12; "?" stands for "either".
    static func notation(_ column: String) -> String {
        func either(_ mark: String) -> String {
            "CASE WHEN split_part(\(column), '\(mark)', 1)::INT > 12 THEN '%d\(mark)%m\(mark)%Y' WHEN split_part(\(column), '\(mark)', 2)::INT > 12 THEN '%m\(mark)%d\(mark)%Y' ELSE '?\(mark)?\(mark)%Y' END"
        }
        return "CASE WHEN regexp_full_match(\(column), '\\d{4}-\\d{1,2}-\\d{1,2}') THEN '%Y-%m-%d' WHEN regexp_full_match(\(column), '\\d{4}/\\d{1,2}/\\d{1,2}') THEN '%Y/%m/%d' "
            + "WHEN regexp_full_match(\(column), '\\d{1,2}\\.\\d{1,2}\\.\\d{4}') THEN '%d.%m.%Y' "
            + "WHEN regexp_full_match(\(column), '\\d{1,2}/\\d{1,2}/\\d{4}') THEN \(either("/")) WHEN regexp_full_match(\(column), '\\d{1,2}-\\d{1,2}-\\d{4}') THEN \(either("-")) "
            + "WHEN regexp_full_match(\(column), '\\d{1,2}-[A-Za-z]{3}-\\d{2}') THEN '%d-%b-%y' WHEN regexp_full_match(\(column), '\\d{1,2}-[A-Za-z]{3}-\\d{4}') THEN '%d-%b-%Y' "
            + "WHEN regexp_full_match(\(column), '\\d{1,2} [A-Za-z]{3} \\d{4}') THEN '%d %b %Y' END"
    }

    /// One row, each cell under a name: the rows read (at most `rows` + 1), the different rows among them, how many rows
    /// fill each column; for each text column how many values it has, how many of them are numbers, how many different
    /// ones are not, the smallest of those, the last row's value, and how many read like a summary label; for each number
    /// column its sum and the last row's value; for each time column minimum and maximum. Of a series of files (`series`:
    /// `source` is their pattern) the last row and the sums are those of the first file.
    static func statement(source: String, plan: Plan, series: Bool = false) -> String {
        let hidden = ([rowColumn] + (series ? [fileColumn] : [])).map(quoted).joined(separator: ", ")
        let first = series ? " FILTER (WHERE t.\(quoted(fileColumn)) = l.\(quoted(fileColumn)))" : ""
        var cells: [(name: String, value: String)] = [("n", "count(*)"), ("d", "(SELECT count(*) FROM (SELECT DISTINCT * EXCLUDE (\(hidden)) FROM t))")]
        if series { cells.append(("n1", "count(*)" + first)) }
        if said.contains(.marker) { cells.append(("fill", "[" + plan.all.map { filled($0) }.joined(separator: ", ") + "]")) }
        for (index, name) in plan.texts.enumerated() {
            let column = "t." + quoted(name), odd = "FILTER (WHERE \(column) IS NOT NULL AND TRY_CAST(\(column) AS DOUBLE) IS NULL)", key = "t\(index)"
            cells += [(key + "f", "count(\(column))"), (key + "n", "count(TRY_CAST(\(column) AS DOUBLE))"), (key + "o", "count(DISTINCT \(column)) \(odd)"), (key + "e", "min(\(column)) \(odd)"),
                      (key + "l", "any_value(l.\(quoted(name)))")]
            if said.contains(.marker) { cells.append((key + "m", "count(*) FILTER (WHERE \(isLabel(column)))")) }
            if said.contains(.copies) || said.contains(.spell) { cells.append((key + "d", "count(DISTINCT \(column))")) }
            if said.contains(.spell) { cells.append((key + "g", "count(DISTINCT lower(trim(\(column))))")) }
            if said.contains(.dates) { cells.append((key + "h", "histogram(\(notation(column)))")) }
            if said.contains(.units) {
                let shaped = isWrittenNumber(column), written = "\(shaped) AND TRY_CAST(\(column) AS DOUBLE) IS NULL", unit = unitOf(column)
                cells += [(key + "u", "count(*) FILTER (WHERE \(shaped))"), (key + "v", "count(*) FILTER (WHERE \(written))"), (key + "k", "count(DISTINCT \(unit)) FILTER (WHERE \(written) AND \(unit) <> '')"),
                          (key + "w", "mode(\(column)) FILTER (WHERE \(written))"), (key + "x", "count(DISTINCT \(column)) FILTER (WHERE NOT \(shaped))"), (key + "y", "min(\(column)) FILTER (WHERE NOT \(shaped))")]
            }
        }
        for (index, name) in plan.numbers.enumerated() {
            cells += [("n\(index)s", "sum(t.\(quoted(name))::DOUBLE)" + first), ("n\(index)l", "any_value(l.\(quoted(name)))::DOUBLE")]
            if said.contains(.copies), plan.integers.contains(name) { cells.append(("n\(index)d", "count(DISTINCT t.\(quoted(name)))")) }
            if said.contains(.code), plan.integers.contains(name) {
                let column = "t." + quoted(name), isCode = "\(column) IN (\(codes.map(String.init).joined(separator: ", ")))", value = "FILTER (WHERE NOT \(isCode))"
                cells += [("n\(index)c", "histogram(\(column)) FILTER (WHERE \(isCode))"), ("n\(index)a", "min(\(column)) \(value)"), ("n\(index)z", "max(\(column)) \(value)"), ("n\(index)v", "count(DISTINCT \(column)) \(value)")]
            }
        }
        for (index, name) in plan.times.enumerated() { cells += [("x\(index)a", "min(t.\(quoted(name)))"), ("x\(index)z", "max(t.\(quoted(name)))")] }
        let last = series ? "SELECT * FROM t WHERE \(quoted(fileColumn)) = (SELECT \(quoted(fileColumn)) FROM t ORDER BY \(quoted(rowColumn)) LIMIT 1) ORDER BY \(quoted(rowColumn)) DESC LIMIT 1"
            : "SELECT * FROM t ORDER BY \(quoted(rowColumn)) DESC LIMIT 1"
        return "WITH t AS MATERIALIZED (SELECT *, row_number() OVER () AS \(quoted(rowColumn)) FROM (\(sample(source, series: series)))), l AS (\(last)) SELECT "
            + cells.map { "\($0.value) AS \($0.name)" }.joined(separator: ", ") + " FROM t, l"
    }

    // MARK: what was seen

    /// What the look found, before anything is said.
    struct Seen: Equatable {
        struct Text: Equatable {
            var name: String
            var filled = 0, numbers = 0, odd = 0
            var example: String?
            var last: String?
            /// How many values read like a summary label.
            var labels = 0
            /// How many different values.
            var distinct = 0
            /// How many values are numbers as a person writes them (plain ones too), how many of them are no number to
            /// TRY_CAST, how many different signs or units those have, and the most frequent of them.
            var shaped = 0, written = 0, units = 0
            var writtenExample: String?
            /// How many different values are no such number, and the smallest of them.
            var others = 0
            var other: String?
            /// How many different values are left when capitals and spaces around them do not count.
            var folded = 0
            /// How many values are dates, by the format that reads them (`notation`).
            var notations: [String: Int] = [:]
        }
        struct Number: Equatable {
            var name: String
            var sum: Double?
            var last: Double?
            /// How many different values (whole numbers only).
            var distinct = 0
            /// Of a whole-number column: the customary "no answer" numbers in it with their rows, and of its other
            /// values the smallest, the largest and how many different ones.
            var codes: [Code] = []
            var low: Int?, high: Int?
            var values = 0
        }
        struct Code: Equatable {
            var value: Int
            var rows: Int
        }
        struct Time: Equatable {
            var name: String
            var low: String?
            var high: String?
        }
        /// One value that reads like a summary label: in how many rows, and which columns of the plan are empty in all of them.
        struct Mark: Equatable {
            var column: String
            var value: String
            var rows: Int
            var empty: [Bool]
        }
        var rows = 0, different = 0
        /// The rows of the first file, when a series was read.
        var firstRows: Int?
        /// How many rows fill each column of the plan's `all`.
        var fill: [Int] = []
        var texts: [Text] = []
        var numbers: [Number] = []
        var times: [Time] = []
        var marks: [Mark] = []
        /// The values of the columns that write one value in several ways, each with its rows.
        var spellings: [Spelling] = []
        struct Spelling: Equatable {
            var column: String
            var value: String
            var rows: Int
        }
    }

    /// The one row of `statement`, by the names of its cells (a NULL cell is left out).
    static func seen(plan: Plan, cells: [String: String]) -> Seen? {
        func whole(_ name: String) -> Int { cells[name].flatMap(Double.init).map { Int($0) } ?? 0 }
        guard cells["n"] != nil, cells["d"] != nil else { return nil }
        var seen = Seen(rows: whole("n"), different: whole("d"), firstRows: cells["n1"].flatMap(Int.init))
        seen.fill = numbers(inList: cells["fill"])
        for (index, name) in plan.texts.enumerated() {
            let key = "t\(index)"
            seen.texts.append(Seen.Text(name: name, filled: whole(key + "f"), numbers: whole(key + "n"), odd: whole(key + "o"), example: cells[key + "e"], last: cells[key + "l"], labels: whole(key + "m"), distinct: whole(key + "d"),
                                         shaped: whole(key + "u"), written: whole(key + "v"), units: whole(key + "k"), writtenExample: cells[key + "w"], others: whole(key + "x"), other: cells[key + "y"], folded: whole(key + "g"), notations: counts(inMap: cells[key + "h"])))
        }
        for (index, name) in plan.numbers.enumerated() { seen.numbers.append(Seen.Number(name: name, sum: cells["n\(index)s"].flatMap(Double.init), last: cells["n\(index)l"].flatMap(Double.init), distinct: whole("n\(index)d"),
                                                                                    codes: codes(inMap: cells["n\(index)c"]), low: cells["n\(index)a"].flatMap(Int.init), high: cells["n\(index)z"].flatMap(Int.init), values: whole("n\(index)v"))) }
        for (index, name) in plan.times.enumerated() { seen.times.append(Seen.Time(name: name, low: cells["x\(index)a"], high: cells["x\(index)z"])) }
        return seen
    }

    /// "[533, 520, 0]" as numbers.
    static func numbers(inList text: String?) -> [Int] {
        (text ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "[] ")).split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }

    /// "{98=3, 99=89}" (a histogram as DuckDB writes it) as codes, the smallest first.
    static func codes(inMap text: String?) -> [Seen.Code] {
        (text ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "{} ")).components(separatedBy: ", ").compactMap { pair -> Seen.Code? in
            let parts = pair.components(separatedBy: "=")
            guard parts.count == 2, let value = Int(parts[0]), let rows = Int(parts[1]) else { return nil }
            return Seen.Code(value: value, rows: rows)
        }.sorted { $0.value < $1.value }
    }

    /// "{%Y-%m-%d=2280, %d.%m.%Y=969}" (a histogram as DuckDB writes it) by its keys.
    static func counts(inMap text: String?) -> [String: Int] {
        var counts: [String: Int] = [:]
        for pair in (text ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "{}")).components(separatedBy: ", ") {
            guard let equals = pair.lastIndex(of: "="), let rows = Int(pair[pair.index(after: equals)...]) else { continue }
            counts[String(pair[..<equals])] = rows
        }
        return counts
    }

    /// The second statement, over the same rows: what the first one found is looked at by its values. `nil` when it found
    /// nothing to look at (so a clean file is read once). Its rows: kind, the column's place among the plan's texts, a
    /// value, in how many rows, and something more.
    static func details(source: String, plan: Plan, seen: Seen, series: Bool = false) -> String? {
        var parts: [String] = []
        // Values that read like a summary label, each with the columns that are empty in all of its rows ("1" a column).
        let empty = "concat(" + plan.all.map { "CASE WHEN \(filled($0)) = 0 THEN '1' ELSE '0' END" }.joined(separator: ", ") + ")"
        for (index, text) in seen.texts.enumerated() where text.labels > 0 && said.contains(.marker) && parts.count < 3 && plan.all.count >= 2 {
            let column = "t." + quoted(text.name)
            parts.append("(SELECT 'marker' AS kind, \(index) AS place, \(column) AS value, count(*) AS n, \(empty) AS more FROM t WHERE \(isLabel(column)) GROUP BY \(column) ORDER BY n DESC, value LIMIT 6)")
        }
        // The values of a column with few of them, of which some differ only by capitals or spaces around them.
        var listed = 0
        for (index, text) in seen.texts.enumerated() where said.contains(.spell) && text.distinct <= spellingValues && text.folded > 0 && text.folded < text.distinct && listed < 4 {
            let column = "t." + quoted(text.name)
            parts.append("(SELECT 'spell' AS kind, \(index) AS place, \(column) AS value, count(*) AS n, NULL AS more FROM t WHERE \(column) IS NOT NULL GROUP BY \(column))")
            listed += 1
        }
        guard !parts.isEmpty else { return nil }
        return "WITH t AS MATERIALIZED (\(sample(source, series: series))) " + parts.joined(separator: " UNION ALL ")
    }

    /// The rows of `details`, put into what was seen.
    static func add(_ rows: [[String?]], to seen: inout Seen) {
        for row in rows where row.count >= 5 {
            guard let kind = row[0], let place = row[1].flatMap(Int.init), seen.texts.indices.contains(place), let value = row[2], let count = row[3].flatMap(Int.init) else { continue }
            if kind == "marker" { seen.marks.append(Seen.Mark(column: seen.texts[place].name, value: value, rows: count, empty: (row[4] ?? "").map { $0 == "1" })) }
            if kind == "spell" { seen.spellings.append(Seen.Spelling(column: seen.texts[place].name, value: value, rows: count)) }
        }
    }

    /// The column that identifies a row among the different rows: text or a whole number, filled in every row, with as
    /// many different values as there are different rows (the first such column).
    static func identifier(plan: Plan, seen: Seen) -> String? {
        for (place, column) in plan.all.enumerated() where place < seen.fill.count && seen.fill[place] == seen.rows {
            let distinct = seen.texts.first { $0.name == column.name }?.distinct ?? seen.numbers.first { $0.name == column.name }?.distinct ?? 0
            if distinct == seen.different { return column.name }
        }
        return nil
    }

    // MARK: numbers written with a sign, a unit or separators

    /// The text columns that hold numbers as a person writes them: four of five filled values have the shape, one of five
    /// at least is no number as it stands, all with one sign or unit (two units, "10 kg" and "3 lb" or "$" and "€", do
    /// not add up), and at most two other values (a placeholder).
    /// - Parameter decimalCommas: the columns that the first rows read as numbers with a decimal comma. "7,056" alone is
    ///   either; in a file with a column that can only be a decimal comma it is left to that reading.
    static func writtenNumbers(seen: Seen, decimalCommas: Set<String> = []) -> [Seen.Text] {
        guard said.contains(.units) else { return [] }
        let found = seen.texts.filter { $0.filled >= 5 && $0.shaped * 5 >= $0.filled * 4 && $0.written * 5 >= $0.filled && $0.units <= 1 && $0.others <= 2 && $0.writtenExample != nil }
        let names = Set(found.map(\.name))
        guard !decimalCommas.isSubset(of: names) else { return found }
        return found.filter { !decimalCommas.contains($0.name) }
    }

    static func line(writtenNumbers found: [Seen.Text]) -> String {
        let names = found.map { AskSQL.identifier($0.name) }, one = found.count == 1
        let none = found.compactMap { $0.others == 1 ? $0.other : nil }.filter { !$0.isEmpty }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        return "\(names.joined(separator: ", ")) \(one ? "is" : "are") TEXT: numbers written like \(found.compactMap(\.writtenExample).map { "'\($0)'" }.joined(separator: ", "))"
            + (none.isEmpty ? "" : " (\(none.map { "'\($0)'" }.joined(separator: ", ")) where there is none)")
            + ". As a number: \(writtenNumber(names[0]))\(one ? "" : " (the same for \(names.dropFirst().joined(separator: ", ")))"); as text \(one ? "it does" : "they do") not sum or sort."
    }

    /// The columns whose notation these lines have said: the older hint about decimal commas and dates leaves them alone.
    static func owned(seen: Seen, decimalCommas: Set<String> = []) -> Set<String> {
        // (A column with dates in more than one notation, said here or not: one dateformat does not read it.)
        Set(writtenNumbers(seen: seen, decimalCommas: decimalCommas).map(\.name)).union(said.contains(.dates) ? seen.texts.filter { $0.notations.count >= 2 }.map(\.name) : [])
    }

    // MARK: dates in two notations

    /// The notations of a text column whose dates are written in two ways (three at most): the formats with their rows,
    /// the most frequent first. Each in two rows at least, together nine of ten filled values. `nil` for one notation
    /// (the older hint's, or the reader's own), and where numbers with / or - do not say which of them is the day.
    static func mixedDates(of text: Seen.Text) -> [(format: String, rows: Int)]? {
        guard said.contains(.dates), text.notations.count >= 2 else { return nil }
        var counts = text.notations
        for mark in ["/", "-"] {
            let dayFirst = "%d\(mark)%m\(mark)%Y", monthFirst = "%m\(mark)%d\(mark)%Y"
            if counts[dayFirst] != nil, counts[monthFirst] != nil { return nil }
            guard let either = counts.removeValue(forKey: "?\(mark)?\(mark)%Y") else { continue }
            guard let known = counts[dayFirst] != nil ? dayFirst : counts[monthFirst] != nil ? monthFirst : nil else { return nil }
            counts[known, default: 0] += either
        }
        guard counts.count >= 2, counts.count <= 3, counts.values.allSatisfy({ $0 >= 2 }), counts.values.reduce(0, +) * 10 >= text.filled * 9 else { return nil }
        return counts.map { (format: $0.key, rows: $0.value) }.sorted { ($0.rows, $1.format) > ($1.rows, $0.format) }
    }

    static func line(mixedDates found: [(format: String, rows: Int)], of text: Seen.Text) -> String {
        let column = AskSQL.identifier(text.name)
        let parts = found.map { "\(count(Double($0.rows))) as \(AskResultCheck.dateWords[$0.format] ?? $0.format)" }
        return "\(column) is TEXT: dates in \(found.count == 2 ? "two" : "three") notations, \(parts.dropLast().joined(separator: ", ")) and \(parts.last ?? ""). "
            + "As a date: try_strptime(\(column), [\(found.map { "'\($0.format)'" }.joined(separator: ", "))])::DATE; one dateformat reads only a part of them, and as text they do not sort by date."
    }

    // MARK: a number that is a code for "no answer"

    /// The numbers that forms and statistics packages customarily write where there is no answer.
    static let codes = [99, 98, 999, 998, 9999, -1, -9, -99]

    /// The codes of a whole-number column that holds a small scale: three to twelve different values from 0 up (a scale
    /// of 1 to 5, 0 to 10), and besides them a customary code far outside (nine times the largest value at least; below
    /// zero: -9 and -99 under a scale from 0, -1 only under one from 1, where 0 is free), in fewer than half of the rows.
    /// Not an identifier, and not a column that is named a code: that one lists codes (a codebook's own column).
    static func codes(of number: Seen.Number) -> [Seen.Code] {
        guard said.contains(.code), let low = number.low, let high = number.high, number.values >= 3, number.values <= 12, low >= 0, !AskResultCheck.namesAnIdentifier(number.name),
              !number.name.lowercased().split(whereSeparator: { !$0.isLetter }).contains(where: { $0 == "code" || $0 == "codes" }) else { return [] }
        let found = number.codes.filter { $0.value > 0 ? $0.value >= 9 * max(high, 1) : (low >= 1 || $0.value <= -9) }
        return found.isEmpty || found.count != number.codes.count ? [] : found
    }

    /// One line for the columns with the same codes.
    static func codeLines(seen: Seen, filled: (String) -> Int) -> [String] {
        var groups: [(codes: [Int], columns: [(number: Seen.Number, codes: [Seen.Code])])] = []
        for number in seen.numbers {
            let found = codes(of: number)
            guard !found.isEmpty, found.reduce(0, { $0 + $1.rows }) * 2 < filled(number.name) else { continue }
            if let at = groups.firstIndex(where: { $0.codes == found.map(\.value) }) { groups[at].columns.append((number, found)) } else { groups.append((found.map(\.value), [(number, found)])) }
        }
        return groups.prefix(2).map { group in
            let values = group.codes.map(String.init), one = values.count == 1
            func rows(_ codes: [Seen.Code]) -> String { codes.map { "\($0.value) in \(count(Double($0.rows))) \($0.rows == 1 ? "row" : "rows")" }.joined(separator: ", ") }
            let first = AskSQL.identifier(group.columns[0].number.name)
            let what = group.columns.count == 1 ? "\(first) holds \(group.columns[0].number.low ?? 0) to \(group.columns[0].number.high ?? 0), and \(rows(group.columns[0].codes))"
                : group.columns.prefix(6).map { "\(AskSQL.identifier($0.number.name)) (\($0.number.low ?? 0) to \($0.number.high ?? 0); \(rows($0.codes)))" }.joined(separator: ", ") + (group.columns.count > 6 ? " and \(group.columns.count - 6) more" : "")
            // (The condition stands in the aggregate, not in a WHERE: told to leave the codes out with WHERE, the model put that
            // WHERE into every statement over the file and counted too few rows where nothing was averaged.)
            let whose = group.columns.count == 1 ? first : "such a column"
            return "\(what): \(values.joined(separator: " and ")) \(one ? "is a code" : "are codes") (no answer, unknown), not \(one ? "a value" : "values"): only in an average or a sum of \(whose) leave \(one ? "it" : "them") out, "
                + "avg(\(first)) FILTER (WHERE \(first) \(one ? "<> \(values[0])" : "NOT IN (\(values.joined(separator: ", ")))")); every other count takes these rows like the rest."
        }
    }

    // MARK: one value in several spellings

    /// A column of a few values (a status, a kind), not of names: only such a column is looked at for spellings.
    static let spellingValues = 60

    /// "status writes the same value in several ways ('completed', 'Completed', 'COMPLETED')": a text column with few
    /// different values of which some fall together when capitals and the spaces around them do not count. Said when
    /// at least two rows are written otherwise than the most frequent spelling of their value (one stray row is a typo
    /// that a line in every prompt does not pay for).
    static func spellingLine(of text: Seen.Text, seen: Seen) -> String? {
        guard said.contains(.spell), text.distinct <= spellingValues, text.folded < text.distinct else { return nil }
        func folded(_ value: String) -> String { value.trimmingCharacters(in: .whitespaces).lowercased() }
        let groups = Dictionary(grouping: seen.spellings.filter { $0.column == text.name }, by: { folded($0.value) }).filter { $0.value.count >= 2 }
        let strays = groups.values.reduce(0) { $0 + $1.reduce(0) { $0 + $1.rows } - ($1.map(\.rows).max() ?? 0) }
        guard strays >= 2, let most = groups.max(by: { ($0.value.reduce(0) { $0 + $1.rows }, $1.key) < ($1.value.reduce(0) { $0 + $1.rows }, $0.key) }) else { return nil }
        // lower() alone when no spelling differs by spaces.
        let spaces = groups.values.contains { Set($0.map { $0.value.lowercased() }).count > 1 }
        let column = AskSQL.identifier(text.name), key = spaces ? "lower(trim(\(column)))" : "lower(\(column))"
        let shown = most.value.sorted { ($0.rows, $1.value) > ($1.rows, $0.value) }.prefix(3).map { AskSQL.literal($0.value) }.joined(separator: ", ")
        return "\(column) writes the same value in several ways (\(shown)): compare and group by \(key), e.g. WHERE \(key) = \(AskSQL.literal(most.key))."
    }

    // MARK: rows that are no data

    struct Marker: Equatable {
        var column: String
        var values: [String]
        var rows: Int
        var key: String
    }

    /// Rows that hold sums or a balance of other rows, anywhere in what was read: a text column holds a summary label in
    /// them (one value, three at most), a column that is filled in the other rows (19 of 20 at least) is empty in every one
    /// of them, so the label stands in no ordinary row, and they are few (one row in twenty at most).
    static func marker(plan: Plan, seen: Seen) -> Marker? {
        guard said.contains(.marker), seen.rows >= 20 else { return nil }
        for text in seen.texts where text.labels > 0 {
            let marks = seen.marks.filter { $0.column == text.name }.sorted { $0.rows > $1.rows }
            guard let top = marks.first else { continue }
            for (place, key) in plan.all.enumerated() where key.name != text.name && place < top.empty.count && place < seen.fill.count && top.empty[place] {
                let with = marks.filter { place < $0.empty.count && $0.empty[place] }.prefix(3)
                let count = with.reduce(0) { $0 + $1.rows }, others = seen.rows - count
                guard count >= 1, count * 20 <= seen.rows, others > 0, Double(seen.fill[place]) >= 0.95 * Double(others) else { continue }
                return Marker(column: text.name, values: with.map(\.value), rows: count, key: key.name)
            }
        }
        return nil
    }

    static func line(_ marker: Marker, seen: Seen) -> String {
        let one = marker.rows == 1, column = AskSQL.identifier(marker.column), values = marker.values.map(AskSQL.literal)
        // (A column with NULLs: <> would drop those rows too.)
        let plain = seen.texts.first { $0.name == marker.column }.map { $0.filled >= seen.rows } ?? false
        let (are, out) = values.count == 1 ? ("\(column) = \(values[0])", plain ? "\(column) <> \(values[0])" : "\(column) IS DISTINCT FROM \(values[0])")
            : ("\(column) IN (\(values.joined(separator: ", ")))", plain ? "\(column) NOT IN (\(values.joined(separator: ", ")))" : "coalesce(\(column), '') NOT IN (\(values.joined(separator: ", ")))")
        return "\(count(Double(marker.rows))) \(seen.rows > rows ? "of the first \(count(Double(rows))) rows" : one ? "row" : "rows") \(one ? "is" : "are") not data: \(are) "
            + "(\(AskSQL.identifier(marker.key)) is empty in \(one ? "it; it holds a sum" : "them; they hold sums") or a balance of other rows). "
            + "Counted or summed with the others \(one ? "it gives" : "they give") too much: leave \(one ? "it" : "them") out with WHERE \(out)."
    }

    // MARK: a column for each month, side by side

    static let families: [(word: String, names: [String])] = [
        ("month", ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]),
        ("month", ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"]),
        ("weekday", ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]),
        ("weekday", ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]),
        ("quarter", ["q1", "q2", "q3", "q4"]),
    ]

    /// What a column name counts in a series of columns: "month" for Jan, "2024-03" and "Mar 2024", "year" for 2019 and FY2019 ...
    static func seriesWord(_ name: String) -> String? {
        let low = name.lowercased().trimmingCharacters(in: .whitespaces)
        let letters = low.filter { $0.isLetter || $0.isNumber }
        if let family = families.first(where: { $0.names.contains(letters) }) { return family.word }
        if low.range(of: "^(fy|y|cy)?[ _-]?(19|20)\\d{2}$", options: .regularExpression) != nil { return "year" }
        if low.range(of: "^(19|20)\\d{2}[-_/ ]?(0[1-9]|1[0-2])$", options: .regularExpression) != nil { return "month" }
        if low.range(of: "^(19|20)\\d{2}[-_/ ]?q[1-4]$|^q[1-4][-_/ ]?(19|20)?\\d{2}$", options: .regularExpression) != nil { return "quarter" }
        let words = low.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        if words.count == 2, words.contains(where: { $0.range(of: "^(19|20)?\\d{2}$", options: .regularExpression) != nil }),
           let family = families.first(where: { family in words.contains { family.names.contains($0) } }) { return family.word }
        return nil
    }

    /// The longest run of at least three neighbouring number columns that are one series.
    static func sideBySide(_ columns: [Column]) -> (word: String, names: [String])? {
        var best: (word: String, names: [String])?
        var run: (word: String, names: [String])?
        for column in columns {
            let word = isNumber(column.type) ? seriesWord(column.name) : nil
            if let word, word == run?.word { run?.names.append(column.name) } else { run = word.map { ($0, [column.name]) } }
            if let run, run.names.count >= 3, run.names.count > (best?.names.count ?? 0) { best = run }
        }
        return best
    }

    // MARK: the lines

    private static func count(_ value: Double) -> String { Words.count(Int(value)) }

    /// The lines for a file, from what the look saw.
    /// - Parameters:
    ///   - source: what stands after FROM to read the file, as the model is to write it.
    ///   - isCSV: the file is delimited text (the reader's nullstr can be given; a totals row is an export's).
    ///   - decimalCommas: the columns that the first rows read as numbers with a decimal comma (`writtenNumbers`).
    static func lines(columns: [Column], plan: Plan, seen: Seen, source: String, isCSV: Bool, decimalCommas: Set<String> = []) -> [String] {
        var lines: [String] = []
        let all = Double(seen.rows), different = Double(seen.different)
        let whole = seen.rows <= rows
        // (Of a series the last row and the sums are the first file's.)
        let firstRows = seen.firstRows ?? seen.rows, firstWhole = seen.firstRows.map { $0 < seen.rows || whole } ?? whole

        // Numbers written with a currency sign, a unit or separators between the thousands.
        let written = writtenNumbers(seen: seen, decimalCommas: decimalCommas)
        if !written.isEmpty { lines.append(line(writtenNumbers: written)) }

        // A text column that holds numbers and a placeholder.
        var placeholders: [String] = [], held: [String] = []
        var lastTexts: [(name: String, value: String)] = []
        for text in seen.texts {
            let filled = Double(text.filled), numbers = Double(text.numbers)
            if !written.contains(text), filled >= 5, numbers >= 0.5 * filled, numbers < filled, text.odd >= 1, text.odd <= 2, let example = text.example {
                held.append(text.name)
                if text.odd == 1, !placeholders.contains(example) { placeholders.append(example) }
            }
            if let last = text.last, !last.isEmpty { lastTexts.append((text.name, last)) }
        }
        // A column in which the one placeholder of the others is the majority (a weekend's hours) is read as numbers by the
        // same nullstr: it is named with them, so that the model knows.
        if said.contains(.placeholder), placeholders.count == 1, !held.isEmpty {
            held = seen.texts.filter { text in held.contains(text.name) || (!written.contains(text) && text.filled >= 5 && text.numbers >= 1 && text.odd == 1 && text.example == placeholders[0]) }.map(\.name)
        }
        if !held.isEmpty {
            let names = held.map(AskSQL.identifier).joined(separator: ", ")
            let marks = placeholders.map { $0.isEmpty ? "empty text" : "'\($0)'" }.joined(separator: ", ")
            var text = "\(names) \(held.count == 1 ? "is" : "are") TEXT, but \(held.count == 1 ? "holds" : "hold") numbers" + (marks.isEmpty ? " and a few other values" : ", with \(marks) where there is none")
                + ": as text \(held.count == 1 ? "it sorts" : "they sort") and \(held.count == 1 ? "compares" : "compare") by letters ('99' above '320')."
            if isCSV, placeholders.count == 1, !placeholders[0].isEmpty, !placeholders[0].contains("'") {
                text += " Read the file so that \(held.count == 1 ? "it is a number" : "they are numbers") (NULL where there is none): read_csv(\(source), nullstr = '\(placeholders[0])')."
                // What the NULL means for arithmetic over such columns.
                if said.contains(.placeholder), held.count >= 2 {
                    let first = AskSQL.identifier(held[0])
                    text += " Use coalesce(\(first), 0) when adding columns (\(first) + NULL is NULL)."
                }
            } else {
                text += " As a number: TRY_CAST(\(AskSQL.identifier(held[0])) AS DOUBLE), NULL where it is none."
            }
            lines.append(text)
        }

        // Dates in two notations.
        for text in seen.texts { if let found = mixedDates(of: text) { lines.append(line(mixedDates: found, of: text)) } }

        // One value in several spellings.
        for line in seen.texts.compactMap({ spellingLine(of: $0, seen: seen) }).prefix(2) { lines.append(line) }

        // A number that is a code for "no answer" beside a small scale.
        lines += codeLines(seen: seen) { name in plan.all.firstIndex { $0.name == name }.flatMap { $0 < seen.fill.count ? seen.fill[$0] : nil } ?? seen.rows }

        // The last row holds the totals of the others.
        var matched = 0, compared = 0
        for number in seen.numbers {
            if let sum = number.sum, let last = number.last, last != 0 {
                compared += 1
                if abs(sum - 2 * last) <= 1e-6 * max(1, abs(sum)) { matched += 1 }
            }
        }
        let label = lastTexts.first
        let lastRow = isCSV && firstWhole && firstRows >= 4 && matched >= 2 && Double(matched) >= 0.8 * Double(compared)
        // Rows that are no data, anywhere. The same row is not said twice: one such row that is the last one is the last row's.
        let noData = marker(plan: plan, seen: seen)
        let same = lastRow && noData.map { found in seen.texts.contains { $0.name == found.column && $0.last.map(found.values.contains) == true } } == true
        if lastRow, !(same && (noData?.rows ?? 0) > 1) {
            lines.append("The LAST row is not data: it holds the totals of the rows above it" + (label.map { " (\(AskSQL.identifier($0.name)) = '\($0.value)')" } ?? "")
                + ". Counted or summed with the others it gives one thing too many and every sum twice" + (label.map { ": leave it out with WHERE \(AskSQL.identifier($0.name)) <> '\($0.value.replacingOccurrences(of: "'", with: "''", options: .literal))'." } ?? ": leave it out."))
        }
        if let noData, !(same && noData.rows == 1) { lines.append(line(noData, seen: seen)) }

        // A number that is a time counted since 1970.
        for time in seen.times {
            let name = time.name
            if let low = time.low, let high = time.high, let unit = AskResultCheck.epochUnit(of: [low, high]), let first = Double(low), let last = Double(high) {
                lines.append("\(AskSQL.identifier(name)) is a time counted in \(unit.rawValue) since 1970 (\(AskResultCheck.time(first, unit)) to \(AskResultCheck.time(last, unit)) UTC): "
                    + "\(unit.timestamp(AskSQL.identifier(name))) gives the timestamp. Do not convert it in your head.")
            }
        }

        // Every row several times.
        if whole, all >= 6, plan.columns >= 2, different * 2 <= all {
            lines.append("The file repeats its rows: \(count(all)) rows, only \(count(different)) different ones (the others are exact copies). "
                + "To count or sum things, take each row once: FROM (SELECT DISTINCT * FROM \(source)).")
        } else if said.contains(.copies), whole, all >= 6, plan.columns >= 2, seen.different < seen.rows, let id = identifier(plan: plan, seen: seen) {
            // Some rows twice (an export appended twice in part). Only with a column that tells the different rows apart:
            // two equal rows of a log without one may both be real.
            lines.append("\(count(all - different)) of \(count(all)) rows are exact copies of another row (the same \(AskSQL.identifier(id)) and everything else): "
                + "to count or sum, take each once: FROM (SELECT DISTINCT * FROM \(source)).")
        }

        // A column for each month.
        if let series = sideBySide(columns) {
            let names = series.names
            let shown = names.count <= 4 ? names.joined(separator: ", ") : "\(names[0]), \(names[1]), … \(names[names.count - 1])"
            lines.append("The columns \(shown) are \(names.count) \(series.word)s side by side, one value each. To compare or rank the \(series.word)s, make them rows: "
                + "FROM (UNPIVOT (FROM \(source)) ON \(names.map(quoted).joined(separator: ", ")) INTO NAME \(quoted(series.word)) VALUE \"value\"), then GROUP BY \(quoted(series.word)).")
        }
        return lines
    }
}

public extension AskTools {
    /// The quirks of one file, as lines for the "Files" block; nothing when the look takes longer than `factSeconds`.
    /// `one` is the file, `source` what the model reads for the same columns: the file again, or the pattern of the files
    /// like it. Such a series is looked at as the model reads it (a row that ends every file is in every file), and by
    /// its first file alone when the series cannot be read in half the time.
    /// - Parameter decimalCommas: the columns that the first rows read as numbers with a decimal comma.
    /// - Returns: the lines, and the columns whose notation they have said (the older hint leaves those alone).
    func quirkLines(of one: String, source: String, columns: [AskQuirks.Column], isCSV: Bool, decimalCommas: Set<String> = []) async -> (lines: [String], owned: Set<String>) {
        guard let session, !columns.isEmpty else { return ([], []) }
        let plan = AskQuirks.plan(columns)
        let start = Date(), seconds = min(policy.timeBudget, factSeconds)
        func rows(_ sql: String, within share: Double = 1, atMost count: Int) async -> (names: [String], rows: [[String?]])? {
            var small = policy
            small.timeBudget = (seconds - Date().timeIntervalSince(start)) * share
            guard small.timeBudget > 0.05, case .result(let handle) = await session.preview(sql, policy: small) else { return nil }
            defer { handle.dispose() }
            guard let page = try? await handle.page(offset: 0, count: count), page.rowCount >= 1 else { return nil }
            return (handle.columns.map(\.name), (0..<page.rowCount).map { row in handle.columns.indices.map { page.text(row: row, column: $0) } })
        }
        var series = source != one
        var first = series ? await rows(AskQuirks.statement(source: source, plan: plan, series: true), within: 0.5, atMost: 1) : nil
        if first == nil {
            series = false
            first = await rows(AskQuirks.statement(source: one, plan: plan), atMost: 1)
        }
        guard let first else { return ([], []) }
        var cells: [String: String] = [:]
        for (name, cell) in zip(first.names, first.rows[0]) { cells[name] = cell }
        guard var seen = AskQuirks.seen(plan: plan, cells: cells) else { return ([], []) }
        if let more = AskQuirks.details(source: series ? source : one, plan: plan, seen: seen, series: series), let found = await rows(more, atMost: 400) { AskQuirks.add(found.rows, to: &seen) }
        return (AskQuirks.lines(columns: columns, plan: plan, seen: seen, source: source, isCSV: isCSV, decimalCommas: decimalCommas), AskQuirks.owned(seen: seen, decimalCommas: decimalCommas))
    }
}
