// Tables the model typed into its answer.
//
// The model is told to cite a result (`{{result:r3}}`) and not to type its rows; it types
// tables all the same: a markdown table with the result's numbers rounded and its columns
// renamed, a comparison put together from several results, a summary of its own. Typed
// text with bars in it used to be prose: the lines of a paragraph are joined, so a table
// came out as one run of "| a | b | |---|---| | 1 | 2 |".
//
// Here such text is found and taken apart; no views. What is a table:
//   - a line with bars, then a rule ("|---|---|"), then the lines with bars that follow;
//   - lines that begin and end with a bar (one is enough: a header that lost its rows);
//   - rows without bars around them, bulleted or not ("• 1 | 1 | 7922-1"): only several
//     of them with the same number of cells, so that "a | b" in a sentence stays a sentence.
// Not a table: anything inside a code fence, a line with "||" (SQL), a bar inside `code`.
// AskResults decides whether a table is a result's rows (then the result is shown in its
// place); AnswerText gives the others to the window as a table of their own.
import Foundation

public struct TypedTable: Equatable, Sendable {
    /// The cells as they were typed (with their emphasis and code marks), trimmed.
    public var header: [String]?
    public var rows: [[String]]

    public init(header: [String]?, rows: [[String]]) {
        self.header = header
        self.rows = rows
    }

    public var columnCount: Int { max(header?.count ?? 0, rows.map(\.count).max() ?? 0) }

    /// The rows without those that only say that more follow ("| ... | ... |").
    public var dataRows: [[String]] { rows.filter { !TypedTables.isEllipsis($0) } }
}

public enum TypedTables {
    public struct Found: Equatable, Sendable {
        /// The lines it stands on.
        public var lines: Range<Int>
        public var table: TypedTable
    }

    // MARK: lines

    /// A line taken apart at its bars, as written (with what stands before the first bar and after the last);
    /// `nil` when it has no bar outside code, or "||" (SQL). A bar inside `code` and one written "\|" divide nothing,
    /// and neither does the bar of a marker that says how a result is shown ({{result:r3|chart}}).
    static func parts(_ text: String, emptyCells: Bool = false) -> [String]? {
        var parts: [String] = []
        var cell = ""
        var inCode = false
        var inMarker = false
        var previous: Character?
        for character in text {
            if character == "`" { inCode.toggle() }
            if character == "{", previous == "{" { inMarker = true } else if character == "}", previous == "}" { inMarker = false }
            if character == "|", !inCode, !inMarker {
                if previous == "\\" {
                    cell.removeLast()
                    cell.append("|")
                } else {
                    if previous == "|", !emptyCells { return nil }
                    parts.append(cell)
                    cell = ""
                }
            } else {
                cell.append(character)
            }
            previous = character
        }
        guard !parts.isEmpty else { return nil }
        return parts + [cell]
    }

    /// The cells of a line that is divided by bars; `nil` when it is not (no bar outside
    /// code, or "||"). `barred`: it begins and ends with a bar, as a markdown table's lines do.
    /// `inTable`: the line follows a table's rule; there, between the bars of a row, "||" is a cell left empty.
    static func cells(_ line: String, inTable: Bool = false) -> (cells: [String], barred: Bool)? {
        let text = line.trimmingCharacters(in: .whitespaces)
        guard var parts = parts(text, emptyCells: inTable && text.hasPrefix("|") && text.hasSuffix("|") && !text.hasPrefix("||")) else { return nil }
        let barred = text.hasPrefix("|") && text.hasSuffix("|") && parts.count >= 3
        if text.hasPrefix("|") { parts.removeFirst() }
        if parts.last == "" { parts.removeLast() }           // what follows the bar the line ends with
        let cells = parts.map { $0.trimmingCharacters(in: .whitespaces) }
        return cells.isEmpty ? nil : (cells, barred)
    }

    static func isRule(_ cells: [String]) -> Bool {
        !cells.isEmpty && cells.allSatisfy { $0.range(of: "^:?-{2,}:?$", options: .regularExpression) != nil }
    }

    /// A row that only says that more follow.
    static func isEllipsis(_ cells: [String]) -> Bool {
        let marks: Set<String> = ["...", "…", "⋮", ""]
        return cells.contains { $0 == "..." || $0 == "…" || $0 == "⋮" } && cells.allSatisfy { marks.contains($0) }
    }

    /// The mark of a list item and what follows it.
    static func item(_ line: String) -> (kind: String, rest: String)? {
        guard let mark = line.range(of: "^\\s*([-*•–]|\\d{1,3}[.)])\\s+", options: .regularExpression) else { return nil }
        let text = line[mark].trimmingCharacters(in: .whitespaces)
        return (text.first?.isNumber == true ? "1" : text, String(line[mark.upperBound...]))
    }

    /// A table that arrived on one line ("| a | b | |---|---| | 1 | 2 | | 3 | 4 |", or its rule and rows after the
    /// header's line) as the lines it should have been; other lines as they are. So the prose of answers kept before
    /// tables were drawn reads, where the lines of a table had been joined, and so a model may write it.
    ///
    /// The rule gives the number of columns. After it every row is that many cells, and between two rows stands the
    /// empty cell of "| |"; a cell that was left empty looks the same, so the cells are counted off: a row, the cell
    /// between, a row. A row that was written with one empty cell too many, or one cell short, is taken as that when
    /// the cells do not come out otherwise. Bars inside `code` divide nothing.
    static func unjoined(_ line: String) -> [String] {
        guard line.contains("-"), let split = parts(line.trimmingCharacters(in: .whitespaces)) else { return [line] }
        let parts = split.map { $0.trimmingCharacters(in: .whitespaces) }
        func isDashes(_ cell: String) -> Bool { cell.range(of: "^:?-{3,}:?$", options: .regularExpression) != nil }
        guard let start = parts.firstIndex(where: isDashes) else { return [line] }
        var end = start
        while end < parts.count, isDashes(parts[end]) { end += 1 }
        let count = end - start
        var before = Array(parts[..<start]), after = Array(parts[end...])
        guard count >= 2, !(before.allSatisfy(\.isEmpty) && after.allSatisfy(\.isEmpty)) else { return [line] }
        // (A rule that was joined onto a row has the empty cell of "| |" on that side. Dashes with a value right beside them
        // are cells of a row: taken for a rule, the values moved into other columns.)
        guard before.allSatisfy(\.isEmpty) || before.last == "", after.allSatisfy(\.isEmpty) || after.first == "" else { return [line] }
        func written(_ cells: [String]) -> String { "| " + cells.joined(separator: " | ") + " |" }
        var out: [String] = []
        // The header before the rule: its cells, after the bar the line begins with.
        if before.last == "" { before.removeLast() }
        if before.first == "" { before.removeFirst() }
        if !before.isEmpty {
            guard before.count == count else { return [line] }
            out.append(written(before))
        }
        out.append(written(Array(parts[start..<end])))
        // The rows after it.
        if after.first == "" { after.removeFirst() }
        if after.last == "" { after.removeLast() }
        guard let rows = counted(after, count) else { return [line] }
        return out + rows.map(written)
    }

    /// The cells of rows that were joined, counted off into rows of `count` cells with one empty cell between two rows;
    /// `nil` when they do not come out. A row as wide as the rule first; then one with an empty cell too many at its
    /// end; then one that is a cell short.
    static func counted(_ cells: [String], _ count: Int) -> [[String]]? {
        var dead: Set<Int> = []
        func rows(from index: Int) -> [[String]]? {
            if index >= cells.count { return [] }
            if dead.contains(index) { return nil }
            for width in [count, count + 1, count - 1] where width >= 1 && index + width <= cells.count {
                let row = Array(cells[index..<(index + width)])
                if width > count, row.last != "" { continue }
                let next = index + width
                // (After a row: the end, or the empty cell between two rows.)
                guard next == cells.count || cells[next] == "" else { continue }
                if let rest = rows(from: next == cells.count ? next : next + 1) { return [Array(row.prefix(count))] + rest }
            }
            dead.insert(index)
            return nil
        }
        return cells.isEmpty ? [] : rows(from: 0)
    }

    /// The code of a fence that begins and ends on one line ("```sql SELECT 1```"), and `nil` for any other line.
    static func oneLineCode(_ line: some StringProtocol) -> (language: String?, text: String)? {
        let text = line.trimmingCharacters(in: .whitespaces)
        guard text.hasPrefix("```"), text.hasSuffix("```"), text.count > 6 else { return nil }
        let inner = text.dropFirst(3).dropLast(3).trimmingCharacters(in: .whitespaces)
        guard !inner.isEmpty, !inner.contains("```"), !inner.allSatisfy({ $0 == "`" }) else { return nil }
        if inner.lowercased().hasPrefix("sql ") { return ("sql", inner.dropFirst(4).trimmingCharacters(in: .whitespaces)) }
        return (nil, inner)
    }

    /// A line that begins or ends a code block. (One with its code on it does neither.)
    static func isFence(_ line: some StringProtocol) -> Bool {
        line.trimmingCharacters(in: .whitespaces).hasPrefix("```") && oneLineCode(line) == nil
    }

    /// The lines of a text, with tables that arrived on one line taken apart.
    public static func lines(of text: String) -> [String] {
        let lines = text.components(separatedBy: "\n")
        guard text.contains("-|") || text.contains("- |") || text.contains("-:|") || text.contains("-: |") else { return lines }
        var inCode = false
        return lines.flatMap { line -> [String] in
            if isFence(line) { inCode.toggle(); return [line] }
            return inCode ? [line] : unjoined(line)
        }
    }

    // MARK: tables

    /// The tables among these lines, in order. Nothing inside a code fence is one.
    public static func find(in lines: [String]) -> [Found] {
        var found: [Found] = []
        var inCode = false
        var index = 0
        func fitted(_ cells: [String], _ count: Int) -> [String] {
            cells.count >= count ? Array(cells.prefix(count)) : cells + Array(repeating: "", count: count - cells.count)
        }
        while index < lines.count {
            let line = lines[index]
            if isFence(line) { inCode.toggle(); index += 1; continue }
            if oneLineCode(line) != nil { index += 1; continue }
            guard !inCode, line.contains("|"), let first = cells(line) else { index += 1; continue }
            // A header and its rule, then the rows.
            if index + 1 < lines.count, let rule = cells(lines[index + 1]), isRule(rule.cells), !isRule(first.cells),
               rule.cells.count == first.cells.count || (rule.barred && first.barred) {
                let count = first.cells.count
                var rows: [[String]] = []
                var end = index + 2
                while end < lines.count, !lines[end].trimmingCharacters(in: .whitespaces).hasPrefix("```"), let row = cells(lines[end], inTable: true) {
                    if !isRule(row.cells) { rows.append(fitted(row.cells, count)) }
                    end += 1
                }
                found.append(Found(lines: index..<end, table: TypedTable(header: first.cells, rows: rows)))
                index = end
                continue
            }
            // Rows without a rule: all of one kind, with the same number of cells.
            func shape(_ line: String) -> (kind: String, cells: [String])? {
                if let listed = item(line) {
                    guard let row = cells(listed.rest), row.cells.count >= 2 else { return nil }
                    return ("item " + listed.kind, row.cells)
                }
                guard let row = cells(line), row.cells.count >= 2, !isRule(row.cells) else { return nil }
                return (row.barred ? "barred" : "plain", row.cells)
            }
            guard let start = shape(line) else { index += 1; continue }
            var rows = [start.cells]
            var end = index + 1
            while end < lines.count, let next = shape(lines[end]), next.kind == start.kind, next.cells.count == start.cells.count,
                  !(end + 1 < lines.count && (cells(lines[end + 1]).map { isRule($0.cells) } ?? false)) {
                rows.append(next.cells)
                end += 1
            }
            // (Between bars one line is a table; without them, "a | b" may be a sentence: several lines, alike.)
            let enough = start.kind == "barred" || (rows.count >= 2 && start.cells.count >= 3) || rows.count >= 3
            if enough { found.append(Found(lines: index..<end, table: TypedTable(header: nil, rows: rows))) }
            index = enough ? end : index + 1
        }
        return found
    }

    // MARK: cells

    /// A number as a person writes it in a table: "1,234", "$47,469,855.57", "12.3%", "38.79 mm", "−942.73".
    /// Its value, the digits after its point, and whether it was written as a percentage.
    static func number(_ cell: String) -> (value: Double, decimals: Int, isPercent: Bool)? {
        var text = cell.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "−", with: "-")
        guard text.range(of: "^[-+]?[$€£]?\\s?[-+]?\\d[\\d,]*(\\.\\d+)?\\s?(%|[a-zA-Zµ°²³/]{1,6})?$", options: .regularExpression) != nil else { return nil }
        let isPercent = text.hasSuffix("%")
        text = text.replacingOccurrences(of: "[^-\\d.]", with: "", options: .regularExpression)
        guard let value = Double(text) else { return nil }
        return (value, text.split(separator: ".", omittingEmptySubsequences: false).dropFirst().first?.count ?? 0, isPercent)
    }

    /// Whether the cells of a column are numbers (they are set right), as a person reads them: also "~601K", "< 5".
    public static func isNumeric(_ cells: [String]) -> Bool {
        let values = cells.map { AnswerText.plainText($0) }.filter { !$0.isEmpty && !["...", "…", "-", "–", "—", "null", "n/a"].contains($0.lowercased()) }
        guard !values.isEmpty else { return false }
        return values.allSatisfy { $0.range(of: "^[~≈<>≤≥]?\\s?[-−+]?[$€£]?\\s?\\d[\\d,]*(\\.\\d+)?\\s?(%|[a-zA-Zµ°²³/]{1,6})?$", options: .regularExpression) != nil }
    }

    // MARK: as text

    /// For the pasteboard: one line a row, the cells apart by tabs, without the marks of emphasis.
    public static func tabSeparated(_ table: TypedTable) -> String {
        let count = table.columnCount
        return (([table.header].compactMap { $0 }) + table.rows).map { row in
            (0..<count).map { $0 < row.count ? AnswerText.plainText(row[$0]).replacingOccurrences(of: "\t", with: " ") : "" }.joined(separator: "\t")
        }.joined(separator: "\n")
    }

    /// For a terminal: the columns as wide as their widest cell, numbers set right, " | " between them (as results are printed).
    public static func aligned(_ table: TypedTable) -> String {
        let count = table.columnCount
        let all = (([table.header].compactMap { $0 }) + table.rows).map { row in (0..<count).map { $0 < row.count ? AnswerText.plainText(row[$0]) : "" } }
        let widths = (0..<count).map { column in all.map { $0[column].count }.max() ?? 0 }
        let right = (0..<count).map { column in isNumeric(table.rows.map { $0.count > column ? $0[column] : "" }) }
        return all.map { row in
            (0..<count).map { column -> String in
                let pad = String(repeating: " ", count: widths[column] - row[column].count)
                return right[column] ? pad + row[column] : row[column] + pad
            }.joined(separator: " | ").replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        }.joined(separator: "\n")
    }

    /// A text with its typed tables as aligned plain text (the command line's form of an answer).
    public static func withAlignedTables(_ text: String) -> String {
        guard text.contains("|") else { return text }
        var lines = lines(of: text)
        for found in find(in: lines).reversed() where !found.table.dataRows.isEmpty || found.table.header != nil {
            lines.replaceSubrange(found.lines, with: aligned(found.table).components(separatedBy: "\n"))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: while an answer arrives

    /// The answer so far without the lines of a table that is still arriving at its end: a header whose rule is
    /// not there yet, a rule without a row, and the row that is being written. So a table grows by whole rows
    /// and is never on screen as bars. (Only lines that begin with a bar are held: a sentence is not.)
    public static func withoutUnfinishedTable(_ text: String) -> String {
        guard text.contains("|") else { return text }
        var lines = text.components(separatedBy: "\n")
        func begins(_ line: String) -> Bool { line.trimmingCharacters(in: .whitespaces).hasPrefix("|") }
        var inCode = false
        for line in lines where isFence(line) { inCode.toggle() }
        guard !inCode, let last = lines.last else { return text }
        // (A text that ends with a line break has no line that is being written.)
        let unfinished = !last.isEmpty
        var start = lines.count - (unfinished ? 0 : 1)
        while start > 0, begins(lines[start - 1]) { start -= 1 }
        let end = lines.count - (unfinished ? 0 : 1)
        guard start < end else { return text }
        let complete = Array(lines[start..<(unfinished ? end - 1 : end)])
        // What can be shown of it already: a header with its rule and a row; or, without a rule, two rows.
        let table = find(in: complete).first.flatMap { $0.lines.lowerBound == 0 ? $0.table : nil }
        let showable = table.map { $0.header != nil ? !$0.rows.isEmpty : complete.count >= 2 } ?? false
        if !showable {
            lines.removeSubrange(start..<lines.count)
        } else if unfinished {
            lines.removeLast()
        }
        return lines.joined(separator: "\n")
    }
}
