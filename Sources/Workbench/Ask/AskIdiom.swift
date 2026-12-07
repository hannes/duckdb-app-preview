// A statement the MODEL wrote is shown, run and kept in DuckDB's FROM-first form when it began with a bare
// `SELECT * FROM`: `SELECT * FROM t WHERE x LIMIT 5` becomes `FROM t WHERE x LIMIT 5`. The star is optional in
// DuckDB, and a model writes it all the same, whatever it is told. One case only, and only when it is certainly
// the same statement:
//
// - by DuckDB's tokens (never by a pattern over the text: strings, quoted names, comments and parentheses are
//   the tokenizer's to tell apart): the first SELECT outside all parentheses, then `*`, then FROM, with nothing
//   between them; before it nothing, or DESCRIBE, SUMMARIZE, a WITH clause, CREATE TABLE/VIEW ... AS;
// - by DuckDB's parser: the query as written and the query without `SELECT *` have the same parse tree, one
//   SELECT (no set operation) whose list is one star, and the whole statement is of the same kind as before.
//
// Everything else is left exactly as it was written. What a person typed never comes here: the SQL editor does
// not call this (WorkbenchTests, theEditorNeverRewritesWhatWasTyped).
//
// A second case, in the same places and under the same rule: the names of FUNCTIONS that the model wrote in
// capitals are in lower case, as DuckDB's documentation writes them: `COUNT(*)` becomes `count(*)`, `AVG(x)`
// `avg(x)`, `DATE_TRUNC('month', d)` `date_trunc('month', d)`. A model copies its own earlier statements, and it
// reads them the way they ran (`ToolResult.ranArguments`).
//
// - by DuckDB's tokens: a word all in capitals (A-Z, digits, _), not quoted, with `(` directly behind it, that
//   DuckDB's grammar takes for the name of a function or a table function (`semanticTokens`). So a string, a
//   comment, a quoted name and everything that only looks like a call are never touched: CAST( and TRY_CAST(
//   (written in capitals in DuckDB's documentation too), types (DECIMAL(10,2), VARCHAR(20)), IN (, VALUES (,
//   EXISTS (, OVER (, AS (, USING (, FILTER (, ON (, WITHIN GROUP (, and the constructs with a syntax of their own
//   that are keywords to the grammar (COALESCE, NULLIF, EXTRACT, SUBSTRING, POSITION, TRIM, OVERLAY, ROW,
//   COLUMNS, GROUPING, INTERVAL). Count( and a name with a space before its parenthesis stay as well, and so
//   does a statement with a comment in it or before it (the grammar names no function behind a comment; a
//   comment after the statement is fine);
// - by DuckDB's parser: the statement parses before and after, is of the same kind, and its query (the whole
//   statement, or what follows CREATE ... AS, DESCRIBE, SUMMARIZE, INSERT INTO ...) has the same parse tree. The
//   parser itself puts a function's name in lower case, so the trees are equal as they are; a statement whose
//   query has no tree (COPY (...) TO, PIVOT, column defaults) is left as written.
//
// It is the same statement to DuckDB: function names are case-insensitive (the documentation, "Keywords and
// Identifiers": "SQL keywords and function names are case-insensitive in DuckDB"), also for a macro that was
// created under a quoted name with capitals (the catalog finds "MyFunc" as myfunc and refuses a second myfunc),
// and a column without an alias is named after the parsed expression, not after the text: COUNT(*) and count(*)
// are both "count_star()", AVG(x) and avg(x) both "avg(x)" (WorkbenchTests, bothSpellingsGiveTheSameColumnsAndRows).
// GROUP BY is never touched: GROUP BY ALL is not the same statement.
import DuckDBEngine
import Foundation

public extension AskSQL {
    /// The statement in its FROM-first form when it is a bare `SELECT * FROM ...`, and with its function names in
    /// lower case when they were written in capitals (see above); else as written.
    static func idiomatic(_ sql: String, syntax: SQLSyntax?) -> String {
        guard let syntax else { return sql }
        let short = fromFirst(sql, syntax: syntax) ?? sql
        return lowerCaseFunctions(short, syntax: syntax) ?? short
    }

    /// Words the grammar could take for a function and that stay in capitals whatever it says.
    private static let keptInCapitals: Set<String> = ["CAST", "TRY_CAST"]

    /// The statement with the function names that were written in capitals in lower case. `nil`: left alone.
    static func lowerCaseFunctions(_ sql: String, syntax: SQLSyntax) -> String? {
        let spans = syntax.statements(in: sql)
        guard spans.count == 1, let span = spans.first, syntax.syntaxError(in: sql) == nil else { return nil }
        let text = sql as NSString
        let tokens = syntax.tokens(in: sql).filter { $0.range.lowerBound >= span.range.lowerBound && $0.range.upperBound <= span.range.upperBound }
        // (Behind a comment the grammar names nothing: such a statement would be lowered in part.)
        guard !tokens.contains(where: { $0.kind == .comment }) else { return nil }
        // What DuckDB's grammar takes for the name of a function, by its place in the text.
        var functions: [Int: Int] = [:]
        for token in syntax.semanticTokens(in: sql) where token.role == .function || token.role == .tableFunction { functions[token.range.lowerBound] = token.range.upperBound }
        guard !functions.isEmpty else { return nil }
        var names: [UTF16Range] = []
        // Where the statement's query begins when it is not the whole statement: the first SELECT, FROM or WITH outside all parentheses.
        var depth = 0
        var query: Int?
        for (index, token) in tokens.enumerated() {
            let word = text.substring(with: NSRange(token.range))
            switch token.kind {
            case .string, .comment, .number, .terminator: continue
            case .operator:
                for character in word {
                    if "([{".contains(character) { depth += 1 } else if ")]}".contains(character) { depth -= 1 }
                }
                guard depth >= 0 else { return nil }
            case .keyword, .identifier:
                if depth == 0, query == nil, ["select", "from", "with"].contains(word.lowercased()) { query = token.range.lowerBound }
                guard functions[token.range.lowerBound] == token.range.upperBound, isInCapitals(word), !keptInCapitals.contains(word), index + 1 < tokens.count else { continue }
                let next = tokens[index + 1]
                guard next.kind == .operator, next.range.lowerBound == token.range.upperBound, text.substring(with: NSRange(next.range)).hasPrefix("(") else { continue }
                names.append(token.range)
            }
        }
        guard depth == 0, let first = names.first else { return nil }
        var rewritten = sql
        for range in names.reversed() {
            rewritten = (rewritten as NSString).replacingCharacters(in: NSRange(range), with: text.substring(with: NSRange(range)).lowercased())
        }
        // DuckDB's parser has the last word: it parses as before, is the same kind of statement, and its query has the same tree.
        let kind = syntax.kind(of: span.text)
        let after = syntax.statements(in: rewritten)
        guard kind != .invalid, after.count == 1, after[0].range == span.range, syntax.syntaxError(in: rewritten) == nil, syntax.kind(of: after[0].text) == kind else { return nil }
        let changed = rewritten as NSString
        for start in [span.range.lowerBound, query ?? span.range.lowerBound] where start <= first.lowerBound {
            let part = NSRange(location: start, length: span.range.upperBound - start)
            guard let written = syntax.tree(of: text.substring(with: part)) else { continue }
            guard let lowered = syntax.tree(of: changed.substring(with: part)), shape(written.root) == shape(lowered.root) else { return nil }
            return rewritten
        }
        return nil
    }

    /// COUNT, DATE_TRUNC, LIST_VALUE, ST_X2: capitals, digits and underscores only, and a letter among them.
    private static func isInCapitals(_ word: String) -> Bool {
        var letters = false
        for scalar in word.unicodeScalars {
            switch scalar {
            case "A"..."Z": letters = true
            case "0"..."9", "_": continue
            default: return false
            }
        }
        return letters
    }

    /// A block of code in an answer's prose, as it is drawn: a fenced block (of SQL, or without a language) that is one
    /// bare `SELECT * FROM ...` statement and nothing else is drawn FROM-first, by the same rule as what the model runs.
    /// Only for drawing: the answer keeps what the model wrote. Code in a line of text never comes here, a block in
    /// another language is left alone, and so is everything that does not begin with SELECT (a WITH, a CREATE, two statements).
    static func idiomaticBlock(_ code: String, language: String?, syntax: SQLSyntax?) -> String {
        guard let syntax, language == nil || ["sql", "duckdb"].contains(language?.lowercased() ?? ""),
              code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("select"),
              let rewritten = fromFirst(code, syntax: syntax) else { return code }
        return rewritten
    }

    /// `nil`: the statement is left alone.
    static func fromFirst(_ sql: String, syntax: SQLSyntax) -> String? {
        let spans = syntax.statements(in: sql)
        // (The whole text has to parse, with what stands around the statement: a comment that is never closed does not.)
        guard spans.count == 1, let span = spans.first, syntax.syntaxError(in: sql) == nil else { return nil }
        let text = sql as NSString
        let tokens = syntax.tokens(in: sql).filter { $0.range.lowerBound >= span.range.lowerBound && $0.range.upperBound <= span.range.upperBound }
        // The first SELECT outside all parentheses; a second one, a set operation or INTO there: left alone.
        var depth = 0
        var select: Int?
        var words: [String] = []
        for (index, token) in tokens.enumerated() {
            let word = text.substring(with: NSRange(token.range))
            words.append(word)
            switch token.kind {
            case .string, .comment, .number, .terminator: continue
            case .operator:
                for character in word {
                    if "([{".contains(character) { depth += 1 } else if ")]}".contains(character) { depth -= 1 }
                }
                guard depth >= 0 else { return nil }
            case .keyword, .identifier:
                guard depth == 0 else { continue }
                let low = word.lowercased()
                if low == "select" {
                    guard select == nil else { return nil }
                    select = index
                } else if ["union", "intersect", "except", "into"].contains(low) {
                    return nil
                }
            }
        }
        guard depth == 0, let select, select + 2 < tokens.count else { return nil }
        // `*` and FROM directly after it: no DISTINCT, no other column, no EXCLUDE, REPLACE, RENAME or LIKE, no comment between.
        let star = tokens[select + 1], from = tokens[select + 2]
        guard star.kind == .operator, words[select + 1] == "*", from.kind == .keyword || from.kind == .identifier, words[select + 2].lowercased() == "from" else { return nil }
        let before = tokens.indices.prefix(select).filter { tokens[$0].kind != .comment }.map { words[$0].uppercased() }
        guard isKnownPrefix(before) else { return nil }

        let start = tokens[select].range.lowerBound, rest = from.range.lowerBound, end = span.range.upperBound
        let rewritten = text.substring(to: start) + text.substring(from: rest)
        // DuckDB's parser has the last word: the same tree with and without `SELECT *`, and the same kind of statement.
        guard let written = syntax.tree(of: text.substring(with: NSRange(location: start, length: end - start))),
              let short = syntax.tree(of: text.substring(with: NSRange(location: rest, length: end - rest))),
              written.root.isSelect, written.root.selectItems.count == 1, written.root.selectItems[0].kind == "STAR",
              shape(written.root) == shape(short.root) else { return nil }
        let kind = syntax.kind(of: span.text)
        let after = syntax.statements(in: rewritten)
        guard kind != .invalid, after.count == 1, syntax.kind(of: after[0].text) == kind else { return nil }
        return rewritten
    }

    /// What may stand before the SELECT: nothing; DESCRIBE or SUMMARIZE; a WITH clause (it ends with the parenthesis of
    /// its last entry); CREATE [OR REPLACE] [TEMP] TABLE or VIEW [IF NOT EXISTS] name AS. (EXPLAIN, INSERT INTO ... and
    /// everything else: left alone.)
    private static func isKnownPrefix(_ words: [String]) -> Bool {
        if words.isEmpty || words == ["DESCRIBE"] || words == ["SUMMARIZE"] { return true }
        if words[0] == "WITH" { return words.count > 2 && words[words.count - 1].hasSuffix(")") }
        guard words[0] == "CREATE", words.last == "AS" else { return false }
        var rest = words.dropFirst().dropLast()
        if rest.starts(with: ["OR", "REPLACE"]) { rest = rest.dropFirst(2) }
        if let first = rest.first, ["TEMP", "TEMPORARY"].contains(first) { rest = rest.dropFirst() }
        guard let what = rest.first, what == "TABLE" || what == "VIEW" else { return false }
        rest = rest.dropFirst()
        if rest.starts(with: ["IF", "NOT", "EXISTS"]) { rest = rest.dropFirst(3) }
        // name, schema.name or database.schema.name
        let name = Array(rest)
        guard [1, 3, 5].contains(name.count) else { return false }
        return name.indices.allSatisfy { index in
            index % 2 == 1 ? name[index] == "." : !name[index].contains(where: { "().,;".contains($0) }) && name[index] != "AS"
        }
    }

    /// A parse tree without its places in the text: what each node is, its values, and its children by their part.
    private static func shape(_ node: SyntaxNode) -> String {
        let attributes = node.attributes.sorted { $0.key < $1.key }.map { $0.key + "=" + $0.value }.joined(separator: "\u{1}")
        var parts: [String: [String]] = [:]
        for child in node.children { parts[child.role, default: []].append(shape(child)) }
        let children = parts.sorted { $0.key < $1.key }.map { $0.key + ":[" + $0.value.joined(separator: ",") + "]" }.joined(separator: ";")
        return "(" + node.kind + "|" + (node.expressionClass ?? "") + "|" + attributes + "|" + children + ")"
    }
}
