// What the two Quick Look previews (ParquetPreview, SQLPreview) have in common: which parts of
// DuckDB exist in the extension's process, the clock that ends a preview that takes too long,
// and the rule that makes text from a file fit to show on one line.
import Foundation
internal import CDuckDB

/// DuckDB's built-in extensions as the Quick Look extension's process knows them. The shared
/// library holds more (httpfs, json, fts, and the machinery that installs and loads
/// extensions); none of that exists for a process that did not register it.
public enum PreviewDuckDB {
    /// Registers, once per process and before the first database: core functions, the Parquet
    /// reader, ICU (time zones of TIMESTAMP WITH TIME ZONE), and autocomplete, which is where
    /// DuckDB keeps the grammar its formatter and `sql_tokenize` work with. Nothing that reaches
    /// the network, nothing that loads code.
    public static let registered: Bool = {
        var ok = duckdb_register_static_extension(duckdb_extension_core_functions_describe) == 0
        ok = duckdb_register_static_extension(duckdb_extension_parquet_describe) == 0 && ok
        ok = duckdb_register_static_extension(duckdb_extension_icu_describe) == 0 && ok
        ok = duckdb_register_static_extension(duckdb_extension_autocomplete_describe) == 0 && ok
        return ok
    }()

    /// The names under which DuckDB lists what `registered` registers.
    public static let extensions = ["autocomplete", "core_functions", "icu", "parquet"]
}

/// Calls `interrupt` at the time limit, and again until it is stopped (an interrupt is only
/// seen where DuckDB looks for it).
public final class PreviewWatchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var didFire = false
    public var fired: Bool { lock.lock(); defer { lock.unlock() }; return didFire }

    public init(seconds: Double, interrupt: @escaping @Sendable () -> Void) {
        let thread = Thread { [self] in
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                if isStopped { return }
                Thread.sleep(forTimeInterval: 0.02)
            }
            while !isStopped {
                lock.lock(); didFire = true; lock.unlock()
                interrupt()
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        thread.name = "preview-watchdog"
        thread.start()
    }
    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    public func stop() { lock.lock(); stopped = true; lock.unlock() }
}

/// Text from a file, made fit to show: one line, cut, nothing invisible that changes how the
/// rest reads. (The rule of the app's grid, `CellText.oneLine` in Workbench.)
public enum PreviewText {
    public static func oneLine(_ text: String, limit: Int, cut: Bool = false) -> String {
        var out = String.UnicodeScalarView()
        var count = 0
        var whole = true
        for scalar in text.unicodeScalars {
            if count >= limit * 4 { whole = false; break }
            count += 1
            switch scalar.properties.generalCategory {
            case .lineSeparator, .paragraphSeparator: out.append("⏎")
            case .control:
                if scalar == "\n" || scalar == "\r" { out.append("⏎") } else if scalar == "\t" { out.append(" ") } else { out.append("\u{FFFD}") }
            case .format:
                if changesDirection(scalar) { out.append("\u{FFFD}") } else { out.append(scalar) }
            default: out.append(scalar)
            }
        }
        var line = String(out)
        if line.count > limit { line = String(line.prefix(limit)); whole = false }
        if (!whole || cut), !line.hasSuffix("…") { line += "…" }
        return line
    }

    /// Direction overrides and isolates: they can make a name, or a line of code, read as
    /// another one.
    public static func changesDirection(_ scalar: Unicode.Scalar) -> Bool {
        (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
    }
}

public struct PreviewFailure: Error, Sendable {
    public let message: String
    public init(message: String) { self.message = message }
}

/// One DuckDB database in memory with one connection, for a preview's fixed statements. What a
/// file says only ever enters as a bound value. Not thread-safe: use it from one thread,
/// except `interrupt()`.
public final class PreviewConnection {
    private var database: duckdb_database?
    private var connection: duckdb_connection?
    private let interruptLock = NSLock()
    private var closed = false

    /// Opens a database in memory with `settings`; nil when DuckDB does not take one of them
    /// or does not start.
    public init?(settings: [(String, String)]) {
        guard PreviewDuckDB.registered else { return nil }
        var config: duckdb_config?
        guard duckdb_create_config(&config) == DuckDBSuccess else { return nil }
        defer { duckdb_destroy_config(&config) }
        for (name, value) in settings where duckdb_set_config(config, name, value) != DuckDBSuccess { return nil }
        var message: UnsafeMutablePointer<CChar>?
        guard duckdb_open_ext(nil, &database, config, &message) == DuckDBSuccess else {
            duckdb_free(message)
            return nil
        }
        guard duckdb_connect(database, &connection) == DuckDBSuccess, connection != nil else {
            duckdb_close(&database)
            return nil
        }
    }

    /// One statement with `values` bound to its parameters, in order; every value of the
    /// result as text (a statement whose rows are read must return VARCHAR columns only).
    /// `reads` false: the statement is run and its rows are let go of unread.
    public func run(_ sql: String, binding values: [String] = [], reads: Bool = true) -> Result<[[String?]], PreviewFailure> {
        guard connection != nil else { return .failure(PreviewFailure(message: "DuckDB is closed.")) }
        var statement: duckdb_prepared_statement?
        defer { duckdb_destroy_prepare(&statement) }
        guard duckdb_prepare(connection, sql, &statement) == DuckDBSuccess else {
            return .failure(PreviewFailure(message: duckdb_prepare_error(statement).map { String(cString: $0) } ?? "The statement could not be prepared."))
        }
        for (index, value) in values.enumerated() {
            var copy = value
            let place = idx_t(index + 1)
            let bound: duckdb_state = copy.withUTF8 { bytes in
                guard let base = bytes.baseAddress else { return duckdb_bind_varchar_length(statement, place, "", 0) }
                return base.withMemoryRebound(to: CChar.self, capacity: bytes.count) { duckdb_bind_varchar_length(statement, place, $0, idx_t(bytes.count)) }
            }
            if bound != DuckDBSuccess { return .failure(PreviewFailure(message: "A value could not be bound.")) }
        }
        var result = duckdb_result()
        defer { duckdb_destroy_result(&result) }
        guard duckdb_execute_prepared(statement, &result) == DuckDBSuccess else {
            return .failure(PreviewFailure(message: duckdb_result_error(&result).map { String(cString: $0) } ?? "The statement failed."))
        }
        guard reads else { return .success([]) }
        let columnCount = Int(duckdb_column_count(&result))
        for column in 0..<columnCount where duckdb_column_type(&result, idx_t(column)) != DUCKDB_TYPE_VARCHAR {
            return .failure(PreviewFailure(message: "The statement returned something that is not text."))
        }
        var rows: [[String?]] = []
        while true {
            var chunk = duckdb_fetch_chunk(result)
            guard chunk != nil else { break }
            defer { duckdb_destroy_data_chunk(&chunk) }
            let count = Int(duckdb_data_chunk_get_size(chunk))
            var block = [[String?]](repeating: [String?](repeating: nil, count: columnCount), count: count)
            for column in 0..<columnCount {
                let vector = duckdb_data_chunk_get_vector(chunk, idx_t(column))
                guard let data = duckdb_vector_get_data(vector) else { continue }
                let validity = duckdb_vector_get_validity(vector)
                let values = data.assumingMemoryBound(to: duckdb_string_t.self)
                for row in 0..<count {
                    if let validity, !duckdb_validity_row_is_valid(validity, idx_t(row)) { continue }
                    let length = Int(duckdb_string_t_length(values[row]))
                    block[row][column] = String(decoding: UnsafeRawBufferPointer(start: duckdb_string_t_data(values + row), count: length), as: UTF8.self)
                }
            }
            rows.append(contentsOf: block)
        }
        if let error = duckdb_result_error(&result), error.pointee != 0 { return .failure(PreviewFailure(message: String(cString: error))) }
        return .success(rows)
    }

    /// What DuckDB says its settings are, by name.
    public func settings() -> [String: String]? {
        guard case .success(let rows) = run("SELECT name, value FROM duckdb_settings()") else { return nil }
        var found: [String: String] = [:]
        for row in rows { if let name = row[0], let value = row[1] { found[name] = value } }
        return found
    }

    /// Safe from any thread.
    public func interrupt() {
        interruptLock.lock(); defer { interruptLock.unlock() }
        if !closed, connection != nil { duckdb_interrupt(connection) }
    }

    public func close() {
        interruptLock.lock()
        closed = true
        interruptLock.unlock()
        if connection != nil { duckdb_disconnect(&connection) }
        if database != nil { duckdb_close(&database) }
    }
    deinit { close() }
}
