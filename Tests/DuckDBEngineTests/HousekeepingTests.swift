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
