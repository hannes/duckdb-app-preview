// The models on this Mac: the catalogue as it was measured, files that are found where they
// are (the app's folder, a development folder, a symbolic link), Import… with its checks,
// and deleting. The download has its own tests (DownloadTests.swift).
import Assistant
@testable import AssistantLlama
#if canImport(CryptoKit)
import CryptoKit
#else
import SHA256Fallback
#endif
import Foundation
import Testing
import Workbench

private struct Folders {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("assistant-llama-library-\(UUID().uuidString)", isDirectory: true)
    var own: URL { root.appendingPathComponent("Models", isDirectory: true) }
    var development: URL { root.appendingPathComponent("development", isDirectory: true) }
    var elsewhere: URL { root.appendingPathComponent("elsewhere", isDirectory: true) }
    init() throws {
        for folder in [own, development, elsewhere] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    }
    func remove() { try? FileManager.default.removeItem(at: root) }

    /// A file that is a GGUF file as far as its first bytes go.
    @discardableResult func gguf(_ url: URL, payload: String = "weights") throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var data = Data("GGUF".utf8)
        data.append(contentsOf: [3, 0, 0, 0])
        data.append(Data(payload.utf8))
        try data.write(to: url)
        return url
    }

    /// A catalogue of one small model whose file is the one `gguf` writes.
    func catalogue(payload: String = "weights") -> [LlamaCatalogueModel] {
        var data = Data("GGUF".utf8)
        data.append(contentsOf: [3, 0, 0, 0])
        data.append(Data(payload.utf8))
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return [LlamaCatalogueModel(entry: ModelEntry(id: "small-1b", name: "Small 1B", publisher: "Test", licence: "Apache 2.0", downloadBytes: Int64(data.count), memoryBytes: 1 << 30,
                                                      recommendedTier: .gb16, contextTokens: 4_096),
                                    repository: "test/Small-1B-GGUF", commit: "abc", file: "Small-1B-Q4_K_M.gguf", sha256: hash)]
    }
}

@Suite struct TheModelsOnThisMac {
    @Test func theCatalogueIsWhatWasMeasured() throws {
        let nine = try #require(LlamaCatalogue.models.first { $0.entry.id == "qwen3.5-9b" })
        #expect(nine.file == "Qwen3.5-9B-Q4_K_M.gguf" && nine.entry.downloadBytes == 5_680_522_464 && nine.entry.recommendedTier == .gb16)
        #expect(nine.sha256 == "03b74727a860a56338e042c4420bb3f04b2fec5734175f4cb9fa853daf52b7e8")
        #expect(nine.url.absoluteString == "https://huggingface.co/unsloth/Qwen3.5-9B-GGUF/resolve/3885219b6810b007914f3a7950a8d1b469d598a5/Qwen3.5-9B-Q4_K_M.gguf")
        let entries = LlamaCatalogue.models.map(\.entry)
        #expect(Set(entries.map(\.id)).count == entries.count && LlamaCatalogue.models.allSatisfy { $0.sha256.count == 64 })
        #expect(ModelChoice.isBelowMinimum(try #require(entries.first { $0.id == "qwen3.5-4b" })))
        // The larger ones, as they were fetched and hashed for the measurement.
        let middle = try #require(LlamaCatalogue.models.first { $0.entry.id == "qwen3.5-27b" })
        #expect(middle.file == "Qwen3.5-27B-Q4_K_M.gguf" && middle.entry.downloadBytes == 16_740_812_704 && middle.entry.recommendedTier == .gb32 && middle.entry.contextTokens == 16_384)
        #expect(middle.sha256 == "84b5f7f112156d63836a01a69dc3f11a6ba63b10a23b8ca7a7efaf52d5a2d806")
        #expect(middle.url.absoluteString == "https://huggingface.co/unsloth/Qwen3.5-27B-GGUF/resolve/3221f178a6b842d04f1fb42f1c413534adcc0a6a/Qwen3.5-27B-Q4_K_M.gguf")
        let large = try #require(LlamaCatalogue.models.first { $0.entry.id == "qwen3.5-35b-a3b" })
        #expect(large.file == "Qwen3.5-35B-A3B-Q4_K_M.gguf" && large.entry.downloadBytes == 22_016_023_168 && large.entry.recommendedTier == .gb48)
        #expect(large.sha256 == "3b46d1066bc91cc2d613e3bc22ce691dd77e6f0d33c9060690d24ce6de494375")
        #expect(large.url.absoluteString == "https://huggingface.co/unsloth/Qwen3.5-35B-A3B-GGUF/resolve/bc014a17be43adabd7066b7a86075ff935c6a4e2/Qwen3.5-35B-A3B-Q4_K_M.gguf")
        // What a model needs is never less than its file (the weights are in memory while it answers), and all are Apache 2.0.
        for entry in entries { #expect(entry.memoryBytes > entry.downloadBytes && entry.licence == "Apache 2.0" && !entry.summary.isEmpty, "\(entry.id)") }
    }

    /// Which model the start page offers, by the memory of the Mac: the 9B from 16 GB, as it always was; the 27B from
    /// 32 GB; the 35B-A3B from 48 GB; nothing below 16 GB.
    @Test func eachMemorySizeIsOfferedItsModel() {
        let entries = LlamaCatalogue.models.map(\.entry)
        let offered: [(UInt64, String?)] = [(8, nil), (16, "qwen3.5-9b"), (18, "qwen3.5-9b"), (24, "qwen3.5-9b"), (32, "qwen3.5-27b"), (36, "qwen3.5-27b"),
                                            (48, "qwen3.5-35b-a3b"), (64, "qwen3.5-35b-a3b"), (96, "qwen3.5-35b-a3b"), (128, "qwen3.5-35b-a3b")]
        for (gigabytes, id) in offered {
            // (A Mac reports a little less than it is sold as.)
            for memory in [gigabytes << 30, (gigabytes << 30) - 200_000_000] {
                #expect(ModelChoice.recommended(among: entries, physicalMemory: memory)?.id == id, "\(gigabytes) GB")
            }
        }
        // What is offered leaves the system its share: at most two thirds of the memory of the smallest Mac it is offered on.
        for entry in entries where !ModelChoice.isBelowMinimum(entry) {
            #expect(Double(entry.memoryBytes) <= Double(UInt64(entry.recommendedTier.rawValue) << 30) * 2 / 3, "\(entry.id) on \(entry.recommendedTier.title)")
        }
    }

    /// The list: a Mac with 16 or 24 GB is shown what it was shown before there were larger models; from 32 GB all of them, the 9B among them.
    @Test func theListOfAMacHasTheLargerModelsOnlyWhereTheyRun() async throws {
        let folders = try Folders()
        defer { folders.remove() }
        func listed(_ gigabytes: UInt64) async -> [String] { await LlamaModelLibrary(directory: folders.own, physicalMemory: gigabytes << 30).entries().map(\.id) }
        for gigabytes: UInt64 in [8, 16, 24] { #expect(await listed(gigabytes) == ["qwen3.5-9b", "qwen3.5-4b"], "\(gigabytes) GB") }
        for gigabytes: UInt64 in [32, 36, 48, 64] { #expect(await listed(gigabytes) == ["qwen3.5-35b-a3b", "qwen3.5-27b", "qwen3.5-9b", "qwen3.5-4b"], "\(gigabytes) GB") }
        // A download of a larger model that was begun (on another Mac's disk, say) is listed, so that it can be given up.
        let model = try #require(LlamaCatalogue.models.first { $0.entry.id == "qwen3.5-27b" })
        try Data("GGUF and some".utf8).write(to: LlamaModelDownload.partialFile(of: model, in: folders.own))
        let small = LlamaModelLibrary(directory: folders.own, physicalMemory: 16 << 30)
        #expect(await small.entries().map(\.id) == ["qwen3.5-27b", "qwen3.5-9b", "qwen3.5-4b"])
        #expect(await small.state(of: "qwen3.5-27b") == .downloading(received: 13, total: 16_740_812_704, isPaused: true))
        try await small.delete("qwen3.5-27b")
        #expect(await small.entries().map(\.id) == ["qwen3.5-9b", "qwen3.5-4b"])
    }

    @Test func aFileInAnyOfTheFoldersMakesItsModelReady() async throws {
        let folders = try Folders()
        defer { folders.remove() }
        let library = LlamaModelLibrary(directory: folders.own, readOnlyDirectories: [folders.development], catalogue: folders.catalogue())
        #expect(await library.state(of: "small-1b") == .notDownloaded && !library.hasReadyModel && library.modelFile(for: "small-1b") == nil)
        // As the experiment keeps them: a folder per model. And a projector file is not a model.
        let file = try folders.gguf(folders.development.appendingPathComponent("small-1b/Small-1B-Q4_K_M.gguf"))
        try folders.gguf(folders.development.appendingPathComponent("small-1b/mmproj-Small-1B.gguf"))
        let entries = await library.entries()
        #expect(entries.map(\.id) == ["small-1b"])
        #expect(await library.state(of: "small-1b") == .ready && library.hasReadyModel)
        #expect(library.modelFile(for: "small-1b") == LlamaModelFile(id: "small-1b", name: "Small 1B", file: file, contextTokens: 4_096))
    }

    @Test func aSymbolicLinkAndASingleFileAreFollowedAndOtherFilesAreListedAsImported() async throws {
        let folders = try Folders()
        defer { folders.remove() }
        let real = try folders.gguf(folders.elsewhere.appendingPathComponent("Small-1B-Q4_K_M.gguf"))
        try FileManager.default.createSymbolicLink(at: folders.own.appendingPathComponent("Small-1B-Q4_K_M.gguf"), withDestinationURL: real)
        let other = try folders.gguf(folders.elsewhere.appendingPathComponent("My-Own-7B.gguf"), payload: "other weights")
        // The name of a catalogue model with other contents (another size) is not that model.
        try folders.gguf(folders.development.appendingPathComponent("Small-1B-Q4_K_M.gguf"), payload: "something else entirely")
        let library = LlamaModelLibrary(directory: folders.own, readOnlyDirectories: [folders.development], files: [other], catalogue: folders.catalogue())
        let entries = await library.entries()
        #expect(entries.map(\.id) == ["small-1b", "file-small-1b-q4_k_m", "file-my-own-7b"])
        #expect(entries[2].isImported && entries[2].name == "My-Own-7B" && entries[2].contextTokens == LlamaModelLibrary.importedContextTokens)
        #expect(await library.state(of: "file-my-own-7b") == .ready && library.modelFile(for: "file-my-own-7b")?.file == other)
        #expect(library.modelFile(for: "small-1b")?.file.lastPathComponent == "Small-1B-Q4_K_M.gguf")
    }

    @Test func importCopiesAGGUFFileIntoTheAppsFolder() async throws {
        let folders = try Folders()
        defer { folders.remove() }
        let library = LlamaModelLibrary(directory: folders.own, catalogue: folders.catalogue())
        let changes = library.changes()
        let source = try folders.gguf(folders.elsewhere.appendingPathComponent("My-Own-7B.gguf"), payload: "other weights")
        let entry = try await library.importModel(at: source)
        #expect(entry.id == "file-my-own-7b" && entry.isImported && entry.downloadBytes == 21)
        #expect(FileManager.default.contentsEqual(atPath: source.path, andPath: folders.own.appendingPathComponent("My-Own-7B.gguf").path))
        #expect(await library.state(of: entry.id) == .ready)
        var seen: ModelChange?
        for await change in changes { seen = change; break }
        #expect(seen == ModelChange(id: "file-my-own-7b", state: .ready, listChanged: true))
        // A catalogue model's file is recognised, and checked against the catalogue's hash.
        let known = try await library.importModel(at: try folders.gguf(folders.elsewhere.appendingPathComponent("Small-1B-Q4_K_M.gguf")))
        #expect(known.id == "small-1b" && !known.isImported)
        #expect(await library.state(of: "small-1b") == .ready)
        // Deleting removes the copy, never the original.
        try await library.delete("file-my-own-7b")
        #expect(await library.entries().map(\.id) == ["small-1b"])
        #expect(FileManager.default.fileExists(atPath: source.path) && !FileManager.default.fileExists(atPath: folders.own.appendingPathComponent("My-Own-7B.gguf").path))
    }

    /// A file named like an installed model, with other contents: it is refused, and the installed model is as it was.
    @Test func aWrongFileNamedLikeAnInstalledModelLeavesThatModelReady() async throws {
        let folders = try Folders()
        defer { folders.remove() }
        let library = LlamaModelLibrary(directory: folders.own, catalogue: folders.catalogue(payload: "the real weights"))
        let good = try folders.gguf(folders.elsewhere.appendingPathComponent("Small-1B-Q4_K_M.gguf"), payload: "the real weights")
        _ = try await library.importModel(at: good)
        #expect(await library.state(of: "small-1b") == .ready)
        let other = folders.elsewhere.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let wrong = try folders.gguf(other.appendingPathComponent("Small-1B-Q4_K_M.gguf"), payload: "the fake weights")
        await #expect(throws: ModelFailure.self) { try await library.importModel(at: wrong) }
        #expect(await library.state(of: "small-1b") == .ready)
        #expect(FileManager.default.contentsEqual(atPath: good.path, andPath: folders.own.appendingPathComponent("Small-1B-Q4_K_M.gguf").path))
    }

    /// A copy that was cut short (the app ended under it) is under a name of its own: never a model, and gone with the next import.
    @Test func aCopyThatWasCutShortIsNoModel() async throws {
        let folders = try Folders()
        defer { folders.remove() }
        let library = LlamaModelLibrary(directory: folders.own, catalogue: folders.catalogue())
        try FileManager.default.createDirectory(at: folders.own, withIntermediateDirectories: true)
        let leftover = folders.own.appendingPathComponent(".My-Own-7B.gguf.importing")
        try Data("GGUF half of".utf8).write(to: leftover)
        library.scan()
        #expect(await library.entries().allSatisfy { $0.id != "file-my-own-7b" })
        let source = try folders.gguf(folders.elsewhere.appendingPathComponent("My-Own-7B.gguf"), payload: "other weights")
        _ = try await library.importModel(at: source)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folders.own.path) == ["My-Own-7B.gguf"])
        // Imported once more over itself: the one that is there is replaced whole.
        _ = try await library.importModel(at: source)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folders.own.path) == ["My-Own-7B.gguf"])
        #expect(FileManager.default.contentsEqual(atPath: source.path, andPath: folders.own.appendingPathComponent("My-Own-7B.gguf").path))
    }

    @Test func whatIsNoModelFileIsRefused() async throws {
        let folders = try Folders()
        defer { folders.remove() }
        let library = LlamaModelLibrary(directory: folders.own, catalogue: folders.catalogue(payload: "the real weights"))
        let text = folders.elsewhere.appendingPathComponent("notes.txt")
        try Data("hello".utf8).write(to: text)
        await #expect(throws: ModelFailure.unreadable("it is not a GGUF file.")) { try await library.importModel(at: text) }
        let fake = folders.elsewhere.appendingPathComponent("fake.gguf")
        try Data("NOPE and more".utf8).write(to: fake)
        await #expect(throws: ModelFailure.unreadable("it is not a GGUF file.")) { try await library.importModel(at: fake)  }
        // The catalogue's name and size with other contents: the checksum says so.
        let wrong = try folders.gguf(folders.elsewhere.appendingPathComponent("Small-1B-Q4_K_M.gguf"), payload: "the fake weights")
        do {
            _ = try await library.importModel(at: wrong)
            Issue.record("a file with the wrong checksum was imported")
        } catch let failure as ModelFailure {
            #expect(failure.message.contains("checksum does not match"))
        }
        #expect((try? FileManager.default.contentsOfDirectory(atPath: folders.own.path)) ?? [] == [])
        #expect(await library.entries().map(\.id) == ["small-1b"])
    }

    @Test func aFileOutsideTheAppsFolderIsNeverDeleted() async throws {
        let folders = try Folders()
        defer { folders.remove() }
        let file = try folders.gguf(folders.development.appendingPathComponent("Small-1B-Q4_K_M.gguf"))
        let library = LlamaModelLibrary(directory: folders.own, readOnlyDirectories: [folders.development], catalogue: folders.catalogue())
        do {
            try await library.delete("small-1b")
            Issue.record("deleted a file of a folder that is only read")
        } catch let failure as ModelFailure {
            #expect(failure.message.contains(file.path))
        }
        #expect(FileManager.default.fileExists(atPath: file.path) && library.modelFile(for: "small-1b") != nil)
    }

    @Test func theRuntimeLooksWhereItSays() throws {
        let folders = try Folders()
        defer { folders.remove() }
        let file = try folders.gguf(folders.elsewhere.appendingPathComponent("My-Own-7B.gguf"))
        let library = LlamaRuntime.library(home: folders.root.path, environment: ["DUCKDB_APP_MODELS_DIR": folders.development.path, "DUCKDB_APP_MODEL_PATH": file.path])
        #if canImport(Darwin)
        #expect(library.directory.path == folders.root.path + "/Library/Application Support/DuckDB/Models")
        #else
        #expect(library.directory.path == folders.root.path + "/.local/share/duckdb-app/Models")
        #endif
        #expect(library.readOnlyDirectories == [folders.development] && library.files == [file] && library.modelFile(for: "file-my-own-7b")?.file == file)
        #expect(LlamaRuntime.helper(environment: ["DUCKDB_APP_LLAMA_SERVER": Rig.fake.path]) == Rig.fake)
    }
}

/// The list of models as the window shows it (the same model the window has), over the files that are really there.
@Suite @MainActor struct TheListOfModelsOverTheFiles {
    private func settings() -> AskSettings {
        let name = "assistant-llama-list-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: name)!
        store.removePersistentDomain(forName: name)
        return AskSettings(store: store)
    }
    private func loaded(_ library: LlamaModelLibrary, _ settings: AskSettings) async -> ModelSetupModel {
        let setup = ModelSetupModel(library: library, settings: settings)
        await setup.reload()
        return setup
    }

    /// The memory sizes between and beyond the steps: what is offered, listed and said, and nothing fails at none or at an absurd amount.
    @Test func oddMemorySizesAreOfferedAndListedByTheSameRule() async throws {
        let folders = try Folders()
        defer { folders.remove() }
        let entries = LlamaCatalogue.models.map(\.entry)
        let cases: [(UInt64, String?, [String])] = [
            (0, nil, ["qwen3.5-9b", "qwen3.5-4b"]), (12 << 30, nil, ["qwen3.5-9b", "qwen3.5-4b"]),
            (18 << 30, "qwen3.5-9b", ["qwen3.5-9b", "qwen3.5-4b"]), (24 << 30, "qwen3.5-9b", ["qwen3.5-9b", "qwen3.5-4b"]),
            (36 << 30, "qwen3.5-27b", ["qwen3.5-35b-a3b", "qwen3.5-27b", "qwen3.5-9b", "qwen3.5-4b"]),
            (40 << 30, "qwen3.5-27b", ["qwen3.5-35b-a3b", "qwen3.5-27b", "qwen3.5-9b", "qwen3.5-4b"]),
            (96 << 30, "qwen3.5-35b-a3b", ["qwen3.5-35b-a3b", "qwen3.5-27b", "qwen3.5-9b", "qwen3.5-4b"]),
            (128 << 30, "qwen3.5-35b-a3b", ["qwen3.5-35b-a3b", "qwen3.5-27b", "qwen3.5-9b", "qwen3.5-4b"]),
            (.max, "qwen3.5-35b-a3b", ["qwen3.5-35b-a3b", "qwen3.5-27b", "qwen3.5-9b", "qwen3.5-4b"]),
        ]
        for (memory, offered, listed) in cases {
            #expect(ModelChoice.recommended(among: entries, physicalMemory: memory)?.id == offered, "\(memory)")
            let setup = await loaded(LlamaModelLibrary(directory: folders.own, physicalMemory: memory), settings())
            #expect(setup.rows.map(\.id) == listed && setup.offer?.id == offered && setup.activeModel == nil, "\(memory): \(setup.rows.map(\.id))")
            // Whatever is offered can run, and what cannot run cannot be downloaded.
            #expect(setup.rows.allSatisfy { !$0.isRecommended || $0.fits }, "\(memory)")
            #expect((setup.smallMacNote != nil) == (offered == nil) && !setup.memoryLine.isEmpty, "\(memory): \(setup.smallMacNote ?? "")")
        }
        #expect(await loaded(LlamaModelLibrary(directory: folders.own, physicalMemory: 12 << 30), settings()).smallMacNote
                == "This Mac has 12 GB of memory. The models that answer reliably need 16 GB or more, so none is offered here. The SQL editor and the terminal work as always.")
    }

    /// Part of a larger model's download on a Mac the model cannot run on: it is listed so that it can be given up,
    /// not so that the rest of 22 GB is fetched. Given up, it is gone from the list.
    @Test func aBegunDownloadOfAModelThatCannotRunHereCanOnlyBeGivenUp() async throws {
        let folders = try Folders()
        defer { folders.remove() }
        let model = try #require(LlamaCatalogue.models.first { $0.entry.id == "qwen3.5-35b-a3b" })
        let partial = LlamaModelDownload.partialFile(of: model, in: folders.own)
        try Data("GGUF and some".utf8).write(to: partial)
        var download = LlamaDownloadSettings()
        download.address = { _ in URL(string: "http://127.0.0.1:9/never")! }
        download.retries = 0
        let library = LlamaModelLibrary(directory: folders.own, physicalMemory: 16 << 30, downloadSettings: download)
        let setup = await loaded(library, settings())
        setup.start()
        let row = try #require(setup.rows.first { $0.id == model.entry.id })
        #expect(!row.fits && row.state == .downloading(received: 13, total: model.entry.downloadBytes, isPaused: true))
        #expect(row.status == "Needs more memory than this Mac has. 1 KB of its download are kept." && !row.canDownload, "\(row.status)")
        #expect(setup.rows.first { $0.id == "qwen3.5-9b" }?.canDownload == true)
        setup.download(model.entry.id)
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(!library.hasTransfer(model.entry.id) && setup.rows.first { $0.id == model.entry.id }?.state == row.state)
        await setup.delete(model.entry.id)
        for _ in 0..<200 where setup.rows.contains(where: { $0.id == model.entry.id }) { try await Task.sleep(nanoseconds: 5_000_000) }
        #expect(setup.rows.map(\.id) == ["qwen3.5-9b", "qwen3.5-4b"] && !FileManager.default.fileExists(atPath: partial.path))
    }

    /// The chosen model's file is taken away while the app runs (in the Finder), or the chosen model is one this
    /// version no longer has: looked at again, the list says so, and the choice falls to a model that is there, or to none.
    @Test func aChosenModelWhoseFileIsGoneIsNoLongerInUse() async throws {
        let folders = try Folders()
        defer { folders.remove() }
        let file = try folders.gguf(folders.own.appendingPathComponent("Small-1B-Q4_K_M.gguf"))
        let library = LlamaModelLibrary(directory: folders.own, catalogue: folders.catalogue())
        let kept = settings()
        let setup = await loaded(library, kept)
        #expect(setup.activeModel?.id == "small-1b" && kept.chosenModel == "small-1b" && setup.rows.first?.status == "In use")
        try FileManager.default.removeItem(at: file)
        #expect(library.modelFile(for: "small-1b") == nil)
        await setup.reload()
        #expect(setup.activeModel == nil && kept.chosenModel == nil && setup.rows.first?.state == .notDownloaded && setup.offer?.id == "small-1b")
        // A choice of a model that is not in the catalogue any more, with another one ready: that one answers.
        try folders.gguf(file)
        kept.chosenModel = "a-model-of-an-earlier-version"
        let later = await loaded(library, kept)
        #expect(later.activeModel?.id == "small-1b" && kept.chosenModel == "small-1b")
        // And with none ready: no model, no stored choice, the offer.
        try FileManager.default.removeItem(at: file)
        kept.chosenModel = "a-model-of-an-earlier-version"
        let none = await loaded(library, kept)
        #expect(none.activeModel == nil && kept.chosenModel == nil && none.offer?.id == "small-1b")
    }
}
