// The switch between a window's two modes, Editor and Terminal, as decisions without views.
//
// DuckDB lets one process write a file and nobody else open it. So the modes hand the file
// over: to the terminal by closing the instance and starting the command line client on the
// file, back by ending the client and opening an instance again. A database in memory cannot
// be handed over: the terminal then is a separate in-memory session, and says so, while the
// editor's database stays open behind it, untouched.
import DuckDBEngine
import Foundation

public enum ModeSwitch {
    /// What has to be asked before the switch.
    public enum Question: Equatable, Sendable {
        case none
        /// Statements are running in the editor: switching interrupts them.
        case queriesRunning(Int)
        /// The command line client is running: switching ends it.
        case terminalRunning

        public var title: String {
            switch self {
            case .none: return ""
            case .queriesRunning(let count): return count == 1 ? "A query is still running" : "\(count) queries are still running"
            case .terminalRunning: return "End the DuckDB session in the terminal?"
            }
        }

        public var text: String {
            switch self {
            case .none: return ""
            case .queriesRunning: return "Switching to the terminal closes the database in the editor, which cancels what is running. The text of your query tabs is kept."
            case .terminalRunning: return "Switching to the editor ends the command line client in this window. What it printed is gone."
            }
        }

        public var confirmButton: String {
            switch self {
            case .none: return ""
            case .queriesRunning: return "Cancel Queries and Switch"
            case .terminalRunning: return "End Session and Switch"
            }
        }
    }

    /// Running statements are always asked about (they would be lost silently); the terminal's
    /// client only when the setting "Confirm before closing a running session" is on, as for
    /// closing a terminal window.
    /// - Parameter handsOver: the instance is closed for the terminal (a database file). A
    ///   database in memory stays open, and what runs there goes on: nothing to ask.
    public static func question(from: WindowMode, to: WindowMode, runningQueries: Int, terminalIsRunning: Bool, confirmClose: Bool, handsOver: Bool = true) -> Question {
        guard from != to else { return .none }
        switch from {
        case .editor: return runningQueries > 0 && handsOver ? .queriesRunning(runningQueries) : .none
        case .terminal: return terminalIsRunning && confirmClose ? .terminalRunning : .none
        }
    }

    /// The arguments of the command line client for the window's database.
    public static func clientArguments(for location: DatabaseLocation, readOnly: Bool) -> [String] {
        guard let file = location.fileURL else { return [] }
        return (readOnly ? ["-readonly"] : []) + [file.path]
    }

    /// The line over the terminal of a window whose database is in memory.
    public static let memoryBanner = "This terminal is a separate in-memory session: it does not see the editor's tables."

    /// - Parameter attached: the names of the database files attached in the editor. The
    ///   editor keeps them open (and DuckDB lets one process have a file), so the terminal
    ///   starts without them.
    /// - Parameter fileViews: the views of dropped files as they are typed (`files.penguins`). They are in a
    ///   database of the editor's, in memory: the terminal has none of them, whatever the window's database is.
    public static func banner(for location: DatabaseLocation, attached: [String] = [], fileViews: [String] = []) -> String? {
        func some(_ names: [String]) -> String { names.count <= 3 ? names.joined(separator: ", ") : names.prefix(3).joined(separator: ", ") + " and \(names.count - 3) more" }
        let views = fileViews.isEmpty ? nil : "the views of dropped files (\(some(fileViews)))"
        guard location.fileURL == nil else { return views.map { "This terminal has the database file: it does not see \($0)." } }
        let first = views.map { String(memoryBanner.dropLast()) + ", nor \($0)." } ?? memoryBanner
        guard !attached.isEmpty else { return first }
        return first + " The attached \(attached.count == 1 ? "database" : "databases") \(some(attached)) \(attached.count == 1 ? "stays" : "stay") open in the editor and \(attached.count == 1 ? "is" : "are") not attached here."
    }
}

/// Where a window is between its modes. A switch takes a moment (the instance closes, the
/// client starts), and a second request meanwhile is refused.
public struct ModeMachine: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case settled(WindowMode)
        case switching(from: WindowMode, to: WindowMode)
    }
    public private(set) var state: State

    public init(_ mode: WindowMode) {
        state = .settled(mode)
    }

    /// The mode whose views are on screen (the old one until a switch has finished).
    public var mode: WindowMode {
        switch state {
        case .settled(let mode): return mode
        case .switching(let from, _): return from
        }
    }

    public var isSwitching: Bool {
        if case .switching = state { return true }
        return false
    }

    /// True when the switch may start; false when the window is in that mode already or in
    /// the middle of another switch.
    public mutating func begin(_ target: WindowMode) -> Bool {
        guard case .settled(let current) = state, current != target else { return false }
        state = .switching(from: current, to: target)
        return true
    }

    /// The switch is over. When it failed (the database could not be opened again: another
    /// program took the file meanwhile), the window stays in the mode it came from.
    public mutating func finish(success: Bool) {
        guard case .switching(let from, let to) = state else { return }
        state = .settled(success ? to : from)
    }
}

/// What the window's toolbar holds. Only Editor mode has a toolbar; the switch between the
/// modes is its last item. In Terminal mode there is none (`WindowChrome`). While the window
/// asks (the Ask surface of Editor mode), what belongs to the SQL editor is not there: Run,
/// Live Preview and the Column Explorer are not greyed, they are gone, and come back with the
/// editor. The switch stays where it is, at the trailing edge, after the flexible space.
public enum ToolbarItems {
    public static let sidebar = "sidebar", sidebarSeparator = "sidebarSeparator", flexibleSpace = "flexibleSpace", space = "space"
    public static let run = "run", livePreview = "livePreview", columnExplorer = "columnExplorer", mode = "mode"

    /// What belongs to the SQL editor alone.
    public static let ofTheEditor = [run, livePreview, columnExplorer]

    public static func identifiers(for mode: WindowMode, asking: Bool = false) -> [String] {
        switch mode {
        case .editor where asking: return [sidebar, sidebarSeparator, flexibleSpace, ToolbarItems.mode]
        case .editor: return [sidebar, sidebarSeparator, flexibleSpace, run, livePreview, columnExplorer, space, ToolbarItems.mode]
        case .terminal: return []
        }
    }
}

/// What is around the window's content in each mode. In Editor mode the modern chrome of
/// ARCHITECTURE.md ("Look"). In Terminal mode the window is the terminal window of the earlier
/// releases: a plain title bar of the standard height with the title the terminal gives itself,
/// no toolbar, no sidebar, the terminal filling the window; the switch between the modes is a
/// small control inside the title bar, at its right end.
public struct WindowChrome: Equatable, Sendable {
    public enum Title: Equatable, Sendable {
        /// The database's name, with where it is as the subtitle.
        case database
        /// What the terminal calls its window (the database of DuckDB's prompt); no subtitle.
        case terminal
    }
    /// The unified toolbar with `ToolbarItems.identifiers(for:)`.
    public var hasToolbar: Bool
    /// The compact mode switch as an accessory of the title bar (when there is no toolbar to hold it).
    public var hasTitleBarSwitch: Bool
    /// The sidebar can be shown (its toggle and its menu command work). Otherwise it is collapsed.
    public var allowsSidebar: Bool
    /// The content reaches under the title bar (the sidebar's full height, the toolbar's glass).
    public var contentUnderTitleBar: Bool
    public var title: Title

    public static func chrome(for mode: WindowMode) -> WindowChrome {
        switch mode {
        case .editor: return WindowChrome(hasToolbar: true, hasTitleBarSwitch: false, allowsSidebar: true, contentUnderTitleBar: true, title: .database)
        case .terminal: return WindowChrome(hasToolbar: false, hasTitleBarSwitch: true, allowsSidebar: false, contentUnderTitleBar: false, title: .terminal)
        }
    }

    /// The mode switch itself, the same in the toolbar and in the title bar: one segment per
    /// mode with a symbol only, the mode's name as its tool tip and for VoiceOver.
    public static func switchSymbol(for mode: WindowMode) -> String {
        switch mode {
        case .editor: return "tablecells"
        case .terminal: return "terminal"
        }
    }
}
