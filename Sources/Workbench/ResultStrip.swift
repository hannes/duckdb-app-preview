// The strip of a tab's earlier results has room for some cards and not for others: which ones
// it shows, and what the list beside it says of every entry. Both are here, apart from the
// views, so that they can be tested without a window.
import Foundation

/// Which cards of the strip are drawn. A card is drawn whole or not at all.
public struct ResultStripFit: Equatable, Sendable {
    /// The entries whose cards are shown (indices, newest first), in the order they stand in.
    public var shown: [Int]
    /// How many entries have no card: the list is the way to them.
    public var hidden: Int
    /// The entry on screen is one of those without a card (the strip is too narrow for it).
    public var viewedIsHidden: Bool

    public init(shown: [Int], hidden: Int, viewedIsHidden: Bool) {
        self.shown = shown
        self.hidden = hidden
        self.viewedIsHidden = viewedIsHidden
    }
}

public enum ResultStrip {
    /// The cards that fit into `width`, which is what is left of the strip after its margins
    /// and the "Latest" card. Every card takes its width and `spacing` before it; the button
    /// that opens the list stands at the end and is as wide as `button` says for the number of
    /// entries without a card (it shows that number).
    ///
    /// The newest entries come first, as many as fit. The entry on screen always has a card
    /// while there is room for one: when it is older than the ones that fit, it takes the last
    /// place, after the newest ones.
    public static func fit(width: Double, cards: [Double], viewed: Int?, spacing: Double, button: (Int) -> Double) -> ResultStripFit {
        let viewed = viewed.flatMap { cards.indices.contains($0) ? $0 : nil }
        var count = cards.count
        while count > 0 {
            var shown = Array(0..<count)
            if let viewed, viewed >= count { shown[count - 1] = viewed }
            let needed = shown.reduce(0) { $0 + spacing + cards[$1] } + spacing + button(cards.count - count)
            if needed <= width { return ResultStripFit(shown: shown, hidden: cards.count - count, viewedIsHidden: false) }
            count -= 1
        }
        return ResultStripFit(shown: [], hidden: cards.count, viewedIsHidden: viewed != nil)
    }
}

/// One line of the list of a tab's earlier results.
public struct ResultListRow: Equatable, Sendable {
    /// As on the card: "SELECT orders".
    public var title: String
    /// "1M rows", "42 rows inserted", "error", "5K rows, expired".
    public var summary: String
    /// "14:02", "yesterday 14:02", "12 Nov 14:02".
    public var time: String
    public var isPinned: Bool
    /// The rows were given back to stay within the budget.
    public var isExpired: Bool
    /// The entry that is on screen.
    public var isViewed: Bool

    /// The line as the menu shows it.
    public var text: String { "\(title) — \(summary) · \(time)" }

    /// The line as it is read out: the marks of the menu in words.
    public var spoken: String {
        "\(title), \(summary), \(time)" + (isPinned ? ", pinned" : "") + (isViewed ? ", shown" : "")
    }
}

public extension ResultHistory {
    /// The list of all entries, newest first.
    func listRows(timeZone: TimeZone = .current) -> [ResultListRow] {
        let now = currentDate
        return entries.map { entry in
            ResultListRow(title: entry.title, summary: entry.summary, time: ResultHistory.dated(entry.date, now: now, timeZone: timeZone),
                          isPinned: entry.isPinned, isExpired: entry.isExpired, isViewed: entry === viewed)
        }
    }
}
