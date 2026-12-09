// Runs that cannot change anything (Session.run with RunOptions.readOnly), and looking at
// directories and files without reading them: what a language model explores with.
import Foundation
import Testing
@testable import DuckDBEngine

@Suite struct RunsThatChangeNothing {
    /// A database with a table, a sequence, a macro and a view that move the sequence, a
    /// temporary table and a second database attached.
    private func prepared(_ scratch: Scratch) async throws -> (Instance, LocalSession) {
        let instance = try await scratch.open()
        let session = try #require(try instance.newSession() as? LocalSession)
        for sql in ["CREATE TABLE t(a INTEGER)", "INSERT INTO t VALUES (1), (2)", "CREATE SEQUENCE s", "CREATE TEMP TABLE tt AS SELECT 42 AS x",
                    "CREATE MACRO bump() AS nextval('s')", "CREATE VIEW v AS SELECT nextval('s') AS n", "CREATE VIEW plain AS SELECT a + 1 AS b FROM t",
                    "ATTACH ':memory:' AS other", "CREATE TABLE other.o(a INTEGER)", "INSERT INTO other.o VALUES (7)", "SET VARIABLE q = 5"] {
            let outcome = await session.run(sql, onProgress: nil)
            #expect(outcome.error == nil, "\(sql): \(outcome.error?.description ?? "")")
        }
        return (instance, session)
    }

    private func text(_ session: Session, _ sql: String) async throws -> String? { try await scalar(session, sql) }

    /// Everything a statement could have changed, as one text.
    private func state(_ session: LocalSession) async throws -> String {
        let parts = ["SELECT count(*) FROM t", "SELECT count(*) FROM tt", "SELECT count(*) FROM other.o",
                     "SELECT string_agg(database_name, ',' ORDER BY database_name) FROM duckdb_databases() WHERE NOT internal",
                     "SELECT string_agg(table_name, ',' ORDER BY table_name) FROM duckdb_tables()",
                     "SELECT md5(string_agg(name || '=' || value, ';' ORDER BY name)) FROM duckdb_settings()",
                     "SELECT current_database() || '.' || current_schema()", "SELECT getvariable('q')",
                     "SELECT count(*) FROM duckdb_secrets()", "SELECT count(*) FROM duckdb_prepared_statements()",
                     "SELECT last_value FROM duckdb_sequences()"]
        var values: [String] = []
        for sql in parts { values.append(try await text(session, sql) ?? "NULL") }
        return values.joined(separator: " | ") + " | transaction \(session.isInTransaction) | revision \(session.stateRevision)"
    }

    @Test func duckDBItselfRefusesWritesToTheDatabase() async throws {
        let scratch = try Scratch()
        let (instance, session) = try await prepared(scratch)
        // Without the engine's look at the text: what the read-only transaction stops by itself.
        session.readOnlyChecksText = false
        let before = try await state(session)
        for sql in ["INSERT INTO t VALUES (3)", "UPDATE t SET a = 5", "DELETE FROM t", "CREATE TABLE u(a INTEGER)", "DROP TABLE t", "ALTER TABLE t ADD COLUMN b INTEGER",
                    "CREATE VIEW w AS SELECT 1", "INSERT INTO other.o VALUES (3)", "DROP TABLE other.o", "SELECT nextval('s')", "SELECT bump()", "SELECT * FROM v",
                    "SELECT a, (SELECT nextval('s')) FROM t", "WITH x AS (INSERT INTO t VALUES (9) RETURNING a) SELECT * FROM x",
                    "WITH x AS (DELETE FROM other.o RETURNING a) SELECT count(*) FROM x"] {
            let outcome = await session.run(sql, options: .readOnly, onProgress: nil)
            let error = try #require(outcome.error, "\(sql) ran")
            #expect(error.isReadOnlyRefusal && error.type == "TransactionContext" && error.message.contains("read-only mode"), "\(sql): \(error)")
            #expect(!outcome.catalogMayHaveChanged)
        }
        // What it lets through to temporary tables is gone with the rollback.
        _ = await session.run("WITH x AS (INSERT INTO tt VALUES (3) RETURNING x) SELECT * FROM x", options: .readOnly, onProgress: nil)
        _ = await session.run("CREATE TEMP TABLE more AS SELECT 1", options: .readOnly, onProgress: nil)
        #expect(try await state(session) == before)
        // What it does not stop, which is why the engine looks at the statement first: files.
        let leaked = scratch.file("leak.csv")
        let copy = await session.run("COPY (SELECT 1 AS a) TO \(sqlLiteral(leaked.path))", options: .readOnly, onProgress: nil)
        #expect(copy.error == nil && FileManager.default.fileExists(atPath: leaked.path), "DuckDB now refuses COPY TO in a read-only transaction: the list in ARCHITECTURE.md can shrink")
        await instance.close()
    }

    @Test func theEngineRefusesWhatDuckDBWouldLetThrough() async throws {
        let scratch = try Scratch()
        let (instance, session) = try await prepared(scratch)
        let before = try await state(session)
        let out = scratch.file("out").path
        try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        let statements = [
            // Files.
            "COPY t TO '\(out)/t.csv'", "COPY (SELECT 1) TO '\(out)/q.parquet'", "EXPORT DATABASE '\(out)/export'", "EXPLAIN ANALYZE COPY (SELECT 1) TO '\(out)/e.csv'",
            // The session and the instance.
            "ATTACH '\(out)/new.duckdb' AS n", "ATTACH ':memory:' AS m", "DETACH other", "USE other", "SET threads = 2", "SET GLOBAL memory_limit = '1GB'",
            "RESET threads", "SET VARIABLE q = 6", "PREPARE p AS SELECT 1", "PRAGMA enable_profiling", "PRAGMA threads = 2", "CALL enable_logging()",
            "CHECKPOINT", "VACUUM", "ANALYZE", "BEGIN", "COMMIT", "CREATE SECRET sx (TYPE http, BEARER_TOKEN 'x')", "CREATE TEMP TABLE more AS SELECT 1",
            // Extensions.
            "INSTALL spatial", "LOAD json", "UPDATE EXTENSIONS",
            // Writes, said plainly and hidden.
            "INSERT INTO t VALUES (3)", "UPDATE t SET a = 5", "DELETE FROM t", "DROP TABLE t", "CREATE TABLE u(a INTEGER)", "ALTER TABLE t ADD COLUMN b INTEGER",
            "INSERT INTO tt VALUES (1)", "EXPLAIN ANALYZE INSERT INTO t VALUES (3)", "EXPLAIN (ANALYZE, FORMAT JSON) DELETE FROM t",
            "WITH x AS (INSERT INTO tt VALUES (3) RETURNING x) SELECT * FROM x", "WITH x AS MATERIALIZED ( /* c */ DELETE FROM t RETURNING a) SELECT * FROM x",
            // Functions with effects, in a query.
            "SELECT nextval('s')", "SELECT a, (SELECT nextval('s')) FROM t", "SELECT bump()", "SELECT * FROM v", "WITH x AS (SELECT * FROM v) SELECT count(*) FROM x",
            "SELECT setseed(0.5)", "SELECT * FROM enable_logging()", "FROM truncate_duckdb_logs()", "SELECT * FROM query('DROP TABLE t')", "SELECT getenv('HOME')",
            "EXPLAIN ANALYZE SELECT nextval('s')", "SELECT * FROM some_function_nobody_knows(1)",
            // A PIVOT that has to find its columns first is several statements to DuckDB, one of which creates a type.
            "PIVOT t ON a USING count(*)",
        ]
        for sql in statements {
            let outcome = await session.run(sql, options: .readOnly, onProgress: nil)
            let error = try #require(outcome.error, "\(sql) ran")
            #expect(error.isReadOnlyRefusal && error.type == "Read-only" && error.range != nil, "\(sql): \(error)")
            #expect(!outcome.catalogMayHaveChanged)
        }
        #expect(try await state(session) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: out).isEmpty)
        // The same statements are fine in a run that may write.
        #expect(await session.run("COPY t TO '\(out)/t.csv'", onProgress: nil).error == nil)
        #expect(await session.run("SELECT nextval('s')", options: .standard, onProgress: nil).result != nil)
        await instance.close()
    }

    @Test func queriesRunAsAlways() async throws {
        let scratch = try Scratch()
        let (instance, session) = try await prepared(scratch)
        let home = scratch.directory.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("data"), withIntermediateDirectories: true)
        try "id,name\n1,one\n2,two\n3,three\n".write(to: home.appendingPathComponent("data/a.csv"), atomically: true, encoding: .utf8)
        try "id,name\n4,four\n".write(to: home.appendingPathComponent("data/b.csv"), atomically: true, encoding: .utf8)
        let csv = home.appendingPathComponent("data/a.csv").path
        let before = try await state(session)
        // The statement, and the number of rows it gives.
        let statements: [(String, Int?)] = [
            ("SELECT * FROM t", 2), ("FROM t SELECT a WHERE a > 1", 1), ("SELECT * FROM plain", 2), ("SELECT * FROM tt", 1), ("SELECT * FROM other.o", 1),
            ("WITH x AS (SELECT a FROM t) SELECT sum(a) FROM x", 1), ("VALUES (1), (2), (3)", 3), ("TABLE t", 2), ("SELECT getvariable('q')", 1),
            ("SELECT * FROM '\(csv)'", 3), ("SELECT * FROM read_csv('\(csv)', header = true)", 3), ("SELECT * FROM read_csv('~/data/*.csv')", 4),
            ("SELECT * FROM glob('~/data/*')", 2), ("SELECT * FROM glob('\(home.path)/**')", nil), ("SELECT * FROM sniff_csv('\(csv)')", 1),
            ("SELECT content FROM read_text('\(csv)')", 1), ("SELECT filename, size, last_modified FROM read_blob('~/data/*')", 2),
            ("DESCRIBE t", 1), ("DESCRIBE SELECT * FROM '\(csv)'", 2), ("SUMMARIZE t", 1), ("SUMMARIZE SELECT * FROM '\(csv)'", 2), ("SHOW TABLES", nil), ("SHOW ALL TABLES", nil),
            ("SHOW DATABASES", nil), ("PRAGMA table_info('t')", 1), ("PRAGMA database_size", nil), ("PRAGMA show_tables", nil), ("PRAGMA version", 1), ("PRAGMA database_list", nil),
            ("SELECT * FROM duckdb_tables()", nil), ("SELECT * FROM pragma_table_info('t')", 1), ("SELECT name FROM duckdb_settings() WHERE name = 'threads'", 1),
            ("SELECT random() < 2, uuid() IS NOT NULL", 1), ("PIVOT t ON a IN (1, 2) USING count(*)", 1), ("SELECT * FROM range(5000)", 5000),
            ("SELECT update FROM (SELECT 1 AS update)", 1), ("SELECT 'INSERT INTO t' AS text, '(delete' AS more", 1),
        ]
        for (sql, rows) in statements {
            let outcome = await session.run(sql, options: .readOnly, onProgress: nil)
            let handle = try #require(outcome.result, "\(sql): \(outcome.error?.description ?? "no rows")")
            #expect((rows.map { handle.rowCount == $0 } ?? (handle.rowCount >= 1)) && handle.isComplete, "\(sql): \(handle.rowCount) rows")
            #expect(!outcome.catalogMayHaveChanged)
            handle.dispose()
        }
        // A plan, with and without running the query.
        for sql in ["EXPLAIN SELECT * FROM t", "EXPLAIN ANALYZE SELECT count(*) FROM t", "EXPLAIN (FORMAT JSON) SELECT * FROM plain"] {
            let outcome = await session.run(sql, options: .readOnly, onProgress: nil)
            #expect(outcome.result != nil, "\(sql): \(outcome.error?.description ?? "no rows")")
        }
        // A result is a result: paged, sorted, with the statement's profile.
        let outcome = await session.runReadOnly("SELECT i, i % 7 AS k FROM range(100000) r(i)")
        let handle = try #require(outcome.result)
        #expect(handle.rowCount == 100_000 && handle.profile != nil)
        #expect(try await handle.page(offset: 99_999, count: 1).text(row: 0, column: 0) == "99999")
        let sorted = try await handle.sorted(by: [SortKey(column: 1, ascending: false), SortKey(column: 0, ascending: true)])
        let first = try await sorted.page(offset: 0, count: 1)
        #expect(first.text(row: 0, column: 0) == "6" && first.text(row: 0, column: 1) == "6")
        #expect(try await state(session) == before)
        await instance.close()
    }

    /// A table function with an alias that names its columns, however it is written, is the table function it is.
    @Test func anAliasWithAColumnListIsNoCall() async throws {
        let scratch = try Scratch()
        let (instance, session) = try await prepared(scratch)
        for sql in ["SELECT sum(i) FROM range(5) t(i)", "SELECT sum(i) FROM range(5) AS t(i)", "SELECT sum(i) FROM range(5)t(i)", "select sum(i) from range(5) T (i)",
                    "SELECT sum(i) FROM range(5) \"t\"(i)", "SELECT sum(t.i + u.j) FROM range(5) t(i) JOIN range(5) u(j) ON i = j", "SELECT sum(i) FROM (SELECT * FROM range(5)) t(i)",
                    "SELECT sum(i) FROM generate_series(1, 4) AS t(i), range(2) u(j)", "SELECT sum(i) FROM range(5) t(i) WHERE i IN (SELECT j FROM range(3) u(j))",
                    "WITH c(i) AS (SELECT * FROM range(5) t(i)) SELECT sum(i) FROM c", "SELECT sum(i) FROM unnest([1, 2, 3]) t(i)", "SELECT sum(i) FROM range(5) t(i), LATERAL (SELECT i + 1) u(k)",
                    "FROM range(5) t(i) SELECT sum(i)", "SELECT sum(i) FROM t x(i)", "SELECT sum(i) FROM (VALUES (1), (2)) w(i)"] {
            let outcome = await session.run(sql, options: .readOnly, onProgress: nil)
            #expect(outcome.error == nil, "\(sql): \(outcome.error?.description ?? "")")
            guard case .result = await session.preview(sql, policy: .patient) else { Issue.record("no preview of \(sql)"); continue }
        }
        await instance.close()
    }

    @Test func aResultOfAReadOnlyRunIsKeptLikeAnyOther() async throws {
        let scratch = try Scratch()
        var options = scratch.options()
        options.resultStoreKey = .named("read-only")
        let instance = try await scratch.engine.open(.memory, options: options)
        let session = try instance.newSession()
        let outcome = await session.runReadOnly("SELECT 42 AS answer")
        let handle = try #require(outcome.result)
        let kept = try await instance.persistedResults()
        #expect(handle.persistentID != nil && kept.count == 1 && kept.first?.statement == "SELECT 42 AS answer")
        await instance.close()
    }

    @Test func theSessionIsAsItWasAfterSuccessFailureAndInterrupt() async throws {
        let scratch = try Scratch()
        let (instance, session) = try await prepared(scratch)
        let before = try await state(session)
        // A failure while running, and failures before: DuckDB's own errors, not refusals.
        for (sql, kind) in [("SELECT 'x'::INTEGER", SQLError.Kind.execution), ("SELECT a FROM t WHERE a = (SELECT 'no'::INTEGER FROM range(3))", .execution),
                            ("SELECT nope FROM t", .binding), ("SELECT * FROM missing", .catalog), ("SELEC 1", .syntax), ("SELECT * FROM '\(scratch.file("gone.csv").path)'", .io)] {
            let outcome = await session.run(sql, options: .readOnly, onProgress: nil)
            let error = try #require(outcome.error, "\(sql) ran")
            #expect(error.kind == kind && !error.isReadOnlyRefusal, "\(sql): \(error.kind) \(error)")
        }
        #expect(try await state(session) == before)
        // An interrupt, with progress on the way.
        final class Seen: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func add() { lock.withLock { count += 1 } }
            var reports: Int { lock.withLock { count } }
        }
        let seen = Seen()
        async let running = session.run("SELECT max(md5(i::VARCHAR)) FROM range(2000000000) t(i)", options: .readOnly, onProgress: { _ in seen.add() })
        var waited = 0.0
        while seen.reports < 3, waited < 20 {
            try await Task.sleep(nanoseconds: 50_000_000)
            waited += 0.05
        }
        let asked = Date()
        session.interrupt()
        let outcome = await running
        #expect(outcome.isInterrupted && seen.reports >= 3)
        #expect(Date().timeIntervalSince(asked) < TestTiming.bound(2))
        #expect(try await state(session) == before)
        // No transaction was left open: one can be begun, and a write goes through.
        #expect(await session.run("BEGIN", onProgress: nil).isDone)
        #expect(await session.run("INSERT INTO t VALUES (3)", onProgress: nil).changed == 1)
        // Inside the user's transaction a read-only run is refused, and the transaction lives.
        let inside = await session.runReadOnly("SELECT * FROM t")
        #expect(inside.error?.isReadOnlyRefusal == true && session.isInTransaction)
        #expect(await session.run("COMMIT", onProgress: nil).isDone)
        #expect(try await text(session, "SELECT count(*) FROM t") == "3")
        // More than one statement is not run, and nothing of an empty text.
        #expect(await session.runReadOnly("SELECT 1; DROP TABLE t").error != nil)
        #expect(await session.runReadOnly("  -- nothing").error != nil)
        #expect(try await text(session, "SELECT count(*) FROM t") == "3")
        await instance.close()
    }

    @Test func aWholeFileIsOnlyReadUpToACap() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let directory = scratch.file("texts")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(repeating: 0x61, count: 3 << 20).write(to: directory.appendingPathComponent("large.txt"))
        try "small".write(to: directory.appendingPathComponent("small.txt"), atomically: true, encoding: .utf8)
        let large = directory.appendingPathComponent("large.txt").path, small = directory.appendingPathComponent("small.txt").path
        let capped = RunOptions(readOnly: true, maxTextFileBytes: 1 << 20)
        // Whatever reads the content: named, by a star, in a condition, through a subquery, with a location that is worked out.
        for sql in ["SELECT content FROM read_text('\(large)')", "SELECT * FROM read_text('\(directory.path)/*.txt')", "SELECT octet_length(content) FROM read_blob(['\(small)', '\(large)'])",
                    "SELECT left(content, 10) FROM read_text('\(large)')", "SELECT t.* FROM read_blob('\(directory.path)/*') t", "FROM read_text('\(large)')",
                    "SELECT filename FROM read_text('\(directory.path)/*.txt') WHERE content LIKE '%a%'", "SELECT count(*) FROM read_text('\(large)') WHERE length(content) > 3",
                    "SELECT octet_length(c) FROM (SELECT content AS c, size FROM read_blob('\(large)'))", "SELECT content FROM read_text('\(directory.path)' || '/large.txt')",
                    "SELECT \"content\" FROM read_text(\n  -- the big one\n  '\(large)')"] {
            let error = try #require(await session.run(sql, options: capped, onProgress: nil).error, "\(sql) ran")
            guard case .fileTooLargeToRead(let path, let size, let limit) = error.cause else { Issue.record("\(sql): \(error.cause) \(error)"); continue }
            #expect(path.hasSuffix("/texts/large.txt") && size == 3 << 20 && limit == 1 << 20, "\(sql): \(error.cause)")
            // It is a file that is too large, not a statement that would write.
            #expect(!error.isReadOnlyRefusal && error.subtype == nil && error.kind == .resources && error.type == "IO", "\(sql): \(error)")
            #expect(error.message.contains("large.txt") && error.message.contains("3.1 MB") && error.range != nil, "\(sql): \(error)")
        }
        // Whatever does not: small files, and names, sizes, times and counts of files of any
        // size, however the statement is written (a star in it is not the content).
        let statements: [(String, Int)] = [
            ("SELECT content FROM read_text('\(small)')", 1), ("SELECT filename, size, last_modified FROM read_blob('\(directory.path)/*')", 2),
            ("SELECT count(*) FROM read_blob('\(directory.path)/*')", 1), ("SELECT count(*) FROM read_text('\(directory.path)/*.txt')", 1),
            ("SELECT COUNT( * ) AS n, sum(size) FROM read_blob('\(large)')", 1), ("SELECT filename, size FROM read_blob('\(large)')", 1),
            ("SELECT filename, size * 2 AS twice FROM read_text('\(large)') WHERE size > 100", 1), ("SELECT * EXCLUDE (content) FROM read_text('\(directory.path)/*')", 2),
            ("SELECT t.* EXCLUDE (content) FROM read_blob('\(large)') t", 1), ("SELECT * FROM (SELECT filename, size FROM read_blob('\(directory.path)/*'))", 2),
            ("SELECT filename FROM (SELECT * FROM read_text('\(large)'))", 1), ("WITH files AS (FROM read_blob('\(directory.path)/*')) SELECT max(size), count(*) FROM files", 1),
            ("SELECT 'content' AS word, filename FROM read_blob('\(large)')", 1), ("SELECT filename, size FROM read_blob('\(directory.path)' || '/large.txt')", 1),
        ]
        for (sql, rows) in statements {
            let outcome = await session.run(sql, options: capped, onProgress: nil)
            #expect(outcome.result?.rowCount == rows, "\(sql): \(outcome.error?.description ?? "")")
        }
        // What a view or a macro reads is in its definition: the cap looks there too.
        for sql in ["CREATE VIEW big AS SELECT * FROM read_text('\(large)')", "CREATE VIEW little AS SELECT * FROM read_text('\(small)')", "CREATE VIEW through AS SELECT content AS c, size FROM big",
                    "CREATE MACRO slurp(p) AS TABLE SELECT * FROM read_text(p)", "SET VARIABLE f = '\(large)'"] {
            #expect(await session.run(sql, onProgress: nil).error == nil, "\(sql)")
        }
        for sql in ["SELECT content FROM big", "SELECT * FROM big", "SELECT c FROM through", "SELECT content FROM read_text(getvariable('f'))"] {
            let error = try #require(await session.run(sql, options: capped, onProgress: nil).error, "\(sql) ran")
            guard case .fileTooLargeToRead(let path, 3 << 20, 1 << 20) = error.cause else { Issue.record("\(sql): \(error.cause) \(error)"); continue }
            #expect(path.hasSuffix("/texts/large.txt") && !error.isReadOnlyRefusal)
        }
        // Content from a location whose files cannot be asked about beforehand (here the
        // parameter of a macro) is not read at all while a cap is in force, whatever the
        // files turn out to be: the model is told to write the location out.
        for sql in ["SELECT content FROM slurp('\(large)')", "SELECT * FROM slurp('\(small)')", "SELECT count(*) FROM slurp('\(small)') WHERE content LIKE 's%'"] {
            let error = try #require(await session.run(sql, options: capped, onProgress: nil).error, "\(sql) ran")
            #expect(error.cause == .fileSizeUnknown(location: "p") && !error.isReadOnlyRefusal && error.kind == .resources && error.type == "IO" && error.range != nil, "\(sql): \(error.cause) \(error)")
            #expect(error.modelFeedback.hasPrefix("IO Error: read_text() reads whole files into one value") && error.modelFeedback.contains("Give the location as a string or a pattern, such as read_text('dir/*.txt')")
                    && error.modelFeedback.contains("\n\nLINE 1: SELECT"), "\(error.modelFeedback)")
        }
        // The same without content, and the same without a cap, run.
        for (sql, options) in [("SELECT size FROM big", capped), ("SELECT size FROM through", capped), ("SELECT content FROM little", capped), ("SELECT filename, size FROM slurp('\(large)')", capped),
                               ("SELECT count(*) FROM slurp('\(large)')", capped), ("SELECT length(content) FROM slurp('\(large)')", RunOptions(readOnly: true, maxTextFileBytes: nil)),
                               ("SELECT length(content) FROM slurp('\(large)')", .standard), ("SELECT length(c) FROM through", RunOptions(readOnly: true, maxTextFileBytes: nil))] {
            let outcome = await session.run(sql, options: options, onProgress: nil)
            #expect(outcome.result?.rowCount == 1, "\(sql): \(outcome.error?.description ?? "")")
        }
        // A column of the query as the location is not something DuckDB 2.0.1 takes at all.
        #expect(await session.run("CREATE TABLE paths AS SELECT '\(small)' AS path", onProgress: nil).error == nil)
        let lateral = try #require(await session.run("SELECT content FROM paths, read_text(paths.path)", options: capped, onProgress: nil).error)
        #expect(lateral.type == "Binder" && lateral.message.contains("lateral join column parameters"), "DuckDB now reads files named by a column: \(lateral)")
        // A statement that is wrong says what is wrong with it; a pattern that matches nothing gives nothing.
        let wrong = try #require(await session.run("SELECT content, nope FROM read_text('\(large)')", options: capped, onProgress: nil).error)
        #expect(wrong.type == "Binder" && wrong.name == "nope")
        #expect(await session.run("SELECT content FROM read_text('\(directory.path)/gone/*.txt')", options: capped, onProgress: nil).result?.rowCount == 0)
        // What the decision rests on: DuckDB's plan says which columns a scan reads.
        let local = try #require(session as? LocalSession)
        _ = await local.enqueue("plan") { _ in
            #expect(local.wholeFileReading("SELECT count(*) FROM read_blob('\(large)')") == .none)
            #expect(local.wholeFileReading("SELECT size FROM read_text('\(large)')") == .none)
            #expect(local.wholeFileReading("SELECT size FROM slurp('\(large)')") == .none)
            #expect(local.wholeFileReading("SELECT * FROM read_text('\(large)')") == .content)
            #expect(local.wholeFileReading("SELECT c FROM through") == .content)
            #expect(local.wholeFileReading("SELECT a.size FROM read_text('\(small)') a JOIN read_blob('\(small)') b ON a.filename = b.filename AND octet_length(b.content) > 0") == .content)
            #expect(local.wholeFileReading("SELECT 1") == .unknown && local.wholeFileReading("SELEC") == .noPlan)
        }
        // The cap is 8 MiB unless said otherwise, and can be taken away; a run that may write has none.
        #expect(RunOptions.readOnly.maxTextFileBytes == 8 << 20)
        #expect(await session.runReadOnly("SELECT length(content) FROM read_text('\(large)')").result != nil)
        #expect(await session.run("SELECT length(content) FROM read_text('\(large)')", options: RunOptions(readOnly: true, maxTextFileBytes: nil), onProgress: nil).result != nil)
        #expect(await session.run("SELECT length(content) FROM read_text('\(large)')", options: RunOptions(maxTextFileBytes: 10), onProgress: nil).result != nil)
        await instance.close()
    }
}

@Suite struct LookingAtFilesWithoutReadingThem {
    @Test func aDirectoryIsListedWithSizesAndTimes() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let home = scratch.directory.appendingPathComponent("home")
        let data = home.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: data.appendingPathComponent("sub/deeper"), withIntermediateDirectories: true)
        try Data(count: 1234).write(to: data.appendingPathComponent("b.bin"))
        try "a,b\n1,2\n".write(to: data.appendingPathComponent("a.csv"), atomically: true, encoding: .utf8)
        try "x".write(to: data.appendingPathComponent(".hidden"), atomically: true, encoding: .utf8)
        try "x".write(to: data.appendingPathComponent("sub/inside.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: data.appendingPathComponent("link").path, withDestinationPath: data.appendingPathComponent("sub").path)
        try FileManager.default.createSymbolicLink(atPath: data.appendingPathComponent("nowhere").path, withDestinationPath: "/does/not/exist")

        // `~` is the home DuckDB has in this instance, in SQL and here alike.
        #expect(instance.expandingHome("~/data") == data.path && instance.expandingHome("~") == home.path)
        #expect(instance.expandingHome("/tmp/~x") == "/tmp/~x" && instance.expandingHome("relative/x") == "relative/x")
        let listing = try await instance.listDirectory("~/data")
        #expect(listing.path == data.path && listing.isComplete)
        #expect(listing.entries.map(\.name) == [".hidden", "a.csv", "b.bin", "link", "nowhere", "sub"])
        #expect(listing.entries.map(\.isDirectory) == [false, false, false, true, false, true])
        #expect(listing.entries.map(\.size)[0...2] == [1, 8, 1234] && listing.entries[5].size == 0)
        #expect(listing.entries[0].isHidden && !listing.entries[1].isHidden)
        #expect(listing.entries[1].path == data.appendingPathComponent("a.csv").path)
        #expect(listing.entries.allSatisfy { $0.modified.map { abs($0.timeIntervalSinceNow) < 120 } ?? false })
        // Not recursive, and what SQL sees of the same directory agrees.
        #expect(!listing.entries.contains { $0.name == "inside.txt" })
        let session = try instance.newSession()
        let files = try #require(await session.runReadOnly("SELECT filename, size FROM read_blob('~/data/[ab].*') ORDER BY filename").result)
        let page = try await files.page(offset: 0, count: 10)
        let seen = (0..<page.rowCount).map { "\(page.text(row: $0, column: 0) ?? "") \(page.text(row: $0, column: 1) ?? "")" }
        #expect(seen == [data.path + "/a.csv 8", data.path + "/b.bin 1234"], "\(seen)")

        // A limit, and a time that is spent at once.
        let some = try await instance.listDirectory(data.path, limit: 2, timeBudget: 1)
        #expect(some.entries.count == 2 && !some.isComplete)
        let none = try await instance.listDirectory(data.path, limit: 100, timeBudget: -1)
        #expect(none.entries.isEmpty && !none.isComplete)
        #expect(try await instance.listDirectory(data.appendingPathComponent("sub/deeper").path).entries.isEmpty)

        // What is not there, what is a file, what may not be read.
        func message(_ path: String) async -> String {
            do { _ = try await instance.listDirectory(path); return "listed" } catch let EngineError.sql(error) { return error.kind == .io ? error.message : "\(error.kind)" } catch { return "\(error)" }
        }
        #expect(await message("~/missing").hasPrefix("No directory found"))
        #expect(await message(data.appendingPathComponent("a.csv").path).contains("is a file"))
        let locked = data.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o000])
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        #expect(await message(locked.path).hasPrefix("Permission denied"))
        await instance.close()
    }

    @Test func aDirectoryOfManyFilesIsListedUpToTheLimit() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let many = scratch.file("many")
        try FileManager.default.createDirectory(at: many, withIntermediateDirectories: true)
        for index in 0..<3000 { FileManager.default.createFile(atPath: many.appendingPathComponent("f\(index).txt").path, contents: nil) }
        let started = Date()
        let listing = try await instance.listDirectory(many.path)
        #expect(listing.entries.count == 1000 && !listing.isComplete)
        // (Milliseconds on a quiet machine; the bound is for one where every core is taken.)
        #expect(Date().timeIntervalSince(started) < TestTiming.patience)
        let all = try await instance.listDirectory(many.path, limit: 5000, timeBudget: 5)
        #expect(all.entries.count == 3000 && all.isComplete && all.entries[1].name == "f1.txt" && all.entries[2].name == "f2.txt")
        await instance.close()
    }

    @Test func theHeadOfAFileIsReadAndNoMore() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let home = scratch.directory.appendingPathComponent("home")
        let lines = (1...50_000).map { "\($0),värde \($0)" }.joined(separator: "\n")
        try ("id,name\n" + lines).write(to: home.appendingPathComponent("big.csv"), atomically: true, encoding: .utf8)
        let size = ("id,name\n" + lines).utf8.count

        let head = try await instance.peek("~/big.csv", maxBytes: 100)
        #expect(head.path == home.appendingPathComponent("big.csv").path && head.byteSize == size && head.isText && !head.isComplete)
        #expect(head.text.hasPrefix("id,name\n1,värde 1\n") && (97...100).contains(head.bytesRead) && head.text.utf8.count == head.bytesRead)
        // A cut inside a character gives the characters before it: "id,name\n1,v" and half of "ä".
        let cut = try await instance.peek("~/big.csv", maxBytes: 12)
        #expect(cut.text == "id,name\n1,v" && cut.bytesRead == 11 && !cut.isComplete)
        // The default is 64 KiB; a small file is whole.
        #expect(try await instance.peek("~/big.csv").bytesRead > 65_000)
        try "a;b\n1;2\n".write(to: home.appendingPathComponent("small.csv"), atomically: true, encoding: .utf8)
        let whole = try await instance.peek("~/small.csv")
        #expect(whole.text == "a;b\n1;2\n" && whole.isComplete && whole.byteSize == 8)
        try Data().write(to: home.appendingPathComponent("empty"))
        #expect(try await instance.peek("~/empty") == FilePeek(path: home.appendingPathComponent("empty").path, text: "", byteSize: 0, bytesRead: 0, isComplete: true, isText: true))
        // Text that is not UTF-8 is read as Latin-1; a binary file is said to be one.
        try Data([0x63, 0x61, 0x66, 0xE9, 0x0A]).write(to: home.appendingPathComponent("latin.txt"))
        #expect(try await instance.peek("~/latin.txt").text == "café\n")
        try Data([0x50, 0x41, 0x52, 0x31, 0x00, 0x00, 0x01]).write(to: home.appendingPathComponent("x.parquet"))
        let binary = try await instance.peek("~/x.parquet")
        #expect(!binary.isText && binary.text.isEmpty && binary.byteSize == 7)

        func message(_ path: String) async -> String {
            do { _ = try await instance.peek(path); return "read" } catch let EngineError.sql(error) { return error.kind == .io ? error.message : "\(error.kind)" } catch { return "\(error)" }
        }
        #expect(await message("~/missing.csv").hasPrefix("No file found"))
        #expect(await message(home.path).contains("is a directory"))
        let locked = home.appendingPathComponent("locked.csv")
        FileManager.default.createFile(atPath: locked.path, contents: Data("x".utf8), attributes: [.posixPermissions: 0o000])
        #expect(await message(locked.path).hasPrefix("Permission denied"))
        await instance.close()
    }
}
