// When the sidebar opens the database of the files' views by itself: the first time it holds a view, once for a
// window; a row the person folded shut stays shut; what the session kept is what a window comes back with.
import DuckDBEngine
import Foundation
import Testing
@testable import Workbench

@Suite struct TheSidebarOpensTheFilesViewsOnce {
    /// A window's catalog: its own database with a table, and attached databases in memory with their views.
    private func catalog(_ attached: [(name: String, views: [String])] = [], path: String? = nil, tables: [String] = []) -> CatalogSnapshot {
        let own = CatalogDatabase(name: "memory", path: nil, isReadOnly: false, isMain: true, schemas: [CatalogSchema(name: "main", tables: [CatalogTable(name: "ducks", kind: .table, columns: [])])])
        return CatalogSnapshot(databases: [own] + attached.map { database in
            let held = database.views.map { CatalogTable(name: $0, kind: .view, columns: [], comment: "/data/\($0).csv") } + tables.map { CatalogTable(name: $0, kind: .table, columns: []) }
            return CatalogDatabase(name: database.name, path: path, isReadOnly: false, isMain: false, schemas: [CatalogSchema(name: "main", tables: held)])
        })
    }

    @Test func theFirstViewOpensTheDatabaseAndItsSchemaOnce() {
        var reveal = FileViewsReveal()
        // Nothing of files yet; then the database, attached and still empty: nothing to open.
        #expect(reveal.catalogChanged(catalog()).isEmpty)
        #expect(reveal.catalogChanged(catalog([("files", [])])).isEmpty && !reveal.isDone)
        // The first view: the database's row and its schema (one row in the sidebar when it is the only schema; both paths count as open).
        #expect(reveal.catalogChanged(catalog([("files", ["penguins"])])) == [["files"], ["files", "main"]])
        #expect(reveal.isDone)
        // The same catalog again, and more views: not a second time.
        #expect(reveal.catalogChanged(catalog([("files", ["penguins"])])).isEmpty)
        #expect(reveal.catalogChanged(catalog([("files", ["penguins", "ponds", "counts"])])).isEmpty)
    }

    /// With the sidebar put away by the person the first view opens nothing, and the one time is kept for when the
    /// sidebar is shown again. And a sidebar that comes for a table shown from the editor is not the person's choice.
    @Test func nothingIsOpenedInASidebarThatIsPutAwayAndTheOneTimeIsKept() {
        var reveal = FileViewsReveal()
        #expect(reveal.catalogChanged(catalog([("files", ["penguins"])]), sidebarHiddenByHand: true).isEmpty && !reveal.isDone && reveal.kept == nil)
        #expect(reveal.catalogChanged(catalog([("files", ["penguins", "ponds"])]), sidebarHiddenByHand: true).isEmpty && !reveal.isDone)
        #expect(reveal.catalogChanged(catalog([("files", ["penguins", "ponds"])])) == [["files"], ["files", "main"]] && reveal.isDone)
        var rule = SidebarVisibility()
        #expect(rule.isCollapsed && !rule.userDecided)
        rule.shownForAReveal()
        #expect(!rule.isCollapsed && !rule.userDecided)
        // (The rule still has its say: with nothing left to show, the sidebar goes.)
        #expect(rule.contentChanged(false) == .hide)
        var chosen = SidebarVisibility(isCollapsed: true, userDecided: true)
        chosen.shownForAReveal()
        #expect(!chosen.isCollapsed && chosen.userDecided)
    }

    @Test func aRowThePersonFoldedShutIsNotOpenedAgain() {
        var reveal = FileViewsReveal()
        #expect(!reveal.catalogChanged(catalog([("files", ["penguins"])])).isEmpty)
        // (The person folds it shut: the rule has no part in that, and has nothing more to say.) Later views, the
        // database going and coming back with others, another conversation's files: nothing is opened.
        #expect(reveal.catalogChanged(catalog([("files", ["penguins", "ponds"])])).isEmpty)
        #expect(reveal.catalogChanged(catalog()).isEmpty)
        #expect(reveal.catalogChanged(catalog([("files", ["flights"])])).isEmpty)
        #expect(reveal.isDone)
    }

    @Test func whatTheSessionKeptIsWhatAWindowComesBackWith() throws {
        // Opened once in the last session: the rows come back as they were left (open, or folded shut by the person), and
        // the views that are made again for the conversation's files open nothing.
        var done = FileViewsReveal()
        _ = done.catalogChanged(catalog([("files", ["penguins"])]))
        #expect(done.kept == true)
        var back = FileViewsReveal(restoring: done.kept)
        #expect(back.isDone && back.catalogChanged(catalog([("files", ["penguins", "ponds"])])).isEmpty)
        // A window that had no view yet says nothing, and neither does a state of a build before the rule: the first view opens the row.
        #expect(FileViewsReveal().kept == nil)
        var fresh = FileViewsReveal(restoring: nil)
        #expect(fresh.catalogChanged(catalog([("files", ["penguins"])])) == [["files"], ["files", "main"]])
        // With the tabs: the word is written only when there is one, and is read again.
        var tabs = PersistedTabs(tabs: [], selected: 0, nextNumber: 1, database: nil)
        tabs.sidebarExpanded = [["memory"]]
        let without = try JSONEncoder().encode(tabs)
        #expect(!String(decoding: without, as: UTF8.self).contains("sidebarFilesOpened"))
        #expect(try JSONDecoder().decode(PersistedTabs.self, from: without).sidebarFilesOpened == nil)
        tabs.sidebarFilesOpened = done.kept
        #expect(try JSONDecoder().decode(PersistedTabs.self, from: JSONEncoder().encode(tabs)).sidebarFilesOpened == true)
    }

    @Test func onlyTheDatabaseOfTheFilesViewsIsOpened() {
        var reveal = FileViewsReveal()
        // Another attached database with views, a file of the person's that is called files, tables without a view: not these.
        #expect(reveal.catalogChanged(catalog([("side", ["busy"])])).isEmpty)
        #expect(reveal.catalogChanged(catalog([("files", ["busy"])], path: "/data/files.duckdb")).isEmpty)
        #expect(reveal.catalogChanged(catalog([("files", [])], tables: ["kept"])).isEmpty && !reveal.isDone)
        // Under the name it has when files was taken.
        #expect(reveal.catalogChanged(catalog([("side", ["busy"]), ("files_2", ["penguins"])])) == [["files_2"], ["files_2", "main"]])
    }
}
