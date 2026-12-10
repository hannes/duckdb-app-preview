// Temporary files, attached files, the catalog's fingerprint, rows read directly, results in
// memory, and the guard against filling the disk.
import Foundation
import Testing
@testable import DuckDBEngine
import DuckDBEngineMock

@Suite struct TemporaryFiles {
    @Test func aDatabaseInMemoryHasItsOwnDirectoryAndACap() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let directory = try #require(try await scalar(session, "SELECT current_setting('temp_directory')"))
        // Not ".tmp" in the working directory: under the engine's temporary root, named after this process.
        #expect(directory.hasPrefix(scratch.directory.appendingPathComponent("tmp").path + "/tmp-\(ProcessInfo.processInfo.processIdentifier)-"))
        #expect(try await scalar(session, "SELECT current_setting('external_file_cache_spill')") == "true")
        #expect(try await scalar(session, "SELECT current_setting('enable_external_file_cache')") == "true")
        let cap = try #require(try await scalar(session, "SELECT current_setting('max_temp_directory_size')"))
        #expect(!cap.contains("90%"), "\(cap)")
        // Something that does not fit in a small memory limit goes there, and goes away with the instance.
        _ = await session.run("SET memory_limit = '100MB'", onProgress: nil)
        _ = await session.run("SET threads = 2", onProgress: nil)
        let sorted = await session.run("SELECT i, md5(i::VARCHAR) AS h FROM range(3000000) t(i) ORDER BY h", onProgress: nil)
        #expect(sorted.result != nil, "\(sorted.status)")
        await instance.close()
        #expect(!FileManager.default.fileExists(atPath: directory))
        #expect(!FileManager.default.fileExists(atPath: FileManager.default.currentDirectoryPath + "/.tmp"))
    }

    @Test func theOptionsAreHonouredAndADatabaseFileKeepsItsOwnPlace() async throws {
        let scratch = try Scratch()
        var options = scratch.options()
        options.spillRemoteFileCache = false
        options.temporaryStorageLimit = 3 << 30
        let memory = try await scratch.engine.open(.memory, options: options)
        let session = try memory.newSession()
        #expect(try await scalar(session, "SELECT current_setting('external_file_cache_spill')") == "false")
        #expect(try await scalar(session, "SELECT current_setting('max_temp_directory_size')")?.hasPrefix("3.0 GiB") == true)
        await memory.close()
        let file = scratch.file("with-file.duckdb")
        let onDisk = try await scratch.open(.file(file))
        let directory = try #require(try await scalar(try onDisk.newSession(), "SELECT current_setting('temp_directory')"))
        #expect(directory.hasSuffix("with-file.duckdb.tmp"), "\(directory)")
        await onDisk.close()
    }

    @Test func whatADeadProcessLeftIsSweptWithTheStores() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let root = scratch.directory.appendingPathComponent("tmp")
        let stale = root.appendingPathComponent("tmp-999999-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: stale.appendingPathComponent("duckdb_temp_block-1.block"))
        let own = root.appendingPathComponent("tmp-\(ProcessInfo.processInfo.processIdentifier)-keep")
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        await scratch.engine.removeResultStores(unusedForDays: 30)
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(FileManager.default.fileExists(atPath: own.path))       // a live process's own are left alone
        await instance.close()
    }
}

@Suite struct AttachedFiles {
    @Test func aFileIsInOneInstanceOnly() async throws {
        let scratch = try Scratch()
        let shared = scratch.file("shared.duckdb")
        do {
            let seed = try await scratch.open(.file(shared))
            _ = await (try seed.newSession()).run("CREATE TABLE t AS SELECT 1 AS x", onProgress: nil)
            await seed.close()
        }
        let one = try await scratch.open()
        let two = try await scratch.open()
        let first = try one.newSession(), second = try two.newSession()
        // Attached by a statement in the first window.
        #expect(await first.run("ATTACH '\(shared.path)' AS s", onProgress: nil).isDone)
        #expect(scratch.engine.openInstance(at: shared) === one)
        // The second window cannot have it: not by a statement, not by the catalog, not as its own database.
        let text = "ATTACH '\(shared.path)' AS mine"
        let refused = try #require(await second.run(text, onProgress: nil).error)
        #expect(refused.message.contains("open in another window"))
        #expect(substring(text, refused.range) == "'\(shared.path)'")
        do {
            try await two.catalog.attach(shared, as: "mine", readOnly: true)
            Issue.record("attached a file that another instance has")
        } catch EngineError.alreadyOpen {}
        do {
            _ = try await scratch.open(.file(shared))
            Issue.record("opened a file that is attached elsewhere")
        } catch EngineError.alreadyOpen {}
        // Attaching it twice in the SAME instance is DuckDB's own business (it refuses).
        #expect(await first.run("ATTACH '\(shared.path)' AS again", onProgress: nil).error != nil)
        // Detached: free for the other.
        #expect(await first.run("DETACH s", onProgress: nil).isDone)
        #expect(scratch.engine.openInstance(at: shared) == nil)
        try await two.catalog.attach(shared, as: "mine", readOnly: false)
        #expect(scratch.engine.openInstance(at: shared) === two)
        #expect(try await scalar(second, "SELECT x FROM mine.t") == "1")
        // Closing the instance frees it as well.
        await two.close()
        let own = try await scratch.open(.file(shared))
        await own.close()
        await one.close()
    }

    /// A second name of the same file (a hard link) is the same file: one instance, not two that write over each other.
    @Test func aFileUnderASecondNameOfItsOwnIsTheSameFile() async throws {
        let scratch = try Scratch()
        let file = scratch.file("ducks.duckdb")
        let other = scratch.file("geese.duckdb")
        let one = try await scratch.open(.file(file))
        _ = await (try one.newSession()).run("CREATE TABLE t AS SELECT 1 AS x", onProgress: nil)
        try FileManager.default.linkItem(at: file, to: other)
        #expect(scratch.engine.openInstance(at: other) === one)
        do {
            let second = try await scratch.open(.file(other))
            await second.close()
            Issue.record("opened a file a second time under its other name")
        } catch EngineError.alreadyOpen {}
        let two = try await scratch.open()
        #expect(await (try two.newSession()).run("ATTACH '\(other.path)' AS mine", onProgress: nil).error?.message.contains("open in another window") == true)
        await two.close()
        await one.close()
        // Closed: free under either name.
        let again = try await scratch.open(.file(other))
        await again.close()
    }

    /// Where the volume takes capitals and small letters for the same (as a Mac's does unless made otherwise),
    /// a name written the other way is the same file: one instance, not two that write over each other.
    @Test func aFileUnderItsNameWrittenTheOtherWayIsTheSameFile() async throws {
        let scratch = try Scratch()
        let file = scratch.file("Ducks.duckdb")
        let other = scratch.file("DUCKS.DUCKDB")
        let one = try await scratch.open(.file(file))
        _ = await (try one.newSession()).run("CREATE TABLE t AS SELECT 1 AS x", onProgress: nil)
        guard FileManager.default.fileExists(atPath: other.path) else {
            // (A volume that tells them apart: they are two files.)
            await one.close()
            return
        }
        #expect(LocalEngine.key(other) == LocalEngine.key(file))
        #expect(scratch.engine.openInstance(at: other) === one)
        do {
            let second = try await scratch.open(.file(other))
            await second.close()
            Issue.record("opened a file a second time under its name in capitals")
        } catch EngineError.alreadyOpen {}
        let two = try await scratch.open()
        #expect(await (try two.newSession()).run("ATTACH '\(other.path)' AS mine", onProgress: nil).error?.message.contains("open in another window") == true)
        await two.close()
        await one.close()
    }
}

@Suite struct ADiskThatIsNearlyFull {
    /// The room on a volume is read anew each time, also through the same address (the result store's folder is one
    /// address for as long as the app runs). Runs when DUCKDB_APP_SMALL_VOLUME names a folder on a small volume of
    /// the test's own: on the disk everything else uses the figure moves by itself.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["DUCKDB_APP_SMALL_VOLUME"] != nil))
    func theRoomOnAVolumeIsReadAnewEachTime() throws {
        let volume = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["DUCKDB_APP_SMALL_VOLUME"]), isDirectory: true)
        let before = try #require(DiskSpace.available(at: volume))
        let filler = volume.appendingPathComponent("filler-\(UUID().uuidString)")
        try Data(count: 3_000_000).write(to: filler)
        defer { try? FileManager.default.removeItem(at: filler) }
        let after = try #require(DiskSpace.available(at: volume))
        #expect(before - after >= 2_900_000 && before - after < 3_200_000, "\(before) then \(after)")
    }

    /// Less free than is to stay free: a result that is small is kept all the same (a count, a few rows are what
    /// one looks at on such a Mac too), one that grows is stopped, and with next to nothing free none is begun.
    @Test func aSmallResultIsKeptAndOneThatGrowsIsStopped() async throws {
        let probe = try Scratch()
        let free = DiskSpace.available(at: probe.directory).map { Int($0) } ?? 0
        // (Not on a machine whose disk is that full itself.)
        guard free > 4 << 30 else { return }
        let scratch = try Scratch(minimumFreeDiskSpace: free + (1 << 30))
        let instance = try await scratch.open()
        let session = try instance.newSession()
        #expect(try await scalar(session, "SELECT 42") == "42")
        let looked = await session.run("SELECT range FROM range(1000)", options: RunOptions(readOnly: true), onProgress: nil)
        #expect(looked.result?.rowCount == 1_000, "\(looked.status)")
        looked.result?.dispose()
        let before = instance.resultStoreByteSize
        let large = await session.run("SELECT md5(range::VARCHAR) AS a, md5((range + 1)::VARCHAR) AS b FROM range(6000000)", onProgress: nil)
        #expect(large.error?.kind == .resources && large.error?.message.contains("free space") == true)
        #expect(instance.resultStoreByteSize - before < 200 << 20)
        // What changes the database and keeps no result is not held up.
        let made = await session.run("CREATE TABLE t AS SELECT 1 AS x", onProgress: nil)
        #expect(made.error == nil, "\(made.status)")
        await instance.close()

        let full = try Scratch(minimumFreeDiskSpace: free * 16)
        let other = try await full.open()
        let refused = await (try other.newSession()).run("SELECT 42", onProgress: nil)
        #expect(refused.error?.kind == .resources && refused.error?.message.contains("free space") == true)
        await other.close()
    }
}

@Suite struct AHomeThatCannotBeWrittenTo {
    /// Nowhere to keep results on disk (a home folder on a volume that is read-only, a folder that was locked):
    /// a database opens all the same and statements run; the rows of results are held in memory, and that is said.
    @Test func aDatabaseOpensAndRunsWithItsResultsInMemory() async throws {
        let scratch = try Scratch()
        let locked = scratch.directory.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        let engine = try LocalEngine(configuration: .init(resultStoreDirectory: locked.appendingPathComponent("Caches/results"), threads: TestTiming.threads))
        for key in [ResultStoreKey?.none, .named("scratch")] {
            var options = scratch.options()
            options.resultStoreKey = key
            let instance = try await engine.open(.memory, options: options)
            guard case .inMemory(let reason) = instance.resultStoreState else { Issue.record("\(instance.resultStoreState)"); return }
            #expect(!reason.isEmpty)
            let session = try instance.newSession()
            #expect(await session.run("CREATE TABLE ducks AS SELECT range AS id FROM range(5000)", onProgress: nil).error == nil)
            let outcome = await session.run("SELECT id, id * 2 AS twice FROM ducks ORDER BY id", onProgress: nil)
            let result = try #require(outcome.result, "\(outcome.status)")
            #expect(result.rowCount == 5_000)
            #expect(try await result.page(offset: 4_990, count: 10).text(row: 9, column: 1) == "9998")
            #expect(result.persistentID == nil)
            result.dispose()
            await instance.close()
        }
        #expect((try? FileManager.default.contentsOfDirectory(atPath: locked.path)) == [])
    }
}

@Suite struct TheCatalogsFingerprint {
    @Test func changesWhenTheCatalogDoesAndOnlyThen() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE t (a INTEGER, b VARCHAR)", onProgress: nil)
        let before = try await instance.catalog.fingerprint()
        #expect(!before.isEmpty)
        // Data, results, temporary tables and settings are not the catalog.
        _ = await session.run("INSERT INTO t VALUES (1, 'x')", onProgress: nil)
        let held = await session.run("SELECT * FROM t", onProgress: nil).result
        _ = await session.run("CREATE TEMP TABLE scratchpad AS SELECT 1", onProgress: nil)
        _ = await session.run("SET threads = 2", onProgress: nil)
        #expect(try await instance.catalog.fingerprint() == before)
        // A column, a type, a view, a schema, an attached database each are.
        var seen: Set<String> = [before]
        for sql in ["ALTER TABLE t ADD COLUMN c DATE", "ALTER TABLE t ALTER COLUMN a TYPE BIGINT", "CREATE VIEW v AS SELECT a FROM t",
                    "CREATE SCHEMA s", "ALTER TABLE t RENAME TO t2", "ATTACH '\(scratch.file("fp.duckdb").path)' AS other"] {
            #expect(await session.run(sql, onProgress: nil).error == nil, "\(sql)")
            let now = try await instance.catalog.fingerprint()
            #expect(seen.insert(now).inserted, "\(sql) did not change the fingerprint")
        }
        // Made by another session of the instance: seen as well.
        let other = try instance.newSession()
        _ = await other.run("DROP VIEW v", onProgress: nil)
        #expect(seen.insert(try await instance.catalog.fingerprint()).inserted)
        held?.dispose()
        await instance.close()
    }
}

@Suite struct RowsOfStatementsThatAreNotQueries {
    @Test func areWrittenAsDuckDBWritesThem() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        // (For the whole instance: the rows of a query are turned into text on the instance's
        // own connection for paging, which does not know a session's time zone.)
        _ = await session.run("SET GLOBAL TimeZone = 'UTC'", onProgress: nil)
        _ = await session.run("""
            CREATE TABLE things (d DATE, t TIME, ts TIMESTAMP, ts_s TIMESTAMP_S, ts_ms TIMESTAMP_MS, tz TIMESTAMPTZ, huge HUGEINT, uhuge UHUGEINT,
                small DECIMAL(4,1), mid DECIMAL(9,4), big DECIMAL(18,6), wide DECIMAL(38,10), id UUID, iv INTERVAL, b BLOB, e ENUM('new', 'paid', 'shipped'), n INTEGER, s VARCHAR)
            """, onProgress: nil)
        let insert = """
            INSERT INTO things VALUES
              (DATE '2024-02-29', TIME '12:34:56.5', TIMESTAMP '2024-02-29 23:59:59.123456', TIMESTAMP_S '1999-12-31 23:59:59', TIMESTAMP_MS '2001-01-01 00:00:00.25',
               TIMESTAMPTZ '2024-06-01 10:00:00+00', -170141183460469231731687303715884105728, 340282366920938463463374607431768211455,
               -99.5, 12345.6789, -0.000001, 1234567890123456789012345678.0123456789, 'ffffffff-0000-4000-8000-0123456789ab', INTERVAL '1 year 2 months 3 days 04:05:06.5',
               '\\x00ab\\xFF'::BLOB, 'paid', 42, 'ü🦆'),
              (DATE '1970-01-01', TIME '00:00:00', TIMESTAMP '1970-01-01 00:00:00', NULL, NULL, NULL, 0, 0, 0.5, -1.0, 7, 0, '00000000-0000-0000-0000-000000000000', INTERVAL '0 seconds',
               ''::BLOB, 'new', NULL, NULL)
            RETURNING *
            """
        let returned = try #require(await session.run(insert, onProgress: nil).result)
        #expect(returned.rowCount == 2)
        #expect(returned.columns.map(\.typeClass).prefix(6).allSatisfy { $0 == .temporal })
        // The same rows as a query, which DuckDB itself casts to text.
        let queried = try #require(await session.run("SELECT * FROM things", onProgress: nil).result)
        let direct = try await returned.page(offset: 0, count: 2), cast = try await queried.page(offset: 0, count: 2)
        for row in 0..<2 {
            for column in 0..<returned.columns.count {
                #expect(direct.text(row: row, column: column) == cast.text(row: row, column: column), "\(returned.columns[column].name), row \(row)")
            }
        }
        #expect(direct.text(row: 0, column: 6) == "-170141183460469231731687303715884105728")
        #expect(direct.text(row: 0, column: 11) == "1234567890123456789012345678.0123456789")
        // A nested value too.
        let nested = try #require(await session.run("INSERT INTO things (n) VALUES (1) RETURNING [n, n] AS list", onProgress: nil).result)
        #expect(try await nested.page(offset: 0, count: 1).text(row: 0, column: 0) == "[1, 1]")
        await instance.close()
    }
}

@Suite struct CommentsAndDefinitions {
    @Test func theCatalogHasCommentsAndTheStatementThatMakesAnObject() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        for sql in ["CREATE TABLE people (id INTEGER PRIMARY KEY, name VARCHAR NOT NULL, born DATE)", "CREATE VIEW adults AS SELECT id, name FROM people WHERE born < DATE '2008-01-01'",
                    "CREATE SCHEMA other", "CREATE TABLE other.people (x INTEGER)"] {
            #expect(await session.run(sql, onProgress: nil).error == nil)
        }
        let before = try await instance.catalog.fingerprint()
        var tables = try await instance.catalog.snapshot().databases[0].schemas.first { $0.name == "main" }?.tables ?? []
        #expect(tables.allSatisfy { $0.comment == nil && $0.columns.allSatisfy { $0.comment == nil } })
        for sql in ["COMMENT ON TABLE people IS 'Everybody; it''s all of them'", "COMMENT ON COLUMN people.born IS 'Date of birth'", "COMMENT ON VIEW adults IS 'Of age'"] {
            #expect(await session.run(sql, onProgress: nil).error == nil)
        }
        tables = try await instance.catalog.snapshot().databases[0].schemas.first { $0.name == "main" }?.tables ?? []
        let people = try #require(tables.first { $0.name == "people" }), adults = try #require(tables.first { $0.name == "adults" })
        #expect(people.comment == "Everybody; it's all of them" && people.columns.map(\.comment) == [nil, nil, "Date of birth"] && adults.comment == "Of age")
        // A comment is a change of the catalog.
        let after = try await instance.catalog.fingerprint()
        #expect(after != before)
        _ = await session.run("COMMENT ON COLUMN people.born IS 'Birthday'", onProgress: nil)
        #expect(try await instance.catalog.fingerprint() != after)

        // The statement that makes it, as DuckDB writes it.
        let table = try #require(try await instance.catalog.definition(database: "memory", schema: "main", name: "people"))
        #expect(table.hasPrefix("CREATE TABLE people(") && table.contains("PRIMARY KEY") && table.contains("NOT NULL"), "\(table)")
        let view = try #require(try await instance.catalog.definition(database: "memory", schema: "main", name: "adults"))
        #expect(view.hasPrefix("CREATE VIEW adults AS SELECT") && view.contains("born"), "\(view)")
        #expect(try await instance.catalog.definition(database: "memory", schema: "other", name: "people")?.contains("x INTEGER") == true)
        #expect(try await instance.catalog.definition(database: "memory", schema: "main", name: "nobody") == nil)
        #expect(try await instance.catalog.definition(database: "it's", schema: "'; DROP TABLE people; --", name: "x") == nil)
        #expect(try await scalar(session, "SELECT count(*) FROM people") == "0")
        await instance.close()
    }
}

@Suite struct FunctionSignatures {
    @Test func whatDuckDBSaysAboutTheFunctionsOfAName() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE MACRO twice(x, y := 2) AS x * y", onProgress: nil)
        _ = await session.run("CREATE MACRO rows_of(n) AS TABLE SELECT * FROM range(n)", onProgress: nil)
        let catalog = instance.catalog
        // One entry for each way of calling it; whatever the case of the name.
        let substr = try await catalog.functions(named: "SubStr")
        #expect(substr.count == 2 && substr.allSatisfy { $0.kind == .scalar && $0.name == "substr" && $0.returnType == "VARCHAR" && $0.schema == "main" })
        #expect(substr[0].parameters == [FunctionParameter(name: "string", type: "VARCHAR"), FunctionParameter(name: "start", type: "BIGINT")])
        #expect(substr[1].parameters.map(\.name) == ["string", "start", "length"])
        #expect(substr[0].description?.isEmpty == false && !substr[0].examples.isEmpty && substr[0].display == "substr(string VARCHAR, start BIGINT) -> VARCHAR")
        // Any number of further arguments.
        let concat = try #require(try await catalog.functions(named: "concat").first)
        #expect(concat.varargs == "ANY" && concat.examples.count == 2 && concat.examples[0].contains("'Hello', ' ', 'World'"))
        // An aggregate; one name with several kinds; where it comes from.
        #expect(try await catalog.functions(named: "sum").allSatisfy { $0.kind == .aggregate && $0.parameters.count == 1 })
        let range = try await catalog.functions(named: "range")
        #expect(Set(range.map(\.kind)) == [.scalar, .table])
        #expect(range.filter { $0.kind == .table }.allSatisfy { $0.namedParameters.isEmpty && !$0.parameters.isEmpty })
        #expect(try await catalog.functions(named: "list_transform").first?.extensionName == "core_functions")
        #expect(try await catalog.functions(named: "version").map(\.kind).sorted { $0.rawValue < $1.rawValue } == [.pragma, .scalar])
        // A table function: what is given by position, and what by name.
        let csv = try await catalog.functions(named: "read_csv")
        #expect(csv.count >= 2 && csv.allSatisfy { $0.kind == .table && $0.parameters.count == 1 })
        #expect(Set(csv.flatMap { $0.parameters.map(\.name) }).isSuperset(of: ["path"]))
        let named = Set(csv[0].namedParameters.map(\.name))
        #expect(named.isSuperset(of: ["header", "delim", "columns", "all_varchar", "null"]) && !named.contains("path"))
        #expect(csv[0].namedParameters.first { $0.name == "header" }?.type == "BOOLEAN")
        // Macros of the user's: parameters without types.
        let twice = try #require(try await catalog.functions(named: "twice").first)
        #expect(twice.kind == .macro && twice.parameters == [FunctionParameter(name: "x"), FunctionParameter(name: "y")] && twice.returnType == nil)
        #expect(try await catalog.functions(named: "rows_of").first?.kind == .tableMacro)
        // No such function; a name that is not one.
        #expect(try await catalog.functions(named: "no_such_function_anywhere").isEmpty)
        #expect(try await catalog.functions(named: "'; DROP TABLE x; --").isEmpty)
        #expect(try await catalog.functions(named: "").isEmpty)
        await instance.close()
        await #expect(throws: EngineError.self) { _ = try await catalog.functions(named: "substr") }
    }

    @Test func theMockKnowsAFew() async throws {
        let instance = try await MockEngine().open(.memory, options: InstanceOptions())
        #expect(try await instance.catalog.functions(named: "SUBSTR").count == 2)
        #expect(try await instance.catalog.functions(named: "read_csv").first?.namedParameters.contains { $0.name == "header" } == true)
        #expect(try await instance.catalog.functions(named: "nothing").isEmpty)
    }
}
