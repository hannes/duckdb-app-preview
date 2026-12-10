// The tools the model is given, carried out by the app on the engine's contract. The model
// can only READ: every statement it asks for goes through `Session.preview`, which is the
// live preview's gate (ARCHITECTURE.md, "Live querying: the rules"): one statement, a query,
// no function with effects, a read-only transaction, a row cap, a time budget, remote files
// only under the cache rules. Anything else it may only PROPOSE; the person runs it.
//
// What a tool answers is text for a small model: short, with the names and types it needs
// to write the next statement, never more than a screenful of rows.
import Assistant
import DuckDBEngine
import Foundation
import struct VegaLite.DataTable
import struct VegaLite.Scene
import struct VegaLite.SpecError

/// A file or folder the person dropped on the window: something to ask about.
public struct AskSubject: Codable, Equatable, Sendable, Identifiable {
    public var path: String
    public var id: String { path }
    public init(path: String) { self.path = path }

    public var name: String { (path as NSString).lastPathComponent }
    public var isFolder: Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
    }

    static let readable: Set<String> = ["csv", "tsv", "txt", "parquet", "json", "jsonl", "ndjson", "xlsx"]
    public static func isReadable(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) else { return false }
        return directory.boolValue || (readable.contains(url.pathExtension.lowercased()) && AskFileFacts.isRegularFile(url.path))
    }

    /// What stands after FROM to read it: the path as a string, a pattern for a folder (the
    /// kind of file it holds most of), `read_xlsx` for a workbook.
    public var source: String {
        if isFolder {
            let files = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
            let counts = Dictionary(grouping: files.map { ($0 as NSString).pathExtension.lowercased() }.filter(Self.readable.contains), by: { $0 }).mapValues(\.count)
            let kind = counts.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key ?? "parquet"
            return AskSQL.literal(path + "/*." + kind)
        }
        if (path as NSString).pathExtension.lowercased() == "xlsx" { return "read_xlsx(\(AskSQL.literal(path)))" }
        return AskSQL.literal(path)
    }
}

public enum AskSQL {
    public static func literal(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "''", options: .literal) + "'" }

    public static func identifier(_ name: String) -> String {
        let plain = name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "_" } && !(name.first?.isNumber ?? true)
            && !GridModelKeywords.contains(name.lowercased())
        return plain ? name : "\"" + name.replacingOccurrences(of: "\"", with: "\"\"", options: .literal) + "\""
    }

    /// The words that must be quoted as names (the common ones; DuckDB accepts a quoted name anywhere).
    static let GridModelKeywords: Set<String> = ["all", "and", "as", "by", "case", "create", "default", "desc", "from", "group", "in", "join", "limit", "not", "null",
                                                 "on", "or", "order", "select", "table", "to", "union", "using", "values", "where", "with"]

    /// Options of statements that carry credentials. A statement with one of them is never
    /// proposed, shown or kept: secrets are made in the app's own form, which hands the
    /// values to DuckDB as parameters (ARCHITECTURE.md, "Secrets").
    static let secretOptions = ["secret", "key_id", "token", "bearer_token", "password", "connection_string", "access_key", "session_token", "account_key", "api_key"]

    /// The text with the values of credential options masked: `SECRET 'abc'` becomes
    /// `SECRET '•••'`. Applied to everything of a conversation that is kept or copied.
    /// A credential's name may have something before it (`s3_secret_access_key`, `http_proxy_password`), its value
    /// may be written with dollars or with escapes, and it may stand inside a location or a connection string
    /// (`postgres://name:password@host`, `password=…`, `?token=…`).
    public static func scrubbed(_ text: String) -> String {
        let words = (secretOptions + ["passwd", "encryption_key", "credential"]).joined(separator: "|")
        let rules: [(String, String)] = [
            ("(?i)(?<![\\w'])([a-z0-9_]*(?:\(words))s?)(\\s*(?:=|:|\\bTO\\b)?\\s*)(?:E'(?:[^'\\\\]|''|\\\\[\\s\\S])*'|'(?:[^']|'')*'|\\$([a-z_]*)\\$[\\s\\S]*?\\$\\3\\$)", "$1$2'•••'"),
            ("(://[^/\\s:@']*:)[^@/\\s']+(@)", "$1•••$2"),
            ("(?i)(?<![a-z0-9])((?:[a-z0-9_]*(?:secret|token|password|passwd|access_key|accesskey|account_key|accountkey|api_key|apikey|signature|credential))=)[^\\s'&;•]+", "$1•••"),
        ]
        var text = text
        for (pattern, template) in rules {
            guard let expression = try? NSRegularExpression(pattern: pattern) else { continue }
            text = expression.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: template)
        }
        return text
    }

    public static func namesSecret(_ sql: String) -> Bool {
        // (Between the words: spaces, or a comment.)
        let gap = "(?:\\s|/\\*[\\s\\S]*?\\*/|--[^\\n]*(?:\\n|$))+"
        return scrubbed(sql) != sql || sql.range(of: "create\(gap)(or\(gap)replace\(gap))?((persistent|temporary)\(gap))?secret", options: [.regularExpression, .caseInsensitive]) != nil
    }
}

/// The preview's policy as the model's tools use it: the window's own, with more time (a
/// person is waiting for an answer, not typing) and the functions that list secrets denied.
public enum AskPolicy {
    public static let timeBudget: TimeInterval = 10
    public static func policy(from base: PreviewPolicy) -> PreviewPolicy {
        var policy = base
        policy.timeBudget = max(base.timeBudget, timeBudget)
        policy.remoteTimeBudget = max(base.remoteTimeBudget, 20)
        policy.deniedFunctions += ["duckdb_secrets", "which_secret", "duckdb_secret_types"]
        return policy
    }
}

/// When a statement names a local path or pattern that matches no file, the model is told what
/// IS there: a folder that holds only folders (hive-partitioned data: `year=2024/month=1/...`)
/// lists nothing with `glob('folder/*')`, and a 9B model then says "the folder is empty"
/// (evaluation: every question about such a folder); a guessed file name gets the names
/// that exist beside it. Names only, of one folder, local paths only: what `glob` itself
/// would have shown. `nil`: there is nothing to add.
public enum AskListingHint {
    static let maxNames = 12

    /// A statement that lists files (no rows from it means that no file matched, not that no row passed a filter).
    static func isListing(_ sql: String) -> Bool {
        sql.range(of: "\\b(glob|read_blob|read_text)\\s*\\(", options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The quoted strings of a statement that read like local paths.
    static func paths(in sql: String) -> [String] {
        var found: [String] = []
        var current: String?
        var index = sql.startIndex
        while index < sql.endIndex {
            let character = sql[index]
            if character == "'" {
                if let text = current {
                    let next = sql.index(after: index)
                    if next < sql.endIndex, sql[next] == "'" { current = text + "'"; index = sql.index(after: next); continue }
                    if text.hasPrefix("/") || text.hasPrefix("~/") || text.contains("/") || text.contains("*") || text.contains(".") { found.append(text) }
                    current = nil
                } else { current = "" }
            } else if current != nil { current?.append(character) }
            index = sql.index(after: index)
        }
        return found.filter { !$0.contains("://") && !$0.contains("\n") && $0.count < 1_000 }
    }

    public static func words(for sql: String, home: String?, fileManager: FileManager = .default) -> String? {
        for path in paths(in: sql) {
            if let words = words(forPath: path, home: home, fileManager: fileManager) { return words }
        }
        return nil
    }

    static func words(forPath written: String, home: String?, fileManager: FileManager) -> String? {
        let home = home ?? NSHomeDirectory()
        var path = written
        if path == "~" { path = home } else if path.hasPrefix("~/") { path = home + String(path.dropFirst(1)) }
        guard path.hasPrefix("/") else { return nil }
        func shown(_ full: String) -> String { full == home ? "~" : (full.hasPrefix(home + "/") ? "~" + full.dropFirst(home.count) : full) }
        func isDirectory(_ full: String) -> Bool {
            var directory: ObjCBool = false
            return fileManager.fileExists(atPath: full, isDirectory: &directory) && directory.boolValue
        }
        func entries(_ folder: String) -> (folders: [String], files: [String]) {
            let names = ((try? fileManager.contentsOfDirectory(atPath: folder)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
            return (names.filter { isDirectory(folder + "/" + $0) }, names.filter { !isDirectory(folder + "/" + $0) })
        }
        func list(_ names: [String]) -> String {
            names.prefix(maxNames).joined(separator: ", ") + (names.count > maxNames ? ", and \(names.count - maxNames) more" : "")
        }
        // The folder before the first part with a wildcard (or the file's own folder), and the nearest one that exists.
        var parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if let wild = parts.firstIndex(where: { $0.contains("*") || $0.contains("?") || $0.contains("[") }) { parts = Array(parts[..<wild]) }
        else if !isDirectory(path) { parts = Array(parts.dropLast()) }
        var folder = "/" + parts.joined(separator: "/")
        var missing: String?
        while folder != "/", !isDirectory(folder) {
            missing = folder
            folder = (folder as NSString).deletingLastPathComponent
        }
        guard folder != "/" else { return nil }
        let (folders, files) = entries(folder)
        if let missing {
            let what = folders.isEmpty && files.isEmpty ? "is empty" : "has: " + list(folders.map { $0 + "/" } + files)
            return "There is no \(shown(missing)). The folder \(shown(folder)) \(what)."
        }
        if files.isEmpty, !folders.isEmpty {
            return "\(shown(folder)) has no files of its own, but \(folders.count) \(folders.count == 1 ? "folder" : "folders"): \(list(folders.map { $0 + "/" })). "
                + "A pattern with one * does not look inside folders: list everything below with glob('\(shown(folder))/**'), and read it with '\(shown(folder))/**/*.parquet' (or *.csv)."
        }
        if files.isEmpty { return "The folder \(shown(folder)) is empty." }
        return "The folder \(shown(folder)) has: " + list(folders.map { $0 + "/" } + files) + "."
    }
}

/// A count of every row of a large set of text files (CSV, JSON, also compressed) reads all of them: minutes for a
/// few GB, far beyond the tool's time limit. When the question does not ask for a number of rows (a bare path, "what
/// is in this folder?"), the statement is not run and the model is told that the file facts are enough (evaluation:
/// 4 GB read for a count nobody asked for). When the question asks for it, it runs as written.
public enum AskLargeCount {
    static let bytes: Int64 = 500_000_000

    static func asksForRows(_ question: String) -> Bool {
        question.range(of: "\\b(how many|how much|count|number of|rows?|records?|lines|entries|total|sum|average|per|each|most|least|top|biggest|largest|every|all)\\b", options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// A bare count: count(*) or count() over files, with no WHERE and no GROUP BY.
    static func isBareCount(_ sql: String) -> Bool {
        let low = sql.lowercased()
        return low.range(of: "count\\s*\\(\\s*\\*?\\s*\\)", options: .regularExpression) != nil
            && low.range(of: "\\b(where|group\\s+by|join|having|limit)\\b", options: .regularExpression) == nil
    }

    static func textBytes(of sql: String, home: String) -> (files: Int, bytes: Int64) {
        let files = textFiles(of: sql, home: home)
        return (files.count, files.reduce(0) { $0 + $1.bytes })
    }

    /// The text files (CSV, JSON, also compressed) a statement reads, patterns expanded, by name, with their sizes.
    static func textFiles(of sql: String, home: String) -> [(path: String, bytes: Int64)] {
        var files: [(path: String, bytes: Int64)] = []
        for written in AskListingHint.paths(in: sql) {
            var path = written
            if path.hasPrefix("~/") { path = home + String(path.dropFirst(1)) }
            guard path.hasPrefix("/") else { continue }
            let low = path.lowercased()
            guard [".csv", ".tsv", ".json", ".jsonl", ".ndjson", ".txt"].contains(where: { low.contains($0) }) else { continue }
            var found = glob_t()
            defer { globfree(&found) }
            guard glob(path, 0, nil, &found) == 0 else { continue }
            for index in 0..<Int(found.gl_pathc) {
                guard let name = found.gl_pathv[index] else { continue }
                // (A link counts as what it points to.)
                var info = stat()
                if stat(name, &info) == 0 { files.append((String(cString: name), Int64(info.st_size))) }
            }
        }
        return files.sorted { $0.path < $1.path }
    }

    public static func words(for sql: String, question: String?, home: String) -> String? {
        guard let question, !asksForRows(question.components(separatedBy: "\n\n").first ?? question), isBareCount(sql) else { return nil }
        let (files, total) = textBytes(of: sql, home: home)
        guard total > bytes else { return nil }
        return "Not run: this would read every row of \(files) text \(files == 1 ? "file" : "files") (\(ByteCount.text(total)) on disk), which takes much longer than the time limit, "
            + "and the question does not ask for a number of rows. Say what is there from the file facts (how many files, their sizes) and from ONE file (its columns, a few rows)."
    }
}

/// A statement over a pattern of files that was stopped at the time limit comes back one file at a time: the count of
/// fourteen day files as fourteen statements, each under the limit, until the steps are used up (evaluation: 9 GB read
/// and no total; later again, 50 s for seven of fourteen files, although the words at the stop say not to). After such a
/// stop, the files of the pattern may still be read one by one for a sample: two of them. The third is not run.
public enum AskSplitRead {
    static let filesAfterStop = 2

    static func expanded(_ path: String, home: String) -> String { path.hasPrefix("~/") ? home + String(path.dropFirst(1)) : path }
    static func isPattern(_ path: String) -> Bool { path.contains("*") || path.contains("?") || path.contains("[") }

    /// The file patterns a statement reads (paths with a wildcard), from the root.
    static func patterns(in sql: String, home: String) -> [String] {
        AskListingHint.paths(in: sql).filter(isPattern).map { expanded($0, home: home) }.filter { $0.hasPrefix("/") }
    }

    /// The single files a statement names that one of the patterns covers.
    static func files(in sql: String, under patterns: [String], home: String) -> [String] {
        AskListingHint.paths(in: sql).filter { !isPattern($0) }.map { expanded($0, home: home) }
            .filter { file in patterns.contains { fnmatch($0, file, 0) == 0 } }
    }

    /// What stands under the stop of a bare count over many text files: the count of ONE of them, which the app has just
    /// taken itself, and what that makes for all of them by size. Without it the model went on to count single files (and
    /// a file of another kind beside them) until the guard above stopped it: eight statements and 31 s for "how many rows
    /// in all the files together?", where the stop alone had been 16 s (evaluation, the count over fourteen day files).
    static func sampleWords(file: String, rows: Int, bytes: Int64, files: Int, total: Int64) -> String {
        let estimate = Double(rows) * Double(total) / Double(max(1, bytes))
        return "Counted for you instead, ONE file: \((file as NSString).lastPathComponent) (\(ByteCount.text(bytes))) has \(Words.count(rows)) rows. "
            + "The statement reads \(files) such files, \(ByteCount.text(total)) together: by their size about \(Words.compact(Int(estimate))) rows in all. "
            + "Answer now with these: the count of that one file, and the total as an ESTIMATE (say that it is one, and that the exact count takes longer than the time limit). Do not count more files."
    }

    static func words(file: String, before: [String]) -> String {
        let name = (file as NSString).lastPathComponent
        return "Not run: this is the read that was stopped at the time limit, one file at a time (\(name) after \(before.map { ($0 as NSString).lastPathComponent }.joined(separator: " and "))). "
            + "All the files together take as long as the statement that was stopped, so going through them does not come to an end. "
            + "Answer now: say that reading all of them takes longer than the time limit, and give what you have (the result for the files you read, said to be those files only; the number and sizes of the files)."
    }
}

/// Looking again and again at the same file or table without counting or filtering anything: what a 9B model does with
/// a question the data cannot answer (evaluation: "how many drivers were under 25?" on a file without an
/// age took twelve statements and half a minute, six of them the list of its columns; "which customer ordered the
/// most?" on line items without a customer, five looks at the same five rows). The third look at the same source comes
/// with the question that decides it (do the columns hold what was asked?); the fifth is not run.
public enum AskLooks {
    static let noteAt = 3
    static let most = 4

    /// The statement in lower case without what stands in its string literals.
    static func code(of sql: String) -> String {
        var out = "", quoted = false
        for character in sql {
            if character == "'" { quoted.toggle(); continue }
            if !quoted { out.append(character) }
        }
        return out.lowercased()
    }

    /// A look: columns, a summary, or some rows as they are. Nothing is counted, filtered, grouped or joined.
    static func isLook(_ sql: String) -> Bool {
        let code = code(of: sql)
        func has(_ pattern: String) -> Bool { code.range(of: pattern, options: .regularExpression) != nil }
        if has("^\\s*(describe|summarize|show|pragma)\\b") || has("\\bsummarize\\b") { return true }
        if has("\\b(where|join|having|union|over|pivot|unpivot)\\b") || has("\\bgroup\\s+by\\b") { return false }
        if has("\\b(count|sum|avg|min|max|median|mode|stddev\\w*|quantile\\w*|list|string_agg|arg_max|arg_min|approx_count_distinct|any_value|first|last)\\s*\\(") { return false }
        return has("\\blimit\\s+\\d+")
    }

    /// What a statement reads, as one key: its files, or the tables after FROM, DESCRIBE and SUMMARIZE. "": not known.
    static func source(of sql: String, home: String) -> String {
        let paths = AskListingHint.paths(in: sql).map { AskSplitRead.expanded($0, home: home) }.sorted()
        if !paths.isEmpty { return paths.joined(separator: "\n") }
        let code = code(of: sql)
        guard let expression = try? NSRegularExpression(pattern: "\\b(?:from|describe|summarize)\\s+([a-z_][\\w.]*|\"[^\"]+\")") else { return "" }
        let whole = code as NSString
        let names = expression.matches(in: code, range: NSRange(location: 0, length: whole.length)).map { whole.substring(with: $0.range(at: 1)) }
            .filter { !["select", "from", "summarize", "describe"].contains($0) }
        return Array(Set(names)).sorted().joined(separator: "\n")
    }

    static let note = "This was your third look at the same data without counting or filtering anything, and you have its columns. "
        + "Decide now: if none of its columns holds what the question asks for, say so plainly and say what there is instead. Otherwise write the statement that answers the question."
    static let refusal = "Not run: you have looked at this data four times already, and another look shows nothing new. "
        + "Answer now: if its columns do not hold what the question asks for, say that plainly and name what there is instead; "
        + "otherwise write the ONE statement that counts or filters what was asked."
}

/// Rows a tool produced, until the conversation takes them or the turn ends.
public struct AskToolRows: @unchecked Sendable {
    public var id: String
    public var sql: String
    public var handle: ResultHandle
    public var elapsed: TimeInterval
    /// The statement has more rows than these: it was run with the row cap around it.
    public var isCut = false
}

/// Set once, from any thread.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

public final class AskTools: ToolExecutor, @unchecked Sendable {
    public static let specs: [ToolSpec] = [
        ToolSpec(name: ToolName.listTables, summary: "Lists the tables, views and files there are, with their columns. Call this first."),
        ToolSpec(name: ToolName.describeTable, summary: "The columns of one table, view or file, with types and comments.", parameters: [ToolParameter("name", "The table's name, as list_tables gave it.")]),
        ToolSpec(name: ToolName.sampleRows, summary: "The first rows of a table, view or file, to see what the values look like.",
                 parameters: [ToolParameter("name", "The table's name."), ToolParameter("limit", "How many rows, at most 20.", required: false)]),
        ToolSpec(name: ToolName.profileTable, summary: "Per column: minimum, maximum, distinct values, share of NULLs (SUMMARIZE). Use it to find what is odd.",
                 parameters: [ToolParameter("name", "The table's name.")]),
        ToolSpec(name: ToolName.runQuery, summary: "Runs one read-only DuckDB query and returns its first rows and a result id to show them with. Queries only: nothing that changes data.",
                 parameters: [ToolParameter("sql", "One SELECT (or FROM, DESCRIBE, SUMMARIZE) statement.")]),
        ToolSpec(name: ToolName.plot, summary: "Like run_query, and shows the rows to the person as a chart. Only when they ask for a chart.",
                 parameters: [ToolParameter("sql", "One SELECT (or FROM) statement: the rows to draw."),
                              ToolParameter("chart", "A Vega-Lite spec without data: mark, encoding. Left out: the app chooses.",
                                            required: false, schema: AskCharts.schema)]),
        ToolSpec(name: ToolName.proposeStatement, summary: "Shows the person a statement that changes something (CREATE, INSERT, UPDATE, DELETE, COPY, ATTACH, INSTALL), with a button to run it. You cannot run it yourself.",
                 parameters: [ToolParameter("sql", "One statement."), ToolParameter("reason", "One sentence: what it does.")]),
        ToolSpec(name: ToolName.searchDocumentation, summary: "Searches the DuckDB documentation on this Mac: SQL syntax, functions, file formats, extensions.",
                 parameters: [ToolParameter("query", "A few words.")]),
        ToolSpec(name: ToolName.readDocumentation, summary: "Reads one passage of the documentation in full.", parameters: [ToolParameter("id", "The id search_documentation gave.")]),
        ToolSpec(name: ToolName.unpackArchive, summary: "Unpacks an archive (.zip, .tar, .tar.gz, .tgz, .7z) into a folder of the app's and says what is inside, so that you can read the files there. Not for single compressed files (.csv.gz, .csv.zst): DuckDB reads those as they are.",
                 parameters: [ToolParameter("path", "The archive's path.")]),
    ]

    public var tools: [ToolSpec] { AskTools.specs.filter { knowledge != nil || ($0.name != ToolName.searchDocumentation && $0.name != ToolName.readDocumentation) } }

    private let instance: Instance?
    let session: Session?
    let syntax: SQLSyntax
    public let policy: PreviewPolicy
    private let knowledge: KnowledgeSource?
    private let subjects: [AskSubject]
    /// What ~ stands for in a path (the conversation says so; tests have a home of their own).
    public var homeDirectory = NSHomeDirectory()
    /// The files and folders of the conversation (dropped into it or named in it): of the views of files in the
    /// window's database, the model is told these files' only. `nil`: all of them (no conversation).
    public var viewFiles: [String]? { get { lock.withLock { files } } set { lock.withLock { files = newValue } } }
    private var files: [String]?
    /// What this turn's statements read and the app made views of, or took the views there are of (paths, patterns):
    /// the conversation keeps them as its own.
    public var readSources: [String] { lock.withLock { read } }
    private var read: [String] = []
    /// Views were made: the window's list of tables is not what it was.
    public var onViewsMade: (@Sendable () -> Void)?

    /// A statement that worked has read files: those that are not views to this conversation yet become views
    /// (`AskFileViews.reads`, from the statement's profile), and the model is told under the result, once for each.
    /// A file in a folder the conversation has is left as the folder's views have it.
    func viewWords(after handle: ResultHandle, sql: String = "") async -> String {
        // (Without a conversation whose files they would be, nothing is made.)
        guard let instance, let own = viewFiles, let operators = handle.profile?.operators else { return "" }
        var found = AskFileViews.reads(in: operators, home: homeDirectory)
        // (A Parquet file that was only counted is in no scan: DuckDB had the answer from its footer.)
        for read in AskFileViews.footerReads(in: operators, of: sql, home: homeDirectory) where !found.contains(where: { $0.plan.source == read.plan.source }) { found.append(read) }
        guard !found.isEmpty else { return "" }
        let known = AskFileViews.names(in: await snapshot())
        var reads = found.filter { read in known[read.plan.source] == nil && !own.contains { read.plan.source.hasPrefix($0 + "/") } }
        // A reader that is named with the file alone is the plain read; with options, the view is compared with the call.
        for index in reads.indices where !reads[index].isPlain {
            guard let call = AskFileViews.call(reading: reads[index].plan.source, in: sql, home: homeDirectory) else { continue }
            if call.hasOptions { reads[index].call = call.text } else { reads[index].isPlain = true }
        }
        guard !reads.isEmpty else { return "" }
        let before = (try? await instance.catalog.snapshot()).map { AskFileViews.names(in: $0) } ?? [:]
        let given = await AskFileViews.take(reads, in: instance)
        guard !given.isEmpty else { return "" }
        lock.withLock {
            read += given.map(\.source)
            files? += given.map(\.source)
        }
        if given.contains(where: { before[$0.source] == nil }) { onViewsMade?() }
        return given.map { "\nNote: " + Self.viewNote(AskFileFacts.fromHome($0.source, home: homeDirectory), $0.name) }.joined()
    }
    static func viewNote(_ source: String, _ view: String) -> String { "\(source) is now the view \(view)." }
    /// The question this turn is about, as the person wrote it (for `AskLargeCount`). `nil`: not known.
    public var question: String?
    private let lock = NSLock()
    private var rows: [String: AskToolRows] = [:]
    private var nextResult: Int
    /// The most seconds a look at a named file may take when its facts are gathered (`columnFacts`, `quirkLines`): what takes
    /// longer is left out of the facts. A test sets it high, so that it does not depend on the machine's load.
    public var factSeconds: TimeInterval = 3
    /// The most seconds the look at a statement's columns may take for the words under an error (`columns(of:)`); a test sets it high.
    public var adviceSeconds: TimeInterval = 2
    /// The most seconds the read of a table's first rows may take for the sample values of the schema (`schemaDigest`); a test sets it high.
    public var sampleSeconds: TimeInterval = 2
    /// The most rows and characters of a result that the model is shown.
    public var shownRows = 20, shownCharacters = 2_400
    /// A cell as the model reads it. A file's path is never cut (a model that sees half a
    /// name invents the other half: measured, evaluation) and starts with `~` when it
    /// is under the home folder; other text is cut at 80 characters.
    func shownCell(_ text: String) -> String {
        var text = text
        let home = homeDirectory
        if !home.isEmpty, home != "/", text.hasPrefix(home), text.count > home.count,
           text[text.index(text.startIndex, offsetBy: home.count)] == "/" {
            text = "~" + text.dropFirst(home.count)
        }
        let isPath = (text.hasPrefix("/") || text.hasPrefix("~/")) && !text.contains("\n")
        return AskAdvice.cut(text, to: isPath ? 400 : 80)
    }

    /// The columns of the files and tables a statement names, for the words under an error (`AskAdvice`): DESCRIBE of at
    /// most two files (DuckDB reads their beginning for it) and the catalog's columns of the tables whose names stand in it.
    func columns(of sql: String) async -> [AskAdvice.Column] {
        var found: [AskAdvice.Column] = []
        if let session {
            var small = policy
            small.timeBudget = min(policy.timeBudget, adviceSeconds)
            let files = AskListingHint.paths(in: sql).filter { path in
                let kind = AskFileFacts.kind(ofName: (path as NSString).lastPathComponent).kind
                return kind == .csv || kind == .parquet || kind == .json
            }
            for path in files.prefix(2) {
                guard case .result(let handle) = await session.preview("DESCRIBE FROM \(AskSQL.literal(path))", policy: small) else { continue }
                defer { handle.dispose() }
                guard let page = try? await handle.page(offset: 0, count: 100) else { continue }
                for row in 0..<page.rowCount { found.append(AskAdvice.Column(name: page.text(row: row, column: 0) ?? "", type: page.text(row: row, column: 1) ?? "")) }
            }
        }
        let words = Set(sql.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" }).map(String.init))
        for database in await snapshot().databases {
            for schema in database.schemas {
                for table in schema.tables where words.contains(table.name.lowercased()) && found.count < 300 {
                    found += table.columns.map { AskAdvice.Column(name: $0.name, type: $0.typeName) }
                }
            }
        }
        return found
    }

    /// - Parameters:
    ///   - instance: the window's database; `nil` when none is open (questions that need none still work).
    ///   - session: a session of the conversation's own, so that no query tab waits for the model's statements.
    ///   - firstResult: the number of the first result id ("r7"): ids are unique in a conversation.
    public init(instance: Instance?, session: Session?, syntax: SQLSyntax, policy: PreviewPolicy, knowledge: KnowledgeSource?, subjects: [AskSubject] = [], firstResult: Int = 1) {
        self.instance = instance
        self.session = session
        self.syntax = syntax
        self.policy = policy
        self.knowledge = knowledge
        self.subjects = subjects
        nextResult = firstResult
    }

    public var nextResultNumber: Int { lock.withLock { nextResult } }
    public func rows(_ id: String) -> AskToolRows? { lock.withLock { rows[id] } }
    /// The conversation shows these rows from now on: they are its to dispose of.
    public func take(_ id: String) -> AskToolRows? { lock.withLock { rows.removeValue(forKey: id) } }
    /// The turn is over: what no answer shows is given back.
    public func disposeRemaining() {
        let rest = lock.withLock { defer { rows = [:] }; return Array(rows.values) }
        for entry in rest { entry.handle.dispose() }
    }
    /// Cancel: the statement that runs for the model stops.
    public func interrupt() { session?.interrupt() }

    private func keep(_ handle: ResultHandle, sql: String, elapsed: TimeInterval, isCut: Bool = false) -> String {
        lock.withLock {
            let id = "r\(nextResult)"
            nextResult += 1
            rows[id] = AskToolRows(id: id, sql: sql, handle: handle, elapsed: elapsed, isCut: isCut)
            return id
        }
    }

    /// The patterns of the statements that were stopped at the time limit, and the files under them read since (`AskSplitRead`).
    private var stoppedPatterns: [String] = []
    private var readAfterStop: [String] = []
    /// A statement was stopped at the time limit: its file patterns are remembered. (Its own method, so that a test says
    /// "this was stopped" without depending on a real time limit under load.)
    func noteStopped(_ sql: String) { lock.withLock { stoppedPatterns += AskSplitRead.patterns(in: sql, home: homeDirectory) } }

    /// The app counted one file of a stopped count itself (`sampleWords`): no other file of the pattern is read after it.
    private var sampleGiven = false
    /// After a bare count over several text files was stopped: the count of the first of them, taken now (within the time
    /// limit), as the words to put under the stop. `nil`: the statement is no such count, or the one file takes too long too.
    func sampleWords(after sql: String) async -> String? {
        guard let session, AskLargeCount.isBareCount(sql) else { return nil }
        let files = AskLargeCount.textFiles(of: sql, home: homeDirectory)
        guard files.count >= 2, let first = files.first, first.bytes > 0, !lock.withLock({ sampleGiven }) else { return nil }
        let budget = policy.timeBudget
        let watchdog = Task {
            try? await Task.sleep(nanoseconds: UInt64(budget * 1e9))
            if !Task.isCancelled { session.interrupt() }
        }
        let outcome = await session.run("SELECT count(*) FROM \(AskSQL.literal(first.path))", options: RunOptions(readOnly: true, maxTextFileBytes: Int(AskPeek.maxBytes)), onProgress: nil)
        watchdog.cancel()
        guard case .result(let handle) = outcome.status else { return nil }
        defer { handle.dispose() }
        guard let page = try? await handle.page(offset: 0, count: 1), page.rowCount == 1, let rows = page.text(row: 0, column: 0).flatMap({ Int($0) }) else { return nil }
        lock.withLock {
            sampleGiven = true
            if !readAfterStop.contains(first.path) { readAfterStop.insert(first.path, at: 0) }
        }
        return AskSplitRead.sampleWords(file: first.path, rows: rows, bytes: first.bytes, files: files.count, total: files.reduce(0) { $0 + $1.bytes })
    }

    /// The words that refuse a statement which goes on reading, file by file, what was stopped; `nil`: it may run.
    func splitReadWords(for sql: String) -> String? {
        lock.withLock {
            guard !stoppedPatterns.isEmpty else { return nil }
            let new = AskSplitRead.files(in: sql, under: stoppedPatterns, home: homeDirectory).filter { !readAfterStop.contains($0) }
            guard let file = new.first else { return nil }
            if readAfterStop.count >= (sampleGiven ? 1 : AskSplitRead.filesAfterStop) { return AskSplitRead.words(file: file, before: readAfterStop) }
            readAfterStop += new
            return nil
        }
    }

    /// How often each source was looked at in this turn (`AskLooks`).
    private var looks: [String: Int] = [:]
    /// The looks at what this statement reads so far; `nil` when it is no look.
    func looksBefore(_ sql: String) -> (source: String, count: Int)? {
        guard AskLooks.isLook(sql) else { return nil }
        let source = AskLooks.source(of: sql, home: homeDirectory)
        guard !source.isEmpty else { return nil }
        return (source, lock.withLock { looks[source] ?? 0 })
    }

    /// The notes of `AskResultCheck` that were said in this turn (each is said once).
    private var saidNotes: Set<String> = []
    /// What the app says under a result before the model answers from it (`AskResultCheck`): "\nNote: ..." a note, or "".
    func checkWords(sql: String, handle: ResultHandle) async -> String {
        let isSummary = AskTools.isSummary(sql)
        guard let page = try? await handle.page(offset: 0, count: isSummary ? 150 : shownRows) else { return "" }
        let columns = handle.columns.map { AskResultCheck.Column(name: $0.name, type: $0.shortTypeName) }
        let rows = (0..<page.rowCount).map { row in columns.indices.map { page.text(row: row, column: $0) } }
        let notes = AskResultCheck.notes(sql: sql, columns: columns, rows: rows, isSummary: isSummary)
        let new = lock.withLock { notes.filter { saidNotes.insert($0.key).inserted } }
        return new.map { "\nNote: " + $0.text }.joined()
    }

    /// The names of the columns of data files, as they were described in this turn (`columnFacts`, `mixedWords`), by path.
    private var fileColumns: [String: [String]] = [:]
    /// What `mixedWords` found for a pattern in this turn ("": its files have the same columns), and whether its note was said.
    private var mixedPatterns: [String: String] = [:]
    private var mixedSaid = false
    func noteColumns(_ names: [String], of path: String) { lock.withLock { fileColumns[path] = names } }

    /// What the app says under a statement that reads a pattern of files (`*.parquet`) whose columns differ: they are
    /// tables of their own, and their rows came as one (`AskTables`). "\nNote: ..." once a turn, or "".
    /// What it costs: nothing but DuckDB's tokens for a statement without such a pattern. With one: the files it matches
    /// (glob, through the session) and a DESCRIBE of each that was not described in this turn yet; of more than eight
    /// files, of the first of each kind of name only (a series by date is one kind: no file is read). All of it within
    /// `adviceSeconds`; what is not known by then is not said.
    func mixedWords(for sql: String) async -> String {
        guard let session, !lock.withLock({ mixedSaid }) else { return "" }
        let patterns = AskTables.patterns(in: sql, syntax: syntax, home: homeDirectory)
        guard !patterns.isEmpty else { return "" }
        var small = policy
        small.timeBudget = min(policy.timeBudget, adviceSeconds)
        let until = Date().addingTimeInterval(adviceSeconds)
        for pattern in patterns.prefix(2) {
            var note = lock.withLock { mixedPatterns[pattern] }
            if note == nil {
                guard case .result(let listed) = await session.preview("SELECT file FROM glob(\(AskSQL.literal(pattern))) ORDER BY file LIMIT 1000", policy: small) else { continue }
                let page = try? await listed.page(offset: 0, count: 1_000)
                let paths = (0..<(page?.rowCount ?? 0)).compactMap { page?.text(row: $0, column: 0) }
                listed.dispose()
                var files: [AskTables.File] = []
                var known = true
                for path in paths.count > AskTables.mostFiles ? Array(AskTables.firstOfEachKind(paths).prefix(AskTables.mostFiles)) : paths {
                    var names = lock.withLock { fileColumns[path] }
                    if names == nil {
                        guard Date() < until else { known = false; break }
                        guard case .result(let handle) = await session.preview("DESCRIBE FROM \(AskSQL.literal(path))", policy: small) else { continue }
                        if let described = try? await handle.page(offset: 0, count: 300), described.rowCount > 0 {
                            names = (0..<described.rowCount).map { described.text(row: $0, column: 0) ?? "" }
                        }
                        handle.dispose()
                        if let names { noteColumns(names, of: path) }
                    }
                    if let names { files.append(AskTables.File(name: (path as NSString).lastPathComponent, columns: names)) }
                }
                guard known else { continue }
                let tables = AskTables.different(files)
                note = tables.count >= 2 ? AskTables.note(files: paths.count, names: tables.map(\.name)) : ""
                lock.withLock { mixedPatterns[pattern] = note }
            }
            if let note, !note.isEmpty, lock.withLock({ mixedSaid ? false : { mixedSaid = true; return true }() }) { return "\nNote: " + note }
        }
        return ""
    }

    /// The last error of `bindingError(of:)`, for the window's own words about its cause.
    private var bindingError: SQLError?
    func noteBindingError(_ error: SQLError) { lock.withLock { bindingError = error } }
    public var lastBindingError: SQLError? { lock.withLock { bindingError } }

    /// Statements the model wanted to run that would change something, by the call's id:
    /// DuckDB refused them, and the conversation shows each with a Run button.
    private var refused: [String: String] = [:]
    public func takeRefused(_ callID: String) -> String? { lock.withLock { refused.removeValue(forKey: callID) } }
    static let refusedWords = "This statement would change something, and you can only read: it has NOT been run. It is now shown to the person with a Run button; they decide. Say so in your answer, or go on with statements that only read."

    /// The app's own step after an answer (see `AskConversationModel.keepRows`): a statement
    /// that has just passed the gate and run as a preview is run once more, so that its rows
    /// are in the result store. Still nothing but that one query: the text-only rules are
    /// asked again, the rows are capped as the preview's were, and it is interrupted when
    /// the preview's time is up. `nil` when it does not come to a kept result.
    public func runForKeeping(_ sql: String, complete: Bool) async -> (handle: ResultHandle, elapsed: TimeInterval)? {
        guard let session, policy.refusal(of: sql, syntax: syntax) == nil, !session.isInTransaction else { return nil }
        var text = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix(";") { text = String(text.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        // A result the preview had whole needs no cap: the statement runs as it is.
        let statement = complete ? text : "SELECT * FROM (\n\(text)\n) LIMIT \(policy.rowLimit)"
        let budget = policy.timeBudget
        let watchdog = Task {
            try? await Task.sleep(nanoseconds: UInt64(budget * 1e9))
            if !Task.isCancelled { session.interrupt() }
        }
        let outcome = await session.run(statement, onProgress: nil)
        watchdog.cancel()
        guard case .result(let handle) = outcome.status else { return nil }
        guard handle.rowCount <= policy.rowLimit else { handle.dispose(); return nil }
        return (handle, outcome.elapsed)
    }

    // MARK: the calls

    public func call(_ call: ToolCall) async -> ToolResult {
        let name = call.arguments["name"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch call.name {
        case ToolName.listTables: return await listTables()
        case ToolName.describeTable: return await describe(name)
        case ToolName.sampleRows:
            let limit = min(20, max(1, Int(call.arguments["limit"] ?? "") ?? 5))
            return await onTable(name) { source in await self.query("FROM \(source) LIMIT \(limit)") }
        case ToolName.profileTable:
            return await onTable(name) { source in await self.query("SUMMARIZE FROM \(source)", columns: ["column_name", "column_type", "min", "max", "approx_unique", "null_percentage"]) }
        // (The model's own statements: a bare SELECT * FROM runs, is shown and is kept FROM-first, AskIdiom.swift. The
        // result says so, `ranArguments`: the model then reads its own call as it ran. The three calls that carry a
        // statement of the model's: run_query, plot and propose_statement.)
        case ToolName.runQuery, ToolName.plot, ToolName.proposeStatement:
            let written = call.arguments["sql"] ?? "", ran = AskSQL.idiomatic(written, syntax: syntax)
            var result: ToolResult
            switch call.name {
            case ToolName.runQuery: result = await query(ran, callID: call.id)
            case ToolName.plot: result = await plot(ran, chart: call.arguments["chart"], callID: call.id)
            default: result = await propose(ran)
            }
            if ran != written { result.ranArguments = call.arguments.merging(["sql": ran]) { $1 } }
            return result
        case ToolName.searchDocumentation: return await search(call.arguments["query"] ?? "")
        case ToolName.readDocumentation: return await read(call.arguments["id"] ?? "")
        case ToolName.unpackArchive: return await unpack(call.arguments["path"] ?? "")
        default: return ToolResult(text: "There is no tool called \(call.name). The tools are: " + tools.map(\.name).joined(separator: ", ") + ".", isError: true)
        }
    }

    /// The app unpacks an archive for the model (AskArchive: listed first, behind its guards) and says what is inside.
    private func unpack(_ given: String) async -> ToolResult {
        var path = given.trimmingCharacters(in: CharacterSet(charactersIn: " '\""))
        if path.hasPrefix("~") { path = homeDirectory + path.dropFirst() }
        let name = (path as NSString).lastPathComponent
        guard FileManager.default.fileExists(atPath: path) else { return ToolResult(text: "There is no file at \(path).", isError: true) }
        guard AskArchive.isArchive(path) else {
            return ToolResult(text: "\(name) is not an archive to unpack. " + AskFileFacts.fromHome(AskFileFacts.facts(of: path, home: homeDirectory).lines, home: homeDirectory), isError: true)
        }
        let root = AskFileFacts.archiveRoot
        let stop = Flag()
        let outcome: Result<AskArchive.Unpacked, Error> = await withTaskCancellationHandler {
            await Task.detached { Result { try AskArchive.unpack(path, root: root, isCancelled: { stop.isSet }) } }.value
        } onCancel: { stop.set() }
        switch outcome {
        case .success: return ToolResult(text: AskFileFacts.fromHome(AskFileFacts.facts(of: path, home: homeDirectory).lines, home: homeDirectory))
        case .failure(let error): return ToolResult(text: (error as? AskArchive.Failure)?.words(name: name) ?? error.localizedDescription, isError: true)
        }
    }

    func instanceCatalog() async throws -> CatalogSnapshot { await snapshot() }
    var fileSubjects: [AskSubject] { subjects }
    func qualifiedName(_ database: CatalogDatabase, _ schema: CatalogSchema, _ table: CatalogTable) -> String {
        qualified(database, schema, table, among: .empty)
    }

    private func snapshot() async -> CatalogSnapshot {
        let all = (try? await instance?.catalog.snapshot()) ?? .empty
        return viewFiles.map { AskFileViews.only($0, in: all) } ?? all
    }
    /// The views of dropped files there are, by what they read (AskFileViews.swift).
    func viewNames() async -> [String: String] { AskFileViews.names(in: await snapshot()) }

    /// A few lines about what there is to ask about, for the prompt's context.
    public func contextSummary() async -> String {
        var lines: [String] = []
        if let instance {
            // (The files' views are not the database's: they are said with the files.)
            let tables = await snapshot().databases.filter { !AskFileViews.holdsViews($0) }.flatMap { database in database.schemas.flatMap { schema in schema.tables.map { (database, schema, $0) } } }
            lines.append("Database \"\(instance.databaseName)\"" + (instance.isReadOnly ? " (read-only)" : "") + ": " + (tables.isEmpty ? "no tables yet." : "\(tables.count) tables and views."))
        } else {
            lines.append("No database is open.")
        }
        // What the person added, with what the app can see of it without reading it.
        if !subjects.isEmpty {
            lines.append("The person added \(subjects.count == 1 ? "this" : "these") to ask about; \"it\" and \"the file\" mean \(subjects.count == 1 ? "it" : "them") unless they name something else.")
            lines.append(AskFileFacts.block(for: subjects.map(\.path), home: homeDirectory, views: await viewNames()))
        }
        return lines.joined(separator: "\n")
    }

    private func qualified(_ database: CatalogDatabase, _ schema: CatalogSchema, _ table: CatalogTable, among all: CatalogSnapshot) -> String {
        if database.isMain, schema.name == "main" { return AskSQL.identifier(table.name) }
        // (A dropped file's view, as a person types it: files.penguins.)
        if AskFileViews.holdsViews(database), schema.name == "main" { return AskFileViews.qualified(table.name, in: database.name) }
        return (database.isMain ? [schema.name, table.name] : [database.name, schema.name, table.name]).map(AskSQL.identifier).joined(separator: ".")
    }

    private func listTables() async -> ToolResult {
        let all = await snapshot()
        var lines: [String] = []
        var count = 0
        for database in all.databases {
            for schema in database.schemas {
                for table in schema.tables {
                    count += 1
                    guard count <= 60 else { continue }
                    let columns = table.columns.prefix(14).map { "\($0.name) \($0.typeName)" }.joined(separator: ", ") + (table.columns.count > 14 ? ", and \(table.columns.count - 14) more" : "")
                    let size = table.estimatedRowCount.map { ", about \(Words.compact($0)) rows" } ?? ""
                    lines.append("\(qualified(database, schema, table, among: all)) (\(table.kind.rawValue)\(size)): \(columns)" + (table.comment.map { " -- \($0)" } ?? ""))
                }
            }
        }
        if count > 60 { lines.append("... and \(count - 60) more tables.") }
        // (A file that is there as a view stands among the tables.)
        let views = AskFileViews.names(in: all)
        for subject in subjects where !AskFileViews.covers(subject.path, views: views) {
            lines.append("\(subject.isFolder ? "folder" : "file") \(subject.name): read it with FROM \(subject.source) (describe_table and sample_rows take the name \(subject.name))")
        }
        if lines.isEmpty { return ToolResult(text: instance == nil ? "No database is open and no file was added. Answer from what you know and the documentation." : "The database has no tables yet, and no file was added.") }
        return ToolResult(text: lines.joined(separator: "\n"))
    }

    /// What stands after FROM for a name the model gave: a file that was added, or a table of the catalog.
    private func source(_ name: String) async -> (source: String, table: CatalogTable?)? {
        let bare = name.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
        if let subject = subjects.first(where: { $0.name.lowercased() == bare.lowercased() || $0.path == bare }) { return (subject.source, nil) }
        let parts = bare.split(separator: ".").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).lowercased() }
        guard let last = parts.last else { return nil }
        let all = await snapshot()
        var best: (Int, String, CatalogTable)?
        for database in all.databases {
            for schema in database.schemas {
                for table in schema.tables where table.name.lowercased() == last {
                    // The more of the given qualifiers fit, the better; the main database's `main` first among equals.
                    var score = database.isMain ? 1 : 0
                    if parts.count >= 2, schema.name.lowercased() == parts[parts.count - 2] { score += 4 } else if schema.name == "main" { score += 1 }
                    if parts.count >= 3, database.name.lowercased() == parts[parts.count - 3] { score += 4 }
                    // (database.table, as an attached database's main schema is written: files.penguins.)
                    if parts.count == 2, !database.isMain, schema.name == "main", database.name.lowercased() == parts[0] { score += 4 }
                    if best.map({ score > $0.0 }) ?? true { best = (score, qualified(database, schema, table, among: all), table) }
                }
            }
        }
        return best.map { ($0.1, $0.2) }
    }

    private func unknown(_ name: String) async -> ToolResult {
        let names = await snapshot().databases.flatMap { $0.schemas.flatMap { $0.tables.map(\.name) } } + subjects.map(\.name)
        return ToolResult(text: "There is no table or file called \(name)." + (names.isEmpty ? "" : " There are: " + names.prefix(40).joined(separator: ", ") + "."), isError: true)
    }

    private func onTable(_ name: String, _ body: (String) async -> ToolResult) async -> ToolResult {
        guard let found = await source(name) else { return await unknown(name) }
        return await body(found.source)
    }

    private func describe(_ name: String) async -> ToolResult {
        guard let found = await source(name) else { return await unknown(name) }
        guard let table = found.table else { return await query("DESCRIBE FROM \(found.source)", columns: ["column_name", "column_type", "null"]) }
        var lines = ["\(found.source) (\(table.kind.rawValue)" + (table.estimatedRowCount.map { ", about \(Words.compact($0)) rows" } ?? "") + ")" + (table.comment.map { ": \($0)" } ?? "")]
        for column in table.columns {
            lines.append("- \(column.name) \(column.typeName)" + (column.isNullable ? "" : " NOT NULL") + (column.comment.map { " -- \($0)" } ?? ""))
        }
        return ToolResult(text: lines.joined(separator: "\n"))
    }

    /// What the model reads when a statement was stopped at the time limit: that it was, and the cheaper form, so that
    /// it neither runs it again nor splits it into one statement per file (evaluation: six files of 270 MB counted
    /// one after the other, 9 GB read, and no total at the end).
    static func timeLimitWords(seconds: Int, sql: String) -> String {
        var text = "The query took longer than \(seconds) seconds and was stopped: it reads too much for one step. Do not run it again, and do not run it file by file."
        let low = sql.lowercased()
        if low.contains(".parquet") {
            text += " For Parquet a plain SELECT count(*) FROM '<pattern>' comes from the files' metadata and is fast; parquet_file_metadata('<pattern>') has num_rows per file. Select only the columns you need and filter on them."
        } else if low.contains(".csv") || low.contains(".json") || low.contains(".tsv") {
            text += " Text files (CSV, JSON) have to be read whole for a count or an aggregate. Tell the person that all of them together take longer than the limit, "
                + "and give what is cheap: the result for ONE file (say that it is one file), or the number and sizes of the files (read_blob without its content)."
        } else {
            text += " Aggregate less, filter first, or look at fewer rows."
        }
        return text
    }

    /// Why the gate did not let a statement through, in words the model can act on.
    static func words(for refusal: PreviewRefusal) -> String {
        switch refusal {
        case .empty: return "There is no statement."
        case .severalStatements: return "One statement at a time."
        case .notAQuery: return "This statement would change something, and you can only read. If the person asked for it, call propose_statement with it; they decide and run it."
        case .remoteSource(let scheme), .remotePreviewsOff(let scheme), .remoteNeedsConsent(let scheme):
            return "This reads from \(scheme), which is not allowed without the person's word. Say what you wanted to read and let them run it."
        case .remoteListing(let location): return "\(location) is a pattern on a remote location; listing it is not allowed. Name the files."
        case .foreignDatabase(let name): return "The database \(name) is on a server; querying it is not allowed without the person's word."
        case .deniedFunction(let name): return "The function \(name) is not allowed here: it changes something or reaches outside."
        case .computedLocation(let name): return "\(name) must be given its file as a plain string, written out."
        case .specialFile(let path): return "\(path) is not a file (it is a pipe or a device) and cannot be read."
        case .openTransaction: return "A transaction is open; nothing can be read until it ends."
        case .restoringAttachments: return "The attached databases are still being opened. Try again in a moment."
        }
    }

    /// One statement, read-only: its first rows as text, and the rows kept under an id.
    ///
    /// That the model only reads is DuckDB's doing, not a reading of the text: the statement
    /// runs through `Session.run(_:options:)` with `RunOptions.readOnly` (a READ ONLY
    /// transaction that is rolled back, and the engine's guard for what such a transaction
    /// lets through: COPY TO, ATTACH, SET, INSTALL, ...). The preview policy's text rules
    /// still come first (they are what keeps the network out without the person's word).
    /// A query is run with the row cap around it and is interrupted when the time is up.
    /// A statement that would change something is kept for the conversation to show with
    /// a Run button (`takeRefused`).
    func query(_ sql: String, columns only: [String]? = nil, callID: String? = nil) async -> ToolResult {
        var sql = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        while sql.hasSuffix(";") { sql = String(sql.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let session else { return ToolResult(text: "No database is open, so nothing can be queried. Files the person adds can be.", isError: true) }
        func refuse() -> ToolResult {
            if let callID, syntax.statements(in: sql).count == 1, !AskSQL.namesSecret(sql) { lock.withLock { refused[callID] = sql } }
            return ToolResult(text: Self.refusedWords, isError: true)
        }
        if let refusal = policy.refusal(of: sql, syntax: syntax) {
            if case .notAQuery = refusal, callID != nil {
                if syntax.statements(in: sql).count == 1, let error = await proposalError(sql) { return ToolResult(text: error, isError: true) }
                return refuse()
            }
            return ToolResult(text: Self.words(for: refusal), isError: true)
        }
        // A data file opened "to look at it" as one text or blob is not read: the model gets what it was after, and the reader to use.
        if let instead = AskFileFacts.contentPeek(in: sql, syntax: syntax, home: homeDirectory) { return ToolResult(text: instead, isError: true) }
        if let unasked = AskLargeCount.words(for: sql, question: question, home: homeDirectory) { return ToolResult(text: unasked, isError: true) }
        if let split = splitReadWords(for: sql) { return ToolResult(text: split, isError: true) }
        let looked = looksBefore(sql)
        if let looked, looked.count >= AskLooks.most { return ToolResult(text: AskLooks.refusal, isError: true) }
        // The row cap goes around what can stand in a subquery; DESCRIBE, SUMMARIZE, SHOW, PIVOT run as they are.
        let first = sql.prefix { $0.isLetter }.lowercased()
        let capped = ["select", "from", "with", "values", "table"].contains(first)
        let statement = capped ? "SELECT * FROM (\n\(sql)\n) LIMIT \(policy.rowLimit)" : sql
        let timedOut = Flag()
        let budget = policy.timeBudget
        let watchdog = Task {
            try? await Task.sleep(nanoseconds: UInt64(budget * 1e9))
            if !Task.isCancelled { timedOut.set(); session.interrupt() }
        }
        let outcome = await session.run(statement, options: RunOptions(readOnly: true, maxTextFileBytes: Int(AskPeek.maxBytes)), onProgress: nil)
        watchdog.cancel()
        switch outcome.status {
        case .result(let handle):
            let cut = (capped && handle.rowCount >= policy.rowLimit) || !handle.isComplete
            let id = keep(handle, sql: sql, elapsed: outcome.elapsed, isCut: cut)
            let text = await describeRows(handle, only: only, isSummary: AskTools.isSummary(sql)) + (await checkWords(sql: sql, handle: handle))
            let count = cut ? "the first \(handle.rowCount) rows (there are more)" : "\(handle.rowCount) \(handle.rowCount == 1 ? "row" : "rows")"
            // A listing that found nothing: what is there instead (folders, the nearest folder that exists).
            let hint = handle.rowCount == 0 && AskListingHint.isListing(sql) ? AskListingHint.words(for: sql, home: homeDirectory) : nil
            // A look that worked is counted; the third at the same source comes with the question that decides it.
            var lookNote = ""
            if let looked {
                lock.withLock { looks[looked.source] = looked.count + 1 }
                if looked.count + 1 == AskLooks.noteAt { lookNote = "\nNote: " + AskLooks.note }
            }
            // A pattern over files with different columns: their rows came as one table (AskTables.swift).
            let mixed = await mixedWords(for: sql)
            // The files it read that are no views yet are views from here on.
            let views = await viewWords(after: handle, sql: sql)
            return ToolResult(text: "Result \(id): \(count).\n" + text + (hint.map { "\n" + $0 } ?? "") + lookNote + mixed + views, resultID: id)
        case .failed(let error):
            if error.isReadOnlyRefusal {
                // A function DuckDB does not have changes nothing: the model is told that there is none, and which there are.
                if let words = await unknownFunctionWords(for: error, session: session) { return ToolResult(text: words, isError: true) }
                return refuse()
            }
            // (The cap is not the model's: its line numbers are those of its own statement.)
            var words = AskSQL.words(for: error, in: statement, shownAs: sql)
            // "No files found that match the pattern": what is there instead.
            if case .noFilesMatch = error.cause, let hint = AskListingHint.words(for: sql, home: homeDirectory) { words += "\n" + hint }
            else if case .fileNotFound = error.cause, let hint = AskListingHint.words(for: sql, home: homeDirectory) { words += "\n" + hint }
            // The one thing to change, for the mistakes that are otherwise made again and again.
            let known = AskAdvice.wantsColumns(words) ? await columns(of: sql) : []
            // (A view of a dropped file is read plainly; the advice that gives the reader with options needs the file's path.)
            let files = AskFileViews.sources(namedIn: sql, views: await viewNames()).map { AskFileFacts.fromHome($0, home: homeDirectory) }
            if let advice = AskAdvice.words(error: words, sql: sql, columns: known, files: files) { words += "\n" + advice }
            // (Under an error as well: the mistake is the pattern, whatever DuckDB made of it. Not when it matched no file.)
            if case .noFilesMatch = error.cause {} else { words += await mixedWords(for: sql) }
            return ToolResult(text: words, isError: true)
        case .interrupted:
            guard timedOut.isSet else { return ToolResult(text: "Cancelled.", isError: true) }
            noteStopped(sql)
            var words = AskTools.timeLimitWords(seconds: Int(policy.timeBudget), sql: sql)
            if let sample = await sampleWords(after: sql) { words += "\n" + sample }
            return ToolResult(text: words, isError: true)
        case .rowsChanged, .done: return ToolResult(text: "The statement returned no rows.")
        }
    }

    /// The charts `plot` drew, by the result they are of: the conversation shows them where the answer names the result.
    private var charts: [String: AskChart] = [:]
    public func chart(_ id: String) -> AskChart? { lock.withLock { charts[id] } }
    /// How many charts of this turn could not be read or did not fit their result; at the third the app chooses.
    private var failedCharts = 0
    static let chartsBeforeChoosing = 3

    /// A statement and how to draw its rows. The statement is `run_query`'s in every respect (`query`: the gate, the
    /// read-only run, the row cap, the time limit; one that would change something is shown with a Run button and not
    /// run). The chart is a Vega-Lite spec without data, read and compiled here against the result's columns: what is
    /// wrong with it goes back in the reader's words, for the model to repair, like DuckDB's error for a statement.
    /// Without a spec (or "auto") the chart is chosen from the columns. More rows than a chart is drawn from: nothing is
    /// drawn and the model is told to aggregate.
    func plot(_ sql: String, chart: String?, callID: String) async -> ToolResult {
        let ran = await query(sql, callID: callID)
        guard !ran.isError else { return ran }
        guard let id = ran.resultID, let rows = rows(id) else { return ToolResult(text: ran.text + " There is nothing to draw.", isError: true) }
        func notDrawn(_ words: String) -> ToolResult {
            take(id)?.handle.dispose()
            return ToolResult(text: words, isError: true)
        }
        let cut = rows.isCut && !(rows.handle.isComplete && AskCharts.limitsItself(sql, to: policy.rowLimit))
        if cut || rows.handle.rowCount > AskCharts.maxRows {
            // (Bars that count the rows at each value of a number: the bins' width is taken from the rows that are there.)
            var histogram: (field: String, width: Double)?
            if let field = AskCharts.countedNumber(ofSpec: chart), let seen = try? await AskCharts.table(of: rows.handle),
               seen.columns.first(where: { $0.name == field })?.kind == .number {
                let numbers = seen.rows.compactMap { $0[field]?.number }
                if let low = numbers.min(), let high = numbers.max(), let width = AskCharts.binWidth(from: low, to: high) { histogram = (field, width) }
            }
            return notDrawn(AskCharts.tooManyRowsWords(count: rows.handle.rowCount, isCut: rows.isCut, limit: min(policy.rowLimit, AskCharts.maxRows), histogram: histogram))
        }
        guard rows.handle.rowCount > 0 else { return notDrawn("No chart was drawn: the statement returned no rows. Look at the data with run_query first, then plot a statement that returns rows.") }
        let table: DataTable
        do { table = try await AskCharts.table(of: rows.handle) } catch { return notDrawn("No chart was drawn: " + error.localizedDescription) }
        let columns = "The statement's columns are: " + AskCharts.columnWords(table) + "."
        let again = " Call plot again with the same sql and a corrected chart."
        var spec: String
        var chosenFor: String?
        if AskCharts.isAuto(chart) {
            guard let choice = AskCharts.choose(for: table, sql: sql, question: question) else {
                return notDrawn("No chart was drawn: none suggests itself for these rows. " + columns
                    + " Say which chart you want: call plot again with chart, for example {\"mark\": \"bar\", \"encoding\": {\"x\": {\"field\": \"<a column>\"}, \"y\": {\"field\": \"<a number column>\"}}}.")
            }
            spec = choice.json
        } else {
            // The third chart of a turn that cannot be drawn: the person asked for a chart and gets the one the app chooses,
            // when there is one, instead of a turn that ends on the step cap with none (`chosenInstead`).
            func instead(_ error: any Error, _ words: String) -> String? {
                let failures = lock.withLock { failedCharts += 1; return failedCharts }
                guard failures >= Self.chartsBeforeChoosing, let choice = AskCharts.choose(for: table, sql: sql, question: question) else { return nil }
                chosenFor = AskCharts.words(for: error).split(separator: "\n").first.map(String.init) ?? words
                return choice.json
            }
            do {
                spec = try AskCharts.prepared(chart ?? "", for: table)
                _ = try AskCharts.scene(spec: spec, table: table)
            } catch {
                let words = error is SpecError ? "No chart was drawn. The chart is not one that can be drawn:\n" : "No chart was drawn. The chart does not fit the result:\n"
                guard let chosen = instead(error, words) else { return notDrawn(words + AskCharts.words(for: error) + "\n" + columns + again) }
                spec = chosen
            }
        }
        let scene: Scene
        do { scene = try AskCharts.scene(spec: spec, table: table) }
        catch { return notDrawn("No chart was drawn. The chart does not fit the result:\n" + AskCharts.words(for: error) + "\n" + columns + again) }
        lock.withLock { charts[id] = AskChart(spec: spec, isShown: true) }
        // (Under the rows, on a line of its own: `isChartLine` tells it from them.)
        let drawn = chosenFor.map { "Your chart could not be drawn again (\($0)), so the app chose one for these rows. Drawn as " } ?? "Drawn as "
        return ToolResult(text: ran.text + "\n" + drawn + AskCharts.line(id: id, scene: scene) + ". The person sees the chart where your answer has {{result:\(id)}}.", resultID: id)
    }

    /// A note the app puts under a result's rows for the model ("Note: ...": what the result shows by itself, a third look at
    /// the same data, files of a pattern that are different tables). It is not one of the rows (AskResults.Known).
    static func isNoteLine(_ line: String) -> Bool { line.hasPrefix("Note: ") }

    /// The line `plot` puts under a result's rows for the model: what was drawn. It is not one of the rows (AskResults.Known).
    static func isChartLine(_ line: String) -> Bool {
        line.hasPrefix("Drawn as chart ") || line.hasPrefix("Your chart could not be drawn again")
    }

    /// A query that names a table function DuckDB does not have (`read_csv_gz`, `read_glob`) is refused by
    /// the read-only run before DuckDB binds it ("is not a table function that is known to only read").
    /// That is not a statement that "would change something": the model is told that the function does
    /// not exist, with the names that are closest. `nil`: the function exists (it is refused for what it does).
    func unknownFunctionWords(for error: SQLError, session: Session) async -> String? {
        guard let end = error.message.range(of: "() is not a table function that is known to only read") else { return nil }
        let name = String(error.message[..<end.lowerBound]).trimmingCharacters(in: .whitespaces).lowercased()
        guard !name.isEmpty, name.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "_" }) else { return nil }
        let lookup = "SELECT DISTINCT function_name, function_type, jaro_winkler_similarity(function_name, '\(name)') AS likeness FROM duckdb_functions() "
            + "WHERE function_type IN ('table', 'table_macro') ORDER BY likeness DESC, function_name LIMIT 3"
        guard case .result(let handle) = await session.run(lookup, options: RunOptions(readOnly: true), onProgress: nil).status else { return nil }
        defer { handle.dispose() }
        guard let page = try? await handle.page(offset: 0, count: 3) else { return nil }
        let names = (0..<page.rowCount).compactMap { page.text(row: $0, column: 0) }
        if names.contains(name) { return nil }
        var text = "Catalog Error: Table Function with name \(name) does not exist!"
        if !names.isEmpty { text += "\nDid you mean: " + names.joined(separator: ", ") + "?" }
        text += "\nFiles are read with read_csv, read_parquet, read_json (compressed files as well: .gz and .zst are detected), or just FROM 'path'; folders are listed with glob('folder/*')."
        return text
    }

    /// A SUMMARIZE (as a statement, or inside a query): one row a column of what it summarizes.
    static func isSummary(_ sql: String) -> Bool {
        sql.range(of: "(^|\\()\\s*summarize\\b", options: [.regularExpression, .caseInsensitive]) != nil
    }

    private func describeRows(_ handle: ResultHandle, only: [String]?, isSummary: Bool = false) async -> String {
        // A summary's rows are the columns of a table: the model needs all of them (a wide table has a hundred), each short.
        if isSummary {
            let wanted = ["column_name", "column_type", "min", "max", "approx_unique", "null_percentage", "count"]
            let indexes = handle.columns.indices.filter { wanted.contains(handle.columns[$0].name) }
            if indexes.count >= 3, let page = try? await handle.page(offset: 0, count: 150) {
                var lines = [indexes.map { handle.columns[$0].name }.joined(separator: " | ")]
                for row in 0..<page.rowCount {
                    lines.append(indexes.map { column -> String in
                        guard let text = page.text(row: row, column: column) else { return "NULL" }
                        return AskAdvice.cut(shownCell(text), to: 28)
                    }.joined(separator: " | "))
                }
                if handle.rowCount > page.rowCount { lines.append("… \(handle.rowCount - page.rowCount) more columns not shown to you.") }
                return lines.joined(separator: "\n")
            }
        }
        let indexes = handle.columns.indices.filter { index in only.map { $0.contains(handle.columns[index].name) } ?? true }
        var lines = [indexes.map { "\(handle.columns[$0].name) (\(handle.columns[$0].shortTypeName))" }.joined(separator: " | ")]
        guard let page = try? await handle.page(offset: 0, count: only == nil ? shownRows : 60) else { return lines[0] }
        var used = lines[0].count
        for row in 0..<page.rowCount {
            let line = indexes.map { column -> String in
                guard let text = page.text(row: row, column: column) else { return "NULL" }
                return shownCell(text)
            }.joined(separator: " | ")
            used += line.count
            if used > shownCharacters { lines.append("…"); break }
            lines.append(line)
        }
        if handle.rowCount > page.rowCount { lines.append("… \(handle.rowCount - page.rowCount) more rows not shown to you; the person sees them all.") }
        return lines.joined(separator: "\n")
    }

    /// What the look at a proposal takes from the statement, read from DuckDB's own tokens (so that a comment, a
    /// name in quotes, a string or a subquery is what DuckDB takes it for): the queries DuckDB can bind without
    /// running anything, and the table or view the statement needs to be there, with which of the two it has to be.
    struct ProposalReading: Equatable {
        enum Object: String { case table, view }
        /// The SELECT of CREATE ... AS, of COPY (...) TO and of an INSERT; the rows a DELETE or an UPDATE would touch;
        /// a look at the table an INSERT, ALTER or DROP works on.
        var queries: [String] = []
        /// DROP TABLE, DROP VIEW, ALTER TABLE, ALTER VIEW without IF EXISTS: the name as written, in its parts.
        var named: (parts: [String], kind: Object)?

        static func == (a: ProposalReading, b: ProposalReading) -> Bool {
            a.queries == b.queries && a.named?.parts == b.named?.parts && a.named?.kind == b.named?.kind
        }
    }

    static func proposalReading(of statement: String, syntax: SQLSyntax) -> ProposalReading {
        let text = statement as NSString
        var tokens = syntax.tokens(in: statement).filter { $0.kind != .comment }
        while tokens.last?.kind == .terminator { tokens.removeLast() }
        guard !tokens.isEmpty else { return ProposalReading() }
        let end = tokens[tokens.count - 1].range.upperBound
        func raw(_ index: Int) -> String { index < tokens.count ? text.substring(with: NSRange(location: tokens[index].range.lowerBound, length: tokens[index].range.count)) : "" }
        func word(_ index: Int) -> String { index < tokens.count && tokens[index].kind != .string ? raw(index).uppercased() : "" }
        func isName(_ index: Int) -> Bool { index < tokens.count && (tokens[index].kind == .identifier || tokens[index].kind == .keyword) }
        /// The text from one token to before another (or to the end), as it was written.
        func slice(_ from: Int, _ to: Int? = nil) -> String {
            guard from < tokens.count else { return "" }
            let upper = to.map { $0 < tokens.count ? tokens[$0].range.lowerBound : end } ?? end
            return text.substring(with: NSRange(location: tokens[from].range.lowerBound, length: max(0, upper - tokens[from].range.lowerBound))).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        /// After the bracket that closes the one at `index`.
        func afterBrackets(_ index: Int) -> Int {
            var depth = 0, at = index
            while at < tokens.count {
                if word(at) == "(" { depth += 1 } else if word(at) == ")" { depth -= 1; if depth == 0 { return at + 1 } }
                at += 1
            }
            return at
        }
        /// A name of one or more parts joined by dots, from `index`: its parts as written, and what follows it.
        func name(_ index: Int) -> (parts: [String], next: Int)? {
            guard isName(index) else { return nil }
            var parts = [raw(index)], at = index + 1
            while word(at) == ".", isName(at + 1) { parts.append(raw(at + 1)); at += 2 }
            return (parts, at)
        }
        /// The first of these words from `index` on that belongs to the statement itself, not to something in brackets.
        func topLevel(_ words: Set<String>, from index: Int) -> Int? {
            var depth = 0, at = index
            while at < tokens.count {
                let here = word(at)
                if here == "(" { depth += 1 } else if here == ")" { depth -= 1 } else if depth == 0, words.contains(here) { return at }
                at += 1
            }
            return nil
        }
        func startsQuery(_ index: Int) -> Bool { ["SELECT", "FROM", "WITH"].contains(word(index)) }

        // WITH name [(columns)] AS [[NOT] MATERIALIZED] (...), ... before the statement's own first word.
        var at = 0
        var with = ""
        if word(0) == "WITH" {
            at = word(1) == "RECURSIVE" ? 2 : 1
            while at < tokens.count {
                guard isName(at) else { return ProposalReading() }
                at += 1
                if word(at) == "(" { at = afterBrackets(at) }
                guard word(at) == "AS" else { return ProposalReading() }
                at += 1
                if word(at) == "NOT" { at += 1 }
                if word(at) == "MATERIALIZED" { at += 1 }
                guard word(at) == "(" else { return ProposalReading() }
                at = afterBrackets(at)
                if word(at) == "," { at += 1 } else { break }
            }
            with = slice(0, at) + " "
        }
        var reading = ProposalReading()
        let look = "SELECT 1 FROM "
        switch word(at) {
        case "CREATE":
            var next = at + 1
            if word(next) == "OR", word(next + 1) == "REPLACE" { next += 2 }
            if ["TEMP", "TEMPORARY", "PERSISTENT"].contains(word(next)) { next += 1 }
            guard ["TABLE", "VIEW"].contains(word(next)) else { break }
            next += 1
            if word(next) == "IF", word(next + 1) == "NOT", word(next + 2) == "EXISTS" { next += 3 }
            guard let made = name(next) else { break }
            next = made.next
            if word(next) == "(" { next = afterBrackets(next) }
            if word(next) == "AS", startsQuery(next + 1) { reading.queries = [slice(next + 1)] }
        case "COPY":
            guard word(at + 1) == "(" else { break }
            let close = afterBrackets(at + 1)
            if word(close) == "TO", close - 1 > at + 2 { reading.queries = [slice(at + 2, close - 1)] }
        case "INSERT":
            var next = at + 1
            if word(next) == "OR" { next += 2 }
            guard word(next) == "INTO", let into = name(next + 1) else { break }
            next = into.next
            reading.queries = [look + into.parts.joined(separator: ".")]
            if word(next) == "AS", isName(next + 1) { next += 2 }
            // (A bracket here is the list of columns, or the query itself in brackets.)
            if word(next) == "(", !startsQuery(next + 1), word(next + 1) != "VALUES" { next = afterBrackets(next) }
            if word(next) == "BY", ["NAME", "POSITION"].contains(word(next + 1)) { next += 2 }
            // What it inserts, when that is a query (without what follows a query only in an INSERT).
            if startsQuery(next) || (word(next) == "(" && startsQuery(next + 1)) {
                let stop = topLevel(["ON", "RETURNING"], from: next).flatMap { word($0) == "ON" && word($0 + 1) != "CONFLICT" ? nil : $0 }
                reading.queries.append(with + slice(next, stop))
            }
        case "UPDATE":
            guard let table = name(at + 1), let set = topLevel(["SET"], from: table.next) else { break }
            let target = slice(at + 1, set)
            if !with.isEmpty { reading.queries.append(look + table.parts.joined(separator: ".")) }
            let stop = topLevel(["RETURNING"], from: set)
            // (With a second table, FROM, its condition names what this look does not have: the table alone.)
            if topLevel(["FROM"], from: set) == nil, let condition = topLevel(["WHERE"], from: set), condition < stop ?? tokens.count {
                reading.queries.append(with + look + target + " " + slice(condition, stop))
            } else {
                reading.queries.append(look + target)
            }
        case "DELETE":
            guard word(at + 1) == "FROM", let table = name(at + 2) else { break }
            if !with.isEmpty { reading.queries.append(look + table.parts.joined(separator: ".")) }
            let stop = topLevel(["RETURNING"], from: table.next)
            if let using = topLevel(["USING"], from: table.next) {
                reading.queries.append(look + slice(at + 2, using))
            } else {
                reading.queries.append(with + look + slice(at + 2, stop))
            }
        case "ALTER", "DROP":
            guard ["TABLE", "VIEW"].contains(word(at + 1)), word(at + 2) != "IF", let object = name(at + 2) else { break }
            reading.queries = [look + object.parts.joined(separator: ".")]
            reading.named = (object.parts, word(at + 1) == "TABLE" ? .table : .view)
        default: break
        }
        return reading
    }

    /// The queries of `proposalReading`.
    static func readingParts(of statement: String, syntax: SQLSyntax) -> [String] { proposalReading(of: statement, syntax: syntax).queries }

    /// DROP TABLE on a view, DROP VIEW on a table, ALTER TABLE on a view: the name is there, and the statement
    /// fails all the same. Asked of the catalog by the name's parts; said only when what is there under the name is
    /// of the other kind and nothing of the kind the statement names is.
    private func wrongKindWords(_ named: (parts: [String], kind: ProposalReading.Object), session: Session) async -> String? {
        func plain(_ part: String) -> (text: String, exact: Bool) {
            part.hasPrefix("\"") && part.hasSuffix("\"") && part.count >= 2 ? (String(part.dropFirst().dropLast()).replacingOccurrences(of: "\"\"", with: "\""), true) : (part, false)
        }
        func equals(_ column: String, _ part: String) -> String {
            let value = plain(part)
            let literal = "'" + value.text.replacingOccurrences(of: "'", with: "''") + "'"
            return value.exact ? "\(column) = \(literal)" : "lower(\(column)) = lower(\(literal))"
        }
        let parts = named.parts
        func condition(_ nameColumn: String) -> String {
            var all = [equals(nameColumn, parts[parts.count - 1])]
            if parts.count == 2 { all.append("(" + equals("schema_name", parts[0]) + " OR " + equals("database_name", parts[0]) + ")") }
            if parts.count >= 3 { all += [equals("schema_name", parts[parts.count - 2]), equals("database_name", parts[parts.count - 3])] }
            return all.joined(separator: " AND ")
        }
        let question = "SELECT (SELECT count(*) FROM duckdb_tables() WHERE \(condition("table_name"))) AS tables, (SELECT count(*) FROM duckdb_views() WHERE NOT internal AND \(condition("view_name"))) AS views"
        guard case .result(let handle) = await session.run(question, options: RunOptions(readOnly: true), onProgress: nil).status else { return nil }
        defer { handle.dispose() }
        guard let page = try? await handle.page(offset: 0, count: 1), page.rowCount == 1,
              let tables = page.text(row: 0, column: 0).flatMap({ Int($0) }), let views = page.text(row: 0, column: 1).flatMap({ Int($0) }) else { return nil }
        let name = parts.joined(separator: ".")
        switch named.kind {
        case .table where tables == 0 && views > 0: return "\(name) is a view, not a table: a view is changed with ALTER VIEW and removed with DROP VIEW."
        case .view where views == 0 && tables > 0: return "\(name) is a table, not a view: a table is changed with ALTER TABLE and removed with DROP TABLE."
        default: return nil
        }
    }

    /// DuckDB's error for the reading parts of a proposal (bound, nothing run): a function that does not exist, a column
    /// that is not there, a table to insert into that is not there. A proposal that would fail when the person runs it is not shown: the model repairs it first
    /// (evaluation: COPY (SELECT * FROM read_csv_gzip(...)) was offered with a Run button).
    func proposalError(_ statement: String) async -> String? {
        guard let session else { return nil }
        var error: String?
        let proposal = AskTools.proposalReading(of: statement, syntax: syntax)
        for reading in proposal.queries where error == nil {
            // DESCRIBE binds the query and runs nothing (of a file it reads the beginning, as any look at it does).
            let describe = "DESCRIBE " + reading
            switch await session.run(describe, options: RunOptions(readOnly: true), onProgress: nil).status {
            case .result(let handle): handle.dispose()
            case .failed(let failure):
                // (The statement itself was parsed before this: what does not parse here is this look's own reading
                // of it, and says nothing about the statement.)
                if failure.kind == .syntax { break }
                if failure.isReadOnlyRefusal { error = await unknownFunctionWords(for: failure, session: session) }
                else { error = AskSQL.words(for: failure, in: describe, shownAs: reading) }
            default: break
            }
        }
        if error == nil, let named = proposal.named, let words = await wrongKindWords(named, session: session) {
            return "Not shown to the person: this statement would fail when it is run. " + words + "\nRepair it and propose the whole statement again."
        }
        guard let error else { return nil }
        return "Not shown to the person: this statement would fail when it is run. DuckDB says about its reading part:\n" + error
            + "\nRepair it (look at the table or file first if a name is wrong) and propose the whole statement again."
    }

    private func propose(_ sql: String) async -> ToolResult {
        let statements = syntax.statements(in: sql)
        guard statements.count == 1, let statement = statements.first else {
            // (evaluation: CREATE TABLE ...; COPY ... proposed together four times over, and nothing was left for the person.)
            return ToolResult(text: statements.isEmpty ? "Propose exactly one statement." : "That was \(statements.count) statements; propose exactly ONE. "
                + "Usually one is enough: COPY (SELECT ...) TO 'file' writes a query's result without a table first; CREATE TABLE name AS SELECT ... makes and fills a table. "
                + "If it really takes several, propose the first now and say in your answer what the next one is.", isError: true)
        }
        let kind = syntax.kind(of: statement.text)
        if kind == .invalid { return ToolResult(text: "This does not parse: " + (syntax.syntaxError(in: statement.text)?.message ?? "syntax error"), isError: true) }
        if kind == .select { return ToolResult(text: "This only reads: run it yourself with run_query.", isError: true) }
        if AskSQL.namesSecret(statement.text) { return ToolResult(text: "Statements with credentials are not proposed. Tell the person to add the secret in the app's Secrets form.", isError: true) }
        if let error = await proposalError(statement.text) { return ToolResult(text: error, isError: true) }
        return ToolResult(text: "The statement is shown to the person with a Run button. It has NOT been run; do not say that it was.")
    }

    private func search(_ query: String) async -> ToolResult {
        guard let knowledge else { return ToolResult(text: "The documentation is not installed.", isError: true) }
        // Whole passages (they are at most 1,500 characters): a model that sees half an example invents the other half.
        let found = await knowledge.search(query, limit: 3, excerptCharacters: 1_600)
        if found.isEmpty { return ToolResult(text: "Nothing in the documentation matches \"\(query)\". Try other words.") }
        return ToolResult(text: found.map { "[\($0.id)] \($0.heading): \($0.text)" }.joined(separator: "\n"))
    }

    private func read(_ id: String) async -> ToolResult {
        guard let knowledge else { return ToolResult(text: "The documentation is not installed.", isError: true) }
        guard let passage = await knowledge.read(id.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))) else {
            return ToolResult(text: "There is no passage with the id \(id). Use an id that search_documentation gave.", isError: true)
        }
        return ToolResult(text: "\(passage.heading)\n" + (passage.text.count > 1_800 ? String(passage.text.prefix(1_800)) + "…" : passage.text))
    }
}
