// Which results a turn shows when the model did not say so itself.
//
// A model cites a result where it belongs (`{{result:r3}}`, AnswerMarkup): then exactly
// what it cites is shown, each at its place. One that cites nothing used to get the rows of
// its last query, and only those: an answer that said "here are all 5 join relationships,
// each showing 5 rows: 1. … 5. …" stood over one table, the fifth. Now, when the answer is a
// list and the queries that returned rows fit its items, each item gets its rows; when it
// speaks of several ("each", "all five", "both") without a list, they all follow it; and
// only otherwise is it the last query's rows alone, as before. A query that a later one
// replaced (the same statement with another LIMIT) is not shown twice.
import Assistant
import Foundation

public enum AskResults {
    /// More than this many are not laid out one under the other: the rest is in the query log.
    public static let most = 8

    /// A result that could be shown: a query that worked and returned rows.
    public struct Candidate: Equatable, Sendable {
        public var id: String
        public var sql: String
        public var rows: Int
        public init(id: String, sql: String, rows: Int = 2) {
            self.id = id
            self.sql = sql
            self.rows = rows
        }

        /// A look at the rows themselves: `FROM x LIMIT n`, `SELECT * FROM x LIMIT n`.
        var isSample: Bool {
            let text = sql.lowercased().replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            return text.range(of: "^(select \\* )?from .+ limit \\d+;?$", options: .regularExpression) != nil
        }
    }

    /// The statement without what does not make it another one: case, white space, its LIMIT.
    static func essence(_ sql: String) -> String {
        var text = sql.lowercased().replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: " limit \\d+( offset \\d+)?", with: "", options: .regularExpression)
        return text.trimmingCharacters(in: CharacterSet(charactersIn: " ;"))
    }

    /// Without the ones a later query replaced.
    public static func current(_ candidates: [Candidate]) -> [Candidate] {
        candidates.enumerated().filter { index, candidate in
            !candidates[(index + 1)...].contains { essence($0.sql) == essence(candidate.sql) }
        }.map(\.element)
    }

    /// Where the items of a list in the answer end: the index of the last line of each ("1. …", "- …", "* …", "• …").
    /// Only the items of the list's top level count: under numbered items, bullets belong to their item (a model
    /// that typed three rows as bullets under each of eight numbered files had 32 "items" for 8 results, and no
    /// result came to stand under its item); among bullets, the ones that are indented least.
    static func itemEnds(_ lines: [String]) -> [Int] {
        var items: [(index: Int, indent: Int, numbered: Bool)] = []
        for (index, line) in lines.enumerated() {
            guard line.range(of: "^\\s{0,6}(\\d{1,2}[.)]|[-*•])\\s+\\S", options: .regularExpression) != nil else { continue }
            let indent = line.prefix { $0 == " " || $0 == "\t" }.count
            let numbered = line.range(of: "^\\s*\\d", options: .regularExpression) != nil
            items.append((index, indent, numbered))
        }
        let anyNumbered = items.contains { $0.numbered }
        let level = items.filter { $0.numbered == anyNumbered }.map(\.indent).min() ?? 0
        let top = Set(items.filter { $0.numbered == anyNumbered && $0.indent <= level }.map(\.index))
        var ends: [Int] = []
        var open = false
        for (index, line) in lines.enumerated() {
            let isBlank = line.trimmingCharacters(in: .whitespaces).isEmpty
            if top.contains(index) {
                if open { ends[ends.count - 1] = index - 1 }
                ends.append(index)
                open = true
            } else if isBlank {
                // (A blank line ends a bullet's item; a numbered item goes on to the next number, with its bullets and rows.)
                if !anyNumbered { open = false }
                else if let next = lines[(index + 1)...].first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
                        next.range(of: "^(\\s+\\S|\\s*([-*•|]|\\d{1,2}[.)])\\s*\\S|\\{\\{result:)", options: .regularExpression) == nil {
                    open = false       // prose after the list
                }
            } else if open {
                ends[ends.count - 1] = index       // a line that continues the item
            }
        }
        // (An item that ended at a blank line ends before it.)
        return ends.map { end in
            var end = end
            while end > 0, lines[end].trimmingCharacters(in: .whitespaces).isEmpty { end -= 1 }
            return end
        }
    }

    // MARK: rows that the model typed

    /// A result as the model read it (`AskStep.seen`): its rows as text, to recognise them in an answer.
    public struct Known: Equatable, Sendable {
        public var id: String
        public var columns: [String]
        public var rows: [[String]]
        /// Its rows can be shown (they are still held): a marker for it puts the table there.
        public var canBeShown: Bool

        /// From what the tool answered: "Result r3: 3 rows.\nid (BIGINT) | name (VARCHAR)\n1 | a\n…".
        public init?(id: String, seen: String, canBeShown: Bool) {
            let lines = seen.components(separatedBy: "\n")
            // (A result without rows has none to recognise; what stands under its columns is the app's hint about the listing.)
            guard lines.count >= 3, lines[0].hasPrefix("Result "), !lines[0].hasSuffix(": 0 rows.") else { return nil }
            self.id = id
            self.canBeShown = canBeShown
            columns = lines[1].components(separatedBy: " | ").map { $0.replacingOccurrences(of: " \\([^()]*(\\([^()]*\\))?[^()]*\\)$", with: "", options: .regularExpression) }
            // (What `plot` says of the chart it drew, and a note of the app's about the result, stand under the rows and are none of them.)
            rows = lines.dropFirst(2).prefix { !$0.hasPrefix("…") && !AskTools.isChartLine($0) && !AskTools.isNoteLine($0) }.map { $0.components(separatedBy: " | ").map(AskResults.plain) }
            if rows.isEmpty { return nil }
        }
    }

    static func plain(_ cell: String) -> String {
        cell.trimmingCharacters(in: CharacterSet(charactersIn: " \t`*_\"")).lowercased()
    }

    /// The cells of a line that could be a typed row: "• 1 | 1 | 7922-1", "| 1 | 1 | 7922-1 |", "1, 1, 7922-1" is not one.
    static func cells(of line: String) -> [String]? {
        var text = line.trimmingCharacters(in: .whitespaces)
        if let bullet = text.range(of: "^([-*•–]|\\d{1,3}[.)])\\s+", options: .regularExpression) { text.removeSubrange(bullet) }
        // (A marker with a style, {{result:r3|chart}}, is no row.)
        guard text.contains("|"), !(text.hasPrefix("{{result:") && text.hasSuffix("}}")) else { return nil }
        if text.hasPrefix("|") { text.removeFirst() }
        if text.hasSuffix("|") { text.removeLast() }
        let cells = text.components(separatedBy: "|").map(plain)
        return cells.count >= 2 ? cells : nil
    }

    // MARK: a typed table that is a result

    /// Whether a cell the model typed says what the result's cell says (both as `plain` leaves them): the same text;
    /// a number written for a person ("1,234", "$47,469,855.57", "38.79" for 38.79139072847684, "12.3%" for 12.3 or
    /// 0.123, "38.79 mm"); nothing ("-", "n/a") for NULL; a date for its timestamp at midnight; a text cut with "…".
    static func says(_ typed: String, _ actual: String) -> Bool {
        if typed == actual { return true }
        let nothing: Set<String> = ["", "-", "–", "—", "null", "n/a", "na", "none"]
        if nothing.contains(typed) { return actual == "null" || actual.isEmpty }
        if actual == "null" || actual.isEmpty { return false }
        if let number = TypedTables.number(typed) {
            guard let value = Double(actual), value.isFinite else { return false }
            // (As many digits as were typed: rounded, or cut off.)
            func near(_ a: Double, _ b: Double, _ decimals: Int) -> Bool { abs(a - b) < pow(10, -Double(decimals)) * 0.999_999 + abs(b) * 1e-12 }
            if near(number.value, value, number.decimals) { return true }
            return number.isPercent && near(number.value, value * 100, number.decimals)
        }
        for mark in ["…", "..."] where typed.hasSuffix(mark) {
            let begun = typed.dropLast(mark.count).trimmingCharacters(in: .whitespaces)
            if begun.count >= 4, actual.hasPrefix(begun) { return true }
        }
        // "2024-01-05" for "2024-01-05 00:00:00".
        if typed.count == 10, actual.hasPrefix(typed), actual.dropFirst(10).range(of: "^[ t]00:00(:00(\\.0+)?)?$", options: .regularExpression) != nil { return true }
        return false
    }

    /// The result whose rows a typed table is, or `nil`: none, or it cannot be told safely.
    ///
    /// It is one when every typed row is a row of the result, each another one, under ONE assignment of the typed
    /// columns to columns of the result: so the columns may be fewer, in another order and under other names, the rows
    /// fewer and in another order, the values written for a person (`says`). A typed column that only numbers the rows
    /// (1, 2, 3) needs no column. Anything more (a column the model computed, a row of totals, rows of two results in
    /// one table, a value that is not the result's) and it is the model's own table, which stays as it was typed.
    /// Of several results that fit, the one with the fewest columns the table leaves out; among those the first.
    static func result(for table: TypedTable, among known: [Known]) -> Known? {
        var best: (result: Known, unused: Int)?
        for result in known {
            guard let used = columns(of: table, in: result) else { continue }
            let unused = result.columns.count - used
            if best == nil || unused < best!.unused { best = (result, unused) }
        }
        return best?.result
    }

    /// How many columns of the result the table's columns are assigned to; `nil` when its rows are not the result's.
    static func columns(of table: TypedTable, in result: Known) -> Int? {
        var rows = table.dataRows.map { $0.map(plain) }
        let width = result.columns.count
        let names = result.columns.map(plain)
        // (Without a rule, the first line may still be the names of the columns.)
        if table.header == nil, let first = rows.first, first.allSatisfy({ names.contains($0) }) { rows.removeFirst() }
        let count = rows.map(\.count).max() ?? 0
        guard !rows.isEmpty, count >= 1, rows.count <= result.rows.count, result.rows.allSatisfy({ $0.count == width }) else { return nil }
        rows = rows.map { $0 + Array(repeating: "", count: count - $0.count) }
        // A column that numbers the rows.
        let numbering = (0..<count).map { column in rows.enumerated().allSatisfy { index, row in row[column].trimmingCharacters(in: CharacterSet(charactersIn: "#.")) == String(index + 1) } }
        // Which columns of the result each typed column could be: every one of its cells is said by some cell of that column.
        var candidates: [[Int]] = []
        for column in 0..<count {
            let fits = (0..<width).filter { target in rows.allSatisfy { row in result.rows.contains { says(row[column], $0[target]) } } }
            if fits.isEmpty, !numbering[column] { return nil }
            // (The column of the same name first, then by position.)
            let named = table.header.flatMap { column < $0.count ? names.firstIndex(of: plain($0[column])) : nil }
            candidates.append(fits.sorted { ($0 == named ? 0 : 1, $0) < ($1 == named ? 0 : 1, $1) })
        }
        // One assignment under which every typed row is a row of the result, each another one.
        var assigned = Array(repeating: -1, count: count)
        var tries = 0
        func rowsFit() -> Bool {
            var taken: Set<Int> = []
            for row in rows {
                guard let match = result.rows.indices.first(where: { index in
                    !taken.contains(index) && (0..<count).allSatisfy { assigned[$0] < 0 || says(row[$0], result.rows[index][assigned[$0]]) }
                }) else { return false }
                taken.insert(match)
            }
            return true
        }
        func assign(_ column: Int) -> Bool {
            if column == count { tries += 1; return rowsFit() }
            for target in candidates[column] where !assigned.contains(target) {
                assigned[column] = target
                if assign(column + 1) { return true }
                if tries > 200 { break }
            }
            assigned[column] = -1
            // (A numbering column may stand for no column of the result.)
            return numbering[column] && tries <= 200 && assign(column + 1)
        }
        guard assign(0) else { return nil }
        let used = assigned.filter { $0 >= 0 }.count
        // Enough to tell by: two cells at least, and not numbers alone in a single typed row.
        guard used >= 1, used * rows.count >= 2 else { return nil }
        return used
    }

    /// The answer with the rows the model typed out of its results taken away and the result's table put in their place.
    ///
    /// A typed table (TypedTable.swift) that is a result's rows (`result(for:among:)`: also with its numbers rounded and
    /// its columns renamed) gives way to that result as a whole, header and rule and "..." included. Besides, as before,
    /// a line counts as a typed row when its cells, separated by "|" (with or without a bullet), are the first cells of
    /// a row the tool returned; the header of such a table and its "---" line go with the rows. A table that is no
    /// result's stays as it was typed, whole (the window draws it as a table of the model's own); what has a "|" and is
    /// no table and no row of a result stays prose. A result that cannot be shown any more (an earlier turn's whose rows
    /// are gone) leaves the lines as they are. At most `most` tables; a result is put in once.
    ///
    /// `streaming`: the answer is still arriving. Its last line is not looked at until it is complete, and it is left
    /// out when it goes on a table that has given way to a result.
    public static func withTablesForTypedRows(in answer: String, known: [Known], streaming: Bool = false) -> String {
        guard answer.contains("|"), !known.isEmpty else { return answer }
        var lines = TypedTables.lines(of: answer)
        let unjoined = lines.count != answer.components(separatedBy: "\n").count
        var arriving: String?
        if streaming, let last = lines.last, !last.isEmpty { arriving = lines.removeLast() }
        enum Mark { case none, row(String), header(String), rule }
        func mark(_ line: String) -> Mark {
            guard let cells = cells(of: line) else { return .none }
            if cells.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0 == "-" || $0 == ":" || $0 == " " } }) { return .rule }
            for result in known {
                if result.rows.contains(where: { $0.count >= cells.count && Array($0.prefix(cells.count)) == cells }) { return .row(result.id) }
            }
            for result in known where result.columns.count >= cells.count && Array(result.columns.prefix(cells.count)).map(plain) == cells { return .header(result.id) }
            return .none
        }
        var inCode = false
        var marks: [Mark] = lines.map { line in
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") { inCode.toggle(); return .none }
            return inCode ? .none : mark(line)
        }
        // The tables: one that is a result goes as a whole; one that is not stays whole, unless every line of it is a row of some result.
        var whole: [Int: (end: Int, id: String)] = [:]
        for found in TypedTables.find(in: lines) {
            if let result = result(for: found.table, among: known) {
                whole[found.lines.lowerBound] = (found.lines.upperBound, result.id)
            } else if found.lines.contains(where: { if case .none = marks[$0] { return true } else { return false } }) {
                for index in found.lines { marks[index] = .none }
            }
        }
        var out: [String] = []
        // (Cited with a style, {{result:r3|chart}}, is cited too: once the marker is whole.)
        var placed: Set<String> = Set(known.map(\.id).filter { id in
            answer.contains("{{result:\(id)}}") || (answer.range(of: "{{result:\(id)|").map { answer[$0.upperBound...].prefix { $0 != "\n" }.contains("}}") } ?? false)
        })
        var changed = false
        var index = 0
        var endsWithTable = false
        while index < lines.count {
            // A run: a table that is a result; or rows of one result, with the header and the rule of a table among them.
            var end = index
            var id: String?
            var rows = 0
            if let table = whole[index] {
                (end, id, rows) = (table.end, table.id, 1)
            } else {
                run: while end < lines.count, whole[end] == nil {
                    switch marks[end] {
                    case .row(let found):
                        if let id, id != found { break run }
                        id = found; rows += 1
                    case .header(let found):
                        if let id, id != found { break run }
                        id = found
                    case .rule: break
                    case .none: break run
                    }
                    end += 1
                }
            }
            guard rows > 0, let id, let result = known.first(where: { $0.id == id }), result.canBeShown, placed.contains(id) || placed.count < most else {
                // (A table that stays is passed over whole: its lines are not looked at one by one.)
                let stays = whole[index].map { $0.end } ?? index + 1
                out += lines[index..<stays]
                index = stays
                continue
            }
            if !placed.contains(id) {
                placed.insert(id)
                if out.last?.trimmingCharacters(in: .whitespaces).isEmpty == false { out.append("") }
                out += [AnswerMarkup.resultMarker(id), ""]
            }
            changed = true
            index = end
            endsWithTable = index == lines.count
        }
        // The line that is being written: not shown while it goes on a table that gave way (it begins with a bar or is its next row).
        // (A marker that is being written is no row: {{result:r3|chart}} under the table is held back as every marker is, AnswerText.pieces.)
        if let arriving, !(endsWithTable && arriving.contains("|") && !arriving.trimmingCharacters(in: .whitespaces).hasPrefix("{{")) { out.append(arriving) }
        return changed || unjoined ? out.joined(separator: "\n") : answer
    }

    static func speaksOfSeveral(_ answer: String) -> Bool {
        // (Of tables, files, results: "375,000 each" speaks of one.)
        answer.range(of: "\\b(each (of|table|file|one|showing)|both( tables| files| of them)?\\b|every (table|file)|all (\\d+|two|three|four|five|six|seven|eight|nine|ten|of the|the) (tables|files|results|views|relationships)|all of them)", options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The answer with the markers of the results to show put in; unchanged when it cites
    /// something already or there is nothing to show.
    public static func placed(in answer: String, candidates all: [Candidate], prefersSample: Bool = false) -> String {
        guard !answer.contains("{{result:") else { return answer }
        let candidates = current(all)
        guard let last = candidates.last else { return answer }
        // A model that names its results in plain words, "(r2)" or "[r2]", means them: the tables stand under the
        // lines that name them, and the names go. (Only tables: a single row is a number the sentence has said.)
        let named = try? NSRegularExpression(pattern: "\\s*[(\\[]\\s*(?:result\\s+)?(r\\d+)\\s*[)\\]]", options: [.caseInsensitive])
        if let named, named.firstMatch(in: answer, range: NSRange(location: 0, length: (answer as NSString).length)) != nil {
            var out: [String] = []
            var shown: Set<String> = []
            var inCode = false
            for line in answer.components(separatedBy: "\n") {
                if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") { inCode.toggle() }
                let text = line as NSString
                let ids = named.matches(in: line, range: NSRange(location: 0, length: text.length)).map { text.substring(with: $0.range(at: 1)).lowercased() }
                out.append(inCode ? line : named.stringByReplacingMatches(in: line, range: NSRange(location: 0, length: text.length), withTemplate: ""))
                for id in ids where !shown.contains(id) && shown.count < most {
                    guard let candidate = all.first(where: { $0.id == id }), candidate.rows > 1 else { continue }
                    shown.insert(id)
                    out += ["", AnswerMarkup.resultMarker(id), ""]
                }
            }
            if !shown.isEmpty { return out.joined(separator: "\n") }
        }
        func after(_ text: String, _ markers: [String]) -> String {
            text + (text.hasSuffix("\n") || text.isEmpty ? "" : "\n\n") + markers.joined(separator: "\n\n")
        }
        var lines = answer.components(separatedBy: "\n")
        let ends = itemEnds(lines)
        if candidates.count >= 2, ends.count >= 2, candidates.count >= ends.count {
            // One result an item, the last ones (what came before them was the looking around).
            let shown = Array(candidates.suffix(ends.count))
            let rest = max(0, ends.count - most)
            for (item, end) in ends.enumerated().reversed() where item < most {
                lines.insert(contentsOf: ["", AnswerMarkup.resultMarker(shown[item].id), ""], at: end + 1)
            }
            let text = lines.joined(separator: "\n")
            return rest == 0 ? text : text + "\n\nAnd \(rest) more \(rest == 1 ? "result is" : "results are") in the query log."
        }
        if candidates.count >= 2, speaksOfSeveral(answer) {
            let shown = candidates.suffix(most)
            let rest = candidates.count - shown.count
            let text = after(answer, shown.map { AnswerMarkup.resultMarker($0.id) })
            return rest == 0 ? text : text + "\n\nAnd \(rest) more \(rest == 1 ? "result is" : "results are") in the query log."
        }
        // What was dropped is shown as its rows, when the model looked at them, rather than as its last number.
        if prefersSample, let sample = candidates.last(where: \.isSample) { return after(answer, [AnswerMarkup.resultMarker(sample.id)]) }
        return after(answer, [AnswerMarkup.resultMarker(last.id)])
    }
}
