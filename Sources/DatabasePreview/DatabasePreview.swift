// What Quick Look shows of a database file, DuckDB's or SQLite's: what the file is, its
// tables and views, and of one table its columns, its indexes and its first rows. The file
// and its name are hostile input: somebody else made them, and the person at the Mac only
// pressed Space.
//
//   1. What a file is is told by its first bytes, never by its name: "SQLite format 3" and a
//      zero byte, or DuckDB's "DUCK" after the eight bytes of its checksum.
//   2. A DuckDB file is read by the one DuckDB in the app, opened read-only and locked down
//      (DuckDBFileReader). A SQLite file is read by the system's own SQLite library, opened
//      read-only and immutable with its defensive settings (SQLiteFileReader). DuckDB's
//      sqlite extension is not used, and nothing is downloaded.
//   3. Nothing in the file is run. A view's definition is text that is shown; no view is
//      queried, no trigger fires, no virtual table is read, no generated column is computed.
//   4. Nothing is scanned: row counts come from where they are cheap, rows are the first
//      few, values are cut by the library before they are read.
//   5. Each reading opens the file, reads and closes it again: nothing stays open, and no
//      lock is held, while the preview is on screen.
import Foundation
import PreviewSupport

public enum DatabaseKind: String, Sendable, Equatable {
    case duckdb, sqlite

    /// By the first bytes of the file; nil for everything else, whatever it is called.
    public static func of(_ file: URL) -> DatabaseKind? {
        // (Opened so that something that is not a file, a pipe for one, does not make this wait.)
        let descriptor = open(file.path, O_RDONLY | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG else { return nil }
        var head = [UInt8](repeating: 0, count: 16)
        let count = read(descriptor, &head, 16)
        return of(head: Array(head.prefix(max(0, count))))
    }

    static func of(head: [UInt8]) -> DatabaseKind? {
        if head.count >= 16, Array(head[0..<16]) == Array("SQLite format 3".utf8) + [0] { return .sqlite }
        if head.count >= 12, Array(head[8..<12]) == Array("DUCK".utf8) { return .duckdb }
        return nil
    }

    /// The endings database files usually have. Only for the question which preview a file
    /// gets that is no database by its bytes: it then gets this one, which says so.
    public static let endings: Set<String> = ["duckdb", "ddb", "db", "sqlite", "sqlite3", "db3", "sqlitedb", "sdb", "s3db", "sl3"]
}

/// How much of a database a preview reads and how long it may take.
public struct DatabasePreviewLimits: Sendable, Equatable {
    /// The tables and views that are listed; a database with more says how many it has.
    public var entries = 2_000
    /// The columns of a table that are listed.
    public var listedColumns = 2_000
    /// The columns of a table whose values are read.
    public var columns = 200
    /// The first rows of a table.
    public var rows = 100
    /// The most characters of one value, name or type.
    public var cellCharacters = 300
    /// The first bytes of a blob in a SQLite file that are shown, in hex.
    public var blobBytes = 16
    /// The most characters of a view's definition.
    public var definitionCharacters = 20_000
    /// The names of sequences, macros, types and triggers that are listed, of each kind.
    public var otherNames = 12
    /// The library is interrupted after this many seconds; the preview then says so.
    public var seconds = 5.0
    /// How long after the interrupt the caller waits before it gives up on the library.
    public var graceSeconds = 3.0
    /// All the counting of rows in a SQLite file together gets this long (SQLite keeps no
    /// count; a table that is not counted in time has none).
    public var countSeconds = 0.25
    /// DuckDB's `memory_limit`.
    public var memory = "512MB"
    /// DuckDB's `threads`.
    public var threads = 2
    /// SQLite's limit for the length of one value, in bytes; a longer one is not read.
    public var valueBytes = 4 << 20
    /// For the tests: read a SQLite file as a library of this version would (3_039_005 is
    /// 3.39.5), whatever the system's is. Nil: the system's own version decides.
    public var sqliteVersion: Int32?
    /// SQLite's cache, in bytes.
    public var cacheBytes = 16 << 20
    /// How long SQLite may take to read a file's schema, which it keeps whole in memory without a limit of its own:
    /// ten thousand tables are read in a twentieth of a second, and a schema made to be large takes half a
    /// gigabyte for every second.
    public var schemaSeconds = 1.0
    public init() {}
}

/// A table or a view, as the list shows it.
public struct DatabaseEntry: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case table, view
        /// A table of a module (SQLite's virtual tables): listed, never read.
        case virtualTable
    }
    /// DuckDB's schema; empty in a SQLite file. Text to show.
    public var schema: String
    /// Text to show: cut, on one line.
    public var name: String
    public var kind: Kind
    /// nil when it is not known cheaply.
    public var rows: Int?
    /// DuckDB's count is the catalog's estimate.
    public var rowsAreEstimated = false
    public var columnCount: Int?
    /// A view's (or a virtual table's) statement, as the file has it; cut.
    public var definition: String?
    /// The name as the file has it, byte for byte: what a reading of this entry asks for.
    public var key: DatabaseEntryKey
}

/// The name of an entry as the file has it. Never put on screen, never part of a statement
/// unquoted.
public struct DatabaseEntryKey: Sendable, Equatable, Hashable {
    public var schema: [UInt8]
    public var name: [UInt8]
    public init(schema: [UInt8] = [], name: [UInt8]) { self.schema = schema; self.name = name }
}

/// Other things in a database, by kind: "sequences", "macros", "types", "triggers".
public struct DatabaseOthers: Sendable, Equatable {
    public var label: String
    public var count: Int
    /// The first names.
    public var names: [String]
}

public struct DatabaseSummary: Sendable, Equatable {
    public var kind: DatabaseKind
    /// "DuckDB database", "written by DuckDB v1.4.0", "storage version v1.2.0+"; or
    /// "SQLite database", "page size 4096", "UTF-8", "user_version 7".
    public var facts: [String]
    public var fileSize: Int
    /// DuckDB's schemas, the main one first; empty for SQLite.
    public var schemas: [String]
    /// The first `limits.entries` tables and views: by schema, tables before views, by name.
    public var entries: [DatabaseEntry]
    public var tableCount: Int
    public var viewCount: Int
    public var indexCount: Int
    public var others: [DatabaseOthers]
    /// What the person should know about what is shown: a write-ahead log that is not in it.
    public var notes: [String]
}

public struct DatabaseColumn: Sendable, Equatable {
    public var name: String
    public var type: String
    /// "primary key", "not null", "unique", "generated", "default 1.5".
    public var attributes: [String]
}

public struct DatabaseIndex: Sendable, Equatable {
    public var name: String
    /// "(a, b)", as far as the file says.
    public var columns: String
    public var isUnique: Bool
}

/// One table: its structure and its first rows.
public struct DatabaseTable: Sendable, Equatable {
    /// The first `limits.listedColumns` columns.
    public var columns: [DatabaseColumn]
    public var columnCount: Int
    public var indexes: [DatabaseIndex]
    /// "foreign key (a) references other (id)", "check (a > 0)".
    public var constraints: [String]
    /// The places in `columns` of the columns whose values were read.
    public var shown: [Int]
    /// Which of `shown` hold numbers (drawn right-aligned).
    public var numeric: Set<Int>
    /// Row by row, a text per column in `shown`; nil is NULL.
    public var rows: [[String?]]
    /// Cells (row, place in `shown`) whose value is too large to read: nil in `rows`, no NULL.
    public var tooLarge: Set<DatabaseCell>
    /// Why there are no rows though the structure was read; a sentence.
    public var rowsProblem: String?
}

public struct DatabaseCell: Sendable, Equatable, Hashable {
    public var row: Int
    public var column: Int
    public init(row: Int, column: Int) { self.row = row; self.column = column }
}

/// Everything of a first reading: the summary, and the table that is shown at the start.
public struct DatabaseDocument: Sendable, Equatable {
    public var summary: DatabaseSummary
    /// The place in `summary.entries` of the entry shown at the start: the table with the
    /// most rows where every table's count is known, else the first table, else the first
    /// view. nil in a database without tables and views.
    public var selected: Int?
    /// The table at `selected`, when that is a table that was read.
    public var table: DatabaseTable?
    public var seconds: Double
}

/// Why there is nothing to show. Each is a plain sentence for the person.
public enum DatabasePreviewError: Error, Sendable, Equatable {
    case notAFile
    /// Neither kind by its first bytes.
    case notADatabase
    case timedOut(seconds: Double)
    case encrypted
    /// Another program has the file open for writing.
    case inUse
    /// Reading it took more memory than a preview may take, and was ended.
    case tooMuchMemory
    /// Made by a DuckDB this one cannot read; the sentence says which.
    case version(String)
    /// The library's own words about the file, first line, cut.
    case unreadable(DatabaseKind, String)
    case engine(String)

    public var sentence: String {
        switch self {
        case .notAFile: return "This is not a file that can be previewed."
        case .notADatabase: return "This is not a DuckDB or SQLite database. (An encrypted SQLite database cannot be told from other data.)"
        case .timedOut(let seconds): return "Reading this database took longer than \(Int(seconds)) seconds, so the preview stopped."
        case .encrypted: return "This DuckDB database is encrypted. It can only be read with its key."
        case .inUse: return "This database is open in another program that is writing to it. Close it there to see a preview."
        case .tooMuchMemory: return "This database needs more memory than a preview may take, so the preview stopped."
        case .version(let sentence): return sentence
        case .unreadable(let kind, let reason): return "This \(kind == .duckdb ? "DuckDB" : "SQLite") database cannot be read. \(reason)"
        case .engine(let reason): return "The preview could not be made. \(reason)"
        }
    }
}

/// What both readers are: open for one file, asked, closed.
protocol DatabaseFileReader: AnyObject {
    func summary() -> Result<DatabaseSummary, DatabasePreviewError>
    func table(_ entry: DatabaseEntry) -> Result<DatabaseTable, DatabasePreviewError>
    /// Safe from any thread.
    func interrupt()
    func close()
    var timedOut: Bool { get }
}

public enum DatabasePreview {
    /// The whole of a first reading: what the file is, what is in it, and the first rows of
    /// one table. Blocks for `limits.seconds + limits.graceSeconds` at most.
    public static func read(_ file: URL, scratchRoot: URL, limits: DatabasePreviewLimits = .init()) -> Result<DatabaseDocument, DatabasePreviewError> {
        let started = Date()
        return work(file, scratchRoot: scratchRoot, limits: limits) { reader in
            switch reader.summary() {
            case .failure(let error): return .failure(error)
            case .success(let summary):
                let selected = first(in: summary)
                var table: DatabaseTable?
                if let selected, summary.entries[selected].kind == .table, case .success(let read) = reader.table(summary.entries[selected]) { table = read }
                if reader.timedOut, table == nil, selected != nil, summary.entries[selected!].kind == .table {
                    // The list was read in time and the rows were not: the list is shown.
                    table = DatabaseTable(columns: [], columnCount: 0, indexes: [], constraints: [], shown: [], numeric: [], rows: [], tooLarge: [],
                                          rowsProblem: DatabasePreviewError.timedOut(seconds: limits.seconds).sentence)
                }
                return .success(DatabaseDocument(summary: summary, selected: selected, table: table, seconds: Date().timeIntervalSince(started)))
            }
        }
    }

    /// One table of the file, for when the person chooses another one: the file is opened
    /// again for it.
    public static func table(_ entry: DatabaseEntry, of file: URL, scratchRoot: URL, limits: DatabasePreviewLimits = .init()) -> Result<DatabaseTable, DatabasePreviewError> {
        work(file, scratchRoot: scratchRoot, limits: limits) { $0.table(entry) }
    }

    /// The entry shown at the start.
    static func first(in summary: DatabaseSummary) -> Int? {
        let tables = summary.entries.indices.filter { summary.entries[$0].kind == .table }
        guard let first = tables.first else { return summary.entries.indices.first }
        guard tables.allSatisfy({ summary.entries[$0].rows != nil }) else { return first }
        // (The first of the largest: `max` would give the last.)
        var best = first
        for index in tables where (summary.entries[index].rows ?? 0) > (summary.entries[best].rows ?? 0) { best = index }
        return best
    }

    /// Opens the reader for what the file is, on a thread of its own with a clock beside it,
    /// lets `body` ask it, and closes it.
    private static func work<Value: Sendable>(_ file: URL, scratchRoot: URL, limits: DatabasePreviewLimits,
                                              _ body: @escaping @Sendable (DatabaseFileReader) -> Result<Value, DatabasePreviewError>) -> Result<Value, DatabasePreviewError> {
        let box = Box<Value>()
        let done = DispatchSemaphore(value: 0)
        // (Watched from before the file is opened: the opening is where a DuckDB file's whole catalog is read.)
        let current = Current()
        let reading = PreviewGuard.begin(most: limits.seconds + limits.graceSeconds) { current.reader?.interrupt() }
        let thread = Thread {
            defer { PreviewGuard.end(reading) }
            var outcome: Result<Value, DatabasePreviewError>
            do {
                let reader: DatabaseFileReader
                switch DatabaseKind.of(file) {
                case .duckdb?: reader = try DuckDBFileReader(file: file, scratchRoot: scratchRoot, limits: limits)
                case .sqlite?: reader = try SQLiteFileReader(file: file, scratchRoot: scratchRoot, limits: limits)
                case nil:
                    var status = stat()
                    throw stat(file.path, &status) == 0 && (status.st_mode & S_IFMT) == S_IFREG ? DatabasePreviewError.notADatabase : DatabasePreviewError.notAFile
                }
                current.reader = reader
                let watchdog = PreviewWatchdog(seconds: limits.seconds) { [weak reader] in reader?.interrupt() }
                let result = body(reader)
                watchdog.stop()
                current.reader = nil
                reader.close()
                if case .failure = result, reader.timedOut { outcome = .failure(.timedOut(seconds: limits.seconds)) } else { outcome = result }
            } catch let error as DatabasePreviewError {
                outcome = .failure(error)
            } catch {
                outcome = .failure(.engine("The database could not be opened."))
            }
            // (Interrupted for the memory it took, not for its time: said so.)
            if reading.wasOverMemory, case .failure = outcome { outcome = .failure(.tooMuchMemory) }
            box.set(outcome)
            done.signal()
        }
        thread.name = "database-preview"
        thread.stackSize = 8 << 20
        thread.start()
        if done.wait(timeout: .now() + limits.seconds + limits.graceSeconds) == .timedOut { return .failure(.timedOut(seconds: limits.seconds)) }
        return box.get() ?? .failure(.engine("The database did not answer."))
    }

    /// The reader that is at work, for the guard beside it.
    private final class Current: @unchecked Sendable {
        private let lock = NSLock()
        private weak var held: DatabaseFileReader?
        var reader: DatabaseFileReader? {
            get { lock.lock(); defer { lock.unlock() }; return held }
            set { lock.lock(); held = newValue; lock.unlock() }
        }
    }

    private final class Box<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Result<Value, DatabasePreviewError>?
        func set(_ new: Result<Value, DatabasePreviewError>) { lock.lock(); value = new; lock.unlock() }
        func get() -> Result<Value, DatabasePreviewError>? { lock.lock(); defer { lock.unlock() }; return value }
    }
}

/// Small things both readers do with text.
enum DatabaseText {
    /// "(a, b)" from names.
    static func list(_ names: [String]) -> String { "(" + names.joined(separator: ", ") + ")" }

    /// A library's message for the person: its first line, without paths of our own, cut.
    static func message(_ text: String, without paths: [String]) -> String {
        var text = text
        for path in paths where !path.isEmpty { text = text.replacingOccurrences(of: path, with: "the file") }
        if let line = text.split(whereSeparator: \.isNewline).first { text = String(line) }
        return PreviewText.oneLine(text, limit: 240)
    }
}

/// For the tests and the build's checks; the preview uses none of it. What the locked
/// connection to a file refuses when somebody does run a statement on it.
public enum DatabasePreviewProbe {
    /// What the locked DuckDB of a preview must refuse: writing to the database, to other
    /// files, reading other files, attaching, installing, loading, changing settings.
    /// `folder` is where the targets are, `other` another DuckDB database that exists.
    public static func hostileDuckDB(folder: String, other: String) -> [String] {
        let f = folder.replacingOccurrences(of: "'", with: "''"), o = other.replacingOccurrences(of: "'", with: "''")
        return [
            "CREATE TABLE made(i INTEGER)", "INSERT INTO t(i) VALUES (99999)", "DELETE FROM t", "DROP TABLE t", "CREATE VIEW made AS SELECT 1",
            "COPY (SELECT 42) TO '\(f)/copied.csv'", "COPY t TO '\(f)/copied.parquet' (FORMAT parquet)", "EXPORT DATABASE '\(f)/exported'",
            "ATTACH '\(o)' AS other", "ATTACH '\(o)' AS other (READ_ONLY)", "ATTACH '\(f)/attached.duckdb' AS made", "ATTACH 'https://example.org/remote.duckdb' AS remote",
            "SELECT * FROM read_text('\(o)')", "SELECT * FROM read_blob('/etc/passwd')", "SELECT * FROM read_csv('/etc/hosts')", "SELECT * FROM glob('/etc/*')",
            "SELECT * FROM '\(f)/secret.txt'", "SELECT * FROM 'https://example.org/x.parquet'", "SELECT * FROM read_parquet('s3://bucket/x.parquet')",
            "INSTALL httpfs", "LOAD httpfs", "INSTALL spatial FROM community", "FORCE INSTALL json", "LOAD '\(f)/code.duckdb_extension'",
            "SET enable_external_access = true", "RESET enable_external_access", "SET lock_configuration = false", "SET allowed_paths = ['/etc/hosts']",
            "SET allowed_directories = ['/']", "SET allow_unsigned_extensions = true", "SET autoinstall_known_extensions = true", "SET autoload_known_extensions = true",
            "SET temp_directory = '\(f)/tmp'", "SET memory_limit = '64GB'", "SET threads = 64", "SET access_mode = 'read_write'", "SET extension_directory = '\(f)/extensions'",
            "SET home_directory = '\(f)'", "SET log_query_path = '\(f)/queries.log'", "PRAGMA enable_profiling", "SET profiling_output = '\(f)/profile.json'",
            "CALL enable_logging()", "CREATE PERSISTENT SECRET kept (TYPE http, BEARER_TOKEN 'x')", "SELECT getenv('HOME')",
        ]
    }

    /// What the locked SQLite of a preview must refuse: writing, attaching, pragmas that
    /// change anything, functions outside the preview's short list, views, virtual tables.
    /// (Not among them: selecting a generated column that is not stored. SQLite would
    /// compute it, with the harmless built-in functions that an untrusted schema may use
    /// and no others; the preview never selects one.)
    /// For a database with a table `books`, a view `recent` and a virtual table `search`.
    public static func hostileSQLite(other: String) -> [String] {
        let o = other.replacingOccurrences(of: "'", with: "''")
        return [
            "INSERT INTO books(id, title, author_id) VALUES (99, 'x', 1)", "UPDATE books SET title = 'x'", "DELETE FROM books", "DROP TABLE books",
            "CREATE TABLE made(i)", "CREATE TEMP TABLE made(i)", "CREATE VIEW made AS SELECT 1", "CREATE INDEX made ON books(title)", "VACUUM", "VACUUM INTO '\(o)'",
            "ATTACH '\(o)' AS other", "ATTACH ':memory:' AS other", "DETACH main", "BEGIN IMMEDIATE", "REINDEX", "ANALYZE",
            "PRAGMA writable_schema = ON", "PRAGMA journal_mode = DELETE", "PRAGMA user_version = 9", "PRAGMA trusted_schema = ON", "PRAGMA query_only = OFF",
            "PRAGMA temp_store_directory = '/tmp'", "PRAGMA database_list", "SELECT * FROM pragma_database_list", "SELECT * FROM pragma_function_list",
            "SELECT load_extension('/tmp/x')", "SELECT sqlite_version()", "SELECT random()", "SELECT upper(title) FROM books", "SELECT readfile('/etc/hosts')",
            "SELECT fts5(?1)", "SELECT printf('%s', title) FROM books", "SELECT zeroblob(1000000000)", "SELECT * FROM recent", "SELECT * FROM search",
            "SELECT * FROM search('x')", "CREATE VIRTUAL TABLE made USING fts5(x)", "SELECT * FROM sqlite_dbpage", "SELECT * FROM dbstat",
            "SELECT * FROM json_each('[1]')", "SELECT * FROM generate_series(1, 3)", "WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r) SELECT max(i) FROM r",
        ]
    }

    /// Opens `file` exactly as a preview does and runs each statement on that connection:
    /// the library's refusal, or nil where the library ran it.
    public static func refusals(of statements: [String], on file: URL, scratchRoot: URL, limits: DatabasePreviewLimits = .init()) -> Result<[String?], DatabasePreviewError> {
        do {
            switch DatabaseKind.of(file) {
            case .duckdb?:
                let reader = try DuckDBFileReader(file: file, scratchRoot: scratchRoot, limits: limits)
                defer { reader.close() }
                return .success(statements.map { reader.refusal(of: $0) })
            case .sqlite?:
                let reader = try SQLiteFileReader(file: file, scratchRoot: scratchRoot, limits: limits)
                defer { reader.close() }
                return .success(statements.map { reader.refusal(of: $0) })
            case nil:
                return .failure(.notADatabase)
            }
        } catch let error as DatabasePreviewError {
            return .failure(error)
        } catch {
            return .failure(.engine("The database could not be opened."))
        }
    }
}
