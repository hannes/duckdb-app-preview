// The sidebar's actions that exist to show something (Preview Data, Summarize) show it: the
// tab they open has its answer in the pane without a key pressed.
import DuckDBEngine
import DuckDBEngineMock
import Foundation
import Testing
@testable import Workbench

@Suite @MainActor struct TheSidebarsActionsShowWhatTheyOpen {
    private func rows(of tab: QueryTabModel) -> Int? {
        if case .grid(let slot) = tab.paneState().body { return slot.base.rowCount }
        return nil
    }

    @Test func summarizeRunsAtOnce() async throws {
        let (_, model) = try await mockWindow()
        var finished: [Bool] = []
        model.onStatementFinished = { _, _, succeeded in finished.append(succeeded) }
        let tab = model.newTab(showing: "SUMMARIZE customers;", title: "Summary of customers", .run)
        #expect(tab.isRunning && tab === model.selectedTab && tab.title == "Summary of customers")
        await tab.waitForShowing()
        // An explicit run: in the stack of results, told to the editor as executed, and the tab has its results area.
        #expect(rows(of: tab) != nil && tab.paneState().source == .run && tab.history.entries.count == 1 && finished == [true])
        #expect(tab.resultsArea.isShown)
        await model.close()
    }

    @Test func previewDataFallsBackToARunWhenNoPreviewComes() async throws {
        // (No editor here to ask for a preview: as when a preview is refused or paused.)
        let (_, model) = try await mockWindow()
        let tab = model.newTab(showing: "FROM customers;", title: "customers", .preview(orRunAfter: 0.2))
        #expect(!tab.isRunning)
        await tab.waitForShowing()
        #expect(rows(of: tab) == 5_000 && tab.paneState().source == .run && tab.resultsArea.isShown)
        await model.close()
    }

    @Test func previewDataLeavesItToThePreviewThatComes() async throws {
        let (engine, model) = try await mockWindow()
        let tab = model.newTab(showing: "FROM customers;", title: "customers", .preview(orRunAfter: 5))
        let session = try #require(tab.session)
        guard case .result(let handle) = await session.preview(tab.text, policy: .standard) else { Issue.record("no preview"); return }
        tab.previewChanged(.result(handle, statement: spans(engine, tab.text)[0], elapsed: 0.01))
        await tab.waitForShowing()
        #expect(tab.runs.isEmpty && tab.history.entries.isEmpty && tab.paneState().source == .preview && rows(of: tab) == 1_000)
        await model.close()
    }

    @Test func aPreviewThatIsRefusedOrPausedIsRunWithoutWaitingOutTheTime() async throws {
        let (engine, model) = try await mockWindow()
        let tab = model.newTab(showing: "FROM customers;", title: "customers", .preview(orRunAfter: 30))
        tab.previewChanged(.paused(statement: spans(engine, tab.text)[0]))
        await tab.waitForShowing()
        #expect(rows(of: tab) == 5_000 && tab.paneState().source == .run)
        await model.close()
    }

    @Test func aTabThatWasEditedMeanwhileIsLeftAlone() async throws {
        let (_, model) = try await mockWindow()
        let tab = model.newTab(showing: "FROM customers;", title: "customers", .preview(orRunAfter: 0.3))
        tab.text = "FROM customers WHERE"
        await tab.waitForShowing()
        #expect(tab.runs.isEmpty && rows(of: tab) == nil)
        await model.close()
    }

    @Test func onTheRealEngineBothShowTheirAnswer() async throws {
        let sandbox = try OnTheRealEngine.Sandbox()
        let model = DatabaseWindowModel(engine: sandbox.engine, location: .memory, options: sandbox.options)
        try await model.open()
        await model.waitForRestore()
        let setup = try #require(model.selectedTab)
        setup.run(sandbox.engine.syntax.statements(in: "CREATE TABLE ducks AS SELECT range AS id, 'duck_' || range AS name FROM range(1000)"))
        await setup.waitForRun()
        let summary = model.newTab(showing: "SUMMARIZE ducks;", title: "Summary of ducks", .run)
        await summary.waitForShowing()
        #expect(rows(of: summary) == 2 && summary.paneState().source == .run && summary.resultsArea.isShown)
        let preview = model.newTab(showing: "FROM ducks;", title: "ducks", .preview(orRunAfter: 0.2))
        await preview.waitForShowing()
        #expect(rows(of: preview) == 1_000 && preview.resultsArea.isShown)
        // What the engine's rules make of SUMMARIZE as a preview: allowed (it is a query), within the preview's time.
        let session = try #require(summary.session)
        if case .result(let handle) = await session.preview("SUMMARIZE ducks", policy: .standard) { handle.dispose() } else { Issue.record("SUMMARIZE of a small local table is not previewed") }
        await model.close()
    }
}
