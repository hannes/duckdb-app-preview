// What a window's sessions had set up comes back through the engine's session state: after
// the window is open, each part by itself, with notices and a question about remote databases.
import DuckDBEngine
import DuckDBEngineMock
import Foundation
import Testing
@testable import Workbench

@Suite @MainActor struct TheSessionComesBack {
    typealias Sandbox = OnTheRealEngine.Sandbox

    @Test func settingsVariablesAttachmentsAndPreparedStatementsOnTheRealEngine() async throws {
        let sandbox = try Sandbox()
        let store = TabStore(directory: sandbox.directory.appendingPathComponent("tabs"))
        let file = sandbox.directory.appendingPathComponent("w.duckdb")
        let side = sandbox.directory.resolvingSymlinksInPath().appendingPathComponent("side.duckdb")
        do {
            let model = DatabaseWindowModel(engine: sandbox.engine, location: .file(file), options: sandbox.options, store: store)
            try await model.open()
            await model.waitForRestore()
            let first = try #require(model.selectedTab)
            await qaRun(model, "ATTACH '\(side.path)' AS side; CREATE TABLE side.eggs AS SELECT 7 AS egg; SET VARIABLE answer = 42; SET TimeZone = 'Asia/Tokyo'; PREPARE one AS SELECT 1; USE side;", tab: first)
            let second = model.newTab(text: "SELECT getvariable('other')")
            await qaRun(model, "SET VARIABLE other = 'duck'", tab: second)
            await model.waitForRestore()
            // Each tab has its own; the attachment is the window's, kept once.
            #expect(first.savedState?.variables.map(\.name) == ["answer"] && first.savedState?.currentDatabase == "side" && first.savedState?.attachments.isEmpty == true)
            #expect(second.savedState?.variables.map(\.name) == ["other"] && second.savedState?.currentDatabase == nil, "\(String(describing: second.savedState))")
            #expect(model.instanceState?.attachments.map(\.name) == ["side"])
            await model.close()
        }
        let saved = try #require(store.load(TabStore.key(forFile: file)))
        #expect(saved.tabs.map { $0.sessionState?.variables.count } == [1, 1] && saved.instanceState?.attachments.count == 1)

        // "Killed": nothing is closed in order; the state on disk is what the next launch has.
        let model = DatabaseWindowModel(engine: sandbox.engine, location: .file(file), options: sandbox.options, store: store)
        #expect(model.tabs.count == 2 && model.tabs[0].pendingNamespace == CurrentNamespace(database: "side", schema: "main"))     // before the engine is asked for anything
        try await model.open()
        await model.waitForRestore()
        await model.waitForCatalog()
        #expect(model.catalog.databases.map(\.name).contains("side") && model.restoreNotices.isEmpty && model.remoteConsentNeeded.isEmpty)
        let first = model.tabs[0], second = model.tabs[1]
        #expect(first.current == CurrentNamespace(database: "side", schema: "main") && second.current?.database == "w")
        await qaRun(model, "SELECT getvariable('answer') + egg AS n, current_setting('TimeZone') AS zone FROM eggs", tab: first)
        guard case .grid(let slot) = first.paneState().body else { Issue.record("the statement of the last session does not run: \(first.paneState().status)"); return }
        let page = try await slot.current.page(offset: 0, count: 1)
        #expect(page.text(row: 0, column: 0) == "49" && page.text(row: 0, column: 1) == "Asia/Tokyo")
        await qaRun(model, "EXECUTE one", tab: first)
        if case .grid = first.paneState().body {} else { Issue.record("the prepared statement is not back") }
        await qaRun(model, "SELECT getvariable('other') AS v, getvariable('answer') IS NULL AS mine", tab: second)
        guard case .grid(let other) = second.paneState().body else { Issue.record("no rows"); return }
        #expect(try await other.current.page(offset: 0, count: 1).row(0).map { $0 } == ["duck", "true"])
        await model.close()
    }

    /// One launch has the window's file read-only (it was in use), and beside a read-only database DuckDB
    /// attaches the others read-only as well. That is that launch's: the next one, on a file that can be written,
    /// attaches them as the person had attached them.
    @Test func oneLaunchReadOnlyDoesNotMakeTheAttachedDatabasesReadOnlyForGood() async throws {
        let sandbox = try Sandbox()
        let store = TabStore(directory: sandbox.directory.appendingPathComponent("tabs"))
        let file = sandbox.directory.appendingPathComponent("w.duckdb")
        let side = sandbox.directory.resolvingSymlinksInPath().appendingPathComponent("side.duckdb")
        do {
            let model = DatabaseWindowModel(engine: sandbox.engine, location: .file(file), options: sandbox.options, store: store)
            try await model.open()
            await model.waitForRestore()
            await qaRun(model, "ATTACH '\(side.path)' AS side; CREATE TABLE side.eggs AS SELECT 7 AS egg; CREATE TABLE own AS SELECT 1 AS i;")
            await model.waitForRestore()
            #expect(model.instanceState?.attachments.map(\.readOnly) == [false])
            await model.close()
        }
        do {
            let model = DatabaseWindowModel(engine: sandbox.engine, location: .file(file), options: sandbox.options, store: store)
            try await model.open(readOnly: true)
            await model.waitForRestore()
            await model.waitForCatalog()
            #expect(model.catalog.databases.map(\.name).contains("side"))
            await qaRun(model, "SELECT * FROM side.eggs")
            await model.waitForRestore()
            #expect(model.instanceState?.attachments.map(\.readOnly) == [false], "the read-only launch made the attachment read-only")
            await model.close()
        }
        #expect(store.load(TabStore.key(forFile: file))?.instanceState?.attachments.map(\.readOnly) == [false])
        let model = DatabaseWindowModel(engine: sandbox.engine, location: .file(file), options: sandbox.options, store: store)
        try await model.open()
        await model.waitForRestore()
        await qaRun(model, "INSERT INTO side.eggs VALUES (8)")
        if case .failed(let message) = try #require(model.selectedTab?.runs.first).outcome { Issue.record("the attached database cannot be written: \(message)") }
        await model.close()
    }

    /// Attach Database… gives no name: DuckDB takes the file's. A file called as the window's own, as one that is
    /// attached already, or as a database DuckDB has itself, is attached under a name that is free.
    @Test func aFileWhoseNameIsTakenIsAttachedUnderAFreeOne() async throws {
        let sandbox = try Sandbox()
        let store = TabStore(directory: sandbox.directory.appendingPathComponent("tabs"))
        let folder = sandbox.directory.resolvingSymlinksInPath().appendingPathComponent("backup")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let model = DatabaseWindowModel(engine: sandbox.engine, location: .file(sandbox.directory.appendingPathComponent("sales.duckdb")), options: sandbox.options, store: store)
        try await model.open()
        await model.waitForRestore()
        await model.waitForCatalog()
        #expect(DatabaseWindowModel.attachName(for: folder.appendingPathComponent("sales.duckdb"), taken: ["sales", "temp", "system"]) == "sales_2")
        #expect(DatabaseWindowModel.attachName(for: folder.appendingPathComponent("Sales.duckdb"), taken: ["sales", "sales_2"]) == "Sales_3")
        #expect(DatabaseWindowModel.attachName(for: folder.appendingPathComponent("other.duckdb"), taken: ["sales"]) == nil)
        try await model.attach(folder.appendingPathComponent("sales.duckdb"))
        try await model.attach(folder.appendingPathComponent("temp.duckdb"))
        try await model.attach(folder.appendingPathComponent("other.duckdb"))
        await model.waitForCatalog()
        #expect(Set(model.catalog.databases.map(\.name)).isSuperset(of: ["sales", "sales_2", "temp_2", "other"]), "\(model.catalog.databases.map(\.name))")
        // The same file once more is still refused.
        await #expect(throws: (any Error).self) { try await model.attach(folder.appendingPathComponent("other.duckdb")) }
        await model.close()
    }

    @Test func remoteDatabasesAreAskedAboutAndAFailedOneIsANotice() async throws {
        let directory = temporaryDirectory()
        let store = TabStore(directory: directory)
        let engine = MockEngine(); engine.latency = 0.02
        let file = URL(fileURLWithPath: "/tmp/restore-\(UUID().uuidString).duckdb")
        var tabs = PersistedTabs(tabs: [PersistedTab(number: 1, text: "FROM lake.t")], selected: 0, nextNumber: 2)
        tabs.instanceState = SessionState(attachments: [
            .init(name: "local", path: "/tmp/local.duckdb"),
            .init(name: "gone", path: "/tmp/missing.duckdb"),
            .init(name: "lake", path: "https://example.org/lake.duckdb", isRemote: true)])
        tabs.tabs[0].sessionState = SessionState(currentDatabase: "lake", currentSchema: "main", variables: [.init(name: "v", type: "INTEGER", text: "1")])
        store.save(tabs, as: TabStore.key(forFile: file))

        let model = DatabaseWindowModel(engine: engine, location: .file(file), store: store)
        model.fileExists = { !$0.contains("missing") }
        var phases: [SessionRestorePhase] = []
        model.onRestoreChange = { if phases.last != model.restorePhase { phases.append(model.restorePhase) } }
        // The window has its tabs and texts before the database is even open.
        #expect(model.tabs.map(\.text) == ["FROM lake.t"] && model.phase == .closed)
        try await model.open()
        #expect(model.restorePhase == .restoring)                                 // open returned; the attachments follow
        await model.waitForRestore()
        #expect(phases == [.restoring, .idle])
        #expect(model.restoreNotices.map(\.text) == ["Could not re-attach missing.duckdb: file not found"])
        #expect(model.remoteConsentNeeded == ["lake"])
        // Nothing of it is forgotten because it did not come back this time.
        #expect(model.savedAttachments.map(\.name).sorted() == ["gone", "lake", "local"])
        // Allow: the remote one is attached, the question is gone, the notice stays.
        model.allowRemoteRestore()
        await model.waitForRestore()
        #expect(model.remoteConsentNeeded.isEmpty && model.restoreNotices.count == 1 && model.selectedTab?.current?.database == "lake")
        // Remove: forgotten for good.
        model.removeNotice(try #require(model.restoreNotices.first))
        #expect(model.restoreNotices.isEmpty && !model.savedAttachments.map(\.name).contains("gone"))
        await model.close()
        #expect(store.load(TabStore.key(forFile: file))?.instanceState?.attachments.map(\.name).contains("gone") == false)

        // Not Now: asked again the next time.
        let again = DatabaseWindowModel(engine: engine, location: .file(file), store: store)
        try await again.open()
        await again.waitForRestore()
        again.declineRemoteRestore()
        #expect(again.remoteConsentNeeded.isEmpty)
        await again.close()
        #expect(store.load(TabStore.key(forFile: file))?.instanceState?.attachments.map(\.name).contains("lake") == true)
    }

    /// A window without a file of the user's is "Scratch N"; it can become a window on a file
    /// (Save Database As, Locate…) and takes its tabs along, under the file's key.
    @Test func aScratchWindowHasANumberAndCanMoveOntoAFile() async throws {
        let sandbox = try Sandbox()
        let session = SessionStore(directory: sandbox.directory.appendingPathComponent("Session"), scheduler: FakeSessionClock(), writesInline: true)
        session.load()
        let store = TabStore(directory: sandbox.directory.appendingPathComponent("tabs"))
        store.backing = session
        let key = SessionSnapshot.scratchKey()
        let model = DatabaseWindowModel(engine: sandbox.engine, location: .memory, options: sandbox.options, store: store, key: key)
        model.scratchNumber = 3
        #expect(model.title == "Scratch 3" && model.subtitle() == "Unsaved database (in memory)" && model.databaseName == "memory" && model.workspaceKey == key)
        #expect(!model.hasText && !model.hasTables)
        try await model.open()
        await model.waitForRestore()
        await qaRun(model, "CREATE TABLE ducks AS SELECT 1 AS id; SET VARIABLE answer = 42;")
        await model.waitForCatalog()
        #expect(model.hasText && model.hasTables)
        model.saveNow()
        #expect(session.workspace(key)?.tabs.first?.text.hasPrefix("CREATE TABLE ducks") == true)

        // Save Database As: the engine writes the file, the window moves onto it.
        let file = sandbox.directory.resolvingSymlinksInPath().appendingPathComponent("saved.duckdb")
        // (Through the window's model, at once after the statement: the engine refuses while a session is busy,
        // which the window's own reading of the session's state is for a moment; the model waits for that.)
        let outcome = try await model.saveDatabase(to: file, replacing: false, onProgress: nil)
        #expect(outcome.notCarried.isEmpty)
        await model.suspendForRelocation()
        model.relocate(to: outcome.file)
        #expect(model.title == "saved" && model.scratchNumber == nil && model.workspaceKey == TabStore.key(forFile: file))
        #expect(session.workspace(key) == nil && session.workspace(TabStore.key(forFile: file))?.tabs.count == 1)
        try await model.open()
        await model.waitForRestore()
        await model.waitForCatalog()
        // The table is in the file, the variable came back with the session's state.
        await qaRun(model, "SELECT count(*) + getvariable('answer') FROM ducks")
        guard case .grid(let slot) = model.selectedTab?.paneState().body else { Issue.record("no rows: \(model.selectedTab?.paneState().status ?? "")"); return }
        #expect(try await slot.current.page(offset: 0, count: 1).text(row: 0, column: 0) == "43")
        #expect(model.subtitle(homeDirectory: "/nowhere").hasSuffix("saved.duckdb"))
        await model.close()

        // With a scratch file of the engine's the database has the window's name in SQL.
        let scratch = try sandbox.engine.newScratchDatabase(named: "scratch_4")
        let onDisk = DatabaseWindowModel(engine: sandbox.engine, location: .file(scratch), options: sandbox.options, store: store, key: SessionSnapshot.scratchKey())
        onDisk.scratchNumber = 4
        try await onDisk.open()
        #expect(onDisk.title == "Scratch 4" && onDisk.subtitle() == "Unsaved database" && onDisk.databaseName == "scratch_4" && onDisk.handsOverToTerminal)
        await onDisk.close()
        try await sandbox.engine.removeScratchDatabase(scratch)
    }

    /// A database that cannot be opened leaves the window with its tabs; nothing is created in its place.
    @Test func aWindowWhoseFileIsGoneKeepsItsTabs() async throws {
        let sandbox = try Sandbox()
        let store = TabStore(directory: sandbox.directory.appendingPathComponent("tabs"))
        let gone = sandbox.directory.appendingPathComponent("gone.duckdb"), found = sandbox.directory.appendingPathComponent("found.duckdb")
        store.save(PersistedTabs(tabs: [PersistedTab(number: 1, text: "SELECT 'kept'")], selected: 0, nextNumber: 2), as: TabStore.key(forFile: gone))
        let model = DatabaseWindowModel(engine: sandbox.engine, location: .file(gone), options: sandbox.options, store: store)
        model.fail("The file is not there any more.")
        #expect(model.phase == .failed("The file is not there any more.") && model.tabs.map(\.text) == ["SELECT 'kept'"])
        #expect(!FileManager.default.fileExists(atPath: gone.path))
        // Typing goes on being kept while the window waits.
        model.tabs[0].text = "SELECT 'kept', 'and more'"
        model.saveNow()
        #expect(store.load(TabStore.key(forFile: gone))?.tabs.first?.text == "SELECT 'kept', 'and more'")
        // Locate…: the same tabs on the file where it is now.
        model.relocate(to: found)
        try await model.open()
        #expect(model.phase == .open && model.tabs.map(\.text) == ["SELECT 'kept', 'and more'"] && model.databaseName == "found")
        await model.close()
        #expect(store.load(TabStore.key(forFile: found))?.tabs.first?.text == "SELECT 'kept', 'and more'")
    }
}

