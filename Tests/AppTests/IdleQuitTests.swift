// The quit the app begins itself when its last window has closed (IdleQuit.swift).
import AppKit
import Testing
@testable import DuckDB

@Suite(.serialized) @MainActor struct TheQuitAfterTheLastWindow {
    /// What the clean-up of a quit does while it waits: it keeps the run loop going until work on the main actor is done.
    private func mainActorIsServed(within seconds: TimeInterval = 1) -> Bool {
        final class Box: @unchecked Sendable { var served = false }
        let box = Box()
        Task { @MainActor in box.served = true }
        let end = Date().addingTimeInterval(seconds)
        while !box.served, Date() < end { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
        return box.served
    }

    @Test func itBeginsWhereTheMainActorCanStillBeServed() async {
        // This test is a task of the main actor, as the block is that closes the last window after its question:
        // a quit begun right here could not close a database (the reason for IdleQuit).
        #expect(!mainActorIsServed(within: 0.3))
        let quit = IdleQuit()
        var served: Bool?
        var ends = 0
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let end: @MainActor () -> Void = {
                served = self.mainActorIsServed()
                ends += 1
                continuation.resume()
            }
            quit.schedule(stillIdle: { true }, end: end)
            // Asked again before it has begun: once is enough.
            quit.schedule(stillIdle: { true }, end: end)
        }
        #expect(served == true && ends == 1)
    }

    @Test func itDoesNotBeginWhenAWindowHasOpenedMeanwhile() async {
        let quit = IdleQuit()
        var ended = false
        quit.schedule(stillIdle: { false }) { ended = true }
        try? await Task.sleep(nanoseconds: 200_000_000)
        #expect(!ended)
        // And it can be asked for again afterwards.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            quit.schedule(stillIdle: { true }) { ended = true; continuation.resume() }
        }
        #expect(ended)
    }
}
