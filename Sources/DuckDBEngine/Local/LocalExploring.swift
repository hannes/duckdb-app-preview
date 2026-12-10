// Runs that cannot change anything, and a look at the file system without reading files.
import Foundation

extension LocalSession {
    /// PRAGMAs that only read. Every other one is refused in a read-only run: DuckDB runs
    /// `PRAGMA enable_profiling` and the like inside a read-only transaction without complaint.
    static let readingPragmas: Set<String> = [
        "table_info", "show", "show_tables", "show_tables_expanded", "show_databases", "database_list", "database_size", "storage_info",
        "metadata_info", "version", "platform", "user_agent", "functions", "collations",
    ]
    /// The statements that write and can stand inside a query, as a CTE.
    private static let writingWords: Set<String> = ["INSERT", "UPDATE", "DELETE", "MERGE", "TRUNCATE"]
    private static let wholeFileFunctions: Set<String> = ["read_text", "read_blob"]

    static func refused(_ message: String, range: UTF16Range? = nil) -> SQLError {
        SQLError(kind: .other, type: "Read-only", subtype: SQLError.readOnlyRefused, message: message, range: range)
    }

    private static func name(of kind: StatementKind) -> String {
        switch kind {
        case .other(let name): return name
        case .set: return "SET, RESET or USE"
        case .load: return "INSTALL or LOAD"
        case .transaction: return "BEGIN, COMMIT or ROLLBACK"
        case .updateExtensions: return "UPDATE EXTENSIONS"
        case .multi: return "several statements in one"
        default: return "\(kind)".uppercased()
        }
    }

    /// A read-only run: what the text shows is refused first, the rest runs inside a
    /// transaction DuckDB opened READ ONLY, which is rolled back whatever happens.
    func readOnly(_ statement: StatementSpan, kind: StatementKind, options: RunOptions, tick: @escaping () -> Bool) -> RunOutcome.Status {
        if isInTransaction {
            return .failed(LocalSession.refused("This session is inside a transaction, and a read-only run needs one of its own. COMMIT or ROLLBACK first."))
        }
        if kind == .invalid {
            // Nothing that does not parse runs. DuckDB says what is wrong, with its place.
            do { _ = try worker.connection.prepare(statement.text) } catch let error as NativeError {
                return .failed(sqlError(error.text, statement: statement))
            } catch { return .failed(LocalSession.closedError) }
            return .failed(LocalSession.refused("This statement could not be told to be a query, so it is not run read-only.", range: statement.range))
        }
        if readOnlyChecksText {
            // What the database says about its functions is asked with a statement: an interrupt that arrives then
            // ends this run as an interrupt, and not as a refusal of a function that "is not known".
            guard previewRules().isRead else { return wasInterrupted ? .interrupted : .failed(LocalSession.closedError) }
            if let refusal = readOnlyRefusal(of: statement, kind: kind) { return wasInterrupted ? .interrupted : .failed(refusal) }
        }
        do { _ = try worker.connection.execute("BEGIN TRANSACTION READ ONLY") } catch let error as NativeError {
            if wasInterrupted || SQLErrorParser.isInterrupt(error.text) { return .interrupted }
            return .failed(sqlError(error.text, statement: statement))
        } catch { return .failed(LocalSession.closedError) }
        defer {
            // An interrupt that arrives late must not leave the transaction open: ask again.
            for _ in 0..<3 { if (try? worker.connection.execute("ROLLBACK")) != nil { break } }
        }
        if let cap = options.maxTextFileBytes, let tooLarge = fileOverCap(in: statement, cap: cap) { return wasInterrupted ? .interrupted : .failed(tooLarge) }
        let status = kind == .select ? query(statement, limit: nil, tick: tick) : toStore(statement, kind: kind, prepared: nil, limit: nil, tick: tick)
        if case .failed(var error) = status, error.type == "TransactionContext" || error.message.contains("read-only mode") {
            // DuckDB's own refusal: "Cannot write to database "x" - transaction is launched in read-only mode".
            error.subtype = SQLError.readOnlyRefused
            return .failed(error)
        }
        return status
    }

    /// What the text of a statement shows that a read-only transaction of DuckDB would let
    /// through (measured with 2.0.1; ARCHITECTURE.md has the list). `nil`: nothing.
    func readOnlyRefusal(of statement: StatementSpan, kind: StatementKind) -> SQLError? {
        let syntax = instance.syntax
        let text = statement.text as NSString
        let tokens = syntax.tokens(in: statement.text).filter { $0.kind != .comment }
        func lexeme(_ index: Int) -> String { text.substring(with: NSRange(tokens[index].range)) }
        func place(_ range: UTF16Range) -> UTF16Range { (range.lowerBound + statement.range.lowerBound)..<(range.upperBound + statement.range.lowerBound) }
        let onlyQueries = "A read-only run takes queries only (SELECT, FROM, WITH, VALUES, DESCRIBE, SHOW, SUMMARIZE, EXPLAIN of a query, and PRAGMAs that read)"
        var body = statement.text
        switch kind {
        case .select: break
        case .explain:
            // EXPLAIN [ANALYZE] [(options)] <statement>: EXPLAIN ANALYZE runs what it explains.
            var index = 1
            if index < tokens.count, lexeme(index).uppercased() == "ANALYZE" { index += 1 }
            if index < tokens.count, lexeme(index) == "(" {
                var depth = 0
                while index < tokens.count {
                    if lexeme(index) == "(" { depth += 1 } else if lexeme(index) == ")" { depth -= 1 }
                    index += 1
                    if depth == 0 { break }
                }
            }
            guard index < tokens.count else { return LocalSession.refused("\(onlyQueries); there is nothing to explain here.", range: statement.range) }
            body = text.substring(from: tokens[index].range.lowerBound)
            let inner = syntax.kind(of: body)
            guard inner == .select else {
                return LocalSession.refused("\(onlyQueries); this explains a statement that is not a query (\(LocalSession.name(of: inner))).", range: statement.range)
            }
        case .pragma:
            let name = tokens.count > 1 ? lexeme(1).lowercased() : ""
            let assigns = tokens.contains { text.substring(with: NSRange($0.range)) == "=" }
            guard LocalSession.readingPragmas.contains(name), !assigns else {
                return LocalSession.refused("\(onlyQueries); PRAGMA \(name) is not known to only read. The same information is usually in a table function: duckdb_settings(), duckdb_tables(), pragma_table_info('t').",
                                            range: statement.range)
            }
            return nil
        case .multi:
            // PIVOT without its values: DuckDB first creates a type that holds them.
            return LocalSession.refused("\(onlyQueries); this is several statements to DuckDB. A PIVOT must list its values to be run read-only: PIVOT t ON c IN ('a', 'b') USING sum(x).",
                                        range: statement.range)
        default:
            return LocalSession.refused("\(onlyQueries); this is a statement that changes something (\(LocalSession.name(of: kind))).", range: statement.range)
        }
        // A CTE that writes: WITH x AS (INSERT ... RETURNING ...) SELECT ... is a query to the parser.
        for index in tokens.indices.dropFirst() where tokens[index].kind == .keyword || tokens[index].kind == .identifier {
            guard lexeme(index - 1) == "(", LocalSession.writingWords.contains(lexeme(index).uppercased()) else { continue }
            return LocalSession.refused("This query has a part that writes (\(lexeme(index).uppercased()) inside WITH), so it is not run read-only.", range: place(tokens[index].range))
        }
        if let denied = previewRules().changes(in: body, syntax: syntax) {
            return LocalSession.refused("\(denied.name)() \(denied.why), so this query is not run read-only.", range: statement.range)
        }
        return nil
    }

    /// What DuckDB's plan says about a statement and the `content` column of `read_text` and
    /// `read_blob` (nothing runs, no file is opened): each scan of those functions lists the
    /// columns it reads ("Projections"), after the optimizer has dropped the ones nothing
    /// uses. So `count(*)`, `SELECT filename, size`, `SELECT * EXCLUDE (content)` read
    /// nothing, and `SELECT *`, `WHERE content LIKE ...` do.
    enum WholeFileReading: Equatable {
        /// There are such scans and none reads content.
        case none
        /// A scan reads content.
        case content
        /// The plan has no such scan, or not in the shape that is known: taken as reading.
        case unknown
        /// There is no plan: the statement is wrong, and will say so itself.
        case noPlan
    }
    func wholeFileReading(_ statement: String) -> WholeFileReading {
        guard let rows = try? worker.connection.execute("EXPLAIN (FORMAT JSON) \(statement)") else { return .noPlan }
        guard rows.columnCount >= 2, rows.rowCount >= 1, let json = rows.cell(0, 1)?.data(using: .utf8),
              let plan = try? JSONSerialization.jsonObject(with: json) as? [[String: Any]] else { return .unknown }
        var scans = 0, reads = false
        func visit(_ node: [String: Any]) {
            let info = node["extra_info"] as? [String: Any] ?? [:]
            let function = ((info["Function"] as? String) ?? (node["name"] as? String) ?? "").lowercased()
            if LocalSession.wholeFileFunctions.contains(function) {
                scans += 1
                // One column is a string, several are a list, none is an empty string.
                let columns = (info["Projections"] as? [String]) ?? (info["Projections"] as? String).map { $0.isEmpty ? [] : [$0] }
                if columns?.contains(where: { $0.lowercased() == "content" }) ?? true { reads = true }
            }
            for child in node["children"] as? [[String: Any]] ?? [] { visit(child) }
        }
        plan.forEach(visit)
        return scans == 0 ? .unknown : (reads ? .content : .none)
    }

    /// With a cap in force: the error of a statement in which `read_text` or `read_blob`
    /// would read a local file whole that is larger than `cap`, or files whose sizes cannot
    /// be had beforehand. Only when the statement reads their content (`wholeFileReading`).
    ///
    /// Where the files are is looked for in the statement and in the views and macros of the
    /// user's that it names (what `FROM notes_view` reads is in the view). The sizes are
    /// asked of DuckDB itself, inside the transaction, with each location as it is written:
    /// `read_blob` gives names and sizes without reading (measured: 600 MB, under a
    /// millisecond). It fails closed: content that is read from a location that cannot be
    /// asked about by itself (the parameter of a macro, anything that is not a value of its
    /// own), or from no location that was found, is `.fileSizeUnknown`. Not asked for
    /// remote locations.
    private func fileOverCap(in statement: StatementSpan, cap: Int) -> SQLError? {
        let syntax = instance.syntax
        let policy = PreviewPolicy.standard
        func calls(in sql: String) -> [(name: String, argument: String?, at: Int)] {
            let text = sql as NSString
            let tokens = syntax.tokens(in: sql)
            func lexeme(_ token: Token) -> String { text.substring(with: NSRange(token.range)) }
            return policy.calls(in: sql, tokens: tokens).filter { LocalSession.wholeFileFunctions.contains($0.name) }.map { call in
                // The first argument, as it is written: up to the comma or parenthesis that ends it.
                var depth = 0, index = call.argument, end = call.argument
                scan: while index < tokens.count {
                    let token = tokens[index]
                    index += 1
                    if token.kind == .comment { continue }
                    if token.kind == .operator {
                        switch lexeme(token) {
                        case "[", "(", "{": depth += 1
                        case "]", "}": depth -= 1
                        case ")": if depth == 0 { break scan }; depth -= 1
                        case ",": if depth == 0 { break scan }
                        default: break
                        }
                    }
                    end = index
                }
                let at = tokens[call.argument - 1].range.lowerBound
                guard end > call.argument else { return (call.name, nil, at) }
                return (call.name, text.substring(with: NSRange(location: tokens[call.argument].range.lowerBound,
                                                               length: tokens[end - 1].range.upperBound - tokens[call.argument].range.lowerBound)), at)
            }
        }
        // The statement's own calls, with their place; and those of the views and macros it names, and of theirs.
        var found: [(name: String, argument: String?, range: UTF16Range)] = calls(in: statement.text).map {
            ($0.name, $0.argument, (statement.range.lowerBound + $0.at)..<(statement.range.lowerBound + $0.at + 1))
        }
        let rules = previewRules()
        var seen: Set<String> = [], waiting = Array(PreviewRules.names(in: statement.text, syntax: syntax))
        while let name = waiting.popLast() {
            guard seen.insert(name).inserted, let definition = rules.definitions[name] else { continue }
            found += calls(in: definition).map { ($0.name, $0.argument, statement.range) }
            waiting += PreviewRules.names(in: definition, syntax: syntax)
        }
        guard !found.isEmpty else { return nil }
        switch wholeFileReading(statement.text) {
        case .none, .noPlan: return nil
        case .content, .unknown: break
        }
        let megabytes = { (bytes: Int) in String(format: "%.1f MB", Double(bytes) / 1_000_000) }
        func unknown(_ name: String, _ location: String, _ range: UTF16Range) -> SQLError {
            SQLError(kind: .resources, type: "IO",
                     message: "\(name)() reads whole files into one value, and the sizes of the files at \(location) cannot be checked before the statement runs "
                        + "(a read-only run reads files of up to \(megabytes(cap)) that way). "
                        + "Give the location as a string or a pattern, such as \(name)('dir/*.txt'), or select only filename, size and last_modified.",
                     range: range, cause: .fileSizeUnknown(location: location))
        }
        for call in found {
            guard let argument = call.argument else { continue }
            if !policy.remoteSources(in: argument, syntax: syntax).isEmpty { continue }
            // Is the location a value of its own? (Where a table function stands, DuckDB 2.0.1
            // still takes a name it cannot resolve for a string, with a warning: a macro's
            // parameter `p` would be asked about as the file "p". As an expression it is an error.)
            guard (try? worker.connection.execute("SELECT (\(argument)\n) IS NULL")) != nil else { return unknown(call.name, argument, call.range) }
            let rows: NativeRows
            do { rows = try worker.connection.execute("SELECT filename, size FROM read_blob(\(argument)\n) WHERE size > \(cap) ORDER BY size DESC LIMIT 1") } catch let error as NativeError {
                // A file that is not there or may not be read: the statement says so itself, better.
                switch SQLErrorParser.parse(error.text, sql: "").cause {
                case .fileNotFound, .noFilesMatch, .permissionDenied: continue
                default: return unknown(call.name, argument, call.range)
                }
            } catch { continue }
            guard rows.rowCount > 0, let file = rows.cell(0, 0), let size = rows.cell(0, 1).flatMap({ Int($0) }) else { continue }
            // Not a refusal of a write: the statement only reads, but more than a value should hold.
            return SQLError(kind: .resources, type: "IO",
                            message: "\(call.name)() would read \(file) whole (\(megabytes(size))); a read-only run reads files of up to \(megabytes(cap)) that way. "
                                + "To see how it begins, peek at the file; to list files, select filename, size and last_modified without content; to query it, use read_csv, read_json or read_parquet.",
                            range: call.range, cause: .fileTooLargeToRead(path: file, size: size, limit: cap))
        }
        return nil
    }
}

extension PreviewRules {
    /// For a read-only run of a query: the first call in it that changes something, by what
    /// the database says about its functions, views and macros. Unlike the rules of typing,
    /// remote files and locations that are computed do not count: reading is allowed.
    func changes(in sql: String, syntax: SQLSyntax) -> (name: String, why: String)? {
        let policy = PreviewPolicy.standard
        for call in policy.calls(in: sql, tokens: syntax.tokens(in: sql)) {
            if policy.deniedFunctions.contains(call.name) || deniedCalls.contains(call.name) { return (call.name, "changes something or runs SQL of its own") }
            if call.afterFrom, !PreviewRules.notCalls.contains(call.name), !tableFunctions.contains(call.name), !policy.fileFunctions.contains(call.name) {
                return (call.name, "is not a table function that is known to only read")
            }
        }
        for name in PreviewRules.names(in: sql, syntax: syntax) {
            if case .deniedFunction(let function)? = tainted[name] { return (name, "reaches \(function)(), which changes something") }
        }
        return nil
    }
}

extension LocalInstance {
    /// The home directory DuckDB expands `~` to in this instance: its `home_directory` when
    /// the instance was opened with one, else the home of the user the app runs as.
    var homeDirectory: String {
        if let set = options.settings["home_directory"], !set.isEmpty { return set }
        return NSHomeDirectory()
    }

    func expandingHome(_ path: String) -> String {
        if path == "~" { return homeDirectory }
        if path.hasPrefix("~/") { return (homeDirectory as NSString).appendingPathComponent(String(path.dropFirst(2))) }
        return path
    }

    private static let files = DispatchQueue(label: "org.duckdb.DuckDB.engine.files", qos: .userInitiated, attributes: .concurrent)

    private static func ioError(_ message: String, _ cause: SQLError.Cause = .other) -> EngineError {
        .sql(SQLError(kind: .io, type: "IO", message: message, cause: cause))
    }

    /// A system error about a path, in words that say which of the usual things it is.
    private static func ioError(_ error: Error, path: String, directory: Bool) -> EngineError {
        let cocoa = error as NSError
        let code = (cocoa.userInfo[NSUnderlyingErrorKey] as? NSError)?.code ?? cocoa.code
        let posix = cocoa.domain == NSPOSIXErrorDomain || cocoa.userInfo[NSUnderlyingErrorKey] != nil
        if (posix && code == Int(ENOENT)) || cocoa.code == NSFileReadNoSuchFileError || cocoa.code == NSFileNoSuchFileError {
            return ioError("No \(directory ? "directory" : "file") found at \"\(path)\".", .fileNotFound(path))
        }
        if (posix && (code == Int(EACCES) || code == Int(EPERM))) || cocoa.code == NSFileReadNoPermissionError {
            return ioError("Permission denied: \"\(path)\" may not be read.", .permissionDenied(path))
        }
        return ioError("Cannot read \"\(path)\": \(cocoa.localizedDescription)")
    }

    func listDirectory(_ path: String, limit: Int, timeBudget: TimeInterval) async throws -> DirectoryListing {
        let expanded = expandingHome(path)
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<DirectoryListing, Error>) in
            LocalInstance.files.async {
                continuation.resume(with: Result { try LocalInstance.list(expanded, limit: max(0, limit), timeBudget: timeBudget) })
            }
        }
    }

    /// With opendir and lstat: one entry at a time, so that the limit and the time hold in
    /// a directory of any size, and no file is opened. A symbolic link is what it points to
    /// (a link to a directory is a directory), or itself when it points nowhere.
    static func list(_ path: String, limit: Int, timeBudget: TimeInterval) throws -> DirectoryListing {
        let started = monotonicSeconds()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { throw ioError("No directory found at \"\(path)\".", .fileNotFound(path)) }
        guard isDirectory.boolValue else { throw ioError("\"\(path)\" is a file, not a directory.") }
        guard let directory = opendir(path) else {
            throw errno == EACCES || errno == EPERM ? ioError("Permission denied: \"\(path)\" may not be read.", .permissionDenied(path)) : ioError("Cannot read \"\(path)\": \(String(cString: strerror(errno)))")
        }
        defer { closedir(directory) }
        var entries: [DirectoryEntry] = []
        var complete = true
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: $0.pointee)) { String(cString: $0) } }
            if name == "." || name == ".." { continue }
            if entries.count >= limit || monotonicSeconds() - started > timeBudget { complete = false; break }
            let full = (path as NSString).appendingPathComponent(name)
            var info = stat()
            guard stat(full, &info) == 0 || lstat(full, &info) == 0 else { continue }
            let isFolder = (info.st_mode & S_IFMT) == S_IFDIR
            #if canImport(Darwin)
            let changed = info.st_mtimespec
            #else
            let changed = info.st_mtim
            #endif
            let modified = Date(timeIntervalSince1970: Double(changed.tv_sec) + Double(changed.tv_nsec) / 1e9)
            entries.append(DirectoryEntry(name: name, path: full, isDirectory: isFolder, size: isFolder ? 0 : Int(info.st_size), modified: modified, isHidden: name.hasPrefix(".")))
        }
        entries.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return DirectoryListing(path: path, entries: entries, isComplete: complete)
    }

    func peek(_ path: String, maxBytes: Int) async throws -> FilePeek {
        let expanded = expandingHome(path)
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<FilePeek, Error>) in
            LocalInstance.files.async {
                continuation.resume(with: Result { try LocalInstance.head(expanded, maxBytes: max(0, maxBytes)) })
            }
        }
    }

    static func head(_ path: String, maxBytes: Int) throws -> FilePeek {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { throw ioError("No file found at \"\(path)\".", .fileNotFound(path)) }
        guard !isDirectory.boolValue else { throw ioError("\"\(path)\" is a directory, not a file.") }
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path)) } catch { throw ioError(error, path: path, directory: false) }
        defer { try? handle.close() }
        let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.intValue ?? 0
        let data: Data
        do { data = try handle.read(upToCount: maxBytes) ?? Data() } catch { throw ioError(error, path: path, directory: false) }
        let complete = data.count >= size
        if data.contains(0) { return FilePeek(path: path, text: "", byteSize: size, bytesRead: data.count, isComplete: complete, isText: false) }
        // A cut may fall inside a character: up to three bytes less still decode.
        for dropped in 0...(complete ? 0 : min(3, data.count)) {
            if let text = String(data: data.dropLast(dropped), encoding: .utf8) {
                return FilePeek(path: path, text: text, byteSize: size, bytesRead: data.count - dropped, isComplete: complete && dropped == 0, isText: true)
            }
        }
        let text = String(data: data, encoding: .isoLatin1) ?? ""
        return FilePeek(path: path, text: text, byteSize: size, bytesRead: data.count, isComplete: complete, isText: true)
    }
}
