// Downloading a model, where there is no Network.framework for the server of DownloadTests.swift
// (Linux): the real library against Python's own file server on 127.0.0.1, into a scratch
// folder. That server knows no ranges, so this is the path of a whole file: fetched, hashed
// as it arrives, put under its name; and other bytes than the catalogue's refused. The Mac
// runs it too. Resuming, pausing and the rest are in DownloadTests.swift.
import Assistant
@testable import AssistantLlama
import Foundation
import Testing
#if canImport(CryptoKit)
import CryptoKit
#else
import SHA256Fallback
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private final class FileServer: @unchecked Sendable {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("assistant-llama-fetch-\(UUID().uuidString)", isDirectory: true)
    var served: URL { root.appendingPathComponent("served", isDirectory: true) }
    var models: URL { root.appendingPathComponent("Models", isDirectory: true) }
    let port: Int
    private let process = Process()

    init() async throws {
        port = try #require(LlamaHelper.freePort())
        try FileManager.default.createDirectory(at: served, withIntermediateDirectories: true)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", "-m", "http.server", String(port), "--bind", "127.0.0.1", "--directory", served.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        // It answers when it is up (a file that is not there: 404).
        let up = await waitUntil(20) { [port] in
            await withCheckedContinuation { continuation in
                URLSession.shared.dataTask(with: URL(string: "http://127.0.0.1:\(port)/nothing")!) { _, response, _ in continuation.resume(returning: response != nil) }.resume()
            }
        }
        try #require(up, "python3 -m http.server did not start")
    }

    func close() {
        // (Killed, not asked: a child of a test runner on Linux may have SIGTERM blocked.)
        kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
        try? FileManager.default.removeItem(at: root)
    }

    /// A catalogue of one model whose file is `bytes`, and a library that fetches it from here.
    func library(for bytes: Data, serving: Data) throws -> (LlamaModelLibrary, LlamaCatalogueModel) {
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let model = LlamaCatalogueModel(entry: ModelEntry(id: "small-1b", name: "Small 1B", publisher: "Test", licence: "Apache 2.0", downloadBytes: Int64(bytes.count),
                                                          memoryBytes: 1 << 30, recommendedTier: .gb16, contextTokens: 4_096),
                                        repository: "test/Small-1B-GGUF", commit: "abc", file: "Small-1B-Q4_K_M.gguf", sha256: hash)
        try serving.write(to: served.appendingPathComponent(model.file))
        var settings = LlamaDownloadSettings()
        settings.address = { [port] in URL(string: "http://127.0.0.1:\(port)/\($0.file)")! }
        settings.freeSpace = { _ in nil }
        settings.retries = 0
        settings.retryDelay = 0
        return (LlamaModelLibrary(directory: models, catalogue: [model], downloadSettings: settings), model)
    }
}

private func weights(_ count: Int, seed: UInt64) -> Data {
    var data = Data("GGUF".utf8)
    data.append(contentsOf: [3, 0, 0, 0])
    var state = seed
    while data.count < count {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        data.append(UInt8(truncatingIfNeeded: state >> 33))
    }
    return data
}

@Suite struct AModelIsFetchedEverywhere {
    @Test func aWholeFileIsFetchedCheckedAndPutUnderItsName() async throws {
        let server = try await FileServer()
        defer { server.close() }
        let body = weights(600_000, seed: 42)
        let (library, model) = try server.library(for: body, serving: body)
        await library.download(model.entry.id)
        await library.waitForDownload(model.entry.id)
        #expect(await library.state(of: model.entry.id) == .ready)
        let file = server.models.appendingPathComponent(model.file)
        #expect(try Data(contentsOf: file) == body)
        #expect(!FileManager.default.fileExists(atPath: file.path + ".partial"))
        #expect(library.modelFile(for: model.entry.id)?.file.lastPathComponent == model.file)
    }

    @Test func otherBytesThanTheCataloguesAreRefusedAndNothingIsKept() async throws {
        let server = try await FileServer()
        defer { server.close() }
        let body = weights(600_000, seed: 42)
        let (library, model) = try server.library(for: body, serving: weights(600_000, seed: 7))
        await library.download(model.entry.id)
        await library.waitForDownload(model.entry.id)
        #expect(await library.state(of: model.entry.id) == .failed(.verification, received: 0))
        let file = server.models.appendingPathComponent(model.file)
        #expect(!FileManager.default.fileExists(atPath: file.path) && !FileManager.default.fileExists(atPath: file.path + ".partial"))
    }
}
