// The runtime against a stand-in for the helper: the protocol (what is sent, what is read),
// the helper's life (lazy start, reuse, idle stop, restart after a death, stop), and every
// failure the contract names (no model, out of memory, an unreadable file, a taken port, a
// context that is full), and cancelling.
import Assistant
@testable import AssistantLlama
import Foundation
import Testing

@Suite struct TheHelperAndItsProtocol {
    @Test func aDraftStartsTheHelperAndGivesTheStatement() async throws {
        let rig = try Rig()
        let events = await rig.events(request())
        #expect(events == [.status("Loading Test Model…"), .status("Writing a query…"), .statement("SELECT 42 AS answer")])
        // What the helper was started with: this Mac only, offline, the key not on the command line.
        let launch = try #require(rig.launches.first)
        #expect(launch.contains("--offline") && launch.contains("--no-webui"))
        let host = try #require(launch.firstIndex(of: "--host"))
        #expect(launch[host + 1] == "127.0.0.1")
        #expect(launch[try #require(launch.firstIndex(of: "-m")) + 1] == rig.modelFile.path)
        #expect(launch[try #require(launch.firstIndex(of: "-c")) + 1] == "16384")
        #expect(rig.notes.first?["has_key"] as? Bool == true && rig.notes.first?["key_in_arguments"] as? Bool == false)
        // The request: the key was accepted (the stand-in answers 401 otherwise), the grammar, no sampling.
        let sent = try #require(rig.requests.first)
        #expect(sent["grammar"] as? String == LlamaPrompt.sqlGrammar && sent["temperature"] as? Double == 0 && sent["stream"] as? Bool == true)
        #expect(rig.messages(0).map(\.role) == ["system", "user"])
        #expect(rig.messages(0)[0].content.contains("GROUP BY ALL") && rig.messages(0)[1].content.hasSuffix("Question: How many ducks?"))
        await rig.close()
    }

    @Test func theWholeModelGoesOnTheGPUUnlessALayerCountIsGiven() async throws {
        // The app: all layers, as it always was.
        let rig = try Rig()
        _ = await rig.events(request())
        let launch = try #require(rig.launches.first)
        #expect(launch[try #require(launch.firstIndex(of: "-ngl")) + 1] == "99")
        await rig.close()
        // `duckdb-ask --gpu-layers 0` (DUCKDB_APP_GPU_LAYERS): the processor only.
        let onProcessor = try Rig(gpuLayers: 0)
        _ = await onProcessor.events(request())
        let second = try #require(onProcessor.launches.first)
        #expect(second[try #require(second.firstIndex(of: "-ngl")) + 1] == "0")
        await onProcessor.close()
        #expect(LlamaRuntime.gpuLayers(environment: [:]) == 99 && LlamaRuntime.gpuLayers(environment: ["DUCKDB_APP_GPU_LAYERS": "0"]) == 0)
        #expect(LlamaRuntime.gpuLayers(environment: ["DUCKDB_APP_GPU_LAYERS": "24"]) == 24 && LlamaRuntime.gpuLayers(environment: ["DUCKDB_APP_GPU_LAYERS": "many"]) == 99)
    }

    @Test func whatTheHelperWritesGoesWhereTheRunSays() {
        // Without a word the pid file is in the app's own folder; DUCKDB_APP_CACHE_DIR (`--cache`) moves it.
        let own = LlamaRuntime.stateDirectory(home: "/home/of/someone", environment: [:])
        #if canImport(Darwin)
        #expect(own.path == "/home/of/someone/Library/Application Support/DuckDB/Assistant")
        #else
        #expect(own.path == "/home/of/someone/.cache/duckdb-app/Assistant")
        #expect(LlamaRuntime.stateDirectory(home: "/home/of/someone", environment: ["XDG_CACHE_HOME": "/var/cache/mine"]).path == "/var/cache/mine/duckdb-app/Assistant")
        #expect(LlamaRuntime.supportDirectory(home: "/home/of/someone", environment: ["XDG_DATA_HOME": "/data"]).path == "/data/duckdb-app")
        #expect(LlamaRuntime.supportDirectory(home: "/home/of/someone", environment: [:]).path == "/home/of/someone/.local/share/duckdb-app")
        #endif
        #expect(LlamaRuntime.stateDirectory(home: "/home/of/someone", environment: ["DUCKDB_APP_CACHE_DIR": "/scratch/run"]).path == "/scratch/run/Assistant")
    }

    @Test func theHelperIsStartedOnceAndTheUsageIsReported() async throws {
        let rig = try Rig()
        let reports = Box<[LlamaDraftReport]>([])
        rig.assistant.onDraft = { report in reports.change { $0.append(report) } }
        _ = await rig.events(request())
        let second = await rig.events(request("And the geese?"))
        #expect(second == [.statement("SELECT 42 AS answer")])
        #expect(await rig.helper.starts == 1 && rig.launches.count == 1 && rig.requests.count == 2)
        #expect(reports.value.count == 2 && reports.value[0].loadSeconds != nil && reports.value[1].loadSeconds == nil)
        #expect(reports.value[1].usage.promptTokens == 100 && reports.value[1].usage.cachedTokens == 60 && reports.value[1].usage.finishReason == "stop")
        await rig.close()
    }

    @Test func theRepairLoopSendsDuckDBsWordsBack() async throws {
        let rig = try Rig(answers: ["```sql\nSELECT nope FROM ducks\n```", "```sql\nSELECT id FROM ducks\n```"])
        let binder = ScriptedBinder(refusals: ["SELECT nope FROM ducks": "Binder Error: Referenced column \"nope\" not found in FROM clause!"])
        var events: [SQLEvent] = []
        for await event in rig.assistant.sql(for: request(), binder: binder) where !event.isStatus { events.append(event) }
        #expect(events == [.candidate("SELECT nope FROM ducks"), .bindError(sql: "SELECT nope FROM ducks", message: "Binder Error: Referenced column \"nope\" not found in FROM clause!"),
                           .repaired("SELECT id FROM ducks"), .final(sql: "SELECT id FROM ducks", drafts: 2)])
        let repair = rig.messages(1)
        #expect(repair.map(\.role) == ["system", "user", "assistant", "user"])
        #expect(repair[2].content == "```sql\nSELECT nope FROM ducks\n```" && repair[3].content.contains("Referenced column \"nope\" not found"))
        await rig.close()
    }

    @Test func wordsComeInPiecesAndNoStatement() async throws {
        let answer = "You read a CSV file with read_csv('file.csv') {{doc:csv/options}}."
        let rig = try Rig(answers: [answer])
        let passage = DocPassage(id: "csv/options", title: "Reading CSV Files", text: "read_csv reads a CSV file.")
        let events = await rig.events(request("How do I read a CSV file?", documentation: [passage]))
        let words = events.compactMap { if case .text(let piece) = $0 { return piece } else { return nil } }
        #expect(words.count > 1 && words.joined() == answer)
        #expect(!events.contains { if case .statement = $0 { return true } else { return false } })
        #expect(rig.requests.first?["grammar"] as? String == LlamaPrompt.sqlOrWordsGrammar)
        await rig.close()
    }

    @Test func aModelThatIsNotThereIsNoModel() async throws {
        let rig = try Rig()
        #expect(await rig.events(request(model: "missing")) == [.failed(.noModel)])
        #expect(await rig.events(request(model: "gone")) == [.failed(.noModel)])
        #expect(rig.launches.isEmpty)
        await rig.close()
    }

    @Test func aHelperThatCannotAllocateIsOutOfMemory() async throws {
        let rig = try Rig(mode: "oom")
        #expect(await rig.events(request()) == [.status("Loading Test Model…"), .failed(.outOfMemory)])
        #expect(await rig.helper.isRunning == false)
        await rig.close()
    }

    @Test func aFileThatIsNoModelIsSaidSo() async throws {
        let rig = try Rig(mode: "badmodel")
        let events = await rig.events(request())
        guard case .failed(.runtime(let text)) = events.last else { Issue.record("\(events)"); return }
        #expect(text.hasPrefix("This model file could not be loaded."))
        await rig.close()
    }

    @Test func aHelperThatIsMissingIsSaidSo() async throws {
        let rig = try Rig(executable: URL(fileURLWithPath: "/nonexistent/llama-server"))
        let events = await rig.events(request())
        guard case .failed(.runtime(let text)) = events.last else { Issue.record("\(events)"); return }
        #expect(text.contains("helper program is missing"))
        await rig.close()
    }

    @Test func aPortThatWasTakenIsReplacedByAnother() async throws {
        let rig = try Rig(mode: "port-once")
        #expect(await rig.events(request()).last == .statement("SELECT 42 AS answer"))
        #expect(rig.launches.count == 2)
        let ports = rig.launches.compactMap { launch in launch.firstIndex(of: "--port").map { launch[$0 + 1] } }
        #expect(ports.count == 2 && ports.allSatisfy { (Int($0) ?? 0) > 1024 })
        await rig.close()
    }

    @Test func aHelperThatDiesUnderAQuestionIsStartedAgainOnce() async throws {
        let rig = try Rig(mode: "die-once")
        let events = await rig.events(request())
        #expect(events.contains(.status("The model stopped. Starting it again…")) && events.last == .statement("SELECT 42 AS answer"))
        #expect(await rig.helper.starts == 2 && rig.launches.count == 2)
        await rig.close()
    }

    @Test func aHelperThatDiedBetweenQuestionsIsStartedAgain() async throws {
        let rig = try Rig()
        _ = await rig.events(request())
        let pid = try #require(rig.helper.processIdentifier)
        kill(pid, SIGKILL)
        #expect(await waitUntil { await !rig.helper.isRunning })
        #expect(await rig.events(request()).last == .statement("SELECT 42 AS answer"))
        #expect(await rig.helper.starts == 2)
        await rig.close()
    }

    @Test func aPromptTheHelperFindsTooLongIsContextFull() async throws {
        let rig = try Rig(mode: "context")
        #expect(await rig.events(request()).last == .failed(.contextFull))
        // And one that is too long by the runtime's own count is not even sent.
        let small = try Rig(context: 1_100)
        #expect(await small.events(request()) == [.failed(.contextFull)])
        #expect(small.launches.isEmpty)
        await rig.close()
        await small.close()
    }

    @Test func cancellingClosesTheConnectionAtOnceAndTheHelperStays() async throws {
        let rig = try Rig(mode: "hang")
        let began = Box<Date?>(nil)
        let task = Task {
            var events: [DraftEvent] = []
            for await event in rig.assistant.draft(request()) { events.append(event) }
            return events
        }
        // The answer has begun (the stand-in got the request) and hangs.
        #expect(await waitUntil { rig.requests.count == 1 })
        began.change { $0 = Date() }
        task.cancel()
        #expect(await waitUntil(3) { rig.notes.contains { $0["disconnected"] as? Bool == true } })
        #expect(Date().timeIntervalSince(began.value ?? Date()) < 2)
        let events = await task.value
        #expect(!events.contains { if case .statement = $0 { return true } else { return false } })
        #expect(await rig.helper.isRunning)
        await rig.close()
    }

    @Test func anIdleHelperIsStoppedAndStartedAgainByTheNextQuestion() async throws {
        let rig = try Rig(idleSeconds: 0.3)
        _ = await rig.events(request())
        let pid = try #require(rig.helper.processIdentifier)
        #expect(await waitUntil { await !rig.helper.isRunning } && !isAlive(pid))
        #expect(await rig.events(request()).last == .statement("SELECT 42 AS answer"))
        #expect(await rig.helper.starts == 2)
        await rig.close()
    }

    @Test func stoppingEndsTheProcessAndUnloadDoesNotBlock() async throws {
        let rig = try Rig()
        _ = await rig.events(request())
        let pid = try #require(rig.helper.processIdentifier)
        #expect(isAlive(pid) && FileManager.default.fileExists(atPath: rig.folder.appendingPathComponent("run/llama-server.pid").path))
        rig.assistant.unload()
        #expect(await waitUntil { !isAlive(pid) })
        #expect(await rig.helper.isRunning == false && !FileManager.default.fileExists(atPath: rig.folder.appendingPathComponent("run/llama-server.pid").path))
        await rig.close()
    }

    /// Leaving the process (a quit) does not wait for the helper, and leaves none: a helper that
    /// does not end when asked to is gone all the same, with its watcher. (Asked and waited for,
    /// as a helper is stopped while the app runs, this one costs the whole wait.)
    @Test func leavingTheProcessEndsTheHelperWithoutWaitingForIt() async throws {
        let rig = try Rig(mode: "deaf")
        _ = await rig.events(request())
        let pid = try #require(rig.helper.processIdentifier)
        let watchers = { Self.children(of: getpid()).filter { $0.command.contains("kill \"$0\"") && $0.command.hasSuffix(" \(pid)") } }
        #expect(isAlive(pid) && watchers().count == 1, "\(Self.children(of: getpid()))")
        let began = Date()
        rig.helper.endForExit()
        let took = Date().timeIntervalSince(began)
        // (Nothing is waited for: two signals and a pipe closed. Half a second is for a machine that is busy; the wait it replaces was a second, two while the app runs.)
        #expect(took < 0.5, "leaving took \(took) s")
        #expect(await waitUntil(3) { !isAlive(pid) || Self.isZombie(pid) }, "the helper is still there")
        #expect(await waitUntil(3) { watchers().isEmpty }, "the watcher is still there: \(watchers())")
        // (Its number is not handed out again while this process has not taken note of its end, which stopping does.)
        await rig.close()
    }

    /// A quit while a helper is being stopped (it was idle long enough, another model was chosen): the helper is asked
    /// to end and waited for, for two seconds, and one that does not listen must not outlive the app in that time.
    @Test func leavingWhileTheHelperIsBeingStoppedStillEndsIt() async throws {
        let rig = try Rig(mode: "deaf")
        _ = await rig.events(request())
        let pid = try #require(rig.helper.processIdentifier)
        let watchers = { Self.children(of: getpid()).filter { $0.command.contains("kill \"$0\"") && $0.command.hasSuffix(" \(pid)") } }
        let stopping = Task.detached { await rig.helper.stop() }
        // (The stop has taken the watcher and is in its wait.)
        #expect(await waitUntil(1.5) { watchers().isEmpty })
        #expect(isAlive(pid) && !Self.isZombie(pid))
        let began = Date()
        rig.helper.endForExit()
        #expect(await waitUntil(1) { !isAlive(pid) || Self.isZombie(pid) }, "the helper is still there")
        // (Before the helper was kept in reach of the exit, it lived until the stop's own two seconds were over.)
        #expect(Date().timeIntervalSince(began) < 1)
        await stopping.value
        await rig.close()
    }

    /// The processes this one started that are there: number and command line.
    static func children(of parent: Int32) -> [(pid: Int32, command: String)] {
        let ps = Process(), output = Pipe()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-axo", "pid=,ppid=,stat=,command="]
        ps.standardOutput = output
        guard (try? ps.run()) != nil else { return [] }
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        ps.waitUntilExit()
        return text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard parts.count == 4, let pid = Int32(parts[0]), Int32(parts[1]) == parent, !parts[2].hasPrefix("Z") else { return nil }
            return (pid, String(parts[3]))
        }
    }
    /// Ended, and only its entry is left for the parent to read.
    static func isZombie(_ pid: Int32) -> Bool {
        let ps = Process(), output = Pipe()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-o", "stat=", "-p", "\(pid)"]
        ps.standardOutput = output
        guard (try? ps.run()) != nil else { return false }
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        ps.waitUntilExit()
        return text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("Z")
    }

    @Test func twoThatAskWhileTheModelLoadsGetTheSameHelper() async throws {
        let rig = try Rig(mode: "slow")
        let helper = rig.helper, model = rig.modelFile
        async let first = helper.ready(model: model, context: 16_384)
        async let second = helper.ready(model: model, context: 16_384)
        async let third = helper.ready(model: model, context: 16_384)
        let endpoints = try await [first, second, third]
        // One start, one process, and it is the one all three were given.
        #expect(await helper.starts == 1 && rig.launches.count == 1)
        #expect(Set(endpoints.map(\.port)).count == 1)
        #expect(await helper.isRunning)
        let pid = try #require(helper.processIdentifier)
        #expect(isAlive(pid))
        await rig.close()
    }

    /// One helper, one model: a question for another model (another window, after "Use" on another model) waits
    /// for the answer that is being given, and does not end the helper under it.
    @Test func anotherModelWaitsForTheAnswerThatIsBeingGiven() async throws {
        let rig = try Rig()
        let helper = rig.helper, model = rig.modelFile
        await helper.begin()
        _ = try await helper.ready(model: model, context: 16_384, holding: true)
        let pid = try #require(helper.processIdentifier)
        let other = Task { () throws -> LlamaEndpoint in
            await helper.begin()
            return try await helper.ready(model: model, context: 8_192, holding: true)
        }
        try await Task.sleep(nanoseconds: 400_000_000)
        #expect(isAlive(pid) && helper.processIdentifier == pid, "the helper was ended under the answer")
        #expect(await helper.starts == 1)
        // The first answer is over: the helper is the other question's now.
        await helper.end()
        _ = try await other.value
        #expect(await helper.starts == 2 && helper.processIdentifier != pid)
        await helper.end()
        await rig.close()
    }

    @Test func aSlowLoadIsWaitedFor() async throws {
        let rig = try Rig(mode: "slow")
        #expect(await rig.events(request()).last == .statement("SELECT 42 AS answer"))
        #expect((await rig.helper.lastLoadSeconds ?? 0) >= 0.5)
        await rig.close()
    }

    @Test func aRequestWithoutTheKeyIsRefused() async throws {
        let rig = try Rig()
        _ = await rig.events(request())
        let endpoint = try await rig.helper.ready(model: rig.modelFile, context: 16_384)
        var failure: Error?
        do { for try await _ in LlamaClient.chat(LlamaChat(messages: [LlamaMessage("user", "hi")]), at: LlamaEndpoint(port: endpoint.port, key: "wrong")) {} } catch { failure = error }
        #expect(failure as? LlamaClientError == .server(status: 401, message: "Invalid API Key"))
        #expect(endpoint.key.count >= 32 && endpoint.base.absoluteString == "http://127.0.0.1:\(endpoint.port)")
        await rig.close()
    }
}

extension SQLEvent {
    var isStatus: Bool { if case .status = self { return true } else { return false } }
}

final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func change(_ body: (inout Value) -> Void) { lock.withLock { body(&stored) } }
}
