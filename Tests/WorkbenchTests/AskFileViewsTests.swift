// The files of a conversation as views for the SQL editor (AskFileViews.swift): their names, how a folder is grouped,
// paths as strings, a file dropped twice, a file no view can be made of, what an editor's session sees of them, and
// what the model is told of them, the files a question names, and which views a conversation is told of.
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
        // The views by what they read, under the names a person types.
        var files = database("files_2")
        files.schemas[0].tables = [CatalogTable(name: "ducks", kind: .view, columns: [], comment: "/pond/ducks.csv"), CatalogTable(name: "Odd Name", kind: .view, columns: [], comment: "/pond/counts-*.csv"),
                                   CatalogTable(name: "theirs", kind: .table, columns: [], comment: "/pond/x.csv"), CatalogTable(name: "bare", kind: .view, columns: [])]
        let names = AskFileViews.names(in: CatalogSnapshot(databases: [own, files, database("other")]))
        #expect(names == ["/pond/ducks.csv": "files_2.ducks", "/pond/counts-*.csv": "files_2.\"Odd Name\""])
        #expect(AskFileViews.covers("/pond/ducks.csv", views: names) && AskFileViews.covers("/pond", views: names) && !AskFileViews.covers("/pon", views: names) && !AskFileViews.covers("/pond/geese.csv", views: names))
        #expect(AskFileViews.sources(namedIn: "SELECT avg(x) FROM FILES_2.ducks", views: names) == ["/pond/ducks.csv"] && AskFileViews.sources(namedIn: "FROM ducks", views: names).isEmpty)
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

        // The model's own tools have the views among the tables, under the names a person types; the count of the database's tables is the database's.
        let tools = AskTools(instance: try #require(window.instance), session: try #require(window.instance).newSession(), syntax: window.engine.syntax, policy: AskPolicy.policy(from: .standard), knowledge: nil)
        #expect(await tools.contextSummary() == "Database \"window\": no tables yet.")
        let digest = await tools.schemaDigest()
        #expect(digest.contains("files.ducks (view) -- \(folder.path)/ducks.csv\n  id BIGINT  e.g. 1, 2, 3\n  name VARCHAR  e.g. Dewey, Louie, Huey") && digest.contains("files.counts (view) -- \(folder.path)/counts-*-*.csv"), "\(digest)")
        let listed = await tools.call(ToolCall(id: "l", name: ToolName.listTables, arguments: [:]))
        #expect(listed.text.contains("files.ponds (view): pond BIGINT, name VARCHAR -- \(folder.path)/ponds.csv") && !listed.text.contains("files.main."), "\(listed.text)")
        let described = await tools.call(ToolCall(id: "d", name: ToolName.describeTable, arguments: ["name": "files.ducks_2"]))
        #expect(described.text == "files.ducks_2 (view): \(other.path)\n- id BIGINT", "\(described.text)")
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

    /// The model is told the views' names and writes them itself; no statement is rewritten for showing.
    @Test func theModelIsToldTheViewsAndReadsThemByName() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let editor = try #require(window.selectedTab?.session)
        // The sample's two files, as the app's script makes them (smaller): Parquet, in a folder of their own.
        let folder = scratch.file("Demo/penguins")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let birds = "SELECT ['Adelie', 'Chinstrap', 'Gentoo'][1 + i % 3] AS species, ['Biscoe', 'Dream'][1 + i % 2] AS island, 3000 + i * 10 AS body_mass_g FROM range(60) t(i)"
        for name in AskSample.penguinFiles { _ = await rows(editor, "COPY (\(birds)) TO '\(folder.path)/\(name)'") }
        let files = AskSample.penguinFiles.map { folder.appendingPathComponent($0) }
        let counted = "SELECT species, count(*) AS n FROM files.penguins GROUP BY ALL ORDER BY species"
        let ask = conversation(window, MockScript([.call(ToolName.runQuery, ["sql": counted]), .say("Twenty of each.")]))
        let assistant = try #require(ask.assistant as? MockAssistant)
        let id = try #require(ask.trySample(AskSample(name: "the Palmer penguins", about: "", files: files, questions: AskSample.penguinQuestions)))
        await ask.waitUntilIdle()

        // What the model is asked: each file with the view it is, and the statements that read it by that name; the path once, as where it is from.
        let asked = try #require(assistant.requests.first)
        let path = files[0].path
        let lines = asked.question.components(separatedBy: "\n")
        #expect(lines[0] == "The person dropped 2 files on the window.")
        #expect(lines[3].hasPrefix("File \(path): Parquet, ") && lines[3].hasSuffix(". It is the view files.penguins."), "\(lines[3])")
        #expect(lines[4] == "  Look at it with: FROM files.penguins LIMIT 5  (columns: DESCRIBE FROM files.penguins)")
        #expect(lines[5] == "  The first look in ONE statement (rows, and per column type, min, max, distinct values, NULLs): SELECT column_name, column_type, min, max, approx_unique, null_percentage, count FROM (SUMMARIZE FROM files.penguins)")
        #expect(lines[6].hasSuffix(". It is the view files.penguins_raw.") && lines[7] == "  Look at it with: FROM files.penguins_raw LIMIT 5  (columns: DESCRIBE FROM files.penguins_raw)")
        #expect(asked.question.components(separatedBy: path).count == 2, "the path stands more than once in the question")
        // The context: the same block, and the views among the tables with their columns; no "file ...: query it with FROM '<path>'" beside them.
        #expect(asked.context.contains("files.penguins (view) -- \(path)\n  species VARCHAR  e.g. Adelie, Chinstrap, Gentoo\n  island VARCHAR") && asked.context.contains("files.penguins_raw (view) -- "))
        #expect(!asked.context.contains("query it with FROM") && !asked.context.contains("FROM '") && asked.context.hasPrefix("Database \"memory\": no tables yet.\n"), "\(asked.context)")
        // (The same text without views is what it always was: every file by its path.)
        let plain = AskFileFacts.block(for: [path], home: "/nowhere")
        #expect(plain.contains("  Look at it with: FROM '\(path)' LIMIT 5  (columns: DESCRIBE FROM '\(path)')\n") && !plain.contains("view"))

        // The model's statement names the view: it runs as written, and the rows are the file's.
        let turn = try #require(ask.turns.first { $0.id == id })
        let step = try #require(turn.steps.first { $0.kind == .query })
        #expect(turn.state == .finished && step.sql == counted && step.written == nil && !step.isError, "\(turn)")
        #expect(step.seen == "Result r1: 3 rows.\nspecies (VARCHAR) | n (BIGINT)\nAdelie | 20\nChinstrap | 20\nGentoo | 20", "\(step.seen ?? "")")
        #expect(turn.dataBlocks.map(\.sql) == [counted] && turn.dataBlocks.first?.rowCount == 3)
        // By its path the file reads the same rows, as before.
        let tools = AskTools(instance: try #require(window.instance), session: try #require(window.instance).newSession(), syntax: window.engine.syntax, policy: AskPolicy.policy(from: .standard), knowledge: nil)
        let byPath = await tools.call(ToolCall(id: "p", name: ToolName.runQuery, arguments: ["sql": "SELECT species, count(*) AS n FROM '\(path)' GROUP BY ALL ORDER BY species"]))
        #expect(byPath.text == step.seen, "\(byPath.text)")
        // A follow-up: the views are still what there is, and the earlier statement goes along as it was written.
        ask.ask("and per island?")
        await ask.waitUntilIdle()
        let next = try #require(assistant.requests.last)
        #expect(next.question == "and per island?" && next.context == asked.context && next.history.last?.steps.first?.arguments["sql"] == counted)
        await window.close()
    }

    @Test func aFileWithoutAViewIsSaidByItsPathAndAFolderSaysWhichFileIsWhichView() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let folder = try pond(scratch)
        // Called Parquet and is none: no view can be made of it. Beside it a folder.
        let broken = scratch.file("broken.parquet")
        try write("this is no parquet file at all, whatever it is called", broken)
        let ask = conversation(window, MockScript([.say("Looked.")]))
        let assistant = try #require(ask.assistant as? MockAssistant)
        ask.investigate([broken, folder])
        await ask.waitUntilIdle()
        let asked = try #require(assistant.requests.first)
        // The file: exactly the lines it always had.
        #expect(asked.question.contains(AskFileFacts.fromHome(AskFileFacts.facts(of: broken.path).lines, home: ask.homeInEffect)) && !asked.question.contains("broken.parquet: Parquet, 1 KB (53 bytes), changed \(ISO8601DateFormatter().string(from: Date()).prefix(10)). It is"))
        #expect(asked.context.contains("file broken.parquet: query it with FROM '\(broken.path)'"))
        // The folder: each file and the series with its view; one of them and the reading of all files by their pattern as before.
        for line in ["  2 files counts-#-#.csv (counts-2026-01.csv … counts-2026-02.csv, 1 KB together): the view files.counts", "  ducks.csv (1 KB): the view files.ducks", "  ponds.csv (1 KB): the view files.ponds",
                     "  Read with: one file: FROM '\(folder.path)/counts-2026-01.csv' LIMIT 5; all of that kind: FROM files.counts",
                     "(SUMMARIZE FROM files.counts)"] { #expect(asked.context.contains(line), "\(line)\n\(asked.context)") }
        #expect(!asked.context.contains("folder pond data: query it with"))
        await window.close()
    }

    @Test func theAdviceUnderAnErrorStillGivesTheReaderWithOptionsAndTheFilesPath() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        // Amounts with a decimal comma: text, as DuckDB reads the file plainly.
        let invoices = scratch.file("invoices.csv")
        try write("id;amount\n1;12,50\n2;7,25\n3;1.116,95\n", invoices)
        let ask = conversation(window)
        ask.investigate([invoices])
        await ask.waitUntilIdle()
        let tools = AskTools(instance: try #require(window.instance), session: try #require(window.instance).newSession(), syntax: window.engine.syntax, policy: AskPolicy.policy(from: .standard), knowledge: nil)
        tools.homeDirectory = "/nowhere"
        let failed = await tools.call(ToolCall(id: "c", name: ToolName.runQuery, arguments: ["sql": "SELECT sum(amount::DOUBLE) FROM files.invoices"]))
        #expect(failed.isError && failed.text.contains("Or read the file so that the column comes as a number: read_csv('\(invoices.path)', decimal_separator = ','"), "\(failed.text)")
        // And the file read that way, by its path, as the advice gives it.
        let read = await tools.call(ToolCall(id: "r", name: ToolName.runQuery, arguments: ["sql": "SELECT sum(amount) AS total FROM read_csv('\(invoices.path)', decimal_separator = ',', thousands = '.')"]))
        #expect(!read.isError && read.text.hasSuffix("1136.70") || read.text.hasSuffix("1136.7"), "\(read.text)")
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

/// A file a question names is a view as a dropped one is, and each conversation is told the views of its own files.
@Suite(.serialized) @MainActor struct AFileAQuestionNamesIsAView {
    private func pond(_ scratch: QAScratch) throws -> URL {
        let folder = scratch.file("pond data")
        try write("id,name,pond\n1,Dewey,3\n2,Louie,4\n3,Huey,3\n", folder.appendingPathComponent("ducks.csv"))
        try write("pond,name\n3,North\n4,South\n", folder.appendingPathComponent("ponds.csv"))
        for month in 1...2 { try write("day,seen\n2026-0\(month)-01,\(month)0\n", folder.appendingPathComponent("counts-2026-0\(month).csv")) }
        return folder
    }

    private func views(_ instance: Instance?) async throws -> [String] {
        let catalog = try await #require(instance).catalog.snapshot()
        return catalog.databases.first { $0.name == "files" }?.schemas.flatMap(\.tables).map(\.name).sorted() ?? []
    }

    @Test func aNamedFileIsToldAsADroppedOneIsAndKeepsItsViewInAFollowUp() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let ducks = try pond(scratch).appendingPathComponent("ducks.csv")
        let counted = "SELECT count(*) AS n FROM files.ducks"
        let ask = conversation(window, MockScript([.call(ToolName.runQuery, ["sql": counted]), .say("Three.")]))
        let assistant = try #require(ask.assistant as? MockAssistant)
        let question = "how many ducks are in '\(ducks.path)'?"
        let id = try #require(ask.ask(question))
        await ask.waitUntilIdle()
        #expect(try await views(window.instance) == ["ducks"])
        let asked = try #require(assistant.requests.first)
        // The words are those of a dropped file: the same block, with the view.
        let block = AskFileFacts.block(for: [ducks.path], home: ask.homeInEffect, views: [ducks.path: "files.ducks"])
        #expect(asked.question.hasPrefix(question + "\n\n" + block), "\(asked.question)")
        #expect(block.contains(". It is the view files.ducks.\n  Look at it with: FROM files.ducks LIMIT 5  (columns: DESCRIBE FROM files.ducks)"), "\(block)")
        #expect(asked.context.contains("files.ducks (view) -- \(ducks.path)\n  id BIGINT"), "\(asked.context)")
        // The statement that names the view runs, and an editor tab reads the same view.
        let step = try #require(ask.turns.first { $0.id == id }?.steps.first { $0.kind == .query })
        #expect(step.sql == counted && !step.isError && step.seen?.hasSuffix("\n3") == true, "\(step.seen ?? "")")
        #expect(await rows(try #require(window.selectedTab?.session), "SELECT name FROM files.ducks ORDER BY id LIMIT 1") == [["Dewey"]])
        // A follow-up that names nothing: the file goes along as it does, by its view, which is still among the tables.
        ask.ask("and per pond?")
        await ask.waitUntilIdle()
        let next = try #require(assistant.requests.last)
        #expect(next.question == "and per pond?" + asked.question.dropFirst(question.count) && next.context == asked.context, "\(next.question)")
        // Named again: the same view.
        ask.ask("show \(ducks.path.replacingOccurrences(of: " ", with: "\\ ")) and '\(ducks.path)' again")
        await ask.waitUntilIdle()
        #expect(try await views(window.instance) == ["ducks"])
        #expect(try #require(assistant.requests.last).question.contains(". It is the view files.ducks."))
        await window.close()
    }

    @Test func aNamedFolderIsGroupedAsADroppedOne() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let folder = try pond(scratch)
        let ask = conversation(window, MockScript([.say("Looked.")]))
        let assistant = try #require(ask.assistant as? MockAssistant)
        ask.ask("what is in \"\(folder.path)\"?")
        await ask.waitUntilIdle()
        #expect(try await views(window.instance) == ["counts", "ducks", "ponds"])
        let asked = try #require(assistant.requests.first)
        for line in ["  2 files counts-#-#.csv (counts-2026-01.csv … counts-2026-02.csv, 1 KB together): the view files.counts", "  ducks.csv (1 KB): the view files.ducks", "  ponds.csv (1 KB): the view files.ponds",
                     "all of that kind: FROM files.counts"] { #expect(asked.question.contains(line), "\(line)\n\(asked.question)") }
        #expect(asked.question.contains(AskFileFacts.block(for: [folder.path], home: ask.homeInEffect, views: await ask.fileViewNames())))
        #expect(asked.context.contains("files.counts (view) -- ") && asked.context.contains("files.ponds (view) -- "))
        await window.close()
    }

    /// What is not a file that is there gets no view: a pattern, an address on the network, a path with nothing at it.
    @Test func aPatternARemoteAddressAndAFileThatIsNotThereGetNoView() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let folder = try pond(scratch)
        let ask = conversation(window, MockScript([.say("Looked.")]))
        let assistant = try #require(ask.assistant as? MockAssistant)
        let question = "sum seen over '\(folder.path)/counts-*.csv', https://example.org/data/ducks.csv, s3://pond/ducks.parquet and '\(folder.path)/geese.csv'"
        #expect(AskFileFacts.paths(in: question, home: ask.homeInEffect).isEmpty)
        ask.ask(question)
        await ask.waitUntilIdle()
        #expect(try await views(window.instance).isEmpty && ask.ownFiles.isEmpty)
        let asked = try #require(assistant.requests.first)
        #expect(asked.question == question && !asked.context.contains("view"), "\(asked.question)\n\(asked.context)")
        await window.close()
    }

    @Test func aNamedFileNoViewCanBeMadeOfIsSaidByItsPathAsBefore() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let broken = scratch.file("broken.parquet")
        try write("this is no parquet file at all, whatever it is called", broken)
        let ask = conversation(window, MockScript([.say("It is not what its name says.")]))
        let assistant = try #require(ask.assistant as? MockAssistant)
        let question = "what is in \(broken.path)?"
        let id = try #require(ask.ask(question))
        await ask.waitUntilIdle()
        #expect(try await views(window.instance).isEmpty)
        let asked = try #require(assistant.requests.first)
        #expect(asked.question.hasPrefix(question + "\n\n" + AskFileFacts.block(for: [broken.path], home: ask.homeInEffect)) && !asked.question.contains("view") && !asked.context.contains("(view)"), "\(asked.question)")
        #expect(ask.turns.first { $0.id == id }?.state == .finished)
        await window.close()
    }

    @Test func aConversationIsToldTheViewsOfItsOwnFilesOnly() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let folder = try pond(scratch)
        let ducks = folder.appendingPathComponent("ducks.csv"), ponds = folder.appendingPathComponent("ponds.csv")
        let first = conversation(window, MockScript([.say("Looked.")]))
        let one = try #require(first.assistant as? MockAssistant)
        first.ask("what is in '\(ducks.path)'?")
        await first.waitUntilIdle()
        // A second conversation of the same window, with a file of its own: one dropped, where the first's was named.
        let second = window.newConversation()
        let two = MockAssistant(library: MockModelLibrary(ready: ["slide-rule-12b"]), fallback: MockScript([.call(ToolName.listTables, [:]), .say("Looked.")]))
        second.assistant = two
        second.knowledge = InMemoryKnowledgeSource()
        second.usesToolSession = true
        second.model = { MockModelLibrary.catalogue[1] }
        second.ask("which tables are there?")
        await second.waitUntilIdle()
        #expect(try #require(two.requests.last).context.contains("view") == false, "\(two.requests.last?.context ?? "")")
        let listed = try #require(second.turns.last?.steps.first { $0.kind != .thought })
        #expect(!(listed.seen ?? listed.outcome ?? "").contains("ducks"), "\(listed)")
        second.investigate([ponds])
        await second.waitUntilIdle()
        let asked = try #require(two.requests.last)
        #expect(asked.context.contains("files.ponds (view) -- ") && !asked.context.contains("ducks"), "\(asked.context)")
        #expect(second.ownFiles == [ponds.path] && first.ownFiles == [ducks.path])
        // The first, asked again, is told its own and not the second's; the editor sees both.
        first.ask("and how many?")
        await first.waitUntilIdle()
        let again = try #require(one.requests.last)
        #expect(again.context.contains("files.ducks (view) -- ") && !again.context.contains("ponds"), "\(again.context)")
        #expect(try await views(window.instance) == ["ducks", "ponds"])
        // The catalog cut to the files of one: a folder stands for what is in it; other databases are left alone.
        let catalog = try await #require(window.instance).catalog.snapshot()
        let names = { (snapshot: CatalogSnapshot) in snapshot.databases.first { $0.name == "files" }?.schemas.flatMap(\.tables).map(\.name).sorted() ?? [] }
        #expect(names(AskFileViews.only([folder.path], in: catalog)) == ["ducks", "ponds"] && names(AskFileViews.only([ponds.path], in: catalog)) == ["ponds"] && names(AskFileViews.only([], in: catalog)).isEmpty)
        #expect(AskFileViews.only([], in: catalog).databases.filter { $0.name != "files" } == catalog.databases.filter { $0.name != "files" })
        await window.close()
    }

    /// A conversation set up as the command line sets one up (no window, results not kept, a home given): a question
    /// that names a file leads to the Files block with the view, with the agent and with the fixed steps.
    @Test func theCommandLinesConversationGetsTheViewOfANamedFile() async throws {
        for agent in [true, false] {
            let scratch = try QAScratch()
            let ducks = try pond(scratch).appendingPathComponent("ducks.csv")
            var options = InstanceOptions()
            options.autoinstallExtensions = false
            options.extensionDirectory = scratch.file("extensions")
            let instance = try await scratch.engine.open(.memory, options: options)
            let conversation = AskConversationModel()
            let assistant = MockAssistant(library: MockModelLibrary(ready: ["slide-rule-12b"]), fallback: MockScript([.say("Three.")]))
            conversation.assistant = assistant
            conversation.usesToolSession = agent
            conversation.model = { MockModelLibrary.catalogue[1] }
            conversation.keepsResults = false
            conversation.maxToolCalls = 12
            conversation.homeDirectory = scratch.file("home").path
            conversation.attach(instance, syntax: scratch.engine.syntax, persistence: nil)
            let question = "how many rows has '\(ducks.path)'?"
            #expect(conversation.ask(question) != nil)
            await conversation.waitUntilIdle()
            #expect(try await views(instance) == ["ducks"], "agent: \(agent)")
            if agent {
                let asked = try #require(assistant.requests.first)
                #expect(asked.question.hasPrefix(question + "\n\nFiles (looked at by the app") && asked.question.contains(". It is the view files.ducks.\n  Look at it with: FROM files.ducks LIMIT 5"), "\(asked.question)")
                #expect(asked.context.contains("files.ducks (view) -- \(ducks.path)"))
            }
            await instance.close()
        }
    }
}
