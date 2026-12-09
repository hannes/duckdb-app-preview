// DuckDB's own formatter (`duckdb_format_sql`) as the editor's formatter: for the Format SQL
// command, and around the cursor while typing.
//
// The layout is DuckDB's and nothing here second-guesses it. What is added is only what
// a person typing needs and a formatter of whole texts does not know about:
//
//   1. White space in front of the cursor stays as typed (DuckDB drops trailing white
//      space, also the space or the Return that was just typed, and also inside a string
//      or a comment that is not closed yet).
//   2. The word the cursor is in or directly behind keeps its spelling (`or` on the way to
//      `orders` is a keyword for a moment; DuckDB would make it `OR`).
//   3. A word that DuckDB's grammar does not take for a keyword keeps its spelling
//      (`key`, `first` as columns; `replace(` as a function).
//   4. The result must have the same tokens as what went in, or nothing is changed; and
//      a number with a word typed onto it stays in one piece (`0x1F` comes back from
//      DuckDB as `0 x1F`: its tokenizer takes it for two tokens).
//   5. Statements with constructs DuckDB lays out badly are left as typed: see `Guard`.
//      Each guard names the misbehaviour, so that it can go when DuckDB is fixed.
//      Comments are not among them: the statement is laid out without its comments, and
//      they are put back where they stood.
//   7. ORDER, GROUP and PARTITION take their line when they are typed, not when BY follows.
//   6. The cursor is put back by token: in the same token at the same distance from its
//      start, or in the same gap between the same two tokens.
import Foundation
import DuckDBEngine

/// What the editor needs of the engine to format, as closures: the engine's calls are put
/// in by whoever makes the editor (see `EngineFormatter.init(syntax:)` once the contract
/// has them), and tests put in their own.
public final class EngineFormatter: @unchecked Sendable {
    /// One statement through `duckdb_format_sql`, whether it parses or not (DuckDB's
    /// formatter works on tokens and takes unfinished text). `nil` when there is no formatter.
    public let raw: @Sendable (_ statement: String, _ options: SQLFormatOptions) -> String?
    /// What DuckDB's grammar takes each token of this statement for (`semanticTokens`);
    /// `nil` when it cannot say, and then `structure` decides. A word is a keyword when its
    /// role is `keyword`; where DuckDB has no role for a word (`identifier`: text it cannot
    /// follow yet, and the PARTITION of PARTITION BY, which it gives no role), the token
    /// rules decide.
    public let roles: @Sendable (_ statement: String) -> [SemanticToken]?
    public let syntax: any SQLSyntax
    public let structure: any StatementStructure

    public init(syntax: any SQLSyntax, structure: (any StatementStructure)? = nil,
                raw: @escaping @Sendable (String, SQLFormatOptions) -> String?,
                roles: @escaping @Sendable (String) -> [SemanticToken]? = { _ in nil }) {
        self.syntax = syntax
        self.structure = structure ?? TokenStatementStructure()
        self.raw = raw
        self.roles = roles
    }

    /// With the engine's own calls: `format(_:options:allowUnparsed:)` for one statement, and
    /// the keywords among `semanticTokens`.
    public convenience init(syntax: any SQLSyntax) {
        self.init(syntax: syntax, raw: { statement, options in
            let outcome = syntax.format(statement, options: options.engine, allowUnparsed: true)
            return outcome.skipped.isEmpty ? outcome.text : nil
        }, roles: { statement in
            let roles = syntax.semanticTokens(in: statement)
            // (An engine that cannot say gives none: the token rules decide then.)
            return roles.isEmpty ? nil : roles
        })
    }

    /// Whether there is a formatter behind this (the mock engine has none: its `format`
    /// gives the text back).
    public private(set) lazy var isAvailable: Bool = {
        let probe = "select 1 from t"
        return raw(probe, .standard).map { $0 != probe } ?? false
    }()

    /// A statement kept formatted while it is typed, and where the cursor is afterwards.
    public struct Live: Equatable, Sendable {
        public var text: String
        public var caret: Int
    }

    /// Where an offset of `old` is in `new`, a text with the same tokens (what formatting
    /// made of it): in the same token at the same distance from its start, or, from white
    /// space, at the start of the token that follows.
    public func position(of offset: Int, in old: String, after new: String) -> Int {
        let before = syntax.tokens(in: old), after = syntax.tokens(in: new)
        let length = (new as NSString).length
        guard before.count == after.count else { return max(0, min(offset, length)) }
        for (index, token) in before.enumerated() {
            if token.range.lowerBound < offset, offset <= token.range.upperBound {
                return after[index].range.lowerBound + min(offset - token.range.lowerBound, after[index].range.count)
            }
            if token.range.lowerBound >= offset { return after[index].range.lowerBound }
        }
        return length
    }

    /// Why a statement is left as typed. Every case is a misbehaviour of DuckDB 2.0.1's
    /// formatter that would make the text worse; remove the case when it is fixed.
    /// (Comments, struct literals and the WINDOW clause are no cases: the statement is
    /// formatted without them and they are put back, see `reconciled`.)
    public enum Guard: String, Sendable, CaseIterable {
        /// `select a, from t` → a line of nothing but four spaces.
        case emptyListItem
    }

    /// The guards that apply to a statement, from its tokens.
    public func guards(for statement: String, tokens: [Token]? = nil) -> Set<Guard> {
        let text = statement as NSString
        let tokens = tokens ?? syntax.tokens(in: statement)
        var found: Set<Guard> = []
        var previous = ""
        for token in tokens where token.kind != .comment {
            let word = text.substring(with: NSRange(token.range))
            if token.kind == .keyword || token.kind == .identifier, previous == ",", ["from", "where", "group", "order", "having", "limit", "qualify"].contains(word.lowercased()) {
                found.insert(.emptyListItem)
            }
            previous = word
        }
        return found
    }

    // MARK: the command

    /// A whole statement as the command formats it: DuckDB's layout, names in their own
    /// spelling, comments where they stood. `nil` when it is left as it is (guards do not
    /// apply here: the command is asked for).
    public func format(_ statement: String, options: SQLFormatOptions) -> String? {
        reconciled(statement, caret: nil, options: options)?.text
    }

    // MARK: while typing

    /// The statement being typed, with the cursor at `caret` (UTF-16, into `statement`).
    /// `nil` when nothing is to change.
    public func formatLive(_ statement: String, caret: Int, options: SQLFormatOptions) -> Live? {
        let text = statement as NSString
        let tokens = syntax.tokens(in: statement)
        guard !tokens.isEmpty, guards(for: statement, tokens: tokens).isEmpty else { return nil }
        // A string without its end: DuckDB would drop the white space at its end.
        if let last = tokens.last, last.kind == .string, last.range.upperBound >= text.length, isOpen(text.substring(with: NSRange(last.range)), kind: last.kind) { return nil }
        guard let result = reconciled(statement, caret: caret, options: options, tokens: tokens) else { return nil }
        return result.text == statement && result.caret == caret ? nil : Live(text: result.text, caret: result.caret ?? caret)
    }

    private func isOpen(_ token: String, kind: TokenKind) -> Bool {
        if kind == .comment { return token.hasPrefix("/*") && !(token.count >= 4 && token.hasSuffix("*/")) }
        guard let quote = token.last, token.count >= 2 else { return true }
        return !(quote == "'" || quote == "\"" || token.hasSuffix("$$"))
    }

    private static let afterWindow: Set<String> = ["qualify", "order", "limit", "offset", "union", "intersect", "except", "fetch"]

    /// The struct literals (`{` to its `}`, or to the end of what is typed) and the WINDOW
    /// clause (from WINDOW to the clause behind it) of a statement. `nil` when a brace
    /// does not stand alone as a token: nothing is taken apart then.
    static func spans(_ code: [Token], in text: NSString) -> (literals: [UTF16Range], clauses: [UTF16Range])? {
        var literals: [UTF16Range] = [], clauses: [UTF16Range] = []
        var braces = 0, parentheses = 0
        var literalStart: Int?, clauseStart: Int?
        let end = code[code.count - 1].range.upperBound
        for (index, token) in code.enumerated() {
            let word = text.substring(with: NSRange(token.range))
            if token.kind == .operator {
                if word.contains("{") || word.contains("}") {
                    guard word == "{" || word == "}" else { return nil }
                    if word == "{" {
                        if braces == 0, clauseStart == nil { literalStart = token.range.lowerBound }
                        braces += 1
                    } else if braces > 0 {
                        braces -= 1
                        if braces == 0, let start = literalStart {
                            literals.append(start..<token.range.upperBound)
                            literalStart = nil
                        }
                    }
                }
                if braces == 0 { for character in word { if character == "(" { parentheses += 1 } else if character == ")" { parentheses = max(0, parentheses - 1) } } }
            } else if braces == 0, parentheses == 0 {
                if token.kind == .terminator, let start = clauseStart {
                    clauses.append(start..<code[index - 1].range.upperBound)
                    clauseStart = nil
                } else if token.kind == .keyword || token.kind == .identifier {
                    let lower = word.lowercased()
                    if let start = clauseStart, afterWindow.contains(lower) {
                        clauses.append(start..<code[index - 1].range.upperBound)
                        clauseStart = nil
                    } else if clauseStart == nil, lower == "window", index > 0, text.substring(with: NSRange(code[index - 1].range)) != "." {
                        // WINDOW name AS (...), as far as it is typed.
                        let name = index + 1 < code.count ? code[index + 1] : nil
                        let then = index + 2 < code.count ? text.substring(with: NSRange(code[index + 2].range)).lowercased() : "as"
                        if name.map({ $0.kind == .identifier || $0.kind == .keyword }) ?? true, then == "as" { clauseStart = token.range.lowerBound }
                    }
                }
            }
        }
        if let start = literalStart { literals.append(start..<end) }
        if let start = clauseStart { clauses.append(start..<end) }
        return (literals, clauses)
    }

    /// Words that DuckDB puts on a line of their own only when BY has followed them.
    private static let beforeBy: Set<String> = ["order", "group", "partition"]

    /// DuckDB's layout of the statement, with what is the typist's put back: spellings, the
    /// white space in front of the cursor, and the comments.
    ///
    /// The formatter is given the statement without its comments (it lays them out badly:
    /// a comma behind `/* x */` gets a line of its own, a comment on its own line is pulled
    /// up, what follows `-- x` loses its indentation). Each comment then goes back between
    /// the two tokens it stood between: on the same line when it was behind something, on a
    /// line of its own when it had one; what follows a `--` comment starts a new line.
    ///
    /// With a cursor, and the statement ending in ORDER, GROUP or PARTITION, the formatter
    /// is shown a BY behind it (and the BY is taken away again): it breaks the line for
    /// ORDER BY, not for ORDER, and the word would jump a line down a word too late.
    ///
    /// `nil` when the output does not have the tokens of the input.
    private func reconciled(_ statement: String, caret: Int?, options: SQLFormatOptions, tokens given: [Token]? = nil) -> (text: String, caret: Int?)? {
        let old = statement as NSString
        let all = given ?? syntax.tokens(in: statement)
        let code = all.filter { $0.kind != .comment }
        guard !code.isEmpty else { return nil }
        // What DuckDB is not shown: struct literals (one word stands in for each, and the
        // literal comes back as it was typed) and the WINDOW clause (taken out, and put
        // back on a line of its own), besides the comments.
        guard let spans = EngineFormatter.spans(code, in: old) else { return nil }
        func inside(_ range: UTF16Range, _ list: [UTF16Range]) -> Bool { list.contains { $0.lowerBound <= range.lowerBound && range.upperBound <= $0.upperBound } }
        var before: [Token] = []
        var isOpaque: [Bool] = []
        for token in code {
            if let literal = spans.literals.first(where: { $0.lowerBound <= token.range.lowerBound && token.range.upperBound <= $0.upperBound }) {
                if token.range.lowerBound == literal.lowerBound {
                    before.append(Token(kind: .string, range: literal))
                    isOpaque.append(true)
                }
            } else if !inside(token.range, spans.clauses) {
                before.append(token)
                isOpaque.append(false)
            }
        }
        guard !before.isEmpty else { return nil }
        // Hidden and woven back in: the comments that are not inside one of those, and the clauses.
        var hidden: [(range: UTF16Range, isClause: Bool)] = spans.clauses.map { ($0, true) }
        for token in all where token.kind == .comment && !inside(token.range, spans.literals) && !inside(token.range, spans.clauses) { hidden.append((token.range, false)) }
        hidden.sort { $0.range.lowerBound < $1.range.lowerBound }
        var stripped = statement
        if !hidden.isEmpty || !spans.literals.isEmpty {
            let mutable = NSMutableString(string: statement)
            let changes = hidden.map { ($0.range, " ") } + spans.literals.map { ($0, "zzliteral") }
            for (range, text) in changes.sorted(by: { $0.0.lowerBound > $1.0.lowerBound }) { mutable.replaceCharacters(in: NSRange(range), with: text) }
            stripped = mutable as String
        }
        func lexeme(_ index: Int) -> String { old.substring(with: NSRange(before[index].range)) }
        let lastIsWord = before[before.count - 1].kind == .keyword || before[before.count - 1].kind == .identifier
        let addsBy = caret != nil && hidden.last.map({ $0.range.upperBound <= before[before.count - 1].range.lowerBound }) ?? true && lastIsWord && caret! > before[before.count - 1].range.upperBound && EngineFormatter.beforeBy.contains(lexeme(before.count - 1).lowercased())
            && (before.count < 2 || lexeme(before.count - 2) != ".")
        guard let formatted = raw(addsBy ? stripped + " by" : stripped, options) else { return nil }
        let new = formatted as NSString
        var after = syntax.tokens(in: formatted)
        if addsBy {
            guard after.count == before.count + 1 else { return nil }
            after.removeLast()
        }
        guard after.count == before.count, !after.contains(where: { $0.kind == .comment }) else { return nil }
        // Which words are keywords, where DuckDB says so; else by the token rules.
        let plain = stripped == statement ? before : syntax.tokens(in: stripped)
        guard plain.count == before.count else { return nil }
        var grammar = structure.grammarWords(in: stripped, tokens: plain)
        if let roles = roles(stripped) {
            var known: [Int: SemanticToken.Role] = [:]
            for token in roles { known[token.range.lowerBound] = token.role }
            for (index, token) in plain.enumerated() {
                guard let role = known[token.range.lowerBound], role != .identifier else { continue }
                grammar[index] = role == .keyword
            }
        }
        for index in before.indices where isOpaque[index] { grammar[index] = false }
        // The token the cursor is in or directly behind, when it is a word.
        var caretToken: Int?
        if let caret, let index = before.lastIndex(where: { $0.range.lowerBound < caret }), before[index].range.upperBound >= caret,
           before[index].kind == .keyword || before[index].kind == .identifier {
            caretToken = index
        }
        var nextHidden = 0
        /// A hidden piece as it goes back into the text: a comment as it was, a clause with its first word in the case of keywords.
        func text(of piece: (range: UTF16Range, isClause: Bool)) -> String {
            let typed = old.substring(with: NSRange(piece.range)).trimmingCharacters(in: .newlines)
            guard piece.isClause, options.keywordCase != .keep else { return typed }
            // (The word ends where its letters end: at a space, a line break, a tab. What follows is a name and what the person wrote.)
            let word = typed.prefix { $0.isLetter }
            return (options.keywordCase == .upper ? word.uppercased() : word.lowercased()) + typed.dropFirst(word.count)
        }
        let step = String(repeating: " ", count: options.indent)
        var result = ""
        // (Its length in UTF-16 units, counted as it grows: asked of the string after every token it is the whole
        // string counted again as soon as one letter in it is not ASCII, and a long statement takes the square of its time.)
        var length = 0
        var position = 0                       // in `formatted`
        var newCaret: Int?
        for index in before.indices {
            let was = lexeme(index)
            let now = isOpaque[index] ? was : new.substring(with: NSRange(after[index].range))
            if was != now {
                let isWord = before[index].kind == .keyword || before[index].kind == .identifier
                guard isWord, was.caseInsensitiveCompare(now) == .orderedSame else { return nil }
            }
            // The white space before this token: DuckDB's, except where the cursor stands in
            // it (then what was typed in front of the cursor stays).
            var gap = new.substring(with: NSRange(location: position, length: after[index].range.lowerBound - position))
            let oldGapStart = index == 0 ? 0 : before[index - 1].range.upperBound
            let oldGapEnd = before[index].range.lowerBound
            var here: [(range: UTF16Range, isClause: Bool)] = []
            while nextHidden < hidden.count, hidden[nextHidden].range.upperBound <= oldGapEnd {
                here.append(hidden[nextHidden])
                nextHidden += 1
            }
            let caretIsHere = caret.map { $0 > oldGapStart && $0 <= oldGapEnd } ?? false
            if index == 0 {
                gap = old.substring(with: NSRange(location: 0, length: oldGapEnd))     // what stands before the statement stays
                if let caret, caret <= oldGapEnd { newCaret = caret }
            } else if !here.isEmpty {
                if caretIsHere, let caret {
                    // Somebody is writing here: as it is.
                    gap = old.substring(with: NSRange(location: oldGapStart, length: oldGapEnd - oldGapStart))
                    newCaret = length + (caret - oldGapStart)
                } else {
                    // The indentation of the line that is being written, and of the line DuckDB starts next.
                    let line = result.range(of: "\n", options: [.backwards, .literal]).map { String(result[$0.upperBound...]) } ?? result
                    let lineIndent = String(line.prefix { $0 == " " || $0 == "\t" })
                    let breaks = gap.range(of: "\n", options: .backwards)
                    let nextIndent = breaks.map { String(gap[$0.upperBound...]) } ?? lineIndent + step
                    var woven = ""
                    var end = oldGapStart
                    var endsLine = false
                    for comment in here {
                        // (A line comment's token may reach over its line break. A clause always has its own line.)
                        let text = text(of: comment)
                        let ownLine = comment.isClause || old.substring(with: NSRange(location: end, length: comment.range.lowerBound - end)).contains("\n")
                        woven += ownLine ? "\n" + (comment.isClause ? lineIndent : nextIndent) + text : " " + text
                        endsLine = text.hasPrefix("--") || ownLine
                        end = comment.range.upperBound
                    }
                    if here.last?.isClause == true, was == ";" {
                        // (The semicolon stays behind the clause it ends.)
                    } else if endsLine || breaks != nil {
                        woven += "\n" + (here.last?.isClause == true && breaks == nil ? lineIndent : nextIndent)
                    } else if gap.isEmpty {
                        // `a /* x */, b` and `f(/* x */ a)`: as tight behind the comment as before it was without.
                        woven += [",", ")", ";", "]"].contains(was) ? "" : " "
                    } else {
                        woven += gap
                    }
                    gap = woven
                }
            } else if caretIsHere, let caret {
                // The white space in front of the cursor is the typist's. Behind it comes
                // what DuckDB has from its line break on (the next clause's line, its
                // indentation), unless a Return was typed: then only the indentation.
                let typed = old.substring(with: NSRange(location: oldGapStart, length: caret - oldGapStart))
                var behind = ""
                if let line = gap.range(of: "\n", options: typed.contains("\n") ? .backwards : []) {
                    behind = String(typed.contains("\n") ? gap[line.upperBound...] : gap[line.lowerBound...])
                }
                newCaret = length + (typed as NSString).length
                gap = typed + behind
            }
            if here.isEmpty, index > 0 {
                // A number and the word that was typed onto it are one thing (`0x1F`, which the
                // tokenizer gives as `0` and `x1F`, and which DuckDB's formatter pulls apart).
                if before[index - 1].kind == .number, before[index - 1].range.upperBound == oldGapEnd, before[index].kind == .identifier || before[index].kind == .keyword {
                    gap = ""
                }
                // A function and its parenthesis: DuckDB parts them when the name is also a
                // keyword (`replace(` comes back as `REPLACE (`).
                if before[index - 1].range.upperBound == oldGapEnd, !grammar[index - 1],
                   before[index - 1].kind == .identifier || before[index - 1].kind == .keyword, was == "(" {
                    gap = ""
                }
            }
            result += gap
            length += gap.utf16.count
            let start = length
            // Spelling: the cursor's word and every word that is not a keyword are the typist's.
            let keep = index == caretToken || !grammar[index] || options.keywordCase == .keep
            result += keep ? was : now
            length += (keep ? was : now).utf16.count
            if let caret, newCaret == nil, caret > before[index].range.lowerBound, caret <= before[index].range.upperBound {
                newCaret = start + (caret - before[index].range.lowerBound)
            }
            position = after[index].range.upperBound
        }
        // Behind the last token: what was typed there (a space, a Return, a comment) stays;
        // a clause that was taken out gets its line, unless the cursor is still in it.
        let lastEnd = before[before.count - 1].range.upperBound
        let rest = hidden[nextHidden...]
        if caret.map({ $0 <= lastEnd }) ?? true, let clause = rest.first(where: \.isClause), !rest.contains(where: { !$0.isClause && $0.range.lowerBound < clause.range.lowerBound }) {
            let line = result.range(of: "\n", options: [.backwards, .literal]).map { String(result[$0.upperBound...]) } ?? result
            result += "\n" + String(line.prefix { $0 == " " || $0 == "\t" }) + text(of: clause) + old.substring(from: clause.range.upperBound)
            return (result, newCaret)
        }
        if let caret, newCaret == nil { newCaret = length + max(0, caret - lastEnd) }
        result += old.substring(from: lastEnd)
        return (result, newCaret)
    }
}

/// The command's formatter with DuckDB's layout: statement by statement, what does not
/// parse is left as it is and counted.
extension EngineFormatter: SQLFormatting {
    public func format(_ text: String, options: SQLFormatOptions) -> SQLFormatResult {
        let source = text as NSString
        var result = source
        var untouched = 0
        let statements = syntax.statements(in: text)
        for (position, span) in statements.enumerated().reversed() {
            if syntax.syntaxError(in: span.text) == nil, let formatted = format(span.text, options: options) {
                result = result.replacingCharacters(in: NSRange(span.range), with: formatted) as NSString
            } else {
                untouched += 1
            }
            // Two statements on one line: each gets its own.
            if position > 0 {
                // (The semicolon may or may not be part of the statement before.)
                var gap = NSRange(statements[position - 1].range.upperBound..<span.range.lowerBound)
                var between = source.substring(with: gap)
                if between.hasPrefix(";") {
                    between.removeFirst()
                    gap = NSRange(location: gap.location + 1, length: gap.length - 1)
                }
                if !between.contains("\n"), between.allSatisfy({ $0 == " " || $0 == "\t" }) {
                    result = result.replacingCharacters(in: gap, with: "\n") as NSString
                }
            }
        }
        return SQLFormatResult(text: result as String, untouched: untouched, statements: statements.count)
    }
}
