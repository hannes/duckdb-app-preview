// QA: what a person does to a window, against the window's models and DuckDB itself (never the
// home directory: `QAScratch` keeps extensions, home and result stores in a temporary folder).
// Tests that pin a finding of the QA pass carry its id (QA-nn, see findings.md) and are written
// with `withKnownIssue` while the finding is open: they pass today, and start to FAIL as
// "known issue was not recorded" once the bug is fixed, which is the sign to take the wrapper off.
import Foundation
import Testing
import DuckDBEngine
@testable import Workbench

final class QAScratch {
    let directory: URL
    let engine: LocalEngine
    init() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("duckdb-qa-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("home"), withIntermediateDirectories: true)
        engine = try LocalEngine(configuration: .init(resultStoreDirectory: directory.appendingPathComponent("results"), threads: TestTiming.threads))
    }
    deinit { try? FileManager.default.removeItem(at: directory) }
    var options: InstanceOptions {
        InstanceOptions(autoinstallExtensions: false, autoloadExtensions: true, extensionDirectory: directory.appendingPathComponent("extensions"),
                        settings: ["home_directory": directory.appendingPathComponent("home").path,
                                   "secret_directory": directory.appendingPathComponent("home/secrets").path])
    }
    func file(_ name: String) -> URL { directory.appendingPathComponent(name) }
    var tabStore: TabStore { TabStore(directory: directory.appendingPathComponent("tabs")) }

    /// A window as the app makes it: results kept in the engine's persistent store.
    @MainActor func window(_ location: DatabaseLocation = .memory, persistent: Bool = false, open: Bool = true) async throws -> DatabaseWindowModel {
        let model = DatabaseWindowModel(engine: engine, location: location, options: options, store: tabStore)
        if persistent {
            model.setResultStoreKey(location.fileURL != nil ? .database : model.workspaceKey.map { .named($0) })
            model.makeResultPersistence = { InstanceResultPersistence($0) }
        }
        if open { try await model.open() }
        return model
    }
}

@MainActor
func qaRun(_ model: DatabaseWindowModel, _ sql: String, tab: QueryTabModel? = nil) async {
    let tab = tab ?? model.selectedTab!
    tab.text = sql
    tab.run(model.engine.syntax.statements(in: sql))
    await tab.waitForRun()
    await tab.waitForCurrent()
}

@Suite(.serialized) @MainActor struct QAWindowModel {
    // QA-01
    @Test func aWindowClosedWhileItsDatabaseOpensLetsGoOfTheFile() async throws {
        let scratch = try QAScratch()
        let file = scratch.file("closing.duckdb")
        let model = try await scratch.window(.file(file), open: false)
        let opening = Task { @MainActor in try? await model.open() }
        while model.phase != .opening { await Task.yield() }
        await model.close()
        await opening.value
        do {   // was a known issue, fixed: "QA-01: close() during open() leaves the instance open and t
            #expect(model.instance == nil)
            #expect(scratch.engine.openInstance(at: file) == nil)
        }
        if let leaked = scratch.engine.openInstance(at: file) { await leaked.close() }
    }

    // QA-02
    @Test func clearResultsKeepsTheResultOnScreenUsable() async throws {
        let scratch = try QAScratch()
        let model = try await scratch.window()
        let tab = try #require(model.selectedTab)
        await qaRun(model, "SELECT range AS i FROM range(20000)")
        let before = try #require(tab.visibleSlot)
        #expect(try await before.current.page(offset: 15_000, count: 5).rowCount == 5)
        tab.history.clear(includingPinned: true)
        // Whatever the pane shows after "Clear Results" must be something that can be scrolled.
        if let slot = tab.visibleSlot {
            let rows = try? await slot.current.page(offset: 15_000, count: 5).rowCount
            do {   // was a known issue, fixed: "QA-02: Clear Results disposes of the rows of the grid that 
                #expect(rows == 5)
            }
        }
        await model.close()
    }

    // QA-03
    @Test func theStatementsOfTheRunOnScreenAreNotEvicted() async throws {
        let scratch = try QAScratch()
        let model = try await scratch.window()
        let tab = try #require(model.selectedTab)
        model.resultBudget.limit = 1_000
        await qaRun(model, "SELECT range AS a FROM range(5000); SELECT range AS b FROM range(5000); SELECT range AS c FROM range(5000);")
        #expect(tab.runs.count == 3)
        tab.selectRun(0)
        let state = tab.paneState()
        guard case .grid(let slot) = state.body else {
            // Showing "expired" for it would be an honest answer too.
            return
        }
        let rows = try? await slot.current.page(offset: 0, count: 5).rowCount
        do {   // was a known issue, fixed: "QA-03: a statement of the current run is shown as a grid wh
            #expect(rows == 5)
        }
        await model.close()
    }

    // QA-03 (count limit)
    @Test func aLongScriptKeepsEveryStatementItShowsUsable() async throws {
        let scratch = try QAScratch()
        let model = try await scratch.window()
        let tab = try #require(model.selectedTab)
        let script = (0..<60).map { "SELECT \($0) AS n;" }.joined(separator: "\n")
        await qaRun(model, script)
        #expect(tab.runs.count == 60)
        tab.selectRun(0)
        guard case .grid(let slot) = tab.paneState().body else { return }
        let cell = try? await slot.current.page(offset: 0, count: 1).text(row: 0, column: 0)
        do {   // was a known issue, fixed: "QA-03: statement 1 of 60 is shown as a grid whose rows the 
            #expect(cell == "0")
        }
        await model.close()
    }

    // QA-04
    @Test func resultsClearedAfterAVisitToTheTerminalStayCleared() async throws {
        let scratch = try QAScratch()
        let file = scratch.file("kept.duckdb")
        var model = try await scratch.window(.file(file), persistent: true)
        await qaRun(model, "SELECT 42 AS answer")
        #expect(model.selectedTab?.history.entries.count == 1)
        // Editor -> Terminal -> Editor.
        await model.suspend()
        try await model.resume()
        let tab = try #require(model.selectedTab)
        do {   // was a known issue, fixed: "QA-04: after Terminal and back, a kept result is an expired
            #expect(tab.history.entries.first?.slot != nil)
        }
        tab.history.clear(includingPinned: true)
        #expect(tab.history.entries.isEmpty)
        await model.close()
        // Relaunch.
        model = try await scratch.window(.file(file), persistent: true)
        do {   // was a known issue, fixed: "QA-04: a result that was cleared after a visit to the termi
            #expect(model.selectedTab?.history.entries.isEmpty == true)
        }
        await model.close()
    }

    @Test func keptResultsComeBackAfterARelaunchAndClearedOnesDoNot() async throws {
        let scratch = try QAScratch()
        let file = scratch.file("relaunch.duckdb")
        var model = try await scratch.window(.file(file), persistent: true)
        await qaRun(model, "SELECT range AS i FROM range(1000); SELECT 'two' AS s;")
        #expect(model.selectedTab?.history.entries.count == 2)
        await model.close()
        model = try await scratch.window(.file(file), persistent: true)
        var tab = try #require(model.selectedTab)
        #expect(tab.history.entries.count == 2)
        #expect(tab.history.entries.allSatisfy { $0.slot != nil && $0.isFromPreviousSession })
        let first = try #require(tab.history.entries.last?.slot)
        #expect(try await first.current.page(offset: 999, count: 1).text(row: 0, column: 0) == "999")
        tab.history.clear(includingPinned: true)
        await model.close()
        model = try await scratch.window(.file(file), persistent: true)
        tab = try #require(model.selectedTab)
        #expect(tab.history.entries.isEmpty)
        await model.close()
    }

    // QA-05
    @Test func resultsOfATabThatIsGoneDoNotStayInTheStoreForEver() async throws {
        let scratch = try QAScratch()
        let file = scratch.file("orphans.duckdb")
        var model = try await scratch.window(.file(file), persistent: true)
        await qaRun(model, "SELECT range AS i FROM range(100000)")
        await model.close()
        // The tabs' file is lost (deleted, damaged, another machine's home): the window starts with a new tab.
        try FileManager.default.removeItem(at: scratch.directory.appendingPathComponent("tabs"))
        model = try await scratch.window(.file(file), persistent: true)
        #expect(model.selectedTab?.history.entries.isEmpty == true)
        let kept = try await model.instance?.persistedResults() ?? []
        do {   // was a known issue, fixed: "QA-05: results that belong to no tab are never shown and ne
            #expect(kept.isEmpty)
        }
        await model.close()
    }

    /// "Keep results between launches" was switched off while the window was open: what it wrote goes as it closes,
    /// and what a quit left goes at the next launch.
    @Test func resultsThatAreNotKeptBetweenLaunchesDoNotOutliveTheSession() async throws {
        #expect(KeptResults.goWithTheWindow(isScratch: false, discarded: false, keepsBetweenLaunches: false))
        #expect(!KeptResults.goWithTheWindow(isScratch: false, discarded: false, keepsBetweenLaunches: true))
        #expect(KeptResults.goWithTheWindow(isScratch: true, discarded: true, keepsBetweenLaunches: true) && !KeptResults.goWithTheWindow(isScratch: true, discarded: false, keepsBetweenLaunches: true))
        #expect(KeptResults.sweepAtLaunch(keepsBetweenLaunches: true) == 30 && KeptResults.sweepAtLaunch(keepsBetweenLaunches: false) == nil)
        let scratch = try QAScratch()
        let file = scratch.file("notkept.duckdb")
        var model = try await scratch.window(.file(file), persistent: true)
        await qaRun(model, "SELECT range AS i FROM range(1000)")
        // What the window does as it closes when the setting is off.
        for tab in model.tabs { tab.history.discardAll() }
        await model.close()
        #expect(await scratch.engine.removeResultStores(unusedForDays: nil) >= 0)
        model = try await scratch.window(.file(file), persistent: true)
        #expect(model.selectedTab?.history.entries.isEmpty == true)
        #expect((try await model.instance?.persistedResults() ?? []).isEmpty)
        await model.close()
    }

    @Test func closingATabDuringARunLeavesNothingBehind() async throws {
        let scratch = try QAScratch()
        let model = try await scratch.window()
        let tab = model.newTab(text: "SELECT count(*) FROM range(100000000000)")
        tab.run(model.engine.syntax.statements(in: tab.text))
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(tab.isRunning)
        #expect(model.closeTab(at: model.selectedIndex))
        await tab.waitForRun()
        #expect(!tab.isRunning && tab.session == nil)
        // The window goes on.
        await qaRun(model, "SELECT 1 AS one")
        #expect(model.selectedTab?.visibleSlot != nil)
        await model.close()
    }

    @Test func cancelRunAgainAndAScriptWithAnErrorInTheMiddle() async throws {
        let scratch = try QAScratch()
        let model = try await scratch.window()
        let tab = try #require(model.selectedTab)
        tab.text = "SELECT count(*) FROM range(100000000000)"
        tab.run(model.engine.syntax.statements(in: tab.text))
        try await Task.sleep(nanoseconds: 50_000_000)
        tab.cancelRun()
        await tab.waitForRun()
        #expect(!tab.isRunning)
        if case .interrupted = try #require(tab.runs.first).outcome {} else { Issue.record("not interrupted: \(String(describing: tab.runs.first?.outcome))") }
        await qaRun(model, "CREATE TABLE t(i INT); INSERT INTO t VALUES (1); SELECT nope FROM t; INSERT INTO t VALUES (2);")
        #expect(tab.runs.count == 3 && tab.runTotal == 4)
        await qaRun(model, "SELECT count(*) FROM t")
        #expect(try await tab.visibleSlot?.current.page(offset: 0, count: 1).text(row: 0, column: 0) == "1")
        await model.close()
    }

    @Test func switchingToTheTerminalDuringARunEndsItAndFreesTheFile() async throws {
        let scratch = try QAScratch()
        let file = scratch.file("switch.duckdb")
        let model = try await scratch.window(.file(file))
        let tab = try #require(model.selectedTab)
        tab.text = "SELECT count(*) FROM range(100000000000)"
        tab.run(model.engine.syntax.statements(in: tab.text))
        try await Task.sleep(nanoseconds: 50_000_000)
        await model.suspend()
        #expect(!tab.isRunning && model.phase == .suspended)
        #expect(scratch.engine.openInstance(at: file) == nil)
        try await model.resume()
        await qaRun(model, "SELECT 7 AS seven")
        #expect(try await tab.visibleSlot?.current.page(offset: 0, count: 1).text(row: 0, column: 0) == "7")
        await model.close()
    }

    @Test func twoWindowsOnOneFileAreRefusedAndAReadOnlyOneCannotWrite() async throws {
        let scratch = try QAScratch()
        let file = scratch.file("two.duckdb")
        let first = try await scratch.window(.file(file))
        await qaRun(first, "CREATE TABLE t AS SELECT 1 AS i")
        let second = try await scratch.window(.file(file), open: false)
        await #expect(throws: EngineError.self) { try await second.open() }
        if case .failed = second.phase {} else { Issue.record("phase \(second.phase)") }
        await second.close()
        await first.close()
        let readOnly = try await scratch.window(.file(file), open: false)
        try await readOnly.open(readOnly: true)
        await qaRun(readOnly, "INSERT INTO t VALUES (2)")
        if case .failed = try #require(readOnly.selectedTab?.runs.first).outcome {} else { Issue.record("a read-only window wrote") }
        await qaRun(readOnly, "SELECT count(*) FROM t")
        #expect(readOnly.selectedTab?.visibleSlot != nil)
        await readOnly.close()
    }

    @Test func attachUseAndDetachAreFollowedByTheSidebar() async throws {
        let scratch = try QAScratch()
        let model = try await scratch.window()
        let other = scratch.file("other.duckdb").path
        await qaRun(model, "ATTACH '\(other)' AS other; CREATE TABLE other.main.things(i INT); USE other;")
        await model.waitForCatalog()
        #expect(model.catalog.databases.map(\.name).contains("other"))
        #expect(model.selectedTab?.current?.database == "other")
        #expect(model.usingNote == "using other.main")
        #expect(!model.catalog.databases.contains { $0.name.hasPrefix("__duckdb_app") })
        await qaRun(model, "USE memory; DETACH other;")
        await model.waitForCatalog()
        #expect(!model.catalog.databases.map(\.name).contains("other"))
        #expect(model.usingNote == nil)
        // Detaching the database a session is in: DuckDB refuses, and the window must still work.
        await qaRun(model, "ATTACH '\(other)' AS other; USE other; DETACH other;")
        await qaRun(model, "SELECT 1 AS still_works")
        #expect(model.selectedTab?.visibleSlot != nil)
        await model.close()
    }
}

@Suite(.serialized) @MainActor struct QAWindowModelMore {
    // QA-02 (the kept preview)
    @Test func removingAKeptPreviewThatIsStillOnScreenLeavesAUsableGrid() async throws {
        let scratch = try QAScratch()
        let model = try await scratch.window()
        let tab = try #require(model.selectedTab)
        let session = try #require(tab.session)
        guard case .result(let handle) = await session.preview("SELECT range AS i FROM range(5000)", policy: .patient) else { Issue.record("no preview"); return }
        let statement = try #require(model.engine.syntax.statements(in: "SELECT range AS i FROM range(5000)").first)
        tab.previewChanged(.result(handle, statement: statement, elapsed: 0.01))
        #expect(tab.keepPreview(sql: statement.text))                // ⌘D
        let entry = try #require(tab.history.entries.first)
        tab.history.remove(entry)                                    // "Remove" on its chip
        if let slot = tab.visibleSlot {
            let rows = try? await slot.current.page(offset: 900, count: 5).rowCount
            do {   // was a known issue, fixed: "QA-02: removing the kept preview that is still the live res
                #expect(rows == 5)
            }
        }
        await model.close()
    }

    // QA-21
    @Test func aPageOfLongValuesIsNotReadWhole() async throws {
        let scratch = try QAScratch()
        let model = try await scratch.window()
        let tab = try #require(model.selectedTab)
        // 300 values of 1 MB. (The same with 10 MB values and 500 rows is 5 GB for the first screen.)
        await qaRun(model, "SELECT range AS i, repeat('x', 1024 * 1024) AS big FROM range(300)")
        let slot = try #require(tab.visibleSlot)
        let cache = ResultPageCache(handle: slot.current)
        let before = QAHeld.now()
        cache.want(rows: 0..<30)
        try await waitUntilLoaded(cache, row: 0)
        let after = QAHeld.now()
        var bytes = 0
        for row in 0..<min(cache.pageSize, 300) { if case .some(.some(let text)) = cache.text(row: row, column: 1) { bytes += text.utf8.count } }
        print("QA page of long values: page size \(cache.pageSize) rows, \(bytes >> 20) MiB of text for one screen; footprint \(before) -> \(after)")
        do {   // was a known issue, fixed: "QA-21: the grid reads whole values for a page of 500 rows: 
            #expect(bytes < 16 << 20)
        }
        await model.close()
    }

    // QA-22, QA-24
    @Test func aLargeScriptCanBeTypedInAndRun() async throws {
        let scratch = try QAScratch()
        let model = try await scratch.window()
        let tab = try #require(model.selectedTab)
        // About 5 MB: 20,000 statements with a long comment each.
        let filler = String(repeating: "x", count: 220)
        let script = (0..<20_000).map { "-- \(filler)\nSELECT \($0) AS n;" }.joined(separator: "\n")
        #expect(script.utf8.count > 4_500_000)
        var started = Date()
        let statements = model.engine.syntax.statements(in: script)
        let splitting = Date().timeIntervalSince(started)
        #expect(statements.count == 20_000)
        started = Date()
        _ = model.engine.syntax.tokens(in: script)
        let tokenizing = Date().timeIntervalSince(started)
        // What the tab does on the main actor after EVERY statement of a run: the text before the statement, split into lines.
        started = Date()
        _ = QueryTabModel.titleComment(before: statements[19_999], in: script)
        let perStatement = Date().timeIntervalSince(started)
        print("QA 5 MB script: split \(String(format: "%.3f", splitting)) s, tokens \(String(format: "%.3f", tokenizing)) s, title comment of the last statement \(String(format: "%.3f", perStatement)) s")
        withKnownIssue("QA-24: after each statement of a run the main actor splits the whole text before it into lines: quadratic, the window stands still while a large script runs", isIntermittent: true) {
            #expect(perStatement < 0.005, "\(perStatement) s for one statement at the end of 5 MB (times 20,000 statements)")
        }
        withKnownIssue("QA-22: tokenizing or splitting a 5 MB script takes longer than two frames, and the editor does one of them per keystroke", isIntermittent: true) {
            #expect(max(splitting, tokenizing) < 0.033, "split \(splitting) s, tokens \(tokenizing) s")
        }
        // The first 300 statements of it run, and the window is as it should be afterwards.
        tab.text = script
        started = Date()
        tab.run(Array(statements.prefix(300)))
        await tab.waitForRun()
        print("QA 5 MB script: 300 statements ran in \(String(format: "%.2f", Date().timeIntervalSince(started))) s")
        #expect(tab.runs.count == 300)
        #expect(tab.history.entries.count == 50)
        #expect(try await tab.visibleSlot?.current.page(offset: 0, count: 1).text(row: 0, column: 0) == "299")
        await model.close()
    }

    @Test func aDataFileWithBracketsInItsNameOpensAsItself() async throws {
        let scratch = try QAScratch()
        let file = scratch.file("export [1].csv")
        try "a,b\n1,2\n".write(to: file, atomically: true, encoding: .utf8)
        let model = try await scratch.window()
        await qaRun(model, OpenedFile.query(for: file))
        let tab = try #require(model.selectedTab)
        #expect(tab.visibleSlot != nil, "\(tab.paneState().status)")
        await model.close()
    }
    /// Brackets, a star and a question mark in a path are characters of its name: the file
    /// that was opened is read, and not another one that the path would match as a pattern.
    @Test func aDataFileIsReadAndNotAnotherThatItsPathMatchesAsAPattern() async throws {
        let scratch = try QAScratch()
        let folder = scratch.file("reports [x]")
        let other = scratch.file("reports x")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try "id,name\n1,Daisy\n2,Donald\n".write(to: folder.appendingPathComponent("what?.csv"), atomically: true, encoding: .utf8)
        try "wrong\n9\n".write(to: other.appendingPathComponent("what?.csv"), atomically: true, encoding: .utf8)
        try "wrong\n9\n".write(to: other.appendingPathComponent("whatX.csv"), atomically: true, encoding: .utf8)
        try "id,name\n3,Dewey\n".write(to: folder.appendingPathComponent("st*r.csv"), atomically: true, encoding: .utf8)
        try "wrong\n9\n".write(to: folder.appendingPathComponent("stAAr.csv"), atomically: true, encoding: .utf8)
        let model = try await scratch.window()
        for (name, rows) in [("what?.csv", 2), ("st*r.csv", 1)] {
            await qaRun(model, OpenedFile.query(for: folder.appendingPathComponent(name)))
            let slot = try #require(model.selectedTab?.visibleSlot, "\(String(describing: model.selectedTab?.paneState().status))")
            #expect(slot.current.columns.map(\.name) == ["id", "name"] && slot.current.rowCount == rows)
        }
        #expect(OpenedFile.query(for: URL(fileURLWithPath: "/d/plain file.csv")) == "FROM '/d/plain file.csv';")
        #expect(OpenedFile.query(for: URL(fileURLWithPath: "/d [1]/it's *?.csv")) == "FROM '/d [[]1]/it''s [*][?].csv';")
        await model.close()
    }
    /// A file of text whose name tells DuckDB nothing (.txt, .dat, .log, no ending at all) is read as the
    /// table of separated values it most likely is, and not asked for by a name DuckDB has no reader for.
    @Test func aDataFileWhoseNameSaysNothingIsReadAsSeparatedValues() async throws {
        let scratch = try QAScratch()
        let model = try await scratch.window()
        for name in ["ducks.txt", "ducks.dat", "ducks.log", "ducks", "ducks [1].txt"] {
            let file = scratch.file(name)
            try "id;name\n1;Daisy\n2;Donald\n".write(to: file, atomically: true, encoding: .utf8)
            let statement = OpenedFile.query(for: file)
            #expect(statement.hasPrefix("FROM read_csv('"), "\(statement)")
            await qaRun(model, statement)
            let slot = try #require(model.selectedTab?.visibleSlot, "\(name): \(String(describing: model.selectedTab?.paneState().status))")
            #expect(slot.current.columns.map(\.name) == ["id", "name"] && slot.current.rowCount == 2, "\(name)")
        }
        // What DuckDB knows by its name is asked for by its name, also where it is compressed.
        for name in ["a.csv", "a.TSV", "a.json", "a.ndjson", "a.jsonl", "a.geojson", "a.parquet", "a.xlsx", "a.avro", "a.csv.gz", "a.json.zst", "a.parquet"] {
            #expect(OpenedFile.query(for: URL(fileURLWithPath: "/d/" + name)) == "FROM '/d/\(name)';")
        }
        // A Parquet file under another name (.pq, .parq, none): known by its first bytes, and read as what it is.
        for name in ["ducks.pq", "ducks.parq", "ducks-as-parquet"] {
            let file = scratch.file(name)
            await qaRun(model, "COPY (SELECT 7 AS id, 'Daisy' AS name) TO '\(file.path)' (FORMAT parquet);")
            let statement = OpenedFile.query(for: file)
            #expect(statement == "FROM read_parquet('\(file.path)');")
            await qaRun(model, statement)
            let slot = try #require(model.selectedTab?.visibleSlot, "\(name): \(String(describing: model.selectedTab?.paneState().status))")
            #expect(slot.current.columns.map(\.name) == ["id", "name"] && slot.current.rowCount == 1, "\(name)")
        }
        // Not text: left to DuckDB, which says that it has no reader for it. And a file that is not there.
        let binary = scratch.file("picture.dat")
        try Data([0x89, 0x50, 0x4E, 0x47, 0, 1, 2, 3]).write(to: binary)
        #expect(OpenedFile.query(for: binary) == "FROM '\(binary.path)';")
        #expect(OpenedFile.query(for: URL(fileURLWithPath: "/nowhere/x.txt")) == "FROM '/nowhere/x.txt';")
        await model.close()
    }
}

@Suite(.serialized) @MainActor struct QAModeSwitch {
    // QA-25
    @Test func anInMemoryDatabaseSurvivesAVisitToTheTerminal() async throws {
        let scratch = try QAScratch()
        let model = try await scratch.window()
        await qaRun(model, "CREATE TABLE precious AS SELECT range AS i FROM range(1000)")
        // What the window does for Editor -> Terminal -> Editor (DatabaseWindowController.performSwitch), without a question:
        await model.suspend()
        try await model.resume()
        await qaRun(model, "SELECT count(*) FROM precious")
        let tab = try #require(model.selectedTab)
        do {   // was a known issue, fixed: "QA-25: a click on Terminal and back in an in-memory window,
            #expect(tab.visibleSlot != nil, "\(String(describing: tab.runs.last?.outcome))")
        }
        await model.close()
    }

    /// On a file the tables are the file's; what belongs to the sessions is lost with them (temporary tables, SET, USE, an open transaction).
    @Test func onAFileTheTablesSurviveAndTheTextsToo() async throws {
        let scratch = try QAScratch()
        let model = try await scratch.window(.file(scratch.file("switch2.duckdb")))
        await qaRun(model, "CREATE TABLE kept AS SELECT 1 AS i; CREATE TEMP TABLE scratchpad AS SELECT 2 AS j; BEGIN; INSERT INTO kept VALUES (2);")
        let text = try #require(model.selectedTab).text
        await model.suspend()
        try await model.resume()
        let tab = try #require(model.selectedTab)
        #expect(tab.text == text)
        #expect(!tab.isInTransaction)
        await qaRun(model, "SELECT count(*) FROM kept")
        // The uncommitted row went with the transaction.
        #expect(try await tab.visibleSlot?.current.page(offset: 0, count: 1).text(row: 0, column: 0) == "1")
        await model.close()
    }
}

/// An engine whose `open` takes as long as the test says (a large write-ahead log is replayed).
private final class SlowToOpenEngine: Engine, @unchecked Sendable {
    private let engine: LocalEngine
    private let lock = NSLock()
    private var isEntered = false, isReleased = false
    init(_ engine: LocalEngine) { self.engine = engine }
    var entered: Bool { lock.withLock { isEntered } }
    func release() { lock.withLock { isReleased = true } }
    var libraryVersion: String { engine.libraryVersion }
    var syntax: SQLSyntax { engine.syntax }
    func open(_ location: DatabaseLocation, options: InstanceOptions) async throws -> Instance {
        lock.withLock { isEntered = true }
        while !lock.withLock({ isReleased }) { try await Task.sleep(nanoseconds: 2_000_000) }
        return try await engine.open(location, options: options)
    }
    func openInstance(at file: URL) -> Instance? { engine.openInstance(at: file) }
    func resultStoresByteSize() async -> Int { await engine.resultStoresByteSize() }
    func removeResultStores(unusedForDays: Int?) async -> Int { await engine.removeResultStores(unusedForDays: unusedForDays) }
    func shutdown() async { await engine.shutdown() }
    func newScratchDatabase() throws -> URL { try engine.newScratchDatabase() }
    func newScratchDatabase(named name: String) throws -> URL { try engine.newScratchDatabase(named: name) }
    func saveScratchDatabase(_ file: URL, to destination: URL, keepingScratch: Bool) async throws -> URL {
        try await engine.saveScratchDatabase(file, to: destination, keepingScratch: keepingScratch)
    }
}

@Suite(.serialized) @MainActor struct QAModeSwitchWhileOpening {
    /// The window turns to its terminal while its file is still being opened: the terminal's client starts when
    /// `suspend` is back, and the file must be free then.
    @Test func theHandOverWaitsForAnOpenThatIsUnderWay() async throws {
        let scratch = try QAScratch()
        let file = scratch.file("opening.duckdb")
        let slow = SlowToOpenEngine(scratch.engine)
        let model = DatabaseWindowModel(engine: slow, location: .file(file), options: scratch.options, store: scratch.tabStore)
        let opening = Task { try? await model.open() }
        for _ in 0..<2_000 where !slow.entered { try await Task.sleep(nanoseconds: 2_000_000) }
        #expect(slow.entered && model.phase == .opening)
        var handedOver = false
        let handOver = Task { await model.suspend(); handedOver = true }
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(!handedOver, "the file was handed to the terminal while the engine was still opening it")
        slow.release()
        await handOver.value
        await opening.value
        #expect(model.phase == .suspended && model.instance == nil)
        #expect(scratch.engine.openInstance(at: file) == nil, "the instance that arrived late still has the file")
        // And back in the editor the database opens as ever.
        try await model.resume()
        #expect(model.phase == .open)
        await model.close()
    }
}

@MainActor
func waitUntilLoaded(_ cache: ResultPageCache, row: Int) async throws {
    for _ in 0..<4_000 {
        if cache.isLoaded(row: row) { return }
        try await Task.sleep(nanoseconds: 5_000_000)
    }
    Issue.record("the page of row \(row) did not arrive")
}
