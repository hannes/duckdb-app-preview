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
        #expect(plans.map(\.name) == ["harbour_data"] && plans.map(\.source) == ["\(harbour.path)/ais-*-*-*.csv"] && plans[0].from == "'\(harbour.path)/ais-[0-9]*-[0-9]*-[0-9]*.csv'")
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

/// A named pipe, a device, a socket: opening one waits for whoever writes to it, for ever.
@Suite(.serialized) @MainActor struct WhatIsNoFileIsNeverOpened {
    private func pipe(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(mkfifo(url.path, 0o600) == 0)
    }

    @Test(.timeLimit(.minutes(1))) func aPipeHasNoKindNoViewAndIsNotCountedInItsFolder() async throws {
        let scratch = try QAScratch()
        let pipe = scratch.file("pond/pipe.csv")
        try self.pipe(pipe)
        try write("id\n1\n", scratch.file("pond/ducks.csv"))
        let facts = AskFileFacts.facts(of: pipe.path)
        #expect(facts.exists && facts.kind == .unknown)
        #expect(AskFileFacts.facts(of: "/dev/zero").kind == .unknown)
        #expect(AskFileViews.plans(for: [pipe.path]).isEmpty)
        #expect(AskFileViews.plans(for: [scratch.file("pond").path]).map(\.name) == ["ducks"])
        #expect(!AskSubject.isReadable(pipe))
        #expect(OpenedItem.kind(of: pipe) == .data)
        #expect(throws: AskArchive.Failure.self) { try AskArchive.list(scratch.file("pond/pipe.csv").path) }
        let zip = scratch.file("pond/pipe.zip")
        try self.pipe(zip)
        #expect(throws: AskArchive.Failure.self) { try AskArchive.list(zip.path) }
    }

    @Test(.timeLimit(.minutes(1))) func aPipeThatIsDroppedOrNamedEndsTheTurnAndTheNextOneIsAnswered() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let pipe = scratch.file("pond/pipe.csv")
        try self.pipe(pipe)
        try write("id\n1\n", scratch.file("pond/ducks.csv"))
        let ask = conversation(window)
        ask.investigate([pipe])
        await ask.waitUntilIdle()
        ask.ask("what is in '\(pipe.path)'?")
        await ask.waitUntilIdle()
        // The folder it is in: the file beside it is a view, and the line for making views is free again.
        ask.investigate([scratch.file("pond")])
        await ask.waitUntilIdle()
        await ask.waitForFileViews()
        let found = await rows(try #require(window.selectedTab?.session), "SELECT view_name FROM duckdb_views() WHERE database_name = 'files' ORDER BY 1")
        #expect(found == [["ducks"]], "\(found)")
        #expect(!ask.isRunning)
        await window.close()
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

    /// The sidebar is told to open the database of the views the first time one is there, once for the window; a
    /// window that comes back knows that it was done, and is told nothing for the views that are made again.
    @Test func theFirstViewOpensItsDatabaseInTheSidebarOnceAlsoAcrossARelaunch() async throws {
        let scratch = try QAScratch()
        let file = scratch.file("window.duckdb")
        var window = try await scratch.window(.file(file))
        let folder = try pond(scratch)
        var ask = conversation(window)
        await window.waitForCatalog()
        #expect(window.fileViewsToOpen().isEmpty && !window.fileViewsReveal.isDone)
        ask.investigate([folder.appendingPathComponent("ducks.csv")])
        await ask.waitUntilIdle()
        await ask.waitForFileViews()
        await window.waitForCatalog()
        #expect(window.fileViewsToOpen() == [["files"], ["files", "main"]])
        #expect(window.fileViewsToOpen().isEmpty)
        // A second file: its view is in the catalog, and nothing is opened for it (the row is the person's by now).
        ask.investigate([folder.appendingPathComponent("ponds.csv")])
        await ask.waitUntilIdle()
        await ask.waitForFileViews()
        await window.waitForCatalog()
        #expect(window.catalog.databases.first { $0.name == "files" }?.schemas.flatMap(\.tables).map(\.name).sorted() == ["ducks", "ponds"])
        #expect(window.fileViewsToOpen().isEmpty)
        #expect(window.persisted.sidebarFilesOpened == true)
        // The person folded the row shut: that is what the window keeps, and what it comes back with.
        window.sidebarExpanded = [["window"]]
        window.saveNow()
        await window.close()

        window = try await scratch.window(.file(file))
        ask = window.ask
        await ask.waitForFileViews()
        await window.waitForCatalog()
        #expect(window.catalog.databases.contains { AskFileViews.holdsViews($0) && !$0.schemas.flatMap(\.tables).isEmpty }, "the views did not come back: \(window.catalog.databases.map(\.name))")
        #expect(window.fileViewsReveal.isDone && window.fileViewsToOpen().isEmpty)
        #expect(window.sidebarExpanded == [["window"]])
        await window.close()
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

    /// A series of numbered files beside a file whose name begins the same: the series' view reads the series only.
    @Test func aSeriesOfFilesIsNotTheFileThatIsNamedAlike() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let folder = scratch.file("sales")
        for month in 1...3 { try write("day,amount\n2026-0\(month)-01,\(month)0\n", folder.appendingPathComponent("sales_\(month).csv")) }
        try write("month,total,note\n1,10,a\n2,20,b\n3,30,c\n", folder.appendingPathComponent("sales_summary.csv"))
        let outcome = await AskFileViews.make(for: [folder.path], in: try #require(window.instance))
        #expect(outcome.made.sorted() == ["sales", "sales_summary"] && outcome.failed.isEmpty, "\(outcome)")
        let session = try #require(window.selectedTab?.session)
        #expect(await rows(session, "SELECT count(*), count(amount) FROM files.sales") == [["3", "3"]])
        #expect(await rows(session, "SELECT count(*) FROM files.sales_summary") == [["3"]])
        await window.close()
    }

    /// The most views there are holds for the database, not for each drop: folder after folder would fill it without end.
    @Test func theMostViewsThereAreIsForTheDatabaseAndNotForEachDrop() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let instance = try #require(window.instance)
        let letters = Array("abcdefghijklmnopqrstuvwxyz")
        var counts: [Int] = []
        for drop in ["first", "second"] {
            let folder = scratch.file(drop)
            // (Each with columns of its own, so that none is taken for a part of another.)
            for index in 0..<30 {
                let name = "\(drop)_\(letters[index / 26])\(letters[index % 26])"
                try write("\(name)_id,\(name)_value\n1,\(index)\n", folder.appendingPathComponent(name + ".csv"))
            }
            let outcome = await AskFileViews.make(for: [folder.path], in: instance)
            counts.append(outcome.made.count)
            if drop == "second" { #expect(outcome.failed.count == 20, "what got no view is said, and read by its path: \(outcome.failed.count)") }
        }
        let snapshot = try await instance.catalog.snapshot()
        let views = AskFileViews.names(in: snapshot)
        #expect(counts == [30, 10] && views.count == AskFileViews.mostViews, "\(counts), \(views.count) views")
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

    @Test func twoWindowsInMemoryEachHaveTheirOwnViews() async throws {
        let scratch = try QAScratch()
        let one = try await scratch.window(), two = try await scratch.window()
        let first = scratch.file("a/ducks.csv"), second = scratch.file("b/geese.csv")
        try write("id\n1\n", first)
        try write("id\n2\n3\n", second)
        let made = await AskFileViews.make(for: [first.path], in: try #require(one.instance))
        #expect(made.database == "files" && made.made == ["ducks"])
        // The other window has no database of views yet, and gets one of its own, with its file only.
        #expect(try await #require(two.instance).catalog.snapshot().databases.map(\.name) == ["memory"])
        let other = await AskFileViews.make(for: [second.path], in: try #require(two.instance))
        #expect(other.database == "files" && other.made == ["geese"])
        #expect(try await views(one) == ["ducks"])
        #expect(try await views(two) == ["geese"])
        #expect(await rows(try #require(two.selectedTab?.session), "SELECT count(*) FROM files.ducks").first?.first?.hasPrefix("error") == true)
        await one.close()
        await two.close()
    }

    @Test func pathsWithEveryKindOfCharacterAreReadAsTheyAre() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let instance = try #require(window.instance)
        let names = ["it's.csv", "a[1].csv", "what?.csv", "star*.csv", "brace{1,2}.csv", "ünï côdé 鴨.csv", "semi;colon -- dash.csv", "quote\"double.csv", "percent%20.csv",
                     String(repeating: "long", count: 50) + ".csv", "2024.csv", "select.csv", ".hidden.csv", "tab\there.csv"]
        var files: [String] = []
        for (index, name) in names.enumerated() {
            let file = scratch.file("odd d'ir [x]/\(name)")
            try write("n\n\(index)\n", file)
            files.append(file.path)
        }
        // A decoy that a pattern would also match: nothing of a path is a pattern.
        try write("n\n99\n", scratch.file("odd d'ir [x]/a1.csv"))
        try write("n\n98\n", scratch.file("odd d'ir [x]/starry.csv"))
        try write("n\n97\n", scratch.file("odd d'ir [x]/whatX.csv"))
        // (Not among them: a backslash in a path that also has one of [ * ?. DuckDB's patterns have no way to say that
        // backslash, and the file gets no view. Alone, a backslash is read as it is.)
        let outcome = await AskFileViews.make(for: files, in: instance)
        #expect(outcome.failed.isEmpty && outcome.made.count == names.count, "\(outcome)")
        let plain = scratch.file("plain/back\\slash.csv")
        try write("n\n5\n", plain)
        #expect(await AskFileViews.make(for: [plain.path], in: instance).made == ["back_slash"])
        let session = try #require(window.selectedTab?.session)
        for (index, name) in outcome.made.enumerated() where index < names.count {
            #expect(await rows(session, "SELECT n FROM files.\"\(name.replacingOccurrences(of: "\"", with: "\"\""))\"") == [["\(index)"]], "\(names[index]) as \(name)")
        }
        // Again: every file finds its view.
        let again = await AskFileViews.make(for: files, in: instance)
        #expect(again.made.isEmpty && again.kept == outcome.made && again.failed.isEmpty, "\(again)")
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
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
}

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

    /// Thirty files with nothing in common in their names: thirty views to make.
    private func many(_ scratch: QAScratch) throws -> URL {
        let folder = scratch.file("many")
        for (index, name) in ["ash", "birch", "cedar", "dogwood", "elm", "fir", "ginkgo", "hazel", "ivy", "juniper", "kapok", "larch", "maple", "nutmeg", "oak",
                              "pine", "quince", "rowan", "spruce", "teak", "ulmus", "vine", "willow", "xylosma", "yew", "zelkova", "alder", "beech", "cypress", "damson"].enumerated() {
            try write("id,height\n\(index),\(index * 3)\n", folder.appendingPathComponent("\(name).csv"))
        }
        return folder
    }

    @Test func aQuestionThatIsStoppedWhileItsViewsAreMadeIsNotAsked() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let folder = try many(scratch)
        let ask = conversation(window)
        let assistant = try #require(ask.assistant as? MockAssistant)
        let id = try #require(ask.ask("what is in '\(folder.path)'?"))
        // (Stopped at once: before the fix the turn went on to make its thirty views, and then asked the model.)
        ask.cancel()
        await ask.waitUntilIdle()
        #expect(ask.turns.first { $0.id == id }?.state == .cancelled && !ask.isRunning)
        #expect(assistant.requests.isEmpty, "the model was asked after the question was stopped")
        await window.close()
    }

    @Test func noFurtherViewIsBegunOnceItsConversationIsLetGoOf() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let folder = try many(scratch)
        let instance = try #require(window.instance)
        // (Let go of while the fifth is being made.)
        let asked = Counter()
        let outcome = await AskFileViews.make(for: [folder.path], in: instance, isCancelled: { asked.next() > 5 })
        #expect(outcome.made.count == 4 && outcome.failed.isEmpty, "\(outcome)")
        #expect(try await views(instance).count == 4)
        // The rest are made when they are asked for again.
        #expect(await AskFileViews.make(for: [folder.path], in: instance).made.count == 26)
        await window.close()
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

/// A file the model finds by itself is a view once a statement of the model's has read it (the statement's profile
/// says which files it read): told under that statement's result, and among the tables from the next question on.
@Suite(.serialized) @MainActor struct AFileAStatementReadIsAView {
    private func pond(_ scratch: QAScratch) throws -> URL {
        let folder = scratch.file("pond data")
        try write("id,name,pond\n1,Dewey,3\n2,Louie,4\n3,Huey,3\n", folder.appendingPathComponent("ducks.csv"))
        try write("pond;name\n3;North\n4;South\n", folder.appendingPathComponent("ponds.csv"))
        for month in 1...7 { try write("day,seen\n2026-0\(month)-01,\(month)0\n", folder.appendingPathComponent("counts-2026-0\(month).csv")) }
        return folder
    }

    private func views(_ window: DatabaseWindowModel) async throws -> [String] {
        let catalog = try await #require(window.instance).catalog.snapshot()
        return catalog.databases.first { $0.name == "files" }?.schemas.flatMap(\.tables).map(\.name).sorted() ?? []
    }

    /// One question whose answer the "model" comes to by these statements: what it was shown under each.
    private func turn(_ ask: AskConversationModel, _ question: String, _ statements: [String]) async throws -> [String] {
        let assistant = try #require(ask.assistant as? MockAssistant)
        assistant.setFallback(MockScript(statements.map { .call(ToolName.runQuery, ["sql": $0]) } + [.say("Done.")]))
        let id = try #require(ask.ask(question))
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first { $0.id == id })
        #expect(turn.state == .finished)
        return turn.steps.filter { $0.sql != nil }.map { $0.seen ?? $0.outcome ?? "" }
    }

    /// A Parquet file whose rows are only counted: DuckDB takes the count from the file's footer, and the profile of
    /// such a statement names no file. It is a read of the file all the same, and the file is the view from there on.
    @Test func aParquetFileThatIsOnlyCountedIsAViewToo() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let folder = try pond(scratch)
        let file = folder.appendingPathComponent("penguins.parquet"), other = folder.appendingPathComponent("more penguins.parquet")
        let session = try #require(window.selectedTab?.session)
        for target in [file, other] {
            _ = await session.run("COPY (SELECT i AS id, 'p' || i AS name FROM range(344) t(i)) TO '\(target.path)' (FORMAT parquet)", onProgress: nil)
            #expect(FileManager.default.fileExists(atPath: target.path))
        }
        let ask = conversation(window)
        let seen = try await turn(ask, "how many penguins?", ["SELECT count(*) FROM '\(file.path)'", "SELECT count(*) AS n FROM read_parquet('\(other.path)')",
                                                               "SELECT count(*) AS n FROM files.penguins"])
        #expect(seen == ["Result r1: 1 row.\ncount_star() (BIGINT)\n344\nNote: \(file.path) is now the view files.penguins.",
                         "Result r2: 1 row.\nn (BIGINT)\n344\nNote: \(other.path) is now the view files.more_penguins.",
                         "Result r3: 1 row.\nn (BIGINT)\n344"], "\(seen)")
        #expect(try await views(window) == ["more_penguins", "penguins"])
        // From the home folder as it is written; and nothing where the profile has a scan, the file is not there, is
        // no Parquet file, is a pattern, or is read with options.
        let answered = OperatorProfile(name: "COLUMN_DATA_SCAN", seconds: 0, rows: 1, rowsScanned: nil, details: [:], children: [])
        let home = folder.path
        #expect(AskFileViews.footerReads(in: answered, of: "select count(*)\nfrom '~/penguins.parquet'", home: home).map(\.plan.source) == [file.path])
        #expect(AskFileViews.footerReads(in: answered, of: "SELECT min(id) FROM a JOIN '~/more penguins.parquet' USING (id), PARQUET_SCAN( '~/penguins.parquet' )", home: home).map(\.plan.source) == [other.path, file.path])
        for sql in ["SELECT count(*) FROM '~/gone.parquet'", "SELECT count(*) FROM '~/ducks.csv'", "SELECT count(*) FROM '~/*.parquet'", "SELECT count(*) FROM read_parquet('~/penguins.parquet', union_by_name = true)",
                    "SELECT '~/penguins.parquet'"] {
            #expect(AskFileViews.footerReads(in: answered, of: sql, home: home).isEmpty, "\(sql)")
        }
        let scanned = OperatorProfile(name: "UNGROUPED_AGGREGATE", seconds: 0, rows: 1, rowsScanned: nil, details: [:], children: [])
        #expect(AskFileViews.footerReads(in: scanned, of: "SELECT count(*) FROM '~/penguins.parquet'", home: home).isEmpty)
        await window.close()
    }

    @Test func aFileReadByItsPathIsAViewFromThereOnAndNothingSaidBeforeChanges() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let ducks = try pond(scratch).appendingPathComponent("ducks.csv")
        let ask = conversation(window)
        let assistant = try #require(ask.assistant as? MockAssistant)
        var refreshed = 0
        let before = ask.onCatalogMayHaveChanged
        ask.onCatalogMayHaveChanged = { refreshed += 1; before?() }
        let note = "\nNote: \(ducks.path) is now the view files.ducks."
        let seen = try await turn(ask, "how many ducks are there?", ["SELECT count(*) AS n FROM '\(ducks.path)'", "SELECT count(*) AS n FROM '\(ducks.path)'", "SELECT count(*) AS n FROM files.ducks"])
        // Under the statement that read it first, one line; not again, and not under a statement that reads the view.
        #expect(seen == ["Result r1: 1 row.\nn (BIGINT)\n3" + note, "Result r2: 1 row.\nn (BIGINT)\n3", "Result r3: 1 row.\nn (BIGINT)\n3"], "\(seen)")
        #expect(try await views(window) == ["ducks"] && refreshed > 0)
        #expect(await rows(try #require(window.selectedTab?.session), "SELECT name FROM files.ducks ORDER BY id LIMIT 1") == [["Dewey"]])
        // What the model was told when the turn began is what it was: no view, no file.
        let first = try #require(assistant.requests.first)
        #expect(first.question == "how many ducks are there?" && !first.context.contains("view") && !first.context.contains("ducks"), "\(first.context)")
        #expect(ask.turns.first?.read == [ducks.path] && ask.ownFiles == [ducks.path])
        // The next question: the view is among the tables, as a dropped file's is; reading the file again makes and says nothing.
        let again = try await turn(ask, "and their names?", ["SELECT name FROM '\(ducks.path)' ORDER BY id LIMIT 1"])
        let next = try #require(assistant.requests.last)
        #expect(next.context.contains("files.ducks (view) -- \(ducks.path)\n  id BIGINT"), "\(next.context)")
        #expect(again == ["Result r4: 1 row.\nname (VARCHAR)\nDewey"] && ask.turns.last?.read == nil, "\(again)")
        #expect(try await views(window) == ["ducks"])
        // The conversation as it is kept has the file, and the views of what it has are made again from that.
        let kept = try JSONDecoder().decode(AskTurn.self, from: JSONEncoder().encode(try #require(ask.turns.first)))
        #expect(kept.read == [ducks.path])
        await window.close()
    }

    @Test func aPatternIsOneViewAndAListAViewForEachFile() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let folder = try pond(scratch), p = folder.path
        let ask = conversation(window)
        let seen = try await turn(ask, "how many were seen?", ["SELECT sum(seen) AS seen FROM '\(p)/counts-*.csv'", "SELECT max(seen) AS most FROM read_csv(['\(p)/counts-2026-01.csv', '\(p)/counts-2026-02.csv'])",
                                                                // (Two files of different columns read as one: neither is that as a view.)
                                                                "SELECT count(*) AS n FROM read_csv(['\(p)/ducks.csv', '\(p)/counts-2026-03.csv'], union_by_name = true) WHERE id IS NOT NULL OR seen IS NOT NULL"])
        #expect(seen[0] == "Result r1: 1 row.\nseen (HUGEINT)\n280\nNote: \(p)/counts-*.csv is now the view files.counts.", "\(seen[0])")
        #expect(seen[1].hasSuffix("\nNote: \(p)/counts-2026-01.csv is now the view files.counts_2026_01.\nNote: \(p)/counts-2026-02.csv is now the view files.counts_2026_02."), "\(seen[1])")
        #expect(seen.count == 3 && seen[2].hasPrefix("Result r3") && !seen[2].contains("Note: "), "\(seen)")
        #expect(try await views(window) == ["counts", "counts_2026_01", "counts_2026_02"])
        #expect(await rows(try #require(window.selectedTab?.session), "SELECT sum(seen) FROM files.counts") == [["280"]])
        #expect(ask.turns.first?.read == ["\(p)/counts-*.csv", "\(p)/counts-2026-01.csv", "\(p)/counts-2026-02.csv"])
        // A pattern that is kept with the conversation is a view to make like a file (a conversation that comes back).
        let plans = AskFileViews.plans(for: ["\(p)/counts-*.csv", "\(p)/ducks.csv"])
        #expect(plans.map(\.name) == ["counts", "ducks"] && plans.first?.source == "\(p)/counts-*.csv" && plans.first?.from == "'\(p)/counts-*.csv'")
        let catalog = try await #require(window.instance).catalog.snapshot()
        #expect(AskFileViews.names(in: AskFileViews.only(["\(p)/counts-*.csv"], in: catalog)) == ["\(p)/counts-*.csv": "files.counts"])
        await window.close()
    }

    /// A read with options: the view is the plain read, so it is made only when the columns the statement took from
    /// the file are the plain read's too.
    @Test func aFileReadWithOptionsIsAViewOnlyWhenThePlainReadHasTheColumnsThatWereRead() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let folder = try pond(scratch), p = folder.path
        let ask = conversation(window)
        // The columns are given other names, the first line is taken for a row: no view.
        let none = try await turn(ask, "which ponds?", ["SELECT * FROM read_csv('\(p)/ponds.csv', delim = ';', header = false)",
                                                         "SELECT a, b FROM read_csv('\(p)/ponds.csv', delim = ';', skip = 1, names = ['a', 'b'])"])
        #expect(none.allSatisfy { $0.hasPrefix("Result ") && !$0.contains("Note: ") } && none.count == 2, "\(none)")
        #expect(try await views(window).isEmpty && ask.ownFiles.isEmpty)
        // The same columns as the plain read gives: a view.
        let made = try await turn(ask, "and their names?", ["SELECT pond, name FROM read_csv('\(p)/ponds.csv', delim = ';', header = true) ORDER BY pond"])
        #expect(made == ["Result r3: 2 rows.\npond (BIGINT) | name (VARCHAR)\n3 | North\n4 | South\nNote: \(p)/ponds.csv is now the view files.ponds."], "\(made)")
        #expect(await rows(try #require(window.selectedTab?.session), "SELECT pond, name FROM files.ponds ORDER BY pond") == [["3", "North"], ["4", "South"]])
        await window.close()
    }

    /// Options that change what the columns ARE, not what they are called: the plain read is not that read.
    @Test func aFileReadWithOptionsThatChangeItsTypesIsNoViewAndWithoutOptionsItIsOne() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let folder = try pond(scratch), p = folder.path
        try write("item;price\nbread;1,50\nmilk;0,99\ncheese;12,00\n", folder.appendingPathComponent("prices.csv"))
        let ask = conversation(window)
        let seen = try await turn(ask, "what costs most?", ["SELECT item, price FROM read_csv('\(p)/prices.csv', decimal_separator = ',') ORDER BY price DESC LIMIT 1",
                                                             "SELECT id, name FROM read_csv('\(p)/ducks.csv', all_varchar = true) ORDER BY id LIMIT 1"])
        #expect(seen.count == 2 && seen[0].contains("cheese") && seen.allSatisfy { !$0.contains("Note: ") }, "\(seen)")
        #expect(try await views(window).isEmpty)
        // The reader named with nothing but the file is the plain read, whatever is taken from it; with options that
        // the plain read finds by itself it is the same columns, and a view.
        let plain = try await turn(ask, "how many?", ["SELECT count(*) AS n FROM read_csv('\(p)/ducks.csv')", "SELECT count(*) AS n FROM read_csv('\(p)/ponds.csv', delim = ';')"])
        #expect(plain == ["Result r3: 1 row.\nn (BIGINT)\n3\nNote: \(p)/ducks.csv is now the view files.ducks.", "Result r4: 1 row.\nn (BIGINT)\n2\nNote: \(p)/ponds.csv is now the view files.ponds."], "\(plain)")
        await window.close()
    }

    /// A file that was written again with other columns: its view is of the file as it is now.
    @Test func aFileThatWasReplacedHasItsViewMadeAgain() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let folder = try pond(scratch), p = folder.path
        let ask = conversation(window)
        _ = try await turn(ask, "how many ducks?", ["SELECT count(*) AS n FROM '\(p)/ducks.csv'"])
        #expect(try await views(window) == ["ducks"])
        try write("id,name,pond,age\n1,Dewey,3,7\n2,Louie,4,8\n", folder.appendingPathComponent("ducks.csv"))
        func columns() async throws -> [String] {
            let catalog = try await #require(window.instance).catalog.snapshot()
            return catalog.databases.first { $0.name == "files" }?.schemas.flatMap(\.tables).first { $0.name == "ducks" }?.columns.map(\.name) ?? []
        }
        // (Until something reads the view, DuckDB has its columns as they were.)
        #expect(try await columns() == ["id", "name", "pond"])
        let assistant = try #require(ask.assistant as? MockAssistant)
        let seen = try await turn(ask, "and how old?", ["SELECT max(age) AS oldest FROM files.ducks"])
        #expect(seen.count == 1 && seen[0].hasPrefix("Result ") && seen[0].contains("\n8"), "\(seen)")
        // What there is, as the next question is told it: the view with the columns the file has now.
        #expect(try await columns() == ["id", "name", "pond", "age"])
        // The question was asked with the view as the file is now.
        let context = assistant.requests.last?.context ?? ""
        #expect(context.contains("age BIGINT"), "\(context)")
        await window.close()
    }

    @Test func whatReadsNoFileOrDoesNotSayWhichMakesNoView() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let folder = try pond(scratch), p = folder.path
        let editor = try #require(window.selectedTab?.session)
        _ = await rows(editor, "ATTACH '\(scratch.file("other.duckdb").path)' AS other")
        _ = await rows(editor, "CREATE TABLE other.t AS SELECT 1 AS x")
        _ = await rows(editor, "COPY (SELECT range AS i, range % 2 AS k FROM range(10)) TO '\(p)/hive' (FORMAT parquet, PARTITION_BY (k))")
        let ask = conversation(window)
        let seven = (1...7).map { "'\(p)/counts-2026-0\($0).csv'" }.joined(separator: ", ")
        let seen = try await turn(ask, "look around", [
            "SELECT count(*) AS n FROM other.t",                                  // a table of a database that is attached
            "SELECT count(*) AS n FROM glob('\(p)/*.csv')",                        // a listing: names, no file is read
            "DESCRIBE FROM '\(p)/ducks.csv'",                                     // the columns: no scan in the profile
            "SELECT nope FROM '\(p)/ducks.csv'",                                  // a statement that failed
            "SELECT count(*) AS n FROM read_csv([\(seven)])",                     // a list the profile cuts short
            "SELECT sum(i) AS s FROM read_parquet('\(p)/hive/**/*.parquet', hive_partitioning = true) WHERE k = 1",   // folders passed over: not all of the pattern
            "SELECT count(*) AS n FROM '\(p)/counts-2026-0[1-3].csv'",            // a pattern that is more than *
        ])
        #expect(seen.count == 7 && seen.allSatisfy { !$0.contains("Note: ") && !$0.contains("view") }, "\(seen)")
        #expect(try await views(window).isEmpty && ask.ownFiles.isEmpty && ask.turns.first?.read == nil)
        // An address on the network, as a scan would name it: no file of this machine, nothing is made of it.
        func scan(_ names: String, files: String = "1") -> OperatorProfile {
            OperatorProfile(name: "PROJECTION", seconds: 0, rows: 1, children: [OperatorProfile(name: "READ_CSV_AUTO", seconds: 0, rows: 1, details: ["Function": "READ_CSV_AUTO", "'Filename(s)'": names, "Total Files Read": files, "Projections": "id\nname"])])
        }
        for names in ["https://example.org/data/ducks.csv", "s3://pond/ducks.csv", "s3://pond/*.csv", "\(p)/ducks.csv, https://example.org/ducks.csv", "\(p)/ducks.csv, ...", "\(p)", "\(p)/geese.csv", "ducks.csv"] {
            #expect(AskFileViews.reads(in: scan(names, files: names.contains(", ") ? "2" : "1")).isEmpty, "\(names)")
        }
        let read = AskFileViews.reads(in: scan("\(p)/ducks.csv"))
        #expect(read.map(\.plan.source) == ["\(p)/ducks.csv"] && read.first?.columns == ["id", "name"] && read.first?.isPlain == true)
        #expect(AskFileViews.reads(in: scan("~/ducks.csv"), home: p).map(\.plan.source) == ["\(p)/ducks.csv"])
        #expect(AskFileViews.reads(in: scan("\(p)/counts-*.csv, ...", files: "7")).map(\.plan.source) == ["\(p)/counts-*.csv"])
        await window.close()
    }

    @Test func aFileThatHasItsViewOrIsInAFolderOfTheConversationGetsNoSecondOne() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let folder = try pond(scratch), p = folder.path
        let odd = scratch.file("it's [1] duck*.csv")
        try write("id\n1\n2\n", odd)
        let ask = conversation(window)
        ask.investigate([folder, odd])
        await ask.waitUntilIdle()
        let dropped = try await views(window)
        #expect(dropped == ["counts", "ducks", "it_s_1_duck", "ponds"])
        // Through the views (a file's, a series', one whose path has what DuckDB reads as a pattern), and by the path of a file in the folder.
        let seen = try await turn(ask, "count them", ["SELECT count(*) AS n FROM files.ducks", "SELECT sum(seen) AS s FROM files.counts", "SELECT count(*) AS n FROM files.it_s_1_duck",
                                                      "SELECT count(*) AS n FROM '\(p)/counts-2026-01.csv'", "SELECT count(*) AS n FROM '\(p)/ducks.csv'"])
        #expect(seen.count == 5 && seen.allSatisfy { $0.hasPrefix("Result ") && !$0.contains("Note: ") }, "\(seen)")
        #expect(try await views(window) == dropped && ask.turns.last?.read == nil)
        await window.close()
    }

    @Test func noMoreViewsAreMadeOnceThereAreForty() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let folder = scratch.file("many")
        let letters = Array("abcdefghijklmnopqrstuvwxyz").map(String.init)
        let names = letters.flatMap { first in ["x", "y"].map { first + $0 } }.prefix(AskFileViews.mostViews)
        for name in names { try write("id\n1\n", folder.appendingPathComponent(name + ".csv")) }
        let extra = scratch.file("extra.csv")
        try write("id\n1\n2\n", extra)
        let ask = conversation(window)
        ask.investigate([folder])
        await ask.waitUntilIdle()
        #expect(try await views(window).count == AskFileViews.mostViews)
        let seen = try await turn(ask, "and the other?", ["SELECT count(*) AS n FROM '\(extra.path)'"])
        #expect(seen == ["Result r1: 1 row.\nn (BIGINT)\n2"] || seen.first?.hasSuffix("\n2") == true && seen.first?.contains("Note: ") == false, "\(seen)")
        #expect(try await views(window).count == AskFileViews.mostViews && !ask.ownFiles.contains(extra.path))
        await window.close()
    }

    @Test func anotherConversationIsNotToldOfItUntilItReadsTheFileItself() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let ducks = try pond(scratch).appendingPathComponent("ducks.csv")
        let first = conversation(window)
        _ = try await turn(first, "how many ducks?", ["SELECT count(*) AS n FROM '\(ducks.path)'"])
        let second = window.newConversation()
        let two = MockAssistant(library: MockModelLibrary(ready: ["slide-rule-12b"]), fallback: MockScript([.say("Looked.")]))
        second.assistant = two
        second.knowledge = InMemoryKnowledgeSource()
        second.usesToolSession = true
        second.model = { MockModelLibrary.catalogue[1] }
        let looked = try await turn(second, "what is there?", ["SELECT count(*) AS n FROM '\(ducks.path)'"])
        // Not among its tables when it began; once it has read the file, the view that is there is its own too.
        #expect(try #require(two.requests.first).context.contains("view") == false)
        #expect(looked == ["Result r1: 1 row.\nn (BIGINT)\n3\nNote: \(ducks.path) is now the view files.ducks."], "\(looked)")
        #expect(try await views(window) == ["ducks"] && second.ownFiles == [ducks.path])
        _ = try await turn(second, "and now?", [])
        #expect(try #require(two.requests.last).context.contains("files.ducks (view) -- \(ducks.path)"))
        await window.close()
    }
}
