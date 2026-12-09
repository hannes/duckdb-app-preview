// The Assistant contract's own parts and its stand-in: which model a Mac is offered, a
// download that pauses, breaks off and resumes, the brief within its budget, and that the
// scripted assistant behaves as the contract says a runtime does.
import Foundation
import Testing
@testable import Assistant

/// Tools that answer from a table, and remember what was asked of them.
final class CannedTools: ToolExecutor, @unchecked Sendable {
    let tools = [ToolSpec(name: ToolName.runQuery, summary: "runs", parameters: [ToolParameter("sql", "the query")])]
    private let lock = NSLock()
    private var seen: [ToolCall] = []
    var calls: [ToolCall] { lock.withLock { seen } }
    var answer: @Sendable (ToolCall) -> ToolResult = { _ in ToolResult(text: "ok") }
    func call(_ call: ToolCall) async -> ToolResult {
        lock.withLock { seen.append(call) }
        return answer(call)
    }
}

func collect(_ stream: AsyncStream<AssistantEvent>) async -> [AssistantEvent] {
    var events: [AssistantEvent] = []
    for await event in stream { events.append(event) }
    return events
}

@Suite struct TheModelsOfAMac {
    @Test func aMacIsOfferedTheMostCapableModelItsMemoryAllows() {
        let entries = MockModelLibrary.catalogue
        let gigabyte: UInt64 = 1 << 30
        #expect(MemoryTier.tier(forPhysicalMemory: 8 * gigabyte) == .gb8)
        #expect(MemoryTier.tier(forPhysicalMemory: 24 * gigabyte) == .gb16)
        #expect(MemoryTier.tier(forPhysicalMemory: 96 * gigabyte) == .gb64)
        // Every size Macs are sold with: the step at or below it. (A Mac reports a little less than it is sold as.)
        let tiers: [(UInt64, MemoryTier)] = [(8, .gb8), (16, .gb16), (18, .gb16), (24, .gb16), (32, .gb32), (36, .gb32), (48, .gb48), (64, .gb64), (128, .gb64)]
        for (gigabytes, tier) in tiers {
            #expect(MemoryTier.tier(forPhysicalMemory: gigabytes * gigabyte) == tier, "\(gigabytes) GB")
            #expect(MemoryTier.tier(forPhysicalMemory: gigabytes * gigabyte - 300_000_000) == tier, "a little less than \(gigabytes) GB")
        }
        #expect(MemoryTier.allCases == [.gb8, .gb16, .gb32, .gb48, .gb64] && MemoryTier.gb48.title == "48 GB")
        // Nothing below the 16 GB tier is recommended: the small model was measured too weak.
        #expect(ModelChoice.recommended(among: entries, physicalMemory: 8 * gigabyte) == nil && ModelChoice.isBelowMinimum(entries[0]))
        #expect(ModelChoice.recommended(among: entries, physicalMemory: 16 * gigabyte)?.id == "slide-rule-12b")
        #expect(ModelChoice.recommended(among: entries, physicalMemory: 36 * gigabyte)?.id == "difference-engine-32b")
        // A Mac too small for any of them is offered none.
        #expect(ModelChoice.recommended(among: entries, physicalMemory: 4 * gigabyte) == nil)
        #expect(!ModelChoice.fits(entries[2], physicalMemory: 16 * gigabyte))
        #expect(ByteText.size(7_400_000_000) == "7.4 GB" && ByteText.size(640_000_000) == "640 MB")
    }

    /// The larger models are listed where they can run, and where their file is; the others always.
    @Test func aLargerModelIsListedOnlyWhereItCanRun() {
        let gigabyte: UInt64 = 1 << 30
        func entry(_ id: String, _ tier: MemoryTier, memory: Int64, imported: Bool = false) -> ModelEntry {
            ModelEntry(id: id, name: id, publisher: "Test", licence: "Apache 2.0", downloadBytes: memory, memoryBytes: memory, recommendedTier: tier, contextTokens: 16_384, isImported: imported)
        }
        let entries = [entry("large", .gb48, memory: 24_000_000_000), entry("middle", .gb32, memory: 21_000_000_000), entry("standard", .gb16, memory: 7_500_000_000),
                       entry("small", .gb8, memory: 4_800_000_000), entry("own", .gb8, memory: 60_000_000_000, imported: true)]
        func listed(_ gigabytes: UInt64, here: Set<String> = []) -> [String] { ModelChoice.listed(entries, physicalMemory: gigabytes * gigabyte) { here.contains($0.id) }.map(\.id) }
        // A small Mac sees the standard model it cannot run (and is told so), as before; never the larger ones.
        #expect(listed(8) == ["standard", "small", "own"] && listed(16) == ["standard", "small", "own"] && listed(24) == ["standard", "small", "own"])
        #expect(listed(32) == ["large", "middle", "standard", "small", "own"] && listed(48) == listed(32) && listed(64) == listed(32))
        // A file that is here is listed whatever the Mac: it can be removed.
        #expect(listed(16, here: ["middle"]) == ["middle", "standard", "small", "own"])
        #expect(ModelChoice.isLarger(entries[0]) && ModelChoice.isLarger(entries[1]) && !ModelChoice.isLarger(entries[2]) && !ModelChoice.isLarger(entries[3]) && !ModelChoice.isLarger(entries[4]))
        // What each is offered: the model of its step, and the one before where a step has none.
        let offered: [(UInt64, String?)] = [(8, nil), (16, "standard"), (24, "standard"), (32, "middle"), (36, "middle"), (48, "large"), (64, "large"), (128, "large")]
        for (gigabytes, id) in offered { #expect(ModelChoice.recommended(among: entries, physicalMemory: gigabytes * gigabyte)?.id == id, "\(gigabytes) GB") }
    }

    @Test func aDownloadGoesThroughItsStatesAndEndsReady() async {
        let library = MockModelLibrary()
        var seen: [ModelState] = []
        let changes = library.changes()
        let listening = Task { () -> [ModelState] in
            var states: [ModelState] = []
            for await change in changes {
                states.append(change.state)
                if change.state == .ready { break }
            }
            return states
        }
        #expect(await library.state(of: "abacus-4b") == .notDownloaded)
        await library.download("abacus-4b")
        seen = await listening.value
        #expect(seen.first == .downloading(received: 0, total: 2_600_000_000, isPaused: false))
        #expect(seen.contains(.verifying) && seen.last == .ready)
        #expect(await library.state(of: "abacus-4b").isReady)
    }

    @Test func aDownloadThatBreaksOffKeepsWhatArrivedAndResumesFromThere() async {
        let library = MockModelLibrary()
        library.failAt["abacus-4b"] = 1_300_000_000
        await library.download("abacus-4b")
        await library.waitForDownload("abacus-4b")
        #expect(await library.state(of: "abacus-4b") == .failed(.network("The network connection was lost."), received: 1_300_000_000))
        let changes = library.changes()
        let first = Task { () -> ModelState? in
            for await change in changes { return change.state }
            return nil
        }
        await library.download("abacus-4b")
        // It goes on where it stopped, not from the start.
        #expect(await first.value == .downloading(received: 1_300_000_000, total: 2_600_000_000, isPaused: false))
        await library.waitForDownload("abacus-4b")
        #expect(await library.state(of: "abacus-4b") == .ready)
    }

    @Test func aSlowDownloadCanBePausedAndResumed() async throws {
        let library = MockModelLibrary(bytesPerSecond: 2_600_000_000)
        await library.download("abacus-4b")
        try await Task.sleep(nanoseconds: 180_000_000)
        await library.pause("abacus-4b")
        guard case .downloading(let received, let total, true) = await library.state(of: "abacus-4b") else {
            Issue.record("not paused: \(await library.state(of: "abacus-4b"))")
            return
        }
        #expect(received > 0 && received < total)
        try await Task.sleep(nanoseconds: 120_000_000)
        #expect(await library.state(of: "abacus-4b") == .downloading(received: received, total: total, isPaused: true))
        library.bytesPerSecond = nil
        await library.download("abacus-4b")
        await library.waitForDownload("abacus-4b")
        #expect(await library.state(of: "abacus-4b") == .ready)
    }

    @Test func aDamagedDownloadIsRemovedAndSaysSo() async {
        let library = MockModelLibrary()
        library.corrupt = ["abacus-4b"]
        await library.download("abacus-4b")
        await library.waitForDownload("abacus-4b")
        #expect(await library.state(of: "abacus-4b") == .failed(.verification, received: 0))
        #expect(ModelFailure.verification.message.contains("damaged"))
    }

    @Test func aModelFileCanBeImportedAndDeleted() async throws {
        let library = MockModelLibrary()
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("assistant-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("My Model.gguf")
        try Data(count: 4_096).write(to: file)
        let entry = try await library.importModel(at: file)
        #expect(entry.isImported && entry.name == "My Model" && entry.downloadBytes == 4_096)
        #expect(await library.state(of: entry.id) == .ready)
        #expect(await library.entries().count == 4)
        await #expect(throws: ModelFailure.self) { try await library.importModel(at: directory.appendingPathComponent("notes.txt")) }
        try await library.delete(entry.id)
        #expect(await library.entries().count == 3)
        // A model of the catalogue stays in the list when its file is deleted.
        library.set(.ready, for: "abacus-4b")
        try await library.delete("abacus-4b")
        #expect(await library.state(of: "abacus-4b") == .notDownloaded)
        #expect(await library.entries().count == 3)
    }
}

@Suite struct TheBrief {
    @Test func theBriefKeepsToItsBudgetAndNeverLosesItsFirstSection() {
        let brief = SystemBrief.standard
        let whole = brief.text(fittingTokens: .max)
        #expect(whole.contains("## Your job") && whole.contains("## Changed in DuckDB 2.0"))
        // The whole brief fits the budget of a model with a large context.
        #expect(brief.estimatedTokens <= SystemBrief.budget(forContextTokens: 16_384))
        let small = brief.text(fittingTokens: 500)
        #expect(SystemBrief.estimatedTokens(small) <= 500)
        #expect(small.contains("## Your job") && small.contains("propose_statement") && !small.contains("## Changed in DuckDB 2.0"))
        let tiny = brief.text(fittingTokens: 60)
        #expect(tiny.hasPrefix("## Your job") && SystemBrief.estimatedTokens(tiny) <= 60)
        #expect(SystemBrief.budget(forContextTokens: 2_048) == 341 && SystemBrief.budget(forContextTokens: 100_000) == 1_500)
        #expect(whole.contains(AppName.display))
    }

    @Test func theSamplePackIsSearchedByItsWords() async {
        let source = InMemoryKnowledgeSource()
        let found = await source.search("csv options delimiter", limit: 3, excerptCharacters: 120)
        #expect(found.first?.id == "csv/options")
        #expect(found.allSatisfy { $0.text.count <= 122 })
        #expect(await source.search("zebra", limit: 3, excerptCharacters: 100).isEmpty)
        #expect(await source.read("changes/2.0")?.text.contains("lambda x: x + 1") == true)
        #expect(await source.read("nothing") == nil)
        #expect(await source.info()?.duckdbVersion == "2.0.1")
        #expect(Set(SamplePack.passages.map(\.id)).count == SamplePack.passages.count)
    }
}

@Suite struct TheScriptedAssistant {
    private func assistant(_ script: MockScript) -> MockAssistant {
        MockAssistant(library: MockModelLibrary(ready: ["slide-rule-12b"]), fallback: script)
    }
    private let request = AskRequest(model: "slide-rule-12b", question: "how many?")

    @Test func aToolCallIsAnnouncedThenCarriedOutByTheAppThenAnswered() async {
        let tools = CannedTools()
        tools.answer = { _ in ToolResult(text: "Result r7: 1 row.", resultID: "r7") }
        let events = await collect(assistant(MockScript([.think("hm"), .call(ToolName.runQuery, ["sql": "SELECT 1"]), .say("It is {{result:$last}}.")])).ask(request, tools: tools))
        #expect(tools.calls == [ToolCall(id: "call-1", name: ToolName.runQuery, arguments: ["sql": "SELECT 1"])])
        #expect(events.first == .thinking("hm"))
        #expect(events[1] == .toolCall(tools.calls[0]))
        #expect(events[2] == .toolResult(id: "call-1", ToolResult(text: "Result r7: 1 row.", resultID: "r7")))
        let text = events.compactMap { if case .text(let piece) = $0 { return piece } else { return nil } }.joined()
        #expect(text == "It is {{result:r7}}.")
        #expect(events.last?.isLast == true && events.filter(\.isLast).count == 1)
        if case .finished = events.last {} else { Issue.record("ended with \(String(describing: events.last))") }
    }

    @Test func aFailedCallIsRepairedOnlyWhenItFailed() async {
        let tools = CannedTools()
        tools.answer = { call in call.arguments["sql"] == "bad" ? ToolResult(text: "Binder Error", isError: true) : ToolResult(text: "fine", resultID: "r1") }
        let script = MockScript([.call(ToolName.runQuery, ["sql": "bad"]), .repair(thought: "fix", sql: "good"), .repair(thought: "again", sql: "never"), .say("done")])
        let events = await collect(assistant(script).ask(request, tools: tools))
        #expect(tools.calls.map { $0.arguments["sql"] } == ["bad", "good"])
        #expect(events.contains(.thinking("fix")) && !events.contains(.thinking("again")))
    }

    @Test func withoutAModelOrWithoutMemoryItFailsBeforeAnythingElse() async {
        let tools = CannedTools()
        let none = await collect(MockAssistant(library: MockModelLibrary()).ask(request, tools: tools))
        #expect(none == [.failed(.noModel)])
        let small = MockModelLibrary(physicalMemory: 8 << 30, ready: ["slide-rule-12b"])
        #expect(await collect(MockAssistant(library: small).ask(request, tools: tools)) == [.failed(.outOfMemory)])
        var long = request
        long.brief = String(repeating: "word ", count: 20_000)
        #expect(await collect(assistant(MockScript([.say("x")])).ask(long, tools: tools)) == [.failed(.contextFull)])
        #expect(tools.calls.isEmpty)
        #expect(await collect(assistant(DemoScripts.failsOutOfMemory).ask(request, tools: tools)).last == .failed(.outOfMemory))
    }

    @Test func lettingGoOfTheStreamCancelsGeneration() async throws {
        let tools = CannedTools()
        let model = assistant(MockScript([.call(ToolName.runQuery, ["sql": "SELECT 1"]), .hang]))
        let task = Task { () -> Int in
            var count = 0
            for await _ in model.ask(request, tools: tools) { count += 1 }
            return count
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        task.cancel()
        // The loop ends (it would hang for good otherwise), after the one call and its answer.
        #expect(await task.value >= 2)
        #expect(tools.calls.count == 1)
    }

    @Test func theToolCallsOfOneQuestionAreLimited() async {
        let tools = CannedTools()
        var limited = request
        limited.maxToolCalls = 2
        let script = MockScript((1...5).map { .call(ToolName.runQuery, ["sql": "SELECT \($0)"]) } + [.say("enough")])
        _ = await collect(assistant(script).ask(limited, tools: tools))
        #expect(tools.calls.count == 2)
    }
}

/// A binder that refuses what it is told to.
struct CannedBinder: StatementBinder {
    var refuse: @Sendable (String) -> String?
    func bindingError(of sql: String) async -> String? { refuse(sql) }
}

@Suite struct TheSQLPipeline {
    private func assistant(_ script: SQLScript) -> MockAssistant {
        let assistant = MockAssistant(library: MockModelLibrary(ready: ["slide-rule-12b"]))
        assistant.setSQLFallback(script)
        return assistant
    }
    private let request = SQLRequest(model: "slide-rule-12b", question: "how many?")
    private func events(_ stream: AsyncStream<SQLEvent>) async -> [SQLEvent] {
        var all: [SQLEvent] = []
        for await event in stream { all.append(event) }
        return all
    }

    @Test func aDraftThatBindsIsFinalAtOnce() async {
        let model = assistant(.statements(["```sql\nSELECT 1;\n```"]))
        let all = await events(model.sql(for: request, binder: CannedBinder { _ in nil }))
        #expect(all == [.candidate("SELECT 1"), .final(sql: "SELECT 1", drafts: 1)])
        #expect(SQLText.statement(in: "  SELECT 2 ;; \n") == "SELECT 2" && SQLText.statement(in: "```\nFROM t\n```\nThat is all.") == "FROM t")
    }

    @Test func anErrorGoesBackToTheModelWithDuckDBsWordsAtMostThreeTimes() async {
        let model = assistant(.statements(["bad 1", "bad 2", "good"]))
        let all = await events(model.sql(for: request, binder: CannedBinder { $0.hasPrefix("bad") ? "no such column in \($0)" : nil }))
        #expect(all == [.candidate("bad 1"), .bindError(sql: "bad 1", message: "no such column in bad 1"), .repaired("bad 2"),
                        .bindError(sql: "bad 2", message: "no such column in bad 2"), .repaired("good"), .final(sql: "good", drafts: 3)])
        #expect(model.draftRequests.map(\.attempts) == [[], [SQLAttempt(sql: "bad 1", error: "no such column in bad 1")],
                                                         [SQLAttempt(sql: "bad 1", error: "no such column in bad 1"), SQLAttempt(sql: "bad 2", error: "no such column in bad 2")]])
        // It never binds: the first draft and three repairs, then the last one with its error.
        let hopeless = assistant(.statements(["bad"]))
        let none = await events(hopeless.sql(for: request, binder: CannedBinder { _ in "never" }))
        #expect(none.last == .unbound(sql: "bad", message: "never") && hopeless.draftRequests.count == 4 && none.filter(\.isLast).count == 1)
    }

    @Test func wordsInsteadOfAStatementAreAnAnswerAndFailuresEndIt() async {
        let spoken = await events(assistant(.answer("Parquet is columnar.")).sql(for: request, binder: CannedBinder { _ in nil }))
        #expect(spoken.last == .answered && spoken.dropLast().allSatisfy { if case .text = $0 { return true } else { return false } })
        #expect(await events(assistant(.fail(.outOfMemory)).sql(for: request, binder: CannedBinder { _ in nil })) == [.failed(.outOfMemory)])
        #expect(await events(MockAssistant(library: MockModelLibrary()).sql(for: request, binder: CannedBinder { _ in nil })) == [.failed(.noModel)])
    }
}
