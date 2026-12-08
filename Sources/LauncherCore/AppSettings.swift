// The app's settings: one small type over the app's preferences, without user interface.
// The Settings window, the View menu and the windows all read and write through it.
import Foundation

public final class AppSettings {
    public enum Appearance: String, CaseIterable, Sendable {
        case system, light, dark

        /// From what is stored; anything unknown (or nothing) is `system`.
        public init(stored: String?) {
            self = Appearance(rawValue: (stored ?? "").lowercased()) ?? .system
        }

        /// Whether windows are dark: the choice, or with `system` what the system says.
        public func isDark(systemIsDark: Bool) -> Bool {
            switch self {
            case .system: return systemIsDark
            case .light: return false
            case .dark: return true
            }
        }

        public var title: String {
            switch self {
            case .system: return "System"
            case .light: return "Light"
            case .dark: return "Dark"
            }
        }
    }

    public enum Key {
        public static let appearance = "Appearance"
        public static let fontSize = "TerminalFontSize"
        public static let fontName = "TerminalFontName"
        public static let confirmClose = "ConfirmBeforeClosing"
    }

    public static let defaultFontSize: Double = 14
    public static let fontSizes: ClosedRange<Double> = 9...32
    /// Posted (on the thread of the change) whenever a setting was changed through this type.
    public static let didChange = Notification.Name("org.duckdb.DuckDB.settingsDidChange")

    private let store: UserDefaults

    public init(store: UserDefaults = .standard) {
        self.store = store
    }

    /// A size the windows can use: a whole number of points within `fontSizes`.
    public static func clampedFontSize(_ size: Double) -> Double {
        guard size.isFinite else { return defaultFontSize }
        return min(max(size.rounded(), fontSizes.lowerBound), fontSizes.upperBound)
    }

    /// System (the default), Light or Dark.
    public var appearance: Appearance {
        get { Appearance(stored: store.string(forKey: Key.appearance)) }
        set {
            // `system` is stored as nothing at all.
            if newValue == .system { store.removeObject(forKey: Key.appearance) } else { store.set(newValue.rawValue, forKey: Key.appearance) }
            changed()
        }
    }

    /// The size of the text in the windows, in points.
    public var fontSize: Double {
        get {
            let stored = store.double(forKey: Key.fontSize)
            return stored > 0 ? Self.clampedFontSize(stored) : Self.defaultFontSize
        }
        set {
            store.set(Self.clampedFontSize(newValue), forKey: Key.fontSize)
            changed()
        }
    }

    /// The font family of the windows; nil is the system's monospaced font.
    public var fontName: String? {
        get {
            let stored = store.string(forKey: Key.fontName) ?? ""
            return stored.isEmpty ? nil : stored
        }
        set {
            if let newValue, !newValue.isEmpty { store.set(newValue, forKey: Key.fontName) } else { store.removeObject(forKey: Key.fontName) }
            changed()
        }
    }

    /// Ask before a window is closed, or the app quit, while DuckDB is running in it. On
    /// unless switched off.
    public var confirmClose: Bool {
        get { store.object(forKey: Key.confirmClose) == nil ? true : store.bool(forKey: Key.confirmClose) }
        set {
            store.set(newValue, forKey: Key.confirmClose)
            changed()
        }
    }

    private func changed() {
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }
}

/// The question before a running DuckDB is ended by closing its window or quitting the app.
public enum CloseQuestion {
    /// A window is being closed by the person at it (Cmd-W, the red button).
    public static func shouldAskBeforeClosing(sessionIsRunning: Bool, confirmClose: Bool) -> Bool {
        sessionIsRunning && confirmClose
    }

    public enum QuitCause: Equatable, Sendable {
        /// Quit from the menu, the keyboard or the Dock.
        case user
        /// Sparkle's "Install and Relaunch": the person has just been asked by Sparkle.
        case update
        /// Log out, restart or shut down: the system is waiting for the app.
        case system
    }

    /// The app is about to quit. Only the person's own Quit is questioned: an update was
    /// just confirmed in Sparkle's window, and a logout must not hang on a question that may
    /// be behind other windows (a session in a terminal is not an unsaved document).
    public static func shouldAskBeforeQuitting(runningSessions: Int, confirmClose: Bool, cause: QuitCause) -> Bool {
        runningSessions > 0 && confirmClose && cause == .user
    }

    /// Asked to quit while a question about quitting is on screen (the Dock's Quit, the key again: the question's
    /// own loop serves them). The person's second Quit is declined, the question that is up answers it; a
    /// logout or an update's relaunch goes ahead as it always does.
    public static func refusesQuit(whileAsking: Bool, cause: QuitCause) -> Bool {
        whileAsking && cause == .user
    }

    /// Whether the next quit is Sparkle's, for an update the person has just agreed to.
    /// From "Install and Relaunch" (Sparkle tells its delegate that it will install) until
    /// Sparkle says that its update session is over. If the app is still there then, the
    /// installation did not happen (the installer failed or was given up on: Sparkle's
    /// `didFinishUpdateCycleFor` with an error), and a later Quit is the person's own
    /// again. Without the second half, one failed installation left every later Quit and
    /// logout of that run of the app unquestioned.
    public struct UpdateQuit: Equatable, Sendable {
        public private(set) var isExpected = false
        public init() {}
        public mutating func updateWillBeInstalled() { isExpected = true }
        public mutating func updateSessionIsOver() { isExpected = false }
    }

    /// Whether the updater has something on screen, or is about to: the app stays for it when
    /// its last window is closed. From a check the person asked for (its "Checking…" window
    /// is up at once) or from the moment an update is shown, until the updater says that its
    /// session or its check is over. Without the first half, closing the last window while
    /// the check ran took the app away under the updater's window.
    public struct UpdateSession: Equatable, Sendable {
        public private(set) var keepsTheApp = false
        public init() {}
        /// "Check for Updates…" was chosen. `canCheck`: the updater takes the request (it does not while a check runs).
        public mutating func checkAskedFor(canCheck: Bool) { if canCheck { keepsTheApp = true } }
        public mutating func updateIsShown() { keepsTheApp = true }
        public mutating func isOver() { keepsTheApp = false }
    }

    /// What the setting "Confirm before closing a running session" is after the question was
    /// answered. "Do not ask again" counts only together with going ahead (Close, Quit): it
    /// then switches the setting off, where Settings can switch it on again. Ticked and then
    /// cancelled, it changes nothing.
    public static func confirmCloseSetting(after answer: (goAhead: Bool, doNotAskAgain: Bool), current: Bool) -> Bool {
        answer.goAhead && answer.doNotAskAgain ? false : current
    }

    public static let closeTitle = "Close this DuckDB session?"
    public static let closeText = "The running DuckDB will be ended."

    /// Several windows are closed in one go: tabs are windows, and the red button of a
    /// window with tabs, "Close Other Tabs" and "Close All" close several at once. The
    /// person is asked once, for all of them.
    public static func closeTitle(runningSessions: Int) -> String {
        runningSessions == 1 ? closeTitle : "Close \(runningSessions) DuckDB sessions?"
    }
    public static func closeText(runningSessions: Int) -> String {
        runningSessions == 1 ? closeText : "The \(runningSessions) running DuckDB sessions will be ended."
    }

    public static let quitTitle = "Quit \(AppIdentity.name)?"
    public static func quitText(runningSessions: Int) -> String {
        runningSessions == 1 ? "1 session is still running. It will be ended." : "\(runningSessions) sessions are still running. They will be ended."
    }
    public static let doNotAskAgain = "Do not ask again"
}

/// Windows whose closing is asked for at the same moment, to be answered together: one
/// question for a window with several tabs, not one per tab in a row.
public struct CloseRequests<Window: AnyObject> {
    private var windows: [Window] = []

    public init() {}

    /// Notes that `window` is to be closed. True for the first of a batch: the caller then
    /// sees to it that `take` is called when the batch is complete (at the end of this turn
    /// of the run loop: AppKit asks all tabs of a window one after the other, in one go).
    public mutating func add(_ window: Window) -> Bool {
        if windows.contains(where: { $0 === window }) { return false }
        windows.append(window)
        return windows.count == 1
    }

    /// The batch, in the order asked; the next request begins a new one.
    public mutating func take() -> [Window] {
        defer { windows = [] }
        return windows
    }
}

/// What a press of a window's close button means. The button's action is where a click on
/// the red button, Cmd-W and File > Close all end (AppKit's `performClose` presses the
/// button). A click on the button itself closes the window, which with tabs is every tab of
/// it; everything else closes the one tab in front. Whoever acts on `everyTab` asks each tab
/// directly and must not go through `performClose`, which would press the button again.
public enum CloseButton {
    public enum Meaning: Equatable, Sendable {
        case thisWindow
        case everyTab
    }

    public static func meaning(tabs: Int, isClickOnTheButton: Bool) -> Meaning {
        tabs > 1 && isClickOnTheButton ? .everyTab : .thisWindow
    }
}
