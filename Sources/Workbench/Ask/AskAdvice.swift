// What the app adds to an error of DuckDB's before the model reads it: the one thing to change, for the kinds of
// mistake a 9B model does not get out of by itself. It writes the statement again with the same mistake, or a
// variation of it, until its steps are used up (an evaluation run, the turns that stopped without an answer: a column
// "Amount (EUR)" written without quotes six times in a row, a field asked of a list of structs five times, UNNEST
// after the FROM clause four times, a cast of '116.560,95' three times). The words come only with such an error, so
// they cost nothing in the prompt, and they name the person's own columns where the app knows them.
import Foundation

public enum AskAdvice {
    /// A column of what the statement reads, as DESCRIBE gives it.
    public struct Column: Equatable, Sendable {
        public var name: String
        public var type: String
        public init(name: String, type: String) { self.name = name; self.type = type }
    }

    /// Errors for which the columns of the statement's sources are worth a DESCRIBE.
    public static func wantsColumns(_ error: String) -> Bool {
        ["Parser Error", "Catalog Error", "Binder Error"].contains { error.hasPrefix($0) }
    }

    /// Names with a space or a sign in them that the statement has without double quotes around them.
    static func unquoted(_ names: [String], in sql: String) -> [String] {
        names.filter { name in
            guard name.count >= 3, name.contains(where: { !$0.isLetter && !$0.isNumber && $0 != "_" }) else { return false }
            var search = sql.startIndex..<sql.endIndex
            while let found = sql.range(of: name, range: search) {
                let before = found.lowerBound == sql.startIndex ? nil : sql[sql.index(before: found.lowerBound)]
                if before != "\"", before != "'" { return true }
                search = found.upperBound..<sql.endIndex
            }
            return false
        }
    }

    /// The field names of a STRUCT type as DuckDB writes it (`STRUCT(a BIGINT, "b c" VARCHAR, d STRUCT(e INTEGER))[]`: a, b c, d).
    static func fields(ofStruct type: String) -> [String] {
        guard type.uppercased().hasPrefix("STRUCT(") else { return [] }
        var parts: [String] = [], current = ""
        var depth = 1, quoted = false
        for character in type.dropFirst(7) {
            if character == "\"" { quoted.toggle() }
            if !quoted {
                if character == "(" { depth += 1 }
                if character == ")" { depth -= 1; if depth == 0 { break } }
                if character == ",", depth == 1 { parts.append(current); current = ""; continue }
            }
            current.append(character)
        }
        parts.append(current)
        return parts.compactMap { part in
            let text = part.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("\"") { return text.dropFirst().split(separator: "\"", omittingEmptySubsequences: false).first.map(String.init) }
            return text.split(separator: " ").first.map(String.init)
        }.filter { !$0.isEmpty }
    }

    static func isList(_ type: String) -> Bool { type.hasSuffix("]") }

    private static func captures(_ pattern: String, in text: String) -> [String]? {
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let found = expression.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) else { return nil }
        return (1..<found.numberOfRanges).map { found.range(at: $0).location == NSNotFound ? "" : (text as NSString).substring(with: found.range(at: $0)) }
    }

    private static func matches(_ text: String, _ pattern: String) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }

    /// The words to put under DuckDB's error; `nil` when there is nothing to add.
    /// - Parameters:
    ///   - error: DuckDB's message as the model gets it (its first line is what counts).
    ///   - sql: the model's statement.
    ///   - columns: the columns of the files and tables the statement reads, when the app looked them up.
    ///   - files: the files behind the views the statement names (`AskFileViews`): their paths, for the reader with options.
    public static func words(error: String, sql: String, columns: [Column] = [], files: [String] = []) -> String? {
        var advice: [String] = []
        let lines = error.split(separator: "\n").map(String.init)
        let first = lines.first ?? error
        let wholeMessage = lines.prefix(3).joined(separator: " ")

        if wantsColumns(first) {
            let names = unquoted(columns.map(\.name), in: sql)
            if !names.isEmpty {
                advice.append("A name with a space or a sign in it must stand in double quotes: " + names.prefix(4).map { "\"\($0)\"" }.joined(separator: ", ") + ".")
            }
        }
        if let found = captures("Referenced column \"([^\"]+)\" not found", in: first) {
            let wanted = found[0].lowercased()
            if let owner = columns.first(where: { column in fields(ofStruct: column.type).contains { $0.lowercased() == wanted } }) {
                let column = AskSQL.identifier(owner.name)
                advice.append(isList(owner.type)
                    ? "\(found[0]) is not a column of its own: it is a field of the structs in the list \(column). One row per element: SELECT e.\(found[0]) FROM (SELECT unnest(\(column)) AS e FROM <the same source>)."
                    : "\(found[0]) is not a column of its own: it is a field inside the column \(column). Write \(column).\(found[0]).")
            }
        }
        if let found = captures("Cannot extract field '([^']+)' from expression \"([^\"]+)\"", in: first) {
            let column = columns.first { $0.name.lowercased() == found[1].lowercased() }
            if column.map({ isList($0.type) }) ?? true {
                advice.append("\(found[1]) is a LIST of structs\(column == nil ? " (when its type ends in [])" : ""): a field cannot be taken from the list itself. "
                    + "Make one row per element first, then group or sum outside: SELECT e.\(found[0]), ... FROM (SELECT unnest(\(found[1])) AS e FROM <the same source>) GROUP BY ALL.")
            }
        }
        if first.hasPrefix("Parser Error"), sql.range(of: "unnest", options: .caseInsensitive) != nil {
            advice.append("unnest is written in the SELECT list and gives one row per element: SELECT id, unnest(list_column) AS element FROM <source>. "
                + "To count or group the elements, put that in a subquery: SELECT element, count(*) FROM (SELECT unnest(list_column) AS element FROM <source>) GROUP BY ALL.")
        }
        let column = captures("source column (.+?)\\s*(LINE \\d+:.*)?$", in: wholeMessage).map { AskSQL.identifier($0[0].trimmingCharacters(in: .whitespaces)) } ?? "<column>"
        if let found = captures("Could not convert string '([^']*)' to ([A-Za-z0-9_]+)", in: first) {
            let value = found[0], type = found[1].uppercased()
            if matches(value, "^-?\\d{1,3}(\\.\\d{3})+,\\d+$|^-?\\d+,\\d+$") {
                let thousands = value.contains(".")
                var text = "'\(value)' is a number written with a decimal comma\(thousands ? " and points between the thousands" : ""). As a number: "
                    + (thousands ? "replace(replace(\(column), '.', ''), ',', '.')::DOUBLE" : "replace(\(column), ',', '.')::DOUBLE") + "."
                if let path = (AskListingHint.paths(in: sql) + files).first(where: { $0.lowercased().contains(".csv") }) {
                    text += " Or read the file so that the column comes as a number: read_csv('\(path)', decimal_separator = ','\(thousands ? ", thousands = '.'" : ""))."
                }
                advice.append(text)
            } else if matches(value, "^\\d{1,2}\\.\\d{1,2}\\.\\d{4}$") {
                advice.append("'\(value)' is a date written day.month.year: strptime(\(column), '%d.%m.%Y')::DATE.")
            } else {
                advice.append("TRY_CAST(\(column) AS \(type)) gives NULL for the values that do not convert, instead of an error" + (value.isEmpty ? " (here: empty text)" : "") + ".")
            }
        }
        if let found = captures("invalid date field format: \"([^\"]*)\"", in: first) {
            let value = found[0]
            if matches(value, "^\\d{1,2}\\.\\d{1,2}\\.\\d{4}$") {
                advice.append("\"\(value)\" is a date written day.month.year: strptime(\(column), '%d.%m.%Y')::DATE.")
            } else if matches(value, "^\\d{1,2}/\\d{1,2}/\\d{4}$") {
                advice.append("\"\(value)\" is a date written with slashes: try_strptime(\(column), '%m/%d/%Y')::DATE when the month comes first, '%d/%m/%Y' when the day does "
                    + "(look at a few values: a first number above 12 is a day). try_strptime gives NULL for values that do not parse, such as empty text.")
            } else {
                advice.append("TRY_CAST(\(column) AS DATE) gives NULL for the values that are no date, instead of an error.")
            }
        }
        if let found = captures("Could not parse string \"([^\"]*)\" according to format specifier", in: first) {
            advice.append("Use try_strptime with the same arguments: it gives NULL for the values that do not parse (here: \(found[0].isEmpty ? "empty text" : "\"" + found[0] + "\"")), instead of an error.")
        }
        // DuckDB 2.0.1 moves a TRY_CAST of a CSV column into the reading of the file when the column is used nowhere else
        // (SELECT title, TRY_CAST(runtime AS DOUBLE) AS m FROM 'f.tsv' ORDER BY m), where it is a plain cast and fails on the
        // first value that is no number; its message then speaks of auto-detection. The reader's nullstr is what helps.
        if let found = captures("Could not convert string \"([^\"]*)\" to '([A-Za-z0-9_]+)'", in: lines.prefix(4).joined(separator: " ")), error.contains("CSV Error on Line") {
            let path = (AskListingHint.paths(in: sql) + files).first ?? "<file>"
            advice.append("The file has \"\(found[0])\" where a value is missing, which is why the column is text. Read it so that this is NULL and the column is a number, with no cast at all: "
                + "read_csv('\(path)', nullstr = '\(found[0])').")
        }
        if let found = captures("Unimplemented type for cast \\(([A-Z0-9]+) -> (TIMESTAMP[A-Z_ ]*|DATE)\\)", in: first), found[0].contains("INT") || found[0] == "DOUBLE" {
            advice.append("A number is not cast to a time. When it counts from 1970: to_timestamp(\(column)) for seconds (10 digits), epoch_ms(\(column)) for milliseconds (13 digits), "
                + "make_timestamp(\(column)) for microseconds (16 digits); then ::DATE for the day.")
        }
        return advice.isEmpty ? nil : advice.joined(separator: "\n")
    }

    /// A cell cut to `limit` characters. A nested type keeps its end: `STRUCT(a BIGINT, b …)[]` is a LIST, and a model that
    /// sees `STRUCT(a BIGINT, b …` takes fields from it (an evaluation run: five failed statements on a list of items).
    public static func cut(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }
        let upper = text.prefix(8).uppercased()
        let nested = upper.hasPrefix("STRUCT(") || upper.hasPrefix("MAP(") || upper.hasPrefix("UNION(")
        if nested, text.hasSuffix("]"), let open = text.lastIndex(of: ")") {
            return String(text.prefix(limit)) + "…" + String(text[open...])
        }
        return String(text.prefix(limit)) + "…"
    }
}
