// What the window does with what the engine and the editor brought lately: text that a page
// carries cut is copied and exported whole, the session says its own database, the pane tells
// the editor whether it shows the preview, histograms only for the cards on screen.
import DuckDBEngine
import DuckDBEngineMock
import Foundation
import Testing
@testable import Workbench

@Suite @MainActor struct WhatTheMergesBrought {
    typealias Sandbox = OnTheRealEngine.Sandbox

    private func result(_ sandbox: Sandbox, _ sql: String) async throws -> (Instance, ResultHandle) {
        let instance = try await sandbox.engine.open(.memory, options: sandbox.options)
        let session = try instance.newSession()
        guard case .result(let handle) = await session.run(sql, onProgress: nil).status else { throw EngineError.failed("no result of \(sql)") }
        return (instance, handle)
    }

    /// The regression of the merge: a page cuts text at 1,000 characters, and Copy and every
    /// export took their cells from pages.
    @Test func aCellOfTenMegabytesIsCopiedAndExportedWhole() async throws {
        let sandbox = try Sandbox()
        let (instance, handle) = try await result(sandbox, """
            SELECT i AS id, CASE WHEN i = 2 THEN repeat('é', 10000000) WHEN i = 4 THEN repeat('ab''c,', 500) ELSE 'short ' || i END AS body, [repeat('z', 3000)] AS list
            FROM range(6) t(i) ORDER BY i
            """)
        defer { Task { await instance.close() } }
        // The page itself says what it cut.
        let page = try await handle.page(offset: 0, count: 6)
        #expect(page.isCut(row: 2, column: 1) && page.isCut(row: 4, column: 1) && !page.isCut(row: 0, column: 1))
        #expect(page.fullLength(row: 2, column: 1) == 10_000_000 && page.text(row: 2, column: 1)?.count == ResultPage.defaultTextLimit)

        let all = GridSelection(anchor: GridCell(row: 0, column: 0), focus: GridCell(row: 5, column: 2))
        let cells = try await ResultExport.cells(of: all, in: handle)
        #expect(cells.count == 6 && cells[2][1]?.count == 10_000_000 && cells[2][1]?.allSatisfy { $0 == "é" } == true)
        #expect(cells[4][1] == String(repeating: "ab'c,", count: 500) && cells[1][1] == "short 1")
        #expect(cells[0][2]?.count == 3_002)                                    // the text of a nested value as well

        let big = String(repeating: "é", count: 10_000_000), quoted = String(repeating: "ab'c,", count: 500)
        for format in ExportFormat.allCases {
            let outcome = await ResultExport.copy(GridSelection(anchor: GridCell(row: 1, column: 1), focus: GridCell(row: 4, column: 1)), of: handle, as: format, includeHeader: false, pageSize: 2)
            guard case .text(let text) = outcome else { Issue.record("\(format): \(outcome)"); continue }
            switch format {
            case .tsv: #expect(text == ["short 1", big, "short 3", quoted].joined(separator: "\n"), "tsv")
            case .csv: #expect(text == ["short 1", big, "short 3", "\"" + quoted + "\""].joined(separator: "\r\n"), "csv")
            case .markdown: #expect(text.hasSuffix("| short 1 |\n| " + big + " |\n| short 3 |\n| " + quoted + " |"), "markdown")
            case .sqlInsert: #expect(text.contains("('" + big + "'),") && text.hasSuffix("('" + quoted.replacingOccurrences(of: "'", with: "''") + "');"), "insert")
            case .inList: #expect(text == "('short 1', '" + big + "', 'short 3', '" + quoted.replacingOccurrences(of: "'", with: "''") + "')", "in list")
            }
        }
        // One cell, whole (the inspector's Copy value; a definition in the sidebar).
        #expect(try await ResultExport.wholeText(row: 2, column: 1, of: handle)?.utf8.count == 20_000_000)
        #expect(try await ResultExport.wholeText(row: 0, column: 0, of: handle) == "0")
        // The limit on a copy's text holds inside a page too: nothing is built beyond it.
        let tooMuch = await ResultExport.copy(all, of: handle, as: .tsv, includeHeader: false, textLimit: 1 << 20)
        #expect(tooMuch == .tooMuchText(rows: 3))

        // The grid marks what the page cut, and the cache says so for the inspector.
        let cache = ResultPageCache(handle: handle)
        cache.want(rows: 0..<6)
        try await waitUntilLoaded(cache, row: 0)
        #expect(cache.isCut(row: 2, column: 1) && !cache.isCut(row: 1, column: 1) && !cache.isCut(row: 99, column: 1))
        guard case .some(.some(let shown)) = cache.text(row: 4, column: 1) else { Issue.record("no text"); return }
        #expect(CellText.oneLine(shown, limit: 2_000, truncated: cache.isCut(row: 4, column: 1)).hasSuffix("…"))
    }

    /// Rows with long texts are read again a few at a time: as many as fit a budget of characters.
    @Test func wholeRowsAreReadInChunksThatFitABudget() async throws {
        let sandbox = try Sandbox()
        let (instance, handle) = try await result(sandbox, "SELECT i, CASE WHEN i % 10 < 4 THEN repeat('x', 5000 + i) ELSE 'short' END AS body FROM range(40) t(i) ORDER BY i")
        defer { Task { await instance.close() } }
        let page = try await handle.page(offset: 0, count: 40)
        var whole = WholeRows(page: page, handle: handle, characterBudget: 12_000)
        for row in 0..<40 {
            let cells = try await whole.cells(row: row, columns: 0...1)
            #expect(cells[0] == String(row) && cells[1]?.count == (row % 10 < 4 ? 5_000 + row : 5), "row \(row)")
        }
        // Two long rows fit 12,000 characters: two reads for each run of four, none for short rows.
        #expect(whole.readCount == 8)
        // A selection without the long column reads nothing again.
        var narrow = WholeRows(page: page, handle: handle)
        for row in 0..<40 { _ = try await narrow.cells(row: row, columns: 0...0) }
        #expect(narrow.readCount == 0)
    }

    @Test func theSessionSaysItsOwnDatabaseAndSchema() async throws {
        let sandbox = try Sandbox()
        let model = DatabaseWindowModel(engine: sandbox.engine, location: .memory, options: sandbox.options)
        try await model.open()
        await model.waitForRestore()
        let tab = try #require(model.selectedTab)
        await tab.waitForCurrent()
        #expect(tab.current == CurrentNamespace(database: "memory", schema: "main"))
        let before = try await model.instance?.persistedResults().count
        await qaRun(model, "CREATE SCHEMA staging; USE memory.staging;")
        await tab.waitForCurrent()
        #expect(tab.current == CurrentNamespace(database: "memory", schema: "staging") && model.usingNote == "using memory.staging")
        // Nothing was run to find out: no result came and went in the store.
        #expect(try await model.instance?.persistedResults().count == before)
        await model.close()
    }

    @Test func thePaneTellsTheEditorWhetherItShowsThePreview() async throws {
        let (engine, model) = try await mockWindow()
        let tab = try #require(model.selectedTab)
        #expect(tab.paneShowsPreview)
        tab.text = "SELECT * FROM orders"
        let statement = try #require(spans(engine, tab.text).first)
        guard case .result(let preview) = await tab.session!.preview(tab.text, policy: .standard) else { Issue.record("no preview"); return }
        tab.previewChanged(.result(preview, statement: statement, elapsed: 0.01))
        #expect(tab.paneShowsPreview && tab.paneState().source == .preview)

        // A run's result (and while it runs), a run's error: not the preview.
        tab.run([statement])
        #expect(!tab.paneShowsPreview)
        await tab.waitForRun()
        #expect(!tab.paneShowsPreview && tab.paneState().source == .run)
        // The editor reports that a part was chosen: the pane goes back to the live preview.
        var changes = 0
        model.onTabChange = { _, change in if change == .results { changes += 1 } }
        tab.showPreview()
        #expect(tab.paneShowsPreview && tab.paneState().source == .preview && changes >= 1)
        let told = changes
        tab.showPreview()
        #expect(changes == told)                                                   // nothing to go back from

        // A kept result that is looked at: not the preview either.
        let entry = try #require(tab.history.entries.first)
        tab.history.view(entry)
        #expect(!tab.paneShowsPreview && tab.paneState().isHistorical)
        tab.showPreview()
        #expect(tab.paneShowsPreview && tab.history.viewed == nil && !tab.paneState().isHistorical)

        // The editor's own line about the preview stands beside its crumbs, under the statement it is about: the
        // status line does not say it a second time.
        tab.editorNote = "Fetching preview from example.org…"
        #expect(!tab.paneState().status.contains("Fetching"))
        tab.run([statement])
        await tab.waitForRun()
        #expect(!tab.paneState().status.contains("Fetching"))
        tab.editorNote = nil
        await model.close()
    }

    @Test func histogramsAreComputedForTheCardsOnScreenOnly() async throws {
        let engine = MockEngine(); engine.latency = 0
        let instance = try await engine.open(.memory, options: InstanceOptions())
        let session = try instance.newSession()
        guard case .result(let orders) = await session.run("SELECT * FROM orders", onProgress: nil).status else { Issue.record("no result"); return }
        #expect(orders.columns.count == 30)
        let statistics = StatisticsModel()
        statistics.show(orders)
        statistics.isActive = true
        try await waitUntil("the statistics") { statistics.phase == .complete }
        // Nobody said what is on screen: the first cards only.
        let first = statistics.histogramColumns
        #expect(!first.isEmpty && first.allSatisfy { $0 < StatisticsModel.initialCardCount })
        #expect(statistics.cards.filter { $0.histogram != nil }.allSatisfy { first.contains($0.index) })
        #expect(statistics.cards.allSatisfy { $0.summary != nil })              // the summary is of every column

        // The view scrolls: the cards that come on screen follow, and nothing else.
        let numeric = orders.columns.indices.filter { orders.columns[$0].typeClass == .number || orders.columns[$0].typeClass == .temporal }
        let later = try #require(numeric.last { $0 >= 20 })
        statistics.visibleColumns = 20..<30
        try await waitUntil("the histograms of the cards that scrolled in") { statistics.cards[later].histogram != nil }
        #expect(statistics.histogramColumns.allSatisfy { $0 < StatisticsModel.initialCardCount || $0 >= 20 })
        #expect(statistics.histogramColumns.subtracting(first).allSatisfy { numeric.contains($0) })
        let asked = statistics.histogramColumns
        statistics.visibleColumns = 0..<8                                       // back up: nothing is asked twice
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(statistics.histogramColumns == asked && statistics.phase == .complete)
        // Another result starts over.
        statistics.show(nil)
        #expect(statistics.histogramColumns.isEmpty && statistics.visibleColumns == nil)
        await instance.close()
    }
}
