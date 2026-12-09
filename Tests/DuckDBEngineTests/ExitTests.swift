// Leaving the process, or shutting the engine down, while it works.
import Foundation
import Testing
@testable import DuckDBEngine

@Suite struct LeavingWhileTheEngineWorks {
    /// A process that calls exit() while sessions capture their state, run statements and
    /// the syntax is asked things on other threads (a quit, a relaunch for an update) ends
    /// with status 0. Before the engine brought itself to a halt at exit, 27 of 30 such
    /// processes ended with a segmentation fault. The helper runs under a name of its own
    /// and turns a crash into status 70, so that a failure here leaves no crash report.
    @Test(.enabled(if: KeptResults.helper != nil)) func exitIsSafe() throws {
        let scratch = try Scratch()
        let helper = scratch.file("duckdb-engine-exit-check")
        try FileManager.default.createSymbolicLink(at: helper, withDestinationURL: try #require(KeptResults.helper))
        var statuses: [Int32] = []
        // (A few rounds: each one keeps every core busy for its fraction of a second, and the other tests run beside it.)
        for round in 0..<4 {
            let directory = scratch.file("run\(round)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let process = Process()
            process.executableURL = helper
            process.arguments = ["--engine-check", "--exit-while-busy", directory.path, "\(140 + round * 60)"]
            process.environment = ["HOME": scratch.directory.appendingPathComponent("home").path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            // Never a hang: a process that does not end is ended, and counts as a failure.
            let deadline = Date().addingTimeInterval(30)
            while process.isRunning, Date() < deadline { usleep(20_000) }
            if process.isRunning { process.terminate(); process.waitUntilExit(); statuses.append(-1); continue }
            statuses.append(process.terminationReason == .exit ? process.terminationStatus : -2)
        }
        #expect(statuses.allSatisfy { $0 == 0 }, "\(statuses)")
    }

    /// The halt before exit() is over at once when nothing is at work, also with two engines
    /// in the process, as the app has them (its own, and the one the documentation is
    /// searched on). It was not: the syntax objects share one lock, the first kept it for the
    /// exit and the second waited for it until the deadline, three seconds of every quit.
    @Test(.enabled(if: KeptResults.helper != nil)) func theHaltBeforeAnExitDoesNotWaitWhenNothingIsAtWork() throws {
        let scratch = try Scratch()
        let helper = scratch.file("duckdb-engine-exit-check")
        try FileManager.default.createSymbolicLink(at: helper, withDestinationURL: try #require(KeptResults.helper))
        let directory = scratch.file("halt")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let process = Process(), output = Pipe()
        process.executableURL = helper
        process.arguments = ["--engine-check", "--halt-time", directory.path]
        process.environment = ["HOME": scratch.directory.appendingPathComponent("home").path]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let deadline = Date().addingTimeInterval(60)
        while process.isRunning, Date() < deadline { usleep(20_000) }
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        let said = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let milliseconds = said.split(separator: " ").compactMap { Int($0) }.first
        #expect(process.terminationReason == .exit && process.terminationStatus == 0, "\(said)")
        // (The deadline is three seconds; at rest it takes a few milliseconds. One second leaves room for a busy machine.)
        #expect((milliseconds ?? .max) < 1000, "\(said)")
    }

    /// The helper once: it opens a database file in `directory`, makes three sessions and
    /// works; its main thread exits after `milliseconds`. Its status, -1 when it had to be ended.
    private func exitStatus(of helper: URL, in directory: URL, home: URL, after milliseconds: Int, halt: Bool) throws -> Int32 {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = helper
        process.arguments = ["--engine-check", "--exit-while-busy", directory.path, "\(milliseconds)"] + (halt ? ["halt"] : [])
        process.environment = ["HOME": home.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        // Never a hang: a process that does not end is ended, and counts as a failure.
        let deadline = Date().addingTimeInterval(30)
        while process.isRunning, Date() < deadline { usleep(20_000) }
        if process.isRunning { process.terminate(); process.waitUntilExit(); return -1 }
        return process.terminationReason == .exit ? process.terminationStatus : -2
    }

    /// A quit right after launch, or a relaunch for an update: the exit comes while the
    /// database is being opened and the sessions are made. Before start-up work was known to
    /// the exit handler, 6 of 62 such processes crashed (exits spread over the first half
    /// second, on a busy machine), all in the first 80 ms.
    ///
    /// The helper makes its engine on its main thread, as the app does, and the clock runs from there: an exit
    /// while another thread makes the process's first database is not something the engine can make safe
    /// (`LocalEngine.init` says why), and for as long as the helper did that this test passed or failed by where
    /// its twenty moments fell against those few milliseconds.
    @Test(.enabled(if: KeptResults.helper != nil)) func anExitWhileTheEngineStartsUpIsSafeAndTheNextLaunchFindsItsFilesInOrder() async throws {
        let scratch = try Scratch()
        let helper = scratch.file("duckdb-engine-exit-check")
        try FileManager.default.createSymbolicLink(at: helper, withDestinationURL: try #require(KeptResults.helper))
        let home = scratch.directory.appendingPathComponent("home")
        var statuses: [String] = []
        var directories: [URL] = []
        // By exit() alone, and with the app's own halt before it.
        for (index, milliseconds) in [0, 5, 10, 20, 30, 40, 50, 60, 70, 80, 90, 100, 120, 140, 160, 200, 250, 300, 400, 500].enumerated() {
            let directory = scratch.file("early\(milliseconds)")
            let status = try exitStatus(of: helper, in: directory, home: home, after: milliseconds, halt: index % 2 == 1)
            if status != 0 { statuses.append("\(milliseconds) ms: \(status)") }
            directories.append(directory)
        }
        #expect(statuses.isEmpty, "\(statuses)")

        // What such an exit leaves, and what the next launch makes of it.
        var databases = 0, stores = 0
        for directory in directories {
            let file = directory.appendingPathComponent("busy.duckdb")
            let results = directory.appendingPathComponent("results"), temporary = directory.appendingPathComponent("tmp")
            func left(_ url: URL) -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [] }
            stores += left(results).filter { $0.hasSuffix(".duckdb") }.count
            let engine = try LocalEngine(configuration: .init(resultStoreDirectory: results))
            // The result store of the process that is gone, and its temporary directory, are swept.
            await engine.removeResultStores(unusedForDays: 30)
            #expect(left(results).filter { $0.hasPrefix("results-") }.isEmpty, "\(directory.lastPathComponent): \(left(results))")
            #expect(left(temporary).isEmpty, "\(directory.lastPathComponent): \(left(temporary))")
            // The database file, when the exit came after it was begun, is a database: it opens
            // (a write-ahead log is replayed), can be written and read, and closes.
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            databases += 1
            let instance = try await engine.open(.file(file), options: scratch.options())
            let session = try instance.newSession()
            #expect(await session.run("CREATE OR REPLACE TABLE after_exit AS SELECT 42 AS answer", onProgress: nil).error == nil, "\(directory.lastPathComponent)")
            #expect(try await scalar(session, "SELECT answer FROM after_exit") == "42")
            await instance.close()
            #expect(left(results).filter { $0.hasPrefix("results-") }.isEmpty)
        }
        // (The spread did reach into the opening: some runs had begun their files, the earliest had not.)
        #expect(databases > 0 && stores > 0, "\(databases) databases, \(stores) result stores were left by \(directories.count) exits")
    }

    @Test func shutdownWaitsForAnInstanceThatIsBeingOpened() async throws {
        let scratch = try Scratch()
        let engine = scratch.engine
        let file = scratch.file("late.duckdb")
        let options = scratch.options()
        let opening = Task { try await engine.open(.file(file), options: options) }
        // The opening is under way, and nobody has the instance yet.
        while !engine.isOpening { try await Task.sleep(nanoseconds: 200_000) }
        await engine.shutdown()
        // Nothing of the engine is at work now: the instance that was on its way arrived closed.
        #expect(!engine.isOpening)
        let instance = try await opening.value
        #expect(throws: EngineError.self) { _ = try instance.newSession() }
        #expect(engine.openInstance(at: file) == nil)
        // And the engine can be used again.
        let again = try await scratch.open(.file(file))
        #expect(try await scalar(try again.newSession(), "SELECT 1") == "1")
        await again.close()
    }

    @Test func closingAnInstanceWaitsForASessionThatIsStillAtWork() async throws {
        let scratch = try Scratch()
        let file = scratch.file("busy.duckdb")
        let instance = try await scratch.open(.file(file))
        let session = try #require(try instance.newSession() as? LocalSession)
        #expect(await session.run("CREATE TABLE t AS SELECT 1 AS i", onProgress: nil).error == nil)
        #expect(await session.run("INSERT INTO t VALUES (2)", onProgress: nil).error == nil)
        #expect(FileManager.default.fileExists(atPath: file.path + ".wal"))
        // Something of the session's that takes its time to end, as a statement that is slow to take an interrupt.
        let entered = DispatchSemaphore(value: 0)
        let work = Task { await session.enqueue("") { _ in entered.signal(); usleep(400_000) } }
        await withCheckedContinuation { continuation in DispatchQueue.global().async { entered.wait(); continuation.resume() } }
        await instance.close()
        // Closed is closed: the session's connection is gone, the file is whole and has no log beside it, and it can be opened at once.
        #expect(!session.worker.connection.isOpen)
        #expect(!FileManager.default.fileExists(atPath: file.path + ".wal"))
        await work.value
        let again = try await scratch.open(.file(file))
        #expect(try await scalar(try again.newSession(), "SELECT count(*) FROM t") == "2")
        await again.close()
    }

    /// A connection of the engine's own that is made on first use (for restoring a session's state, for installing
    /// an extension) was still made for an instance that was closing, when a window was closed the moment it had
    /// opened. The close knew nothing of it: the database stayed open behind it, and its file with it, until that
    /// connection went, which on Windows kept the file from being opened again.
    @Test func noConnectionIsMadeForAnInstanceThatIsClosing() async throws {
        let scratch = try Scratch()
        let file = scratch.file("closing.duckdb")
        let instance = try #require(try await scratch.open(.file(file)) as? LocalInstance)
        let session = try #require(try instance.newSession() as? LocalSession)
        #expect(await session.run("CREATE TABLE t AS SELECT 1 AS i", onProgress: nil).error == nil)
        // The close is held up by something of the session's that takes its time to end.
        let entered = DispatchSemaphore(value: 0)
        let work = Task { await session.enqueue("") { _ in entered.signal(); Thread.sleep(forTimeInterval: 0.5) } }
        await withCheckedContinuation { continuation in DispatchQueue.global().async { entered.wait(); continuation.resume() } }
        let closing = Task { await instance.close() }
        for _ in 0..<Int(TestTiming.patience * 100) where !instance.isClosed { try await Task.sleep(nanoseconds: 10_000_000) }
        var late: Worker?
        #expect(throws: EngineError.self) { late = try instance.makeWorker(label: "late") }
        await closing.value
        await work.value
        // Closed is closed, whoever asked for a connection meanwhile: the file is free.
        let again = try await scratch.open(.file(file))
        #expect(try await scalar(try again.newSession(), "SELECT count(*) FROM t") == "1")
        await again.close()
        _ = late
    }

    @Test func shutdownClosesEveryInstanceAndWhatIsAskedAfterwardsSaysSo() async throws {
        let scratch = try Scratch()
        let first = try await scratch.open(), second = try await scratch.open(.file(scratch.file("a.duckdb")))
        let session = try first.newSession(), other = try second.newSession()
        _ = await other.run("CREATE TABLE t AS SELECT 1 AS i", onProgress: nil)
        // With a statement and captures under way.
        async let slow = session.run("SELECT count(*) FROM range(3000000000) t(i) WHERE i % 7 = 1", onProgress: nil)
        async let captured = Result { try await other.captureState() }
        while !session.isBusy { try await Task.sleep(nanoseconds: 2_000_000) }
        await scratch.engine.shutdown()
        let outcome = await slow
        #expect(outcome.isInterrupted || outcome.error != nil)
        _ = await captured                                   // either it had its turn or it says "closed": it does not hang, and nothing traps
        await #expect(throws: EngineError.self) { _ = try await other.captureState() }
        #expect(await session.run("SELECT 1", onProgress: nil).error != nil)
        #expect(scratch.engine.openInstance(at: scratch.file("a.duckdb")) == nil)
        // The file is whole and can be opened again.
        let again = try await scratch.open(.file(scratch.file("a.duckdb")))
        #expect(try await scalar(try again.newSession(), "SELECT count(*) FROM t") == "1")
        await again.close()
    }
}

private extension Result where Failure == Error {
    init(_ body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}
