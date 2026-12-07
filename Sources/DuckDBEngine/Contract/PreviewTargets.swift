// The parts of a statement that can be previewed on their own: CTEs, subqueries, the branches
// of a UNION. Found from the tokens alone, so that it is cheap enough for every change of the
// text and works on text that does not parse yet.
import Foundation

/// A part of a statement whose rows can be shown by themselves.
///
/// All ranges are UTF-16 ranges in the statement text that was passed to
/// `SQLSyntax.previewTargets(in:)` (pass one statement, e.g. `StatementSpan.text`, and add the
/// span's offset for positions in the editor).
public struct PreviewTarget: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// The statement as a whole. Always the first target of a statement that is a query.
        case statement
        /// A common table expression: `name AS (...)` in a WITH clause.
        case cte(name: String)
        /// A query in parentheses: a derived table in FROM, a subquery in an expression.
        case subquery
        /// One side of UNION, INTERSECT or EXCEPT.
        case setOperand
        /// One item of a select list, with its alias when it has one (`count(*) AS n`: "n").
        /// `range` is the expression without the alias; `parent` the query whose list it is
        /// in. These come after all other targets in the list, in the order of the text, so
        /// the ids of the others are what they were. `*`, `t.*` and `* EXCLUDE (...)` are not
        /// targets: they are the query.
        case expression(alias: String?)
    }
    /// The position of the target in the list `previewTargets` returned (stable for one text).
    public var id: Int
    public var kind: Kind
    /// The text whose rows are previewed: the body of a CTE and a subquery without their
    /// parentheses, a branch of a set operation, the whole statement.
    public var range: UTF16Range
    /// For a CTE: its name where it is defined. Make this the thing to click.
    public var nameRange: UTF16Range?
    /// For a CTE: every place where it is used as a table (clicking one previews the CTE too).
    public var references: [UTF16Range]
    /// The `id` of the closest target whose `range` contains this one; `nil` for the statement.
    public var parent: Int?
    /// 0 for the statement, 1 for what is directly in it, and so on.
    public var depth: Int
    /// A CTE of a WITH RECURSIVE clause that refers to itself: it is previewed as a whole.
    public var isRecursive: Bool

    public init(id: Int, kind: Kind, range: UTF16Range, nameRange: UTF16Range? = nil, references: [UTF16Range] = [], parent: Int? = nil, depth: Int = 0, isRecursive: Bool = false) {
        self.id = id
        self.kind = kind
        self.range = range
        self.nameRange = nameRange
        self.references = references
        self.parent = parent
        self.depth = depth
        self.isRecursive = isRecursive
    }
}

/// A statement that produces the rows of a `PreviewTarget`, with where its pieces came from.
public struct PreviewSQL: Sendable, Equatable {
    /// A piece of `sql` that was copied from the original statement.
    public struct Piece: Sendable, Equatable {
        /// Where the piece is in `sql`.
        public var derived: UTF16Range
        /// Where it starts in the original statement (it has the same length there).
        public var originalStart: Int
    }
    /// A complete statement: for a CTE the WITH clause with it and every CTE that is in scope
    /// before it, then `FROM <name>`; for a subquery or a branch its text, inside
    /// `WITH ... FROM (...)` when CTEs are in scope.
    ///
    /// For an expression: `SELECT <the expression> AS <its alias>` with its query's FROM and
    /// WHERE (and HAVING, QUALIFY and WINDOW when it has them), so that the rows are the
    /// query's rows with that one column. When the query groups, its grouping keys stand
    /// before the expression and the statement says GROUP BY ALL: an aggregate then shows per
    /// group, as in the query, and a key shows once per group. (The keys are the expressions
    /// of GROUP BY; for `GROUP BY 1, 2` the items at those places; for GROUP BY ALL the other
    /// items that call nothing.) The query's ORDER BY and LIMIT are left out: they may name
    /// columns that are not there any more, and a preview has its own limit.
    public var sql: String
    public var pieces: [Piece]

    public init(sql: String, pieces: [Piece]) {
        self.sql = sql
        self.pieces = pieces
    }

    /// The range of the original statement that a range of `sql` came from; `nil` when it lies
    /// in text the engine added, or across two pieces.
    public func originalRange(of range: UTF16Range) -> UTF16Range? {
        for piece in pieces where piece.derived.lowerBound <= range.lowerBound && range.upperBound <= piece.derived.upperBound {
            let start = piece.originalStart + (range.lowerBound - piece.derived.lowerBound)
            return start..<(start + range.count)
        }
        return nil
    }
}

public extension SQLError {
    /// The `subtype` of the error that `Session.preview(_:target:policy:)` returns for a part
    /// that cannot run alone because it uses columns of the query around it (a correlated
    /// subquery, a lateral join). Say "depends on the outer query"; it is not a mistake.
    static let dependsOnOuterQuery = "DEPENDS_ON_OUTER_QUERY"
}

public extension SQLSyntax {
    /// The parts of one statement that can be previewed on their own, outermost first, in the
    /// order they start in the text. Empty for a statement that is not a query (as far as its
    /// first word tells). Never fails: text that does not parse still has the targets whose
    /// parentheses are closed. Fast enough for every change of the text after the debounce
    /// (measured for a statement of 2.7 KB with 121 targets: 0.2 ms in a release build, 3 ms in a debug build).
    ///
    /// Where the statement parses, DuckDB's own parse (`tree(of:)`) decides what the tokens
    /// alone cannot: whether a parenthesis that begins with FROM is a query, whether a name is
    /// a table (and so a use of a CTE) or a column, and that an ORDER BY or LIMIT behind the
    /// last branch of a UNION belongs to the union, not to the branch.
    func previewTargets(in statement: String) -> [PreviewTarget] {
        PreviewTargetFinder(statement: statement, tokens: tokens(in: statement), hints: tree(of: statement).map(PreviewTargetFinder.Hints.init)).targets
    }

    /// The statement that produces the rows of `target`, a target that
    /// `previewTargets(in: statement)` returned for this very text. `nil` when the target does
    /// not belong to the text. Whether the part can run alone (it cannot when it uses columns
    /// of the query around it) only the database can tell: see `Session.preview(_:target:policy:)`.
    func previewSQL(for target: PreviewTarget, in statement: String) -> PreviewSQL? {
        PreviewTargetFinder(statement: statement, tokens: tokens(in: statement), hints: tree(of: statement).map(PreviewTargetFinder.Hints.init)).sql(for: target)
    }
}

/// Finds the targets from the tokens of a statement.
struct PreviewTargetFinder {
    private struct Lexeme {
        let kind: TokenKind
        let range: UTF16Range
        let text: String            // as written
        let upper: String
        var match: Int?             // for a parenthesis: the index of its partner
        var isWord: Bool { kind == .keyword || kind == .identifier }
    }
    private struct Definition {
        var name: String                // as written (with its quotes)
        var key: String                 // for comparing: unquoted, lower case unless quoted
        var nameToken: Int
        var open: Int, close: Int       // the parentheses of the body
        var scopeEnd: Int               // index of the last token of the query the WITH belongs to
        var listStart: Int              // the WITH token
        var recursiveClause: Bool
        var target: Int = -1
    }

    /// What DuckDB's parse of the statement says, where there is one.
    struct Hints {
        /// Where the parentheses of subqueries open.
        var subqueryStarts: Set<Int> = []
        /// Where names stand that are tables.
        var tableStarts: Set<Int> = []
        init(_ tree: SyntaxTree) {
            for node in tree.root.all {
                guard node.isRangeExact, let range = node.range else { continue }
                if node.kind == "SUBQUERY" { subqueryStarts.insert(range.lowerBound) }
                if node.kind == "BASE_TABLE" { tableStarts.insert(range.lowerBound) }
            }
        }
    }
    /// Where a select-list item is, for the statement that shows it alone.
    private struct Item {
        var query: (first: Int, last: Int)      // the tokens of the query whose list it is in
        var expression: (first: Int, last: Int)
        var alias: String?
        var number: Int                         // its place in the list, from 1
        var callsSomething: Bool
    }
    /// The clauses of a query at its own level: the index of each one's first token, in the order of the text.
    private struct Layout { var clauses: [(word: String, start: Int)] = []; var end = 0; var listStart = 0; var listEnd = 0 }
    private var items: [Int: Item] = [:]            // by target id
    private let hints: Hints?
    private let text: NSString
    private var lexemes: [Lexeme] = []
    private var definitions: [Definition] = []
    private(set) var targets: [PreviewTarget] = []

    private static let queryStarts: Set<String> = ["SELECT", "FROM", "WITH", "VALUES", "TABLE", "DESCRIBE", "SHOW", "SUMMARIZE", "PIVOT", "UNPIVOT"]
    private static let setOperators: Set<String> = ["UNION", "INTERSECT", "EXCEPT"]

    init(statement: String, tokens: [Token], hints: Hints? = nil) {
        self.hints = hints
        text = statement as NSString
        for token in tokens where token.kind != .comment && token.kind != .terminator {
            let lexeme = text.substring(with: NSRange(token.range))
            // The tokenizer gives runs of punctuation as one operator: parentheses and commas are looked at one by one.
            if token.kind == .operator, lexeme.utf16.count > 1, lexeme.contains(where: { "(),[]{}".contains($0) }) {
                var offset = token.range.lowerBound
                for character in lexeme {
                    let length = String(character).utf16.count
                    lexemes.append(Lexeme(kind: .operator, range: offset..<(offset + length), text: String(character), upper: String(character)))
                    offset += length
                }
            } else {
                lexemes.append(Lexeme(kind: token.kind, range: token.range, text: lexeme, upper: lexeme.uppercased()))
            }
        }
        var stack: [Int] = []
        for index in lexemes.indices {
            if lexemes[index].text == "(" { stack.append(index) } else if lexemes[index].text == ")", let open = stack.popLast() {
                lexemes[open].match = index
                lexemes[index].match = open
            }
        }
        guard let first = lexemes.first, PreviewTargetFinder.queryStarts.contains(first.upper) || first.text == "(" else { return }
        build()
        addExpressions()
    }

    private static func key(_ name: String) -> String {
        name.hasPrefix("\"") ? name.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).replacingOccurrences(of: "\"\"", with: "\"") : name.lowercased()
    }

    /// The index of the last token of the query that starts at `start`: before the closing
    /// parenthesis that encloses it, or the last token of the statement.
    private func queryEnd(from start: Int) -> Int {
        var depth = 0
        var index = start
        while index < lexemes.count {
            if lexemes[index].text == "(" {
                guard let close = lexemes[index].match else { return lexemes.count - 1 }     // not closed: to the end
                index = close
            } else if lexemes[index].text == ")" {
                if depth == 0 { return index - 1 }
                depth -= 1
            }
            index += 1
        }
        return lexemes.count - 1
    }

    private mutating func build() {
        struct Raw { var kind: PreviewTarget.Kind; var first: Int; var last: Int; var definition: Int? }
        var raw: [Raw] = [Raw(kind: .statement, first: 0, last: lexemes.count - 1, definition: nil)]

        // WITH clauses and their definitions.
        for index in lexemes.indices where lexemes[index].upper == "WITH" && lexemes[index].kind == .keyword {
            // A WITH that starts a query: at the start, or right after an opening parenthesis.
            guard index == 0 || lexemes[index - 1].text == "(" else { continue }
            var cursor = index + 1
            var recursive = false
            if cursor < lexemes.count, lexemes[cursor].upper == "RECURSIVE" { recursive = true; cursor += 1 }
            let scopeEnd = queryEnd(from: index)
            while cursor < lexemes.count, lexemes[cursor].isWord {
                let nameToken = cursor
                cursor += 1
                // A list of column names, and USING KEY (...) of a recursive CTE.
                while cursor < lexemes.count, lexemes[cursor].upper != "AS" {
                    if lexemes[cursor].text == "(", let close = lexemes[cursor].match { cursor = close + 1 } else if ["USING", "KEY"].contains(lexemes[cursor].upper) { cursor += 1 } else { break }
                }
                guard cursor < lexemes.count, lexemes[cursor].upper == "AS" else { break }
                cursor += 1
                while cursor < lexemes.count, ["NOT", "MATERIALIZED"].contains(lexemes[cursor].upper) { cursor += 1 }
                guard cursor < lexemes.count, lexemes[cursor].text == "(", let close = lexemes[cursor].match, close > cursor + 1 else { break }
                definitions.append(Definition(name: lexemes[nameToken].text, key: PreviewTargetFinder.key(lexemes[nameToken].text), nameToken: nameToken,
                                              open: cursor, close: close, scopeEnd: scopeEnd, listStart: index, recursiveClause: recursive))
                raw.append(Raw(kind: .cte(name: lexemes[nameToken].text), first: cursor + 1, last: close - 1, definition: definitions.count - 1))
                cursor = close + 1
                guard cursor < lexemes.count, lexemes[cursor].text == "," else { break }
                cursor += 1
            }
        }
        let bodies = Set(definitions.map(\.open))

        // Queries in parentheses that are not the body of a CTE.
        for index in lexemes.indices where lexemes[index].text == "(" && !bodies.contains(index) {
            guard let close = lexemes[index].match, close > index + 1, PreviewTargetFinder.queryStarts.contains(lexemes[index + 1].upper),
                  lexemes[index + 1].kind == .keyword else { continue }
            // "(FROM" also opens the arguments of trim(FROM x) and the like: there a plain name stands
            // before the parenthesis, where a subquery has a keyword, an operator or nothing.
            if lexemes[index + 1].upper == "FROM", let hints {
                // DuckDB knows.
                if !hints.subqueryStarts.contains(lexemes[index].range.lowerBound) { continue }
            } else if lexemes[index + 1].upper == "FROM", index > 0, lexemes[index - 1].isWord,
               !["FROM", "JOIN", "IN", "EXISTS", "ANY", "ALL", "SOME", "AS", "ON", "AND", "OR", "NOT", "SELECT", "WHERE", "UNION", "EXCEPT", "INTERSECT", "LATERAL", "THEN", "ELSE", "WHEN"].contains(lexemes[index - 1].upper) { continue }
            raw.append(Raw(kind: .subquery, first: index + 1, last: close - 1, definition: nil))
        }

        // The branches of set operations, in every query found so far.
        for query in raw {
            var first = query.first
            // Behind the query's own WITH clause.
            if lexemes[first].upper == "WITH", let last = definitions.last(where: { $0.listStart == first }) { first = last.close + 1 }
            var starts = [first]
            var index = first
            while index <= query.last {
                if lexemes[index].text == "(", let close = lexemes[index].match { index = close + 1; continue }
                if lexemes[index].kind == .keyword, PreviewTargetFinder.setOperators.contains(lexemes[index].upper) {
                    var next = index + 1
                    while next <= query.last, ["ALL", "DISTINCT", "BY", "NAME"].contains(lexemes[next].upper) { next += 1 }
                    starts.append(next)
                    raw.append(Raw(kind: .setOperand, first: starts[starts.count - 2], last: index - 1, definition: nil))
                    index = next
                    continue
                }
                index += 1
            }
            if starts.count > 1, let last = starts.last, last <= query.last {
                var end = query.last
                if hints != nil {
                    // What stands behind the last branch at its own level orders and limits the whole operation.
                    var cursor = last
                    while cursor <= query.last {
                        if lexemes[cursor].text == "(", let close = lexemes[cursor].match { cursor = close + 1; continue }
                        if lexemes[cursor].kind == .keyword, ["ORDER", "LIMIT", "OFFSET", "FETCH"].contains(lexemes[cursor].upper), cursor > last { end = cursor - 1; break }
                        cursor += 1
                    }
                }
                raw.append(Raw(kind: .setOperand, first: last, last: end, definition: nil))
            }
        }

        // In the order they start; an outer one before what it contains.
        let valid = raw.filter { $0.first <= $0.last && $0.last < lexemes.count }
        let ordered = valid.sorted { a, b in
            a.first != b.first ? a.first < b.first : (a.last != b.last ? a.last > b.last : PreviewTargetFinder.rank(a.kind) < PreviewTargetFinder.rank(b.kind))
        }
        var spans: [(Int, Int)] = []
        for (id, item) in ordered.enumerated() {
            let range = lexemes[item.first].range.lowerBound..<lexemes[item.last].range.upperBound
            var parent: Int?
            for candidate in stride(from: id - 1, through: 0, by: -1) where spans[candidate].0 <= item.first && item.last <= spans[candidate].1 {
                parent = candidate
                break
            }
            var target = PreviewTarget(id: id, kind: item.kind, range: range, parent: parent, depth: parent.map { targets[$0].depth + 1 } ?? 0)
            if let definition = item.definition {
                definitions[definition].target = id
                target.nameRange = lexemes[definitions[definition].nameToken].range
            }
            targets.append(target)
            spans.append((item.first, item.last))
        }

        // Where each CTE is used: a word that is its name, where a table can stand, and that
        // belongs to the innermost definition of that name in whose scope it is.
        for index in lexemes.indices where lexemes[index].isWord {
            if let hints {
                // A table, by DuckDB's parse: not a column that happens to have the name.
                guard hints.tableStarts.contains(lexemes[index].range.lowerBound) else { continue }
            } else {
                guard index > 0, ["FROM", "JOIN", ","].contains(lexemes[index - 1].upper) else { continue }
            }
            if index + 1 < lexemes.count, lexemes[index + 1].text == "(" || lexemes[index + 1].text == "." { continue }
            let key = PreviewTargetFinder.key(lexemes[index].text)
            var best: Int?
            for (number, definition) in definitions.enumerated() where definition.key == key && definition.target >= 0 {
                let inBody = index > definition.open && index < definition.close
                // Visible behind its definition up to the end of its query, and inside its own body when recursive.
                guard (index > definition.close && index <= definition.scopeEnd) || (inBody && definition.recursiveClause) else { continue }
                if let current = best, definitions[current].listStart >= definition.listStart { continue }
                best = number
            }
            guard let best else { continue }
            if index > definitions[best].open && index < definitions[best].close { targets[definitions[best].target].isRecursive = true } else {
                targets[definitions[best].target].references.append(lexemes[index].range)
            }
        }
    }

    private static func rank(_ kind: PreviewTarget.Kind) -> Int {
        switch kind {
        case .statement: return 0
        case .cte: return 1
        case .subquery: return 2
        case .setOperand: return 3
        case .expression: return 4
        }
    }

    // MARK: the items of select lists

    private static let clauseWords: Set<String> = ["SELECT", "FROM", "WHERE", "GROUP", "HAVING", "QUALIFY", "WINDOW", "ORDER", "LIMIT", "OFFSET", "FETCH"]

    /// The index behind what an opening parenthesis, bracket or brace encloses; `nil` when it is not closed.
    private func skip(_ index: Int) -> Int? {
        if lexemes[index].text == "(" { return lexemes[index].match.map { $0 + 1 } }
        guard let close = ["[": "]", "{": "}"][lexemes[index].text] else { return index + 1 }
        var depth = 0
        var cursor = index
        while cursor < lexemes.count {
            if lexemes[cursor].text == lexemes[index].text { depth += 1 } else if lexemes[cursor].text == close { depth -= 1; if depth == 0 { return cursor + 1 } }
            cursor += 1
        }
        return nil
    }

    /// The clauses of the query in tokens `first...last`, at its own level; `nil` when it is a
    /// set operation (its branches are queries of their own) or has no select list.
    private func layout(first: Int, last: Int) -> Layout? {
        var start = first
        if lexemes[start].upper == "WITH", let definition = definitions.last(where: { $0.listStart == start }) { start = definition.close + 1 }
        var layout = Layout()
        layout.end = last
        var index = start
        while index <= last {
            let lexeme = lexemes[index]
            if "([{".contains(lexeme.text), lexeme.text.count == 1 {
                guard let next = skip(index) else { return nil }
                index = next
                continue
            }
            if lexeme.kind == .keyword {
                if PreviewTargetFinder.setOperators.contains(lexeme.upper) { return nil }
                // The first of each; a clause word behind a dot or as an alias is a name.
                if PreviewTargetFinder.clauseWords.contains(lexeme.upper), !layout.clauses.contains(where: { $0.word == lexeme.upper }),
                   index == start || (lexemes[index - 1].text != "." && lexemes[index - 1].upper != "AS") {
                    layout.clauses.append((lexeme.upper, index))
                }
            }
            index += 1
        }
        guard let select = layout.clauses.firstIndex(where: { $0.word == "SELECT" }) else { return nil }
        layout.listStart = layout.clauses[select].start + 1
        layout.listEnd = select + 1 < layout.clauses.count ? layout.clauses[select + 1].start - 1 : last
        // SELECT DISTINCT [ON (...)], SELECT ALL
        while layout.listStart <= layout.listEnd, ["DISTINCT", "ALL"].contains(lexemes[layout.listStart].upper) {
            layout.listStart += 1
            if layout.listStart <= layout.listEnd, lexemes[layout.listStart].upper == "ON", layout.listStart + 1 <= layout.listEnd, lexemes[layout.listStart + 1].text == "(",
               let close = lexemes[layout.listStart + 1].match { layout.listStart = close + 1 }
        }
        return layout
    }
    /// The tokens of one clause of a layout: from its word to before the next clause.
    private func clause(_ word: String, in layout: Layout) -> (first: Int, last: Int)? {
        guard let position = layout.clauses.firstIndex(where: { $0.word == word }) else { return nil }
        let end = position + 1 < layout.clauses.count ? layout.clauses[position + 1].start - 1 : layout.end
        return layout.clauses[position].start <= end ? (layout.clauses[position].start, end) : nil
    }

    /// The items of a select list: split at the commas of its own level.
    private func listItems(_ layout: Layout) -> [(first: Int, last: Int)] {
        var out: [(Int, Int)] = []
        var first = layout.listStart
        var index = first
        while index <= layout.listEnd {
            if "([{".contains(lexemes[index].text), lexemes[index].text.count == 1 {
                guard let next = skip(index) else { return [] }
                index = next
                continue
            }
            if lexemes[index].text == "," {
                if first < index { out.append((first, index - 1)) }
                first = index + 1
            }
            index += 1
        }
        if first <= layout.listEnd { out.append((first, layout.listEnd)) }
        return out
    }

    private mutating func addExpressions() {
        // Every query there is a target for, by its tokens.
        var queries: [(target: Int, first: Int, last: Int)] = []
        for target in targets {
            guard let first = lexemes.firstIndex(where: { $0.range.lowerBound == target.range.lowerBound }),
                  let last = lexemes.lastIndex(where: { $0.range.upperBound == target.range.upperBound }), first <= last else { continue }
            queries.append((target.id, first, last))
        }
        var found: [(target: PreviewTarget, item: Item)] = []
        var seen: Set<Int> = []
        for query in queries {
            guard let layout = layout(first: query.first, last: query.last), !seen.contains(layout.listStart) else { continue }
            seen.insert(layout.listStart)           // (a statement and its only branch are the same list)
            for (number, item) in listItems(layout).enumerated() {
                var last = item.last
                var alias: String?
                // expr AS alias; expr alias
                if last - 1 > item.first, lexemes[last - 1].upper == "AS", lexemes[last - 1].kind == .keyword, lexemes[last].isWord {
                    alias = lexemes[last].text
                    last -= 2
                } else if last > item.first, lexemes[last - 1].text != ".",
                          lexemes[last].kind == .identifier || (lexemes[last].kind == .keyword && !["END", "NULL", "TRUE", "FALSE", "ASC", "DESC"].contains(lexemes[last].upper)),
                          // (INTERVAL 1 DAY: the unit is not a name.)
                          !(item.first..<last).contains(where: { lexemes[$0].upper == "INTERVAL" && lexemes[$0].kind == .keyword }),
                          lexemes[last - 1].kind == .identifier || lexemes[last - 1].kind == .number || lexemes[last - 1].kind == .string || [")", "]", "}"].contains(lexemes[last - 1].text)
                            || (lexemes[last - 1].kind == .keyword && ["END", "NULL", "TRUE", "FALSE"].contains(lexemes[last - 1].upper)) {
                    alias = lexemes[last].text
                    last -= 1
                }
                // The star in its forms is the query itself.
                if lexemes[item.first].text.hasPrefix("*") || (last == item.first + 2 && lexemes[item.first + 1].text == "." && lexemes[last].text.hasPrefix("*")) { continue }
                if (item.first...last).contains(where: { lexemes[$0].text == "*" && $0 > item.first && lexemes[$0 - 1].text == "." && $0 == last }) { continue }
                let calls = (item.first..<last).contains { lexemes[$0].isWord && lexemes[$0 + 1].text == "(" }
                let range = lexemes[item.first].range.lowerBound..<lexemes[last].range.upperBound
                let unquoted = alias.map { PreviewTargetFinder.key($0) == $0.lowercased() && !$0.hasPrefix("\"") ? $0 : PreviewTargetFinder.key($0) }
                let target = PreviewTarget(id: 0, kind: .expression(alias: unquoted), range: range, parent: query.target, depth: targets[query.target].depth + 1)
                found.append((target, Item(query: (query.first, query.last), expression: (item.first, last), alias: alias, number: number + 1, callsSomething: calls)))
            }
        }
        for (target, item) in found.sorted(by: { $0.target.range.lowerBound < $1.target.range.lowerBound }) {
            var target = target
            target.id = targets.count
            items[target.id] = item
            targets.append(target)
        }
    }

    // MARK: the statement for a target

    func sql(for target: PreviewTarget) -> PreviewSQL? {
        guard targets.indices.contains(target.id), targets[target.id] == target else { return nil }
        var sql = ""
        var pieces: [PreviewSQL.Piece] = []
        func add(_ glue: String) { sql += glue }
        func copy(_ range: UTF16Range) {
            let start = (sql as NSString).length
            sql += text.substring(with: NSRange(range))
            pieces.append(PreviewSQL.Piece(derived: start..<(start + range.count), originalStart: range.lowerBound))
        }
        if target.kind == .statement {
            copy(target.range)
            return PreviewSQL(sql: sql, pieces: pieces)
        }
        func span(_ tokens: (first: Int, last: Int)) -> UTF16Range { lexemes[tokens.first].range.lowerBound..<lexemes[tokens.last].range.upperBound }
        // The CTEs that are in scope at the target: defined before it in a WITH clause of a
        // query around it; for a CTE, also itself. An inner name hides an outer one.
        let own = definitions.firstIndex { $0.target == target.id }
        let position = target.range.lowerBound
        var visible: [Int] = []
        for (number, definition) in definitions.enumerated() {
            if number == own { visible.append(number); continue }
            let defined = lexemes[definition.close].range.upperBound
            let scope = lexemes[definition.scopeEnd].range.upperBound
            // Defined before the target begins, the target lies in its scope, and the target is not inside its body.
            guard defined <= position, target.range.upperBound <= scope else { continue }
            if let own, definitions[own].listStart == definition.listStart, number > own { continue }
            visible.append(number)
        }
        var kept: [Int] = []
        for number in visible.reversed() where !kept.contains(where: { definitions[$0].key == definitions[number].key }) { kept.insert(number, at: 0) }
        if !kept.isEmpty {
            add(kept.contains { definitions[$0].recursiveClause } ? "WITH RECURSIVE " : "WITH ")
            for (index, number) in kept.enumerated() {
                if index > 0 { add(",\n") }
                let definition = definitions[number]
                copy(lexemes[definition.nameToken].range.lowerBound..<lexemes[definition.close].range.upperBound)
            }
            add("\n")
        }
        if let item = items[target.id] {
            guard let layout = layout(first: item.query.first, last: item.query.last) else { return nil }
            add("SELECT ")
            // The grouping keys first, when the query groups.
            let grouped = clause("GROUP", in: layout)
            if let grouped {
                let list = listItems(layout)
                var keys: [(first: Int, last: Int)] = []
                var first = grouped.first + 1
                if first <= grouped.last, lexemes[first].upper == "BY" { first += 1 }
                if first <= grouped.last, lexemes[first].upper == "ALL" {
                    // GROUP BY ALL: the other items that call nothing.
                    for (number, other) in list.enumerated() where number + 1 != item.number {
                        let calls = (other.first..<other.last).contains { lexemes[$0].isWord && lexemes[$0 + 1].text == "(" }
                        if !calls, !lexemes[other.first].text.hasPrefix("*") { keys.append(other) }
                    }
                } else if first <= grouped.last {
                    var keyLayout = Layout()
                    keyLayout.listStart = first
                    keyLayout.listEnd = grouped.last
                    for key in listItems(keyLayout) {
                        // GROUP BY 2: the item at that place.
                        if key.first == key.last, lexemes[key.first].kind == .number, let place = Int(lexemes[key.first].text), list.indices.contains(place - 1) {
                            if place != item.number { keys.append(list[place - 1]) }
                        } else {
                            keys.append(key)
                        }
                    }
                }
                let own = text.substring(with: NSRange(target.range))
                for key in keys where text.substring(with: NSRange(span(key))) != own {
                    copy(span(key))
                    add(", ")
                }
            }
            copy(target.range)
            if let alias = item.alias { add(" AS " + alias) }
            for word in ["FROM", "WHERE"] {
                if let part = clause(word, in: layout) { add("\n"); copy(span(part)) }
            }
            if grouped != nil { add("\nGROUP BY ALL") }
            // (In the order they were written in.)
            for entry in layout.clauses where ["HAVING", "QUALIFY", "WINDOW"].contains(entry.word) {
                if let part = clause(entry.word, in: layout) { add("\n"); copy(span(part)) }
            }
        } else if let own {
            add("FROM ")
            copy(lexemes[definitions[own].nameToken].range)
        } else if kept.isEmpty {
            copy(target.range)
        } else {
            add("FROM (\n")
            copy(target.range)
            add("\n)")
        }
        return PreviewSQL(sql: sql, pieces: pieces)
    }
}
