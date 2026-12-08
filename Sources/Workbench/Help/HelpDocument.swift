// A help topic as it is shown: its file cut into the blocks an answer in Ask is made of.
//
// The files are written in the Markdown that answers show, and their structure is read by
// the same code (`AnswerText.blocks`: paragraphs, headings, lists, code, tables). A file is
// that Markdown plus what only the help has:
//
//     # Title                          the first line: the topic's name
//     ## A heading {#anchor}           a place a link or a "?" button can open
//     [words](help:topic#anchor)       a link to another place in the help
//     [words](https://…)               a link that the browser opens
//     *words*                          italic
//     {{menu:File > Open…}}            a menu command, written with its key when it has one
//     {{key:File > Open…}}             only the key of a menu command
//     {{ui:Run This}}                  the title of a button or another control, as in the app
//     {{says:No model is ready.}}      a sentence the app says, word for word
//     {{setting:Data > Results:}}      a line of the Settings window, by its pane
//     {{name}}                         a figure the app has as a constant (`HelpValues.values`)
//     {{shortcuts}}                    the keys of the menu bar, as tables
//
// What stands in braces is checked: a command that is not in the menu bar, a key that a
// command does not have, a figure nobody gives is a problem of the document, and a test
// wants none. So the help cannot name a command or a number that the app does not have.
import Foundation

/// The commands of the menu bar, as the help needs them: where each is, and its key.
public struct HelpMenu: Equatable, Sendable {
    public struct Item: Equatable, Sendable {
        /// "File", "Open…"; a submenu's name between them.
        public var path: [String]
        /// "⌘O"; `nil` without a key.
        public var keys: String?
        public init(path: [String], keys: String? = nil) {
            self.path = path
            self.keys = keys
        }
        public var written: String { path.joined(separator: " > ") }
    }

    public var items: [Item]
    public init(items: [Item] = []) { self.items = items }

    /// The command written "File > Open…".
    public func item(_ written: String) -> Item? {
        let path = written.components(separatedBy: " > ").map { $0.trimmingCharacters(in: .whitespaces) }
        return items.first { $0.path == path }
    }

    /// Every command with a key, menu by menu in the menu bar's order: a heading and a table each.
    public func markdown() -> String {
        var menus: [String] = []
        for item in items where item.keys != nil { if let menu = item.path.first, !menus.contains(menu) { menus.append(menu) } }
        return menus.map { menu in
            let rows = items.filter { $0.path.first == menu && $0.keys != nil }
                .map { "| \($0.path.dropFirst().joined(separator: " > ")) | \($0.keys ?? "") |" }
            return (["## The \(menu) menu", "", "| Command | Keys |", "|---|---|"] + rows).joined(separator: "\n")
        }.joined(separator: "\n\n")
    }
}

/// What fills the braces of a help file: the menu bar, and the figures by name.
public struct HelpValues: Equatable, Sendable {
    public var menu: HelpMenu
    public var values: [String: String]
    public init(menu: HelpMenu = HelpMenu(), values: [String: String] = [:]) {
        self.menu = menu
        self.values = values
    }
}

/// Something of the app that a help file names in braces, for the tests that hold it against the app.
public enum HelpMention: Hashable, Sendable {
    case menu(String)
    case key(String)
    case ui(String)
    case setting(pane: String, name: String)
    case value(String)
}

public struct HelpDocument: Equatable, Sendable {
    public struct Piece: Equatable, Sendable {
        public var block: ProseBlock
        /// On a heading that a link can open.
        public var anchor: String?
        public init(block: ProseBlock, anchor: String? = nil) {
            self.block = block
            self.anchor = anchor
        }
    }

    /// A heading and what stands under it, for searching. The first is the topic's beginning, before any heading.
    public struct Section: Equatable, Sendable {
        /// The piece it begins with.
        public var piece: Int
        public var heading: String?
        public var text: String
    }

    public var title = ""
    public var pieces: [Piece] = []
    /// Anchor -> the piece (a heading) it opens at.
    public var anchors: [String: Int] = [:]
    /// What is wrong with the file, in words; a test wants none.
    public var problems: [String] = []
    /// What of the app the file names in braces.
    public var mentions: [HelpMention] = []
    /// Where its links lead, as written.
    public var links: [String] = []

    public init() {}

    // MARK: reading a file

    public static func parse(_ file: String, values: HelpValues = HelpValues()) -> HelpDocument {
        var document = HelpDocument()
        let text = document.filled(file, values)
        var kept: [String] = []
        /// The anchor of each heading outside code, in order (nil: none).
        var headingAnchors: [String?] = []
        var inFence = false
        var first = true
        for raw in text.components(separatedBy: "\n") {
            var line = raw
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            if trimmed.hasPrefix("```") { inFence.toggle(); kept.append(line); first = false; continue }
            if inFence { kept.append(line); continue }
            if first, !trimmed.isEmpty {
                first = false
                if line.hasPrefix("# ") {
                    // The title is the page's own line, not part of its text.
                    document.title = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                    continue
                }
            }
            if trimmed.hasPrefix("#") {
                var anchor: String?
                if line.hasSuffix("}"), let open = line.range(of: " {#", options: .backwards) {
                    let name = String(line[open.upperBound...].dropLast())
                    if !HelpLink.isAnchor(name) {
                        document.problems.append("\"\(name)\" is not an anchor (lower-case letters, digits, hyphens)")
                    } else if headingAnchors.contains(name) {
                        document.problems.append("the anchor \(name) is there twice")
                    } else {
                        anchor = name
                    }
                    line = String(line[..<open.lowerBound])
                }
                headingAnchors.append(anchor)
            } else {
                if trimmed.hasPrefix(">") { document.problems.append("a quotation, which the help does not draw: \(trimmed.prefix(40))") }
                if trimmed.hasPrefix("![") { document.problems.append("a picture, which the help does not draw: \(trimmed.prefix(40))") }
                if trimmed.hasPrefix("---") || trimmed.hasPrefix("***") { document.problems.append("a rule, which the help does not draw") }
                if raw.hasPrefix("  "), trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") { document.problems.append("a list inside a list, which the help does not draw: \(trimmed.prefix(40))") }
            }
            kept.append(line)
        }
        if inFence { document.problems.append("a code block that is not closed") }
        if document.title.isEmpty { document.problems.append("no title: the first line must be \"# Title\"") }

        var heading = 0
        for block in AnswerText.blocks(of: kept.joined(separator: "\n")) {
            var piece = Piece(block: document.withLinksAndItalics(block))
            if case .heading = block {
                if heading < headingAnchors.count, let anchor = headingAnchors[heading] {
                    piece.anchor = anchor
                    document.anchors[anchor] = document.pieces.count
                }
                heading += 1
            }
            document.pieces.append(piece)
        }
        document.check()
        return document
    }

    /// The file with its braces filled.
    private mutating func filled(_ file: String, _ values: HelpValues) -> String {
        var out = ""
        var rest = Substring(file)
        while let open = rest.range(of: "{{") {
            out += rest[..<open.lowerBound]
            guard let close = rest[open.upperBound...].range(of: "}}") else {
                problems.append("\"{{\" without \"}}\"")
                out += rest[open.lowerBound...]
                rest = ""
                break
            }
            out += value(String(rest[open.upperBound..<close.lowerBound]), values)
            rest = rest[close.upperBound...]
        }
        return out + rest
    }

    private mutating func value(_ name: String, _ values: HelpValues) -> String {
        func rest(_ prefix: String) -> String? { name.hasPrefix(prefix) ? String(name.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces) : nil }
        if let path = rest("menu:") {
            mentions.append(.menu(path))
            guard let item = values.menu.item(path) else { problems.append("the menu bar has no \(path)"); return path }
            return item.written + (item.keys.map { " (\($0))" } ?? "")
        }
        if let path = rest("key:") {
            mentions.append(.key(path))
            guard let keys = values.menu.item(path)?.keys else { problems.append("\(path) has no key"); return path }
            return keys
        }
        if let title = rest("ui:") {
            mentions.append(.ui(title))
            return "**\(title)**"
        }
        if let words = rest("says:") {
            // A sentence the app says, word for word.
            mentions.append(.ui(words))
            return "“\(words)”"
        }
        if let written = rest("setting:") {
            let parts = written.components(separatedBy: " > ")
            guard parts.count == 2 else { problems.append("a setting is written {{setting:Pane > Name}}, not \(written)"); return written }
            mentions.append(.setting(pane: parts[0], name: parts[1]))
            // (A line of the window ends with a colon; a sentence names it without.)
            return "**\(parts[1].hasSuffix(":") ? String(parts[1].dropLast()) : parts[1])**"
        }
        if name == "shortcuts" {
            if values.menu.items.isEmpty { problems.append("there is no menu bar to list the keys of") }
            return values.menu.markdown()
        }
        mentions.append(.value(name))
        guard let value = values.values[name] else { problems.append("nothing fills {{\(name)}}"); return "{{\(name)}}" }
        return value
    }

    // MARK: links and italics

    private mutating func withLinksAndItalics(_ block: ProseBlock) -> ProseBlock {
        switch block {
        case .paragraph(let inlines): return .paragraph(expanded(inlines))
        case .heading(let level, let inlines): return .heading(level: level, expanded(inlines))
        case .list(let ordered, let items, let start): return .list(ordered: ordered, items: items.map { expanded($0) }, start: start)
        case .code: return block
        case .table(var table):
            table.header = table.header.map { $0.map { expanded($0) } }
            table.rows = table.rows.map { $0.map { expanded($0) } }
            return .table(table)
        }
    }

    private mutating func expanded(_ inlines: [ProseInline]) -> [ProseInline] {
        inlines.flatMap { inline -> [ProseInline] in
            guard case .text(let text) = inline else { return [inline] }
            return Self.linksAndItalics(in: text).map { found in
                if case .link(_, let destination) = found { links.append(destination) }
                return found
            }
        }
    }

    /// `[words](destination)` and `*words*` in plain text; everything else stays text.
    /// The parenthesis that ends a link's destination: the first one that closes none opened inside it.
    private static func closing(_ text: Substring) -> Substring.Index? {
        var depth = 0
        for index in text.indices {
            if text[index] == "(" { depth += 1 } else if text[index] == ")" { if depth == 0 { return index }; depth -= 1 }
        }
        return nil
    }

    static func linksAndItalics(in text: String) -> [ProseInline] {
        var out: [ProseInline] = []
        var plain = ""
        func flush() { if !plain.isEmpty { out.append(.text(plain)); plain = "" } }
        var rest = Substring(text)
        while let first = rest.first {
            if first == "[", let middle = rest.range(of: "]("), !rest[..<middle.lowerBound].dropFirst().contains("["),
               let end = closing(rest[middle.upperBound...]) ?? rest[middle.upperBound...].firstIndex(of: ")") {
                flush()
                out.append(.link(String(rest[rest.index(after: rest.startIndex)..<middle.lowerBound]), to: String(rest[middle.upperBound..<end])))
                rest = rest[rest.index(after: end)...]
            } else if first == "*", let next = rest.dropFirst().first, next != " ", next != "*",
                      let end = rest.dropFirst().firstIndex(of: "*"), rest[rest.index(before: end)] != " " {
                flush()
                out.append(.italic(String(rest[rest.index(after: rest.startIndex)..<end])))
                rest = rest[rest.index(after: end)...]
            } else {
                plain.append(first)
                rest = rest.dropFirst()
            }
        }
        flush()
        return out
    }

    // MARK: what a page must not show

    /// Marks that were not understood would stand on the page as they were typed.
    private mutating func check() {
        func look(_ inlines: [ProseInline], in what: String) {
            for inline in inlines {
                switch inline {
                case .text(let text), .bold(let text), .italic(let text):
                    for mark in ["**", "](", "{{", "}}", "`"] where text.contains(mark) {
                        problems.append("\"\(mark)\" is left standing in \(what): \(text.prefix(60))")
                    }
                case .link(let text, let destination):
                    if text.isEmpty { problems.append("a link without words to \(destination)") }
                    if destination.hasPrefix(HelpLink.scheme) {
                        if HelpLink(destination) == nil { problems.append("\(destination) is not a place in the help") }
                    } else if !destination.hasPrefix("https://") {
                        problems.append("a link leads to \(destination): only help: and https:// are followed")
                    }
                case .code, .citation: break
                }
            }
        }
        for piece in pieces {
            switch piece.block {
            case .paragraph(let inlines): look(inlines, in: "a paragraph")
            case .heading(_, let inlines):
                look(inlines, in: "a heading")
                if inlines.contains(where: { if case .link = $0 { return true } else { return false } }) { problems.append("a link in a heading") }
            case .list(_, let items, _): items.forEach { look($0, in: "a list") }
            case .code: break
            case .table(let table):
                for cell in (table.header ?? []) + table.rows.flatMap({ $0 }) {
                    look(cell, in: "a table")
                    // (A cell is a label, and a label's links are not followed.)
                    if cell.contains(where: { if case .link = $0 { return true } else { return false } }) { problems.append("a link in a table") }
                }
            }
        }
    }

    // MARK: as plain text

    public static func plain(_ inlines: [ProseInline]) -> String {
        inlines.map { inline -> String in
            switch inline {
            case .text(let text), .code(let text), .bold(let text), .italic(let text), .link(let text, _): return text
            case .citation: return ""
            }
        }.joined()
    }

    public static func plain(_ block: ProseBlock) -> String {
        switch block {
        case .paragraph(let inlines), .heading(_, let inlines): return plain(inlines)
        case .list(_, let items, _): return items.map(plain).joined(separator: "\n")
        case .code(_, let text): return text
        case .table(let table): return ((table.header.map { [$0] } ?? []) + table.rows).map { $0.map(plain).joined(separator: "  ") }.joined(separator: "\n")
        }
    }

    /// The whole page as plain text.
    public var plainText: String { pieces.map { Self.plain($0.block) }.joined(separator: "\n") }

    /// The page by its headings.
    public var sections: [Section] {
        var out = [Section(piece: 0, heading: nil, text: "")]
        for (index, piece) in pieces.enumerated() {
            if case .heading(_, let inlines) = piece.block {
                out.append(Section(piece: index, heading: Self.plain(inlines), text: ""))
            } else {
                out[out.count - 1].text += (out[out.count - 1].text.isEmpty ? "" : "\n") + Self.plain(piece.block)
            }
        }
        return out.filter { $0.heading != nil || !$0.text.isEmpty }
    }
}

/// Searching the help: which parts of which topics have every word that was typed.
public enum HelpSearch {
    public struct Hit: Equatable, Sendable {
        public var topic: HelpTopic
        /// The piece to open at (the heading of the part, or the page's beginning).
        public var piece: Int
        /// The heading of the part; `nil` for the topic's beginning.
        public var heading: String?
        /// The words around the first place.
        public var snippet: String
        public var score: Int
    }

    /// Typographic quotation marks as the ones on a keyboard: one character for one, so that a place in the result
    /// is the same place in the text.
    static func plainQuotes(_ text: String) -> String {
        var out = text
        for (mark, plain) in [("\u{2019}", "'"), ("\u{2018}", "'"), ("\u{201C}", "\""), ("\u{201D}", "\"")] { out = out.replacingOccurrences(of: mark, with: plain) }
        return out
    }

    /// Lower case, without accents, with the quotation marks and the three dots a keyboard has: what is typed finds what the pages write.
    public static func fold(_ text: String) -> String {
        plainQuotes(text).replacingOccurrences(of: "…", with: "...").folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    public static func words(_ query: String) -> [String] {
        fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// Where the words are in a text (UTF-16 ranges, in order, not overlapping).
    public static func ranges(of words: [String], in text: String) -> [NSRange] {
        let whole = plainQuotes(text) as NSString
        var out: [NSRange] = []
        // (Three dots that were typed are one character on the page.)
        for word in words.flatMap({ $0.contains("...") ? [$0, $0.replacingOccurrences(of: "...", with: "…")] : [$0] }) where !word.isEmpty {
            var from = 0
            while from < whole.length {
                let found = whole.range(of: word, options: [.caseInsensitive, .diacriticInsensitive], range: NSRange(location: from, length: whole.length - from))
                guard found.location != NSNotFound, found.length > 0 else { break }
                out.append(found)
                from = NSMaxRange(found)
            }
        }
        out.sort { $0.location < $1.location }
        var merged: [NSRange] = []
        for range in out where merged.last.map({ NSMaxRange($0) <= range.location }) ?? true { merged.append(range) }
        return merged
    }

    /// The parts that have every word, best first: a topic whose name has the words, then a
    /// part whose heading has them, then the parts of a topic whose name has one of them,
    /// then those that have the words as typed, one after the other, then by how often the
    /// words occur; among equals the order of the list. A topic that has the words only
    /// across several parts is found as a whole.
    public static func hits(for query: String, in documents: [HelpTopic: HelpDocument]) -> [Hit] {
        let words = words(query)
        guard !words.isEmpty else { return [] }
        func has(_ text: String) -> Bool { let folded = fold(text); return words.allSatisfy { folded.contains($0) } }
        let phrase = words.joined(separator: " ")
        var hits: [Hit] = []
        for topic in HelpTopic.allCases {
            guard let document = documents[topic] else { continue }
            var found = false
            let inTitle = has(topic.title)
            let title = fold(topic.title)
            let near = words.contains { $0.count > 2 && title.contains($0) } ? 300 : 0
            for section in document.sections {
                let inHeading = section.heading.map(has) ?? false
                let all = (section.heading ?? "") + "\n" + section.text
                guard has(all) || (section.heading == nil && inTitle) else { continue }
                found = true
                let count = min(99, ranges(of: words, in: all).count)
                let typed = words.count > 1 ? 100 * min(3, ranges(of: [phrase], in: all).count) : 0
                hits.append(Hit(topic: topic, piece: section.piece, heading: section.heading, snippet: snippet(of: section.text, around: words),
                                score: count + typed + near + (inHeading ? 500 : 0) + (section.heading == nil && inTitle ? 1000 : 0)))
            }
            if !found, inTitle || has(topic.title + "\n" + document.plainText) {
                hits.append(Hit(topic: topic, piece: 0, heading: nil, snippet: snippet(of: document.plainText, around: words), score: inTitle ? 1000 : 1))
            }
        }
        // (A stable order: the list's, and a page's own, among equals.)
        return hits.enumerated().sorted { $0.element.score != $1.element.score ? $0.element.score > $1.element.score : $0.offset < $1.offset }.map(\.element)
    }

    /// The line of `text` in which a word first stands, cut to about a hundred characters around it.
    static func snippet(of text: String, around words: [String]) -> String {
        let lines = text.components(separatedBy: "\n")
        let line = lines.first { line in let folded = fold(line); return words.contains { folded.contains($0) } } ?? lines.first ?? ""
        let whole = line as NSString
        guard whole.length > 110 else { return line }
        let at = ranges(of: words, in: line).first?.location ?? 0
        var from = max(0, at - 40)
        // (From the beginning of a word.)
        if from > 0, let space = line.dropFirst(from).firstIndex(of: " ") { from = min(at, line.distance(from: line.startIndex, to: space) + 1) }
        let cut = String(line.dropFirst(from).prefix(110))
        return (from > 0 ? "…" : "") + cut + (from + cut.count < line.count ? "…" : "")
    }
}
