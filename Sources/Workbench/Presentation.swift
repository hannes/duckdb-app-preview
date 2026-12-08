// The words under and around a result: counts, times, what a statement did, what went wrong.
// Plain functions from the contract's values to text, so that every line the window shows can
// be tested without a window.
import DuckDBEngine
import Foundation

public enum Words {
    /// 1234567 as "1,234,567". Always with commas: the grid is not localised either (cells are
    /// DuckDB's own text), and a fixed format can be tested.
    public static func count(_ value: Int) -> String {
        let digits = String(abs(value))
        var out = ""
        for (index, digit) in digits.enumerated() {
            if index > 0, (digits.count - index) % 3 == 0 { out.append(",") }
            out.append(digit)
        }
        return (value < 0 ? "-" : "") + out
    }

    /// A count in at most four characters for narrow places: 950, 12.3K, 1.2M, 60M, 3.4B.
    public static func compact(_ value: Int) -> String {
        let magnitude = Double(abs(value))
        let sign = value < 0 ? "-" : ""
        for (limit, suffix) in [(1e9, "B"), (1e6, "M"), (1e3, "K")] where magnitude >= limit {
            let scaled = magnitude / limit
            // One rule everywhere: a decimal only when it says something ("5K", never "5.0K").
            var text = scaled >= 100 ? String(format: "%.0f", scaled) : String(format: "%.1f", scaled)
            if text.hasSuffix(".0") { text.removeLast(2) }
            return sign + text + suffix
        }
        return sign + String(abs(value))
    }

    public static func rows(_ count: Int) -> String {
        count == 1 ? "1 row" : "\(Words.count(count)) rows"
    }

    public static func columns(_ count: Int) -> String {
        count == 1 ? "1 column" : "\(Words.count(count)) columns"
    }

    /// "0.4 ms", "12 ms", "2.3 s", "1 min 12 s".
    public static func elapsed(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "" }
        if seconds < 0.001 { return String(format: "%.1f ms", seconds * 1000) }
        if seconds < 1 { return String(format: "%.0f ms", seconds * 1000) }
        if seconds < 60 { return String(format: seconds < 10 ? "%.2f s" : "%.1f s", seconds) }
        let whole = Int(seconds.rounded())
        if whole < 3600 { return "\(whole / 60) min \(whole % 60) s" }
        return "\(whole / 3600) h \(whole % 3600 / 60) min"
    }

    /// A number of a statistic as text: whole numbers without a fraction, others with up to
    /// four significant digits.
    public static func number(_ value: Double) -> String {
        guard value.isFinite else { return String(value) }
        if value == value.rounded(), abs(value) < 1e15 { return count(Int(value)) }
        // (Beyond 1e15 no whole number is written out, and beyond 9.2e18 there is none to hold it.)
        if abs(value) >= 1000, abs(value) < 1e15 { return count(Int(value.rounded())) }
        return String(format: "%.4g", value)
    }

    /// The smallest or largest value of a column as its card shows it, in the format of the
    /// card's other numbers: a whole number without a fraction ("1.0" is 1) and with commas, a
    /// fraction kept as it is behind a grouped whole part. What is not a plain number (a date,
    /// text, `nan`, `1e+20`) is left alone.
    public static func bound(_ text: String, of column: ResultColumn) -> String {
        guard column.typeClass == .number else { return text }
        let negative = text.hasPrefix("-")
        let parts = (negative ? text.dropFirst() : Substring(text)).split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2, let whole = parts.first, !whole.isEmpty, whole.count <= 18, whole.allSatisfy({ $0.isASCII && $0.isNumber }),
              parts.count == 1 || parts[1].allSatisfy({ $0.isASCII && $0.isNumber }), let value = Int(whole) else { return text }
        let fraction = parts.count == 2 ? String(parts[1]) : ""
        let grouped = (negative ? "-" : "") + count(value)
        return fraction.allSatisfy { $0 == "0" } ? grouped : grouped + "." + fraction
    }

    /// 3435973837 as "3.2 GB": binary units with one decimal from a megabyte up, in a fixed format.
    public static func bytes(_ value: Int) -> String {
        let units = ["bytes", "KB", "MB", "GB", "TB"]
        var amount = Double(max(0, value)), unit = 0
        while amount >= 1024, unit < units.count - 1 { amount /= 1024; unit += 1 }
        if unit == 0 { return "\(Int(amount)) bytes" }
        return (unit == 1 || amount >= 100 ? String(Int(amount.rounded())) : String(format: "%.1f", amount)) + " " + units[unit]
    }

    public static func percent(_ fraction: Double) -> String {
        guard fraction.isFinite else { return "" }
        let value = fraction * 100
        if value == 0 { return "0%" }
        if value < 0.1 { return "<0.1%" }
        if value >= 99.95 && value < 100 { return ">99.9%" }
        // (Whole numbers from 10 on; but what would round up to 100 keeps its tenth: 100% is all of it.)
        return value < 10 || (value >= 99.5 && value < 100) ? String(format: "%.1f%%", value) : String(format: "%.0f%%", value)
    }

    /// What a statement without rows did, in the words of the status line: "42 rows inserted",
    /// "Table created", "Done".
    public static func outcome(kind: StatementKind, statement: String, rowsChanged: Int?) -> String {
        if let rowsChanged {
            let verb: String
            switch kind {
            case .insert: verb = "inserted"
            case .update: verb = "updated"
            case .delete: verb = "deleted"
            case .merge: verb = "merged"
            case .copy: verb = "copied"
            default: verb = "changed"
            }
            return "\(rows(rowsChanged)) \(verb)"
        }
        switch kind {
        case .create: return "\(object(of: statement, after: "CREATE") ?? "Object") created"
        case .drop: return "\(object(of: statement, after: "DROP") ?? "Object") dropped"
        case .alter: return "\(object(of: statement, after: "ALTER") ?? "Object") altered"
        case .attach: return "Database attached"
        case .detach: return "Database detached"
        case .copy: return "Copied"
        case .export: return "Database exported"
        case .set: return statement.uppercased().hasPrefix("USE") ? "Schema changed" : "Setting changed"
        case .transaction:
            switch statement.split(whereSeparator: { $0.isWhitespace || $0 == ";" }).first?.uppercased() {
            case "BEGIN", "START": return "Transaction started"
            case "COMMIT", "END": return "Transaction committed"
            case "ROLLBACK", "ABORT": return "Transaction rolled back"
            default: return "Done"
            }
        case .load: return statement.uppercased().hasPrefix("INSTALL") ? "Extension installed" : "Extension loaded"
        case .updateExtensions: return "Extensions updated"
        case .vacuum, .analyze, .pragma, .call, .prepare, .execute, .explain, .select, .insert, .update, .delete, .merge, .multi, .other, .invalid:
            return "Done"
        }
    }

    /// "Table" of CREATE OR REPLACE TEMP TABLE t, "View" of DROP VIEW IF EXISTS v, ...
    private static func object(of statement: String, after verb: String) -> String? {
        let known = ["TABLE": "Table", "VIEW": "View", "SCHEMA": "Schema", "INDEX": "Index", "SEQUENCE": "Sequence", "MACRO": "Macro",
                     "FUNCTION": "Function", "TYPE": "Type", "SECRET": "Secret", "DATABASE": "Database"]
        for word in statement.split(whereSeparator: { $0.isWhitespace || $0 == "(" }).prefix(8) {
            if let name = known[word.uppercased()] { return name }
        }
        return nil
    }

    /// Why a statement was not previewed, in one line.
    public static func refusal(_ refusal: PreviewRefusal) -> String {
        switch refusal {
        case .empty: return ""
        case .severalStatements: return "Not previewed: several statements. ⌘↩ to run"
        case .notAQuery(let kind):
            switch kind {
            case .insert, .update, .delete, .merge, .copy: return "Not previewed: statement changes data. ⌘↩ to run"
            case .create, .drop, .alter, .attach, .detach: return "Not previewed: statement changes the database. ⌘↩ to run"
            case .set, .pragma, .call: return "Not previewed: statement changes settings. ⌘↩ to run"
            case .transaction: return "Not previewed: transaction statement. ⌘↩ to run"
            case .load, .updateExtensions: return "Not previewed: statement loads an extension. ⌘↩ to run"
            default: return "Not previewed: not a query. ⌘↩ to run"
            }
        case .remoteSource(let scheme): return "Not previewed: queries a server (\(scheme)). ⌘↩ to run"
        case .remotePreviewsOff: return "Remote previews are off. ⌘↩ to run"
        case .remoteNeedsConsent(let what): return "Not previewed: reads from \(what), and remote previews ask first (Settings). ⌘↩ to run"
        case .remoteListing: return "Not previewed: lists remote files. ⌘↩ to run"
        case .foreignDatabase(let what): return "Not previewed: queries the server \(what). ⌘↩ to run"
        case .deniedFunction(let name): return "Not previewed: \(name)() has effects. ⌘↩ to run"
        case .openTransaction: return "Not previewed: a transaction is open. ⌘↩ to run"
        case .restoringAttachments: return "Waiting for attached databases to be restored…"
        case .computedLocation: return "Not previewed: the file location is computed. ⌘↩ to run"
        case .specialFile(let path): return "Not previewed: \((path as NSString).lastPathComponent) is a pipe or a device, not a file. ⌘↩ to run"
        }
    }

    public static let previewPaused = "Preview paused: press ⌘↩ to run"

    /// Which rows statistics are about.
    public static func basis(_ basis: StatisticsBasis) -> String {
        switch basis {
        case .allRows(let rows): return "exact, \(Words.rows(rows))"
        case .firstRows(let rows): return "exact, \(count(rows)) preview \(rows == 1 ? "row" : "rows")"
        case .sample(let rows, let total): return "sample of \(count(rows)) of \(Words.rows(total))"
        }
    }
}

// MARK: - errors

/// An error as the result pane shows it in place of the grid.
public struct ErrorPresentation: Equatable, Sendable {
    public struct Context: Equatable, Sendable {
        /// The line of the statement the error points into, and its number from 1.
        public var line: String
        public var lineNumber: Int
        /// Where in `line` the carets go, in characters, and how many.
        public var caretOffset: Int
        public var caretLength: Int

        /// The line with the carets under it, for a monospaced font.
        public var text: String {
            line + "\n" + String(repeating: " ", count: caretOffset) + String(repeating: "^", count: max(1, caretLength))
        }
    }

    /// "Catalog Error", as the command line client names it.
    public var title: String
    /// What kind of mistake that is, in plain words: "A table or other entry is missing".
    public var kind: String
    public var message: String
    public var context: Context?
    /// The extension the window offers to install.
    public var installExtension: String?
    /// The statement that failed is not the first of its text and may depend on the ones
    /// before it (an ATTACH before a USE): the window offers to run those first.
    public var canRunAbove = false

    /// - Parameter statement: the text the engine was given; `error.range` counts in it.
    public init(_ error: SQLError, statement: String?) {
        title = error.type.isEmpty ? "Error" : "\(error.type) Error"
        kind = ErrorPresentation.kindText(error.kind)
        // The engine stopped a result that would have filled the disk: said in plain words,
        // with what to do, not as an error of the statement.
        if error.kind == .resources, error.type.localizedCaseInsensitiveContains("disk") {
            title = "The result is too large for the free disk space"
            kind = "Nothing is wrong with the statement"
        }
        message = error.message.trimmingCharacters(in: .whitespacesAndNewlines)
        installExtension = error.kind == .missingExtension ? error.missingExtension : nil
        context = statement.flatMap { ErrorPresentation.context(of: error.range, in: $0) }
    }

    public static func kindText(_ kind: SQLError.Kind) -> String {
        switch kind {
        case .syntax: return "The statement is not valid SQL"
        case .binding: return "A name or type does not fit"
        case .catalog: return "A table or other entry is missing or exists already"
        case .execution: return "The statement failed while running"
        case .io: return "A file or the network could not be used"
        case .constraint: return "A constraint was violated"
        case .transactionAborted: return "The transaction was aborted: ROLLBACK to continue"
        case .missingExtension: return "An extension is needed that is not installed"
        case .resources: return "Out of memory or disk space"
        case .other: return "The statement failed"
        }
    }

    static func context(of range: UTF16Range?, in statement: String) -> Context? {
        let text = statement as NSString
        guard let range, range.lowerBound >= 0, range.lowerBound <= text.length else { return nil }
        let lineRange = text.lineRange(for: NSRange(location: min(range.lowerBound, max(0, text.length - 1)), length: 0))
        let line = text.substring(with: lineRange).trimmingCharacters(in: .newlines)
        guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        let before = text.substring(with: NSRange(location: lineRange.location, length: max(0, min(range.lowerBound, text.length) - lineRange.location)))
        let end = min(range.upperBound, lineRange.location + (line as NSString).length)
        let marked = end > range.lowerBound ? text.substring(with: NSRange(location: range.lowerBound, length: end - range.lowerBound)) : ""
        let number = text.substring(to: lineRange.location).reduce(1) { $1.isNewline ? $0 + 1 : $0 }
        // Tabs would put the carets in the wrong place: the line is shown with spaces.
        return Context(line: line.replacingOccurrences(of: "\t", with: " "), lineNumber: number, caretOffset: before.count, caretLength: max(1, marked.count))
    }
}

// MARK: - a value in full

/// The whole text of one cell for the inspector: nested values (DuckDB's lists and structs,
/// JSON) are laid out over several lines, everything else is left as it is.
public enum ValueLayout {
    /// The text with one element per line and indentation, if it is a bracketed value whose
    /// brackets balance; otherwise `nil`.
    public static func pretty(_ text: String, indent: String = "  ", limit: Int = 2_000_000) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first, first == "{" || first == "[", trimmed.utf16.count <= limit else { return nil }
        var out = ""
        var depth = 0
        var quote: Character?
        var previous: Character?
        var stack: [Character] = []
        let characters = Array(trimmed)
        var index = 0
        func newline() { out.append("\n"); out.append(String(repeating: indent, count: depth)) }
        while index < characters.count {
            let character = characters[index]
            defer { previous = character; index += 1 }
            if let open = quote {
                out.append(character)
                // A doubled quote ('' in DuckDB) and a backslash (JSON) keep the string open.
                if character == open, previous != "\\" {
                    if open == "'", index + 1 < characters.count, characters[index + 1] == "'" {
                        out.append("'"); index += 1
                    } else {
                        quote = nil
                    }
                }
                continue
            }
            switch character {
            case "'", "\"":
                quote = character
                out.append(character)
            case "{", "[":
                stack.append(character)
                // An empty list or struct stays on its line.
                var next = index + 1
                while next < characters.count, characters[next] == " " { next += 1 }
                if next < characters.count, characters[next] == (character == "{" ? "}" : "]") {
                    out.append(character); out.append(characters[next])
                    stack.removeLast()
                    index = next
                } else {
                    out.append(character)
                    depth += 1
                    newline()
                }
            case "}", "]":
                guard let open = stack.popLast(), (open == "{") == (character == "}") else { return nil }
                depth -= 1
                newline()
                out.append(character)
            case ",":
                out.append(character)
                newline()
                while index + 1 < characters.count, characters[index + 1] == " " { index += 1 }
            case ":":
                // Only after a quoted key: a time of day inside a struct has colons too.
                if previous == "'" || previous == "\"" {
                    out.append(": ")
                    while index + 1 < characters.count, characters[index + 1] == " " { index += 1 }
                } else {
                    out.append(character)
                }
            case "\n", "\t", "\r":
                break       // the text's own layout (pretty-printed JSON) is replaced by this one
            case " ":
                if out.last != " ", out.last != "\n", !out.hasSuffix(indent) { out.append(character) }
            default:
                out.append(character)
            }
        }
        guard stack.isEmpty, quote == nil else { return nil }
        return out
    }
}
