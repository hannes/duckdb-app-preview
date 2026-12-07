// What a function is, shown when the pointer rests on its name: which word that is, and
// where its description comes from.
import Foundation
import DuckDBEngine

/// A function's signature and what it does, for the card under its name.
public struct FunctionDocumentation: Equatable, Sendable {
    public var name: String
    /// `sum(arg) → DECIMAL` as the engine has it; `nil` when it has none.
    public var signature: String?
    public var text: String?
    /// The name's place in the editor text.
    public var range: UTF16Range

    public init(name: String, signature: String? = nil, text: String? = nil, range: UTF16Range) {
        self.name = name; self.signature = signature; self.text = text; self.range = range
    }
}

public enum FunctionLookup {
    /// The function name at `offset` (inside it or directly behind it): a word with an
    /// opening parenthesis behind it that is not grammar (`IN (`, `VALUES (`, `OVER (`) and
    /// not what is being named (`CREATE TABLE t (`, `WITH x AS (`... `x (`).
    public static func call(at offset: Int, in snapshot: SyntaxSnapshot, structure: any StatementStructure = TokenStatementStructure()) -> (name: String, range: UTF16Range)? {
        guard var index = snapshot.tokenIndex(at: offset, touchingEnd: true) else { return nil }
        // Between the name and its parenthesis: the name.
        if index > 0, snapshot.tokens[index].range.lowerBound == offset, snapshot.tokens[index - 1].range.upperBound == offset,
           snapshot.tokens[index].kind != .identifier, snapshot.tokens[index].kind != .keyword {
            index -= 1
        }
        let token = snapshot.tokens[index]
        guard token.kind == .identifier || token.kind == .keyword, index + 1 < snapshot.tokens.count else { return nil }
        let next = snapshot.tokens[index + 1]
        guard next.kind == .operator, next.range.count == 1, snapshot.source.character(at: next.range.lowerBound) == 0x28 else { return nil }
        let name = snapshot.source.substring(with: NSRange(token.range))
        guard !name.hasPrefix("\"") else { return nil }
        // Grammar before a parenthesis is no call. (The statement's tokens decide.)
        if let statement = snapshot.statement(at: token.range.lowerBound) {
            let indexes = snapshot.tokenIndexes(in: statement.range)
            let base = statement.range.lowerBound
            let local = snapshot.tokens[indexes].map { Token(kind: $0.kind, range: ($0.range.lowerBound - base)..<($0.range.upperBound - base)) }
            let grammar = structure.grammarWords(in: statement.text, tokens: local)
            if index - indexes.lowerBound < grammar.count, grammar[index - indexes.lowerBound] { return nil }
            // A table that is being made or filled, a CTE with its columns: names, not calls.
            if index > indexes.lowerBound {
                let before = snapshot.source.substring(with: NSRange(snapshot.tokens[index - 1].range)).lowercased()
                if ["table", "into", "view", "with", "macro", "function", "index", "on"].contains(before) { return nil }
            }
        }
        return (name, token.range)
    }

    /// The call whose parentheses `offset` is in: its name, and which argument the cursor
    /// is in (from 0), counted by the commas of that call alone. From the tokens of the
    /// statement before the cursor, so it costs nothing while typing. `nil` outside a call,
    /// in a string or comment, and in parentheses that are not a call's (`IN (`, a subquery).
    public static func enclosingCall(at offset: Int, in snapshot: SyntaxSnapshot, structure: any StatementStructure = TokenStatementStructure()) -> (name: String, range: UTF16Range, argument: Int)? {
        guard let statement = snapshot.statement(at: offset) ?? snapshot.statements.last(where: { $0.range.upperBound <= offset }), !EditorCommands.isInsideLiteral(offset, in: snapshot) else { return nil }
        let indexes = snapshot.tokenIndexes(in: statement.range.lowerBound..<max(statement.range.lowerBound, offset))
        var depth = 0, argument = 0
        var index = indexes.upperBound - 1
        while index >= indexes.lowerBound {
            let token = snapshot.tokens[index]
            if token.kind == .operator {
                // (Runs of punctuation are one token: character by character, from the right.)
                let characters = Array(snapshot.lexeme(token))
                for position in stride(from: characters.count - 1, through: 0, by: -1) where token.range.lowerBound + position < offset {
                    switch characters[position] {
                    case ")", "]", "}": depth += 1
                    case "[", "{": if depth == 0 { return nil } else { depth -= 1 }
                    case ",": if depth == 0 { argument += 1 }
                    case "(":
                        if depth > 0 { depth -= 1; continue }
                        guard position == 0, index > indexes.lowerBound, let call = call(at: snapshot.tokens[index - 1].range.lowerBound, in: snapshot, structure: structure) else { return nil }
                        return (call.name, call.range, argument)
                    default: break
                    }
                }
            } else if token.kind == .terminator {
                return nil
            }
            index -= 1
        }
        return nil
    }

    /// The name of the argument the cursor is in, when it is given by name: the word that
    /// starts the argument and has `=` or `:=` behind it (`read_csv('f', header = |`).
    public static func namedArgument(at offset: Int, in snapshot: SyntaxSnapshot) -> String? {
        guard let statement = snapshot.statement(at: offset) ?? snapshot.statements.last(where: { $0.range.upperBound <= offset }) else { return nil }
        let indexes = snapshot.tokenIndexes(in: statement.range.lowerBound..<max(statement.range.lowerBound, offset))
        var depth = 0
        var index = indexes.upperBound - 1
        while index >= indexes.lowerBound {
            let lexeme = snapshot.lexeme(snapshot.tokens[index])
            if snapshot.tokens[index].kind == .operator {
                if lexeme == ")" || lexeme == "]" { depth += 1 } else if lexeme == "[" { depth -= 1 } else if lexeme == "(" || lexeme == "," {
                    if lexeme == "(" , depth > 0 { depth -= 1 } else if depth == 0 {
                        // The argument starts behind this: a word and an assignment?
                        guard index + 2 < snapshot.tokens.count, index + 2 <= indexes.upperBound - 1 || index + 2 < indexes.upperBound else { return nil }
                        let word = snapshot.tokens[index + 1], sign = snapshot.lexeme(snapshot.tokens[index + 2])
                        return (word.kind == .identifier || word.kind == .keyword) && (sign == "=" || sign == ":=") ? snapshot.lexeme(word) : nil
                    }
                }
            }
            index -= 1
        }
        return nil
    }

    /// The part of a signature (`substr(string, start, length) → VARCHAR`) that is its
    /// `argument`-th parameter; the last one when there are fewer and it is variadic
    /// (`...`); `nil` when the signature has no such parameter.
    public static func parameter(_ argument: Int, of signature: String) -> NSRange? {
        let text = signature as NSString
        let open = text.range(of: "(")
        guard open.location != NSNotFound else { return nil }
        var depth = 0
        var start = open.location + 1
        var ranges: [NSRange] = []
        var index = start
        while index < text.length {
            let character = text.character(at: index)
            if character == 0x28 || character == 0x5B { depth += 1 } else if character == 0x5D { depth -= 1 } else if character == 0x29 {
                if depth == 0 { ranges.append(NSRange(location: start, length: index - start)); break }
                depth -= 1
            } else if character == 0x2C, depth == 0 {
                ranges.append(NSRange(location: start, length: index - start))
                start = index + 1
            }
            index += 1
        }
        func trimmed(_ range: NSRange) -> NSRange? {
            var range = range
            while range.length > 0, text.character(at: range.location) == 0x20 { range.location += 1; range.length -= 1 }
            while range.length > 0, text.character(at: range.location + range.length - 1) == 0x20 { range.length -= 1 }
            return range.length > 0 ? range : nil
        }
        if argument < ranges.count { return trimmed(ranges[argument]) }
        if let last = ranges.last, text.substring(with: last).contains("...") { return trimmed(last) }
        return nil
    }

    /// What the engine says about the function `name`: its suggestions for the name typed in
    /// a select list carry a signature and a description (the contract has no call for a
    /// function by name; one that gave all overloads would be better).
    public static func documentation(of name: String, range: UTF16Range, completion: any Completion) async -> FunctionDocumentation? {
        let text = "SELECT " + name
        let found = await completion.suggestions(for: text, cursor: (text as NSString).length, limit: 50)
        func bare(_ label: String) -> String { String(label.prefix { $0 != "(" }).trimmingCharacters(in: .whitespaces).lowercased() }
        let wanted = name.lowercased()
        let matches = found.filter { ($0.kind == .function || $0.kind == .tableFunction) && bare($0.label) == wanted }
        guard let best = matches.first(where: { $0.documentation?.isEmpty == false }) ?? matches.first else { return nil }
        guard best.detail?.isEmpty == false || best.documentation?.isEmpty == false else { return nil }
        return FunctionDocumentation(name: bare(best.label), signature: best.detail, text: best.documentation, range: range)
    }
}

/// The ways of calling a function, as DuckDB lists them (`Catalog.functions(named:)`), for
/// the card under its name and the line above the call that is being typed.
public enum FunctionSignatures {
    /// One way of calling, written out, with where each argument stands in the text.
    public struct Line: Equatable, Sendable {
        public var text: String
        /// The arguments by position; then, if there are any, the variadic rest.
        public var positional: [NSRange]
        /// The arguments by name (table functions).
        public var named: [String: NSRange]
    }

    /// `read_csv(path VARCHAR, header := BOOLEAN, delim := VARCHAR, …) → TABLE`
    public static func line(for signature: FunctionSignature, namedLimit: Int = 8) -> Line {
        var text = signature.name + "("
        var positional: [NSRange] = []
        var named: [String: NSRange] = [:]
        var first = true
        func add(_ piece: String) -> NSRange {
            if !first { text += ", " }
            first = false
            let start = (text as NSString).length
            text += piece
            return NSRange(location: start, length: (piece as NSString).length)
        }
        for parameter in signature.parameters { positional.append(add(parameter.type.map { "\(parameter.name) \($0)" } ?? parameter.name)) }
        if let varargs = signature.varargs { positional.append(add("... \(varargs)")) }
        for parameter in signature.namedParameters.prefix(namedLimit) { named[parameter.name.lowercased()] = add(parameter.type.map { "\(parameter.name) := \($0)" } ?? "\(parameter.name) :=") }
        if signature.namedParameters.count > namedLimit { _ = add("… \(signature.namedParameters.count - namedLimit) more") }
        text += ")" + (signature.returnType.map { " → \($0)" } ?? "")
        return Line(text: text, positional: positional, named: named)
    }

    /// Which way of calling fits the argument the cursor is in: the first that has such an
    /// argument (or takes any number), else the first.
    public static func fitting(_ argument: Int, among signatures: [FunctionSignature]) -> Int {
        signatures.firstIndex { argument < $0.parameters.count || $0.varargs != nil || (!$0.namedParameters.isEmpty && argument >= $0.parameters.count) } ?? 0
    }

    /// What to set in bold: the argument by position (the variadic rest for any further
    /// one), or the named one that is being written (`header = ` before the cursor).
    public static func strong(argument: Int, named: String?, in line: Line, of signature: FunctionSignature) -> NSRange? {
        if let named, let range = line.named[named.lowercased()] { return range }
        if argument < signature.parameters.count { return line.positional[argument] }
        return signature.varargs != nil ? line.positional.last : nil
    }

    /// The card under a function's name: every way of calling it, what it does, an example.
    public static func card(for signatures: [FunctionSignature], range: UTF16Range, limit: Int = 6) -> FunctionDocumentation? {
        guard let first = signatures.first else { return nil }
        var lines = signatures.prefix(limit).map { line(for: $0, namedLimit: 4).text }
        if signatures.count > limit { lines.append("… and \(signatures.count - limit) more") }
        var text = signatures.compactMap(\.description).first { !$0.isEmpty }
        if let example = signatures.flatMap(\.examples).first { text = [text, example].compactMap { $0 }.joined(separator: "\n") }
        if let from = first.extensionName, !from.isEmpty { text = [text, "From the \(from) extension."].compactMap { $0 }.joined(separator: "\n") }
        return FunctionDocumentation(name: first.name, signature: lines.joined(separator: "\n"), text: text, range: range)
    }
}

/// What a table or a column is, for the same card: from the catalog, with what COMMENT ON
/// said about it.
public struct NameDocumentation: Equatable, Sendable {
    public var card: FunctionDocumentation
    /// For a view: where its definition can be asked for (`Catalog.definition`).
    public var view: (database: String, schema: String, name: String)?

    public static func == (a: NameDocumentation, b: NameDocumentation) -> Bool {
        a.card == b.card && a.view?.database == b.view?.database && a.view?.schema == b.view?.schema && a.view?.name == b.view?.name
    }
}

public enum NameLookup {
    private static func unquoted(_ lexeme: String) -> String {
        lexeme.hasPrefix("\"") && lexeme.hasSuffix("\"") && lexeme.utf16.count >= 2 ? String(lexeme.dropFirst().dropLast()).replacingOccurrences(of: "\"\"", with: "\"") : lexeme
    }

    /// The table, view or column that the name at `offset` is: a table of the catalog where
    /// one is named (also by its alias in this statement), a column of the tables the
    /// statement reads from. `nil` for anything else (a function, an alias of an expression,
    /// a name nobody knows): better no card than a wrong one.
    public static func name(at offset: Int, in snapshot: SyntaxSnapshot, catalog: CatalogIndex) -> NameDocumentation? {
        guard !catalog.isEmpty, var index = snapshot.tokenIndex(at: offset, touchingEnd: true) else { return nil }
        let tokens = snapshot.tokens
        // Directly behind a word (before a dot, a comma): the word.
        if index > 0, tokens[index].range.lowerBound == offset, tokens[index - 1].range.upperBound == offset, tokens[index].kind != .identifier, tokens[index].kind != .keyword {
            index -= 1
        }
        func isWord(_ i: Int) -> Bool { i >= 0 && i < tokens.count && (tokens[i].kind == .identifier || tokens[i].kind == .keyword) }
        func isDot(_ i: Int) -> Bool { i >= 0 && i < tokens.count && tokens[i].kind == .operator && snapshot.lexeme(tokens[i]) == "." }
        func isOpen(_ i: Int) -> Bool { i >= 0 && i < tokens.count && tokens[i].kind == .operator && snapshot.lexeme(tokens[i]) == "(" }
        guard isWord(index), !isOpen(index + 1), let statement = snapshot.statement(at: tokens[index].range.lowerBound) else { return nil }
        // The dotted path the word is in.
        var first = index, last = index
        while isDot(first - 1), isWord(first - 2) { first -= 2 }
        while isDot(last + 1), isWord(last + 2), !isOpen(last + 3) { last += 2 }
        let path = stride(from: first, through: last, by: 2).map { unquoted(snapshot.lexeme(tokens[$0])) }
        let position = (index - first) / 2
        let word = path[position]
        let range = tokens[index].range
        let scope = StatementScope.tables(of: statement, in: snapshot)
        func same(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }
        func scoped(_ name: String) -> CatalogIndex.Entry? {
            guard let table = scope.first(where: { $0.alias.map { same($0, name) } ?? false }) ?? scope.first(where: { $0.alias == nil && same($0.name, name) }) else { return nil }
            return catalog.table(table.path)
        }
        func column(_ name: String, of entry: CatalogIndex.Entry) -> NameDocumentation? {
            guard let column = entry.table.columns.first(where: { same($0.name, name) }) else { return nil }
            let signature = "\(entry.table.name).\(column.name)  \(column.typeName)" + (column.isNullable ? "" : "  NOT NULL")
            return NameDocumentation(card: FunctionDocumentation(name: column.name, signature: signature, text: column.comment, range: range), view: nil)
        }
        func table(_ entry: CatalogIndex.Entry) -> NameDocumentation {
            let table = entry.table
            var facts = [table.kind == .view ? "view" : "table"]
            if let rows = table.estimatedRowCount { facts.append("~\(NumberFormatter.localizedString(from: NSNumber(value: rows), number: .decimal)) rows") }
            facts.append("\(table.columns.count) column\(table.columns.count == 1 ? "" : "s")")
            let shown = table.columns.prefix(12).map { "\($0.name) \($0.typeName)" }.joined(separator: ", ")
            let more = table.columns.count > 12 ? ", … and \(table.columns.count - 12) more" : ""
            let text = [table.comment, shown.isEmpty ? nil : shown + more].compactMap { $0 }.joined(separator: "\n")
            return NameDocumentation(card: FunctionDocumentation(name: table.name, signature: "\(entry.schema).\(table.name)  ·  " + facts.joined(separator: ", "), text: text.isEmpty ? nil : text, range: range),
                                     view: table.kind == .view ? (entry.database, entry.schema, table.name) : nil)
        }
        if position == path.count - 1 {
            if path.count == 1 {
                // An alias or a table of this statement; a column of one of them; a table anyone knows.
                if let entry = scoped(word) { return table(entry) }
                for source in scope {
                    if let entry = catalog.table(source.path), let found = column(word, of: entry) { return found }
                }
                // (Only where a table can stand: a column called like some table is not that table.)
                if index > 0, ["from", "join", "into", "update", "table", "describe", "summarize"].contains(snapshot.lexeme(tokens[index - 1]).lowercased()), let entry = catalog.table([word]) {
                    return table(entry)
                }
                return nil
            }
            // `alias.column`, `table.column`, or the last word of `schema.table`.
            if let entry = scoped(path[position - 1]) ?? (path.count == 3 || path.count == 4 ? catalog.table(Array(path.dropLast())) : nil), let found = column(word, of: entry) { return found }
            if let entry = catalog.table(path), scope.contains(where: { same($0.name, word) }) || index == last { return column(word, of: entry) ?? table(entry) }
            return nil
        }
        // A qualifier: the alias or table before the dot (or a schema: nothing to say).
        if let entry = scoped(word) { return table(entry) }
        if let entry = catalog.table(Array(path[0...position])), same(entry.table.name, word) { return table(entry) }
        return nil
    }

    /// The table or view of the catalog that the name at `offset` is (by its name or by its
    /// alias in the statement), for "go to definition".
    public static func table(at offset: Int, in snapshot: SyntaxSnapshot, catalog: CatalogIndex) -> CatalogIndex.Entry? {
        guard let found = name(at: offset, in: snapshot, catalog: catalog), found.card.signature?.contains("  ·  ") == true else { return nil }
        guard let statement = snapshot.statement(at: found.card.range.lowerBound) else { return nil }
        let scope = StatementScope.tables(of: statement, in: snapshot)
        let word = found.card.name
        if let scoped = scope.first(where: { $0.name.caseInsensitiveCompare(word) == .orderedSame }), let entry = catalog.table(scoped.path) { return entry }
        return catalog.table([word])
    }

    /// The card of a view with its query under it.
    public static func adding(definition: String?, to documentation: FunctionDocumentation) -> FunctionDocumentation {
        guard let definition = definition?.trimmingCharacters(in: .whitespacesAndNewlines), !definition.isEmpty else { return documentation }
        var result = documentation
        let short = definition.count > 400 ? String(definition.prefix(400)) + "…" : definition
        result.text = [documentation.text, short].compactMap { $0 }.joined(separator: "\n\n")
        return result
    }
}
