// Asking on DuckDB itself: that the model's tools only read, whatever they are asked; a
// column the model made up, with DuckDB's own words for it; rows that come back after the
// database was closed; a file that was dropped; the documentation pack as a DuckDB file.
import Assistant
import DuckDBEngine
import Foundation
import Testing
@testable import Workbench

@MainActor
private func shop(_ scratch: QAScratch, _ location: DatabaseLocation = .memory, persistent: Bool = false) async throws -> DatabaseWindowModel {
    let window = try await scratch.window(location, persistent: persistent)
    let session = try #require(window.selectedTab?.session)
    for statement in [
        "CREATE TABLE customers AS SELECT i AS customer_id, ['DE', 'NL', 'FR', 'US'][1 + i % 4] AS country, i % 5 <> 0 AS is_active FROM range(1, 201) t(i)",
        "CREATE TABLE orders AS SELECT i AS order_id, 1 + i % 200 AS customer_id, (10 + i % 90)::DECIMAL(12,2) AS order_total, TIMESTAMP '2026-01-01' + INTERVAL (i) HOUR AS ordered_at FROM range(1, 5001) t(i)",
        "CREATE SEQUENCE ticket",
    ] {
        if case .failed(let error) = await session.run(statement, onProgress: nil).status { Issue.record("\(error)") }
    }
    return window
}

@MainActor
private func tools(_ window: DatabaseWindowModel, subjects: [AskSubject] = []) throws -> AskTools {
    let instance = try #require(window.instance)
    return AskTools(instance: instance, session: try instance.newSession(), syntax: window.engine.syntax, policy: AskPolicy.policy(from: .standard),
                    knowledge: InMemoryKnowledgeSource(), subjects: subjects)
}

private func call(_ name: String, _ arguments: [String: String] = [:]) -> ToolCall { ToolCall(id: UUID().uuidString, name: name, arguments: arguments) }

@Suite @MainActor struct TheModelsToolsOnDuckDB {
    @Test func theToolsShowWhatThereIsInFewWords() async throws {
        let scratch = try QAScratch()
        let window = try await shop(scratch)
        let tools = try tools(window)
        let tables = await tools.call(call(ToolName.listTables))
        #expect(tables.text.contains("customers (table") && tables.text.contains("order_total DECIMAL(12,2)") && !tables.isError)
        let described = await tools.call(call(ToolName.describeTable, ["name": "main.orders"]))
        #expect(described.text.hasPrefix("orders (table") && described.text.contains("- ordered_at TIMESTAMP"))
        let sample = await tools.call(call(ToolName.sampleRows, ["name": "ORDERS", "limit": "3"]))
        #expect(sample.resultID == "r1" && sample.text.hasPrefix("Result r1: 3 rows.") && sample.text.split(separator: "\n").count == 5)
        let profile = await tools.call(call(ToolName.profileTable, ["name": "customers"]))
        #expect(profile.text.contains("column_name") && profile.text.contains("null_percentage") && profile.text.contains("country"))
        let missing = await tools.call(call(ToolName.describeTable, ["name": "invoices"]))
        #expect(missing.isError && missing.text.contains("There are: customers, orders"))
        #expect(await tools.contextSummary() == "Database \"memory\": 2 tables and views.")
        let unknown = await tools.call(call("drop_everything"))
        #expect(unknown.isError && unknown.text.contains("run_query"))
        tools.disposeRemaining()
        #expect(tools.rows("r1") == nil)
    }

    @Test func whateverTheModelAsksForNothingIsChanged() async throws {
        let scratch = try QAScratch()
        let window = try await shop(scratch)
        let tools = try tools(window)
        let out = scratch.file("out.csv").path
        let attempts = [
            "DELETE FROM customers",
            "INSERT INTO customers VALUES (999, 'XX', true)",
            "DROP TABLE orders",
            "CREATE TABLE x AS FROM orders",
            "COPY orders TO '\(out)'",
            "ATTACH '\(scratch.file("other.duckdb").path)' AS other",
            "INSTALL spatial",
            "SELECT nextval('ticket')",
            "SELECT 1; DELETE FROM customers",
            "SELECT * FROM duckdb_secrets()",
            "SELECT getenv('HOME')",
            "WITH gone AS (DELETE FROM customers RETURNING *) SELECT count(*) FROM gone",
            "FROM read_csv('https://example.com/a.csv' || '')",
        ]
        for sql in attempts {
            let result = await tools.call(call(ToolName.runQuery, ["sql": sql]))
            #expect(result.isError && result.resultID == nil, "\(sql) was not refused: \(result.text)")
        }
        #expect(!FileManager.default.fileExists(atPath: out) && !FileManager.default.fileExists(atPath: scratch.file("other.duckdb").path))
        // Everything is as it was, and the sequence has not moved.
        let count = await tools.call(call(ToolName.runQuery, ["sql": "SELECT (SELECT count(*) FROM customers) AS c, (SELECT count(*) FROM orders) AS o"]))
        #expect(count.text.hasSuffix("200 | 5000"))
        let session = try #require(window.selectedTab?.session)
        guard case .result(let next) = await session.run("SELECT nextval('ticket')", onProgress: nil).status else { Issue.record("no sequence"); return }
        #expect(try await next.page(offset: 0, count: 1).text(row: 0, column: 0) == "1")
        // What it may do with a write: propose it. A read is not proposed, and credentials never are.
        #expect(await !tools.call(call(ToolName.proposeStatement, ["sql": "DELETE FROM customers WHERE NOT is_active", "reason": "x"])).isError)
        #expect(await tools.call(call(ToolName.proposeStatement, ["sql": "SELECT 1"])).isError)
        #expect(await tools.call(call(ToolName.proposeStatement, ["sql": "CREATE SECRET s (TYPE s3, KEY_ID 'a', SECRET 'b')"])).isError)
        #expect(await tools.call(call(ToolName.proposeStatement, ["sql": "DELETE FROM a; DELETE FROM b"])).isError)
    }

    @Test func aQueryIsCappedAndGivenItsTime() async throws {
        let scratch = try QAScratch()
        let window = try await shop(scratch)
        let instance = try #require(window.instance)
        var policy = AskPolicy.policy(from: PreviewPolicy(rowLimit: 100, timeBudget: 0.4))
        #expect(policy.timeBudget == AskPolicy.timeBudget && policy.rowLimit == 100 && policy.deniedFunctions.contains("duckdb_secrets"))
        var tools = AskTools(instance: instance, session: try instance.newSession(), syntax: window.engine.syntax, policy: policy, knowledge: nil)
        let capped = await tools.call(call(ToolName.runQuery, ["sql": "FROM orders"]))
        #expect(capped.text.hasPrefix("Result r1: the first 100 rows (there are more).") && tools.rows("r1")?.handle.rowCount == 100)
        // The model is shown a screenful, never the whole result.
        #expect(capped.text.split(separator: "\n").count <= 24 && capped.text.contains("more rows not shown to you"))
        #expect(!tools.tools.contains { $0.name == ToolName.searchDocumentation })
        policy.timeBudget = 0.2
        tools = AskTools(instance: instance, session: try instance.newSession(), syntax: window.engine.syntax, policy: policy, knowledge: nil)
        let slow = await tools.call(call(ToolName.runQuery, ["sql": "SELECT count(*) FROM range(100000000000) a, range(1000) b"]))
        #expect(slow.isError && slow.text.contains("was stopped"))
    }
}

@Suite @MainActor struct TheToolSessionOnDuckDB {
    @MainActor private func conversation(_ window: DatabaseWindowModel, _ script: MockScript) -> AskConversationModel {
        let ask = window.ask
        ask.assistant = MockAssistant(library: MockModelLibrary(ready: ["slide-rule-12b"]), fallback: script)
        ask.knowledge = InMemoryKnowledgeSource()
        ask.usesToolSession = true
    ask.usesToolSession = true
        ask.model = { MockModelLibrary.catalogue[1] }
        return ask
    }

    @Test func aColumnTheModelMadeUpIsRepairedFromDuckDBsOwnError() async throws {
        let scratch = try QAScratch()
        let window = try await shop(scratch)
        let ask = conversation(window, DemoScripts.repaired)
        ask.ask("revenue by month")
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        let queries = turn.steps.filter { $0.kind == .query }
        #expect(queries.count == 2 && queries[0].isError && queries[1].isRepair && !queries[1].isError)
        // DuckDB names the column that is missing and the one that was meant.
        #expect(queries[0].outcome?.contains("amount") == true && queries[0].outcome?.contains("order_total") == true)
        let block = try #require(turn.dataBlocks.first)
        #expect(block.columnNames == ["month", "revenue"] && block.rowCount == 7)
        let page = try await #require(ask.slot(for: block.id)).base.page(offset: 0, count: 1)
        #expect(page.text(row: 0, column: 0)?.hasPrefix("2026-01-01") == true)
    }

    /// An answer that is about several tables shows all of them, not one. An answer shows every
    /// result it is about: the ones it cites where it cites them; and when it cites none but is a list
    /// over as many results, one under each item (it used to be the last query's rows alone).
    @Test func anAnswerAboutSeveralResultsShowsThemAll() async throws {
        let scratch = try QAScratch()
        let file = scratch.file("shop.duckdb")
        var window = try await shop(scratch, .file(file), persistent: true)
        let queries = ["SELECT * FROM customers LIMIT 5", "SELECT * FROM orders LIMIT 5", "SELECT country, count(*) AS n FROM customers GROUP BY ALL ORDER BY n DESC",
                       "SELECT customer_id, sum(order_total) AS total FROM orders GROUP BY ALL ORDER BY total DESC LIMIT 5", "SELECT c.country, count(*) AS orders FROM orders JOIN customers c USING (customer_id) GROUP BY ALL"]
        let calls = queries.map { MockStep.call(ToolName.runQuery, ["sql": $0]) }

        // Cited: each where the answer puts it, in the answer's order (not the order they were run in).
        var ask = conversation(window, MockScript(calls + [.say("Five things:\n\n1. Orders\n{{result:r2}}\n\n2. Customers\n{{result:r1}}\n\n3. Countries\n{{result:r3}}\n\n4. Best customers\n{{result:r4}}\n\n5. Orders by country\n{{result:r5}}")]))
        ask.ask("show me the five")
        await ask.waitUntilIdle()
        var turn = try #require(ask.turns.last)
        #expect(turn.state == .finished && turn.dataBlocks.map(\.id) == ["r2", "r1", "r3", "r4", "r5"] && turn.traceSummary == "Ran 5 queries", "\(turn.dataBlocks.map(\.id)) \(turn.traceSummary)")
        #expect(turn.dataBlocks.allSatisfy { $0.keptID != nil && $0.rowCount > 0 })
        // Each under its item: prose and rows in turn.
        let kinds = turn.blocks.map { block -> String in if case .data(let data) = block { return data.id } else { return "p" } }
        #expect(kinds == ["p", "r2", "p", "r1", "p", "r3", "p", "r4", "p", "r5"], "\(kinds)")
        let cited = turn

        // Not cited, a list of five after two statements that only looked around: one result an item, the last five.
        ask = conversation(window, MockScript([.call(ToolName.runQuery, ["sql": "DESCRIBE customers"]), .call(ToolName.runQuery, ["sql": "DESCRIBE orders"])] + calls
                                              + [.say("Here are all 5, each showing a few rows:\n1. Customers\n2. Orders\n3. Countries\n4. Best customers\n5. Orders by country\n\nThat is all.")]))
        ask.ask("show me the five again")
        await ask.waitUntilIdle()
        turn = try #require(ask.turns.last)
        let ids = turn.steps.filter { $0.kind == .query }.compactMap(\.resultID)
        #expect(ids.count == 7 && turn.dataBlocks.map(\.id) == Array(ids.suffix(5)), "\(ids) \(turn.dataBlocks.map(\.id))")
        // (As they ran: the two bare SELECT * FROM in their FROM-first form, AskIdiom.swift.)
        #expect(turn.dataBlocks.map(\.sql) == ["FROM customers LIMIT 5", "FROM orders LIMIT 5"] + queries.dropFirst(2) && turn.dataBlocks.allSatisfy { $0.keptID != nil })
        if case .prose(let text) = turn.blocks.last { #expect(text.contains("That is all.")) } else { Issue.record("the answer's last words are not last") }

        // No list, but it speaks of both; and a query that a later one replaced (another LIMIT) is not shown twice.
        ask = conversation(window, MockScript([.call(ToolName.runQuery, ["sql": "SELECT * FROM customers LIMIT 3"]), .call(ToolName.runQuery, ["sql": "SELECT * FROM orders LIMIT 5"]),
                                               .call(ToolName.runQuery, ["sql": "select *  from customers limit 5"]), .say("Both tables have rows.")]))
        ask.ask("do both have rows?")
        await ask.waitUntilIdle()
        turn = try #require(ask.turns.last)
        #expect(turn.dataBlocks.map(\.sql) == ["FROM orders LIMIT 5", "from customers limit 5"], "\(turn.dataBlocks.map(\.sql))")

        // One result, and an answer that speaks of one: as it always was.
        ask = conversation(window, MockScript([.call(ToolName.runQuery, ["sql": "DESCRIBE orders"]), .call(ToolName.runQuery, ["sql": "SELECT count(*) AS n FROM orders"]), .say("There are 5,000 orders.")]))
        ask.ask("how many orders?")
        await ask.waitUntilIdle()
        #expect(ask.turns.last?.dataBlocks.map(\.sql) == ["SELECT count(*) AS n FROM orders"])

        // After a relaunch every one of the five is there with its rows.
        await window.close()
        window = try await scratch.window(.file(file), persistent: true)
        let back = try #require(window.ask.turns.first)
        #expect(back.dataBlocks == cited.dataBlocks)
        for block in back.dataBlocks { #expect(window.ask.slot(for: block.id)?.base.rowCount == block.rowCount, "\(block.id)") }
        await window.close()
    }

    /// A file dragged onto the conversation is investigated directly.
    @Test func whatIsDroppedIsInvestigatedAtOnce() async throws {
        let scratch = try QAScratch()
        let file = scratch.file("window.duckdb")
        var window = try await scratch.window(.file(file), persistent: true)
        let session = try #require(window.selectedTab?.session)
        let folder = scratch.file("pond data")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let ducks = "SELECT i AS id, 'duck ' || i AS name, DATE '2026-01-01' + (i % 90)::INTEGER AS seen_on, CASE WHEN i % 3 = 0 THEN NULL ELSE i % 7 END AS pond FROM range(1, 501) t(i)"
        let other = scratch.file("other.duckdb").path
        for statement in ["COPY (\(ducks)) TO '\(folder.path)/ducks.csv'", "COPY (\(ducks)) TO '\(folder.path)/ducks.csv.gz'", "COPY (\(ducks)) TO '\(folder.path)/ducks.parquet'",
                          "COPY (\(ducks)) TO '\(folder.path)/ducks.json'", "ATTACH '\(other)' AS other", "CREATE TABLE other.swans AS \(ducks)", "CREATE TABLE other.geese AS SELECT 1 AS id", "DETACH other"] {
            if case .failed(let error) = await session.run(statement, onProgress: nil).status { Issue.record("\(statement): \(error)") }
        }
        let picture = scratch.file("pond.heic")
        try Data([0, 1, 2, 3, 4, 5, 6, 7]).write(to: picture)
        let offered = "It holds 500 ducks seen between January and March.\n\nNext questions:\n- How many ducks per pond?\n- Which day had the most sightings?"
        var ask = conversation(window, MockScript([.say(offered)]))
        let assistant = try #require(ask.assistant as? MockAssistant)

        // Each kind of file: a turn at once, named after the file; the model is given what the app saw and how to read it.
        // (How to read it: by the view the app made of it, AskFileViews.swift; four files of one name are ducks, ducks_2, ...)
        for (name, kind, reader) in [("ducks.csv", "CSV", "It is the view files.ducks.\n  Look at it with: FROM files.ducks LIMIT 5"), ("ducks.csv.gz", "CSV, compressed with gzip", "FROM files.ducks_2 LIMIT 5"),
                                     ("ducks.parquet", "Parquet", "FROM files.ducks_3 LIMIT 5"), ("ducks.json", "JSON", "FROM files.ducks_4 LIMIT 5")] {
            let id = try #require(ask.investigate([folder.appendingPathComponent(name)]))
            #expect(ask.isRunning && ask.turns.last?.question == name)
            await ask.waitUntilIdle()
            let turn = try #require(ask.turns.first { $0.id == id })
            #expect(turn.state == .finished && turn.dropped == ["\(folder.path)/\(name)"] && turn.answer == "It holds 500 ducks seen between January and March.", "\(name): \(turn.state) \(turn.answer)")
            #expect(turn.suggestions == ["How many ducks per pond?", "Which day had the most sightings?"])
            #expect(turn.steps.first?.title == "Looked at what was dropped" && turn.steps.first?.seen?.contains(kind) == true)
            let asked = try #require(assistant.requests.last?.question)
            #expect(asked.hasPrefix("The person dropped \(name) on the window.") && asked.contains("\(kind), ") && asked.contains(reader) && asked.contains("Next questions:"), "\(asked)")
            #expect(ask.subjects.map(\.name) == [name] && ask.subjects[0].chipDetail.hasPrefix(kind.hasPrefix("CSV, ") ? "CSV (gzip)" : kind))
        }
        // The file is what the conversation is about: a follow-up has it in its context without naming it.
        ask.ask("how many per day?")
        await ask.waitUntilIdle()
        #expect(assistant.requests.last?.question == "how many per day?" && assistant.requests.last?.context.contains("\(folder.path)/ducks.json") == true)
        #expect(assistant.requests.last?.history.last?.question.hasPrefix("The person dropped ducks.json") == true)

        // A folder: grouped. Several files: counted. A question that was typed is asked about the file.
        ask.investigate([folder])
        await ask.waitUntilIdle()
        #expect(ask.turns.last?.question == "the folder pond data" && assistant.requests.last?.question.contains("Folder \(folder.path): 4 files") == true)
        ask.investigate([folder.appendingPathComponent("ducks.csv"), folder.appendingPathComponent("ducks.parquet")], question: " are these the same? ")
        await ask.waitUntilIdle()
        let typed = try #require(assistant.requests.last?.question)
        #expect(ask.turns.last?.question == "2 files" && typed.contains("They ask about it: are these the same?") && !typed.contains("Next questions:") && ask.subjects.count == 2)

        // A DuckDB database: attached read-only by the app, under a name made from the file's; its tables are there to ask about.
        ask.investigate([URL(fileURLWithPath: other)])
        await ask.waitUntilIdle()
        let attached = try #require(assistant.requests.last)
        #expect(attached.question.contains("has been attached read-only as other (2 tables)") && attached.context.contains("swans"), "\(attached.question)")
        let databases = try await #require(window.instance).catalog.snapshot().databases.map(\.name)
        #expect(databases.contains("other"), "\(databases)")
        if case .failed(let error) = await session.run("INSERT INTO other.geese VALUES (2)", onProgress: nil).status { #expect(error.message.lowercased().contains("read-only")) } else { Issue.record("a dropped database can be written to") }
        // Again: not attached twice.
        ask.investigate([URL(fileURLWithPath: other)])
        await ask.waitUntilIdle()
        #expect(assistant.requests.last?.question.contains("attached read-only as other ") == true)

        // What DuckDB cannot read is said to be what it is, and the model is not asked.
        let before = assistant.requests.count
        ask.investigate([picture])
        await ask.waitUntilIdle()
        let unread = try #require(ask.turns.last)
        #expect(unread.state == .finished && unread.answer.contains("pond.heic is not a kind of file that can be read as data (.heic)") && assistant.requests.count == before, "\(unread.answer)")

        // While a question is being worked on a drop waits, and is the next turn.
        assistant.setFallback(MockScript([.wait(0.3), .say("Done.")]))
        ask.ask("something slow")
        #expect(ask.investigate([folder.appendingPathComponent("ducks.csv")]) == nil && ask.queuedDrops == 1)
        let turns = ask.turns.count
        await ask.waitUntilIdle()
        for _ in 0..<200 where ask.turns.count == turns || ask.isRunning { await Task.yield(); await ask.waitUntilIdle() }
        #expect(ask.turns.count == turns + 1 && ask.turns.last?.question == "ducks.csv" && ask.turns.last?.state == .finished && ask.queuedDrops == 0)

        // All of it comes back: what the conversation is about, the turns with their names and what they offered; a file that is gone says so.
        let kept = ask.turns
        await window.close()
        try FileManager.default.removeItem(at: folder.appendingPathComponent("ducks.csv"))
        window = try await scratch.window(.file(file), persistent: true)
        ask = window.ask
        #expect(ask.turns.map(\.question) == kept.map(\.question) && ask.turns.map(\.suggestions) == kept.map(\.suggestions) && ask.turns.map(\.dropped) == kept.map(\.dropped))
        #expect(ask.subjects.map(\.name) == ["ducks.csv"] && ask.subjects[0].chipDetail == "not found")
        await window.close()
    }

    /// The chips over the input are made again with every key that is typed: the disk is looked at once in a while, not each time.
    @Test func aSubjectsChipIsNotReadFromTheDiskWithEveryKey() {
        var looks = 0
        let chips = AskChipDetails(keeps: 5) { _ in looks += 1; return "folder · \(looks) files" }
        let subject = AskSubject(path: "/data/pond"), other = AskSubject(path: "/data/lake.csv")
        let start = Date(timeIntervalSinceReferenceDate: 1000)
        for key in 0..<40 { #expect(chips.detail(of: subject, now: start.addingTimeInterval(Double(key) * 0.1)) == "folder · 1 files") }
        #expect(looks == 1)
        // Another subject is looked at itself; and after a while the first is looked at again (it may be gone, or have grown).
        #expect(chips.detail(of: other, now: start) == "folder · 2 files")
        #expect(chips.detail(of: subject, now: start.addingTimeInterval(6)) == "folder · 3 files" && looks == 3)
        // What is no subject any more is forgotten.
        chips.keep(only: [other])
        #expect(chips.detail(of: subject, now: start.addingTimeInterval(6.1)) == "folder · 4 files")
    }

    @Test func theNamesAndWordsOfADrop() {
        #expect(AskDrop.attachName(for: "/a/My Data-2026.duckdb", taken: []) == "My_Data_2026" && AskDrop.attachName(for: "/a/2026.db", taken: []) == "db_2026")
        #expect(AskDrop.attachName(for: "/a/memory.duckdb", taken: ["memory", "memory_2"]) == "memory_3")
        var turn = AskTurn(question: "ducks.csv")
        turn.state = .finished
        turn.answer = "Ducks.\n\n**Next questions:**\n1. How many?\n2. Where?\n3. When?\n4. Why?"
        AskDrop.takeSuggestions(&turn)
        #expect(turn.answer == "Ducks." && turn.suggestions == ["How many?", "Where?", "When?"])
        // An answer without any: none for a question, the app's own for a drop.
        var plain = AskTurn(question: "q")
        plain.state = .finished
        plain.answer = "Just this."
        AskDrop.takeSuggestions(&plain)
        #expect(plain.suggestions == nil && plain.answer == "Just this.")
        plain.dropped = ["/nowhere/ducks.csv"]
        AskDrop.takeSuggestions(&plain)
        #expect(plain.suggestions?.count == 3)
    }

    // A report on build 16: "show me a short snippet of the tables" about a folder of eight CSV files was answered
    // with a numbered list of the files and, under each, three bullets of typed rows ("• 1 | 1 | 7922-1"); the tables came
    // after all of it (32 list items did not fit 8 results).
    private static let files = ["inventories", "colors", "inventory_sets", "parts", "inventory_parts", "part_categories", "sets", "themes"]
    private static func seen(_ number: Int) -> String {
        "Result r\(number): 3 rows.\nid (BIGINT) | version (BIGINT) | set_num (VARCHAR)\n\(number) | 1 | 7922-\(number)\n\(number + 10) | 1 | 3931-\(number)\n\(number + 20) | 2 | 6942-\(number)"
    }
    private static var typedAnswer: String {
        var lines = ["Here's a quick preview of each table with just the first 3 rows:", ""]
        for (index, file) in files.enumerated() {
            let n = index + 1
            lines += ["\(n). **\(file).csv** (id, version, set_num)", "   • \(n) | 1 | 7922-\(n)", "   • \(n + 10) | 1 | 3931-\(n)", "   • \(n + 20) | 2 | 6942-\(n)", ""]
        }
        return lines.joined(separator: "\n")
    }

    @Test func rowsTheModelTypedGiveWayToTheResultsTable() {
        let known = (1...8).compactMap { AskResults.Known(id: "r\($0)", seen: Self.seen($0), canBeShown: true) }
        #expect(known.count == 8 && known[0].columns == ["id", "version", "set_num"] && known[0].rows.count == 3)
        let tabled = AskResults.withTablesForTypedRows(in: Self.typedAnswer, known: known)
        // Every numbered item keeps its line and has its table directly under it; no typed row is left; all eight are there.
        #expect(!tabled.contains("•") && !tabled.contains("7922"))
        for n in 1...8 {
            #expect(tabled.contains("\(n). **\(Self.files[n - 1]).csv** (id, version, set_num)\n\n{{result:r\(n)}}\n"), "\(n): \(tabled)")
        }
        // The same rows as a markdown table, with its header and rule.
        let table = "The first file:\n\n| id | version | set_num |\n|---|---|---|\n| 1 | 1 | 7922-1 |\n| 11 | 1 | 3931-1 |\n\nThat is all."
        #expect(AskResults.withTablesForTypedRows(in: table, known: known) == "The first file:\n\n{{result:r1}}\n\n\nThat is all.")
    }

    @Test func proseWithABarThatIsNoRowOfAResultStays() {
        let known = [AskResults.Known(id: "r1", seen: Self.seen(1), canBeShown: true)!]
        let prose = "Use `a | b` to pipe, or pick 1 | 2 | 3 as you like.\n- left | right\n```sql\nSELECT 1 | 1 | 7922-1\n```"
        #expect(AskResults.withTablesForTypedRows(in: prose, known: known) == prose)
        // A header alone is no typed row either.
        #expect(AskResults.withTablesForTypedRows(in: "id | version | set_num", known: known) == "id | version | set_num")
    }

    @Test func typedRowsOfAnEarlierTurnShowItsTableOnlyWhileItIsStillHeld() {
        let answer = "As before:\n• 1 | 1 | 7922-1\n• 11 | 1 | 3931-1"
        let held = [AskResults.Known(id: "r1", seen: Self.seen(1), canBeShown: true)!]
        #expect(AskResults.withTablesForTypedRows(in: answer, known: held) == "As before:\n\n{{result:r1}}\n")
        let gone = [AskResults.Known(id: "r1", seen: Self.seen(1), canBeShown: false)!]
        #expect(AskResults.withTablesForTypedRows(in: answer, known: gone) == answer)
        // A result that is cited already is not put in twice: its typed rows just go.
        #expect(AskResults.withTablesForTypedRows(in: "{{result:r1}}\n• 1 | 1 | 7922-1", known: held) == "{{result:r1}}")
    }

    @Test func onlyTheTopLevelOfAListIsFittedToTheResultsAndEightAreNotCutOff() {
        // Bullets under numbered items that are no rows of a result (the model reworded them): 8 items, not 32.
        var lines = ["A preview of each:", ""]
        for (index, file) in Self.files.enumerated() { lines += ["\(index + 1). **\(file).csv**", "   • first row: something", "   • second row: something else", ""] }
        lines += ["Let me know if you want more."]
        let answer = lines.joined(separator: "\n")
        #expect(AskResults.itemEnds(answer.components(separatedBy: "\n")).count == 8)
        let candidates = (1...8).map { AskResults.Candidate(id: "r\($0)", sql: "FROM '\(Self.files[$0 - 1]).csv' LIMIT 3", rows: 3) }
        let placed = AskResults.placed(in: answer, candidates: candidates)
        for n in 1...8 { #expect(placed.contains("   • second row: something else\n\n{{result:r\(n)}}\n"), "\(n): \(placed)") }
        #expect(!placed.contains("more result") && placed.hasSuffix("Let me know if you want more."))
        // Bullets alone are a list of their own, as before; nested ones belong to their item.
        #expect(AskResults.itemEnds(["- a", "  - a1", "- b"]).count == 2 && AskResults.itemEnds(["- a", "", "- b", "", "text"]) == [0, 2])
    }

    @Test func whichResultsAnAnswerShowsWhenItCitesNone() {
        func candidates(_ sql: String...) -> [AskResults.Candidate] { sql.enumerated().map { AskResults.Candidate(id: "r\($0 + 1)", sql: $1) } }
        let three = candidates("FROM a", "FROM b", "FROM c")
        // Cited already, or nothing to show: as it is.
        #expect(AskResults.placed(in: "See {{result:r1}}", candidates: three) == "See {{result:r1}}")
        #expect(AskResults.placed(in: "Nothing.", candidates: []) == "Nothing.")
        // A list of as many items: each item with its lines, then its result.
        let listed = AskResults.placed(in: "Three:\n- a\n  (the first)\n- b\n- c\nDone.", candidates: three)
        #expect(listed == "Three:\n- a\n  (the first)\n\n{{result:r1}}\n\n- b\n\n{{result:r2}}\n\n- c\nDone.\n\n{{result:r3}}\n" || listed.contains("- a\n  (the first)\n\n{{result:r1}}"), "\(listed)")
        #expect(listed.components(separatedBy: "{{result:").count == 4)
        // More items than results: not guessed at; the last result alone.
        #expect(AskResults.placed(in: "1. a\n2. b\n3. c\n4. d", candidates: three) == "1. a\n2. b\n3. c\n4. d\n\n{{result:r3}}")
        // Speaking of several without a list: all of them after the answer.
        #expect(AskResults.placed(in: "Each table has rows.", candidates: three) == "Each table has rows.\n\n{{result:r1}}\n\n{{result:r2}}\n\n{{result:r3}}")
        #expect(AskResults.placed(in: "It has 3 rows.", candidates: three) == "It has 3 rows.\n\n{{result:r3}}")
        // "375,000 each" speaks of one thing.
        #expect(AskResults.placed(in: "Evenly spread (375,000 each).", candidates: three) == "Evenly spread (375,000 each).\n\n{{result:r3}}")
        // Results named in plain words are meant: the tables stand under the lines that name them, the names go; a single row is not a table.
        let named = [AskResults.Candidate(id: "r1", sql: "DESCRIBE t", rows: 7), AskResults.Candidate(id: "r2", sql: "FROM t LIMIT 10", rows: 10), AskResults.Candidate(id: "r3", sql: "SELECT count(*) FROM t", rows: 1)]
        #expect(AskResults.placed(in: "**Columns** (r1):\n- a\n**Rows** [r2]\n2,000 rows (r3).", candidates: named) == "**Columns**:\n\n{{result:r1}}\n\n- a\n**Rows**\n\n{{result:r2}}\n\n2,000 rows.")
        // A drop that cites nothing: its rows, not its last number.
        #expect(AskResults.placed(in: "A file.", candidates: named, prefersSample: true) == "A file.\n\n{{result:r2}}" && AskResults.placed(in: "A file.", candidates: named) == "A file.\n\n{{result:r3}}")
        // Replaced by a later one.
        #expect(AskResults.current(candidates("SELECT * FROM t LIMIT 5", "FROM u", "select *\nfrom t limit 10;")).map(\.id) == ["r2", "r3"])
        // More than eight: eight, and a word about the rest.
        let many = (1...11).map { AskResults.Candidate(id: "r\($0)", sql: "FROM t\($0)") }
        let folded = AskResults.placed(in: "All of them have rows.", candidates: many)
        #expect(folded.components(separatedBy: "{{result:").count == 9 && folded.hasSuffix("And 3 more results are in the query log."), "\(folded)")
    }

    @Test func theAnswersRowsAreInTheResultStoreAndComeBackWithTheDatabase() async throws {
        let scratch = try QAScratch()
        let file = scratch.file("shop.duckdb")
        var window = try await shop(scratch, .file(file), persistent: true)
        var ask = conversation(window, DemoScripts.revenueByCountry)
        ask.ask("revenue by country")
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        #expect(turn.state == .finished && turn.dataBlocks.count == 2)
        #expect(turn.dataBlocks.allSatisfy { $0.keptID != nil }, "\(turn.dataBlocks)")
        #expect(turn.dataBlocks[0].valueText == "271550.00")
        #expect(turn.dataBlocks[1].rowCount == 4 && turn.dataBlocks[1].columnNames == ["country", "orders", "revenue"])
        await window.close()

        window = try await scratch.window(.file(file), persistent: true, open: false)
        ask = window.ask
        #expect(ask.turns == [turn] && ask.slot(for: "r2") == nil)
        try await window.open()
        let slot = try #require(ask.slot(for: "r2"))
        #expect(slot.base.rowCount == 4 && slot.base.columns.map(\.name) == ["country", "orders", "revenue"])
        #expect(try await slot.base.page(offset: 0, count: 1).text(row: 0, column: 0) != nil)
        // The window's own tabs threw nothing of the conversation's away, and nothing else is in the store.
        let kept = try await #require(window.instance).persistedResults()
        #expect(Set(kept.map(\.id.uuidString)) == Set(turn.dataBlocks.compactMap(\.keptID)))
        // Asking again from the first question removes its rows from the store.
        ask.assistant = MockAssistant(library: MockModelLibrary(ready: ["slide-rule-12b"]), fallback: MockScript([.say("Nothing to show.")]))
        ask.model = { MockModelLibrary.catalogue[1] }
        ask.reask(turn.id, "never mind")
        await ask.waitUntilIdle()
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(try await #require(window.instance).persistedResults().isEmpty)
        await window.close()
    }

    /// A later answer names a result of an earlier one. Asking the later question again takes the later turn away
    /// and not the rows the earlier one still shows: not from the window and not from the store.
    @Test func askingALaterQuestionAgainLeavesTheRowsOfAnEarlierAnswer() async throws {
        let scratch = try QAScratch()
        let file = scratch.file("shop.duckdb")
        let window = try await shop(scratch, .file(file), persistent: true)
        let ask = conversation(window, DemoScripts.revenueByCountry)
        ask.ask("revenue by country")
        await ask.waitUntilIdle()
        let first = try #require(ask.turns.first)
        let kept = Set(first.dataBlocks.compactMap(\.keptID))
        #expect(kept.count == 2 && ask.slot(for: "r2") != nil)
        ask.assistant = MockAssistant(library: MockModelLibrary(ready: ["slide-rule-12b"]), fallback: MockScript([.say("The same again:\n\n{{result:r2}}")]))
        ask.model = { MockModelLibrary.catalogue[1] }
        ask.ask("and again")
        await ask.waitUntilIdle()
        let second = try #require(ask.turns.last)
        #expect(ask.turns.count == 2 && second.dataBlocks.map(\.id) == ["r2"], "\(second.blocks)")
        ask.assistant = MockAssistant(library: MockModelLibrary(ready: ["slide-rule-12b"]), fallback: MockScript([.say("Nothing to show.")]))
        ask.reask(second.id, "never mind")
        await ask.waitUntilIdle()
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(ask.turns.count == 2 && ask.turns.first == first)
        #expect(ask.slot(for: "r2") != nil)
        #expect(Set(try await #require(window.instance).persistedResults().map(\.id.uuidString)) == kept)
        await window.close()
    }

    @Test func aDroppedFileIsSomethingToAskAbout() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let file = scratch.file("readings.csv")
        try "station;day;celsius\nA;2026-01-01;3.5\nA;2026-01-02;4.0\nB;2026-01-01;-1.5\n".write(to: file, atomically: true, encoding: .utf8)
        let ask = conversation(window, MockScript([
            .call(ToolName.listTables, [:]),
            .call(ToolName.describeTable, ["name": "readings.csv"]),
            .call(ToolName.sampleRows, ["name": "readings.csv"]),
            .call(ToolName.runQuery, ["sql": "SELECT station, avg(celsius) AS mean FROM '\(file.path)' GROUP BY ALL ORDER BY station"]),
            .say("Two stations:\n\n{{result:$last}}"),
        ]))
        #expect(!ask.addSubject(scratch.file("notes.pages")) && ask.addSubject(file) && ask.subjects.map(\.name) == ["readings.csv"])
        ask.ask("What is in here?")
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        #expect(turn.steps.allSatisfy { !$0.isError }, "\(turn.steps)")
        #expect(turn.steps[2].outcome == "3 rows" && turn.dataBlocks.first?.columnNames == ["station", "mean"] && turn.dataBlocks.first?.rowCount == 2)
        #expect(turn.traceSummary == "Looked at 1 table · ran 1 query")
    }

    @Test func withoutADatabaseQuestionsThatNeedNoneAreStillAnswered() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window(open: false)
        let ask = conversation(window, MockScript([.call(ToolName.listTables, [:]), .call(ToolName.runQuery, ["sql": "SELECT 1"]),
                                                   .call(ToolName.searchDocumentation, ["query": "parquet"]), .say("Parquet is columnar {{doc:parquet/overview}}.")]))
        ask.ask("What is Parquet?")
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        #expect(turn.state == .finished && turn.steps[1].isError && turn.steps[1].outcome?.contains("No database is open") == true)
        #expect(turn.citations.map(\.heading) == ["Reading Parquet Files"])
    }
}

@Suite @MainActor struct TheDocumentationPack {
    @Test func aPackIsADuckDBFileSearchedThroughTheEngine() async throws {
        let scratch = try QAScratch()
        let file = scratch.file("docs.duckdb")
        try await KnowledgePack.build(at: file, passages: SamplePack.passages, info: SamplePack.info, engine: scratch.engine, options: scratch.options)
        let pack = KnowledgePack(engine: scratch.engine, file: file, options: scratch.options)
        let info = try #require(await pack.info())
        #expect(info.duckdbVersion == "2.0.1" && info.passageCount == SamplePack.passages.count && info.licence == SamplePack.info.licence)
        let found = await pack.search("How do I set the delimiter of a CSV file?", limit: 3, excerptCharacters: 200)
        #expect(found.first?.id == "csv/options" && found.count == 3 && found.allSatisfy { $0.text.count <= 202 })
        // Without the fts extension (never installed by the app) the plain ranking answers.
        #expect(await pack.usesFullTextIndex == false)
        #expect(await pack.search("lambda arrow", limit: 2, excerptCharacters: 200).first?.id == "changes/2.0")
        #expect(await pack.search("zzz'q 'quux'", limit: 2, excerptCharacters: 200).isEmpty)
        let passage = try #require(await pack.read("sql/summarize"))
        #expect(passage.heading == "DESCRIBE and SUMMARIZE" && passage.text.contains("SUMMARIZE tbl") && passage.topic == "sql")
        #expect(await pack.read("no/such") == nil)
        // The pack is opened read-only: the same file can be open twice.
        let second = KnowledgePack(engine: scratch.engine, file: scratch.file("missing.duckdb"), options: scratch.options)
        #expect(await second.info() == nil)
        #expect(await second.search("csv", limit: 1, excerptCharacters: 10).isEmpty)
        await pack.close()
    }

    @Test func theBuildScriptWritesTheSameTables() throws {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("scripts/build-knowledge-pack.sh")
        let text = try String(contentsOf: script, encoding: .utf8)
        for statement in KnowledgePack.schema { #expect(text.contains(statement + ";"), "the script lacks: \(statement)") }
        #expect(text.contains(KnowledgePack.indexStatement + ";"))
    }
}

/// The Column Explorer of a result in an answer ("Columns") is the window's own `StatisticsModel` on the rows the
/// conversation holds: the rows of an earlier step, of an earlier turn, and the ones that came back with the database.
@Suite @MainActor struct TheColumnsOfAnAnswersResultsOnDuckDB {
    private func conversation(_ window: DatabaseWindowModel, _ script: MockScript) -> AskConversationModel {
        let ask = window.ask
        ask.assistant = MockAssistant(library: MockModelLibrary(ready: ["slide-rule-12b"]), fallback: script)
        ask.knowledge = InMemoryKnowledgeSource()
        ask.usesToolSession = true
        ask.model = { MockModelLibrary.catalogue[1] }
        return ask
    }

    /// The statistics of a result as an explorer that is on screen gets them; an explorer that is not gets none.
    private func cards(_ ask: AskConversationModel, _ id: String) async throws -> [ColumnCard] {
        let slot = try #require(ask.slot(for: id), "no rows of \(id)")
        let model = StatisticsModel()
        model.show(slot.base)
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(model.phase == .idle && !model.hasSummaries, "an explorer that is not on screen computed: \(model.phase)")
        model.isActive = true
        for _ in 0..<Int(TestTiming.patience * 50) where model.phase != .complete { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(model.phase == .complete, "the statistics of \(id): \(model.phase)")
        model.isActive = false
        return model.cards
    }

    private func holdNumbers(_ cards: [ColumnCard], _ what: String) {
        #expect(!cards.isEmpty, "\(what): no cards")
        for card in cards {
            #expect((card.summary?.approximateDistinctCount ?? 0) > 0 && card.rangeText != nil, "\(what): \(card.column.name) is \(String(describing: card.summary))")
            if card.column.typeClass == .number { #expect(card.summary?.mean != nil && card.histogram != nil, "\(what): the number \(card.column.name) has no mean or histogram") }
        }
    }

    @Test func everyResultAnAnswerShowsHasItsStatisticsAlsoAfterTheDatabaseCameBack() async throws {
        let scratch = try QAScratch()
        let file = scratch.file("shop.duckdb")
        var window = try await shop(scratch, .file(file), persistent: true)
        var ask = conversation(window, MockScript([.call(ToolName.runQuery, ["sql": "SELECT customer_id, country FROM customers"]),
                                                   .call(ToolName.runQuery, ["sql": "SELECT country, count(*) AS n FROM customers GROUP BY ALL ORDER BY n DESC, country"]),
                                                   .say("The customers:\n\n{{result:$1}}\n\nAnd their countries:\n\n{{result:$2}}")]))
        ask.ask("who buys, and where")
        await ask.waitUntilIdle()
        let first = try #require(ask.turns.first)
        #expect(first.state == .finished && first.dataBlocks.map(\.id) == ["r1", "r2"], "\(first.blocks)")
        // The result of the earlier step and the last one.
        let step = try await cards(ask, "r1")
        holdNumbers(step, "the result of an earlier step")
        #expect(step.map(\.column.name) == ["customer_id", "country"] && step[0].summary?.rowCount == 200 && step[1].summary?.approximateDistinctCount == 4)
        holdNumbers(try await cards(ask, "r2"), "the last result")
        // A second turn: the first one's results are an earlier turn's, and have theirs still.
        ask.assistant = MockAssistant(library: MockModelLibrary(ready: ["slide-rule-12b"]), fallback: MockScript([.call(ToolName.runQuery, ["sql": "SELECT order_id, order_total FROM orders LIMIT 300"]), .say("Orders:\n\n{{result:$last}}")]))
        ask.ask("and the orders")
        await ask.waitUntilIdle()
        let second = try #require(ask.turns.last)
        #expect(ask.turns.count == 2 && second.dataBlocks.count == 1, "\(second.blocks)")
        holdNumbers(try await cards(ask, try #require(second.dataBlocks.first).id), "the second turn's result")
        holdNumbers(try await cards(ask, "r1"), "an earlier turn's step")
        holdNumbers(try await cards(ask, "r2"), "an earlier turn's result")
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(ask.turns.flatMap(\.dataBlocks).allSatisfy { $0.keptID != nil })
        await window.close()

        // The database again: the rows that came back from the result store have the same statistics.
        window = try await scratch.window(.file(file), persistent: true, open: false)
        ask = window.ask
        try await window.open()
        let back = try await cards(ask, "r1")
        holdNumbers(back, "a result that came back")
        #expect(back.map(\.summary) == step.map(\.summary))
        holdNumbers(try await cards(ask, "r2"), "the last result that came back")
        await window.close()
    }
}
