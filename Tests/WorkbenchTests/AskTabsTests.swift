// Several conversations in one window, as tabs of the Ask surface (Sources/Workbench/Ask/AskWindow.swift),
// and the one line their turns stand in for the model (AskTurnLine.swift). Against the
// scripted assistant, on the mock engine.
import Assistant
import DuckDBEngine
import DuckDBEngineMock
import Foundation
import Testing
@testable import Workbench

/// A window whose conversations, the ones to come too, ask one scripted assistant in one line.
@MainActor
private func asking(_ window: DatabaseWindowModel, _ fallback: MockScript = MockScript([.say("Done.")]), line: AskTurnLine? = AskTurnLine()) -> MockAssistant {
    let assistant = MockAssistant(library: MockModelLibrary(physicalMemory: 16 << 30, ready: ["slide-rule-12b"]), fallback: fallback)
    window.forEveryConversation { conversation in
        conversation.assistant = assistant
        conversation.knowledge = InMemoryKnowledgeSource()
        conversation.usesToolSession = true
        conversation.model = { MockModelLibrary.catalogue[1] }
        conversation.line = line
        // (The mock engine's canned results ignore a LIMIT: the cap is put above them.)
        conversation.basePolicy = PreviewPolicy(rowLimit: 100_000_000)
    }
    return assistant
}

private func query(_ sql: String) -> MockStep { .call(ToolName.runQuery, ["sql": sql]) }
private let slow = MockScript([.wait(0.25), .say("Done.")])
private let counted = MockScript([query("SELECT count(*) AS n FROM orders"), .say("{{result:$last}}")])

@Suite @MainActor struct TheLineForTheModel {
    @Test func turnsAreLetThroughOneAtATimeInTheOrderTheyCame() async {
        let line = AskTurnLine()
        let first = UUID(), second = UUID(), third = UUID()
        var order: [String] = []
        #expect(await line.enter(first) { order.append("first waits") })
        #expect(line.isBusy && order.isEmpty)
        let two = Task { @MainActor in order.append(await line.enter(second) { order.append("second waits") } ? "second" : "second left") }
        let three = Task { @MainActor in order.append(await line.enter(third) { order.append("third waits") } ? "third" : "third left") }
        while line.waitingCount < 2 { await Task.yield() }
        #expect(order == ["second waits", "third waits"])
        // One that leaves while it waits is told so, and the one behind it keeps its place.
        line.leave(second)
        await two.value
        #expect(order.last == "second left" && line.waitingCount == 1 && line.isBusy)
        line.leave(first)
        await three.value
        #expect(order.last == "third" && line.isBusy)
        // Leaving twice, or without having entered, changes nothing.
        line.leave(first)
        line.leave(UUID())
        #expect(line.isBusy)
        line.leave(third)
        #expect(!line.isBusy && line.waitingCount == 0)
    }
}

@Suite @MainActor struct SeveralConversationsInOneWindow {
    /// A conversation that was kept damaged (a value of another kind where one is expected, by a later build or
    /// by a hand) does not take the window's query tabs with it: what of it can be read is read.
    @Test func aConversationThatWasKeptDamagedDoesNotTakeTheQueryTabsWithIt() throws {
        var turn = AskTurn(question: "How many orders?", askedAt: Date(timeIntervalSince1970: 1_700_000_000))
        turn.state = .finished
        var workspace = PersistedTabs(tabs: [PersistedTab(number: 1, text: "SELECT 'kept'")], selected: 0, nextNumber: 2)
        workspace.ask = PersistedConversation(turns: [turn])
        workspace.askTabs = [PersistedConversation(turns: [turn]), PersistedConversation(turns: [turn])]
        workspace.askClosed = [PersistedConversation(turns: [turn])]
        var keys = try #require(JSONSerialization.jsonObject(with: try JSONEncoder().encode(workspace)) as? [String: Any])
        var ask = try #require(keys["ask"] as? [String: Any])
        ask["id"] = "not an id"
        ask["subjects"] = 7
        ask["draft"] = ["a", "b"]
        ask["nextResult"] = "two"
        ask["queued"] = "waiting"
        ask["title"] = 3
        ask["unseen"] = "yes"
        ask["version"] = "one"
        keys["ask"] = ask
        var tabs = try #require(keys["askTabs"] as? [[String: Any]])
        tabs[0]["turns"] = ["not": "a list"]
        keys["askTabs"] = tabs
        keys["askClosed"] = [5, "words"]
        let read = try JSONDecoder().decode(PersistedTabs.self, from: try JSONSerialization.data(withJSONObject: keys))
        #expect(read.tabs.map(\.text) == ["SELECT 'kept'"])
        #expect(read.ask?.turns.map(\.question) == ["How many orders?"] && read.ask?.subjects == nil && read.ask?.draft == nil)
        #expect(read.askTabs?.map(\.turns.count) == [0, 1])
        #expect(read.askClosed?.isEmpty != false)
    }

    @Test func aNewConversationIsATabOfItsOwnAfterTheSelectedOne() async throws {
        let (_, window) = try await mockWindow()
        let assistant = asking(window, counted)
        var changes = 0
        window.onConversationsChange = { changes += 1 }
        let first = window.ask
        #expect(window.conversations.count == 1 && first.title == "New Conversation")
        first.ask("How many orders are there in all of the years that we have on record?")
        await first.waitUntilIdle()
        #expect(first.title == "How many orders are there in all of the…" && changes > 0)

        let second = window.newConversation()
        #expect(window.conversations.count == 2 && window.selectedConversation == 1 && window.ask === second && second.id != first.id)
        #expect(second.turns.isEmpty && second.title == "New Conversation" && second.isInFront && !first.isInFront)
        second.draft = "typed in the second"
        second.addSubject(URL(fileURLWithPath: NSTemporaryDirectory()))
        second.ask("And the customers?")
        await second.waitUntilIdle()
        // Its own turns, its own context (nothing of the first conversation goes to the model), its own results.
        #expect(first.turns.map(\.question) == ["How many orders are there in all of the years that we have on record?"] && second.turns.map(\.question) == ["And the customers?"])
        #expect(assistant.requests.count == 2 && assistant.requests[1].history.isEmpty)
        #expect(first.subjects.isEmpty && second.subjects.count == 1 && first.draft.isEmpty)
        #expect(first.slot(for: "r1") != nil && second.slot(for: "r1") != nil && first.slot(for: "r1") !== second.slot(for: "r1"))
        // A follow-up in the first carries the first's turn only.
        window.selectConversation(0)
        first.ask("By year?")
        await first.waitUntilIdle()
        #expect(assistant.requests[2].history.map(\.question) == [first.turns[0].question] && second.turns.count == 1)

        // A third one stands after the selected one; tabs can be moved, renamed, and gone through.
        let third = window.newConversation()
        #expect(window.conversations.map(\.id) == [first.id, third.id, second.id] && window.selectedConversation == 1)
        window.moveConversation(from: 1, to: 2)
        #expect(window.conversations.map(\.id) == [first.id, second.id, third.id] && window.ask === third)
        window.selectNeighbouringConversation(1)
        #expect(window.ask === first)
        window.selectNeighbouringConversation(-1)
        #expect(window.ask === third)
        window.rename(second, to: "  Customers ")
        #expect(second.title == "Customers")
        window.rename(second, to: "")
        #expect(second.title == "And the customers?" && second.customTitle == nil)
        // A name is one line, cut at a word; what was dropped names its turn and so its tab.
        #expect(AskConversationModel.shortTitle("  one\n two ") == "one" && AskConversationModel.shortTitle(String(repeating: "x", count: 60)).count == 45)
    }

    @Test func aTurnInASecondTabWaitsForTheFirstAndSaysSo() async throws {
        let (_, window) = try await mockWindow()
        let assistant = asking(window, slow)
        let first = window.ask
        let second = window.newConversation()
        let a = try #require(first.ask("first tab"))
        let b = try #require(second.ask("second tab"))
        // The second turn exists, shows as working, and says what it waits for; the model has one request.
        try await waitUntil("the second turn to stand in the line") { second.isWaitingInLine }
        #expect(first.isRunning && second.isRunning && second.progressText == "Waiting for another conversation to finish…")
        #expect(!first.isWaitingInLine && first.progressText != second.progressText)
        try await waitUntil("the first turn to reach the model") { assistant.requests.count == 1 }
        #expect(assistant.requests.map(\.question) == ["first tab"] && second.isWaitingInLine)
        // What is sent to the tab that waits is queued there, as while any turn runs.
        #expect(second.ask("and more") == nil && second.queue.map(\.text) == ["and more"] && first.queue.isEmpty)
        await first.waitUntilIdle()
        #expect(first.turns[0].id == a && first.turns[0].state == .finished && first.turns[0].answer == "Done.")
        try await waitUntil("the second turn to be let through") { !second.isWaitingInLine }
        #expect(second.isRunning && second.progressText != "Waiting for another conversation to finish…")
        await second.waitUntilIdle()
        // Neither failed, neither has the other's words, and the queued message was the tab's next turn.
        #expect(second.turns.map(\.question) == ["second tab", "and more"] && second.turns[0].id == b && second.turns.allSatisfy { $0.state == .finished && $0.answer == "Done." })
        #expect(assistant.requests.map(\.question) == ["first tab", "second tab", "and more"] && first.turns.count == 1)
    }

    @Test func aTurnThatWaitsCanBeStoppedAndLeavesTheOthersAlone() async throws {
        let (_, window) = try await mockWindow()
        let assistant = asking(window, slow)
        let first = window.ask, second = window.newConversation(), third = window.newConversation()
        first.ask("one")
        second.ask("two")
        third.ask("three")
        try await waitUntil("two turns to wait") { second.isWaitingInLine && third.isWaitingInLine }
        // Stop in the second tab: its turn ends now, as cancelled; the model never saw it.
        second.cancel()
        #expect(!second.isRunning && second.turns[0].state == .cancelled && second.progressText == nil && !second.isWaitingInLine)
        #expect(first.isRunning && third.isRunning)
        await first.waitUntilIdle()
        await third.waitUntilIdle()
        await second.waitUntilIdle()
        #expect(first.turns[0].state == .finished && third.turns[0].state == .finished && assistant.requests.map(\.question) == ["one", "three"])
        // The line is free again: the next question is asked at once.
        second.ask("two again")
        #expect(!second.isWaitingInLine)
        await second.waitUntilIdle()
        #expect(second.turns.map(\.state) == [.cancelled, .finished])
    }

    @Test func conversationsOfTwoWindowsStandInTheSameLine() async throws {
        let (_, one) = try await mockWindow()
        let (_, other) = try await mockWindow()
        let line = AskTurnLine()
        _ = asking(one, slow, line: line)
        _ = asking(other, slow, line: line)
        one.ask.ask("here")
        other.ask.ask("there")
        try await waitUntil("the other window's turn to wait") { other.ask.isWaitingInLine }
        await one.ask.waitUntilIdle()
        await other.ask.waitUntilIdle()
        #expect(one.ask.turns[0].state == .finished && other.ask.turns[0].state == .finished && !line.isBusy)
    }

    @Test func closingATabThatWorksCancelsItsTurnAndTheNextGoesOn() async throws {
        let engine = MockEngine()
        engine.latency = 0
        let persistence = InMemoryResultPersistence()
        let window = DatabaseWindowModel(engine: engine, location: .memory)
        window.makeResultPersistence = { _ in persistence }
        try await window.open()
        let assistant = asking(window, counted)
        assistant.add(.words("forever", script: DemoScripts.neverEnds))
        let first = window.ask
        first.ask("How many orders?")
        await first.waitUntilIdle()
        try await waitUntil("the first answer's rows to be kept") { first.turns[0].dataBlocks.allSatisfy { $0.keptID != nil } }
        #expect(persistence.records.count == 1)
        first.ask("Count them forever")
        try await waitUntil("the endless turn to be at work") { first.turns.count == 2 && first.turns[1].steps.count >= 3 }
        let second = window.newConversation()
        second.ask("How many orders?")
        try await waitUntil("the second tab to wait") { second.isWaitingInLine }

        // The only tab cannot be closed (the window closes instead); a working one of several can.
        #expect(window.closeConversation(at: 5) == false)
        #expect(window.closeConversation(at: 0))
        #expect(window.conversations.count == 1 && window.ask === second && second.isInFront)
        // Its turn is stopped, its kept rows are gone from the store, and the tab that waited is answered.
        await first.waitUntilIdle()
        #expect(!first.isRunning && first.turns[1].state == .cancelled)
        await second.waitUntilIdle()
        #expect(second.turns[0].state == .finished && second.turns[0].dataBlocks.count == 1)
        try await waitUntil("the second answer's rows to be kept") { second.turns[0].dataBlocks.allSatisfy { $0.keptID != nil } }
        #expect(persistence.records.count == 1 && persistence.records.values.allSatisfy { $0.clientInfo?.tabID == second.id })
        #expect(window.closeConversation(at: 0) == false)

        // What was closed can be brought back: questions and answers, the stopped turn as stopped, rows on "Run Again".
        #expect(window.closedConversations.count == 1)
        let back = try #require(window.reopenClosedConversation())
        #expect(window.conversations.count == 2 && window.ask === back && back.id != first.id && window.closedConversations.isEmpty)
        #expect(back.turns.map(\.question) == ["How many orders?", "Count them forever"] && back.turns[0].state == .finished && back.turns[1].state == .interrupted)
        #expect(back.turns[0].dataBlocks.allSatisfy { $0.keptID == nil } && back.slot(for: "r1") == nil)
        await back.rerun("r1")
        #expect(back.slot(for: "r1") != nil)
        // An empty conversation that is closed is not kept.
        window.newConversation()
        window.closeConversation(at: window.selectedConversation)
        #expect(window.closedConversations.isEmpty)
    }

    @Test func anAnswerThatCameWhileAnotherTabWasInFrontIsMarkedUntilItIsLookedAt() async throws {
        let (_, window) = try await mockWindow()
        _ = asking(window, slow)
        let first = window.ask
        first.ask("one")
        let second = window.newConversation()
        #expect(first.isRunning && !first.hasUnseenAnswer)
        await first.waitUntilIdle()
        #expect(first.hasUnseenAnswer && !second.hasUnseenAnswer)
        window.selectConversation(0)
        #expect(!first.hasUnseenAnswer)
        // One that ends in front is seen; one that was stopped has nothing to show.
        first.ask("two")
        await first.waitUntilIdle()
        second.ask("three")
        window.selectConversation(0)
        window.selectConversation(1)
        window.selectConversation(0)
        second.cancel()
        await second.waitUntilIdle()
        #expect(!first.hasUnseenAnswer && !second.hasUnseenAnswer)
    }
}

@Suite @MainActor struct ConversationTabsAcrossLaunches {
    private func stores(_ directory: URL) -> (SessionStore, TabStore) {
        let session = SessionStore(directory: directory.appendingPathComponent("Session"), scheduler: FakeSessionClock(), writesInline: true)
        session.load()
        let store = TabStore(directory: directory.appendingPathComponent("tabs"))
        store.backing = session
        return (session, store)
    }

    @Test func allTabsComeBackInTheirOrderWithTheSelectionTheirTurnsAndTheirRows() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var (session, store) = stores(directory)
        let engine = MockEngine()
        engine.latency = 0
        let persistence = InMemoryResultPersistence()
        var window = DatabaseWindowModel(engine: engine, location: .memory, store: store, key: "ask-tabs")
        window.makeResultPersistence = { _ in persistence }
        try await window.open()
        let assistant = asking(window, counted)
        assistant.add(.words("forever", script: DemoScripts.neverEnds))
        let first = window.ask
        first.ask("How many orders?")
        await first.waitUntilIdle()
        let second = window.newConversation()
        second.ask("And how many is that?")
        await second.waitUntilIdle()
        second.draft = "typed and not sent, SECRET 'abc'"
        window.rename(second, to: "Counting")
        let third = window.newConversation()
        third.addSubject(URL(fileURLWithPath: NSTemporaryDirectory()))
        // Order: first, third, second; the third one closed and another made, so that one is among the closed.
        window.moveConversation(from: 2, to: 1)
        let fourth = window.newConversation()
        fourth.ask("Something to close")
        await fourth.waitUntilIdle()
        window.closeConversation(at: window.selectedConversation)
        #expect(window.conversations.map(\.id) == [first.id, third.id, second.id])
        try await waitUntil("the rows to be kept") { (first.turns + second.turns).flatMap(\.dataBlocks).allSatisfy { $0.keptID != nil } && persistence.records.count == 2 }
        // In the first tab a turn is at work, in the third one waits behind it with a message queued, when the app goes down.
        first.ask("Count them forever")
        third.ask("What is in here?")
        third.ask("and how much")
        try await waitUntil("the turns to be under way") { first.turns.count == 2 && first.turns[1].steps.count >= 3 && third.isWaitingInLine }
        window.selectConversation(2)
        window.saveNow()
        // (The app is killed: nothing is closed in order. What was written at each change is what there is.)
        session.flush()
        let ids = window.conversations.map(\.id), before = window.conversations.map(\.turns)
        for conversation in window.conversations { conversation.cancel() }
        for conversation in window.conversations { await conversation.waitUntilIdle() }

        (session, store) = stores(directory)
        window = DatabaseWindowModel(engine: engine, location: .memory, store: store, key: "ask-tabs")
        window.makeResultPersistence = { _ in persistence }
        #expect(window.conversations.map(\.id) == ids && window.selectedConversation == 2 && window.ask.id == second.id)
        #expect(window.conversations.map(\.title) == ["How many orders?", "What is in here?", "Counting"])
        let (one, three, two) = (window.conversations[0], window.conversations[1], window.conversations[2])
        // (The session store writes dates to the second: the turns are compared without the moment they were asked.)
        func same(_ turn: AskTurn, _ other: AskTurn) -> Bool {
            var turn = turn
            turn.askedAt = other.askedAt
            return turn == other
        }
        let firstIsBack = same(one.turns[0], before[0][0]), secondIsBack = two.turns.count == 1 && same(two.turns[0], before[2][0])
        #expect(firstIsBack && secondIsBack)
        #expect(two.draft == "typed and not sent, SECRET '•••'" && two.isInFront && !one.isInFront)
        // The turns that were under way are marked so; the queued message is back, held; nothing runs by itself.
        #expect(one.turns[1].state == .interrupted && three.turns[0].state == .interrupted && three.queue.map(\.text) == ["and how much"] && three.queueWaitsForThePerson)
        #expect(three.subjects.count == 1 && window.conversations.allSatisfy { !$0.isRunning })
        #expect(window.closedConversations.map { $0.turns.map(\.question) } == [["Something to close"]])
        // The rows come back to the tab that kept them, and nothing of any tab is thrown away at the open.
        #expect(one.slot(for: "r1") == nil && two.slot(for: "r1") == nil)
        try await window.open()
        #expect(one.slot(for: "r1") != nil && two.slot(for: "r1") != nil && persistence.records.count == 2)
        // And it goes on: the tabs ask in turn again.
        let again = asking(window, counted)
        two.ask("Once more?")
        await two.waitUntilIdle()
        #expect(two.turns.count == 2 && two.turns[1].state == .finished && again.requests.first?.history.map(\.question) == ["And how many is that?"])
    }

    @Test func aStateWithOneConversationFromBeforeTheTabsIsOneTabWithEverythingInIt() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (session, store) = stores(directory)
        // What a build before the tabs wrote: the workspace with `ask` and nothing else about conversations.
        var turn = AskTurn(question: "How many orders?", askedAt: Date(timeIntervalSince1970: 1_700_000_000))
        turn.state = .finished
        turn.answer = "There are 12."
        var block = AskDataBlock(id: "r1", sql: "SELECT count(*) FROM orders", style: .value)
        block.keptID = "result-7"
        turn.blocks = [.prose("There are 12."), .data(block)]
        var old = PersistedConversation(turns: [turn])
        old.draft = "and by month"
        old.queued = [AskQueued(text: "waiting")]
        old.subjects = [AskSubject(path: "/tmp/orders.csv")]
        old.nextResult = 2
        var workspace = PersistedTabs(tabs: [PersistedTab(number: 1, text: "SELECT 1")], selected: 0, nextNumber: 2)
        workspace.ask = old
        let written = try JSONEncoder().encode(workspace)
        let keys = try #require(JSONSerialization.jsonObject(with: written) as? [String: Any])
        #expect(keys["ask"] != nil && keys["askTabs"] == nil && keys["askSelected"] == nil)
        session.setWorkspace(try JSONDecoder().decode(PersistedTabs.self, from: written), for: "before-tabs")

        let engine = MockEngine()
        engine.latency = 0
        let window = DatabaseWindowModel(engine: engine, location: .memory, store: store, key: "before-tabs")
        #expect(window.conversations.count == 1 && window.selectedConversation == 0 && window.closedConversations.isEmpty)
        let ask = window.ask
        #expect(ask.id == old.id && ask.turns == [turn] && ask.draft == "and by month" && ask.queue.map(\.text) == ["waiting"] && ask.subjects.map(\.path) == ["/tmp/orders.csv"])
        #expect(ask.turns[0].dataBlocks.first?.keptID == "result-7" && ask.title == "How many orders?")
        // One conversation is still written exactly as before: a build from before the tabs reads it whole.
        window.saveNow()
        let again = try #require(session.workspace("before-tabs"))
        #expect(again.ask == old && again.askTabs == nil && again.askSelected == nil && again.askClosed == nil)
        // With a second tab, `ask` is the one in front (what an older build would show) and the tabs are beside it.
        window.newConversation().draft = "second"
        window.saveNow()
        let both = try #require(session.workspace("before-tabs"))
        #expect(both.askTabs?.map(\.id) == [old.id, window.ask.id] && both.askSelected == 1 && both.ask?.draft == "second" && both.conversations.count == 2)
        // And a state that an older build wrote back after that (it knows `ask` only) is one tab again.
        var downgraded = both
        downgraded.askTabs = nil
        downgraded.askSelected = nil
        #expect(downgraded.conversations.map(\.id) == [window.ask.id])
    }

    @Test func aQuestionAskedInAnyTabIsWrittenAtOnce() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // (A clock that never fires: only what is written at once reaches the disk.)
        let (session, store) = stores(directory)
        let (_, window) = try await mockWindow(store: store)
        _ = asking(window, slow)
        let key = try #require(window.workspaceKey)
        window.saveDelay = 0
        let second = window.newConversation()
        second.ask("in the second tab")
        try await waitUntil("the workspace to be written") { session.workspace(key)?.askTabs?.count == 2 }
        // (Read as the next launch reads it.)
        func onDisk() -> PersistedTabs? { stores(directory).0.workspace(key) }
        try await waitUntil("the running turn to be on disk") { onDisk()?.askTabs?.last?.turns.first?.state == .running }
        await second.waitUntilIdle()
        try await waitUntil("the finished turn to be on disk") { onDisk()?.askTabs?.last?.turns.first?.state == .finished }
        #expect(onDisk()?.askSelected == 1)
    }
}
