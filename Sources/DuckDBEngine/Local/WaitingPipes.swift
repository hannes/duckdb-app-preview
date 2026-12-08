// A statement that waits for a named pipe, and how it is let go.
//
// DuckDB opens what it is told to read. Opening a named pipe waits until somebody opens it for writing, inside
// open(2), where DuckDB's interrupt is not looked at: the statement could not be cancelled, the session was busy
// for good, and closing its window or quitting waited behind it. (A pattern does not get there: DuckDB's listing
// of a folder leaves out what is no file.)
//
// So when a statement is interrupted, the pipes it names are opened for writing for a moment, without waiting and
// without writing anything: the open inside DuckDB returns, finds the end of the file or the interrupt, and the
// statement ends as an interrupted one. Repeated while the statement is still there (DuckDB may open the file
// more than once), for a few seconds at most.
import Foundation

enum WaitingPipes {
    /// The named pipes among the paths written out in `sql` (whole paths, paths from the home folder, and
    /// paths from the folder the process is in).
    static func named(in sql: String, syntax: SQLSyntax) -> [String] {
        let text = sql as NSString
        var found: [String] = []
        for token in syntax.tokens(in: sql) where token.kind == .string || token.kind == .identifier {
            guard let inner = PreviewPolicy.quotedText(text.substring(with: NSRange(token.range))), !inner.isEmpty, inner.utf8.count < 1024 else { continue }
            let path = inner.hasPrefix("~/") ? NSHomeDirectory() + inner.dropFirst() : inner
            var info = stat()
            guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFIFO, !found.contains(path) else { continue }
            found.append(path)
        }
        return found
    }

    /// Lets go of whoever waits to read `pipes`: a writer that comes and leaves at once. Nothing happens to a pipe
    /// nobody waits for (the open fails), and nothing is written.
    static func release(_ pipes: [String]) {
        for pipe in pipes {
            let writer = open(pipe, O_WRONLY | O_NONBLOCK)
            if writer >= 0 { close(writer) }
        }
    }

    private static let queue = DispatchQueue(label: "org.duckdb.app.waiting-pipes", qos: .userInitiated)

    /// As long as `stillRunning` says so, for at most `seconds`.
    static func release(_ pipes: [String], for seconds: TimeInterval = 5, while stillRunning: @escaping @Sendable () -> Bool) {
        guard !pipes.isEmpty else { return }
        let end = Date().addingTimeInterval(seconds)
        queue.async {
            while stillRunning(), Date() < end {
                release(pipes)
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
    }
}
