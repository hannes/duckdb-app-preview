// Downloading a model: the real library against a web server of the test's own on 127.0.0.1
// (DownloadServer.swift), into a scratch folder. Nothing here goes to the network or to the
// person's Library, and nothing depends on how fast the machine is: a test waits for what
// the server or the library says happened (with `patience` as the bound for "never").
// (The server is made with Network.framework: these tests are the Mac's. PortableDownloadTests.swift has
// what runs everywhere.)
#if canImport(Network)
import Assistant
@testable import AssistantLlama
import CryptoKit
import Foundation
import Testing

private let patience = 120.0

/// A scratch folder, a file to serve, the server, and a catalogue of that one file.
private final class Scene: @unchecked Sendable {
    let root: URL
    var folder: URL { root.appendingPathComponent("Models", isDirectory: true) }
    let body: Data
    let server: DownloadServer
    let model: LlamaCatalogueModel
    var file: URL { folder.appendingPathComponent(model.file) }
    var partial: URL { folder.appendingPathComponent(model.file + ".partial") }
    static let id = "small-1b"

    /// - Parameter serves: what the server has instead of the catalogue's file (same catalogue, other bytes).
    /// - Parameter volume: a folder on a volume of the test's own (a small one, to fill); else the temporary directory.
    init(bytes: Int = 600_000, serves other: Data? = nil, volume: URL? = nil) async throws {
        root = (volume ?? FileManager.default.temporaryDirectory).appendingPathComponent("assistant-llama-download-\(UUID().uuidString)", isDirectory: true)
        body = Self.weights(bytes)
        server = try await DownloadServer(other ?? body)
        let hash = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        model = LlamaCatalogueModel(entry: ModelEntry(id: Self.id, name: "Small 1B", publisher: "Test", licence: "Apache 2.0", downloadBytes: Int64(body.count),
                                                      memoryBytes: 1 << 30, recommendedTier: .gb16, contextTokens: 4_096),
                                    repository: "test/Small-1B-GGUF", commit: "abc", file: "Small-1B-Q4_K_M.gguf", sha256: hash)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func close() {
        server.stop()
        try? FileManager.default.removeItem(at: root)
    }

    /// A GGUF head and bytes that repeat nowhere: a wrong offset gives a wrong hash.
    static func weights(_ count: Int, seed: UInt64 = 42) -> Data {
        var data = Data("GGUF".utf8)
        data.append(contentsOf: [3, 0, 0, 0])
        var state = seed
        while data.count < count {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            data.append(UInt8(truncatingIfNeeded: state >> 33))
        }
        return data
    }

    /// The library of a launch: the scratch folder, the test's server, no waiting between tries.
    func library(free: Int64? = nil, retries: Int = 0, retryDelay: Double = 0) -> LlamaModelLibrary {
        var settings = LlamaDownloadSettings()
        let port = server.port
        settings.address = { URL(string: "http://127.0.0.1:\(port)/\($0.repository)/resolve/\($0.commit)/\($0.file)")! }
        settings.freeSpace = { _ in free }
        settings.retries = retries
        settings.retryDelay = retryDelay
        settings.progressInterval = 0
        settings.userAgent = "DuckDB.app/1.2.3"
        return LlamaModelLibrary(directory: folder, catalogue: [model], downloadSettings: settings)
    }

    var partialBytes: Int64 { LlamaModelDownload.size(of: partial) }
    var hasFile: Bool { FileManager.default.fileExists(atPath: file.path) }
    var hasPartial: Bool { FileManager.default.fileExists(atPath: partial.path) }
    var ranges: [String?] { server.requests.map(\.range) }
}

/// The states of the model from now until one that ends a download (ready, failed, paused,
/// not downloaded), that one included. Ends with what there is when `patience` is over.
private func statesToTheEnd(_ changes: AsyncStream<ModelChange>) async -> [ModelState] {
    let collecting = Task { () -> [ModelState] in
        var states: [ModelState] = []
        for await change in changes {
            states.append(change.state)
            switch change.state {
            case .ready, .failed, .notDownloaded, .downloading(_, _, true): return states
            case .downloading, .verifying: continue
            }
        }
        return states
    }
    let giveUp = Task {
        try? await Task.sleep(nanoseconds: UInt64(patience * 1e9))
        collecting.cancel()
    }
    let states = await collecting.value
    giveUp.cancel()
    return states
}

/// Starts (or resumes) the download and returns its states up to its end.
private func download(_ library: LlamaModelLibrary) async -> [ModelState] {
    let changes = library.changes()
    await library.download(Scene.id)
    return await statesToTheEnd(changes)
}

/// The download runs until the server holds the answer at this byte, and all of it is on disk.
private func downloadUpTo(_ bytes: Int, _ scene: Scene, _ library: LlamaModelLibrary) async {
    scene.server.set { $0.stallAt = bytes }
    await library.download(Scene.id)
    #expect(await scene.server.wait(for: .stalled))
    let arrived = await waitUntil(patience) { await library.state(of: Scene.id) == .downloading(received: Int64(bytes), total: Int64(scene.body.count), isPaused: false) }
    #expect(arrived)
}

// One at a time. (What a test counts and stops are the downloads into its own folder: other tests of this
// process download beside it.)
@Suite(.serialized) struct DownloadingAModel {
    @Test func aDownloadIsCheckedAndBecomesReady() async throws {
        let scene = try await Scene()
        defer { scene.close() }
        scene.server.set { $0.redirects = true }
        let library = scene.library()
        #expect(await library.state(of: Scene.id) == .notDownloaded)
        let states = await download(library)
        let total = Int64(scene.body.count)
        #expect(states.first == .downloading(received: 0, total: total, isPaused: false))
        #expect(states.suffix(3) == [.downloading(received: total, total: total, isPaused: false), .verifying, .ready])
        // Progress only ever grows.
        let received = states.compactMap { state -> Int64? in if case .downloading(let received, _, _) = state { return received } else { return nil } }
        #expect(received == received.sorted())
        // The file has its name and its bytes, the partial is gone, and the model can be loaded without a new launch.
        #expect(try Data(contentsOf: scene.file) == scene.body && !scene.hasPartial)
        #expect(await library.state(of: Scene.id) == .ready && library.hasReadyModel && library.modelFile(for: Scene.id)?.file == scene.file)
        #expect(try scene.file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        // Two requests: the catalogue's pinned address, and where the redirect pointed. They say the app's name and nothing else.
        let requests = scene.server.requests
        #expect(requests.map(\.path) == ["/test/Small-1B-GGUF/resolve/abc/Small-1B-Q4_K_M.gguf", "/storage/test/Small-1B-GGUF/resolve/abc/Small-1B-Q4_K_M.gguf"])
        for request in requests {
            #expect(request.headers["user-agent"] == "DuckDB.app/1.2.3" && request.headers["accept-encoding"] == "identity")
            #expect(request.headers["cookie"] == nil && request.headers["authorization"] == nil && request.range == nil)
        }
        // Asking again for what is ready asks nobody.
        await library.download(Scene.id)
        await library.waitForDownload(Scene.id)
        #expect(scene.server.requests.count == 2 && LlamaDownloads.count(in: scene.folder) == 0)
    }

    @Test func theRealCatalogueIsFetchedFromItsPinnedAddressAndSaysTheAppsName() {
        let settings = LlamaDownloadSettings()
        for model in LlamaCatalogue.models {
            let address = settings.address(model)
            #expect(address == model.url && address.scheme == "https" && address.host == "huggingface.co" && address.path.contains("/resolve/\(model.commit)/"))
            #expect(model.commit.count == 40 && model.entry.source == "huggingface.co/\(model.repository)")
        }
        #expect(settings.userAgent.hasPrefix("DuckDB.app/") && !settings.userAgent.contains(NSUserName()))
    }

    @Test func aPauseKeepsThePartialAndResumeAsksForTheRest() async throws {
        let scene = try await Scene()
        defer { scene.close() }
        scene.server.set { $0.redirects = true }
        let library = scene.library()
        let total = Int64(scene.body.count)
        await downloadUpTo(200_000, scene, library)
        let changes = library.changes()
        await library.pause(Scene.id)
        #expect(await statesToTheEnd(changes) == [.downloading(received: 200_000, total: total, isPaused: true)])
        #expect(await library.state(of: Scene.id) == .downloading(received: 200_000, total: total, isPaused: true))
        #expect(scene.partialBytes == 200_000 && !scene.hasFile && LlamaDownloads.count(in: scene.folder) == 0)
        // Resume: from the byte after the last one on disk, through the redirect too.
        let states = await download(library)
        #expect(states.first == .downloading(received: 200_000, total: total, isPaused: false) && states.last == .ready)
        #expect(scene.ranges == [nil, nil, "bytes=200000-", "bytes=200000-"])
        #expect(try Data(contentsOf: scene.file) == scene.body && !scene.hasPartial)
    }

    @Test func aBrokenConnectionIsSaidAndResumeGoesOnFromWhatArrived() async throws {
        let scene = try await Scene()
        defer { scene.close() }
        scene.server.set { $0.dropAt = 150_000 }
        let library = scene.library()
        let states = await download(library)
        guard case .failed(.network(let text), received: let kept) = states.last else { Issue.record("\(String(describing: states.last))"); return }
        #expect(!text.isEmpty && kept > 0 && kept <= 150_000 && scene.partialBytes == kept && !scene.hasFile)
        #expect(await library.state(of: Scene.id) == states.last)
        let again = await download(library)
        #expect(again.first == .downloading(received: kept, total: Int64(scene.body.count), isPaused: false) && again.last == .ready)
        #expect(scene.ranges == [nil, "bytes=\(kept)-"])
        #expect(try Data(contentsOf: scene.file) == scene.body)
    }

    @Test func aBrokenConnectionIsTakenUpAgainByItself() async throws {
        let scene = try await Scene()
        defer { scene.close() }
        scene.server.set { $0.dropAt = 150_000 }
        let states = await download(scene.library(retries: 2))
        #expect(states.last == .ready && !states.contains { if case .failed = $0 { return true } else { return false } })
        #expect(scene.ranges.count == 2 && scene.ranges[1]?.hasPrefix("bytes=") == true)
        #expect(try Data(contentsOf: scene.file) == scene.body)
    }

    @Test func aServerThatIsOutOfOrderIsSaidAfterTheTriesAndNothingIsLost() async throws {
        let scene = try await Scene()
        defer { scene.close() }
        try FileManager.default.createDirectory(at: scene.folder, withIntermediateDirectories: true)
        try scene.body.prefix(100_000).write(to: scene.partial)
        scene.server.set { $0.status = 503 }
        let states = await download(scene.library(retries: 2))
        guard case .failed(.network(let text), received: 100_000) = states.last else { Issue.record("\(String(describing: states.last))"); return }
        #expect(text.contains("503") && scene.server.requests.count == 3 && scene.partialBytes == 100_000)
    }

    /// The connection broke and the next try is some seconds away: a pause does not wait for it, and the download
    /// can be taken up again at once.
    @Test func aPauseBetweenTwoTriesDoesNotWaitForTheNextOne() async throws {
        let scene = try await Scene()
        defer { scene.close() }
        scene.server.set { $0.status = 503 }
        let library = scene.library(retries: 3, retryDelay: 20)
        await library.download(Scene.id)
        for _ in 0..<400 where scene.server.requests.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        try await Task.sleep(nanoseconds: 200_000_000)
        let started = Date()
        await library.pause(Scene.id)
        #expect(Date().timeIntervalSince(started) < 5, "the pause waited for the next try")
        #expect(LlamaDownloads.count(in: scene.folder) == 0)
        scene.server.set { $0.status = nil }
        #expect(await download(library).last == .ready)
    }

    @Test func aServerWithoutRangesStartsOver() async throws {
        let scene = try await Scene()
        defer { scene.close() }
        let library = scene.library()
        await downloadUpTo(200_000, scene, library)
        await library.pause(Scene.id)
        scene.server.set { $0.honoursRanges = false }
        let states = await download(library)
        // Asked for the rest, given the whole: the file is the file, not the file after its own first part.
        #expect(scene.ranges == [nil, "bytes=200000-"])
        #expect(states.last == .ready)
        #expect(try Data(contentsOf: scene.file) == scene.body && !scene.hasPartial)
    }

    /// The rest was asked for and something else came whole: a page that says why not, from whatever stands
    /// between here and the server. What was downloaded is not given up for it.
    @Test func anAnswerThatIsNotTheFileLeavesWhatWasDownloaded() async throws {
        let scene = try await Scene()
        defer { scene.close() }
        try FileManager.default.createDirectory(at: scene.folder, withIntermediateDirectories: true)
        try scene.body.prefix(100_000).write(to: scene.partial)
        scene.server.set { $0.honoursRanges = false; $0.body = Data(repeating: 0x3C, count: 5_000) }
        let library = scene.library()
        let states = await download(library)
        guard case .failed(.network, received: 100_000) = states.last else { Issue.record("\(String(describing: states.last))"); return }
        #expect(scene.partialBytes == 100_000)
        #expect(try Data(contentsOf: scene.partial) == scene.body.prefix(100_000))
        // And the same for a part of a file of another length.
        scene.server.set { $0.honoursRanges = true; $0.body = Data(repeating: 0x3C, count: 300_000) }
        let again = await download(library)
        guard case .failed(.network, received: 100_000) = again.last else { Issue.record("\(String(describing: again.last))"); return }
        #expect(scene.partialBytes == 100_000)
        // The server is itself again: the rest.
        scene.server.set { $0.body = scene.body }
        #expect(await download(library).last == .ready)
        #expect(try Data(contentsOf: scene.file) == scene.body && !scene.hasPartial)
    }

    @Test func aRangeTheServerRefusesStartsOverOnce() async throws {
        let scene = try await Scene()
        defer { scene.close() }
        try FileManager.default.createDirectory(at: scene.folder, withIntermediateDirectories: true)
        try scene.body.prefix(100_000).write(to: scene.partial)
        scene.server.set { $0.refusesRange = true }
        let states = await download(scene.library())
        #expect(states.last == .ready && scene.ranges == ["bytes=100000-", nil])
        #expect(try Data(contentsOf: scene.file) == scene.body && !scene.hasPartial)
    }

    @Test func aFileWithTheWrongContentsIsRemovedAndSaidSo() async throws {
        // The catalogue's length, other bytes: only the hash can tell.
        let scene = try await Scene(serves: Scene.weights(600_000, seed: 7))
        defer { scene.close() }
        let library = scene.library()
        let states = await download(library)
        #expect(states.suffix(2) == [.verifying, .failed(.verification, received: 0)])
        #expect(!scene.hasFile && !scene.hasPartial && !library.hasReadyModel && library.modelFile(for: Scene.id) == nil)
        #expect(await library.state(of: Scene.id) == .failed(.verification, received: 0))
        #expect(ModelFailure.verification.message.contains("removed"))
        // Try Again starts from nothing.
        scene.server.set { $0.body = scene.body }
        #expect(await download(library).last == .ready && scene.ranges == [nil, nil])
    }

    @Test func aPartialWithTheWrongBytesIsFoundOutWhenTheFileIsWhole() async throws {
        let scene = try await Scene()
        defer { scene.close() }
        // An earlier launch left a beginning that is not the file's (a damaged disk, another file under the name).
        try FileManager.default.createDirectory(at: scene.folder, withIntermediateDirectories: true)
        try Scene.weights(100_000, seed: 7).write(to: scene.partial)
        let states = await download(scene.library())
        #expect(states.last == .failed(.verification, received: 0) && scene.ranges == ["bytes=100000-"])
        #expect(!scene.hasFile && !scene.hasPartial)
    }

    @Test func aFileOfAnotherLengthIsRefusedBeforeItIsFetched() async throws {
        let scene = try await Scene(serves: Scene.weights(900_000))
        defer { scene.close() }
        let states = await download(scene.library())
        #expect(states == [.downloading(received: 0, total: 600_000, isPaused: false), .failed(.verification, received: 0)])
        #expect(!scene.hasFile && !scene.hasPartial)
    }

    @Test func tooLittleRoomOnTheDiskIsRefusedBeforeAnythingIsAsked() async throws {
        let scene = try await Scene()
        defer { scene.close() }
        let margin = LlamaDownloadSettings().margin
        // Room for the file but not for the margin that must stay free.
        let states = await download(scene.library(free: 600_000 + margin - 1))
        #expect(states == [.failed(.noRoom(needed: 600_000 + margin, available: 600_000 + margin - 1), received: 0)])
        #expect(scene.server.requests.isEmpty && !scene.hasPartial && !scene.hasFile)
        #expect(ModelFailure.noRoom(needed: 6_680_522_464, available: 2_100_000_000).message == "There is not enough room on the disk: the download needs 6.7 GB free, and 2.1 GB are.")
        // What is on disk already needs no room again: with 200 000 bytes there, 400 000 and the margin are enough.
        try FileManager.default.createDirectory(at: scene.folder, withIntermediateDirectories: true)
        try scene.body.prefix(200_000).write(to: scene.partial)
        #expect(await download(scene.library(free: 400_000 + margin - 1)).last == .failed(.noRoom(needed: 400_000 + margin, available: 400_000 + margin - 1), received: 200_000))
        #expect(scene.partialBytes == 200_000)
        #expect(await download(scene.library(free: 400_000 + margin)).last == .ready)
    }

    /// The larger models are files of 17 and 22 GB. Nothing is fetched here: the room that is asked for and what is
    /// said of a download that waits are counted for the largest file of the catalogue (the part that is "there" is a
    /// file with a hole: 15 GB long, and no room taken on the disk).
    @Test func aFileOfOverTwentyGigabytesIsCountedLikeASmallOne() async throws {
        let model = try #require(LlamaCatalogue.models.max { $0.entry.downloadBytes < $1.entry.downloadBytes })
        let total = model.entry.downloadBytes
        #expect(total > 20_000_000_000)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("assistant-llama-large-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let margin = LlamaDownloadSettings().margin
        func library(free: Int64) -> LlamaModelLibrary {
            var settings = LlamaDownloadSettings()
            // (Nobody listens there: a request would fail, and none is made.)
            settings.address = { _ in URL(string: "http://127.0.0.1:9/never")! }
            settings.freeSpace = { _ in free }
            settings.retries = 0
            settings.progressInterval = 0
            return LlamaModelLibrary(directory: folder, physicalMemory: 64 << 30, catalogue: [model], downloadSettings: settings)
        }
        func download(_ library: LlamaModelLibrary) async -> [ModelState] {
            let changes = library.changes()
            await library.download(model.entry.id)
            return await statesToTheEnd(changes)
        }
        // A disk with 10 GB free: refused before anything is asked, with the sizes in words.
        var states = await download(library(free: 10_000_000_000))
        #expect(states == [.failed(.noRoom(needed: total + margin, available: 10_000_000_000), received: 0)])
        #expect(ModelFailure.noRoom(needed: total + margin, available: 10_000_000_000).message == "There is not enough room on the disk: the download needs 23.0 GB free, and 10.0 GB are.")
        #expect(!FileManager.default.fileExists(atPath: LlamaModelDownload.partialFile(of: model, in: folder).path))
        // 15 GB of it are there from before: a download that waits, and only the rest needs room.
        let partial = LlamaModelDownload.partialFile(of: model, in: folder)
        #expect(FileManager.default.createFile(atPath: partial.path, contents: nil))
        #expect(truncate(partial.path, 15_000_000_000) == 0)
        let waiting = library(free: total - 15_000_000_000 + margin - 1)
        #expect(await waiting.state(of: model.entry.id) == .downloading(received: 15_000_000_000, total: total, isPaused: true))
        #expect(ModelState.downloading(received: 15_000_000_000, total: total, isPaused: true).fraction.map { ($0 * 100).rounded() } == 68)
        states = await download(waiting)
        #expect(states.last == .failed(.noRoom(needed: total - 15_000_000_000 + margin, available: total - 15_000_000_000 + margin - 1), received: 15_000_000_000))
        #expect(LlamaModelDownload.size(of: partial) == 15_000_000_000)
        try await waiting.delete(model.entry.id)
        #expect(!FileManager.default.fileExists(atPath: partial.path))
    }

    /// The room on a volume is read anew each time it is asked for, also through the same address: what a
    /// folder's address remembers of its volume is not what the volume has now.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["DUCKDB_APP_SMALL_VOLUME"] != nil))
    func theRoomOnAVolumeIsReadAnewEachTime() throws {
        let volume = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["DUCKDB_APP_SMALL_VOLUME"]), isDirectory: true)
        let before = try #require(LlamaDownloadSettings.freeSpace(in: volume))
        let filler = volume.appendingPathComponent("filler-\(UUID().uuidString)")
        try Data(count: 3_000_000).write(to: filler)
        defer { try? FileManager.default.removeItem(at: filler) }
        let after = try #require(LlamaDownloadSettings.freeSpace(in: volume))
        #expect(before - after >= 2_900_000 && before - after < 3_200_000, "\(before) then \(after)")
    }

    /// A disk that is really full, at each stage of a download: refused before the start, filling while the file
    /// is written, taken up again after room was made, checked and put in place with nothing to spare.
    /// Runs when DUCKDB_APP_SMALL_VOLUME names a folder on a small volume of the test's own (a disk image of some
    /// 24 MB, mounted for it): nothing here fills a disk that anything else uses.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["DUCKDB_APP_SMALL_VOLUME"] != nil))
    func aDiskThatIsReallyFullAtEachStageOfADownload() async throws {
        let volume = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["DUCKDB_APP_SMALL_VOLUME"]), isDirectory: true)
        let scene = try await Scene(bytes: 6_000_000, volume: volume)
        defer { scene.close() }
        let total = Int64(scene.body.count), margin: Int64 = 512_000
        func free() -> Int64 { LlamaDownloadSettings.freeSpace(in: scene.root) ?? -1 }
        // The volume's own word on what is free (no stand-in), and a margin that fits a volume of megabytes.
        func library() -> LlamaModelLibrary {
            var settings = LlamaDownloadSettings()
            let port = scene.server.port
            settings.address = { URL(string: "http://127.0.0.1:\(port)/\($0.repository)/resolve/\($0.commit)/\($0.file)")! }
            settings.margin = margin
            settings.retries = 0
            settings.progressInterval = 0
            return LlamaModelLibrary(directory: scene.folder, catalogue: [scene.model], downloadSettings: settings)
        }
        // Files that take room until this much is free (to the volume's block).
        var fillers: [URL] = []
        func fill(leaving room: Int64) throws {
            while free() > room {
                let size = Int(min(free() - room, 1 << 20))
                let filler = scene.root.appendingPathComponent("filler-\(fillers.count)")
                guard FileManager.default.createFile(atPath: filler.path, contents: Data(count: max(size, 1))) else { break }
                fillers.append(filler)
                if size < 4_096 { break }
            }
        }
        func empty() { for filler in fillers { try? FileManager.default.removeItem(at: filler) }; fillers = [] }
        try #require(free() > total * 2, "the volume has \(free()) bytes free: too small for this test")

        // 1. Not enough room for the file and the margin: refused before a byte is asked for, with the sizes, and nothing is left.
        try fill(leaving: total + margin - 100_000)
        var available = free()
        // One library all the way, as in the app: what it knows of the volume must not be what it saw first.
        let models = library()
        var states = await download(models)
        #expect(states == [.failed(.noRoom(needed: total + margin, available: available), received: 0)], "\(states)")
        #expect(scene.server.requests.isEmpty && !scene.hasPartial && !scene.hasFile)
        empty()

        // 2. Room at the start; the disk fills while the file is written. What arrived is kept, and it is said.
        await downloadUpTo(2_000_000, scene, models)
        try fill(leaving: 0)
        #expect(free() < 64_000, "\(free())")
        let changes = models.changes()
        scene.server.goOn()
        states = await statesToTheEnd(changes)
        guard case .failed(.diskFull, let kept) = try #require(states.last) else { Issue.record("with the disk full the download ended as \(states.suffix(2))"); return }
        #expect(kept >= 2_000_000 && kept < total && scene.partialBytes >= kept && !scene.hasFile, "\(kept) \(scene.partialBytes)")
        #expect(ModelFailure.diskFull.message == "There is not enough room on the disk.")
        let partial = scene.partialBytes
        #expect(try Data(contentsOf: scene.partial) == scene.body.prefix(Int(partial)))

        // 3. Taken up again with the disk still full: refused with what the rest needs, the part kept.
        available = free()
        states = await download(models)
        #expect(states.last == .failed(.noRoom(needed: total - partial + margin, available: available), received: partial), "\(states)")
        #expect(scene.partialBytes == partial)

        // 4. Room is made, just enough for the rest and the margin: it goes on from where it was, is checked and put
        // in place with the margin and no more to spare.
        empty()
        try fill(leaving: total - partial + margin + 64_000)
        let before = scene.server.requests.count
        states = await download(models)
        #expect(states.last == .ready && states.contains(.verifying), "\(states.suffix(3))")
        #expect(scene.ranges.dropFirst(before).first == "bytes=\(partial)-")
        #expect(scene.hasFile && !scene.hasPartial)
        #expect(try Data(contentsOf: scene.file) == scene.body)
        #expect(free() < margin + 200_000 && free() > 0, "\(free())")
        let again = library()
        #expect(await again.state(of: Scene.id) == .ready && again.hasReadyModel)
        empty()
    }

    @Test func removeTakesAFileThatArrivedSinceTheFolderWasLookedAt() async throws {
        let scene = try await Scene()
        defer { scene.close() }
        let library = scene.library()
        #expect(await library.state(of: Scene.id) == .notDownloaded)
        // As a download leaves it that was past its last look at a cancel when Remove came: checked, renamed, there.
        try FileManager.default.createDirectory(at: scene.folder, withIntermediateDirectories: true)
        try scene.body.write(to: scene.file)
        try await library.delete(Scene.id)
        #expect(!scene.hasFile)
        #expect(await library.state(of: Scene.id) == .notDownloaded && !library.hasReadyModel)
    }

    @Test func removeDeletesThePartialAndTheFile() async throws {
        let scene = try await Scene()
        defer { scene.close() }
        let library = scene.library()
        // While it is being transferred: the transfer stops and nothing is left.
        await downloadUpTo(200_000, scene, library)
        #expect(scene.hasPartial)
        let changes = library.changes()
        try await library.delete(Scene.id)
        #expect(await statesToTheEnd(changes) == [.notDownloaded])
        #expect(!scene.hasPartial && !scene.hasFile && LlamaDownloads.count(in: scene.folder) == 0)
        #expect(await library.state(of: Scene.id) == .notDownloaded)
        // Paused: the same.
        await downloadUpTo(100_000, scene, library)
        await library.pause(Scene.id)
        #expect(scene.partialBytes == 100_000)
        try await library.delete(Scene.id)
        #expect(await library.state(of: Scene.id) == .notDownloaded && !scene.hasPartial)
        // Downloaded: the file goes, and a new download starts from nothing.
        #expect(await download(library).last == .ready && scene.hasFile)
        try await library.delete(Scene.id)
        #expect(await library.state(of: Scene.id) == .notDownloaded && !scene.hasFile && !scene.hasPartial && !library.hasReadyModel)
        #expect(scene.ranges.allSatisfy { $0 == nil })
    }

    @Test func aPartialOfAnEarlierLaunchIsTakenUp() async throws {
        let scene = try await Scene()
        defer { scene.close() }
        let total = Int64(scene.body.count)
        // The launch that began it, and went away in the middle (the library is simply dropped: nothing is written down at an end).
        do {
            let earlier = scene.library()
            await downloadUpTo(300_000, scene, earlier)
            LlamaDownloads.cancelAll(in: scene.folder)
            await earlier.waitForDownload(Scene.id)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: scene.folder.path) == ["Small-1B-Q4_K_M.gguf.partial"] && scene.partialBytes == 300_000)
        #expect(try scene.partial.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        // The next launch: the partial file is all it knows, and all it needs.
        let library = scene.library()
        #expect(await library.state(of: Scene.id) == .downloading(received: 300_000, total: total, isPaused: true) && !library.hasReadyModel)
        #expect(await library.entries().map(\.id) == [Scene.id])
        let states = await download(library)
        #expect(states.first == .downloading(received: 300_000, total: total, isPaused: false) && states.last == .ready)
        #expect(scene.ranges == [nil, "bytes=300000-"])
        #expect(try Data(contentsOf: scene.file) == scene.body)
    }

    @Test func aPartialThatIsWholeIsOnlyChecked() async throws {
        let scene = try await Scene()
        defer { scene.close() }
        // The app went away after the last byte and before the check.
        try FileManager.default.createDirectory(at: scene.folder, withIntermediateDirectories: true)
        try scene.body.write(to: scene.partial)
        let states = await download(scene.library())
        #expect(states.suffix(2) == [.verifying, .ready] && scene.server.requests.isEmpty && scene.hasFile && !scene.hasPartial)
    }

    @Test func aDownloadBesideThisOneIsNeitherCountedNorStoppedHere() async throws {
        let scene = try await Scene(), other = try await Scene()
        defer { scene.close(); other.close() }
        let beside = other.library()
        await downloadUpTo(200_000, other, beside)
        #expect(LlamaDownloads.count(in: scene.folder) == 0 && LlamaDownloads.count(in: other.folder) == 1 && LlamaDownloads.count >= 1)
        LlamaDownloads.cancelAll(in: scene.folder)
        #expect(await beside.state(of: Scene.id) == .downloading(received: 200_000, total: Int64(other.body.count), isPaused: false))
        LlamaDownloads.cancelAll(in: other.folder)
        await beside.waitForDownload(Scene.id)
        #expect(LlamaDownloads.count(in: other.folder) == 0)
    }

    @Test func everyDownloadStopsAtOnceWhenTheAppQuits() async throws {
        let scene = try await Scene()
        defer { scene.close() }
        let library = scene.library()
        await downloadUpTo(200_000, scene, library)
        #expect(LlamaDownloads.count(in: scene.folder) == 1)
        // What the app calls on its way out: it returns without waiting for anything.
        LlamaDownloads.cancelAll(in: scene.folder)
        await library.waitForDownload(Scene.id)
        #expect(LlamaDownloads.count(in: scene.folder) == 0 && scene.partialBytes == 200_000 && !scene.hasFile)
        #expect(await library.state(of: Scene.id) == .downloading(received: 200_000, total: Int64(scene.body.count), isPaused: true))
    }

    /// A second copy of the app with the same folder removes the model while the first is downloading it: the
    /// file the first is writing is not taken from under it.
    @Test func removingInAnotherCopyLeavesTheDownloadOfTheFirstAlone() async throws {
        let scene = try await Scene()
        defer { scene.close() }
        let library = scene.library()
        await downloadUpTo(200_000, scene, library)
        let other = scene.library()
        do {
            try await other.delete(Scene.id)
            Issue.record("the other copy removed a download that is under way")
        } catch let failure as ModelFailure {
            #expect(failure.message.contains("Another copy"))
        }
        #expect(scene.hasPartial && scene.partialBytes == 200_000)
        scene.server.set { $0.stallAt = nil }
        // Its own download it removes as ever.
        try await library.delete(Scene.id)
        #expect(!scene.hasPartial && !scene.hasFile)
    }

    @Test func aPartThatIsRemovedWhileItIsWrittenIsSaidAndNotCalledDamaged() async throws {
        let scene = try await Scene()
        defer { scene.close() }
        let library = scene.library()
        await downloadUpTo(200_000, scene, library)
        let changes = library.changes()
        // Put in the Trash, as far as the download can tell: the file is elsewhere under another name.
        try FileManager.default.moveItem(at: scene.partial, to: scene.root.appendingPathComponent("in the trash"))
        scene.server.goOn()
        let states = await statesToTheEnd(changes)
        guard case .failed(.other(let text), received: 0) = states.last else { Issue.record("\(String(describing: states.last))"); return }
        #expect(text.contains("removed"))
        #expect(!states.contains(.verifying) && !scene.hasFile && !scene.hasPartial)
        // The next start is a new download, and a whole one.
        let again = await download(library)
        #expect(again.last == .ready && scene.ranges.last == .some(nil))
        #expect(try Data(contentsOf: scene.file) == scene.body)
    }

    @Test func aResumeAsksForTheRestOfTheVersionItHasTheBeginningOf() async throws {
        let scene = try await Scene()
        defer { scene.close() }
        scene.server.set { $0.validator = "first"; $0.dropAt = 150_000 }
        let states = await download(scene.library(retries: 2))
        #expect(states.last == .ready)
        #expect(scene.server.requests.map { $0.headers["if-range"] } == [nil, "\"first\""])
    }

    @Test func aResumeInALaterRunOfAnotherVersionOnTheServerBeginsAgain() async throws {
        let scene = try await Scene()
        defer { scene.close() }
        scene.server.set { $0.validator = "first" }
        let library = scene.library()
        await downloadUpTo(200_000, scene, library)
        await library.pause(Scene.id)
        // The server's file is another version now (here: called another one); a new launch takes the download up.
        scene.server.set { $0.validator = "second" }
        let states = await download(scene.library())
        #expect(states.last == .ready)
        #expect(scene.server.requests.last?.headers["if-range"] == "\"first\"" && scene.server.requests.last?.range == "bytes=200000-")
        // The whole file came, from its first byte.
        #expect(states.contains { if case .downloading(let received, _, _) = $0 { return received < 200_000 } else { return false } })
        #expect(try Data(contentsOf: scene.file) == scene.body)
    }

    @Test func aRemovalRightBehindAPauseWaitsForTheDownloadToLetGo() async throws {
        // (Pause, and Remove while the pause is still stopping the transfer: several times, for the moment is short.)
        for _ in 0..<25 {
            let scene = try await Scene()
            defer { scene.close() }
            let library = scene.library()
            await downloadUpTo(200_000, scene, library)
            let pausing = Task { await library.pause(Scene.id) }
            while library.hasTransfer(Scene.id) { await Task.yield() }
            do { try await library.delete(Scene.id) } catch { Issue.record("the removal failed: \((error as? ModelFailure)?.message ?? "\(error)")") }
            await pausing.value
            #expect(!scene.hasPartial && !scene.hasFile)
            #expect(await library.state(of: Scene.id) == .notDownloaded)
        }
    }

    @Test func twoDownloadsOfOneModelAreOne() async throws {
        let scene = try await Scene()
        defer { scene.close() }
        let library = scene.library()
        await downloadUpTo(200_000, scene, library)
        // A second click, and a second copy of the app with the same folder.
        await library.download(Scene.id)
        #expect(scene.server.requests.count == 1)
        let other = await download(scene.library())
        guard case .failed(.other(let text), received: 200_000) = other.last else { Issue.record("\(String(describing: other.last))"); return }
        #expect(text.contains("Another copy") && scene.server.requests.count == 1 && scene.partialBytes == 200_000)
        await library.pause(Scene.id)
        #expect(await download(library).last == .ready)
    }
}

/// The same against the real host, once and by hand: `DUCKDB_APP_DOWNLOAD_CHECK=<model id>`
/// downloads that catalogue model into a scratch home (the library the app makes for a
/// home, so the folder is `<home>/Library/Application Support/DuckDB/Models`), pauses once,
/// goes away once as at a quit and is taken up by a new library, lets it verify, and
/// removes everything. `DUCKDB_APP_DOWNLOAD_CHECK_MINUTES` (20) is how long it may take.
/// Without the variable nothing here touches the network.
@Suite struct DownloadingFromTheRealHost {
    static let wanted = ProcessInfo.processInfo.environment["DUCKDB_APP_DOWNLOAD_CHECK"] ?? ""

    private func note(_ text: String) { print("download check: " + text) }

    @Test(.enabled(if: !wanted.isEmpty)) func aCatalogueModelIsFetchedPausedTakenUpAgainAndVerified() async throws {
        let model = try #require(LlamaCatalogue.models.first { $0.entry.id == Self.wanted })
        let total = model.entry.downloadBytes
        let minutes = Double(ProcessInfo.processInfo.environment["DUCKDB_APP_DOWNLOAD_CHECK_MINUTES"] ?? "") ?? 20
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("duckdb-download-check-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let began = Date()
        let deadline = began.addingTimeInterval(minutes * 60)
        func seconds() -> String { String(format: "%.0f s", Date().timeIntervalSince(began)) }
        func library() -> LlamaModelLibrary { LlamaRuntime.library(home: home.path, environment: [:]) }
        func partialBytes(_ library: LlamaModelLibrary) -> Int64 { LlamaModelDownload.size(of: LlamaModelDownload.partialFile(of: model, in: library.directory)) }

        /// Follows the download until it has this many bytes, or ends. `nil`: the time is up.
        func follow(_ library: LlamaModelLibrary, _ changes: AsyncStream<ModelChange>, until bytes: Int64) async -> (last: ModelState, least: Int64)? {
            var least = Int64.max
            for await change in changes {
                if case .downloading(let received, _, false) = change.state {
                    least = min(least, received)
                    if received >= bytes { return (change.state, least) }
                } else if change.state != .verifying {
                    return (change.state, least)
                }
                if Date() > deadline { return nil }
            }
            return nil
        }

        // 1. From nothing to the first pause.
        var current = library()
        note("\(model.entry.name), \(ByteText.size(total)), from \(model.url.absoluteString), into \(current.directory.path)")
        #expect(await current.state(of: model.entry.id) == .notDownloaded)
        var changes = current.changes()
        await current.download(model.entry.id)
        let firstStop = min(total / 4, 150_000_000)
        guard let first = await follow(current, changes, until: firstStop) else {
            _ = try? await current.delete(model.entry.id)
            Issue.record("the time (\(minutes) minutes) was up before the first \(ByteText.size(firstStop))")
            return
        }
        guard case .downloading = first.last else { Issue.record("ended early: \(first.last)"); return }
        await current.pause(model.entry.id)
        let paused = partialBytes(current)
        note("paused at \(paused) bytes after \(seconds())")
        #expect(await current.state(of: model.entry.id) == .downloading(received: paused, total: total, isPaused: true) && paused >= firstStop)

        // 2. Resume: the host must answer the range, so the count goes on from the pause and never falls below it.
        changes = current.changes()
        await current.download(model.entry.id)
        let secondStop = min(total / 2, paused + 250_000_000)
        guard let second = await follow(current, changes, until: secondStop) else {
            _ = try? await current.delete(model.entry.id)
            Issue.record("the time was up after the first resume")
            return
        }
        #expect(second.least == paused, "the resume began at \(second.least), not at \(paused): the host did not answer the range")
        guard case .downloading = second.last else { Issue.record("ended early: \(second.last)"); return }

        // 3. The app goes away (what a quit calls), and the next launch knows only the partial file.
        LlamaDownloads.cancelAllForExit()
        await current.waitForDownload(model.entry.id)
        let left = partialBytes(current)
        note("gone at \(left) bytes after \(seconds())")
        current = library()
        #expect(await current.state(of: model.entry.id) == .downloading(received: left, total: total, isPaused: true) && left >= secondStop)
        changes = current.changes()
        await current.download(model.entry.id)
        guard let third = await follow(current, changes, until: .max) else {
            let got = partialBytes(current)
            _ = try? await current.delete(model.entry.id)
            Issue.record("the time (\(minutes) minutes) was up at \(got) of \(total) bytes")
            return
        }
        note("ended \(third.last) after \(seconds()); the second resume began at \(third.least)")
        #expect(third.least == left && third.last == .ready)
        let file = try #require(current.modelFile(for: model.entry.id)?.file)
        #expect(LlamaModelDownload.size(of: file) == total && LlamaModelLibrary.sha256(of: file) == model.sha256)
        #expect(file.path.hasPrefix(home.path) && partialBytes(current) == 0)
        try await current.delete(model.entry.id)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
}
#endif
