// What the app can say about a file or a folder without DuckDB and without reading it: where
// it is, what kind it is (by its name, and by the first bytes, of which at most 4 KB are
// read), how large, when it was changed, how it is compressed, and how DuckDB reads it. For a
// folder: what is in it, grouped. The model gets this up front, for every file that is the
// conversation's subject or is named in the question, so that it has no reason to open a
// file "to look at it" with read_blob or read_text, which read the whole file as one value.
// And when it selects a data file's content that way all the same, the statement is not run:
// the answer is these facts and the call that reads the file properly (`contentPeek`).
import DuckDBEngine
import Foundation

public struct AskFileFacts: Equatable, Sendable {
    public enum Kind: String, Sendable { case csv, parquet, json, excel, database, archive, sql, text, folder, unknown }
    public var path: String
    public var exists = true
    public var kind = Kind.unknown
    public var bytes: Int64 = 0
    public var modified: Date?
    /// "gzip", "zstd", ...: of a single compressed file DuckDB reads as it is.
    public var compression: String?
    /// For a folder: the files in it, grouped by the shape of their names.
    public var groups: [Group] = []
    public var fileCount = 0
    public var folderCount = 0
    /// For an archive the app has unpacked: the folder it is in (under the app's caches).
    public var unpacked: String?
    /// For a folder with no files of its own: what is in the folders below it (hive-partitioned data: `year=2024/month=1/part.parquet`).
    public var below: Below?

    public struct Below: Equatable, Sendable {
        /// The extension most of the files have ("parquet", "csv.gz").
        public var kind: String
        public var count: Int
        public var bytes: Int64
        /// One of them, from the folder: "year=1992/month=1/data_0.parquet".
        public var example: String
        /// The names of the first folders: "year=1992", "year=1993".
        public var folders: [String]
        public var isComplete: Bool
    }

    /// The files below a folder's folders (names and sizes only; bounded), by their extension.
    mutating func lookBelow(limit: Int = 5_000) {
        let root = URL(fileURLWithPath: path)
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles]) else { return }
        var kinds: [String: (count: Int, bytes: Int64, example: String)] = [:]
        var seen = 0, complete = true
        for case let url as URL in walker {
            seen += 1
            if seen > limit { complete = false; break }
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), values.isRegularFile == true else { continue }
            let name = url.lastPathComponent
            guard AskFileFacts.kind(ofName: name).kind != .unknown, let dot = name.firstIndex(of: ".") else { continue }
            let ext = String(name[name.index(after: dot)...]).lowercased()
            let whole = url.resolvingSymlinksInPath().path, base = root.resolvingSymlinksInPath().path
            let relative = whole.hasPrefix(base + "/") ? String(whole.dropFirst(base.count + 1)) : name
            var entry = kinds[ext] ?? (0, 0, relative)
            entry.count += 1
            entry.bytes += Int64(values.fileSize ?? 0)
            entry.example = min(entry.example, relative)
            kinds[ext] = entry
        }
        guard let main = kinds.max(by: { ($0.value.count, $1.key) < ($1.value.count, $0.key) }) else { return }
        let folders = ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
        below = Below(kind: main.key, count: main.value.count, bytes: main.value.bytes, example: main.value.example, folders: Array(folders.prefix(4)), isComplete: complete)
    }

    public struct Group: Equatable, Sendable {
        public var pattern: String
        public var count: Int
        public var bytes: Int64
        public var first: String
        public var last: String
    }

    public var name: String { (path as NSString).lastPathComponent }

    /// The groups of a folder that DuckDB reads as data by their path (CSV, Parquet, JSON), the one with the most files first.
    public var dataGroups: [Group] {
        groups.filter { [.csv, .parquet, .json].contains(AskFileFacts.kind(ofName: $0.first).kind) }
    }

    /// Kinds of file whose content is data in a format: never to be read whole as a text or a blob.
    public var isDataFormat: Bool { [.csv, .parquet, .json, .excel, .database, .archive].contains(kind) }

    /// "CSV, compressed with zstd", "Parquet", "a DuckDB database", "a folder".
    public var kindWords: String {
        let base: String
        switch kind {
        case .csv: base = "CSV"
        case .parquet: base = "Parquet"
        case .json: base = "JSON"
        case .excel: base = "an Excel workbook"
        case .database: base = "a DuckDB database"
        case .archive: base = "an archive (\((path as NSString).pathExtension.lowercased()))"
        case .sql: base = "a text file with SQL"
        case .text: base = "a text file"
        case .folder: base = "a folder"
        case .unknown: base = "not a kind of file that can be read as data" + ((path as NSString).pathExtension.isEmpty ? "" : " (.\((path as NSString).pathExtension))")
        }
        return compression.map { "\(base), compressed with \($0)" } ?? base
    }

    /// What stands after FROM (or the statement) that looks at it cheaply; `nil` when DuckDB does not read it.
    public var reader: String? { reader(views: [:]) }

    /// - Parameter views: the views of dropped files there are, by what they read (`AskFileViews.names`): such a file
    ///   or series is read by its view's name.
    public func reader(views: [String: String]) -> String? {
        func from(_ source: String) -> String { views[source] ?? AskSQL.literal(source) }
        let literal = AskSQL.literal(path)
        switch kind {
        case .csv, .parquet, .json:
            if let view = views[path] { return "FROM \(view) LIMIT 5  (columns: DESCRIBE FROM \(view))\n  " + AskFileFacts.summaryLine(source: view, isText: kind != .parquet, bytes: bytes, compressed: compression != nil) }
            return "FROM \(literal) LIMIT 5  (columns: DESCRIBE FROM \(literal))\n  " + AskFileFacts.summaryLine(source: literal, isText: kind != .parquet, bytes: bytes, compressed: compression != nil)
        case .excel: return views[path].map { "FROM \($0) LIMIT 5" } ?? "FROM read_xlsx(\(literal)) LIMIT 5"
        case .folder:
            // The main kind is a kind of DATA file when there is one: a README beside two Parquet files is not what the folder is
            // read with (evaluation: the first look at such a folder was "SUMMARIZE FROM '.../README.txt'").
            guard let main = dataGroups.first ?? groups.first(where: { AskFileFacts.kind(ofName: $0.first).kind != .unknown }) else { return nil }
            // Several files that are each a table of their own (no series of one kind): none of them is "the" file of the folder.
            let tables = dataGroups
            if tables.count >= 2, tables[0].count == 1 {
                var text = "\(tables.count) different data files, each a table of its own (their columns follow). One of them: FROM \(from(path + "/" + tables[0].first)) LIMIT 5."
                let endings = Set(tables.map { group in group.first.firstIndex(of: ".").map { String(group.first[$0...]).lowercased() } ?? "" })
                let kinds = Set(tables.map { AskFileFacts.kind(ofName: $0.first).kind })
                if endings.count == 1, let ending = endings.first, tables.reduce(0, { $0 + $1.bytes }) <= AskFileFacts.summaryBytes {
                    let all = AskSQL.literal(path + "/*" + ending)
                    if kinds == [.csv] {
                        text += "\n  The rows of every file in ONE statement: SELECT filename, count(*) AS rows FROM read_csv(\(all), union_by_name = true, all_varchar = true, filename = true) GROUP BY ALL ORDER BY ALL"
                    } else if kinds == [.parquet] {
                        text += "\n  The rows of every file in ONE statement: SELECT file_name, num_rows FROM parquet_file_metadata(\(all))"
                    }
                }
                return text + "\n  A question about the folder is about all of these files: say what each one holds, not only one of them."
            }
            let star = main.pattern.replacingOccurrences(of: "#", with: "*")
            let one = AskFileFacts.kind(ofName: main.first)
            let all = from(path + "/" + (main.count == 1 ? main.first : star))
            return (main.count == 1 ? "FROM \(all) LIMIT 5" : "one file: FROM \(AskSQL.literal(path + "/" + main.first)) LIMIT 5; all of that kind: FROM \(all)")
                + "\n  " + AskFileFacts.summaryLine(source: all, isText: one.kind != .parquet, bytes: main.bytes, compressed: one.compression != nil)
        case .text, .sql: return bytes <= AskPeek.maxBytes ? "SELECT content FROM read_text(\(literal))  (it is small)" : nil
        case .database, .archive, .unknown: return nil
        }
    }

    /// Text files above this size are summarized from their first rows (a SUMMARIZE reads the whole file): 300 MB as
    /// they are, 100 MB compressed. Parquet is summarized whole at any size.
    static let summaryBytes: Int64 = 300_000_000
    static let summaryRows = 100_000

    /// The one statement that gives the first look at a file or a pattern of files: per column its type, minimum, maximum,
    /// number of distinct values, share of NULLs and the row count (all of it is done with a single
    /// SUMMARIZE). Only these columns, so that the result stays small for a wide table.
    static func summaryStatement(source: String, sampled: Bool) -> String {
        "SELECT column_name, column_type, min, max, approx_unique, null_percentage, count FROM (SUMMARIZE FROM "
            + (sampled ? "(FROM \(source) LIMIT \(summaryRows))" : source) + ")"
    }

    static func summaryLine(source: String, isText: Bool, bytes: Int64, compressed: Bool) -> String {
        let sampled = isText && bytes > (compressed ? summaryBytes / 3 : summaryBytes)
        return "The first look in ONE statement (rows, and per column type, min, max, distinct values, NULLs): " + summaryStatement(source: source, sampled: sampled)
            + (sampled ? "  (large: this summarizes the first \(summaryRows) rows only; say so, and count all rows only if the person asks)" : "")
    }

    static let compressions = ["gz": "gzip", "zst": "zstd", "bz2": "bzip2", "xz": "xz", "lz4": "lz4"]
    static let archives: Set<String> = ["zip", "tar", "tgz", "7z", "rar"]

    /// By the name alone.
    public static func kind(ofName name: String) -> (kind: Kind, compression: String?) {
        var parts = name.lowercased().split(separator: ".").map(String.init)
        guard parts.count > 1 else { return (.unknown, nil) }
        var compression: String?
        if let last = parts.last, let known = compressions[last] {
            compression = known
            parts.removeLast()
            if parts.last == "tar" { return (.archive, nil) }
        }
        switch parts.count > 1 ? parts.last ?? "" : "" {
        case "csv", "tsv", "psv": return (.csv, compression)
        case "parquet", "pq": return (.parquet, compression)
        case "json", "jsonl", "ndjson", "geojson": return (.json, compression)
        case "xlsx": return (.excel, nil)
        case "duckdb", "ddb", "db": return (.database, nil)
        case "sql": return (.sql, compression)
        case "txt", "md", "log", "readme": return (.text, compression)
        case let other where archives.contains(other): return (.archive, nil)
        default: return (.unknown, compression)
        }
    }

    /// By the first bytes (nothing else of the file is read): what the name does not say, or says wrongly.
    static func kind(ofHead head: Data) -> (kind: Kind, compression: String?)? {
        let bytes = [UInt8](head.prefix(64))
        func starts(_ magic: [UInt8], at offset: Int = 0) -> Bool { bytes.count >= offset + magic.count && Array(bytes[offset..<offset + magic.count]) == magic }
        if starts(Array("PAR1".utf8)) { return (.parquet, nil) }
        if starts(Array("DUCK".utf8), at: 8) { return (.database, nil) }
        if starts([0x50, 0x4B, 0x03, 0x04]) { return (.archive, nil) }
        if starts([0x1F, 0x8B]) { return (.unknown, "gzip") }
        if starts([0x28, 0xB5, 0x2F, 0xFD]) { return (.unknown, "zstd") }
        if starts(Array("BZh".utf8)) { return (.unknown, "bzip2") }
        if starts([0xFD, 0x37, 0x7A, 0x58, 0x5A]) { return (.unknown, "xz") }
        guard !head.isEmpty, let text = String(data: head, encoding: .utf8) ?? String(data: head.dropLast(3), encoding: .utf8) else { return nil }
        // (Bytes that are no text: a picture, a program.)
        guard !text.unicodeScalars.contains(where: { $0.value < 32 && $0 != "\n" && $0 != "\r" && $0 != "\t" }) else { return nil }
        let trimmed = text.drop { $0.isWhitespace }
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") { return (.json, nil) }
        let line = trimmed.prefix { $0 != "\n" }
        if [",", "\t", ";", "|"].contains(where: { separator in line.filter { String($0) == separator }.count >= 1 }) { return (.csv, nil) }
        return (.text, nil)
    }

    /// Where unpacked archives are (tests have their own).
    nonisolated(unsafe) public static var archiveRoot = AskArchive.defaultRoot

    /// A plain file (also behind a link): the only thing whose bytes are ever opened. Opening a named pipe waits
    /// for whoever writes to it, for ever; a device or a socket is no data either.
    public static func isRegularFile(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
    }

    public static func facts(of path: String, home: String = NSHomeDirectory()) -> AskFileFacts {
        let full = path.hasPrefix("~") ? home + path.dropFirst() : path
        var facts = AskFileFacts(path: full)
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: full, isDirectory: &directory) else { facts.exists = false; return facts }
        let attributes = (try? FileManager.default.attributesOfItem(atPath: full)) ?? [:]
        facts.modified = attributes[.modificationDate] as? Date
        if directory.boolValue {
            facts.kind = .folder
            facts.list()
            if facts.fileCount == 0, facts.folderCount > 0 { facts.lookBelow() }
            return facts
        }
        // (Whatever its name: what is no file is of no kind, and nothing reads it.)
        guard isRegularFile(full) else { return facts }
        facts.bytes = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        (facts.kind, facts.compression) = kind(ofName: facts.name)
        if AskArchive.isArchive(full), let folder = AskArchive.unpackedFolder(of: full, root: archiveRoot) {
            // What is inside, as of a folder (the files of its first level, and of the one folder a whole archive is often wrapped in).
            facts.kind = .archive
            facts.unpacked = folder
            var inside = AskFileFacts(path: folder)
            inside.list()
            if inside.fileCount <= 1, inside.folderCount == 1, let only = (try? FileManager.default.contentsOfDirectory(atPath: folder))?.first(where: { !$0.hasPrefix(".") && (try? FileManager.default.contentsOfDirectory(atPath: folder + "/" + $0)) != nil }) {
                facts.unpacked = folder + "/" + only
                inside = AskFileFacts(path: folder + "/" + only)
                inside.list()
            }
            facts.groups = inside.groups.filter { $0.first != ".unpacked" }
            facts.fileCount = facts.groups.reduce(0) { $0 + $1.count }
            facts.folderCount = inside.folderCount
            return facts
        }
        // The first bytes say what a name does not (a file without an extension), and what it says wrongly.
        if let handle = FileHandle(forReadingAtPath: full) {
            let head = (try? handle.read(upToCount: 4096)) ?? Data()
            try? handle.close()
            if let seen = kind(ofHead: head) {
                if seen.compression != nil, facts.compression == nil { facts.compression = seen.compression }
                if seen.compression == nil, facts.compression == nil, facts.kind == .unknown || (facts.kind != seen.kind && [.parquet, .database, .archive].contains(seen.kind) && facts.kind != .excel) { facts.kind = seen.kind }
            }
        }
        return facts
    }

    /// The files of a folder (not of the folders in it), grouped by their names with the digits taken out. Bounded.
    mutating func list(limit: Int = 20_000) {
        guard let entries = try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: path), includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey], options: [.skipsHiddenFiles]) else { return }
        var found: [String: Group] = [:]
        for entry in entries.prefix(limit) {
            let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            if values?.isDirectory == true { folderCount += 1; continue }
            guard AskFileFacts.isRegularFile(entry.path) else { continue }      // (a link to a file is one; a pipe is not)
            fileCount += 1
            let name = entry.lastPathComponent
            let pattern = name.replacingOccurrences(of: "[0-9]+", with: "#", options: .regularExpression)
            let size = Int64(values?.fileSize ?? 0)
            bytes += size
            if var group = found[pattern] {
                group.count += 1
                group.bytes += size
                group.first = min(group.first, name)
                group.last = max(group.last, name)
                found[pattern] = group
            } else {
                found[pattern] = Group(pattern: pattern, count: 1, bytes: size, first: name, last: name)
            }
        }
        groups = found.values.sorted { ($0.count, $1.pattern) > ($1.count, $0.pattern) }
    }

    /// The words in a file's name that say it explains the codes of the others (a data dictionary, a codebook, a legend).
    static let codebookWords: Set<String> = ["codebook", "dictionary", "datadictionary", "lookup", "labels", "legend", "codes", "readme"]

    /// The file among those of a folder that explains the codes used in the others: a table (CSV, Parquet, JSON, a
    /// workbook) whose name says so in one of its words, beside at least one other table. `nil` when there is none.
    static func codebook(among names: [String]) -> String? {
        let tables = names.filter { [.csv, .parquet, .json, .excel].contains(kind(ofName: $0).kind) }
        guard tables.count >= 2 else { return nil }
        return tables.sorted().first { name in
            let stem = name.firstIndex(of: ".").map { String(name[..<$0]) } ?? name
            let words = stem.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
            return !codebookWords.isDisjoint(with: words) || (words.count == 2 && words[0] == "data" && words[1] == "dictionary") || codebookWords.contains(words.joined())
        }
    }

    /// A few lines for the model.
    public var lines: String { lines(views: [:]) }

    /// - Parameter views: as for `reader(views:)`; a file, or a folder's file or series, that has one is said to be it.
    public func lines(views: [String: String]) -> String {
        let reader = reader(views: views)
        func view(of group: Group, in folder: String) -> String {
            views[folder + "/" + (group.count == 1 ? group.first : group.pattern.replacingOccurrences(of: "#", with: "*"))].map { ": the view \($0)" } ?? ""
        }
        guard exists else { return "\(path): there is no such file or folder." }
        let changed = modified.map { ", changed \(ISO8601DateFormatter().string(from: $0).prefix(10))" } ?? ""
        if kind == .folder {
            var text = ["Folder \(path): \(fileCount) \(fileCount == 1 ? "file" : "files")\(folderCount > 0 ? " and \(folderCount) \(folderCount == 1 ? "folder" : "folders")" : ""), \(ByteCount.text(bytes)) together\(changed)."]
            for group in groups.prefix(12) {
                text.append((group.count == 1 ? "  \(group.first) (\(ByteCount.text(group.bytes)))" : "  \(group.count) files \(group.pattern) (\(group.first) … \(group.last), \(ByteCount.text(group.bytes)) together)") + view(of: group, in: path))
            }
            if groups.count > 12 { text.append("  … and \(groups.count - 12) more kinds of name") }
            if let reader { text.append("  Read with: \(reader)") }
            if AskQuirks.said.contains(.code), let codebook = AskFileFacts.codebook(among: groups.filter { $0.count == 1 }.map(\.first)) {
                text.append("  \(codebook) explains the codes used in the other files: read it before reporting a code as if it were a value or a name.")
            }
            if let below {
                // (A folder of folders: said with the pattern that reads it, so that nobody has to ask "shall I list them?".)
                let all = views[path + "/**/*." + below.kind] ?? AskSQL.literal(path + "/**/*." + below.kind)
                text.append("  The data is in the folders below (\(below.folders.joined(separator: ", "))\(folderCount > below.folders.count ? ", …" : "")): "
                            + "\(below.isComplete ? "" : "more than ")\(below.count) .\(below.kind) files, \(ByteCount.text(below.bytes)) together, e.g. \(below.example).")
                text.append("  Read with: all of them: FROM \(all) (folder names like name=value come as columns); a look: FROM \(all) LIMIT 5; the list: FROM glob(\(AskSQL.literal(path + "/**")))")
            }
            return text.joined(separator: "\n")
        }
        if kind == .archive, let unpacked {
            var text = ["Archive \(path) (\(ByteCount.text(bytes))): the app has unpacked it. Its \(fileCount) \(fileCount == 1 ? "file is" : "files are") in the folder \(unpacked) (say the files' own names to the person, not this folder):"]
            for group in groups.prefix(12) {
                text.append((group.count == 1 ? "  \(group.first) (\(ByteCount.text(group.bytes)))" : "  \(group.count) files \(group.pattern) (\(group.first) … \(group.last), \(ByteCount.text(group.bytes)) together)") + view(of: group, in: unpacked))
            }
            if folderCount > 0 { text.append("  and \(folderCount) \(folderCount == 1 ? "folder" : "folders"): list with FROM glob('\(unpacked)/**')") }
            var inside = self
            inside.path = unpacked
            inside.kind = .folder
            if let reader = inside.reader(views: views) { text.append("  Read with: \(reader)") }
            return text.joined(separator: "\n")
        }
        var text = "File \(path): \(kindWords), \(ByteCount.text(bytes)) (\(bytes) bytes)\(changed)." + (views[path].map { " It is the view \($0)." } ?? "")
        if let reader { text += "\n  Look at it with: \(reader)" } else if kind == .database { text += "\n  It is not read with FROM. When it is attached, its tables are in the list of tables; when it is not, propose_statement: ATTACH \(AskSQL.literal(path)) AS <name> (READ_ONLY)." } else if kind == .archive { text += "\n  It is an archive: unpack_archive(path) unpacks it into a folder of the app's and says what is inside." } else { text += "\n  DuckDB does not read this as data." }
        return text
    }

    /// The text with paths under the home folder written from `~`, as DuckDB takes them back and as results show
    /// them (`AskTools.shownCell`): a statement does not have to carry a long absolute path (evaluation).
    public static func fromHome(_ text: String, home: String) -> String {
        guard !home.isEmpty, home != "/" else { return text }
        return text.replacingOccurrences(of: home + "/", with: "~/")
    }

    /// The "Files" block for some paths; empty when there are none.
    /// - Parameter views: the views of dropped files there are (`AskFileViews.names`); none: every file by its path.
    public static func block(for paths: [String], home: String = NSHomeDirectory(), views: [String: String] = [:]) -> String {
        let all = paths.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }.prefix(8).map { facts(of: $0, home: home).lines(views: views) }
        return all.isEmpty ? "" : fromHome("Files (looked at by the app: no need to list or open them to see what KIND of file they are; look at a few rows before you filter on values):\n" + all.joined(separator: "\n"), home: home)
    }

    /// Paths a question names: words that begin with / or ~/ and are there on disk. A slash inside a word begins
    /// none ("mean/var" is not /var), `~name` is another person's home and not this one's, and the folders of the
    /// system are not taken for the person's data because a question mentions them (`isSystemPlace`).
    public static func paths(in question: String, home: String = NSHomeDirectory()) -> [String] {
        var found: [String] = []
        let pattern = try? NSRegularExpression(pattern: "(?:'([~/][^']+)'|\"([~/][^\"]+)\"|(?<![^\\s(\\[=])((?:~|/)[^\\s,;:\"'()]+))")
        let text = question as NSString
        for match in pattern?.matches(in: question, range: NSRange(location: 0, length: text.length)) ?? [] {
            for group in 1...3 where match.range(at: group).location != NSNotFound {
                var path = text.substring(with: match.range(at: group))
                while let last = path.last, ".?!".contains(last) { path.removeLast() }
                if path.hasPrefix("~"), path != "~", !path.hasPrefix("~/") { continue }
                // (One spelling for one file, the one a drop has: "dir/", "dir/./x" and "dir//x" would each be a file of their own, with a view of their own.)
                let full = URL(fileURLWithPath: path.hasPrefix("~") ? home + path.dropFirst() : path).standardizedFileURL.path
                if full.count > 1, !isSystemPlace(full), FileManager.default.fileExists(atPath: full), !found.contains(full) { found.append(full) }
            }
        }
        return found
    }

    /// The root, a folder directly in it (/var, /dev, /Users, /tmp, /Volumes: none of them is one person's data, and
    /// looking into them walks what the system keeps there), and everything below /dev.
    static func isSystemPlace(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).filter { $0 != "." }
        if parts.first == "dev" { return true }
        guard parts.count <= 1 else { return false }
        var directory: ObjCBool = false
        return parts.isEmpty || (FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue)
    }

    /// A statement that would read a data file whole, as one value, to look at it: `content`
    /// of read_blob or read_text (named, or through `*`, or a FROM without a select list) of
    /// one file that is in a data format. The words to answer with instead of running it;
    /// `nil` for everything else (metadata only, a small text file, a pattern of files).
    public static func contentPeek(in sql: String, syntax: SQLSyntax, home: String = NSHomeDirectory()) -> String? {
        let tokens = syntax.tokens(in: sql)
        let text = sql as NSString
        let words = tokens.map { text.substring(with: NSRange($0.range)) }
        let lower = words.map { $0.lowercased() }
        guard let call = lower.indices.first(where: { (lower[$0] == "read_blob" || lower[$0] == "read_text") && $0 + 2 < lower.count && lower[$0 + 1] == "(" }) else { return nil }
        let argument = words[call + 2]
        guard argument.hasPrefix("'"), argument.hasSuffix("'"), argument.count >= 2 else { return nil }
        let path = String(argument.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        // Which columns: the select list up to FROM; a statement that begins with FROM has them all.
        let selectsContent: Bool
        if let select = lower.firstIndex(of: "select"), let from = lower[select...].firstIndex(of: "from"), select < from {
            let list = lower[(select + 1)..<from]
            selectsContent = list.contains("content") || list.contains("*")
        } else {
            selectsContent = true
        }
        guard selectsContent else { return nil }
        // (A pattern of files is the engine's to judge: it refuses by name and size when one of them is over the cap.)
        guard !path.contains("*"), !path.contains("?"), !path.contains("[") else { return nil }
        let facts = facts(of: path, home: home)
        guard facts.exists, facts.isDataFormat else { return nil }
        return "Not run: this would read the whole file as one value, and it is data, not text. The app has looked at it for you:\n\(fromHome(facts.lines, home: home))\nUse that to see its columns and rows."
    }
}
