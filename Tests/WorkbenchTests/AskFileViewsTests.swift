// The files of a conversation as views for the SQL editor (AskFileViews.swift): their names, how a folder is grouped,
// paths as strings, a file dropped twice, a file no view can be made of, what an editor's session sees of them, and
// that the model is told nothing new.
import Assistant
import DuckDBEngine
import Foundation
import Testing
@testable import Workbench

@MainActor
private func conversation(_ window: DatabaseWindowModel, _ script: MockScript = MockScript([.say("It is data.")])) -> AskConversationModel {
    let ask = window.ask
    ask.assistant = MockAssistant(library: MockModelLibrary(ready: ["slide-rule-12b"]), fallback: script)
    ask.knowledge = InMemoryKnowledgeSource()
    ask.usesToolSession = true
    ask.model = { MockModelLibrary.catalogue[1] }
    return ask
}

@MainActor
private func rows(_ session: Session, _ sql: String) async -> [[String]] {
    switch await session.run(sql, onProgress: nil).status {
    case .result(let handle):
        defer { handle.dispose() }
        guard let page = try? await handle.page(offset: 0, count: 200) else { return [["no page"]] }
        return (0..<page.rowCount).map { row in handle.columns.indices.map { page.text(row: row, column: $0) ?? "NULL" } }
    case .failed(let error): return [["error: \(error.message)"]]
    default: return []
    }
}

private func write(_ text: String, _ url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try text.write(to: url, atomically: true, encoding: .utf8)
}

@Suite struct TheNamesOfTheViewsOfFiles {
    @Test func aFilesNameBecomesAnIdentifierThatNeedsNoQuotes() {
        #expect(AskFileViews.name(for: "penguins.parquet") == "penguins")
        #expect(AskFileViews.name(for: "penguins_raw.parquet") == "penguins_raw")
        #expect(AskFileViews.name(for: "ais-2025-06-30.csv.zst") == "ais_2025_06_30")
        #expect(AskFileViews.name(for: "Q3 Sales (final).CSV") == "q3_sales_final")
        #expect(AskFileViews.name(for: "my.data.v2.json") == "my_data_v2")
        // No digit first, no keyword, never nothing; letters of any alphabet stay.
        #expect(AskFileViews.name(for: "2024.csv") == "file_2024")
        #expect(AskFileViews.name(for: "Order.csv") == "order_file" && AskFileViews.name(for: "select.parquet") == "select_file")
        #expect(AskFileViews.name(for: "---.csv") == "file" && AskFileViews.name(for: "Zähler Übersicht.csv") == "zähler_übersicht")
        #expect(AskFileViews.name(for: "sea-data") == "sea_data")
        for name in ["penguins", "ais_2025_06_30", "q3_sales_final", "file_2024", "order_file", "zähler_übersicht"] { #expect(AskSQL.identifier(name) == name) }
    }

    @Test func aNameThatIsTakenGetsANumber() {
        #expect(AskFileViews.unique("ducks", taken: []) == "ducks")
        #expect(AskFileViews.unique("ducks", taken: ["ducks"]) == "ducks_2" && AskFileViews.unique("ducks", taken: ["ducks", "ducks_2"]) == "ducks_3")
    }

    @Test func aPathIsAStringWithItsQuotesDoubledAndNothingOfItAPattern() {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("views-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let odd = scratch.appendingPathComponent("o'neill [2024]/what?*.csv")
        try? write("a,b\n1,2\n", odd)
        let plan = AskFileViews.plans(for: [odd.path]).first
        #expect(plan?.source == odd.path && plan?.name == "what")
        #expect(plan?.from == "'\(scratch.path)/o''neill [[]2024]/what[?][*].csv'" && plan?.byKind == "read_csv(\(plan?.from ?? ""))")
        #expect(AskFileViews.create("what", in: "files", from: plan?.from ?? "") == "CREATE VIEW files.main.what AS FROM '\(scratch.path)/o''neill [[]2024]/what[?][*].csv'")
        #expect(AskFileViews.comment("what", in: "files", source: odd.path) == "COMMENT ON VIEW files.main.what IS '\(scratch.path)/o''neill [2024]/what?*.csv'")
        #expect(AskFileViews.attach("files") == "ATTACH ':memory:' AS files (READ_WRITE)")
    }

    @Test func aFolderIsGroupedAsTheFilesBlockGroupsIt() throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("views-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        // A series alone in its folder: one view over the pattern, by the folder's name.
        let harbour = scratch.appendingPathComponent("Harbour Data")
        for day in 1...3 { try write("mmsi,sog\n1,2\n", harbour.appendingPathComponent("ais-2025-06-0\(day).csv")) }
        try write("notes", harbour.appendingPathComponent("README.txt"))
        var plans = AskFileViews.plans(for: [harbour.path])
        #expect(plans.map(\.name) == ["harbour_data"] && plans.map(\.source) == ["\(harbour.path)/ais-*-*-*.csv"] && plans[0].from == "'\(harbour.path)/ais-*-*-*.csv'")
        // Files that are each a table of their own: a view each, by the file's name. A series beside them: by what its names share.
        let lego = scratch.appendingPathComponent("lego")
        try write("id,name\n1,x\n", lego.appendingPathComponent("sets.csv"))
        try write("id,color\n1,red\n", lego.appendingPathComponent("colors.csv"))
        for part in 1...2 { try write("id,part\n1,2\n", lego.appendingPathComponent("parts_\(part).csv")) }
        plans = AskFileViews.plans(for: [lego.path])
        #expect(Set(plans.map(\.name)) == ["sets", "colors", "parts"] && plans.count == 3, "\(plans)")
        #expect(plans.first { $0.name == "parts" }?.source == "\(lego.path)/parts_*.csv" && plans.first { $0.name == "sets" }?.source == "\(lego.path)/sets.csv")
        // The same file by itself and in its folder is one view; what DuckDB does not read as data has none.
        plans = AskFileViews.plans(for: [lego.appendingPathComponent("sets.csv").path, lego.path, harbour.appendingPathComponent("README.txt").path, scratch.appendingPathComponent("gone.csv").path])
        #expect(plans.count == 3 && plans[0].name == "sets")
        // Data in the folders below: one view over all of it, by the folder's name.
        let hive = scratch.appendingPathComponent("trips")
        for year in [2023, 2024] { try write("a\n1\n", hive.appendingPathComponent("year=\(year)/part-0.csv")) }
        plans = AskFileViews.plans(for: [hive.path])
        #expect(plans.map(\.name) == ["trips"] && plans.map(\.source) == ["\(hive.path)/**/*.csv"])
        // A workbook only when DuckDB reads workbooks already.
        let book = scratch.appendingPathComponent("budget.xlsx")
        try write("PK", book)
        #expect(AskFileViews.plans(for: [book.path]).isEmpty)
        #expect(AskFileViews.plans(for: [book.path], excel: true).map(\.from) == ["read_xlsx('\(book.path)')"])
    }

    @Test func theDatabaseOfTheViewsIsCalledFilesUnlessThatIsTaken() {
        func database(_ name: String, path: String? = nil, main: Bool = false, schemas: [String] = ["main"]) -> CatalogDatabase {
            CatalogDatabase(name: name, path: path, isReadOnly: false, isMain: main, schemas: schemas.map { CatalogSchema(name: $0, tables: []) })
        }
        let own = database("memory", main: true)
        #expect(AskFileViews.database(in: CatalogSnapshot(databases: [own])) == ("files", false))
        #expect(AskFileViews.database(in: CatalogSnapshot(databases: [own, database("files")])) == ("files", true))
        // A file of the person's that is attached as files, a schema of theirs of that name, their own database of that name: passed over.
        #expect(AskFileViews.database(in: CatalogSnapshot(databases: [own, database("Files", path: "/data/files.duckdb")])) == ("files_2", false))
        #expect(AskFileViews.database(in: CatalogSnapshot(databases: [database("memory", main: true, schemas: ["main", "files"])])) == ("files_2", false))
        #expect(AskFileViews.database(in: CatalogSnapshot(databases: [database("files", main: true)])) == ("files_2", false))
        #expect(AskFileViews.database(in: CatalogSnapshot(databases: [own, database("files", path: "/data/files.duckdb"), database("files_2")])) == ("files_2", true))
        // What the model's tools see of the catalog has no such database.
        let seen = AskFileViews.withoutViews(CatalogSnapshot(databases: [own, database("files"), database("files_2"), database("other"), database("files_x")]))
        #expect(seen.databases.map(\.name) == ["memory", "other", "files_x"])
    }
}

@Suite(.serialized) @MainActor struct TheFilesOfAConversationAreViewsInTheEditor {
    private func pond(_ scratch: QAScratch) throws -> URL {
        let folder = scratch.file("pond data")
        try write("id,name,pond\n1,Dewey,3\n2,Louie,4\n3,Huey,3\n", folder.appendingPathComponent("ducks.csv"))
        try write("pond,name\n3,North\n4,South\n", folder.appendingPathComponent("ponds.csv"))
        for month in 1...2 { try write("day,seen\n2026-0\(month)-01,\(month)0\n", folder.appendingPathComponent("counts-2026-0\(month).csv")) }
        return folder
    }

    private func views(_ window: DatabaseWindowModel, in database: String = "files") async throws -> [String] {
        let catalog = try await #require(window.instance).catalog.snapshot()
        return catalog.databases.first { $0.name == database }?.schemas.flatMap(\.tables).map(\.name) ?? []
    }

    @Test func aDroppedFileIsAViewThatAnEditorTabReads() async throws {
        let scratch = try QAScratch()
        let file = scratch.file("window.duckdb")
        let window = try await scratch.window(.file(file))
        let folder = try pond(scratch)
        let ask = conversation(window)
        let assistant = try #require(ask.assistant as? MockAssistant)
        var refreshes = 0
        let told = ask.onCatalogMayHaveChanged
        ask.onCatalogMayHaveChanged = { refreshes += 1; told?() }

        ask.investigate([folder.appendingPathComponent("ducks.csv")])
        await ask.waitUntilIdle()
        await ask.waitForFileViews()
        // The sidebar's catalog has it without anybody refreshing it.
        await window.waitForCatalog()
        #expect(refreshes == 1)
        let files = try #require(window.catalog.databases.first { $0.name == "files" })
        #expect(files.schemas.flatMap(\.tables).map(\.name) == ["ducks"] && files.schemas[0].tables[0].kind == .view && files.schemas[0].tables[0].comment == "\(folder.path)/ducks.csv")
        // A query tab is a session of its own: FROM files.ducks has the file's rows there.
        let editor = try #require(window.selectedTab?.session)
        #expect(await rows(editor, "SELECT name FROM files.ducks ORDER BY id") == [["Dewey"], ["Louie"], ["Huey"]])
        #expect(await rows(window.newTab().session!, "SELECT count(*) FROM files.ducks") == [["3"]])

        // The same file again: no second view, and nothing to tell the sidebar.
        ask.investigate([folder.appendingPathComponent("ducks.csv")])
        await ask.waitUntilIdle()
        await ask.waitForFileViews()
        #expect(try await views(window) == ["ducks"] && refreshes == 1)

        // The folder: the file that has its view keeps it, the other file and the series get theirs.
        ask.investigate([folder])
        await ask.waitUntilIdle()
        await ask.waitForFileViews()
        #expect(try await views(window) == ["counts", "ducks", "ponds"] && refreshes == 2)
        #expect(await rows(editor, "SELECT sum(seen) FROM files.counts") == [["30"]])
        #expect(await rows(editor, "SELECT d.name, p.name FROM files.ducks d JOIN files.ponds p USING (pond) ORDER BY d.id LIMIT 1") == [["Dewey", "North"]])

        // Another file of the same name is another view.
        let other = scratch.file("elsewhere/Ducks.csv")
        try write("id\n7\n", other)
        ask.investigate([other])
        await ask.waitUntilIdle()
        await ask.waitForFileViews()
        #expect(try await views(window) == ["counts", "ducks", "ducks_2", "ponds"])
        #expect(await rows(editor, "FROM files.ducks_2") == [["7"]])

        // The model was told about the files as it always was: nothing about views or their database.
        for request in assistant.requests {
            #expect(!request.context.contains("files.") && !request.question.contains("files.ducks") && !request.context.lowercased().contains("view "), "\(request.context)")
            #expect(request.context.hasPrefix("Database \"window\": no tables yet."), "\(request.context)")
        }
        let tools = AskTools(instance: try #require(window.instance), session: try #require(window.instance).newSession(), syntax: window.engine.syntax, policy: AskPolicy.policy(from: .standard), knowledge: nil)
        #expect(await tools.contextSummary() == "Database \"window\": no tables yet.")
        #expect(await tools.schemaDigest().contains("ducks") == false)
        // Its statements only read: it cannot make or drop a view there, and may read one.
        for statement in ["CREATE VIEW files.mine AS SELECT 1", "DROP VIEW files.ducks", "DETACH files"] {
            let refused = await tools.call(ToolCall(id: UUID().uuidString, name: ToolName.runQuery, arguments: ["sql": statement]))
            #expect(refused.isError, "\(statement): \(refused.text)")
        }
        #expect(try await views(window) == ["counts", "ducks", "ducks_2", "ponds"])

        // Removing the file from the conversation leaves the view to the editor; closing the window ends it, and the person's file has none of it.
        ask.removeSubject(try #require(ask.subjects.first))
        #expect(try await views(window) == ["counts", "ducks", "ducks_2", "ponds"])
        await window.close()
        let again = try await scratch.window(.file(file))
        #expect(try await #require(again.instance).catalog.snapshot().databases.map(\.name) == ["window"])
        await again.close()
    }

    @Test func aFileNoViewCanBeMadeOfDoesNotStopTheDrop() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let ask = conversation(window, MockScript([.say("It is not what its name says.")]))
        // Called Parquet and is none; and a good file beside it.
        let broken = scratch.file("broken.parquet"), good = scratch.file("good.csv")
        try write("this is no parquet file at all, whatever it is called", broken)
        try write("a\n1\n", good)
        let id = try #require(ask.investigate([broken, good]))
        await ask.waitUntilIdle()
        await ask.waitForFileViews()
        let turn = try #require(ask.turns.first { $0.id == id })
        #expect(turn.state == .finished && turn.answer == "It is not what its name says." && turn.steps.allSatisfy { !$0.isError }, "\(turn)")
        #expect(ask.subjects.map(\.name) == ["broken.parquet", "good.csv"])
        #expect(try await views(window) == ["good"])
        let outcome = await AskFileViews.make(for: [broken.path, good.path, scratch.file("gone.csv").path], in: try #require(window.instance))
        #expect(outcome == AskFileViews.Outcome(database: "files", made: [], kept: ["good"], failed: [broken.path]))
        await window.close()
    }

    @Test func aWindowWhoseDatabaseIsReadOnlyOrHasSomethingCalledFilesGetsThemToo() async throws {
        let scratch = try QAScratch()
        let file = scratch.file("files.duckdb")
        var window = try await scratch.window(.file(file))
        let folder = try pond(scratch)
        _ = await rows(try #require(window.selectedTab?.session), "CREATE TABLE mine AS SELECT 1 AS i")
        await window.close()
        // The window's own database is called files, and is open read-only: the views are in files_2.
        window = DatabaseWindowModel(engine: scratch.engine, location: .file(file), options: { var options = scratch.options; options.readOnly = true; return options }(), store: scratch.tabStore)
        try await window.open()
        let ask = conversation(window)
        ask.investigate([folder.appendingPathComponent("ponds.csv")])
        await ask.waitUntilIdle()
        await ask.waitForFileViews()
        #expect(try await views(window, in: "files_2") == ["ponds"])
        #expect(await rows(try #require(window.selectedTab?.session), "SELECT count(*) FROM files_2.ponds") == [["2"]])
        await window.close()
    }

    @Test func twoConversationsThatDropAtOnceShareTheDatabaseAndKeepTheirNames() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let instance = try #require(window.instance)
        let one = scratch.file("a/ducks.csv"), two = scratch.file("b/ducks.csv")
        try write("id\n1\n", one)
        try write("id\n2\n", two)
        async let first = AskFileViews.make(for: [one.path], in: instance)
        async let second = AskFileViews.make(for: [two.path], in: instance)
        let outcomes = await [first, second]
        #expect(outcomes.allSatisfy { $0.database == "files" && $0.failed.isEmpty } && Set(outcomes.flatMap(\.made)) == ["ducks", "ducks_2"], "\(outcomes)")
        await window.close()
    }
}
