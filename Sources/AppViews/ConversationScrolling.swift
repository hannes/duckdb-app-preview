// A conversation on screen: which of its turns' views can stay where they are when the turns change, and
// whether the view goes on following the end of an answer that arrives.
import Foundation

public enum AskTurnOrder {
    /// How many of the views that stand, counted from the first, stand for the same turns in the same places
    /// now: those stay, the rest is taken away and what follows them now is put after them.
    public static func kept<ID: Equatable>(shown: [ID], now: [ID]) -> Int {
        var count = 0
        while count < shown.count, count < now.count, shown[count] == now[count] { count += 1 }
        return count
    }
}

/// An answer that arrives is followed to its end, until the person scrolls away from the end to read
/// something further up: from then on the conversation stays where they put it, and is followed again once
/// they are back at the end.
public struct EndFollowing {
    /// How close to the end counts as the end, in points.
    public static let slack = 24.0
    public private(set) var follows = true
    private var lastOffset: Double?

    public init() {}

    /// The view was scrolled to `offset`, of at most `furthest`; `byItself`: by the conversation following its
    /// end, not by the person. Only a change of the place counts (a window that changes its size, or an
    /// answer that grows, moves the end and not the place).
    public mutating func scrolled(to offset: Double, furthest: Double, byItself: Bool) {
        defer { lastOffset = offset }
        guard !byItself, offset != lastOffset else { return }
        follows = furthest - offset <= Self.slack
    }

    /// A question was asked, or the conversation is another one: the end is what shows.
    public mutating func followAgain() { follows = true }
}
