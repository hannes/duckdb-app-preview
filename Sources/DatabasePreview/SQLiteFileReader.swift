// Reading ONE SQLite database file for the Quick Look preview, with the system's own SQLite
// (libsqlite3, part of macOS; DuckDB's sqlite extension is not in the app and is not used).
//
//   1. The file is opened READ ONLY and IMMUTABLE (`file:...?mode=ro&immutable=1`): SQLite
//      takes no lock, makes no file beside it and reads nothing beside it, neither a
//      write-ahead log nor a journal. In the App Sandbox it could not read those anyway. A
//      database in WAL mode is shown as its main file has it, and a note says so.
//   2. The connection is set up defensively before the first question: SQLITE_DBCONFIG_DEFENSIVE,
//      the schema not trusted, views and triggers switched off, no loading of extensions,
//      every module of virtual tables removed, limits on the length of a value and of a
//      statement, no attaching, memory for temporary things, a bounded cache.
//   3. An authorizer allows reading, a short list of functions and four pragmas, and denies
//      everything else, whatever statement asks for it.
//   4. The statements are fixed, with one exception: the rows of a table are selected by the
//      table's and the columns' names, which SQLite takes only in the statement's text. They
//      are put there in double quotes with every double quote doubled, byte for byte as the
//      file has them. The names for the pragmas are bound values.
//   5. Nothing in the file is run: no view is queried (and they are off), no trigger fires
//      (reading fires none, and they are off), a virtual table is listed and never read
//      (and its module is gone), a generated column that is not stored is listed and not
//      selected.
//   6. Nothing is scanned without a clock: SQLite keeps no row counts, so tables are counted
//      (a walk of the table's or an index's pages) for `limits.countSeconds` together, and
//      a table that is not counted by then has no count. Measured on a file of 2.4 GB that
//      the system had in memory: 20 million narrow rows 58 ms, 1.5 million rows of a
//      kilobyte each 229 ms, a table with an index at once (the index is counted). Rows are the first `limits.rows`;
//      a value longer than `limits.valueBytes` is not read at all, only its size.
import CPreviewSQLite
import Foundation
import PreviewSupport

final class SQLiteFileReader: DatabaseFileReader {
    private var db: OpaquePointer?
    private let realPath: String
    private let limits: DatabasePreviewLimits
    private let fileSize: Int
    private let header: Header
    private let clock = Clock()
    private let lock = NSLock()
    private var interrupted = false
    /// Stopped from outside, or the time for the whole reading is over (it counts from the moment the file is opened).
    var timedOut: Bool {
        lock.lock()
        let stopped = interrupted
        lock.unlock()
        return stopped || clock.isOver
    }
    /// octet_length() tells a value's size without reading the value (SQLite 3.43 and later).
    /// Decided when the file is opened, by the version of the library that is loaded; on an
    /// older one no statement with octet_length is ever prepared (and the authorizer refuses
    /// the name), and length() stands in for it.
    ///
    /// What else is used, and since when SQLite has it (the app runs on macOS 13 and later;
    /// the SDK's sqlite3.h marks sqlite3_changes64, of SQLite 3.37, as there since macOS 12.3
    /// and sqlite3_value_encoding, of 3.40, since macOS 14.2: so macOS 13 has 3.37 to 3.39,
    /// and 14.0 and 14.1 have no more than that):
    ///   file: URI with mode=ro (3.7.7) and immutable=1 (3.8.5); sqlite3_close_v2 (3.7.14);
    ///   PRAGMA query_only (3.8.0), cell_size_check (3.8.11); index_xinfo and the origin of
    ///   index_list (3.9); the FTS3 tokenizer option (3.12); the load-extension option
    ///   (3.13); pragmas as table-valued functions (3.16); DEFENSIVE and table_xinfo (3.26);
    ///   WRITABLE_SCHEMA as an option (3.28); DQS_DML and DQS_DDL (3.29); ENABLE_VIEW and
    ///   sqlite3_drop_modules (3.30); TRUSTED_SCHEMA, PRAGMA trusted_schema and generated
    ///   columns in table_xinfo (3.31). Nothing but octet_length is newer than 3.31. The
    ///   schema is asked for as sqlite_master, its name in every version.
    /// A library that does not know one of the safety options (defensive, trusted schema,
    /// views, triggers, quoted strings) gives no preview: a sentence says that SQLite is not
    /// locked down. The three that are not about safety here are passed over when unknown.
    let sizesAreCheap: Bool

    /// What the first hundred bytes of a SQLite file say, read without SQLite.
    struct Header: Equatable {
        var pageSize: Int
        var isWAL: Bool
        var pageCount: Int
        /// "UTF-8", "UTF-16le", "UTF-16be"; nil in a file that has no table yet.
        var encoding: String?
        var userVersion: UInt32
        var applicationID: UInt32

        init?(_ bytes: [UInt8]) {
            guard bytes.count >= 100, DatabaseKind.of(head: bytes) == .sqlite else { return nil }
            func number(at offset: Int, bytes count: Int) -> UInt32 { (0..<count).reduce(UInt32(0)) { $0 << 8 | UInt32(bytes[offset + $1]) } }
            let size = Int(number(at: 16, bytes: 2))
            pageSize = size == 1 ? 65_536 : size
            isWAL = bytes[18] == 2 || bytes[19] == 2
            pageCount = Int(number(at: 28, bytes: 4))
            switch number(at: 56, bytes: 4) {
            case 1: encoding = "UTF-8"
            case 2: encoding = "UTF-16le"
            case 3: encoding = "UTF-16be"
            default: encoding = nil
            }
            userVersion = number(at: 60, bytes: 4)
            applicationID = number(at: 68, bytes: 4)
        }
    }

    /// The time limits, where SQLite's progress handler can read them.
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        /// When the whole reading ends, set once before the file is opened.
        private var end: Date?
        /// When the part that is running ends (the counting of rows); nil when it has no end of its own.
        private var deadline: Date?
        private var stopped = false
        func start(seconds: Double) { lock.lock(); end = Date().addingTimeInterval(seconds); lock.unlock() }
        func until(_ date: Date?) { lock.lock(); deadline = date; lock.unlock() }
        func stop() { lock.lock(); stopped = true; lock.unlock() }
        /// The statement that is running must end: its part's time or the whole reading's is over.
        var isUp: Bool { lock.lock(); defer { lock.unlock() }; let now = Date(); return stopped || (deadline.map { now >= $0 } ?? false) || (end.map { now >= $0 } ?? false) }
        /// The whole reading's time is over.
        var isOver: Bool { lock.lock(); defer { lock.unlock() }; return stopped || (end.map { Date() >= $0 } ?? false) }
    }

    /// The functions a statement of the preview may call.
    static let functions: Set<String> = ["typeof", "octet_length", "length", "substr", "hex", "count"]
    /// The pragmas a statement of the preview may use (as table-valued functions).
    static let pragmas: Set<String> = ["table_xinfo", "index_list", "index_xinfo", "foreign_key_list"]

    init(file: URL, scratchRoot: URL, limits: DatabasePreviewLimits) throws {
        self.limits = limits
        sizesAreCheap = (limits.sqliteVersion ?? sqlite3_libversion_number()) >= 3_043_000
        var status = stat()
        guard stat(file.path, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG else { throw DatabasePreviewError.notAFile }
        fileSize = Int(status.st_size)
        guard let resolved = realpath(file.path, nil) else { throw DatabasePreviewError.notAFile }
        realPath = String(cString: resolved)
        free(resolved)
        guard let handle = FileHandle(forReadingAtPath: file.path), let head = try? handle.read(upToCount: 100), let header = Header([UInt8](head)) else {
            throw DatabasePreviewError.notADatabase
        }
        try? handle.close()
        self.header = header
        // The time limit counts from here: SQLite reads all of the schema with the first statement that needs it,
        // which is one of those the connection is set up with.
        clock.start(seconds: limits.seconds)
        do {
            try open()
        } catch {
            close()
            throw error
        }
    }

    /// The path as a `file:` URI: every byte that is not a plain letter, a digit or one of
    /// "/._-" as its code, so that nothing in a name is read as part of the URI.
    static func uri(for path: String) -> String {
        var text = "file:"
        for byte in path.utf8 {
            if (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A) || byte == 0x2F || byte == 0x2E || byte == 0x5F || byte == 0x2D {
                text.unicodeScalars.append(Unicode.Scalar(byte))
            } else {
                text += String(format: "%%%02X", byte)
            }
        }
        return text + "?mode=ro&immutable=1"
    }

    private func open() throws {
        var opened: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_PRIVATECACHE | SQLITE_OPEN_FULLMUTEX
        let result = sqlite3_open_v2(Self.uri(for: realPath), &opened, flags, nil)
        lock.lock(); db = opened; lock.unlock()
        guard result == SQLITE_OK, let db = opened else {
            throw DatabasePreviewError.unreadable(.sqlite, describe(opened.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite could not open it."))
        }
        sqlite3_extended_result_codes(db, 1)
        // Defensive, and believed only when SQLite says so itself. (Entries of the schema
        // that SQLite cannot make sense of are passed over, not fatal: the flag for that is
        // the one that would also allow writing the schema, which nothing here can do: the
        // file is read-only and the authorizer below allows no writing.)
        var now: Int32 = -1
        _ = preview_sqlite_db_config(db, SQLITE_DBCONFIG_WRITABLE_SCHEMA, 1, &now)
        let wanted: [(Int32, Int32, String)] = [(SQLITE_DBCONFIG_DEFENSIVE, 1, "defensive"), (SQLITE_DBCONFIG_TRUSTED_SCHEMA, 0, "trusted schema"),
                                                (SQLITE_DBCONFIG_ENABLE_VIEW, 0, "views"), (SQLITE_DBCONFIG_ENABLE_TRIGGER, 0, "triggers"),
                                                (SQLITE_DBCONFIG_DQS_DML, 0, "quoted strings"), (SQLITE_DBCONFIG_DQS_DDL, 0, "quoted strings")]
        for (option, value, name) in wanted {
            now = -1
            guard preview_sqlite_db_config(db, option, value, &now) == SQLITE_OK, now == value else { throw DatabasePreviewError.engine("SQLite is not locked down (\(name)).") }
        }
        // (An SQLite built without the loading of extensions says so by refusing the option.)
        now = -1
        _ = preview_sqlite_db_config(db, SQLITE_DBCONFIG_ENABLE_LOAD_EXTENSION, 0, &now)
        guard now <= 0 else { throw DatabasePreviewError.engine("SQLite is not locked down (extensions).") }
        _ = preview_sqlite_db_config(db, SQLITE_DBCONFIG_ENABLE_FTS3_TOKENIZER, 0, &now)
        sqlite3_limit(db, SQLITE_LIMIT_LENGTH, Int32(clamping: limits.valueBytes))
        sqlite3_limit(db, SQLITE_LIMIT_SQL_LENGTH, 1_000_000)
        sqlite3_limit(db, SQLITE_LIMIT_ATTACHED, 0)
        sqlite3_limit(db, SQLITE_LIMIT_WORKER_THREADS, 0)
        sqlite3_limit(db, SQLITE_LIMIT_TRIGGER_DEPTH, 1)
        sqlite3_limit(db, SQLITE_LIMIT_VARIABLE_NUMBER, 16)
        sqlite3_limit(db, SQLITE_LIMIT_LIKE_PATTERN_LENGTH, 100)
        // The clock is asked from the first statement on, and often while the schema is read (a schema can be made
        // of very many very long statements, and SQLite reads each of them whole between two looks at the clock).
        watch(every: 20)
        // The schema is read now, by the first statement that needs it (the cache's size is a setting SQLite reads
        // it for), and it has a time of its own, much shorter than the whole reading's: SQLite keeps all of a
        // schema in memory, and has no limit for that (the system's library does not count its memory); a schema
        // made for it takes half a gigabyte for every second it is read. What SQLite has of a schema whose time ran
        // out is a part, and nothing is shown of a part.
        clock.until(Date().addingTimeInterval(limits.schemaSeconds))
        var refused = false
        for pragma in ["PRAGMA trusted_schema = OFF", "PRAGMA cell_size_check = ON", "PRAGMA mmap_size = 0", "PRAGMA temp_store = MEMORY", "PRAGMA query_only = ON",
                       "PRAGMA cache_size = -\(max(1, limits.cacheBytes / 1024))"] where !refused {
            refused = sqlite3_exec(db, pragma, nil, nil, nil) != SQLITE_OK
        }
        if !refused { _ = sqlite3_exec(db, "SELECT count(*) FROM sqlite_master WHERE 0", nil, nil, nil) }
        let late = clock.isUp
        clock.until(nil)
        if timedOut { throw DatabasePreviewError.timedOut(seconds: limits.seconds) }
        if late { throw Self.schemaTooLarge }
        if refused { throw problem() }
        watch(every: 2_000)
        // No virtual table can be made: every module is gone. (The pragmas as table-valued
        // functions are made when they are asked for.)
        sqlite3_drop_modules(db, nil)
        // (What the authorizer is given along: whether octet_length may be asked for.)
        sqlite3_set_authorizer(db, { newer, action, first, second, _, _ in
            switch action {
            case SQLITE_SELECT, SQLITE_READ: return SQLITE_OK
            case SQLITE_FUNCTION:
                guard let name = second.map({ String(cString: $0).lowercased() }), SQLiteFileReader.functions.contains(name) else { return SQLITE_DENY }
                return name == "octet_length" && newer == nil ? SQLITE_DENY : SQLITE_OK
            case SQLITE_PRAGMA: return first.map { SQLiteFileReader.pragmas.contains(String(cString: $0).lowercased()) } == true ? SQLITE_OK : SQLITE_DENY
            default: return SQLITE_DENY
            }
        }, sizesAreCheap ? UnsafeMutableRawPointer(bitPattern: 1) : nil)
    }

    /// SQLite asks the clock every `steps` steps of a statement, and ends the statement when the time is up.
    private func watch(every steps: Int32) {
        sqlite3_progress_handler(db, steps, { context in
            guard let context else { return 0 }
            return Unmanaged<Clock>.fromOpaque(context).takeUnretainedValue().isUp ? 1 : 0
        }, Unmanaged.passUnretained(clock).toOpaque())
    }

    /// SQLite's words about the file, as the error for it.
    private func problem() -> DatabasePreviewError {
        if timedOut { return .timedOut(seconds: limits.seconds) }
        return .unreadable(.sqlite, describe(db.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite is closed."))
    }

    static let schemaTooLarge = DatabasePreviewError.unreadable(.sqlite, "Its schema is too large for a preview.")

    private func describe(_ message: String) -> String { DatabaseText.message(message, without: [realPath]) }

    // MARK: statements

    enum Value: Equatable {
        case null
        case bytes([UInt8])
        case number(Int64)

        var text: String? { if case .bytes(let bytes) = self { return String(decoding: bytes, as: UTF8.self) } else if case .number(let number) = self { return String(number) } else { return nil } }
        var bytes: [UInt8]? { if case .bytes(let bytes) = self { return bytes } else { return nil } }
        var integer: Int? { if case .number(let number) = self { return Int(exactly: number) } else { return text.flatMap { Int($0) } } }
    }

    struct Failure: Error { var code: Int32 }

    /// One statement, given as bytes, with `values` bound as text; every value of every row
    /// as SQLite has it (an integer as a number, everything else as its bytes).
    private func rows(_ sql: [UInt8], binding values: [[UInt8]] = [], most: Int = .max) throws -> [[Value]] {
        guard let db else { throw Failure(code: SQLITE_MISUSE) }
        guard !sql.contains(0) else { throw Failure(code: SQLITE_MISUSE) }
        var statement: OpaquePointer?
        let prepared = sql.withUnsafeBufferPointer { buffer in
            buffer.withMemoryRebound(to: CChar.self) { sqlite3_prepare_v2(db, $0.baseAddress, Int32(clamping: $0.count), &statement, nil) }
        }
        defer { sqlite3_finalize(statement) }
        guard prepared == SQLITE_OK, statement != nil else { throw Failure(code: prepared == SQLITE_OK ? SQLITE_ERROR : prepared) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            let bound = value.withUnsafeBufferPointer { buffer in
                buffer.withMemoryRebound(to: CChar.self) { sqlite3_bind_text(statement, Int32(index + 1), $0.baseAddress ?? UnsafePointer(bitPattern: 1), Int32(clamping: $0.count), transient) }
            }
            guard bound == SQLITE_OK else { throw Failure(code: bound) }
        }
        var found: [[Value]] = []
        let count = sqlite3_column_count(statement)
        while found.count < most {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw Failure(code: step) }
            var row: [Value] = []
            row.reserveCapacity(Int(count))
            for column in 0..<count {
                switch sqlite3_column_type(statement, column) {
                case SQLITE_NULL: row.append(.null)
                case SQLITE_INTEGER: row.append(.number(sqlite3_column_int64(statement, column)))
                case SQLITE_BLOB:
                    let pointer = sqlite3_column_blob(statement, column)
                    let length = Int(sqlite3_column_bytes(statement, column))
                    if let pointer, length > 0 { row.append(.bytes([UInt8](UnsafeRawBufferPointer(start: pointer, count: length)))) } else { row.append(.bytes([])) }
                default:
                    // Text (and a real number as text), in UTF-8 whatever the file's encoding is;
                    // bytes that are no UTF-8 in a file that says it is come as they are.
                    let pointer = sqlite3_column_text(statement, column)
                    let length = Int(sqlite3_column_bytes(statement, column))
                    if let pointer, length > 0 { row.append(.bytes([UInt8](UnsafeRawBufferPointer(start: pointer, count: length)))) } else { row.append(.bytes([])) }
                }
            }
            found.append(row)
        }
        return found
    }

    private func rows(_ sql: String, binding values: [[UInt8]] = [], most: Int = .max) throws -> [[Value]] { try rows(Array(sql.utf8), binding: values, most: most) }

    /// A question to one of SQLite's catalog functions (`pragma_table_xinfo(?1)` and the like). A file can hold a
    /// table of that very name, which SQLite then takes the name for ("is not a function": no table of the file
    /// could be read). Asked for in the schema of temporary things, which a file has nothing in, the name is the
    /// function's; a library that does not take it so is asked the plain way.
    private func asked(_ select: String, _ function: String, binding values: [[UInt8]], most: Int) throws -> [[Value]] {
        do {
            return try rows("\(select) temp.\(function)", binding: values, most: most)
        } catch {
            if clock.isUp { throw error }
            return try rows("\(select) \(function)", binding: values, most: most)
        }
    }

    private func shown(_ value: Value?) -> String { PreviewText.oneLine(value?.text ?? "", limit: limits.cellCharacters) }

    /// A name as SQLite reads one in quotes, byte for byte.
    static func quoted(_ name: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [0x22]
        for byte in name {
            if byte == 0x22 { out.append(0x22) }
            out.append(byte)
        }
        out.append(0x22)
        return out
    }

    // MARK: the summary

    /// What is the file's own and not SQLite's bookkeeping.
    private static let theirs = "substr(name, 1, 7) <> 'sqlite_'"

    func summary() -> Result<DatabaseSummary, DatabasePreviewError> {
        clock.until(nil)
        do {
            // (The page size, user_version and application_id are not quantities: plain digits.)
            var facts = ["SQLite database", "page size \(header.pageSize)"]
            if let encoding = header.encoding { facts.append(encoding) }
            if header.isWAL { facts.append("WAL mode") }
            if header.userVersion != 0 { facts.append("user_version \(header.userVersion)") }
            if header.applicationID != 0 { facts.append("application_id \(header.applicationID)") }
            func count(_ condition: String) throws -> Int { try rows("SELECT count(*) FROM sqlite_master WHERE \(condition)").first?.first?.integer ?? 0 }
            let tableCount = try count("type = 'table' AND \(Self.theirs)")
            let viewCount = try count("type = 'view'")
            let indexCount = try count("type = 'index' AND \(Self.theirs)")
            let triggerCount = try count("type = 'trigger'")
            // Tables first, then views, by name; a view's and a virtual table's statement beside it.
            let listed = try rows("""
                SELECT type, name, rootpage, CASE WHEN type = 'view' OR rootpage = 0 THEN substr(sql, 1, \(limits.definitionCharacters + 1)) END
                FROM sqlite_master WHERE type IN ('table', 'view') AND \(Self.theirs) AND length(name) <= 1000
                ORDER BY type, name LIMIT \(limits.entries)
                """)
            var entries: [DatabaseEntry] = []
            for row in listed {
                guard let name = row[1].bytes ?? row[1].text.map({ Array($0.utf8) }) else { continue }
                let isView = row[0].text == "view"
                let isVirtual = !isView && (row[2].integer ?? 0) == 0
                entries.append(DatabaseEntry(schema: "", name: shown(.bytes(name)), kind: isView ? .view : (isVirtual ? .virtualTable : .table), rows: nil, rowsAreEstimated: false,
                                             columnCount: nil, definition: row[3].text, key: DatabaseEntryKey(name: name)))
            }
            // The rows of each table, for as long as the counting may take all together.
            // (SQLite counts in one step, which only an interrupt ends: the clock interrupts.)
            clock.until(Date().addingTimeInterval(limits.countSeconds))
            let counting = PreviewWatchdog(seconds: limits.countSeconds) { [weak self] in self?.nudge() }
            defer { counting.stop() }
            for index in entries.indices where entries[index].kind == .table {
                if clock.isUp { break }
                guard !entries[index].key.name.contains(0) else { continue }
                let counting = Array("SELECT count(*) FROM ".utf8) + Self.quoted(entries[index].key.name)
                var counted = try? rows(counting)
                // (SQLite counts by an index where there is one, and an index in an order that is not there, a
                // collation of the program that made the file, cannot be opened: the table itself is counted then.)
                if counted == nil, !clock.isUp { counted = try? rows(counting + Array(" NOT INDEXED".utf8)) }
                guard let counted else {
                    if clock.isUp { break }
                    continue
                }
                entries[index].rows = counted.first?.first?.integer
            }
            counting.stop()
            clock.until(nil)
            if timedOut { return .failure(.timedOut(seconds: limits.seconds)) }
            var others: [DatabaseOthers] = []
            if triggerCount > 0 {
                let names = try rows("SELECT substr(name, 1, 81) FROM sqlite_master WHERE type = 'trigger' ORDER BY name LIMIT \(limits.otherNames)").map { PreviewText.oneLine($0.first?.text ?? "", limit: 80) }
                others.append(DatabaseOthers(label: "triggers", count: triggerCount, names: names))
            }
            var notes: [String] = []
            if header.isWAL {
                var beside = stat()
                if stat(realPath + "-wal", &beside) == 0 {
                    if beside.st_size > 0 { notes.append("This database has a write-ahead log beside it: changes that are only in the log are not shown.") }
                } else if errno != ENOENT {
                    notes.append("This database uses a write-ahead log: changes that are not yet in the file itself are not shown.")
                }
            }
            return .success(DatabaseSummary(kind: .sqlite, facts: facts, fileSize: fileSize, schemas: [], entries: entries, tableCount: tableCount, viewCount: viewCount,
                                            indexCount: indexCount, others: others, notes: notes))
        } catch {
            return .failure(problem())
        }
    }

    // MARK: one table

    func table(_ entry: DatabaseEntry) -> Result<DatabaseTable, DatabasePreviewError> {
        guard entry.kind == .table, !entry.key.name.contains(0) else { return .failure(.engine("Only a table has rows.")) }
        clock.until(nil)
        let name = entry.key.name
        do {
            // Asked again of the file: a table with pages of its own, nothing of a module's and no view.
            guard let root = try rows("SELECT rootpage FROM sqlite_master WHERE type = 'table' AND name = ?1", binding: [name]).first?.first?.integer, root > 0 else {
                return .failure(.unreadable(.sqlite, "There is no such table in it."))
            }
            let described = try asked("SELECT name, type, \"notnull\", substr(dflt_value, 1, 81), pk, hidden FROM", "pragma_table_xinfo(?1)", binding: [name], most: limits.listedColumns + 1)
            guard !described.isEmpty else { return .failure(.unreadable(.sqlite, "SQLite cannot make sense of this table's definition.")) }
            let keyCount = described.filter { ($0[4].integer ?? 0) > 0 }.count
            var columns: [DatabaseColumn] = []
            var names: [[UInt8]] = []
            var stored: [Int] = []
            for (place, row) in described.prefix(limits.listedColumns).enumerated() {
                var attributes: [String] = []
                let key = row[4].integer ?? 0
                if key > 0 { attributes.append(keyCount > 1 ? "primary key (\(key) of \(keyCount))" : "primary key") }
                if (row[2].integer ?? 0) != 0, key == 0 { attributes.append("not null") }
                switch row[5].integer ?? 0 {
                case 2: attributes.append("generated")
                case 3: attributes.append("generated, stored"); stored.append(place)
                case 0: stored.append(place)
                default: attributes.append("hidden")
                }
                if let value = row[3].text, !value.isEmpty { attributes.append("default " + PreviewText.oneLine(value, limit: 80)) }
                columns.append(DatabaseColumn(name: shown(row[0]), type: shown(row[1]), attributes: attributes))
                names.append(row[0].bytes ?? [])
            }
            // Its indexes, each with its columns.
            var indexes: [DatabaseIndex] = []
            for row in try asked("SELECT name, \"unique\", origin FROM", "pragma_index_list(?1)", binding: [name], most: 100) {
                guard let index = row[0].bytes else { continue }
                // (The index SQLite makes for a primary key or a UNIQUE says nothing new by its name.)
                let parts = try asked("SELECT substr(name, 1, 81) FROM", "pragma_index_xinfo(?1) WHERE key", binding: [index], most: 32).map { $0.first?.text.map { PreviewText.oneLine($0, limit: 80) } ?? "expression" }
                indexes.append(DatabaseIndex(name: shown(.bytes(index)), columns: DatabaseText.list(parts), isUnique: (row[1].integer ?? 0) != 0))
            }
            var constraints: [String] = []
            var keys: [Int: (table: String, from: [String], to: [String])] = [:]
            for row in try asked("SELECT id, substr(\"table\", 1, 81), substr(\"from\", 1, 81), substr(\"to\", 1, 81) FROM", "pragma_foreign_key_list(?1)", binding: [name], most: 400) {
                let id = row[0].integer ?? 0
                var key = keys[id] ?? (PreviewText.oneLine(row[1].text ?? "", limit: 80), [], [])
                key.from.append(PreviewText.oneLine(row[2].text ?? "", limit: 80))
                if let to = row[3].text { key.to.append(PreviewText.oneLine(to, limit: 80)) }
                keys[id] = key
            }
            for id in keys.keys.sorted() {
                guard let key = keys[id] else { continue }
                constraints.append("foreign key \(DatabaseText.list(key.from)) references \(key.table)\(key.to.isEmpty ? "" : " " + DatabaseText.list(key.to))")
            }
            let shownColumns = Array(stored.prefix(limits.columns))
            var table = DatabaseTable(columns: columns, columnCount: described.count > limits.listedColumns ? max(described.count, entry.columnCount ?? 0) : described.count,
                                      indexes: indexes, constraints: constraints, shown: shownColumns, numeric: [], rows: [], tooLarge: [], rowsProblem: nil)
            for (place, column) in shownColumns.enumerated() where Self.isNumber(columns[column].type) { table.numeric.insert(place) }
            guard !shownColumns.isEmpty, shownColumns.allSatisfy({ !names[$0].isEmpty && !names[$0].contains(0) }) else {
                if !shownColumns.isEmpty { table.rowsProblem = "The rows of this table cannot be read: a column has a name that cannot be asked for." }
                return .success(table)
            }
            // The first rows. Of each value: what it is, how long it is, and its beginning.
            // A value longer than the limit is not read at all.
            var sql = Array("SELECT ".utf8)
            let size = sizesAreCheap ? "octet_length" : "length"
            for (place, column) in shownColumns.enumerated() {
                let quoted = Self.quoted(names[column])
                if place > 0 { sql += Array(", ".utf8) }
                sql += Array("typeof(".utf8) + quoted + Array("), \(size)(".utf8) + quoted + Array("), CASE WHEN \(size)(".utf8) + quoted + Array(") > \(limits.valueBytes / 2) THEN NULL WHEN typeof(".utf8)
                    + quoted + Array(") = 'blob' THEN hex(substr(".utf8) + quoted + Array(", 1, \(limits.blobBytes))) ELSE substr(".utf8) + quoted + Array(", 1, \(limits.cellCharacters + 1)) END".utf8)
            }
            sql += Array(" FROM ".utf8) + Self.quoted(name) + Array(" LIMIT \(limits.rows)".utf8)
            let read: [[Value]]
            do {
                read = try rows(sql)
            } catch let failure as Failure {
                if timedOut {
                    table.rowsProblem = DatabasePreviewError.timedOut(seconds: limits.seconds).sentence
                } else if failure.code & 0xff == SQLITE_TOOBIG {
                    table.rowsProblem = "The rows of this table cannot be read: a value in them is too large."
                } else {
                    table.rowsProblem = "The rows of this table cannot be read. " + describe(db.map { String(cString: sqlite3_errmsg($0)) } ?? "")
                }
                return .success(table)
            }
            let numbers = NumberFormatter()
            numbers.numberStyle = .decimal
            for (rowIndex, row) in read.enumerated() {
                var cells: [String?] = []
                for place in shownColumns.indices {
                    let kind = row[place * 3].text ?? "null", length = row[place * 3 + 1].integer ?? 0, value = row[place * 3 + 2]
                    if kind == "null" {
                        cells.append(nil)
                    } else if kind == "blob" {
                        let count = "\(numbers.string(from: NSNumber(value: length)) ?? String(length)) \(length == 1 ? "byte" : "bytes")"
                        if let hex = value.text, !hex.isEmpty { cells.append("\(count)  \(hex)\(length > limits.blobBytes ? "…" : "")") } else { cells.append(count) }
                    } else if value == .null {
                        cells.append(nil)
                        table.tooLarge.insert(DatabaseCell(row: rowIndex, column: place))
                    } else {
                        cells.append(PreviewText.oneLine(value.text ?? "", limit: limits.cellCharacters))
                    }
                }
                table.rows.append(cells)
            }
            return .success(table)
        } catch {
            return .failure(problem())
        }
    }

    /// The declared type as SQLite reads one: a number where it has integer, real or numeric
    /// affinity.
    static func isNumber(_ type: String) -> Bool {
        let name = type.uppercased()
        if name.contains("INT") { return true }
        if name.contains("CHAR") || name.contains("CLOB") || name.contains("TEXT") || name.contains("BLOB") || name.isEmpty { return false }
        return true
    }

    // MARK: for the tests and the checks

    /// Runs a statement on the locked connection and returns SQLite's refusal, or nil when
    /// SQLite ran it. Never used by the preview.
    func refusal(of statement: String) -> String? {
        do {
            _ = try rows(statement, most: 1)
            return nil
        } catch {
            return db.map { String(cString: sqlite3_errmsg($0)) } ?? "closed"
        }
    }

    /// Ends the statement that is running, and nothing else.
    private func nudge() {
        lock.lock()
        if let db { sqlite3_interrupt(db) }
        lock.unlock()
    }

    func interrupt() {
        lock.lock()
        interrupted = true
        if let db { sqlite3_interrupt(db) }
        lock.unlock()
        clock.stop()
    }

    func close() {
        lock.lock()
        let open = db
        db = nil
        lock.unlock()
        if let open { sqlite3_close_v2(open) }
    }
    deinit { close() }
}
