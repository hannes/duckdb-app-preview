// The order of a result (a click on a column's header) across a relaunch: a kept result's is
// with the result in the store, the live preview's with the tab. And that what a build with
// filters wrote into the same places still reads.
import Foundation
import Testing
import DuckDBEngine
import DuckDBEngineMock
@testable import Workbench

@Suite @MainActor struct TheOrderOfAResult {
    @Test func theNextPreviewOfTheSameColumnsKeepsTheOrderAndAnotherQuestionDoesNot() async throws {
        let (engine, model) = try await mockWindow()
        let tab = try #require(model.selectedTab)
        func preview(_ text: String) async throws -> ResultSlot {
            tab.text = text
            guard case .result(let handle) = await tab.session!.preview(text, policy: .standard) else { throw EngineError.failed("no preview") }
            tab.previewChanged(.result(handle, statement: spans(engine, text)[0], elapsed: 0.01))
            return try #require(tab.previewSlot)
        }
        let first = try await preview("SELECT * FROM customers")
        await first.toggleSort(column: 4)
        await first.toggleSort(column: 4)
        let descending = SortKey(column: 4, ascending: false)
        #expect(tab.previewView?.sort == descending)

        // The statement is typed on: the same columns, the same order.
        let second = try await preview("SELECT * FROM customers WHERE true")
        try await waitUntil("the order on the next preview") { second.sort.key == descending }
        #expect(second !== first)

        // It is written with the tab and read again.
        let saved = tab.persisted
        #expect(saved.previewView?.sort == descending)
        let decoded = try JSONDecoder().decode(PersistedTab.self, from: JSONEncoder().encode(saved))
        #expect(QueryTabModel(decoded).previewView == tab.previewView)

        // Other columns: the order is not for them, and is forgotten.
        let third = try await preview("SELECT 1 AS wide")
        #expect(third.sort.key == nil && tab.previewView == nil)
        // The result's own order again is nothing to keep.
        let fourth = try await preview("SELECT * FROM customers")
        await fourth.toggleSort(column: 0)
        await fourth.toggleSort(column: 0)
        await fourth.toggleSort(column: 0)
        #expect(fourth.sort.key == nil && tab.previewView == nil && tab.persisted.previewView == nil)
        await model.close()
    }

    @Test func aKeptResultComesBackInItsOrderFromTheStore() async throws {
        let (engine, model) = try await mockWindow()
        let tab = try #require(model.selectedTab)
        let store = InMemoryResultPersistence()
        tab.history.use(store, tabID: tab.id)
        tab.text = "SELECT * FROM customers"
        tab.run(spans(engine, tab.text))
        await tab.waitForRun()
        let slot = try #require(tab.visibleSlot)
        await slot.toggleSort(column: 0)
        await slot.toggleSort(column: 0)
        #expect(store.records.values.first?.clientInfo?.view?.sort == SortKey(column: 0, ascending: false))

        // The next launch: a history that reads the store.
        let again = QueryTabModel(id: tab.id, number: 1)
        again.history.use(store, tabID: tab.id)
        again.history.restore(await store.persistedResults())
        let back = try #require(again.history.entries.first?.slot)
        try await waitUntil("the order of the kept result") { back.sort.key == SortKey(column: 0, ascending: false) }
        #expect(try await back.current.page(offset: 0, count: 1).text(row: 0, column: 0) == "5000")
        // Back in its own order, the store is told so.
        await back.toggleSort(column: 0)
        #expect(back.sort.key == nil && store.records.values.first?.clientInfo?.view == nil)
        await model.close()
    }

    @Test func aNewerClickWinsOverOneThatIsStillOnItsWay() async throws {
        let (engine, model) = try await mockWindow()
        let tab = try #require(model.selectedTab)
        tab.text = "SELECT * FROM customers"
        tab.run(spans(engine, tab.text))
        await tab.waitForRun()
        let slot = try #require(tab.visibleSlot)
        engine.latency = 0.02
        async let first: Void = slot.toggleSort(column: 1)
        async let second: Void = slot.toggleSort(column: 0)
        _ = await (first, second)
        await slot.waitForView()
        #expect(!slot.isSorting && slot.sort.key != nil)
        #expect(slot.current !== slot.base && slot.current.rowCount == 5_000)
        await model.close()
    }

    /// For a short while (commit a4a5b47) a result's rows could be filtered, and the filter
    /// was written beside the order, with the tab and with the result. Such state still
    /// reads: the order is taken, the rest is passed over.
    @Test func stateWrittenByABuildWithFiltersStillReads() throws {
        let view = #"{"filter":{"conditions":[{"column":1,"path":[],"test":{"contains":{"_0":"ams","caseSensitive":false}}}],"search":"x"},"sortColumn":2,"sortAscending":false,"columns":["a\tINTEGER","b\tVARCHAR","c\tDATE"]}"#
        let tabText = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","number":3,"text":"FROM t","selectionLocation":1,"selectionLength":0,"showsFilterBar":true,"previewView":\#(view)}"#
        let saved = try JSONDecoder().decode(PersistedTab.self, from: Data(tabText.utf8))
        #expect(saved.text == "FROM t" && saved.previewView?.sort == SortKey(column: 2, ascending: false) && saved.previewView?.columns.count == 3)
        let tab = QueryTabModel(saved)
        #expect(tab.previewView?.sort == SortKey(column: 2, ascending: false))
        // Written again, the filter is gone and the rest is as it was.
        let again = try JSONDecoder().decode(PersistedTab.self, from: JSONEncoder().encode(tab.persisted))
        #expect(again.previewView == saved.previewView)
        // A view that was a filter only is no view.
        let onlyFilter = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","number":3,"text":"FROM t","selectionLocation":0,"selectionLength":0,"previewView":{"filter":{"conditions":[],"search":"x"},"columns":["a\tINTEGER"]}}"#
        #expect(QueryTabModel(try JSONDecoder().decode(PersistedTab.self, from: Data(onlyFilter.utf8))).previewView == nil)
        // The same beside a kept result, and state from before there was any view.
        let info = try JSONDecoder().decode(ResultClientInfo.self, from: Data(#"{"tabID":"6F9619FF-8B86-D011-B42D-00C04FC964FF","isPinned":true,"isPreview":false,"order":4,"view":\#(view)}"#.utf8))
        #expect(info.isPinned && info.view?.sort == SortKey(column: 2, ascending: false))
        let old = try JSONDecoder().decode(ResultClientInfo.self, from: Data(#"{"tabID":"6F9619FF-8B86-D011-B42D-00C04FC964FF","isPinned":false,"isPreview":true,"order":1}"#.utf8))
        #expect(old.view == nil && old.isPreview)
    }
}

/// On DuckDB, with its result store: the order of a kept result across a window that is closed and opened again.
@Suite(.serialized) @MainActor struct TheOrderOfAResultOnTheRealEngine {
    @Test func aKeptResultsOrderIsBackAfterARelaunch() async throws {
        let scratch = try QAScratch()
        let file = scratch.file("ordered.duckdb")
        var model = try await scratch.window(.file(file), persistent: true)
        await qaRun(model, "SELECT range AS id, 'name ' || (range * 7 % 1000) AS name FROM range(1000)")
        var slot = try #require(model.selectedTab?.visibleSlot)
        await slot.toggleSort(column: 0)
        await slot.toggleSort(column: 0)
        #expect(try await slot.current.page(offset: 0, count: 1).text(row: 0, column: 0) == "999")
        // (What the store was told is written in the background.)
        try await Task.sleep(nanoseconds: 300_000_000)
        await model.close()

        model = try await scratch.window(.file(file), persistent: true)
        var tab = try #require(model.selectedTab)
        slot = try #require(tab.history.entries.first?.slot)
        try await waitUntil("the order of the kept result") { slot.sort.key == SortKey(column: 0, ascending: false) && !slot.isSorting }
        #expect(slot.current.rowCount == 1_000)
        #expect(try await slot.current.page(offset: 0, count: 1).text(row: 0, column: 0) == "999")
        // In its own order again, it stays so the next time.
        await slot.toggleSort(column: 0)
        try await Task.sleep(nanoseconds: 300_000_000)
        await model.close()
        model = try await scratch.window(.file(file), persistent: true)
        tab = try #require(model.selectedTab)
        slot = try #require(tab.history.entries.first?.slot)
        try await Task.sleep(nanoseconds: 200_000_000)
        await slot.waitForView()
        #expect(slot.sort.key == nil && slot.current === slot.base)
        await model.close()
    }
}

/// Quit, or the window closed, in the moment an order was asked for: the wish is in the
/// store before the instance closes, whether or not the engine had sorted yet.
@Suite(.serialized) @MainActor struct TheOrderAskedForInTheLastMoment {
    /// A quit at once after a launch: the tab has its session, its kept results are not read
    /// from the store yet. What is written then still names the result that was on screen.
    @Test func whichResultWasOnScreenSurvivesAQuitBeforeTheKeptResultsAreBack() async throws {
        let scratch = try QAScratch()
        let file = scratch.file("at-once.duckdb")
        var model = try await scratch.window(.file(file), persistent: true)
        await qaRun(model, "SELECT 42 AS answer")
        let shown = try #require(model.selectedTab?.persisted.shownResult)
        await model.close()
        for _ in 0..<2 {
            model = try await scratch.window(.file(file), persistent: true, open: false)
            #expect(model.selectedTab?.persisted.shownResult == shown)
            // (The moment between the sessions and the kept results: the store is asked for right there.)
            var between: String??
            let window = model
            model.makeResultPersistence = { instance in
                MainActor.assumeIsolated { between = window.selectedTab.map { $0.session == nil ? nil : $0.persisted.shownResult } }
                return InstanceResultPersistence(instance)
            }
            try await model.open()
            #expect(between == .some(shown), "written between the session and the kept results: \(String(describing: between))")
            #expect(model.selectedTab?.persisted.shownResult == shown && model.selectedTab?.history.viewed != nil)
            await model.close()
        }
    }

    @Test func anOrderAskedForJustBeforeTheWindowGoesIsNotLost() async throws {
        let scratch = try QAScratch()
        let file = scratch.file("last-moment.duckdb")
        var model = try await scratch.window(.file(file), persistent: true)
        await qaRun(model, "SELECT range AS id, 'name ' || (range * 7 % 1000) AS name FROM range(300000)")
        await model.close()
        for round in 0..<4 {
            model = try await scratch.window(.file(file), persistent: true)
            let slot = try #require(model.selectedTab?.history.entries.first?.slot)
            try await Task.sleep(nanoseconds: 100_000_000)
            await slot.waitForView()
            // Rounds 0 and 2 close while the engine still sorts; 1 and 3 right after it answered. No pause before closing.
            let asking = Task { await slot.toggleSort(column: round % 2) }
            if round % 2 == 0 {
                // Until the click has been taken (the slot says it sorts, which it does before it first waits for
                // the engine). Not by looking every few milliseconds: on a busy Mac the engine was done sorting
                // between two looks, the look never saw it, and the test waited out its ten seconds for nothing.
                let order = slot.sort
                while !slot.isSorting, slot.sort == order { await Task.yield() }
                #expect(slot.isSorting, "round \(round) was to close the window while the engine sorts")
            } else {
                await asking.value
            }
            let wished = try #require(slot.persistedView?.sort)
            await model.close()
            await asking.value
            model = try await scratch.window(.file(file), persistent: true)
            let back = try #require(model.selectedTab?.history.entries.first?.slot)
            try await waitUntil("the order of round \(round) after the window came back") { back.sort.key == wished && !back.isSorting }
            await model.close()
        }
    }

    @Test func writesForOneResultArriveInTheOrderTheyWereTold() async throws {
        let scratch = try QAScratch()
        let model = try await scratch.window(.file(scratch.file("ordered-writes.duckdb")), persistent: true)
        await qaRun(model, "SELECT range AS id FROM range(10)")
        let tab = try #require(model.selectedTab)
        let entry = try #require(tab.history.entries.first)
        let persistence = try #require(model.resultPersistence as? InstanceResultPersistence)
        for round in 0..<40 { tab.history.setPinned(entry, round % 2 == 0) }
        tab.history.setPinned(entry, true)
        await persistence.settle()
        let kept = try #require(try await model.instance?.persistedResults().first)
        let info = try JSONDecoder().decode(ResultClientInfo.self, from: Data((kept.clientInfo ?? "").utf8))
        #expect(info.isPinned)
        await model.close()
    }
}
