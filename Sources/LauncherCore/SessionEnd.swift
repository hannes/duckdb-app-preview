// What happens to a window when the program in it has ended.
import Darwin
import Foundation

public enum SessionEnd {
    public enum Action: Equatable, Sendable {
        /// The program ended because the person at the window ended it (`.quit`, Ctrl-D): the
        /// window goes with it.
        case closeWindow
        /// Something went wrong: the window stays, with this line under the program's last
        /// output, so that what happened can be read.
        case keepWindow(message: String)
    }

    /// - Parameter afterInput: something was typed (or pasted) into the window before the
    ///   program ended.
    ///
    /// Exit status 0 closes the window. So does any other exit status once something was
    /// typed: DuckDB's shell exits with status 1 from `.quit` or Ctrl-D whenever a statement
    /// of the session failed (a typing mistake is enough), and a window that stayed behind
    /// for that would be a nuisance. The window stays when the program exits with an error
    /// before anything was typed (it could not start properly), and whenever it is ended by a
    /// signal (a crash, the system out of memory, `kill`).
    public static func action(for ending: PtyProcess.Ending, afterInput: Bool, programName: String = "duckdb") -> Action {
        switch ending {
        case .exited(0):
            return .closeWindow
        case .exited(let status):
            return afterInput ? .closeWindow : .keepWindow(message: "\(programName) ended with exit status \(status).")
        case .signaled(let signal):
            let name = signalName(signal).map { " (\($0))" } ?? ""
            return .keepWindow(message: "\(programName) was ended by signal \(signal)\(name).")
        }
    }

    /// Whether a key pressed in the window is "something typed" in the sense of `action`:
    /// something that went to DuckDB and may be why it later exits with an error status. A
    /// key pressed with Command is not: those are the app's menu commands (Cmd-C, Cmd-plus,
    /// Cmd-comma, Cmd-N) and never reach DuckDB. (Cmd-V does paste into it; a paste is noted
    /// where it happens, whichever way it was chosen.) Without this, a DuckDB that could not
    /// start properly and ended with an error status took its window, and what it said,
    /// with it if a menu command had been used first.
    public static func keyCountsAsInput(withCommand: Bool) -> Bool {
        !withCommand
    }

    public static func signalName(_ signal: Int32) -> String? {
        guard signal > 0, signal < NSIG, let name = sys_signame_string(signal) else { return nil }
        return "SIG" + name.uppercased()
    }

    private static func sys_signame_string(_ signal: Int32) -> String? {
        withUnsafePointer(to: sys_signame) { tuple in
            tuple.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: Int(NSIG)) { names in
                names[Int(signal)].map { String(cString: $0) }
            }
        }
    }

    /// The lines shown in a window whose program could not be started at all.
    public static func startFailureMessage(executable: String, reason: String) -> String {
        "DuckDB could not be started.\n\(reason)\n\(executable)"
    }

    public static let howToClose = "Close this window with ⌘W."

    /// What the window's terminal is given when the program has ended and the window stays:
    /// the message and how to close, in bold under what the program printed last, and the
    /// cursor hidden.
    ///
    /// Before it, what a program may have set and can no longer take back (it was killed in
    /// its pager, or crashed in an editor) is taken back for it, so that the window is one
    /// in which what was printed can be read, scrolled to, selected and copied: the screen
    /// with the scrollback again (`alternateScreen`: the terminal is on the other one), the
    /// mouse the window's (reported clicks select nothing), the whole screen scrolling, the
    /// ordinary characters, wrapping, nothing held back.
    public static func shown(message: String, alternateScreen: Bool = false) -> String {
        let escape = "\u{1b}"
        var back = "\(escape)[?2026l"                                          // an update held back
        if alternateScreen { back += "\(escape)[?1049l" }                       // the cursor is then where it was before the pager
        back += ["1000", "1002", "1003", "1005", "1006", "1015", "2004", "1", "69", "5"].map { "\(escape)[?\($0)l" }.joined()
        back += "\(escape)[s\(escape)[r\(escape)[u\(escape)[?6l"                // the scrolling part, without moving the cursor
        back += "\(escape)[4l\(escape)[?7h\(escape)(B\(escape))B\u{0f}\(escape)>"   // insert mode, wrapping, line-drawing characters, the keypad
        let lines = (message + "\n" + howToClose).replacingOccurrences(of: "\n", with: "\r\n")
        return back + "\(escape)[0m\r\n\(escape)[1m" + lines + "\(escape)[0m\r\n\(escape)[?25l"
    }
}
