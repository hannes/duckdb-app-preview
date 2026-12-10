// Results: rows in the result store, paged, sorted, with statistics.
import Foundation

/// A table of the result store, dropped when the last result that shows it is gone.
final class StoreTable: @unchecked Sendable {
    let name: String
    /// About the bytes of the table in the store's file.
    let byteSize: Int
    private let instance: LocalInstance
    private let lock = NSLock()
    /// The table of a kept result stays in the store when its handles go (that is what
    /// keeping means), until the result is disposed of.
    private var kept: Bool
    init(instance: LocalInstance, name: String, byteSize: Int = 0, kept: Bool = false) {
        self.instance = instance
        self.name = name
        self.byteSize = byteSize
        self.kept = kept
    }
    var qualified: String { LocalInstance.storeTable(name) }
    func discard() { lock.withLock { kept = false } }
    deinit { if !kept { instance.dropStoreTable(name) } }
}

final class StoreResult: ResultHandle, @unchecked Sendable {
    let columns: [ResultColumn]
    let rowCount: Int
    let isComplete: Bool
    private let instance: LocalInstance
    private let lock = NSLock()
    /// The rows. Shared with the handles that `sorted` returned.
    private var data: StoreTable?
    /// For a sorted handle: a table with one column `r`, the row ids of `data` in the order of
    /// this handle (its own row ids are the positions).
    private var order: StoreTable?
    /// For a filtered handle, and the handles sorted from it: the table with one column `r`,
    /// the row ids of `data` that passed the filter. Kept alive for the statistics, which are
    /// about those rows.
    private var subset: StoreTable?
    /// The names of the columns in the store table (a table renames duplicates: a, a_1).
    private let storeColumns: [String]
    private let localStatistics: LocalStatistics
    var statistics: ColumnStatistics { localStatistics }
    /// The rows for the handle that came from a statement, the order for a sorted handle.
    let approximateByteSize: Int
    let persistentID: UUID?
    let profile: ResultProfile?

    init(instance: LocalInstance, data: StoreTable, order: StoreTable? = nil, columns: [ResultColumn], storeColumns: [String], rowCount: Int, isComplete: Bool,
         statistics: LocalStatistics? = nil, persistentID: UUID? = nil, profile: ResultProfile? = nil, subset: StoreTable? = nil) {
        self.subset = subset
        self.persistentID = persistentID
        self.profile = profile
        self.instance = instance
        self.data = data
        self.order = order
        self.columns = columns
        self.storeColumns = storeColumns
        self.rowCount = rowCount
        self.isComplete = isComplete
        approximateByteSize = order?.byteSize ?? (statistics == nil ? data.byteSize : 0)
        // A sorted handle has the same rows: it shares the statistics (and what they have computed).
        localStatistics = statistics ?? LocalStatistics(instance: instance, table: data, columns: columns, storeColumns: storeColumns, rowCount: rowCount, isComplete: isComplete)
    }

    private func tables() -> (StoreTable, StoreTable?)? {
        lock.withLock { data.map { ($0, order) } }
    }
    private var rowSubset: StoreTable? { lock.withLock { subset } }

    /// The statement that gives rows `start ..< start + take` of this handle's order, with `select`
    /// as its select list (the data table is `d` in it).
    private func rowsSQL(_ select: String, table: StoreTable, order: StoreTable?, start: Int, take: Int) -> String {
        if let order {
            // The positions of the page, joined to their rows, in the order of the positions.
            return "SELECT \(select) FROM (SELECT rowid AS position, r FROM \(order.qualified) WHERE rowid >= \(start) AND rowid < \(start + take)) p "
                + "JOIN \(table.qualified) d ON d.rowid = p.r ORDER BY p.position"
        }
        return "SELECT \(select) FROM \(table.qualified) d LIMIT \(take) OFFSET \(start)"
    }

    /// The columns that are lists, structs, maps or unions, with how to read them.
    private lazy var nestedColumns: [(index: Int, shape: TypeShape)] = columns.enumerated().compactMap { index, column in
        let shape = TypeShape(column.typeName)
        return shape.kind == nil ? nil : (index, shape)
    }
    /// The select list that gives those columns with every leaf as text.
    private func nestedSelect(_ wanted: [(index: Int, shape: TypeShape)]) -> String {
        wanted.map { "CAST(d.\(sqlIdentifier(storeColumns[$0.index])) AS \($0.shape.castType))" }.joined(separator: ", ")
    }

    func page(offset: Int, count: Int) async throws -> ResultPage {
        try await page(offset: offset, count: count, structured: false)
    }

    func page(offset: Int, count: Int, structured: Bool) async throws -> ResultPage {
        try await page(offset: offset, count: count, structured: structured, textLimit: ResultPage.defaultTextLimit)
    }

    /// The columns whose text can be long: everything but numbers, dates and times, booleans.
    private lazy var longColumns: [Int] = columns.indices.filter { index in
        switch columns[index].typeClass {
        case .number: return columns[index].typeName == "BIGNUM"
        case .boolean, .temporal: return false
        default: return columns[index].typeName != "UUID"
        }
    }

    func page(offset: Int, count: Int, structured: Bool, textLimit: Int?) async throws -> ResultPage {
        guard let (table, order) = tables(), !instance.isClosed else { throw EngineError.closed }
        let start = max(0, offset)
        let take = max(0, min(count, rowCount - start))
        guard take > 0, !columns.isEmpty else { return ResultPage(offset: start, columnCount: columns.count, cells: []) }
        // Cut in the store, so that a long value is not carried here to be cut: the texts of
        // the columns that can be long, to the limit, and after them how long each is whole.
        let long = textLimit == nil ? [] : longColumns
        var select = "COLUMNS(d.*)::VARCHAR"
        if let textLimit, !long.isEmpty {
            let names = storeColumns.map { "d.\(sqlIdentifier($0))::VARCHAR" }
            select = (names.indices.map { long.contains($0) ? "left(\(names[$0]), \(max(0, textLimit)))" : names[$0] } + long.map { "length(\(names[$0]))::VARCHAR" }).joined(separator: ", ")
        }
        let sql = rowsSQL(select, table: table, order: order, start: start, take: take)
        let nested = structured ? nestedColumns : []
        let nestedSQL = nested.isEmpty ? nil : rowsSQL(nestedSelect(nested), table: table, order: order, start: start, take: take)
        let width = columns.count
        return try await instance.reader.perform { connection in
            do {
                let rows = try connection.execute(sql)
                var values: [Int: [NestedValue]] = [:]
                if let nestedSQL {
                    let read = try connection.executeNested(nestedSQL, shapes: nested.map(\.shape), bounds: .page)
                    for (position, column) in nested.enumerated() { values[column.index] = read[position] }
                }
                guard let textLimit, !long.isEmpty else { return ResultPage(offset: start, columnCount: width, cells: rows.cells, structured: values) }
                // Each row: the cells, then the lengths of the long columns.
                let stride = width + long.count
                var cells: [String?] = []
                var lengths: [Int: Int] = [:]
                cells.reserveCapacity(take * width)
                for row in 0..<(rows.cells.count / stride) {
                    cells.append(contentsOf: rows.cells[(row * stride)..<(row * stride + width)])
                    for (position, column) in long.enumerated() {
                        if let length = rows.cells[row * stride + width + position].flatMap({ Int($0) }), length > textLimit { lengths[row * width + column] = length }
                    }
                }
                return ResultPage(offset: start, columnCount: width, cells: cells, structured: values, fullLengths: lengths)
            } catch let error as NativeError {
                throw EngineError.sql(SQLErrorParser.parse(error.text, sql: sql))
            }
        }
    }

    func cell(row: Int, column: Int) async throws -> NestedValue {
        guard let (table, order) = tables(), !instance.isClosed else { throw EngineError.closed }
        guard columns.indices.contains(column), row >= 0, row < rowCount else { return .null }
        if let nested = nestedColumns.first(where: { $0.index == column }) {
            let sql = rowsSQL(nestedSelect([nested]), table: table, order: order, start: row, take: 1)
            return try await instance.reader.perform { connection in
                do { return try connection.executeNested(sql, shapes: [nested.shape], bounds: .cell).first?.first ?? .null } catch let error as NativeError {
                    throw EngineError.sql(SQLErrorParser.parse(error.text, sql: sql))
                }
            }
        }
        // Not nested: the text of the one cell, at the bound a leaf of a nested value has (its beginning and "…"
        // when it is longer: `NestedValue.isCut`). A page without a limit has the whole of it.
        let text = "d.\(sqlIdentifier(storeColumns[column]))::VARCHAR", bound = NestedBounds.cell.textLength
        let sql = rowsSQL("CASE WHEN length(\(text)) > \(bound) THEN left(\(text), \(bound)) || '…' ELSE \(text) END", table: table, order: order, start: row, take: 1)
        let kind = TypeShape.scalarKind(columns[column].typeName)
        return try await instance.reader.perform { connection in
            do {
                guard let text = try connection.execute(sql).cells.first.flatMap({ $0 }) else { return .null }
                return .scalar(text: text, kind: kind)
            } catch let error as NativeError {
                throw EngineError.sql(SQLErrorParser.parse(error.text, sql: sql))
            }
        }
    }

    func sorted(by keys: [SortKey]) async throws -> ResultHandle {
        guard let (table, _) = tables(), !instance.isClosed else { throw EngineError.closed }
        let subset = rowSubset
        let valid = keys.filter { storeColumns.indices.contains($0.column) }
        if valid.isEmpty {
            // The original order: of all rows, or of the rows that passed the filter.
            return StoreResult(instance: instance, data: table, order: subset, columns: columns, storeColumns: storeColumns, rowCount: rowCount, isComplete: isComplete,
                               statistics: localStatistics, subset: subset)
        }
        // The row id last: rows that are equal in the keys keep the result's own order.
        let terms = valid.map { "d.\(sqlIdentifier(storeColumns[$0.column])) \($0.ascending ? "ASC" : "DESC") NULLS LAST" }
        let name = instance.newStoreTable("o")
        let select = subset.map { "SELECT p.r AS r FROM \($0.qualified) p JOIN \(table.qualified) d ON d.rowid = p.r ORDER BY \((terms + ["p.rowid"]).joined(separator: ", "))" }
            ?? "SELECT d.rowid AS r FROM \(table.qualified) d ORDER BY \((terms + ["d.rowid"]).joined(separator: ", "))"
        let sql = "CREATE TABLE \(LocalInstance.storeTable(name)) AS \(select)"
        let instance = self.instance
        let rows = rowCount
        // (On a connection of its own: a sort the user asked for does not wait for statistics.)
        let bytes: Int = try await instance.sorter.perform { connection in
            do { _ = try connection.execute(sql) } catch let error as NativeError {
                instance.dropStoreTable(name)
                if SQLErrorParser.isInterrupt(error.text) { throw CancellationError() }
                throw EngineError.sql(SQLErrorParser.parse(error.text, sql: sql))
            }
            return LocalInstance.storeTableBytes(connection, table: name, rows: rows, columns: 1)
        }
        return StoreResult(instance: instance, data: table, order: StoreTable(instance: instance, name: name, byteSize: bytes), columns: columns, storeColumns: storeColumns,
                           rowCount: rowCount, isComplete: isComplete, statistics: localStatistics, subset: subset)
    }

    func filtered(by filter: ResultFilter, onProgress: (@Sendable (QueryProgress) -> Void)?) async throws -> ResultHandle {
        guard let (table, order) = tables(), !instance.isClosed else { throw EngineError.closed }
        if filter.isEmpty {
            return StoreResult(instance: instance, data: table, order: order, columns: columns, storeColumns: storeColumns, rowCount: rowCount, isComplete: isComplete,
                               statistics: localStatistics, subset: rowSubset)
        }
        for (index, condition) in filter.conditions.enumerated() where !columns.indices.contains(condition.column) {
            throw ResultFilterError(condition: index, reason: .noSuchColumn, message: "The result has no column \(condition.column + 1).")
        }
        // The same text that `sqlPredicate` gives, over the store's own names of the columns.
        let parts = filter.sqlParts(names: storeColumns.map { "d." + sqlIdentifier($0) }, columns: columns)
        let conditions = parts.conditions.map { $0 ?? "true" }
        let predicate = (conditions + (parts.search.map { [$0] } ?? [])).joined(separator: " AND ")
        let name = instance.newStoreTable("f")
        // The rows that pass, in this handle's order: a list of row ids, as a sorted handle has one.
        let select = order.map { "SELECT p.r AS r FROM \($0.qualified) p JOIN \(table.qualified) d ON d.rowid = p.r WHERE \(predicate) ORDER BY p.rowid" }
            ?? "SELECT d.rowid AS r FROM \(table.qualified) d WHERE \(predicate)"
        let sql = "CREATE TABLE \(LocalInstance.storeTable(name)) AS \(select)"
        let instance = self.instance
        let cancelled = CancelFlag()
        let started = monotonicSeconds()
        let tests = filter.conditions.map(\.test), paths = filter.conditions.map { !$0.path.isEmpty }
        let (matched, bytes): (Int, Int) = try await withTaskCancellationHandler {
            try await instance.sorter.perform { connection in
                // Each condition by itself first, so that what is wrong is known by its place and kind.
                func check(_ sql: String, _ index: Int?) throws {
                    do { _ = try connection.execute("SELECT (\(sql)) FROM \(table.qualified) d LIMIT 1") } catch let error as NativeError {
                        let parsed = SQLErrorParser.parse(error.text, sql: sql)
                        var reason = ResultFilterError.Reason.wrongType
                        if let index {
                            switch (parsed.type, tests[index]) {
                            case (_, .matches): reason = parsed.type == "Binder" ? (paths[index] ? .badPath : .wrongType) : .badPattern
                            case ("Conversion", .isTrue), ("Conversion", .isFalse): reason = .wrongType
                            case ("Conversion", _), ("Invalid Input", _), ("Out of Range", _): reason = .badValue
                            case ("Binder", _), ("Catalog", _): reason = paths[index] ? .badPath : .wrongType
                            default: reason = .wrongType
                            }
                        }
                        throw ResultFilterError(condition: index, reason: reason, message: parsed.message)
                    }
                }
                for (index, condition) in conditions.enumerated() { try check(condition, index) }
                if let search = parts.search { try check(search, nil) }
                do {
                    let created = try connection.execute(sql, tick: {
                        if let onProgress {
                            let (percentage, done, total) = connection.progress()
                            onProgress(QueryProgress(fraction: percentage < 0 ? nil : min(1, percentage / 100), rowsProcessed: done, totalRows: total, elapsed: monotonicSeconds() - started))
                        }
                        return !cancelled.isSet
                    })
                    let count = created.cells.first.flatMap { $0 }.flatMap { Int($0) } ?? created.rowsChanged
                    return (count, LocalInstance.storeTableBytes(connection, table: name, rows: count, columns: 1))
                } catch let error as NativeError {
                    instance.dropStoreTable(name)
                    if cancelled.isSet || SQLErrorParser.isInterrupt(error.text) { throw CancellationError() }
                    throw EngineError.sql(SQLErrorParser.parse(error.text, sql: sql))
                }
            }
        } onCancel: {
            cancelled.set()
            instance.sorter.connection.interrupt()
        }
        let index = StoreTable(instance: instance, name: name, byteSize: bytes)
        // Statistics of a filtered handle are about the rows that passed.
        let statistics = LocalStatistics(instance: instance, table: table, columns: columns, storeColumns: storeColumns, rowCount: matched, isComplete: isComplete, subset: index)
        return StoreResult(instance: instance, data: table, order: index, columns: columns, storeColumns: storeColumns, rowCount: matched, isComplete: isComplete,
                           statistics: statistics, subset: index)
    }

    func dispose() {
        let table: StoreTable? = lock.withLock {
            defer { data = nil; order = nil; subset = nil }
            return data
        }
        // Disposing of a kept result takes it out of the store for good.
        if let table, let persistentID {
            table.discard()
            instance.forgetKept(persistentID)
        }
    }
}

// MARK: statistics

/// The three stages over a table of the result store, on the instance's analysis connection.
final class LocalStatistics: ColumnStatistics, @unchecked Sendable {
    /// Above this many rows the stages look at a random sample of `sampleRows` rows.
    static let sampleAbove = 20_000_000
    static let sampleRows = 1_000_000

    private let instance: LocalInstance
    /// Not kept alive by the statistics: once every handle of the rows is disposed of, they are gone.
    private weak var table: StoreTable?
    private let columns: [ResultColumn]
    private let storeColumns: [String]
    private let rowCount: Int
    let basis: StatisticsBasis
    /// For a filtered handle: the row ids (column `r`) of the rows the statistics are about.
    private weak var subset: StoreTable?
    private let isSubset: Bool

    private let lock = NSLock()
    private var sample: StoreTable?
    private var cachedSummary: [ColumnSummary]?
    /// By number of bins, then by column; `nil` for a column that has none.
    private var cachedHistograms: [Int: [Int: ColumnHistogram?]] = [:]
    private var cachedTop: [Int: [ColumnTopValues]] = [:]
    private var running = false
    private var cancelRequested = false

    init(instance: LocalInstance, table: StoreTable, columns: [ResultColumn], storeColumns: [String], rowCount: Int, isComplete: Bool, subset: StoreTable? = nil) {
        self.subset = subset
        isSubset = subset != nil
        self.instance = instance
        self.table = table
        self.columns = columns
        self.storeColumns = storeColumns
        self.rowCount = rowCount
        if rowCount > LocalStatistics.sampleAbove {
            basis = .sample(rows: LocalStatistics.sampleRows, of: rowCount)
        } else {
            basis = isComplete ? .allRows(rowCount) : .firstRows(rowCount)
        }
    }

    /// The rows the statistics are about.
    private var basisRows: Int {
        if case .sample(let rows, _) = basis { return rows }
        return rowCount
    }

    func cancel() {
        let active: Bool = lock.withLock {
            if running { cancelRequested = true }
            return running
        }
        if active { instance.analysis.connection.interrupt() }
    }

    /// Runs `body` as "the stage that is running" on the analysis connection.
    private func stage<T>(_ body: @escaping (_ query: (String) throws -> NativeRows, _ source: String) throws -> T) async throws -> T {
        guard !instance.isClosed, let table else { throw EngineError.closed }
        return try await instance.analysis.perform { [self] connection in
            lock.withLock { running = true; cancelRequested = false }
            defer { lock.withLock { running = false } }
            let query: (String) throws -> NativeRows = { [self] sql in
                do {
                    return try connection.execute(sql, tick: { [self] in !lock.withLock { cancelRequested } })
                } catch let error as NativeError {
                    if lock.withLock({ cancelRequested }) || SQLErrorParser.isInterrupt(error.text) { throw CancellationError() }
                    throw EngineError.sql(SQLErrorParser.parse(error.text, sql: sql))
                }
            }
            // A large result is sampled once; the stages then all look at the same sample.
            var source = table.qualified
            if isSubset {
                guard let subset else { throw EngineError.closed }
                source = "(SELECT d.* FROM \(table.qualified) d JOIN \(subset.qualified) p ON d.rowid = p.r) AS passed"
            }
            let whole = source
            if case .sample(let rows, _) = basis {
                if let existing = lock.withLock({ sample }) {
                    source = existing.qualified
                } else {
                    let name = instance.newStoreTable("s")
                    do {
                        _ = try query("CREATE TABLE \(LocalInstance.storeTable(name)) AS SELECT * FROM \(whole) USING SAMPLE reservoir(\(rows) ROWS)")
                    } catch {
                        instance.dropStoreTable(name)
                        throw error
                    }
                    let made = StoreTable(instance: instance, name: name)
                    lock.withLock { sample = made }
                    source = made.qualified
                }
            }
            return try body(query, source)
        }
    }

    private func name(_ column: Int) -> String { sqlIdentifier(storeColumns[column]) }
    /// Whether smallest and largest make sense for the column.
    private func isOrdered(_ column: Int) -> Bool {
        switch columns[column].typeClass {
        case .nested, .binary: return false
        default: return true
        }
    }

    // Stage 1

    /// How many columns one statement of the summary is about.
    static let summaryColumnsAtOnce = 64

    func summary() async throws -> [ColumnSummary] {
        if let cached = lock.withLock({ cachedSummary }) { return cached }
        guard !columns.isEmpty else { return [] }
        let columns = self.columns
        let result: [ColumnSummary] = try await stage { [self] query, source in
            // Per column the non-NULL count, the number of distinct values (approximate where the rows are many),
            // and where they make sense smallest, largest and mean. A limited number of columns in one statement:
            // one statement about a thousand columns goes deeper into DuckDB than a thread of a queue has room for.
            // Counted where every row is looked at and there are not too many; estimated otherwise.
            let exact: Bool
            if case .allRows(let rows) = basis { exact = rows <= ColumnSummary.exactDistinctRowLimit } else { exact = false }
            var out: [ColumnSummary] = []
            out.reserveCapacity(columns.count)
            for start in stride(from: 0, to: columns.count, by: Self.summaryColumnsAtOnce) {
                var parts = ["count(*)::VARCHAR"]
                var layout: [(column: Int, count: Int, distinct: Int, minimum: Int?, maximum: Int?, mean: Int?)] = []
                for index in start..<min(start + Self.summaryColumnsAtOnce, columns.count) {
                    let c = name(index)
                    var entry: (column: Int, count: Int, distinct: Int, minimum: Int?, maximum: Int?, mean: Int?) = (index, parts.count, parts.count + 1, nil, nil, nil)
                    parts.append("count(\(c))::VARCHAR")
                    parts.append(exact ? "count(DISTINCT \(c))::VARCHAR" : "approx_count_distinct(\(c))::VARCHAR")
                    if isOrdered(index) {
                        entry.minimum = parts.count; parts.append("min(\(c))::VARCHAR")
                        entry.maximum = parts.count; parts.append("max(\(c))::VARCHAR")
                    }
                    if columns[index].typeClass == .number {
                        entry.mean = parts.count; parts.append("avg(TRY_CAST(\(c) AS DOUBLE))::VARCHAR")       // (TRY: a number beyond a double's range has no mean, and fails nobody else's)
                    }
                    layout.append(entry)
                }
                let rows = try query("SELECT \(parts.joined(separator: ", ")) FROM \(source)")
                let total = Int(rows.cell(0, 0) ?? "") ?? 0
                for entry in layout {
                    let present = Int(rows.cell(0, entry.count) ?? "") ?? 0
                    out.append(ColumnSummary(column: entry.column, rowCount: total, nullCount: total - present,
                                             approximateDistinctCount: min(present, Int(rows.cell(0, entry.distinct) ?? "") ?? 0),
                                             minimum: entry.minimum.flatMap { rows.cell(0, $0) }, maximum: entry.maximum.flatMap { rows.cell(0, $0) },
                                             mean: entry.mean.flatMap { rows.cell(0, $0) }.flatMap { Double($0) }.flatMap { $0.isFinite ? $0 : nil }, isDistinctCountExact: exact))
                }
            }
            return out
        }
        lock.withLock { cachedSummary = result }
        return result
    }

    // Stage 2

    /// The column as a number: numbers themselves, dates and timestamps as seconds since 1970.
    private func numeric(_ column: Int) -> String? {
        let c = name(column)
        switch columns[column].typeClass {
        case .number: return "TRY_CAST(\(c) AS DOUBLE)"
        case .temporal:
            let type = columns[column].typeName.uppercased()
            return type == "DATE" || type.hasPrefix("TIMESTAMP") ? "epoch(\(c))::DOUBLE" : nil
        default: return nil
        }
    }

    /// Seconds since 1970 as DuckDB writes a day or a moment: in its calendar (the one of
    /// today counted back without the days left out in 1582), the years before the year 1
    /// marked as it marks them. What is no moment DuckDB has is written as the number.
    static func dateText(seconds: Double, withTime: Bool) -> String {
        guard seconds.isFinite, abs(seconds) < 1e16 else { return String(format: "%.6g", seconds) }
        let whole = Int(seconds.rounded(.down))
        let day = whole >= 0 ? whole / 86_400 : -((-whole + 86_399) / 86_400)
        let second = whole - day * 86_400
        // (Days to a date of the calendar: eras of 400 years, each of 146,097 days.)
        let shifted = day + 719_468
        let era = (shifted >= 0 ? shifted : shifted - 146_096) / 146_097
        let dayOfEra = shifted - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let part = (5 * dayOfYear + 2) / 153
        let month = part < 10 ? part + 3 : part - 9
        let year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
        var text = String(format: "%04d-%02d-%02d", year > 0 ? year : 1 - year, month, dayOfYear - (153 * part + 2) / 5 + 1)
        if withTime { text += String(format: " %02d:%02d:%02d", second / 3_600, second / 60 % 60, second % 60) }
        return year > 0 ? text : text + " (BC)"
    }

    private func label(_ bound: Double, column: Int, span: Double) -> String {
        if columns[column].typeClass == .temporal {
            return LocalStatistics.dateText(seconds: bound, withTime: !(columns[column].typeName.uppercased() == "DATE" || span >= 86_400 * 40))
        }
        return String(format: "%.6g", bound)
    }

    func histograms(binCount: Int) async throws -> [ColumnHistogram] {
        try await histograms(binCount: binCount, columns: Array(columns.indices))
    }

    /// A number as SQL (Swift writes doubles so that they read back exactly).
    private static func literal(_ value: Double) -> String { "(\(value))" }
    /// "{0=100, 3=7}", the text of what histogram() gives for a column of bin numbers.
    private static func binCounts(_ text: String?, bins: Int) -> [Int] {
        var counts = [Int](repeating: 0, count: bins)
        guard let text, text.count > 2 else { return counts }
        for entry in text.dropFirst().dropLast().split(separator: ",") {
            let pair = entry.split(separator: "=")
            if pair.count == 2, let bin = Int(pair[0].trimmingCharacters(in: .whitespaces)), counts.indices.contains(bin) { counts[bin] = Int(pair[1].trimmingCharacters(in: .whitespaces)) ?? 0 }
        }
        return counts
    }

    func histograms(binCount: Int, columns only: [Int]) async throws -> [ColumnHistogram] {
        let bins = max(1, min(binCount, 1000))
        let wanted = Set(only).sorted().compactMap { index in columns.indices.contains(index) ? numeric(index).map { (index: index, expression: $0) } : nil }
        let missing = wanted.filter { item in lock.withLock { cachedHistograms[bins]?[item.index] == nil } }
        if !missing.isEmpty {
            let computed: [Int: ColumnHistogram?] = try await stage { [self] query, source in
                var out: [Int: ColumnHistogram?] = [:]
                // Many columns in one pass over the rows, and a limited number in one statement.
                // When a statement fails (one column with a value DuckDB cannot convert), its
                // columns are asked one by one, and only the one at fault goes without.
                func each<T>(_ items: [T], _ sql: ([T]) -> String, _ take: ([T], NativeRows) -> Void) throws {
                    guard !items.isEmpty else { return }
                    do { take(items, try query(sql(items))) } catch is CancellationError { throw CancellationError() } catch {
                        guard items.count > 1 else { return }
                        for item in items {
                            do { take([item], try query(sql([item]))) } catch is CancellationError { throw CancellationError() } catch {}
                        }
                    }
                }
                for start in stride(from: 0, to: missing.count, by: 64) {
                    let batch = Array(missing[start..<min(start + 64, missing.count)])
                    for item in batch { out[item.index] = .some(nil) }
                    // Smallest and largest finite value of each.
                    var bounds: [Int: (low: Double, high: Double)] = [:]
                    try each(batch, { items in
                        "SELECT " + items.map { "min(\($0.expression)) FILTER (isfinite(\($0.expression)))::VARCHAR, max(\($0.expression)) FILTER (isfinite(\($0.expression)))::VARCHAR" }.joined(separator: ", ") + " FROM \(source)"
                    }, { items, rows in
                        for (position, item) in items.enumerated() {
                            if let low = rows.cell(0, position * 2).flatMap({ Double($0) }), let high = rows.cell(0, position * 2 + 1).flatMap({ Double($0) }), low.isFinite, high.isFinite {
                                bounds[item.index] = (low, high)
                            }
                        }
                    })
                    // The bin of every value, counted. (Divided before subtracting: the span of a column can be more than a double holds.)
                    let spread = batch.compactMap { item -> (index: Int, sql: String, low: Double, high: Double, width: Double)? in
                        guard let (low, high) = bounds[item.index] else { return nil }
                        let width = high / Double(bins) - low / Double(bins)
                        let e = item.expression
                        let sql = width > 0 && width.isFinite
                            ? "histogram(CASE WHEN isfinite(\(e)) THEN least(greatest(floor(\(e) / \(LocalStatistics.literal(width)) - \(LocalStatistics.literal(low / width))), 0), \(bins - 1))::INTEGER END)::VARCHAR"
                            : "(count(*) FILTER (isfinite(\(e))))::VARCHAR"
                        return (item.index, sql, low, high, width)
                    }
                    try each(spread, { items in "SELECT " + items.map(\.sql).joined(separator: ", ") + " FROM \(source)" }, { [self] items, rows in
                        for (position, item) in items.enumerated() {
                            let spreads = item.width > 0 && item.width.isFinite
                            let counts = spreads ? LocalStatistics.binCounts(rows.cell(0, position), bins: bins) : [Int(rows.cell(0, position) ?? "") ?? 0]
                            out[item.index] = ColumnHistogram(column: item.index, bins: counts.enumerated().map { bin, count in
                                // (Between the ends by parts, for the same reason.)
                                let part = Double(bin + 1) / Double(counts.count)
                                let bound = spreads ? (bin == counts.count - 1 ? item.high : item.low * (1 - part) + item.high * part) : item.high
                                return ColumnHistogram.Bin(upperBound: bound, label: self.label(bound, column: item.index, span: item.high - item.low), count: count)
                            }, lowLabel: self.label(item.low, column: item.index, span: item.high - item.low))
                        }
                    })
                }
                return out
            }
            lock.withLock { cachedHistograms[bins, default: [:]].merge(computed) { _, new in new } }
        }
        return lock.withLock { wanted.compactMap { cachedHistograms[bins]?[$0.index] ?? nil } }
    }

    // Stage 3

    /// The most characters of a frequent value that are kept: a card shows a line of each.
    static let topValueLength = 1000

    func topValues(limit: Int) async throws -> [ColumnTopValues] {
        let limit = max(1, min(limit, 1000))
        if let cached = lock.withLock({ cachedTop[limit] }) { return cached }
        // Text, booleans, enums and the like always; numbers and dates only when they have few
        // different values (a status code, a year), which stage 1 knows.
        let summaries = try await summary()
        let wanted = columns.indices.filter { index in
            switch columns[index].typeClass {
            case .text, .boolean, .other: return true
            case .number, .temporal: return summaries[index].approximateDistinctCount <= 24 && summaries[index].approximateDistinctCount > 0
            case .nested, .binary: return false
            }
        }
        guard !wanted.isEmpty else { return [] }
        let total = basisRows
        let result: [ColumnTopValues] = try await stage { [self] query, source in
            try wanted.map { index in
                let c = name(index)
                // The few that are kept are cut in the engine: whole, texts of megabytes stayed for as long as the result.
                let bound = Self.topValueLength
                let rows = try query("SELECT CASE WHEN length(\(c)::VARCHAR) > \(bound) THEN left(\(c)::VARCHAR, \(bound)) || '…' ELSE \(c)::VARCHAR END, count(*)::VARCHAR AS n FROM \(source) GROUP BY \(c) ORDER BY count(*) DESC, \(c) NULLS LAST LIMIT \(limit)")
                let entries = (0..<rows.rowCount).map { ColumnTopValues.Entry(value: rows.cell($0, 0), count: Int(rows.cell($0, 1) ?? "") ?? 0) }
                let known = summaries[index].rowCount > 0 ? summaries[index].rowCount : total
                return ColumnTopValues(column: index, entries: entries, otherCount: max(0, known - entries.reduce(0) { $0 + $1.count }))
            }
        }
        lock.withLock { cachedTop[limit] = result }
        return result
    }
}

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
