// What the model's one instrument (run_query: a read-only statement through the preview's
// gate) needs so that it can explore files with DuckDB itself: errors in the words the
// command line client uses (the class of the error and the line it points at, which is
// what a model repairs from), and a cap on peeking into files as text.
//
// Listing is DuckDB's: glob('folder/*') for names, read_blob(...) for sizes and dates
// (DuckDB reads no contents unless `content` is selected), sniff_csv, DESCRIBE, parquet
// metadata. None of them reads a whole file. read_text and read_blob WITH their content do,
// so the engine lets them read only small files (`AskPeek.maxBytes`).
import Assistant
import DuckDBEngine
import Foundation

public extension AskSQL {
    /// "Binder Error: Referenced column ... \n\nLINE 2: SELECT nope FROM t\n               ^".
    static func words(for error: SQLError, in sql: String, shownAs original: String? = nil) -> String {
        // A statement that was run inside the row cap: the place is counted in the model's own text.
        if let original, original != sql, let range = error.range, let inner = sql.range(of: original) {
            var moved = error
            let offset = sql.utf16.distance(from: sql.utf16.startIndex, to: inner.lowerBound)
            moved.range = max(0, range.lowerBound - offset)..<max(0, range.upperBound - offset)
            moved.lineContext = nil
            return words(for: moved, in: original)
        }
        // The engine's own text for a model (class, candidates, LINE and caret), when the statement is the one that ran.
        if original == nil || original == sql, error.lineContext != nil { return error.modelFeedback }
        var text = error.description
        guard let range = error.range, !text.contains("LINE ") else { return text }
        let units = Array(sql.utf16)
        guard range.lowerBound >= 0, range.lowerBound <= units.count else { return text }
        var start = range.lowerBound
        while start > 0, units[start - 1] != 0x0A { start -= 1 }
        var end = range.lowerBound
        while end < units.count, units[end] != 0x0A { end += 1 }
        let number = units[..<start].filter { $0 == 0x0A }.count + 1
        var line = String(utf16CodeUnits: Array(units[start..<end]), count: end - start)
        var column = range.lowerBound - start
        // A long line is cut around the place.
        if line.count > 160 {
            let from = max(0, column - 80)
            line = String(line.dropFirst(from).prefix(160))
            column -= from
        }
        let prefix = "LINE \(number): "
        text += "\n\n" + prefix + line + "\n" + String(repeating: " ", count: prefix.count + max(0, column)) + "^"
        return text
    }
}

public extension AskSQL {
    /// The causes the window words itself, whatever DuckDB's message says: a file that is
    /// not there is not "a query DuckDB does not accept". `nil`: DuckDB's message is the thing to show.
    static func plainWords(for error: SQLError) -> (kind: String, text: String)? {
        switch error.cause {
        case .fileNotFound(let path): return ("file", "There is no file at \(path).")
        case .noFilesMatch(let pattern): return ("file", "No file matches \(pattern).")
        case .permissionDenied(let path):
            return ("permission", "\(AppName.display) is not allowed to read \(path). Allow it in System Settings › Privacy & Security › Files and Folders, or move the file somewhere else.")
        case .missingExtension(let name): return ("extension", "This needs DuckDB’s \(name) extension, which is not installed.")
        case .fileTooLargeToRead(let path, let size, let limit):
            return ("file", "\(path) is too large to read as one text (\(ByteCount.text(Int64(size))); the limit is \(ByteCount.text(Int64(limit)))). Ask about its rows instead.")
        case .fileSizeUnknown(let location): return ("file", "The size of \(location) could not be found out, so it was not read as one text.")
        case .other: return nil
        }
    }
}

/// Statements as Ask shows them: laid out by DuckDB's formatter with the editor's settings
/// (the keyword case), like the SQL editor does. For display only: what is run, kept, given
/// to the model and copied is the statement as it was written (a bare SELECT * FROM of the
/// model's FROM-first: `AskSQL.idiomatic`); "Open in SQL Editor" hands
/// over the laid-out text when it says the same token for token (`textForEditor`).
/// Formatted once a statement and setting, then remembered, so that a long log scrolls
/// without formatting anything again.
public final class AskSQLDisplay: @unchecked Sendable {
    public static let shared = AskSQLDisplay()
    private let lock = NSLock()
    private var known: [String: String] = [:]

    /// The statement laid out; as written when the formatter leaves it alone (it does not
    /// parse, or the formatter's own guard skipped it) or gives nothing.
    public func text(_ sql: String, syntax: SQLSyntax, options: SQLFormatOptions = WorkbenchSettings().formatOptions) -> String {
        let key = options.keywordCase.rawValue + "\(options.indent)\u{0}" + sql
        if let text = lock.withLock({ known[key] }) { return text }
        // The editor's own path (`EngineFormatter`: DuckDB's formatter with the editor's rules around it, so that
        // a function keeps its spelling and its parenthesis): Ask and the SQL editor show the same text.
        let result: SQLFormatResult = EngineFormatter(syntax: syntax).format(sql, options: options)
        var text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix(";") && !sql.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(";") { text = String(text.dropLast()) }
        if result.untouched > 0 || text.isEmpty { text = sql }
        lock.withLock {
            if known.count > 2_000 { known.removeAll() }
            known[key] = text
        }
        return text
    }

    /// What "Open in SQL Editor" hands over: the statement laid out, when that text has
    /// exactly the tokens of the statement as written (the same words, names, literals,
    /// comments and signs in the same order; a keyword may differ in its case). The editor
    /// would lay it out so anyway, and what the person saw in Ask is what they get.
    /// Anything else (the formatter left it alone, or changed more than the layout): as written.
    public func textForEditor(_ sql: String, syntax: SQLSyntax, options: SQLFormatOptions = WorkbenchSettings().formatOptions) -> String {
        let laidOut = text(sql, syntax: syntax, options: options)
        guard laidOut != sql else { return sql }
        let before = syntax.tokens(in: sql), after = syntax.tokens(in: laidOut)
        guard before.count == after.count else { return sql }
        let written = sql as NSString, shown = laidOut as NSString
        for (old, new) in zip(before, after) {
            let was = written.substring(with: NSRange(old.range)), now = shown.substring(with: NSRange(new.range))
            if was == now { continue }
            guard old.kind == .keyword, new.kind == .keyword, was.caseInsensitiveCompare(now) == .orderedSame else { return sql }
        }
        return laidOut
    }
}

public enum AskPeek {
    /// The largest file whose contents the model may read as one text or blob (`read_text`,
    /// `read_blob` with their content). The engine enforces it in a read-only run
    /// (`RunOptions.maxTextFileBytes`); listing with them reads no content and is not capped.
    public static let maxBytes: Int64 = 256 * 1024
}

enum ByteCount {
    static func text(_ bytes: Int64) -> String {
        let value = Double(bytes)
        if value >= 1e9 { return String(format: "%.1f GB", value / 1e9) }
        if value >= 1e6 { return String(format: "%.0f MB", value / 1e6) }
        return String(format: "%.0f KB", max(1, value / 1e3))
    }
}
