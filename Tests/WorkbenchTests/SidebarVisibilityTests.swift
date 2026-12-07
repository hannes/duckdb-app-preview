// When the sidebar is there: hidden while the catalog has nothing to show, shown by itself
// the first time there is something, hidden again by itself only as long as nobody asked for
// it, and as the person left it from the moment they showed or hid it by hand.
import DuckDBEngine
import Foundation
import Testing
@testable import Workbench

@Suite struct TheSidebarShowsItselfWhenThereIsSomethingToShow {
    private func catalog(tables: [String] = [], views: [String] = [], inSchema schema: String = "main", attached: [String] = []) -> CatalogSnapshot {
        let own = tables.map { CatalogTable(name: $0, kind: .table, columns: []) } + views.map { CatalogTable(name: $0, kind: .view, columns: []) }
        var schemas = [CatalogSchema(name: "main", tables: schema == "main" ? own : [])]
        if schema != "main" { schemas.append(CatalogSchema(name: schema, tables: own)) }
        return CatalogSnapshot(databases: [CatalogDatabase(name: "memory", path: nil, isReadOnly: false, isMain: true, schemas: schemas)]
            + attached.map { CatalogDatabase(name: $0, path: "/tmp/\($0).duckdb", isReadOnly: false, isMain: false, schemas: [CatalogSchema(name: "main", tables: [])]) })
    }

    @Test func aDatabaseWithNothingInItHasNothingToShow() {
        // "memory" alone, with its empty schema, does not count.
        #expect(!SidebarVisibility.hasContent(catalog()))
        #expect(!SidebarVisibility.hasContent(.empty))
        #expect(SidebarVisibility.hasContent(catalog(tables: ["ducks"])))
        #expect(SidebarVisibility.hasContent(catalog(views: ["busy"])))
        // In any schema of its own database.
        #expect(SidebarVisibility.hasContent(catalog(tables: ["riders"], inSchema: "staging")))
        #expect(!SidebarVisibility.hasContent(catalog(inSchema: "staging")))
        // An attached database counts whatever is in it.
        #expect(SidebarVisibility.hasContent(catalog(attached: ["side"])))
        // And so does what waits in the sidebar for an answer (an attachment that did not come back).
        #expect(SidebarVisibility.hasContent(catalog(), waiting: 1))
    }

    @Test func aNewWindowHasNoSidebarUntilTheFirstTableOrAttachment() {
        var sidebar = SidebarVisibility()
        #expect(sidebar.isCollapsed && !sidebar.userDecided)
        #expect(sidebar.contentChanged(SidebarVisibility.hasContent(catalog())) == .none)
        #expect(sidebar.isCollapsed)
        #expect(sidebar.contentChanged(SidebarVisibility.hasContent(catalog(tables: ["ducks"]))) == .show)
        #expect(!sidebar.isCollapsed && !sidebar.userDecided)
        // More of the same changes nothing.
        #expect(sidebar.contentChanged(SidebarVisibility.hasContent(catalog(tables: ["ducks", "geese"]))) == .none)

        var other = SidebarVisibility()
        #expect(other.contentChanged(SidebarVisibility.hasContent(catalog(attached: ["side"]))) == .show)
    }

    @Test func shownByItselfItGoesByItselfWhenTheCatalogIsEmptyAgain() {
        var sidebar = SidebarVisibility()
        #expect(sidebar.contentChanged(true) == .show)
        #expect(sidebar.contentChanged(false) == .hide)
        #expect(sidebar.isCollapsed && !sidebar.userDecided)
        #expect(sidebar.contentChanged(true) == .show)
    }

    @Test func whatThePersonChoseStays() {
        // Shown by hand over an empty catalog: it stays, also when tables come and go.
        var shown = SidebarVisibility()
        shown.userChose(collapsed: false)
        #expect(!shown.isCollapsed && shown.userDecided)
        #expect(shown.contentChanged(false) == .none)
        #expect(shown.contentChanged(true) == .none)
        #expect(shown.contentChanged(false) == .none)
        #expect(!shown.isCollapsed)

        // Hidden by hand: the first table does not bring it.
        var hidden = SidebarVisibility()
        #expect(hidden.contentChanged(true) == .show)
        hidden.userChose(collapsed: true)
        #expect(hidden.contentChanged(false) == .none)
        #expect(hidden.contentChanged(true) == .none)
        #expect(hidden.isCollapsed && hidden.userDecided)
    }

    private func window(_ kind: DatabaseReference.Kind = .file, collapsed: Bool? = nil, decided: Bool? = nil, hasTables: Bool? = nil) -> WindowState {
        var state = WindowState(database: DatabaseReference(kind: kind, path: kind == .memory ? nil : "/tmp/a.duckdb", scratchNumber: kind == .file ? nil : 1), workspace: "w")
        state.sidebarCollapsed = collapsed
        state.sidebarUserDecided = decided
        state.hasTables = hasTables
        return state
    }

    private func restored(_ state: WindowState, attachments: Int = 0) -> SidebarVisibility {
        SidebarVisibility(restoring: state, expectsContent: SidebarVisibility.expectsContent(state, attachments: attachments))
    }

    @Test func aWindowComesBackAsItWasLeft() {
        // The person's choice, either way, whatever the catalog holds.
        #expect(restored(window(collapsed: true, decided: true, hasTables: true)) == SidebarVisibility(isCollapsed: true, userDecided: true))
        #expect(restored(window(collapsed: nil, decided: true, hasTables: nil)) == SidebarVisibility(isCollapsed: false, userDecided: true))
        // Left to the rule: there with tables or attachments, not there without, before the database is open.
        #expect(restored(window(collapsed: nil, decided: false, hasTables: true)) == SidebarVisibility(isCollapsed: false, userDecided: false))
        #expect(restored(window(collapsed: true, decided: false, hasTables: nil)) == SidebarVisibility(isCollapsed: true, userDecided: false))
        #expect(restored(window(collapsed: true, decided: false, hasTables: nil), attachments: 1) == SidebarVisibility(isCollapsed: false, userDecided: false))
        // The tables of a scratch database in memory are gone with the app: its sidebar is not there, and comes with the next table.
        var memory = restored(window(.memory, collapsed: nil, decided: false, hasTables: true))
        #expect(memory == SidebarVisibility(isCollapsed: true, userDecided: false))
        #expect(memory.contentChanged(true) == .show)
        // A scratch file keeps its tables.
        #expect(!restored(window(.scratchFile, collapsed: nil, decided: false, hasTables: true)).isCollapsed)
    }

    @Test func aStateFromBeforeTheRuleIsRead() {
        // Hidden then was hidden by hand; shown was how every window was.
        #expect(restored(window(collapsed: true, decided: nil, hasTables: true)) == SidebarVisibility(isCollapsed: true, userDecided: true))
        #expect(restored(window(collapsed: nil, decided: nil, hasTables: true)) == SidebarVisibility(isCollapsed: false, userDecided: false))
        #expect(restored(window(collapsed: nil, decided: nil, hasTables: nil)) == SidebarVisibility(isCollapsed: true, userDecided: false))
        // A new window is a state with nothing in it.
        #expect(restored(WindowState(database: DatabaseReference(kind: .memory, scratchNumber: 1), workspace: "w")) == SidebarVisibility())
    }

    @Test func theChoiceIsKeptInTheWindowsStateWithoutANewVersion() throws {
        var state = window(collapsed: true, decided: true)
        let data = try JSONEncoder.session.encode(state)
        #expect(try JSONDecoder.session.decode(WindowState.self, from: data) == state)
        // A file of the version before has no such key, and an older app ignores the key.
        state.sidebarUserDecided = nil
        let older = try JSONEncoder.session.encode(state)
        #expect(!String(decoding: older, as: UTF8.self).contains("sidebarUserDecided"))
        #expect(try JSONDecoder.session.decode(WindowState.self, from: older).sidebarUserDecided == nil)
        #expect(SessionSnapshot.currentVersion == 1)
    }

    @Test @MainActor func theModelSaysWhetherItsCatalogHasSomethingToShow() async throws {
        // (The mock's catalog comes with tables.)
        let (_, model) = try await mockWindow()
        #expect(!DatabaseWindowModel(engine: model.engine, location: .memory).catalogIsKnown)
        await model.waitForCatalog()
        #expect(model.catalogIsKnown && model.hasSidebarContent)
        await model.close()
    }
}
