// Archives are unpacked into the app's own folder, behind guards (Sources/Workbench/Ask/AskArchive.swift).
import Assistant
import DuckDBEngine
import Foundation
import Testing
@testable import Workbench

/// A zip file made by hand, entries stored as they are: for names no tool would write ("../x").
private func storedZip(_ entries: [(name: String, data: Data)]) -> Data {
    func le16(_ value: Int) -> [UInt8] { [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)] }
    func le32(_ value: Int) -> [UInt8] { (0..<4).map { UInt8((value >> ($0 * 8)) & 0xFF) } }
    func crc32(_ data: Data) -> Int {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
        }
        return Int(crc ^ 0xFFFF_FFFF)
    }
    var out = Data(), central = Data()
    for entry in entries {
        let name = Array(entry.name.utf8), offset = out.count, crc = crc32(entry.data)
        let common = le16(20) + le16(0) + le16(0) + le16(0) + le16(0x21) + le32(crc) + le32(entry.data.count) + le32(entry.data.count) + le16(name.count) + le16(0)
        out.append(contentsOf: [0x50, 0x4B, 0x03, 0x04] + common + name)
        out.append(entry.data)
        central.append(contentsOf: [0x50, 0x4B, 0x01, 0x02] + le16(20) + common + le16(0) + le16(0) + le16(0) + le32(0) + le32(offset) + name)
    }
    let start = out.count
    out.append(central)
    out.append(contentsOf: [0x50, 0x4B, 0x05, 0x06] + le16(0) + le16(0) + le16(entries.count) + le16(entries.count) + le32(central.count) + le32(start) + le16(0))
    return out
}

@discardableResult
private func tool(_ path: String, _ arguments: [String], in directory: URL) -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.currentDirectoryURL = directory
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    // (A tool that is not there: on Linux asking a process that never ran for its status is a trap.)
    do { try process.run() } catch { return -1 }
    process.waitUntilExit()
    return process.terminationStatus
}

@Suite struct ArchivesAreUnpackedBehindGuards {
    let directory: URL
    let root: URL
    init() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("duckdb-archive-tests-\(UUID().uuidString)").resolvingSymlinksInPath()
        root = directory.appendingPathComponent("Unpacked")
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("in/data"), withIntermediateDirectories: true)
        try Data("id,name\n1,mallard\n2,teal\n".utf8).write(to: directory.appendingPathComponent("in/ducks.csv"))
        try Data("{\"id\": 1}\n{\"id\": 2}\n".utf8).write(to: directory.appendingPathComponent("in/data/ponds.json"))
        try Data("#!/bin/sh\necho ran\n".utf8).write(to: directory.appendingPathComponent("in/run.sh"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.appendingPathComponent("in/run.sh").path)
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("in/passwd").path, withDestinationPath: "/etc/passwd")
    }

    @Test func foldersAndLinksCountAgainstTheLimitAsFilesDo() throws {
        // Twelve empty folders and twelve links: no file at all, and more entries than the limit lets in.
        for kind in ["folders", "links"] {
            let source = directory.appendingPathComponent(kind)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            for index in 0..<12 {
                if kind == "folders" { try FileManager.default.createDirectory(at: source.appendingPathComponent("d\(index)"), withIntermediateDirectories: true) }
                else { try FileManager.default.createSymbolicLink(atPath: source.appendingPathComponent("l\(index)").path, withDestinationPath: "nowhere") }
            }
            let tar = directory.appendingPathComponent("\(kind).tar").path
            #expect(tool("/usr/bin/tar", ["-cf", tar, "."], in: source) == 0)
            #expect(try AskArchive.list(tar).entries >= 12)
            #expect(throws: AskArchive.Failure.self) { try AskArchive.unpack(tar, root: root, limits: .init(files: 10, bytes: 1 << 20)) }
            // The person may still say so.
            #expect(try AskArchive.unpack(tar, root: root, limits: .init(files: 10, bytes: 1 << 20), anyway: true).files == 0)
        }
    }

    @Test func anOwnerWhoseNameHasSpacesDoesNotHideWhatAnArchiveHolds() throws {
        let tar = directory.appendingPathComponent("owned.tar").path
        #expect(tool("/usr/bin/tar", ["-cf", tar, "--uname", "a b c", "--gname", "d e", "ducks.csv", "data", "run.sh"], in: directory.appendingPathComponent("in")) == 0)
        let listing = try AskArchive.list(tar)
        #expect(listing.files == 3 && listing.bytes > 40, "\(listing)")
        #expect(try AskArchive.unpack(tar, root: root, limits: .init()).files == 3)
    }

    /// A stand-in for the tool that never ends by itself: what an archive that takes hours to read through looks like.
    private func endless() throws -> String {
        let script = directory.appendingPathComponent("endless.sh")
        try Data("#!/bin/sh\nexec /bin/sleep 600\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script.path
    }

    @Test func listingAnArchiveIsGivenUpAfterItsTimeAndCanBeStopped() throws {
        let tar = directory.appendingPathComponent("slow.tar.gz").path
        #expect(tool("/usr/bin/tar", ["-czf", tar, "."], in: directory.appendingPathComponent("in")) == 0)
        let slow = try endless()
        var began = Date()
        #expect(throws: AskArchive.Failure.failed("it takes too long to look through")) { try AskArchive.list(tar, seconds: 0.3, tool: slow) }
        #expect(Date().timeIntervalSince(began) < 10)
        // Stopped by the person: at once, and nothing is left of an unpacking that was stopped.
        began = Date()
        #expect(throws: AskArchive.Failure.stopped) { try AskArchive.unpack(tar, root: root, limits: .init(), isCancelled: { true }, tool: slow) }
        #expect(Date().timeIntervalSince(began) < 10)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).isEmpty)
    }

    @Test func whatIsBeingUnpackedEndsWhenTheAppDoes() async throws {
        let tar = directory.appendingPathComponent("leaving.tar.gz").path
        #expect(tool("/usr/bin/tar", ["-czf", tar, "."], in: directory.appendingPathComponent("in")) == 0)
        let slow = try endless(), running = AskArchive.Running()
        let listing = Task.detached { () -> Bool in (try? AskArchive.list(tar, tool: slow, running: running)) == nil }
        let deadline = Date().addingTimeInterval(10)
        while running.count == 0, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(running.count == 1)
        let began = Date()
        running.endAll()
        #expect(await listing.value)
        #expect(Date().timeIntervalSince(began) < 10 && running.count == 0)
    }

    @Test func anOrdinaryZipAndTarAreUnpackedOncePlainAndWithoutLinks() throws {
        let zip = directory.appendingPathComponent("pond.zip").path, tar = directory.appendingPathComponent("pond.tar.gz").path
        #expect(tool("/usr/bin/zip", ["-r", "-y", "-q", zip, "."], in: directory.appendingPathComponent("in")) == 0)
        #expect(tool("/usr/bin/tar", ["-czf", tar, "."], in: directory.appendingPathComponent("in")) == 0)
        for archive in [zip, tar] {
            let listing = try AskArchive.list(archive)
            #expect(listing.files == 3 && listing.links == 1 && listing.escaping.isEmpty, "\(listing)")
            let unpacked = try AskArchive.unpack(archive, root: root, limits: .init())
            #expect(!unpacked.reused && unpacked.files == 3 && unpacked.folder.hasPrefix(root.path + "/pond-"), "\(unpacked)")
            let folder = URL(fileURLWithPath: unpacked.folder)
            #expect(try String(contentsOf: folder.appendingPathComponent("ducks.csv"), encoding: .utf8).contains("mallard"))
            #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("data/ponds.json").path))
            // No link came along, and nothing in it can be run.
            #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("passwd").path) && (try? FileManager.default.destinationOfSymbolicLink(atPath: folder.appendingPathComponent("passwd").path)) == nil)
            #expect(!FileManager.default.isExecutableFile(atPath: folder.appendingPathComponent("run.sh").path))
            // The same archive again: the same folder, not unpacked again. A changed one: another folder.
            let again = try AskArchive.unpack(archive, root: root, limits: .init())
            #expect(again.reused && again.folder == unpacked.folder && again.files == 3 && AskArchive.unpackedFolder(of: archive, root: root) == unpacked.folder)
        }
        // Nothing was written beside the archives.
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)) == ["in", "pond.zip", "pond.tar.gz", "Unpacked"])
        #expect(AskArchive.size(root: root) > 0)
        // Not used for a week: gone at launch; used today: kept.
        AskArchive.sweep(root: root, olderThan: 7, now: Date().addingTimeInterval(3 * 86_400))
        #expect(AskArchive.unpackedFolder(of: zip, root: root) != nil)
        AskArchive.sweep(root: root, olderThan: 7, now: Date().addingTimeInterval(8 * 86_400))
        #expect(AskArchive.unpackedFolder(of: zip, root: root) == nil && AskArchive.size(root: root) == 0)
    }

    @Test func whatAnArchiveMustNotDoIsRefused() throws {
        // An entry that would be written outside its folder: the whole archive is refused, and nothing is written.
        let escaping = directory.appendingPathComponent("escape.zip")
        try storedZip([("ok.csv", Data("a\n1\n".utf8)), ("../../escaped.csv", Data("a\n1\n".utf8))]).write(to: escaping)
        #expect(throws: AskArchive.Failure.escapes(["../../escaped.csv"])) { try AskArchive.unpack(escaping.path, root: root, limits: .init()) }
        let absolute = directory.appendingPathComponent("absolute.zip")
        try storedZip([("/tmp/duckdb-archive-test-absolute.csv", Data("a\n".utf8))]).write(to: absolute)
        #expect(throws: AskArchive.Failure.self) { try AskArchive.unpack(absolute.path, root: root, limits: .init()) }
        #expect(!FileManager.default.fileExists(atPath: directory.deletingLastPathComponent().appendingPathComponent("escaped.csv").path)
                && !FileManager.default.fileExists(atPath: "/tmp/duckdb-archive-test-absolute.csv"))
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).isEmpty)

        // More files or bytes than the limit: said with the numbers, unpacked when the person says so.
        let many = directory.appendingPathComponent("many.zip")
        try storedZip((1...12).map { ("part-\($0).csv", Data(repeating: 65, count: 400)) }).write(to: many)
        #expect(throws: AskArchive.Failure.overLimit(files: 12, bytes: 4_800, limits: .init(files: 10, bytes: 1 << 20))) { try AskArchive.unpack(many.path, root: root, limits: .init(files: 10, bytes: 1 << 20)) }
        #expect(throws: AskArchive.Failure.overLimit(files: 12, bytes: 4_800, limits: .init(files: 100, bytes: 1_000))) { try AskArchive.unpack(many.path, root: root, limits: .init(files: 100, bytes: 1_000)) }
        #expect(try AskArchive.unpack(many.path, root: root, limits: .init(files: 10, bytes: 1_000), anyway: true).files == 12)
        #expect(AskArchive.Failure.overLimit(files: 12, bytes: 4_800, limits: .init(files: 10, bytes: 1 << 20)).words(name: "many.zip").contains("12 files"))

        // A password: said, not attempted.
        let secret = directory.appendingPathComponent("secret.zip").path
        #expect(tool("/usr/bin/zip", ["-q", "-P", "duck", secret, "ducks.csv"], in: directory.appendingPathComponent("in")) == 0)
        #expect(throws: AskArchive.Failure.encrypted) { try AskArchive.unpack(secret, root: root, limits: .init()) }

        // An archive in an archive stays one: one level.
        let inner = storedZip([("inner.csv", Data("a\n1\n".utf8))])
        let nested = directory.appendingPathComponent("nested.zip")
        try storedZip([("outer.csv", Data("a\n1\n".utf8)), ("inner.zip", inner)]).write(to: nested)
        let unpacked = try AskArchive.unpack(nested.path, root: root, limits: .init())
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: unpacked.folder)) == [".unpacked", "outer.csv", "inner.zip"])

        // What is no archive.
        #expect(!AskArchive.isArchive("/a/ducks.csv.gz") && !AskArchive.isArchive("/a/ducks.parquet") && AskArchive.isArchive("/a/b.TAR.GZ") && AskArchive.isArchive("/a/b.7z"))
        #expect(throws: AskArchive.Failure.notAnArchive) { try AskArchive.list(directory.appendingPathComponent("in/ducks.csv").path) }
        AskArchive.clear(root: root)
        #expect(AskArchive.size(root: root) == 0)
    }
}

/// An archive that is dropped on the conversation, or that the model meets, is unpacked by the app and looked at like a folder.
@Suite(.serialized) @MainActor struct ArchivesInAConversation {
    @Test func aDroppedZipIsUnpackedAndInvestigatedLikeAFolder() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let session = try #require(window.selectedTab?.session)
        let folder = scratch.file("in")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for statement in ["COPY (SELECT range AS id, 'duck ' || range AS name FROM range(50)) TO '\(folder.path)/ducks.csv'", "COPY (SELECT range AS id FROM range(20)) TO '\(folder.path)/ponds.parquet'",
                          "COPY (SELECT range AS id FROM range(5)) TO '\(folder.path)/notes.json'"] {
            if case .failed(let error) = await session.run(statement, onProgress: nil).status { Issue.record("\(error)") }
        }
        let zip = scratch.file("pond data.zip").path
        #expect(tool("/usr/bin/zip", ["-r", "-q", zip, "."], in: folder) == 0)
        AskFileFacts.archiveRoot = scratch.file("Unpacked")
        defer { AskFileFacts.archiveRoot = AskArchive.defaultRoot; AskArchive.limits = .init() }

        let ask = window.ask
        let assistant = MockAssistant(library: MockModelLibrary(ready: ["slide-rule-12b"]), fallback: MockScript([.say("Three files of ducks.")]))
        ask.assistant = assistant
        ask.usesToolSession = true
        ask.model = { MockModelLibrary.catalogue[1] }

        ask.investigate([URL(fileURLWithPath: zip)])
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.last)
        let unpacked = try #require(AskArchive.unpackedFolder(of: zip, root: AskFileFacts.archiveRoot))
        #expect(turn.question == "pond data.zip" && turn.state == .finished && turn.answer == "Three files of ducks.")
        let asked = try #require(assistant.requests.last?.question)
        #expect(asked.contains("the app has unpacked it. Its 3 files are in the folder \(unpacked)") && asked.contains("ducks.csv") && asked.contains("ponds.parquet") && asked.contains("notes.json"), "\(asked)")
        #expect(ask.subjects.first?.chipDetail == "zip · 3 files · unpacked" && ask.subjects.first?.path == zip)
        // What is inside is read where it was unpacked; the archive is as it was, with nothing beside it.
        let tools = AskTools(instance: try #require(window.instance), session: session, syntax: window.engine.syntax, policy: AskPolicy.policy(from: .standard), knowledge: nil)
        let rows = await tools.call(ToolCall(id: "c1", name: ToolName.runQuery, arguments: ["sql": "SELECT count(*) AS n FROM '\(unpacked)/ducks.csv'"]))
        #expect(!rows.isError && rows.text.hasSuffix("50"), "\(rows.text)")
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: scratch.file("x").deletingLastPathComponent().path)).isSuperset(of: ["in", "pond data.zip", "Unpacked"]))

        // The model's own tool: the same folder (not unpacked again), and what is in it; something that is no archive is said so.
        let again = await tools.call(ToolCall(id: "c2", name: ToolName.unpackArchive, arguments: ["path": zip]))
        #expect(!again.isError && again.text.contains(unpacked) && again.text.contains("ducks.csv"), "\(again.text)")
        let none = await tools.call(ToolCall(id: "c3", name: ToolName.unpackArchive, arguments: ["path": "\(folder.path)/ducks.csv"]))
        #expect(none.isError && none.text.contains("is not an archive to unpack") && none.text.contains("FROM '\(folder.path)/ducks.csv' LIMIT 5"))
        #expect(tools.tools.contains { $0.name == ToolName.unpackArchive })

        // Over the limit: the numbers, and one line that unpacks it all the same; the model is not asked before that.
        AskArchive.clear(root: AskFileFacts.archiveRoot)
        AskArchive.limits = .init(files: 2, bytes: 1 << 30)
        let before = assistant.requests.count
        ask.investigate([URL(fileURLWithPath: zip)])
        await ask.waitUntilIdle()
        let refused = try #require(ask.turns.last)
        #expect(refused.state == .finished && refused.answer.contains("holds 3 files") && refused.suggestions == ["Unpack pond data.zip anyway"] && assistant.requests.count == before, "\(refused.answer)")
        #expect(ask.subjects.first?.chipDetail.hasPrefix("zip · ") == true && ask.subjects.first?.chipDetail.contains("unpacked") == false)
        ask.askSuggestion("Unpack pond data.zip anyway", of: refused)
        await ask.waitUntilIdle()
        #expect(ask.turns.last?.answer == "Three files of ducks." && assistant.requests.count == before + 1 && AskArchive.unpackedFolder(of: zip, root: AskFileFacts.archiveRoot) != nil)

        // A password, and entries that would leave the folder: said plainly, without the model.
        let secret = scratch.file("secret.zip").path
        #expect(tool("/usr/bin/zip", ["-q", "-P", "duck", secret, "ducks.csv"], in: folder) == 0)
        ask.investigate([URL(fileURLWithPath: secret)])
        await ask.waitUntilIdle()
        #expect(ask.turns.last?.answer.contains("protected with a password") == true && assistant.requests.count == before + 1)
        let escaping = scratch.file("escape.zip")
        try storedZip([("../../out.csv", Data("a\n".utf8))]).write(to: escaping)
        ask.investigate([escaping])
        await ask.waitUntilIdle()
        #expect(ask.turns.last?.answer.contains("would be written outside its folder") == true && assistant.requests.count == before + 1)
        await window.close()
    }
}
