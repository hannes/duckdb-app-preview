// The thin layer over DuckDB's stable C API (duckdb.h). Internal: nothing here is part of the
// contract. Every function used was verified against the 2.0.1 header and library.
internal import CDuckDB
import Foundation

func monotonicSeconds() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

/// "'it''s'": a SQL string literal.
func sqlLiteral(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "''", options: .literal) + "'" }
/// "\"my \"\"table\"\"\"": a SQL identifier, always quoted.
func sqlIdentifier(_ name: String) -> String { "\"" + name.replacingOccurrences(of: "\"", with: "\"\"", options: .literal) + "\"" }

enum Native {
    /// Statically linked extensions are registered once, before the first database is opened.
    static let registered: Bool = {
        var ok = true
        ok = duckdb_register_static_extension(duckdb_extension_core_functions_describe) == 0 && ok
        ok = duckdb_register_static_extension(duckdb_extension_autocomplete_describe) == 0 && ok
        ok = duckdb_register_static_extension(duckdb_extension_icu_describe) == 0 && ok
        ok = duckdb_register_static_extension(duckdb_extension_json_describe) == 0 && ok
        ok = duckdb_register_static_extension(duckdb_extension_parquet_describe) == 0 && ok
        ok = duckdb_register_static_extension(duckdb_extension_httpfs_describe) == 0 && ok
        ok = duckdb_register_static_extension(duckdb_extension_fts_describe) == 0 && ok
        ok = duckdb_register_static_extension(duckdb_extension_loadable_extensions_describe) == 0 && ok
        ok = duckdb_register_static_extension(duckdb_extension_httplib_describe) == 0 && ok
        return ok
    }()

    /// "v2.0.1" as the library says it.
    static var libraryVersion: String { String(cString: duckdb_library_version()) }
}

/// An open database instance.
final class NativeDatabase: @unchecked Sendable {
    private var handle: duckdb_database?
    private let lock = NSLock()

    /// Throws the message DuckDB gives for a failed open.
    init(path: String?, settings: [(String, String)]) throws {
        guard Native.registered else { throw EngineError.failed("DuckDB's built-in extensions could not be registered.") }
        var config: duckdb_config?
        guard duckdb_create_config(&config) == DuckDBSuccess else { throw EngineError.failed("DuckDB could not create a configuration.") }
        defer { duckdb_destroy_config(&config) }
        for (name, value) in settings {
            guard duckdb_set_config(config, name, value) == DuckDBSuccess else {
                throw EngineError.failed("DuckDB does not accept the setting \(name) = \(value).")
            }
        }
        var message: UnsafeMutablePointer<CChar>?
        if duckdb_open_ext(path, &handle, config, &message) != DuckDBSuccess {
            let text = message.map { String(cString: $0) } ?? "The database could not be opened."
            duckdb_free(message)
            throw NativeOpenError(message: text)
        }
    }

    func connect() throws -> NativeConnection {
        lock.lock(); defer { lock.unlock() }
        guard handle != nil else { throw EngineError.closed }
        var connection: duckdb_connection?
        guard duckdb_connect(handle, &connection) == DuckDBSuccess, connection != nil else { throw EngineError.failed("DuckDB could not open a connection.") }
        return NativeConnection(connection)
    }

    /// Releases the instance. The file is free once every connection is closed as well.
    /// (Not once the process is leaving, on whatever thread an object happens to be let go
    /// of then: DuckDB's own globals may be gone already; see `ExitGuard`.)
    func close() {
        guard ExitGuard.shared.begin() else { return }
        defer { ExitGuard.shared.end() }
        lock.lock(); defer { lock.unlock() }
        if handle != nil { duckdb_close(&handle) }
    }
    deinit { close() }
}

struct NativeOpenError: Error { let message: String }

/// The text DuckDB gave for a failed statement, as it came (JSON when errors_as_json is on).
struct NativeError: Error { let text: String }

/// What a statement returned, read into memory.
struct NativeRows {
    var names: [String] = []
    var types: [duckdb_type] = []
    /// Row after row.
    var cells: [String?] = []
    var rowsChanged: Int = 0
    /// QUERY_RESULT, CHANGED_ROWS or NOTHING.
    var returnType: duckdb_result_type = DUCKDB_RESULT_TYPE_INVALID
    /// False when reading stopped at the caller's limit.
    var complete = true
    var columnCount: Int { names.count }
    var rowCount: Int { names.isEmpty ? 0 : cells.count / names.count }
    func cell(_ row: Int, _ column: Int) -> String? { cells[row * names.count + column] }
}

/// What a prepared statement says about itself.
struct NativePrepared {
    var type: duckdb_statement_type
    var columnNames: [String]
    var columnTypes: [duckdb_type]
    /// How each column is kept in the result store.
    var storeTypes: [NativeColumnType] = []
}

/// One connection. NOT thread-safe by itself: its owner calls it from one serial queue, except
/// `interrupt()` and `progress()`, which DuckDB allows from any thread while a statement runs.
final class NativeConnection: @unchecked Sendable {
    private var handle: duckdb_connection?
    /// Guards `handle` against a close while another thread interrupts or asks for progress.
    private let lock = NSLock()

    init(_ handle: duckdb_connection?) { self.handle = handle }

    func close() {
        guard ExitGuard.shared.begin() else { return }
        defer { ExitGuard.shared.end() }
        lock.lock(); defer { lock.unlock() }
        if handle != nil { duckdb_disconnect(&handle) }
    }
    deinit { close() }

    var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return handle != nil }
    /// For extensions of this class: the connection's handle, or "closed".
    func withHandle<T>(_ body: (duckdb_connection?) throws -> T) throws -> T {
        guard handle != nil else { throw EngineError.closed }
        return try body(handle)
    }

    func interrupt() {
        lock.lock(); defer { lock.unlock() }
        if handle != nil { duckdb_interrupt(handle) }
    }

    /// (percentage 0...100 or -1, rows processed, rows in total)
    func progress() -> (Double, UInt64, UInt64) {
        lock.lock(); defer { lock.unlock() }
        guard handle != nil else { return (-1, 0, 0) }
        let p = duckdb_query_progress(handle)
        return (p.percentage, p.rows_processed, p.total_rows_to_process)
    }

    /// Prepares without running.
    func prepare(_ sql: String) throws -> NativePrepared {
        guard handle != nil else { throw EngineError.closed }
        var statement: duckdb_prepared_statement?
        defer { duckdb_destroy_prepare(&statement) }
        guard try DeepStack.run({ duckdb_prepare(handle, sql, &statement) }) == DuckDBSuccess else {
            throw NativeError(text: duckdb_prepare_error(statement).map { String(cString: $0) } ?? "The statement could not be prepared.")
        }
        var names: [String] = [], types: [duckdb_type] = [], storeTypes: [NativeColumnType] = []
        // (For a statement without rows DuckDB reports one column, "Count" or "Success".)
        for index in 0..<duckdb_prepared_statement_column_count(statement) {
            var logical = duckdb_prepared_statement_column_logical_type(statement, index)
            storeTypes.append(NativeType.describe(logical))
            duckdb_destroy_logical_type(&logical)
            names.append(duckdb_prepared_statement_column_name(statement, index).map { p in
                defer { duckdb_free(UnsafeMutableRawPointer(mutating: p)) }
                return String(cString: p)
            } ?? "")
            types.append(duckdb_prepared_statement_column_type(statement, index))
        }
        return NativePrepared(type: duckdb_prepared_statement_type(statement), columnNames: names, columnTypes: types, storeTypes: storeTypes)
    }

    /// Runs a statement to its end on the calling thread and reads at most `maxRows` rows.
    ///
    /// The statement is driven in small tasks (duckdb_pending_execute_task), so that between
    /// two of them `tick` is called: it returns false to have the statement interrupted. A
    /// statement cannot be stopped more gently than that; the error is then DuckDB's INTERRUPT.
    func execute(_ sql: String, maxRows: Int = .max, tick: (() -> Bool)? = nil) throws -> NativeRows {
        guard handle != nil else { throw EngineError.closed }
        var statement: duckdb_prepared_statement?
        defer { duckdb_destroy_prepare(&statement) }
        guard try DeepStack.run({ duckdb_prepare(handle, sql, &statement) }) == DuckDBSuccess else {
            throw NativeError(text: duckdb_prepare_error(statement).map { String(cString: $0) } ?? "The statement could not be prepared.")
        }
        var pending: duckdb_pending_result?
        defer { duckdb_destroy_pending(&pending) }
        guard duckdb_pending_prepared(statement, &pending) == DuckDBSuccess else {
            throw NativeError(text: duckdb_pending_error(pending).map { String(cString: $0) } ?? "The statement could not be started.")
        }
        var interrupted = false
        while true {
            let state = duckdb_pending_execute_task(pending)
            if state == DUCKDB_PENDING_ERROR {
                throw NativeError(text: duckdb_pending_error(pending).map { String(cString: $0) } ?? "The statement failed.")
            }
            if duckdb_pending_execution_is_finished(state) { break }
            if let tick, !tick() { interrupted = true }
            // An interrupt that arrives before execution has properly started can be lost: ask again.
            if interrupted { duckdb_interrupt(handle) }
            // Nothing for this thread to do right now (the worker threads are busy): do not spin.
            if state == DUCKDB_PENDING_NO_TASKS_AVAILABLE { usleep(500) }
        }
        var result = duckdb_result()
        defer { duckdb_destroy_result(&result) }
        guard duckdb_execute_pending(pending, &result) == DuckDBSuccess else {
            throw NativeError(text: duckdb_result_error(&result).map { String(cString: $0) } ?? "The statement failed.")
        }
        return NativeConnection.read(&result, maxRows: maxRows)
    }

    /// The operators of the statement this connection completed last, when profiling is on
    /// (`SET enable_profiling = 'no_output'`). Only between statements: asked while one runs,
    /// DuckDB hands out a snapshot that it then keeps for good.
    func profile() -> (operators: OperatorProfile, statistics: RunStatistics)? {
        guard handle != nil, let root = duckdb_get_profiling_info(handle) else { return nil }
        var totals: [String: String] = [:]
        let tree = NativeConnection.profileNode(root, totals: &totals, isRoot: true)
        func seconds(_ names: String...) -> Double? { names.lazy.compactMap { totals[$0] }.compactMap(Double.init).first }
        let statistics = RunStatistics(seconds: seconds("latency", "total_time"), cpuSeconds: seconds("cpu_time"), blockedSeconds: seconds("blocked_thread_time"),
                                       rowsReturned: totals["rows_returned"].flatMap { Int($0) }, metrics: totals)
        return (tree, statistics)
    }

    /// The metrics of one node of the profile, by the last word of DuckDB's name of each
    /// ("operator.timing" in one layout, "OPERATOR_TIMING" in another: "timing"). `info`
    /// receives the operator's own description, which is a MAP value, entry by entry.
    private static func metrics(of node: duckdb_profiling_info, info: inout [String: String]) -> [String: String] {
        var values: [String: String] = [:]
        var metrics = duckdb_profiling_info_get_metrics(node)
        guard metrics != nil else { return values }
        defer { duckdb_destroy_value(&metrics) }
        func text(_ value: duckdb_value?) -> String? {
            guard let raw = duckdb_get_varchar(value) else { return nil }
            defer { duckdb_free(raw) }
            return String(cString: raw)
        }
        for index in 0..<duckdb_get_map_size(metrics) {
            var key = duckdb_get_map_key(metrics, index), value = duckdb_get_map_value(metrics, index)
            defer { duckdb_destroy_value(&key); duckdb_destroy_value(&value) }
            guard let name = text(key)?.lowercased() else { continue }
            var short = name.split(separator: ".").last.map(String.init) ?? name
            if short.hasPrefix("operator_") { short = String(short.dropFirst("operator_".count)) }
            if short == "extra_info" {
                // A map of the operator's own facts, when DuckDB hands it out as one.
                let entries = duckdb_get_map_size(value)
                if entries > 0, entries < 1000 {
                    for entry in 0..<entries {
                        var entryKey = duckdb_get_map_key(value, entry), entryValue = duckdb_get_map_value(value, entry)
                        defer { duckdb_destroy_value(&entryKey); duckdb_destroy_value(&entryValue) }
                        if let k = text(entryKey), let v = text(entryValue) { info[k] = v }
                    }
                    continue
                }
            }
            if let string = text(value) { values[short] = string }
        }
        return values
    }

    /// Adds one group of figures of a statement to its totals. DuckDB hands out several groups
    /// (the query, the planner, the optimizer, memory, reading and writing) without their
    /// names, and more than one has a "total_time": the statement's is the one of the group
    /// that also holds its text or its processor time, and no other group's may stand for it
    /// (a planner's 0.1 ms was shown as the time of a query that took 40).
    static func add(group: [String: String], to totals: inout [String: String]) {
        let isQuery = group["sql"] != nil || group["cpu_time"] != nil || group["rows_returned"] != nil
        if isQuery {
            totals.merge(group) { _, new in new }
        } else {
            totals.merge(group.filter { $0.key != "total_time" }) { old, _ in old }
        }
    }

    private static func profileNode(_ node: duckdb_profiling_info, totals: inout [String: String], isRoot: Bool = false) -> OperatorProfile {
        var info: [String: String] = [:]
        let values = metrics(of: node, info: &info)
        var children: [OperatorProfile] = []
        for index in 0..<duckdb_profiling_info_get_child_count(node) {
            guard let child = duckdb_profiling_info_get_child(node, index) else { continue }
            var unused: [String: String] = [:]
            let childValues = metrics(of: child, info: &unused)
            if childValues["name"] == nil, childValues["type"] == nil, duckdb_profiling_info_get_child_count(child) == 0 {
                // Not an operator: a group of figures of the statement as a whole (under the root).
                if isRoot { NativeConnection.add(group: childValues, to: &totals) }
                continue
            }
            children.append(profileNode(child, totals: &totals))
        }
        if isRoot { totals.merge(values.filter { $0.key != "extra_info" }) { old, _ in old } }
        // The description usually comes as the text of a map, "{Key=Value, Key='quoted value'}":
        // taken apart where it has that form, kept whole under "info" where it does not.
        if info.isEmpty, let raw = values["extra_info"], !raw.isEmpty, raw != "{}" { info = ProfileText.fields(raw) ?? ["info": raw] }
        let estimated = info.removeValue(forKey: "Estimated Cardinality").flatMap { Int($0) }
        let name = values["name"] ?? values["type"] ?? ""
        let rows = Int(values["cardinality"] ?? values["intermediate_rows"] ?? values["rows_returned"] ?? "") ?? 0
        return OperatorProfile(name: name, seconds: Double(values["timing"] ?? values["cpu_time"] ?? "") ?? 0, rows: rows,
                               rowsScanned: values["rows_scanned"].flatMap { Int($0) }, details: info, children: children,
                               estimatedRows: estimated, bytes: values["intermediate_size_bytes"].flatMap { Int($0) })
    }

    private static func read(_ result: inout duckdb_result, maxRows: Int) -> NativeRows {
        var rows = NativeRows()
        let columnCount = duckdb_column_count(&result)
        for column in 0..<columnCount {
            rows.names.append(duckdb_column_name(&result, column).map { String(cString: $0) } ?? "")
            rows.types.append(duckdb_column_type(&result, column))
        }
        rows.rowsChanged = Int(duckdb_rows_changed(&result))
        rows.returnType = duckdb_result_return_type(result)
        guard columnCount > 0 else { return rows }
        var count = 0
        while count < maxRows {
            var chunk = duckdb_fetch_chunk(result)
            guard chunk != nil else { return rows }
            defer { duckdb_destroy_data_chunk(&chunk) }
            let size = Int(duckdb_data_chunk_get_size(chunk))
            let take = min(size, maxRows - count)
            let columns = (0..<Int(columnCount)).map { column in
                textOfVector(duckdb_data_chunk_get_vector(chunk, idx_t(column)), type: rows.types[column], count: take)
            }
            rows.cells.reserveCapacity(rows.cells.count + take * columns.count)
            for row in 0..<take {
                for column in columns { rows.cells.append(column[row]) }
            }
            count += take
            if take < size { rows.complete = false; return rows }
        }
        // The limit was reached exactly at a chunk boundary: is there more?
        var next = duckdb_fetch_chunk(result)
        if next != nil {
            if duckdb_data_chunk_get_size(next) > 0 { rows.complete = false }
            duckdb_destroy_data_chunk(&next)
        }
        return rows
    }

    /// The values of a vector as text. The engine asks DuckDB for VARCHAR wherever it reads rows
    /// for display (`COLUMNS(*)::VARCHAR`), so VARCHAR is the case that matters; the plain
    /// number types are read as well, for the engine's own bookkeeping statements and for the
    /// few statements whose rows cannot be cast in SQL (EXPLAIN, CALL, PRAGMA). Anything else
    /// is shown as its type in angle brackets.
    private static func textOfVector(_ vector: duckdb_vector?, type: duckdb_type, count: Int) -> [String?] {
        guard let data = duckdb_vector_get_data(vector) else { return [String?](repeating: nil, count: count) }
        let validity = duckdb_vector_get_validity(vector)
        var out: [String?] = []
        out.reserveCapacity(count)
        func plain<T>(_ kind: T.Type, _ text: (T) -> String) {
            let values = data.assumingMemoryBound(to: T.self)
            for row in 0..<count {
                if let validity, !duckdb_validity_row_is_valid(validity, idx_t(row)) { out.append(nil) } else { out.append(text(values[row])) }
            }
        }
        switch type {
        case DUCKDB_TYPE_VARCHAR:
            let values = data.assumingMemoryBound(to: duckdb_string_t.self)
            for row in 0..<count {
                if let validity, !duckdb_validity_row_is_valid(validity, idx_t(row)) { out.append(nil); continue }
                let length = Int(duckdb_string_t_length(values[row]))
                out.append(String(decoding: UnsafeRawBufferPointer(start: duckdb_string_t_data(values + row), count: length), as: UTF8.self))
            }
        case DUCKDB_TYPE_BOOLEAN: plain(Bool.self) { $0 ? "true" : "false" }
        case DUCKDB_TYPE_TINYINT: plain(Int8.self) { String($0) }
        case DUCKDB_TYPE_SMALLINT: plain(Int16.self) { String($0) }
        case DUCKDB_TYPE_INTEGER: plain(Int32.self) { String($0) }
        case DUCKDB_TYPE_BIGINT: plain(Int64.self) { String($0) }
        case DUCKDB_TYPE_UTINYINT: plain(UInt8.self) { String($0) }
        case DUCKDB_TYPE_USMALLINT: plain(UInt16.self) { String($0) }
        case DUCKDB_TYPE_UINTEGER: plain(UInt32.self) { String($0) }
        case DUCKDB_TYPE_UBIGINT: plain(UInt64.self) { String($0) }
        case DUCKDB_TYPE_FLOAT: plain(Float.self) { String($0) }
        case DUCKDB_TYPE_DOUBLE: plain(Double.self) { String($0) }
        case DUCKDB_TYPE_DATE: plain(Int32.self) { NativeText.date(days: $0) }
        case DUCKDB_TYPE_TIME: plain(Int64.self) { NativeText.time(micros: $0) }
        case DUCKDB_TYPE_TIMESTAMP: plain(Int64.self) { NativeText.timestamp(micros: $0) }
        case DUCKDB_TYPE_TIMESTAMP_S: plain(Int64.self) { NativeText.timestamp(micros: $0 &* 1_000_000) }
        case DUCKDB_TYPE_TIMESTAMP_MS: plain(Int64.self) { NativeText.timestamp(micros: $0 &* 1_000) }
        case DUCKDB_TYPE_TIMESTAMP_NS: plain(Int64.self) { NativeText.timestamp(micros: $0 / 1_000) }
        // Shown in UTC: the session's time zone is not known here.
        case DUCKDB_TYPE_TIMESTAMP_TZ: plain(Int64.self) { NativeText.timestamp(micros: $0) + "+00" }
        case DUCKDB_TYPE_HUGEINT: plain(duckdb_hugeint.self) { NativeText.decimal(lower: $0.lower, upper: $0.upper, scale: 0) }
        case DUCKDB_TYPE_UHUGEINT: plain(duckdb_uhugeint.self) { NativeText.unsigned(lower: $0.lower, upper: $0.upper) }
        case DUCKDB_TYPE_UUID: plain(duckdb_hugeint.self) { NativeText.uuid(lower: $0.lower, upper: $0.upper) }
        case DUCKDB_TYPE_INTERVAL: plain(duckdb_interval.self) { NativeText.interval(months: $0.months, days: $0.days, micros: $0.micros) }
        case DUCKDB_TYPE_BLOB:
            let values = data.assumingMemoryBound(to: duckdb_string_t.self)
            for row in 0..<count {
                if let validity, !duckdb_validity_row_is_valid(validity, idx_t(row)) { out.append(nil); continue }
                let length = Int(duckdb_string_t_length(values[row]))
                out.append(NativeText.blob(UnsafeRawBufferPointer(start: duckdb_string_t_data(values + row), count: length)))
            }
        case DUCKDB_TYPE_DECIMAL:
            var logical = duckdb_vector_get_column_type(vector)
            defer { duckdb_destroy_logical_type(&logical) }
            let scale = Int(duckdb_decimal_scale(logical))
            switch duckdb_decimal_internal_type(logical) {
            case DUCKDB_TYPE_SMALLINT: plain(Int16.self) { NativeText.decimal(Int64($0), scale: scale) }
            case DUCKDB_TYPE_INTEGER: plain(Int32.self) { NativeText.decimal(Int64($0), scale: scale) }
            case DUCKDB_TYPE_BIGINT: plain(Int64.self) { NativeText.decimal($0, scale: scale) }
            default: plain(duckdb_hugeint.self) { NativeText.decimal(lower: $0.lower, upper: $0.upper, scale: scale) }
            }
        case DUCKDB_TYPE_ENUM:
            var logical = duckdb_vector_get_column_type(vector)
            defer { duckdb_destroy_logical_type(&logical) }
            func name(_ index: UInt64) -> String {
                guard let text = duckdb_enum_dictionary_value(logical, idx_t(index)) else { return "" }
                defer { duckdb_free(text) }
                return String(cString: text)
            }
            switch duckdb_enum_internal_type(logical) {
            case DUCKDB_TYPE_UTINYINT: plain(UInt8.self) { name(UInt64($0)) }
            case DUCKDB_TYPE_USMALLINT: plain(UInt16.self) { name(UInt64($0)) }
            default: plain(UInt32.self) { name(UInt64($0)) }
            }
        default:
            // Nested values (lists, structs, maps) and the rarer types: queries never come here
            // (their rows are cast to text by DuckDB); only rows of statements that are not queries do.
            for row in 0..<count {
                if let validity, !duckdb_validity_row_is_valid(validity, idx_t(row)) { out.append(nil) } else { out.append("‹\(typeName(type))›") }
            }
        }
        return out
    }
}

/// A type shape with everything worked out that reading a value needs (the kind of each leaf
/// is found once, not once per value).
indirect enum ReadPlan {
    case leaf(ScalarKind)
    case list(ReadPlan)
    case array(ReadPlan, Int)
    case structure([(name: String, plan: ReadPlan)])
    case map(ReadPlan, ReadPlan)
    case union([(name: String, plan: ReadPlan)])

    init(_ shape: TypeShape) {
        switch shape {
        case .leaf(let type): self = .leaf(TypeShape.scalarKind(type))
        case .list(let element): self = .list(ReadPlan(element))
        case .array(let element, let size): self = .array(ReadPlan(element), size)
        case .structure(let fields): self = .structure(fields.map { ($0.name, ReadPlan($0.type)) })
        case .map(let key, let value): self = .map(ReadPlan(key), ReadPlan(value))
        case .union(let members): self = .union(members.map { ($0.name, ReadPlan($0.type)) })
        }
    }
}

extension NativeConnection {
    /// Runs a statement whose columns are nested values with every leaf cast to VARCHAR
    /// (`TypeShape.castType`), and reads them as structure: one array of values per column.
    /// The shapes say how to read the vectors; the leaves' kinds come from the original types.
    func executeNested(_ sql: String, shapes: [TypeShape], bounds: NestedBounds) throws -> [[NestedValue]] {
        var result = duckdb_result()
        defer { duckdb_destroy_result(&result) }
        try withHandle { handle in
            guard try DeepStack.run({ duckdb_query(handle, sql, &result) }) == DuckDBSuccess else {
                throw NativeError(text: duckdb_result_error(&result).map { String(cString: $0) } ?? "The statement failed.")
            }
        }
        let plans = shapes.map(ReadPlan.init)
        var out = [[NestedValue]](repeating: [], count: shapes.count)
        guard Int(duckdb_column_count(&result)) == shapes.count else { return out }
        while true {
            var chunk = duckdb_fetch_chunk(result)
            guard chunk != nil else { break }
            defer { duckdb_destroy_data_chunk(&chunk) }
            let size = Int(duckdb_data_chunk_get_size(chunk))
            for (column, plan) in plans.enumerated() {
                let vector = duckdb_data_chunk_get_vector(chunk, idx_t(column))
                out[column].reserveCapacity(out[column].count + size)
                for row in 0..<size {
                    var budget = bounds.valuesPerCell
                    out[column].append(NativeConnection.nested(vector, plan, row, depth: 0, bounds: bounds, budget: &budget))
                }
            }
        }
        return out
    }

    private static func nested(_ vector: duckdb_vector?, _ plan: ReadPlan, _ row: Int, depth: Int, bounds: NestedBounds, budget: inout Int) -> NestedValue {
        if let validity = duckdb_vector_get_validity(vector), !duckdb_validity_row_is_valid(validity, idx_t(row)) { return .null }
        if budget <= 0 || depth > bounds.depth { return .truncated }
        budget -= 1
        switch plan {
        case .leaf(let kind):
            guard let data = duckdb_vector_get_data(vector) else { return .null }
            let values = data.assumingMemoryBound(to: duckdb_string_t.self)
            let length = Int(duckdb_string_t_length(values[row]))
            var text = String(decoding: UnsafeRawBufferPointer(start: duckdb_string_t_data(values + row), count: length), as: UTF8.self)
            if length > bounds.textLength, text.utf16.count > bounds.textLength { text = String(text.prefix(bounds.textLength)) + "…" }
            return .scalar(text: text, kind: kind)
        case .list(let element):
            guard let data = duckdb_vector_get_data(vector) else { return .null }
            let entry = data.assumingMemoryBound(to: duckdb_list_entry.self)[row]
            let child = duckdb_list_vector_get_child(vector)
            let count = Int(entry.length), offset = Int(entry.offset)
            var elements: [NestedValue] = []
            elements.reserveCapacity(min(count, bounds.elementsPerList))
            for index in 0..<min(count, bounds.elementsPerList) where budget > 0 {
                elements.append(nested(child, element, offset + index, depth: depth + 1, bounds: bounds, budget: &budget))
            }
            return .list(elements, count: count)
        case .array(let element, let size):
            // An array has no data of its own: its elements are in the child, `size` per row.
            let child = duckdb_array_vector_get_child(vector)
            var elements: [NestedValue] = []
            for index in 0..<min(size, bounds.elementsPerList) where budget > 0 {
                elements.append(nested(child, element, row * size + index, depth: depth + 1, bounds: bounds, budget: &budget))
            }
            return .list(elements, count: size)
        case .structure(let fields):
            var out: [NestedField] = []
            out.reserveCapacity(fields.count)
            for (index, field) in fields.enumerated() {
                out.append(NestedField(name: field.name, value: nested(duckdb_struct_vector_get_child(vector, idx_t(index)), field.plan, row, depth: depth + 1, bounds: bounds, budget: &budget)))
            }
            return .structure(out)
        case .map(let key, let value):
            // A map is a list of (key, value) structs.
            guard let data = duckdb_vector_get_data(vector) else { return .null }
            let entry = data.assumingMemoryBound(to: duckdb_list_entry.self)[row]
            let child = duckdb_list_vector_get_child(vector)
            let keys = duckdb_struct_vector_get_child(child, 0), values = duckdb_struct_vector_get_child(child, 1)
            let count = Int(entry.length)
            var entries: [NestedEntry] = []
            for index in 0..<min(count, bounds.elementsPerList) where budget > 0 {
                let at = Int(entry.offset) + index
                entries.append(NestedEntry(key: nested(keys, key, at, depth: depth + 1, bounds: bounds, budget: &budget),
                                           value: nested(values, value, at, depth: depth + 1, bounds: bounds, budget: &budget)))
            }
            return .map(entries, count: count)
        case .union(let members):
            // A union is a struct of a tag and one child per member.
            guard let tags = duckdb_vector_get_data(duckdb_struct_vector_get_child(vector, 0)) else { return .null }
            let tag = Int(tags.assumingMemoryBound(to: UInt8.self)[row])
            guard members.indices.contains(tag) else { return .null }
            return .union(tag: members[tag].name, value: nested(duckdb_struct_vector_get_child(vector, idx_t(tag + 1)), members[tag].plan, row, depth: depth + 1, bounds: bounds, budget: &budget))
        }
    }
}

/// A readable name for a type id (a prepared statement gives ids only; the full name of a
/// result column, with its parameters, comes from DESCRIBE).
func typeName(_ type: duckdb_type) -> String {
    switch type {
    case DUCKDB_TYPE_BOOLEAN: return "BOOLEAN"
    case DUCKDB_TYPE_TINYINT: return "TINYINT"
    case DUCKDB_TYPE_SMALLINT: return "SMALLINT"
    case DUCKDB_TYPE_INTEGER: return "INTEGER"
    case DUCKDB_TYPE_BIGINT: return "BIGINT"
    case DUCKDB_TYPE_UTINYINT: return "UTINYINT"
    case DUCKDB_TYPE_USMALLINT: return "USMALLINT"
    case DUCKDB_TYPE_UINTEGER: return "UINTEGER"
    case DUCKDB_TYPE_UBIGINT: return "UBIGINT"
    case DUCKDB_TYPE_FLOAT: return "FLOAT"
    case DUCKDB_TYPE_DOUBLE: return "DOUBLE"
    case DUCKDB_TYPE_TIMESTAMP: return "TIMESTAMP"
    case DUCKDB_TYPE_DATE: return "DATE"
    case DUCKDB_TYPE_TIME: return "TIME"
    case DUCKDB_TYPE_INTERVAL: return "INTERVAL"
    case DUCKDB_TYPE_HUGEINT: return "HUGEINT"
    case DUCKDB_TYPE_UHUGEINT: return "UHUGEINT"
    case DUCKDB_TYPE_VARCHAR: return "VARCHAR"
    case DUCKDB_TYPE_BLOB: return "BLOB"
    case DUCKDB_TYPE_DECIMAL: return "DECIMAL"
    case DUCKDB_TYPE_TIMESTAMP_S: return "TIMESTAMP_S"
    case DUCKDB_TYPE_TIMESTAMP_MS: return "TIMESTAMP_MS"
    case DUCKDB_TYPE_TIMESTAMP_NS: return "TIMESTAMP_NS"
    case DUCKDB_TYPE_ENUM: return "ENUM"
    case DUCKDB_TYPE_LIST: return "LIST"
    case DUCKDB_TYPE_STRUCT: return "STRUCT"
    case DUCKDB_TYPE_MAP: return "MAP"
    case DUCKDB_TYPE_ARRAY: return "ARRAY"
    case DUCKDB_TYPE_UUID: return "UUID"
    case DUCKDB_TYPE_UNION: return "UNION"
    case DUCKDB_TYPE_BIT: return "BIT"
    case DUCKDB_TYPE_TIME_TZ: return "TIME WITH TIME ZONE"
    case DUCKDB_TYPE_TIMESTAMP_TZ: return "TIMESTAMP WITH TIME ZONE"
    default: return "TYPE \(type.rawValue)"
    }
}

/// The class of a type from DuckDB's name of it ("DECIMAL(12,2)", "INTEGER[]", "STRUCT(...)").
func columnClass(ofTypeNamed name: String) -> ColumnClass {
    let upper = name.uppercased()
    if upper.hasSuffix("]") { return .nested }
    let base = upper.prefix { $0 != "(" }.trimmingCharacters(in: .whitespaces)
    switch base {
    case "TINYINT", "SMALLINT", "INTEGER", "BIGINT", "HUGEINT", "UTINYINT", "USMALLINT", "UINTEGER", "UBIGINT", "UHUGEINT",
         "FLOAT", "DOUBLE", "DECIMAL", "BIGNUM", "REAL", "INT", "NUMERIC":
        return .number
    case "VARCHAR", "TEXT", "STRING", "CHAR", "BPCHAR":
        return .text
    case "BOOLEAN", "BOOL":
        return .boolean
    case "STRUCT", "MAP", "UNION", "LIST", "ARRAY", "VARIANT", "JSON", "TUPLE":
        return .nested
    case "BLOB", "BIT", "GEOMETRY", "BYTEA", "BITSTRING":
        return .binary
    default:
        if base.hasPrefix("TIMESTAMP") || base.hasPrefix("TIME") || base == "DATE" || base == "INTERVAL" { return .temporal }
        return .other
    }
}

/// Values as DuckDB writes them when it casts to VARCHAR, for the types that are read directly.
enum NativeText {
    static func date(days: Int32) -> String {
        let parts = duckdb_from_date(duckdb_date(days: days))
        return String(format: "%04d-%02d-%02d", parts.year, parts.month, parts.day)
    }
    static func time(micros: Int64) -> String {
        let seconds = micros / 1_000_000, fraction = micros % 1_000_000
        var text = String(format: "%02lld:%02lld:%02lld", seconds / 3600, seconds / 60 % 60, seconds % 60)
        if fraction != 0 {
            var digits = String(format: "%06lld", fraction)
            while digits.hasSuffix("0") { digits.removeLast() }
            text += "." + digits
        }
        return text
    }
    static func timestamp(micros: Int64) -> String {
        let parts = duckdb_from_timestamp(duckdb_timestamp(micros: micros))
        var text = String(format: "%04d-%02d-%02d %02d:%02d:%02d", parts.date.year, parts.date.month, parts.date.day, parts.time.hour, parts.time.min, parts.time.sec)
        if parts.time.micros != 0 {
            var digits = String(format: "%06d", parts.time.micros)
            while digits.hasSuffix("0") { digits.removeLast() }
            text += "." + digits
        }
        return text
    }
    /// The digits of an unsigned 128-bit number.
    static func unsigned(lower: UInt64, upper: UInt64) -> String {
        if upper == 0 { return String(lower) }
        // Divide by 10^18 twice: three groups of at most 18 or 19 digits.
        var high = upper, low = lower
        var groups: [UInt64] = []
        let base: UInt64 = 1_000_000_000_000_000_000
        while high != 0 || low != 0 {
            let (quotientHigh, remainderHigh) = high.quotientAndRemainder(dividingBy: base)
            let (quotientLow, remainder) = base.dividingFullWidth((remainderHigh, low))
            high = quotientHigh
            low = quotientLow
            groups.append(remainder)
        }
        guard let last = groups.last else { return "0" }
        return String(last) + groups.dropLast().reversed().map { String(format: "%018llu", $0) }.joined()
    }
    static func decimal(lower: UInt64, upper: Int64, scale: Int) -> String {
        let negative = upper < 0
        var low = lower, high = UInt64(bitPattern: upper)
        if negative {
            // Two's complement.
            low = ~low &+ 1
            high = ~high &+ (low == 0 ? 1 : 0)
        }
        return place(unsigned(lower: low, upper: high), scale: scale, negative: negative)
    }
    static func decimal(_ value: Int64, scale: Int) -> String {
        place(String(value.magnitude), scale: scale, negative: value < 0)
    }
    private static func place(_ digits: String, scale: Int, negative: Bool) -> String {
        var text = digits
        if scale > 0 {
            if text.count <= scale { text = String(repeating: "0", count: scale - text.count + 1) + text }
            text.insert(".", at: text.index(text.endIndex, offsetBy: -scale))
        }
        return (negative ? "-" : "") + text
    }
    static func uuid(lower: UInt64, upper: Int64) -> String {
        // The upper half is stored with its top bit flipped, so that UUIDs sort as numbers.
        let high = UInt64(bitPattern: upper) ^ (1 << 63)
        let hex = String(format: "%016llx%016llx", high, lower)
        let c = Array(hex)
        return String(c[0..<8]) + "-" + String(c[8..<12]) + "-" + String(c[12..<16]) + "-" + String(c[16..<20]) + "-" + String(c[20..<32])
    }
    static func interval(months: Int32, days: Int32, micros: Int64) -> String {
        var parts: [String] = []
        let years = months / 12, rest = months % 12
        if years != 0 { parts.append("\(years) year\(abs(years) == 1 ? "" : "s")") }
        if rest != 0 { parts.append("\(rest) month\(abs(rest) == 1 ? "" : "s")") }
        if days != 0 { parts.append("\(days) day\(abs(days) == 1 ? "" : "s")") }
        if micros != 0 || parts.isEmpty { parts.append((micros < 0 ? "-" : "") + time(micros: abs(micros))) }
        return parts.joined(separator: " ")
    }
    static func blob(_ bytes: UnsafeRawBufferPointer) -> String {
        var text = ""
        for byte in bytes {
            if byte >= 32, byte < 127, byte != 92 /* \ */ { text.unicodeScalars.append(UnicodeScalar(byte)) } else { text += String(format: "\\x%02X", byte) }
        }
        return text
    }
}

/// DuckDB hands out an operator's description (the profiling metric "extra_info") as the text
/// of a map. Its form is not documented; this is the one place that relies on it, and
/// `TheOperatorsOfAStatement` in the tests fails when DuckDB changes it.
enum ProfileText {
    /// "{Join Type=INNER, Conditions='k = k', Estimated Cardinality=102040}" as a dictionary;
    /// `nil` when the text is not of that form.
    static func fields(_ text: String) -> [String: String]? {
        guard text.hasPrefix("{"), text.hasSuffix("}") else { return nil }
        let characters = Array(text.dropFirst().dropLast())
        var out: [String: String] = [:]
        var index = 0
        while index < characters.count {
            // The key: up to "=".
            var key = ""
            while index < characters.count, characters[index] != "=" { key.append(characters[index]); index += 1 }
            guard index < characters.count, !key.isEmpty else { return nil }
            index += 1
            var value = ""
            if index < characters.count, characters[index] == "'" {
                // In quotes: up to the closing quote; a backslash keeps the next character.
                index += 1
                var closed = false
                while index < characters.count {
                    if characters[index] == "\\", index + 1 < characters.count { value.append(characters[index + 1]); index += 2; continue }
                    if characters[index] == "'" { closed = true; index += 1; break }
                    value.append(characters[index])
                    index += 1
                }
                guard closed else { return nil }
            } else {
                while index < characters.count, !(characters[index] == "," && index + 1 < characters.count && characters[index + 1] == " ") {
                    value.append(characters[index])
                    index += 1
                }
            }
            out[key.trimmingCharacters(in: .whitespaces)] = value
            if index < characters.count {
                guard characters[index] == ",", index + 1 < characters.count, characters[index + 1] == " " else { return nil }
                index += 2
            }
        }
        return out.isEmpty ? nil : out
    }
}
