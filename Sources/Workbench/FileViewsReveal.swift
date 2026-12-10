// When the sidebar opens the database of the files' views by itself. The files of a conversation are views in an
// attached database (Ask/AskFileViews.swift); a database that is attached after the window's first look stands in
// the sidebar folded shut, so the views would be made out of sight. The first time a view is there, the row of that
// database is opened, and its schemas that have something: once for a window. From then on the row is the person's:
// folded shut it stays shut, whatever views come later, and so it comes back with the session, which keeps what is
// open and that this was done. As logic without views; the sidebar opens the rows it is given.
import DuckDBEngine
import Foundation

public struct FileViewsReveal: Equatable, Sendable {
    /// The window has opened the row once: it is not opened again.
    public private(set) var isDone: Bool

    public init(isDone: Bool = false) {
        self.isDone = isDone
    }

    /// A window as the session has it. What it kept is what counts: a window in which the row was opened once comes
    /// back with the rows as they were left. A state without a word about it (a window that had no view yet, or one
    /// written before there was this rule) opens the row when the first view is there.
    public init(restoring kept: Bool?) {
        self.init(isDone: kept == true)
    }

    /// What the session keeps: a word only when there is something to say (a state without one reads as before).
    public var kept: Bool? { isDone ? true : nil }

    /// The catalog was read. The rows to open, as paths of names (the database, and under it each schema that holds
    /// something): the first time the database of the files' views holds a view, and never after; else none.
    /// - Parameter sidebarHiddenByHand: the person has put the sidebar away. Nothing is opened where nobody sees it,
    ///   and the one time is not used up: it is asked again when the sidebar is shown.
    public mutating func catalogChanged(_ catalog: CatalogSnapshot, sidebarHiddenByHand: Bool = false) -> [[String]] {
        guard !sidebarHiddenByHand, !isDone, let database = catalog.databases.first(where: { database in
            AskFileViews.holdsViews(database) && database.schemas.contains { $0.tables.contains { $0.kind == .view } }
        }) else { return [] }
        isDone = true
        return [[database.name]] + database.schemas.filter { !$0.tables.isEmpty }.map { [database.name, $0.name] }
    }
}

extension DatabaseWindowModel {
    /// The rows of the sidebar that are to be opened for the catalog as it is now (`FileViewsReveal`): asked by the
    /// window each time the catalog changed.
    public func fileViewsToOpen(sidebarHiddenByHand: Bool = false) -> [[String]] {
        let paths = fileViewsReveal.catalogChanged(catalog, sidebarHiddenByHand: sidebarHiddenByHand)
        if !paths.isEmpty { scheduleSave() }
        return paths
    }
}
