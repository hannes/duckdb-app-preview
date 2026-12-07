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
