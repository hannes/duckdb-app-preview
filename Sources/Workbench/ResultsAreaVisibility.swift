// When a query tab has a results area under its editor. A tab in which nothing has produced
// anything yet is its editor and nothing else: no strip of results, no grid, no status line.
// The area comes the first time there is something to put in it (a live preview's rows, the
// rows or the message of a run), stays from then on whatever later previews and runs do, and
// goes again only when everything in it was cleared away. Errors before it exists are the
// editor's to show, by the statement they are about. As logic without views.
import DuckDBEngine
import Foundation

public struct ResultsAreaVisibility: Equatable, Sendable {
    public private(set) var isShown: Bool

    public enum Change: Equatable, Sendable { case none, show, hide }

    /// A new tab: the editor alone.
    public init(isShown: Bool = false) {
        self.isShown = isShown
    }

    /// A tab that comes back: as it was left. A tab kept by a version that had the area
    /// under every tab (no word about it) has it when a result of its own was on screen.
    public init(restoring saved: Bool?, hadResultOnScreen: Bool) {
        isShown = saved ?? hadResultOnScreen
    }

    /// A result or a message is there to show (the first one opens the area; it stays).
    public mutating func contentArrived() -> Change {
        guard !isShown else { return .none }
        isShown = true
        return .show
    }

    /// Results were cleared away (Clear Results, the last kept result removed, the editor
    /// emptied): with nothing left, the tab is its editor again.
    public mutating func contentCleared(somethingLeft: Bool) -> Change {
        guard isShown, !somethingLeft else { return .none }
        isShown = false
        return .hide
    }

    /// The tab's database is open and what was kept of its last session is back: an area
    /// that came back for results that are not there any more goes.
    public mutating func restoreSettled(hasContent: Bool) -> Change {
        hasContent ? contentArrived() : contentCleared(somethingLeft: false)
    }

    /// What a run that ended has for the area: rows and messages; not an error (the editor
    /// marks it at its statement), not a run that was cancelled.
    public static func isContent(_ outcome: StatementRun.Outcome) -> Bool {
        switch outcome {
        case .result, .message: return true
        case .running, .failed, .interrupted: return false
        }
    }

    /// What the stack of results says of a statement that was cancelled.
    public static let cancelledMessage = "Cancelled"

    public static func isContent(_ content: ResultEntry.Content) -> Bool {
        switch content {
        case .rows, .expired: return true
        // (A run that was cancelled leaves its word in the stack of results; it is nothing to open an area for.)
        case .message(let text): return text != cancelledMessage
        case .failed: return false
        }
    }
}
