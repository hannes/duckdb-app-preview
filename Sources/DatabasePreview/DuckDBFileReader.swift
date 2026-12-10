// Reading ONE DuckDB database file for the Quick Look preview, with the app's one DuckDB
// locked down as far as it goes.
//
//   1. The process has registered only the previews' built-in extensions (PreviewDuckDB);
//      nothing that reaches the network, nothing that installs or loads code.
//   2. The file is opened as the database itself, READ ONLY, under a name of our own: a
//      symbolic link "preview.duckdb" in a scratch folder. The file's real name never reaches
//      DuckDB, and the catalog is called "preview" whatever the file is called. External
//      access is switched off by the first statement after the file is open (DuckDB then
//      allows itself the database file and the write-ahead log beside it, and nothing
//      else), there is no temporary directory, and the configuration is locked before the
//      first question.
//   3. Every statement is fixed. What the file says (names of schemas, tables and columns)
//      only ever enters as a bound value: the catalog is asked through DuckDB's own
//      functions (duckdb_tables() and the like), and a table's rows through
//      query_table(?), which takes the quoted name as a value. Columns are selected by
//      position, values are cast to text and cut by DuckDB.
//   4. Nothing in the file is run: a view is listed with its statement and never queried,
//      and a generated column, whose values DuckDB would compute from an expression in the
//      file, is listed and not selected.
//   5. Row counts are the catalog's estimates. No table is scanned; the rows are the first
//      `limits.rows`.
//   6. A read-only open takes a shared lock, replays a write-ahead log (when there is one
//      that it can read) in memory, and writes nothing. In the App Sandbox the log beside
//      the file cannot be read, and DuckDB refuses a database whose log it may not open;
//      the file is then read alone, through a copy in the scratch folder that shares its
//      blocks, and what is shown is the database as of its last checkpoint, with a note.
import Foundation
import PreviewSupport

final class DuckDBFileReader: DatabaseFileReader {
    private var connection: PreviewConnection?
    private let scratch: URL
    private let link: String
    private let realPath: String
    private let limits: DatabasePreviewLimits
    private let fileSize: Int
    private let header: Header
    private let walIsThere: Bool
    /// The file was opened without the write-ahead log that is beside it.
    private var logWasLeftOut = false
    private let lock = NSLock()
    private var interrupted = false
    var timedOut: Bool { lock.lock(); defer { lock.unlock() }; return interrupted }

    /// What the first bytes of a DuckDB file say, read without DuckDB.
    struct Header: Equatable {
        /// The number DuckDB writes for the layout of the file.
        var storageVersion: UInt64
        var isEncrypted: Bool
        /// "v1.4.0": the DuckDB that made the file, where the file says so.
        var writtenBy: String?

        init?(_ bytes: [UInt8]) {
            guard bytes.count >= 28, Array(bytes[8..<12]) == Array("DUCK".utf8) else { return nil }
            func number(at offset: Int) -> UInt64 { (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[offset + $1]) << UInt64(8 * $1) } }
            storageVersion = number(at: 12)
            isEncrypted = number(at: 20) & 1 == 1
            // Thirty-two bytes of text after the four flags: only what a version looks like.
            if bytes.count >= 84 {
                let text = bytes[52..<84].prefix { $0 != 0 }
                if !text.isEmpty, text.count <= 24, text.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2E || $0 == 0x2D }) {
                    writtenBy = String(decoding: text, as: UTF8.self)
                }
            }
        }
    }

    static func openSettings(_ limits: DatabasePreviewLimits, scratch: URL) -> [(String, String)] {
        [("access_mode", "read_only"),
         // No spilling to disk (this has to be said before external access is off).
         ("temp_directory", ""),
         ("autoinstall_known_extensions", "false"), ("autoload_known_extensions", "false"),
         ("allow_community_extensions", "false"), ("allow_unsigned_extensions", "false"),
         ("allow_extensions_metadata_mismatch", "false"),
         // None of these folders exists, and nothing can make them.
         ("extension_directory", scratch.appendingPathComponent("no-extensions").path),
         ("secret_directory", scratch.appendingPathComponent("no-secrets").path),
         ("home_directory", scratch.appendingPathComponent("no-home").path),
         ("allow_persistent_secrets", "false"),
         ("enable_external_file_cache", "false"),
         ("memory_limit", limits.memory), ("threads", String(limits.threads))]
    }

    /// What DuckDB must say of itself before the first question.
    static let wanted = ["enable_external_access": "false", "lock_configuration": "true", "autoinstall_known_extensions": "false",
                         "autoload_known_extensions": "false", "allow_unsigned_extensions": "false", "allow_community_extensions": "false",
                         "allow_persistent_secrets": "false", "access_mode": "read_only"]

    init(file: URL, scratchRoot: URL, limits: DatabasePreviewLimits) throws {
        self.limits = limits
        var status = stat()
        guard stat(file.path, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG else { throw DatabasePreviewError.notAFile }
        fileSize = Int(status.st_size)
        guard let resolved = realpath(file.path, nil) else { throw DatabasePreviewError.notAFile }
        realPath = String(cString: resolved)
        free(resolved)
        guard let handle = FileHandle(forReadingAtPath: file.path), let head = try? handle.read(upToCount: 128), let header = Header([UInt8](head)) else {
            throw DatabasePreviewError.notADatabase
        }
        try? handle.close()
        self.header = header
        // (Where the log can be seen at all; in the sandbox it cannot.)
        var beside = stat()
        walIsThere = stat(realPath + ".wal", &beside) == 0 && beside.st_size > 0
        if header.isEncrypted { throw DatabasePreviewError.encrypted }
        PreviewScratch.sweep(scratchRoot)
        do { scratch = try PreviewScratch.make(in: scratchRoot) } catch { throw DatabasePreviewError.engine("No scratch folder could be made.") }
        link = scratch.appendingPathComponent("preview.duckdb").path
        do {
            guard PreviewScratch.isPlain(link) else { throw DatabasePreviewError.engine("The scratch folder has a name that cannot be used.") }
            do { try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: realPath) } catch { throw DatabasePreviewError.engine("The file could not be handed to DuckDB.") }
            try open()
        } catch {
            close()
            throw error
        }
    }

    private func open() throws {
        switch PreviewConnection.open(path: link, settings: Self.openSettings(limits, scratch: scratch)) {
        case .failure(let failed):
            // A write-ahead log beside the file that may not be read (in the App Sandbox the
            // preview may read the one file and none beside it): DuckDB then opens nothing.
            // The file itself is whole as of its last checkpoint, so that is what is shown:
            // a copy of the file alone, which has no log beside it. On the same volume the
            // copy shares the file's blocks and costs nothing; elsewhere a small file is
            // copied and a large one is not.
            guard Self.isAboutTheLog(failed.message), let copy = copyWithoutLog() else { throw problem(failed.message) }
            switch PreviewConnection.open(path: copy, settings: Self.openSettings(limits, scratch: scratch)) {
            case .failure(let again): throw problem(again.message)
            case .success(let opened):
                lock.lock(); connection = opened; lock.unlock()
                logWasLeftOut = true
            }
        case .success(let opened): lock.lock(); connection = opened; lock.unlock()
        }
        // External access goes off with the first statement there is, not in the settings the
        // database is opened with: said there, DuckDB refuses even to look whether the file
        // has a write-ahead log beside it, and opens nothing. Said here, it keeps the file and
        // its log as the only paths it may touch.
        for statement in ["SET enable_external_access = false", "SET lock_configuration = true"] {
            if case .failure = run(statement, reads: false) { throw DatabasePreviewError.engine("DuckDB could not be locked down.") }
        }
        // Believe it only when DuckDB says so itself.
        guard let found = connection?.settings() else { throw DatabasePreviewError.engine("DuckDB could not be locked down.") }
        for (name, value) in Self.wanted where found[name]?.lowercased() != value { throw DatabasePreviewError.engine("DuckDB is not locked down (\(name)).") }
        guard found["temp_directory"] == "" else { throw DatabasePreviewError.engine("DuckDB is not locked down (temp_directory).") }
    }

    /// DuckDB could not open the write-ahead log (and said so with the system's words for it).
    static func isAboutTheLog(_ message: String) -> Bool {
        message.contains(".wal") && (message.contains("not permitted") || message.contains("Permission denied") || message.contains("Permission Error"))
    }

    /// The largest file that is copied byte by byte where its blocks cannot be shared.
    static let largestCopy = 64 << 20

    /// The file alone under a name of our own in the scratch folder; nil when that cannot be had.
    private func copyWithoutLog() -> String? {
        // (Under the same name as the link, in a folder of its own: the catalog is "preview" either way.)
        let folder = scratch.appendingPathComponent("alone", isDirectory: true)
        let copy = folder.appendingPathComponent("preview.duckdb").path
        guard PreviewScratch.isPlain(copy), (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else { return nil }
        if clonefile(realPath, copy, 0) == 0 { return copy }
        guard fileSize <= Self.largestCopy, (try? FileManager.default.copyItem(atPath: realPath, toPath: copy)) != nil else { return nil }
        return copy
    }

    /// DuckDB's refusal to open the file, as the sentence for it.
    private func problem(_ message: String) -> DatabasePreviewError {
        let made = header.writtenBy.map { " It was written by DuckDB \($0)." } ?? ""
        if message.contains("Could not set lock") || message.contains("Conflicting lock") { return .inUse }
        if Self.isAboutTheLog(message) {
            return .unreadable(.duckdb, "It has changes in a write-ahead log beside it, which the preview may not read. Opening the database in DuckDB once puts them into the file.")
        }
        if message.contains("encrypted") { return .encrypted }
        if message.contains("version number") {
            let ours = Self.libraryVersion
            if message.contains("newer version") {
                return .version("This DuckDB database was made by a newer DuckDB than the one in this app (\(ours)), which cannot read it.\(made) Its storage version is \(header.storageVersion).")
            }
            // "The database file was created with DuckDB version v0.6.0 or v0.6.1."
            let marker = "created with DuckDB version "
            if let line = message.split(whereSeparator: \.isNewline).first(where: { $0.contains(marker) }), let start = line.range(of: marker) {
                var version = String(line[start.upperBound...])
                if version.hasSuffix(".") { version.removeLast() }
                version = PreviewText.oneLine(String(version.filter { $0.isLetter || $0.isNumber || $0 == "." || $0 == " " || $0 == "-" }), limit: 60)
                return .version("This DuckDB database was made by DuckDB \(version), which is too old for the DuckDB in this app (\(ours)) to read. Its storage version is \(header.storageVersion). The DuckDB that made it can export it.")
            }
            return .version("This DuckDB database has a storage version (\(header.storageVersion)) that the DuckDB in this app (\(ours)) cannot read.\(made)")
        }
        return .unreadable(.duckdb, describe(message))
    }

    /// "v2.0.1": the DuckDB in the app.
    static var libraryVersion: String { PreviewDuckDB.version }

    // MARK: the summary

    private static let ours = "database_name = current_database()"
    /// The main schema first, then by name.
    private static let bySchema = "(schema_name <> 'main'), schema_name"

    func summary() -> Result<DatabaseSummary, DatabasePreviewError> {
        let cut = limits.cellCharacters + 1
        func rows(_ sql: String) throws -> [[String?]] {
            switch run(sql) {
            case .success(let rows): return rows
            case .failure(let failed): throw DatabasePreviewError.unreadable(.duckdb, describe(failed.message))
            }
        }
        func text(_ value: String??) -> String { PreviewText.oneLine((value ?? nil) ?? "", limit: limits.cellCharacters) }
        func count(_ sql: String) throws -> Int { Int((try rows(sql).first?.first ?? nil) ?? "") ?? 0 }
        do {
            var facts = ["DuckDB database"]
            if let made = header.writtenBy { facts.append("written by DuckDB \(made)") }
            if let storage = try rows("SELECT left(tags['storage_version']::VARCHAR, 40) FROM duckdb_databases() WHERE \(Self.ours)").first?.first ?? nil, !storage.isEmpty {
                facts.append("storage version \(PreviewText.oneLine(storage, limit: 40))")
            } else {
                facts.append("storage version \(header.storageVersion)")
            }
            let schemas = try rows("SELECT left(schema_name, \(cut)) FROM duckdb_schemas() WHERE \(Self.ours) ORDER BY \(Self.bySchema) LIMIT 200").map { text($0.first) }
            let tableCount = try count("SELECT count(*)::VARCHAR FROM duckdb_tables() WHERE \(Self.ours) AND NOT internal")
            let viewCount = try count("SELECT count(*)::VARCHAR FROM duckdb_views() WHERE \(Self.ours) AND NOT internal")
            let indexCount = try count("SELECT count(*)::VARCHAR FROM duckdb_indexes() WHERE \(Self.ours)")
            // Tables and views in one list: by schema, tables first, by name. Both names twice:
            // once whole (the key a reading asks with), once cut (what is shown).
            let listed = try rows("""
                SELECT schema_name, name, left(schema_name, \(cut)), left(name, \(cut)), kind, estimated::VARCHAR, columns::VARCHAR, left(definition, \(limits.definitionCharacters + 1))
                FROM (SELECT schema_name, table_name AS name, 'table' AS kind, estimated_size AS estimated, column_count AS columns, NULL AS definition
                      FROM duckdb_tables() WHERE \(Self.ours) AND NOT internal
                      UNION ALL
                      SELECT schema_name, view_name, 'view', NULL, column_count, sql FROM duckdb_views() WHERE \(Self.ours) AND NOT internal)
                WHERE length(schema_name) <= 1000 AND length(name) <= 1000
                ORDER BY \(Self.bySchema), kind, name LIMIT \(limits.entries)
                """)
            let entries = listed.map { row -> DatabaseEntry in
                let isView = row[4] == "view"
                return DatabaseEntry(schema: text(row[2]), name: text(row[3]), kind: isView ? .view : .table, rows: isView ? nil : Int(row[5] ?? ""), rowsAreEstimated: true,
                                     columnCount: Int(row[6] ?? ""), definition: isView ? row[7] : nil,
                                     key: DatabaseEntryKey(schema: Array((row[0] ?? "").utf8), name: Array((row[1] ?? "").utf8)))
            }
            var others: [DatabaseOthers] = []
            func other(_ label: String, from source: String, name: String) throws {
                let total = try count("SELECT count(DISTINCT (schema_name, \(name)))::VARCHAR FROM \(source)")
                guard total > 0 else { return }
                let names = try rows("SELECT DISTINCT left(\(name), 81) AS shown FROM \(source) ORDER BY shown LIMIT \(limits.otherNames)").map { PreviewText.oneLine(($0.first ?? nil) ?? "", limit: 80) }
                others.append(DatabaseOthers(label: label, count: total, names: names))
            }
            try other("sequences", from: "duckdb_sequences() WHERE \(Self.ours)", name: "sequence_name")
            try other("macros", from: "duckdb_functions() WHERE \(Self.ours) AND NOT internal AND function_type IN ('macro', 'table_macro')", name: "function_name")
            try other("types", from: "duckdb_types() WHERE \(Self.ours) AND NOT internal", name: "type_name")
            var notes: [String] = []
            if logWasLeftOut {
                notes.append("There is a write-ahead log beside this file that the preview may not read: the database is shown as of its last checkpoint.")
            } else if walIsThere {
                notes.append("There is a write-ahead log beside this file: its changes are shown as well, and nothing was written.")
            }
            return .success(DatabaseSummary(kind: .duckdb, facts: facts, fileSize: fileSize, schemas: schemas, entries: entries, tableCount: tableCount, viewCount: viewCount,
                                            indexCount: indexCount, others: others, notes: notes))
        } catch let error as DatabasePreviewError {
            return .failure(error)
        } catch {
            return .failure(.engine("DuckDB did not answer."))
        }
    }

    // MARK: one table

    func table(_ entry: DatabaseEntry) -> Result<DatabaseTable, DatabasePreviewError> {
        guard entry.kind == .table else { return .failure(.engine("Only a table has rows.")) }
        let schema = String(decoding: entry.key.schema, as: UTF8.self), name = String(decoding: entry.key.name, as: UTF8.self)
        let cut = limits.cellCharacters + 1
        let which = "\(Self.ours) AND schema_name = ? AND table_name = ?"
        func rows(_ sql: String) throws -> [[String?]] {
            switch run(sql, binding: [schema, name]) {
            case .success(let rows): return rows
            case .failure(let failed): throw DatabasePreviewError.unreadable(.duckdb, describe(failed.message))
            }
        }
        func text(_ value: String?) -> String { PreviewText.oneLine(value ?? "", limit: limits.cellCharacters) }
        do {
            // Asked again of the file: a table, and no view (whose rows would be its query's).
            guard try rows("SELECT count(*)::VARCHAR FROM duckdb_tables() WHERE \(which) AND NOT internal").first?.first == "1" else {
                return .failure(.unreadable(.duckdb, "There is no such table in it."))
            }
            let described = try rows("""
                SELECT left(column_name, \(cut)), left(data_type, \(cut)), is_nullable::VARCHAR, left(column_default, 81), is_generated::VARCHAR, column_index::VARCHAR
                FROM duckdb_columns() WHERE \(which) ORDER BY column_index LIMIT \(limits.listedColumns)
                """)
            let columnCount = Int((try rows("SELECT count(*)::VARCHAR FROM duckdb_columns() WHERE \(which)").first?.first ?? nil) ?? "") ?? described.count
            // The table's constraints: which columns are its key, which are unique; the rest as lines.
            var primary = Set<String>(), unique = Set<String>()
            var constraints: [String] = []
            for row in try rows("""
                SELECT constraint_type, len(constraint_column_names)::VARCHAR, left(constraint_column_names[1], \(cut)), left(constraint_text, 201)
                FROM duckdb_constraints() WHERE \(which) ORDER BY constraint_index LIMIT 500
                """) {
                let single = row[1] == "1" ? text(row[2]) : nil
                switch row[0] {
                case "NOT NULL": break
                case "PRIMARY KEY": if let single { primary.insert(single) } else { constraints.append(PreviewText.oneLine(row[3] ?? "", limit: 200)) }
                case "UNIQUE": if let single { unique.insert(single) } else { constraints.append(PreviewText.oneLine(row[3] ?? "", limit: 200)) }
                default: constraints.append(PreviewText.oneLine(row[3] ?? "", limit: 200))
                }
            }
            var generated = Set<Int>()
            var columns: [DatabaseColumn] = []
            var positions: [Int] = []
            for (place, row) in described.enumerated() {
                let shown = text(row[0])
                var attributes: [String] = []
                if primary.contains(shown) { attributes.append("primary key") }
                if row[2] == "false", !primary.contains(shown) { attributes.append("not null") }
                if unique.contains(shown) { attributes.append("unique") }
                if row[4] == "true" {
                    attributes.append("generated")
                    generated.insert(place)
                } else if let value = row[3], !value.isEmpty {
                    attributes.append("default " + PreviewText.oneLine(value, limit: 80))
                }
                columns.append(DatabaseColumn(name: shown, type: text(row[1]), attributes: attributes))
                positions.append(Int(row[5] ?? "") ?? place + 1)
            }
            let indexes = try rows("SELECT left(index_name, \(cut)), is_unique::VARCHAR, left(expressions, 201) FROM duckdb_indexes() WHERE \(which) ORDER BY index_name LIMIT 200").map { row in
                DatabaseIndex(name: text(row[0]), columns: Self.indexColumns(row[2] ?? ""), isUnique: row[1] == "true")
            }
            // The first rows, by position, of the columns that are stored.
            let shown = Array(columns.indices.filter { !generated.contains($0) }.prefix(limits.columns))
            var table = DatabaseTable(columns: columns, columnCount: columnCount, indexes: indexes, constraints: constraints, shown: shown, numeric: [], rows: [], tooLarge: [], rowsProblem: nil)
            for (place, column) in shown.enumerated() where Self.isNumber(columns[column].type) { table.numeric.insert(place) }
            guard !shown.isEmpty else { return .success(table) }
            let values = shown.map { Self.shownValue(at: positions[$0], type: columns[$0].type, cut: cut) }
            let quoted = [Self.quoted("preview"), Self.quoted(schema), Self.quoted(name)].joined(separator: ".")
            func take(_ group: Range<Int>) -> Result<[[String?]], PreviewFailure> {
                run("SELECT \(values[group].joined(separator: ", ")) FROM query_table(?) LIMIT \(limits.rows)", binding: [quoted])
            }
            switch take(0..<values.count) {
            case .success(let read):
                table.rows = read
            case .failure(let failed):
                // Values that DuckDB cannot hold within its memory: the columns that can be
                // read are shown, and the others say that they are too large.
                guard failed.message.hasPrefix("Out of Memory Error"), !timedOut, values.count > 1 else {
                    table.rowsProblem = timedOut ? DatabasePreviewError.timedOut(seconds: limits.seconds).sentence : "The rows of this table cannot be read. " + describe(failed.message)
                    return .success(table)
                }
                var read: [Int: [String?]] = [:]
                var large = Set<Int>()
                func half(_ group: Range<Int>) -> PreviewFailure? {
                    switch take(group) {
                    case .success(let part):
                        for (offset, column) in group.enumerated() { read[column] = part.map { $0[offset] } }
                        return nil
                    case .failure(let failed):
                        guard failed.message.hasPrefix("Out of Memory Error"), !timedOut else { return failed }
                        if group.count == 1 { large.insert(group.lowerBound); return nil }
                        let middle = group.lowerBound + group.count / 2
                        return half(group.lowerBound..<middle) ?? half(middle..<group.upperBound)
                    }
                }
                let middle = values.count / 2
                if let other = half(0..<middle) ?? half(middle..<values.count) {
                    table.rowsProblem = "The rows of this table cannot be read. " + describe(other.message)
                    return .success(table)
                }
                let count = read.values.map(\.count).max() ?? 0
                table.rows = (0..<count).map { row in values.indices.map { read[$0].flatMap { row < $0.count ? $0[row] : nil } } }
                for row in 0..<count { for column in large { table.tooLarge.insert(DatabaseCell(row: row, column: column)) } }
            }
            for row in table.rows.indices {
                for column in table.rows[row].indices {
                    if let value = table.rows[row][column] { table.rows[row][column] = PreviewText.oneLine(value, limit: limits.cellCharacters) }
                }
            }
            return .success(table)
        } catch let error as DatabasePreviewError {
            return .failure(error)
        } catch {
            return .failure(.engine("DuckDB did not answer."))
        }
    }

    /// A name as DuckDB reads one in quotes.
    static func quoted(_ name: String) -> String { "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }

    /// "[a, '"b c"']" as DuckDB lists an index's expressions, as "(a, b c)" where it is that plain.
    static func indexColumns(_ expressions: String) -> String {
        var text = PreviewText.oneLine(expressions, limit: 200)
        if text.hasPrefix("["), text.hasSuffix("]") { text = String(text.dropFirst().dropLast()) }
        let parts = text.components(separatedBy: ", ").map { part -> String in
            var part = part
            if part.hasPrefix("'"), part.hasSuffix("'"), part.count >= 2 { part = String(part.dropFirst().dropLast()) }
            if part.hasPrefix("\""), part.hasSuffix("\""), part.count >= 2 { part = String(part.dropFirst().dropLast()) }
            return part
        }
        return DatabaseText.list(parts)
    }

    /// The expression for one column, by position: the value as text, cut by DuckDB before it
    /// is written out whole where that can be.
    static func shownValue(at position: Int, type: String, cut: Int) -> String {
        let name = type.uppercased()
        if name == "VARCHAR" { return "left(#\(position), \(cut))" }
        if name == "BLOB" || name.hasSuffix("[]") { return "left(#\(position)[1:\(cut)]::VARCHAR, \(cut))" }
        return "left(#\(position)::VARCHAR, \(cut))"
    }

    static func isNumber(_ type: String) -> Bool {
        let name = type.uppercased()
        return ["TINYINT", "SMALLINT", "INTEGER", "BIGINT", "HUGEINT", "UTINYINT", "USMALLINT", "UINTEGER", "UBIGINT", "UHUGEINT", "FLOAT", "DOUBLE"].contains(name)
            || name.hasPrefix("DECIMAL")
    }

    // MARK: the connection

    /// For the tests and the checks: runs a statement on the locked connection and returns
    /// DuckDB's refusal, or nil when DuckDB ran it. Never used by the preview.
    func refusal(of statement: String) -> String? {
        if case .failure(let failed) = run(statement, reads: false) { return failed.message }
        return nil
    }

    private func run(_ sql: String, binding values: [String] = [], reads: Bool = true) -> Result<[[String?]], PreviewFailure> {
        guard let connection else { return .failure(PreviewFailure(message: "DuckDB is closed.")) }
        return connection.run(sql, binding: values, reads: reads)
    }

    private func describe(_ message: String) -> String { DatabaseText.message(message, without: [link, realPath, scratch.path]) }

    func interrupt() {
        lock.lock()
        interrupted = true
        let open = connection
        lock.unlock()
        open?.interrupt()
    }

    func close() {
        lock.lock()
        let open = connection
        connection = nil
        lock.unlock()
        open?.close()
        try? FileManager.default.removeItem(at: scratch)
    }
    deinit { close() }
}
