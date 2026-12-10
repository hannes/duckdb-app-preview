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
        // The 9B is what is offered from 16 GB up; nothing is offered below.
        for gigabytes: UInt64 in [16, 24, 32, 48, 64] { #expect(ModelChoice.recommended(among: entries, physicalMemory: gigabytes << 30)?.id == "qwen3.5-9b") }
        #expect(ModelChoice.recommended(among: entries, physicalMemory: 8 << 30) == nil)
        #expect(ModelChoice.isBelowMinimum(try #require(entries.first { $0.id == "qwen3.5-4b" })))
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
