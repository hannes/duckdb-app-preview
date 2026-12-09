// Reading the first rows of ONE Parquet file for the Quick Look preview, with DuckDB locked
// down as far as it goes. The file and its name are hostile input: somebody else made them,
// and the person at the Mac only pressed Space.
//
// This does not go through the app's engine (DuckDBEngine), on purpose: the preview must not
// carry its result stores, its extensions and its settings into the extension's process. It
// has a connection of its own to DuckDB (PreviewSupport) and does, every time:
//
//   1. registers only what the extension's two previews need with DuckDB (PreviewDuckDB:
//      core_functions, parquet, icu and autocomplete; never httpfs, never the machinery that
//      installs and loads extensions; both are in the shared library, neither exists for a
//      process that did not register it);
//   2. opens a database in memory, sets the configuration below and LOCKS it
//      (`lock_configuration`): no statement can change any of it afterwards;
//   3. gives DuckDB the file under a name of its own, a symbolic link "preview.parquet" in a
//      scratch folder, so that the file's real name never reaches DuckDB at all: not as SQL,
//      not as a glob, not as anything a name could be mistaken for. That link is the single
//      path DuckDB may touch (`allowed_paths`, with `enable_external_access` off);
//   4. runs three fixed statements with that path as a bound parameter. No statement text
//      comes from the file: columns are selected by position (#1, #2, ...), values are cast
//      to text and cut by DuckDB, names and types are data that is shown, never executed;
//   5. interrupts DuckDB at the time limit, closes everything and removes the scratch folder.
import Foundation
import PreviewSupport

/// How much of a file a preview reads and shows.
public struct ParquetPreviewLimits: Sendable, Equatable {
    /// The first rows of the file.
    public var rows = 1_000
    /// The first columns; a wider file says how many it has.
    public var columns = 200
    /// The most characters of one value (and of a column's name or type).
    public var cellCharacters = 300
    /// DuckDB is interrupted after this many seconds; the preview then says so.
    public var seconds = 5.0
    /// How long after the interrupt the caller waits before it gives up on the engine.
    public var graceSeconds = 3.0
    /// DuckDB's `memory_limit`.
    public var memory = "512MB"
    /// DuckDB's `threads`.
    public var threads = 2
    /// DuckDB's `max_temp_directory_size`: what may be spilled to the scratch folder.
    public var temporaryStorage = "64MB"
    public init() {}
}

public struct ParquetPreviewColumn: Sendable, Equatable {
    /// As the file says, cut to the limit, on one line. Text to show; never executed.
    public var name: String
    /// DuckDB's name of the type, e.g. "BIGINT" or "STRUCT(a INTEGER)".
    public var typeName: String
    /// Numbers are drawn right-aligned, as in the app's result grid.
    public var isNumber: Bool
}

public struct ParquetPreviewTable: Sendable, Equatable {
    /// The columns that were read: the first `limits.columns` of `columnCount`.
    public var columns: [ParquetPreviewColumn]
    /// How many columns the file has.
    public var columnCount: Int
    /// Row by row, a text per column that was read; nil is NULL.
    public var rows: [[String?]]
    /// The columns (by their place in `columns`) whose values DuckDB could not hold within its
    /// memory: their cells are nil, and are no NULLs.
    public var tooLarge: Set<Int> = []
    /// From the file's metadata; nil when that could not be read.
    public var rowCount: Int?
    public var fileSize: Int
    public var seconds: Double
}

/// Why there is no table. Each is a plain sentence for the person.
public enum ParquetPreviewError: Error, Sendable, Equatable {
    case notAFile
    case timedOut(seconds: Double)
    case noColumns
    /// DuckDB's own words about the file, first line, cut.
    case unreadable(String)
    case engine(String)

    public var sentence: String {
        switch self {
        case .notAFile: return "This is not a file that can be previewed."
        case .timedOut(let seconds): return "Reading this Parquet file took longer than \(Int(seconds)) seconds, so the preview stopped."
        case .noColumns: return "This Parquet file has no columns."
        case .unreadable(let reason): return "This Parquet file cannot be read. \(reason)"
        case .engine(let reason): return "The preview could not be made. \(reason)"
        }
    }
}

/// The scratch folders of previews: one per read, inside `root` (the extension's own temporary
/// directory, in its sandbox container). A read removes its folder when it ends; what an
/// earlier process left behind (it was killed, it crashed) is removed when the next one starts.
public enum ParquetPreviewScratch {
    static let prefix = "preview-"

    /// "preview-<pid>-<uuid>": the process that owns it is in the name.
    static func make(in root: URL) throws -> URL {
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
}

/// One locked-down DuckDB for one file. Not thread-safe: use it from one thread, except
/// `interrupt()`.
public final class ParquetPreviewEngine {
    private var connection: PreviewConnection?
    private let scratch: URL
    /// The only path DuckDB may touch: a link of our own making to the file.
    private let link: String
    public let limits: ParquetPreviewLimits
    private let fileSize: Int
    /// The file with every link in its path resolved, as the system says it.
    private let realPath: String

    /// What is set when the database is opened ...
    static func openSettings(_ limits: ParquetPreviewLimits, scratch: URL) -> [(String, String)] {
        [("autoinstall_known_extensions", "false"), ("autoload_known_extensions", "false"),
         ("allow_community_extensions", "false"), ("allow_unsigned_extensions", "false"),
         ("allow_extensions_metadata_mismatch", "false"),
         // Neither folder exists, and nothing can make them: external access is off.
         ("extension_directory", scratch.appendingPathComponent("no-extensions").path),
         ("secret_directory", scratch.appendingPathComponent("no-secrets").path),
         ("home_directory", scratch.appendingPathComponent("no-home").path),
         ("allow_persistent_secrets", "false"),
         ("enable_external_file_cache", "false"),
         ("memory_limit", limits.memory), ("threads", String(limits.threads))]
    }

    /// ... and what DuckDB only takes as a statement, in this order: the one path first, then
    /// external access off (the path cannot be widened after that), then the lock.
    static func lockStatements(_ limits: ParquetPreviewLimits, scratch: URL, link: String) -> [String] {
        ["SET temp_directory = \(literal(scratch.appendingPathComponent("tmp").path))",
         "SET max_temp_directory_size = \(literal(limits.temporaryStorage))",
         "SET disabled_filesystems = 'HTTPFileSystem,S3FileSystem,HuggingFaceFileSystem'",
         "SET allowed_paths = [\(literal(link))]",
         "SET enable_external_access = false",
         "SET lock_configuration = true"]
    }

    private static func literal(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "''") + "'" }

    /// Paths of our own making go into the six SET statements above (DuckDB has no other way
    /// to take them). They are the scratch folder's, never the file's; a scratch folder with
    /// anything in its path that SQL or a glob could read differently is refused outright.
    static func isPlain(_ path: String) -> Bool {
        !path.isEmpty && path.unicodeScalars.allSatisfy { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F && !"'\"*?[]{}\\;".unicodeScalars.contains(scalar)
        }
    }

    /// Opens DuckDB for `file`. `scratchRoot` is where the scratch folder is made.
    public init(file: URL, scratchRoot: URL, limits: ParquetPreviewLimits = .init()) throws {
        self.limits = limits
        guard PreviewDuckDB.registered else { throw ParquetPreviewError.engine("DuckDB's Parquet reader could not be registered.") }
        // The file itself: something that exists and is a regular file (through any links).
        var status = stat()
        guard stat(file.path, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG else { throw ParquetPreviewError.notAFile }
        fileSize = Int(status.st_size)
        guard let resolved = realpath(file.path, nil) else { throw ParquetPreviewError.notAFile }
        realPath = String(cString: resolved)
        free(resolved)
        ParquetPreviewScratch.sweep(scratchRoot)
        do { scratch = try ParquetPreviewScratch.make(in: scratchRoot) } catch { throw ParquetPreviewError.engine("No scratch folder could be made.") }
        link = scratch.appendingPathComponent("preview.parquet").path
        do {
            guard Self.isPlain(link) else { throw ParquetPreviewError.engine("The scratch folder has a name that cannot be used.") }
            do { try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: file.path) } catch { throw ParquetPreviewError.engine("The file could not be handed to DuckDB.") }
            try open()
        } catch {
            close()
            throw error
        }
    }

    private func open() throws {
        guard let opened = PreviewConnection(settings: Self.openSettings(limits, scratch: scratch)) else { throw ParquetPreviewError.engine("DuckDB could not be started.") }
        connection = opened
        for statement in Self.lockStatements(limits, scratch: scratch, link: link) {
            if case .failure = run(statement, path: nil, reads: false) { throw ParquetPreviewError.engine("DuckDB could not be locked down.") }
        }
        // Believe it only when DuckDB says so itself.
        let wanted = ["enable_external_access": "false", "lock_configuration": "true", "autoinstall_known_extensions": "false",
                      "autoload_known_extensions": "false", "allow_unsigned_extensions": "false", "allow_community_extensions": "false",
                      "allow_persistent_secrets": "false"]
        guard let found = opened.settings() else { throw ParquetPreviewError.engine("DuckDB could not be locked down.") }
        for (name, value) in wanted where found[name] != value { throw ParquetPreviewError.engine("DuckDB is not locked down (\(name)).") }
        // One allowed path, and it is the file: DuckDB keeps what the link resolves to.
        guard case .success(let allowed) = run("SELECT (len(current_setting('allowed_paths')) = 1 AND current_setting('allowed_paths')[1] = ?)::VARCHAR", path: realPath),
              allowed.first?.first == "true" else { throw ParquetPreviewError.engine("DuckDB is not locked down (allowed_paths).") }
        // No directory, except the scratch folder's own "tmp" (DuckDB allows itself its temp_directory).
        guard case .success(let folders) = run("SELECT (len(d) = 0 OR (len(d) = 1 AND starts_with(d[1], ?)))::VARCHAR FROM (SELECT current_setting('allowed_directories') AS d)",
                                               path: scratch.appendingPathComponent("tmp").path),
              folders.first?.first == "true" else { throw ParquetPreviewError.engine("DuckDB is not locked down (allowed_directories).") }
    }

    /// The first rows. Three fixed statements; `seconds` of DuckDB at most.
    public func read() -> Result<ParquetPreviewTable, ParquetPreviewError> {
        let started = Date()
        let watchdog = PreviewWatchdog(seconds: limits.seconds) { [weak self] in self?.interrupt() }
        defer { watchdog.stop() }
        func failure(_ message: String) -> ParquetPreviewError {
            watchdog.fired ? .timedOut(seconds: limits.seconds) : .unreadable(describe(message))
        }
        // 1. The columns: names and types, as data.
        let described: [[String?]]
        switch run("DESCRIBE SELECT * FROM read_parquet(?)", path: link) {
        case .success(let rows): described = rows
        case .failure(let failed): return .failure(failure(failed.message))
        }
        guard !described.isEmpty else { return .failure(.noColumns) }
        let shown = described.prefix(limits.columns)
        let columns = shown.map { row -> ParquetPreviewColumn in
            let type = row.count > 1 ? (row[1] ?? "") : ""
            return ParquetPreviewColumn(name: PreviewText.oneLine(row[0] ?? "", limit: limits.cellCharacters),
                                        typeName: PreviewText.oneLine(type, limit: limits.cellCharacters), isNumber: Self.isNumber(type))
        }
        // 2. The first rows, each value as DuckDB writes it, cut by DuckDB. By position: the
        // statement is made of numbers, nothing of the file's.
        let cut = limits.cellCharacters + 1
        let values = shown.enumerated().map { Self.shownValue(at: $0.offset + 1, type: $0.element.count > 1 ? ($0.element[1] ?? "") : "", cut: cut) }
        var rows: [[String?]]
        var tooLarge: Set<Int> = []
        switch run("SELECT \(values.joined(separator: ", ")) FROM read_parquet(?) LIMIT \(limits.rows)", path: link) {
        case .success(let read): rows = read
        case .failure(let failed):
            // Values that DuckDB cannot hold at all within its memory: the columns that can be
            // read are shown, and the others say that they are too large.
            guard Self.isOutOfMemory(failed.message), !watchdog.fired, values.count > 1 else { return .failure(failure(failed.message)) }
            var read: [Int: [String?]] = [:]
            /// A group of columns that cannot be read together is read in two halves.
            func take(_ group: Range<Int>) -> PreviewFailure? {
                switch run("SELECT \(values[group].joined(separator: ", ")) FROM read_parquet(?) LIMIT \(limits.rows)", path: link) {
                case .success(let part):
                    for (offset, column) in group.enumerated() { read[column] = part.map { $0[offset] } }
                    return nil
                case .failure(let failed):
                    guard Self.isOutOfMemory(failed.message), !watchdog.fired else { return failed }
                    if group.count == 1 { tooLarge.insert(group.lowerBound); return nil }
                    let middle = group.lowerBound + group.count / 2
                    return take(group.lowerBound..<middle) ?? take(middle..<group.upperBound)
                }
            }
            let middle = values.count / 2
            if let other = take(0..<middle) ?? take(middle..<values.count) { return .failure(failure(other.message)) }
            guard let count = read.values.first?.count else { return .failure(failure(failed.message)) }
            rows = (0..<count).map { row in values.indices.map { read[$0].flatMap { row < $0.count ? $0[row] : nil } } }
        }
        for row in rows.indices {
            for column in rows[row].indices {
                if let text = rows[row][column] { rows[row][column] = PreviewText.oneLine(text, limit: limits.cellCharacters) }
            }
        }
        // 3. How many rows there are, from the footer of the file.
        var rowCount: Int?
        if case .success(let counted) = run("SELECT sum(num_rows)::BIGINT::VARCHAR FROM parquet_file_metadata(?)", path: link), let text = counted.first?.first ?? nil {
            rowCount = Int(text)
        }
        return .success(ParquetPreviewTable(columns: Array(columns), columnCount: described.count, rows: rows, tooLarge: tooLarge, rowCount: rowCount,
                                            fileSize: fileSize, seconds: Date().timeIntervalSince(started)))
    }

    /// For the tests and the checks: runs a statement on the locked connection and returns
    /// DuckDB's refusal, or nil when DuckDB ran it. Never used by the preview.
    public func refusal(of statement: String) -> String? {
        if case .failure(let failed) = run(statement, path: nil, reads: false) { return failed.message }
        return nil
    }

    /// Safe from any thread.
    public func interrupt() { connection?.interrupt() }

    /// Closes DuckDB and removes the scratch folder.
    public func close() {
        connection?.close()
        try? FileManager.default.removeItem(at: scratch)
    }
    deinit { close() }

    /// The expression for one column, by position: the value as text, cut by DuckDB. A text,
    /// a blob and a list are cut before they are written as text, so that a few very large
    /// values are not written out whole (and a second time) only to be cut.
    static func shownValue(at position: Int, type: String, cut: Int) -> String {
        let name = type.uppercased()
        if name == "VARCHAR" { return "left(#\(position), \(cut))" }
        if name == "BLOB" || name.hasSuffix("[]") { return "left(#\(position)[1:\(cut)]::VARCHAR, \(cut))" }
        return "left(#\(position)::VARCHAR, \(cut))"
    }

    static func isOutOfMemory(_ message: String) -> Bool { message.hasPrefix("Out of Memory Error") }

    static func isNumber(_ type: String) -> Bool {
        let name = type.uppercased()
        return ["TINYINT", "SMALLINT", "INTEGER", "BIGINT", "HUGEINT", "UTINYINT", "USMALLINT", "UINTEGER", "UBIGINT", "UHUGEINT", "FLOAT", "DOUBLE"].contains(name)
            || name.hasPrefix("DECIMAL")
    }

    /// DuckDB's message for the person: its first line, without our scratch path, cut.
    private func describe(_ message: String) -> String {
        var text = message.replacingOccurrences(of: link, with: "the file").replacingOccurrences(of: realPath, with: "the file")
            .replacingOccurrences(of: scratch.path, with: "")
        if let line = text.split(whereSeparator: \.isNewline).first { text = String(line) }
        return PreviewText.oneLine(text, limit: 240)
    }

    /// One statement, optionally with the path as its single bound parameter.
    private func run(_ sql: String, path: String?, reads: Bool = true) -> Result<[[String?]], PreviewFailure> {
        guard let connection else { return .failure(PreviewFailure(message: "DuckDB is closed.")) }
        return connection.run(sql, binding: path.map { [$0] } ?? [], reads: reads)
    }
}

public enum ParquetPreview {
    /// The whole of a preview's reading: open locked down, read, close, clean up. Blocks for
    /// `limits.seconds + limits.graceSeconds` at most: DuckDB is interrupted at the first,
    /// and at the second the caller is given the sentence whether or not DuckDB has come back
    /// (its thread is then left to end by itself; a preview's process does not live long).
    public static func read(_ file: URL, scratchRoot: URL, limits: ParquetPreviewLimits = .init()) -> Result<ParquetPreviewTable, ParquetPreviewError> {
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            let outcome: Result<ParquetPreviewTable, ParquetPreviewError>
            do {
                let engine = try ParquetPreviewEngine(file: file, scratchRoot: scratchRoot, limits: limits)
                outcome = engine.read()
                engine.close()
            } catch let error as ParquetPreviewError {
                outcome = .failure(error)
            } catch {
                outcome = .failure(.engine("DuckDB could not be started."))
            }
            box.set(outcome)
            done.signal()
        }
        thread.name = "parquet-preview"
        thread.stackSize = 8 << 20
        thread.start()
        if done.wait(timeout: .now() + limits.seconds + limits.graceSeconds) == .timedOut { return .failure(.timedOut(seconds: limits.seconds)) }
        return box.get() ?? .failure(.engine("DuckDB did not answer."))
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Result<ParquetPreviewTable, ParquetPreviewError>?
        func set(_ new: Result<ParquetPreviewTable, ParquetPreviewError>) { lock.lock(); value = new; lock.unlock() }
        func get() -> Result<ParquetPreviewTable, ParquetPreviewError>? { lock.lock(); defer { lock.unlock() }; return value }
    }
}
