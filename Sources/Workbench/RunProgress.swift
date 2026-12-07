// The progress bar of a running statement, as a state machine over the engine's reports.
//
// DuckDB's percentage is an estimate: it never goes backwards, but for some plans it stays
// near zero for the whole run (measured: a join that never left 0.2%). A bar that stands still
// looks hung, so when the fraction is missing, or has not moved for `stallInterval`, the bar
// turns indeterminate and the elapsed time carries the message; it turns determinate again as
// soon as the fraction moves.
import DuckDBEngine
import Foundation

public struct RunProgressState: Equatable, Sendable {
    public enum Bar: Equatable, Sendable {
        case indeterminate
        /// 0...1
        case determinate(Double)
    }
    public var bar: Bar
    public var elapsed: TimeInterval
    public var rowsProcessed: UInt64
    public var totalRows: UInt64
    /// The bytes the result has added to the result store so far.
    public var resultBytes = 0

    /// A run that has only just begun: nothing is known of it yet.
    public static let starting = RunProgressState(bar: .indeterminate, elapsed: 0, rowsProcessed: 0, totalRows: 0)

    /// "42% · 3.2 s · 25.2M of 60M rows · result 1.2 GB so far", "3.2 s" when nothing else is known.
    public var label: String {
        var parts: [String] = []
        if case .determinate(let fraction) = bar { parts.append("\(Int((fraction * 100).rounded(.down)))%") }
        parts.append(Words.elapsed(elapsed))
        if totalRows > 0 {
            parts.append("\(Words.compact(Int(clamping: rowsProcessed))) of \(Words.compact(Int(clamping: totalRows))) rows")
        } else if rowsProcessed > 0 {
            parts.append("\(Words.compact(Int(clamping: rowsProcessed))) rows")
        }
        // (Small results are not worth a word: from a megabyte up.)
        if resultBytes >= 1 << 20 { parts.append("result \(Words.bytes(resultBytes)) so far") }
        return parts.joined(separator: " · ")
    }
}

/// Time is passed in (seconds on any clock that only goes forward), so that the two-second
/// rule can be tested without waiting.
public struct RunProgressTracker: Sendable {
    public static let stallInterval: TimeInterval = 2

    private let started: TimeInterval
    private var fraction: Double?
    /// When `fraction` last changed.
    private var moved: TimeInterval
    private var rowsProcessed: UInt64 = 0
    private var totalRows: UInt64 = 0
    private var resultBytes = 0
    /// The engine's own count of the seconds, and when it was given.
    private var reportedElapsed: TimeInterval = 0
    private var reportedAt: TimeInterval

    public init(startedAt now: TimeInterval) {
        started = now
        moved = now
        reportedAt = now
    }

    /// A report of the engine (about ten a second).
    public mutating func update(_ progress: QueryProgress, at now: TimeInterval) {
        let new = progress.fraction.map { min(max($0, 0), 1) }
        if let new, new > (fraction ?? -1) {
            fraction = new
            moved = now
        } else if new == nil {
            fraction = nil
        }
        rowsProcessed = progress.rowsProcessed
        totalRows = progress.totalRows
        resultBytes = max(resultBytes, progress.resultBytes)
        reportedElapsed = progress.elapsed
        reportedAt = now
    }

    /// What the bar shows at `now` (asked by a timer, also between reports).
    public func state(at now: TimeInterval) -> RunProgressState {
        let elapsed = max(now - started, reportedElapsed + (now - reportedAt))
        let bar: RunProgressState.Bar
        if let fraction, fraction > 0, now - moved < RunProgressTracker.stallInterval {
            bar = .determinate(fraction)
        } else {
            bar = .indeterminate
        }
        return RunProgressState(bar: bar, elapsed: elapsed, rowsProcessed: rowsProcessed, totalRows: totalRows, resultBytes: resultBytes)
    }
}
