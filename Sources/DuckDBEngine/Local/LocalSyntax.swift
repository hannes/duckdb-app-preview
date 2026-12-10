// SQLSyntax on DuckDB's own tokenizer and parser. This is the only place where the v2 C API is
// used (duckdb_v2.h, unstable in DuckDB 2.0): tokenize_sql and parse_sql, on a private
// in-memory instance that never runs a statement. If a DuckDB release changes these functions
// the build breaks here; the fallback is the SQL function sql_tokenize() of the autocomplete
// extension and the statement type of a prepared statement.
internal import CDuckDB
import Foundation

/// Converts between DuckDB's offsets (bytes of UTF-8) and the contract's (UTF-16 code units).
struct OffsetMap {
    /// utf16[byteOffset] for every byte offset 0...byteCount (inside a character: its start).
    private let utf16: [Int32]
    let utf16Count: Int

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
        utf16Count = Int(unit)
    }

    func utf16Offset(ofByte byte: Int) -> Int { Int(utf16[max(0, min(byte, utf16.count - 1))]) }
    func range(byte: Int, length: Int) -> UTF16Range {
        let start = utf16Offset(ofByte: byte)
        return start..<max(start, utf16Offset(ofByte: byte + length))
    }
}

extension LocalSyntax {
    func format(_ text: String, options: FormatOptions) -> FormatOutcome { format(text, options: options, allowUnparsed: false) }

    func format(_ text: String, options: FormatOptions, allowUnparsed: Bool) -> FormatOutcome {
        var outcome = FormatOutcome(text: text)
        let original = text as NSString
        var result = text as NSString
        // From the last statement to the first, so that the ranges before a replacement stay right.
        for span in statements(in: text).reversed() {
            let broken = syntaxError(in: span.text)
            if var error = broken {
                // Its place in the whole text.
                error.range = error.range.map { ($0.lowerBound + span.range.lowerBound)..<($0.upperBound + span.range.lowerBound) } ?? span.range
                outcome.errors.insert(error, at: 0)
                if !allowUnparsed { continue }
            }
            let parses = broken == nil
            let width = options.inlineThreshold.map { ", 'inline_threshold': '\(max(0, min(10_000, $0)))'" } ?? ""
            let config = "MAP {'keyword_case': '\(options.keywordCase.rawValue)', 'indent_size': '\(max(0, min(16, options.indentSize)))'\(width)}"
            guard let formatted = helper("SELECT duckdb_format_sql(\(sqlLiteral(span.text)), \(config))"), sameTokens(span.text, formatted),
                  !parses || (syntaxError(in: formatted) == nil && kind(of: formatted) == kind(of: span.text)) else {
                outcome.skipped.insert(span.index, at: 0)
                continue
            }
            result = result.replacingCharacters(in: NSRange(span.range), with: formatted) as NSString
        }
        _ = original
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
        // A number with something written right behind it (0x1F is "0" and "x1F" to the
        // tokenizer, and one number to the parser): a space between them makes another statement.
        for index in left.indices.dropLast() where left[index].kind == .number && left[index].range.upperBound == left[index + 1].range.lowerBound
            && [.identifier, .keyword, .number].contains(left[index + 1].kind) {
            if right[index].range.upperBound != right[index + 1].range.lowerBound { return false }
        }
        return zip(left, right).allSatisfy { l, r in l.text == r.text || (l.kind == .keyword || r.kind == .keyword) && l.text.lowercased() == r.text.lowercased() }
    }
}

extension LocalSyntax {
    func semanticTokens(in text: String) -> [SemanticToken] {
        let found = grammarTokens(text)
        guard !found.isEmpty else { return [] }
        let map = OffsetMap(text)
        return found.map { SemanticToken(role: LocalSyntax.role($0.type), range: map.range(byte: $0.byte, length: $0.word.utf8.count)) }
    }

    /// Words that begin a clause, and the word that may follow to make its name.
    private static let clauses: [String: String?] = [
        "SELECT": nil, "FROM": nil, "WHERE": nil, "HAVING": nil, "QUALIFY": nil, "LIMIT": nil, "OFFSET": nil, "ON": nil, "USING": nil, "SET": nil, "VALUES": nil,
        "RETURNING": nil, "WINDOW": nil, "GROUP": "BY", "ORDER": "BY", "PARTITION": "BY", "INSERT": "INTO", "WITH": nil, "JOIN": nil, "UPDATE": nil, "INTO": nil,
        "WHEN": nil, "THEN": nil, "ELSE": nil,
    ]

    func context(in text: String, at cursor: Int) -> CursorContext {
        let whole = text as NSString
        let place = max(0, min(cursor, whole.length))
        // The statement the cursor is in, up to the cursor: what has been typed of it.
        let before = whole.substring(to: place)
        let start = statements(in: before).last.map { span -> Int in
            // Behind a terminator: a new statement begins.
            let rest = (before as NSString).substring(from: span.range.upperBound)
            return rest.contains(";") ? place : span.range.lowerBound
        } ?? place
        let prefix = (before as NSString).substring(from: start)
        var context = CursorContext(wordRange: place..<place)
        let map = OffsetMap(prefix)

        // What the grammar expects here.
        // (Only of a text the grammar answers about in time: GrammarReach.)
        if GrammarReach.isWithin(prefix), let rows = helperRows("SELECT suggestion_type, min(suggestion_start)::VARCHAR FROM sql_auto_complete(\(sqlLiteral(prefix))) GROUP BY suggestion_type ORDER BY suggestion_type"), rows.rowCount > 0 {
            let types = (0..<rows.rowCount).compactMap { rows.cell($0, 0) }
            context.expected = types
            let has = Set(types)
            if has.contains("file_name") || has.contains("directory") { context.position = .file }
            else if has.contains("setting") { context.position = .setting }
            else if has.contains("pragma_function") { context.position = .pragma }
            else if has.contains("scalar_function") { context.position = .expression }
            else if has.contains("table_function") { context.position = .relation }
            else if has.contains("type") { context.position = .type }
            else if has.contains("table") || has.contains("schema") || has.contains("catalog") { context.position = .name }
            else if has.contains("keyword") { context.position = .keyword }
            if let byte = rows.cell(0, 1).flatMap({ Int($0) }) { context.wordRange = (start + map.utf16Offset(ofByte: byte))..<place }
        }

        // The clause, the call and the names before a dot: from the grammar's tokens before the cursor.
        struct Frame { var clause: String?; var function: CursorContext.FunctionCall? }
        var frames = [Frame()]
        let found = grammarTokens(prefix)
        var previous: (type: String, word: String, range: UTF16Range)?
        var pending: String?
        /// Whether the name before the one just seen began a table's place: FROM, JOIN or a comma.
        var previousWasClauseOrComma = false
        var beforePrevious: (type: String, word: String)?
        for token in found {
            if token.type != "COMMENT" {
                previousWasClauseOrComma = beforePrevious.map { $0.type == "KEYWORD" && ["FROM", "JOIN"].contains($0.word.uppercased()) || $0.word == "," } ?? false
                beforePrevious = previous.map { ($0.type, $0.word) }
            }
            let range = map.range(byte: token.byte, length: token.word.utf8.count)
            let shifted = (range.lowerBound + start)..<(range.upperBound + start)
            let upper = token.word.uppercased()
            switch token.type {
            case "COMMENT": continue
            case "OPERATOR":
                if token.word == "(" {
                    var frame = Frame()
                    // A name before the parenthesis is a call. (In a statement that is not finished the
                    // grammar often cannot say which kind of name it is; a keyword it always knows.)
                    if let previous, ["SCALAR_FUNCTION", "TABLE_FUNCTION", "IDENTIFIER", "COLUMN_NAME", "TABLE_NAME"].contains(previous.type) {
                        let asTable = previous.type == "TABLE_FUNCTION" || ["FROM", "JOIN"].contains(frames[frames.count - 1].clause ?? "") && previousWasClauseOrComma
                        frame.function = CursorContext.FunctionCall(name: previous.word, argument: 0, isTableFunction: asTable, nameRange: previous.range)
                    }
                    frames.append(frame)
                } else if token.word == "[" || token.word == "{" {
                    // (A list or a struct: its commas are its own.)
                    frames.append(Frame(clause: frames[frames.count - 1].clause))
                } else if token.word == ")" || token.word == "]" || token.word == "}" {
                    if frames.count > 1 { frames.removeLast() }
                } else if token.word == "," {
                    frames[frames.count - 1].function?.argument += 1
                }
            case "TERMINATOR": frames = [Frame()]
            case "KEYWORD":
                if let second = pending, upper == second, let first = frames[frames.count - 1].clause { frames[frames.count - 1].clause = first + " " + second }
                else if let follow = LocalSyntax.clauses[upper] {
                    frames[frames.count - 1].clause = upper
                    pending = follow
                    previous = (token.type, token.word, shifted)
                    continue
                }
            default: break
            }
            pending = nil
            previous = (token.type, token.word, shifted)
        }
        context.depth = frames.count - 1
        context.clause = frames.last?.clause
        context.function = frames.last?.function
        if let last = found.last {
            let end = map.utf16Offset(ofByte: last.byte + last.word.utf8.count) + start
            let unfinished: Bool = {
                if last.type == "STRING_LITERAL" {
                    // A string that has not been closed, or the cursor before its end.
                    let quote = last.word.first == "'" && (last.word.count < 2 || last.word.last != "'" || last.word.replacingOccurrences(of: "''", with: "").filter { $0 == "'" }.count % 2 == 1)
                    return quote || (last.word.hasPrefix("$") && last.word.components(separatedBy: "$").count < 5)
                }
                return last.type == "COMMENT" && (last.word.hasPrefix("--") ? !before.hasSuffix("\n") : !last.word.hasSuffix("*/"))
            }()
            if end >= place, unfinished {
                context.isInString = last.type == "STRING_LITERAL"
                context.isInComment = last.type == "COMMENT"
            }
        }
        // name . name . [word]
        var code = found.filter { $0.type != "COMMENT" }
        if let last = code.last, last.type != "OPERATOR", map.utf16Offset(ofByte: last.byte + last.word.utf8.count) + start == place { code.removeLast() }
        var names: [String] = []
        while code.count >= 2, code[code.count - 1].word == ".", code[code.count - 1].type == "OPERATOR", code[code.count - 2].type != "OPERATOR" {
            let name = code[code.count - 2].word
            names.insert(name.hasPrefix("\"") ? String(name.dropFirst().dropLast()).replacingOccurrences(of: "\"\"", with: "\"") : name, at: 0)
            code.removeLast(2)
        }
        context.qualifier = names
        return context
    }
}

extension LocalSyntax {
    func tree(of statement: String) -> SyntaxTree? {
        if let cached = treeCache.get(statement) { return cached }
        let built = buildTree(statement)
        treeCache.set(statement, built)
        return built
    }

    private func buildTree(_ statement: String) -> SyntaxTree? {
        guard let json = helper("SELECT json_serialize_sql(\(sqlLiteral(statement)), skip_null := true, skip_empty := true, skip_default := true)"),
              let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any], object["error"] as? Bool != true,
              let statements = object["statements"] as? [[String: Any]], statements.count == 1, let node = statements[0]["node"] as? [String: Any] else { return nil }
        let map = OffsetMap(statement)
        let whole = statement as NSString
        // The tokens that are not comments, parentheses one by one, each with the index of its partner.
        struct Piece { var range: UTF16Range; var upper: String; var isKeyword: Bool; var match: Int? }
        var pieces: [Piece] = []
        for token in tokens(in: statement) where token.kind != .comment && token.kind != .terminator {
            let lexeme = whole.substring(with: NSRange(token.range))
            if token.kind == .operator, lexeme.utf16.count > 1, lexeme.contains(where: { "()".contains($0) }) {
                var offset = token.range.lowerBound
                for character in lexeme {
                    let length = String(character).utf16.count
                    pieces.append(Piece(range: offset..<(offset + length), upper: String(character), isKeyword: false))
                    offset += length
                }
            } else {
                pieces.append(Piece(range: token.range, upper: lexeme.uppercased(), isKeyword: token.kind == .keyword))
            }
        }
        var stack: [Int] = []
        for index in pieces.indices {
            if pieces[index].upper == "(" { stack.append(index) } else if pieces[index].upper == ")", let open = stack.popLast() { pieces[open].match = index; pieces[index].match = open }
        }
        let starts: Set<String> = ["SELECT", "FROM", "VALUES", "TABLE", "PIVOT", "UNPIVOT", "DESCRIBE", "SHOW", "SUMMARIZE"]
        let setOperators: Set<String> = ["UNION", "INTERSECT", "EXCEPT"]
        /// Leftwards from `offset` at its own level of parentheses to the nearest word of `words`; its start.
        func left(from offset: Int, to words: Set<String>) -> Int? {
            guard var index = pieces.lastIndex(where: { $0.range.lowerBound <= offset }) else { return nil }
            while index >= 0 {
                let piece = pieces[index]
                if piece.upper == ")" { guard let open = piece.match else { return nil }; index = open - 1; continue }
                if piece.upper == "(" { return nil }
                if piece.isKeyword, words.contains(piece.upper) { return piece.range.lowerBound }
                if piece.isKeyword, setOperators.contains(piece.upper) { return nil }
                index -= 1
            }
            return nil
        }
        /// Rightwards from `offset` at its own level to where the query ends: before a closing
        /// parenthesis, a set operator, the end; and before ORDER BY and LIMIT when they are not its own.
        func right(from offset: Int, stopAtModifiers: Bool) -> Int {
            var end = offset
            guard var index = pieces.firstIndex(where: { $0.range.lowerBound >= offset }) else { return offset }
            while index < pieces.count {
                let piece = pieces[index]
                if piece.upper == "(" { guard let close = piece.match else { return pieces[pieces.count - 1].range.upperBound }; end = pieces[close].range.upperBound; index = close + 1; continue }
                if piece.upper == ")" { return end }
                if piece.isKeyword, setOperators.contains(piece.upper) { return end }
                if stopAtModifiers, piece.isKeyword, ["ORDER", "LIMIT", "OFFSET", "FETCH"].contains(piece.upper) { return end }
                end = piece.range.upperBound
                index += 1
            }
            return end
        }

        func nodes(_ value: Any, role: String) -> [SyntaxNode] {
            if let dictionary = value as? [String: Any] {
                if dictionary["type"] is String || dictionary["class"] is String { return [build(dictionary, role: role)] }
                return dictionary.keys.sorted().flatMap { nodes(dictionary[$0]!, role: role) }
            }
            if let list = value as? [Any] { return list.flatMap { nodes($0, role: role) } }
            return []
        }
        func build(_ dictionary: [String: Any], role: String) -> SyntaxNode {
            var node = SyntaxNode(kind: (dictionary["type"] as? String) ?? (dictionary["class"] as? String) ?? "", expressionClass: dictionary["class"] as? String, role: role)
            if let location = dictionary["query_location"] as? Int, let length = dictionary["query_location_length"] as? Int, length > 0 {
                node.range = map.range(byte: location, length: length)
                node.isRangeExact = true
            }
            for (key, value) in dictionary {
                switch key {
                case "type", "class", "query_location", "query_location_length", "qualified_name": continue
                case "cte_map":
                    for entry in ((value as? [String: Any])?["map"] as? [[String: Any]]) ?? [] {
                        var cte = SyntaxNode(kind: "CTE", role: "cte", attributes: ["name": (entry["key"] as? String) ?? ""])
                        cte.children = nodes(entry["value"] ?? [:], role: "query")
                        node.children.append(cte)
                    }
                default:
                    if let text = value as? String { node.attributes[key] = text }
                    else if let number = value as? NSNumber { node.attributes[key] = jsonNumberIsBoolean(number) ? (number.boolValue ? "true" : "false") : "\(number)" }
                    else if let strings = value as? [String] { node.attributes[key] = strings.joined(separator: "\u{1F}") }
                    else { node.children.append(contentsOf: nodes(value, role: key)) }
                }
            }
            return node
        }
        /// Fills in the ranges DuckDB does not give, children first.
        func place(_ node: SyntaxNode, operandOfSetOperation: Bool) -> SyntaxNode {
            var node = node
            node.children = node.children.map { place($0, operandOfSetOperation: node.isSetOperation && $0.role == "children") }
            // In the order of the text (JSON objects have none).
            node.children.sort { ($0.range?.lowerBound ?? .max, $0.role) < ($1.range?.lowerBound ?? .max, $1.role) }
            func union(_ nodes: [SyntaxNode]) -> UTF16Range? {
                let ranges = nodes.compactMap(\.range)
                guard let low = ranges.map(\.lowerBound).min(), let high = ranges.map(\.upperBound).max() else { return nil }
                return low..<high
            }
            if node.range == nil {
                if node.isSelect || node.isSetOperation {
                    let own = node.children.filter { $0.kind != "CTE" }
                    if var range = union(own) {
                        if node.isSelect, let start = left(from: range.lowerBound, to: starts) { range = start..<range.upperBound }
                        range = range.lowerBound..<max(range.upperBound, right(from: range.upperBound, stopAtModifiers: operandOfSetOperation))
                        // With its WITH clause.
                        if let first = node.children.first(where: { $0.kind == "CTE" })?.range, let with = left(from: first.lowerBound, to: ["WITH"]) { range = with..<range.upperBound }
                        node.range = range
                    }
                } else if node.kind == "CTE" {
                    // name [(columns)] AS [NOT] [MATERIALIZED] ( body )
                    if let body = union(node.children), let open = pieces.lastIndex(where: { $0.upper == "(" && $0.range.upperBound <= body.lowerBound }), let close = pieces[open].match {
                        var index = open - 1
                        while index >= 0, ["AS", "NOT", "MATERIALIZED"].contains(pieces[index].upper) { index -= 1 }
                        if index >= 0, pieces[index].upper == ")", let columns = pieces[index].match { index = columns - 1 }
                        if index >= 0 { node.range = pieces[index].range.lowerBound..<pieces[close].range.upperBound }
                    }
                } else {
                    node.range = union(node.children)
                }
            }
            return node
        }
        return SyntaxTree(root: place(build(node, role: "root"), operandOfSetOperation: false))
    }
}

/// The last trees that were asked for, by statement.
final class TreeCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(String, SyntaxTree?)] = []
    func get(_ key: String) -> SyntaxTree?? {
        lock.withLock { entries.first { $0.0 == key }.map { $0.1 } }
    }
    func set(_ key: String, _ value: SyntaxTree?) {
        lock.withLock {
            entries.removeAll { $0.0 == key }
            entries.insert((key, value), at: 0)
            if entries.count > 32 { entries.removeLast() }
        }
    }
}

final class LocalSyntax: SQLSyntax, @unchecked Sendable {
    private var environment: duckdb_v2_environment_handle?
    private var instance: duckdb_v2_instance_handle?
    private var connection: duckdb_v2_connection_handle?
    /// One caller at a time on the private connection.
    private let lock = NSLock()
    /// A database of the ordinary kind with nothing in it, for the functions DuckDB has in
    /// SQL only (the formatter, the tokenizer's stand-in). Made when first needed.
    let treeCache = TreeCache()
    /// The last error of the stand-in parser, with its place in the whole text.
    private var standInError: SQLError?
    /// One for the process: it holds nothing, and every syntax object asks it the same things.
    private static var helperDatabase: NativeDatabase?
    private static var sharedHelperConnection: NativeConnection?
    private static let sharedHelperLock = NSLock()
    var helperConnection: NativeConnection? { LocalSyntax.sharedHelperConnection }
    var helperLock: NSLock { LocalSyntax.sharedHelperLock }
    /// The first syntax object of the process goes once through everything it asks of DuckDB,
    /// so that the globals behind it exist before the exit handler is registered (`ExitGuard`).
    private static let warmUpLock = NSLock()
    private static var warmedUp = false
    /// At exit: waits for a call that is under way (tokens, a tree, formatting, on whatever
    /// thread) and keeps the locks, so that none begins while the process is taken apart.
    ///
    /// The helper's lock is one for the process: the first syntax object that comes by keeps
    /// it, and the others do not ask for it again. (They did: a process with two engines, the
    /// app's and the one the documentation is searched on, waited out the whole deadline for
    /// a lock it held itself. Measured: three seconds of every quit.)
    func holdForExit(deadline: DispatchTime) {
        LocalSyntax.hold(lock, until: deadline)
        if !LocalSyntax.helperIsHeldForExit { LocalSyntax.helperIsHeldForExit = LocalSyntax.hold(helperLock, until: deadline) }
    }
    /// (Only the handler at exit touches it, which runs once.)
    private static var helperIsHeldForExit = false
    @discardableResult private static func hold(_ lock: NSLock, until deadline: DispatchTime) -> Bool {
        while !lock.try() {
            if DispatchTime.now() >= deadline { return false }
            usleep(1_000)
        }
        return true
    }

    /// The first cell of a statement on the helper; nil when it fails.
    func helper(_ sql: String) -> String? { helperRows(sql)?.cells.first.flatMap { $0 } }
    func helperRows(_ sql: String) -> NativeRows? {
        helperLock.lock(); defer { helperLock.unlock() }
        if LocalSyntax.sharedHelperConnection == nil {
            LocalSyntax.helperDatabase = try? NativeDatabase(path: nil, settings: [("threads", "1"), ("async_threads", "1"), ("autoinstall_known_extensions", "false"), ("autoload_known_extensions", "false")])
            LocalSyntax.sharedHelperConnection = try? LocalSyntax.helperDatabase?.connect()
        }
        return try? helperConnection?.execute(sql)
    }

    /// Without the v2 calls (which DuckDB marks unstable): tokens from `sql_tokenize`, the
    /// parser's verdict from preparing the statement in an empty database. The stand-in for
    /// the day a DuckDB release changes the v2 calls; `SyntaxByEitherWay` in the tests holds
    /// the two to the same answers.
    let usesSQLFunctions: Bool

    init(usingSQLFunctions: Bool = false) throws {
        guard Native.registered else { throw EngineError.failed("DuckDB's built-in extensions could not be registered.") }
        defer {
            let first: Bool = LocalSyntax.warmUpLock.withLock { defer { LocalSyntax.warmedUp = true }; return !LocalSyntax.warmedUp }
            if first {
                _ = tokens(in: "SELECT 1"); _ = kind(of: "SELECT 1"); _ = format("select 1"); _ = semanticTokens(in: "select 1"); _ = context(in: "select ", at: 7); _ = tree(of: "select 1")
            }
            ExitGuard.shared.watch(self)
        }
        if usingSQLFunctions {
            usesSQLFunctions = true
            guard helper("SELECT 1") == "1" else { throw EngineError.failed("DuckDB's tokenizer could not be started.") }
            return
        }
        usesSQLFunctions = false
        var error: duckdb_v2_error_info_handle?
        // Errors as JSON, as on the engine's other connections: the parser's complaint then
        // comes with its position. One thread: this instance only tokenizes and parses. (And one
        // for reading files, of which DuckDB otherwise starts four per core, that then sit idle.)
        var created = false
        if duckdb_v2_environment_create(&environment, &error) == DUCKDB_V2_ERROR_NONE {
            let names = ["errors_as_json", "threads", "async_threads"], values = ["true", "1", "1"]
            let cNames = names.map { strdup($0) }, cValues = values.map { strdup($0) }
            defer { (cNames + cValues).forEach { free($0) } }
            var nameViews = zip(names, cNames).map { duckdb_v2_str(ptr: UnsafePointer($1), len: idx_t($0.utf8.count)) }
            var valueViews = zip(values, cValues).map { duckdb_v2_str(ptr: UnsafePointer($1), len: idx_t($0.utf8.count)) }
            created = duckdb_v2_instance_create_with_options(environment, &nameViews, &valueViews, idx_t(names.count), &instance, &error) == DUCKDB_V2_ERROR_NONE
            if !created {
                // Without the options rather than not at all (errors then come without a position).
                _ = duckdb_v2_error_info_destroy(&error)
                created = duckdb_v2_instance_create(environment, &instance, &error) == DUCKDB_V2_ERROR_NONE
            }
        }
        guard created, duckdb_v2_connection_create(instance, &connection, &error) == DUCKDB_V2_ERROR_NONE else {
            throw EngineError.failed("DuckDB's tokenizer could not be started: \(LocalSyntax.take(&error))")
        }
    }

    deinit {
        guard ExitGuard.shared.begin() else { return }
        defer { ExitGuard.shared.end() }
        _ = duckdb_v2_connection_destroy(&connection)
        _ = duckdb_v2_instance_destroy(&instance)
        _ = duckdb_v2_environment_destroy(&environment)
    }

    private static func take(_ error: inout duckdb_v2_error_info_handle?) -> String {
        var view = duckdb_v2_str()
        var text = ""
        if error != nil, duckdb_v2_error_info_get_text(error, &view) == DUCKDB_V2_ERROR_NONE, let pointer = view.ptr {
            text = String(decoding: UnsafeRawBufferPointer(start: pointer, count: Int(view.len)), as: UTF8.self)
        }
        _ = duckdb_v2_error_info_destroy(&error)
        return text
    }

    private struct RawToken { let kind: TokenKind; let byte: Int; let length: Int }

    /// What `sql_tokenize` says: (byte offset, DuckDB's word for the kind, the token's text).
    func grammarTokens(_ text: String) -> [(byte: Int, type: String, word: String)] {
        // (Nested deeper than the grammar answers about in time: not asked, GrammarReach.)
        guard GrammarReach.isWithin(text), let rows = helperRows("SELECT start::VARCHAR, token_type, word FROM sql_tokenize(\(sqlLiteral(text))) ORDER BY start") else { return [] }
        return (0..<rows.rowCount).compactMap { row in
            guard let start = rows.cell(row, 0).flatMap({ Int($0) }), let type = rows.cell(row, 1), let word = rows.cell(row, 2) else { return nil }
            return (start, type, word)
        }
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

    private func rawTokens(_ text: String) -> [RawToken] {
        if usesSQLFunctions {
            return grammarTokens(text).map { token in
                let kind: TokenKind
                switch LocalSyntax.role(token.type) {
                case .keyword: kind = .keyword
                case .string: kind = .string
                case .number: kind = .number
                case .operator: kind = .operator
                case .comment: kind = .comment
                case .terminator: kind = .terminator
                default: kind = .identifier
                }
                return RawToken(kind: kind, byte: token.byte, length: token.word.utf8.count)
            }
        }
        var copy = text
        return copy.withUTF8 { bytes -> [RawToken] in
            lock.lock(); defer { lock.unlock() }
            var error: duckdb_v2_error_info_handle?
            var iterator: duckdb_v2_token_iterator_handle?
            var view = duckdb_v2_str(ptr: UnsafeRawPointer(bytes.baseAddress)?.assumingMemoryBound(to: CChar.self), len: idx_t(bytes.count))
            guard duckdb_v2_tokenize_sql(connection, &view, &iterator, &error) == DUCKDB_V2_ERROR_NONE else {
                _ = duckdb_v2_error_info_destroy(&error)
                return []
            }
            defer { _ = duckdb_v2_token_iterator_destroy(&iterator) }
            var out: [RawToken] = []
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
                default: return out      // END_OF_INPUT (or something this code does not know: stop)
                }
                out.append(RawToken(kind: kind, byte: Int(start), length: Int(length)))
            }
            return out
        }
    }

    func tokens(in text: String) -> [Token] {
        let raw = rawTokens(text)
        guard !raw.isEmpty else { return [] }
        let map = OffsetMap(text)
        return raw.map { Token(kind: $0.kind, range: map.range(byte: $0.byte, length: $0.length)) }
    }

    func statements(in text: String) -> [StatementSpan] {
        let all = tokens(in: text)
        let whole = text as NSString
        var spans: [StatementSpan] = []
        var first: Int?, last = 0
        func close() {
            if let start = first {
                let range = start..<last
                spans.append(StatementSpan(index: spans.count, range: range, text: whole.substring(with: NSRange(range))))
            }
            first = nil
        }
        for token in all {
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

    func statement(at offset: Int, in text: String) -> StatementSpan? {
        let spans = statements(in: text)
        guard !spans.isEmpty else { return nil }
        // In a statement, or behind it and before the next one starts: that statement.
        // Before the first statement: the first.
        var best = spans[0]
        for span in spans where span.range.lowerBound <= offset { best = span }
        // Behind a statement, but on a later line than it ends on and with another statement
        // following: the cursor is on its way to the next one.
        if offset > best.range.upperBound, best.index + 1 < spans.count {
            let between = (text as NSString).substring(with: NSRange(best.range.upperBound..<min(offset, (text as NSString).length)))
            if between.contains("\n") { return spans[best.index + 1] }
        }
        return best
    }

    /// The kind of a statement by its first words: for the stand-in, which has no parser to ask.
    private static func kind(byWords words: [String]) -> StatementKind {
        guard let first = words.first else { return .invalid }
        switch first {
        case "SELECT", "FROM", "WITH", "VALUES", "TABLE", "DESCRIBE", "DESC", "SHOW", "SUMMARIZE", "PIVOT", "UNPIVOT", "(": return .select
        case "INSERT": return .insert
        case "UPDATE": return words.dropFirst().first == "EXTENSIONS" ? .updateExtensions : .update
        case "DELETE", "TRUNCATE": return .delete
        case "MERGE": return .merge
        case "CREATE": return .create
        case "DROP": return .drop
        case "ALTER", "COMMENT": return .alter
        case "COPY": return .copy
        case "EXPORT", "IMPORT": return .export
        case "ATTACH": return .attach
        case "DETACH": return .detach
        case "SET", "RESET", "USE": return .set
        case "PRAGMA": return .pragma
        case "CALL": return .call
        case "EXPLAIN": return .explain
        case "BEGIN", "START", "COMMIT", "END", "ROLLBACK", "ABORT": return .transaction
        case "LOAD", "INSTALL", "FORCE": return .load
        case "PREPARE": return .prepare
        case "EXECUTE", "DEALLOCATE": return .execute
        case "VACUUM": return .vacuum
        // (As DuckDB's parser files them.)
        case "ANALYZE", "ANALYSE": return .vacuum
        case "CHECKPOINT": return .call
        default: return .other(first)
        }
    }

    /// The stand-in for the parser: a statement is prepared in an empty database, where the
    /// parser speaks first. What it says is the syntax error; anything later (no such table)
    /// means the statement parsed.
    private func parseWithSQLFunctions(_ text: String) -> (kinds: [StatementKind], error: String?) {
        _ = helperRows("SET errors_as_json = true")
        let whole = text as NSString
        var kinds: [StatementKind] = []
        // A comment that is never closed swallows the rest: the tokenizer shows it, the parser would say so.
        if let last = tokens(in: text).last, last.kind == .comment {
            let lexeme = whole.substring(with: NSRange(last.range))
            if lexeme.hasPrefix("/*"), !lexeme.hasSuffix("*/") || lexeme.count < 4 {
                standInError = SQLError(kind: .syntax, type: "Parser", message: "unterminated /* comment", range: last.range)
                return (kinds, "Parser Error: unterminated /* comment")
            }
        }
        for span in statements(in: text) {
            helperLock.lock()
            var failure: String?
            do { _ = try helperConnection?.prepare(span.text) } catch let error as NativeError { failure = error.text } catch {}
            helperLock.unlock()
            if let failure, failure.contains("\"exception_type\":\"Parser\"") || failure.hasPrefix("Parser Error") {
                // The place is in the statement: moved to its place in the whole text.
                var parsed = SQLErrorParser.parse(failure, sql: span.text)
                parsed.range = parsed.range.map { ($0.lowerBound + span.range.lowerBound)..<($0.upperBound + span.range.lowerBound) }
                standInError = parsed
                return (kinds, failure)
            }
            let words = tokens(in: span.text).filter { $0.kind != .comment }.prefix(2).map { (span.text as NSString).substring(with: NSRange($0.range)).uppercased() }
            kinds.append(LocalSyntax.kind(byWords: Array(words)))
        }
        _ = whole
        return (kinds, nil)
    }

    private func parse(_ statement: String) -> (kinds: [StatementKind], error: String?) {
        if usesSQLFunctions { return parseWithSQLFunctions(statement) }
        lock.lock(); defer { lock.unlock() }
        var error: duckdb_v2_error_info_handle?
        var iterator: duckdb_v2_statement_iterator_handle?
        guard duckdb_v2_parse_sql(connection, statement, false, &iterator, &error) == DUCKDB_V2_ERROR_NONE else {
            return ([], LocalSyntax.take(&error))
        }
        defer { _ = duckdb_v2_statement_iterator_destroy(&iterator) }
        var kinds: [StatementKind] = []
        while true {
            var parsed: duckdb_v2_sql_statement_handle?
            guard duckdb_v2_statement_iterator_next(iterator, &parsed, &error) == DUCKDB_V2_ERROR_NONE else {
                return (kinds, LocalSyntax.take(&error))
            }
            guard parsed != nil else { break }
            var type = DUCKDB_V2_STATEMENT_TYPE_INVALID
            if duckdb_v2_sql_statement_get_type(parsed, &type, &error) != DUCKDB_V2_ERROR_NONE { _ = duckdb_v2_error_info_destroy(&error) }
            _ = duckdb_v2_sql_statement_destroy(&parsed)
            kinds.append(LocalSyntax.kind(type))
        }
        return (kinds, nil)
    }

    func kind(of statement: String) -> StatementKind {
        let parsed = parse(statement)
        guard parsed.error == nil, parsed.kinds.count == 1 else { return .invalid }
        return parsed.kinds[0]
    }

    func syntaxError(in text: String) -> SQLError? {
        guard let message = parse(text).error else { return nil }
        if usesSQLFunctions, let standInError { return standInError.withLineContext(in: text) }
        return SQLErrorParser.parse(message, sql: text).withLineContext(in: text)
    }

    private static func kind(_ type: DUCKDB_V2_STATEMENT_TYPE) -> StatementKind {
        switch type {
        case DUCKDB_V2_STATEMENT_TYPE_SELECT: return .select
        case DUCKDB_V2_STATEMENT_TYPE_INSERT: return .insert
        case DUCKDB_V2_STATEMENT_TYPE_UPDATE: return .update
        case DUCKDB_V2_STATEMENT_TYPE_DELETE: return .delete
        case DUCKDB_V2_STATEMENT_TYPE_MERGE_INTO: return .merge
        case DUCKDB_V2_STATEMENT_TYPE_CREATE, DUCKDB_V2_STATEMENT_TYPE_CREATE_FUNC: return .create
        case DUCKDB_V2_STATEMENT_TYPE_DROP: return .drop
        case DUCKDB_V2_STATEMENT_TYPE_ALTER: return .alter
        case DUCKDB_V2_STATEMENT_TYPE_COPY, DUCKDB_V2_STATEMENT_TYPE_COPY_DATABASE: return .copy
        case DUCKDB_V2_STATEMENT_TYPE_EXPORT: return .export
        case DUCKDB_V2_STATEMENT_TYPE_ATTACH: return .attach
        case DUCKDB_V2_STATEMENT_TYPE_DETACH: return .detach
        case DUCKDB_V2_STATEMENT_TYPE_SET, DUCKDB_V2_STATEMENT_TYPE_VARIABLE_SET: return .set
        case DUCKDB_V2_STATEMENT_TYPE_PRAGMA: return .pragma
        case DUCKDB_V2_STATEMENT_TYPE_CALL: return .call
        case DUCKDB_V2_STATEMENT_TYPE_EXPLAIN: return .explain
        case DUCKDB_V2_STATEMENT_TYPE_TRANSACTION: return .transaction
        case DUCKDB_V2_STATEMENT_TYPE_LOAD: return .load
        case DUCKDB_V2_STATEMENT_TYPE_UPDATE_EXTENSIONS: return .updateExtensions
        case DUCKDB_V2_STATEMENT_TYPE_PREPARE: return .prepare
        case DUCKDB_V2_STATEMENT_TYPE_EXECUTE: return .execute
        case DUCKDB_V2_STATEMENT_TYPE_VACUUM: return .vacuum
        case DUCKDB_V2_STATEMENT_TYPE_ANALYZE: return .analyze
        case DUCKDB_V2_STATEMENT_TYPE_MULTI: return .multi
        case DUCKDB_V2_STATEMENT_TYPE_INVALID: return .invalid
        default: return .other("statement type \(type.rawValue)")
        }
    }
}

/// Turns what DuckDB says about a failed statement into an `SQLError`.
///
/// With `errors_as_json` (which the engine sets on its connections) the text is
/// `<Type> Error: {"exception_type": ..., "exception_message": ..., "position": "13",
/// "location": "[13,9]", "error_subtype": ...}`; position and length are in bytes of the
/// statement as it was sent. Without it (the parser of LocalSyntax) the text is plain.
enum SQLErrorParser {
    /// - Parameters:
    ///   - sql: the text the caller passed to the engine (ranges are reported in it).
    ///   - sentPrefixBytes: bytes the engine put in front of `sql` before sending it.
    static func parse(_ text: String, sql: String, sentPrefixBytes: Int = 0) -> SQLError {
        var type = "", message = text, subtype: String?, range: UTF16Range?
        var name: String?, listed: [String] = [], errno: Int?
        if let brace = text.firstIndex(of: "{"), let data = String(text[brace...]).data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let body = object["exception_message"] as? String {
            type = object["exception_type"] as? String ?? ""
            message = body
            subtype = object["error_subtype"] as? String
            name = object["name"] as? String
            errno = (object["errno"] as? String).flatMap { Int($0) }
            // (Names are joined with commas, which a name can have: only used when the message has none.)
            listed = (object["candidates"] as? String)?.split(separator: ",").map(String.init) ?? []
            var position = (object["position"] as? String).flatMap { Int($0) }
            var length = 0
            if let location = object["location"] as? String {
                let parts = location.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                if parts.count == 2 { position = position ?? parts[0]; length = parts[1] }
            }
            if let at = position, at >= sentPrefixBytes {
                let map = OffsetMap(sql)
                let start = at - sentPrefixBytes
                if start <= sql.utf8.count {
                    range = map.range(byte: start, length: max(length, 0))
                    if range!.isEmpty, start < sql.utf8.count { range = map.range(byte: start, length: 1) }
                }
            }
        } else if let colon = text.range(of: " Error: ") {
            // "Parser Error: syntax error at or near "x"\n\nLINE 1: ...\n        ^^^"
            type = String(text[..<colon.lowerBound])
            message = String(text[colon.upperBound...])
            if let line = message.range(of: "\n\nLINE ") { message = String(message[..<line.lowerBound]) }
        }
        var missing: String?
        var kind = SQLErrorParser.kind(type: type, message: message)
        if type == "Extension Autoloading" || message.contains("extension that is not loaded") || message.contains("INSTALL ") {
            // "... the 'httpfs' extension ..." / "INSTALL httpfs;"
            if let match = message.range(of: #"INSTALL ([a-z_0-9]+)"#, options: .regularExpression) {
                missing = String(message[match].dropFirst("INSTALL ".count))
            } else if let match = message.range(of: #"'([a-z_0-9]+)' extension"#, options: .regularExpression) {
                missing = message[match].split(separator: "'").first.map(String.init)
            }
            if missing != nil { kind = .missingExtension }
        }
        let offered = SQLErrorParser.candidates(in: message)
        return SQLError(kind: kind, type: type, subtype: subtype, message: message, range: range, missingExtension: missing,
                        cause: missing.map { .missingExtension($0) } ?? SQLErrorParser.cause(message: message, errno: errno),
                        name: name, candidates: offered.isEmpty ? listed : offered)
    }

    /// What DuckDB offers in a message. One line of quoted names: `Candidate bindings: "a",
    /// "b"`, `Candidate tables: "t"`, `Did you mean "x"?` (also `"t.a" or "u.a"`); or the ways
    /// to call a function, one to a line behind "Candidate functions:".
    static func candidates(in message: String) -> [String] {
        let lines = message.components(separatedBy: "\n")
        if let at = lines.firstIndex(where: { $0.contains("Candidate functions:") }) {
            return lines[(at + 1)...].prefix { $0.hasPrefix("\t") }.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        guard let line = lines.first(where: { $0.hasPrefix("Candidate ") || $0.hasPrefix("Did you mean ") }) else { return [] }
        var found: [String] = [], current = "", inside = false
        var characters = Array(line)[...]
        while let character = characters.popFirst() {
            if character == "\"" {
                // A doubled quote inside a quoted name is a quote.
                if inside, characters.first == "\"" { current.append("\""); characters.removeFirst(); continue }
                if inside { found.append(current); current = "" }
                inside.toggle()
            } else if inside { current.append(character) }
        }
        return found
    }

    /// Which of the usual causes a message is about. DuckDB's words (2.0.1): `No files found
    /// that match the pattern "x"` for a pattern and for a single name alike; `Cannot open
    /// file "x": No such file or directory` / `: Permission denied`, with the system's error
    /// number beside it; `Cannot open database "x" in read-only mode: database does not exist`.
    static func cause(message: String, errno: Int?) -> SQLError.Cause {
        func quoted(after marker: String) -> String? {
            guard let start = message.range(of: marker + "\"") else { return nil }
            let rest = message[start.upperBound...]
            // Up to the quote that ends it: the last one of the line, before ":" when something follows.
            let line = rest.prefix { $0 != "\n" }
            if let end = line.range(of: "\": ", options: .backwards) ?? line.range(of: "\" in read-only mode", options: .backwards) { return String(line[..<end.lowerBound]) }
            return line.lastIndex(of: "\"").map { String(line[..<$0]) }
        }
        if let pattern = quoted(after: "No files found that match the pattern ") {
            return pattern.contains(where: { "*?[".contains($0) }) ? .noFilesMatch(pattern) : .fileNotFound(pattern)
        }
        let denied = errno == Int(EACCES) || errno == Int(EPERM) || message.contains("Permission denied") || message.contains("Operation not permitted")
        let absent = errno == Int(ENOENT) || message.contains("No such file or directory") || message.contains("database does not exist")
        guard denied || absent else { return .other }
        guard let path = quoted(after: "Cannot open file ") ?? quoted(after: "Cannot open database ") ?? quoted(after: "") else { return .other }
        return denied ? .permissionDenied(path) : .fileNotFound(path)
    }

    static func isInterrupt(_ text: String) -> Bool {
        text.hasPrefix("INTERRUPT Error") || text.contains("\"exception_type\":\"Interrupt\"") || text.contains("\"exception_type\":\"INTERRUPT\"")
    }

    private static func kind(type: String, message: String) -> SQLError.Kind {
        switch type {
        case "Parser", "Syntax": return .syntax
        case "Binder", "Not implemented", "Parameter Not Resolved", "Parameter Not Allowed": return .binding
        case "Catalog", "Dependency": return .catalog
        case "Conversion", "Out of Range", "Invalid Input", "Invalid type", "Mismatch Type", "Decimal", "Division by zero", "Value out of range", "Serialization", "Sequence":
            return .execution
        case "IO", "HTTP", "Network", "Connection", "Permission", "Invalid Configuration": return .io
        case "Constraint", "Transaction": return .constraint
        case "TransactionContext": return message.contains("aborted") ? .transactionAborted : .constraint
        case "Out of Memory": return .resources
        case "Extension Autoloading", "Missing Extension": return .missingExtension
        default: return .other
        }
    }
}

/// DuckDB's tokenizer and parser on their own, without an engine (for the mock engine and for tests).
public enum DuckDBSyntax {
    public static func make() throws -> SQLSyntax { try ExitGuard.shared.during { try LocalSyntax() } }
    /// The same answers without DuckDB's v2 calls, from SQL functions alone: see `LocalSyntax.usesSQLFunctions`.
    public static func makeUsingSQLFunctions() throws -> SQLSyntax { try ExitGuard.shared.during { try LocalSyntax(usingSQLFunctions: true) } }
}

/// Whether a number that JSONSerialization read was `true` or `false` in the text (and not 1 or 0).
private func jsonNumberIsBoolean(_ number: NSNumber) -> Bool {
    #if canImport(Darwin)
    return CFGetTypeID(number) == CFBooleanGetTypeID()
    #else
    // (No CoreFoundation to ask: a boolean is one of the two shared objects, and its type is a char's.)
    return number === NSNumber(value: true) || number === NSNumber(value: false) || String(cString: number.objCType) == "c"
    #endif
}
