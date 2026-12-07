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
