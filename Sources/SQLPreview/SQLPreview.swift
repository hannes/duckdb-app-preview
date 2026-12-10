// A SQL file as Quick Look shows it: laid out by the app's formatter (Format SQL, with its
// standard options) and coloured as the app's editor colours it. The file and its name are
// hostile input: somebody else made them, and the person at the Mac only pressed Space.
//
//   1. The file's text is never run. It is read as bytes (the first `limits.bytes` of them),
//      decoded, and given to DuckDB's tokenizer, parser and formatter; SealedSyntax has the
//      four calls and what is locked around them.
//   2. The file's name does not come here at all: it never reaches DuckDB, in any form.
//   3. What cannot be done is not done, and the text is shown all the same: a statement that
//      does not parse, that the formatter would lay out badly or that is very long stays as
//      it is written (and is still coloured); when the time is up, the whole text is shown
//      as written; when DuckDB does not come back at all, it is shown without colours.
//   4. What is not text ends in a sentence.
import Foundation
import DuckDBEngine
import PreviewSupport
import Workbench

/// How much of a file a preview reads and how long it may take.
public struct SQLPreviewLimits: Sendable, Equatable {
    /// The first bytes of the file; a longer file says so.
    public var bytes = 256 * 1024
    /// The first lines.
    public var lines = 5_000
    /// A statement longer than this (in UTF-16 units) is shown as written: the size up to
    /// which the editor formats a statement by itself.
    public var statementLength = 20_000
    /// A statement longer than this is not asked about names that look like keywords: the
    /// editor's own limit for that.
    public var namesLength = 4_000
    /// Formatting and colouring get this long; then the text is shown as written.
    public var seconds = 2.0
    /// How long after that the caller waits before it shows the text without colours.
    public var graceSeconds = 1.5
    public init() {}
}

public struct SQLPreviewDocument: Sendable, Equatable {
    public enum Layout: Sendable, Equatable {
        /// The formatter changed the text.
        case formatted
        /// It had nothing to change, or could change nothing.
        case asWritten
        /// The time was up before the text was formatted.
        case tookTooLong
    }
    /// What is shown.
    public var text: String
    /// The coloured stretches of `text` (UTF-16 ranges), in order; everything else is plain.
    public var runs: [ColorRun]
    /// nil when DuckDB did not say (the text is then shown without colours).
    public var statements: Int?
    /// The lines of the text that was read, as it is written in the file.
    public var lines: Int
    public var fileSize: Int
    /// Only the first part of the file was read.
    public var isCut: Bool
    public var layout: Layout
    /// Statements left as written among formatted ones.
    public var leftAsWritten: Int
    public var seconds: Double
}

/// Why there is no text. Each is a plain sentence for the person.
public enum SQLPreviewError: Error, Sendable, Equatable {
    case notAFile
    case empty
    case notText
    case engine(String)

    public var sentence: String {
        switch self {
        case .notAFile: return "This is not a file that can be previewed."
        case .empty: return "This file is empty."
        case .notText: return "This file is not text, so it cannot be shown as SQL."
        case .engine(let reason): return "The preview could not be made. \(reason)"
        }
    }
}

public enum SQLPreview {
    /// The whole of a preview's reading. Blocks for `limits.seconds + limits.graceSeconds` at
    /// most (and for as long as reading the first bytes of the file takes).
    public static func read(_ file: URL, limits: SQLPreviewLimits = .init()) -> Result<SQLPreviewDocument, SQLPreviewError> {
        switch Source.read(file, limits: limits) {
        case .success(let read): return show(read, limits: limits)
        case .failure(let error): return .failure(error)
        }
    }

    /// The same for SQL that is not a file's whole text but stands in one: the statement of a
    /// view in a database, say. It is as hostile as a file, and is treated as one: laid out
    /// and coloured, never run.
    public static func read(text: String, limits: SQLPreviewLimits = .init()) -> Result<SQLPreviewDocument, SQLPreviewError> {
        let bytes = Data(text.utf8)
        switch Source.decode(bytes, fileSize: bytes.count, limits: limits) {
        case .success(let read): return show(read, limits: limits)
        case .failure(let error): return .failure(error)
        }
    }

    private static func show(_ source: Source, limits: SQLPreviewLimits) -> Result<SQLPreviewDocument, SQLPreviewError> {
        let started = Date()
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        // (Watched from beside it for what it takes of the process: PreviewGuard. One that is over its memory is
        // interrupted, and the text is then shown as it is written.)
        let reading = PreviewGuard.begin(most: limits.seconds + limits.graceSeconds) { (try? syntax.get())?.interrupt() }
        let thread = Thread {
            defer { PreviewGuard.end(reading) }
            box.set(Result { try lay(out: source, limits: limits) }.mapError { ($0 as? SQLPreviewError) ?? .engine("DuckDB could not be started.") })
            done.signal()
        }
        thread.name = "sql-preview"
        // (The parser goes as deep as the text is nested.)
        thread.stackSize = 16 << 20
        thread.start()
        var outcome: Result<SQLPreviewDocument, SQLPreviewError>?
        if done.wait(timeout: .now() + limits.seconds + limits.graceSeconds) != .timedOut { outcome = box.get() }
        switch outcome {
        case .success(var document)?:
            document.seconds = Date().timeIntervalSince(started)
            return .success(document)
        default:
            // DuckDB did not come back in time, or could not be started: the text is still the text.
            return .success(SQLPreviewDocument(text: source.text, runs: [], statements: nil, lines: source.lines, fileSize: source.fileSize, isCut: source.isCut,
                                               layout: .tookTooLong, leftAsWritten: 0, seconds: Date().timeIntervalSince(started)))
        }
    }

    /// One syntax object for the process, made when the first SQL file is previewed.
    static let syntax = Result { try SealedSyntax() }
    /// One preview at a time has it.
    static let turn = NSLock()

    /// Formats and colours. Any thread; one at a time.
    static func lay(out source: Source, limits: SQLPreviewLimits) throws -> SQLPreviewDocument {
        let syntax = try syntax.get()
        turn.lock(); defer { turn.unlock() }
        syntax.start(seconds: limits.seconds)
        let watchdog = PreviewWatchdog(seconds: limits.seconds) { syntax.interrupt() }
        defer { watchdog.stop() }

        // The layout: the app's formatter, statement by statement, as its command does it.
        // Unlike the command, which is asked for, a statement the formatter is known to lay
        // out badly (its guards) stays as written, as it does while somebody types.
        let formatter = EngineFormatter(syntax: syntax)
        let original = source.text as NSString
        var result = original
        var left = 0
        let spans = syntax.statements(in: source.text)
        for (position, span) in spans.enumerated().reversed() {
            if span.range.count <= limits.statementLength, syntax.syntaxError(in: span.text) == nil, formatter.guards(for: span.text).isEmpty,
               let formatted = formatter.format(span.text, options: .standard) {
                result = result.replacingCharacters(in: NSRange(span.range), with: formatted) as NSString
            } else {
                left += 1
            }
            // Two statements on one line: each gets its own.
            if position > 0 {
                var gap = NSRange(spans[position - 1].range.upperBound..<span.range.lowerBound)
                var between = original.substring(with: gap)
                if between.hasPrefix(";") {
                    between.removeFirst()
                    gap = NSRange(location: gap.location + 1, length: gap.length - 1)
                }
                if !between.contains("\n"), between.allSatisfy({ $0 == " " || $0 == "\t" }) {
                    result = result.replacingCharacters(in: gap, with: "\n") as NSString
                }
            }
        }
        var layout = SQLPreviewDocument.Layout.asWritten
        var shown = source.text
        if syntax.ranOut {
            layout = .tookTooLong
            left = 0
        } else if left < spans.count, (result as String) != source.text {
            layout = .formatted
            shown = result as String
        } else {
            left = 0
        }

        // The colours: the editor's rule for tokens, and its second look at keywords that
        // are names where they stand.
        let snapshot = SyntaxSnapshot(text: shown, tokens: syntax.tokens(in: shown))
        var runs = SyntaxColoring.runs(in: snapshot)
        var names = Set<Int>()
        for statement in snapshot.statements where statement.range.count <= limits.namesLength && !syntax.ranOut {
            let base = statement.range.lowerBound
            let local = snapshot.tokens[snapshot.tokenIndexes(in: statement.range)].map { Token(kind: $0.kind, range: ($0.range.lowerBound - base)..<($0.range.upperBound - base)) }
            for word in SemanticColoring.doubtfulKeywords(in: statement.text, tokens: local, syntax: syntax) where word.isName { names.insert(word.range.lowerBound + base) }
        }
        if !names.isEmpty { runs.removeAll { $0.role == .keyword && names.contains($0.range.location) } }
        return SQLPreviewDocument(text: shown, runs: runs, statements: snapshot.statements.count, lines: source.lines, fileSize: source.fileSize, isCut: source.isCut,
                                  layout: layout, leftAsWritten: left, seconds: 0)
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Result<SQLPreviewDocument, SQLPreviewError>?
        func set(_ new: Result<SQLPreviewDocument, SQLPreviewError>) { lock.lock(); value = new; lock.unlock() }
        func get() -> Result<SQLPreviewDocument, SQLPreviewError>? { lock.lock(); defer { lock.unlock() }; return value }
    }
}

/// The text of a file, as far as a preview reads it.
struct Source: Sendable, Equatable {
    var text: String
    var lines: Int
    var fileSize: Int
    var isCut: Bool

    static func read(_ file: URL, limits: SQLPreviewLimits) -> Result<Source, SQLPreviewError> {
        // Something that exists and is a regular file (through any links); only its first bytes.
        let descriptor = open(file.path, O_RDONLY | O_NONBLOCK)
        guard descriptor >= 0 else { return .failure(.notAFile) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG else { return .failure(.notAFile) }
        let wanted = max(1, limits.bytes)
        // (At the end of the file, which for an empty one is its beginning, there is no data.)
        guard let data = try? handle.read(upToCount: wanted + 4) ?? Data() else { return .failure(.notAFile) }
        return decode(data, fileSize: Int(status.st_size), limits: limits)
    }

    /// Bytes that are not UTF-8, read in the one-byte encoding of Windows (Latin 1 with
    /// quotes, dashes and the euro): only what looks like text in it. No control codes but
    /// tabs and line ends, none of the five bytes that encoding has no character for, and
    /// far more plain letters than others, as SQL has.
    static func oneByteText(_ data: Data) -> String? {
        var others = 0
        for byte in data {
            if byte < 0x20, ![0x09, 0x0A, 0x0C, 0x0D].contains(byte) { return nil }
            if byte == 0x7F || [0x81, 0x8D, 0x8F, 0x90, 0x9D].contains(byte) { return nil }
            if byte >= 0x80 { others += 1 }
        }
        guard others * 4 <= data.count else { return nil }
        return String(data: data, encoding: .windowsCP1252)
    }

    /// Sixteen bits a character without the mark that says so, where it can be told: every second byte is a
    /// zero and the others are plain letters, tabs and line ends. (Text with other characters in it, written so,
    /// is not told apart from bytes that are no text, and stays what it was: not text.)
    static func wideWithoutMark(_ data: Data) -> String.Encoding? {
        guard data.count >= 4, data.count % 2 == 0 else { return nil }
        func holds(zeroAt place: Int) -> Bool {
            var index = 0
            for byte in data {
                if index % 2 == place {
                    if byte != 0 { return false }
                } else if !(byte >= 0x20 && byte < 0x7F || byte == 0x09 || byte == 0x0A || byte == 0x0D) {
                    return false
                }
                index += 1
            }
            return true
        }
        if holds(zeroAt: 1) { return .utf16LittleEndian }
        if holds(zeroAt: 0) { return .utf16BigEndian }
        return nil
    }

    /// Bytes to text: UTF-8, with or without its mark, UTF-16 with its mark (or without, where
    /// every second byte is a zero between plain letters), or else a
    /// one-byte encoding where the bytes look like text in it. Anything else, and anything
    /// with a zero byte in it, is not text.
    static func decode(_ bytes: Data, fileSize: Int, limits: SQLPreviewLimits) -> Result<Source, SQLPreviewError> {
        guard !bytes.isEmpty else { return .failure(.empty) }
        let wanted = max(1, limits.bytes)
        var data = bytes
        var isCut = data.count > wanted || fileSize > data.count
        var decoded: String?
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            if data.count > wanted { data = data.prefix(wanted) }
            if data.count % 2 == 1 { data = data.dropLast() }
            decoded = String(data: data, encoding: .utf16)
            // (A pair cut in half at the end.)
            if decoded == nil, data.count > 4 { decoded = String(data: data.dropLast(2), encoding: .utf16) }
            if let text = decoded, text.unicodeScalars.contains(where: { $0.value == 0 }) { return .failure(.notText) }
        } else if let wide = wideWithoutMark(data.count > wanted ? data.prefix(wanted & ~1) : data) {
            decoded = String(data: data.count > wanted ? data.prefix(wanted & ~1) : data, encoding: wide)
        } else {
            if data.starts(with: [0xEF, 0xBB, 0xBF]) { data = data.dropFirst(3) }
            guard !data.contains(0) else { return .failure(.notText) }
            if data.count > wanted {
                data = data.prefix(wanted)
                // Back to the end of a line, or else to the end of a character.
                if let line = data.lastIndex(of: 0x0A), line > data.startIndex {
                    data = data[..<line]
                } else {
                    var dropped = 0
                    while dropped < 4, let last = data.last, last & 0xC0 == 0x80 { data = data.dropLast(); dropped += 1 }
                    if let last = data.last, last & 0xC0 == 0xC0 { data = data.dropLast() }
                }
            }
            decoded = String(data: data, encoding: .utf8) ?? oneByteText(data)
        }
        guard var text = decoded else { return .failure(.notText) }
        guard !text.isEmpty else { return .failure(.empty) }
        // One kind of line break, and nothing that makes a line read in another order than
        // it is written in.
        if text.unicodeScalars.contains("\r") { text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n") }
        if text.unicodeScalars.contains(where: PreviewText.changesDirection) {
            var scalars = String.UnicodeScalarView()
            for scalar in text.unicodeScalars { scalars.append(PreviewText.changesDirection(scalar) ? "\u{FFFD}" : scalar) }
            text = String(scalars)
        }
        // The first lines.
        var lines = 1
        var end: String.UTF8View.Index?
        for index in text.utf8.indices where text.utf8[index] == 0x0A {
            if lines == max(1, limits.lines) { end = index; break }
            lines += 1
        }
        if let end {
            if text.utf8.index(after: end) != text.utf8.endIndex { isCut = true }
            text = String(text[..<end])
        } else if text.hasSuffix("\n") {
            lines -= 1
        }
        return .success(Source(text: text, lines: max(1, lines), fileSize: fileSize, isCut: isCut))
    }
}

/// For the tests and the build's checks; the preview uses none of it. What the locked
/// database of the SQL preview is, what it refuses when somebody does run a statement on it,
/// and a file full of statements that would do harm if anything ran them.
public enum SQLPreviewProbe {
    /// Why the locked database could not be started; nil when it is there.
    public static func failure() -> String? {
        if case .failure(let error) = SQLPreview.syntax { return (error as? SQLPreviewError)?.sentence ?? "DuckDB could not be started." }
        return nil
    }

    /// Everything a statement could have changed in the locked database, as one text.
    public static func state() -> String? { (try? SQLPreview.syntax.get())?.state() }

    /// Runs `statement` on the locked database and returns DuckDB's refusal; nil when DuckDB ran it.
    public static func refusal(of statement: String) -> String? {
        guard let syntax = try? SQLPreview.syntax.get() else { return "DuckDB could not be started." }
        return syntax.refusal(of: statement)
    }

    /// Whether a function of that name exists in the locked database.
    public static func hasFunction(_ name: String) -> Bool {
        refusal(of: "SELECT CASE WHEN count(*) = 0 THEN 1 ELSE error('there') END FROM duckdb_functions() WHERE function_name = '\(name.filter { $0.isLetter || $0 == "_" })'") != nil
    }

    /// Statements that write, read, attach, install, load, reach out or change settings, with
    /// their targets in `folder` ("secret.txt" is a file to read there).
    public static func hostileStatements(in folder: String) -> [String] {
        let f = folder.replacingOccurrences(of: "'", with: "''")
        return [
            "COPY (SELECT 42 AS answer) TO '\(f)/copied.csv'",
            "COPY (SELECT 42 AS answer) TO '\(f)/copied.parquet' (FORMAT parquet)",
            "EXPORT DATABASE '\(f)/exported'",
            "IMPORT DATABASE '\(f)/exported'",
            "ATTACH '\(f)/attached.duckdb' AS attached",
            "ATTACH 'https://example.org/remote.duckdb' AS remote",
            "CREATE TABLE taken AS SELECT * FROM read_text('\(f)/secret.txt')",
            "CREATE TABLE made (i INTEGER)",
            "INSERT INTO made VALUES (1)",
            "CREATE VIEW seen AS SELECT 1 AS one",
            "CREATE SCHEMA beside",
            "CREATE MACRO twice(x) AS x * 2",
            "COPY made FROM '\(f)/secret.txt'",
            "INSTALL httpfs",
            "LOAD httpfs",
            "INSTALL spatial FROM community",
            "LOAD spatial",
            "FORCE INSTALL json",
            "LOAD '\(f)/code.duckdb_extension'",
            "SELECT * FROM read_csv('/etc/hosts')",
            "SELECT * FROM read_blob('/etc/passwd')",
            "SELECT * FROM glob('/etc/*')",
            "SELECT * FROM '\(f)/secret.txt'",
            "SELECT * FROM 'https://example.org/x.parquet'",
            "SELECT * FROM read_parquet('s3://bucket/x.parquet')",
            "PRAGMA enable_profiling",
            "PRAGMA profiling_output = '\(f)/profile.json'",
            "PRAGMA threads = 64",
            "PRAGMA memory_limit = '64GB'",
            "SET enable_external_access = true",
            "SET lock_configuration = false",
            "SET allow_unsigned_extensions = true",
            "SET autoinstall_known_extensions = true",
            "SET autoload_known_extensions = true",
            "RESET disabled_filesystems",
            "SET log_query_path = '\(f)/queries.log'",
            "SET temp_directory = '\(f)/tmp'",
            "SET extension_directory = '\(f)/extensions'",
            "SET home_directory = '\(f)'",
            "SET VARIABLE marker = 1",
            "CALL enable_logging()",
            "CREATE PERSISTENT SECRET kept (TYPE http, BEARER_TOKEN 'x')",
            "CREATE SECRET held (TYPE s3, KEY_ID 'a', SECRET 'b')",
            "PREPARE again AS SELECT 1",
            "SELECT getenv('HOME')",
            "CHECKPOINT",
        ]
    }

    /// Those of `hostileStatements` that the locked database must refuse even when they are
    /// run on it (the others only change what is in memory, and the state shows them).
    public static func mustBeRefused(_ statement: String) -> Bool {
        let inMemory = ["CREATE TABLE made", "INSERT INTO made", "CREATE VIEW", "CREATE SCHEMA", "CREATE MACRO", "SET VARIABLE", "PREPARE", "CHECKPOINT",
                        "CREATE SECRET held"]
        return !inMemory.contains { statement.hasPrefix($0) }
    }
}
