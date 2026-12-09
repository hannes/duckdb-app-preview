// What the keys of the editor do to the text, as values: each command takes the text and the
// selection and answers with one replacement and the selection afterwards. The text view
// applies it as one undoable change. No AppKit here, so that all of it is tested.
import Foundation
import DuckDBEngine

/// One change of the text: `range` is replaced by `replacement`, then `selection` is selected.
public struct TextEdit: Equatable, Sendable {
    public var range: NSRange
    public var replacement: String
    public var selection: NSRange
    public init(range: NSRange, replacement: String, selection: NSRange) {
        self.range = range
        self.replacement = replacement
        self.selection = selection
    }

    /// The text after the change (for tests and previews).
    public func applied(to text: String) -> String {
        (text as NSString).replacingCharacters(in: range, with: replacement)
    }
}

public enum EditorCommands {
    /// Spaces per step of indentation.
    public static let indentWidth = 4

    private static func isLineBreak(_ unit: unichar) -> Bool { unit == 0x0A || unit == 0x0D || unit == 0x2028 || unit == 0x2029 }

    /// The range of the lines the selection touches, without the line break of the last one.
    /// A selection that ends at the very start of a line does not touch that line.
    static func lineBlock(_ text: NSString, _ selection: NSRange) -> NSRange {
        var start = selection.location
        while start > 0, !isLineBreak(text.character(at: start - 1)) { start -= 1 }
        var end = selection.location + selection.length
        if selection.length > 0, end > start, isLineBreak(text.character(at: end - 1)) { end -= 1 }
        while end < text.length, !isLineBreak(text.character(at: end)) { end += 1 }
        return NSRange(location: start, length: end - start)
    }

    private static func leadingWhitespace(_ line: String) -> String {
        String(line.prefix { $0 == " " || $0 == "\t" })
    }

    // MARK: return

    /// Return: a new line with the indentation of the current one; one step more after an
    /// opening parenthesis, and when the cursor stands between a pair of parentheses the
    /// closing one goes to a line of its own.
    public static func newline(in string: String, selection: NSRange) -> TextEdit {
        newline(in: string as NSString, selection: selection)
    }

    /// The same on a string that is read in place (the editor's text storage: a long text is
    /// not copied for a key).
    public static func newline(in text: NSString, selection: NSRange) -> TextEdit {
        var lineStart = selection.location
        while lineStart > 0, !isLineBreak(text.character(at: lineStart - 1)) { lineStart -= 1 }
        let before = text.substring(with: NSRange(location: lineStart, length: selection.location - lineStart))
        var indent = leadingWhitespace(before)
        // The cursor inside the indentation: what is to its right keeps its place.
        if indent.utf16.count > before.utf16.count { indent = before }
        let trimmed = before.trimmingCharacters(in: .whitespaces)
        let opens = trimmed.hasSuffix("(") || trimmed.hasSuffix("[") || trimmed.hasSuffix("{")
        let end = selection.location + selection.length
        var insert = "\n" + indent
        var cursor = selection.location + insert.utf16.count
        if opens {
            insert += String(repeating: " ", count: indentWidth)
            cursor = selection.location + insert.utf16.count
            if end < text.length {
                let next = text.character(at: end)
                if next == 0x29 || next == 0x5D || next == 0x7D { insert += "\n" + indent }
            }
        }
        return TextEdit(range: selection, replacement: insert, selection: NSRange(location: cursor, length: 0))
    }

    // MARK: tab

    /// Tab: with a selection over more than one line (or `forceLines`), the lines are indented
    /// by one step; otherwise spaces up to the next step are inserted in place of the selection.
    public static func indent(in string: String, selection: NSRange) -> TextEdit {
        indent(in: string as NSString, selection: selection)
    }

    public static func indent(in text: NSString, selection: NSRange) -> TextEdit {
        let selected = text.substring(with: selection)
        guard selected.contains(where: \.isNewline) else {
            var lineStart = selection.location
            while lineStart > 0, !isLineBreak(text.character(at: lineStart - 1)) { lineStart -= 1 }
            // Columns are counted in characters as they are drawn in a monospaced font.
            let column = text.substring(with: NSRange(location: lineStart, length: selection.location - lineStart)).count
            let spaces = indentWidth - column % indentWidth
            return TextEdit(range: selection, replacement: String(repeating: " ", count: spaces),
                            selection: NSRange(location: selection.location + spaces, length: 0))
        }
        return changeLines(text, selection) { line in
            line.isEmpty ? line : String(repeating: " ", count: indentWidth) + line
        }
    }

    /// Shift-Tab: the lines of the selection lose one step of indentation (or what they have).
    public static func outdent(in string: String, selection: NSRange) -> TextEdit {
        outdent(in: string as NSString, selection: selection)
    }

    public static func outdent(in text: NSString, selection: NSRange) -> TextEdit {
        changeLines(text, selection) { line in
            if line.hasPrefix("\t") { return String(line.dropFirst()) }
            let spaces = line.prefix { $0 == " " }.count
            return String(line.dropFirst(min(spaces, indentWidth)))
        }
    }

    /// Rewrites every line the selection touches. A selection stays over the same lines; a
    /// cursor keeps its place in its line's text.
    private static func changeLines(_ text: NSString, _ selection: NSRange, _ change: (String) -> String) -> TextEdit {
        let block = lineBlock(text, selection)
        let lines = text.substring(with: block).components(separatedBy: "\n")
        let changed = lines.map(change)
        let replacement = changed.joined(separator: "\n")
        let newSelection: NSRange
        if selection.length == 0 {
            let offset = selection.location - block.location
            let delta = changed[0].utf16.count - lines[0].utf16.count
            // The cursor moves with the text of its line, but not in front of the line.
            newSelection = NSRange(location: block.location + max(0, min(offset + delta, changed[0].utf16.count)), length: 0)
        } else {
            let firstDelta = changed[0].utf16.count - lines[0].utf16.count
            let start = max(block.location, selection.location + (selection.location == block.location ? 0 : firstDelta))
            let totalDelta = replacement.utf16.count - block.length
            let end = max(start, selection.location + selection.length + totalDelta)
            newSelection = NSRange(location: start, length: end - start)
        }
        return TextEdit(range: block, replacement: replacement, selection: newSelection)
    }

    // MARK: comments

    /// ⌘/: when every line of the selection that is not blank starts with `--`, the comment
    /// marks are taken away; otherwise every such line gets `-- ` at the indentation of the
    /// least indented one.
    public static func toggleComment(in string: String, selection: NSRange) -> TextEdit {
        toggleComment(in: string as NSString, selection: selection)
    }

    public static func toggleComment(in text: NSString, selection: NSRange) -> TextEdit {
        let block = lineBlock(text, selection)
        let lines = text.substring(with: block).components(separatedBy: "\n")
        let meaningful = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let allCommented = !meaningful.isEmpty && meaningful.allSatisfy { $0.trimmingCharacters(in: .whitespaces).hasPrefix("--") }
        if allCommented {
            return changeLines(text, selection) { line in
                let indent = leadingWhitespace(line)
                var rest = line.dropFirst(indent.count)
                guard rest.hasPrefix("--") else { return line }
                rest = rest.dropFirst(2)
                if rest.hasPrefix(" ") { rest = rest.dropFirst() }
                return indent + rest
            }
        }
        // An empty line under the cursor is commented as well: there is nothing else to do.
        let column = meaningful.map { leadingWhitespace($0).count }.min() ?? 0
        return changeLines(text, selection) { line in
            if line.trimmingCharacters(in: .whitespaces).isEmpty && !meaningful.isEmpty { return line }
            let at = line.index(line.startIndex, offsetBy: min(column, line.count))
            return String(line[..<at]) + "-- " + String(line[at...])
        }
    }

    // MARK: files dropped on the text

    /// What dropping files at `offset` puts into the text:
    ///   - inside a string literal: the path as it is (several: each a string of its own, `a', 'b`);
    ///   - behind FROM or JOIN: the quoted path(s);
    ///   - anywhere else: `FROM 'path'`. Several files of one kind DuckDB reads become one
    ///     `FROM read_csv(['a', 'b'])` (or read_parquet, read_json); several of different
    ///     kinds, dropped outside a statement, one statement each.
    /// Paths are in single quotes with quotes in them doubled.
    public static func drop(files paths: [String], at offset: Int, in snapshot: SyntaxSnapshot) -> TextEdit {
        let text = snapshot.source
        let offset = max(0, min(offset, snapshot.length))
        func quoted(_ path: String) -> String { "'" + path.replacingOccurrences(of: "'", with: "''", options: .literal) + "'" }
        func edit(_ insert: String, spaced: Bool) -> TextEdit {
            var insert = insert
            if spaced {
                if offset > 0, let before = UnicodeScalar(text.character(at: offset - 1)), !CharacterSet.whitespacesAndNewlines.contains(before), before != "(" { insert = " " + insert }
                if offset < snapshot.length, let after = UnicodeScalar(text.character(at: offset)), !CharacterSet.whitespacesAndNewlines.contains(after),
                   after != ")", after != ";", after != "," { insert += " " }
            }
            return TextEdit(range: NSRange(location: offset, length: 0), replacement: insert, selection: NSRange(location: offset + insert.utf16.count, length: 0))
        }
        guard let first = paths.first else { return edit("", spaced: false) }
        if let string = snapshot.stringToken(at: offset) {
            // Several: each a string of its own (the first ends the one that is there, the last is ended by it), where
            // the string is in single quotes. In any other kind of string there is no such way: the first one.
            let single = snapshot.lexeme(string).hasPrefix("'")
            return edit((single ? paths : [first]).map { $0.replacingOccurrences(of: "'", with: "''", options: .literal) }.joined(separator: "', '"), spaced: false)
        }
        // The token before the place, comments aside.
        var previous = ""
        var index = snapshot.tokenIndexes(in: 0..<offset).upperBound - 1
        while index >= 0 {
            let token = snapshot.tokens[index]
            if token.kind != .comment, token.range.upperBound <= offset {
                previous = snapshot.lexeme(token).lowercased()
                break
            }
            index -= 1
        }
        if previous == "from" || previous == "join" { return edit(paths.map(quoted).joined(separator: ", "), spaced: true) }
        let inStatement = snapshot.statements.contains { $0.range.lowerBound < offset && offset <= $0.range.upperBound }
        if paths.count == 1 { return edit("FROM " + quoted(first), spaced: inStatement) }
        let readers = ["csv": "read_csv", "tsv": "read_csv", "txt": "read_csv", "parquet": "read_parquet", "json": "read_json", "jsonl": "read_json", "ndjson": "read_json"]
        let kinds = Set(paths.map { readers[($0 as NSString).pathExtension.lowercased()] ?? "" })
        if kinds.count == 1, let reader = kinds.first, !reader.isEmpty {
            return edit("FROM \(reader)([" + paths.map(quoted).joined(separator: ", ") + "])", spaced: inStatement)
        }
        if inStatement { return edit("FROM " + quoted(first), spaced: true) }
        return edit(paths.map { "FROM " + quoted($0) + ";" }.joined(separator: "\n"), spaced: false)
    }

    // MARK: brackets and quotes

    private static let pairs: [unichar: unichar] = [0x28: 0x29, 0x5B: 0x5D, 0x7B: 0x7D]
    // MARK: pairs

    private static let partners: [String: String] = ["(": ")", "[": "]", "{": "}", "'": "'", "\"": "\""]
    private static func isWordCharacter(_ unit: unichar) -> Bool {
        unit == 0x5F || (UnicodeScalar(unit).map { CharacterSet.alphanumerics.contains($0) } ?? false)
    }

    /// Whether `offset` is inside a string, a quoted name or a comment: strictly inside its
    /// token, or at the end of one that is not closed (a `--` comment on the line being
    /// written, a string without its second quote).
    static func isInsideLiteral(_ offset: Int, in snapshot: SyntaxSnapshot) -> Bool {
        guard let index = snapshot.tokenIndex(at: offset, touchingEnd: true) else { return false }
        let token = snapshot.tokens[index]
        let text = snapshot.lexeme(token)
        let quoted = token.kind == .string || (token.kind == .identifier && text.hasPrefix("\""))
        guard quoted || token.kind == .comment else { return false }
        if offset > token.range.lowerBound, offset < token.range.upperBound { return true }
        guard offset == token.range.upperBound else { return false }
        if token.kind == .comment { return text.hasPrefix("--") ? !(text.hasSuffix("\n") || text.hasSuffix("\r")) : !(text.utf16.count >= 4 && text.hasSuffix("*/")) }
        guard text.utf16.count >= 2, let first = text.first, let last = text.last else { return true }
        // (In quotes: closed when the quotes at its end are not a quote of the text written twice.)
        if first == "'" || first == "\"" { return !SyntaxSnapshot.isClosed(quoted: text) }
        return !(last == first || last == "'" || text.hasSuffix("$$"))
    }

    /// How many more of `open` than of `close` the statement at `offset` has, outside strings and comments.
    private static func surplus(of open: String, over close: String, at offset: Int, in snapshot: SyntaxSnapshot) -> Int {
        guard let statement = snapshot.statement(at: offset) ?? snapshot.statements.last(where: { $0.range.upperBound <= offset }) else { return 0 }
        var count = 0
        for index in snapshot.tokenIndexes(in: statement.range) where snapshot.tokens[index].kind == .operator {
            for character in snapshot.lexeme(snapshot.tokens[index]) {
                if String(character) == open { count += 1 } else if String(character) == close { count -= 1 }
            }
        }
        return count
    }

    /// What typing `typed` (one character) does when it is half of a pair:
    ///   - with a selection, an opening bracket or a quote wraps it;
    ///   - an opening bracket or a quote brings its partner when what follows is white
    ///     space, a closing bracket, a comma, a semicolon or the end (a quote also not
    ///     directly behind a word: `it's`);
    ///   - a closing bracket or quote typed where that very character already stands steps
    ///     over it (a bracket only when the statement has as many closing as opening ones:
    ///     somebody who is missing one gets one).
    /// Never inside strings, quoted names and comments. `nil`: plain typing.
    public static func pair(typed: String, selection: NSRange, in snapshot: SyntaxSnapshot) -> TextEdit? {
        let text = snapshot.source
        let cursor = selection.location
        guard cursor >= 0, cursor + selection.length <= snapshot.length else { return nil }
        let next: unichar? = cursor + selection.length < snapshot.length ? text.character(at: cursor + selection.length) : nil
        let previous: unichar? = cursor > 0 ? text.character(at: cursor - 1) : nil
        let isQuote = typed == "'" || typed == "\""
        if selection.length > 0 {
            guard let partner = partners[typed], !isInsideLiteral(cursor, in: snapshot), !isInsideLiteral(cursor + selection.length, in: snapshot) || !isQuote else { return nil }
            let inner = text.substring(with: selection)
            return TextEdit(range: selection, replacement: typed + inner + partner, selection: NSRange(location: cursor + 1, length: selection.length))
        }
        // Stepping over what is there.
        if let next, String(utf16CodeUnits: [next], count: 1) == typed, [")", "]", "}", "'", "\""].contains(typed) {
            if isQuote {
                // The quote that closes the string or name the cursor is at the end of.
                if let index = snapshot.tokenIndex(at: cursor), snapshot.tokens[index].range.upperBound == cursor + 1, snapshot.tokens[index].range.lowerBound < cursor,
                   snapshot.lexeme(snapshot.tokens[index]).hasPrefix(typed) {
                    return TextEdit(range: NSRange(location: cursor, length: 0), replacement: "", selection: NSRange(location: cursor + 1, length: 0))
                }
            } else if !isInsideLiteral(cursor, in: snapshot) {
                let open = typed == ")" ? "(" : typed == "]" ? "[" : "{"
                if surplus(of: open, over: typed, at: cursor, in: snapshot) <= 0 {
                    return TextEdit(range: NSRange(location: cursor, length: 0), replacement: "", selection: NSRange(location: cursor + 1, length: 0))
                }
            }
        }
        guard let partner = partners[typed], !isInsideLiteral(cursor, in: snapshot) else { return nil }
        if let next {
            let character = String(utf16CodeUnits: [next], count: 1)
            guard character.unicodeScalars.allSatisfy({ CharacterSet.whitespacesAndNewlines.contains($0) }) || [")", "]", "}", ",", ";"].contains(character) else { return nil }
        }
        if isQuote, let previous, isWordCharacter(previous) || previous == 0x27 || previous == 0x22 { return nil }
        return TextEdit(range: NSRange(location: cursor, length: 0), replacement: typed + partner, selection: NSRange(location: cursor + 1, length: 0))
    }

    /// Backspace between an opening bracket or quote and its partner, with nothing in
    /// between: both go. `nil`: a plain Backspace.
    public static func deletePair(at cursor: Int, in snapshot: SyntaxSnapshot) -> TextEdit? {
        guard cursor > 0, cursor < snapshot.length else { return nil }
        let text = snapshot.source
        let before = String(utf16CodeUnits: [text.character(at: cursor - 1)], count: 1), after = String(utf16CodeUnits: [text.character(at: cursor)], count: 1)
        guard partners[before] == after else { return nil }
        if before == "'" || before == "\"" {
            // An empty string or name: its token is these two characters.
            guard let index = snapshot.tokenIndex(at: cursor - 1), snapshot.tokens[index].range == (cursor - 1)..<(cursor + 1) else { return nil }
        } else if isInsideLiteral(cursor, in: snapshot) {
            return nil
        }
        return TextEdit(range: NSRange(location: cursor - 1, length: 2), replacement: "", selection: NSRange(location: cursor - 1, length: 0))
    }

    /// Backspace at the beginning of a line (behind white space that holds a line break),
    /// between two tokens of one statement: when that statement stands as the formatter
    /// writes it, the break is the formatter's and would be put back, so the key goes to
    /// the end of the word before instead; the place is returned. `nil`: a plain Backspace,
    /// which is what a statement gets that the formatter has not laid out (one that does
    /// not parse, one with lines of the person's own), and white space behind a statement.
    public static func backspaceMove(from location: Int, in snapshot: SyntaxSnapshot, isLaidOut: (StatementSpan) -> Bool) -> Int? {
        guard location > 0, location <= snapshot.length else { return nil }
        let text = snapshot.source
        var start = location
        var hasBreak = false
        while start > 0, let scalar = UnicodeScalar(text.character(at: start - 1)), CharacterSet.whitespacesAndNewlines.contains(scalar) {
            if CharacterSet.newlines.contains(scalar) { hasBreak = true }
            start -= 1
        }
        guard hasBreak, start > 0, start < location, let statement = snapshot.statement(at: start),
              statement.range.lowerBound < start, statement.range.upperBound > location, isLaidOut(statement) else { return nil }
        return start
    }

    /// What a double click at `offset` selects: the whole name, keyword or number there; on
    /// one of the quotes of a string or quoted name, what is between them. `nil` elsewhere
    /// (inside a string or comment a word is a word of the language it is written in).
    public static func wordRange(at offset: Int, in snapshot: SyntaxSnapshot) -> NSRange? {
        guard let index = snapshot.tokenIndex(at: offset) else { return nil }
        let token = snapshot.tokens[index]
        let text = snapshot.lexeme(token)
        switch token.kind {
        case .keyword, .number: return NSRange(token.range)
        case .identifier where !text.hasPrefix("\""): return NSRange(token.range)
        case .identifier, .string:
            guard token.range.count >= 2, offset == token.range.lowerBound || offset == token.range.upperBound - 1, text.hasPrefix("'") || text.hasPrefix("\"") else { return nil }
            return NSRange(location: token.range.lowerBound + 1, length: token.range.count - 2)
        default: return nil
        }
    }

    private static let closers: [unichar: unichar] = [0x29: 0x28, 0x5D: 0x5B, 0x7D: 0x7B]

    /// The two characters to highlight for the cursor: the bracket next to it and its partner,
    /// or the two quotes of the string or quoted name it touches. Brackets inside strings and
    /// comments do not count. `nil` when there is nothing next to the cursor or no partner.
    public static func matchingPair(at cursor: Int, in snapshot: SyntaxSnapshot) -> (NSRange, NSRange)? {
        let text = snapshot.source
        // The character before the cursor first, as the eye expects after typing it.
        for offset in [cursor - 1, cursor] where offset >= 0 && offset < snapshot.length {
            guard let index = snapshot.tokenIndex(at: offset) else { continue }
            let token = snapshot.tokens[index]
            let unit = text.character(at: offset)
            if token.kind == .operator, let partner = pairs[unit] {
                if let found = scan(from: offset, index: index, open: unit, close: partner, forward: true, snapshot: snapshot, text: text) {
                    return (NSRange(location: offset, length: 1), NSRange(location: found, length: 1))
                }
            } else if token.kind == .operator, let partner = closers[unit] {
                if let found = scan(from: offset, index: index, open: unit, close: partner, forward: false, snapshot: snapshot, text: text) {
                    return (NSRange(location: found, length: 1), NSRange(location: offset, length: 1))
                }
            } else if token.kind == .string || token.kind == .identifier, unit == 0x27 || unit == 0x22,
                      offset == token.range.lowerBound || offset == token.range.upperBound - 1 {
                let first = text.character(at: token.range.lowerBound), last = text.character(at: token.range.upperBound - 1)
                if token.range.count >= 2, first == last, first == unit {
                    return (NSRange(location: token.range.lowerBound, length: 1), NSRange(location: token.range.upperBound - 1, length: 1))
                }
            }
        }
        return nil
    }

    /// Looks for the partner of the bracket at `offset`, counting brackets of the same kind in
    /// operator tokens only. Gives up after 20,000 tokens (a cursor movement must not read a whole long script).
    private static func scan(from offset: Int, index: Int, open: unichar, close: unichar, forward: Bool,
                             snapshot: SyntaxSnapshot, text: NSString) -> Int? {
        var depth = 0
        var tokenIndex = index
        var steps = 0
        while tokenIndex >= 0, tokenIndex < snapshot.tokens.count, steps < 20_000 {
            let token = snapshot.tokens[tokenIndex]
            if token.kind == .operator {
                let positions = forward ? Array(token.range) : Array(token.range.reversed())
                for position in positions {
                    if tokenIndex == index, forward ? position < offset : position > offset { continue }
                    let unit = text.character(at: position)
                    if unit == open { depth += 1 } else if unit == close {
                        depth -= 1
                        if depth == 0 { return position }
                    }
                }
            }
            tokenIndex += forward ? 1 : -1
            steps += 1
        }
        return nil
    }
}
