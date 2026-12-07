// SQL text: tokens, statements, statement kinds, errors with their place in the text.
import Foundation

/// The lexical class of a token, as DuckDB's own tokenizer reports it.
public enum TokenKind: String, Sendable, CaseIterable {
    case keyword, identifier, string, number, `operator`, comment
    /// The semicolon that ends a statement.
    case terminator
}

public struct Token: Sendable, Equatable {
    public var kind: TokenKind
    /// UTF-16 range in the text that was tokenized. White space is not a token.
    public var range: UTF16Range
    public init(kind: TokenKind, range: UTF16Range) {
        self.kind = kind
        self.range = range
    }
}

/// One statement of a text that may hold several.
public struct StatementSpan: Sendable, Equatable {
    /// Position among the statements of the text, from 0.
    public var index: Int
    /// From the statement's first token to its last, without the semicolon and without
    /// comments before or after it.
    public var range: UTF16Range
    /// The text in `range`.
    public var text: String
    public init(index: Int, range: UTF16Range, text: String) {
        self.index = index
        self.range = range
        self.text = text
    }
}

/// What a statement is, from the parser alone (nothing is bound, nothing runs).
public enum StatementKind: Sendable, Equatable {
    /// Returns rows and changes nothing by itself: SELECT, FROM, WITH ... SELECT, VALUES, TABLE,
    /// DESCRIBE, SHOW, SUMMARIZE.
    case select
    case insert, update, delete, merge
    case create, drop, alter
    case copy, export
    case attach, detach
    /// SET, RESET and USE.
    case set
    case pragma, call
    case explain
    /// BEGIN, COMMIT, ROLLBACK.
    case transaction
    /// INSTALL and LOAD.
    case load
    case updateExtensions
    case prepare, execute
    case vacuum, analyze
    /// One statement that DuckDB expands into several (PIVOT with a dynamic column list).
    case multi
    /// A kind the engine has no case for; DuckDB's name of it.
    case other(String)
    /// The text does not parse.
    case invalid

    /// Whether running it can change the catalog (tables, views, schemas, attached databases,
    /// the current schema).
    public var mayChangeCatalog: Bool {
        switch self {
        case .create, .drop, .alter, .attach, .detach, .set, .copy, .export, .multi, .call, .pragma, .transaction, .load, .other, .execute:
            return true
        case .select, .insert, .update, .delete, .merge, .explain, .updateExtensions, .prepare, .vacuum, .analyze, .invalid:
            return false
        }
    }
}

/// Answers about SQL text that need no database. Nothing here blocks: all of it is fine on the
/// main thread for every keystroke (measured: 0.2 ms to tokenize 18 KB).
public protocol SQLSyntax: AnyObject, Sendable {
    /// The tokens of `text` in order, for colouring. Never fails: malformed SQL still has tokens.
    /// An unterminated string or comment is one token that runs to the end of the text.
    func tokens(in text: String) -> [Token]

    /// The statements of `text`, split at the semicolons the tokenizer reports (a semicolon
    /// inside a string or comment does not split). Works on text that does not parse.
    func statements(in text: String) -> [StatementSpan]

    /// The statement the cursor is in or directly behind (so that a cursor after the last
    /// character of a statement, or after its semicolon on the same line, still means that
    /// statement). `nil` when the text holds no statement.
    func statement(at offset: Int, in text: String) -> StatementSpan?

    /// What one statement is, from the parser alone. `.invalid` when it does not parse or when
    /// `statement` holds more than one.
    func kind(of statement: String) -> StatementKind

    /// The parser's complaint about `text`, if it has one: syntax errors only, found without a
    /// database. `nil` when the text parses.
    func syntaxError(in text: String) -> SQLError?

    /// The text laid out by DuckDB's own formatter (`duckdb_format_sql`): keywords in upper
    /// case (or lower), a clause to a line, long conditions one to a line; names, literals
    /// and comments as they were; FROM-first statements stay FROM-first. Statement by
    /// statement: one that does not parse is left exactly as it is and reported in
    /// `FormatOutcome.errors`, and the others are formatted all the same. Never throws,
    /// whatever the text. Formatting what was formatted changes nothing. About half a
    /// millisecond for a statement.
    func format(_ text: String, options: FormatOptions) -> FormatOutcome

    /// The same, and with `allowUnparsed` a statement that does not parse (yet) is laid out
    /// as well, token by token, as DuckDB's formatter does for any text: for formatting
    /// while somebody types. Such a statement is still listed in `errors`; it is kept as it
    /// was only when the formatter's output does not have the same tokens (`skipped`).
    /// `ARCHITECTURE.md` lists what the formatter does with unfinished text.
    func format(_ text: String, options: FormatOptions, allowUnparsed: Bool) -> FormatOutcome

    /// The tokens with what DuckDB's grammar takes each name for: a column, a table, a
    /// function, a setting (`sql_tokenize` of the autocomplete extension, which matches the
    /// text against the grammar, also when the text is not finished). For colouring names by
    /// their role. Where the text does not fit the grammar, names are plain identifiers.
    /// About 0.2 ms for a statement.
    func semanticTokens(in text: String) -> [SemanticToken]

    /// Where the cursor is, as far as DuckDB says for text that is not finished: what kinds
    /// of thing its grammar expects there (from `sql_auto_complete` on the text before the
    /// cursor), the clause and the function call the cursor is in, and the names before a
    /// dot (from the grammar's tokens before the cursor). See `CursorContext` for what each
    /// part can be trusted for. About 1 ms.
    func context(in text: String, at cursor: Int) -> CursorContext

    /// DuckDB's parse tree of ONE statement, with places in the text; `nil` when the
    /// statement does not parse or is not a query (DuckDB serialises queries only). See
    /// `SyntaxNode` for which places are DuckDB's and which are worked out.     /// for a statement of a few lines; the last statements asked for are remembered.
    func tree(of statement: String) -> SyntaxTree?
}

/// A token and its part in the statement.
public struct SemanticToken: Sendable, Equatable {
    public enum Role: String, Sendable, CaseIterable {
        case keyword, identifier, column, table, schema, catalog, function, tableFunction, type, setting, pragma, string, number, `operator`, comment, terminator
    }
    public var role: Role
    public var range: UTF16Range
    public init(role: Role, range: UTF16Range) { self.role = role; self.range = range }
}

/// What is known about the place of the cursor in a statement that may be half typed.
public struct CursorContext: Sendable, Equatable {
    /// What DuckDB's grammar would take next at the cursor. This part is DuckDB's own answer.
    public enum Position: String, Sendable {
        /// Nothing but keywords fit: the start of a statement, or a place where a clause begins.
        case keyword
        /// An expression: a column, a function, a value (a select list, WHERE, ON, GROUP BY, an
        /// argument: DuckDB does not say which; `clause` and `function` do, from the tokens).
        case expression
        /// A table, a view or a table function (after FROM, JOIN).
        case relation
        /// The name of a table, schema or database, and no function (INSERT INTO, USE).
        case name
        case type
        case setting
        case pragma
        /// Inside a string that stands where a file does.
        case file
        /// DuckDB had nothing to offer (inside a comment, in an alias, in text it cannot follow).
        case unknown
    }
    public struct FunctionCall: Sendable, Equatable {
        public var name: String
        /// The argument the cursor is in, from 0.
        public var argument: Int
        public var isTableFunction: Bool
        /// The name's place in the text.
        public var nameRange: UTF16Range
        public init(name: String, argument: Int, isTableFunction: Bool, nameRange: UTF16Range) {
            self.name = name; self.argument = argument; self.isTableFunction = isTableFunction; self.nameRange = nameRange
        }
    }
    public var position: Position
    /// DuckDB's words for the kinds of suggestion it has at the cursor: "column", "table",
    /// "scalar_function", "table_function", "keyword", "type", "setting", "file_name", ...
    public var expected: [String]
    /// The word that is being typed: what a suggestion would replace (empty at the cursor
    /// when no word has been begun). DuckDB's answer.
    public var wordRange: UTF16Range
    /// The clause the cursor is in, at its own level of parentheses, in upper case: "SELECT",
    /// "FROM", "WHERE", "GROUP BY", "ORDER BY", "HAVING", "ON", "SET", "VALUES", ...; `nil`
    /// before any. Worked out from the keywords before the cursor (DuckDB's grammar says
    /// which words are keywords there and which are names), not given by DuckDB as such.
    public var clause: String?
    /// The innermost call whose parentheses the cursor is in; worked out the same way.
    public var function: FunctionCall?
    /// The names before the dot at the cursor: `["c"]` for `c.` and `c.na`, `["db", "main"]` for `db.main.`.
    public var qualifier: [String]
    public var isInString: Bool
    public var isInComment: Bool
    /// How many parentheses are open at the cursor.
    public var depth: Int

    public init(position: Position = .unknown, expected: [String] = [], wordRange: UTF16Range, clause: String? = nil, function: FunctionCall? = nil,
                qualifier: [String] = [], isInString: Bool = false, isInComment: Bool = false, depth: Int = 0) {
        self.position = position; self.expected = expected; self.wordRange = wordRange; self.clause = clause; self.function = function
        self.qualifier = qualifier; self.isInString = isInString; self.isInComment = isInComment; self.depth = depth
    }
}

public struct FormatOptions: Sendable, Equatable {
    public enum KeywordCase: String, Sendable { case upper, lower, preserve }
    public var keywordCase: KeywordCase
    /// Spaces per level of indentation.
    public var indentSize: Int
    /// How long a clause may be and still stand on one line (DuckDB's `inline_threshold`:
    /// a select list or a condition longer than this is broken up, one item to a line);
    /// `nil` for DuckDB's own.
    public var inlineThreshold: Int?
    public init(keywordCase: KeywordCase = .upper, indentSize: Int = 4, inlineThreshold: Int? = nil) {
        self.keywordCase = keywordCase; self.indentSize = indentSize; self.inlineThreshold = inlineThreshold
    }
    public static let standard = FormatOptions()
}

public struct FormatOutcome: Sendable, Equatable {
    /// The whole text, with every statement that could be formatted, formatted.
    public var text: String
    /// The statements that were left as they are because they do not parse, each with its
    /// range in the text that was passed in.
    public var errors: [SQLError]
    /// Statements (by index) that parse but were left alone because the formatter's output
    /// did not have the same tokens as the input: a guard that should never be needed.
    public var skipped: [Int]
    public init(text: String, errors: [SQLError] = [], skipped: [Int] = []) { self.text = text; self.errors = errors; self.skipped = skipped }
}

public extension SQLSyntax {
    func format(_ text: String, options: FormatOptions) -> FormatOutcome { FormatOutcome(text: text) }
    func semanticTokens(in text: String) -> [SemanticToken] {
        tokens(in: text).map { SemanticToken(role: SemanticToken.Role(rawValue: $0.kind.rawValue) ?? .identifier, range: $0.range) }
    }
    func context(in text: String, at cursor: Int) -> CursorContext { CursorContext(wordRange: cursor..<cursor) }
    func tree(of statement: String) -> SyntaxTree? { nil }
    func format(_ text: String) -> FormatOutcome { format(text, options: .standard) }
    func format(_ text: String, options: FormatOptions, allowUnparsed: Bool) -> FormatOutcome { format(text, options: options) }
}

/// An error DuckDB reported for a statement.
public struct SQLError: Error, Sendable, Equatable, CustomStringConvertible {
    public enum Kind: String, Sendable {
        /// The text is not SQL DuckDB understands.
        case syntax
        /// A name does not resolve, types do not fit, a function does not exist.
        case binding
        /// A table, schema, database or other entry is missing or exists already.
        case catalog
        /// A value could not be converted, or a computation failed, while running.
        case execution
        /// A file or the network.
        case io
        /// A constraint, or a conflict between transactions.
        case constraint
        /// The transaction was aborted by an earlier error: ROLLBACK is the only way on.
        case transactionAborted
        /// An extension is needed that is not installed (`missingExtension` names it).
        case missingExtension
        /// The engine ran out of memory or disk.
        case resources
        case other
    }
    /// The cases a window words in its own way, whatever DuckDB's message says; everything
    /// else is `.other`, and DuckDB's message is the thing to show.
    public enum Cause: Sendable, Equatable {
        /// One file, named without a pattern, is not there (the path as the statement or
        /// DuckDB names it; a database file to ATTACH as well).
        case fileNotFound(String)
        /// A pattern (`*`, `?`, `[`) that no file matches (the pattern).
        case noFilesMatch(String)
        /// The file is there and may not be read: its permissions, or macOS has not been
        /// allowed to let the app into that folder (the path).
        case permissionDenied(String)
        /// An extension is needed that is not installed or loaded (its name; also in
        /// `missingExtension`, and `kind` is `.missingExtension`).
        case missingExtension(String)
        /// In a read-only run: `read_text` or `read_blob` would read a file whole that is
        /// larger than `RunOptions.maxTextFileBytes` (the file, its size and the limit, in
        /// bytes). Nothing was read. Not a refusal of a write (`isReadOnlyRefusal` is false).
        case fileTooLargeToRead(path: String, size: Int, limit: Int)
        /// In a read-only run with a cap (`RunOptions.maxTextFileBytes`): `read_text` or
        /// `read_blob` would read files whole whose sizes cannot be known before the
        /// statement runs: the location is not a value of its own, such as the parameter of
        /// a table macro (the location as it is written). Nothing was read. The way out is a location
        /// that is a string or a pattern. Not a refusal of a write.
        case fileSizeUnknown(location: String)
        case other
    }
    public var kind: Kind
    /// DuckDB's own name of the error type, as its command line client prints it before
    /// " Error:": "Parser", "Binder", "Catalog", "Conversion", "IO", "Invalid Input",
    /// "Constraint", "Out of Range", ... Empty for an error that is the engine's own.
    public var type: String
    /// DuckDB's finer class when it gives one: "SYNTAX_ERROR", "COLUMN_NOT_FOUND",
    /// "MISSING_ENTRY", "NO_MATCHING_FUNCTION", ...
    public var subtype: String?
    /// The message without the type prefix. May have several lines; DuckDB's hints
    /// ("Did you mean ...?") are part of it.
    public var message: String
    /// Where in the text that was passed in, when DuckDB says so: underline this.
    public var range: UTF16Range?
    /// The extension to install, for `.missingExtension`.
    public var missingExtension: String?
    /// Which of the usual causes it is, for a window that has words (and a button) of its own.
    public var cause: Cause
    /// The name that did not resolve, when DuckDB says which: a column, a table, a function.
    public var name: String?
    /// What DuckDB offers instead, in its order: the columns that are there ("Candidate
    /// bindings"), the table it thinks was meant ("Did you mean"), the ways a function can be
    /// called (one signature each). Empty when it offers nothing. They are in `message` too.
    public var candidates: [String]
    /// The line of the statement the error is in, with a caret line under `range`, as the
    /// command line client prints it: "LINE 2: FROM nope" and, below, spaces and "^^^^". The
    /// line number counts in the text that was passed in. `nil` when there is no place.
    public var lineContext: String?

    public init(kind: Kind, type: String, subtype: String? = nil, message: String, range: UTF16Range? = nil, missingExtension: String? = nil,
                cause: Cause? = nil, name: String? = nil, candidates: [String] = [], lineContext: String? = nil) {
        self.kind = kind
        self.type = type
        self.subtype = subtype
        self.message = message
        self.range = range
        self.missingExtension = missingExtension
        self.cause = cause ?? missingExtension.map { .missingExtension($0) } ?? .other
        self.name = name
        self.candidates = candidates
        self.lineContext = lineContext
    }

    /// "Binder Error: Referenced column ..." as the command line client would print it.
    public var description: String { type.isEmpty ? message : "\(type) Error: \(message)" }

    /// The error as DuckDB's command line client prints it, for handing back to a language
    /// model that wrote the statement: type and message (with DuckDB's candidates and hints),
    /// an empty line, the line of the statement and a caret under the place:
    ///
    ///     Binder Error: Referenced column "amount" not found in FROM clause!
    ///     Candidate bindings: "amount_usd", "customer", "day"
    ///
    ///     LINE 1: SELECT amount FROM sales
    ///                    ^^^^^^
    ///
    /// Without a place it is `description`.
    public var modelFeedback: String { lineContext.map { description + "\n\n" + $0 } ?? description }

    /// The same error with `lineContext` made from `range` in `sql`, the text the range is
    /// in. The engine does this for every error of `run`, `check` and `preview`.
    public func withLineContext(in sql: String) -> SQLError {
        var error = self
        error.lineContext = range.flatMap { SQLError.lineContext(of: $0, in: sql) }
        return error
    }

    /// "LINE n: <the line>" and a line of carets under `range` (at least one, and no further
    /// than the line goes). A line of more than 160 characters is cut around the place, with
    /// "..." where something was left out, as DuckDB does.
    public static func lineContext(of range: UTF16Range, in sql: String) -> String? {
        let text = sql as NSString
        guard range.lowerBound >= 0, range.lowerBound <= text.length else { return nil }
        let start = text.lineRange(for: NSRange(location: range.lowerBound, length: 0))
        var lineNumber = 1
        text.substring(to: start.location).unicodeScalars.forEach { if $0 == "\n" { lineNumber += 1 } }
        var line = text.substring(with: start)
        while let last = line.unicodeScalars.last, last == "\n" || last == "\r" { line.unicodeScalars.removeLast() }
        // Columns in characters, as they are printed.
        let lineLength = (line as NSString).length
        let from = min(range.lowerBound - start.location, lineLength)
        let to = min(max(range.upperBound - start.location, from), lineLength)
        var column = (line as NSString).substring(to: from).count
        let width = max(1, (line as NSString).substring(with: NSRange(location: from, length: to - from)).count)
        var shown = Array(line)
        if shown.count > 160 {
            let first = max(0, min(column - 60, shown.count - 140))
            let last = min(shown.count, first + 140)
            let head = first > 0 ? "..." : "", tail = last < shown.count ? "..." : ""
            shown = Array(head) + shown[first..<last] + Array(tail)
            column = column - first + head.count
        }
        let label = "LINE \(lineNumber): "
        let carets = String(repeating: "^", count: max(1, min(width, max(1, shown.count - column))))
        return label + String(shown) + "\n" + String(repeating: " ", count: label.count + column) + carets
    }
}
