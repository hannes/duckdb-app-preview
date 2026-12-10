// The centre of asking: a question, the statement the model wrote for it, and what DuckDB
// returned. The pipeline is the app's (context, draft, bind, repair, run); the model only
// writes statements. On the mock engine and on DuckDB itself.
import Assistant
import DuckDBEngine
import DuckDBEngineMock
import Foundation
import Testing
@testable import Workbench

@MainActor
private func asking(_ window: DatabaseWindowModel, _ script: SQLScript? = nil) -> (AskConversationModel, MockAssistant) {
    let assistant = MockAssistant.demo()
    if let script { assistant.setSQLFallback(script) }
    let ask = window.ask
    ask.assistant = assistant
    ask.knowledge = InMemoryKnowledgeSource()
    ask.model = { MockModelLibrary.catalogue[1] }
    return (ask, assistant)
}

@MainActor
private func shop(_ scratch: QAScratch, _ location: DatabaseLocation = .memory, persistent: Bool = false) async throws -> DatabaseWindowModel {
    let window = try await scratch.window(location, persistent: persistent)
    let session = try #require(window.selectedTab?.session)
    for statement in [
        "CREATE TABLE customers AS SELECT i AS customer_id, ['Germany', 'Netherlands', 'France', 'Japan'][1 + i % 4] AS country, i % 5 <> 0 AS is_active FROM range(1, 201) t(i)",
        "CREATE TABLE orders AS SELECT i AS order_id, 1 + i % 200 AS customer_id, (10 + i % 90)::DECIMAL(12,2) AS order_total, TIMESTAMP '2026-01-01' + INTERVAL (i) HOUR AS ordered_at FROM range(1, 5001) t(i)",
        "COMMENT ON COLUMN orders.order_total IS 'in euros'",
        "CREATE SEQUENCE ticket",
    ] {
        if case .failed(let error) = await session.run(statement, onProgress: nil).status { Issue.record("\(error)") }
    }
    await window.waitForCatalog()
    return window
}

@Suite @MainActor struct AskingOnTheMockEngine {
    /// evaluation: questions about trips were answered from a table of 300 rows that stood first.
    @Test func theTablesAreNamedBySizeBeforeTheirColumns() {
        let overview = AskTools.tableOverview([("cand", 300), ("hourly", 137_012_142), ("trips", 4_799_838)])
        #expect(overview?.hasPrefix("Tables by size: hourly (") == true)
        let text = overview ?? ""
        let hourly = text.range(of: "hourly")!.lowerBound, trips = text.range(of: "trips (")!.lowerBound, cand = text.range(of: "cand (")!.lowerBound
        #expect(hourly < trips && trips < cand)
        #expect(AskTools.tableOverview([("only", 5)]) == nil && AskTools.tableOverview([]) == nil)
    }

    /// evaluation: invoices with amounts as 116.560,95 and dates as 01.01.1996 were never parsed.
    @Test func numbersWithADecimalCommaAndGermanDatesAreSaidWithTheOptionsThatReadThem() {
        let hint = AskTools.localNotationHint(["Amount (EUR)": ["116.560,95", "40.992,75", "12,50"], "Date": ["01.01.1996", "2.1.1996", "31.12.1997"], "Customer": ["a", "b", "c"]], source: "'~/inv/x.csv'")
        #expect(hint?.contains("\"Amount (EUR)\" holds numbers written with a decimal comma (116.560,95)") == true && hint?.contains("Date holds dates as day.month.year") == true)
        #expect(hint?.hasSuffix("read_csv('~/inv/x.csv', decimal_separator = ',', thousands = '.', dateformat = '%d.%m.%Y') (the same options for a pattern of such files).") == true, "\(hint ?? "")")
        #expect(AskTools.localNotationHint(["name": ["a,b", "c", "d"], "code": ["1.2", "3.4", "5.6"]], source: "'x.csv'") == nil)
    }

    /// What the person did to a turn's views (rows of a step opened, a statement folded, a grid scrolled, selected in
    /// and sized) is kept with the turn, says nothing to the views, and is written and read with the conversation.
    @Test func howATurnsViewsWereLeftIsKeptWithTheTurn() async throws {
        let (_, window) = try await mockWindow()
        let (ask, _) = asking(window)
        let id = try #require(ask.ask("What is our revenue by country?"))
        await ask.waitUntilIdle()
        #expect(ask.turns[0].viewState == nil)
        var said = 0
        ask.onChange = { _ in said += 1 }
        ask.setRowsOpen(true, ofStep: "s1", in: id)
        ask.setRowsOpen(true, ofStep: "s2", in: id)
        ask.setRowsOpen(false, ofStep: "s1", in: id)
        ask.setStatementShown(false, of: "r1", in: id)
        let grid = AskGridState(x: 140, y: 210, selection: GridSelection(anchor: GridCell(row: 20, column: 1), focus: GridCell(row: 22, column: 0)), widths: [0: 350, 1: 420])
        ask.keepGrids(["r1": grid, "r1#2": AskGridState(y: 12)], of: id)
        let state = try #require(ask.turns[0].viewState)
        #expect(state.openRows == ["s2"] && state.statements == ["r1": false] && state.grids?["r1"] == grid && said == 0)
        #expect(grid.gridSelection == GridSelection(anchor: GridCell(row: 20, column: 1), focus: GridCell(row: 22, column: 0)) && !grid.isUntouched && AskGridState().isUntouched)
        let read = try JSONDecoder().decode(AskTurn.self, from: JSONEncoder().encode(ask.turns[0]))
        #expect(read.viewState == state)
        // Nothing left of it: the turn is as one that was never touched (and a turn written before this was kept reads as that).
        ask.setRowsOpen(false, ofStep: "s2", in: id)
        ask.keepGrids([:], of: id)
        #expect(ask.turns[0].viewState?.statements == ["r1": false] && ask.turns[0].viewState?.grids == nil && ask.turns[0].viewState?.openRows == nil)
        ask.keepGrids(["r1": grid], of: UUID())
        #expect(ask.turns[0].viewState?.grids == nil)
        var old = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(ask.turns[0])) as? [String: Any])
        old["viewState"] = nil
        #expect(try JSONDecoder().decode(AskTurn.self, from: JSONSerialization.data(withJSONObject: old)).viewState == nil)
    }

    /// The grids of turns whose views are live are known only to those views: they are asked when the conversation is
    /// written, so that a conversation that is closed, switched away from or written at the app's end keeps them too.
    @Test func theGridsOfLiveViewsAreKeptWhenTheConversationIsWrittenOrClosed() async throws {
        let (_, window) = try await mockWindow()
        let (ask, _) = asking(window)
        let id = try #require(ask.ask("What is our revenue by country?"))
        await ask.waitUntilIdle()
        var grid = AskGridState(x: 140, y: 210, widths: [0: 350])
        var asked = 0
        ask.liveGrids = { asked += 1; return [id: ["r1": grid], UUID(): ["r1": grid]] }
        var said = 0
        ask.onChange = { _ in said += 1 }
        #expect(ask.persisted.turns[0].viewState?.grids == ["r1": grid] && ask.turns[0].viewState?.grids == ["r1": grid] && asked == 1 && said == 0)
        // (As the views have it now: also when that is less than was kept.)
        grid = AskGridState(y: 12)
        #expect(ask.persisted.turns[0].viewState?.grids == ["r1": grid])
        // A second conversation in front, this one closed: it is kept as its views had it, and comes back so.
        grid = AskGridState(x: 5, y: 77)
        window.newConversation()
        let index = try #require(window.conversations.firstIndex { $0 === ask })
        #expect(window.closeConversation(at: index))
        #expect(window.closedConversations.last?.turns.first?.viewState?.grids == ["r1": grid])
        let back = try #require(window.reopenClosedConversation())
        #expect(back.turns.first?.viewState?.grids == ["r1": grid])
        // Closed, it asks no views any more.
        let before = asked
        _ = ask.persisted
        #expect(asked == before)
    }

    /// Another model is chosen, and the answering one removed, while an answer is being written: the answer is
    /// finished by the model that began it and says so; the next question goes to the model that is chosen then.
    @Test func choosingAnotherModelDuringAnAnswerLeavesThatAnswerToItsModel() async throws {
        let (_, window) = try await mockWindow()
        let library = MockModelLibrary(physicalMemory: 16 << 30, ready: ["slide-rule-12b", "abacus-4b"])
        let assistant = MockAssistant.demo(library: library, pace: 0.02)
        let setup = ModelSetupModel(library: library, settings: AskSettings(store: MemoryDefaults()))
        await setup.reload()
        setup.start()
        let ask = window.ask
        ask.assistant = assistant
        ask.knowledge = InMemoryKnowledgeSource()
        ask.model = { [weak setup] in setup?.activeModel }
        #expect(setup.activeModel?.id == "slide-rule-12b")
        let first = try #require(ask.ask("What is our revenue by country?"))
        for _ in 0..<400 where !ask.isRunning || ask.turns.first?.steps.isEmpty != false { try await Task.sleep(nanoseconds: 5_000_000) }
        #expect(ask.isRunning)
        setup.choose("abacus-4b")
        await setup.delete("slide-rule-12b")
        #expect(setup.activeModel?.id == "abacus-4b")
        await ask.waitUntilIdle()
        let answered = try #require(ask.turns.first { $0.id == first })
        #expect(answered.state != .failed && answered.state != .running && answered.model == "Slide Rule 12B", "\(answered.state) \(answered.failure ?? "") \(answered.model ?? "")")
        _ = try #require(ask.ask("And by month?"))
        await ask.waitUntilIdle()
        #expect(ask.turns.last?.model == "Abacus 4B" && ask.turns.last?.state != .failed, "\(ask.turns.last?.failure ?? "")")
        // The last model goes while nothing runs: the next question says that there is none, and is not sent.
        await setup.delete("abacus-4b")
        for _ in 0..<200 where setup.activeModel != nil { try await Task.sleep(nanoseconds: 5_000_000) }
        let sent = assistant.requests.count
        _ = try #require(ask.ask("And by year?"))
        await ask.waitUntilIdle()
        #expect(ask.turns.last?.failureKind == "noModel" && assistant.requests.count == sent)
    }

    @Test func aQuestionBecomesAStatementAndItsResult() async throws {
        let (_, window) = try await mockWindow()
        let (ask, assistant) = asking(window)
        let id = try #require(ask.ask("What is our revenue by country?"))
        #expect(ask.isRunning)
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        #expect(turn.id == id && turn.state == .finished && turn.pipeline == true)
        // One draft that bound: no trace to show. The statement and its rows are the turn.
        #expect(turn.steps.count == 1 && turn.steps[0].outcome?.hasSuffix("rows") == true && turn.traceSummary == "Ran 1 query")
        #expect(turn.blocks.count == 1 && turn.dataBlocks[0].style == .table && turn.dataBlocks[0].sql.hasPrefix("SELECT country"))
        #expect(ask.slot(for: turn.dataBlocks[0].id) != nil && turn.answer.isEmpty)
        // What the model was given: the brief, the schema with its columns, no documentation for a question about data.
        let request = try #require(assistant.draftRequests.first)
        #expect(request.brief.contains("## Your job") && request.schema.contains("customers (table") && request.schema.contains("lifetime_value DECIMAL(12,2) -- All orders, in euros."))
        #expect(request.documentation.isEmpty && request.previous == nil && request.attempts.isEmpty)
    }

    @Test func aFollowUpRefinesTheStatementBefore() async throws {
        let (_, window) = try await mockWindow()
        let (ask, assistant) = asking(window)
        ask.ask("Revenue by country?")
        await ask.waitUntilIdle()
        ask.ask("only for Germany")
        await ask.waitUntilIdle()
        let previous = try #require(assistant.draftRequests.last?.previous)
        #expect(previous.question == "Revenue by country?" && previous.sql.hasPrefix("SELECT country") && !previous.columns.isEmpty)
        #expect(ask.turns[1].dataBlocks[0].sql.contains("WHERE country = 'Germany'") && ask.turns[1].dataBlocks[0].sql.contains(previous.sql))
        #expect(ask.turns.map { $0.dataBlocks[0].id } == ["r1", "r2"])
    }

    @Test func aStatementThatDoesNotBindGoesBackWithDuckDBsWords() async throws {
        let (_, window) = try await mockWindow()
        // (The mock engine refuses a statement that names "nope".)
        let (ask, assistant) = asking(window, .statements(["SELECT sum(nope) FROM orders", "SELECT sum(order_total) FROM orders"]))
        ask.ask("total?")
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        #expect(turn.state == .finished && turn.steps.count == 2 && turn.steps[0].isError && turn.steps[1].isRepair && !turn.steps[1].isError)
        #expect(turn.traceSummary == "Ran 1 query" && turn.failedAttemptsNote == "1 attempt that failed is not shown")
        #expect(turn.dataBlocks.map(\.sql) == ["SELECT sum(order_total) FROM orders"])
        #expect(assistant.draftRequests.map(\.attempts.count) == [0, 1] && assistant.draftRequests[1].attempts[0].error.contains("does not exist"))
    }

    @Test func aStatementThatNeverBindsIsShownWithItsErrorAndNothingIsMadeUp() async throws {
        let (_, window) = try await mockWindow()
        let (ask, assistant) = asking(window, .statements(["SELECT * FROM nope"]))
        ask.ask("anything")
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        // The first draft and three repairs, then it stops.
        #expect(assistant.draftRequests.count == 4 && turn.steps.count == 4 && turn.steps.allSatisfy(\.isError))
        #expect(turn.state == .failed && turn.failureKind == "unbound" && turn.failure?.contains("does not exist") == true)
        #expect(turn.blocks.isEmpty && turn.steps.last?.sql == "FROM nope" && turn.steps.last?.written == "SELECT * FROM nope")
        #expect(turn.traceSummary == "Tried 4 times: Table with name nope does not exist, not fixed")
    }

    @Test func aWriteIsShownWithARunButtonAndNotRun() async throws {
        let (_, window) = try await mockWindow()
        let (ask, _) = asking(window, .statements(["CREATE TABLE archive AS FROM customers"]))
        ask.ask("archive the customers")
        await ask.waitUntilIdle()
        await window.waitForCatalog()
        let proposal = try #require(ask.turns.first?.proposals.first)
        #expect(ask.turns[0].state == .finished && proposal.state == .pending && ask.turns[0].dataBlocks.isEmpty)
        #expect(!window.catalog.databases[0].schemas.contains { $0.tables.contains { $0.name == "archive" } })
        await ask.runProposal(proposal.id)
        await window.waitForCatalog()
        #expect(window.catalog.databases[0].schemas.contains { $0.tables.contains { $0.name == "archive" } })
    }

    @Test func aQuestionAboutHowSomethingWorksIsAnsweredInWordsFromTheDocumentation() async throws {
        let (_, window) = try await mockWindow()
        let (ask, assistant) = asking(window)
        ask.ask("How do I read a CSV file that uses semicolons?")
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        #expect(turn.state == .finished && turn.steps.isEmpty && turn.dataBlocks.isEmpty)
        #expect(turn.blocks.count == 1 && turn.citations.map(\.heading) == ["Reading CSV Files", "Reading CSV Files › Options"])
        // The passages were looked up by the app and handed to the model with the question.
        #expect(assistant.draftRequests[0].documentation.contains { $0.id == "csv/options" })
        #expect(AskPipeline.wantsDocumentation("how do I pivot?") && !AskPipeline.wantsDocumentation("revenue by country"))
    }

    @Test func cancellingStopsTheModelAndFailuresAreSaid() async throws {
        let (_, window) = try await mockWindow()
        let (ask, _) = asking(window, .hang)
        ask.ask("take your time")
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(ask.isRunning)
        ask.cancel()
        await ask.waitUntilIdle()
        #expect(ask.turns[0].state == .cancelled && !ask.isRunning)
        ask.ask("does this fit into memory?")
        await ask.waitUntilIdle()
        #expect(ask.turns[1].state == .failed && ask.turns[1].failureKind == "outOfMemory")
    }

    @Test func theTurnAndItsRowsComeBackAfterARelaunch() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TabStore(directory: directory)
        let engine = MockEngine()
        engine.latency = 0
        let persistence = InMemoryResultPersistence()
        var window = DatabaseWindowModel(engine: engine, location: .memory, store: store, key: "ask-pipeline")
        window.makeResultPersistence = { _ in persistence }
        try await window.open()
        let (ask, _) = asking(window, .statements(["SELECT sum(nope) FROM orders", "SELECT sum(order_total) FROM orders"]))
        ask.ask("total?")
        await ask.waitUntilIdle()
        let before = ask.turns
        #expect(before[0].dataBlocks[0].keptID != nil && persistence.records.count == 1)
        window.saveNow()
        window = DatabaseWindowModel(engine: engine, location: .memory, store: store, key: "ask-pipeline")
        window.makeResultPersistence = { _ in persistence }
        #expect(window.ask.turns == before && window.ask.turns[0].traceSummary == "Ran 1 query")
        try await window.open()
        #expect(window.ask.slot(for: "r1") != nil && persistence.records.count == 1)
    }
}

@Suite @MainActor struct AskingOnDuckDB {
    @Test func theModelIsToldWhatThereIsWithSampleValues() async throws {
        let scratch = try QAScratch()
        let window = try await shop(scratch)
        let instance = try #require(window.instance)
        let file = scratch.file("readings.csv")
        try "station;day;celsius\nA;2026-01-01;3.5\n".write(to: file, atomically: true, encoding: .utf8)
        let tools = AskTools(instance: instance, session: try instance.newSession(), syntax: window.engine.syntax, policy: AskPolicy.policy(from: .standard), knowledge: nil,
                             subjects: [AskSubject(path: file.path)])
        // (Not the machine's load: with all tests in parallel the two seconds for a table's first rows ran out and a column came without values.)
        tools.sampleSeconds = 600
        let schema = await tools.schemaDigest()
        #expect(schema.contains("orders (table, about 5.0K rows)") || schema.contains("orders (table"))
        #expect(schema.contains("  order_total DECIMAL(12,2) -- in euros  e.g. 11.00, 12.00, 13.00"))
        #expect(schema.contains("  country VARCHAR  e.g. Netherlands, France, Japan"))
        #expect(schema.contains("file readings.csv: query it with FROM '\(file.path)'") && schema.contains("  celsius DOUBLE"))
        // Too many tables for the model's context: the rest are named.
        #expect(await tools.schemaDigest(maxCharacters: 50).contains("More tables (ask about them by name): orders"))
    }

    @Test func aColumnTheModelMadeUpIsRepairedFromDuckDBsOwnErrorAndTheResultIsARealRun() async throws {
        let scratch = try QAScratch()
        let file = scratch.file("shop.duckdb")
        var window = try await shop(scratch, .file(file), persistent: true)
        var (ask, assistant) = asking(window)
        ask.ask("revenue by month")
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        #expect(turn.state == .finished && turn.steps.count == 2, "\(turn)")
        #expect(turn.traceSummary == "Ran 1 query" && turn.failedAttempts.count == 1)
        #expect(assistant.draftRequests[1].attempts[0].error.contains("order_total"))
        let block = try #require(turn.dataBlocks.first)
        #expect(block.columnNames == ["month", "revenue"] && block.rowCount == 7 && block.isComplete && block.keptID != nil)
        await window.close()
        // The rows are a kept result of the database, like any run's: back with the window.
        window = try await scratch.window(.file(file), persistent: true, open: false)
        #expect(window.ask.turns == [turn])
        try await window.open()
        let slot = try #require(window.ask.slot(for: block.id))
        #expect(slot.base.rowCount == 7 && slot.base.persistentID?.uuidString == block.keptID)
        (ask, assistant) = asking(window)
        ask.ask("which one made no profit?")
        await ask.waitUntilIdle()
        #expect(ask.turns[1].state == .failed && ask.turns[1].failureKind == "unbound" && ask.turns[1].failure?.contains("sales_summary") == true, "\(ask.turns[1].state) \(ask.turns[1].failureKind ?? "-") \(ask.turns[1].failure ?? "-") \(ask.turns[1].steps.map { ($0.sql ?? "") + " => " + ($0.outcome ?? "") })")
        await window.close()
    }

    /// State restoration: a window is shown before its database is open and before what was
    /// attached is back. A question asked in that time waits; it is not answered from a
    /// conversation without a session (nothing binds: a statement that cannot work would be
    /// proposed with "Run This") nor while the engine only parses.
    @Test func aQuestionAskedAtOnceAfterTheWindowCameBackWaitsForItsDatabase() async throws {
        let scratch = try QAScratch()
        let file = scratch.file("shop.duckdb")
        var window = try await shop(scratch, .file(file), persistent: true)
        // Something of the session to bring back, so that the window restores after it opens.
        await qaRun(window, "ATTACH '\(scratch.file("other.duckdb").path)' AS other; SET VARIABLE answer = 42;")
        await window.waitForRestore()
        var (ask, _) = asking(window)
        ask.ask("revenue by month")
        await ask.waitUntilIdle()
        #expect(ask.turns.first?.state == .finished)
        await window.close()

        // Asked while the database is being opened.
        window = try await scratch.window(.file(file), persistent: true, open: false)
        (ask, _) = asking(window)
        let model = window
        let opening = Task { @MainActor in try? await model.open() }
        while window.phase != .opening { await Task.yield() }
        ask.ask("which one made no profit?")
        #expect(ask.isRunning && ask.progressText == "Opening the database…")
        // Cancel does not wait for the database.
        ask.cancel()
        #expect(!ask.isRunning && ask.turns[1].state == .cancelled && ask.progressText == nil)
        ask.ask("which one made no profit?")
        await ask.waitUntilIdle()
        await opening.value
        #expect(window.phase == .open && window.restorePhase == .idle)
        #expect(ask.turns[2].state == .failed && ask.turns[2].failureKind == "unbound" && ask.turns[2].failure?.contains("sales_summary") == true && ask.turns[2].proposals.isEmpty,
                "\(ask.turns[2].state) \(ask.turns[2].failureKind ?? "-") \(ask.turns[2].failure ?? "-")")
        await window.close()

        // Asked the moment the database is open, while what was attached is still being put back.
        window = try await scratch.window(.file(file), persistent: true, open: false)
        (ask, _) = asking(window)
        try await window.open()
        try #require(window.restorePhase == .restoring)
        ask.ask("which one made no profit?")
        #expect(ask.progressText == "Opening the database…")
        await ask.waitUntilIdle()
        #expect(window.restorePhase == .idle)
        let last = try #require(ask.turns.last)
        #expect(last.state == .failed && last.failureKind == "unbound" && last.proposals.isEmpty, "\(last.state) \(last.failureKind ?? "-") \(last.failure ?? "-")")
        await window.close()
    }

    @Test func onlyAStatementThatIsKnownToReadRunsByItself() async throws {
        let scratch = try QAScratch()
        let window = try await shop(scratch)
        let out = scratch.file("out.csv").path
        for sql in ["DELETE FROM customers WHERE NOT is_active", "COPY orders TO '\(out)'", "SELECT nextval('ticket') AS n", "INSTALL spatial",
                    "ATTACH '\(scratch.file("other.duckdb").path)' AS other", "DROP TABLE orders"] {
            let (ask, _) = asking(window, .statements([sql]))
            ask.ask("do it: \(sql.prefix(12))")
            await ask.waitUntilIdle()
            let turn = try #require(ask.turns.last)
            #expect(turn.state == .finished && turn.dataBlocks.isEmpty && turn.proposals.first?.state == .pending && turn.proposals.first?.sql == sql, "\(sql): \(turn)")
        }
        // Nothing of it happened.
        #expect(!FileManager.default.fileExists(atPath: out) && !FileManager.default.fileExists(atPath: scratch.file("other.duckdb").path))
        let session = try #require(window.selectedTab?.session)
        guard case .result(let check) = await session.run("SELECT (SELECT count(*) FROM customers), (SELECT count(*) FROM orders), nextval('ticket')", onProgress: nil).status else { Issue.record("no check"); return }
        #expect(Array(try await check.page(offset: 0, count: 1).row(0)) == ["200", "5000", "1"])
        // Credentials are never written into a statement here.
        let (ask, _) = asking(window, .statements(["CREATE SECRET s (TYPE s3, KEY_ID 'a', SECRET 'b')"]))
        ask.ask("make a secret")
        await ask.waitUntilIdle()
        #expect(ask.turns.last?.state == .failed && ask.turns.last?.proposals.isEmpty == true)
    }

    @Test func aRunCanBeCancelled() async throws {
        let scratch = try QAScratch()
        let window = try await shop(scratch)
        let (ask, _) = asking(window, DemoSQL.longRunning)
        ask.ask("count the pairs")
        for _ in 0..<300 where ask.progressText?.hasPrefix("Running") != true { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(ask.progressText?.hasPrefix("Running the query") == true)
        ask.cancel()
        await ask.waitUntilIdle()
        #expect(ask.turns[0].state == .cancelled && ask.turns[0].dataBlocks.isEmpty && !ask.isRunning)
    }
}
