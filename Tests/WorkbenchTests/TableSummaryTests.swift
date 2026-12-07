// The summary of a table or view that a click in the sidebar shows: its parts as they
// arrive, what another click does to what was being read, and the rule of the one transient tab.
import DuckDBEngine
import DuckDBEngineMock
import Foundation
import Testing
@testable import Workbench

@MainActor
private func eventually(_ what: String, timeout: TimeInterval = 20, _ condition: () -> Bool) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > deadline { Issue.record("timed out waiting for \(what)"); return }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
}

@Suite @MainActor struct TheSummaryOfATable {
    private let customers = ["memory", "main", "customers"]

    @Test func aClickShowsTheSummaryInTheOneTransientTab() async throws {
        let (_, model) = try await mockWindow()
        await model.waitForCatalog()
        let tab = try #require(model.selectedTab)
        tab.text = "SELECT 42;"
        var changes = 0
        model.onTabsChange = { changes += 1 }
        #expect(model.showSummary(of: customers))
        #expect(model.summaryTab?.name == "customers" && model.isSummarySelected && changes == 1)
        // The parts say that they are being read, then fill in.
        #expect(model.summary.rowsState == .loading && model.summary.profileState == .loading && model.summary.definitionState == .loading)
        #expect(model.summary.rowCount == .estimate(5_000))
        await model.summary.waitUntilLoaded()
        let summary = model.summary
        #expect(summary.rowsState == .ready && summary.rows?.base.rowCount == TableSummaryModel.rowLimit)
        #expect(summary.profileState == .ready && summary.profileBasis == "all 5,000 rows")
        #expect(summary.definitionState == .ready && summary.definition?.hasPrefix("CREATE TABLE customers") == true)
        await eventually("the profile") { summary.statistics.phase == .complete }
        #expect(summary.statistics.cards.count == 6 && summary.statistics.cards.allSatisfy { $0.summary != nil })

        // The next object takes the same tab; a query tab's text, its results and what is written are untouched.
        #expect(model.showSummary(of: ["memory", "main", "active_customers"]))
        #expect(model.summaryTab?.kind == .view && model.tabs.count == 1 && summary.target?.name == "active_customers")
        await summary.waitUntilLoaded()
        #expect(summary.rowsState == .ready && summary.rowCount == .unknown)
        #expect(tab.text == "SELECT 42;" && tab.history.entries.isEmpty && tab.runs.isEmpty && model.selectedTab === tab)
        #expect(model.persisted.tabs.count == 1 && model.persisted.tabs[0].text == "SELECT 42;")
        // An object that is not there is not shown.
        #expect(!model.showSummary(of: ["memory", "main", "nothing"]) && model.summaryTab?.name == "active_customers")
        await model.close()
    }

    @Test func anotherObjectDropsWhatWasBeingRead() async throws {
        let (engine, model) = try await mockWindow()
        await model.waitForCatalog()
        engine.slowSeconds = 60
        model.summary.rowsBudget = 60
        model.showSummary(of: ["memory", "main", "events"])
        await eventually("the definition of the slow table") { model.summary.definitionState == .ready }
        #expect(model.summary.rowsState == .loading && model.summary.isLoading)
        let started = Date()
        model.showSummary(of: customers)
        await model.summary.waitUntilLoaded()
        #expect(Date().timeIntervalSince(started) < 10 && model.summary.target?.name == "customers" && model.summary.rowsState == .ready)
        #expect(model.summary.loads == 2 && model.summaryTab?.name == "customers")
        // Closing the tab while it reads lets go of everything.
        model.showSummary(of: ["memory", "main", "events"])
        model.closeSummary()
        #expect(model.summaryTab == nil && !model.isSummarySelected && model.summary.target == nil && !model.summary.isLoading && model.summary.rows == nil)
        await model.close()
    }

    @Test func theArrowKeysAreFollowedOnceTheyRest() async throws {
        let (_, model) = try await mockWindow()
        await model.waitForCatalog()
        for name in ["customers", "events", "notes", "active_customers"] { model.showSummary(of: ["memory", "main", name], after: 0.08) }
        #expect(model.summaryTab == nil)
        await model.waitForPendingSummary()
        #expect(model.summaryTab?.name == "active_customers" && model.summary.loads == 1)
        // A click meanwhile is at once, and what waited is dropped.
        model.showSummary(of: ["memory", "sales", "orders"], after: 0.2)
        model.showSummary(of: customers)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(model.summaryTab?.name == "customers" && model.summary.loads == 2)
        await model.close()
    }

    @Test func keepMakesItAQueryTabAndQueryLeavesIt() async throws {
        let (_, model) = try await mockWindow()
        await model.waitForCatalog()
        model.showSummary(of: customers)
        // "Query": a tab beside it; the transient tab stays, behind.
        let query = try #require(model.openQuery(onObject: customers, keeping: false))
        #expect(query.text == "FROM customers;" && query.title == "customers" && model.selectedTab === query && !model.isSummarySelected && model.summaryTab != nil)
        await query.waitForShowing()
        // "Keep" (and a double click on the tab, Return in the sidebar): the transient tab becomes one.
        model.selectSummary()
        #expect(model.isSummarySelected && model.selectedTab === query)
        let kept = try #require(model.keepSummary())
        #expect(model.summaryTab == nil && !model.isSummarySelected && model.tabs.count == 3 && model.selectedTab === kept && kept.text == "FROM customers;")
        #expect(model.summary.target == nil)
        await kept.waitForShowing()
        #expect(model.keepSummary() == nil)
        // Return on the object whose summary is in the tab keeps it; on another it opens beside.
        model.showSummary(of: customers)
        #expect(model.openQuery(onObject: customers) != nil && model.summaryTab == nil && model.tabs.count == 4)
        model.showSummary(of: customers)
        #expect(model.openQuery(onObject: ["memory", "sales", "orders"])?.text == "FROM sales.orders;" && model.summaryTab?.name == "customers")
        await model.close()
    }

    @Test func theTransientTabStandsBehindTheQueryTabs() async throws {
        let (_, model) = try await mockWindow()
        await model.waitForCatalog()
        let second = model.newTab(text: "SELECT 2;")
        model.select(0)
        model.showSummary(of: customers)
        #expect(model.selectedIndex == 0 && model.isSummarySelected)
        // The tab that was in front is the one a click on it comes back to, and the summary stays in the strip.
        model.select(0)
        #expect(!model.isSummarySelected && model.summaryTab != nil && model.selectedIndex == 0)
        // Ctrl-Tab goes through the query tabs, then the summary, then around.
        model.selectNeighbour(1)
        #expect(model.selectedTab === second && !model.isSummarySelected)
        model.selectNeighbour(1)
        #expect(model.isSummarySelected)
        model.selectNeighbour(1)
        #expect(!model.isSummarySelected && model.selectedIndex == 0)
        model.selectNeighbour(-1)
        #expect(model.isSummarySelected)
        // A new query tab comes to the front; closing the summary gives the front back.
        model.newTab()
        #expect(!model.isSummarySelected && model.summaryTab != nil && model.tabs.count == 3)
        model.selectSummary()
        model.closeSummary()
        #expect(model.summaryTab == nil && model.selectedIndex == 1)
        await model.close()
    }

    @Test func whatIsNotPreviewedSaysSoAndRunsWhenAsked() async throws {
        let (engine, model) = try await mockWindow()
        await model.waitForCatalog()
        engine.slowSeconds = 0.4
        model.summary.rowsBudget = 0.05
        model.showSummary(of: ["memory", "main", "events"])
        await model.summary.waitUntilLoaded()
        guard case .notPreviewed(let reason) = model.summary.rowsState else { Issue.record("\(model.summary.rowsState)"); return }
        #expect(reason.hasPrefix("Not previewed") && model.summary.profileState == model.summary.rowsState && model.summary.rows == nil)
        // The header and the definition are there all the same.
        #expect(model.summary.definitionState == .ready && model.summary.rowCount == .estimate(60_000_000))
        model.summary.runAnyway()
        #expect(model.summary.rowsState == .loading)
        await model.summary.waitUntilLoaded()
        #expect(model.summary.rowsState == .ready && model.summary.profileState == .ready && model.summary.rows != nil)
        #expect(model.selectedTab?.history.entries.isEmpty == true)
        await model.close()
    }

    @Test func theSummaryGoesWithTheInstance() async throws {
        let file = temporaryDirectory().appendingPathComponent("sales.duckdb")
        let (_, model) = try await mockWindow(location: .file(file))
        await model.waitForCatalog()
        #expect(model.showSummary(of: ["sales", "main", "customers"]))
        var changes = 0
        model.onTabsChange = { changes += 1 }
        await model.suspend()
        #expect(model.summaryTab == nil && !model.isSummarySelected && model.summary.target == nil && changes == 1)
        #expect(!model.showSummary(of: ["sales", "main", "customers"]))
        await model.close()
    }

    @Test func whichNameATabAndTheSummaryUse() {
        let own = TableSummaryTarget(path: ["memory", "main", "Crew Members"], kind: .table, columns: [])
        #expect(own.qualifiedName == "main.Crew Members" && own.sqlName(syntax: nil) == "\"Crew Members\"" && own.fullSQLName(syntax: nil) == "memory.main.\"Crew Members\"")
        let other = TableSummaryTarget(path: ["holodeck", "programs", "scenarios"], kind: .view, columns: [], isMainDatabase: false, databasePath: "https://example.org/h.duckdb")
        #expect(other.qualifiedName == "holodeck.programs.scenarios" && other.sqlName(syntax: nil) == "holodeck.programs.scenarios" && other.isRemote)
        #expect(!own.isRemote)
    }

    // MARK: the real engine

    private func run(_ model: DatabaseWindowModel, _ sql: String) async throws {
        let tab = try #require(model.selectedTab)
        tab.run(model.engine.syntax.statements(in: sql))
        await tab.waitForRun()
        if case .failed(let error)? = tab.runs.last?.outcome { Issue.record("\(error)") }
        await model.waitForCatalog()
    }

    @Test func onTheRealEngineEveryPartIsThere() async throws {
        let sandbox = try OnTheRealEngine.Sandbox()
        let model = DatabaseWindowModel(engine: sandbox.engine, location: .memory, options: sandbox.options)
        try await model.open()
        await model.waitForRestore()
        try await run(model, """
            CREATE TABLE crew AS SELECT i AS id, 'officer_' || i AS name, ['Command', 'Science', 'Operations'][1 + i % 3] AS division,
                   {'deck': i % 42, 'room': 'R' || i} AS quarters, CASE WHEN i % 4 = 0 THEN NULL ELSE i * 1.5 END AS rating FROM range(1000) t(i);
            COMMENT ON TABLE crew IS 'Everybody aboard, one row each';
            COMMENT ON COLUMN crew.division IS 'Command, Science or Operations';
            CREATE VIEW senior_staff AS SELECT id, name FROM crew WHERE id < 10;
            ATTACH ':memory:' AS holodeck;
            CREATE TABLE holodeck.main.sessions AS SELECT i AS id, i % 40 AS scenario FROM range(700) t(i);
            CREATE TABLE logs AS SELECT i AS id, i % 97 AS code FROM range(300000) t(i);
            """)
        let name = model.databaseName, summary = model.summary
        // (What every part says is the subject, not how long reading it takes on a busy Mac.)
        summary.rowsBudget = TestTiming.patience
        summary.profileBudget = TestTiming.patience
        summary.countBudget = TestTiming.patience

        // A table with a comment and a struct column.
        #expect(model.showSummary(of: [name, "main", "crew"]))
        await summary.waitUntilLoaded()
        #expect(summary.comment == "Everybody aboard, one row each" && summary.comment(ofColumn: "division") != nil && summary.comment(ofColumn: "id") == nil)
        #expect(summary.rowCount == .exact(1_000) && summary.rowsState == .ready && summary.rows?.base.rowCount == 100 && summary.rows?.base.isComplete == false)
        #expect(summary.profileBasis == "all 1,000 rows" && summary.definitionIsDuckDBs && summary.definition?.hasPrefix("CREATE TABLE crew") == true)
        try await run(model, "CREATE VIEW odd_crew AS FROM crew WHERE id % 2 = 1;")
        #expect(model.showSummary(of: [name, "main", "odd_crew"]))
        await summary.waitUntilLoaded()
        #expect(summary.rowCount == .exact(500) && summary.profileBasis == "all 500 rows" && summary.rows?.base.rowCount == 100)
        #expect(model.showSummary(of: [name, "main", "crew"]))
        await summary.waitUntilLoaded()
        await eventually("the profile of crew") { summary.statistics.phase == .complete }
        let cards = summary.statistics.cards
        #expect(cards.map(\.column.name) == ["id", "name", "division", "quarters", "rating"])
        // Read whole, the distinct values are counted.
        #expect(summary.exactDistinct == ["id": 1_000, "name": 1_000, "division": 3, "quarters": 1_000, "rating": 750], "\(summary.exactDistinct)")
        // A comment that changes is shown without reading the table again.
        let loads = summary.loads
        try await run(model, "COMMENT ON TABLE crew IS 'All hands';")
        #expect(summary.comment == "All hands" && summary.loads == loads && summary.rowsState == .ready)
        let entriesBefore = model.selectedTab?.history.entries.count
        #expect(cards[4].summary?.nullCount == 250 && cards[2].topValues?.entries.count == 3 && cards[0].histogram != nil && cards[3].column.typeClass == .nested)

        // A view: its definition, and rows without a count of the whole (ten rows say it themselves).
        #expect(model.showSummary(of: [name, "main", "senior_staff"]))
        await summary.waitUntilLoaded()
        #expect(summary.definition?.hasPrefix("CREATE VIEW senior_staff") == true && summary.rowCount == .exact(10) && summary.profileBasis == "all 10 rows")

        // A table of an attached database.
        #expect(model.showSummary(of: ["holodeck", "main", "sessions"]))
        await summary.waitUntilLoaded()
        #expect(summary.target?.qualifiedName == "holodeck.main.sessions" && summary.rowCount == .exact(700) && summary.profileBasis == "all 700 rows")

        // A larger table is profiled on a sample, and says so.
        #expect(model.showSummary(of: [name, "main", "logs"]))
        await summary.waitUntilLoaded()
        #expect(summary.rowCount == .exact(300_000) && summary.profileBasis == "sample of 100,000 of 300,000 rows" && summary.exactDistinct.isEmpty, "\(summary.profileBasis)")

        // Nothing of all this is kept, and no query tab came of it.
        #expect(model.tabs.count == 1 && model.selectedTab?.history.entries.count == entriesBefore, "\(model.tabs.count) tabs, \(String(describing: model.selectedTab?.history.entries.count)) entries, \(String(describing: entriesBefore)) before")
        let kept = try await model.instance?.persistedResults() ?? []
        #expect(kept.isEmpty)

        // The object goes: its summary goes with it.
        model.select(0)
        try await run(model, "DROP TABLE logs;")
        #expect(model.summaryTab == nil && summary.target == nil)
        await model.close()
    }
}
