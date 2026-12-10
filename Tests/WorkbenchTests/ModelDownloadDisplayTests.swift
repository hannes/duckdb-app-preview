// What the list of models says while a model downloads: the bytes, the time it will still
// take at the pace of the last while, where the file comes from, and what a failure leaves.
// The clock is the test's: no test waits for time to pass.
import Assistant
import Foundation
import Testing
@testable import Workbench

@Suite @MainActor struct TheDownloadInTheListOfModels {
    private let id = "slide-rule-12b"
    private let total: Int64 = 7_400_000_000

    private func row(_ setup: ModelSetupModel) -> ModelSetupModel.Row? { setup.rows.first { $0.id == id } }

    /// The model hears of this state at this second.
    private func tell(_ setup: ModelSetupModel, _ library: MockModelLibrary, _ state: ModelState, at second: Double, _ time: Clock) async {
        time.now = second
        let heard = AsyncStream<Void>.makeStream()
        let token = setup.observe { heard.continuation.yield() }
        library.set(state, for: id)
        for await _ in heard.stream { break }
        setup.stopObserving(token)
    }

    private final class Clock { var now = 0.0 }

    @Test func theTimeLeftIsSaidOnceThePaceIsKnownAndForgottenAtAPause() async {
        let library = MockModelLibrary()
        let setup = ModelSetupModel(library: library, settings: AskSettings(store: MemoryDefaults()))
        let time = Clock()
        setup.clock = { time.now }
        // (The list is read first: what is told before would be answered by that reading.)
        let loaded = AsyncStream<Void>.makeStream()
        let token = setup.observe { loaded.continuation.yield() }
        setup.start()
        for await _ in loaded.stream { break }
        setup.stopObserving(token)
        await tell(setup, library, .downloading(received: 0, total: total, isPaused: false), at: 100, time)
        // Until there is a pace the line says that the time is being worked out, as the bar of any transfer does.
        #expect(row(setup)?.status == "0 MB of 7.4 GB · estimating the time left…" && row(setup)?.secondsLeft == nil)
        // One second says little.
        await tell(setup, library, .downloading(received: 20_000_000, total: total, isPaused: false), at: 101, time)
        #expect(row(setup)?.secondsLeft == nil && row(setup)?.status == "20 MB of 7.4 GB · estimating the time left…")
        // 20 MB a second: 7.2 GB take six minutes.
        await tell(setup, library, .downloading(received: 200_000_000, total: total, isPaused: false), at: 110, time)
        #expect(row(setup)?.secondsLeft == 360 && row(setup)?.status == "200 MB of 7.4 GB · about 6 minutes left")
        // The pace is that of the last twenty seconds: the connection became ten times slower.
        await tell(setup, library, .downloading(received: 240_000_000, total: total, isPaused: false), at: 130, time)
        await tell(setup, library, .downloading(received: 260_000_000, total: total, isPaused: false), at: 140, time)
        #expect(row(setup)?.secondsLeft == 7_140_000_000 / 2_000_000 && row(setup)?.status == "260 MB of 7.4 GB · about 1 hour left")
        // Paused: no promise; and a resume measures anew.
        await tell(setup, library, .downloading(received: 260_000_000, total: total, isPaused: true), at: 141, time)
        #expect(row(setup)?.status == "Paused at 260 MB of 7.4 GB" && row(setup)?.secondsLeft == nil)
        await tell(setup, library, .downloading(received: 260_000_000, total: total, isPaused: false), at: 500, time)
        #expect(row(setup)?.secondsLeft == nil && row(setup)?.status == "260 MB of 7.4 GB · estimating the time left…")
        await tell(setup, library, .failed(.network("the connection broke."), received: 300_000_000), at: 501, time)
        #expect(row(setup)?.status == "The download stopped: the connection broke. 300 MB are kept.")
    }

    @Test func theTimeLeftIsSaidInRoundWords() {
        #expect(DownloadPace.words(secondsLeft: 12) == "less than a minute left")
        #expect(DownloadPace.words(secondsLeft: 61) == "about 1 minute left")
        #expect(DownloadPace.words(secondsLeft: 1_500) == "about 25 minutes left")
        #expect(DownloadPace.words(secondsLeft: 3_590) == "about 1 hour left")
        #expect(DownloadPace.words(secondsLeft: 4_900) == "about 1 hour 20 minutes left")
        #expect(DownloadPace.words(secondsLeft: 7_300) == "about 2 hours left")
    }

    @Test func aModelSaysWhereItsFileComesFromUntilItIsHere() {
        var entry = MockModelLibrary.catalogue[1]
        entry.source = "huggingface.co/example/Slide-Rule-12B-GGUF"
        var row = ModelSetupModel.Row(entry: entry, state: .notDownloaded, isRecommended: true, fits: true, isChosen: false)
        #expect(row.origin == "Downloaded from huggingface.co/example/Slide-Rule-12B-GGUF, then checked against its published checksum.")
        // The licence stands before it, and stays when the model is here.
        #expect(row.terms == "Licence: Apache 2.0. Downloaded from huggingface.co/example/Slide-Rule-12B-GGUF, then checked against its published checksum.")
        row.state = .ready
        #expect(row.origin == nil && row.terms == "Licence: Apache 2.0.")
        let own = ModelEntry(id: "file-own", name: "Own", publisher: "Imported file", licence: "As its publisher states", downloadBytes: 5_000_000_000, memoryBytes: 7_000_000_000,
                             recommendedTier: .gb8, contextTokens: 8_192, isImported: true)
        let imported = ModelSetupModel.Row(entry: own, state: .ready, isRecommended: false, fits: true, isChosen: false)
        #expect(imported.facts == "5.0 GB on disk · needs 7.0 GB of memory" && imported.terms == "Licence: as its publisher states.")
        #expect(ModelSetupModel.Row(entry: MockModelLibrary.catalogue[1], state: .notDownloaded, isRecommended: true, fits: true, isChosen: false).origin == nil)
    }
}
