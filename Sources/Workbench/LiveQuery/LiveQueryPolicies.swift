// Two small decisions of live querying that are kept apart from its state machine, so that
// they can be changed (and tested) without touching it: when an error is shown, and which
// piece of the text is previewed.
import Foundation
import DuckDBEngine

/// When the error of a live preview is shown.
///
/// Somebody who is in the middle of typing a statement does not need to be told that it is
/// not finished: `SELECT * FROM` is wrong for a moment in every query ever written. So an
/// error that only says "this stops too early", or that sits on the very word that is being
/// typed, waits for a longer pause; until then the last good result stays as it is. Every
/// other error (a misspelt keyword three lines up, a table that does not exist) is shown as
/// soon as the engine reports it. Errors of an explicit run never pass through here: they are
/// shown at once.
public struct ErrorDisplayPolicy: Sendable, Equatable {
    public enum Timing: Sendable, Equatable {
        case immediately
        /// When this many seconds have passed since the last change of the text or cursor.
        case afterPause(TimeInterval)
    }

    /// Seconds without typing after which an unfinished statement is called wrong.
    public var pause: TimeInterval

    public init(pause: TimeInterval = 0.8) {
        self.pause = pause
    }

    public static let standard = ErrorDisplayPolicy()
    /// Every error at once (tests of other things, and whoever prefers it).
    public static let immediate = ErrorDisplayPolicy(pause: 0)

    /// - Parameters:
    ///   - error: as the engine reported it, its range inside `statement`.
    ///   - cursor: the cursor as an offset into `statement`, when it is in or right behind it.
    public func timing(for error: SQLError, in statement: String, cursor: Int?, syntax: SQLSyntax) -> Timing {
        guard pause > 0 else { return .immediately }
        return isUnfinished(error, in: statement, cursor: cursor, syntax: syntax) ? .afterPause(pause) : .immediately
    }

    /// Whether the error is one that typing on would plausibly cure.
    public func isUnfinished(_ error: SQLError, in statement: String, cursor: Int?, syntax: SQLSyntax) -> Bool {
        // The mistake is the word under the cursor: it is still being written.
        if let cursor, let range = error.range, range.upperBound == cursor, !range.isEmpty { return true }
        guard error.kind == .syntax else { return false }
        let message = error.message.lowercased()
        // 'abc   "abc   /* abc
        if message.contains("unterminated") || message.contains("end of input") || message.contains("end of file") { return true }
        let tokens = syntax.tokens(in: statement).filter { $0.kind != .comment }
        // One word is no statement yet ("SELECT clause without selection list").
        if tokens.count <= 1 { return true }
        // DuckDB names the token it stopped at: `syntax error at or near "FROM"`. When that is
        // the last token of the statement, what is missing is what comes after it.
        guard let last = tokens.last, let open = message.range(of: "at or near \"") else { return false }
        let rest = message[open.upperBound...]
        guard let close = rest.lastIndex(of: "\"") else { return false }
        let near = String(rest[..<close])
        let lexeme = (statement as NSString).substring(with: NSRange(last.range)).lowercased()
        if let range = error.range, range.upperBound < last.range.lowerBound { return false }       // DuckDB says where, and it is earlier
        return near == lexeme
    }
}

/// Which piece of the text live querying previews for a cursor. The controller asks; it does
/// not know how the answer is found: the whole statement under the cursor
/// (`StatementUnderCursor`), or a part of it that was chosen (`PreviewTargeting`).
@MainActor public protocol PreviewTargetStrategy: AnyObject {
    /// What to preview for this selection; `nil` when there is nothing to preview.
    func request(for selection: NSRange, in snapshot: SyntaxSnapshot) -> PreviewRequest?
}

/// The statement the cursor is in or directly behind (`SyntaxSnapshot.statement(at:)`); with
/// a selection, the statement its start is in.
@MainActor public final class StatementUnderCursor: PreviewTargetStrategy {
    public init() {}
    public func request(for selection: NSRange, in snapshot: SyntaxSnapshot) -> PreviewRequest? {
        snapshot.statement(at: selection.location).map { PreviewRequest(statement: $0) }
    }
}
