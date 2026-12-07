// What the editor needs to know about the structure of a statement, behind one protocol, so
// that where the knowledge comes from can change in one place.
//
// Today there is one source: `TokenStatementStructure`, which reads DuckDB's tokens and
// decides by the words around a word. It works on text that does not parse, which is what a
// statement is while it is typed. Two better sources are on their way from the engine and
// will stand behind the same protocol: DuckDB's parse tree with source ranges, for
// statements that parse, and the cursor context of its autocomplete grammar, for those that
// do not yet. Where they answer, they are right by definition; the token rules stay as the
// fallback, and are written to say "not sure" (and then nothing is changed) rather than guess.
import Foundation
import DuckDBEngine

public protocol StatementStructure: AnyObject {
    /// For every token of `text` (as `SQLSyntax.tokens(in:)` returns them, in that order):
    /// whether it is a word of SQL's grammar in the place where it stands, as opposed to a
    /// name that happens to be spelt like a keyword (`name`, `year`, `first`, `filter` are
    /// keywords to the tokenizer and perfectly good column names), or a function. Only such
    /// words are written in the keywords' case: the case of a name is the case of the column
    /// in the result. When in doubt: false.
    func grammarWords(in text: String, tokens: [Token]) -> [Bool]
}

public final class TokenStatementStructure: StatementStructure {
    public init() {}

    /// Words that are grammar wherever they stand outside the exceptions below (behind a
    /// dot, behind AS): no column is called `select`.
    static let always: Set<String> = [
        "select", "from", "where", "group", "by", "having", "qualify", "window", "order", "limit", "offset", "union", "intersect", "except", "all",
        "distinct", "as", "on", "using", "join", "lateral", "and", "or", "not", "in", "is", "null", "like", "ilike", "between", "exists", "case", "when",
        "then", "else", "end", "with", "recursive", "materialized", "insert", "into", "values", "update", "set", "delete", "returning", "create",
        "drop", "alter", "primary", "foreign", "references", "unique", "constraint", "asc", "desc", "nulls", "over", "partition", "unbounded",
        "preceding", "following", "pivot", "unpivot", "describe", "summarize", "explain", "analyze", "copy", "attach", "detach", "use", "install",
        "load", "begin", "commit", "rollback", "transaction", "true", "false", "cast", "try_cast", "conflict", "collate", "similar", "temporary", "temp",
    ]
    /// The words of a JOIN: grammar only as part of one (`left` is also a function).
    static let joinWords: Set<String> = ["natural", "left", "right", "full", "inner", "outer", "cross", "semi", "anti", "asof", "positional"]
    /// Kinds of things that CREATE, DROP and ALTER name: grammar only behind those words.
    static let objectWords: Set<String> = ["table", "view", "index", "column", "schema", "database", "sequence", "function", "macro", "secret", "type"]
    static let beforeObject: Set<String> = ["create", "drop", "alter", "replace", "temp", "temporary", "add", "rename", "recursive", "materialized", "unique", "persistent"]
    /// What may follow AS and still be grammar (everything else behind AS is a name).
    static let afterAs: Set<String> = ["select", "from", "with", "values", "materialized", "not", "table", "describe", "summarize", "pivot", "unpivot"]
    /// Type names that are written like keywords behind `::` and in CAST(x AS ...).
    static let types: Set<String> = [
        "integer", "int", "bigint", "smallint", "tinyint", "hugeint", "uinteger", "ubigint", "usmallint", "utinyint", "double", "float", "real", "decimal",
        "numeric", "varchar", "text", "string", "boolean", "bool", "date", "time", "timestamp", "timestamptz", "interval", "blob", "uuid", "json", "bit",
    ]

    public func grammarWords(in text: String, tokens: [Token]) -> [Bool] {
        let whole = text as NSString
        // The words and signs, comments aside: what stands before and behind a word.
        var indexes: [Int] = []
        var lexemes: [String] = []
        for (index, token) in tokens.enumerated() where token.kind != .comment {
            indexes.append(index)
            lexemes.append(whole.substring(with: NSRange(token.range)).lowercased())
        }
        var result = [Bool](repeating: false, count: tokens.count)
        var statementStart = 0
        var castDepth: [Int] = []                 // the depths of parentheses that belong to CAST( ... )
        var depth = 0
        for position in indexes.indices {
            let token = tokens[indexes[position]]
            let word = lexemes[position]
            func at(_ offset: Int) -> String { position + offset >= 0 && position + offset < lexemes.count ? lexemes[position + offset] : "" }
            func isWord(_ offset: Int) -> Bool {
                let other = position + offset
                guard other >= 0, other < indexes.count else { return false }
                return tokens[indexes[other]].kind == .keyword || tokens[indexes[other]].kind == .identifier
            }
            if token.kind == .terminator { statementStart = position + 1; depth = 0; castDepth = []; continue }
            if token.kind == .operator {
                for character in word {
                    if character == "(" {
                        depth += 1
                        if ["cast", "try_cast"].contains(at(-1)) { castDepth.append(depth) }
                    } else if character == ")" {
                        if castDepth.last == depth { castDepth.removeLast() }
                        depth = max(0, depth - 1)
                    }
                }
                continue
            }
            guard token.kind == .keyword || token.kind == .identifier else { continue }
            let previous = at(-1), next = at(1)
            // A type where a type stands.
            if TokenStatementStructure.types.contains(word) {
                if previous.hasSuffix("::") || (previous == "as" && castDepth.last == depth) { result[indexes[position]] = true }
                continue
            }
            guard token.kind == .keyword else { continue }
            // A name: behind a dot, before a dot, behind AS.
            if previous.hasSuffix(".") || next.hasPrefix(".") { continue }
            if previous == "as", !TokenStatementStructure.afterAs.contains(word) { continue }
            var isGrammar = false
            if TokenStatementStructure.always.contains(word) {
                isGrammar = true
            } else if TokenStatementStructure.joinWords.contains(word) {
                // LEFT [OUTER] JOIN: join words up to JOIN.
                var ahead = 1
                while TokenStatementStructure.joinWords.contains(at(ahead)) { ahead += 1 }
                isGrammar = at(ahead) == "join"
            } else if TokenStatementStructure.objectWords.contains(word) {
                isGrammar = TokenStatementStructure.beforeObject.contains(previous) || (previous == "or" && at(-2) == "create")
                    || (word == "table" && (previous == "into" || position == statementStart))
            } else {
                switch word {
                case "first", "last": isGrammar = previous == "nulls"
                case "filter": isGrammar = next.hasPrefix("(") && at(2) == "where"
                case "rows", "range", "groups": isGrammar = next == "between" || next == "unbounded" || at(2) == "preceding" || at(2) == "following"
                case "row": isGrammar = previous == "current"
                case "current": isGrammar = next == "row"
                case "replace": isGrammar = (previous == "or" && at(-2) == "create") || (next.hasPrefix("(") && (previous.hasSuffix("*") || previous.hasSuffix(")")))
                case "exclude": isGrammar = next.hasPrefix("(") && (previous.hasSuffix("*") || previous.hasSuffix(")"))
                case "if": isGrammar = next == "not" || next == "exists"
                case "key": isGrammar = previous == "primary" || previous == "foreign"
                case "nothing": isGrammar = previous == "do"
                case "do": isGrammar = previous == "conflict"
                case "sample": isGrammar = previous == "using"
                case "any", "some": isGrammar = next.hasPrefix("(")
                case "to": isGrammar = ["copy", "export", "alter", "grant"].contains(lexemes[min(statementStart, lexemes.count - 1)])
                case "add": isGrammar = lexemes[min(statementStart, lexemes.count - 1)] == "alter"
                case "interval": isGrammar = !next.hasPrefix("(") && !isWord(-1)
                case "name": isGrammar = previous == "by" && ["union", "all", "insert", "into"].contains(at(-2)) || (previous == "into" && at(-2) != "insert")
                default: isGrammar = false
                }
            }
            result[indexes[position]] = isGrammar
        }
        return result
    }
}

/// A statement as it is compared: its tokens with one space between them, comments left out,
/// and the words of the grammar in lower case. Two texts with the same canonical form are the
/// same statement: formatting one (white space, the case of keywords) does not make it
/// another, so it is not previewed again, not marked as edited, and what was run stays run.
public final class SQLCanon: @unchecked Sendable {
    private let syntax: SQLSyntax
    private let structure: StatementStructure
    private let lock = NSLock()
    private var cache: [String: String] = [:]

    public init(syntax: SQLSyntax, structure: StatementStructure = TokenStatementStructure()) {
        self.syntax = syntax
        self.structure = structure
    }

    public func key(_ sql: String) -> String {
        lock.lock(); defer { lock.unlock() }
        if let known = cache[sql] { return known }
        let text = sql as NSString
        let tokens = syntax.tokens(in: sql)
        let grammar = structure.grammarWords(in: sql, tokens: tokens)
        var parts: [String] = []
        parts.reserveCapacity(tokens.count)
        for (index, token) in tokens.enumerated() where token.kind != .comment {
            let lexeme = text.substring(with: NSRange(token.range))
            parts.append(grammar[index] ? lexeme.lowercased() : lexeme)
        }
        let key = parts.joined(separator: " ")
        // (Every keystroke in a statement is a new text; the old ones are let go in bulk.)
        if cache.count >= 256 { cache = [:] }
        cache[sql] = key
        return key
    }
}
