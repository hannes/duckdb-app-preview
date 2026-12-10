// The Quick Look preview of a database file without Quick Look and without a window: what the
// readers give for DuckDB and SQLite files, that both are locked down, that nothing in a file
// is run and nothing beside it is touched, what the hard cases end in (a write-ahead log, a
// lock, another storage version, encryption, a broken file), and that the controller fills
// its list and its tables.
//
// The files are made here: DuckDB files with the app's DuckDB, SQLite files with the system's
// SQLite. In this test process every extension may be registered with DuckDB; the reader
// must refuse all the same, by its configuration. (That its own process registers only what
// the previews need is checked where that is true: `quicklook-check --db-lockdown`.)
import AppKit
import CPreviewSQLite
import Foundation
import PreviewSupport
import Testing
@testable import DatabasePreview
@testable import QuickLookViews

/// A folder of the test's own with database files in it, removed afterwards.
final class Databases {
    let folder: URL
    let scratch: URL
    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("quicklook-db-tests-\(UUID().uuidString)", isDirectory: true)
        scratch = folder.appendingPathComponent("scratch", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: folder) }

    /// Makes a DuckDB database called `name` by running `statements` in it.
    func duckdb(_ name: String, _ statements: [String]) throws -> URL {
        let plain = folder.appendingPathComponent("made-\(UUID().uuidString).duckdb")
        let connection = try PreviewConnection.open(path: plain.path, settings: []).get()
        for statement in statements { _ = try connection.run(statement, reads: false).get() }
        connection.close()
        let file = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: plain, to: file)
        if FileManager.default.fileExists(atPath: plain.path + ".wal") { try FileManager.default.moveItem(atPath: plain.path + ".wal", toPath: file.path + ".wal") }
        return file
    }

    /// Makes a SQLite database called `name` by running `script` in it.
    func sqlite(_ name: String, _ script: String, close: Bool = true) throws -> URL {
        let file = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        guard sqlite3_open(file.path, &db) == SQLITE_OK else { throw PreviewFailure(message: "SQLite could not make the file.") }
        var now: Int32 = 0
        _ = preview_sqlite_db_config(db, SQLITE_DBCONFIG_WRITABLE_SCHEMA, 1, &now)
        // (So that a script can write the schema's own table: files as only another program could have made them.)
        _ = preview_sqlite_db_config(db, SQLITE_DBCONFIG_DEFENSIVE, 0, &now)
        var message: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, script, nil, nil, &message) == SQLITE_OK else {
            let said = message.map { String(cString: $0) } ?? "?"
            sqlite3_free(message)
            sqlite3_close(db)
            throw PreviewFailure(message: said)
        }
        if close { sqlite3_close(db) } else { kept.append(db) }
        return file
    }
    /// Connections that stay open until the test ends (a write-ahead log stays beside its file).
    private var kept: [OpaquePointer?] = []
    func closeKept() { for db in kept { sqlite3_close(db) }; kept = [] }

    func read(_ file: URL, limits: DatabasePreviewLimits = .init()) -> Result<DatabaseDocument, DatabasePreviewError> {
        DatabasePreview.read(file, scratchRoot: scratch, limits: limits)
    }
    func table(_ name: String, in document: DatabaseDocument, of file: URL, limits: DatabasePreviewLimits = .init()) throws -> DatabaseTable {
        let entry = try #require(document.summary.entries.first { $0.name == name })
        return try DatabasePreview.table(entry, of: file, scratchRoot: scratch, limits: limits).get()
    }
    var leftovers: [String] { PreviewScratch.leftovers(in: scratch) }
    /// Every file in the folder (not the scratch folder) with its bytes.
    func contents() -> [String: Data] {
        var found: [String: Data] = [:]
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name != "scratch" {
            found[name] = FileManager.default.contents(atPath: folder.appendingPathComponent(name).path) ?? Data()
        }
        return found
    }

    /// A copy of a DuckDB file with another storage version or flag in its header, and the
    /// header's checksum made right again (DuckDB checks it before anything else).
    func patched(_ file: URL, as name: String, version: UInt64? = nil, flags: UInt64? = nil) throws -> URL {
        var bytes = [UInt8](try Data(contentsOf: file))
        func put(_ value: UInt64, at offset: Int) { for index in 0..<8 { bytes[offset + index] = UInt8(truncatingIfNeeded: value >> UInt64(8 * index)) } }
        func get(at offset: Int) -> UInt64 { (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[offset + $1]) << UInt64(8 * $1) } }
        if let version { put(version, at: 12) }
        if let flags { put(flags, at: 20) }
        var sum: UInt64 = 5381
        for offset in stride(from: 8, to: 4096, by: 8) { sum ^= get(at: offset) &* 0xbf58476d1ce4e5b9 }
        put(sum, at: 0)
        let copy = folder.appendingPathComponent(name)
        try Data(bytes).write(to: copy)
        return copy
    }
}

/// The check program, built beside the tests: another process to hold a database open.
func checkProgram() -> URL? {
    // (Where the tests' bundle is: among the loaded bundles, or in what the test program was started with.)
    let paths = (Bundle.allBundles + Bundle.allFrameworks).map(\.bundlePath) + CommandLine.arguments + [Bundle.main.bundlePath]
    for path in paths {
        guard let end = path.range(of: ".xctest") else { continue }
        let program = URL(fileURLWithPath: String(path[..<end.upperBound])).deletingLastPathComponent().appendingPathComponent("quicklook-check")
        if FileManager.default.isExecutableFile(atPath: program.path) { return program }
    }
    return nil
}

@Suite(.serialized) struct DuckDBFilePreviewTests {
    static let shop = [
        "CREATE TABLE customers(id INTEGER PRIMARY KEY, name VARCHAR NOT NULL, email VARCHAR UNIQUE, country VARCHAR DEFAULT 'NL')",
        "INSERT INTO customers SELECT i, 'Customer ' || i, 'c' || i || '@example.org', 'NL' FROM range(1, 301) r(i)",
        "CREATE TABLE orders(id BIGINT PRIMARY KEY, customer_id INTEGER NOT NULL REFERENCES customers(id), total DECIMAL(10,2), net DECIMAL(10,2) GENERATED ALWAYS AS (total / 2), note VARCHAR)",
        "INSERT INTO orders(id, customer_id, total, note) SELECT i, 1 + i % 300, i / 100.0, CASE WHEN i % 7 = 0 THEN NULL ELSE 'note ' || i END FROM range(1, 5001) r(i)",
        "CREATE INDEX orders_customer ON orders(customer_id)",
        "CREATE VIEW big_spenders AS SELECT customer_id, sum(total) AS spent FROM orders GROUP BY customer_id",
        "CREATE SCHEMA analytics",
        "CREATE TABLE analytics.daily(day DATE, revenue DOUBLE)",
        "INSERT INTO analytics.daily SELECT DATE '2024-01-01' + CAST(i AS INTEGER), i * 1.5 FROM range(40) r(i)",
        "CREATE SEQUENCE order_ids", "CREATE MACRO vat(x) AS x * 0.21", "CREATE TYPE status AS ENUM ('open', 'paid')",
    ]

    @Test func whatAFileIsIsToldByItsFirstBytes() throws {
        let files = try Databases()
        let duck = try files.duckdb("called.sqlite", ["CREATE TABLE t(i INTEGER)"])
        let lite = try files.sqlite("called.duckdb", "CREATE TABLE t(i)")
        #expect(DatabaseKind.of(duck) == .duckdb && DatabaseKind.of(lite) == .sqlite)
        let text = files.folder.appendingPathComponent("notes.db")
        try Data("SELECT 1;\n".utf8).write(to: text)
        let nothing = files.folder.appendingPathComponent("nothing.sqlite3")
        try Data().write(to: nothing)
        #expect(DatabaseKind.of(text) == nil && DatabaseKind.of(nothing) == nil && DatabaseKind.of(files.folder) == nil)
        #expect(files.read(text) == .failure(.notADatabase) && files.read(nothing) == .failure(.notADatabase))
        #expect(files.read(files.folder) == .failure(.notAFile))
        #expect(files.read(files.folder.appendingPathComponent("missing.duckdb")) == .failure(.notAFile))
        #expect(DatabasePreviewError.notADatabase.sentence.contains("not a DuckDB or SQLite database"))
        // Which preview: by the bytes first, then by the ending.
        #expect(PreviewKind.of(duck) == .database && PreviewKind.of(lite) == .database && PreviewKind.of(text) == .database && PreviewKind.of(nothing) == .database)
        let sql = files.folder.appendingPathComponent("query.sql")
        try Data("SELECT 1;\n".utf8).write(to: sql)
        #expect(PreviewKind.of(sql) == .sql)
    }

    @Test func theStructureAndTheFirstRows() throws {
        let files = try Databases()
        let file = try files.duckdb("shop.duckdb", Self.shop)
        let document = try files.read(file).get()
        let summary = document.summary
        #expect(summary.kind == .duckdb && summary.facts.first == "DuckDB database")
        #expect(summary.facts.contains("written by DuckDB \(PreviewDuckDB.version)"))
        #expect(summary.facts.contains { $0.hasPrefix("storage version v") })
        #expect(summary.schemas == ["main", "analytics"])
        #expect(summary.tableCount == 3 && summary.viewCount == 1 && summary.indexCount == 1)
        #expect(summary.entries.map { "\($0.schema).\($0.name) \($0.kind.rawValue)" } == ["main.customers table", "main.orders table", "main.big_spenders view", "analytics.daily table"])
        #expect(summary.entries.map(\.rows) == [300, 5000, nil, 40])
        #expect(summary.entries.allSatisfy { $0.rowsAreEstimated })
        #expect(summary.entries[2].definition?.contains("sum(total)") == true)
        #expect(summary.others.map { "\($0.count) \($0.label) \($0.names)" } == ["1 sequences [\"order_ids\"]", "1 macros [\"vat\"]", "1 types [\"status\"]"])
        #expect(summary.notes.isEmpty && summary.fileSize > 0)
        // The largest table is the one shown.
        #expect(document.selected == 1)
        let orders = try #require(document.table)
        #expect(orders.columns.map(\.name) == ["id", "customer_id", "total", "net", "note"])
        #expect(orders.columns.map(\.type) == ["BIGINT", "INTEGER", "DECIMAL(10,2)", "DECIMAL(10,2)", "VARCHAR"])
        #expect(orders.columns.map(\.attributes) == [["primary key"], ["not null"], [], ["generated"], []])
        #expect(orders.columnCount == 5)
        #expect(orders.indexes == [DatabaseIndex(name: "orders_customer", columns: "(customer_id)", isUnique: false)])
        #expect(orders.constraints.count == 1 && orders.constraints[0].contains("REFERENCES customers"))
        // The generated column is listed and not read.
        #expect(orders.shown == [0, 1, 2, 4] && orders.numeric == [0, 1, 2])
        #expect(orders.rows.count == 100 && orders.rows[0] == ["1", "2", "0.01", "note 1"] && orders.rows[6][3] == nil)
        #expect(orders.rowsProblem == nil && orders.tooLarge.isEmpty)
        let customers = try files.table("customers", in: document, of: file)
        #expect(customers.columns.map(\.attributes) == [["primary key"], ["not null"], ["unique"], ["default 'NL'"]])
        #expect(customers.rows.count == 100 && customers.rows[0] == ["1", "Customer 1", "c1@example.org", "NL"])
        let daily = try files.table("daily", in: document, of: file)
        #expect(daily.rows.count == 40 && daily.rows[1] == ["2024-01-02", "1.5"] && daily.indexes.isEmpty)
        #expect(files.leftovers.isEmpty)
    }

    @Test func hostileNamesAreJustNames() throws {
        let files = try Databases()
        let schema = "we \"\"ird.s'; --", table = "t\"\"; DROP TABLE x; SELECT read_text('/etc/hosts'); --", column = "c\"\"x'); ATTACH '/tmp/x' AS y; --"
        let file = try files.duckdb("it's \"a\"; ATTACH 'x' AS y; -- *?[a]{b}.duckdb", [
            "CREATE SCHEMA \"\(schema)\"",
            "CREATE TABLE \"\(schema)\".\"\(table)\"(a INTEGER, \"\(column)\" VARCHAR)",
            "INSERT INTO \"\(schema)\".\"\(table)\" VALUES (1, 'SELECT * FROM read_csv(''/etc/passwd'')')",
            "CREATE TABLE \"line\nbreak\u{202E}\"(i INTEGER)",
        ])
        let before = files.contents()
        let document = try files.read(file).get()
        #expect(document.summary.entries.map(\.name).contains("t\"; DROP TABLE x; SELECT read_text('/etc/hosts'); --"))
        #expect(document.summary.entries.map(\.name).contains("line⏎break\u{FFFD}"))
        let read = try files.table("t\"; DROP TABLE x; SELECT read_text('/etc/hosts'); --", in: document, of: file)
        #expect(read.columns.map(\.name) == ["a", "c\"x'); ATTACH '/tmp/x' AS y; --"])
        #expect(read.rows == [["1", "SELECT * FROM read_csv('/etc/passwd')"]])
        let other = try files.table("line⏎break\u{FFFD}", in: document, of: file)
        #expect(other.columns.map(\.name) == ["i"] && other.rows.isEmpty && other.rowsProblem == nil)
        #expect(files.contents() == before && files.leftovers.isEmpty)
    }

    @Test func nothingInTheFileIsRun() throws {
        let files = try Databases()
        let secret = files.folder.appendingPathComponent("secret.txt")
        try Data("a secret\n".utf8).write(to: secret)
        let file = try files.duckdb("runs.duckdb", [
            // (Its computing fails where the configuration is locked, as in a preview: the rows could not be read if the preview asked for it.)
            "CREATE TABLE t(i INTEGER, boom INTEGER GENERATED ALWAYS AS (CASE WHEN current_setting('lock_configuration')::VARCHAR = 'true' THEN error('a generated column was computed') ELSE 1 END), d INTEGER DEFAULT (error('a default was computed')))",
            "INSERT INTO t(i, d) VALUES (1, 2)",
            "CREATE VIEW reads AS SELECT * FROM read_text('\(secret.path)')",
            "CREATE VIEW fails AS SELECT error('a view was run') AS x",
            "CREATE MACRO loud() AS error('a macro was run')",
            "CREATE VIEW calls AS SELECT loud() AS x",
        ])
        let before = files.contents()
        let document = try files.read(file).get()
        #expect(document.summary.viewCount == 3 && document.summary.tableCount == 1)
        #expect(document.summary.entries.filter { $0.kind == .view }.map(\.name) == ["calls", "fails", "reads"])
        #expect(document.summary.entries.first { $0.name == "reads" }?.definition?.contains("read_text") == true)
        let table = try #require(document.table)
        #expect(table.columns.map(\.attributes.first) == [nil, "generated", table.columns[2].attributes.first] && table.columns[2].attributes.first?.contains("a default was computed") == true)
        #expect(table.rows == [["1", "2"]] && table.rowsProblem == nil)
        // A view is not a table to the reader, even when it is asked for as one.
        var view = try #require(document.summary.entries.first { $0.name == "fails" })
        #expect(throws: (any Error).self) { try DatabasePreview.table(view, of: file, scratchRoot: files.scratch).get() }
        view.kind = .table
        #expect(throws: (any Error).self) { try DatabasePreview.table(view, of: file, scratchRoot: files.scratch).get() }
        #expect(files.contents() == before && files.leftovers.isEmpty)
    }

    @Test func theConnectionIsLockedDown() throws {
        let files = try Databases()
        let file = try files.duckdb("locked.duckdb", ["CREATE TABLE t(i INTEGER)", "INSERT INTO t VALUES (1)"])
        let other = try files.duckdb("other.duckdb", ["CREATE TABLE o(i INTEGER)"])
        let before = files.contents()
        // (Not "LOAD httpfs": in this process the app's engine may have registered httpfs, so DuckDB has
        // it without loading anything. `quicklook-check --db-lockdown` asks it in a process that has not.)
        let statements = DatabasePreviewProbe.hostileDuckDB(folder: files.folder.path, other: other.path).filter { $0 != "LOAD httpfs" }
        let refusals = try DatabasePreviewProbe.refusals(of: statements, on: file, scratchRoot: files.scratch).get()
        for (statement, refusal) in zip(statements, refusals) { #expect(refusal != nil, "DuckDB ran: \(statement)") }
        // What a preview needs still works on that connection.
        #expect(try DatabasePreviewProbe.refusals(of: ["SELECT count(*) FROM t"], on: file, scratchRoot: files.scratch).get() == [nil])
        #expect(files.contents() == before && files.leftovers.isEmpty)
    }

    @Test func aWriteAheadLogIsReadWhereItCanBeAndNothingIsWritten() throws {
        let files = try Databases()
        let file = try files.duckdb("logged.duckdb", [
            "CREATE TABLE a(i INTEGER)", "INSERT INTO a VALUES (1)", "CHECKPOINT",
            "PRAGMA disable_checkpoint_on_shutdown", "SET checkpoint_threshold = '10GB'",
            "CREATE TABLE only_in_the_log(j INTEGER)", "INSERT INTO a VALUES (2), (3)",
        ])
        let log = URL(fileURLWithPath: file.path + ".wal")
        try #require(FileManager.default.fileExists(atPath: log.path))
        let before = files.contents()
        // Beside the file and readable (not so in the sandbox): DuckDB replays it in memory.
        let document = try files.read(file).get()
        #expect(document.summary.entries.map(\.name) == ["a", "only_in_the_log"])
        #expect(document.summary.notes.count == 1 && document.summary.notes[0].contains("its changes are shown as well"))
        #expect(try files.table("a", in: document, of: file).rows == [["1"], ["2"], ["3"]])
        #expect(files.contents() == before)
        // Beside the file and not to be read, as in the sandbox: the database as of its last
        // checkpoint, with a note, and still nothing written or left.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: log.path)
        let barred = try files.read(file).get()
        #expect(barred.summary.entries.map(\.name) == ["a"] && barred.table?.rows == [["1"]])
        #expect(barred.summary.notes.count == 1 && barred.summary.notes[0].contains("as of its last checkpoint"))
        #expect(try files.table("a", in: barred, of: file).rows == [["1"]])
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: log.path)
        #expect(files.contents() == before && files.leftovers.isEmpty)
        // Out of reach, as in the sandbox: the database as of its last checkpoint.
        let hidden = files.folder.appendingPathComponent("hidden.wal")
        try FileManager.default.moveItem(at: log, to: hidden)
        let without = try files.read(file).get()
        #expect(without.summary.entries.map(\.name) == ["a"] && without.summary.notes.isEmpty)
        #expect(without.table?.rows == [["1"]])
        #expect(!FileManager.default.fileExists(atPath: log.path) && files.leftovers.isEmpty)
    }

    @Test func aFileThatAnotherProgramIsWritingToSaysSoAtOnce() throws {
        let files = try Databases()
        let file = try files.duckdb("busy.duckdb", ["CREATE TABLE t(i INTEGER)"])
        let program = try #require(checkProgram(), "quicklook-check is not built beside the tests")
        let holder = Process()
        holder.executableURL = program
        holder.arguments = ["--hold", file.path, "20"]
        let output = Pipe()
        holder.standardOutput = output
        try holder.run()
        defer { holder.terminate(); holder.waitUntilExit() }
        // (It says "holding" when it has the file.)
        let said = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        try #require(said.contains("holding"), "the other process did not open the file: \(said)")
        let started = Date()
        let outcome = files.read(file)
        #expect(outcome == .failure(.inUse))
        #expect(Date().timeIntervalSince(started) < 2)
        #expect(DatabasePreviewError.inUse.sentence.contains("open in another program"))
        holder.terminate()
        holder.waitUntilExit()
        #expect(try files.read(file).get().summary.tableCount == 1)
        #expect(files.leftovers.isEmpty)
    }

    @Test func otherStorageVersionsAreNamedOrRead() throws {
        let files = try Databases()
        // An older layout that this DuckDB still reads.
        let made = files.folder.appendingPathComponent("old.duckdb")
        let memory = try #require(PreviewConnection(settings: []))
        _ = try memory.run("ATTACH '\(made.path)' AS o (STORAGE_VERSION 'v1.2.0')", reads: false).get()
        _ = try memory.run("CREATE TABLE o.t(i INTEGER)", reads: false).get()
        _ = try memory.run("DETACH o", reads: false).get()
        memory.close()
        let old = try files.read(made).get()
        #expect(old.summary.facts.contains("storage version v1.2.0+") && old.summary.tableCount == 1)
        // A newer one, and one too old: by their headers.
        let file = try files.duckdb("now.duckdb", ["CREATE TABLE t(i INTEGER)"])
        guard case .failure(.version(let newer)) = files.read(try files.patched(file, as: "newer.duckdb", version: 1200)) else { Issue.record("no sentence for a newer file"); return }
        #expect(newer.contains("newer DuckDB") && newer.contains(PreviewDuckDB.version) && newer.contains("1200"))
        guard case .failure(.version(let older)) = files.read(try files.patched(file, as: "older.duckdb", version: 39)) else { Issue.record("no sentence for an older file"); return }
        #expect(older.contains("too old") && older.contains("v0.6") && older.contains("export"))
        #expect(!newer.contains(files.folder.path) && !older.contains(files.folder.path))
        #expect(files.leftovers.isEmpty)
    }

    @Test func anEncryptedDatabaseSaysSo() throws {
        let files = try Databases()
        let file = try files.duckdb("plain.duckdb", ["CREATE TABLE t(i INTEGER)"])
        // By its header.
        #expect(files.read(try files.patched(file, as: "flagged.duckdb", flags: 1)) == .failure(.encrypted))
        // And a real one, where this process can make one.
        let real = files.folder.appendingPathComponent("real.duckdb")
        let memory = try #require(PreviewConnection(settings: []))
        if case .success = memory.run("ATTACH '\(real.path)' AS e (ENCRYPTION_KEY 'quack')", reads: false) {
            _ = try memory.run("CREATE TABLE e.t(i INTEGER)", reads: false).get()
            _ = try memory.run("DETACH e", reads: false).get()
            #expect(files.read(real) == .failure(.encrypted))
        }
        memory.close()
        #expect(DatabasePreviewError.encrypted.sentence.contains("encrypted"))
        #expect(files.leftovers.isEmpty)
    }

    @Test func anEmptyDatabase() throws {
        let files = try Databases()
        let document = try files.read(try files.duckdb("empty.duckdb", ["CHECKPOINT"])).get()
        #expect(document.summary.entries.isEmpty && document.summary.tableCount == 0 && document.summary.viewCount == 0)
        #expect(document.selected == nil && document.table == nil && document.summary.schemas == ["main"])
    }

    @Test func thousandsOfTablesAndAVeryWideOne() throws {
        let files = try Databases()
        var statements = ["CREATE SCHEMA many"]
        statements.append("BEGIN")
        for index in 0..<3_000 { statements.append("CREATE TABLE many.t\(String(format: "%04d", index))(i INTEGER, s VARCHAR)") }
        statements.append("COMMIT")
        statements.append("CREATE TABLE wide(" + (0..<2_000).map { "c\($0) INTEGER" }.joined(separator: ", ") + ")")
        statements.append("INSERT INTO wide SELECT " + (0..<2_000).map { "\($0)" }.joined(separator: ", ") + " FROM range(3)")
        let file = try files.duckdb("many.duckdb", statements)
        let started = Date()
        let document = try files.read(file).get()
        #expect(Date().timeIntervalSince(started) < 5)
        #expect(document.summary.tableCount == 3_001 && document.summary.entries.count == 2_000)
        #expect(document.summary.entries[0].name == "wide" && document.summary.entries[1].name == "t0000")
        #expect(DatabasePreviewViewController.listRows(document.summary).last == .more("and \(NumberFormatter.localizedString(from: 1_001, number: .decimal)) more"))
        // The widest: every column listed, the first two hundred read.
        let wide = try #require(document.table)
        #expect(document.selected == 0)
        #expect(wide.columns.count == 2_000 && wide.columnCount == 2_000 && wide.shown.count == 200)
        #expect(wide.rows.count == 3 && wide.rows[0].count == 200 && wide.rows[0][199] == "199")
        var fewer = DatabasePreviewLimits()
        fewer.listedColumns = 50
        let cut = try files.table("wide", in: document, of: file, limits: fewer)
        #expect(cut.columns.count == 50 && cut.columnCount == 2_000 && cut.shown.count == 50)
    }

    @Test func veryLargeValuesAreCutBeforeTheyAreRead() throws {
        let files = try Databases()
        let file = try files.duckdb("large.duckdb", [
            "CREATE TABLE big(id INTEGER, s VARCHAR, b BLOB, l INTEGER[])",
            "INSERT INTO big SELECT i, repeat('x', 20000000), repeat('y', 20000000)::BLOB, range(2000000) FROM range(4) r(i)",
        ])
        let started = Date()
        let table = try #require(try files.read(file).get().table)
        #expect(Date().timeIntervalSince(started) < 8)
        #expect(table.rowsProblem == nil && table.rows.count == 4)
        for row in table.rows {
            #expect(row[1]?.count == 301 && row[1]?.hasSuffix("…") == true)
            #expect((row[2]?.count ?? 0) <= 301 && (row[3]?.count ?? 0) <= 301)
        }
        // With too little memory even for that: the columns that can be read are shown.
        var tight = DatabasePreviewLimits()
        tight.memory = "40MB"
        tight.threads = 1
        if let cramped = try files.read(file, limits: tight).get().table {
            #expect(cramped.columns.count == 4)
            if cramped.rowsProblem == nil { #expect(cramped.rows.allSatisfy { $0[0] != nil } || !cramped.tooLarge.isEmpty) }
        }
        #expect(files.leftovers.isEmpty)
    }

    @Test func theTimeLimitEndsInASentenceAndDoesNotHang() throws {
        let files = try Databases()
        let file = try files.duckdb("slow.duckdb", Self.shop)
        var limits = DatabasePreviewLimits()
        limits.seconds = 0.0
        limits.graceSeconds = 2
        let started = Date()
        let outcome = files.read(file, limits: limits)
        #expect(Date().timeIntervalSince(started) < 4)
        switch outcome {
        case .failure(let error): #expect(error == .timedOut(seconds: 0))
        case .success(let document): #expect(document.table == nil || document.table?.rowsProblem != nil || document.table?.rows.isEmpty == false)
        }
        #expect(DatabasePreviewError.timedOut(seconds: 5).sentence.contains("longer than 5 seconds"))
        #expect(files.leftovers.isEmpty)
    }

    @Test func brokenFilesEndInSentences() throws {
        let files = try Databases()
        let file = try files.duckdb("whole.duckdb", Self.shop)
        let bytes = [UInt8](try Data(contentsOf: file))
        var generator = SystemRandomNumberGenerator()
        var sentences = 0
        for round in 0..<60 {
            var broken = bytes
            switch round % 4 {
            case 0: broken = Array(broken.prefix(Int.random(in: 12..<broken.count, using: &generator)))
            case 1: for _ in 0..<40 { broken[Int.random(in: 4096..<broken.count, using: &generator)] = UInt8.random(in: 0...255, using: &generator) }
            case 2:
                let start = Int.random(in: 4096..<broken.count - 5000, using: &generator)
                for index in start..<start + 4096 { broken[index] = 0xFF }
            default: for _ in 0..<6 { broken[Int.random(in: 12..<12288, using: &generator)] = UInt8.random(in: 0...255, using: &generator) }
            }
            let copy = files.folder.appendingPathComponent("broken-\(round).duckdb")
            try Data(broken).write(to: copy)
            let started = Date()
            let outcome = files.read(copy)
            #expect(Date().timeIntervalSince(started) < 9)
            if case .failure(let error) = outcome {
                sentences += 1
                #expect(!error.sentence.isEmpty && !error.sentence.contains(files.folder.path))
            }
            try FileManager.default.removeItem(at: copy)
        }
        #expect(sentences > 0)
        #expect(files.leftovers.isEmpty)
    }
}

@Suite(.serialized) struct SQLiteFilePreviewTests {
    static let library = """
        PRAGMA user_version = 3; PRAGMA application_id = 1234;
        CREATE TABLE authors(id INTEGER PRIMARY KEY, name TEXT NOT NULL, born INTEGER);
        CREATE TABLE books(id INTEGER PRIMARY KEY, title TEXT NOT NULL, author_id INTEGER NOT NULL REFERENCES authors(id), price REAL DEFAULT 9.99, cover BLOB,
                           slug TEXT GENERATED ALWAYS AS (lower(title)) VIRTUAL, shout TEXT GENERATED ALWAYS AS (upper(title)) STORED);
        CREATE UNIQUE INDEX books_title ON books(title, author_id);
        CREATE TABLE tags(book_id INTEGER, tag TEXT, PRIMARY KEY(book_id, tag)) WITHOUT ROWID;
        CREATE VIEW recent AS SELECT title FROM books ORDER BY id DESC;
        CREATE TRIGGER books_ai AFTER INSERT ON books BEGIN INSERT INTO tags VALUES (new.id, 'new'); END;
        CREATE VIRTUAL TABLE search USING fts5(title);
        INSERT INTO authors VALUES (1, 'Ann', 1950), (2, 'Bo', NULL);
        INSERT INTO books(id, title, author_id, cover) VALUES (1, 'First', 1, x'00ff10aabbccddeeff00112233445566778899'), (2, 'Second', 2, NULL), (3, 'Third', 1, x'');
        """

    @Test func theStructureAndTheFirstRows() throws {
        let files = try Databases()
        let file = try files.sqlite("library.sqlite", Self.library)
        let before = files.contents()
        let document = try files.read(file).get()
        let summary = document.summary
        #expect(summary.kind == .sqlite && summary.facts.first == "SQLite database")
        #expect(summary.facts.contains("UTF-8") && summary.facts.contains("user_version 3") && summary.facts.contains("application_id 1234"))
        #expect(summary.facts.contains("page size 4096") && !summary.facts.contains("WAL mode"))
        #expect(summary.schemas.isEmpty && summary.viewCount == 1 && summary.indexCount == 1)
        #expect(summary.others == [DatabaseOthers(label: "triggers", count: 1, names: ["books_ai"])])
        let names = summary.entries.map { "\($0.name) \($0.kind.rawValue)" }
        #expect(names.prefix(3) == ["authors table", "books table", "search virtualTable"] && names.last == "recent view" && names.contains("tags table"))
        #expect(summary.entries.first { $0.name == "search" }?.definition?.contains("fts5") == true)
        #expect(summary.entries.first { $0.name == "recent" }?.definition?.hasPrefix("CREATE VIEW recent") == true)
        // Counted, exactly: the files are small.
        #expect(summary.entries.first { $0.name == "books" }?.rows == 3 && summary.entries.first { $0.name == "tags" }?.rows == 3)
        #expect(summary.entries.allSatisfy { !$0.rowsAreEstimated })
        // The largest that comes first.
        #expect(document.selected == 1)
        let books = try #require(document.table)
        #expect(books.columns.map(\.name) == ["id", "title", "author_id", "price", "cover", "slug", "shout"])
        #expect(books.columns.map(\.attributes) == [["primary key"], ["not null"], ["not null"], ["default 9.99"], [], ["generated"], ["generated, stored"]])
        #expect(books.indexes == [DatabaseIndex(name: "books_title", columns: "(title, author_id)", isUnique: true)])
        #expect(books.constraints == ["foreign key (author_id) references authors (id)"])
        // The column that would be computed is not read; the stored one is.
        #expect(books.shown == [0, 1, 2, 3, 4, 6] && books.numeric == [0, 2, 3])
        #expect(books.rows.count == 3)
        #expect(books.rows[0] == ["1", "First", "1", "9.99", "19 bytes  00FF10AABBCCDDEEFF00112233445566…", "FIRST"])
        #expect(books.rows[1][4] == nil && books.rows[2][4] == "0 bytes")
        let tags = try files.table("tags", in: document, of: file)
        #expect(tags.columns.map(\.attributes) == [["primary key (1 of 2)"], ["primary key (2 of 2)"]])
        #expect(tags.rows.count == 3 && tags.rows[0] == ["1", "new"])
        #expect(files.contents() == before)
    }

    @Test func nothingInTheFileIsRunAndAVirtualTableIsNotRead() throws {
        let files = try Databases()
        let file = try files.sqlite("library.sqlite", Self.library)
        let before = files.contents()
        let document = try files.read(file).get()
        for name in ["recent", "search"] {
            var entry = try #require(document.summary.entries.first { $0.name == name })
            #expect(throws: (any Error).self) { try DatabasePreview.table(entry, of: file, scratchRoot: files.scratch).get() }
            // Even asked for as a table: it has no pages of its own, and is not read.
            entry.kind = .table
            #expect(throws: (any Error).self) { try DatabasePreview.table(entry, of: file, scratchRoot: files.scratch).get() }
        }
        let statements = DatabasePreviewProbe.hostileSQLite(other: file.path + "-other")
        let refusals = try DatabasePreviewProbe.refusals(of: statements, on: file, scratchRoot: files.scratch).get()
        for (statement, refusal) in zip(statements, refusals) { #expect(refusal != nil, "SQLite ran: \(statement)") }
        #expect(try DatabasePreviewProbe.refusals(of: ["SELECT count(*) FROM books", "SELECT typeof(title), substr(title, 1, 2) FROM books"], on: file, scratchRoot: files.scratch).get() == [nil, nil])
        #expect(files.contents() == before)
    }

    @Test func aDatabaseInWALModeIsShownAsItsFileHasItAndNothingIsMadeBesideIt() throws {
        let files = try Databases()
        let file = try files.sqlite("wal.sqlite", """
            PRAGMA journal_mode = WAL; PRAGMA wal_autocheckpoint = 0;
            CREATE TABLE t(i INTEGER); INSERT INTO t VALUES (1), (2);
            PRAGMA wal_checkpoint(TRUNCATE);
            INSERT INTO t VALUES (3); CREATE TABLE only_in_the_log(j);
            """, close: false)
        defer { files.closeKept() }
        try #require(((try? FileManager.default.attributesOfItem(atPath: file.path + "-wal")[.size] as? Int) ?? 0) > 0)
        let before = files.contents()
        let document = try files.read(file).get()
        #expect(document.summary.facts.contains("WAL mode"))
        #expect(document.summary.entries.map(\.name) == ["t"] && document.table?.rows == [["1"], ["2"]])
        #expect(document.summary.notes.count == 1 && document.summary.notes[0].contains("write-ahead log"))
        #expect(files.contents() == before)
        // The file alone, as the sandbox lets the preview see it: the same, and no file is made.
        let alone = files.folder.appendingPathComponent("alone", isDirectory: true)
        try FileManager.default.createDirectory(at: alone, withIntermediateDirectories: true)
        let copy = alone.appendingPathComponent("wal.sqlite")
        try FileManager.default.copyItem(at: file, to: copy)
        let single = try files.read(copy).get()
        #expect(single.summary.entries.map(\.name) == ["t"] && single.table?.rows == [["1"], ["2"]] && single.summary.notes.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: alone.path) == ["wal.sqlite"])
    }

    @Test func textThatIsNotUTF8AndTextInSixteenBits() throws {
        let files = try Databases()
        let file = try files.sqlite("odd.sqlite", """
            CREATE TABLE t(a TEXT, "na\u{202E}me" TEXT);
            INSERT INTO t VALUES (CAST(x'41ff42fe' AS TEXT), 'line' || char(10) || 'break');
            CREATE TABLE "it's ""quoted""; DROP TABLE t; --"("c""; --" INTEGER);
            INSERT INTO "it's ""quoted""; DROP TABLE t; --" VALUES (7);
            """)
        let document = try files.read(file).get()
        let odd = try files.table("it's \"quoted\"; DROP TABLE t; --", in: document, of: file)
        #expect(odd.columns.map(\.name) == ["c\"; --"] && odd.rows == [["7"]])
        let t = try files.table("t", in: document, of: file)
        #expect(t.columns.map(\.name) == ["a", "na\u{FFFD}me"])
        #expect(t.rows == [["A\u{FFFD}B\u{FFFD}", "line⏎break"]])
        let wide = try files.sqlite("wide.sqlite", "PRAGMA encoding = 'UTF-16le'; CREATE TABLE \"täble\"(\"spälte\" TEXT); INSERT INTO \"täble\" VALUES ('grüß dich');")
        let sixteen = try files.read(wide).get()
        #expect(sixteen.summary.facts.contains("UTF-16le") && sixteen.summary.entries.map(\.name) == ["täble"])
        #expect(sixteen.table?.columns.map(\.name) == ["spälte"] && sixteen.table?.rows == [["grüß dich"]])
    }

    @Test func aSchemaWithStatementsSQLiteCannotReadShowsTheRest() throws {
        let files = try Databases()
        // (Written as good statements and then changed in the file's bytes, at the same length.)
        let file = try files.sqlite("malformed.sqlite", """
            CREATE TABLE good(i INTEGER); INSERT INTO good VALUES (1);
            CREATE TABLE bad(this_is_a_column INTEGER); INSERT INTO bad VALUES (2);
            CREATE VIEW worse AS SELECT 1 AS one;
            """)
        var bytes = try Data(contentsOf: file)
        for (good, broken) in [("CREATE TABLE bad(this_is_a_column INTEGER)", "CREATE TABLE bad(this is ((( not sql ((((("), ("CREATE VIEW worse AS SELECT 1 AS one", "CREATE VIEW worse AS SELEKT 1 AS one")] {
            let range = try #require(bytes.range(of: Data(good.utf8)))
            bytes.replaceSubrange(range, with: Data(broken.utf8))
        }
        try bytes.write(to: file)
        let document = try files.read(file).get()
        #expect(Set(document.summary.entries.map(\.name)) == ["good", "bad", "worse"])
        #expect(try files.table("good", in: document, of: file).rows == [["1"]])
        #expect(document.summary.entries.first { $0.name == "worse" }?.definition == "CREATE VIEW worse AS SELEKT 1 AS one")
        // The table whose statement cannot be read is listed, and says so when it is asked for.
        let bad = try #require(document.summary.entries.first { $0.name == "bad" })
        switch DatabasePreview.table(bad, of: file, scratchRoot: files.scratch) {
        case .success(let table): #expect(table.rows.isEmpty)
        case .failure(let error): #expect(error.sentence.hasPrefix("This SQLite database cannot be read."))
        }
    }

    @Test func tenThousandTables() throws {
        let files = try Databases()
        var script = "BEGIN;"
        for index in 0..<10_000 { script += "CREATE TABLE t\(String(format: "%05d", index))(i INTEGER, s TEXT);" }
        script += "INSERT INTO t00000 VALUES (1, 'one'); COMMIT;"
        let file = try files.sqlite("many.sqlite", script)
        let started = Date()
        let document = try files.read(file).get()
        #expect(Date().timeIntervalSince(started) < 5)
        #expect(document.summary.tableCount == 10_000 && document.summary.entries.count == 2_000)
        #expect(document.summary.entries[0].name == "t00000" && document.table?.rows == [["1", "one"]])
        #expect(DatabasePreviewViewController.listRows(document.summary).last == .more("and \(NumberFormatter.localizedString(from: 8_000, number: .decimal)) more"))
    }

    /// macOS 13 has a SQLite before 3.43, without octet_length: the same file read the way
    /// such a library is given it shows the same, and octet_length is not asked for at all
    /// (the authorizer of that reading refuses the name, so a statement with it would fail).
    @Test func anOlderSQLiteShowsTheSame() throws {
        let files = try Databases()
        let file = try files.sqlite("library.sqlite", Self.library)
        var older = DatabasePreviewLimits()
        older.sqliteVersion = 3_039_005
        let now = try files.read(file).get(), then = try files.read(file, limits: older).get()
        #expect(then.summary.facts == now.summary.facts && then.summary.entries.map(\.rows) == now.summary.entries.map(\.rows))
        #expect(then.selected == now.selected)
        for name in ["books", "tags", "authors"] {
            let new = try files.table(name, in: now, of: file), old = try files.table(name, in: then, of: file, limits: older)
            #expect(old.rowsProblem == nil && !old.rows.isEmpty)
            #expect(old.rows == new.rows && old.columns == new.columns && old.indexes == new.indexes && old.constraints == new.constraints)
        }
        let reader = try SQLiteFileReader(file: file, scratchRoot: files.scratch, limits: older)
        defer { reader.close() }
        #expect(!reader.sizesAreCheap)
        #expect(reader.refusal(of: "SELECT octet_length(title) FROM books") != nil)
        #expect(reader.refusal(of: "SELECT length(title) FROM books") == nil)
        // A blob larger than the limit for one value: its size is told without reading it, by either.
        let large = try files.sqlite("blob.sqlite", "CREATE TABLE b(id INTEGER PRIMARY KEY, data BLOB); INSERT INTO b VALUES (1, zeroblob(30000000)), (2, x'0A0B');")
        let blobs = try files.table("b", in: try files.read(large, limits: older).get(), of: large, limits: older)
        #expect(blobs.rowsProblem == nil && blobs.rows.count == 2 && blobs.rows[1] == ["2", "2 bytes  0A0B"])
        #expect(blobs.rows[0][1]?.hasPrefix("30") == true && blobs.rows[0][1]?.hasSuffix("bytes") == true)
        let newer = try SQLiteFileReader(file: file, scratchRoot: files.scratch, limits: .init())
        defer { newer.close() }
        if newer.sizesAreCheap { #expect(newer.refusal(of: "SELECT octet_length(title) FROM books") == nil) }
    }

    @Test func veryLargeValuesAreNotReadAndALargeTableIsNotScanned() throws {
        let files = try Databases()
        let file = try files.sqlite("large.sqlite", """
            CREATE TABLE big(id INTEGER PRIMARY KEY, t TEXT, b BLOB, n INTEGER);
            INSERT INTO big VALUES (1, CAST(zeroblob(30000000) AS TEXT), zeroblob(30000000), 5), (2, 'small', x'0102', 6);
            CREATE TABLE long(i INTEGER, s TEXT);
            WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 400000) INSERT INTO long SELECT i, 'some text for row ' || i FROM r;
            """)
        let document = try files.read(file).get()
        let big = try files.table("big", in: document, of: file)
        #expect(big.rowsProblem == nil && big.rows.count == 2)
        #expect(big.rows[0][0] == "1" && big.rows[0][1] == nil && big.tooLarge == [DatabaseCell(row: 0, column: 1)])
        #expect(big.rows[0][2]?.hasSuffix("bytes") == true && big.rows[0][2]?.hasPrefix("30") == true && big.rows[0][3] == "5")
        #expect(big.rows[1] == ["2", "small", "2 bytes  0102", "6"])
        // An SQLite older than 3.43 cannot tell a value's size without reading it: the table then says so.
        var older = DatabasePreviewLimits()
        older.sqliteVersion = 3_039_005
        let reader = try SQLiteFileReader(file: file, scratchRoot: files.scratch, limits: older)
        #expect(!reader.sizesAreCheap)
        let entry = try #require(document.summary.entries.first { $0.name == "big" })
        let old = try reader.table(entry).get()
        reader.close()
        #expect(old.columns.count == 4 && old.rows.isEmpty && old.rowsProblem?.contains("too large") == true)
        // No time for counting: no count, and the rows come at once.
        var limits = DatabasePreviewLimits()
        limits.countSeconds = 0
        let started = Date()
        let uncounted = try files.read(file, limits: limits).get()
        #expect(Date().timeIntervalSince(started) < 1)
        #expect(uncounted.summary.entries.allSatisfy { $0.rows == nil })
        // (Nothing is counted, so the first table is the one shown.)
        #expect(uncounted.selected == 0 && uncounted.table != nil)
        let long = try files.table("long", in: uncounted, of: file, limits: limits)
        #expect(long.rows.count == 100 && long.rows[99] == ["100", "some text for row 100"])
    }

    @Test func whatOnlyHasTheEndingAndWhatIsBroken() throws {
        let files = try Databases()
        // Encrypted, or anything else: not SQLite by its bytes.
        let noise = files.folder.appendingPathComponent("secret.sqlite")
        var generator = SystemRandomNumberGenerator()
        try Data((0..<8192).map { _ in UInt8.random(in: 0...255, using: &generator) }).write(to: noise)
        #expect(files.read(noise) == .failure(.notADatabase))
        // The header and nothing after it.
        let file = try files.sqlite("whole.sqlite", Self.library)
        let bytes = [UInt8](try Data(contentsOf: file))
        let head = files.folder.appendingPathComponent("head.sqlite")
        try Data(bytes.prefix(100)).write(to: head)
        guard case .failure(let error) = files.read(head) else { Issue.record("a header alone was read"); return }
        #expect(error.sentence.hasPrefix("This SQLite database cannot be read.") || error == .notADatabase)
        var sentences = 0
        for round in 0..<200 {
            var broken = bytes
            switch round % 4 {
            case 0: broken = Array(broken.prefix(Int.random(in: 100..<broken.count, using: &generator)))
            case 1: for _ in 0..<30 { broken[Int.random(in: 100..<broken.count, using: &generator)] = UInt8.random(in: 0...255, using: &generator) }
            case 2: for _ in 0..<4 { broken[Int.random(in: 16..<100, using: &generator)] = UInt8.random(in: 0...255, using: &generator) }
            default:
                let start = Int.random(in: 100..<broken.count - 600, using: &generator)
                for index in start..<start + 512 { broken[index] = UInt8.random(in: 0...255, using: &generator) }
            }
            let copy = files.folder.appendingPathComponent("broken-\(round).sqlite")
            try Data(broken).write(to: copy)
            let started = Date()
            let outcome = files.read(copy)
            #expect(Date().timeIntervalSince(started) < 9)
            switch outcome {
            case .failure(let error):
                sentences += 1
                #expect(!error.sentence.isEmpty && !error.sentence.contains(files.folder.path))
            case .success(let document):
                // Whatever is listed can be asked for.
                for entry in document.summary.entries.prefix(12) where entry.kind == .table { _ = DatabasePreview.table(entry, of: copy, scratchRoot: files.scratch) }
            }
            try FileManager.default.removeItem(at: copy)
        }
        #expect(sentences > 0)
    }
}

@MainActor
@Suite(.serialized) struct DatabasePreviewViewTests {
    private func wait(for controller: DatabasePreviewViewController) { #expect(!controller.isLoading) }

    @Test func theControllerFillsItsListAndTheChosenTable() throws {
        _ = NSApplication.shared
        let files = try Databases()
        let file = try files.duckdb("shop <b>bold<b>.duckdb", DuckDBFilePreviewTests.shop)
        let controller = DatabasePreviewViewController()
        controller.scratchRoot = files.scratch
        controller.readsInline = true
        controller.show(files.read(file), file: file)
        #expect(controller.header.stringValue.hasPrefix("shop <b>bold<b>.duckdb   DuckDB database"), "\(controller.header.stringValue)")
        #expect(controller.header.stringValue.contains("2 schemas") && controller.header.stringValue.contains("3 tables") && controller.header.stringValue.hasSuffix("1 view"))
        #expect(controller.details.stringValue == "1 index · 1 sequence: order_ids · 1 macro: vat · 1 type: status")
        // Two schemas: a line for each, and their entries.
        #expect(controller.list.numberOfRows == 6)
        #expect(controller.tableView(controller.list, isGroupRow: 0) && !controller.tableView(controller.list, shouldSelectRow: 0))
        #expect(controller.selected == 1 && controller.list.selectedRow == 2)
        #expect(controller.entryTitle.stringValue.hasPrefix("orders   table · about "))
        #expect(controller.columnsTable.numberOfRows == 5)
        #expect(controller.facts.stringValue.hasPrefix("Index: orders_customer (customer_id) · "))
        #expect(controller.rowsController.table.numberOfColumns == 4 && controller.rowsController.table.numberOfRows == 100)
        #expect(controller.rowsController.footer.stringValue == "the first 100 rows · 1 generated column is not computed")
        #expect(controller.message.isHidden && controller.entryMessage.isHidden && controller.definitionController.view.isHidden)
        // Another table is read when it is chosen.
        controller.list.selectRowIndexes([1], byExtendingSelection: false)
        wait(for: controller)
        #expect(controller.selected == 0 && controller.entryTitle.stringValue.hasPrefix("customers   table"))
        #expect(controller.columnsTable.numberOfRows == 4 && controller.rowsController.table.numberOfRows == 100)
        // A view shows its statement.
        controller.choose(2)
        wait(for: controller)
        #expect(controller.entryTitle.stringValue == "big_spenders   view · its statement, which is not run")
        #expect(!controller.definitionController.view.isHidden && controller.rowsController.view.isHidden && controller.columnsTable.numberOfRows == 0)
        #expect(controller.definitionController.textView.string.contains("CREATE VIEW big_spenders"))
        #expect(!controller.definitionController.textView.isEditable)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let png = try #require(controller.png(size: NSSize(width: 520, height: 360), appearance: appearance))
            let image = try #require(NSBitmapImageRep(data: png))
            #expect(image.pixelsWide >= 520 && image.pixelsHigh >= 360 && image.pixelsWide <= 1_040)
        }
    }

    @Test func aSQLiteFileAnEmptyOneAndOneThatCannotBeRead() throws {
        _ = NSApplication.shared
        let files = try Databases()
        let controller = DatabasePreviewViewController()
        controller.scratchRoot = files.scratch
        controller.readsInline = true
        let lite = try files.sqlite("library.sqlite", SQLiteFilePreviewTests.library)
        controller.show(files.read(lite), file: lite)
        #expect(controller.header.stringValue.hasPrefix("library.sqlite   SQLite database · page size "))
        #expect(controller.details.stringValue == "1 index · 1 trigger: books_ai")
        #expect(controller.entryTitle.stringValue == "books   table · 3 rows · 7 columns")
        #expect(controller.rowsController.footer.stringValue == "3 rows · 1 generated column is not computed")
        // No schemas: no lines for them.
        #expect(controller.list.numberOfRows == controller.shown?.summary.entries.count)
        let virtual = try #require(controller.shown?.summary.entries.firstIndex { $0.kind == .virtualTable })
        controller.choose(virtual)
        wait(for: controller)
        #expect(controller.entryTitle.stringValue == "search   virtual table · its statement; it is not read")
        #expect(controller.definitionController.textView.string.contains("fts5"))
        #expect(controller.png(size: NSSize(width: 900, height: 560), appearance: .darkAqua) != nil)

        let empty = try files.duckdb("empty.duckdb", ["CHECKPOINT"])
        controller.show(files.read(empty), file: empty)
        #expect(controller.list.numberOfRows == 0 && controller.selected == nil)
        #expect(!controller.entryMessage.isHidden && controller.entryMessage.stringValue == "This database has no tables and no views.")
        #expect(controller.header.stringValue.hasSuffix("0 tables · 0 views"))

        let noise = files.folder.appendingPathComponent("noise.db")
        try Data(repeating: 0x41, count: 5_000).write(to: noise)
        controller.show(files.read(noise), file: noise)
        #expect(!controller.message.isHidden && controller.message.stringValue.hasPrefix("This is not a DuckDB or SQLite database."))
        #expect(controller.shown == nil && controller.list.numberOfRows == 0 && controller.header.stringValue.isEmpty)
        #expect(controller.png(size: NSSize(width: 520, height: 360), appearance: .aqua) != nil)
    }
}
