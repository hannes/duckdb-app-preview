// Where the cursor is, as far as suggestions are concerned: the word being typed, the name
// before a dot, the tables of the statement; and what the catalog knows of them.
import Foundation
import DuckDBEngine

public struct CompletionContext: Sendable, Equatable {
    public enum Place: Sendable, Equatable {
        /// SQL: names, functions, keywords.
        case code
        /// Inside a string literal that holds a path: files and directories only.
        case filePath
    }
    public var place: Place
    /// From the start of the word that is being typed (for a path: of its last component) to
    /// the cursor. Empty directly after a dot or a space.
    public var wordRange: UTF16Range
    public var word: String
    /// The names before the dot that precedes the word, outermost first: `["s", "t"]` for
    /// `s.t.co|`. Empty without a dot. Quotes are taken off.
    public var qualifier: [String]

    public var cursor: Int { wordRange.upperBound }

    private static func isWordUnit(_ unit: unichar) -> Bool {
        if unit == 0x5F { return true }
        guard let scalar = UnicodeScalar(unit) else { return true }
        return CharacterSet.alphanumerics.contains(scalar)
    }

    /// `nil` where nothing is to be suggested: in a comment, in a string that is not a path,
    /// in a number.
    public static func at(_ cursor: Int, in snapshot: SyntaxSnapshot) -> CompletionContext? {
        let text = snapshot.source
        let cursor = max(0, min(cursor, snapshot.length))
        if snapshot.isInComment(at: cursor) { return nil }
        if let string = snapshot.stringToken(at: cursor) {
            guard text.character(at: string.range.lowerBound) == 0x27 else { return nil }      // not $$ strings and the like
            let contentStart = string.range.lowerBound + 1
            let content = text.substring(with: NSRange(location: contentStart, length: cursor - contentStart))
            guard looksLikePath(content, before: string, in: snapshot) else { return nil }
            let lastSlash = (content as NSString).range(of: "/", options: .backwards)
            let start = lastSlash.location == NSNotFound ? contentStart : contentStart + lastSlash.location + 1
            return CompletionContext(place: .filePath, wordRange: start..<cursor,
                                     word: text.substring(with: NSRange(location: start, length: cursor - start)), qualifier: [])
        }
        var start = cursor
        while start > 0, isWordUnit(text.character(at: start - 1)) { start -= 1 }
        let word = text.substring(with: NSRange(location: start, length: cursor - start))
        // A number, or the digits behind a decimal point.
        if let first = word.utf16.first, first >= 0x30, first <= 0x39 { return nil }
        // A quoted name in the making ("my ta|): the engine quotes for itself; leave it alone.
        if let index = snapshot.tokenIndex(at: cursor, touchingEnd: true) {
            let token = snapshot.tokens[index]
            if token.kind == .identifier, text.character(at: token.range.lowerBound) == 0x22, cursor > token.range.lowerBound,
               cursor < token.range.upperBound || !SyntaxSnapshot.isClosed(quoted: snapshot.lexeme(token)) {
                return nil
            }
        }
        var qualifier: [String] = []
        var at = start
        while at > 0, text.character(at: at - 1) == 0x2E {
            // The name before the dot: a word, or a quoted name.
            let end = at - 1
            var nameStart = end
            if nameStart > 0, text.character(at: nameStart - 1) == 0x22 {
                nameStart -= 1
                // Back to the quote that opens it: a quote written twice on the way is a quote of the name.
                while true {
                    while nameStart > 0, text.character(at: nameStart - 1) != 0x22 { nameStart -= 1 }
                    guard nameStart > 1, text.character(at: nameStart - 2) == 0x22 else { break }
                    nameStart -= 2
                }
                guard nameStart > 0 else { break }
                nameStart -= 1
                qualifier.insert(text.substring(with: NSRange(location: nameStart + 1, length: end - nameStart - 2)).replacingOccurrences(of: "\"\"", with: "\"", options: .literal), at: 0)
            } else {
                while nameStart > 0, isWordUnit(text.character(at: nameStart - 1)) { nameStart -= 1 }
                guard nameStart < end else { break }
                let name = text.substring(with: NSRange(location: nameStart, length: end - nameStart))
                // `1.` is a number, not a name.
                if let first = name.utf16.first, first >= 0x30, first <= 0x39 { return nil }
                qualifier.insert(name, at: 0)
            }
            at = nameStart
        }
        return CompletionContext(place: .code, wordRange: start..<cursor, word: word, qualifier: qualifier)
    }

    /// A string is taken for a path when it starts like one, or stands where DuckDB reads a
    /// file name: after FROM, JOIN, TO, ATTACH, IMPORT, EXPORT, or as the first argument of a
    /// function that reads or lists files.
    private static func looksLikePath(_ content: String, before string: Token, in snapshot: SyntaxSnapshot) -> Bool {
        if content.hasPrefix("/") || content.hasPrefix("~") || content.hasPrefix("./") || content.hasPrefix("../") { return true }
        // Something with a scheme is not a file on this Mac.
        if content.contains("://") { return false }
        guard let index = snapshot.tokenIndex(at: string.range.lowerBound), index > 0 else { return false }
        let previous = snapshot.tokens[index - 1]
        let lexeme = snapshot.lexeme(previous).lowercased()
        if previous.kind == .keyword || previous.kind == .identifier {
            return ["from", "join", "to", "attach", "import", "export"].contains(lexeme)
        }
        if lexeme == "(", index > 1 {
            let function = snapshot.lexeme(snapshot.tokens[index - 2]).lowercased()
            return function.hasPrefix("read_") || function.hasSuffix("_scan") || ["glob", "sniff_csv", "parquet_metadata", "parquet_schema"].contains(function)
        }
        return false
    }

    /// Whether typing `inserted` opens the list by itself: a letter or underscore that starts
    /// or continues a word, a dot behind a name, a slash or a letter in a path.
    public func opensAutomatically(after inserted: String) -> Bool {
        guard inserted.utf16.count == 1, let unit = inserted.utf16.first else { return false }
        switch place {
        case .filePath:
            return unit == 0x2F || CompletionContext.isWordUnit(unit) || unit == 0x2E || unit == 0x7E
        case .code:
            if unit == 0x2E { return !qualifier.isEmpty && word.isEmpty }
            return CompletionContext.isWordUnit(unit) && !word.isEmpty
        }
    }
}

/// A table a statement reads from, and the name it goes by there.
public struct ScopedTable: Sendable, Equatable {
    /// As written, outermost first: `["main", "orders"]`.
    public var path: [String]
    public var alias: String?
    public var name: String { path.last ?? "" }
    public init(path: [String], alias: String? = nil) {
        self.path = path
        self.alias = alias
    }
}

public enum StatementScope {
    private static func unquoted(_ lexeme: String) -> String {
        lexeme.hasPrefix("\"") && lexeme.hasSuffix("\"") && lexeme.utf16.count >= 2 ? String(lexeme.dropFirst().dropLast()).replacingOccurrences(of: "\"\"", with: "\"") : lexeme
    }

    /// The tables named after FROM, JOIN, UPDATE and INTO in the statement, with their
    /// aliases, read off the tokens: no parser, so it works on half-typed text. Subqueries
    /// and table functions are passed over.
    public static func tables(of statement: StatementSpan, in snapshot: SyntaxSnapshot) -> [ScopedTable] {
        let indexes = snapshot.tokenIndexes(in: statement.range)
        let tokens = Array(snapshot.tokens[indexes]).filter { $0.kind != .comment }
        func lexeme(_ index: Int) -> String { snapshot.lexeme(tokens[index]) }
        var found: [ScopedTable] = []
        var index = 0
        func readTable() {
            // name(.name)* [AS] [alias]
            guard index < tokens.count, tokens[index].kind == .identifier else { return }
            var path = [unquoted(lexeme(index))]
            index += 1
            while index + 1 < tokens.count, lexeme(index) == ".", tokens[index + 1].kind == .identifier {
                path.append(unquoted(lexeme(index + 1)))
                index += 2
            }
            // A function call is not a table of the catalog: pass over its arguments and its alias.
            let isFunction = index < tokens.count && lexeme(index).hasPrefix("(")
            if isFunction {
                var depth = 0
                while index < tokens.count {
                    if tokens[index].kind == .operator {
                        for unit in lexeme(index).utf16 { if unit == 0x28 { depth += 1 } else if unit == 0x29 { depth -= 1 } }
                    }
                    index += 1
                    if depth <= 0 { break }
                }
            }
            var alias: String?
            defer { if !isFunction { found.append(ScopedTable(path: path, alias: alias)) } }
            if index < tokens.count, tokens[index].kind == .keyword, lexeme(index).lowercased() == "as" { index += 1 }
            if index < tokens.count, tokens[index].kind == .identifier {
                alias = unquoted(lexeme(index))
                index += 1
            }
        }
        while index < tokens.count {
            let token = tokens[index]
            let word = token.kind == .keyword || token.kind == .identifier ? lexeme(index).lowercased() : ""
            if ["from", "join", "update", "into"].contains(word) {
                index += 1
                readTable()
                // FROM a, b c, d
                while index + 1 < tokens.count, lexeme(index) == "," {
                    index += 1
                    let before = index
                    readTable()
                    if index == before { break }
                }
            } else {
                index += 1
            }
        }
        return found
    }
}

extension StatementScope {
    /// What a statement reads from, as text: the tokens of its first FROM clause, lower case,
    /// joined by spaces ("" without one). Two versions of a statement with the same sources
    /// have the same columns to choose from, whatever else was typed since.
    public static func sources(of statement: StatementSpan, in snapshot: SyntaxSnapshot) -> String {
        let tokens = Array(snapshot.tokens[snapshot.tokenIndexes(in: statement.range)]).filter { $0.kind != .comment }
        guard let start = tokens.firstIndex(where: { $0.kind == .keyword && snapshot.lexeme($0).lowercased() == "from" }) else { return "" }
        let stops: Set<String> = ["where", "group", "order", "limit", "having", "qualify", "window", "union", "intersect", "except", "select", "offset", "returning"]
        var parts: [String] = []
        var depth = 0
        for token in tokens[start...] {
            let lexeme = snapshot.lexeme(token)
            if token.kind == .operator {
                if lexeme == "(" { depth += 1 } else if lexeme == ")" {
                    depth -= 1
                    if depth < 0 { break }
                }
            } else if depth == 0, token.kind == .keyword, parts.count > 0, stops.contains(lexeme.lowercased()) {
                break
            }
            parts.append(token.kind == .string ? lexeme : lexeme.lowercased())
        }
        return parts.joined(separator: " ")
    }
}

/// The catalog as suggestions need it: tables by name, columns by table.
public struct CatalogIndex: Sendable {
    public struct Entry: Sendable, Equatable {
        public var database: String
        public var schema: String
        public var table: CatalogTable
    }
    public let snapshot: CatalogSnapshot
    private let byName: [String: [Entry]]
    private let schemas: [String: [Entry]]
    private let columnOwners: [String: [Entry]]

    public static let empty = CatalogIndex(CatalogSnapshot.empty)

    public init(_ snapshot: CatalogSnapshot) {
        self.snapshot = snapshot
        var byName: [String: [Entry]] = [:], schemas: [String: [Entry]] = [:], owners: [String: [Entry]] = [:]
        for database in snapshot.databases {
            for schema in database.schemas {
                for table in schema.tables {
                    let entry = Entry(database: database.name, schema: schema.name, table: table)
                    byName[table.name.lowercased(), default: []].append(entry)
                    schemas[schema.name.lowercased(), default: []].append(entry)
                    for column in table.columns { owners[column.name.lowercased(), default: []].append(entry) }
                }
            }
        }
        self.byName = byName
        self.schemas = schemas
        columnOwners = owners
    }

    public var isEmpty: Bool { byName.isEmpty }

    /// The table a path names (`orders`, `main.orders`, `db.main.orders`); the main
    /// database's first when a bare name is in several.
    public func table(_ path: [String]) -> Entry? {
        guard let name = path.last, let candidates = byName[name.lowercased()] else { return nil }
        let qualifiers = path.dropLast().map { $0.lowercased() }
        return candidates.first { entry in
            switch qualifiers.count {
            case 0: return true
            case 1: return entry.schema.lowercased() == qualifiers[0] || entry.database.lowercased() == qualifiers[0]
            default: return entry.schema.lowercased() == qualifiers[qualifiers.count - 1] && entry.database.lowercased() == qualifiers[qualifiers.count - 2]
            }
        }
    }

    public func tables(inSchema name: String) -> [Entry] { schemas[name.lowercased()] ?? [] }
    public func tables(withColumn name: String) -> [Entry] { columnOwners[name.lowercased()] ?? [] }

    public var allTables: [Entry] { byName.values.flatMap { $0 } }
}
