// How often an answer that arrives is laid out (Sources/AppViews/UpdatePacer.swift), on a clock of the test's.
import Foundation
import Testing
@testable import AppViews

@Suite struct UpdatePacerTests {
    /// Pieces every `gap` seconds for `duration`, each layout taking `cost`: the times at which it was laid out, and
    /// whether the last piece was laid out.
    private func run(gap: TimeInterval, duration: TimeInterval, cost: TimeInterval) -> (layouts: [TimeInterval], lastShown: Bool) {
        var pacer = UpdatePacer()
        var layouts: [TimeInterval] = []
        var timer: TimeInterval?
        var shown = -1, arrived = -1
        var now: TimeInterval = 0
        func layOut(_ pacer: inout UpdatePacer) { layouts.append(now); shown = arrived; pacer.done(began: now, cost: cost); now += cost }
        var piece = 0
        while Double(piece) * gap < duration {
            let at = Double(piece) * gap
            // A timer that is due before the piece arrives fires first.
            if let due = timer, due <= max(at, now) { now = max(now, due); timer = nil; layOut(&pacer) }
            now = max(now, at)
            arrived = piece
            switch pacer.change(at: now) {
            case .now: layOut(&pacer)
            case .after(let delay): timer = now + delay
            case .waiting: #expect(timer != nil)
            }
            piece += 1
        }
        if let due = timer { now = max(now, due); layOut(&pacer) }
        return (layouts, shown == arrived)
    }

    @Test func thePiecesOfAnAnswerAreLaidOutAFewTimesASecondAndTheLastOneAlways() {
        // A piece every 5 ms for two seconds, a layout that takes 2 ms: about 25 layouts a second, not 200.
        let quick = run(gap: 0.005, duration: 2, cost: 0.002)
        #expect(quick.layouts.count >= 40 && quick.layouts.count <= 52, "\(quick.layouts.count)")
        #expect(quick.lastShown)
        #expect(zip(quick.layouts, quick.layouts.dropFirst()).allSatisfy { $1 - $0 >= 0.04 - 1e-9 })
        // The first piece is laid out at once.
        #expect(quick.layouts.first == 0)
    }

    @Test func aLayoutThatTakesLongLeavesTheMainThreadFreeMostOfTheTime() {
        // 100 ms a layout: laid out every 400 ms (100 of work, 300 free), and the last piece still.
        let slow = run(gap: 0.005, duration: 4, cost: 0.1)
        #expect(slow.layouts.count >= 9 && slow.layouts.count <= 12, "\(slow.layouts.count)")
        #expect(slow.lastShown)
        // A layout of seconds is not put off for more than a second.
        let verySlow = run(gap: 0.005, duration: 10, cost: 2)
        #expect(verySlow.layouts.count >= 3 && verySlow.lastShown)
    }

    @Test func whatComesSlowlyIsLaidOutAsItComesAndTheEndAtOnce() {
        // A piece every 100 ms: every one is laid out when it arrives.
        let slow = run(gap: 0.1, duration: 1, cost: 0.002)
        #expect(slow.layouts.count == 10)
        // The end of a run does not wait.
        var pacer = UpdatePacer()
        #expect(pacer.change(at: 0) == .now)
        pacer.done(began: 0, cost: 0.001)
        if case .after(let delay) = pacer.change(at: 0.005) { #expect(abs(delay - 0.036) < 1e-9) } else { Issue.record("laid out at once, 4 ms after a layout") }
        #expect(pacer.change(at: 0.006) == .waiting)
        #expect(pacer.change(at: 0.007, urgent: true) == .now)
        pacer.done(began: 0.007, cost: 0.001)
        #expect(!pacer.isWaiting)
    }
}
