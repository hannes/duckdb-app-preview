// When a window's sidebar is there. A catalog with nothing in it (a new scratch database, a
// file without tables) is a column of empty space with one row that says "memory": the
// sidebar stays away until there is something to show, comes by itself the first time there
// is, and goes again by itself only as long as nobody has asked for it. Whoever shows or
// hides it by hand (the toolbar button, ⌃⌘S, the divider) has decided for that window, and
// the rule is silent from then on. As logic without views; the window animates what it says.
import DuckDBEngine
import Foundation

public struct SidebarVisibility: Equatable, Sendable {
    public private(set) var isCollapsed: Bool
    /// The person has shown or hidden the sidebar of this window by hand: it stays as they left it.
    public private(set) var userDecided: Bool

    public enum Change: Equatable, Sendable { case none, show, hide }

    /// A new window: no sidebar until the catalog has something.
    public init() {
        isCollapsed = true
        userDecided = false
    }

    public init(isCollapsed: Bool, userDecided: Bool) {
        self.isCollapsed = isCollapsed
        self.userDecided = userDecided
    }

    /// A window as the session store has it, before it is shown (so that it appears as it
    /// will stay, without a sidebar that slides in or out a moment later).
    /// - Parameter expectsContent: what is known of its catalog before its database is open
    ///   (`expectsContent(_:attachments:)`).
    ///
    /// A choice the person made comes back exactly. Without one the rule decides, from what
    /// the catalog is expected to hold: the same as how the window was left, except where
    /// what it showed is gone (the tables of a scratch database in memory). A state written
    /// before there was a rule has no word about who decided: hidden then was hidden by hand
    /// (nothing else could hide it), shown was the way every window was.
    public init(restoring state: WindowState, expectsContent: Bool) {
        if state.sidebarUserDecided == true || (state.sidebarUserDecided == nil && state.sidebarCollapsed == true) {
            self.init(isCollapsed: state.sidebarCollapsed == true, userDecided: true)
        } else {
            self.init(isCollapsed: !expectsContent, userDecided: false)
        }
    }

    /// Whether a catalog has anything for a sidebar: a table or a view in any schema of the
    /// window's own database, or any attached database (whatever is in it). A database's own
    /// name with an empty schema under it does not count. Things of the last session that
    /// wait in the sidebar for an answer (a database that could not be attached again, remote
    /// ones that want to be allowed) do count: they are only there.
    public static func hasContent(_ catalog: CatalogSnapshot, waiting: Int = 0) -> Bool {
        if waiting > 0 { return true }
        return catalog.databases.contains { database in !database.isMain || database.schemas.contains { !$0.tables.isEmpty } }
    }

    /// The same for a window that is not open yet, from what was kept of it.
    /// - Parameter attachments: how many databases its last session had attached, when they
    ///   are attached again at launch (they come back, or say in the sidebar why not).
    public static func expectsContent(_ state: WindowState, attachments: Int) -> Bool {
        // (What a database in memory held is gone with the app that held it.)
        (state.hasTables == true && state.database.kind != .memory) || attachments > 0
    }

    /// The catalog was read (or what waits in the sidebar changed).
    public mutating func contentChanged(_ hasContent: Bool) -> Change {
        guard !userDecided, isCollapsed == hasContent else { return .none }
        isCollapsed = !hasContent
        return hasContent ? .show : .hide
    }

    /// The sidebar was shown for something the person asked to see in it (a table, from the editor). It is in sight
    /// now; how the window is to stay is no more decided than it was.
    public mutating func shownForAReveal() {
        isCollapsed = false
    }

    /// The person showed or hid the sidebar: that is how this window stays.
    public mutating func userChose(collapsed: Bool) {
        isCollapsed = collapsed
        userDecided = true
    }
}

extension DatabaseWindowModel {
    /// The catalog has been read at least once since the window was made (a snapshot always
    /// has the window's own database in it).
    public var catalogIsKnown: Bool { !catalog.databases.isEmpty }

    /// Whether the sidebar has anything to show (`SidebarVisibility.hasContent`).
    public var hasSidebarContent: Bool {
        SidebarVisibility.hasContent(catalog, waiting: restoreNotices.count + remoteConsentNeeded.count)
    }
}
