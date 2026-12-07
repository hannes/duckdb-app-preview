// The text of a cell as the grid draws and measures it. Everything here costs what is shown,
// never what the value holds: a cell of 50 MB of text is cut to a few hundred characters
// before anything counts, measures or draws it (QA-21: `String.count` walks the whole value,
// and the grid asked for it on every draw).
import Foundation

public enum CellText {
    /// The most characters of a value a cell draws. No column is wide enough for more.
    public static let cellLimit = 300

    /// The start of a text, at most `limit` characters, found without walking the rest.
    /// (A character may consist of any number of code points, so the walk is bounded in code
    /// points as well: text made of one endless character is cut inside it.)
    public static func head(_ text: String, limit: Int) -> (text: Substring, isWhole: Bool) {
        let scalars = text.unicodeScalars
        let scalarLimit = max(1, limit) * 8
        let scalarEnd = scalars.index(scalars.startIndex, offsetBy: scalarLimit, limitedBy: scalars.endIndex) ?? scalars.endIndex
        let bounded = text[..<scalarEnd]
        let end = bounded.index(bounded.startIndex, offsetBy: max(0, limit), limitedBy: bounded.endIndex) ?? bounded.endIndex
        return (bounded[..<end], end == text.endIndex)
    }

    /// What fits a cell: the start of the text on one line, with "…" when there is more.
    /// `truncated` says that the text was already cut where it came from (the engine sends the
    /// text of a page cut at a bound); such a text ends in "…" whether or not it carries one.
    public static func oneLine(_ text: String, limit: Int = cellLimit, truncated: Bool = false) -> String {
        let (head, isWhole) = head(text, limit: limit)
        var cut = String(head)
        if (!isWhole || truncated), !cut.hasSuffix("…") { cut += "…" }
        guard cut.contains(where: \.isNewline) else { return cut }
        return String(cut.map { $0.isNewline ? "⏎" : $0 })
    }

    /// The number of characters, counted no further than `limit` (for fitting a column's width).
    public static func length(_ text: String, upTo limit: Int) -> Int {
        head(text, limit: limit).text.count
    }
}
