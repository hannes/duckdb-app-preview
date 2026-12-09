// What the result grid needs besides views: which cells are selected, how a column is sorted,
// and the selection as text for the clipboard (TSV, CSV, Markdown, SQL).
import DuckDBEngine
import CoreGraphics
import Foundation

public struct GridCell: Hashable, Sendable {
    public var row: Int
    public var column: Int
    public init(row: Int, column: Int) {
        self.row = row
        self.column = column
    }
}

/// A rectangle of cells between the cell that was clicked first (the anchor) and the one the
/// selection was extended to (the focus), as in a spreadsheet.
public struct GridSelection: Equatable, Sendable {
    public var anchor: GridCell
    public var focus: GridCell

    public init(anchor: GridCell, focus: GridCell? = nil) {
        self.anchor = anchor
        self.focus = focus ?? anchor
    }

    public var rows: ClosedRange<Int> { min(anchor.row, focus.row)...max(anchor.row, focus.row) }
    public var columns: ClosedRange<Int> { min(anchor.column, focus.column)...max(anchor.column, focus.column) }
    public var cellCount: Int { rows.count * columns.count }
    public var isSingleCell: Bool { anchor == focus }

    public func contains(row: Int, column: Int) -> Bool {
        rows.contains(row) && columns.contains(column)
    }

    /// Whole rows (a click in the gutter).
    public static func rows(_ rows: ClosedRange<Int>, columnCount: Int) -> GridSelection? {
        guard columnCount > 0 else { return nil }
        return GridSelection(anchor: GridCell(row: rows.lowerBound, column: 0), focus: GridCell(row: rows.upperBound, column: columnCount - 1))
    }

    /// The selection while the pointer is dragged to `row` and to the table's column `tableColumn` (0 is the
    /// column of row numbers, the result's first column is 1; outside the columns the focus keeps its column).
    /// `gutterRow`: the drag began on a row's number, which selects whole rows: it goes on selecting whole rows,
    /// from that row to this one. (It gave the first column alone as soon as the pointer moved.)
    public func dragged(toRow row: Int, tableColumn: Int, columnCount: Int, gutterRow: Int? = nil) -> GridSelection {
        if let gutterRow, let rows = GridSelection.rows(min(gutterRow, row)...max(gutterRow, row), columnCount: columnCount) { return rows }
        let column = max(0, (tableColumn < 0 || tableColumn > columnCount ? focus.column + 1 : tableColumn) - 1)
        return GridSelection(anchor: anchor, focus: GridCell(row: row, column: max(0, min(column, columnCount - 1))))
    }

    /// A whole column (a click on a card of the Column Explorer).
    public static func column(_ column: Int, rowCount: Int) -> GridSelection? {
        guard rowCount > 0 else { return nil }
        return GridSelection(anchor: GridCell(row: 0, column: column), focus: GridCell(row: rowCount - 1, column: column))
    }

    public static func all(rowCount: Int, columnCount: Int) -> GridSelection? {
        guard rowCount > 0, columnCount > 0 else { return nil }
        return GridSelection(anchor: GridCell(row: 0, column: 0), focus: GridCell(row: rowCount - 1, column: columnCount - 1))
    }

    /// An arrow key: the selection becomes the one cell beside the focus, or, with Shift held,
    /// grows or shrinks towards it. Stays inside the grid.
    public func moved(rows rowDelta: Int, columns columnDelta: Int, extending: Bool, rowCount: Int, columnCount: Int) -> GridSelection {
        guard rowCount > 0, columnCount > 0 else { return self }
        let target = GridCell(row: min(max(focus.row + rowDelta, 0), rowCount - 1), column: min(max(focus.column + columnDelta, 0), columnCount - 1))
        return extending ? GridSelection(anchor: anchor, focus: target) : GridSelection(anchor: target)
    }

    /// The selection cut down to a result of this size (a new result may be smaller).
    public func clamped(rowCount: Int, columnCount: Int) -> GridSelection? {
        guard rowCount > 0, columnCount > 0 else { return nil }
        func clamp(_ cell: GridCell) -> GridCell {
            GridCell(row: min(max(cell.row, 0), rowCount - 1), column: min(max(cell.column, 0), columnCount - 1))
        }
        return GridSelection(anchor: clamp(anchor), focus: clamp(focus))
    }
}

public enum GridGutter {
    /// The width of the column of row numbers for a result of `rowCount` rows: room for its largest number as it
    /// is written, with the separators of its thousands. (It was sized for the digits alone, and only when the
    /// columns were made: a run that followed a preview of the same columns kept the preview's narrow column, and
    /// row 100,000 was shown cut.)
    public static func width(rowCount: Int) -> CGFloat {
        let characters = max(3, Words.count(max(1, rowCount)).count)
        return ceil(CGFloat(characters) * 7.5 + 22)
    }
}

public enum RowRanges {
    /// The rows that two ranges share, or `nil` when they share none. (The grid redraws the
    /// rows of a page that has arrived as far as they are on screen; a page that arrives after
    /// the grid was scrolled away shares nothing with what is visible, and a range built from
    /// its bounds would be backwards: that was a crash.)
    public static func shared(_ a: Range<Int>, _ b: Range<Int>) -> Range<Int>? {
        let lower = max(a.lowerBound, b.lowerBound), upper = min(a.upperBound, b.upperBound)
        return lower < upper ? lower..<upper : nil
    }

    /// The rows to have loaded for what is on screen: the visible ones and `margin` rows above and below, as far
    /// as the result has them; the first rows when it has none of them. (What is visible is the table's word, the
    /// number of rows the result's: while another result is being put into the table they are not of the same
    /// result, and a range from the one's rows to the other's count was backwards, which is a crash.)
    public static func wanted(visible: Range<Int>, rowCount: Int, margin: Int) -> Range<Int>? {
        guard rowCount > 0 else { return nil }
        let margin = max(0, margin)
        if !visible.isEmpty, let rows = shared(0..<rowCount, max(0, visible.lowerBound - margin)..<(visible.upperBound + margin)) { return rows }
        return 0..<min(rowCount, max(1, margin * 2))
    }
}

/// A click on a column header: ascending, then descending, then the result's own order again.
/// A click on another column starts over with ascending.
public struct SortState: Equatable, Sendable {
    public private(set) var key: SortKey?

    public init(key: SortKey? = nil) {
        self.key = key
    }

    public var keys: [SortKey] { key.map { [$0] } ?? [] }

    public mutating func toggle(column: Int) {
        guard let current = key, current.column == column else {
            key = SortKey(column: column, ascending: true)
            return
        }
        key = current.ascending ? SortKey(column: column, ascending: false) : nil
    }

    public enum Indicator: Equatable, Sendable { case none, ascending, descending }

    public func indicator(for column: Int) -> Indicator {
        guard let key, key.column == column else { return .none }
        return key.ascending ? .ascending : .descending
    }
}

// MARK: - the selection as text

public enum ExportFormat: String, CaseIterable, Sendable {
    case tsv, csv, markdown, sqlInsert, inList

    public var menuTitle: String {
        switch self {
        case .tsv: return "Copy"
        case .csv: return "Copy as CSV"
        case .markdown: return "Copy as Markdown"
        case .sqlInsert: return "Copy as SQL INSERT"
        case .inList: return "Copy as IN (…) List"
        }
    }
}

public enum ResultExport {
    /// The most cells one copy takes: more than this is not something to paste.
    public static let cellLimit = 5_000_000
    /// The most text one copy puts on the clipboard, in bytes of UTF-8 (cells can be long).
    public static let textLimit = 256 << 20

    /// The text of a selection, written row by row as the rows are read: a copy of millions of
    /// cells never holds the cells and the text at once.
    public struct Writer: Sendable {
        public let format: ExportFormat
        public let columns: [ResultColumn]
        private var out = ""
        private var isFirst = true
        private var seen: Set<String> = []

        public init(_ format: ExportFormat, columns: [ResultColumn], includeHeader: Bool) {
            self.format = format
            self.columns = columns
            switch format {
            case .tsv where includeHeader: line(columns.map { ResultExport.tsvField($0.name) }.joined(separator: "\t"))
            case .csv where includeHeader: line(columns.map { ResultExport.csvField($0.name) }.joined(separator: ","))
            case .tsv, .csv: break
            case .markdown:
                line("| " + columns.map { ResultExport.markdownField($0.name) }.joined(separator: " | ") + " |")
                line("| " + columns.map { $0.alignment == .trailing ? "---:" : "---" }.joined(separator: " | ") + " |")
            case .sqlInsert:
                out = "INSERT INTO table_name (\(columns.map { SQLText.quoted($0.name) }.joined(separator: ", "))) VALUES\n  "
            case .inList:
                out = "("
            }
        }

        /// The bytes written so far (UTF-8).
        public var byteCount: Int { out.utf8.count }

        private mutating func line(_ text: String) {
            if !isFirst { out += separator }
            isFirst = false
            out += text
        }

        private var separator: String {
            switch format {
            case .tsv, .markdown: return "\n"
            case .csv: return "\r\n"
            case .sqlInsert: return ",\n  "
            case .inList: return ", "
            }
        }

        /// One row: the selected columns' cells in the order of `columns`. `literals`, where it
        /// has a value, is the cell as SQL already (a nested value in SQL notation): the SQL
        /// formats take it as it is.
        public mutating func append(_ row: [String?], literals: [String?]? = nil) {
            func literal(_ index: Int) -> String {
                if let literals, literals.indices.contains(index), let given = literals[index] { return given }
                return ResultExport.literal(row[index], columns[index])
            }
            switch format {
            case .tsv: line(row.map(ResultExport.tsvField).joined(separator: "\t"))
            case .csv: line(row.map(ResultExport.csvField).joined(separator: ","))
            case .markdown: line("| " + row.map(ResultExport.markdownField).joined(separator: " | ") + " |")
            case .sqlInsert: line("(" + row.indices.prefix(columns.count).map(literal).joined(separator: ", ") + ")")
            case .inList:
                // Each value once, in the order of the rows, without NULLs (IN never matches them).
                guard !columns.isEmpty, let first = row.first, first != nil else { return }
                let text = literal(0)
                if seen.insert(text).inserted { line(text) }
            }
        }

        public mutating func finish() -> String {
            switch format {
            case .sqlInsert: return out + ";"
            case .inList: return out + ")"
            case .tsv, .csv, .markdown: return out
            }
        }
    }

    /// Rows of cells as text. `rows` holds the selected columns only, in the order of `columns`.
    public static func text(_ format: ExportFormat, columns: [ResultColumn], rows: [[String?]], includeHeader: Bool) -> String {
        var writer = Writer(format, columns: columns, includeHeader: includeHeader)
        for row in rows { writer.append(row) }
        return writer.finish()
    }

    /// Tab-separated, one row per line, as spreadsheets take it from the clipboard. A NULL is
    /// an empty field; tabs and line breaks inside a value become spaces (TSV cannot quote).
    public static func tsv(columns: [ResultColumn], rows: [[String?]], includeHeader: Bool) -> String {
        text(.tsv, columns: columns, rows: rows, includeHeader: includeHeader)
    }
    static func tsvField(_ value: String?) -> String {
        guard let value else { return "" }
        guard value.contains(where: { $0 == "\t" || $0.isNewline }) else { return value }
        return String(value.map { $0 == "\t" || $0.isNewline ? " " : $0 })
    }

    /// RFC 4180: a field with a comma, a quote or a line break is quoted, quotes are doubled.
    /// A NULL is an empty field, an empty text is `""`, so that the two stay apart.
    public static func csv(columns: [ResultColumn], rows: [[String?]], includeHeader: Bool) -> String {
        text(.csv, columns: columns, rows: rows, includeHeader: includeHeader)
    }
    static func csvField(_ value: String?) -> String {
        guard let value else { return "" }
        if value.isEmpty { return "\"\"" }
        // (By scalar: a comma or a quote with a combining mark on it is one character with the mark, and a comma or a quote to a reader.)
        let scalars = value.unicodeScalars
        guard scalars.contains(where: { $0 == "," || $0 == "\"" || Character($0).isNewline }) || scalars.first == " " || scalars.last == " " else { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"", options: .literal) + "\""
    }

    /// A GitHub-flavoured table; numbers are set flush right as in the grid.
    public static func markdown(columns: [ResultColumn], rows: [[String?]]) -> String {
        text(.markdown, columns: columns, rows: rows, includeHeader: true)
    }
    static func markdownField(_ value: String?) -> String {
        guard let value else { return "NULL" }
        // A bar is escaped; backslashes right before it are doubled, or the last of them would escape the escape.
        // (By scalar, as for CSV: a bar with a combining mark on it is a bar.)
        var out = String.UnicodeScalarView(), backslashes = 0
        for scalar in value.unicodeScalars {
            if scalar == "|" { out.append(contentsOf: (String(repeating: "\\", count: backslashes) + "\\|").unicodeScalars) } else { out.append(Character(scalar).isNewline ? " " : scalar) }
            backslashes = scalar == "\\" ? backslashes + 1 : 0
        }
        return String(out)
    }

    /// A cell as a literal: numbers and booleans bare, NULL as NULL, everything else as a
    /// string for DuckDB to cast.
    static func literal(_ value: String?, _ column: ResultColumn) -> String {
        guard let value else { return "NULL" }
        switch column.typeClass {
        case .number where Double(value) != nil && !value.lowercased().contains("n"):      // not nan, inf
            return value
        case .boolean where value == "true" || value == "false":
            return value
        default:
            return "'" + value.replacingOccurrences(of: "'", with: "''", options: .literal) + "'"
        }
    }

    /// The values of one column as `(1, 2, 3)` for `WHERE x IN ...`: each value once, in the
    /// order of the rows, without NULLs (IN never matches them).
    public static func inList(column: ResultColumn?, values: [String?]) -> String {
        guard let column else { return "()" }
        return text(.inList, columns: [column], rows: values.map { [$0] }, includeHeader: false)
    }

    /// `INSERT INTO table_name (...) VALUES (...), (...);` with the cells as literals.
    public static func sqlInsert(columns: [ResultColumn], rows: [[String?]]) -> String {
        text(.sqlInsert, columns: columns, rows: rows, includeHeader: false)
    }

    /// The cells of a selection, read from the result in pages (the grid's cache holds only
    /// what was on screen), every text whole. Throws what `ResultHandle.page` throws.
    public static func cells(of selection: GridSelection, in handle: ResultHandle, pageSize: Int = 2_000) async throws -> [[String?]] {
        let rows = selection.rows, columns = selection.columns
        var out: [[String?]] = []
        out.reserveCapacity(rows.count)
        var offset = rows.lowerBound
        while offset <= rows.upperBound {
            try Task.checkCancellation()
            let page = try await handle.page(offset: offset, count: min(pageSize, rows.upperBound - offset + 1))
            guard page.rowCount > 0 else { break }
            var whole = WholeRows(page: page, handle: handle)
            for row in 0..<page.rowCount { out.append(try await whole.cells(row: row, columns: columns)) }
            offset += page.rowCount
        }
        return out
    }

    /// A value is larger than one cell is read at (`NestedBounds.cell`): written as SQL it would be a part of
    /// itself that looks whole.
    public struct TooLargeForSQL: LocalizedError, Equatable {
        public var row: Int
        public var column: String
        public var errorDescription: String? {
            "The value of “\(column)” in row \(Words.count(row + 1)) is too large to be written as SQL (a list of more than "
                + "\(Words.count(NestedBounds.cell.elementsPerList)) values, or \(Words.count(NestedBounds.cell.valuesPerCell)) values in all). "
                + "Copy it as text, or write the result to a file: COPY (…) TO 'file.parquet'."
        }
    }

    /// One cell in SQL, whole: what can be pasted into a statement and gives the value back. Throws
    /// `TooLargeForSQL` for a value that cannot be read whole, never a part of it.
    public static func wholeSQLText(row: Int, column: Int, of handle: ResultHandle) async throws -> String {
        let value = try await handle.cell(row: row, column: column)
        guard !value.isCut(at: .cell) else {
            throw TooLargeForSQL(row: row, column: handle.columns.indices.contains(column) ? handle.columns[column].name : "column \(column + 1)")
        }
        return value.sqlText
    }

    /// The whole text of one cell, however long (a page carries the beginning of a long text).
    public static func wholeText(row: Int, column: Int, of handle: ResultHandle) async throws -> String? {
        let page = try await handle.page(offset: row, count: 1, structured: false, textLimit: nil)
        guard page.rowCount == 1, column >= 0, column < page.columnCount else { return nil }
        return page.text(row: 0, column: column)
    }
}

/// The rows of a page with their texts whole, for Copy and the exports, which must never cut a
/// value. A page of the engine carries the beginning of a long text (`ResultPage.isCut`); the
/// rows that have such a cell are read again without a limit, a few at a time: as many as
/// have about `characterBudget` characters together (their lengths are known from the page),
/// so that a page of 2,000 rows with 10 MB in each is never in memory as a whole.
public struct WholeRows {
    public let page: ResultPage
    public let handle: ResultHandle
    public let characterBudget: Int
    private var chunk: ResultPage?
    /// How many times rows were read again (for tests).
    public private(set) var readCount = 0

    public init(page: ResultPage, handle: ResultHandle, characterBudget: Int = 8_000_000) {
        self.page = page
        self.handle = handle
        self.characterBudget = characterBudget
    }

    private func cutCharacters(row: Int) -> Int {
        var sum = 0
        for column in 0..<page.columnCount { sum += page.fullLength(row: row, column: column) ?? 0 }
        return sum
    }

    /// The cells of `columns` of one row of the page (counted from 0 within it).
    public mutating func cells(row: Int, columns: ClosedRange<Int>) async throws -> [String?] {
        let all = page.row(row)
        guard page.hasCutText, columns.contains(where: { page.isCut(row: row, column: $0) }) else { return columns.map { all[all.startIndex + $0] } }
        let absolute = page.offset + row
        if chunk.map({ !($0.offset..<($0.offset + $0.rowCount)).contains(absolute) }) ?? true {
            // From this row on, up to the last row with a cut text that fits the budget.
            var count = 1, characters = cutCharacters(row: row), next = row + 1
            while next < page.rowCount {
                let more = cutCharacters(row: next)
                if characters + more > characterBudget { break }
                characters += more
                if more > 0 { count = next - row + 1 }
                next += 1
            }
            chunk = nil          // (the last chunk goes before the next one arrives)
            chunk = try await handle.page(offset: absolute, count: count, structured: false, textLimit: nil)
            readCount += 1
        }
        guard let chunk, absolute - chunk.offset < chunk.rowCount else { throw EngineError.failed("The result has changed.") }
        let whole = chunk.row(absolute - chunk.offset)
        return columns.map { whole[whole.startIndex + $0] }
    }
}

// MARK: - the selection in numbers

/// What the status line says about the selected cells: how many, and for numbers their sum,
/// average, smallest and largest. Computed from the cells' text in decimal arithmetic (a
/// DECIMAL or HUGEINT must not pass through a Double); when a number does not parse exactly,
/// or the result leaves the range of Decimal, the numbers are left out rather than rounded.
public enum SelectionAggregate {
    /// 10^38: from here on a Decimal has more digits than it holds, and gives the nearest number it has.
    private static let beyondExact = Decimal(sign: .plus, exponent: 38, significand: 1)
    public static func summary(values: [String?], numeric: Bool) -> String {
        let present = values.compactMap { $0 }
        var parts = ["count \(Words.count(present.count))"]
        guard numeric, !present.isEmpty else { return parts.joined(separator: " · ") }
        var numbers: [Decimal] = []
        numbers.reserveCapacity(present.count)
        for text in present {
            // Plain decimal notation only, and at most the 38 digits a Decimal holds exactly.
            guard text.count <= 38, text.allSatisfy({ $0.isNumber || $0 == "-" || $0 == "." }), let number = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) else {
                return parts.joined(separator: " · ")
            }
            numbers.append(number)
        }
        // (Added so that a sum that does not fit is known: `+` gives it rounded, which is another number.)
        var sum = Decimal(0)
        for number in numbers {
            var left = sum, right = number
            guard NSDecimalAdd(&sum, &left, &right, .plain) == .noError, sum.magnitude < Self.beyondExact else { return parts.joined(separator: " · ") }
        }
        guard !sum.isNaN else { return parts.joined(separator: " · ") }
        var average = sum / Decimal(numbers.count), rounded = Decimal()
        NSDecimalRound(&rounded, &average, 6, .plain)
        func text(_ value: Decimal) -> String { NSDecimalNumber(decimal: value).stringValue }
        parts += ["sum \(text(sum))", "avg \(text(rounded))", "min \(text(numbers.min() ?? 0))", "max \(text(numbers.max() ?? 0))"]
        return parts.joined(separator: " · ")
    }
}

// MARK: - names in SQL

public enum SQLText {
    /// A name as SQL takes it: bare when it is a plain lower-case word that is not reserved,
    /// in double quotes otherwise. `syntax` (DuckDB's tokenizer) says what is reserved; without
    /// it a short list of the commonest keywords is used.
    public static func quoted(_ name: String, syntax: SQLSyntax? = nil) -> String {
        let plain = !name.isEmpty && name.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "_" }
            && !("0"..."9").contains(name.unicodeScalars.first!)
        var reserved = commonKeywords.contains(name.lowercased())
        if plain, let syntax {
            let tokens = syntax.tokens(in: name)
            reserved = !(tokens.count == 1 && tokens[0].kind == .identifier)
        }
        return plain && !reserved ? name : "\"" + name.replacingOccurrences(of: "\"", with: "\"\"", options: .literal) + "\""
    }

    static let commonKeywords: Set<String> = ["all", "and", "any", "as", "asc", "between", "by", "case", "cast", "check", "column", "create", "cross", "default",
                                              "desc", "distinct", "else", "end", "except", "false", "from", "full", "group", "having", "in", "inner", "into", "is",
                                              "join", "left", "like", "limit", "not", "null", "offset", "on", "or", "order", "outer", "primary", "right", "select",
                                              "table", "then", "to", "true", "union", "unique", "using", "values", "when", "where", "window", "with",
                                              // The rest of what DuckDB reserves (`duckdb_keywords()`): none of it is a name without quotes.
                                              "analyse", "analyze", "array", "asymmetric", "both", "collate", "constraint", "deferrable", "describe", "do", "fetch",
                                              "for", "foreign", "initially", "intersect", "lambda", "lateral", "leading", "only", "pivot", "pivot_longer",
                                              "pivot_wider", "placing", "qualify", "references", "returning", "show", "some", "summarize", "symmetric", "trailing",
                                              "unpivot", "variadic"]

    /// A table as a statement in this instance names it: the database is left out for the main
    /// one, the schema too when it is `main`.
    public static func qualified(database: String, isMainDatabase: Bool, schema: String, table: String, syntax: SQLSyntax? = nil) -> String {
        var parts: [String] = []
        if !isMainDatabase { parts.append(database) }
        if !isMainDatabase || schema != "main" { parts.append(schema) }
        parts.append(table)
        return parts.map { quoted($0, syntax: syntax) }.joined(separator: ".")
    }

    /// The statement that names every column, one per line: a start for a query.
    public static func select(columns: [String], from table: String, syntax: SQLSyntax? = nil) -> String {
        guard !columns.isEmpty else { return "FROM \(table);" }
        return "SELECT\n" + columns.map { "    " + quoted($0, syntax: syntax) }.joined(separator: ",\n") + "\nFROM \(table);"
    }

    /// What `CREATE TABLE` would say for the columns the catalog lists. (Constraints other than
    /// NOT NULL, defaults and indexes are not in a `CatalogSnapshot`.)
    public static func definition(of table: CatalogTable, named name: String, syntax: SQLSyntax? = nil) -> String {
        let width = table.columns.map { quoted($0.name, syntax: syntax).count }.max() ?? 0
        let lines = table.columns.map { column -> String in
            let name = quoted(column.name, syntax: syntax)
            return "    " + name + String(repeating: " ", count: width - name.count + 1) + column.typeName + (column.isNullable ? "" : " NOT NULL")
        }
        let head = table.kind == .view ? "-- The columns of the view \(name)" : "CREATE TABLE \(name)"
        return head + " (\n" + lines.joined(separator: ",\n") + "\n);"
    }
}

/// What the app does with a file it is asked to open (the Finder, the Dock icon, `open -a`).
public enum OpenedFile: Equatable, Sendable {
    /// A DuckDB database: a window of its own.
    case database
    /// A file of SQL: a query tab with its text.
    case sql
    /// Anything else is taken for data: a query tab with `FROM '<path>'`, which the live
    /// preview shows at once (DuckDB decides by the file's name and content what it is).
    case data

    public static func kind(of file: URL) -> OpenedFile {
        switch file.pathExtension.lowercased() {
        case "duckdb", "db", "ddb": return .database
        case "sql": return .sql
        default: return .data
        }
    }

    /// The statement for a data file, with the path as a string literal. DuckDB reads such a
    /// path as a pattern: the characters of the name that a pattern would take for something
    /// else are written so that they are themselves, or another file would be read.
    ///
    /// DuckDB chooses a reader by the file's name. A file of text whose name tells it nothing
    /// (.txt, .dat, .log, no ending at all) is given to the reader of separated values, which
    /// finds out what separates them: `FROM read_csv('<path>')`. A Parquet file under another
    /// name (.pq, none) is known by its first bytes: `FROM read_parquet('<path>')`.
    public static func query(for file: URL) -> String {
        let literal = "'" + asItself(file.path).replacingOccurrences(of: "'", with: "''", options: .literal) + "'"
        guard !hasAReaderByName(file), let head = head(of: file) else { return "FROM \(literal);" }
        if head.starts(with: Array("PAR1".utf8)) { return "FROM read_parquet(\(literal));" }
        return head.contains(0) ? "FROM \(literal);" : "FROM read_csv(\(literal));"
    }

    /// The endings DuckDB (2.0) has a reader for after FROM, its own or one it loads; also
    /// under the ending of a compression.
    static let endingsWithAReader: Set<String> = ["csv", "tsv", "json", "jsonl", "ndjson", "geojson", "parquet", "xlsx", "avro"]

    static func hasAReaderByName(_ file: URL) -> Bool {
        var name = file
        if ["gz", "zst"].contains(name.pathExtension.lowercased()) { name = name.deletingPathExtension() }
        return endingsWithAReader.contains(name.pathExtension.lowercased())
    }

    /// The first bytes of a regular file that is there (text has no zero among them).
    static func head(of file: URL) -> Data? {
        guard AskFileFacts.isRegularFile(file.path), let handle = FileHandle(forReadingAtPath: file.path) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: 4_096)
    }

    /// A path in which no character counts as a pattern's.
    public static func asItself(_ path: String) -> String {
        path.replacingOccurrences(of: "[", with: "[[]").replacingOccurrences(of: "*", with: "[*]").replacingOccurrences(of: "?", with: "[?]")
    }
}
