// Asking: the conversation of a window against the scripted assistant, on the mock engine
// and on DuckDB itself. What the model may do (read, through the preview's gate) and may not
// (anything else is proposed), what a turn looks like, and that all of it comes back.
import Assistant
import DuckDBEngine
import DuckDBEngineMock
import Foundation
import Testing
@testable import Workbench

@MainActor
private func conversation(on model: DatabaseWindowModel, _ script: MockScript, memory: UInt64 = 16 << 30) -> (AskConversationModel, MockAssistant) {
    let library = MockModelLibrary(physicalMemory: memory, ready: ["slide-rule-12b"])
    let assistant = MockAssistant(library: library, fallback: script)
    let ask = model.ask
    ask.assistant = assistant
    ask.knowledge = InMemoryKnowledgeSource()
    ask.usesToolSession = true
    ask.model = { MockModelLibrary.catalogue[1] }
    return (ask, assistant)
}

private func query(_ sql: String) -> MockStep { .call(ToolName.runQuery, ["sql": sql]) }

@Suite @MainActor struct TheAnswerAsText {
    @Test func resultsStandWhereTheirMarkersAre() {
        let raw = "Total: {{result:r1|value}}\n\nBy country:\n\n{{result:r2}}\n\nSee {{doc:csv/options}}."
        #expect(AnswerText.pieces(of: raw) == [.prose("Total: "), .result(id: "r1", style: .value), .prose("By country:"), .result(id: "r2", style: .table), .prose("See {{doc:csv/options}}.")])
        #expect(AnswerText.citedDocuments(in: raw) == ["csv/options"])
        #expect(AnswerText.plain(raw, citations: ["csv/options"]).hasSuffix("See [1]."))
    }

    @Test func halfAMarkerIsNeverOnScreenWhileTheAnswerArrives() {
        #expect(AnswerText.pieces(of: "Here it is: {{resu", streaming: true) == [.prose("Here it is: ")])
        #expect(AnswerText.pieces(of: "Here it is: {", streaming: true) == [.prose("Here it is: ")])
        // What never ends is shown as it was written, once the answer is over.
        #expect(AnswerText.pieces(of: "a {{result:r1") == [.prose("a {{result:r1")])
        #expect(AnswerText.pieces(of: "{{result:}}x") == [.prose("x")])
    }

    /// A name in code inside words in bold is the name in code, and a source cited there is the source: both stood
    /// there as they were typed, with their marks.
    @Test func codeAndASourceInsideBoldAreWhatTheyAre() {
        #expect(AnswerText.blocks(of: "**The `orders` table** has **`o_custkey`** and **more {{doc:csv/options}}**.", citations: ["csv/options"]) == [
            .paragraph([.bold("The "), .code("orders"), .bold(" table"), .text(" has "), .code("o_custkey"), .text(" and "), .bold("more"), .citation(id: "csv/options", number: 1), .text(".")]),
        ])
        #expect(AnswerText.plainText("**the `orders` table**") == "the orders table")
        // A lone mark inside bold is a character, as it is outside.
        #expect(AnswerText.blocks(of: "**5` wide**") == [.paragraph([.bold("5` wide")])])
    }

    @Test func proseHasParagraphsListsCodeAndCitations() {
        let blocks = AnswerText.blocks(of: """
            # Reading it
            DuckDB reads a **CSV** file with `read_csv` {{doc:csv/options}}:

            ```sql
            FROM 'a.csv';
            ```
            - one
            - two `x`
            1. first
            2. second
            """, citations: ["csv/overview", "csv/options"])
        #expect(blocks == [
            .heading(level: 1, [.text("Reading it")]),
            .paragraph([.text("DuckDB reads a "), .bold("CSV"), .text(" file with "), .code("read_csv"), .citation(id: "csv/options", number: 2), .text(":")]),
            .code(language: "sql", text: "FROM 'a.csv';"),
            .list(ordered: false, items: [[.text("one")], [.text("two "), .code("x")]]),
            .list(ordered: true, items: [[.text("first")], [.text("second")]]),
        ])
        // A code block that has not ended yet (the answer is arriving) is a code block already.
        #expect(AnswerText.blocks(of: "```sql\nSELECT 1") == [.code(language: "sql", text: "SELECT 1")])
    }

    /// A fence that begins and ends on one line is that line's code: what follows it is prose again.
    @Test func aCodeBlockOnOneLineEndsOnThatLine() {
        #expect(AnswerText.blocks(of: "Run:\n```sql SELECT 1```\nThen read the result.") == [
            .paragraph([.text("Run:")]), .code(language: "sql", text: "SELECT 1"), .paragraph([.text("Then read the result.")]),
        ])
        #expect(AnswerText.blocks(of: "```SELECT 1```\nAfter.") == [.code(language: nil, text: "SELECT 1"), .paragraph([.text("After.")])])
        // And a table after it is still a table.
        #expect(AnswerText.blocks(of: "```SELECT 1```\n| a | b |\n|---|---|\n| 1 | 2 |").count == 2)
        #expect(TypedTables.find(in: ["```SELECT 1```", "| a | b |", "|---|---|", "| 1 | 2 |"]).map(\.lines) == [1..<4])
    }

    /// A fence inside a list item ends where it is written to end, whether it is indented with spaces or a tab.
    @Test func aCodeBlockIndentedWithATabEndsAtItsFence() {
        #expect(AnswerText.blocks(of: "- a\n\t```sql\n\tSELECT 1\n\t```\nAfter") == [
            .list(ordered: false, items: [[.text("a")]]), .code(language: "sql", text: "\tSELECT 1"), .paragraph([.text("After")]),
        ])
    }

    /// A heading is number signs and a space: a line that begins "#1" is a sentence and keeps its sign.
    @Test func aLineThatBeginsWithANumberSignAndNoSpaceIsNoHeading() {
        #expect(AnswerText.blocks(of: "#1 customer is ACME") == [.paragraph([.text("#1 customer is ACME")])])
        #expect(AnswerText.blocks(of: "#hashtag\n## Really") == [.paragraph([.text("#hashtag")]), .heading(level: 2, [.text("Really")])])
        #expect(AnswerText.blocks(of: "####### seven") == [.paragraph([.text("####### seven")])])
    }

    /// Inside a table that has its rule, two bars with nothing between them are an empty cell, not the end of it.
    @Test func anEmptyCellWrittenWithoutASpaceStaysInItsTable() {
        let found = TypedTables.find(in: ["| a | b | c |", "|---|---|---|", "| 1 || 3 |", "| 4 | 5 | 6 |"])
        #expect(found.count == 1 && found.first?.lines == 0..<4)
        #expect(found.first?.table.rows == [["1", "", "3"], ["4", "5", "6"]])
        // In prose it is still SQL.
        #expect(TypedTables.find(in: ["a || b | c", "d || e | f", "g || h | i"]).isEmpty)
    }

    /// An answer that stopped in the middle of a marker (cancelled, or the model failed) is kept as far as it
    /// came, without the half of the marker: that is no text of the answer's.
    @Test func anAnswerThatStoppedInAMarkerIsShownWithoutItsHalf() async throws {
        #expect(AnswerText.pieces(of: "The totals:\n{{result:r", streaming: false, isWhole: false) == [.prose("The totals:")])
        #expect(AnswerText.pieces(of: "The totals:\n{{result:r", streaming: false) == [.prose("The totals:\n{{result:r")])
        #expect(AnswerText.pieces(of: "Use {", streaming: false, isWhole: false) == [.prose("Use {")])
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let (ask, _) = conversation(on: window, MockScript([.say("The totals:\n\n{{result:r"), .fail(.outOfMemory)]))
        ask.ask("the totals")
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        #expect(turn.state == .failed)
        #expect(turn.blocks == [.prose("The totals:")], "\(turn.blocks)")
        await window.close()
    }

    @Test func credentialsAreMaskedInEverythingThatIsKept() {
        #expect(AskSQL.scrubbed("CREATE SECRET s (TYPE s3, KEY_ID 'AKIA123', SECRET 'abc''def')") == "CREATE SECRET s (TYPE s3, KEY_ID '•••', SECRET '•••')")
        #expect(AskSQL.scrubbed("password = 'hunter2' and name = 'x'") == "password = '•••' and name = 'x'")
        #expect(AskSQL.scrubbed("SELECT 'secret' AS word") == "SELECT 'secret' AS word")
        #expect(AskSQL.namesSecret("create or replace secret x (type http)") && !AskSQL.namesSecret("SELECT secret FROM t"))
    }

    @Test func credentialsAreMaskedUnderEveryNameAndInEveryWayOfWritingAText() {
        // The names DuckDB's settings and options have: a credential's word with something before it.
        #expect(AskSQL.scrubbed("SET s3_secret_access_key = 'wJalrXUtn'") == "SET s3_secret_access_key = '•••'")
        #expect(AskSQL.scrubbed("SET s3_secret_access_key TO 'wJalrXUtn'; SET s3_session_token='tok'") == "SET s3_secret_access_key TO '•••'; SET s3_session_token='•••'")
        #expect(AskSQL.scrubbed("SET http_proxy_password='pw'; SET motherduck_token = 'md1'") == "SET http_proxy_password='•••'; SET motherduck_token = '•••'")
        #expect(AskSQL.scrubbed("SET azure_storage_connection_string = 'AccountKey=abc'") == "SET azure_storage_connection_string = '•••'")
        // Texts written with dollars or with escapes.
        #expect(AskSQL.scrubbed("CREATE SECRET s (TYPE s3, SECRET $$abc'def$$, KEY_ID $k$AKIA$k$)") == "CREATE SECRET s (TYPE s3, SECRET '•••', KEY_ID '•••')")
        #expect(AskSQL.scrubbed("SET s3_secret_access_key = E'ab\\'cd'") == "SET s3_secret_access_key = '•••'")
        // A password inside a location or a connection string.
        #expect(AskSQL.scrubbed("ATTACH 'postgres://anna:hunter2@db.example.org/sales' AS pg") == "ATTACH 'postgres://anna:•••@db.example.org/sales' AS pg")
        #expect(AskSQL.scrubbed("ATTACH 'host=db.example.org user=anna password=hunter2 dbname=sales' AS pg (TYPE postgres)") == "ATTACH 'host=db.example.org user=anna password=••• dbname=sales' AS pg (TYPE postgres)")
        #expect(AskSQL.scrubbed("FROM 'https://example.org/data.csv?token=abc123&x=1'") == "FROM 'https://example.org/data.csv?token=•••&x=1'")
        // What is no credential stays as it is.
        #expect(AskSQL.scrubbed("SELECT * FROM t WHERE name = 'x' AND at > '12:30'") == "SELECT * FROM t WHERE name = 'x' AND at > '12:30'")
        #expect(AskSQL.scrubbed("FROM 'https://example.org/a.csv' -- see http://example.org:8080/@home") == "FROM 'https://example.org/a.csv' -- see http://example.org:8080/@home")
        // A statement that makes a secret is known as one however its words are kept apart.
        #expect(AskSQL.namesSecret("CREATE/**/SECRET x (TYPE http)") && AskSQL.namesSecret("create -- now\n secret x (type http)") && AskSQL.namesSecret("SET s3_secret_access_key = 'a'"))
    }

    @Test func aCredentialInAQuestionOrAStatementIsNotInWhatIsKeptOfTheConversation() async throws {
        let (_, window) = try await mockWindow()
        let (ask, _) = conversation(on: window, MockScript([.call(ToolName.runQuery, ["sql": "SET s3_secret_access_key = 'wJalrXUtnFEMI'"]), .say("Set.")]))
        ask.ask("please run SET s3_secret_access_key = 'wJalrXUtnFEMI' and ATTACH 'postgres://anna:hunter2@db.example.org/sales'")
        await ask.waitUntilIdle()
        let kept = String(decoding: try JSONEncoder().encode(ask.persisted), as: UTF8.self)
        #expect(!kept.contains("wJalrXUtnFEMI") && !kept.contains("hunter2"), "\(kept)")
    }
}

@Suite @MainActor struct TheToolSessionOnTheMockEngine {
    @Test func aQuestionBecomesATurnWithATraceProseAndResults() async throws {
        let (_, window) = try await mockWindow()
        let (ask, assistant) = conversation(on: window, DemoScripts.revenueByCountry)
        var changes: [AskConversationModel.Change] = []
        ask.onChange = { changes.append($0) }
        let id = try #require(ask.ask("  What is our revenue by country?  "))
        #expect(ask.isRunning && ask.progressText == "Thinking…" && ask.turns.count == 1)
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        #expect(turn.id == id && turn.question == "What is our revenue by country?" && turn.state == .finished && turn.model == "Slide Rule 12B")
        #expect(!ask.isRunning && ask.progressText == nil)
        // The trace: a thought, the tables, two descriptions, two queries.
        #expect(turn.steps.map(\.kind) == [.thought, .tables, .describe, .describe, .query, .query])
        #expect(turn.steps.allSatisfy { !$0.isRunning && !$0.isError })
        #expect(turn.traceSummary == "Looked at 2 tables · ran 2 queries")
        #expect(turn.steps[4].sql == "SELECT sum(order_total) AS revenue FROM orders" && turn.steps[4].outcome?.hasSuffix("rows") == true)
        // The answer: prose, a single value, prose, a table, prose.
        let kinds = turn.blocks.map { block -> String in
            switch block {
            case .prose: return "prose"
            case .data(let data): return data.style.rawValue
            case .proposal: return "proposal"
            }
        }
        #expect(kinds == ["prose", "value", "prose", "table", "prose"])
        let table = try #require(turn.dataBlocks.last)
        #expect(table.sql.hasPrefix("SELECT country") && table.rowCount > 0 && !table.columnNames.isEmpty)
        #expect(ask.slot(for: table.id) != nil)
        #expect(turn.dataBlocks.first?.valueText != nil)
        // What the model was given: the brief, the tools' context, no history yet.
        let request = try #require(assistant.requests.first)
        #expect(request.brief.contains("## Your job") && request.context.contains("Database \"memory\"") && request.history.isEmpty)
        #expect(changes.contains(.turns) && changes.contains(.turn(id)) && changes.contains(.progress))
    }

    @Test func aFollowUpCarriesWhatWasAskedAndFound() async throws {
        let (_, window) = try await mockWindow()
        let (ask, assistant) = conversation(on: window, DemoScripts.revenueByCountry)
        ask.ask("Revenue by country?")
        await ask.waitUntilIdle()
        ask.ask("Break that down by quarter")
        await ask.waitUntilIdle()
        let history = try #require(assistant.requests.last?.history)
        #expect(history.count == 1 && history[0].question == "Revenue by country?")
        #expect(history[0].answer.contains("{{result:r2}}") && history[0].findings.count == 2 && history[0].findings[1].contains("→ r2:"))
        // Result names go on counting: a conversation never has two results of one name.
        #expect(ask.turns[1].dataBlocks.map(\.id) == ["r3", "r4"])
    }

    @Test func aStatementThatFailsIsRepairedAndTheTraceSaysSo() async throws {
        let (_, window) = try await mockWindow()
        // (The mock engine fails a statement that names "nope".)
        let script = MockScript([query("SELECT sum(nope) FROM orders"), .repair(thought: "No such column.", sql: "SELECT sum(order_total) FROM orders"), .say("Here: {{result:$last}}")])
        let (ask, _) = conversation(on: window, script)
        ask.ask("total?")
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        let queries = turn.steps.filter { $0.kind == .query }
        #expect(queries.count == 2 && queries[0].isError && queries[0].outcome?.contains("does not exist") == true && !queries[0].isRepair)
        #expect(queries[1].isRepair && !queries[1].isError)
        #expect(turn.traceSummary == "Ran 1 query" && turn.failedAttemptsNote == "1 attempt that failed is not shown")
        #expect(turn.dataBlocks.count == 1 && turn.state == .finished)
    }

    @Test func theModelCannotWriteItCanOnlyProposeAndThePersonRuns() async throws {
        let (_, window) = try await mockWindow()
        let script = MockScript([query("DELETE FROM customers WHERE NOT is_active"),
                                 .call(ToolName.proposeStatement, ["sql": "CREATE TABLE archive AS FROM customers", "reason": "Copies the customers."]),
                                 .say("I cannot change data; review the statement below.")])
        let (ask, _) = conversation(on: window, script)
        ask.ask("archive the customers")
        await ask.waitUntilIdle()
        await window.waitForCatalog()
        let turn = try #require(ask.turns.first)
        // The write through run_query was refused, with words for the model; nothing ran.
        #expect(turn.steps[0].isError && turn.steps[0].outcome?.contains("Run This") == true)
        #expect(!window.hasTables || !window.catalog.databases[0].schemas.contains { $0.tables.contains { $0.name == "archive" } })
        // DuckDB refused the DELETE, and it waits with a Run button too; then the model's own proposal.
        #expect(turn.proposals.count == 2 && turn.proposals[0].sql == "DELETE FROM customers WHERE NOT is_active" && turn.proposals[0].state == .pending)
        let proposal = try #require(turn.proposals.last)
        #expect(proposal.state == .pending && proposal.sql == "CREATE TABLE archive AS FROM customers" && proposal.reason == "Copies the customers.")
        // "Run this": the person's click runs it, and the sidebar hears of the new table.
        await ask.runProposal(proposal.id)
        await window.waitForCatalog()
        #expect(ask.turns[0].proposals.last?.state == .done && ask.turns[0].proposals.last?.message == "Done")
        #expect(window.catalog.databases[0].schemas.contains { $0.tables.contains { $0.name == "archive" } })
        // Done is done: a second click does nothing.
        await ask.runProposal(proposal.id)
        #expect(ask.turns[0].proposals.last?.state == .done)
    }

    @Test func runThisRunsTheStatementItStandsUnderAlsoWhenAnEarlierTurnProposedOne() async throws {
        let (_, window) = try await mockWindow()
        let (ask, _) = conversation(on: window, MockScript([.call(ToolName.proposeStatement, ["sql": "CREATE TABLE first_wish AS FROM customers", "reason": "One."]), .say("See below.")]))
        ask.ask("copy the customers")
        await ask.waitUntilIdle()
        (ask.assistant as? MockAssistant)?.setFallback(MockScript([.call(ToolName.proposeStatement, ["sql": "CREATE TABLE second_wish AS FROM customers", "reason": "Two."]), .say("See below.")]))
        ask.ask("and once more")
        await ask.waitUntilIdle()
        let first = try #require(ask.turns[0].proposals.first), second = try #require(ask.turns[1].proposals.first)
        #expect(first.sql == "CREATE TABLE first_wish AS FROM customers" && second.sql == "CREATE TABLE second_wish AS FROM customers")
        #expect(first.id != second.id)
        // The button under the second turn runs the second statement, and the first one goes on waiting.
        await ask.runProposal(second.id)
        await window.waitForCatalog()
        let tables = window.catalog.databases[0].schemas.flatMap(\.tables).map(\.name)
        #expect(tables.contains("second_wish") && !tables.contains("first_wish"), "\(tables)")
        #expect(ask.turns[0].proposals.first?.state == .pending && ask.turns[1].proposals.first?.state == .done)
        // Not now takes away the one it stands under.
        ask.dismissProposal(first.id)
        #expect(ask.turns[0].proposals.first?.state == .dismissed && ask.turns[1].proposals.first?.state == .done)
        // A conversation that was kept while two turns could hold a proposal of one name comes back with two names.
        var kept = ask.persisted
        for index in kept.turns.indices {
            kept.turns[index].blocks = kept.turns[index].blocks.map { if case .proposal(var proposal) = $0 { proposal.id = "c1"; return .proposal(proposal) } else { return $0 } }
        }
        ask.restore(kept)
        #expect(ask.turns[0].proposals.first?.id == "c1" && ask.turns[1].proposals.first?.id != "c1")
    }

    @Test func aRunIsCancelledAndWhatHadArrivedStays() async throws {
        let (_, window) = try await mockWindow()
        let (ask, _) = conversation(on: window, DemoScripts.neverEnds)
        ask.ask("every customer")
        for _ in 0..<200 where ask.turns[0].steps.count < 3 { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(ask.isRunning && ask.ask("another") == nil)
        ask.cancel()
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        #expect(turn.state == .cancelled && turn.steps.count == 3 && turn.steps.allSatisfy { !$0.isRunning })
        #expect(!ask.isRunning && ask.turns.count == 1)
        // And the next question is asked as usual.
        #expect(ask.ask("again") != nil)
        ask.cancel()
        await ask.waitUntilIdle()
    }

    @Test func failuresAreSaidInTheTurn() async throws {
        let (_, window) = try await mockWindow()
        let (ask, _) = conversation(on: window, DemoScripts.failsOutOfMemory)
        ask.ask("anything")
        await ask.waitUntilIdle()
        #expect(ask.turns[0].state == .failed && ask.turns[0].failureKind == "outOfMemory" && ask.turns[0].failure?.contains("memory") == true)
        // No model chosen: the turn says so at once, and nothing is asked of anybody.
        ask.model = { nil }
        ask.ask("and now?")
        #expect(ask.turns[1].state == .failed && ask.turns[1].failureKind == "noModel" && !ask.isRunning)
    }

    @Test func aQuestionCanBeAnsweredFromTheDocumentationAlone() async throws {
        let (_, window) = try await mockWindow()
        let (ask, _) = conversation(on: window, DemoScripts.howToReadCSV)
        ask.ask("How do I read a CSV file with semicolons?")
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        #expect(turn.steps.map(\.kind) == [.search, .read] && turn.steps[1].title == "Looked up: Reading CSV Files › Options" && turn.steps[1].docID == "csv/options")
        #expect(turn.dataBlocks.isEmpty && turn.state == .finished)
        #expect(turn.citations == [AskCitation(id: "csv/overview", heading: "Reading CSV Files"), AskCitation(id: "csv/options", heading: "Reading CSV Files › Options")])
        #expect(turn.traceSummary == "Read 1 passage of the documentation")
    }

    @Test func aResultTheModelForgotToPlaceIsShownAtTheEnd() async throws {
        let (_, window) = try await mockWindow()
        let (ask, _) = conversation(on: window, MockScript([query("SELECT country FROM customers"), .say("These are the countries.")]))
        ask.ask("countries?")
        await ask.waitUntilIdle()
        #expect(ask.turns[0].dataBlocks.map(\.id) == ["r1"] && ask.turns[0].answer.hasSuffix("{{result:r1}}"))
    }

    @Test func editingAQuestionAsksAgainFromThere() async throws {
        let (_, window) = try await mockWindow()
        let (ask, assistant) = conversation(on: window, DemoScripts.revenueByCountry)
        ask.ask("first")
        await ask.waitUntilIdle()
        ask.ask("second")
        await ask.waitUntilIdle()
        ask.ask("third")
        await ask.waitUntilIdle()
        let second = ask.turns[1]
        let gone = ask.turns[1...].flatMap(\.dataBlocks).map(\.id)
        ask.reask(second.id, "second, differently")
        await ask.waitUntilIdle()
        #expect(ask.turns.map(\.question) == ["first", "second, differently"])
        #expect(gone.allSatisfy { ask.slot(for: $0) == nil })
        #expect(assistant.requests.last?.history.map(\.question) == ["first"])
    }

    @Test func openInSQLEditorPutsAnAnswersStatementIntoAQueryTab() async throws {
        let (_, window) = try await mockWindow()
        let (ask, _) = conversation(on: window, DemoScripts.revenueByCountry)
        ask.ask("revenue")
        await ask.waitUntilIdle()
        let block = try #require(ask.turns[0].dataBlocks.last)
        let tab = window.openInEditor(block.sql, title: "Revenue by country")
        #expect(window.selectedTab === tab && tab.text == block.sql && tab.title == "Revenue by country" && window.tabs.count == 2)
    }

    @Test func theConversationWithItsResultsComesBackAfterARelaunch() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TabStore(directory: directory)
        let engine = MockEngine()
        engine.latency = 0
        let persistence = InMemoryResultPersistence()
        var window = DatabaseWindowModel(engine: engine, location: .memory, store: store, key: "ask-test")
        window.makeResultPersistence = { _ in persistence }
        try await window.open()
        var (ask, _) = conversation(on: window, DemoScripts.revenueByCountry)
        // (The mock engine's canned results ignore a LIMIT: the cap is put above them.)
        ask.basePolicy = PreviewPolicy(rowLimit: 100_000_000)
        ask.addSubject(URL(fileURLWithPath: NSTemporaryDirectory()))
        ask.ask("Revenue by country?")
        await ask.waitUntilIdle()
        ask.setTraceExpanded(true, for: ask.turns[0].id)
        let before = ask.turns
        // Every result an answer shows is in the store, under the conversation's name.
        #expect(before[0].dataBlocks.count == 2 && before[0].dataBlocks.allSatisfy { $0.keptID != nil })
        #expect(persistence.records.count == 2 && persistence.records.values.allSatisfy { $0.clientInfo?.tabID == ask.id })
        // A turn that is running when the app goes down.
        (ask, _) = conversation(on: window, DemoScripts.neverEnds)
        ask.ask("every customer")
        for _ in 0..<200 where ask.turns[1].steps.count < 3 { try await Task.sleep(nanoseconds: 10_000_000) }
        ask.draft = "and by month, with SECRET 'abc'"
        window.saveNow()
        let conversationID = ask.id
        // (The app is killed: nothing is closed in order. The store keeps what it had.)
        ask.cancel()
        await ask.waitUntilIdle()

        window = DatabaseWindowModel(engine: engine, location: .memory, store: store, key: "ask-test")
        window.makeResultPersistence = { _ in persistence }
        let restored = window.ask
        #expect(restored.id == conversationID && restored.turns.count == 2 && restored.draft == "and by month, with SECRET '•••'")
        #expect(restored.turns[0] == before[0] && restored.turns[0].isTraceExpanded)
        #expect(restored.turns[1].state == .interrupted && restored.turns[1].steps.allSatisfy { !$0.isRunning })
        #expect(restored.subjects.count == 1)
        // Before the database is open the rows are not there yet; then they are, and nothing of the conversation's was thrown away.
        #expect(restored.slot(for: "r1") == nil)
        try await window.open()
        #expect(restored.slot(for: "r1") != nil && restored.slot(for: "r2")?.base.rowCount == before[0].dataBlocks[1].rowCount)
        #expect(persistence.records.count == 2)
        // The next result's name does not collide with the old ones.
        restored.assistant = MockAssistant(library: MockModelLibrary(ready: ["slide-rule-12b"]), fallback: MockScript([query("SELECT 1"), .say("{{result:$last}}")]))
        restored.model = { MockModelLibrary.catalogue[1] }
        restored.usesToolSession = true
        restored.ask("one more")
        await restored.waitUntilIdle()
        #expect(restored.turns[2].dataBlocks.count == 1 && restored.turns[2].dataBlocks.allSatisfy { !["r1", "r2"].contains($0.id) })
        // "New Conversation" removes the kept rows with the turns.
        restored.clear()
        #expect(restored.turns.isEmpty && persistence.records.isEmpty && restored.subjects.count == 1)
    }

    @Test func rowsThatAreNoLongerKeptCanBeRunAgain() async throws {
        let (_, window) = try await mockWindow()
        let (ask, _) = conversation(on: window, DemoScripts.revenueByCountry)
        ask.keepsResults = false
        ask.ask("revenue")
        await ask.waitUntilIdle()
        let saved = ask.persisted
        #expect(saved.turns[0].dataBlocks.allSatisfy { $0.keptID == nil })
        // The single value is in the turn itself: it is still there without its rows.
        #expect(saved.turns[0].dataBlocks[0].valueText != nil)
        await window.suspendForRelocation()
        #expect(ask.slot(for: "r2") == nil)
        try await window.resume()
        #expect(ask.slot(for: "r2") == nil)
        await ask.rerun("r2")
        #expect(ask.slot(for: "r2") != nil)
    }
}

@Suite @MainActor struct TheSurfaceOfAWindow {
    @Test func aNewWindowAsksWhenAModelIsReadyAndIsTheEditorWhenNoneIs() {
        #expect(WorkSurface.initial(saved: nil, modelReady: true) == .ask)
        #expect(WorkSurface.initial(saved: nil, modelReady: false) == .sql)
        // A window comes back as it was left, whatever has become of the model.
        #expect(WorkSurface.initial(saved: "sql", modelReady: true) == .sql)
        #expect(WorkSurface.initial(saved: "ask", modelReady: false) == .ask)
        #expect(WorkSurface.initial(saved: "ask", modelReady: true, assistantAvailable: false) == .sql)
    }
}

@Suite @MainActor struct ChoosingAModel {
    private func defaults() -> UserDefaults { MemoryDefaults() }

    @Test func theFirstRunOffersTheModelForThisMacWithItsSizeAndLicence() async throws {
        let library = MockModelLibrary(physicalMemory: 16 << 30)
        let setup = ModelSetupModel(library: library, settings: AskSettings(store: defaults()))
        #expect(setup.offer == nil && setup.activeModel == nil)          // nothing is said before the list is read
        await setup.reload()
        let offer = try #require(setup.offer)
        #expect(offer.entry.id == "slide-rule-12b" && offer.isRecommended && offer.fits)
        // The sizes on one line, which is short enough to be read whole; the licence on the next, never cut off behind them.
        #expect(offer.facts == "7.4 GB download · needs 10.5 GB of memory" && offer.terms == "Licence: Apache 2.0.")
        #expect(setup.rows.map(\.fits) == [true, true, false] && setup.rows[2].status == "Needs more memory than this Mac has")
        #expect(setup.memoryLine == "This Mac has 16 GB of memory.")
        setup.dismissOffer()
        #expect(setup.offer == nil)
    }

    @Test func aModelThatBecomesReadyIsChosenAndTheChoiceIsRemembered() async throws {
        let library = MockModelLibrary(physicalMemory: 16 << 30)
        let store = defaults()
        let setup = ModelSetupModel(library: library, settings: AskSettings(store: store))
        setup.start()
        var changes = 0
        setup.onChange = { changes += 1 }
        for _ in 0..<200 where !setup.isLoaded { try await Task.sleep(nanoseconds: 5_000_000) }
        setup.download("slide-rule-12b")
        for _ in 0..<400 where setup.activeModel == nil { try await Task.sleep(nanoseconds: 5_000_000) }
        #expect(setup.activeModel?.id == "slide-rule-12b" && setup.offer == nil && changes >= 3)
        #expect(setup.rows[1].status == "In use" && AskSettings(store: store).chosenModel == "slide-rule-12b")
        // A second ready model does not take the choice away; choosing it does.
        library.set(.ready, for: "abacus-4b")
        for _ in 0..<200 where setup.rows[0].state != .ready { try await Task.sleep(nanoseconds: 5_000_000) }
        #expect(setup.activeModel?.id == "slide-rule-12b" && setup.rows[0].status == "Ready")
        setup.choose("abacus-4b")
        #expect(setup.activeModel?.id == "abacus-4b")
        setup.choose("difference-engine-32b")                              // not downloaded, and too large: not chosen
        #expect(setup.activeModel?.id == "abacus-4b")
        // A model that cannot be removed says why, and is still there; the next thing that works takes the words away.
        library.cannotDelete["abacus-4b"] = .other("Another copy of DuckDB is downloading this model.")
        await setup.delete("abacus-4b")
        #expect(setup.problem == "Another copy of DuckDB is downloading this model." && setup.activeModel?.id == "abacus-4b" && setup.rows[0].state == .ready)
        library.cannotDelete = [:]
        // The chosen model is deleted: the other ready one answers from now on.
        await setup.delete("abacus-4b")
        #expect(setup.problem == nil)
        for _ in 0..<200 where setup.activeModel?.id != "slide-rule-12b" { try await Task.sleep(nanoseconds: 5_000_000) }
        #expect(setup.activeModel?.id == "slide-rule-12b")
        // After a relaunch the choice is the same.
        let again = ModelSetupModel(library: library, settings: AskSettings(store: store))
        await again.reload()
        #expect(again.activeModel?.id == "slide-rule-12b")
    }

    @Test func aDownloadShowsItsProgressAndItsFailure() async throws {
        let library = MockModelLibrary(physicalMemory: 16 << 30)
        let setup = ModelSetupModel(library: library, settings: AskSettings(store: defaults()))
        await setup.reload()
        setup.start()
        library.set(.downloading(received: 3_100_000_000, total: 7_400_000_000, isPaused: false), for: "slide-rule-12b")
        for _ in 0..<200 where setup.downloading == nil { try await Task.sleep(nanoseconds: 5_000_000) }
        #expect(setup.downloading?.status == "3.1 GB of 7.4 GB · estimating the time left…" && setup.downloading?.state.fraction.map { abs($0 - 0.4189) < 0.001 } == true)
        library.set(.failed(.network("The network connection was lost."), received: 3_100_000_000), for: "slide-rule-12b")
        for _ in 0..<200 where setup.downloading != nil { try await Task.sleep(nanoseconds: 5_000_000) }
        #expect(setup.rows[1].status == "The download stopped: The network connection was lost. 3.1 GB are kept.")
    }
}
