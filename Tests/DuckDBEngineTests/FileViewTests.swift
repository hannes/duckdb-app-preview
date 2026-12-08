// What DuckDB 2.0.1 allows for views that every session of an instance sees and that are written nowhere: the ground
// under the views of dropped files (Sources/Workbench/Ask/AskFileViews.swift). A schema cannot be made in the
// temporary catalog; a temporary view is its connection's; a database in memory that is attached is the instance's.
import DuckDBEngine
import Foundation
import Testing

@Suite struct ViewsEverySessionSees {
    private func run(_ session: Session, _ sql: String, readOnly: Bool = false) async -> (rows: [[String]], error: String?) {
        let outcome = readOnly ? await session.run(sql, options: .readOnly, onProgress: nil) : await session.run(sql, onProgress: nil)
        switch outcome.status {
        case .failed(let error): return ([], error.message)
        case .result(let handle):
            defer { handle.dispose() }
            guard let page = try? await handle.page(offset: 0, count: 100) else { return ([], "no page") }
            return ((0..<page.rowCount).map { row in handle.columns.indices.map { page.text(row: row, column: $0) ?? "NULL" } }, nil)
        default: return ([], nil)
        }
    }

    @Test func theTemporaryCatalogTakesNoSchemaAndItsViewsAreOneConnections() async throws {
        let scratch = try Scratch()
        let csv = scratch.file("ducks.csv")
        try "id,name\n1,Dewey\n2,Louie\n".write(to: csv, atomically: true, encoding: .utf8)
        let instance = try await scratch.open()
        let asking = try instance.newSession(), editor = try instance.newSession()
        let schema = await run(asking, "CREATE SCHEMA temp.files")
        #expect(schema.error?.contains("Cannot create non-temporary entry") == true, "\(schema)")
        #expect(await run(asking, "CREATE TEMP VIEW ducks AS FROM '\(csv.path)'").error == nil)
        #expect(await run(asking, "SELECT count(*) FROM ducks").rows == [["2"]])
        // Another session of the same instance does not have it, and the window's catalog leaves it out.
        #expect(await run(editor, "FROM ducks").error?.contains("does not exist") == true)
        #expect(try await instance.catalog.snapshot().databases.flatMap(\.schemas).flatMap(\.tables).isEmpty)
        asking.close(); editor.close()
        await instance.close()
    }

    @Test(arguments: [false, true]) func aViewInAnAttachedDatabaseInMemoryIsSeenFromAnotherSessionAndReturnsTheFilesRows(readOnly: Bool) async throws {
        let scratch = try Scratch()
        let csv = scratch.file("it's [1] duck*.csv")
        try "id,name\n1,Dewey\n2,Louie\n3,Huey\n".write(to: csv, atomically: true, encoding: .utf8)
        let file = scratch.file("window.duckdb")
        // (The window's own database, with a table; then open as the test says.)
        var instance = try await scratch.open(.file(file))
        var session = try instance.newSession()
        #expect(await run(session, "CREATE TABLE mine AS SELECT 1 AS i").error == nil)
        session.close()
        await instance.close()
        let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int
        instance = try await scratch.open(.file(file), readOnly: readOnly)
        session = try instance.newSession()
        let editor = try instance.newSession()

        // A path as a string: quotes doubled, and what DuckDB would read as a pattern in brackets.
        let literal = "'" + csv.path.replacingOccurrences(of: "[", with: "[[]").replacingOccurrences(of: "*", with: "[*]").replacingOccurrences(of: "'", with: "''") + "'"
        #expect(await run(session, "ATTACH ':memory:' AS files (READ_WRITE)").error == nil)
        #expect(await run(session, "CREATE VIEW files.main.ducks AS FROM \(literal)").error == nil)
        #expect(await run(session, "COMMENT ON VIEW files.main.ducks IS '\(csv.path.replacingOccurrences(of: "'", with: "''"))'").error == nil)
        session.close()

        // The editor's session, which made nothing: the view is there under the database's name and has the file's rows.
        #expect(await run(editor, "SELECT name FROM files.ducks ORDER BY id").rows == [["Dewey"], ["Louie"], ["Huey"]])
        let catalog = try await instance.catalog.snapshot()
        let files = try #require(catalog.databases.first { $0.name == "files" })
        #expect(files.path == nil && !files.isMain && !files.isReadOnly)
        #expect(files.schemas.map(\.name) == ["main"] && files.schemas[0].tables.map(\.name) == ["ducks"] && files.schemas[0].tables[0].kind == .view)
        #expect(files.schemas[0].tables[0].comment == csv.path && files.schemas[0].tables[0].columns.map(\.name) == ["id", "name"])
        // A run that only reads (what the model's statements are) reads it and changes nothing of it.
        #expect(await run(editor, "SELECT count(*) FROM files.ducks", readOnly: true).rows == [["3"]])
        for statement in ["CREATE VIEW files.other AS SELECT 1", "DROP VIEW files.ducks", "CREATE OR REPLACE VIEW files.ducks AS SELECT 1", "DETACH files", "ATTACH ':memory:' AS more (READ_WRITE)"] {
            let refused = await run(editor, statement, readOnly: true)
            #expect(refused.error?.contains("read-only run takes queries only") == true, "\(statement): \(refused)")
        }
        // Nothing of it is in the session's state that is kept, and nothing in the person's file.
        let state = try await editor.captureState()
        #expect(state.attachments.isEmpty && state.notCarried.contains { $0.kind == .memoryDatabase && $0.name == "files" })
        editor.close()
        await instance.close()
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int == size)
        let again = try await scratch.open(.file(file))
        #expect(try await again.catalog.snapshot().databases.map(\.name) == ["window"])
        await again.close()
    }
}

/// Which files a finished statement read: what the scan operators of its profile say in DuckDB 2.0.1 (the ground
/// under `AskFileViews.reads`), and that the plan of a statement that has not run says nothing of it.
@Suite struct TheFilesAStatementRead {
    /// Every scan of the tree that names files: the function, "Filename(s)", "Total Files Read", "Scanning Files".
    private func scans(_ profile: OperatorProfile?) -> [[String]] {
        guard let profile else { return [] }
        var details: [String: String] = [:]
        for (key, value) in profile.details { details[key.trimmingCharacters(in: CharacterSet(charactersIn: "'"))] = value }
        let own = details["Filename(s)"].map { [[details["Function"] ?? profile.name, $0, details["Total Files Read"] ?? "-", details["Scanning Files"] ?? "-"]] } ?? []
        return profile.children.flatMap(scans) + own
    }

    @Test func theProfileOfARunNamesWhatEachScanWasGivenAndThePlanBeforeItDoesNot() async throws {
        let scratch = try Scratch()
        let folder = scratch.file("pond data"), p = folder.path
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "id,name\n1,Dewey\n2,Louie\n".write(toFile: p + "/ducks.csv", atomically: true, encoding: .utf8)
        try "id;name\n1;Dewey\n2;Louie\n".write(toFile: p + "/semi.csv", atomically: true, encoding: .utf8)
        try "id,name\n1,Dewey\n".write(to: scratch.directory.appendingPathComponent("home/pond.csv"), atomically: true, encoding: .utf8)
        for month in 1...7 { try "day,seen\n2026-0\(month)-01,\(month)0\n".write(toFile: p + "/counts-2026-0\(month).csv", atomically: true, encoding: .utf8) }
        let instance = try await scratch.open()
        let session = try instance.newSession()
        func read(_ sql: String, sourceLocation: SourceLocation = #_sourceLocation) async -> [[String]] {
            let outcome = await session.run(sql, options: .readOnly, onProgress: nil)
            guard case .result(let handle) = outcome.status else { Issue.record("\(sql): \(outcome.status)", sourceLocation: sourceLocation); return [] }
            defer { handle.dispose() }
            return scans(handle.profile?.operators)
        }
        func make(_ sql: String) async { if case .failed(let error) = await session.run(sql, onProgress: nil).status { Issue.record("\(sql): \(error.message)") } }
        await make("COPY (SELECT range AS i FROM range(10)) TO '\(p)/a.parquet'")
        await make("COPY (SELECT range AS i FROM range(10)) TO '\(p)/z.csv.gz'")
        await make("COPY (SELECT range AS i FROM range(10)) TO '\(p)/j.json'")
        await make("COPY (SELECT range AS i, range % 2 AS k FROM range(10)) TO '\(p)/hive' (FORMAT parquet, PARTITION_BY (k))")
        await make("ATTACH '\(p)/other.duckdb' AS other")
        await make("CREATE TABLE other.t AS SELECT 1 AS x")
        await make("ATTACH ':memory:' AS files")
        await make("CREATE VIEW files.ducks AS FROM '\(p)/ducks.csv'")

        // One file, by its name and by a reader with options; compressed; Parquet; JSON; the home's ~ stays as it was written.
        #expect(await read("SELECT count(*) FROM '\(p)/ducks.csv'") == [["READ_CSV_AUTO", "\(p)/ducks.csv", "1", "-"]])
        #expect(await read("SELECT * FROM read_csv('\(p)/semi.csv', delim = ';', header = true)") == [["READ_CSV", "\(p)/semi.csv", "1", "-"]])
        #expect(await read("SELECT sum(i) FROM '\(p)/z.csv.gz'") == [["READ_CSV_AUTO", "\(p)/z.csv.gz", "1", "-"]])
        #expect(await read("SELECT sum(i) FROM '\(p)/a.parquet'") == [["PARQUET_SCAN", "\(p)/a.parquet", "1", "-"]])
        #expect(await read("SELECT sum(i) FROM read_parquet('\(p)/a.parquet')") == [["READ_PARQUET", "\(p)/a.parquet", "1", "-"]])
        #expect(await read("FROM '\(p)/j.json'") == [["READ_JSON_AUTO", "\(p)/j.json", "1", "-"]])
        #expect(await read("FROM '~/pond.csv'") == [["READ_CSV_AUTO", "~/pond.csv", "1", "-"]])
        // A pattern: as it was written, with the number of files it matched; not the files. Over more than five files: ", ..." after it.
        #expect(await read("SELECT count(*) FROM '\(p)/counts-2026-0[1-3].csv'") == [["READ_CSV_AUTO", "\(p)/counts-2026-0[1-3].csv", "3", "-"]])
        #expect(await read("SELECT count(*) FROM '\(p)/counts-*.csv'") == [["READ_CSV_AUTO", "\(p)/counts-*.csv, ...", "7", "-"]])
        #expect(await read("SELECT sum(i) FROM '\(p)/hive/**/*.parquet'") == [["PARQUET_SCAN", "\(p)/hive/**/*.parquet", "2", "-"]])
        // Folders that a filter passed over: only the files that were left, and "1/2".
        #expect(await read("SELECT sum(i) FROM read_parquet('\(p)/hive/**/*.parquet', hive_partitioning = true) WHERE k = 1") == [["READ_PARQUET", "\(p)/hive/k=1/data_0.parquet", "1", "1/2"]])
        // A list: every path up to the fifth, then "..."; the number says how many there were.
        let two = (1...2).map { "'\(p)/counts-2026-0\($0).csv'" }.joined(separator: ", "), seven = (1...7).map { "'\(p)/counts-2026-0\($0).csv'" }.joined(separator: ", ")
        #expect(await read("FROM read_csv([\(two)])") == [["READ_CSV", "\(p)/counts-2026-01.csv, \(p)/counts-2026-02.csv", "2", "-"]])
        #expect(await read("FROM read_csv([\(seven)])") == [["READ_CSV", (1...5).map { "\(p)/counts-2026-0\($0).csv" }.joined(separator: ", ") + ", ...", "7", "-"]])
        // Two files of one statement: a scan each. Through a view: the file under it.
        #expect(await read("SELECT a.name FROM '\(p)/ducks.csv' a JOIN '\(p)/semi.csv' b USING (id)").map { $0[1] }.sorted() == ["\(p)/ducks.csv", "\(p)/semi.csv"])
        #expect(await read("SELECT count(*) FROM files.ducks") == [["READ_CSV_AUTO", "\(p)/ducks.csv", "1", "-"]])
        #expect(await read("SUMMARIZE FROM '\(p)/ducks.csv'") == [["READ_CSV_AUTO", "\(p)/ducks.csv", "1", "-"]])
        // What names no file: a table of an attached database, a listing, DESCRIBE, the look into a file's form.
        for sql in ["SELECT count(*) FROM other.t", "SELECT count(*) FROM glob('\(p)/*')", "DESCRIBE FROM '\(p)/ducks.csv'", "FROM sniff_csv('\(p)/ducks.csv')", "SELECT count(*) FROM parquet_metadata('\(p)/a.parquet')"] {
            #expect(await read(sql).isEmpty, "\(sql)")
        }
        // A file read as one text is named, under a function that is no reading of rows.
        #expect(await read("SELECT count(*) FROM read_text('\(p)/ducks.csv')") == [["READ_TEXT", "\(p)/ducks.csv", "1", "-"]])
        // A statement that failed has no result, so no profile of its own; the session's last one is not of it either.
        _ = await read("SELECT count(*) FROM '\(p)/a.parquet'")
        let failed = await session.run("SELECT nope FROM '\(p)/ducks.csv'", options: .readOnly, onProgress: nil)
        if case .failed = failed.status {} else { Issue.record("\(failed.status)") }
        let last = scans(await session.lastProfile())
        #expect(!last.contains { $0[1].hasSuffix("ducks.csv") }, "\(last)")
        // The plan of a statement that has not run names no file, whatever is read.
        for sql in ["SELECT count(*) FROM '\(p)/ducks.csv'", "SELECT count(*) FROM '\(p)/counts-*.csv'", "FROM read_csv([\(two)])"] {
            let plan = await session.explain(sql, policy: .standard)
            #expect(plan != nil && scans(plan).isEmpty, "\(sql)")
        }
        session.close()
        await instance.close()
    }
}
