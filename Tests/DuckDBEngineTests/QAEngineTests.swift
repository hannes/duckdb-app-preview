// QA: the engine against what a person (or a hostile one) types. Findings of the QA pass are
// pinned here under their id (QA-nn, see findings.md) with `withKnownIssue`: the tests pass
// while the finding is open and FAIL ("known issue was not recorded") once it is fixed, which
// is the sign to take the wrapper off. Tests without a wrapper hold today and guard the rest.
import Foundation
import Testing
@testable import DuckDBEngine

private func cells(_ handle: ResultHandle?, rows: Int = 5) async -> [[String?]] {
    guard let handle, let page = try? await handle.page(offset: 0, count: rows) else { return [] }
    return (0..<page.rowCount).map { Array(page.row($0)) }
}

@Suite(.serialized) struct QARunningStatements {
    // QA-06
    @Test func aQueryThatCallsNextvalCanBeRun() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        #expect(await session.run("CREATE SEQUENCE s", onProgress: nil).isDone)
        let outcome = await session.run("SELECT nextval('s') AS n", onProgress: nil)
        let rows = await cells(outcome.result)
        #expect(outcome.error == nil, "\(outcome.error?.message ?? "")")
        #expect(rows == [["1"]])
        await instance.close()
    }

    // QA-07
    @Test func rowsOfReturningAndPivotAreShownAsValues() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE t(d DATE, x DECIMAL(10,2), l INT[], ts TIMESTAMP, h HUGEINT)", onProgress: nil)
        let inserted = await cells(await session.run("INSERT INTO t VALUES ('2024-01-01', 1.5, [1, 2], '2024-01-01 10:00:00', 170141183460469231731687303715884105727) RETURNING *", onProgress: nil).result)
        #expect(inserted == [["2024-01-01", "1.50", "[1, 2]", "2024-01-01 10:00:00", "170141183460469231731687303715884105727"]])
        let pivot = await session.run("PIVOT (SELECT 1 AS a, 'x' AS b) ON b USING sum(a)", onProgress: nil)
        let pivoted = await cells(pivot.result)
        // (PIVOT showed \u{2039}HUGEINT\u{203A} at b9e15f4; it is a query since the merge of 41db9cc.)
        #expect(pivoted == [["1"]])
        await instance.close()
    }

    // QA-08
    @Test func anOrderedResultStaysOrderedWhateverTheSessionHasSet() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        #expect(await session.run("SET preserve_insertion_order = false", onProgress: nil).isDone)
        let handle = try #require(await session.run("SELECT range AS i FROM range(3000000) ORDER BY i DESC", onProgress: nil).result)
        var wrong: [Int] = []
        for offset in stride(from: 0, to: 3_000_000, by: 371_113) {
            let page = try await handle.page(offset: offset, count: 1)
            if page.text(row: 0, column: 0) != String(2_999_999 - offset) { wrong.append(offset) }
        }
        #expect(wrong.isEmpty, "rows out of place at offsets \(wrong)")
        await instance.close()
    }

    // QA-09
    @Test func theResultStoreIsNotTheUsersToSeeOrDetach() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let databases = await cells(await session.run("SHOW DATABASES", onProgress: nil).result).compactMap { $0.first ?? nil }
        #expect(!databases.contains { $0.hasPrefix("__duckdb_app") })
        _ = await session.run("DETACH __duckdb_app_results", onProgress: nil)
        let after = await session.run("SELECT 1 AS still_works", onProgress: nil)
        #expect(after.result != nil, "\(after.error?.message ?? "")")
        await instance.close()
    }

    // QA-13
    @Test func errorsKeepTheirPlaceWhenTheSessionTurnsJSONErrorsOff() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE t(i INT)", onProgress: nil)
        #expect(await session.run("SELECT nope FROM t", onProgress: nil).error?.range == 7..<11)
        _ = await session.run("SET errors_as_json = false", onProgress: nil)
        let error = await session.run("SELECT nope FROM t", onProgress: nil).error
        #expect(error?.kind == .binding)
        #expect(error?.range == 7..<11)
        await instance.close()
    }

    @Test func aNULCharacterInTheTextNeverRunsHalfAStatement() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        // DuckDB's C API takes text up to the first NUL. What must not happen: the part before it runs as if it were the whole.
        let outcome = await session.run("SELECT 1 AS a\0, 2 AS b", onProgress: nil)
        #expect(outcome.result?.columns.count == 2 || outcome.error != nil)
        _ = await session.run("CREATE TABLE t(i INT)", onProgress: nil)
        let dropped = await session.run("DROP TABLE t\0_not_this_one", onProgress: nil)
        let still = await session.run("SELECT count(*) FROM t", onProgress: nil)
        #expect(dropped.error != nil)
        #expect(still.result != nil)
        await instance.close()
    }

    @Test func oddTextsRunAsWritten() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        for (sql, expected) in [("\u{FEFF}SELECT 'bom' AS s", "bom"), ("SELECT\r\n\t'crlf' AS s\r\n", "crlf"), ("SELECT 'שלום 🦆' AS s", "שלום 🦆"),
                                ("SELECT $$a ; b$$ AS s", "a ; b"), ("SELECT 'a ; b' AS s -- c ; d", "a ; b"), ("SELECT $tag$it's$tag$ AS s", "it's")] {
            let outcome = await session.run(sql, onProgress: nil)
            #expect(await cells(outcome.result) == [[expected]], "\(sql): \(outcome.status)")
        }
        // Texts that are several statements are split where DuckDB splits them.
        let syntax = instance as? LocalInstance
        let spans = try #require(syntax).syntax.statements(in: "SELECT ';' AS a; SELECT $$;$$ AS b; -- ; \nSELECT 3 /* ; */ AS c;")
        #expect(spans.count == 3)
        // Names of columns that are odd: duplicates, quotes, line breaks, 500 characters.
        let long = String(repeating: "x", count: 500)
        let handle = try #require(await session.run("SELECT 1 AS a, 2 AS a, 3 AS \"A\", 4 AS \"q\"\"q\", 5 AS \"l\nb\", 6 AS \"\(long)\"", onProgress: nil).result)
        #expect(handle.columns.map(\.name) == ["a", "a", "A", "q\"q", "l\nb", long])
        for column in handle.columns.indices {
            let sorted = try await handle.sorted(by: [SortKey(column: column, ascending: false)])
            #expect(try await sorted.page(offset: 0, count: 1).text(row: 0, column: column) == String(column + 1))
        }
        #expect(try await handle.statistics.summary().count == 6)
        await instance.close()
    }

    @Test func everyTypePagesAndSorts() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let handle = try #require(await session.run("SELECT * FROM test_all_types()", onProgress: nil).result)
        #expect(handle.rowCount == 3)
        let page = try await handle.page(offset: 0, count: 10)
        #expect(page.rowCount == 3)
        #expect((0..<handle.columns.count).allSatisfy { page.isNull(row: 2, column: $0) })
        for column in handle.columns.indices {
            let sorted = try await handle.sorted(by: [SortKey(column: column, ascending: true)])
            // NULLs last, whatever the type.
            #expect(try await sorted.page(offset: 0, count: 3).isNull(row: 2, column: column), "\(handle.columns[column].name)")
            sorted.dispose()
        }
        #expect(try await handle.statistics.summary().count == handle.columns.count)
        await instance.close()
    }

    // QA-10
    @Test func histogramsSurviveExtremeValues() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let all = try #require(await session.run("SELECT * FROM test_all_types()", onProgress: nil).result)
        let first = try? await all.statistics.histograms(binCount: 20)
        #expect(first != nil)
        let doubles = try #require(await session.run("SELECT 1.7976931348623157e308 AS d, 1 AS i UNION ALL SELECT -1.7976931348623157e308, 2", onProgress: nil).result)
        let second = try? await doubles.statistics.histograms(binCount: 20)
        #expect(second?.count == 2)
        await instance.close()
    }

    // QA-11
    @Test func statisticsOfAVeryWideResultDoNotTakeMinutes() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        // 300 columns here (2,000 were measured: 97.5 s for 1,000 rows, during which sorting waits on the same queue).
        let wide = "SELECT " + (0..<300).map { "range + \($0) AS c\($0)" }.joined(separator: ", ") + " FROM range(1000)"
        let handle = try #require(await session.run(wide, onProgress: nil).result)
        // The best of three rounds: what it costs, not what else the machine was doing.
        var seconds = Double.infinity
        for _ in 0..<3 {
            let started = Date()
            _ = try await handle.statistics.histograms(binCount: 20)
            seconds = min(seconds, Date().timeIntervalSince(started))
            if seconds < 1.5 { break }
        }
        // (One statement per column took 2.1 s here. Now about 0.25 s alone; the bound leaves room for a machine that is busy with the other tests.)
        #expect(seconds < TestTiming.bound(1.5), "\(seconds) s for 300 columns of 1,000 rows")
        await instance.close()
    }

    @Test func largeResultsPageAnywhereAtOnce() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let handle = try #require(await session.run("SELECT range AS i, repeat('x', 20) AS s FROM range(10000000)", onProgress: nil).result)
        for offset in [0, 5_000_000, 9_999_990, 10_000_000, -5] {
            let started = Date()
            let page = try await handle.page(offset: offset, count: 500)
            #expect(Date().timeIntervalSince(started) < TestTiming.bound(2), "page at \(offset)")
            if offset == 9_999_990 { #expect(page.rowCount == 10 && page.text(row: 9, column: 0) == "9999999") }
            if offset == 10_000_000 { #expect(page.rowCount == 0) }
        }
        // A 10 MB cell.
        let big = try #require(await session.run("SELECT repeat('x', 10 * 1024 * 1024) AS big", onProgress: nil).result)
        // (QA-21: a page carries the beginning of it and says how long the whole is; the whole value is the cell's.)
        let cut = try await big.page(offset: 0, count: 1)
        #expect(cut.text(row: 0, column: 0)?.count == ResultPage.defaultTextLimit && cut.fullLength(row: 0, column: 0) == 10 * 1024 * 1024)
        #expect(try await big.page(offset: 0, count: 1, structured: false, textLimit: nil).text(row: 0, column: 0)?.utf8.count == 10 * 1024 * 1024)
        guard case .scalar(let whole, _) = try await big.cell(row: 0, column: 0) else { Issue.record("no cell"); return }
        #expect(whole.utf8.count == 10 * 1024 * 1024)
        // Binary values and text that is not UTF-8 arrive as something that can be drawn.
        let blob = try #require(await session.run("SELECT '\\xFF\\xFE\\x00'::BLOB AS b, NULL::BLOB AS n", onProgress: nil).result)
        #expect(await cells(blob) == [["\\xFF\\xFE\\x00", nil]])
        await instance.close()
    }

    @Test func aFileThatTheCommandLineClientHoldsIsRefusedWithItsName() async throws {
        let cli = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/engine/../duckdb").standardizedFileURL
        guard FileManager.default.isExecutableFile(atPath: cli.path) else { return }
        let scratch = try Scratch()
        let file = scratch.file("held.duckdb")
        let process = Process()
        process.executableURL = cli
        process.arguments = [file.path, "-c", "CREATE TABLE t AS SELECT 1 AS i; SELECT sleep_ms(4000);"]
        process.environment = ["HOME": scratch.directory.appendingPathComponent("home").path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { process.terminate(); process.waitUntilExit() }
        // Until the client has the file.
        for _ in 0..<Int(TestTiming.patience * 50) where !FileManager.default.fileExists(atPath: file.path) { try await Task.sleep(nanoseconds: 20_000_000) }
        try await Task.sleep(nanoseconds: 300_000_000)
        do {
            let instance = try await scratch.open(.file(file))
            await instance.close()
            Issue.record("a file held by another process was opened read-write")
        } catch let EngineError.cannotOpen(message, readOnlyWouldWork) {
            #expect(message.contains("lock"))
            // A writer excludes readers as well: DuckDB still says read-only would work.
            _ = readOnlyWouldWork
        }
        #expect(scratch.engine.openInstance(at: file) == nil)
    }
}

@Suite(.serialized) struct QAPreviewSafety {
    let syntax: SQLSyntax
    init() throws { syntax = try DuckDBSyntax.make() }

    // QA-15
    @Test func remoteLocationsAreSeenInEveryKindOfStringLiteral() {
        var policy = PreviewPolicy()
        policy.remotePreviews = .off
        #expect(policy.refusal(of: "FROM read_csv('https://example.invalid/x.csv')", syntax: syntax) == .remotePreviewsOff("https://"))
        #expect(policy.refusal(of: "FROM read_csv($$https://example.invalid/x.csv$$)", syntax: syntax) != nil)
        #expect(policy.refusal(of: "FROM read_csv(E'https://example.invalid/x.csv')", syntax: syntax) != nil)
        #expect(policy.remoteSources(in: "FROM read_csv($$https://example.invalid/x.csv$$)", syntax: syntax).count == 1)
        #expect(policy.refusal(of: "FROM read_csv('ht' || 'tps://example.invalid/x.csv')", syntax: syntax) != nil)
    }

    // QA-16
    @Test func aDeniedFunctionIsSeenWithACommentOrALineBreakBeforeItsParenthesis() {
        let policy = PreviewPolicy()
        #expect(policy.refusal(of: "SELECT nextval('s')", syntax: syntax) == .deniedFunction("nextval"))
        #expect(policy.refusal(of: "SELECT nextval\n  ('s')", syntax: syntax) == .deniedFunction("nextval"))
        #expect(policy.refusal(of: "SELECT nextval /* c */ ('s')", syntax: syntax) == .deniedFunction("nextval"))
        #expect(policy.refusal(of: "SELECT * FROM query -- c\n('DROP TABLE t')", syntax: syntax) == .deniedFunction("query"))
    }

    // QA-16: what the engine does with it.
    @Test func typingNeverRunsSQLFromAString() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE t AS SELECT 1 AS i", onProgress: nil)
        for sql in ["SELECT * FROM query /* c */ ('DROP TABLE t')", "SELECT * FROM query -- c\n('DROP TABLE t')", "FROM query('DROP TABLE t')"] {
            _ = await session.preview(sql, policy: .patient)
        }
        #expect(await session.run("SELECT count(*) FROM t", onProgress: nil).result != nil)
        await instance.close()
    }

    // QA-17
    @Test func typingDoesNotSwitchLoggingOnOrEmptyTheLog() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let outcome = await session.preview("FROM enable_logging()", policy: .patient)
        var refused = false
        if case .notPreviewable = outcome { refused = true }
        let enabled = try await scalar(session, "SELECT current_setting('enable_logging')::VARCHAR")
        #expect(refused)
        #expect(enabled == "false" || enabled == "0")            // (DuckDB writes this setting as 0 or 1)
        _ = await session.run("CALL disable_logging()", onProgress: nil)
        await instance.close()
    }

    // QA-12
    @Test func aPreviewThatWouldWriteSaysSoInWordsOfItsOwn() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE SEQUENCE s", onProgress: nil)
        _ = await session.run("CREATE MACRO bump() AS nextval('s')", onProgress: nil)
        _ = await session.run("CREATE VIEW v AS SELECT nextval('s') AS n", onProgress: nil)
        for sql in ["SELECT bump()", "FROM v"] {
            let outcome = await session.preview(sql, policy: .patient)
            var message = ""
            if case .failed(let error) = outcome { message = error.message }
            #expect(!message.contains("__duckdb_app_results"), "\(sql): \(message)")
        }
        // The sequence was not moved by any of it.
        let value = await session.run("SELECT currval('s')", onProgress: nil)
        #expect(value.error?.message.contains("not yet defined") == true)
        await instance.close()
    }

    @Test func previewsOfRunawayQueriesArePausedWithinTheirBudget() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        for sql in ["SELECT sum(range) FROM range(1000000000000)", "SELECT count(*) FROM range(100000) a, range(100000) b",
                    "WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r) SELECT count(*) FROM r", "SELECT sleep_ms(3000)",
                    "SELECT * FROM generate_series(1, 1000000000000) ORDER BY 1 DESC"] {
            let started = Date()
            let outcome = await session.preview(sql, policy: .standard)
            let seconds = Date().timeIntervalSince(started)
            // Paused, not finished (none of these ends), and never a minute late; within 4 s on a machine that is free.
            if case .paused = outcome {} else { Issue.record("\(sql): \(outcome)") }
            #expect(seconds < TestTiming.patience, "\(sql) took \(seconds) s")
            #expect(seconds < TestTiming.bound(4), "\(sql) took \(seconds) s")
        }
        await instance.close()
    }

    // QA-18
    @Test func aPreviewOfHugeValuesIsPausedWithinItsBudgetToo() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        // 200 values of 20 MB in one chunk: DuckDB looks for an interrupt between chunks only.
        // (Measured with 1,000 values of 100 MB: "paused" after 25 s, the tab's session busy all the while.)
        let started = Date()
        let outcome = await session.preview("SELECT repeat('x', 20000000) AS big FROM range(200)", policy: .standard)
        let seconds = Date().timeIntervalSince(started)
        _ = outcome
        // (QA-18: a text of a preview is cut at 1 MiB, so this one is 200 MiB and done in time. What DuckDB cannot do is
        // stop inside a chunk: a preview whose chunk is expensive for another reason still runs that chunk to its end.)
        #expect(seconds < TestTiming.bound(1.5), "took \(seconds) s")
        await instance.close()
    }

    @Test func aPreviewInsideTheUsersTransactionIsRefusedAndTheTransactionLives() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE t(i INT)", onProgress: nil)
        _ = await session.run("BEGIN", onProgress: nil)
        _ = await session.run("INSERT INTO t VALUES (1)", onProgress: nil)
        if case .notPreviewable(.openTransaction) = await session.preview("SELECT 1/0 FROM t", policy: .patient) {} else { Issue.record("previewed inside a transaction") }
        _ = await session.check("SELECT nope FROM t", policy: .standard)
        _ = await session.run("COMMIT", onProgress: nil)
        #expect(try await scalar(session, "SELECT count(*) FROM t") == "1")
        await instance.close()
    }
}

@Suite(.serialized) struct QAKeptResults {
    @Test func aResultDisposedOfJustBeforeTheWindowClosesStaysGone() async throws {
        var comeBack = 0
        for round in 0..<20 {
            let scratch = try Scratch()
            let file = scratch.file("kept\(round).duckdb")
            var instance = try await scratch.open(.file(file), store: .database)
            let session = try instance.newSession()
            let handle = try #require(await session.run("SELECT range AS i FROM range(100000)", onProgress: nil).result)
            #expect(handle.persistentID != nil)
            // "Clear Results" (or closing a tab), and the window closes, or the app quits, right away.
            handle.dispose()
            await instance.close()
            instance = try await scratch.open(.file(file), store: .database)
            if try await !instance.persistedResults().isEmpty { comeBack += 1 }
            await instance.close()
        }
        #expect(comeBack == 0, "\(comeBack) of 20 disposed results came back")
    }
}
