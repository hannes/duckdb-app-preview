// Full-text search (DuckDB's fts extension) is part of the engine: linked statically, like
// httpfs, so that the app can search its documentation without installing anything.
import Foundation
import Testing
@testable import DuckDBEngine

@Suite struct FullTextSearch {
    private static let documents = [
        (1, "Reading CSV files", "read_csv reads comma separated files, detects the delimiter and the types of the columns"),
        (2, "Window functions", "a window function computes a value over the rows around each row, such as a running total"),
        (3, "Full-text search", "create_fts_index builds an index over text columns and match_bm25 ranks the rows for a search"),
        (4, "Reading Parquet files", "read_parquet reads columns of Parquet files and skips row groups a filter rules out"),
        (5, "Importing data", "files in CSV, JSON and Parquet format are read directly; searching them needs no import"),
    ]

    private func run(_ session: Session, _ sql: String) async {
        let outcome = await session.run(sql, onProgress: nil)
        #expect(outcome.error == nil, "\(sql): \(outcome.error?.description ?? "")")
    }

    private func filled(_ session: Session) async {
        await run(session, "CREATE TABLE docs(id INTEGER, title VARCHAR, body VARCHAR)")
        for (id, title, body) in FullTextSearch.documents { await run(session, "INSERT INTO docs VALUES (\(id), \(sqlLiteral(title)), \(sqlLiteral(body)))") }
        await run(session, "PRAGMA create_fts_index('docs', 'id', 'title', 'body')")
    }

    /// The ids of the documents that match, best first.
    private func search(_ session: Session, _ words: String, readOnly: Bool = true) async throws -> [String] {
        let sql = "SELECT id FROM (SELECT id, fts_main_docs.match_bm25(id, \(sqlLiteral(words))) AS score FROM docs) WHERE score IS NOT NULL ORDER BY score DESC, id"
        let outcome = await session.run(sql, options: readOnly ? .readOnly : .standard, onProgress: nil)
        let handle = try #require(outcome.result, "\(sql): \(outcome.error?.description ?? "no rows")")
        defer { handle.dispose() }
        let page = try await handle.page(offset: 0, count: 100)
        return (0..<page.rowCount).map { page.text(row: $0, column: 0) ?? "" }
    }

    @Test func ftsIsBuiltInAndNothingIsInstalledForIt() async throws {
        let scratch = try Scratch()
        // Automatic installs are off and the extension directory is empty: what works here is linked.
        let instance = try await scratch.open()
        let session = try instance.newSession()
        #expect(try await scalar(session, "SELECT install_mode || ' ' || loaded::VARCHAR FROM duckdb_extensions() WHERE extension_name = 'fts'") == "STATICALLY_LINKED true")
        let listed = try await instance.extensions.list().first { $0.name == "fts" }
        #expect(listed?.state == .builtIn)
        #expect(try await scalar(session, "SELECT stem('searching', 'english')") == "search")
        await filled(session)
        #expect((try? FileManager.default.contentsOfDirectory(atPath: scratch.extensionDirectory.path))?.isEmpty ?? true)
        await instance.close()
    }

    @Test func anIndexIsBuiltAndSearchedWithBM25() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        await filled(session)
        // Words are stemmed ("reading" finds "reads" and "read"); the rarer word ("csv") counts for more.
        let found = try await search(session, "reading csv")
        #expect(found == ["1", "5", "4"], "\(found)")
        #expect(try await search(session, "window") == ["2"])
        #expect(try await search(session, "bm25 search").first == "3")
        #expect(try await search(session, "zebra").isEmpty)
        // The same search in a run that may write.
        #expect(try await search(session, "parquet", readOnly: false) == (try await search(session, "parquet")))
        // The scores are numbers that order the rows.
        let score = try #require(try await scalar(session, "SELECT fts_main_docs.match_bm25(id, 'window') FROM docs WHERE id = 2").flatMap { Double($0) })
        #expect(score > 0)
        await instance.close()
    }

    @Test func anIndexInADatabaseFileIsSearchedReadOnly() async throws {
        // The documentation pack: a DuckDB file with its index, made once, opened read-only.
        let scratch = try Scratch()
        let file = scratch.file("docs.duckdb")
        do {
            let instance = try await scratch.open(.file(file))
            await filled(try instance.newSession())
            await instance.close()
        }
        let instance = try await scratch.open(.file(file), readOnly: true)
        let session = try instance.newSession()
        #expect(try await search(session, "reading csv") == ["1", "5", "4"])
        await instance.close()
        // Attached to another database it is searched by a session that has made it its
        // current database: the index's macros name their tables by schema only
        // ("fts_main_docs.terms"), so from elsewhere they do not find them.
        let other = try await scratch.open()
        let attached = try other.newSession()
        await run(attached, "ATTACH \(sqlLiteral(file.path)) AS pack (READ_ONLY)")
        let qualified = "SELECT title FROM (SELECT title, pack.fts_main_docs.match_bm25(id, 'window') AS score FROM pack.docs) WHERE score IS NOT NULL"
        let elsewhere = await attached.runReadOnly(qualified)
        #expect(elsewhere.error?.message.contains("fts_main_docs") == true, "DuckDB's fts now finds its tables from another database: ARCHITECTURE.md can say so")
        await run(attached, "USE pack")
        let outcome = await attached.runReadOnly(qualified)
        let handle = try #require(outcome.result, "\(outcome.error?.description ?? "no rows")")
        #expect(try await handle.page(offset: 0, count: 1).text(row: 0, column: 0) == "Window functions")
        #expect(try await search(attached, "reading csv").first == "1")
        await other.close()
    }
}
