// When the window shows what a program has printed.
//
// The terminal emulation (SwiftTerm 1.11.2) marks what changed for drawing a sixtieth of a
// second after data has arrived: a fixed delay, meant to collect a screenful that arrives in
// pieces, so that it is drawn once and whole. For a large result that is right. At a key
// press it was nearly all of the time until the character was on the screen: measured, 18 of
// 20 ms from the key to the drawing.
//
// So the window does not wait for that when output follows a pause (DuckDB's answer to a
// key, the first lines of a result): it shows what has arrived a moment later, `delay`,
// which is long enough for the rest of a line editor's redraw to come in (pieces of one
// write arrive within a fraction of a millisecond of each other) and far too short to notice.
// Output that keeps coming is left to the emulation's sixty updates a second alone: drawing
// more often than that would only slow a large result down.
import Foundation

public struct DisplayPacing: Sendable {
    /// Output that arrives after at least this long without any is shown early. (The
    /// emulation's own update of the output before it has happened by then.)
    public static let pause: UInt64 = 17_000_000
    /// How long after such output the window is told to draw, in nanoseconds.
    public static let delay: UInt64 = 2_000_000

    private var lastOutput: UInt64?
    private var pending = false

    public init() {}

    /// Output has arrived at `time` (nanoseconds, of a clock that does not go back). True
    /// when the window should be shown `delay` from now, without waiting for the emulation;
    /// the caller then calls `shown()` when it has done that.
    public mutating func outputArrived(at time: UInt64) -> Bool {
        defer { lastOutput = time }
        if pending { return false }
        if let lastOutput, time >= lastOutput, time - lastOutput <= Self.pause { return false }
        pending = true
        return true
    }

    public mutating func shown() {
        pending = false
    }
}
