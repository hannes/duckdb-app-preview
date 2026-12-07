// What a program in one of the app's windows may do to the Mac by printing escape sequences.
// What it prints is not only what the person at the window typed: a query result, the
// content of a file, the text of an error can carry such sequences too.
import Foundation

public enum TerminalPolicy {
    /// A program asks to put text on the clipboard (OSC 52). No: a result or a file could
    /// replace what the person has copied with something else, a command that runs when it
    /// is pasted into a shell, say. (Reading the clipboard that way is not possible at all:
    /// the terminal emulation does not answer it.) Copying is done with the mouse and Cmd-C.
    public static let programsMayWriteTheClipboard = false
}
