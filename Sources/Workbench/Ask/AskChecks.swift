// What the app says under a RESULT before the model answers from it: the few mistakes that a statement and its rows
// show by themselves, without knowing the question (evaluation, the turns with wrong logic sorted by
// kind). A statement that runs is believed by a 9B model whatever it returned: `track[0]` gave NULL seven times in a
// row (lists start at 1), the "longest movie" was '99' (a text column sorted by letters), a period was worked out in
// the head from 1740787201827 (milliseconds since 1970) and came out a day wrong, seats were SUM(venueid). Later: the
// oldest was '9/9/1981' (min() of dates kept as text, written month/day/year: ordered by letters).
// The words come only with such a result, so they cost nothing in the prompt. Kinds that are the model's reasoning
// (the wrong column, a filter left out, a count where a value was asked) are not guessed at here.
import Foundation

public enum AskResultCheck {
    public struct Column: Equatable, Sendable {
        public var name: String
        public var type: String
        public init(name: String, type: String) { self.name = name; self.type = type }
    }

    /// The statement without what stands in its string literals, in lower case: what is matched is code, not a value.
    static func code(of sql: String) -> String {
        var out = "", quoted = false
        for character in sql {
            if character == "'" { quoted.toggle(); out.append("'"); continue }
            if !quoted { out.append(character) }
        }
        return out.lowercased()
    }

    private static func matches(_ pattern: String, in text: String) -> [[String]] {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        let whole = text as NSString
        return expression.matches(in: text, range: NSRange(location: 0, length: whole.length)).map { found in
            (0..<found.numberOfRanges).map { found.range(at: $0).location == NSNotFound ? "" : whole.substring(with: found.range(at: $0)) }
        }
    }

    static func isNumber(_ text: String) -> Bool { text.range(of: "^-?\\d+(\\.\\d+)?$", options: .regularExpression) != nil }
    static func isText(_ type: String) -> Bool { type.uppercased().hasPrefix("VARCHAR") }
    static func isWholeNumberType(_ type: String) -> Bool {
        let upper = type.uppercased()
        return ["BIGINT", "INTEGER", "UBIGINT", "UINTEGER", "HUGEINT", "UHUGEINT", "INT64", "INT32", "DOUBLE"].contains(upper) || upper.hasPrefix("DECIMAL")
    }

    /// A name as written in a statement (`t.col`, `"Col"`), as the column's own name in lower case.
    static func plainName(_ written: String) -> String {
        var name = written.trimmingCharacters(in: .whitespaces)
        if let dot = name.lastIndex(of: "."), !name.hasPrefix("\"") { name = String(name[name.index(after: dot)...]) }
        return name.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).lowercased()
    }

    // MARK: a time counted since 1970

    public enum EpochUnit: String, Sendable {
        case seconds, milliseconds, microseconds, nanoseconds
        var perSecond: Double { switch self { case .seconds: return 1; case .milliseconds: return 1e3; case .microseconds: return 1e6; case .nanoseconds: return 1e9 } }
        /// The function that makes a timestamp of the number.
        func timestamp(_ column: String) -> String {
            switch self {
            case .seconds: return "to_timestamp(\(column))"
            case .milliseconds: return "epoch_ms(\(column))"
            case .microseconds: return "make_timestamp(\(column))"
            case .nanoseconds: return "make_timestamp_ns(\(column))"
            }
        }
    }

    /// Names that say "a time": ts, time, timestamp, date, epoch, created_at, ts_ms, min_ts ...
    static func namesATime(_ name: String) -> Bool {
        let low = name.lowercased()
        if low.range(of: "time|epoch|stamp|date", options: .regularExpression) != nil { return true }
        let words = low.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        return words.contains { ["ts", "at", "ms", "millis", "micros", "nanos", "created", "updated", "modified", "seen", "when", "started", "ended", "start", "end"].contains($0) }
    }

    /// The unit in which a number is a time between 1990 and 2100; `nil` when it is none. (The four ranges do not overlap.)
    public static func epochUnit(of value: Double) -> EpochUnit? {
        for unit in [EpochUnit.seconds, .milliseconds, .microseconds, .nanoseconds] where value >= 631_152_000 * unit.perSecond && value <= 4_102_444_800 * unit.perSecond { return unit }
        return nil
    }

    /// The unit all of the values share.
    static func epochUnit(of values: [String]) -> EpochUnit? {
        let numbers = values.compactMap(Double.init)
        guard !numbers.isEmpty, numbers.count == values.count, let unit = epochUnit(of: numbers[0]), numbers.allSatisfy({ epochUnit(of: $0) == unit }) else { return nil }
        return unit
    }

    /// "2025-03-01 00:00:01" (UTC) for a number in a unit; the day alone when `dayOnly`.
    public static func time(_ value: Double, _ unit: EpochUnit, dayOnly: Bool = false) -> String {
        let seconds = Int((value / unit.perSecond).rounded(.down))
        var days = seconds / 86_400
        var rest = seconds % 86_400
        if rest < 0 { rest += 86_400; days -= 1 }
        // (Days to a date of the Gregorian calendar, without a formatter: the same on every platform.)
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        let year = yoe + era * 400 + (month <= 2 ? 1 : 0)
        let date = String(format: "%04d-%02d-%02d", year, month, day)
        return dayOnly ? date : date + String(format: " %02d:%02d:%02d", rest / 3_600, rest % 3_600 / 60, rest % 60)
    }

    static func epochWords(column: String, values: [String], unit: EpochUnit) -> String {
        let numbers = values.compactMap(Double.init)
        let low = numbers.min() ?? 0, high = numbers.max() ?? 0
        let example = low == high ? "\(values[0]) is \(time(low, unit)) UTC" : "\(time(low, unit)) to \(time(high, unit)) UTC here"
        return "\(column) is a time counted in \(unit.rawValue) since 1970 (\(example)). Do not convert it in your head: \(unit.timestamp(AskSQL.identifier(column))) gives the timestamp."
    }

    // MARK: dates kept as text

    /// The notations of dates, in words, by the format that reads them.
    static let dateWords: [String: String] = ["%Y-%m-%d": "year-month-day", "%Y/%m/%d": "year/month/day", "%d.%m.%Y": "day.month.year", "%d/%m/%Y": "day/month/year", "%m/%d/%Y": "month/day/year",
                                              "%d-%m-%Y": "day-month-year", "%m-%d-%Y": "month-day-year", "%d-%b-%y": "day-Mon-yy", "%d-%b-%Y": "day-Mon-year", "%d %b %Y": "day Mon year"]

    /// The format of values that are all dates in one notation that is NOT year first (9/9/1981, 02.01.2025, 5-Mar-81):
    /// as text such dates are ordered by letters. `other`: the format to take when the day comes first after all (numbers
    /// with / between them that are all 12 or less do not say). `nil` for anything else; year-first text orders rightly.
    static func dateNotation(of values: [String]) -> (format: String, other: String?)? {
        guard !values.isEmpty else { return nil }
        func all(_ pattern: String) -> Bool { values.allSatisfy { $0.range(of: "^" + pattern + "$", options: .regularExpression) != nil } }
        if all("\\d{1,2}\\.\\d{1,2}\\.\\d{4}") { return ("%d.%m.%Y", nil) }
        if all("\\d{1,2}-[A-Za-z]{3}-\\d{2}") { return ("%d-%b-%y", nil) }
        if all("\\d{1,2}-[A-Za-z]{3}-\\d{4}") { return ("%d-%b-%Y", nil) }
        if all("\\d{1,2} [A-Za-z]{3} \\d{4}") { return ("%d %b %Y", nil) }
        for mark in ["/", "-"] where all("\\d{1,2}\(mark)\\d{1,2}\(mark)\\d{4}") {
            let parts = values.map { $0.split(separator: Character(mark)).compactMap { Int($0) } }
            let dayFirst = "%d\(mark)%m\(mark)%Y", monthFirst = "%m\(mark)%d\(mark)%Y"
            if parts.contains(where: { $0[0] > 12 }) { return parts.contains { $0[1] > 12 } ? nil : (dayFirst, nil) }
            if parts.contains(where: { $0[1] > 12 }) { return (monthFirst, nil) }
            return mark == "/" ? (monthFirst, dayFirst) : (dayFirst, monthFirst)
        }
        return nil
    }

    // MARK: the checks

    static let notIdentifiers: Set<String> = ["paid", "unpaid", "prepaid", "bid", "valid", "invalid", "void", "liquid", "rapid", "solid", "fluid", "grid", "humid", "android", "acid", "arid", "mid", "aid"]

    /// A column name that is an identifier: id, user_id, userId, venueID, venueid, l_orderkey, ss_store_sk.
    static func namesAnIdentifier(_ written: String) -> Bool {
        let name = plainName(written)
        let original = written.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        if name == "id" || name.hasSuffix("_id") || name.hasSuffix("_sk") || name.hasSuffix("_key") { return true }
        if original.range(of: "[a-z](Id|ID)$", options: .regularExpression) != nil { return true }
        if name.count >= 5, name.hasSuffix("key"), name != "monkey", name != "turkey" { return true }
        if name.count >= 5, name.hasSuffix("id"), !notIdentifiers.contains(name), !notIdentifiers.contains(where: { name.hasSuffix("_" + $0) }) { return true }
        return false
    }

    /// Whether the statement's code has this name as a word of its own (a column or an alias it wrote).
    static func names(_ code: String, _ name: String) -> Bool {
        code.range(of: "(?<![A-Za-z0-9_])" + NSRegularExpression.escapedPattern(for: name) + "(?![A-Za-z0-9_])", options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The notes for a result, each with a key by which it is said once in a turn.
    /// - Parameters:
    ///   - sql: the statement that ran.
    ///   - columns: the result's columns.
    ///   - rows: the rows the model is shown (`nil`: NULL).
    ///   - isSummary: the rows are those of a SUMMARIZE (one a column, with column_name, column_type, min, max).
    public static func notes(sql: String, columns: [Column], rows: [[String?]], isSummary: Bool = false) -> [(key: String, text: String)] {
        var notes: [(key: String, text: String)] = []
        let code = code(of: sql)
        func values(of index: Int) -> [String] { rows.compactMap { index < $0.count ? $0[index] : nil } }
        func index(of name: String) -> Int? { columns.firstIndex { $0.name.lowercased() == name } }

        // Lists start at 1.
        if code.range(of: "\\[\\s*0\\s*\\]", options: .regularExpression) != nil, rows.isEmpty || rows.contains(where: { $0.contains { $0 == nil } }) {
            notes.append(("index0", "Lists start at 1 in DuckDB: [0] is before the first element and gives NULL. The first element is [1], the last [-1]; len(list) is how many there are."))
        }

        if isSummary {
            // A SUMMARIZE: a number column whose minimum and maximum are times counted since 1970.
            if let name = index(of: "column_name"), let type = index(of: "column_type"), let low = index(of: "min"), let high = index(of: "max") {
                for row in rows {
                    guard let column = row[name], let kind = row[type], let first = row[low], let last = row[high], isWholeNumberType(kind), namesATime(column),
                          let unit = epochUnit(of: [first, last]) else { continue }
                    notes.append(("epoch:" + column.lowercased(), epochWords(column: column, values: [first, last], unit: unit)))
                }
            }
            return notes
        }

        // Text that holds numbers, ordered: by letters. Only where the order decides what is shown (a LIMIT: "the longest", "the top
        // five"): under a listing that was merely sorted, the note sent the model sorting it again and again (an evaluation run: a
        // folder's year= and month= parts, six statements and no answer).
        let limited = code.range(of: "\\blimit\\s+\\d+", options: .regularExpression) != nil
        for found in limited ? matches("order\\s+by\\s+(.+?)(?=\\blimit\\b|\\boffset\\b|\\)|$)", in: code) : [] {
            for item in found[1].split(separator: ",") {
                let written = item.replacingOccurrences(of: "\\s+(asc|desc)\\b|\\s+nulls\\s+(first|last)\\b", with: "", options: .regularExpression)
                let name = plainName(written)
                guard let at = index(of: name), isText(columns[at].type) else { continue }
                let shown = values(of: at)
                let column = AskSQL.identifier(columns[at].name)
                // Text that holds dates not written year first, ordered: by letters too.
                if AskQuirks.said.contains(.dates), let written = dateNotation(of: shown) {
                    notes.append(("textdate:" + name, "\(columns[at].name) is TEXT that holds dates written \(dateWords[written.format] ?? written.format): as text they are ordered by letters, not by date, so this is not the earliest or the latest. "
                        + "As dates: ORDER BY try_strptime(\(column), '\(written.format)')" + (written.other.map { " ('\($0)' if the day comes first)" } ?? "") + " (NULL for what is no date: add NULLS LAST)."))
                    continue
                }
                guard shown.count >= 2, shown.allSatisfy(isNumber) else { continue }
                notes.append(("textorder:" + name, "\(columns[at].name) is TEXT that holds numbers: ORDER BY sorts it by letters ('99' comes after '320'), so this is not the largest or the smallest number. "
                    + "As numbers: ORDER BY TRY_CAST(\(column) AS DOUBLE) (NULL for what is no number: add NULLS LAST)."))
            }
        }
        // max() or min() of text that holds numbers.
        for found in matches("\\b(max|min)\\s*\\(\\s*([a-z_][\\w.]*|\"[^\"]+\")\\s*\\)(?:\\s+as\\s+([a-z_]\\w*|\"[^\"]+\"))?", in: code) {
            let argument = plainName(found[2])
            let shownAs = found[3].isEmpty ? "\(found[1])(\(argument))" : plainName(found[3])
            guard let at = columns.firstIndex(where: { $0.name.lowercased() == shownAs || $0.name.lowercased() == "\(found[1])(\(found[2]))" }), isText(columns[at].type) else { continue }
            let shown = values(of: at)
            if AskQuirks.said.contains(.dates), let written = dateNotation(of: shown) {
                notes.append(("textdate:" + argument, "\(argument) is TEXT that holds dates written \(dateWords[written.format] ?? written.format): as text they are ordered by letters, not by date, so this is not the \(found[1] == "max" ? "latest" : "earliest") date. "
                    + "As dates: \(found[1])(try_strptime(\(argument), '\(written.format)'))::DATE" + (written.other.map { " ('\($0)' if the day comes first)" } ?? "") + "."))
                continue
            }
            guard !shown.isEmpty, shown.allSatisfy(isNumber) else { continue }
            notes.append(("textorder:" + argument, "\(argument) is TEXT that holds numbers: \(found[1])() of text goes by letters ('99' is above '320'), so this is not the \(found[1] == "max" ? "largest" : "smallest") number. "
                + "As numbers: \(found[1])(TRY_CAST(\(argument) AS DOUBLE))."))
        }

        // The sum or the average of identifiers.
        for found in matches("(?i)\\b(sum|avg)\\s*\\(\\s*([A-Za-z_][\\w.]*|\"[^\"]+\")\\s*\\)", in: sql) where namesAnIdentifier(found[2]) {
            let name = found[2].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            notes.append(("idsum:" + name.lowercased(), "\(name) is an identifier: \(found[1].lowercased() == "sum" ? "adding identifiers up" : "the average of identifiers") says nothing. "
                + "Take the column that holds the quantity the question asks for (a number kept as text is read with TRY_CAST(column AS DOUBLE))."))
        }

        // A number that is a time counted since 1970, shown raw. Only when the statement names the column: under a plain look
        // at some rows (FROM x LIMIT 5) the note stood in turns whose question was not about time (evaluation:
        // "average temperature per site", "is satisfaction different between men and women?"), and came back in the answer.
        for (at, column) in columns.enumerated() where isWholeNumberType(column.type) && namesATime(column.name) && names(code, column.name) {
            let shown = values(of: at)
            guard !shown.isEmpty, let unit = epochUnit(of: shown) else { continue }
            // (The name in the result may be an alias: the function is given for "the column".)
            notes.append(("epoch:" + column.name.lowercased(), epochWords(column: column.name, values: shown, unit: unit)))
        }
        return notes
    }
}
