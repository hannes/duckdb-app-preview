// What a query tab keeps of its editor besides the text: how far it was scrolled, and the
// part of a statement its live preview was of, in the words the editor takes back.
import DuckDBEngine
import DuckDBEngineMock
import Foundation
import Testing
@testable import Workbench

@Suite @MainActor struct WhatATabKeepsOfItsEditor {
    private let text = "SELECT 1;\nWITH big AS (\n    SELECT 2\n)\nSELECT * FROM big;\n"

    @Test func theScrollPositionIsKeptInLines() throws {
        let tab = QueryTabModel(PersistedTab(number: 1, text: text))
        #expect(tab.scrollPosition == nil && tab.persisted.scroll == nil)
        tab.scrollPosition = EditorScrollPosition(line: 3, column: 2)
        let saved = tab.persisted
        #expect(saved.scroll == EditorScrollPosition(line: 3, column: 2) && saved.scrollLocation == nil)
        let back = try JSONDecoder.session.decode(PersistedTab.self, from: JSONEncoder.session.encode(saved))
        #expect(QueryTabModel(back).scrollPosition == EditorScrollPosition(line: 3, column: 2))
        // The top is nothing to keep.
        tab.scrollPosition = .top
        #expect(tab.persisted.scroll == nil)
    }

    /// What a run left in the strip that has no rows (an error, "42 rows changed", "Cancelled") is in no result
    /// store: the tab keeps it, and it comes back as it was, between the kept results by its time.
    @Test func theCardsOfRunsWithoutRowsComeBackAsTheyWere() throws {
        let tab = QueryTabModel(PersistedTab(number: 1, text: text))
        tab.history.use(InMemoryResultPersistence(), tabID: tab.id)
        let error = SQLError(kind: .catalog, type: "Catalog", subtype: "MISSING_ENTRY", message: "Table with name penguins does not exist!\nDid you mean \"files.penguins\"?",
                             range: 14..<22, cause: .fileNotFound("/data/a.csv"), name: "penguins", candidates: ["files.penguins"], lineContext: "LINE 1: SELECT * FROM penguins")
        tab.history.add(sql: "CREATE TABLE ducks AS SELECT 1", kind: .create, origin: .run, elapsed: 0.5, content: .message("42 rows changed"), trace: nil)
        tab.history.add(sql: "SELECT * FROM penguins", kind: .select, origin: .run, elapsed: 0.25, content: .failed(error), trace: nil)
        let saved = tab.persisted
        #expect(saved.cards?.count == 2)
        let back = QueryTabModel(try JSONDecoder.session.decode(PersistedTab.self, from: JSONEncoder.session.encode(saved)))
        // Until the window has its database they are neither shown nor lost; then they come back where results are kept.
        #expect(back.history.entries.isEmpty && back.persisted.cards == saved.cards)
        back.history.use(InMemoryResultPersistence(), tabID: back.id)
        back.restoreSavedCards(kept: true)
        let entries = back.history.entries
        #expect(entries.map(\.sql) == ["SELECT * FROM penguins", "CREATE TABLE ducks AS SELECT 1"])
        #expect(entries.allSatisfy { $0.isFromPreviousSession && $0.origin == .run })
        guard entries.count == 2, case .failed(let kept) = entries[0].content, case .message(let words) = entries[1].content else { Issue.record("\(entries.map(\.sql))"); return }
        #expect(kept == error)
        #expect(words == "42 rows changed" && entries[1].kind == .create && entries[1].elapsed == 0.5)
        #expect(abs(entries[0].date.timeIntervalSince(tab.history.entries[0].date)) < 0.01)
        // They are kept on: written again as they are, and gone from what is written when they are removed.
        #expect(back.persisted.cards?.count == 2)
        back.history.remove(entries[0])
        #expect(back.persisted.cards?.map(\.sql) == ["CREATE TABLE ducks AS SELECT 1"])
        // Where results are not kept (the setting is off) they do not come back, and are not written.
        let off = QueryTabModel(saved)
        off.restoreSavedCards(kept: false)
        #expect(off.history.entries.isEmpty && off.persisted.cards == nil)
        tab.history.use(nil, tabID: tab.id)
        #expect(tab.persisted.cards == nil)
        // A tab from before has none, and nothing to write.
        #expect(QueryTabModel(PersistedTab(number: 1, text: text)).persisted.cards == nil)
    }

    @Test func aPositionKeptByAnEarlierVersionIsTheLineOfItsCharacter() {
        var old = PersistedTab(number: 1, text: text)
        old.scrollLocation = (text as NSString).range(of: "SELECT 2").location
        #expect(QueryTabModel(old).scrollPosition == EditorScrollPosition(line: 2))
        // Beyond the end of the text: its last line, not a crash.
        old.scrollLocation = 10_000
        #expect(QueryTabModel(old).scrollPosition == EditorScrollPosition(line: 5))
    }

    @Test func thePreviewsTargetIsKeptAsTheEditorNamedItAndGivenBackTheSame() throws {
        let range = NSRange(location: (text as NSString).range(of: "SELECT 2").location, length: 8)
        let named = PreviewTargetInfo(kind: .cte, name: "big", range: range, statementIndex: 1)
        let kept = PersistedPreviewTarget(named)
        #expect(kept == PersistedPreviewTarget(kind: "cte", name: "big", location: range.location, length: 8, statementIndex: 1))
        let back = try JSONDecoder.session.decode(PersistedPreviewTarget.self, from: JSONEncoder.session.encode(kept))
        #expect(back.info(statementAt: { _ in nil }) == named)
        // With the tab, through the store's format.
        let tab = QueryTabModel(PersistedTab(number: 1, text: text))
        tab.savedPreviewTarget = kept
        #expect(QueryTabModel(tab.persisted).savedPreviewTarget == kept)
    }

    @Test func aTargetKeptWithoutItsStatementFindsItByItsPlace() throws {
        let syntax = MockEngine().syntax
        let old = try JSONDecoder.session.decode(PersistedPreviewTarget.self, from: Data(#"{"kind":"cte","name":"big","location":30,"length":8}"#.utf8))
        #expect(old.statementIndex == nil)
        let info = old.info(statementAt: { syntax.statement(at: $0, in: text)?.index })
        #expect(info?.statementIndex == 1 && info?.kind == .cte && info?.name == "big")
        // No statement there any more, or a kind of a newer version: nothing to choose.
        #expect(old.info(statementAt: { _ in nil }) == nil)
        #expect(PersistedPreviewTarget(kind: "window", location: 0, length: 4, statementIndex: 0).info(statementAt: { _ in 0 }) == nil)
    }
}
