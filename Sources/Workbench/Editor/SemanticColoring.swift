// Names that look like keywords: `year`, `key`, `first` are keywords to the tokenizer and
// columns to DuckDB's grammar where they stand as columns. They are coloured as what they are.
import Foundation
import DuckDBEngine

public enum SemanticColoring {
    /// Words that are never anything but grammar: a statement with no keyword outside these
    /// needs no second look (and most statements are like that).
    private static let certain = TokenStatementStructure.always

    /// The keywords of `statement` (ranges inside it) that can be names, each with whether
    /// DuckDB takes it for one where it stands: a column, a table, a schema, a database.
    /// (Not a name: when the engine does not say, and for words it has no role for.)
    public static func doubtfulKeywords(in statement: String, tokens: [Token], syntax: any SQLSyntax) -> [(range: UTF16Range, isName: Bool)] {
        let text = statement as NSString
        let doubtful = tokens.filter { $0.kind == .keyword && !certain.contains(text.substring(with: NSRange($0.range)).lowercased()) }
        guard !doubtful.isEmpty else { return [] }
        var roles: [Int: SemanticToken.Role] = [:]
        for token in syntax.semanticTokens(in: statement) { roles[token.range.lowerBound] = token.role }
        return doubtful.map { token in
            switch roles[token.range.lowerBound] {
            case .column?, .table?, .schema?, .catalog?: return (token.range, true)
            default: return (token.range, false)
            }
        }
    }
}
