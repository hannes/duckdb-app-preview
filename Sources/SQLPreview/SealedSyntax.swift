// What the editor's formatter and colouring ask of DuckDB (the SQLSyntax contract), for text
// that somebody else wrote: a SQL file that Quick Look previews. The text is tokenized,
// parsed and laid out. It is never run, and nothing here can run it:
//
//   duckdb_v2_tokenize_sql   DuckDB's tokenizer: text in, tokens out.
//   duckdb_v2_parse_sql      DuckDB's parser: text in, a list of parsed statements out. Of
//                            each only its type is read, then it is destroyed. No statement
//                            handle is ever given to a function that prepares or executes.
//   SELECT duckdb_format_sql(?, MAP {...})                    DuckDB's formatter, and
//   SELECT start::VARCHAR, token_type, word FROM sql_tokenize(?)   the grammar's view of the tokens:
//                            two statements of ours whose text never changes. The file's
//                            text is the bound value of the one parameter: a VARCHAR that
//                            both functions read as characters.
//
// Those four are every call that sees the file's text. Besides that, and should any of it
// ever go wrong, both DuckDB instances (the one behind the tokenizer and parser, the one the
// two statements run on) are in memory, have external access off, no installing or loading
// of extensions, no file system at all, and a locked configuration; the process has
// registered neither httpfs nor the code that loads extensions (PreviewSupport); and the
// extension runs in the App Sandbox without the network.
//
// The answers are the ones the app's own syntax object gives (LocalSyntax in DuckDBEngine,
// which this cannot be: it belongs to the app's engine, shares a helper database with it and
// writes the text into its statements). The tests hold the two against each other.
import Foundation
internal import CDuckDB
import DuckDBEngine
import PreviewSupport
import Workbench

final class SealedSyntax: SQLSyntax, @unchecked Sendable {
    private var environment: duckdb_v2_environment_handle?
    private var instance: duckdb_v2_instance_handle?
    private var connection: duckdb_v2_connection_handle?
    private let helper: PreviewConnection
    /// One caller at a time (the formatter calls back into this while it is in a call).
    private let lock = NSRecursiveLock()
    private let clockLock = NSLock()
    private var deadline: Date?
    private var didRunOut = false

    /// What both instances are opened with.
    static let sealed: [(String, String)] = [
        ("threads", "1"), ("async_threads", "1"), ("memory_limit", "256MB"),
        ("autoinstall_known_extensions", "false"), ("autoload_known_extensions", "false"),
        ("allow_community_extensions", "false"), ("allow_unsigned_extensions", "false"),
        ("allow_extensions_metadata_mismatch", "false"), ("allow_persistent_secrets", "false"),
        ("enable_external_file_cache", "false"),
        // Folders that do not exist, in a place where nothing can be made.
        ("extension_directory", "/var/empty/no-extensions"), ("secret_directory", "/var/empty/no-secrets"),
        ("home_directory", "/var/empty/no-home"),
        // Nothing is spilled to disk (and with external access off this cannot be changed).
        ("temp_directory", ""),
        ("enable_external_access", "false"),
    ]
    /// What DuckDB only takes as a statement, in this order; the lock last.
    static let lockStatements = [
        "SET disabled_filesystems = 'LocalFileSystem'",
        "SET lock_configuration = true",
    ]
    /// What DuckDB must say of itself before any text is given to it. (It does not say which
    /// file systems are off; that the statement was taken is what there is.)
    static let wanted = ["enable_external_access": "false", "lock_configuration": "true", "autoinstall_known_extensions": "false",
                         "autoload_known_extensions": "false", "allow_unsigned_extensions": "false", "allow_community_extensions": "false",
                         "allow_persistent_secrets": "false", "temp_directory": ""]

    init() throws {
        guard PreviewDuckDB.registered else { throw SQLPreviewError.engine("DuckDB's grammar could not be registered.") }
        // The database of the two statements.
        guard let opened = PreviewConnection(settings: Self.sealed) else { throw SQLPreviewError.engine("DuckDB could not be started.") }
        helper = opened
        for statement in Self.lockStatements {
            if case .failure = opened.run(statement, reads: false) { throw SQLPreviewError.engine("DuckDB could not be locked down.") }
        }
        guard let found = opened.settings() else { throw SQLPreviewError.engine("DuckDB could not be locked down.") }
        for (name, value) in Self.wanted where found[name] != value { throw SQLPreviewError.engine("DuckDB is not locked down (\(name)).") }
        // The instance of the tokenizer and the parser: the same settings, the lock among them
        // (it has no statement to set it with, and none to change it with either). Errors as
        // JSON, as in the app. Without these options it is not made at all.
        var error: duckdb_v2_error_info_handle?
        guard duckdb_v2_environment_create(&environment, &error) == DUCKDB_V2_ERROR_NONE else {
            _ = duckdb_v2_error_info_destroy(&error)
            throw SQLPreviewError.engine("DuckDB's tokenizer could not be started.")
        }
        let options = [("errors_as_json", "true")] + Self.sealed + [("lock_configuration", "true")]
        let names = options.map { strdup($0.0) }, values = options.map { strdup($0.1) }
        defer { (names + values).forEach { free($0) } }
        var nameViews = zip(options, names).map { duckdb_v2_str(ptr: UnsafePointer($1), len: idx_t($0.0.utf8.count)) }
        var valueViews = zip(options, values).map { duckdb_v2_str(ptr: UnsafePointer($1), len: idx_t($0.1.utf8.count)) }
        guard duckdb_v2_instance_create_with_options(environment, &nameViews, &valueViews, idx_t(options.count), &instance, &error) == DUCKDB_V2_ERROR_NONE,
              duckdb_v2_connection_create(instance, &connection, &error) == DUCKDB_V2_ERROR_NONE else {
            _ = duckdb_v2_error_info_destroy(&error)
            _ = duckdb_v2_instance_destroy(&instance)
            _ = duckdb_v2_environment_destroy(&environment)
            throw SQLPreviewError.engine("DuckDB's tokenizer could not be started.")
        }
    }

    deinit {
        _ = duckdb_v2_connection_destroy(&connection)
        _ = duckdb_v2_instance_destroy(&instance)
        _ = duckdb_v2_environment_destroy(&environment)
    }

    // MARK: the time limit

    /// From now on, for `seconds`: after that the formatter's statements are interrupted, the
    /// parser says of everything that it does not parse, and nothing is formatted any more.
    func start(seconds: Double) {
        clockLock.lock(); deadline = Date().addingTimeInterval(seconds); didRunOut = false; clockLock.unlock()
    }
    /// Whether the time ran out since `start`.
    var ranOut: Bool { clockLock.lock(); defer { clockLock.unlock() }; return didRunOut }
    private var isLate: Bool {
        clockLock.lock(); defer { clockLock.unlock() }
        guard let deadline else { return false }
        if Date() >= deadline { didRunOut = true }
        return didRunOut
    }
    /// Safe from any thread: ends a statement of the helper that is running.
    func interrupt() {
        clockLock.lock(); didRunOut = true; clockLock.unlock()
        helper.interrupt()
    }

    // MARK: tokens

    func tokens(in text: String) -> [Token] {
        var copy = text
        let raw: [(kind: TokenKind, byte: Int, length: Int)] = copy.withUTF8 { bytes in
            lock.lock(); defer { lock.unlock() }
            var error: duckdb_v2_error_info_handle?
            var iterator: duckdb_v2_token_iterator_handle?
            var view = duckdb_v2_str(ptr: UnsafeRawPointer(bytes.baseAddress)?.assumingMemoryBound(to: CChar.self), len: idx_t(bytes.count))
            guard duckdb_v2_tokenize_sql(connection, &view, &iterator, &error) == DUCKDB_V2_ERROR_NONE else {
                _ = duckdb_v2_error_info_destroy(&error)
                return []
            }
            defer { _ = duckdb_v2_token_iterator_destroy(&iterator) }
            var out: [(kind: TokenKind, byte: Int, length: Int)] = []
            while true {
                var type = DUCKDB_V2_TOKEN_TYPE_INVALID
                var start: idx_t = 0, length: idx_t = 0
                guard duckdb_v2_token_iterator_next(iterator, &type, &start, &length, &error) == DUCKDB_V2_ERROR_NONE else {
                    _ = duckdb_v2_error_info_destroy(&error)
                    break
                }
                let kind: TokenKind
                switch type {
                case DUCKDB_V2_TOKEN_TYPE_KEYWORD: kind = .keyword
                case DUCKDB_V2_TOKEN_TYPE_IDENTIFIER: kind = .identifier
                case DUCKDB_V2_TOKEN_TYPE_STRING_LITERAL: kind = .string
                case DUCKDB_V2_TOKEN_TYPE_NUMBER_LITERAL: kind = .number
                case DUCKDB_V2_TOKEN_TYPE_OPERATOR: kind = .operator
                case DUCKDB_V2_TOKEN_TYPE_COMMENT: kind = .comment
                case DUCKDB_V2_TOKEN_TYPE_TERMINATOR: kind = .terminator
                default: return out      // the end of the input (or something this code does not know: stop)
                }
                out.append((kind, Int(start), Int(length)))
            }
            return out
        }
        guard !raw.isEmpty else { return [] }
        let map = Offsets(text)
        return raw.map { Token(kind: $0.kind, range: map.range(byte: $0.byte, length: $0.length)) }
    }

    func statements(in text: String) -> [StatementSpan] {
        SyntaxSnapshot.statements(of: tokens(in: text)[...], in: text as NSString, firstIndex: 0)
    }

    func statement(at offset: Int, in text: String) -> StatementSpan? {
        SyntaxSnapshot(text: text, tokens: tokens(in: text)).statement(at: offset)
    }

    // MARK: the parser

    /// The types of the statements in `text` as DuckDB numbers them, or that it does not parse.
    private func parse(_ text: String) -> (types: [UInt32], parses: Bool) {
        // (The parser takes a C string: what is behind a zero byte would not be seen.)
        guard !isLate, !text.utf8.contains(0) else { return ([], false) }
        lock.lock(); defer { lock.unlock() }
        var error: duckdb_v2_error_info_handle?
        var iterator: duckdb_v2_statement_iterator_handle?
        guard duckdb_v2_parse_sql(connection, text, false, &iterator, &error) == DUCKDB_V2_ERROR_NONE else {
            _ = duckdb_v2_error_info_destroy(&error)
            return ([], false)
        }
        defer { _ = duckdb_v2_statement_iterator_destroy(&iterator) }
        var types: [UInt32] = []
        while true {
            var parsed: duckdb_v2_sql_statement_handle?
            guard duckdb_v2_statement_iterator_next(iterator, &parsed, &error) == DUCKDB_V2_ERROR_NONE else {
                _ = duckdb_v2_error_info_destroy(&error)
                return (types, false)
            }
            guard parsed != nil else { break }
            var type = DUCKDB_V2_STATEMENT_TYPE_INVALID
            if duckdb_v2_sql_statement_get_type(parsed, &type, &error) != DUCKDB_V2_ERROR_NONE { _ = duckdb_v2_error_info_destroy(&error) }
            _ = duckdb_v2_sql_statement_destroy(&parsed)
            types.append(type.rawValue)
        }
        return (types, true)
    }

    /// DuckDB's number of the statement's type, as a name: enough to say whether two texts
    /// are the same kind of statement, which is all that is asked here.
    func kind(of statement: String) -> StatementKind {
        let parsed = parse(statement)
        guard parsed.parses, parsed.types.count == 1 else { return .invalid }
        return .other(String(parsed.types[0]))
    }

    /// Whether the text parses; the parser's words are not shown by a preview and are not kept.
    func syntaxError(in text: String) -> SQLError? {
        parse(text).parses ? nil : SQLError(kind: .syntax, type: "Parser", message: "The text does not parse.")
    }

    // MARK: the formatter and the grammar's tokens

    func format(_ text: String, options: FormatOptions) -> FormatOutcome { format(text, options: options, allowUnparsed: false) }

    /// As the app's: statement by statement through `duckdb_format_sql`; a statement whose
    /// result has other tokens, does not parse any more or is another kind of statement
    /// stays as it is.
    func format(_ text: String, options: FormatOptions, allowUnparsed: Bool) -> FormatOutcome {
        var outcome = FormatOutcome(text: text)
        var result = text as NSString
        // (Only numbers and one of three words of ours go into the statement's text.)
        let width = options.inlineThreshold.map { ", 'inline_threshold': '\(max(0, min(10_000, $0)))'" } ?? ""
        let sql = "SELECT duckdb_format_sql(?, MAP {'keyword_case': '\(options.keywordCase.rawValue)', 'indent_size': '\(max(0, min(16, options.indentSize)))'\(width)})"
        for span in statements(in: text).reversed() {
            let parses = syntaxError(in: span.text) == nil
            if !parses {
                outcome.errors.insert(SQLError(kind: .syntax, type: "Parser", message: "The text does not parse.", range: span.range), at: 0)
                if !allowUnparsed { continue }
            }
            guard let formatted = fixed(sql, span.text)?.first?.first ?? nil, sameTokens(span.text, formatted),
                  !parses || (syntaxError(in: formatted) == nil && kind(of: formatted) == kind(of: span.text)) else {
                outcome.skipped.insert(span.index, at: 0)
                continue
            }
            result = result.replacingCharacters(in: NSRange(span.range), with: formatted) as NSString
        }
        outcome.text = result as String
        return outcome
    }

    /// The formatter may move white space and change the case of keywords, nothing else:
    /// the tokens that are not comments are the same, in the same order.
    private func sameTokens(_ a: String, _ b: String) -> Bool {
        func code(_ text: String) -> [(kind: TokenKind, text: String, range: UTF16Range)] {
            let string = text as NSString
            return tokens(in: text).filter { $0.kind != .comment }.map { ($0.kind, string.substring(with: NSRange($0.range)), $0.range) }
        }
        let left = code(a), right = code(b)
        guard left.count == right.count else { return false }
        // A number with something written right behind it (0x1F is two tokens to the
        // tokenizer and one number to the parser): a space between them makes another statement.
        for index in left.indices.dropLast() where left[index].kind == .number && left[index].range.upperBound == left[index + 1].range.lowerBound
            && [.identifier, .keyword, .number].contains(left[index + 1].kind) {
            if right[index].range.upperBound != right[index + 1].range.lowerBound { return false }
        }
        return zip(left, right).allSatisfy { l, r in l.text == r.text || (l.kind == .keyword || r.kind == .keyword) && l.text.lowercased() == r.text.lowercased() }
    }

    func semanticTokens(in text: String) -> [SemanticToken] {
        // (Nested deeper than the grammar answers about in time, which no interrupt ends: not asked, GrammarReach.)
        guard GrammarReach.isWithin(text), let rows = fixed("SELECT start::VARCHAR, token_type, word FROM sql_tokenize(?) ORDER BY start", text), !rows.isEmpty else { return [] }
        let map = Offsets(text)
        return rows.compactMap { row in
            guard row.count == 3, let start = row[0].flatMap({ Int($0) }), let type = row[1], let word = row[2] else { return nil }
            return SemanticToken(role: Self.role(type), range: map.range(byte: start, length: word.utf8.count))
        }
    }

    /// One of the two statements, with the text as its bound value; nil when the time is up
    /// or DuckDB does not answer.
    private func fixed(_ sql: String, _ text: String) -> [[String?]]? {
        guard !isLate else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard case .success(let rows) = helper.run(sql, binding: [text]) else { return nil }
        return rows
    }

    static func role(_ type: String) -> SemanticToken.Role {
        switch type {
        case "KEYWORD": return .keyword
        case "COLUMN_NAME": return .column
        case "TABLE_NAME": return .table
        case "SCHEMA_NAME": return .schema
        case "CATALOG_NAME": return .catalog
        case "SCALAR_FUNCTION": return .function
        case "TABLE_FUNCTION": return .tableFunction
        case "PRAGMA_FUNCTION": return .pragma
        case "TYPE_NAME": return .type
        case "SETTING_NAME": return .setting
        case "STRING_LITERAL": return .string
        case "NUMBER_LITERAL": return .number
        case "OPERATOR": return .operator
        case "COMMENT": return .comment
        case "TERMINATOR": return .terminator
        default: return .identifier
        }
    }

    // MARK: for the tests and the checks

    /// Runs a statement of the caller's on the locked database and returns DuckDB's refusal,
    /// or nil when DuckDB ran it. Never used by the preview.
    func refusal(of statement: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        if case .failure(let failed) = helper.run(statement, reads: false) { return failed.message }
        return nil
    }

    /// Everything a statement could have changed in the locked database, as one text: its
    /// databases, schemas, tables, views, macros, secrets, variables, prepared statements,
    /// how many functions and types there are, and every setting.
    func state() -> String? {
        lock.lock(); defer { lock.unlock() }
        let parts = [
            "SELECT 'database ' || database_name || ' ' || coalesce(path, '') FROM duckdb_databases() ORDER BY ALL",
            "SELECT 'schema ' || database_name || '.' || schema_name FROM duckdb_schemas() ORDER BY ALL",
            "SELECT 'table ' || database_name || '.' || schema_name || '.' || table_name FROM duckdb_tables() ORDER BY ALL",
            "SELECT 'view ' || database_name || '.' || schema_name || '.' || view_name FROM duckdb_views() WHERE NOT internal ORDER BY ALL",
            "SELECT 'function ' || function_name FROM duckdb_functions() WHERE NOT internal ORDER BY ALL",
            "SELECT 'secret ' || name FROM duckdb_secrets() ORDER BY ALL",
            "SELECT 'variable ' || name FROM duckdb_variables() ORDER BY ALL",
            // (Not the one this very statement is, which the C API names by itself.)
            "SELECT 'prepared ' || name FROM duckdb_prepared_statements() WHERE NOT starts_with(name, 'duckdb_prepare_internal') ORDER BY ALL",
            // (Which extensions are loaded DuckDB only says after looking into its extension
            // folder, which this database may not do. An extension that is loaded brings
            // functions, settings or types.)
            "SELECT 'functions ' || count(*)::VARCHAR FROM duckdb_functions()",
            "SELECT 'types ' || count(*)::VARCHAR FROM duckdb_types()",
            "SELECT 'setting ' || name || ' = ' || coalesce(value, '') FROM duckdb_settings() ORDER BY ALL",
        ]
        var lines: [String] = []
        for part in parts {
            guard case .success(let rows) = helper.run(part) else { return nil }
            lines.append(contentsOf: rows.compactMap { $0.first ?? nil })
        }
        return lines.joined(separator: "\n")
    }
}

/// Between DuckDB's offsets (bytes of UTF-8) and the contract's (UTF-16 code units).
private struct Offsets {
    /// For every byte offset, and the end: the UTF-16 offset (inside a character: its start).
    private let utf16: [Int32]

    init(_ text: String) {
        var map = [Int32]()
        map.reserveCapacity(text.utf8.count + 1)
        var unit: Int32 = 0
        for scalar in text.unicodeScalars {
            for _ in 0..<UTF8.width(scalar) { map.append(unit) }
            unit += Int32(UTF16.width(scalar))
        }
        map.append(unit)
        utf16 = map
    }

    func range(byte: Int, length: Int) -> UTF16Range {
        let start = Int(utf16[max(0, min(byte, utf16.count - 1))])
        return start..<max(start, Int(utf16[max(0, min(byte + length, utf16.count - 1))]))
    }
}
