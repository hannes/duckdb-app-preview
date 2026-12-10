// Rows from one DuckDB instance into a table of another: a statement's result is read chunk
// by chunk as it is produced and appended as it is, through the stable C API. This is how
// results reach the result store, which is a database of its own that the user's statements
// cannot see, detach or disturb.
internal import CDuckDB
import Foundation

/// A column of a result: the SQL of its type for a table of the store, and what the column
/// has to be cast to in the user's instance first when its type is not one the store can
/// have (a type of an extension, a type that only exists in the user's database).
struct NativeColumnType {
    var sql: String
    var castFirst: String?
    /// The type's name for the user when it is not `sql`: the name of a type the store keeps as text.
    var display: String?
}

enum NativeType {
    private static func take(_ raw: UnsafeMutablePointer<CChar>?) -> String? {
        guard let raw else { return nil }
        defer { duckdb_free(raw) }
        return String(cString: raw)
    }
    private static func child(_ type: duckdb_logical_type?) -> NativeColumnType {
        var type = type
        defer { duckdb_destroy_logical_type(&type) }
        return describe(type)
    }

    /// The type as SQL that `CREATE TABLE` takes, as DuckDB itself writes types.
    static func describe(_ type: duckdb_logical_type?) -> NativeColumnType {
        guard let type else { return NativeColumnType(sql: "VARCHAR", castFirst: "VARCHAR") }
        var base = plain(type)
        if let alias = take(duckdb_logical_type_get_alias(type)), !alias.isEmpty {
            // JSON is text with a name, and the store knows the name. Any other named type
            // (INET, a type made with CREATE TYPE) may not exist there: its text is kept.
            if alias.uppercased() == "JSON" { return NativeColumnType(sql: "JSON", castFirst: nil) }
            base = NativeColumnType(sql: "VARCHAR", castFirst: "VARCHAR", display: alias)
        }
        return base
    }

    private static func plain(_ type: duckdb_logical_type) -> NativeColumnType {
        func known(_ sql: String) -> NativeColumnType { NativeColumnType(sql: sql, castFirst: nil) }
        func fields(_ count: idx_t, name: (idx_t) -> String?, type: (idx_t) -> NativeColumnType) -> (sql: String, castFirst: String?) {
            var parts: [String] = [], cast: String?
            for index in 0..<count {
                let field = type(index)
                if field.castFirst != nil { cast = "VARCHAR" }
                parts.append(sqlIdentifier(name(index) ?? "") + " " + field.sql)
            }
            return (parts.joined(separator: ", "), cast)
        }
        switch duckdb_get_type_id(type) {
        case DUCKDB_TYPE_BOOLEAN: return known("BOOLEAN")
        case DUCKDB_TYPE_TINYINT: return known("TINYINT")
        case DUCKDB_TYPE_SMALLINT: return known("SMALLINT")
        case DUCKDB_TYPE_INTEGER: return known("INTEGER")
        case DUCKDB_TYPE_BIGINT: return known("BIGINT")
        case DUCKDB_TYPE_UTINYINT: return known("UTINYINT")
        case DUCKDB_TYPE_USMALLINT: return known("USMALLINT")
        case DUCKDB_TYPE_UINTEGER: return known("UINTEGER")
        case DUCKDB_TYPE_UBIGINT: return known("UBIGINT")
        case DUCKDB_TYPE_HUGEINT: return known("HUGEINT")
        case DUCKDB_TYPE_UHUGEINT: return known("UHUGEINT")
        case DUCKDB_TYPE_FLOAT: return known("FLOAT")
        case DUCKDB_TYPE_DOUBLE: return known("DOUBLE")
        case DUCKDB_TYPE_VARCHAR: return known("VARCHAR")
        case DUCKDB_TYPE_BLOB: return known("BLOB")
        case DUCKDB_TYPE_BIT: return known("BIT")
        case DUCKDB_TYPE_UUID: return known("UUID")
        case DUCKDB_TYPE_DATE: return known("DATE")
        case DUCKDB_TYPE_TIME: return known("TIME")
        case DUCKDB_TYPE_TIME_TZ: return known("TIME WITH TIME ZONE")
        case DUCKDB_TYPE_TIMESTAMP: return known("TIMESTAMP")
        case DUCKDB_TYPE_TIMESTAMP_S: return known("TIMESTAMP_S")
        case DUCKDB_TYPE_TIMESTAMP_MS: return known("TIMESTAMP_MS")
        case DUCKDB_TYPE_TIMESTAMP_NS: return known("TIMESTAMP_NS")
        case DUCKDB_TYPE_TIMESTAMP_TZ: return known("TIMESTAMP WITH TIME ZONE")
        case DUCKDB_TYPE_INTERVAL: return known("INTERVAL")
        case DUCKDB_TYPE_BIGNUM: return known("BIGNUM")
        case DUCKDB_TYPE_TIME_NS: return known("TIME_NS")
        case DUCKDB_TYPE_TIMESTAMP_TZ_NS: return known("TIMESTAMPTZ_NS")
        case DUCKDB_TYPE_VARIANT: return known("VARIANT")
        case DUCKDB_TYPE_GEOMETRY: return known("GEOMETRY")
        case DUCKDB_TYPE_DECIMAL: return known("DECIMAL(\(duckdb_decimal_width(type)),\(duckdb_decimal_scale(type)))")
        // What a table makes of a column that is only ever NULL.
        case DUCKDB_TYPE_SQLNULL: return known("\"NULL\"")
        case DUCKDB_TYPE_ENUM:
            let count = duckdb_enum_dictionary_size(type)
            // A very large dictionary would make a very large statement: its text will do.
            guard count <= 10_000 else { return NativeColumnType(sql: "VARCHAR", castFirst: "VARCHAR", display: "ENUM") }
            return known("ENUM(" + (0..<idx_t(count)).map { sqlLiteral(take(duckdb_enum_dictionary_value(type, $0)) ?? "") }.joined(separator: ", ") + ")")
        case DUCKDB_TYPE_LIST:
            let element = child(duckdb_list_type_child_type(type))
            return NativeColumnType(sql: element.sql + "[]", castFirst: element.castFirst.map { _ in "VARCHAR" })
        case DUCKDB_TYPE_ARRAY:
            let element = child(duckdb_array_type_child_type(type))
            return NativeColumnType(sql: element.sql + "[\(duckdb_array_type_array_size(type))]", castFirst: element.castFirst.map { _ in "VARCHAR" })
        case DUCKDB_TYPE_MAP:
            let key = child(duckdb_map_type_key_type(type)), value = child(duckdb_map_type_value_type(type))
            return NativeColumnType(sql: "MAP(\(key.sql), \(value.sql))", castFirst: key.castFirst ?? value.castFirst == nil ? nil : "VARCHAR")
        case DUCKDB_TYPE_STRUCT:
            let count = duckdb_struct_type_child_count(type)
            // A struct without fields, or without names for them (a tuple): not something a table is made with.
            let named = count > 0 && (0..<count).allSatisfy { !(take(duckdb_struct_type_child_name(type, $0)) ?? "").isEmpty }
            guard named else { return NativeColumnType(sql: "VARCHAR", castFirst: "VARCHAR", display: count == 0 ? "STRUCT" : "TUPLE") }
            let all = fields(count, name: { take(duckdb_struct_type_child_name(type, $0)) }, type: { child(duckdb_struct_type_child_type(type, $0)) })
            return NativeColumnType(sql: "STRUCT(\(all.sql))", castFirst: all.castFirst)
        case DUCKDB_TYPE_UNION:
            let all = fields(duckdb_union_type_member_count(type), name: { take(duckdb_union_type_member_name(type, $0)) }, type: { child(duckdb_union_type_member_type(type, $0)) })
            return NativeColumnType(sql: "UNION(\(all.sql))", castFirst: all.castFirst)
        default:
            // A type this code does not know how to write (VARIANT, GEOMETRY, one of a later DuckDB): its text.
            return NativeColumnType(sql: "VARCHAR", castFirst: "VARCHAR")
        }
    }
}

/// What a statement that is being read says before its first rows.
struct NativeStreamHeader {
    var names: [String]
    var types: [NativeColumnType]
    /// QUERY_RESULT, CHANGED_ROWS or NOTHING.
    var returnType: duckdb_result_type
}

struct NativeStreamEnd {
    var returnType: duckdb_result_type
    var rowsChanged: Int
    /// False when the reader said "enough" before the rows ended.
    var complete: Bool
}

/// A table of another instance that chunks are appended to as they are.
final class NativeAppender {
    private var handle: duckdb_appender?
    init(_ connection: NativeConnection, catalog: String, schema: String, table: String) throws {
        try connection.withHandle { connectionHandle in
            guard duckdb_appender_create_ext(connectionHandle, catalog, schema, table, &handle) == DuckDBSuccess else {
                let text = duckdb_appender_error(handle).map { String(cString: $0) } ?? "The rows could not be kept."
                duckdb_appender_destroy(&handle)
                throw NativeError(text: text)
            }
        }
    }
    private func failure() -> NativeError { NativeError(text: duckdb_appender_error(handle).map { String(cString: $0) } ?? "The rows could not be kept.") }
    func append(_ chunk: duckdb_data_chunk?) throws {
        guard duckdb_append_data_chunk(handle, chunk) == DuckDBSuccess else { throw failure() }
    }
    /// Writes what is left and ends the appender.
    func finish() throws {
        guard handle != nil else { return }
        defer { duckdb_appender_destroy(&handle) }
        guard duckdb_appender_close(handle) == DuckDBSuccess else { throw failure() }
    }
    deinit { if handle != nil { duckdb_appender_destroy(&handle) } }
}

/// `tick` on a thread of its own while a statement runs, so that a long step (one chunk of a
/// result can take seconds to make) does not hold up progress reports or an interrupt.
private final class Watch: @unchecked Sendable {
    private let queue = DispatchQueue(label: "org.duckdb.DuckDB.engine.watch", qos: .userInitiated)
    private let timer: DispatchSourceTimer
    init(_ tick: @escaping () -> Bool, interrupt: @escaping @Sendable () -> Void) {
        timer = DispatchSource.makeTimerSource(queue: queue)
        nonisolated(unsafe) let tick = tick
        timer.setEventHandler { if !tick() { interrupt() } }
        timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20), leeway: .milliseconds(5))
        timer.resume()
    }
    /// Returns when `tick` is not running and will not run again.
    func stop() {
        timer.cancel()
        queue.sync {}
    }
}

extension NativeConnection {
    /// Runs a statement on the calling thread and hands its rows over as they come: `header`
    /// once (before any rows; also for statements that have none), then `rows` for every
    /// chunk with its number of rows; it returns false to stop there. `tick` is called every
    /// few hundredths of a second from another thread; when it returns false the statement
    /// is interrupted (and goes on being interrupted until it has ended: an interrupt that
    /// arrives while a statement is being set up can be lost).
    func stream(_ sql: String, tick: (() -> Bool)? = nil, header: (NativeStreamHeader) throws -> Void,
                rows: (duckdb_data_chunk?, Int) throws -> Bool) throws -> NativeStreamEnd {
        try withHandle { handle in
            var statement: duckdb_prepared_statement?
            defer { duckdb_destroy_prepare(&statement) }
            guard try DeepStack.run({ duckdb_prepare(handle, sql, &statement) }) == DuckDBSuccess else {
                throw NativeError(text: duckdb_prepare_error(statement).map { String(cString: $0) } ?? "The statement could not be prepared.")
            }
            var pending: duckdb_pending_result?
            defer { duckdb_destroy_pending(&pending) }
            guard duckdb_pending_prepared_streaming(statement, &pending) == DuckDBSuccess else {
                throw NativeError(text: duckdb_pending_error(pending).map { String(cString: $0) } ?? "The statement could not be started.")
            }
            let watch = tick.map { tick in Watch(tick) { [weak self] in self?.interrupt() } }
            defer { watch?.stop() }
            while true {
                let state = duckdb_pending_execute_task(pending)
                if state == DUCKDB_PENDING_ERROR {
                    throw NativeError(text: duckdb_pending_error(pending).map { String(cString: $0) } ?? "The statement failed.")
                }
                if duckdb_pending_execution_is_finished(state) { break }
                // Nothing for this thread to do right now (the worker threads are busy): do not spin.
                if state == DUCKDB_PENDING_NO_TASKS_AVAILABLE { usleep(500) }
            }
            var result = duckdb_result()
            defer { duckdb_destroy_result(&result) }
            guard duckdb_execute_pending(pending, &result) == DuckDBSuccess else {
                throw NativeError(text: duckdb_result_error(&result).map { String(cString: $0) } ?? "The statement failed.")
            }
            let columnCount = duckdb_column_count(&result)
            var start = NativeStreamHeader(names: [], types: [], returnType: duckdb_result_return_type(result))
            for column in 0..<columnCount {
                start.names.append(duckdb_column_name(&result, column).map { String(cString: $0) } ?? "")
                var type = duckdb_column_logical_type(&result, column)
                start.types.append(NativeType.describe(type))
                duckdb_destroy_logical_type(&type)
            }
            try header(start)
            var end = NativeStreamEnd(returnType: start.returnType, rowsChanged: Int(duckdb_rows_changed(&result)), complete: true)
            guard columnCount > 0 else { return end }
            while true {
                var chunk = duckdb_fetch_chunk(result)
                guard chunk != nil else {
                    // The end, or an error on the way.
                    if let message = duckdb_result_error(&result), message.pointee != 0 { throw NativeError(text: String(cString: message)) }
                    return end
                }
                defer { duckdb_destroy_data_chunk(&chunk) }
                let size = Int(duckdb_data_chunk_get_size(chunk))
                if start.returnType == DUCKDB_RESULT_TYPE_CHANGED_ROWS {
                    // One row with the count.
                    if size > 0, duckdb_column_type(&result, 0) == DUCKDB_TYPE_BIGINT, let data = duckdb_vector_get_data(duckdb_data_chunk_get_vector(chunk, 0)) {
                        end.rowsChanged = Int(data.assumingMemoryBound(to: Int64.self).pointee)
                    }
                    continue
                }
                if size > 0, try !rows(chunk, size) { end.complete = false; return end }
            }
        }
    }
}
