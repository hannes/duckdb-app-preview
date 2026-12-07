// A query tab has no results area until something has produced a result or a message in it;
// then it has one for good, until everything in it was cleared away.
import DuckDBEngine
import DuckDBEngineMock
import Foundation
import Testing
@testable import Workbench

@Suite struct TheResultsAreaRule {
    @Test func aTabInWhichNothingRanHasNone() {
        var area = ResultsAreaVisibility()
        #expect(!area.isShown)
        // Nothing to clear, nothing happens.
        #expect(area.contentCleared(somethingLeft: false) == .none && !area.isShown)
    }

    @Test func theFirstResultBringsItAndItStays() {
        var area = ResultsAreaVisibility()
        #expect(area.contentArrived() == .show && area.isShown)
        // More results, and clears that leave something: it stays, and says nothing.
        #expect(area.contentArrived() == .none)
        #expect(area.contentCleared(somethingLeft: true) == .none && area.isShown)
    }

    @Test func clearedOfEverythingItGoes() {
        var area = ResultsAreaVisibility(isShown: true)
        #expect(area.contentCleared(somethingLeft: false) == .hide && !area.isShown)
        #expect(area.contentArrived() == .show)
    }

    @Test func aTabComesBackAsItWasLeft() {
        #expect(ResultsAreaVisibility(restoring: true, hadResultOnScreen: false).isShown)
        #expect(!ResultsAreaVisibility(restoring: false, hadResultOnScreen: true).isShown)
        // A tab kept by a version before: with an area when a kept result was on screen.
        #expect(ResultsAreaVisibility(restoring: nil, hadResultOnScreen: true).isShown)
        #expect(!ResultsAreaVisibility(restoring: nil, hadResultOnScreen: false).isShown)
    }

    @Test func rowsAndMessagesAreContentErrorsAreNot() {
        #expect(ResultsAreaVisibility.isContent(StatementRun.Outcome.message("Table created")))
        #expect(!ResultsAreaVisibility.isContent(StatementRun.Outcome.failed(SQLError(kind: .catalog, type: "Catalog", message: "no such table"))))
        #expect(!ResultsAreaVisibility.isContent(StatementRun.Outcome.interrupted))
        #expect(!ResultsAreaVisibility.isContent(StatementRun.Outcome.running))
        #expect(ResultsAreaVisibility.isContent(ResultEntry.Content.message("12 rows inserted")) && ResultsAreaVisibility.isContent(ResultEntry.Content.expired))
        #expect(!ResultsAreaVisibility.isContent(ResultEntry.Content.message(ResultsAreaVisibility.cancelledMessage)))
        #expect(!ResultsAreaVisibility.isContent(ResultEntry.Content.failed(SQLError(kind: .syntax, type: "Parser", message: "syntax error"))))
    }
}

@Suite @MainActor struct TheResultsAreaOfATab {
    /// The changes the window hears of.
    private func watch(_ model: DatabaseWindowModel) -> () -> [QueryTabModel.Change] {
        final class Log { var changes: [QueryTabModel.Change] = [] }
        let log = Log()
        model.onTabChange = { _, change in if change == .area { log.changes.append(change) } }
        return { log.changes }
    }

    @Test func anErrorOfARunDoesNotOpenIt() async throws {
        let (engine, model) = try await mockWindow()
        let tab = try #require(model.selectedTab)
        let heard = watch(model)
        #expect(!tab.resultsArea.isShown && !tab.hasResultContent)
        tab.text = "SELECT * FROM nope"
        tab.run(spans(engine, tab.text))
        await tab.waitForRun()
        guard case .failed = try #require(tab.runs.last).outcome else { Issue.record("the run did not fail"); return }
        #expect(!tab.resultsArea.isShown && heard().isEmpty)
        // A preview that fails, or is refused, does not either.
        tab.previewChanged(.error(SQLError(kind: .syntax, type: "Parser", message: "syntax error"), statement: spans(engine, "SELEC")[0]))
        tab.previewChanged(.notPreviewable(.notAQuery(.insert), statement: spans(engine, "INSERT INTO notes VALUES (1)")[0]))
        #expect(!tab.resultsArea.isShown && heard().isEmpty)
        await model.close()
    }

    @Test func aCancelledRunLeavesTheTabItsEditor() async throws {
        let (engine, model) = try await mockWindow()
        engine.slowSeconds = 60
        let tab = try #require(model.selectedTab)
        tab.text = "SELECT * FROM events"
        tab.run(spans(engine, tab.text))
        try await waitUntil("the run to be under way") { tab.isRunning && !tab.runs.isEmpty }
        #expect(!tab.resultsArea.isShown)
        tab.cancelRun()
        await tab.waitForRun()
        #expect(!tab.resultsArea.isShown && !tab.hasResultContent, "\(tab.runs.map { "\($0.outcome)" }) \(tab.history.entries.map(\.summary)) \(String(describing: tab.previewSlot))")
        await model.close()
    }

    @Test func theFirstRowsOrMessageOpenItAndLaterFailuresLeaveItOpen() async throws {
        let (engine, model) = try await mockWindow()
        let tab = try #require(model.selectedTab)
        let heard = watch(model)
        tab.text = "CREATE TABLE fresh (id INTEGER)"
        tab.run(spans(engine, tab.text))
        await tab.waitForRun()
        #expect(tab.resultsArea.isShown && heard().count == 1)
        tab.text = "SELECT * FROM nope"
        tab.run(spans(engine, tab.text))
        await tab.waitForRun()
        #expect(tab.resultsArea.isShown && heard().count == 1)
        #expect(tab.persisted.hasResultsArea == true)
        await model.close()
    }

    @Test func theFirstPreviewOpensIt() async throws {
        let (engine, model) = try await mockWindow()
        let tab = try #require(model.selectedTab)
        let session = try #require(tab.session)
        tab.text = "SELECT * FROM customers"
        guard case .result(let handle) = await session.preview(tab.text, policy: .patient) else { Issue.record("no preview"); return }
        tab.previewChanged(.result(handle, statement: spans(engine, tab.text)[0], elapsed: 0.01))
        #expect(tab.resultsArea.isShown)
        // A preview that fails later keeps the rows, dimmed, and says nothing in the pane.
        tab.text = "SELECT * FROM customers WHERE"
        tab.previewChanged(.error(SQLError(kind: .syntax, type: "Parser", message: "syntax error at end of input"), statement: spans(engine, tab.text)[0]))
        let state = tab.paneState()
        #expect(tab.resultsArea.isShown && state.isDimmed && state.banner == nil)
        if case .grid = state.body {} else { Issue.record("the last good result is not on screen") }
        await model.close()
    }

    @Test func anEmptiedEditorWithNothingKeptIsItsEditorAgain() async throws {
        let (engine, model) = try await mockWindow()
        let tab = try #require(model.selectedTab)
        let session = try #require(tab.session)
        tab.text = "SELECT * FROM customers"
        guard case .result(let handle) = await session.preview(tab.text, policy: .patient) else { Issue.record("no preview"); return }
        tab.previewChanged(.result(handle, statement: spans(engine, tab.text)[0], elapsed: 0.01))
        #expect(tab.resultsArea.isShown)
        tab.text = "  \n"
        #expect(!tab.resultsArea.isShown && tab.previewSlot == nil && !tab.hasResultContent)
        await model.close()
    }

    @Test func clearResultsWithNothingPinnedReturnsToTheEditorAlone() async throws {
        let (engine, model) = try await mockWindow()
        let tab = try #require(model.selectedTab)
        tab.text = "SELECT * FROM customers"
        tab.run(spans(engine, tab.text))
        await tab.waitForRun()
        #expect(tab.resultsArea.isShown && !tab.history.entries.isEmpty)
        // Emptying the editor does not take kept results away.
        tab.text = ""
        #expect(tab.resultsArea.isShown)
        tab.text = "SELECT * FROM customers"
        let pinned = try #require(tab.history.entries.first)
        tab.history.setPinned(pinned, true)
        tab.clearResults()
        #expect(tab.resultsArea.isShown && tab.history.entries.count == 1)        // the pinned one is still there to look at
        tab.clearResults(includingPinned: true)
        #expect(!tab.resultsArea.isShown && tab.history.entries.isEmpty && tab.runs.isEmpty)
        if case .empty = tab.paneState().body {} else { Issue.record("something is still shown") }
        await model.close()
    }

    @Test func aTabComesBackWithOrWithoutItsArea() {
        var with = PersistedTab(number: 1, text: "SELECT 1")
        with.hasResultsArea = true
        #expect(QueryTabModel(with).resultsArea.isShown)
        #expect(!QueryTabModel(PersistedTab(number: 2, text: "SELECT 1")).resultsArea.isShown)
        var old = PersistedTab(number: 3, text: "SELECT 1")
        old.shownResult = UUID().uuidString
        #expect(QueryTabModel(old).resultsArea.isShown)
    }
}
