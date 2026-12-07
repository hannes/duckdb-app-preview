// Format SQL: what the editor asks of a formatter. The formatter is DuckDB's own
// (`EngineFormatter` puts it to work, for the command and while typing); nothing here lays
// out SQL itself.
import Foundation
import DuckDBEngine

public struct SQLFormatOptions: Sendable, Equatable {
    public enum KeywordCase: String, Sendable, CaseIterable {
        case upper, lower
        /// Every keyword as it was typed.
        case keep
    }
    public var keywordCase: KeywordCase
    /// Spaces per level.
    public var indent: Int

    public init(keywordCase: KeywordCase = .upper, indent: Int = EditorCommands.indentWidth) {
        self.keywordCase = keywordCase
        self.indent = max(1, min(indent, 16))
    }

    public static let standard = SQLFormatOptions()

    /// The same for the engine.
    public var engine: FormatOptions {
        FormatOptions(keywordCase: keywordCase == .upper ? .upper : keywordCase == .lower ? .lower : .preserve, indentSize: indent)
    }
}

public struct SQLFormatResult: Sendable, Equatable {
    public var text: String
    /// Statements that were left as they are because they do not parse (or could not be
    /// formatted safely).
    public var untouched: Int
    public var statements: Int
}

/// Something that formats SQL.
public protocol SQLFormatting: AnyObject {
    /// `sql` may hold several statements, comments between them included.
    func format(_ sql: String, options: SQLFormatOptions) -> SQLFormatResult
}
