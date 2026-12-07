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
}
