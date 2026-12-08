// Nested values (lists, structs, maps, unions) as the grid and the inspector show them: runs
// of text with a role each, made from the typed values the engine reads (`NestedValue`), never
// from DuckDB's printed text. One formatter type holds every choice of notation as a switch.
import DuckDBEngine
import Foundation

/// What a piece of a drawn value is, for its colour.
public enum NestedRole: String, Sendable, CaseIterable {
    /// Brackets, braces, commas, the colon after a field name, the `=` of a map entry.
    case punctuation
    /// The name of a struct's field (and the tag of a union).
    case fieldName
    /// A map's key.
    case mapKey
    /// A value that is not nested.
    case value
    /// NULL, drawn as a NULL cell is.
    case null
    /// What was left out: "…", "… +197".
    case more
}

public struct NestedRun: Equatable, Sendable {
    public var text: String
    public var role: NestedRole
    public init(_ text: String, _ role: NestedRole) {
        self.text = text
        self.role = role
    }
}

public extension Array where Element == NestedRun {
    /// The runs as one text, without their roles.
    var plainText: String { map(\.text).joined() }
}

public struct NestedFormatter: Sendable, Equatable {
    public enum Quotes: String, Sendable, CaseIterable {
        case never
        /// Only where the text without quotes could be taken for something else: an empty
        /// text, one with a separator or a bracket in it, one with a space at an end, one
        /// that reads as a number, a boolean or NULL.
        case whereNeeded
        case always
    }

    /// `[` and `]` around lists, at every level.
    public var showsBrackets = true
    /// `{` and `}` around structs and maps, at every level.
    public var showsBraces = true
    public var stringQuotes = Quotes.whereNeeded

    public init(showsBrackets: Bool = true, showsBraces: Bool = true, stringQuotes: Quotes = .whereNeeded) {
        self.showsBrackets = showsBrackets
        self.showsBraces = showsBraces
        self.stringQuotes = stringQuotes
    }

    /// What the window uses.
    public static let standard = NestedFormatter()

    /// The most characters of one leaf that are looked at, whatever the budget.
    public static let leafLimit = 400

    // MARK: one line

    /// The value on one line in about `budget` characters. A value that does not fit is cut
    /// between elements, never inside one (unless a single leaf alone is too long): a list
    /// and a map then say how many elements are not shown (`[1, 2, 3, … +197]`), a struct ends
    /// in `…`. The closing brackets are always there. Costs what is written, not what the
    /// value holds.
    public func oneLine(_ value: NestedValue, budget: Int = 300) -> [NestedRun] {
        // First as if everything fitted, which keeps no room for a count that is not needed
        // (`[10, 11, 12]` in a cell of twelve characters); when something had to be left out,
        // again with that room kept.
        var writer = LineWriter(remaining: max(8, budget), reserve: 0)
        write(value, into: &writer, isKey: false)
        guard writer.wasCut || writer.remaining < 0 else { return writer.runs }
        writer = LineWriter(remaining: max(8, budget), reserve: Self.reserve)
        write(value, into: &writer, isKey: false)
        return writer.runs
    }

    private struct LineWriter {
        var runs: [NestedRun] = []
        var remaining: Int
        /// Room kept for what closes a cut value: "… +1,234]".
        var reserve: Int
        /// Something was left out for want of room.
        var wasCut = false
        mutating func add(_ text: String, _ role: NestedRole) {
            guard !text.isEmpty else { return }
            remaining -= text.count
            if let last = runs.last, last.role == role { runs[runs.count - 1].text += text } else { runs.append(NestedRun(text, role)) }
        }
    }

    private static let reserve = 8

    /// About how many characters a value takes at least, counted no further than `limit`.
    private func leastLength(_ value: NestedValue, limit: Int) -> Int {
        switch value {
        case .null: return 4
        case .truncated: return 1
        case .scalar(let text, _): return CellText.length(text, upTo: limit + 1)
        case .list, .structure, .map: return 4
        case .union(let tag, let inner): return tag.count + 2 + leastLength(inner, limit: limit)
        }
    }

    /// Whether the next element (not the first) of a container still goes on the line.
    private func fits(_ value: NestedValue, isLast: Bool, _ writer: LineWriter) -> Bool {
        let room = writer.remaining - 2 - (isLast ? 1 : max(1, writer.reserve))
        return room > 0 && leastLength(value, limit: room) <= room
    }

    private func write(_ value: NestedValue, into writer: inout LineWriter, isKey: Bool) {
        switch value {
        case .null:
            writer.add("NULL", .null)
        case .truncated:
            writer.add("…", .more)
        case .scalar(let text, let kind):
            let written = leaf(text, kind: kind, room: max(6, writer.remaining - 1))
            if written.hasSuffix("…"), !text.hasSuffix("…") { writer.wasCut = true }
            writer.add(written, isKey ? .mapKey : .value)
        case .list(let elements, let count):
            if showsBrackets { writer.add("[", .punctuation) }
            var shown = 0
            for (index, element) in elements.enumerated() {
                if index > 0 {
                    guard fits(element, isLast: index == count - 1, writer) else { writer.wasCut = true; break }
                    writer.add(", ", .punctuation)
                }
                // (What is written inside leaves room for what closes this level.)
                let hold = index == count - 1 ? 1 : max(1, writer.reserve)
                writer.remaining -= hold
                write(element, into: &writer, isKey: false)
                writer.remaining += hold
                shown += 1
            }
            if shown < count {
                if shown > 0 { writer.add(", ", .punctuation) }
                writer.add(shown == 0 ? "… \(Words.count(count))" : "… +\(Words.count(count - shown))", .more)
            }
            if showsBrackets { writer.add("]", .punctuation) }
        case .structure(let fields):
            if showsBraces { writer.add("{", .punctuation) }
            var shown = 0
            for (index, field) in fields.enumerated() {
                if index > 0 {
                    let room = writer.remaining - 4 - field.name.count - (index == fields.count - 1 ? 1 : max(1, writer.reserve / 2))
                    guard room > 0, leastLength(field.value, limit: room) <= room else { writer.wasCut = true; break }
                    writer.add(", ", .punctuation)
                }
                writer.add(Self.flat(field.name), .fieldName)
                writer.add(": ", .punctuation)
                let hold = index == fields.count - 1 ? 1 : max(1, writer.reserve / 2)
                writer.remaining -= hold
                write(field.value, into: &writer, isKey: false)
                writer.remaining += hold
                shown += 1
            }
            if shown < fields.count {
                writer.add(", ", .punctuation)
                writer.add("…", .more)
            }
            if showsBraces { writer.add("}", .punctuation) }
        case .map(let entries, let count):
            if showsBraces { writer.add("{", .punctuation) }
            var shown = 0
            for (index, entry) in entries.enumerated() {
                if index > 0 {
                    guard fits(entry.key, isLast: index == count - 1, writer) else { writer.wasCut = true; break }
                    writer.add(", ", .punctuation)
                }
                write(entry.key, into: &writer, isKey: true)
                writer.add("=", .punctuation)
                let hold = index == count - 1 ? 1 : max(1, writer.reserve)
                writer.remaining -= hold
                write(entry.value, into: &writer, isKey: false)
                writer.remaining += hold
                shown += 1
            }
            if shown < count {
                if shown > 0 { writer.add(", ", .punctuation) }
                writer.add(shown == 0 ? "… \(Words.count(count))" : "… +\(Words.count(count - shown))", .more)
            }
            if showsBraces { writer.add("}", .punctuation) }
        case .union(let tag, let inner):
            writer.add(Self.flat(tag), .fieldName)
            writer.add(": ", .punctuation)
            write(inner, into: &writer, isKey: false)
        }
    }

    // MARK: leaves

    /// A leaf as it is written inside a nested value: on one line, cut to `room` characters,
    /// in quotes when it is text and the switch says so.
    public func leaf(_ text: String, kind: ScalarKind, room: Int = NestedFormatter.leafLimit) -> String {
        let limit = min(max(1, room), Self.leafLimit)
        let (head, isWhole) = CellText.head(text, limit: limit)
        var shown = Self.flat(String(head))
        let quoted = kind == .string && (stringQuotes == .always || stringQuotes == .whereNeeded && Self.couldMislead(shown))
        if quoted { shown = "'" + shown.replacingOccurrences(of: "'", with: "''", options: .literal) }
        if !isWhole, !shown.hasSuffix("…") { shown += "…" } else if quoted { shown += "'" }
        return shown
    }

    /// Line breaks as a sign, so that a value stays on its line.
    static func flat(_ text: String) -> String {
        guard text.contains(where: \.isNewline) else { return text }
        return String(text.map { $0.isNewline ? "⏎" : $0 })
    }

    /// Whether a text written without quotes could be read as something else.
    public static func couldMislead(_ text: String) -> Bool {
        guard let first = text.first, let last = text.last else { return true }
        if first.isWhitespace || last.isWhitespace { return true }
        if text.contains(where: { ",[]{}='\"⏎".contains($0) }) || text.contains(": ") || last == ":" { return true }
        switch text.lowercased() {
        case "null", "true", "false", "nan", "inf", "-inf", "infinity", "-infinity": return true
        default: break
        }
        // A number: digits with at most a sign, a point and an exponent.
        if first.isNumber || ((first == "-" || first == "+" || first == ".") && text.dropFirst().first?.isNumber == true), Double(text) != nil { return true }
        return false
    }
}

// MARK: - the outline of the inspector

/// One row of the inspector's outline: a field, an element or an entry of the value above it.
/// Levels that hold nothing but one further level are folded into one row (`outer.inner`
/// instead of a row for `outer` with one child `inner`): a tree nested deeper than its content
/// is harder to read than the value itself.
public final class NestedNode {
    /// What stands before the value: a field's name, an element's number, a key; several
    /// when levels were folded.
    public let label: [NestedRun]
    public let value: NestedValue
    /// The expression that gives this value, starting at the column: `col.a.b[1]['key']`.
    public let path: String
    /// Not a value: the note under a long list that says how many elements are not listed.
    public let isNote: Bool
    private let childLimit: Int
    private var built: [NestedNode]?

    init(label: [NestedRun], value: NestedValue, path: String, childLimit: Int, isNote: Bool = false) {
        self.label = label
        self.value = value
        self.path = path
        self.childLimit = childLimit
        self.isNote = isNote
    }

    public var isContainer: Bool { NestedOutline.parts(of: value) != nil }

    /// The rows under this one; built when first asked for, and at most `childLimit` of them
    /// (then a note says how many more there are).
    public var children: [NestedNode] {
        if let built { return built }
        let made = isNote ? [] : NestedOutline.children(of: value, path: path, childLimit: childLimit)
        built = made
        return made
    }

    /// What copying the row's value gives: a leaf's own text, a nested value in SQL.
    public var copyText: String {
        switch value {
        case .scalar(let text, _): return text
        default: return value.sqlText
        }
    }
}

public enum NestedOutline {
    /// The rows a list shows before a note takes over.
    public static let childLimit = 1_000

    /// The top rows for the value of a cell.
    public static func rows(column: String, value: NestedValue, childLimit: Int = NestedOutline.childLimit) -> [NestedNode] {
        children(of: value, path: SQLText.quoted(column), childLimit: childLimit)
    }

    struct Part {
        var label: [NestedRun]
        var path: String
        var value: NestedValue
    }

    /// The parts of a container, each with its label and the piece of path that leads to it;
    /// `nil` for what has no parts.
    static func parts(of value: NestedValue, limit: Int = .max) -> (parts: [Part], count: Int)? {
        switch value {
        case .null, .scalar, .truncated: return nil
        case .list(let elements, let count):
            return (elements.prefix(limit).enumerated().map { Part(label: [NestedRun(String($0.offset + 1), .more)], path: "[\($0.offset + 1)]", value: $0.element) }, count)
        case .structure(let fields):
            return (fields.map { Part(label: [NestedRun(NestedFormatter.flat($0.name), .fieldName)], path: "." + SQLText.quoted($0.name), value: $0.value) }, fields.count)
        case .map(let entries, let count):
            return (entries.prefix(limit).map { entry in
                Part(label: NestedFormatter.standard.oneLine(entry.key, budget: 40).map { NestedRun($0.text, $0.role == .value ? .mapKey : $0.role) },
                     path: "[" + entry.key.sqlText + "]", value: entry.value)
            }, count)
        case .union(let tag, let inner):
            return ([Part(label: [NestedRun(NestedFormatter.flat(tag), .fieldName)], path: "." + SQLText.quoted(tag), value: inner)], 1)
        }
    }

    static func children(of value: NestedValue, path: String, childLimit: Int) -> [NestedNode] {
        guard let (parts, count) = parts(of: value, limit: childLimit) else { return [] }
        var nodes = parts.map { part -> NestedNode in
            var label = part.label, path = path + part.path, value = part.value
            // Fold: a level whose only content is one further container is not a row of its own.
            while let (inner, innerCount) = self.parts(of: value, limit: 2), innerCount == 1, inner.count == 1, self.parts(of: inner[0].value, limit: 1) != nil {
                let joint = inner[0].path.hasPrefix(".") ? "." : ""
                label += [NestedRun(joint, .punctuation)] + (joint.isEmpty ? [NestedRun("[", .punctuation)] + inner[0].label + [NestedRun("]", .punctuation)] : inner[0].label)
                path += inner[0].path
                value = inner[0].value
            }
            return NestedNode(label: label.filter { !$0.text.isEmpty }, value: value, path: path, childLimit: childLimit)
        }
        if count > parts.count {
            nodes.append(NestedNode(label: [NestedRun("… \(Words.count(count - parts.count)) more", .more)], value: .truncated, path: path, childLimit: childLimit, isNote: true))
        }
        return nodes
    }

    /// How many rows the outline has with everything open, counted no further than `limit`
    /// (for deciding whether to open it all, and how tall the popover is).
    public static func rowCount(_ nodes: [NestedNode], limit: Int) -> Int {
        var total = 0
        var stack = nodes
        while let node = stack.popLast() {
            total += 1
            if total > limit { return total }
            if node.isContainer { stack.append(contentsOf: node.children) }
        }
        return total
    }
}
