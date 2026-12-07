// Which statements ⌘↩ and ⇧⌘↩ mean, for the toolbar and the menu (the editor asks the same
// of its own keys).
import DuckDBEngine
import Foundation

public enum RunRequest {
    /// `.all`: every statement of the text. `.statementOrSelection`: every statement the
    /// selection touches, whole, if there is a selection; else the statement the cursor is in
    /// or behind. Ranges are in the whole text.
    public static func statements(in text: String, selection: NSRange, scope: RunScope, syntax: SQLSyntax) -> [StatementSpan] {
        switch scope {
        case .all:
            return syntax.statements(in: text)
        case .statementOrSelection:
            let length = (text as NSString).length
            guard selection.length > 0, selection.location >= 0, selection.location + selection.length <= length else {
                return syntax.statement(at: min(max(0, selection.location), length), in: text).map { [$0] } ?? []
            }
            let end = selection.location + selection.length
            return syntax.statements(in: text).filter { $0.range.lowerBound < end && $0.range.upperBound > selection.location }
        }
    }
}
