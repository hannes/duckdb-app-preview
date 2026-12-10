// What the user interface can still hold after an instance is closed or gone must fail gently;
// previews keep to their budget and do not queue up.
import Foundation
import Testing
@testable import DuckDBEngine
import DuckDBEngineMock

@Suite struct AfterTheInstanceIsGone {
    /// Everything a window can hold, used after `close()`.
    static func afterClose(_ engine: Engine, options: InstanceOptions) async throws {
        let instance = try await engine.open(.memory, options: options)
        let session = try instance.newSession()
        let outcome = await session.run("SELECT 1 AS a, 'x' AS b", onProgress: nil)
        let result = try #require(outcome.result)
        let sorted = try await result.sorted(by: [SortKey(column: 0)])
        let statistics = result.statistics
        let catalog = instance.catalog, completion = instance.completion, extensions = instance.extensions
        let changes = instance.extensionChanges()
        await instance.close()
        // None of these may trap; each ends in an error, an empty answer or a refusal.
        #expect(await completion.suggestions(for: "SEL", cursor: 3, limit: 5).isEmpty)
        _ = try? await catalog.snapshot()
        _ = try? await catalog.attach(URL(fileURLWithPath: "/nonexistent/x.duckdb"), as: "x", readOnly: true)
        _ = try? await catalog.detach("x")
        _ = try? await extensions.list()
        _ = try? await extensions.load("tpch")
        _ = try? await extensions.update("tpch")
        extensions.cancel()
        await #expect(throws: EngineError.self) { _ = try await result.page(offset: 0, count: 1) }
        _ = try? await sorted.page(offset: 0, count: 1)
        _ = try? await result.sorted(by: [SortKey(column: 0)])
        _ = try? await statistics.summary()
        _ = try? await statistics.histograms(binCount: 5)
        _ = try? await statistics.topValues(limit: 5)
        statistics.cancel()
        result.dispose()
        _ = result.approximateByteSize
        guard case .failed = await session.run("SELECT 1", onProgress: nil).status else { Issue.record("a closed session ran a statement"); return }
        _ = await session.preview("SELECT 1", policy: .patient)
        _ = await session.check("SELECT 1", policy: .standard)
        _ = await session.lastProfile()
        _ = session.pipelineProgress()
        session.interrupt()
        session.close()
        for await _ in changes {}                         // the stream has ended
        _ = try? await instance.persistedResults()
        _ = await instance.remoteCacheStatistics()
        await instance.clearRemoteCache()
        _ = instance.resultStoreByteSize
        #expect(throws: EngineError.self) { _ = try instance.newSession() }
        await instance.close()                            // again does no harm
    }

    /// The parts of an instance that do not keep it alive, used after the instance is gone
    /// (this is what crashed: a suggestion request that outlived its window).
    static func afterRelease(_ engine: Engine, options: InstanceOptions) async throws {
        var instance: Instance? = try await engine.open(.memory, options: options)
        let catalog = instance!.catalog, completion = instance!.completion, extensions = instance!.extensions
        weak var gone: AnyObject? = instance as AnyObject?
        instance = nil
        #expect(gone == nil)
        #expect(await completion.suggestions(for: "SELECT c", cursor: 8, limit: 5).isEmpty)
        await #expect(throws: (any Error).self) { _ = try await catalog.snapshot() }
        _ = try? await catalog.attach(URL(fileURLWithPath: "/nonexistent/x.duckdb"), as: "x", readOnly: true)
        _ = try? await catalog.detach("x")
        _ = try? await extensions.list()
        _ = try? await extensions.install("tpch_not_really")
        extensions.cancel()
    }

    @Test func theRealEngineFailsGentlyAfterClose() async throws {
        let scratch = try Scratch()
        try await AfterTheInstanceIsGone.afterClose(scratch.engine, options: scratch.options())
    }
    @Test func theRealEngineFailsGentlyAfterTheInstanceWasLetGoOf() async throws {
        let scratch = try Scratch()
        try await AfterTheInstanceIsGone.afterRelease(scratch.engine, options: scratch.options())
    }
    @Test func theMockFailsGentlyAfterClose() async throws {
        try await AfterTheInstanceIsGone.afterClose(MockEngine(), options: InstanceOptions())
    }
    @Test func theMockFailsGentlyAfterTheInstanceWasLetGoOf() async throws {
        // (The mock's catalog and extensions hold their own data and go on answering; its suggestions need the instance.)
        let engine = MockEngine()
        var instance: Instance? = try await engine.open(.memory, options: InstanceOptions())
        let completion = instance!.completion
        instance = nil
        #expect(await completion.suggestions(for: "SELECT c", cursor: 8, limit: 5).isEmpty)
    }
}

@Suite struct SyntaxErrorsHaveAPlace {
    @Test func withoutASession() throws {
        let syntax = try DuckDBSyntax.make()
        let cases: [(String, String)] = [
            ("SELECT * FRM customers", "customers"),
            ("SELECT 'ü🦆', FROM t WHERE (a >", ">"),
            ("-- ünïcödé 🦆\nSELECT a b c FROM t", "c"),
            ("SELECT 1;\nSELECT 'ü' FRM t", "t"),
            ("SELECT * FROM t WHERE", "WHERE"),
            ("INSERT INTO VALUES (1)", "1"),
        ]
        for (text, expected) in cases {
            let error = try #require(syntax.syntaxError(in: text), "\(text) parsed")
            #expect(error.kind == .syntax)
            #expect(substring(text, error.range) == expected, "\(text): \(String(describing: error.range)) \(error.message)")
            #expect(!error.message.contains("{\""), "\(error.message)")
        }
        #expect(syntax.syntaxError(in: "SELECT 'ü🦆' AS x") == nil)
        #expect(syntax.kind(of: "SELECT 1") == .select)
    }
}

@Suite struct PreviewsKeepTime {
    @Test func aPreviewOverItsBudgetIsPausedCloseToTheBudget() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        // A cross product: single steps of it take long, which a check between steps would not notice in time.
        var worst = 0.0, best = Double.infinity
        for _ in 0..<3 {
            let started = Date()
            let outcome = await session.preview("SELECT count(*) FROM range(100000000) a, range(100) b", policy: PreviewPolicy(timeBudget: 0.4))
            guard case .paused(let elapsed) = outcome else {
                Issue.record("not paused: \(outcome)"); return
            }
            worst = max(worst, Date().timeIntervalSince(started))
            best = min(best, Date().timeIntervalSince(started))
            #expect(elapsed >= 0.4)
        }
        print("preview budget 0.4 s: paused after at most \(String(format: "%.3f", worst)) s")
        // Measured on a quiet machine: 0.43 s for a budget of 0.4 s (it was 0.65 s when the
        // budget was only looked at between steps). The bound here is wide: this Mac is shared.
        // Paused and not finished, every time, and never a minute late. "Close to the budget"
        // is said of the best of the three rounds: what the engine does when it gets the
        // processor, whatever else the machine was doing in the other rounds.
        #expect(worst < TestTiming.patience, "paused only after \(worst) s")
        #expect(best < TestTiming.bound(2), "paused after \(best) s at best")
        #expect(try await scalar(session, "SELECT 1") == "1")
        await instance.close()
    }

    @Test func ofThreeQuickPreviewsOnlyTheLastOneRuns() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        // A statement without an end and a budget of two minutes: a preview that came back
        // within one did so because it was interrupted, cancelled or done, not because its
        // time was up.
        let slow = TestTiming.endless
        let policy = PreviewPolicy(timeBudget: 2 * TestTiming.patience)
        // Three keystrokes: each interrupts what is there and asks anew, without waiting for answers.
        session.interrupt()
        async let first = session.preview(slow + " -- 1", policy: policy)
        for _ in 0..<Int(TestTiming.patience * 50) where !session.isBusy { try await Task.sleep(nanoseconds: 20_000_000) }
        try await Task.sleep(nanoseconds: 100_000_000)          // the first one is running
        async let second = session.preview(slow + " -- 2", policy: policy)       // waits behind the first
        try await Task.sleep(nanoseconds: 50_000_000)
        let started = Date()
        session.interrupt()                                     // ends the first, cancels the second where it waits
        async let third = session.preview("SELECT 3 AS three", policy: policy)
        guard case .interrupted = await first else { Issue.record("the first preview was not interrupted"); return }
        guard case .interrupted = await second else { Issue.record("the second preview ran"); return }
        guard case .result(let handle) = await third else { Issue.record("the third preview did not run"); return }
        #expect(try await handle.page(offset: 0, count: 1).text(row: 0, column: 0) == "3")
        #expect(Date().timeIntervalSince(started) < TestTiming.patience)           // the second did not run (it would for two minutes)
        // A run that waits behind a preview is not cancelled by an interrupt: the preview gives way to it.
        async let running = session.preview(slow, policy: policy)
        for _ in 0..<Int(TestTiming.patience * 50) where !session.isBusy { try await Task.sleep(nanoseconds: 20_000_000) }
        try await Task.sleep(nanoseconds: 100_000_000)
        async let queuedRun = session.run("SELECT 7 AS seven", onProgress: nil)
        try await Task.sleep(nanoseconds: 50_000_000)
        session.interrupt()
        _ = await running
        #expect(await queuedRun.result != nil)
        await instance.close()
    }

    @Test func theMockCancelsWaitingPreviewsToo() async throws {
        let engine = MockEngine()
        engine.slowSeconds = 30
        let instance = try await engine.open(.memory, options: InstanceOptions())
        let session = try instance.newSession()
        let policy = PreviewPolicy(timeBudget: 30)
        async let first = session.preview("SELECT * FROM events -- slow 1", policy: policy)
        try await Task.sleep(nanoseconds: 150_000_000)
        async let second = session.preview("SELECT * FROM events -- slow 2", policy: policy)
        try await Task.sleep(nanoseconds: 50_000_000)
        session.interrupt()
        guard case .interrupted = await first, case .interrupted = await second else { Issue.record("the mock ran a stale preview"); return }
        guard case .result = await session.preview("SELECT * FROM customers", policy: policy) else { Issue.record("no preview"); return }
    }
}

@Suite struct AStatementThatGoesDeep {
    /// DuckDB binds and plans some statements as deep as they are wide; the threads of a queue have little stack.
    @Test func someHundredDistinctCountsAreCheckedPreviewedAndRun() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let count = 400
        let sql = "SELECT " + (0..<count).map { "count(DISTINCT range + \($0)) AS n\($0)" }.joined(separator: ", ") + " FROM range(10)"
        _ = await session.check(sql, policy: .standard)
        _ = await session.preview(sql, policy: .patient)
        let result = try #require(await session.run(sql, onProgress: nil).result)
        #expect(result.columns.count == count)
        let page = try await result.page(offset: 0, count: 1)
        #expect(page.text(row: 0, column: 0) == "10" && page.text(row: 0, column: count - 1) == "10")
        await instance.close()
    }
}
