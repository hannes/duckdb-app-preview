// What is sent while a question is being worked on waits, and goes together as the next
// turn (Sources/Workbench/Ask/AskQueue.swift). Against the scripted assistant, on the mock engine.
import Assistant
import DuckDBEngine
import DuckDBEngineMock
import Foundation
import Testing
@testable import Workbench

@MainActor
private func conversation(on model: DatabaseWindowModel, _ script: MockScript) -> (AskConversationModel, MockAssistant) {
    let assistant = MockAssistant(library: MockModelLibrary(physicalMemory: 16 << 30, ready: ["slide-rule-12b"]), fallback: script)
    let ask = model.ask
    ask.assistant = assistant
    ask.knowledge = InMemoryKnowledgeSource()
    ask.usesToolSession = true
    ask.model = { MockModelLibrary.catalogue[1] }
    return (ask, assistant)
}

private let slow = MockScript([.wait(0.2), .say("Done.")])

@Suite @MainActor struct WhatIsSentWhileItWorks {
    @Test func aMessageSentWhileATurnRunsIsQueuedAndNotLost() async throws {
        let (_, window) = try await mockWindow()
        let (ask, assistant) = conversation(on: window, slow)
        var changes: [AskConversationModel.Change] = []
        ask.onChange = { changes.append($0) }
        ask.ask("first")
        ask.draft = "and then by month"
        // No turn begins; the text waits, and has left the input.
        #expect(ask.isRunning && ask.ask("  and then by month  ") == nil)
        #expect(ask.queue.map(\.text) == ["and then by month"] && ask.turns.count == 1 && ask.draft.isEmpty && changes.contains(.queue))
        #expect(!ask.queueWaitsForThePerson)
        // Nothing but spaces is nothing.
        ask.ask("   ")
        #expect(ask.queue.count == 1)
        // When the turn has ended by itself it is asked.
        await ask.waitUntilIdle()
        #expect(ask.queue.isEmpty && ask.turns.map(\.question) == ["first", "and then by month"] && ask.turns.allSatisfy { $0.state == .finished })
        #expect(assistant.requests.map(\.question) == ["first", "and then by month"])
    }

    @Test func threeQueuedMessagesBecomeOneTurnInOrderWhenTheTurnEnds() async throws {
        let (_, window) = try await mockWindow()
        let (ask, assistant) = conversation(on: window, slow)
        ask.ask("first")
        for text in ["only for 2024", "by month instead", "and sort it"] { ask.ask(text) }
        #expect(ask.queue.count == 3 && ask.turns.count == 1)
        await ask.waitUntilIdle()
        // One turn, shown as it was written, one message to a line; the model gets one message.
        #expect(ask.turns.count == 2 && ask.turns[1].question == "only for 2024\nby month instead\nand sort it" && ask.turns[1].state == .finished && ask.queue.isEmpty)
        #expect(assistant.requests.count == 2 && assistant.requests[1].question == "only for 2024\nby month instead\nand sort it")
        #expect(assistant.requests[1].history.map(\.question) == ["first"])

        // A turn that fails has ended by itself as well: what waits is asked.
        assistant.setFallback(DemoScripts.failsOutOfMemory)
        ask.ask("this one fails")
        ask.ask("after the failure")
        for _ in 0..<4000 where ask.progressText != "Loading the model…" { try await Task.sleep(nanoseconds: 5_000_000) }
        assistant.setFallback(slow)
        await ask.waitUntilIdle()
        #expect(ask.turns.count == 4 && ask.turns[2].state == .failed && ask.turns[3].question == "after the failure" && ask.turns[3].state == .finished, "\(ask.turns.map { "\($0.question): \($0.state)" })")
    }

    @Test func whatWaitsIsNotAskedOnceTheTabIsClosed() async throws {
        let (_, window) = try await mockWindow()
        let (ask, assistant) = conversation(on: window, MockScript([.say("Done.")]))
        ask.ask("first")
        await ask.waitUntilIdle()
        // A turn has ended by itself with something waiting, and the tab is closed before the queue had its moment.
        ask.enqueue(text: "after the tab was closed", dropped: nil)
        ask.turnEnded()
        ask.retire()
        await ask.waitUntilIdle()
        #expect(ask.turns.map(\.question) == ["first"] && assistant.requests.map(\.question) == ["first"])
    }

    @Test func aQueuedMessageCanBeRemoved() async throws {
        let (_, window) = try await mockWindow()
        let (ask, assistant) = conversation(on: window, slow)
        ask.ask("first")
        for text in ["one", "two", "three"] { ask.ask(text) }
        ask.removeQueued(ask.queue[1].id)
        #expect(ask.queue.map(\.text) == ["one", "three"])
        await ask.waitUntilIdle()
        #expect(ask.turns.count == 2 && ask.turns[1].question == "one\nthree" && assistant.requests.last?.question == "one\nthree")
        // All of them removed: the turn ends and nothing follows.
        ask.ask("again")
        ask.ask("never mind")
        ask.removeQueued(ask.queue[0].id)
        await ask.waitUntilIdle()
        #expect(ask.turns.count == 3 && ask.queue.isEmpty && !ask.isRunning)
    }

    @Test func stopKeepsTheQueueAndSendsNothingByItself() async throws {
        let (_, window) = try await mockWindow()
        let (ask, assistant) = conversation(on: window, DemoScripts.neverEnds)
        ask.ask("every customer")
        ask.ask("and their orders")
        ask.ask("for 2024")
        ask.cancel()
        // (Sent after Stop was pressed, before the turn has wound down: it waits like the others.)
        ask.ask("sorted")
        await ask.waitUntilIdle()
        for _ in 0..<20 { await Task.yield() }
        #expect(!ask.isRunning && ask.turns.count == 1 && ask.turns[0].state == .cancelled)
        #expect(ask.queue.map(\.text) == ["and their orders", "for 2024", "sorted"] && ask.queueWaitsForThePerson && assistant.requests.count == 1)
        // A question asked now is asked by itself, and its end does not send what was stopped either.
        assistant.setFallback(slow)
        #expect(ask.ask("something else") != nil)
        await ask.waitUntilIdle()
        for _ in 0..<20 { await Task.yield() }
        #expect(ask.turns.map(\.question) == ["every customer", "something else"] && ask.queue.count == 3 && !ask.isRunning)
        // One can still be taken out; then the person sends the rest: one turn.
        ask.removeQueued(ask.queue[2].id)
        let id = try #require(ask.sendQueued())
        await ask.waitUntilIdle()
        #expect(ask.turns.count == 3 && ask.turns[2].id == id && ask.turns[2].question == "and their orders\nfor 2024" && ask.queue.isEmpty && !ask.queueWaitsForThePerson)
        #expect(assistant.requests.last?.question == "and their orders\nfor 2024")
        // With nothing waiting there is nothing to send.
        #expect(ask.sendQueued() == nil)
    }

    @Test func aDropAndATextQueuedTogetherGoInOrder() async throws {
        let (_, window) = try await mockWindow()
        let (ask, assistant) = conversation(on: window, slow)
        let folder = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let ducks = folder.appendingPathComponent("ducks.csv"), ponds = folder.appendingPathComponent("ponds.csv")
        try "id,name\n1,Donald\n2,Daisy\n".write(to: ducks, atomically: true, encoding: .utf8)
        try "id,pond\n1,north\n".write(to: ponds, atomically: true, encoding: .utf8)
        ask.ask("first")
        // A text, a drop, a text, and a drop with the question typed for it: one queue, in that order.
        ask.ask("how many are there?")
        #expect(ask.investigate([ducks]) == nil)
        ask.ask("and which is the oldest?")
        #expect(ask.investigate([ponds], question: "do the ids match?") == nil)
        #expect(ask.queue.map(\.words) == ["how many are there?", "ducks.csv", "and which is the oldest?", "ponds.csv: do the ids match?"] && ask.queuedDrops == 2)
        await ask.waitUntilIdle()
        // One turn: what was dropped is what it is about, the texts are its question, in the order they were written.
        let turn = try #require(ask.turns.last)
        let texts = "how many are there?\nand which is the oldest?\ndo the ids match?"
        #expect(ask.turns.count == 2 && ask.queue.isEmpty && turn.state == .finished)
        #expect(turn.dropped == [ducks, ponds].map { $0.standardizedFileURL.path } && turn.question == "2 files\n" + texts)
        #expect(ask.subjects.map(\.name) == ["ducks.csv", "ponds.csv"])
        let asked = try #require(assistant.requests.last?.question)
        #expect(assistant.requests.count == 2 && asked.hasPrefix("The person dropped 2 files on the window.") && asked.contains("They ask about it: " + texts) && asked.contains("ducks.csv") && asked.contains("ponds.csv"))

        // A drop alone that waited is investigated as a drop is: the turn has its name.
        ask.ask("again")
        ask.investigate([ducks])
        await ask.waitUntilIdle()
        #expect(ask.turns.count == 4 && ask.turns[3].question == "ducks.csv" && ask.turns[3].dropped?.count == 1)
    }

    @Test func theQueueSurvivesASaveAndRestoreAsUnsentTextAndIsNotSentOnLaunch() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TabStore(directory: directory)
        let engine = MockEngine()
        engine.latency = 0
        var window = DatabaseWindowModel(engine: engine, location: .memory, store: store, key: "ask-queue-test")
        try await window.open()
        let (ask, _) = conversation(on: window, DemoScripts.neverEnds)
        ask.ask("every customer")
        ask.ask("and their orders, with SECRET 'abc'")
        ask.ask("for 2024")
        let waiting = ask.queue
        window.saveNow()
        // (The app is killed in the middle of the turn.)
        ask.cancel()
        await ask.waitUntilIdle()

        window = DatabaseWindowModel(engine: engine, location: .memory, store: store, key: "ask-queue-test")
        let (restored, assistant) = conversation(on: window, slow)
        #expect(restored.queue == waiting && restored.queue.map(\.text) == ["and their orders, with SECRET '•••'", "for 2024"] && restored.queueWaitsForThePerson)
        try await window.open()
        await restored.waitUntilIdle()
        for _ in 0..<20 { await Task.yield() }
        // Nothing was asked by the launch, and a question asked now does not take the queue along.
        #expect(restored.turns.count == 1 && restored.turns[0].state != .running && !restored.isRunning && assistant.requests.isEmpty)
        restored.ask("something new")
        await restored.waitUntilIdle()
        for _ in 0..<20 { await Task.yield() }
        #expect(restored.turns.count == 2 && restored.queue == waiting && assistant.requests.count == 1)
        // It is kept as long as it waits, and goes when the person sends it.
        #expect(restored.persisted.queued == waiting && PersistedConversation(turns: []).queued == nil)
        restored.sendQueued()
        await restored.waitUntilIdle()
        #expect(restored.turns.count == 3 && restored.turns[2].question == "and their orders, with SECRET '•••'\nfor 2024" && restored.persisted.queued == nil)
    }
}
