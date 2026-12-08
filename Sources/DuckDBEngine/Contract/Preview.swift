// The rules of live querying, as one value that the engine enforces.
import Foundation

/// Whether statements that read remote files are previewed while typing.
public enum RemotePreviewMode: String, Sendable, CaseIterable {
    /// Previewed like local ones (the default): what was read is cached by the instance.
    case on
    /// Not previewed until the user has agreed: `preview` answers `.remoteNeedsConsent`; ask,
    /// then preview with a policy that says `.on`.
    case ask
    /// Never previewed by typing; ⌘↵ runs them.
    case off
}

/// A string in a statement that names something remote.
public struct RemoteSource: Sendable, Equatable {
    /// The scheme that was recognised, as in `PreviewPolicy.remoteSchemes`: "https://", "s3://".
    public var scheme: String
    /// The text of the literal without its quotes.
    public var location: String
    /// The literal with its quotes, in the statement. A preview should wait while the cursor is inside it.
    public var range: UTF16Range
    /// The location is a pattern (`*`, `?`, `[`) or ends in `/`: reading it lists a bucket or a directory first.
    public var isListing: Bool
    /// It names a server that would run a query of its own (MotherDuck, Postgres, ...), not a file.
    public var isServer: Bool
}

/// What may run by itself while somebody types, and how much of it.
///
/// The rules exist because of what was measured in DuckDB 2.0.1:
///   - preparing a statement is not free of side effects: a statement that reads an https URL
///     makes a request when it is PREPARED;
///   - a read-only transaction is no guard against files: COPY ... TO still wrote one inside it;
///   - an error while a statement runs, and an interrupt, end an open transaction (errors of
///     the parser and binder do not, with `InstanceOptions.keepTransactionOnSyntaxErrors`).
/// So a statement is looked at as text first, and only what passes is handed to the database.
///
/// In order, for one statement:
///   1. it must be exactly one statement, and the parser must call it `.select`;
///   2. no string literal in it may name a server (`serverSchemes`: MotherDuck, Postgres, ...),
///      and it must not read a table of an attached database that is not DuckDB's own: a
///      preview there is a query on somebody's server;
///   3. no function in `deniedFunctions` may be called in it (a name with a parenthesis
///      after it, whatever comments stand between), and no function of `fileFunctions` with a
///      location that is not written out as a string; the engine adds what the database
///      says: functions with side effects, table functions that are not known to only read,
///      and views and macros that reach any of these;
///   4. remote FILES (`remoteSchemes`: https, s3, ...) are previewed according to
///      `remotePreviews`. What a preview reads of them is kept by the instance
///      (`InstanceOptions.remoteFileCache`), so that the previews that follow, with another
///      filter or other columns, transfer nothing (measured: after the first preview of a
///      Parquet file, each variation cost one HEAD request per file and no data). A location
///      with a pattern (`s3://bucket/*.parquet`) is not previewed by typing: listing is the
///      expensive part and cannot be bounded;
///   5. the session must not be inside a transaction the user opened (an error while the
///      preview runs, or the interrupt that ends it, would end the transaction);
///   6. it is prepared; an error is returned with its range and nothing runs;
///   7. it runs with `LIMIT rowLimit` inside a read-only transaction (so that nothing it
///      reaches can change the database), with text values cut at 1 MiB, and is interrupted
///      after `timeBudget` seconds (`remoteTimeBudget` when it reads remote files).
///
/// The timing is the caller's part: preview a statement with remote sources only when the
/// text has not changed for `remoteDebounce` seconds and the cursor is not inside one of the
/// literals (`remoteSources(in:syntax:)` has their ranges), so that a half-typed URL is never asked for.
public struct PreviewPolicy: Sendable, Equatable {
    /// At most this many rows are computed and kept.
    public var rowLimit: Int
    /// After this many seconds the preview is interrupted and reported as `.paused`.
    public var timeBudget: TimeInterval
    /// Schemes that make a string literal a remote source, lower case, as they begin
    /// ("https://", "md:"): the files and the servers.
    public var remoteSchemes: [String]
    /// Functions that change something or run SQL of their own, lower case.
    public var deniedFunctions: [String]
    /// Those of `remoteSchemes` that name a server rather than a file: never previewed by typing.
    public var serverSchemes: [String]
    /// Functions that read what their first argument names (a file, a URL, a pattern), lower
    /// case. Their location must be written out as a string (or a list of strings) for the
    /// statement to be previewed or bound while typing: what a location that is put together
    /// in the statement (`'ht' || 'tps://...'`, `getvariable('f')`) will be cannot be told
    /// from the text, and finding out would mean asking the network.
    public var fileFunctions: [String] = PreviewPolicy.defaultFileFunctions
    /// Whether statements that read remote files are previewed.
    public var remotePreviews: RemotePreviewMode
    /// The time budget of a preview that reads remote files (the network needs longer than
    /// local data; an interrupt still ends it at once).
    public var remoteTimeBudget: TimeInterval
    /// How long the text should have been unchanged before a statement with remote sources is
    /// previewed. Advice to the caller; the engine does not wait.
    public var remoteDebounce: TimeInterval

    public init(rowLimit: Int = 1000, timeBudget: TimeInterval = 0.4,
                remoteSchemes: [String] = PreviewPolicy.defaultRemoteSchemes,
                deniedFunctions: [String] = PreviewPolicy.defaultDeniedFunctions,
                serverSchemes: [String] = PreviewPolicy.defaultServerSchemes,
                remotePreviews: RemotePreviewMode = .on, remoteTimeBudget: TimeInterval = 5, remoteDebounce: TimeInterval = 0.8) {
        self.rowLimit = rowLimit
        self.timeBudget = timeBudget
        self.remoteSchemes = remoteSchemes
        self.deniedFunctions = deniedFunctions
        self.serverSchemes = serverSchemes
        self.remotePreviews = remotePreviews
        self.remoteTimeBudget = remoteTimeBudget
        self.remoteDebounce = remoteDebounce
    }

    public static let standard = PreviewPolicy()

    public static let defaultRemoteSchemes = ["http://", "https://", "s3://", "s3a://", "s3n://", "gs://", "gcs://", "az://", "azure://",
                                              "abfs://", "abfss://", "r2://", "hf://", "md:", "motherduck:", "quack:", "ducklake:",
                                              "postgres:", "postgresql://", "mysql:", "sqlite:"]
    public static let defaultServerSchemes = ["md:", "motherduck:", "quack:", "ducklake:", "postgres:", "postgresql://", "mysql:", "sqlite:"]
    /// Sequences, SQL in strings, logging and profiling switches, the random seed, and the
    /// functions that install, load or reach out. (The engine adds what the database itself
    /// says about its functions: `Session.preview`.)
    public static let defaultDeniedFunctions = ["nextval", "setval", "setseed", "query", "query_table", "write_log", "getenv", "install_extension", "load_extension",
                                                "start_ui", "start_ui_server", "stop_ui_server", "pg_terminate_backend", "force_checkpoint", "checkpoint",
                                                "postgres_execute", "mysql_execute", "sqlite_execute", "http_get", "http_post",
                                                "enable_logging", "disable_logging", "truncate_duckdb_logs", "enable_profiling", "disable_profiling",
                                                "enable_profile", "disable_profile", "json_execute_serialized_sql", "copy_database", "import_database",
                                                "add_grammar_extension", "remove_grammar_extension", "register_external_resource", "register_external_resource_type",
                                                "deregister_external_resource", "create_external_resource", "destroy_external_resource", "arrow_scan", "arrow_scan_dumb"]
    public static let defaultFileFunctions = ["read_csv", "read_csv_auto", "read_parquet", "parquet_scan", "read_json", "read_json_auto", "read_json_objects",
                                              "read_json_objects_auto", "read_ndjson", "read_ndjson_auto", "read_ndjson_objects", "read_text", "read_blob", "read_duckdb",
                                              "sniff_csv", "glob", "parquet_schema", "parquet_metadata", "parquet_file_metadata", "parquet_full_metadata",
                                              "parquet_kv_metadata", "parquet_bloom_probe", "parquet_page_index", "read_xlsx", "read_avro", "st_read", "st_read_meta",
                                              "iceberg_scan", "iceberg_metadata", "iceberg_snapshots", "delta_scan", "read_arrow", "scan_arrow_ipc"]

    /// The text-only part of the rules (1 to 4): `nil` when the statement may go on to be
    /// prepared and run, else why not. Never touches a database; never blocks.
    public func refusal(of sql: String, syntax: SQLSyntax) -> PreviewRefusal? {
        let statements = syntax.statements(in: sql)
        guard let statement = statements.first else { return .empty }
        if statements.count > 1 { return .severalStatements }
        let kind = syntax.kind(of: statement.text)
        if kind == .invalid { return nil }          // let the database say what is wrong, with a range
        if kind != .select { return .notAQuery(kind) }
        let sources = remoteSources(in: statement.text, syntax: syntax)
        if let server = sources.first(where: { $0.isServer }) { return .remoteSource(server.scheme) }
        if let denied = deniedFunction(in: statement.text, syntax: syntax) { return .deniedFunction(denied) }
        if let computed = computedLocation(in: statement.text, syntax: syntax) { return .computedLocation(computed) }
        if let special = specialFile(in: statement.text, syntax: syntax) { return .specialFile(special) }
        guard let first = sources.first else { return nil }
        switch remotePreviews {
        case .off: return .remotePreviewsOff(first.scheme)
        case .ask: return .remoteNeedsConsent(first.scheme)
        case .on:
            if let listing = sources.first(where: { $0.isListing }) { return .remoteListing(listing.location) }
            return nil
        }
    }

    /// The text inside a string literal or a quoted name, whatever its form: 'text',
    /// E'text', $$text$$, $tag$text$tag$, "name". `nil` for anything else.
    static func quotedText(_ lexeme: String) -> String? {
        var text = Substring(lexeme)
        if let first = text.first, first == "$" {
            // $tag$ ... $tag$
            guard let close = text.dropFirst().firstIndex(of: "$") else { return nil }
            let tag = text[...close]
            text = text[text.index(after: close)...]
            if text.hasSuffix(tag) { text = text.dropLast(tag.count) }
            return String(text)
        }
        // A prefix letter before the quote: E'text'.
        let letters = text.prefix(while: { $0.isLetter })
        if !letters.isEmpty {
            guard letters.count <= 2, text.dropFirst(letters.count).first == "'" else { return nil }
            text = text.dropFirst(letters.count)
        }
        guard let quote = text.first, quote == "'" || quote == "\"" else { return nil }
        text = text.dropFirst()
        if text.last == quote { text = text.dropLast() }
        // In E'text' a backslash writes a character another way (\x68, \150 and \u0068 are all "h"): what DuckDB reads is
        // the text without them, and a location must be judged by that.
        return letters.lowercased() == "e" ? unescaped(text) : String(text)
    }

    /// The text of an E'...' string as DuckDB reads it: \b \f \n \r \t, up to three octal digits, \x with up to two
    /// hexadecimal ones, \u with four, \U with eight; any other character after a backslash is itself.
    static func unescaped(_ text: Substring) -> String {
        var out = String.UnicodeScalarView()
        let scalars = Array(text.unicodeScalars)
        var index = 0
        func digits(_ most: Int, radix: Int) -> UInt32? {
            var value: UInt32 = 0, count = 0
            while count < most, index < scalars.count, let digit = Int(String(scalars[index]), radix: radix) { value = value * UInt32(radix) + UInt32(digit); index += 1; count += 1 }
            return count > 0 ? value : nil
        }
        while index < scalars.count {
            let scalar = scalars[index]
            index += 1
            guard scalar == "\\", index < scalars.count else { out.append(scalar); continue }
            let next = scalars[index]
            var code: UInt32?
            switch next {
            case "b": code = 8; index += 1
            case "f": code = 12; index += 1
            case "n": code = 10; index += 1
            case "r": code = 13; index += 1
            case "t": code = 9; index += 1
            case "0"..."7": code = digits(3, radix: 8)
            case "x": index += 1; code = digits(2, radix: 16) ?? 120
            case "u": index += 1; code = digits(4, radix: 16) ?? 117
            case "U": index += 1; code = digits(8, radix: 16) ?? 85
            default: code = next.value; index += 1
            }
            if let code, let decoded = Unicode.Scalar(code) { out.append(decoded) }
        }
        return String(out)
    }

    /// The remote sources a statement names, in the order they stand in it: string literals
    /// of every form, and quoted names (FROM "https://..." reads a file of that name as well),
    /// that begin with one of `remoteSchemes`. Never blocks.
    public func remoteSources(in sql: String, syntax: SQLSyntax) -> [RemoteSource] {
        let text = sql as NSString
        var sources: [RemoteSource] = []
        // (A string that goes on in the next line, 'https:' and then '//host/file', is one string to DuckDB: the pieces
        // are read together, and the source is where the first of them stands.)
        var pieces: [(inner: String, range: Range<Int>)] = []
        var lastWasString = false
        for token in syntax.tokens(in: sql) where token.kind != .comment {
            guard token.kind == .string || token.kind == .identifier, let inner = PreviewPolicy.quotedText(text.substring(with: NSRange(token.range))) else { lastWasString = false; continue }
            if token.kind == .string, lastWasString, !pieces.isEmpty { pieces[pieces.count - 1].inner += inner } else { pieces.append((inner, token.range)) }
            lastWasString = token.kind == .string
        }
        for token in pieces {
            let inner = token.inner
            let lower = inner.lowercased().drop { $0 == " " || $0 == "\n" || $0 == "\t" }
            guard let scheme = remoteSchemes.first(where: { lower.hasPrefix($0) }) else { continue }
            let isListing = inner.contains("*") || inner.contains("?") || inner.contains("[") || inner.hasSuffix("/")
            sources.append(RemoteSource(scheme: scheme, location: inner, range: token.range, isListing: isListing, isServer: serverSchemes.contains(scheme)))
        }
        return sources
    }

    /// The functions a statement calls, lower case, each with the index of the token after its
    /// opening parenthesis: a name followed by "(", whatever comments and line breaks stand between.
    /// `afterFrom`: the call stands where a table does (after FROM or JOIN).
    func calls(in sql: String, tokens: [Token]) -> [(name: String, argument: Int, afterFrom: Bool)] {
        let text = sql as NSString
        let code = tokens.indices.filter { tokens[$0].kind != .comment }
        var found: [(String, Int, Bool)] = []
        for (position, index) in code.enumerated() where tokens[index].kind == .identifier || tokens[index].kind == .keyword {
            guard position + 1 < code.count, tokens[code[position + 1]].kind == .operator,
                  text.substring(with: NSRange(tokens[code[position + 1]].range)).hasPrefix("(") else { continue }
            let name = text.substring(with: NSRange(tokens[index].range)).trimmingCharacters(in: CharacterSet(charactersIn: "\"")).lowercased()
            let before = position > 0 && tokens[code[position - 1]].kind == .keyword ? text.substring(with: NSRange(tokens[code[position - 1]].range)).uppercased() : ""
            found.append((name, code[position + 1] + 1, before == "FROM" || before == "JOIN"))
        }
        return found
    }

    private func deniedFunction(in sql: String, syntax: SQLSyntax) -> String? {
        calls(in: sql, tokens: syntax.tokens(in: sql)).first { deniedFunctions.contains($0.name) }?.name
    }

    /// The first of `fileFunctions` whose location is not written out: anything but a string,
    /// or a list of strings, as its first argument.
    func computedLocation(in sql: String, syntax: SQLSyntax) -> String? {
        let text = sql as NSString
        let tokens = syntax.tokens(in: sql)
        for call in calls(in: sql, tokens: tokens) where fileFunctions.contains(call.name) {
            var depth = 0, strings = 0
            var index = call.argument
            scan: while index < tokens.count {
                let token = tokens[index]
                index += 1
                if token.kind == .comment { continue }
                let lexeme = text.substring(with: NSRange(token.range))
                switch (token.kind, lexeme) {
                case (.string, _): strings += 1
                case (.operator, "["): depth += 1
                case (.operator, "]"): depth -= 1
                case (.operator, ","): if depth == 0 { break scan }
                case (.operator, ")"): break scan
                default: return call.name
                }
            }
            if strings == 0 { return call.name }
        }
        return nil
    }

    /// A path written out in the statement that is there and is neither a file nor a folder: a named pipe, a device,
    /// a socket. DuckDB opens what it is told to read, and opening a pipe waits for whoever writes to it, for ever,
    /// where no interrupt reaches. (Only what is written with its whole path, or from the home folder; no pattern.)
    func specialFile(in sql: String, syntax: SQLSyntax) -> String? {
        let text = sql as NSString
        for token in syntax.tokens(in: sql) where token.kind == .string || token.kind == .identifier {
            guard let inner = PreviewPolicy.quotedText(text.substring(with: NSRange(token.range))), inner.hasPrefix("/") || inner.hasPrefix("~/"), inner.utf8.count < 1024 else { continue }
            let path = inner.hasPrefix("~") ? NSHomeDirectory() + inner.dropFirst() : inner
            var info = stat()
            guard stat(path, &info) == 0 else { continue }
            let kind = info.st_mode & S_IFMT
            if kind != S_IFREG, kind != S_IFDIR { return inner }
        }
        return nil
    }

    /// For any statement, query or not: the first remote source (file or server) or denied
    /// function in it, else `nil`. `Session.check` only parses such a statement: binding it
    /// would reach the network, and a check runs on every pause in typing.
    public func remoteOrDenied(in sql: String, syntax: SQLSyntax) -> PreviewRefusal? {
        if let source = remoteSources(in: sql, syntax: syntax).first { return .remoteSource(source.scheme) }
        if let denied = deniedFunction(in: sql, syntax: syntax) { return .deniedFunction(denied) }
        if let computed = computedLocation(in: sql, syntax: syntax) { return .computedLocation(computed) }
        if let special = specialFile(in: sql, syntax: syntax) { return .specialFile(special) }
        return nil
    }
}

/// Why a statement is not previewed. None of these is an error: keep the last result on screen.
public enum PreviewRefusal: Sendable, Equatable {
    /// No statement in the text.
    case empty
    /// More than one statement was passed.
    case severalStatements
    /// Not a query: it runs only when asked to (⌘↵).
    case notAQuery(StatementKind)
    /// It names a server that would run a query of its own (MotherDuck, Postgres, ...: the
    /// scheme that was found), which typing never does.
    case remoteSource(String)
    /// It reads remote files and `PreviewPolicy.remotePreviews` is `.off` (the scheme).
    case remotePreviewsOff(String)
    /// It reads remote files and `PreviewPolicy.remotePreviews` is `.ask` (the scheme): ask,
    /// then preview with a policy that says `.on`.
    case remoteNeedsConsent(String)
    /// It reads a remote location with a pattern (the location), which would list a bucket: ⌘↵ runs it.
    case remoteListing(String)
    /// It reads a table of an attached database that is not DuckDB's own (its name): a
    /// preview would be a query on that server.
    case foreignDatabase(String)
    /// It calls a function that changes something or runs other SQL.
    case deniedFunction(String)
    /// A function that reads a file (`PreviewPolicy.fileFunctions`) is given a location that
    /// is not written out as a string: what it would read cannot be told without running it.
    case computedLocation(String)
    /// It reads something that is no file (a named pipe, a device: its path): reading it may never end.
    case specialFile(String)
    /// The session is inside a transaction the user opened.
    case openTransaction
    /// The instance is putting attached databases back (`Instance.restore`): the statement
    /// may name one that is not there yet. Not an error; ask again when the restore is over.
    case restoringAttachments
}

/// How `Session.preview` ended.
public enum PreviewOutcome: Sendable {
    /// The first rows. `ResultHandle.isComplete` is false when the limit cut the result.
    case result(ResultHandle)
    /// The time budget ran out and the engine interrupted the statement. Keep the last result,
    /// say that the preview is paused and that ⌘↵ runs the statement.
    case paused(elapsed: TimeInterval)
    /// The statement is wrong. Keep the last result (dimmed) and underline `SQLError.range`.
    case failed(SQLError)
    case notPreviewable(PreviewRefusal)
    /// `interrupt()` was called while it ran or waited: a newer keystroke replaced it.
    case interrupted
}
