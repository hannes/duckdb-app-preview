// How far DuckDB's grammar is asked. `sql_tokenize` and `sql_auto_complete` (the autocomplete extension's matcher)
// try what is in a call's parentheses or in a list's brackets more than one way, and what is nested in that again
// for each of those: the time doubles with every level, and with an arrow of a lambda once more. Eighteen calls in
// one another take seconds, thirty take longer than anybody waits, and an interrupt does not end them. A text that
// goes deeper than `deepest` is therefore not given to them: whoever asks is told nothing, as by an engine that
// cannot say, and falls back on the tokens. Statements as people write them stay far below it.
import Foundation

public enum GrammarReach {
    /// The deepest text that is asked about: a tenth of a second at the most.
    public static let deepest = 12

    public static func isWithin(_ text: String) -> Bool { depth(of: text, stoppingAbove: deepest) <= deepest }

    /// How deep the parentheses and brackets of `text` go, an arrow counting as one level more where it stands
    /// (once in each place). What is in quotes and in comments does not count; text that is not finished counts as
    /// far as it goes. `stoppingAbove`: no need to look further once it is deeper than this.
    public static func depth(of text: String, stoppingAbove limit: Int = .max) -> Int {
        let bytes = Array(text.utf8)
        var deepest = 0
        /// For each open parenthesis or bracket: whether an arrow was seen in it. The first is the text itself.
        var arrows = [false]
        var arrowCount = 0
        var index = 0
        func note() { deepest = max(deepest, arrows.count - 1 + arrowCount) }
        while index < bytes.count, deepest <= limit {
            let byte = bytes[index]
            switch byte {
            case UInt8(ascii: "'"), UInt8(ascii: "\""):
                // To the quote that closes it (a doubled one is inside).
                index += 1
                while index < bytes.count {
                    if bytes[index] == byte {
                        if index + 1 < bytes.count, bytes[index + 1] == byte { index += 1 } else { break }
                    }
                    index += 1
                }
            case UInt8(ascii: "$"):
                // A dollar quote: $tag$ ... $tag$.
                var end = index + 1
                while end < bytes.count, bytes[end] != UInt8(ascii: "$"), bytes[end] == UInt8(ascii: "_") || bytes[end] >= 0x80
                        || (bytes[end] >= UInt8(ascii: "a") && bytes[end] <= UInt8(ascii: "z")) || (bytes[end] >= UInt8(ascii: "A") && bytes[end] <= UInt8(ascii: "Z")) { end += 1 }
                if end < bytes.count, bytes[end] == UInt8(ascii: "$") {
                    let tag = Array(bytes[index...end])
                    var look = end + 1
                    var closed: Int?
                    while look + tag.count <= bytes.count {
                        if bytes[look] == UInt8(ascii: "$"), Array(bytes[look..<(look + tag.count)]) == tag { closed = look + tag.count - 1; break }
                        look += 1
                    }
                    index = closed ?? bytes.count
                }
            case UInt8(ascii: "-"):
                if index + 1 < bytes.count, bytes[index + 1] == UInt8(ascii: "-") {
                    while index < bytes.count, bytes[index] != UInt8(ascii: "\n") { index += 1 }
                } else if index + 1 < bytes.count, bytes[index + 1] == UInt8(ascii: ">") {
                    if !arrows[arrows.count - 1] { arrows[arrows.count - 1] = true; arrowCount += 1; note() }
                    index += 1
                }
            case UInt8(ascii: "/"):
                if index + 1 < bytes.count, bytes[index + 1] == UInt8(ascii: "*") {
                    index += 2
                    while index + 1 < bytes.count, !(bytes[index] == UInt8(ascii: "*") && bytes[index + 1] == UInt8(ascii: "/")) { index += 1 }
                    index += 1
                }
            case UInt8(ascii: "("), UInt8(ascii: "["):
                arrows.append(false)
                note()
            case UInt8(ascii: ")"), UInt8(ascii: "]"):
                if arrows.count > 1, arrows.removeLast() { arrowCount -= 1 }
            default: break
            }
            index += 1
        }
        return deepest
    }
}
