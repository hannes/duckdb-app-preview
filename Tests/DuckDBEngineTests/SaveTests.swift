// "Save As": the window's own database into a file of the user's.
import Foundation
import Testing
@testable import DuckDBEngine
import DuckDBEngineMock

@Suite struct SavingTheDatabase {
    /// A database with one of everything.
    static func fill(_ session: Session) async {
        for sql in ["CREATE SCHEMA s2", "CREATE TYPE mood AS ENUM ('sad', 'ok')", "CREATE SEQUENCE seq START 10", "SELECT nextval('seq'), nextval('seq')",
                    "CREATE TABLE t (id INTEGER PRIMARY KEY DEFAULT nextval('seq'), m mood, v VARCHAR NOT NULL CHECK (length(v) < 100), u INTEGER UNIQUE)",
                    "CREATE TABLE s2.child (id INTEGER, g INTEGER GENERATED ALWAYS AS (id * 2))",
                    "INSERT INTO t (m, v, u) VALUES ('ok', 'a', 1), ('sad', 'b', 2)", "INSERT INTO s2.child VALUES (12)", "CREATE INDEX idx ON t (v)",
                    "CREATE VIEW vw AS SELECT * FROM t WHERE m = 'ok'", "CREATE MACRO twice(x) AS x * 2", "CREATE MACRO rows_of(n) AS TABLE SELECT * FROM range(n)",
                    "COMMENT ON TABLE t IS 'the table'", "COMMENT ON COLUMN t.v IS 'the column'",
                    "CREATE TABLE big AS SELECT i, 'row ' || i AS s FROM range(300000) r(i)", "CREATE TEMP TABLE only_here AS SELECT 1 AS x"] {
            let outcome = await session.run(sql, onProgress: nil)
            #expect(outcome.error == nil, "\(sql): \(String(describing: outcome.error))")
        }
    }
    static let questions = """
        SELECT 'rows=' || (SELECT count(*) FROM t) || ',' || (SELECT count(*) FROM big) || ',' || (SELECT g FROM s2.child);
        SELECT 'view=' || (SELECT count(*) FROM vw) || ' macro=' || twice(21) || ' table macro=' || (SELECT count(*) FROM rows_of(5));
        SELECT 'comments=' || (SELECT comment FROM duckdb_tables() WHERE table_name = 't') || '/' || (SELECT comment FROM duckdb_columns() WHERE table_name = 't' AND column_name = 'v');
        SELECT 'catalog=' || (SELECT count(*) FROM duckdb_indexes()) || ' indexes, ' || (SELECT count(*) FROM duckdb_constraints() WHERE table_name = 't') || ' constraints, '
            || (SELECT count(*) FROM duckdb_types() WHERE NOT internal) || ' types, ' || (SELECT count(*) FROM duckdb_tables() WHERE temporary) || ' temporary';
        """
    static let answers = ["rows=2,300000,24", "view=1 macro=42 table macro=5", "comments=the table/the column", "catalog=1 indexes, 5 constraints, 1 types, 0 temporary"]

    /// What DuckDB says of a table's size counts rows that were deleted and not yet cleaned away, and the copy
    /// has none of those: a table that arrived whole is not said to have lost rows.
    @Test func aTableWithDeletedRowsIsNotSaidToHaveLostThem() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        for sql in ["CREATE TABLE t AS FROM range(100000)", "DELETE FROM t WHERE range < 50000", "CREATE TABLE \"odd \"\"name\" AS FROM range(1000)", "DELETE FROM \"odd \"\"name\" WHERE range % 2 = 0"] {
            #expect(await session.run(sql, onProgress: nil).error == nil)
        }
        let file = scratch.file("copy.duckdb")
        let outcome = try await instance.saveDatabase(to: file, replacing: false, onProgress: nil)
        #expect(outcome.notCarried.isEmpty, "\(outcome.notCarried)")
        await instance.close()
        let saved = try await scratch.open(.file(file))
        #expect(try await scalar(try saved.newSession(), "SELECT count(*) FROM t") == "50000")
        await saved.close()
    }

    /// The file that is replaced is there until the new one is in its place: a save that fails at the last step
    /// leaves it as it was, with the log that belongs to it, and nothing beside it.
    @Test func aSaveThatFailsAtTheLastStepLeavesTheFileThatWasThere() async throws {
        let scratch = try Scratch()
        let folder = scratch.file("saved")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("there.duckdb"), log = URL(fileURLWithPath: file.path + ".wal")
        try Data("what was there".utf8).write(to: file)
        try Data("its log".utf8).write(to: log)
        let instance = try await scratch.open()
        let session = try instance.newSession()
        #expect(await session.run("CREATE TABLE t AS FROM range(1000)", onProgress: nil).error == nil)
        SavedFile.failRename(onto: file, true)
        await #expect(throws: EngineError.self) { _ = try await instance.saveDatabase(to: file, replacing: true, onProgress: nil) }
        let (kept, keptLog) = (try Data(contentsOf: file), try? Data(contentsOf: log))
        #expect(kept == Data("what was there".utf8) && keptLog == Data("its log".utf8))
        let beside = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(beside == ["there.duckdb", "there.duckdb.wal"])
        SavedFile.failRename(onto: file, false)
        // And when it does not fail, the new one is there alone: the old one's log is not left for it.
        let outcome = try await instance.saveDatabase(to: file, replacing: true, onProgress: nil)
        let after = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(outcome.notCarried.isEmpty && after == ["there.duckdb"])
        await instance.close()
        let saved = try await scratch.open(.file(file))
        #expect(try await scalar(try saved.newSession(), "SELECT count(*) FROM t") == "1000")
        await saved.close()
    }

    /// A file that another program has open as a database (a duckdb in a terminal) is not replaced under it.
    @Test(.enabled(if: KeptResults.helper != nil)) func aFileThatAnotherProcessHasOpenIsNotReplaced() async throws {
        let scratch = try Scratch()
        let folder = scratch.file("held")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let held = folder.appendingPathComponent("busy.duckdb")
        let process = Process()
        process.executableURL = try #require(KeptResults.helper)
        process.arguments = ["--engine-check", "--exit-while-busy", folder.path, "20000", "halt"]
        process.environment = ["HOME": scratch.directory.appendingPathComponent("home").path]
        let said = Pipe()
        process.standardOutput = said
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { process.terminate(); process.waitUntilExit() }
        // ("busy": the database is open and its sessions work.)
        let word = said.fileHandleForReading.readData(ofLength: 4)
        #expect(String(decoding: word, as: UTF8.self) == "busy")
        #expect(SavedFile.holder(of: held) == process.processIdentifier)
        #expect(SavedFile.holder(of: scratch.file("nothing.duckdb")) == nil)
        func number() -> UInt64? { ((try? FileManager.default.attributesOfItem(atPath: held.path))?[.systemFileNumber] as? NSNumber)?.uint64Value }
        let before = number()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        #expect(await session.run("CREATE TABLE t AS FROM range(10)", onProgress: nil).error == nil)
        do {
            _ = try await instance.saveDatabase(to: held, replacing: true, onProgress: nil)
            Issue.record("the file was replaced under the program that has it open")
        } catch let error as EngineError {
            #expect(error.description.contains("open in another program"), "\(error.description)")
        }
        #expect(before != nil && number() == before)
        await instance.close()
    }

    @Test func aDatabaseInMemoryBecomesAFileWithEverythingInIt() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open(store: .named("window-1"))
        let session = try instance.newSession()
        await SavingTheDatabase.fill(session)
        let kept = try #require(await session.run("SELECT * FROM t ORDER BY id", onProgress: nil).result)
        #expect(kept.persistentID != nil)
        _ = await session.run("SET VARIABLE v = 5", onProgress: nil)
        let file = scratch.file("Saved Work.duckdb")

        // Not while a transaction is open; not over a file that is there, unless told to.
        _ = await session.run("BEGIN", onProgress: nil)
        await #expect(throws: EngineError.self) { _ = try await instance.saveDatabase(to: file, replacing: false, onProgress: nil) }
        _ = await session.run("COMMIT", onProgress: nil)
        try Data("something else".utf8).write(to: file)
        await #expect(throws: EngineError.self) { _ = try await instance.saveDatabase(to: file, replacing: false, onProgress: nil) }
        #expect(try Data(contentsOf: file) == Data("something else".utf8))

        let outcome = try await instance.saveDatabase(to: file, replacing: true, onProgress: nil)
        #expect(outcome.file == file && outcome.byteSize > 100_000 && outcome.notCarried.isEmpty, "\(outcome)")
        // Nothing beside it, and the window is as it was.
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.directory.path).filter { $0.contains("Saved Work") } == ["Saved Work.duckdb"])
        #expect(try await scalar(session, "SELECT count(*) FROM duckdb_databases() WHERE NOT internal") == "1")
        #expect(try await scalar(session, "SELECT count(*) FROM only_here") == "1")
        #expect(!(try await instance.catalog.snapshot()).databases.contains { $0.name.hasPrefix("__") })

        // The hand-over: the state, close, open the file, put the state back. The kept results follow the window's key.
        let state = try await session.captureState()
        #expect(state.variables.map(\.name) == ["v"] && state.notCarried.contains { $0.kind == .temporaryTable })
        await instance.close()
        let saved = try await scratch.open(.file(file), store: .named("window-1"))
        #expect(saved.databaseName == "Saved Work")
        let after = try saved.newSession()
        _ = await saved.restore(state, remote: .localOnly)
        #expect(await after.restore(state).failed.isEmpty)
        #expect(try await scalar(after, "SELECT getvariable('v')") == "5")
        #expect(try await saved.persistedResults().map(\.rowCount).sorted() == [1, 2])       // the two queries that were run
        for sql in SavingTheDatabase.questions.split(separator: ";").map(String.init) where !sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let answer = try await scalar(after, sql) ?? ""
            #expect(SavingTheDatabase.answers.contains(answer), "\(answer)")
        }
        // The sequence goes on where it stood (10 and 11 were taken, 12 and 13 are the two rows).
        #expect(try await scalar(after, "INSERT INTO t (m, v, u) VALUES ('ok', 'c', 3) RETURNING id") == "14")
        #expect(await after.run("INSERT INTO t (m, v, u) VALUES ('ok', 'd', 3)", onProgress: nil).error != nil)       // the constraint came along
        #expect(await after.run("SELECT * FROM only_here", onProgress: nil).error != nil)
        await saved.close()

        // The command line client sees the same.
        if let client = commandLineClient() {
            let ran = try runClient(client, in: scratch.directory, arguments: ["-no-agent", "-list", "-noheader", file.path, "-c", SavingTheDatabase.questions])
            for answer in ["rows=3,300000,24", "view=2 macro=42 table macro=5"] + SavingTheDatabase.answers.dropFirst(2) { #expect(ran.output.contains(answer), "\(answer) is not in \(ran)") }
        }
    }

    @Test func aSaveThatIsCancelledOrFailsLeavesNothing() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE big AS SELECT i, 'row number ' || i AS s, hash(i) AS h FROM range(20000000) r(i)", onProgress: nil)
        let file = scratch.file("cancelled.duckdb")
        try Data("mine".utf8).write(to: file)
        let reports = Reports()
        let task = Task { try await instance.saveDatabase(to: file, replacing: true) { reports.add($0) } }
        // Once it is under way.
        while reports.count == 0 { try await Task.sleep(nanoseconds: 5_000_000) }
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        // What was there is there; nothing else is; the database is not attached to the window any more.
        #expect(try Data(contentsOf: file) == Data("mine".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.directory.path).filter { $0.contains("cancelled") } == ["cancelled.duckdb"])
        #expect(try await scalar(session, "SELECT count(*) FROM duckdb_databases() WHERE NOT internal") == "1")
        // A place that cannot be written to: an error, and nothing left.
        let nowhere = scratch.directory.appendingPathComponent("no such folder/x.duckdb")
        await #expect(throws: EngineError.self) { _ = try await instance.saveDatabase(to: nowhere, replacing: false, onProgress: nil) }
        #expect(try await scalar(session, "SELECT count(*) FROM duckdb_databases() WHERE NOT internal") == "1")
        // And then it works, with progress.
        let outcome = try await instance.saveDatabase(to: scratch.file("whole.duckdb"), replacing: false) { reports.add($0) }
        #expect(outcome.notCarried.isEmpty && outcome.byteSize > 50_000_000)
        #expect(zip(reports.all, reports.all.dropFirst()).allSatisfy { $0.elapsed <= $1.elapsed || $1.elapsed < 0.5 })
        await instance.close()
    }

    @Test func aScratchFileIsSavedTheSameWayAndItsKeptResultsFollow() async throws {
        let scratch = try Scratch()
        let engine = scratch.engine
        let source = try engine.newScratchDatabase(named: "scratch_1")
        let instance = try await scratch.open(.file(source), store: .database)
        let session = try instance.newSession()
        await SavingTheDatabase.fill(session)
        #expect(try #require(await session.run("SELECT * FROM t ORDER BY id", onProgress: nil).result).persistentID != nil)
        let file = scratch.file("from scratch.duckdb")
        // Not onto itself, not onto a file that is open.
        await #expect(throws: EngineError.self) { _ = try await instance.saveDatabase(to: source, replacing: true, onProgress: nil) }
        let outcome = try await instance.saveDatabase(to: file, replacing: false, onProgress: nil)
        #expect(outcome.notCarried.isEmpty)
        // Kept under the scratch file's path: moved to the new file's, between closing and opening.
        await #expect(throws: EngineError.self) { try await engine.moveResultStore(fromDatabase: source, toDatabase: file) }
        await instance.close()
        #expect(try await engine.moveResultStore(fromDatabase: source, toDatabase: file))
        #expect(try await engine.moveResultStore(fromDatabase: source, toDatabase: file) == false)
        let saved = try await scratch.open(.file(file), store: .database)
        #expect(try await saved.persistedResults().map(\.rowCount).sorted() == [1, 2])       // the two queries that were run
        #expect(try await scalar(try saved.newSession(), "SELECT count(*) FROM \"from scratch\".main.big") == "300000")
        await saved.close()
        // The scratch database has nothing kept any more, and can go.
        let again = try await scratch.open(.file(source), store: .database)
        #expect(try await again.persistedResults().isEmpty)
        await again.close()
        try await engine.removeScratchDatabase(source)
    }

    @Test func theMockSavesToo() async throws {
        let engine = MockEngine()
        let instance = try await engine.open(.memory, options: InstanceOptions())
        let session = try instance.newSession()
        _ = await session.run("BEGIN", onProgress: nil)
        await #expect(throws: EngineError.self) { _ = try await instance.saveDatabase(to: URL(fileURLWithPath: "/tmp/x.duckdb"), replacing: false, onProgress: nil) }
        _ = await session.run("COMMIT", onProgress: nil)
        let reports = Reports()
        let outcome = try await instance.saveDatabase(to: URL(fileURLWithPath: "/tmp/x.duckdb"), replacing: false) { reports.add($0) }
        #expect(outcome.file.lastPathComponent == "x.duckdb" && outcome.notCarried.isEmpty && reports.count == 4)
    }
}

final class Reports: @unchecked Sendable {
    private let lock = NSLock()
    private var reports: [QueryProgress] = []
    func add(_ report: QueryProgress) { lock.withLock { reports.append(report) } }
    var count: Int { lock.withLock { reports.count } }
    var all: [QueryProgress] { lock.withLock { reports } }
}
