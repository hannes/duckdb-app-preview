// The models of the database window against the mock engine, without a screen: tabs and their
// texts on disk, runs and previews and what the pane shows, the stack of previous results,
// the page cache, statistics, extensions, the mode switch. Nothing here waits for an exact
// time: slow statements are interrupted, and everything else is awaited.
import Foundation
import Testing
import DuckDBEngine
import DuckDBEngineMock
@testable import Workbench

@MainActor
func mockWindow(store: TabStore? = nil, location: DatabaseLocation = .memory) async throws -> (MockEngine, DatabaseWindowModel) {
    let engine = MockEngine()
    engine.latency = 0
    let model = DatabaseWindowModel(engine: engine, location: location, store: store)
    try await model.open()
    return (engine, model)
}

@MainActor
func spans(_ engine: Engine, _ text: String) -> [StatementSpan] {
    engine.syntax.statements(in: text)
}

func temporaryDirectory() -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("duckdb-workbench-tests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@MainActor
func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
    for _ in 0..<2_000 {
        if condition() { return }
        try await Task.sleep(nanoseconds: 5_000_000)
    }
    Issue.record("timed out waiting for \(what)")
}

@Suite @MainActor struct QueryTabs {
    @Test func aWindowStartsWithOneNumberedTabAndNumbersAreNotReused() async throws {
        let (_, model) = try await mockWindow()
        #expect(model.tabs.map(\.title) == ["Query 1"])
        model.newTab()
        model.newTab(text: "FROM customers;", title: "Customers")
        #expect(model.tabs.map(\.title) == ["Query 1", "Query 2", "Customers"])
        #expect(model.selectedIndex == 2)
        #expect(model.closeTab(at: 1))
        model.newTab()
        #expect(model.tabs.map(\.title) == ["Query 1", "Customers", "Query 4"])
        #expect(model.tabs.allSatisfy { $0.session != nil })
        await model.close()
    }

    @Test func theLastTabIsNotClosedAndAClosedTabComesBackWithItsText() async throws {
        let (_, model) = try await mockWindow()
        #expect(!model.closeTab(at: 0))
        let second = model.newTab(text: "SELECT 42;", title: "Answer")
        second.selection = 3..<6
        #expect(model.closeTab(at: 1))
        #expect(model.closedTabs.map(\.text) == ["SELECT 42;"])
        let back = try #require(model.reopenClosedTab())
        #expect(back.text == "SELECT 42;" && back.title == "Answer" && back.selection == 3..<6)
        #expect(model.closedTabs.isEmpty)
        // An empty tab leaves nothing to bring back.
        model.newTab()
        model.closeTab(at: model.selectedIndex)
        #expect(model.closedTabs.isEmpty)
        await model.close()
    }

    @Test func tabsMoveCycleAndAreRenamed() async throws {
        let (_, model) = try await mockWindow()
        model.newTab(); model.newTab()
        model.select(0)
        model.moveTab(from: 0, to: 2)
        #expect(model.tabs.map(\.title) == ["Query 2", "Query 3", "Query 1"])
        #expect(model.selectedTab?.title == "Query 1")
        model.selectNeighbour(1)
        #expect(model.selectedIndex == 0)
        model.selectNeighbour(-1)
        #expect(model.selectedIndex == 2)
        model.rename(model.tabs[0], to: "  Revenue ")
        #expect(model.tabs[0].title == "Revenue")
        model.rename(model.tabs[0], to: "")
        #expect(model.tabs[0].title == "Query 2")
        await model.close()
    }

    @Test func textsPersistPerDatabaseAndScratchWindowsTakeSlots() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TabStore(directory: directory.appendingPathComponent("tabs"))
        let file = directory.appendingPathComponent("sales.duckdb")
        do {
            let (_, model) = try await mockWindow(store: store, location: .file(file))
            model.selectedTab?.text = "FROM orders;"
            let second = model.newTab(text: "SELECT 'ü';", title: "Umlaut")
            second.selection = 2..<4
            model.closeTab(at: 0)
            await model.close()
        }
        let (_, again) = try await mockWindow(store: store, location: .file(file))
        #expect(again.tabs.map(\.text) == ["SELECT 'ü';"])
        #expect(again.tabs[0].title == "Umlaut" && again.tabs[0].selection == 2..<4)
        #expect(again.closedTabs.map(\.text) == ["FROM orders;"])
        again.newTab()
        #expect(again.tabs.last?.title == "Query 3")
        await again.close()

        // Another file of the same name elsewhere has its own tabs.
        #expect(TabStore.key(forFile: file) != TabStore.key(forFile: directory.appendingPathComponent("other/sales.duckdb")))
        #expect(TabStore.key(forFile: file).hasPrefix("sales-"))

        // In-memory windows: the first is "scratch", a second one at the same time "scratch-2".
        let (_, first) = try await mockWindow(store: store)
        let (_, second) = try await mockWindow(store: store)
        first.selectedTab?.text = "SELECT 1;"
        second.selectedTab?.text = "SELECT 2;"
        #expect(first.workspaceKey == "scratch" && second.workspaceKey == "scratch-2")
        await first.close()
        await second.close()
        let (_, reopened) = try await mockWindow(store: store)
        #expect(reopened.tabs.map(\.text) == ["SELECT 1;"])
        await reopened.close()
    }

    @Test func aChangeOfTextIsWrittenWithoutClosing() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TabStore(directory: directory)
        let (_, model) = try await mockWindow(store: store)
        model.saveDelay = 0
        model.selectedTab?.text = "SELECT now();"
        try await waitUntil("the tabs' file") { store.load("scratch")?.tabs.first?.text == "SELECT now();" }
        await model.close()
    }

    @Test func closingAWindowLetsItsSessionsGo() async throws {
        weak var session: AnyObject?
        weak var tab: QueryTabModel?
        weak var window: DatabaseWindowModel?
        do {
            let (_, model) = try await mockWindow()
            model.selectedTab?.run(spans(model.engine, "SELECT * FROM customers"))
            await model.selectedTab?.waitForRun()
            session = model.selectedTab?.session
            tab = model.selectedTab
            window = model
            #expect(session != nil)
            await model.close()
        }
        // Tasks that were going when the window closed end by themselves.
        try await waitUntil("the window's objects to be released") { session == nil && tab == nil && window == nil }
    }

    @Test func aFileIsOpenInOneWindowOnlyAndFreeAgainAfterSuspending() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("one.duckdb")
        let (engine, model) = try await mockWindow(location: .file(file))
        #expect(engine.openInstance(at: file) != nil)
        let second = DatabaseWindowModel(engine: engine, location: .file(file))
        await #expect(throws: EngineError.self) { try await second.open() }
        if case .failed = second.phase {} else { Issue.record("the second window should say that it failed") }
        model.selectedTab?.text = "FROM orders;"
        await model.suspend()                       // the terminal gets the file
        #expect(model.phase == .suspended && engine.openInstance(at: file) == nil)
        #expect(model.tabs[0].text == "FROM orders;" && model.tabs[0].session == nil)
        try await model.resume()
        #expect(model.phase == .open && model.tabs[0].session != nil)
        await model.close()
        #expect(model.subtitle(homeDirectory: directory.path) == "~/one.duckdb")
    }
}

@Suite @MainActor struct RunsAndPreviews {
    @Test func aRunShowsItsRowsAndSaysSo() async throws {
        let (engine, model) = try await mockWindow()
        let tab = try #require(model.selectedTab)
        tab.text = "SELECT * FROM orders"
        tab.run(spans(engine, tab.text))
        #expect(tab.isRunning)
        await tab.waitForRun()
        let state = tab.paneState()
        #expect(!state.isRunning && state.source == .run)
        guard case .grid(let slot) = state.body else { Issue.record("no grid"); return }
        #expect(slot.current.rowCount == 1_000_000)
        #expect(state.status.hasPrefix("Run · 1,000,000 rows · 30 columns · "))
        #expect(state.trace?.operators.children.isEmpty == false && state.trace?.kind == .run)
        await model.close()
    }

    /// Live queries have an execution trace as well.
    @Test func whateverIsShownHasItsTraceOrItsPlan() async throws {
        let (engine, model) = try await mockWindow()
        let tab = try #require(model.selectedTab)
        func statement(_ text: String) -> StatementSpan { spans(engine, text)[0] }

        // A live preview: its own trace, marked as that of the capped statement.
        tab.text = "SELECT * FROM customers"
        guard case .result(let handle) = await tab.session!.preview(tab.text, policy: .patient) else { Issue.record("no preview"); return }
        tab.previewChanged(.result(handle, statement: statement(tab.text), elapsed: 0.004))
        var trace = try #require(tab.paneState().trace)
        #expect(trace.kind == .preview(rowLimit: 1000) && trace.title == "Plan of the capped preview" && trace.caption.contains("first 1,000 rows"))

        // A statement that is not previewed: the plan the engine gives without running anything.
        tab.text = "INSERT INTO notes SELECT * FROM notes"
        tab.previewChanged(.notPreviewable(.notAQuery(engine.syntax.kind(of: tab.text)), statement: statement(tab.text)))
        #expect(tab.paneState().trace == nil && tab.paneState().traceNote != nil)          // asked for, not there yet
        await tab.waitForEstimate()
        trace = try #require(tab.paneState().trace)
        #expect(trace.kind == .estimated && trace.operators.seconds == 0 && trace.operators.estimatedRows != nil && tab.paneState().traceNote == nil)
        // Where the engine has no plan (planning would act), that is said instead of an old trace.
        tab.text = "ATTACH 'x.duckdb'"
        tab.previewChanged(.notPreviewable(.notAQuery(engine.syntax.kind(of: tab.text)), statement: statement(tab.text)))
        await tab.waitForEstimate()
        #expect(tab.paneState().trace == nil && tab.paneState().traceNote?.contains("no plan") == true)
        // Back on the query: the preview's trace again.
        tab.text = "SELECT * FROM customers"
        tab.previewChanged(.result(handle, statement: statement(tab.text), elapsed: 0.004))
        #expect(tab.paneState().trace?.kind == .preview(rowLimit: 1000) && tab.estimate == nil)

        // A run: the trace of the full statement; a preview that was kept keeps its own.
        #expect(tab.keepPreview(sql: tab.text))
        tab.run(spans(engine, "SELECT * FROM orders"))
        await tab.waitForRun()
        #expect(tab.paneState().trace?.kind == .run && tab.paneState().trace?.statistics?.rowsReturned == tab.paneState().trace?.operators.rows)
        let kept = try #require(tab.history.entries.first { $0.origin == .preview })
        tab.history.view(kept)
        #expect(tab.paneState().trace?.kind == .preview(rowLimit: 1000))
        await model.close()
    }

    @Test func theOperatorTreeStepsRightOnlyWhereInputsMeet() {
        func scan(_ table: String, rows: Int, seconds: Double, estimated: Int? = nil) -> OperatorProfile {
            OperatorProfile(name: "SEQ_SCAN", seconds: seconds, rows: rows, rowsScanned: rows * 2, details: ["Table": table, "Projections": "a\nb"], estimatedRows: estimated)
        }
        let join = OperatorProfile(name: "HASH_JOIN", seconds: 0.1, rows: 5000, details: ["Join Type": "INNER", "Conditions": "a = b"], children: [
            OperatorProfile(name: "FILTER", seconds: 0.02, rows: 900, children: [scan("big", rows: 1_000_000, seconds: 0.6, estimated: 1000)]),
            scan("small", rows: 10, seconds: 0.001, estimated: 5000),
        ], estimatedRows: 5200)
        let plan = OperatorProfile(name: "ORDER_BY", seconds: 0.01, rows: 5000, children: [
            OperatorProfile(name: "PROJECTION", seconds: 0, rows: 5000, children: [OperatorProfile(name: "HASH_GROUP_BY", seconds: 0.25, rows: 5000, children: [join])])])
        let trace = ExecutionTrace(kind: .run, operators: plan, statistics: RunStatistics(seconds: 0.4, cpuSeconds: 1.2, rowsReturned: 5000))
        let rows = OperatorTree.rows(of: trace)
        #expect(rows.map(\.name) == ["ORDER_BY", "PROJECTION", "HASH_GROUP_BY", "HASH_JOIN", "FILTER", "SEQ_SCAN", "SEQ_SCAN"])
        // Four operators in a chain stay at the left; the join's two inputs are one step in, and the chain under the first stays there.
        #expect(rows.map(\.depth) == [0, 0, 0, 0, 1, 1, 1])
        #expect(rows.map(\.continuesChain) == [false, true, true, true, false, true, false])
        #expect(rows.map(\.isBranch) == [false, false, false, false, true, false, true] && rows.map(\.isLastBranch) == [false, false, false, false, false, false, true])
        // The join's line passes the row under its first input on the way to the second.
        #expect(rows.map(\.guides) == [[], [], [], [], [], [0], []])
        #expect(rows.map(\.path) == [[], [0], [0, 0], [0, 0, 0], [0, 0, 0, 0], [0, 0, 0, 0, 0], [0, 0, 0, 1]])
        // Times: bars relative to the slowest, shares of the whole; the slowest and what took a quarter are marked.
        #expect(rows[5].share == 1 && abs(rows[5].fraction - 0.6 / 0.981) < 1e-9 && rows.map(\.isSlow) == [false, false, true, false, false, true, false])
        // Estimates that were off by ten times or more say so, in both directions.
        #expect(rows[5].estimateNote == "1K× more than estimated" && rows[6].estimateNote == "500× fewer than estimated" && rows[3].estimateNote == nil)
        #expect(rows[3].summary == "inner · a = b" && rows[5].summary == "big" && rows[5].details.map(\.key) == ["Table", "Projections"] && rows[5].details[1].value == "a · b")
        let text = OperatorTree.text(of: trace)
        #expect(text.hasPrefix("Execution of the run: 400 ms · 1.20 s of processor time · 5,000 rows returned\n\nORDER_BY  10 ms (1.0%), 5,000 rows\n↑ PROJECTION"))
        #expect(text.contains("\n  └ SEQ_SCAN  1 ms (0.1%), 10 rows, 20 scanned, estimated 5,000 rows\n      Table: small\n"))

        // A plan that was not run: no times, nothing marked, estimates as the numbers.
        func planned(_ node: OperatorProfile) -> OperatorProfile {
            OperatorProfile(name: node.name, seconds: 0, rows: 0, details: node.details, children: node.children.map(planned), estimatedRows: node.estimatedRows ?? 7)
        }
        let estimated = ExecutionTrace(kind: .estimated, operators: planned(plan))
        #expect(OperatorTree.rows(of: estimated).allSatisfy { !$0.isSlow && $0.estimateNote == nil && $0.share == 0 })
        #expect(OperatorTree.text(of: estimated).contains("\nORDER_BY  estimated 7 rows\n") && estimated.caption.hasPrefix("Not run."))

        // The running line names the size of the result once it is worth a word; the disk guard speaks plainly.
        var tracker = RunProgressTracker(startedAt: 0)
        tracker.update(QueryProgress(fraction: 0.5, rowsProcessed: 10, totalRows: 20, elapsed: 1, resultBytes: 3 << 30), at: 1)
        #expect(tracker.state(at: 1).label == "50% · 1.00 s · 10 of 20 rows · result 3.0 GB so far")
        tracker.update(QueryProgress(fraction: 0.6, elapsed: 1.2, resultBytes: 4096), at: 1.2)
        #expect(tracker.state(at: 1.2).resultBytes == 3 << 30)                    // never less than was reported
        #expect(Words.bytes(900) == "900 bytes" && Words.bytes(1 << 20) == "1.0 MB" && Words.bytes(250 << 20) == "250 MB")
        let full = ErrorPresentation(SQLError(kind: .resources, type: "Out of Disk Space", message: "The result was stopped."), statement: "FROM big")
        #expect(full.title == "The result is too large for the free disk space" && full.kind == "Nothing is wrong with the statement")
        #expect(ErrorPresentation(SQLError(kind: .resources, type: "Out of Memory", message: "x"), statement: nil).title == "Out of Memory Error")
    }

    @Test func severalStatementsRunInOrderAndStopAtTheFirstError() async throws {
        let (engine, model) = try await mockWindow()
        let tab = try #require(model.selectedTab)
        var catalogChanges = 0
        tab.onCatalogChange = { catalogChanges += 1 }
        tab.text = "CREATE TABLE fresh (id INTEGER); INSERT INTO fresh VALUES (1); SELECT * FROM nope; SELECT 42"
        tab.run(spans(engine, tab.text))
        await tab.waitForRun()
        #expect(tab.runTotal == 4 && tab.runs.count == 3)
        #expect(catalogChanges == 1)
        var texts: [String] = []
        for index in 0..<3 {
            tab.selectRun(index)
            let state = tab.paneState()
            switch state.body {
            case .message(let text): texts.append(text)
            case .error(let error): texts.append(error.title)
            default: texts.append("?")
            }
            #expect(state.statementCount == 4 && state.statementIndex == index)
        }
        #expect(texts == ["Table created", "42 rows inserted", "Catalog Error"])
        #expect(tab.paneState().status.contains("statement 3 of 4"))
        // Each statement that ran left an entry in the stack, newest first.
        #expect(tab.history.entries.map(\.summary) == ["error", "42 rows inserted", "Table created"])
        await model.close()
    }

    @Test func aRunIsCancelledAndTheRestIsNotStarted() async throws {
        let (engine, model) = try await mockWindow()
        engine.slowSeconds = 60
        engine.showsPipelineProgress = true             // the mock's developer switch; the real engine reports none
        let tab = try #require(model.selectedTab)
        tab.tickInterval = 0.01
        tab.run(spans(engine, "SELECT * FROM events; SELECT 1"))
        try await waitUntil("progress and pipelines") { tab.progress != nil && tab.pipelines?.isEmpty == false }
        #expect(tab.paneState().isRunning)
        if case .running = tab.paneState().body {} else { Issue.record("the pane should say that it is running") }
        tab.cancelRun()
        await tab.waitForRun()
        #expect(!tab.isRunning && tab.runs.count == 1 && tab.progress == nil && tab.pipelines == nil)
        #expect(tab.paneState().status.hasPrefix("Run · cancelled after"))
        await model.close()
    }

    @Test func previewsKeepTheLastResultAndSayWhy() async throws {
        let (engine, model) = try await mockWindow()
        let tab = try #require(model.selectedTab)
        let session = try #require(tab.session)
        #expect({ if case .empty = tab.paneState().body { return true } else { return false } }())
        let statement = spans(engine, "FROM customers")[0]
        tab.text = statement.text
        guard case .result(let handle) = await session.preview(statement.text, policy: .patient) else { Issue.record("no preview"); return }
        tab.previewChanged(.result(handle, statement: statement, elapsed: 0.012))
        tab.showsPreviewNotes = true
        var state = tab.paneState()
        #expect(state.source == .preview && !state.isDimmed)
        #expect(state.status == "Preview · first 1,000 rows · 6 columns · 12 ms")

        tab.previewChanged(.waiting)
        state = tab.paneState()
        #expect(state.isDimmed && state.isPreviewing && state.banner == nil)

        tab.previewChanged(.paused(statement: statement))
        #expect(tab.paneState().banner == "Preview paused: press ⌘↩ to run")
        #expect(!tab.paneState().isDimmed)

        tab.previewChanged(.notPreviewable(.notAQuery(.insert), statement: statement))
        #expect(tab.paneState().banner == "Not previewed: statement changes data. ⌘↩ to run")

        // Remote previews that ask first: the line offers the question until "Not Now", and again after an edit.
        tab.previewChanged(.notPreviewable(.remoteNeedsConsent("https://"), statement: statement))
        #expect(tab.paneState().remoteConsent == "https://" && tab.paneState().banner == "Preview reads from https://…")
        tab.consentDeclined = true
        #expect(tab.paneState().remoteConsent == nil)
        tab.text += " "
        #expect(tab.paneState().remoteConsent == "https://")

        let error = SQLError(kind: .binding, type: "Binder", message: "Referenced column \"x\" not found\nCandidates: y", range: 7..<8)
        tab.previewChanged(.error(error, statement: statement))
        state = tab.paneState()
        // (The error is the editor's to show, by the statement: the pane dims the rows and repeats nothing.)
        #expect(state.isDimmed && state.banner == nil)
        if case .grid = state.body {} else { Issue.record("the last good result should stay") }
        tab.previewTarget = PreviewTargetInfo(kind: .cte, name: "recent", range: NSRange(location: 0, length: 4), statementIndex: 0)
        tab.previewChanged(.result(handle, statement: statement, elapsed: 0.012))
        #expect(tab.paneState().status.hasPrefix("Preview of CTE recent · first 1,000 rows"))
        tab.previewTarget = nil

        // A second preview replaces the first and disposes of its handle.
        guard case .result(let next) = await session.preview("FROM empty", policy: .patient) else { Issue.record("no preview"); return }
        tab.previewChanged(.result(next, statement: statement, elapsed: 0.001))
        await #expect(throws: EngineError.self) { _ = try await handle.page(offset: 0, count: 1) }
        #expect(tab.paneState().status.hasPrefix("Preview · 0 rows"))
        await model.close()
    }

    @Test func aPreviewOfUneditedTextDoesNotReplaceTheRun() async throws {
        let (engine, model) = try await mockWindow()
        let tab = try #require(model.selectedTab)
        let session = try #require(tab.session)
        tab.text = "SELECT * FROM orders"
        let statement = spans(engine, tab.text)[0]
        tab.run([statement])
        await tab.waitForRun()
        guard case .result(let preview) = await session.preview(statement.text, policy: .patient) else { Issue.record("no preview"); return }
        tab.previewChanged(.result(preview, statement: statement, elapsed: 0.01))
        #expect(tab.paneState().source == .run)
        // Once the text is edited, the newest preview is what is shown.
        tab.text = "SELECT * FROM orders "
        tab.previewChanged(.waiting)
        #expect(tab.paneState().isDimmed)
        guard case .result(let newer) = await session.preview(statement.text, policy: .patient) else { Issue.record("no preview"); return }
        tab.previewChanged(.result(newer, statement: statement, elapsed: 0.01))
        #expect(tab.paneState().source == .preview)
        await model.close()
    }

    @Test func sortingCyclesAndTheUnavailableCaseIsSaid() async throws {
        let (engine, model) = try await mockWindow()
        let tab = try #require(model.selectedTab)
        tab.run(spans(engine, "SELECT * FROM customers"))
        await tab.waitForRun()
        let slot = try #require(tab.visibleSlot)
        await slot.toggleSort(column: 0)
        #expect(slot.sort.indicator(for: 0) == .ascending && slot.current === slot.base || slot.current !== slot.base)
        await slot.toggleSort(column: 0)
        #expect(slot.sort.indicator(for: 0) == .descending)
        #expect(try await slot.current.page(offset: 0, count: 1).text(row: 0, column: 0) == "5000")
        await slot.toggleSort(column: 0)
        #expect(slot.sort.key == nil && slot.current === slot.base)

        final class NoSort: ResultHandle, @unchecked Sendable {
            let inner: ResultHandle
            init(_ inner: ResultHandle) { self.inner = inner }
            var columns: [ResultColumn] { inner.columns }
            var rowCount: Int { inner.rowCount }
            var isComplete: Bool { inner.isComplete }
            func page(offset: Int, count: Int) async throws -> ResultPage { try await inner.page(offset: offset, count: count) }
            func sorted(by keys: [SortKey]) async throws -> ResultHandle { throw EngineError.unavailable("Sorting a result") }
            var statistics: ColumnStatistics { inner.statistics }
            func dispose() { inner.dispose() }
        }
        let refusing = ResultSlot(NoSort(slot.base))
        await refusing.toggleSort(column: 1)
        #expect(refusing.sort.key == nil && refusing.sortNotice == "Sorting is not available yet.")
        var state = SortState()
        state.toggle(column: 2); state.toggle(column: 5)
        #expect(state.key == SortKey(column: 5, ascending: true) && state.indicator(for: 2) == .none)
        await model.close()
    }

    @Test func statementsOfARunRequest() throws {
        let syntax = try DuckDBSyntax.make()
        let text = "SELECT 1;\nSELECT 2;\nSELECT 3"
        #expect(RunRequest.statements(in: text, selection: NSRange(location: 12, length: 0), scope: .statementOrSelection, syntax: syntax).map(\.text) == ["SELECT 2"])
        #expect(RunRequest.statements(in: text, selection: NSRange(location: 0, length: 0), scope: .all, syntax: syntax).count == 3)
        // A selection runs every statement it touches, whole.
        let selected = RunRequest.statements(in: text, selection: NSRange(location: 14, length: 10), scope: .statementOrSelection, syntax: syntax)
        #expect(selected.map(\.text) == ["SELECT 2", "SELECT 3"])
        #expect(selected.first?.range == 10..<18)
        #expect(RunRequest.statements(in: "  ", selection: NSRange(location: 1, length: 0), scope: .statementOrSelection, syntax: syntax).isEmpty)
    }
}

@Suite @MainActor struct TheStackOfResults {
    @Test func runsLeaveEntriesNewestFirstAndOlderOnesAreShownAgain() async throws {
        let (engine, model) = try await mockWindow()
        let tab = try #require(model.selectedTab)
        for text in ["SELECT * FROM customers", "INSERT INTO notes VALUES (1)", "SELECT * FROM nope", "SELECT * FROM orders"] {
            tab.text = text
            tab.run(spans(engine, text))
            await tab.waitForRun()
        }
        let history = tab.history
        #expect(history.entries.map(\.title) == ["SELECT orders", "SELECT nope", "INSERT notes", "SELECT customers"])
        #expect(history.entries.map(\.summary) == ["1M rows", "error", "42 rows inserted", "5K rows"])
        #expect(history.viewed == nil)

        history.view(history.entries[3])
        let state = tab.paneState()
        #expect(state.isHistorical && state.status.hasPrefix("Run · 5,000 rows · 6 columns"))
        #expect(state.banner?.hasPrefix("Result from ") == true && state.banner?.hasSuffix("3 results ago") == true)
        guard case .grid(let slot) = state.body else { Issue.record("no grid"); return }
        #expect(try await slot.current.page(offset: 0, count: 1).rowCount == 1)

        history.step(-1)                                   // newer: the insert
        if case .message(let text) = tab.paneState().body { #expect(text == "42 rows inserted") } else { Issue.record("no message") }
        history.step(-1)                                   // newer: the error
        if case .error(let error) = tab.paneState().body { #expect(error.title == "Catalog Error") } else { Issue.record("no error") }
        history.step(-1)
        #expect(history.viewed === history.entries[0])
        history.step(-1)                                   // past the newest: live again
        #expect(history.viewed == nil && !tab.paneState().isHistorical)
        history.step(1); history.step(1); history.step(1); history.step(1); history.step(1)
        #expect(history.viewed === history.entries[3])    // stays at the oldest

        // A new run returns to the live result.
        tab.run(spans(engine, "SELECT 1"))
        await tab.waitForRun()
        #expect(history.viewed == nil && history.entries.count == 5)
        await model.close()
    }

    @Test func aPreviewDoesNotTakeTheViewAwayAndIsKeptOnlyWhenAsked() async throws {
        let (engine, model) = try await mockWindow()
        let tab = try #require(model.selectedTab)
        let session = try #require(tab.session)
        tab.run(spans(engine, "SELECT * FROM customers"))
        await tab.waitForRun()
        tab.history.view(tab.history.entries[0])
        tab.text = "FROM orders"
        let statement = spans(engine, tab.text)[0]
        guard case .result(let handle) = await session.preview(statement.text, policy: .patient) else { Issue.record("no preview"); return }
        tab.previewChanged(.result(handle, statement: statement, elapsed: 0.01))
        #expect(tab.history.entries.count == 1)            // previews are not entries by themselves
        #expect(tab.paneState().isHistorical && tab.history.hasNewerPreview)
        #expect(tab.paneState().banner?.contains("a newer preview is waiting") == true)
        tab.history.view(nil)
        #expect(tab.paneState().source == .preview && !tab.history.hasNewerPreview)

        #expect(tab.keepPreview(sql: statement.text))
        #expect(!tab.keepPreview(sql: statement.text))     // once
        #expect(tab.history.entries.first?.isPinned == true && tab.history.entries.first?.origin == .preview)
        // The next preview does not dispose of the one that was kept.
        guard case .result(let next) = await session.preview("FROM customers", policy: .patient) else { Issue.record("no preview"); return }
        tab.previewChanged(.result(next, statement: statement, elapsed: 0.01))
        #expect(try await handle.page(offset: 0, count: 1).rowCount == 1)
        await model.close()
    }

    @Test func overTheBudgetTheStalestUnpinnedResultsExpireAcrossTabs() async throws {
        let (engine, model) = try await mockWindow()
        model.resultBudget.limit = nil
        let first = try #require(model.selectedTab)
        let second = model.newTab()
        for (tab, text) in [(first, "SELECT * FROM orders"), (first, "SELECT * FROM customers"), (second, "SELECT * FROM orders"), (second, "SELECT * FROM customers"), (second, "SELECT * FROM orders")] {
            tab.run(spans(engine, text))
            await tab.waitForRun()
        }
        let big = EstimatedResultSizing().approximateBytes(of: try #require(first.history.entries[1].slot?.base))
        #expect(big == 1_000_000 * 30 * 24)
        #expect(model.resultBudget.usedBytes > 3 * big)
        second.history.setPinned(second.history.entries[2], true)          // the oldest big result of the second tab
        first.history.view(first.history.entries[1])                        // being looked at
        model.resultBudget.limit = 2 * big + big / 2
        // Left alone: the one on screen, the pinned one, the newest of each tab. Only a small one could go.
        #expect(first.history.entries.map(\.isExpired) == [false, false])
        #expect(second.history.entries.map(\.isExpired) == [false, true, false])
        #expect(model.resultBudget.usedBytes > model.resultBudget.limit!)
        first.history.view(nil)
        model.resultBudget.enforce()
        #expect(first.history.entries.map(\.isExpired) == [false, true])
        let stub = first.history.entries[1]
        #expect(stub.sql == "SELECT * FROM orders" && stub.summary == "1M rows, expired" && stub.rowCount == 1_000_000)
        first.history.view(stub)
        if case .message(let text) = first.paneState().body { #expect(text == "This result has expired") } else { Issue.record("an expired stub is a message") }

        // Pins alone over the budget: nothing more can be given back, and that is known.
        #expect(!model.resultBudget.pinsExceedLimit)
        model.resultBudget.limit = big / 2
        #expect(model.resultBudget.pinsExceedLimit)
        #expect(second.history.entries[2].isExpired == false)
        await model.close()
    }

    @Test func theCountLimitDropsTheOldestAndRemovingDisposes() async throws {
        let (engine, model) = try await mockWindow()
        model.resultBudget.entriesPerTab = 3
        let tab = try #require(model.selectedTab)
        for text in ["SELECT 1 FROM customers", "SELECT 2 FROM customers", "SELECT 3 FROM customers", "SELECT 4 FROM customers"] {
            tab.run(spans(engine, text))
            await tab.waitForRun()
        }
        #expect(tab.history.entries.map(\.sql) == ["SELECT 4 FROM customers", "SELECT 3 FROM customers", "SELECT 2 FROM customers"])
        let entry = tab.history.entries[1]
        let handle = try #require(entry.slot?.base)
        tab.history.remove(entry)
        #expect(tab.history.entries.count == 2)
        await #expect(throws: EngineError.self) { _ = try await handle.page(offset: 0, count: 1) }
        await model.close()
    }

    /// A pinned result is kept until the person lets it go: the count limit never takes one, so a pin that would
    /// leave no room for the next result is refused, and said.
    @Test func aPinnedResultIsNeverDroppedByTheCountLimit() async throws {
        let (engine, model) = try await mockWindow()
        model.resultBudget.entriesPerTab = 3
        let tab = try #require(model.selectedTab)
        func run(_ text: String) async { tab.run(spans(engine, text)); await tab.waitForRun() }
        for text in ["SELECT 1 FROM customers", "SELECT 2 FROM customers", "SELECT 3 FROM customers"] { await run(text) }
        let history = tab.history
        #expect(history.pinLimit == 2 && history.canPin)
        #expect(history.setPinned(history.entries[2], true) && history.setPinned(history.entries[1], true))
        // The third pin would leave no place for a new result: refused, with the words for it.
        #expect(!history.canPin && !history.setPinned(history.entries[0], true) && !history.entries[0].isPinned)
        #expect(history.pinRefusal == "This tab has 2 pinned results, the most it keeps beside the latest one. Unpin or remove one to pin another.")
        // New results come and go; the pinned ones stay, also while one of the others is looked at.
        await run("SELECT 4 FROM customers")
        history.view(history.entries[0])
        await run("SELECT 5 FROM customers")
        await run("SELECT 6 FROM customers")
        #expect(history.entries.map(\.sql) == ["SELECT 6 FROM customers", "SELECT 2 FROM customers", "SELECT 1 FROM customers"], "\(history.entries.map(\.sql))")
        #expect(history.entries.map(\.isPinned) == [false, true, true])
        // Unpinning is always possible, and makes room for another pin.
        #expect(history.setPinned(history.entries[2], false) && history.canPin && history.setPinned(history.entries[0], true))
        await model.close()
    }

    /// A stub whose rows are gone is the first to go, but not while it is the one on screen: what the person
    /// looks at (its statement, and Run Again) does not vanish because a result arrived.
    @Test func theStubOnScreenIsNotTheFirstToGo() async throws {
        let (engine, model) = try await mockWindow()
        model.resultBudget.entriesPerTab = 3
        let tab = try #require(model.selectedTab)
        func run(_ text: String) async { tab.run(spans(engine, text)); await tab.waitForRun() }
        for text in ["SELECT 1 FROM customers", "SELECT 2 FROM customers", "SELECT 3 FROM customers"] { await run(text) }
        let history = tab.history
        let stub = history.entries[1]
        stub.slot?.dispose()
        stub.content = .expired
        history.view(stub)
        // (An entry that arrives while the stub is looked at: a preview that is pinned, a result that comes back.)
        history.add(sql: "SELECT 4 FROM customers", kind: .select, origin: .preview, elapsed: 0, content: .message("kept"), trace: nil)
        #expect(history.entries.map(\.sql) == ["SELECT 4 FROM customers", "SELECT 3 FROM customers", "SELECT 2 FROM customers"], "\(history.entries.map(\.sql))")
        #expect(history.viewed === stub)
        // Not looked at any more, it goes before a result that has its rows.
        history.view(nil)
        history.add(sql: "SELECT 5 FROM customers", kind: .select, origin: .preview, elapsed: 0, content: .message("kept"), trace: nil)
        #expect(history.entries.map(\.sql) == ["SELECT 5 FROM customers", "SELECT 4 FROM customers", "SELECT 3 FROM customers"], "\(history.entries.map(\.sql))")
        await model.close()
    }

    /// What is done with an earlier result (from its menu, which may have been opened for another tab than the one
    /// in front by the time an item is chosen) is done in the tab the result belongs to.
    @Test func anEarlierResultBelongsToItsTabWhicheverIsInFront() async throws {
        let (engine, model) = try await mockWindow()
        let first = try #require(model.selectedTab)
        first.run(spans(engine, "SELECT * FROM customers"))
        await first.waitForRun()
        let entry = try #require(first.history.entries.first)
        let second = model.newTab()
        #expect(model.selectedTab === second)
        #expect(model.tab(owning: entry) === first)
        // Pinned, and removed, where it is: the tab in front is left alone.
        #expect(model.setPinned(entry, true) == true && entry.isPinned)
        model.remove(entry)
        #expect(first.history.entries.isEmpty && model.tab(owning: entry) == nil)
        // An entry of no tab of the window (its tab was closed meanwhile): nothing is done.
        #expect(model.setPinned(entry, true) == nil)
        await model.close()
    }

    @Test func closingATabDisposesItsResultsAndSuspendingKeepsTheSQL() async throws {
        // (A database file: one in memory is not closed for the terminal.)
        let (engine, model) = try await mockWindow(location: .file(temporaryDirectory().appendingPathComponent("stack.duckdb")))
        let tab = model.newTab()
        tab.run(spans(engine, "SELECT * FROM customers"))
        await tab.waitForRun()
        let handle = try #require(tab.history.entries.first?.slot?.base)
        let other = try #require(model.tabs.first)
        other.run(spans(engine, "SELECT * FROM customers; INSERT INTO notes VALUES (1)"))
        await other.waitForRun()
        model.closeTab(at: 1)
        await #expect(throws: EngineError.self) { _ = try await handle.page(offset: 0, count: 1) }
        #expect(tab.history.entries.isEmpty)
        // The terminal takes the database: rows are gone, what was asked stays to be run again.
        await model.suspend()
        #expect(other.history.entries.map(\.summary) == ["42 rows inserted", "5K rows, expired"])
        await model.close()
    }

    @Test func clearingLeavesTheLiveResultAndThePinsUnlessAsked() async throws {
        let persistence = InMemoryResultPersistence()
        let (engine, model) = try await mockWindow()
        model.resultPersistence = persistence
        let tab = try #require(model.selectedTab)
        for text in ["SELECT 1 FROM customers", "SELECT 2 FROM customers", "INSERT INTO notes VALUES (1)", "SELECT 3 FROM customers"] {
            tab.text = text                                                     // (as in the editor: a tab without text keeps no live result)
            tab.run(spans(engine, text))
            await tab.waitForRun()
        }
        let pinned = tab.history.entries[3]
        let gone = try #require(tab.history.entries[2].slot?.base)
        let shown = try #require(tab.history.entries[0].slot?.base)                 // the result of the last run: on screen
        tab.history.setPinned(pinned, true)
        tab.history.view(tab.history.entries[1])
        #expect(persistence.records.count == 3 && model.resultBudget.usedBytes > 0)
        tab.history.clear()
        #expect(tab.history.entries.map(\.sql) == ["SELECT 1 FROM customers"] && tab.history.viewed == nil)
        #expect(persistence.records.count == 2)                                    // the pin, and the one on screen until the tab lets go of it
        await #expect(throws: EngineError.self) { _ = try await gone.page(offset: 0, count: 1) }
        if case .grid = tab.paneState().body {} else { Issue.record("the live result of the last run stays on screen") }
        #expect(try await shown.page(offset: 0, count: 1).rowCount == 1)           // and stays a grid that scrolls
        tab.history.clear()                                                         // nothing left to clear but the pin
        #expect(tab.history.entries.count == 1)
        tab.history.clear(includingPinned: true)
        #expect(tab.history.entries.isEmpty && persistence.records.count == 1 && model.resultBudget.usedBytes == 0)
        tab.run(spans(engine, "INSERT INTO notes VALUES (2)"))                     // the next run takes its place: now it is gone, from the store too
        await tab.waitForRun()
        #expect(persistence.records.isEmpty)
        await #expect(throws: EngineError.self) { _ = try await shown.page(offset: 0, count: 1) }
        await model.close()
    }

    /// The strip of results asks for every entry's title whenever anything of the tab changes.
    @Test func theTitleOfAnEntryIsWorkedOutOnce() {
        let sql = "SELECT " + (0..<20_000).map { "range + \($0) AS c\($0)" }.joined(separator: ", ") + " FROM range(10)"
        let entry = ResultEntry(sql: sql, kind: .select, origin: .run, date: Date(), elapsed: 0, content: .message("done"), trace: nil, bytes: 0)
        let clock = ContinuousClock(), start = clock.now
        var asked = 0
        while asked < 200, clock.now - start < .seconds(2) {
            #expect(entry.title == "SELECT range")
            asked += 1
        }
        #expect(asked == 200, "the title of a long statement was worked out \(asked) times in two seconds")
    }

    @Test func titlesComeFromATitleCommentOrTheStatement() {
        #expect(ResultEntry.title(for: "-- title: Revenue by country\nSELECT 1") == "Revenue by country")
        #expect(ResultEntry.title(for: "-- a remark\nSELECT a, b FROM sales.orders WHERE x") == "SELECT sales.orders")
        #expect(ResultEntry.title(for: "FROM customers") == "FROM customers")
        #expect(ResultEntry.title(for: "CREATE OR REPLACE TABLE IF NOT EXISTS trips AS SELECT 1") == "CREATE trips")
        #expect(ResultEntry.title(for: "SELECT 42") == "SELECT 42")
        let statement = StatementSpan(index: 1, range: 38..<46, text: "SELECT 2")
        #expect(QueryTabModel.titleComment(before: statement, in: "SELECT 1;\n-- title: The second one   \nSELECT 2") == "-- title: The second one\n")
        #expect(QueryTabModel.titleComment(before: StatementSpan(index: 0, range: 0..<8, text: "SELECT 1"), in: "SELECT 1") == "")
        let now = Date(timeIntervalSince1970: 1_800_000_000), zone = TimeZone(identifier: "UTC")!
        #expect(ResultHistory.dated(now.addingTimeInterval(-60), now: now, timeZone: zone) == "07:59")
        #expect(ResultHistory.dated(now.addingTimeInterval(-86_400), now: now, timeZone: zone) == "yesterday 08:00")
        #expect(ResultHistory.dated(now.addingTimeInterval(-10 * 86_400), now: now, timeZone: zone) == "5 Jan 08:00")
    }

    @Test func keptResultsComeBackAfterARelaunchDatedAndNeverAsFresh() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TabStore(directory: directory)
        let persistence = InMemoryResultPersistence()
        var tabID: UUID?
        do {
            let engine = MockEngine(); engine.latency = 0
            let model = DatabaseWindowModel(engine: engine, location: .memory, store: store)
            model.resultPersistence = persistence
            try await model.open()
            let tab = try #require(model.selectedTab)
            tabID = tab.id
            tab.text = "SELECT * FROM customers"
            tab.run(spans(engine, "SELECT * FROM customers; SELECT * FROM orders; INSERT INTO notes VALUES (1)"))
            await tab.waitForRun()
            tab.history.setPinned(tab.history.entries[2], true)
            let closed = model.newTab()
            closed.run(spans(engine, "SELECT * FROM customers"))
            await closed.waitForRun()
            #expect(persistence.records.count == 3)            // rows only: messages are not in the store
            model.closeTab(at: model.selectedIndex)             // closed for good: its result leaves the store
            #expect(persistence.records.count == 2)
            await model.close()                                 // the window's tabs come back: their results stay
            #expect(persistence.records.count == 2)
        }
        let engine = MockEngine(); engine.latency = 0
        let model = DatabaseWindowModel(engine: engine, location: .memory, store: store)
        model.resultPersistence = persistence
        try await model.open()
        let tab = try #require(model.selectedTab)
        #expect(tab.id == tabID)
        // (The card of the statement that left no rows is back as well, from the tab's own state.)
        #expect(tab.history.entries.map(\.title) == ["INSERT notes", "SELECT orders", "SELECT customers"])
        #expect(tab.history.entries.map(\.isPinned) == [false, false, true])
        #expect(tab.history.entries.map(\.isFromPreviousSession) == [true, true, true])
        if case .message = tab.history.entries[0].content {} else { Issue.record("the card without rows is not a message") }
        // Nothing restored is shown by itself.
        #expect(tab.history.viewed == nil)
        if case .empty = tab.paneState().body {} else { Issue.record("the live result starts empty") }
        tab.history.view(tab.history.entries[1])
        #expect(tab.paneState().banner?.hasSuffix("from a previous session") == true)
        await model.close()

        // The store had to be discarded: the entries are stubs with their SQL.
        persistence.loseRows()
        let third = DatabaseWindowModel(engine: engine, location: .memory, store: store)
        third.resultPersistence = persistence
        try await third.open()
        #expect(third.selectedTab?.history.entries.dropFirst().map(\.summary) == ["1M rows, expired", "5K rows, expired"])
        #expect(third.selectedTab?.history.entries.map(\.sql) == ["INSERT INTO notes VALUES (1)", "SELECT * FROM orders", "SELECT * FROM customers"])
        await third.close()

        // Without a store (the setting is off, or the engine has none) nothing comes back.
        let fourth = DatabaseWindowModel(engine: engine, location: .memory, store: store)
        try await fourth.open()
        #expect(fourth.selectedTab?.history.entries.isEmpty == true)
        await fourth.close()
    }
}
