// `DuckDB --render-shots <dir> --home <dir> --session-check many-views`: windows that hold very much of one thing,
// with the app's own windows (off every screen), its engine and the scripted assistant. Each action is timed, with
// the longest time the main thread took no other work during it and the memory it added:
//
//   log       one turn whose query log has 24 steps, three times what a turn may take (DUCKDB_APP_MANY_VIEWS_STEPS
//             for another number: the views of the steps are laid out by the window, and that grows faster than
//             their number): the turn, and the log shut and opened
//   sidebar   a database of 5,000 tables and one table of 2,000 columns: the catalog arrives, the schema and the
//             wide table are opened, the list is scrolled, the filter is typed letter by letter and cleared
//   grid      a result of 2,000 columns: the run, scrolling to the last column, Select All. (A table view goes through
//             all its columns for each one it is given, and through all headers for the cursors over their dividers:
//             two thousand columns are about half a second of that, which is allowed here.)
//   strip     50 results of one query tab: the runs, and one of the earlier results chosen
//   tabs      40 query tabs in one window: what a new tab costs at the start and at the end, and a walk through them
//   windows   20 windows: what a new window costs at the start and at the end
//
// What takes the main thread for longer than `limit`, or grows faster than its count, is a failure.
import AppKit
import Assistant
import DuckDBEngine
import LauncherCore
import Workbench

/// The longest time the main thread took to get to a block it was given, since the last look.
final class MainThreadWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var longest = 0.0
    private var running = true

    init() {
        Thread.detachNewThread { [self] in
            while lock.withLock({ running }) {
                let sent = ProcessInfo.processInfo.systemUptime
                let done = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { done.signal() }
                done.wait()
                let took = ProcessInfo.processInfo.systemUptime - sent
                lock.withLock { longest = max(longest, took) }
                Thread.sleep(forTimeInterval: 0.002)
            }
        }
    }

    func take() -> Double { lock.withLock { let held = longest; longest = 0; return held } }
    func stop() { lock.withLock { running = false } }
}

extension Shots {
    static func manyViewsCheck(_ options: Options) async throws {
        guard Surroundings.homeIsIsolated else { throw Failure(description: "many-views: only with a home directory of its own (CFFIXED_USER_HOME, HOME)") }
        let only = Set((ProcessInfo.processInfo.environment["DUCKDB_APP_MANY_VIEWS"] ?? "").split(separator: ",").map(String.init))
        func wants(_ part: String) -> Bool { only.isEmpty || only.contains(part) }
        var failures: [String] = []
        func expect(_ holds: Bool, _ what: String) { if !holds { failures.append(what); print("many-views: WRONG: \(what)") } }
        for name in ["Session", "Tabs", "results", "scratch"] { try? FileManager.default.removeItem(at: options.home.appendingPathComponent(name)) }
        let steps = Int(ProcessInfo.processInfo.environment["DUCKDB_APP_MANY_VIEWS_STEPS"] ?? "") ?? 24
        let script = MockScript((0..<steps).map { .call(ToolName.runQuery, ["sql": "SELECT \($0) AS step, 'duck' AS name"]) } + [.say("That took **\(steps)** steps.")])
        let assistant = MockAssistant(library: MockModelLibrary(physicalMemory: 64 << 30, ready: ["slide-rule-12b"]), fallback: script)
        let coordinator = try coordinator(options, ask: AskServices.mock(assistant))
        coordinator.makeReady()
        guard coordinator.openFirstWindow(testInput: []) else { throw Failure(description: "no first window") }
        try await settle(coordinator)
        let window = coordinator.windows[0]
        window.chooseSegmentForChecks(1)
        await pause(0.5)
        let watch = MainThreadWatch()
        defer { watch.stop() }
        let clock = ContinuousClock()
        let limit = 0.1
        func seconds(_ duration: Duration) -> Double { Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18 }
        func text(_ value: Double) -> String { String(format: "%.3f", value) }
        /// One action: the time to its end, the longest hold of the main thread (the drawing behind it included), the memory added.
        @discardableResult func measure(_ name: String, in host: DatabaseWindowController? = nil, limit allowed: Double? = limit, _ action: () async throws -> Void) async throws -> Double {
            await pause(0.15)
            _ = watch.take()
            let before = megabytesInUse(), start = clock.now
            try await action()
            let took = seconds(clock.now - start)
            (host ?? window).window.displayIfNeeded()
            await pause(0.3)
            let held = watch.take()
            print("many-views: \(name): \(text(took)) s; the main thread was held for at most \(text(held)) s; \(megabytesInUse() - before) MB more")
            fflush(stdout)
            if let allowed { expect(held <= allowed, "\(name) held the main thread for \(text(held)) s") }
            return held
        }
        guard let tab = window.model.selectedTab, let session = tab.session else { throw Failure(description: "no query tab with a session") }

        // MARK: log
        if wants("log") {
            window.chooseSegmentForChecks(0)
            await pause(0.5)
            guard let asking = window.surfaces.askArea?.shown else { throw Failure(description: "no conversation shows") }
            let conversation = window.model.ask
            conversation.usesToolSession = true
            conversation.maxToolCalls = steps + 10
            try await measure("log: a turn of \(steps) steps", limit: nil) {
                guard conversation.ask("Count the ducks in \(steps) steps.") != nil else { throw Failure(description: "the question was not taken") }
                await conversation.waitUntilIdle()
                asking.view.layoutSubtreeIfNeeded()
            }
            guard let turn = conversation.turns.last else { throw Failure(description: "no turn") }
            print("many-views: log: the turn ended \(turn.state)\(turn.failure.map { " (\($0.prefix(300)))" } ?? "") with \(turn.steps.count) steps in its log")
            expect(turn.steps.count >= steps, "the turn has \(turn.steps.count) steps, not \(steps)")
            try await measure("log: the log is shut") {
                conversation.setTraceExpanded(false, for: turn.id)
                asking.view.layoutSubtreeIfNeeded()
            }
            try await measure("log: the log is opened again") {
                conversation.setTraceExpanded(true, for: turn.id)
                asking.view.layoutSubtreeIfNeeded()
            }
            try await measure("log: the window is made narrower") {
                var frame = window.window.frame
                frame.size.width -= 160
                window.window.setFrame(frame, display: true)
            }
            window.chooseSegmentForChecks(1)
            await pause(0.3)
        }

        // MARK: sidebar
        if wants("sidebar") {
            let tables = 5_000, columns = 2_000
            for index in 0..<tables {
                let outcome = await session.run("CREATE TABLE ducks_\(String(format: "%04d", index)) (id INTEGER, name VARCHAR, pond_\(index % 50) DOUBLE)", onProgress: nil)
                if case .failed(let error) = outcome.status { throw Failure(description: "many-views: table \(index): \(error)") }
            }
            _ = await session.run("CREATE TABLE wide (" + (0..<columns).map { "measure_\($0) DOUBLE" }.joined(separator: ", ") + ")", onProgress: nil)
            let name = window.model.catalog.databases.first(where: \.isMain)?.name ?? window.model.databaseName
            try await measure("sidebar: the catalog of \(tables) tables arrives") {
                window.model.refreshCatalog()
                await window.model.waitForCatalog()
                window.sidebar.view.layoutSubtreeIfNeeded()
            }
            let closed = window.sidebar.rowCountForChecks
            try await measure("sidebar: the schema is opened") { window.sidebar.expand(path: [name, "main"]) }
            let open = window.sidebar.rowCountForChecks
            expect(open >= tables, "the sidebar has \(open) rows with the schema open (\(closed) before)")
            try await measure("sidebar: the table of \(columns) columns is opened") { window.sidebar.expand(path: [name, "main", "wide"]) }
            expect(window.sidebar.rowCountForChecks >= open + columns, "the sidebar has \(window.sidebar.rowCountForChecks) rows with the wide table open")
            for share in [0.5, 1.0, 0.0] as [CGFloat] {
                try await measure("sidebar: scrolled to \(Int(share * 100)) %") { window.sidebar.scrollForChecks(toShare: share) }
            }
            let beforeFilter = window.sidebar.rowCountForChecks
            var typed = ""
            for letter in "pond_7" {
                typed.append(letter)
                try await measure("sidebar: the filter is \(typed.debugDescription) (\(window.sidebar.rowCountForChecks) rows before)") { window.sidebar.filterForChecks(typed) }
            }
            try await measure("sidebar: the filter is cleared") { window.sidebar.filterForChecks("") }
            // (What was open before the filter was typed is open after it is cleared: the table of many columns among it.)
            expect(window.sidebar.rowCountForChecks == beforeFilter, "the sidebar has \(window.sidebar.rowCountForChecks) rows after the filter is cleared, \(beforeFilter) before it was typed")
            // A table is shown from the editor ("Show in Sidebar"): far down the list, and with a filter that hides it.
            for filter in ["", "pond_7"] {
                window.sidebar.filterForChecks(filter)
                window.sidebar.scrollForChecks(toShare: 0)
                let far = [name, "main", "ducks_4321"]
                try await measure("sidebar: a table far down is shown from the editor\(filter.isEmpty ? "" : ", with a filter that hides it")") {
                    window.queryArea(window.queryArea, revealTable: far)
                    window.sidebar.view.layoutSubtreeIfNeeded()
                }
                expect(window.sidebar.selectedPathForChecks == far && window.sidebar.selectionIsInSightForChecks,
                       "a table shown from the editor\(filter.isEmpty ? "" : " with a filter that hides it"): selected is \(window.sidebar.selectedPathForChecks ?? []), in sight \(window.sidebar.selectionIsInSightForChecks)")
            }
            window.sidebar.filterForChecks("")
            // The sidebar out of sight, not by the person's hand: a table shown from the editor brings it back, and
            // that is not the person's choice of how the sidebar is to stay.
            let decided = window.sidebarRule.userDecided
            window.collapseSidebarForChecks()
            window.queryArea(window.queryArea, revealTable: [name, "main", "ducks_0007"])
            await pause(0.5)
            expect(!window.sidebarIsCollapsedForState && window.sidebarRule.userDecided == decided && !window.sidebarRule.isCollapsed && window.sidebar.selectedPathForChecks == [name, "main", "ducks_0007"],
                   "a table shown from the editor with the sidebar out of sight: collapsed \(window.sidebarIsCollapsedForState), the rule \(window.sidebarRule) (the person had decided: \(decided)), selected \(window.sidebar.selectedPathForChecks ?? [])")
            // Hidden by the person's hand: the first view of a file's is not opened where nobody sees it, but when
            // the sidebar is shown again.
            (window.window.contentViewController as? NSSplitViewController)?.toggleSidebar(nil)
            await pause(0.5)
            for statement in ["ATTACH ':memory:' AS files", "CREATE VIEW files.main.pond_counts AS SELECT 1 AS seen"] {
                if case .failed(let error) = await session.run(statement, onProgress: nil).status { throw Failure(description: "many-views: \(statement): \(error)") }
            }
            window.model.refreshCatalog()
            await window.model.waitForCatalog()
            await pause(0.3)
            expect(window.sidebarIsCollapsedForState && window.sidebarRule.userDecided && !window.model.fileViewsReveal.isDone,
                   "with the sidebar hidden by hand, the first view of a file's: collapsed \(window.sidebarIsCollapsedForState), opened already \(window.model.fileViewsReveal.isDone)")
            (window.window.contentViewController as? NSSplitViewController)?.toggleSidebar(nil)
            await pause(0.5)
            expect(window.model.fileViewsReveal.isDone && window.sidebar.isOpenForShots(path: ["files"]) && window.sidebar.rowsForShots.contains("1 pond_counts"),
                   "the sidebar shown again: the files' views are \(window.sidebar.isOpenForShots(path: ["files"]) ? "open" : "shut"), opened \(window.model.fileViewsReveal.isDone)")
            try await measure("sidebar: the catalog arrives again, unchanged") {
                window.model.refreshCatalog()
                await window.model.waitForCatalog()
            }
            setText(window, "SELECT name FROM ducks_0042 WHERE id = 1;\n")
            try await measure("sidebar: a statement is typed and run with that catalog") { try await runAndWait(window) }
            try await measure("sidebar: the window's state is written") { for each in coordinator.windows { each.model.saveNow() } }
            // A question with that catalog: what the model is given about the tables fits its context.
            window.chooseSegmentForChecks(0)
            await pause(0.5)
            window.surfaces.askArea?.newConversation()
            await pause(0.3)
            let conversation = window.model.ask
            conversation.usesToolSession = true
            conversation.maxToolCalls = steps + 10
            try await measure("sidebar: a question is asked with that catalog", limit: nil) {
                guard conversation.ask("How many ducks are there?") != nil else { throw Failure(description: "the question was not taken") }
                await conversation.waitUntilIdle()
            }
            if let turn = conversation.turns.last { print("many-views: sidebar: the question ended \(turn.state)\(turn.failure.map { " (\($0.prefix(200)))" } ?? "")") }
            expect(conversation.turns.last?.failureKind != "contextFull", "the question was too long for the model with that catalog")
            window.chooseSegmentForChecks(1)
            await pause(0.3)
        }

        // MARK: grid
        if wants("grid") {
            let columns = 2_000
            setText(window, "SELECT " + (0..<columns).map { "range + \($0) AS c\($0)" }.joined(separator: ", ") + " FROM range(500);\n")
            try await measure("grid: a result of \(columns) columns is run and shown", limit: 2) {
                try await runAndWait(window)
                try await waitForRows(window)
            }
            let grid = window.results.grid
            print("many-views: grid: \(grid.cellViewCountForChecks) cells have views; \(megabytesInUse()) MB in use")
            expect(grid.hasCellViewForChecks(row: 0, column: 0) && !grid.hasCellViewForChecks(row: 0, column: columns - 1), "at the start the first column has no cells, or the last one has")
            expect(grid.cellViewCountForChecks < 10_000, "\(grid.cellViewCountForChecks) cells have views")
            expect(megabytesInUse() < 700, "a result of \(columns) columns takes \(megabytesInUse()) MB")
            try await measure("grid: scrolled to the last column", limit: 0.3) { grid.scroll(toRow: 0, column: columns - 1) }
            expect(grid.hasCellViewForChecks(row: 0, column: columns - 1) && !grid.hasCellViewForChecks(row: 0, column: 0), "scrolled to the last column, its cells have no views, or those of the first still have")
            try await measure("grid: scrolled to the middle", limit: 0.3) { grid.scroll(toRow: 0, column: columns / 2) }
            expect(grid.hasCellViewForChecks(row: 0, column: columns / 2) && grid.hasCellViewForChecks(row: 0, column: columns / 2 + 3), "scrolled to the middle, the cells there have no views")
            try await measure("grid: scrolled to the last column again", limit: 0.3) { grid.scroll(toRow: 0, column: columns - 1) }
            try await measure("grid: scrolled to the last row", limit: 0.3) { grid.scroll(toRow: 499, column: columns - 1) }
            expect(grid.hasCellViewForChecks(row: 499, column: columns - 1), "scrolled to the last row, the last cell has no view")
            try await measure("grid: Select All") { grid.focus(); grid.selectAllCells() }
            expect(grid.cellViewCountForChecks < 10_000, "\(grid.cellViewCountForChecks) cells have views after scrolling")
            setText(window, "SELECT 1 AS one;\n")
            try await measure("grid: a small result takes its place") {
                try await runAndWait(window)
                try await waitForRows(window)
            }
        }

        // MARK: strip
        if wants("strip") {
            var held: [Double] = []
            for index in 0..<50 {
                setText(window, "SELECT \(index) AS result_\(index), range FROM range(\(index + 3));\n")
                held.append(try await measure("strip: result \(index + 1)", limit: nil) {
                    try await runAndWait(window)
                    try await waitForRows(window)
                })
            }
            let first = held.prefix(10).reduce(0, +) / 10, last = held.suffix(10).reduce(0, +) / 10
            print("many-views: strip: a run held the main thread for \(text(first)) s at the start and \(text(last)) s at the end; \(tab.history.entries.count) results are kept")
            expect(held.max() ?? 0 <= limit, "a run with results in the strip held the main thread for \(text(held.max() ?? 0)) s")
            if let earlier = tab.history.entries.last {
                try await measure("strip: an earlier result is chosen") { window.results.stack.choose?(earlier) }
                try await measure("strip: back to the latest") { window.results.stack.choose?(nil) }
            }
        }

        // MARK: tabs
        if wants("tabs") {
            var held: [Double] = []
            let before = window.model.tabs.count
            for index in 0..<40 {
                held.append(try await measure("tabs: query tab \(before + index + 1)", limit: nil) {
                    window.newQueryTab(nil)
                    setText(window, "SELECT \(index) AS tab_\(index);\n")
                })
            }
            let first = held.prefix(10).reduce(0, +) / 10, last = held.suffix(10).reduce(0, +) / 10
            print("many-views: tabs: a new tab held the main thread for \(text(first)) s at the start and \(text(last)) s at the end; the window has \(window.model.tabs.count)")
            // (With the 5,000 tables of the sidebar's part the list of tables is made anew for each tab: half of this.)
            expect(held.max() ?? 0 <= limit * 1.5, "a new query tab held the main thread for \(text(held.max() ?? 0)) s")
            expect(last <= max(0.02, first * 3), "a new query tab cost \(text(first)) s at the start and \(text(last)) s with 40")
            var walk: [Double] = []
            for index in 0..<window.model.tabs.count {
                walk.append(try await measure("tabs: tab \(index + 1) is chosen", limit: nil) { window.model.select(index) })
            }
            print("many-views: tabs: choosing a tab held the main thread for at most \(text(walk.max() ?? 0)) s")
            expect(walk.max() ?? 0 <= limit, "choosing a query tab held the main thread for \(text(walk.max() ?? 0)) s")
            try await measure("tabs: the window's state is written") { for each in coordinator.windows { each.model.saveNow() } }
        }

        // MARK: windows
        if wants("windows") {
            var held: [Double] = []
            let memory = megabytesInUse()
            for index in 0..<20 {
                held.append(try await measure("windows: window \(coordinator.windows.count + 1)", limit: nil) {
                    coordinator.newDatabaseWindow(nil)
                    try await settle(coordinator)
                    _ = index
                })
            }
            let first = held.prefix(5).reduce(0, +) / 5, last = held.suffix(5).reduce(0, +) / 5
            print("many-views: windows: a new window held the main thread for \(text(first)) s at the start and \(text(last)) s at the end; \(coordinator.windows.count) windows, \((megabytesInUse() - memory) / 20) MB each")
            expect(last <= max(0.05, first * 3), "a new window cost \(text(first)) s at the start and \(text(last)) s with 20")
            try await measure("windows: the state of \(coordinator.windows.count) windows is written") { for each in coordinator.windows { each.model.saveNow() } }
        }

        print("many-views: \(megabytesInUse()) MB in use at the end")
        guard failures.isEmpty else { throw Failure(description: "many-views: " + failures.joined(separator: "; ")) }
        print("many-views: PASSED")
    }
}
