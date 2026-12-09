// One tokenization of the editor text, and everything the editor reads off it: colours,
// statements, the statement under the cursor, what kind of place the cursor is in. The text
// is tokenized once per edit (by DuckDB's tokenizer, `SQLSyntax.tokens`); moving the cursor
// costs a binary search and nothing else.
import Foundation
import DuckDBEngine

public struct SyntaxSnapshot: @unchecked Sendable {
    /// The text that was tokenized, as the string it is read from. For the editor this is
    /// the text view's own storage: nothing is copied per keystroke, and the snapshot is to
    /// be brought up to date (`apply`) or replaced with every edit, before anything reads it
    /// again. (That is why it is "unchecked" Sendable: a snapshot made from a `String` is a
    /// value like any other; one over a live storage belongs to the main thread.)
    public let source: NSString
    /// The text that was tokenized, as a value (a copy of all of it: for a long text use
    /// `source`, or `lexeme`).
    public var text: String { source as String }
    /// Its length in UTF-16 units.
    public private(set) var length: Int
    public private(set) var tokens: [Token]
    public private(set) var statements: [StatementSpan]

    public static let empty = SyntaxSnapshot(text: "", tokens: [])

    public init(text: String, syntax: SQLSyntax) {
        self.init(text: text, tokens: syntax.tokens(in: text))
    }

    /// With tokens that were made elsewhere.
    public init(text: String, tokens: [Token]) {
        let source = text as NSString
        self.init(source: source, tokens: tokens, statements: SyntaxSnapshot.statements(of: tokens[...], in: source, firstIndex: 0))
    }

    /// Over a string that is read in place (the editor's text storage), with the tokens and
    /// statements of exactly that text, made elsewhere (off the main thread, for a long text).
    public init(source: NSString, tokens: [Token], statements: [StatementSpan]) {
        self.source = source
        length = source.length
        self.tokens = tokens
        self.statements = statements
    }

    /// The statements of a run of tokens: the same rule as `SQLSyntax.statements(in:)`. Split
    /// at the terminators the tokenizer reports; a statement runs from its first token to its
    /// last, comments left out.
    public static func statements(of tokens: ArraySlice<Token>, in source: NSString, firstIndex: Int) -> [StatementSpan] {
        var spans: [StatementSpan] = []
        var first: Int?, last = 0
        func close() {
            if let start = first {
                spans.append(StatementSpan(index: firstIndex + spans.count, range: start..<last, text: source.substring(with: NSRange(location: start, length: last - start))))
            }
            first = nil
        }
        for token in tokens {
            switch token.kind {
            case .terminator: close()
            case .comment: continue
            default:
                if first == nil { first = token.range.lowerBound }
                last = token.range.upperBound
            }
        }
        close()
        return spans
    }

    // MARK: an edit

    /// Brings the snapshot up to date after an edit of `source` (which has the new text
    /// already), by tokenizing only around the edit: from the end of the last statement
    /// before it to the end of the first statement behind it whose semicolon is a semicolon
    /// in the new text as well. Behind that the text is what it was, and a tokenizer that has
    /// just seen a statement end is in the same state as before: the old tokens stand, moved.
    /// (When the edit opens a string or a comment, that point is further away; the look-ahead
    /// grows fourfold each time.)
    ///
    /// - Parameters:
    ///   - edited: the range of the new characters in the new text; `delta`: the change of
    ///     length (as `NSTextStorage` reports an edit).
    ///   - limit: how much text may be tokenized here (UTF-16 units). The editor does this in
    ///     the keystroke, on the main thread.
    /// - Returns: the stretch of the new text whose colours may have changed; `nil` when the
    ///   limit did not suffice: the snapshot is then unchanged (and out of date), and the
    ///   whole text has to be tokenized again.
    public mutating func apply(edited: NSRange, delta: Int, syntax: SQLSyntax, limit: Int = 200_000) -> UTF16Range? {
        let newLength = source.length
        guard newLength == length + delta, edited.location >= 0, edited.location + edited.length <= newLength else { return nil }
        let oldEditEnd = edited.location + edited.length - delta
        // Where to start: behind the last semicolon at or before the edit.
        var firstToken = lowerBound(ofTokenEndingAfter: edited.location)        // first token that ends behind the edit's start
        while firstToken > 0, !(tokens[firstToken - 1].kind == .terminator && tokens[firstToken - 1].range.upperBound <= edited.location) { firstToken -= 1 }
        let restart = firstToken > 0 ? tokens[firstToken - 1].range.upperBound : 0

        // Where to stop: the first, then the fourth, sixteenth ... semicolon behind the edit.
        var candidate = lowerBound(ofTokenStartingAt: oldEditEnd)
        var step = 1
        while true {
            // The `step`-th terminator from `candidate` on.
            var seen = 0
            var index = candidate
            while index < tokens.count {
                if tokens[index].kind == .terminator {
                    seen += 1
                    if seen == step { break }
                }
                index += 1
            }
            let toEnd = index >= tokens.count
            let windowEnd = toEnd ? newLength : tokens[index].range.upperBound + delta
            guard windowEnd - restart <= limit else { return nil }
            let piece = source.substring(with: NSRange(location: restart, length: windowEnd - restart))
            var fresh = syntax.tokens(in: piece)
            for position in fresh.indices { fresh[position].range = (fresh[position].range.lowerBound + restart)..<(fresh[position].range.upperBound + restart) }
            // In step with the old tokens again: the piece ends in the semicolon it was cut at.
            let synced = toEnd || (fresh.last.map { $0.kind == .terminator && $0.range.upperBound == windowEnd } ?? false)
            guard synced else {
                candidate = index + 1
                step *= 4
                continue
            }
            let lastToken = toEnd ? tokens.count : index + 1                    // old tokens [firstToken, lastToken) are replaced
            let dirty = SyntaxColoring.dirtyRange(old: Array(tokens[firstToken..<lastToken]), new: fresh, edited: edited, delta: delta, newLength: newLength)

            // The statements in the piece.
            let firstStatement = lowerBound(ofStatementStartingAt: restart)
            var lastStatement = firstStatement
            let oldWindowEnd = windowEnd - delta
            while lastStatement < statements.count, statements[lastStatement].range.lowerBound < oldWindowEnd { lastStatement += 1 }
            let spans = SyntaxSnapshot.statements(of: fresh[...], in: source, firstIndex: firstStatement)
            let renumber = spans.count - (lastStatement - firstStatement)
            statements.replaceSubrange(firstStatement..<lastStatement, with: spans)
            if delta != 0 || renumber != 0 {
                for position in (firstStatement + spans.count)..<statements.count {
                    statements[position].range = (statements[position].range.lowerBound + delta)..<(statements[position].range.upperBound + delta)
                    statements[position].index = position
                }
            }
            // The tokens: the piece's in place of the old ones, the rest moved.
            if fresh.count == lastToken - firstToken {
                for (offset, token) in fresh.enumerated() { tokens[firstToken + offset] = token }
            } else {
                tokens.replaceSubrange(firstToken..<lastToken, with: fresh)
            }
            if delta != 0 {
                let from = firstToken + fresh.count
                tokens.withUnsafeMutableBufferPointer { buffer in
                    for position in from..<buffer.count {
                        buffer[position].range = (buffer[position].range.lowerBound + delta)..<(buffer[position].range.upperBound + delta)
                    }
                }
            }
            length = newLength
            return dirty
        }
    }

    /// The index of the first token whose end is behind `offset`.
    private func lowerBound(ofTokenEndingAfter offset: Int) -> Int {
        var low = 0, high = tokens.count
        while low < high {
            let middle = (low + high) / 2
            if tokens[middle].range.upperBound <= offset { low = middle + 1 } else { high = middle }
        }
        return low
    }

    /// The index of the first token that starts at or behind `offset`.
    private func lowerBound(ofTokenStartingAt offset: Int) -> Int {
        var low = 0, high = tokens.count
        while low < high {
            let middle = (low + high) / 2
            if tokens[middle].range.lowerBound < offset { low = middle + 1 } else { high = middle }
        }
        return low
    }

    private func lowerBound(ofStatementStartingAt offset: Int) -> Int {
        var low = 0, high = statements.count
        while low < high {
            let middle = (low + high) / 2
            if statements[middle].range.lowerBound < offset { low = middle + 1 } else { high = middle }
        }
        return low
    }

    /// The statement the cursor is in or directly behind; the same answer as
    /// `SQLSyntax.statement(at:in:)` (the tests compare the two at every offset).
    public func statement(at offset: Int) -> StatementSpan? {
        guard !statements.isEmpty else { return nil }
        // The last statement that starts at or before the offset; the first if none does.
        var low = 0, high = statements.count
        while low < high {
            let middle = (low + high) / 2
            if statements[middle].range.lowerBound <= offset { low = middle + 1 } else { high = middle }
        }
        let best = statements[max(0, low - 1)]
        if offset > best.range.upperBound, best.index + 1 < statements.count {
            let whole = source
            let between = NSRange(location: best.range.upperBound, length: min(offset, length) - best.range.upperBound)
            if whole.rangeOfCharacter(from: .newlines, options: [], range: between).location != NSNotFound { return statements[best.index + 1] }
        }
        return best
    }

    /// The statements a selection touches, in order; for an empty selection the statement
    /// under the cursor. What ⌘↩ runs.
    public func statements(touching selection: NSRange) -> [StatementSpan] {
        guard selection.length > 0 else { return statement(at: selection.location).map { [$0] } ?? [] }
        let end = selection.location + selection.length
        let touched = statements.filter { $0.range.lowerBound < end && $0.range.upperBound > selection.location }
        // A selection of white space or comments only: as if there were none.
        return touched.isEmpty ? (statement(at: selection.location).map { [$0] } ?? []) : touched
    }

    /// The index of the token that contains `offset` or ends exactly at it (`touching`), by
    /// binary search. `nil` in white space.
    public func tokenIndex(at offset: Int, touchingEnd: Bool = false) -> Int? {
        var low = 0, high = tokens.count
        while low < high {
            let middle = (low + high) / 2
            if tokens[middle].range.upperBound <= offset { low = middle + 1 } else { high = middle }
        }
        if low < tokens.count, tokens[low].range.lowerBound <= offset, offset < tokens[low].range.upperBound { return low }
        if touchingEnd, low > 0, tokens[low - 1].range.upperBound == offset { return low - 1 }
        return nil
    }

    /// The tokens that intersect `range`, as a range of indexes into `tokens`.
    public func tokenIndexes(in range: UTF16Range) -> Range<Int> {
        var low = 0, high = tokens.count
        while low < high {
            let middle = (low + high) / 2
            if tokens[middle].range.upperBound <= range.lowerBound { low = middle + 1 } else { high = middle }
        }
        var end = low
        while end < tokens.count, tokens[end].range.lowerBound < range.upperBound { end += 1 }
        return low..<end
    }

    public func lexeme(_ token: Token) -> String {
        source.substring(with: NSRange(token.range))
    }

    /// Whether the cursor at `offset` is inside a comment (where nothing is suggested and no
    /// bracket is matched). A line comment still holds the cursor at its end; a block comment
    /// that is closed does not.
    public func isInComment(at offset: Int) -> Bool {
        guard let index = tokenIndex(at: offset, touchingEnd: true) else { return false }
        let token = tokens[index]
        guard token.kind == .comment, offset > token.range.lowerBound else { return false }
        let whole = source
        if whole.character(at: token.range.lowerBound) == 0x2D {
            // A line comment: DuckDB's token includes the line break; the next line is outside.
            var end = token.range.upperBound
            while end > token.range.lowerBound, let scalar = UnicodeScalar(whole.character(at: end - 1)), CharacterSet.newlines.contains(scalar) { end -= 1 }
            return offset <= end
        }
        if offset < token.range.upperBound { return true }
        // At the end of a block comment: inside only when it is not closed (it then runs to
        // the end of the text).
        let lexeme = lexeme(token)
        return !(lexeme.hasSuffix("*/") && lexeme.utf16.count >= 4)
    }

    /// The string literal (or quoted identifier in double quotes: not included) the cursor is
    /// inside of, quotes included, if any. At the closing quote's far side the cursor is out.
    public func stringToken(at offset: Int) -> Token? {
        guard let index = tokenIndex(at: offset, touchingEnd: true) else { return nil }
        let token = tokens[index]
        guard token.kind == .string, offset > token.range.lowerBound else { return nil }
        if offset < token.range.upperBound { return token }
        // At the end: inside only when the string is not closed yet.
        let lexeme = lexeme(token)
        let quote = (lexeme as NSString).character(at: 0)
        let closed = quote == 0x27 || quote == 0x22 ? Self.isClosed(quoted: lexeme) : false
        return closed ? nil : token
    }

    /// Whether a string or a quoted name, given from its opening quote, has its closing quote. A quote written
    /// twice is a quote of the text: the text is closed when the quotes at its end, the opening one aside, are
    /// an odd number.
    public static func isClosed(quoted lexeme: String) -> Bool {
        let text = lexeme as NSString
        guard text.length >= 2 else { return false }
        let quote = text.character(at: 0)
        var count = 0, index = text.length - 1
        while index >= 1, text.character(at: index) == quote { count += 1; index -= 1 }
        return count % 2 == 1
    }
}

/// The predominant case of the keywords of a text: what suggested keywords are written in.
public enum KeywordCase: Sendable, Equatable {
    case upper, lower

    /// Counts the keywords that are all upper case against those that are all lower case.
    /// Without a majority (no keywords yet, or a tie) the word that is being typed decides:
    /// lower case letters mean lower case. Without that as well: upper case, as DuckDB's
    /// documentation writes SQL.
    ///
    /// With `around`, only the keywords near that place are counted (the 3,000 tokens before
    /// it and the 1,000 behind): what somebody typing there sees and writes like, and a
    /// bounded amount of work in a script of any length.
    public static func detect(in snapshot: SyntaxSnapshot, typed: String = "", around offset: Int? = nil) -> KeywordCase {
        var upper = 0, lower = 0
        let whole = snapshot.source
        var indexes = 0..<snapshot.tokens.count
        if let offset {
            let here = snapshot.tokenIndexes(in: offset..<(offset + 1)).lowerBound
            indexes = max(0, here - 3_000)..<min(snapshot.tokens.count, here + 1_000)
        }
        for token in snapshot.tokens[indexes] where token.kind == .keyword {
            var hasUpper = false, hasLower = false
            for index in token.range {
                let unit = whole.character(at: index)
                if unit >= 0x41 && unit <= 0x5A { hasUpper = true } else if unit >= 0x61 && unit <= 0x7A { hasLower = true }
            }
            if hasUpper && !hasLower { upper += 1 } else if hasLower && !hasUpper { lower += 1 }
        }
        if upper != lower { return upper > lower ? .upper : .lower }
        if let first = typed.unicodeScalars.first(where: { CharacterSet.letters.contains($0) }) {
            return CharacterSet.lowercaseLetters.contains(first) ? .lower : .upper
        }
        return .upper
    }

    public func apply(_ keyword: String) -> String {
        self == .upper ? keyword.uppercased() : keyword.lowercased()
    }
}
