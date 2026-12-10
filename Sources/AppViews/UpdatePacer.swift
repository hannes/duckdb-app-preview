// How often something that arrives in many small pieces is laid out anew: at once when nothing was laid out
// lately, else once the time since the last layout is up, and always the latest state. A layout that takes long
// is given longer, so that the main thread is free for most of the time whatever the size of what is laid out.
import Foundation

public struct UpdatePacer {
    /// The least time between two layouts, and the most (a layout that takes very long is still not put off for ever).
    public let least: TimeInterval
    public let most: TimeInterval
    /// The time between two layouts as a multiple of what the last one took.
    public let share: Double
    private var lastAt: TimeInterval?
    private var lastCost: TimeInterval = 0
    public private(set) var isWaiting = false

    public init(least: TimeInterval = 0.04, most: TimeInterval = 1, share: Double = 3) {
        self.least = least
        self.most = most
        self.share = share
    }

    public enum Answer: Equatable {
        /// Lay out now (and say with `done` when it began and how long it took).
        case now
        /// Lay out after this long; nothing was waiting yet, so the caller sets a timer.
        case after(TimeInterval)
        /// A timer is set already: nothing to do.
        case waiting
    }

    /// The time between layouts now.
    public var interval: TimeInterval { min(most, max(least, lastCost * share)) }

    /// A change at `now`. `urgent`: lay out at once whatever was before (the last piece, the end of a run).
    public mutating func change(at now: TimeInterval, urgent: Bool = false) -> Answer {
        if urgent { return .now }
        if isWaiting { return .waiting }
        guard let lastAt else { return .now }
        let due = lastAt + interval
        if now >= due { return .now }
        isWaiting = true
        return .after(due - now)
    }

    /// A layout was made: it began at `began` and took `cost`. Nothing waits after it.
    public mutating func done(began: TimeInterval, cost: TimeInterval) {
        lastAt = began + cost
        lastCost = cost
        isWaiting = false
    }
}
