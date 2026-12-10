// One Open for files, folders and databases: what each item is taken for, by what it is
// (Sources/Workbench/OpenDecision.swift), where it goes, and what Open Recent keeps.
import Assistant
import DuckDBEngine
import Foundation
import Testing
@testable import Workbench

@Suite @MainActor struct WhatTheAppIsAskedToOpen {
    /// A folder with a real database under three names, a text file with a database's name, data and a folder.
    private func pond(_ scratch: QAScratch) async throws -> URL {
        let window = try await scratch.window()
        let session = try #require(window.selectedTab?.session)
        let folder = scratch.file("it's a pond")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("days"), withIntermediateDirectories: true)
        let made = folder.appendingPathComponent("ducks.duckdb").path.replacingOccurrences(of: "'", with: "''")
        for statement in ["ATTACH '\(made)' AS made", "CREATE TABLE made.ducks AS SELECT i AS id, 'duck ' || i AS name FROM range(1, 101) t(i)", "DETACH made",
                          "COPY (SELECT 1 AS id) TO '\(folder.path.replacingOccurrences(of: "'", with: "''"))/ducks.parquet'"] {
            if case .failed(let error) = await session.run(statement, onProgress: nil).status { Issue.record("\(statement): \(error)") }
        }
        await window.close()
        let files = FileManager.default
        try files.copyItem(at: folder.appendingPathComponent("ducks.duckdb"), to: folder.appendingPathComponent("ducks.csv"))
        try files.copyItem(at: folder.appendingPathComponent("ducks.duckdb"), to: folder.appendingPathComponent("no extension"))
        try "this is not a database, whatever it is called\n".write(to: folder.appendingPathComponent("notes.duckdb"), atomically: true, encoding: .utf8)
        try "id;name\n1;Daisy\n".write(to: folder.appendingPathComponent("names.csv"), atomically: true, encoding: .utf8)
        try "SELECT 42;\n".write(to: folder.appendingPathComponent("answer.sql"), atomically: true, encoding: .utf8)
        try Data().write(to: folder.appendingPathComponent("new.duckdb"))
        try Data().write(to: folder.appendingPathComponent("empty.csv"))
        try Data([0x50, 0x4B, 0x03, 0x04, 0, 0]).write(to: folder.appendingPathComponent("odd name.xyz"))
        try (Data("SQLite format 3".utf8) + Data([0]) + Data(count: 84)).write(to: folder.appendingPathComponent("old.db"))
        return folder
    }

    @Test func aDatabaseIsKnownByItsContentWhateverItIsCalled() async throws {
        let scratch = try QAScratch()
        let folder = try await pond(scratch)
        func kind(_ name: String) -> OpenedItem { OpenedItem.kind(of: folder.appendingPathComponent(name)) }
        #expect(kind("ducks.duckdb") == .database)
        #expect(kind("ducks.csv") == .database && kind("no extension") == .database)
        // DuckDB's four bytes after the eight of its checksum, and nothing else.
        #expect(OpenedItem.isDatabase(head: Data([1, 2, 3, 4, 5, 6, 7, 8]) + Data("DUCK".utf8)))
        #expect(!OpenedItem.isDatabase(head: Data("DUCK".utf8)) && !OpenedItem.isDatabase(head: Data("12345678DUC".utf8)) && !OpenedItem.isDatabase(head: Data()))
        // A SQLite file is DuckDB's to open or to refuse, as before.
        #expect(kind("old.db") == .database)
    }

    @Test func aTextFileNamedLikeADatabaseIsNotOne() async throws {
        let scratch = try QAScratch()
        let folder = try await pond(scratch)
        #expect(OpenedItem.kind(of: folder.appendingPathComponent("notes.duckdb")) == .data)
        // An empty file with a database's name is where DuckDB makes one; any other empty file is a file.
        #expect(OpenedItem.kind(of: folder.appendingPathComponent("new.duckdb")) == .database)
        #expect(OpenedItem.kind(of: folder.appendingPathComponent("empty.csv")) == .data)
    }

    @Test func aFolderAFileOfSQLAnUnknownFileAndWhatIsNotThere() async throws {
        let scratch = try QAScratch()
        let folder = try await pond(scratch)
        #expect(OpenedItem.kind(of: folder) == .folder && OpenedItem.kind(of: folder.appendingPathComponent("days")) == .folder)
        #expect(OpenedItem.kind(of: folder.appendingPathComponent("answer.sql")) == .sql)
        #expect(OpenedItem.kind(of: folder.appendingPathComponent("odd name.xyz")) == .data)
        #expect(OpenedItem.kind(of: folder.appendingPathComponent("gone.duckdb")) == .missing && OpenedItem.kind(of: folder.appendingPathComponent("gone.csv")) == .missing)
    }

    @Test func aMixIsSortedDatabasesAsDatabasesAndTheRestTogetherForTheConversation() async throws {
        let scratch = try QAScratch()
        let folder = try await pond(scratch)
        let names = ["names.csv", "ducks.duckdb", "days", "ducks.csv", "notes.duckdb", "answer.sql", "gone.parquet", "odd name.xyz", "ducks.parquet", "./names.csv"]
        let plan = OpenPlan(names.map { folder.appendingPathComponent($0) })
        #expect(plan.databases.map(\.lastPathComponent) == ["ducks.duckdb", "ducks.csv"])
        #expect(plan.forAsk.map(\.lastPathComponent) == ["names.csv", "days", "notes.duckdb", "odd name.xyz", "ducks.parquet"])
        #expect(plan.queries.map(\.lastPathComponent) == ["answer.sql"] && plan.missing.map(\.lastPathComponent) == ["gone.parquet"])
        #expect(OpenPlan([]).isEmpty && !plan.isEmpty)
        // A database alone leaves nothing for the conversation, and the other way round.
        #expect(OpenPlan([folder.appendingPathComponent("ducks.duckdb")]).forAsk.isEmpty && OpenPlan([folder]).databases.isEmpty)
    }

    @Test func aDatabaseThatIsOpenAlreadySaysWhenItIsNotAsItWasAskedFor() throws {
        let note = try #require(OpenPlan.noteForOpenDatabase(name: "ducks.duckdb", askedReadOnly: true, isReadOnly: false))
        #expect(note.contains("ducks.duckdb") && note.contains("read-only"))
        #expect(OpenPlan.noteForOpenDatabase(name: "ducks.duckdb", askedReadOnly: true, isReadOnly: true) == nil)
        #expect(OpenPlan.noteForOpenDatabase(name: "ducks.duckdb", askedReadOnly: false, isReadOnly: true) == nil)
        // A file the window has already: attached to it, or its own under a second name.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("held-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let own = folder.appendingPathComponent("ducks.duckdb"), link = folder.appendingPathComponent("geese.duckdb"), side = folder.appendingPathComponent("side.duckdb")
        try Data("x".utf8).write(to: own)
        try Data("y".utf8).write(to: side)
        try FileManager.default.linkItem(at: own, to: link)
        #expect(OpenPlan.noteForFileHeld(name: "geese.duckdb", windowFile: own, asked: link) == "“geese.duckdb” is another name of the file this window has open.")
        #expect(OpenPlan.noteForFileHeld(name: "side.duckdb", windowFile: own, asked: side) == "“side.duckdb” is attached to this window’s database.")
        #expect(OpenPlan.noteForFileHeld(name: "side.duckdb", windowFile: nil, asked: side).contains("attached"))
        // Results that have no place on disk: said, and said once.
        #expect(OpenPlan.noteForResults(.inMemory(reason: "Read-only file system"), saidBefore: false)?.contains("held in memory") == true)
        #expect(OpenPlan.noteForResults(.inMemory(reason: "Read-only file system"), saidBefore: true) == nil)
        for state in [ResultStoreState.ephemeral, .persistent, .fallback(reason: "in use")] { #expect(OpenPlan.noteForResults(state, saidBefore: false) == nil) }
        #expect(OpenPlan.noteForOpenDatabase(name: "ducks.duckdb", askedReadOnly: false, isReadOnly: false) == nil)
        // It was opened once more: it is the first of the recent ones again.
        #expect(RecentList.adding("/Users/someone/ducks.duckdb", to: ["/Users/someone/geese.duckdb", "/Users/someone/ducks.duckdb"]).first == "/Users/someone/ducks.duckdb")
    }

    @Test func aFileOfSQLInWideCharactersWithoutTheirMarkIsReadWhereItCanBeTold() throws {
        let scratch = try QAScratch()
        func file(_ name: String, _ data: Data) throws -> URL {
            let url = scratch.file(name)
            try data.write(to: url)
            return url
        }
        // Every second byte a zero, the others plain letters: sixteen bits a character, in either order.
        for encoding in [String.Encoding.utf16LittleEndian, .utf16BigEndian] {
            #expect(QueryFile.read(try file("bare-\(encoding.rawValue).sql", try #require("SELECT 1;\r\nSELECT 2;".data(using: encoding)))) == .success("SELECT 1;\r\nSELECT 2;"))
        }
        // Zeros elsewhere, or other things than plain letters between them: not told, and not text.
        #expect(QueryFile.read(try file("zeros.sql", Data([0x53, 0x00, 0x45, 0x00, 0x00, 0x00]))) == .failure(.notText))
        #expect(QueryFile.read(try file("codes.sql", Data([0x01, 0x00, 0x02, 0x00, 0x03, 0x00]))) == .failure(.notText))
        #expect(QueryFile.read(try file("short.sql", Data([0x53, 0x00]))) == .failure(.notText))
    }

    @Test func aFileOfSQLIsReadWhenItIsTextAndNotTooLarge() throws {
        let scratch = try QAScratch()
        func file(_ name: String, _ data: Data) throws -> URL {
            let url = scratch.file(name)
            try data.write(to: url)
            return url
        }
        #expect(QueryFile.read(try file("plain.sql", Data("SELECT 'grüße';\n".utf8))) == .success("SELECT 'grüße';\n"))
        #expect(QueryFile.read(try file("latin.sql", Data([0x53, 0x45, 0x4C, 0x45, 0x43, 0x54, 0x20, 0x27, 0xFC, 0x27]))) == .success("SELECT 'ü'"))
        #expect(QueryFile.read(try file("wide.sql", try #require("SELECT 1".data(using: .utf16)))) == .success("SELECT 1"))
        // The mark at the start of a file says how it is written, and is no part of the text.
        #expect(QueryFile.read(try file("marked.sql", Data([0xEF, 0xBB, 0xBF]) + Data("SELECT 'ü'".utf8))) == .success("SELECT 'ü'"))
        for encoding in [String.Encoding.utf16LittleEndian, .utf16BigEndian] {
            let mark: [UInt8] = encoding == .utf16LittleEndian ? [0xFF, 0xFE] : [0xFE, 0xFF]
            #expect(QueryFile.read(try file("wide-\(encoding.rawValue).sql", Data(mark) + (try #require("SELECT 'ü🦆'".data(using: encoding))))) == .success("SELECT 'ü🦆'"))
        }
        // The one-byte encoding of Windows: its quotes, its dash and its euro are those characters.
        #expect(QueryFile.read(try file("windows.sql", Data([0x2D, 0x2D, 0x20, 0x93, 0x61, 0x94, 0x20, 0x96, 0x20, 0x80, 0x20, 0xE9]))) == .success("-- “a” – € é"))
        // (A byte that encoding has no character for: byte for byte, as before.)
        #expect(QueryFile.read(try file("older.sql", Data([0x27, 0xE9, 0x81, 0x27]))) == .success("'é\u{81}'"))
        // No text at all: bytes of a database, a picture, an archive. It is not a tab of odd characters.
        #expect(QueryFile.read(try file("binary.sql", Data([0x50, 0x4B, 0x03, 0x04, 0x00, 0x00, 0xFF, 0xD8, 0x00, 0x01]))) == .failure(.notText))
        #expect(QueryFile.read(try file("zero.sql", Data([0x53, 0x00, 0x45]))) == .failure(.notText))
        // Larger than a query tab is for: not read at all.
        let large = try file("large.sql", Data(repeating: 0x2D, count: 4_096))
        #expect(QueryFile.read(large, largest: 1_024) == .failure(.tooLarge(bytes: 4_096)))
        #expect(QueryFile.Refusal.tooLarge(bytes: 4 << 30).text.contains("GB"))
        #expect(QueryFile.read(scratch.file("gone.sql")) == .failure(.unreadable))
    }

    @Test func whatIsNotADatabaseGoesWhereTheWindowInFrontIs() {
        // Files of SQL in the same selection become tabs, and do not take the window from the conversation that took the rest.
        #expect(!OpenPlan.queriesShowTheEditor(conversationTookFiles: true) && OpenPlan.queriesShowTheEditor(conversationTookFiles: false))
        // The conversation, when the window shows it and a model is ready: as if dropped there.
        #expect(OpenPlan.askRoute(hasWindow: true, inTerminal: false, showsAsk: true, canAsk: true) == .conversation)
        // The SQL editor (or a conversation without a model): query tabs, as a file opened with the app always was.
        #expect(OpenPlan.askRoute(hasWindow: true, inTerminal: false, showsAsk: false, canAsk: true) == .queryTabs)
        #expect(OpenPlan.askRoute(hasWindow: true, inTerminal: false, showsAsk: true, canAsk: false) == .queryTabs)
        // The terminal has the window, or there is none: a new window.
        #expect(OpenPlan.askRoute(hasWindow: true, inTerminal: true, showsAsk: true, canAsk: true) == .newWindow)
        #expect(OpenPlan.askRoute(hasWindow: false, inTerminal: false, showsAsk: false, canAsk: false) == .newWindow)
    }

    @Test func aPathIsOnlyEverAStringLiteralInTheStatementOfAQueryTab() {
        #expect(OpenPlan.query(for: URL(fileURLWithPath: "/My Data/it's here.csv"), isFolder: false) == "FROM '/My Data/it''s here.csv';")
        #expect(OpenPlan.query(for: URL(fileURLWithPath: "/My Data/it's a pond"), isFolder: true) == "FROM glob('/My Data/it''s a pond/*');")
        // What would be a pattern in a folder's name is the name itself.
        #expect(OpenPlan.query(for: URL(fileURLWithPath: "/d/2026 [final]*"), isFolder: true) == "FROM glob('/d/2026 [[]final][*]/*');")
        #expect(OpenPlan.query(for: URL(fileURLWithPath: "/d/x'); DROP TABLE t; --"), isFolder: true) == "FROM glob('/d/x''); DROP TABLE t; --/*');")
    }

    @Test func whatThePlanGivesTheConversationIsLookedIntoAsADropIs() async throws {
        let scratch = try QAScratch()
        let folder = try await pond(scratch)
        let window = try await scratch.window()
        let ask = window.ask
        let assistant = MockAssistant(library: MockModelLibrary(ready: ["slide-rule-12b"]), fallback: MockScript([.say("One name.")]))
        ask.assistant = assistant
        ask.knowledge = InMemoryKnowledgeSource()
        ask.usesToolSession = true
        ask.model = { MockModelLibrary.catalogue[1] }
        let plan = OpenPlan([folder.appendingPathComponent("ducks.duckdb"), folder.appendingPathComponent("names.csv"), folder.appendingPathComponent("days")])
        #expect(plan.databases.count == 1)
        let id = try #require(ask.investigate(plan.forAsk))
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first { $0.id == id })
        #expect(turn.question == "2 items" && turn.dropped == ["\(folder.path)/names.csv", "\(folder.path)/days"] && turn.state == .finished)
        #expect(turn.steps.first?.title == "Looked at what was dropped")
        #expect(assistant.requests.last?.question.hasPrefix("The person dropped 2 items on the window.") == true)
        // The database was not handed over with them: it is a window of its own.
        #expect(ask.subjects.map(\.name) == ["names.csv", "days"])
        await window.close()
    }

    @Test func openRecentKeepsFilesFoldersAndDatabasesAlike() async throws {
        let scratch = try QAScratch()
        let folder = try await pond(scratch)
        let store: UserDefaults = MemoryDefaults()
        let settings = WorkbenchSettings(store: store)
        for item in ["ducks.duckdb", "names.csv", "days", "ducks.csv", "names.csv"] { settings.noteOpened(folder.appendingPathComponent(item)) }
        settings.noteOpened(folder.appendingPathComponent("gone.parquet"))
        #expect(settings.recentDatabases.map { ($0 as NSString).lastPathComponent } == ["gone.parquet", "names.csv", "ducks.csv", "days", "ducks.duckdb"])
        // Another run of the app has the same list.
        #expect(WorkbenchSettings(store: store).recentDatabases == settings.recentDatabases)
        // What the start page shows of it: what is still there, each with what it is (by its content) and where.
        let items = RecentList.items(for: settings.recentDatabases, homeDirectory: scratch.directory.path)
        #expect(items.map(\.name) == ["names.csv", "ducks.csv", "days", "ducks.duckdb"])
        #expect(items.map(\.kind) == [.data, .database, .folder, .database])
        #expect(items.map(\.detail) == ["CSV · ~/it's a pond", "Database · ~/it's a pond", "Folder · ~/it's a pond", "Database · ~/it's a pond"])
        #expect(RecentList.items(for: settings.recentDatabases, limit: 2).count == 2)
        // The menu's titles are of both kinds as well.
        #expect(RecentList.menuTitles(for: items.map(\.path)).map(\.title) == ["names.csv", "ducks.csv", "days", "ducks.duckdb"])
    }
}

@Suite @MainActor struct TheSampleThatComesWithTheApp {
    /// The sample's two files as the build makes them (smaller), in `Demo/penguins` of a folder that stands for the bundle's resources.
    private func resources(_ scratch: QAScratch, _ window: DatabaseWindowModel) async throws -> URL {
        let resources = scratch.file("Resources"), folder = resources.appendingPathComponent("Demo/penguins")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let session = try #require(window.selectedTab?.session)
        for name in AskSample.penguinFiles {
            let statement = "COPY (SELECT ['Adelie', 'Gentoo', 'Chinstrap'][1 + i % 3] AS species, 3000 + i * 10 AS body_mass_g FROM range(30) t(i)) TO '\(folder.appendingPathComponent(name).path)'"
            if case .failed(let error) = await session.run(statement, onProgress: nil).status { Issue.record("\(error)") }
        }
        return resources
    }

    @Test func itIsOfferedOnlyWhenAllOfItIsThere() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let resources = try await resources(scratch, window)
        let sample = try #require(AskSample.penguins(resources: resources, environment: [:]))
        #expect(sample.title == "Try it with the Palmer penguins" && sample.files.map(\.lastPathComponent) == ["penguins.parquet", "penguins_raw.parquet"])
        #expect(sample.questions == AskSample.penguinQuestions && sample.questions.count == 3)
        // A development build has no such folder; a folder with one of the two files is not the sample; no resources, no sample.
        #expect(AskSample.penguins(resources: scratch.file("Elsewhere"), environment: [:]) == nil && AskSample.penguins(resources: nil, environment: [:]) == nil)
        // (A development build can be pointed at the data.)
        #expect(AskSample.penguins(resources: nil, environment: ["DUCKDB_APP_DEMO_DATA": resources.appendingPathComponent("Demo/penguins").path]) == sample)
        #expect(AskSample.penguins(resources: resources, environment: ["DUCKDB_APP_DEMO_DATA": ""]) == sample)
        try FileManager.default.removeItem(at: sample.files[1])
        #expect(AskSample.penguins(resources: resources, environment: [:]) == nil)
        // Offered a moment ago and gone since: nothing is asked.
        #expect(window.ask.trySample(sample) == nil && window.ask.turns.isEmpty)
        await window.close()
    }

    @Test func tryingItLooksIntoItsFilesWhereTheyAreAndOffersItsOwnQuestions() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let resources = try await resources(scratch, window)
        let sample = try #require(AskSample.penguins(resources: resources, environment: [:]))
        let before = try sample.files.map { try Data(contentsOf: $0) }
        let ask = window.ask
        // The model offers questions of its own at the end of its answer: the sample's are shown instead.
        let assistant = MockAssistant(library: MockModelLibrary(ready: ["slide-rule-12b"]),
                                      fallback: MockScript([.say("Thirty penguins of three species.\n\nNext questions:\n- What is the weather like?\n- Who counted them?")]))
        ask.assistant = assistant
        ask.knowledge = InMemoryKnowledgeSource()
        ask.usesToolSession = true
        ask.model = { MockModelLibrary.catalogue[1] }
        let id = try #require(ask.trySample(sample))
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first { $0.id == id })
        #expect(turn.state == .finished && turn.dropped == sample.files.map(\.path) && turn.answer == "Thirty penguins of three species.")
        #expect(turn.suggestions == AskSample.penguinQuestions)
        // The first look is the one of a drop: the files as the app sees them, and how to read them.
        #expect(turn.steps.first?.title == "Looked at what was dropped" && turn.steps.first?.seen?.contains("Parquet") == true)
        let asked = try #require(assistant.requests.last?.question)
        #expect(asked.hasPrefix("The person dropped 2 files on the window.") && asked.contains("penguins_raw.parquet"))
        #expect(ask.subjects.map(\.name) == ["penguins.parquet", "penguins_raw.parquet"])
        // Read in place: nothing of the bundle is written, nothing is copied beside it.
        #expect(try sample.files.map { try Data(contentsOf: $0) } == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: resources.appendingPathComponent("Demo/penguins").path).sorted() == ["penguins.parquet", "penguins_raw.parquet"])
        // What is kept of the turn has the questions: they are there after a restart.
        #expect(ask.persisted.turns.last?.suggestions == AskSample.penguinQuestions)
        // One of them asked is an ordinary question about the same files, and a drop that is no sample keeps the model's questions.
        ask.askSuggestion(AskSample.penguinQuestions[0], of: turn)
        await ask.waitUntilIdle()
        #expect(assistant.requests.last?.question == "Which species is the heaviest?" && assistant.requests.last?.context.contains("penguins.parquet") == true)
        let other = try #require(ask.investigate([sample.files[0]]))
        await ask.waitUntilIdle()
        #expect(ask.turns.first { $0.id == other }?.suggestions == ["What is the weather like?", "Who counted them?"])
        await window.close()
    }
}
