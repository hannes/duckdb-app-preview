// Once the app has decided to quit, nothing may appear or change on screen any more: the
// windows are gone at once and the clean-up (texts, session state, instances, terminals) runs
// behind them. Everything that would show a sheet, an alert or a notice, change a window's
// chrome or write a frame asks this gate first.
import Foundation

@MainActor
public final class QuitGate {
    public private(set) var isQuitting = false
    /// What was let through, and what was held back after the quit began (by its name), for
    /// tests and for a log.
    public private(set) var presented: [String] = []
    public private(set) var suppressed: [String] = []

    public init() {}

    /// The quit is decided. From here on `allows` says no.
    public func beginQuitting() { isQuitting = true }

    /// Whether something visible may happen: a sheet, an alert, a notice, a change of mode
    /// or chrome, a frame that is written down. Call it at the one place where it would happen.
    public func allows(_ what: String) -> Bool {
        if isQuitting {
            suppressed.append(what)
            return false
        }
        presented.append(what)
        if presented.count > 200 { presented.removeFirst(100) }
        return true
    }
}
