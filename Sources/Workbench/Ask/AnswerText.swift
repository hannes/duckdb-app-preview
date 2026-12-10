// The text of an answer, taken apart for drawing: where results stand in it
// (`AnswerMarkup`'s markers), and the light structure of its prose (paragraphs, headings,
// lists, bold, code). No views: the window draws what this gives with native text.
import Assistant
import Foundation

public enum ProseInline: Equatable, Sendable {
    case text(String)
    case code(String)
    case bold(String)
    /// A reference to a passage of the documentation: its id and its number in the answer's list of sources.
    case citation(id: String, number: Int)
    /// Only the pages of the built-in help have these two (Help/HelpDocument.swift); an answer's text is never read for them.
    case italic(String)
    /// Words that lead somewhere: a place in the help ("help:topic#anchor") or a web address.
    case link(String, to: String)
}

public enum ProseBlock: Equatable, Sendable {
    case paragraph([ProseInline])
    case heading(level: Int, [ProseInline])
    /// (`start`: the number the model gave the first item. A list that results are shown between is several lists, each going on where the last stopped.)
    case list(ordered: Bool, items: [[ProseInline]], start: Int = 1)
    case code(language: String?, text: String)
    /// A table the model typed (TypedTable.swift): its own text, not a result of DuckDB's.
    case table(ProseTable)
}

/// A typed table for drawing: its cells as prose, and which columns hold numbers (they are set right).
public struct ProseTable: Equatable, Sendable {
    public var header: [[ProseInline]]?
    public var rows: [[[ProseInline]]]
    public var isNumeric: [Bool]
    /// As it was typed, for copying.
    public var typed: TypedTable

    public init(_ typed: TypedTable, citations: [String] = []) {
        let count = typed.columnCount
        func cells(_ row: [String]) -> [[ProseInline]] { (0..<count).map { $0 < row.count ? AnswerText.inlines(row[$0], citations: citations) : [] } }
        self.typed = typed
        header = typed.header.map(cells)
        rows = typed.rows.map(cells)
        isNumeric = (0..<count).map { column in TypedTables.isNumeric(typed.rows.map { $0.count > column ? $0[column] : "" }) }
    }
}

public enum AnswerText {
    public enum Piece: Equatable, Sendable {
        case prose(String)
        case result(id: String, style: AnswerMarkup.ResultStyle)
    }

    /// The answer as prose and results, in order. While the answer is still arriving
    /// (`streaming`), a marker that has begun and not ended is held back, so that half a
    /// marker is never on screen.
    /// `isWhole`: false for an answer that stopped before its end (cancelled, failed); a marker it stopped in is
    /// not shown then either.
    public static func pieces(of raw: String, streaming: Bool = false, isWhole: Bool = true) -> [Piece] {
        var pieces: [Piece] = []
        var prose = ""
        // (A table that is still arriving is held back until it has a row; then it grows by whole rows.)
        var rest = Substring(streaming ? TypedTables.withoutUnfinishedTable(raw) : raw)
        func flush() {
            let text = prose.trimmingCharacters(in: .newlines)
            if !text.trimmingCharacters(in: .whitespaces).isEmpty { pieces.append(.prose(text)) }
            prose = ""
        }
        while let open = rest.range(of: "{{") {
            prose += rest[..<open.lowerBound]
            guard let close = rest.range(of: "}}", range: open.upperBound..<rest.endIndex) else {
                // Not ended: shown as it is once the answer is complete, held back until then.
                rest = streaming || !isWhole ? "" : rest[open.lowerBound...]
                prose += rest
                rest = ""
                break
            }
            let inner = rest[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespaces)
            rest = rest[close.upperBound...]
            if inner.hasPrefix("result:") {
                let parts = inner.dropFirst(7).split(separator: "|", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                guard let id = parts.first, !id.isEmpty else { continue }
                flush()
                pieces.append(.result(id: id, style: parts.count > 1 ? AnswerMarkup.ResultStyle(rawValue: parts[1]) ?? .table : .table))
            } else {
                // (References to the documentation stay in the prose; `blocks` numbers them.)
                prose += "{{" + inner + "}}"
            }
        }
        prose += rest
        // A single brace at the very end may be the first half of a marker's opening.
        if streaming, prose.hasSuffix("{") { prose.removeLast() }
        flush()
        return pieces
    }

    /// The passages an answer refers to, in the order they first appear.
    public static func citedDocuments(in raw: String) -> [String] {
        var ids: [String] = []
        var rest = Substring(raw)
        while let open = rest.range(of: "{{doc:"), let close = rest.range(of: "}}", range: open.upperBound..<rest.endIndex) {
            let id = rest[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespaces)
            if !id.isEmpty, !ids.contains(id) { ids.append(id) }
            rest = rest[close.upperBound...]
        }
        return ids
    }

    /// The answer as the model should see it in a later prompt, and as it is copied: the
    /// markers for results stay (they name what was shown), nothing else changes.
    public static func plain(_ raw: String, citations: [String]) -> String {
        var text = raw
        for (index, id) in citations.enumerated() { text = text.replacingOccurrences(of: "{{doc:\(id)}}", with: "[\(index + 1)]") }
        return text
    }

    // MARK: prose

    /// A cell or a line without the marks of emphasis and code: "**Adelie**" is "Adelie".
    public static func plainText(_ text: String) -> String {
        inlines(text, citations: []).map { inline -> String in
            switch inline {
            case .text(let text), .code(let text), .bold(let text), .italic(let text), .link(let text, _): return text
            case .citation: return ""
            }
        }.joined().trimmingCharacters(in: .whitespaces)
    }

    static func inlines(_ text: String, citations: [String]) -> [ProseInline] {
        var out: [ProseInline] = []
        var plain = ""
        func flush() { if !plain.isEmpty { out.append(.text(plain)); plain = "" } }
        var rest = Substring(text)
        while let first = rest.first {
            if first == "`", let end = rest.dropFirst().firstIndex(of: "`") {
                flush()
                out.append(.code(String(rest[rest.index(after: rest.startIndex)..<end])))
                rest = rest[rest.index(after: end)...]
            } else if rest.hasPrefix("**"), let end = rest.dropFirst(2).range(of: "**") {
                flush()
                let inner = String(rest[rest.index(rest.startIndex, offsetBy: 2)..<end.lowerBound])
                if inner.contains("`") || inner.contains("{{doc:") {
                    // Code and a source inside it are what they are; the words around them are bold.
                    for part in inlines(inner, citations: citations) {
                        if case .text(let words) = part { out.append(.bold(words)) } else { out.append(part) }
                    }
                } else {
                    out.append(.bold(inner))
                }
                rest = rest[end.upperBound...]
            } else if rest.hasPrefix("{{doc:"), let end = rest.range(of: "}}") {
                let id = rest[rest.index(rest.startIndex, offsetBy: 6)..<end.lowerBound].trimmingCharacters(in: .whitespaces)
                // (A space before the marker is the model's; the number stands against the word.)
                if plain.hasSuffix(" ") { plain.removeLast() }
                flush()
                if let index = citations.firstIndex(of: id) { out.append(.citation(id: id, number: index + 1)) }
                rest = rest[end.upperBound...]
            } else {
                plain.append(first)
                rest = rest.dropFirst()
            }
        }
        flush()
        return out
    }

    /// The structure of a stretch of prose. Unknown Markdown is left as text.
    public static func blocks(of prose: String, citations: [String] = []) -> [ProseBlock] {
        var blocks: [ProseBlock] = []
        var paragraph: [String] = []
        var items: [[ProseInline]] = [], ordered = false, start = 1
        func endParagraph() {
            if !paragraph.isEmpty { blocks.append(.paragraph(inlines(paragraph.joined(separator: " "), citations: citations))); paragraph = [] }
        }
        func endList() {
            if !items.isEmpty { blocks.append(.list(ordered: ordered, items: items, start: ordered ? start : 1)); items = [] }
        }
        func orderedItem(_ line: Substring) -> Substring? {
            let digits = line.prefix { $0.isNumber }
            guard !digits.isEmpty, digits.count <= 3, line.dropFirst(digits.count).hasPrefix(". ") else { return nil }
            return line.dropFirst(digits.count + 2)
        }
        let lines = TypedTables.lines(of: prose).map { Substring($0) }
        // The tables typed into it: each a block of its own, where it stands. (One that only says "..." is nothing.)
        let tables = prose.contains("|") ? Dictionary(TypedTables.find(in: lines.map(String.init)).map { ($0.lines.lowerBound, $0) }, uniquingKeysWith: { first, _ in first }) : [:]
        var index = 0
        while index < lines.count {
            if let found = tables[index] {
                endParagraph(); endList()
                if found.table.header != nil || !found.table.dataRows.isEmpty {
                    blocks.append(.table(ProseTable(found.table.header == nil ? TypedTable(header: nil, rows: found.table.dataRows) : found.table, citations: citations)))
                }
                index = found.lines.upperBound
                continue
            }
            let raw = lines[index]
            let line = raw.drop { $0 == " " || $0 == "\t" }
            index += 1
            if let code = TypedTables.oneLineCode(line) {
                // Begun and ended on one line: the code is on it, and what follows is prose again.
                endParagraph(); endList()
                blocks.append(.code(language: code.language, text: code.text))
            } else if line.hasPrefix("```") {
                endParagraph(); endList()
                let language = line.dropFirst(3).trimmingCharacters(in: .whitespaces)
                var code: [Substring] = []
                while index < lines.count, !TypedTables.isFence(lines[index]) { code.append(lines[index]); index += 1 }
                index += 1          // the closing fence (or the end, while it is still arriving)
                blocks.append(.code(language: language.isEmpty ? nil : language, text: code.joined(separator: "\n")))
            } else if line.isEmpty {
                endParagraph(); endList()
            } else if line.hasPrefix("#"), case let level = line.prefix(while: { $0 == "#" }).count, level <= 6,
                      line.count == level || line.dropFirst(level).first == " " {
                // (Number signs and a space: "#1 customer" is a sentence.)
                endParagraph(); endList()
                blocks.append(.heading(level: min(level, 3), inlines(line.dropFirst(level).trimmingCharacters(in: .whitespaces), citations: citations)))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ") {
                endParagraph()
                if !items.isEmpty, ordered { endList() }
                ordered = false
                items.append(inlines(String(line.dropFirst(2)), citations: citations))
            } else if let item = orderedItem(line) {
                endParagraph()
                if !items.isEmpty, !ordered { endList() }
                ordered = true
                if items.isEmpty { start = Int(line.prefix { $0.isNumber }) ?? 1 }
                items.append(inlines(String(item), citations: citations))
            } else if !items.isEmpty, raw.hasPrefix("  ") {
                // A list item that goes on on the next line.
                items[items.count - 1] += inlines(" " + line, citations: citations)
            } else {
                endList()
                paragraph.append(String(line))
            }
        }
        endParagraph(); endList()
        return blocks
    }
}
