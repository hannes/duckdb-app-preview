// The mock engine keeps the contract's promises too: the user interface is built against it.
import Foundation
import Testing
import DuckDBEngine
import DuckDBEngineMock

@Suite struct TheMockEngine {
    @Test func aMillionRowsOfThirtyColumnsArePagedAndSorted() async throws {
        let engine = MockEngine()
        let instance = try await engine.open(.memory, options: InstanceOptions())
        let session = try instance.newSession()
        let outcome = await session.run("SELECT * FROM orders", onProgress: nil)
        let result = try #require(outcome.result)
        #expect(result.rowCount == 1_000_000)
        #expect(result.columns.count == 30)
        #expect(Set(result.columns.map(\.typeClass)) == Set(ColumnClass.allCases))
        let page = try await result.page(offset: 999_990, count: 500)
        #expect(page.rowCount == 10)
        #expect(page.text(row: 9, column: 0) == "1000000")
        #expect(page.isNull(row: 0, column: 12) || page.isNull(row: 1, column: 12))
        let backwards = try await result.sorted(by: [SortKey(column: 0, ascending: false)])
        #expect(try await backwards.page(offset: 0, count: 1).text(row: 0, column: 0) == "1000000")
        #expect(result.approximateByteSize == 1_000_000 * 30 * 28)
        #expect(backwards.approximateByteSize == 4_000_000)
        #expect(instance.resultStoreByteSize == result.approximateByteSize + backwards.approximateByteSize)
        result.dispose()
        #expect(instance.resultStoreByteSize == backwards.approximateByteSize)
        await #expect(throws: EngineError.self) { _ = try await result.page(offset: 0, count: 1) }
        #expect(try await backwards.page(offset: 1, count: 1).rowCount == 1)       // outlives the handle it came from
        #expect(await session.lastProfile()?.children.isEmpty == false)
    }

    @Test func aSlowStatementReportsProgressAndIsInterrupted() async throws {
        let engine = MockEngine()
        engine.slowSeconds = 600                       // the canned statement is in its first tenth for a minute
        engine.showsPipelineProgress = true            // the developer's switch; off, there is none (as in the real engine)
        let instance = try await engine.open(.memory, options: InstanceOptions())
        let session = try instance.newSession()
        final class Seen: @unchecked Sendable {
            private let lock = NSLock()
            private var fractions: [Double?] = []
            func add(_ value: Double?) { lock.withLock { fractions.append(value) } }
            var all: [Double?] { lock.withLock { fractions } }
        }
        let seen = Seen()
        async let running = session.run("SELECT * FROM events -- slow", onProgress: { seen.add($0.fraction) })
        // Until it is under way and has reported twice (0.1 s on a free machine).
        for _ in 0..<Int(TestTiming.patience * 50) where session.pipelineProgress() == nil || seen.all.count < 2 { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(session.isBusy)
        // The canned graph: two build pipelines, the probe that waits for both, a sort, the result.
        let pipelines = try #require(session.pipelineProgress())
        #expect(pipelines.map(\.index) == [0, 1, 2, 3, 4])
        #expect(pipelines.map(\.dependsOn) == [[], [], [0, 1], [2], [3]])
        #expect(pipelines[2].operators == ["SEQ_SCAN", "HASH_JOIN", "HASH_JOIN", "HASH_GROUP_BY"] && pipelines[2].operatorDetails.first == "events")
        #expect(pipelines[4].state == .waiting && pipelines[4].fraction == 0)
        #expect(pipelines.contains { $0.state == .running })
        #expect(pipelines[2].profilePaths == [[0, 0, 0, 0], [0, 0, 0], [0, 0], [0]])
        session.interrupt()
        guard case .interrupted = await running.status else { Issue.record("not interrupted"); return }
        #expect(seen.all.count >= 2)
        #expect(seen.all.allSatisfy { $0 != nil })
        #expect(session.pipelineProgress() == nil)
        guard case .paused = await session.preview("SELECT * FROM events", policy: PreviewPolicy(rowLimit: 10, timeBudget: 0.2)) else { Issue.record("not paused"); return }
    }

    @Test func errorsRefusalsAndTransactions() async throws {
        let engine = MockEngine()
        let instance = try await engine.open(.memory, options: InstanceOptions())
        let session = try instance.newSession()
        let text = "SELECT 1;\nSELECT * FROM nope"
        let statement = try #require(engine.syntax.statement(at: (text as NSString).length, in: text))
        guard case .failed(let error) = await session.run(statement.text, onProgress: nil).status else { Issue.record("no error"); return }
        #expect(error.range.map { (statement.text as NSString).substring(with: NSRange($0)) } == "nope")
        guard case .failed(let syntax) = await session.preview("SELECT * FRM customers", policy: .patient) else { Issue.record("no syntax error"); return }
        #expect(syntax.kind == .syntax)
        guard case .failed(let missing) = await session.run("SELECT spatial_fn(1)", onProgress: nil).status else { Issue.record("no error"); return }
        #expect(missing.missingExtension == "spatial")
        guard case .notPreviewable(.notAQuery(.drop)) = await session.preview("DROP TABLE customers", policy: .patient) else { Issue.record("DROP previewed"); return }
        guard case .result(let preview) = await session.preview("SELECT * FROM customers", policy: .patient) else { Issue.record("no preview"); return }
        #expect(preview.rowCount == 1000)
        #expect(!preview.isComplete)
        guard case .rowsChanged(42) = await session.run("DELETE FROM customers", onProgress: nil).status else { Issue.record("no count"); return }
        _ = await session.run("BEGIN", onProgress: nil)
        #expect(session.isInTransaction)
        guard case .notPreviewable(.openTransaction) = await session.preview("SELECT 1", policy: .patient) else { Issue.record("previewed in a transaction"); return }
        _ = await session.run("ROLLBACK", onProgress: nil)
        #expect(!session.isInTransaction)
    }

    @Test func readOnlyRunsAndALookAtFiles() async throws {
        let engine = MockEngine()
        let instance = try await engine.open(.memory, options: InstanceOptions())
        let session = try instance.newSession()
        #expect(await session.runReadOnly("SELECT * FROM customers").result != nil)
        for sql in ["DELETE FROM customers", "CREATE TABLE x(a INT)", "COPY customers TO 'x.csv'", "SELECT nextval('s')"] {
            let outcome = await session.run(sql, options: .readOnly, onProgress: nil)
            #expect(outcome.error?.isReadOnlyRefusal == true && !outcome.catalogMayHaveChanged, "\(sql)")
        }
        guard case .failed(let wrong) = await session.runReadOnly("SELECT * FROM nope").status else { Issue.record("no error"); return }
        #expect(wrong.kind == .catalog && !wrong.isReadOnlyRefusal)
        let huge = await session.runReadOnly("SELECT content FROM read_text('huge_file.txt')").error
        #expect(huge?.cause == .fileTooLargeToRead(path: "huge_file.txt", size: 50 << 20, limit: 8 << 20) && huge?.isReadOnlyRefusal == false)
        #expect(await session.runReadOnly("SELECT filename, size FROM read_blob('huge_file.txt')").result != nil)
        #expect(await session.runReadOnly("SELECT content FROM customers c, read_text(c.path)").error?.cause == .fileSizeUnknown(location: "path"))
        _ = await session.run("BEGIN", onProgress: nil)
        #expect(await session.runReadOnly("SELECT 1").error?.isReadOnlyRefusal == true && session.isInTransaction)
        _ = await session.run("ROLLBACK", onProgress: nil)

        let listing = try await instance.listDirectory("~/Documents")
        #expect(listing.path == "/Users/mock/Documents" && listing.isComplete && listing.entries.map(\.name) == ["archive", "events.parquet", "notes.txt", "sales.csv"])
        #expect(listing.entries[0].isDirectory && listing.entries[3].size == 1_204_551)
        #expect(try await instance.listDirectory("~/Documents", limit: 2, timeBudget: 1).isComplete == false)
        let head = try await instance.peek("~/Documents/sales.csv", maxBytes: 40)
        #expect(head.text.hasPrefix("id,customer,amount,day\n1,") && head.bytesRead == 40 && !head.isComplete && head.isText)
        #expect(try await instance.peek("~/Documents/events.parquet").isText == false)
        await #expect(throws: EngineError.self) { _ = try await instance.listDirectory("~/nope") }
        await #expect(throws: EngineError.self) { _ = try await instance.peek("~/nope.csv") }
    }

    @Test func catalogStatisticsSuggestionsAndExtensions() async throws {
        let engine = MockEngine()
        let instance = try await engine.open(.memory, options: InstanceOptions())
        let session = try instance.newSession()
        let before = try await instance.catalog.snapshot()
        #expect(before.databases[0].schemas.map(\.name) == ["analytics", "main", "sales"])
        let created = await session.run("CREATE TABLE fresh (id INTEGER)", onProgress: nil)
        #expect(created.catalogMayHaveChanged)
        #expect(try await instance.catalog.snapshot() != before)

        let result = try #require(await session.run("SELECT * FROM customers", onProgress: nil).result)
        let statistics = result.statistics
        #expect(statistics.basis == .allRows(5_000))
        let summary = try await statistics.summary()
        #expect(summary.count == result.columns.count)
        #expect(summary[4].nullCount > 0)
        #expect(try await statistics.histograms(binCount: 20).first?.bins.count == 20)
        #expect(try await statistics.topValues(limit: 5).contains { $0.column == 2 && $0.entries.count == 5 })

        let text = "SELECT cust"
        let suggestions = await instance.completion.suggestions(for: text, cursor: 11, limit: 20)
        #expect(suggestions.contains { $0.label == "customers" && $0.kind == .table && $0.replace == 7..<11 })
        #expect(suggestions.contains { $0.label == "customer_name" && $0.detail?.contains("VARCHAR") == true })

        // DuckDB installing an extension by itself is announced once, with the statement.
        let stream = instance.extensionChanges()
        _ = await session.preview("SELECT inet_fn(1)", policy: .patient)
        _ = await session.run("SELECT inet_fn(2)", onProgress: nil)
        var change: ExtensionChange?
        for await next in stream { change = next; break }
        #expect(change?.installed.map(\.name) == ["inet"] && change?.loaded.map(\.name) == ["inet"])
        #expect(change?.statement == "SELECT inet_fn(1)")

        let extensions = instance.extensions
        #expect(try await extensions.list().first { $0.name == "httpfs" }?.state == .builtIn)
        #expect(try await extensions.list().first { $0.name == "tpch" }?.state == .available)
        try await extensions.install("tpch")
        try await extensions.load("tpch")
        #expect(try await extensions.list().first { $0.name == "tpch" }?.state == .loaded)
        #expect(try await extensions.update("fts").updated)
        await instance.close()
        #expect(throws: EngineError.self) { _ = try instance.newSession() }
    }
}
