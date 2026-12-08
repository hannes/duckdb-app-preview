// The persistent result store: results that outlive their instance.
import Foundation
import Testing
@testable import DuckDBEngine
import DuckDBEngineMock

extension Scratch {
    func open(_ location: DatabaseLocation = .memory, store: ResultStoreKey?) async throws -> Instance {
        var options = options()
        options.resultStoreKey = store
        return try await engine.open(location, options: options)
    }
    var storeFiles: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: engine.configuration.resultStoreDirectory.path)) ?? []).filter { $0.hasSuffix(".duckdb") }.sorted()
    }
}

@Suite struct KeptResults {
    @Test func surviveClosingAndReopening() async throws {
        let scratch = try Scratch()
        let file = scratch.file("data.duckdb")
        var instance = try await scratch.open(.file(file), store: .database)
        #expect(instance.resultStoreState == .persistent)
        var session = try instance.newSession()
        _ = await session.run("CREATE TABLE t AS SELECT i, 'n' || i AS name FROM range(1000) r(i)", onProgress: nil)
        #expect(try await instance.persistedResults().isEmpty)
        let fingerprint = try #require(instance.sourceFingerprint)

        let first = try #require(await session.run("SELECT i AS a, -i AS a, name FROM t ORDER BY i DESC", onProgress: nil).result)
        let firstID = try #require(first.persistentID)
        let second = try #require(await session.run("SELECT count(*) AS n FROM t", onProgress: nil).result)
        // Not kept: a preview, a sorted view, a result in memory, rows of a statement that is not a query.
        guard case .result(let preview) = await session.preview("SELECT * FROM t", policy: .patient) else { Issue.record("no preview"); return }
        #expect(preview.persistentID == nil)
        #expect(try await first.sorted(by: [SortKey(column: 0)]).persistentID == nil)
        _ = await session.run("BEGIN", onProgress: nil)
        #expect(await session.run("SELECT 1", onProgress: nil).result?.persistentID == nil)
        _ = await session.run("COMMIT", onProgress: nil)
        #expect(await session.run("EXPLAIN SELECT 1", onProgress: nil).result?.persistentID == nil)

        var kept = try await instance.persistedResults()
        #expect(kept.map(\.id) == [firstID, try #require(second.persistentID)])
        try await instance.setClientInfo("{\"tab\": 3, \"title\": \"ünïcödé 🦆 'quoted'\"}", forResult: firstID)
        await #expect(throws: EngineError.self) { try await instance.setClientInfo("x", forResult: UUID()) }
        second.dispose()                                  // out of the store for good
        // Let go of, not disposed of: stays.
        await instance.close()
        #expect(scratch.storeFiles.count == 1)            // the store is still there

        instance = try await scratch.open(.file(file), store: .database)
        #expect(instance.resultStoreState == .persistent)
        kept = try await instance.persistedResults()
        #expect(kept.count == 1)
        let again = try #require(kept.first)
        #expect(again.id == firstID)
        #expect(again.statement == "SELECT i AS a, -i AS a, name FROM t ORDER BY i DESC")
        #expect(again.rowCount == 1000 && again.isComplete)
        #expect(again.elapsed >= 0 && abs(again.createdAt.timeIntervalSinceNow) < 600)
        #expect(again.clientInfo == "{\"tab\": 3, \"title\": \"ünïcödé 🦆 'quoted'\"}")
        #expect(again.sourceFingerprint == fingerprint)
        #expect(again.approximateByteSize > 0 && again.handle.approximateByteSize == again.approximateByteSize)
        // The handle is a result like any other: the statement's own column names, pages, sorting, statistics.
        let handle = again.handle
        #expect(handle.persistentID == firstID)
        #expect(handle.columns.map(\.name) == ["a", "a", "name"])
        #expect(handle.columns.map(\.typeName) == ["BIGINT", "BIGINT", "VARCHAR"])
        #expect(Array(try await handle.page(offset: 0, count: 1).row(0)) == ["999", "-999", "n999"])
        #expect(try await handle.sorted(by: [SortKey(column: 1, ascending: false)]).page(offset: 0, count: 1).text(row: 0, column: 0) == "0")
        #expect(try await handle.statistics.summary().map(\.rowCount) == [1000, 1000, 1000])
        // The database has been written to since: the mark differs.
        session = try instance.newSession()
        _ = await session.run("INSERT INTO t SELECT i, 'x' FROM range(200000) r(i)", onProgress: nil)
        _ = await session.run("CHECKPOINT", onProgress: nil)
        #expect(instance.sourceFingerprint != again.sourceFingerprint)
        // Asking twice gives handles on the same rows; disposing of one removes the result.
        let twice = try await instance.persistedResults()
        twice[0].handle.dispose()
        var left = 1
        for _ in 0..<100 where left != 0 {
            try await Task.sleep(nanoseconds: 20_000_000)
            left = try await instance.persistedResults().count
        }
        #expect(left == 0)
        #expect(try await handle.page(offset: 0, count: 1).rowCount == 1)       // the other handle still holds the rows
        await instance.close()

        instance = try await scratch.open(.file(file), store: .database)
        #expect(try await instance.persistedResults().isEmpty)
        await instance.close()
    }

    @Test func storesAreSeparateByKeyAndNothingIsKeptWithoutOne() async throws {
        let scratch = try Scratch()
        let one = try await scratch.open(store: .named("window-1"))
        let two = try await scratch.open(store: .named("window-2"))
        let none = try await scratch.open(store: nil)
        let memoryWithDatabaseKey = try await scratch.open(store: .database)      // a database in memory has no file to belong to
        #expect(one.resultStoreState == .persistent && two.resultStoreState == .persistent)
        #expect(none.resultStoreState == .ephemeral && memoryWithDatabaseKey.resultStoreState == .ephemeral)
        for (instance, text) in [(one, "one"), (two, "two"), (none, "none"), (memoryWithDatabaseKey, "memory")] {
            let result = await (try instance.newSession()).run("SELECT '\(text)' AS who", onProgress: nil).result
            #expect((result?.persistentID != nil) == (instance.resultStoreState == .persistent))
        }
        // The same name twice in one process: the second window gets a store of its own for now.
        let clash = try await scratch.open(store: .named("window-1"))
        guard case .fallback = clash.resultStoreState else { Issue.record("two instances share a store"); return }
        #expect(await (try clash.newSession()).run("SELECT 1", onProgress: nil).result?.persistentID == nil)
        for instance in [one, two, none, memoryWithDatabaseKey, clash] { await instance.close() }
        #expect(scratch.storeFiles.count == 2)             // the two named ones; the others went with their instances

        let again = try await scratch.open(store: .named("window-2"))
        let kept = try await again.persistedResults()
        #expect(kept.count == 1)
        #expect(try await kept[0].handle.page(offset: 0, count: 1).text(row: 0, column: 0) == "two")
        #expect(kept[0].sourceFingerprint == nil)
        await again.close()
    }

    @Test func aStoreThatCannotBeReadIsStartedEmptyAndTheWindowOpens() async throws {
        let scratch = try Scratch()
        var instance = try await scratch.open(store: .named("damaged"))
        _ = await (try instance.newSession()).run("SELECT 1", onProgress: nil)
        await instance.close()
        let store = scratch.engine.configuration.resultStoreDirectory.appendingPathComponent(try #require(scratch.storeFiles.first))
        // Not a database any more (as a file of a DuckDB this engine cannot read would be).
        try Data("this is not a DuckDB database, but it is long enough for a header to be looked for in it ......................".utf8).write(to: store)
        try? FileManager.default.removeItem(atPath: store.path + ".wal")
        instance = try await scratch.open(store: .named("damaged"))
        #expect(instance.resultStoreState == .persistent)
        #expect(try await instance.persistedResults().isEmpty)
        let result = try #require(await (try instance.newSession()).run("SELECT 2 AS two", onProgress: nil).result)
        #expect(result.persistentID != nil)
        await instance.close()
        instance = try await scratch.open(store: .named("damaged"))
        #expect(try await instance.persistedResults().count == 1)
        await instance.close()
    }

    @Test func whatWasNotKeptIsTidiedAwayAtTheNextOpening() async throws {
        let scratch = try Scratch()
        var instance = try await scratch.open(store: .named("tidy"))
        let session = try instance.newSession()
        let kept = try #require(await session.run("SELECT * FROM range(1000)", onProgress: nil).result)
        _ = await session.preview("SELECT * FROM range(10)", policy: .patient)
        _ = try await kept.sorted(by: [SortKey(column: 0, ascending: false)])
        // A table as a run would leave it that did not live to write its row.
        try await (instance as! LocalInstance).storeMeta.perform { _ = try $0.execute("CREATE TABLE __duckdb_app_results.main.r_orphan AS SELECT 1 AS x") }
        #expect(try await storeTables(instance) >= 2)
        await instance.close()
        instance = try await scratch.open(store: .named("tidy"))
        #expect(try await storeTables(instance) == 1)             // the kept one
        #expect(try await instance.persistedResults().count == 1)
        await instance.close()
    }

    /// A database on a volume that is not there now (a disk that is not plugged in) has not been deleted.
    @Test func theStoreOfADatabaseWhoseFolderIsNotThereIsKept() async throws {
        let scratch = try Scratch()
        let volume = scratch.file("volume")
        try FileManager.default.createDirectory(at: volume, withIntermediateDirectories: true)
        let instance = try await scratch.open(.file(volume.appendingPathComponent("travels.duckdb")), store: .database)
        _ = await (try instance.newSession()).run("SELECT 1", onProgress: nil)
        await instance.close()
        #expect(scratch.storeFiles.count == 1)
        let away = scratch.file("volume-away")
        try FileManager.default.moveItem(at: volume, to: away)
        #expect(await scratch.engine.removeResultStores(unusedForDays: 30) == 0)
        #expect(scratch.storeFiles.count == 1)
        // The folder is there and the file is not: it was deleted, and its store goes.
        try FileManager.default.moveItem(at: away, to: volume)
        try FileManager.default.removeItem(at: volume.appendingPathComponent("travels.duckdb"))
        #expect(await scratch.engine.removeResultStores(unusedForDays: 30) == 1)
    }

    @Test func sizesAndCleaningUp() async throws {
        let scratch = try Scratch()
        let file = scratch.file("short-lived.duckdb")
        let withFile = try await scratch.open(.file(file), store: .database)
        _ = await (try withFile.newSession()).run("SELECT i, md5(i::VARCHAR) FROM range(300000) t(i)", onProgress: nil)
        let named = try await scratch.open(store: .named("old"))
        _ = await (try named.newSession()).run("SELECT 1", onProgress: nil)
        let open = try await scratch.open(store: .named("in-use"))
        #expect(await scratch.engine.resultStoresByteSize() > 5_000_000)
        await withFile.close()
        await named.close()
        #expect(scratch.storeFiles.count == 3)
        // Nothing is old, every database exists: nothing to remove.
        #expect(await scratch.engine.removeResultStores(unusedForDays: 30) == 0)
        // The database file is deleted: its store goes. A store last opened 40 days ago goes. One in use stays.
        try FileManager.default.removeItem(at: file)
        let directory = scratch.engine.configuration.resultStoreDirectory
        let old = ResultStoreFiles.file(for: "name:old", in: directory)
        let sidecar = try JSONSerialization.jsonObject(with: Data(contentsOf: ResultStoreFiles.sidecar(of: old))) as? [String: Any]
        var aged = try #require(sidecar)
        aged["lastOpened"] = ISO8601DateFormatter().string(from: Date(timeIntervalSinceNow: -40 * 86_400))
        try JSONSerialization.data(withJSONObject: aged).write(to: ResultStoreFiles.sidecar(of: old))
        // What a process that is gone left behind.
        let stale = directory.appendingPathComponent("results-999999-\(UUID().uuidString).duckdb")
        try Data("x".utf8).write(to: stale)
        #expect(await scratch.engine.removeResultStores(unusedForDays: 30) == 3)
        #expect(scratch.storeFiles == [ResultStoreFiles.file(for: "name:in-use", in: directory).lastPathComponent])
        // "Clear all" leaves only what is in use.
        let another = try await scratch.open(store: .named("another"))
        await another.close()
        #expect(await scratch.engine.removeResultStores(unusedForDays: nil) == 1)
        #expect(scratch.storeFiles.count == 1)
        #expect(open.resultStoreState == .persistent)
        await open.close()
    }

    /// The app's executable beside the test bundle (built by `swift build`), for the tests that need a second process.
    static var helper: URL? {
        // .../Products/Debug/DuckDBEngineTests.xctest/Contents/MacOS/DuckDBEngineTests is among the arguments of the test process.
        for argument in ProcessInfo.processInfo.arguments {
            guard let range = argument.range(of: ".xctest") else { continue }
            let bundle = URL(fileURLWithPath: String(argument[..<range.upperBound]))
            let candidate = bundle.deletingLastPathComponent().appendingPathComponent("DuckDB")
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    @Test(.enabled(if: KeptResults.helper != nil)) func aProcessKilledWhileWritingLeavesAUsableStoreAndAHeldStoreIsLeftAlone() async throws {
        let scratch = try Scratch()
        let directory = scratch.engine.configuration.resultStoreDirectory
        let process = Process()
        process.executableURL = try #require(KeptResults.helper)
        process.arguments = ["--engine-check", "--write-results", directory.path, "crash"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        var text = ""
        while !text.contains("kept 3"), process.isRunning {
            let data = output.fileHandleForReading.availableData
            if data.isEmpty { break }
            text += String(decoding: data, as: UTF8.self)
        }
        #expect(text.contains("store: persistent"), "\(text)")

        // While the other process holds the store, this one works with a store of its own.
        let beside = try await scratch.open(store: .named("crash"))
        guard case .fallback = beside.resultStoreState else { Issue.record("a store held by another process was opened: \(beside.resultStoreState)"); return }
        #expect(await (try beside.newSession()).run("SELECT 1", onProgress: nil).result != nil)
        await beside.close()

        // Killed in the middle of the next result.
        kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()

        let instance = try await scratch.open(store: .named("crash"))
        #expect(instance.resultStoreState == .persistent)
        let kept = try await instance.persistedResults()
        #expect(kept.count >= 3)
        for (index, result) in kept.enumerated() {
            // Each one is complete: all its rows, and its own number in every row.
            #expect(result.rowCount == 400_000)
            let page = try await result.handle.page(offset: 399_999, count: 1)
            #expect(page.text(row: 0, column: 0) == String(index) && page.text(row: 0, column: 1) == "399999")
        }
        // And the store goes on working.
        #expect(await (try instance.newSession()).run("SELECT 1", onProgress: nil).result?.persistentID != nil)
        await instance.close()
    }
}

@Suite struct TheMockKeepsResultsToo {
    @Test func acrossEnginesInOneProcess() async throws {
        let key = ResultStoreKey.named("mock-\(UUID().uuidString)")
        var engine = MockEngine()
        var instance = try await engine.open(.memory, options: InstanceOptions(resultStoreKey: key))
        #expect(instance.resultStoreState == .persistent)
        let session = try instance.newSession()
        let first = try #require(await session.run("SELECT * FROM customers", onProgress: nil).result)
        let second = try #require(await session.run("SELECT * FROM orders", onProgress: nil).result)
        let id = try #require(first.persistentID)
        try await instance.setClientInfo("pinned", forResult: id)
        second.dispose()
        await instance.close()
        engine = MockEngine()
        instance = try await engine.open(.memory, options: InstanceOptions(resultStoreKey: key))
        let kept = try await instance.persistedResults()
        #expect(kept.map(\.id) == [id])
        #expect(kept[0].clientInfo == "pinned" && kept[0].statement == "SELECT * FROM customers" && kept[0].rowCount == 5_000)
        #expect(try await kept[0].handle.page(offset: 0, count: 1).rowCount == 1)
        #expect(await engine.resultStoresByteSize() > 0)
        let plain = try await engine.open(.memory, options: InstanceOptions())
        #expect(plain.resultStoreState == .ephemeral)
        #expect(await (try plain.newSession()).run("SELECT 1", onProgress: nil).result?.persistentID == nil)
    }
}
