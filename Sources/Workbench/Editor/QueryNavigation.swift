// Moving about in a query by what it says: to where a name is defined, to the other
// bracket, from statement to statement, a selection that grows by structure; renaming a
// CTE or an alias everywhere in its statement; the fix an error message carries.
import Foundation
import DuckDBEngine

public enum QueryNavigation {
    private static func unquoted(_ lexeme: String) -> String {
        lexeme.hasPrefix("\"") && lexeme.hasSuffix("\"") && lexeme.utf16.count >= 2 ? String(lexeme.dropFirst().dropLast()).replacingOccurrences(of: "\"\"", with: "\"") : lexeme
    }
    private static func isWord(_ token: Token) -> Bool { token.kind == .identifier || token.kind == .keyword }

    /// The name at `offset` (inside it or directly behind it), unquoted, with its token.
    static func name(at offset: Int, in snapshot: SyntaxSnapshot) -> (name: String, index: Int)? {
        guard var index = snapshot.tokenIndex(at: offset, touchingEnd: true) else { return nil }
        if !isWord(snapshot.tokens[index]), index > 0, snapshot.tokens[index - 1].range.upperBound == offset { index -= 1 }
        guard isWord(snapshot.tokens[index]) else { return nil }
        return (unquoted(snapshot.lexeme(snapshot.tokens[index])), index)
    }

    // MARK: what a name is, and where it stands

    public struct Symbol: Equatable, Sendable {
        public enum Kind: String, Sendable { case cte, alias }
        public var kind: Kind
        public var name: String
        /// Where it is defined, and every place it is used (the definition first), in the editor text.
        public var occurrences: [UTF16Range]
        public var definition: UTF16Range { occurrences[0] }
    }

    /// The CTE or table alias that the name at `offset` is, with all its places in the
    /// statement: the tokens that spell the name and do not stand behind a dot (`t.name` is
    /// a column of t, whatever it is called). `nil` when the name is neither, or when the
    /// statement defines it twice (an alias used again in a subquery): then nobody can say
    /// from the tokens which place means which.
    public static func symbol(at offset: Int, in snapshot: SyntaxSnapshot) -> Symbol? {
        guard let (name, index) = name(at: offset, in: snapshot), let statement = snapshot.statement(at: snapshot.tokens[index].range.lowerBound) else { return nil }
        let indexes = snapshot.tokenIndexes(in: statement.range)
        func lexeme(_ i: Int) -> String { snapshot.lexeme(snapshot.tokens[i]) }
        func same(_ i: Int) -> Bool { isWord(snapshot.tokens[i]) && unquoted(lexeme(i)).caseInsensitiveCompare(name) == .orderedSame }
        func behindDot(_ i: Int) -> Bool { i > indexes.lowerBound && lexeme(i - 1) == "." }
        guard !behindDot(index) else { return nil }
        // Definitions: `name AS (` behind WITH or a comma (a CTE); a table followed by the
        // name, with or without AS (an alias).
        var cteDefinitions: [Int] = [], aliasDefinitions: [Int] = []
        let aliases = Set(StatementScope.tables(of: statement, in: snapshot).compactMap { $0.alias?.lowercased() })
        for i in indexes where same(i) && !behindDot(i) {
            let before = i > indexes.lowerBound ? lexeme(i - 1).lowercased() : ""
            let after = i + 1 < indexes.upperBound ? lexeme(i + 1).lowercased() : ""
            let then = i + 2 < indexes.upperBound ? lexeme(i + 2).lowercased() : ""
            if ["with", ",", "recursive"].contains(before), after == "as", then == "(" || then == "materialized" || then == "not" {
                cteDefinitions.append(i)
            } else if after == "(", ["with", ",", "recursive"].contains(before) {
                cteDefinitions.append(i)                       // WITH name (columns) AS (...)
            } else if aliases.contains(name.lowercased()), before == "as" || (i > indexes.lowerBound && (isWord(snapshot.tokens[i - 1]) || before == ")") && !["from", "join", "into", "update", ",", "on", "where", "and", "or", "select", "by", "using"].contains(before)) {
                // Behind a table's name or a subquery, not where a table or a column is read.
                if after != "." { aliasDefinitions.append(i) }
            }
        }
        let definition: Int, kind: Symbol.Kind
        if cteDefinitions.count == 1, aliasDefinitions.isEmpty {
            definition = cteDefinitions[0]; kind = .cte
        } else if aliasDefinitions.count == 1, cteDefinitions.isEmpty {
            definition = aliasDefinitions[0]; kind = .alias
        } else {
            return nil
        }
        var places = [snapshot.tokens[definition].range]
        for i in indexes where i != definition && same(i) && !behindDot(i) { places.append(snapshot.tokens[i].range) }
        return Symbol(kind: kind, name: name, occurrences: places)
    }

    /// Renames the CTE or alias at `offset` to `newName` in every place: one change. `nil`
    /// when there is nothing that can be renamed there, or the new name is in use in the
    /// statement already. The new name is quoted when it has to be.
    public static func rename(at offset: Int, to newName: String, in snapshot: SyntaxSnapshot) -> TextEdit? {
        let wanted = newName.trimmingCharacters(in: .whitespaces)
        guard !wanted.isEmpty, let symbol = symbol(at: offset, in: snapshot), let statement = snapshot.statement(at: symbol.definition.lowerBound) else { return nil }
        let indexes = snapshot.tokenIndexes(in: statement.range)
        let taken = indexes.contains { isWord(snapshot.tokens[$0]) && unquoted(snapshot.lexeme(snapshot.tokens[$0])).caseInsensitiveCompare(wanted) == .orderedSame
            && !($0 > indexes.lowerBound && snapshot.lexeme(snapshot.tokens[$0 - 1]) == ".") }
        guard !taken || wanted.caseInsensitiveCompare(symbol.name) == .orderedSame else { return nil }
        let plain = wanted.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "_" } && !(wanted.unicodeScalars.first.map { CharacterSet.decimalDigits.contains($0) } ?? true)
        let written = plain ? wanted : "\"" + wanted.replacingOccurrences(of: "\"", with: "\"\"", options: .literal) + "\""
        let places = symbol.occurrences.sorted { $0.lowerBound < $1.lowerBound }
        let whole = places[0].lowerBound..<places[places.count - 1].upperBound
        let text = NSMutableString(string: snapshot.source.substring(with: NSRange(whole)))
        for place in places.reversed() { text.replaceCharacters(in: NSRange(location: place.lowerBound - whole.lowerBound, length: place.count), with: written) }
        // The cursor stays in the name it was in.
        let before = places.filter { $0.upperBound <= offset && $0.lowerBound < offset }.count
        let own = places.first { $0.lowerBound <= offset && offset <= $0.upperBound } ?? places[0]
        let shift = places.filter { $0.lowerBound < own.lowerBound }.count * ((written as NSString).length - own.count)
        _ = before
        return TextEdit(range: NSRange(whole), replacement: text as String, selection: NSRange(location: own.lowerBound + shift + (written as NSString).length, length: 0))
    }

    // MARK: moving

    /// The start of the statement before (`forward` false) or behind the one at `offset`;
    /// from inside a statement, backwards goes to its own start first.
    public static func statementStart(from offset: Int, forward: Bool, in snapshot: SyntaxSnapshot) -> Int? {
        let starts = snapshot.statements.map(\.range.lowerBound)
        return forward ? starts.first { $0 > offset } : starts.last { $0 < offset }
    }

    /// The selection one step larger by structure: the word; what is inside the nearest
    /// parentheses; that with its parentheses; ... ; the statement; the whole text.
    public static func expanded(_ selection: NSRange, in snapshot: SyntaxSnapshot) -> NSRange? {
        let lower = selection.location, upper = selection.location + selection.length
        var candidates: [NSRange] = []
        if selection.length == 0, var index = snapshot.tokenIndex(at: lower, touchingEnd: true) {
            // (Directly behind a word, the word.)
            if !isWord(snapshot.tokens[index]), index > 0, snapshot.tokens[index - 1].range.upperBound == lower { index -= 1 }
            candidates.append(NSRange(snapshot.tokens[index].range))
        }
        if let statement = snapshot.statement(at: lower) ?? snapshot.statements.last(where: { $0.range.upperBound <= lower }) {
            // Every pair of parentheses of the statement around the selection.
            var open: [Int] = []
            for index in snapshot.tokenIndexes(in: statement.range) where snapshot.tokens[index].kind == .operator {
                let token = snapshot.tokens[index]
                for (position, character) in snapshot.lexeme(token).enumerated() {
                    let place = token.range.lowerBound + position
                    if character == "(" || character == "[" || character == "{" { open.append(place) } else if character == ")" || character == "]" || character == "}", let start = open.popLast() {
                        if start < lower || (start == lower && place + 1 > upper), place >= upper {
                            candidates.append(NSRange(location: start + 1, length: place - start - 1))
                            candidates.append(NSRange(location: start, length: place - start + 1))
                        }
                    }
                }
            }
            candidates.append(NSRange(statement.range))
        }
        candidates.append(NSRange(location: 0, length: snapshot.length))
        return candidates.filter { $0.location <= lower && $0.location + $0.length >= upper && $0.length > selection.length }.min { $0.length < $1.length }
    }
}

/// The fix a message of DuckDB carries: `Did you mean "notes"?`, `Candidate bindings: "t.a"`.
public enum ErrorFix {
    /// The names the message proposes, in its order.
    public static func candidates(in message: String) -> [String] {
        var found: [String] = []
        for marker in ["Did you mean", "Candidate bindings:", "Candidate functions:"] {
            guard let start = message.range(of: marker) else { continue }
            let rest = message[start.upperBound...]
            let line = rest.prefix { $0 != "\n" || marker != "Did you mean" }
            var inside = false
            var current = ""
            for character in line {
                if character == "\"" {
                    if inside, !current.isEmpty { found.append(current) }
                    current = ""
                    inside.toggle()
                } else if inside {
                    current.append(character)
                }
            }
            if found.isEmpty, marker == "Did you mean" {
                // Without quotes: `Did you mean: a, b`.
                found = line.split(whereSeparator: { ",:?".contains($0) }).map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty && $0 != "or" && !$0.contains(" ") }
            }
            if !found.isEmpty { break }
        }
        var seen = Set<String>()
        return found.filter { seen.insert($0).inserted }
    }

    /// Puts the first proposal in the place the error marks, when that place is a name:
    /// `nope` → `notes`; of `t.col` only what the text has there (a bare column stays bare).
    public static func fix(message: String, marked range: NSRange, in snapshot: SyntaxSnapshot) -> (title: String, edit: TextEdit)? {
        guard let first = candidates(in: message).first, range.length > 0, range.location + range.length <= snapshot.length else { return nil }
        let was = snapshot.source.substring(with: range)
        guard !was.contains(" "), !was.contains("\n") else { return nil }
        var replacement = first
        if !was.contains("."), let last = first.split(separator: ".").last, first.contains(".") { replacement = String(last) }
        guard replacement != was else { return nil }
        return ("Change to \(replacement)", TextEdit(range: range, replacement: replacement, selection: NSRange(location: range.location + (replacement as NSString).length, length: 0)))
    }
}
