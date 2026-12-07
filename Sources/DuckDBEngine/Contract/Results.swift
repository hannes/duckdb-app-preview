// The rows a statement returned: columns, pages of display text, sorting, statistics.
import Foundation

/// What kind of values a column holds, for alignment, icons and which statistics make sense.
public enum ColumnClass: String, Sendable, CaseIterable {
    /// Integers, decimals and floating point numbers.
    case number
    case text
    case boolean
    /// DATE, TIME, TIMESTAMP in all their variants, INTERVAL.
    case temporal
    /// LIST, ARRAY, STRUCT, MAP, UNION, VARIANT, JSON.
    case nested
    /// BLOB, BIT, GEOMETRY.
    case binary
    /// UUID, ENUM and whatever else.
    case other
}

public enum ColumnAlignment: String, Sendable {
    case leading, trailing
}

public struct ResultColumn: Sendable, Equatable {
    /// The name as the statement gives it (two columns may have the same name).
    public var name: String
    /// DuckDB's name of the type: "BIGINT", "DECIMAL(12,2)", "STRUCT(a INTEGER, b VARCHAR)".
    public var typeName: String
    public var typeClass: ColumnClass
    /// Numbers are set flush right, everything else flush left.
    public var alignment: ColumnAlignment { typeClass == .number ? .trailing : .leading }

    public init(name: String, typeName: String, typeClass: ColumnClass) {
        self.name = name
        self.typeName = typeName
        self.typeClass = typeClass
    }
}

/// A window of a result as display text. Value type; safe to hand to the main thread.
public struct ResultPage: Sendable {
    /// The index of the first row of the page in the result.
    public let offset: Int
    public let rowCount: Int
    public let columnCount: Int
    /// Row after row; `nil` is NULL.
    private let cells: [String?]
    /// For the columns that are nested (and only when asked for): their values as structure,
    /// by column index, one per row of the page.
    private let structured: [Int: [NestedValue]]
    /// For the cells whose text was cut (by their place in `cells`): how long the whole text is.
    private let fullLengths: [Int: Int]

    /// The most characters of a cell's text that a page carries unless asked otherwise. A
    /// value can be gigabytes; a grid shows a line of it. The whole value is `ResultHandle.cell`.
    public static let defaultTextLimit = 1_000

    public init(offset: Int, columnCount: Int, cells: [String?], structured: [Int: [NestedValue]] = [:], fullLengths: [Int: Int] = [:]) {
        self.fullLengths = fullLengths
        self.offset = offset
        self.columnCount = columnCount
        self.rowCount = columnCount == 0 ? 0 : cells.count / columnCount
        self.cells = cells
        self.structured = structured
    }

    /// The value of a cell as structure, when the page was fetched with `structured: true`
    /// and the column is a LIST, ARRAY, STRUCT, MAP or UNION; else `nil` (use `text`). A NULL
    /// cell is `.null`. Values are cut at `NestedBounds.page` (`NestedValue.isTruncated`).
    public func nested(row: Int, column: Int) -> NestedValue? {
        guard let values = structured[column], values.indices.contains(row) else { return nil }
        return values[row]
    }
    /// The columns of the page that have structured values.
    public var structuredColumns: [Int] { structured.keys.sorted() }

    /// The text of one cell, as DuckDB casts the value to VARCHAR (what the command line client
    /// shows); `nil` for NULL. `row` counts from 0 within the page.
    public func text(row: Int, column: Int) -> String? {
        cells[row * columnCount + column]
    }
    public func isNull(row: Int, column: Int) -> Bool {
        cells[row * columnCount + column] == nil
    }
    /// When the cell's text was cut at the page's text limit: the number of characters of the
    /// whole text. `nil` for a cell that is whole (the usual case).
    public func fullLength(row: Int, column: Int) -> Int? {
        fullLengths[row * columnCount + column]
    }
    /// Whether the cell's text was cut: draw a mark, and take the whole value from
    /// `ResultHandle.cell(row:column:)`.
    public func isCut(row: Int, column: Int) -> Bool { fullLengths[row * columnCount + column] != nil }
    /// True when any cell of the page was cut.
    public var hasCutText: Bool { !fullLengths.isEmpty }
    /// The same page with every text cut to `limit` characters (for engines that hold whole values).
    public func cut(to limit: Int) -> ResultPage {
        var lengths = fullLengths
        var short = cells
        for (index, cell) in cells.enumerated() {
            guard let cell, cell.utf8.count > limit, cell.count > limit else { continue }
            if lengths[index] == nil { lengths[index] = cell.count }
            short[index] = String(cell.prefix(limit))
        }
        return ResultPage(offset: offset, columnCount: columnCount, cells: short, structured: structured, fullLengths: lengths)
    }
    /// All cells of one row of the page.
    public func row(_ row: Int) -> ArraySlice<String?> {
        cells[(row * columnCount)..<((row + 1) * columnCount)]
    }
}

public struct SortKey: Sendable, Equatable {
    /// Index into `ResultHandle.columns`.
    public var column: Int
    public var ascending: Bool
    public init(column: Int, ascending: Bool = true) {
        self.column = column
        self.ascending = ascending
    }
}

/// The rows of one statement, kept by the engine (on disk in the instance's result store, or in
/// memory for small and special results) until the handle is disposed of. A result does not
/// change when its tables change afterwards.
///
/// A handle belongs to whoever got it. Dispose of it when the result is no longer wanted;
/// otherwise it is released with its last reference, and at the latest when the instance closes.
///
/// Handles are independent of each other and of the session that produced them: any number
/// can be alive at once (each query result is a table of its own in the store, never replaced
/// by a later run), and each can be paged, sorted and asked for statistics at any time, also
/// while its session runs the next statement.
public protocol ResultHandle: AnyObject, Sendable {
    var columns: [ResultColumn] { get }
    /// The number of rows that are held. Known from the start: results are complete (or cut at
    /// their limit) before a handle exists.
    var rowCount: Int { get }
    /// False when the result was cut: a preview that reached its row limit. `rowCount` rows
    /// are there; the statement has more.
    var isComplete: Bool { get }

    /// Rows `offset ..< offset + count` (fewer at the end) as display text, in the result's own
    /// order; a text longer than `ResultPage.defaultTextLimit` characters is cut there
    /// (`ResultPage.fullLength(row:column:)` says so; `cell(row:column:)` has the whole value). Fast at any offset (measured: under 10 ms anywhere in 100 million rows); meant to
    /// be called as the grid scrolls, with pages of a few hundred rows that the caller caches.
    func page(offset: Int, count: Int) async throws -> ResultPage

    /// As `page(offset:count:)`; with `structured`, the cells of nested columns also come as
    /// `NestedValue` (`ResultPage.nested(row:column:)`), read from the typed values. Costs a
    /// second pass over the nested columns of the page (measured: 500 rows with three nested
    /// columns, among them lists of 100 structs, in 21 ms against 8 ms for the text alone in a
    /// release build, 206 ms against 12 ms in a debug build; nothing when no column is nested).
    func page(offset: Int, count: Int, structured: Bool) async throws -> ResultPage

    /// As above, with the most characters a cell's text may have before it is cut; `nil` for
    /// whole texts, whatever their size. For Copy and for exports (CSV, Markdown, INSERT),
    /// which must never cut a value: pass `nil`, and ask for few rows at a time, because a
    /// page is in memory as a whole (300 cells of 1 MB are 300 MB).
    func page(offset: Int, count: Int, structured: Bool, textLimit: Int?) async throws -> ResultPage

    /// One cell as structure, for an inspector: read with `NestedBounds.cell`, far beyond
    /// what a page carries. A cell of a column that is not nested is a `.scalar` (or `.null`).
    func cell(row: Int, column: Int) async throws -> NestedValue

    /// One cell in SQL, for copying: what can be pasted into a statement and gives the value
    /// back (`NestedValue.sqlText` of the whole cell: a number as it is, text in quotes, a list
    /// in brackets, a struct in braces with its field names). `NULL` for NULL.
    func cellSQLText(row: Int, column: Int) async throws -> String

    /// The same rows in another order, as a new handle that shares the data of this one (it
    /// stays valid after this one is disposed of). An empty list of keys is the original order.
    /// NULLs sort last.
    func sorted(by keys: [SortKey]) async throws -> ResultHandle

    /// The rows of this handle that pass `filter`, in this handle's order, as a handle of
    /// their own: it pages, sorts, filters again, has statistics (of the rows that passed)
    /// and nested values like any other; `rowCount` is the number of rows that passed;
    /// `profile` is `nil`. Done in the engine over all rows of the result, never over a page.
    /// It shares the rows with the handle it came from (as a sorted handle does: it stays
    /// valid after that one is disposed of, and counts only its own list of rows toward
    /// sizes). Sorting and filtering combine in either order. An empty filter gives the rows
    /// as they are.
    ///
    /// Throws `ResultFilterError` for a condition that cannot be applied (which one, and
    /// why), `CancellationError` when the task is cancelled. Costs one pass over the rows
    /// and writes a list of the row ids that passed, as sorting does (measured: 100 million
    /// rows of three numbers, an equality in 0.05 s, a range in 0.03 s, "contains" on a
    /// column's text in 0.13 s, the search in all columns in 0.44 s; 22 million rows of five
    /// columns, among them two of text: 0.02 s, 0.05 s, 0.10 s and 0.32 s. Pages of the
    /// filtered handle take 2 to 5 ms at any depth).
    func filtered(by filter: ResultFilter, onProgress: (@Sendable (QueryProgress) -> Void)?) async throws -> ResultHandle

    /// Statistics of the columns of this result; see `ColumnStatistics`.
    var statistics: ColumnStatistics { get }

    /// About how many bytes this handle keeps alive, for a budget of cached results. Known
    /// when the handle exists; does not change; never blocks.
    ///   - A result in the store: the space of its table in the store's file (compressed; in
    ///     blocks of 256 KiB once it is large, estimated from rows and columns while small).
    ///   - A handle from `sorted(by:)`: only what the order costs (eight bytes a row before
    ///     compression), not the rows, which it shares with the handle it came from. The rows
    ///     are released when the last handle that shares them is disposed of, so disposing of
    ///     the original alone frees nothing while a sorted handle of it lives.
    /// Statistics are not counted (they are a few numbers, or for results above 20 million
    /// rows a sample of a million rows that lives as long as the rows do).
    var approximateByteSize: Int { get }

    /// How the statement that produced this result was executed, taken when it finished;
    /// for previews too (`ResultProfile.isPreview`). `nil` when there is none: a result that
    /// was kept from an earlier session, a sorted view (it has its origin's), the mock's
    /// results of statements that are not queries. Never blocks.
    var profile: ResultProfile? { get }

    /// The identity under which this result is kept in a persistent store
    /// (`PersistedResult.id`), or `nil` when it is not kept: an ephemeral store, a preview, a
    /// query inside a transaction, rows of a statement that is not a query, a sorted view. Disposing of a kept result removes it from the store
    /// for good; a kept result that is merely let go of (the window closes, the app quits)
    /// stays, and is listed by `Instance.persistedResults()` the next time.
    var persistentID: UUID? { get }

    /// Releases the rows. Afterwards `page`, `sorted` and the statistics throw
    /// `EngineError.closed`. Idempotent; safe from any thread, also while a `page` is being
    /// fetched: that call still returns its rows (it holds them until it is done). The space
    /// in the store's file is given back for reuse within moments (`Instance.resultStoreByteSize`
    /// shrinks or stops growing).
    func dispose()
}

public extension ResultHandle {
    var approximateByteSize: Int { 0 }
    var persistentID: UUID? { nil }
    var profile: ResultProfile? { nil }
    func page(offset: Int, count: Int, structured: Bool) async throws -> ResultPage { try await page(offset: offset, count: count) }
    func filtered(by filter: ResultFilter, onProgress: (@Sendable (QueryProgress) -> Void)?) async throws -> ResultHandle {
        throw EngineError.unavailable("Filtering")
    }
    func filtered(by filter: ResultFilter) async throws -> ResultHandle { try await filtered(by: filter, onProgress: nil) }
    func page(offset: Int, count: Int, structured: Bool, textLimit: Int?) async throws -> ResultPage {
        let page = try await page(offset: offset, count: count, structured: structured)
        return textLimit.map { page.cut(to: $0) } ?? page
    }
    /// (Without typed values: the cell's text as a scalar of its column's kind.)
    func cell(row: Int, column: Int) async throws -> NestedValue {
        let page = try await page(offset: row, count: 1)
        guard page.rowCount == 1, columns.indices.contains(column), let text = page.text(row: 0, column: column) else { return .null }
        return .scalar(text: text, kind: TypeShape.scalarKind(columns[column].typeName))
    }
    func cellSQLText(row: Int, column: Int) async throws -> String { try await cell(row: row, column: column).sqlText }
}

/// A result that is kept in a persistent result store. See `Instance.persistedResults()`.
public struct PersistedResult: Sendable {
    public var id: UUID
    /// When the statement finished.
    public var createdAt: Date
    /// The statement as it was passed to `Session.run`.
    public var statement: String
    /// How long it ran, in seconds.
    public var elapsed: TimeInterval
    public var rowCount: Int
    public var isComplete: Bool
    public var approximateByteSize: Int
    /// The caller's own text (`Instance.setClientInfo`).
    public var clientInfo: String?
    /// `Instance.sourceFingerprint` at the time of the run; `nil` for a database in memory.
    public var sourceFingerprint: String?
    /// The rows. Columns carry the statement's own names and types.
    public var handle: ResultHandle

    public init(id: UUID, createdAt: Date, statement: String, elapsed: TimeInterval, rowCount: Int, isComplete: Bool, approximateByteSize: Int,
                clientInfo: String?, sourceFingerprint: String?, handle: ResultHandle) {
        self.id = id
        self.createdAt = createdAt
        self.statement = statement
        self.elapsed = elapsed
        self.rowCount = rowCount
        self.isComplete = isComplete
        self.approximateByteSize = approximateByteSize
        self.clientInfo = clientInfo
        self.sourceFingerprint = sourceFingerprint
        self.handle = handle
    }
}
