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

    /// "v2.0.1": what the DuckDB in the app says it is.
    public static var version: String { String(cString: duckdb_library_version()) }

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

/// The scratch folders of previews: one per read, inside `root` (the extension's own temporary
/// directory, in its sandbox container). A read removes its folder when it ends; what an
/// earlier process left behind (it was killed, it crashed) is removed when the next one starts.
public enum PreviewScratch {
    static let prefix = "preview-"

    /// "preview-<pid>-<uuid>": the process that owns it is in the name.
    public static func make(in root: URL) throws -> URL {
        let folder = root.appendingPathComponent("\(prefix)\(getpid())-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // As the system spells it (/private/var/..., not /var/...): DuckDB compares paths resolved.
        guard let resolved = realpath(folder.path, nil) else { return folder }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    }

    /// Removes the folders of processes that are gone. Returns how many were removed.
    @discardableResult public static func sweep(_ root: URL) -> Int {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return 0 }
        var removed = 0
        for name in names where name.hasPrefix(prefix) {
            let parts = name.dropFirst(prefix.count).split(separator: "-", maxSplits: 1)
            guard let first = parts.first, let pid = Int32(first), pid > 0, pid != getpid() else { continue }
            // Gone: no such process. (EPERM means there is one that is not ours to signal.)
            if kill(pid, 0) == -1, errno == ESRCH, (try? FileManager.default.removeItem(at: root.appendingPathComponent(name))) != nil { removed += 1 }
        }
        return removed
    }

    /// What is in `root` now (for the tests and the checks).
    public static func leftovers(in root: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).filter { $0.hasPrefix(prefix) }.sorted()
    }

    /// A path of our own making that may stand in a statement or be handed to a library:
    /// nothing in it that SQL, a glob or a URI could read differently.
    public static func isPlain(_ path: String) -> Bool {
        !path.isEmpty && path.unicodeScalars.allSatisfy { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F && !"'\"*?[]{}\\;%#".unicodeScalars.contains(scalar)
        }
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
    public convenience init?(settings: [(String, String)]) {
        guard case .success(let opened) = Self.opening(path: nil, settings: settings) else { return nil }
        self.init(database: opened.0, connection: opened.1)
    }

    private init(database: duckdb_database?, connection: duckdb_connection?) {
        self.database = database
        self.connection = connection
    }

    /// Opens the database file at `path` (a path of the caller's own making) with `settings`,
    /// or says in DuckDB's words why not.
    public static func open(path: String, settings: [(String, String)]) -> Result<PreviewConnection, PreviewFailure> {
        opening(path: path, settings: settings).map { PreviewConnection(database: $0.0, connection: $0.1) }
    }

    private static func opening(path: String?, settings: [(String, String)]) -> Result<(duckdb_database?, duckdb_connection?), PreviewFailure> {
        guard PreviewDuckDB.registered else { return .failure(PreviewFailure(message: "DuckDB's parts could not be registered.")) }
        var config: duckdb_config?
        guard duckdb_create_config(&config) == DuckDBSuccess else { return .failure(PreviewFailure(message: "DuckDB could not be configured.")) }
        defer { duckdb_destroy_config(&config) }
        for (name, value) in settings where duckdb_set_config(config, name, value) != DuckDBSuccess {
            return .failure(PreviewFailure(message: "DuckDB does not take the setting \(name)."))
        }
        var database: duckdb_database?
        var connection: duckdb_connection?
        var message: UnsafeMutablePointer<CChar>?
        guard duckdb_open_ext(path, &database, config, &message) == DuckDBSuccess else {
            let said = message.map { String(cString: $0) } ?? "DuckDB could not be started."
            duckdb_free(message)
            return .failure(PreviewFailure(message: said))
        }
        guard duckdb_connect(database, &connection) == DuckDBSuccess, connection != nil else {
            duckdb_close(&database)
            return .failure(PreviewFailure(message: "DuckDB could not be connected to."))
        }
        return .success((database, connection))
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
