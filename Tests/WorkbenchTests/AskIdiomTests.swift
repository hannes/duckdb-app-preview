// A bare SELECT * FROM that the model wrote runs, is shown and is kept FROM-first (AskIdiom.swift): which
// statements that is, that DuckDB gives the same columns and rows for both forms, where it is applied, and that
// nothing a person typed comes near it. And the same for the names of functions the model wrote in capitals,
// which run, are shown and are kept in lower case (TheModelsFunctionNames).
import Assistant
import DuckDBEngine
import Foundation
import Testing
@testable import Workbench

@MainActor
private func ducks(_ scratch: QAScratch) async throws -> (window: DatabaseWindowModel, csv: String) {
    let window = try await scratch.window()
    let session = try #require(window.selectedTab?.session)
    let csv = scratch.file("ponds.csv")
    try Data("pond,depth,note\nnorth,3,reeds\nsouth,5,\"select * from here\"\neast,2,mud\nwest,5,ice\n".utf8).write(to: csv)
    for statement in [
        "CREATE TABLE t AS SELECT i AS a, i % 3 AS b, 'n' || i AS c FROM range(20) r(i)",
        "CREATE TABLE u AS SELECT i AS a, i * 2 AS d FROM range(10) r(i)",
        "CREATE TABLE \"select * from\" AS SELECT 1 AS \"select * from x\"",
    ] {
        if case .failed(let error) = await session.run(statement, onProgress: nil).status { Issue.record("\(error)") }
    }
    await window.waitForCatalog()
    return (window, csv.path)
}

/// Written and FROM-first. `$csv` stands for the path of a small CSV file.
private let rewritten: [(String, String)] = [
    ("SELECT * FROM t", "FROM t"),
    ("SELECT * FROM t WHERE a > 3 LIMIT 5", "FROM t WHERE a > 3 LIMIT 5"),
    ("select * from t where b = 1", "from t where b = 1"),
    ("Select  *  From t", "From t"),
    ("SELECT*FROM t", "FROM t"),
    ("select\n  *\nfrom t\nlimit 5", "from t\nlimit 5"),
    ("  SELECT * FROM t ORDER BY a DESC LIMIT 5 OFFSET 2  ", "  FROM t ORDER BY a DESC LIMIT 5 OFFSET 2  "),
    ("SELECT * FROM t ORDER BY a LIMIT 3;", "FROM t ORDER BY a LIMIT 3;"),
    ("SELECT * FROM t ORDER BY a LIMIT 3 ; -- the first", "FROM t ORDER BY a LIMIT 3 ; -- the first"),
    ("-- a look\nSELECT * FROM t ORDER BY a LIMIT 3", "-- a look\nFROM t ORDER BY a LIMIT 3"),
    ("SELECT * FROM t GROUP BY ALL", "FROM t GROUP BY ALL"),
    ("SELECT * FROM t GROUP BY a, b, c HAVING count(*) = 1", "FROM t GROUP BY a, b, c HAVING count(*) = 1"),
    ("SELECT * FROM t QUALIFY row_number() OVER (PARTITION BY b ORDER BY a) = 1", "FROM t QUALIFY row_number() OVER (PARTITION BY b ORDER BY a) = 1"),
    ("SELECT * FROM t WINDOW w AS (PARTITION BY b) QUALIFY row_number() OVER w = 1 ORDER BY a", "FROM t WINDOW w AS (PARTITION BY b) QUALIFY row_number() OVER w = 1 ORDER BY a"),
    ("SELECT * FROM t USING SAMPLE 5 ROWS (reservoir, 42) ORDER BY a", "FROM t USING SAMPLE 5 ROWS (reservoir, 42) ORDER BY a"),
    ("SELECT * FROM t JOIN u USING (a) ORDER BY a", "FROM t JOIN u USING (a) ORDER BY a"),
    ("SELECT * FROM t LEFT JOIN u ON t.a = u.a WHERE d IS NULL ORDER BY ALL", "FROM t LEFT JOIN u ON t.a = u.a WHERE d IS NULL ORDER BY ALL"),
    ("SELECT * FROM t, u WHERE t.a = u.a ORDER BY ALL", "FROM t, u WHERE t.a = u.a ORDER BY ALL"),
    ("SELECT * FROM '$csv' LIMIT 5", "FROM '$csv' LIMIT 5"),
    ("SELECT * FROM '$csv' WHERE depth = 5 ORDER BY pond", "FROM '$csv' WHERE depth = 5 ORDER BY pond"),
    ("SELECT * FROM read_csv('$csv') ORDER BY ALL", "FROM read_csv('$csv') ORDER BY ALL"),
    // Only the outer one: what stands in parentheses is left as it was written.
    ("SELECT * FROM (SELECT * FROM t) x ORDER BY a LIMIT 3", "FROM (SELECT * FROM t) x ORDER BY a LIMIT 3"),
    ("SELECT * FROM t WHERE a IN (SELECT a FROM u UNION SELECT 1) ORDER BY a", "FROM t WHERE a IN (SELECT a FROM u UNION SELECT 1) ORDER BY a"),
    // Strings, comments and quoted names that say "select * from" are the tokenizer's.
    ("SELECT * FROM t WHERE c <> 'select * from u' ORDER BY a", "FROM t WHERE c <> 'select * from u' ORDER BY a"),
    ("SELECT * FROM '$csv' WHERE note = 'select * from here'", "FROM '$csv' WHERE note = 'select * from here'"),
    ("SELECT * FROM \"select * from\"", "FROM \"select * from\""),
    ("SELECT * FROM t /* select * from u */ ORDER BY a -- select * from u", "FROM t /* select * from u */ ORDER BY a -- select * from u"),
    // The last SELECT of a WITH, and what DESCRIBE, SUMMARIZE and CREATE ... AS are given.
    ("WITH c AS (SELECT * FROM t WHERE a < 5) SELECT * FROM c ORDER BY a", "WITH c AS (SELECT * FROM t WHERE a < 5) FROM c ORDER BY a"),
    ("WITH c AS (SELECT a FROM t), d(x) AS MATERIALIZED (SELECT a FROM u) SELECT * FROM c JOIN d ON c.a = d.x ORDER BY ALL", "WITH c AS (SELECT a FROM t), d(x) AS MATERIALIZED (SELECT a FROM u) FROM c JOIN d ON c.a = d.x ORDER BY ALL"),
    ("DESCRIBE SELECT * FROM t", "DESCRIBE FROM t"),
    ("describe select * from '$csv'", "describe from '$csv'"),
    ("SUMMARIZE SELECT * FROM t WHERE b = 1", "SUMMARIZE FROM t WHERE b = 1"),
    ("CREATE TABLE copy AS SELECT * FROM t WHERE b = 1", "CREATE TABLE copy AS FROM t WHERE b = 1"),
    ("CREATE OR REPLACE TEMP TABLE copy AS SELECT * FROM '$csv'", "CREATE OR REPLACE TEMP TABLE copy AS FROM '$csv'"),
    ("CREATE TABLE IF NOT EXISTS main.copy AS SELECT * FROM t", "CREATE TABLE IF NOT EXISTS main.copy AS FROM t"),
    ("CREATE VIEW copy AS SELECT * FROM t WHERE b = 1", "CREATE VIEW copy AS FROM t WHERE b = 1"),
]

/// Left exactly as written.
private let leftAlone: [String] = [
    // The select list is more, or less, than one bare star.
    "SELECT * EXCLUDE (a) FROM t", "SELECT * REPLACE (a + 1 AS a) FROM t", "SELECT * RENAME (a AS z) FROM t", "SELECT DISTINCT * FROM t", "SELECT DISTINCT ON (b) * FROM t",
    "SELECT ALL * FROM t", "SELECT t.* FROM t", "SELECT *, a + 1 FROM t", "SELECT a, * FROM t", "SELECT COLUMNS(*) FROM t", "SELECT count(*) FROM t", "SELECT * LIKE 'a%' FROM t",
    "SELECT * ILIKE 'A%' FROM t", "SELECT * SIMILAR TO 'a|b' FROM t", "SELECT * NOT LIKE 'a%' FROM t", "SELECT a FROM t", "SELECT 1", "SELECT *",
    // A comment between the words would be lost.
    "SELECT /* all of it */ * FROM t", "SELECT * -- all of it\nFROM t",
    // FROM-first already, and other statements.
    "FROM t", "FROM t SELECT *", "FROM t LIMIT 5", "TABLE t", "VALUES (1)", "DESCRIBE t", "SUMMARIZE t", "SHOW TABLES",
    // Set operations, whichever side.
    "SELECT * FROM t UNION ALL SELECT * FROM t", "SELECT * FROM t UNION SELECT a, b, c FROM t", "SELECT a, b, c FROM t EXCEPT SELECT * FROM t", "SELECT * FROM t INTERSECT SELECT * FROM t",
    "SELECT * FROM t UNION ALL BY NAME (SELECT * FROM t)", "WITH c AS (SELECT 1 AS a) SELECT * FROM c UNION ALL SELECT * FROM c",
    // In parentheses: a subquery's place.
    "(SELECT * FROM t)", "SELECT a FROM (SELECT * FROM t)", "COPY (SELECT * FROM t) TO 'out.csv'", "WITH c AS (SELECT * FROM t) SELECT a FROM c", "SELECT a FROM t WHERE EXISTS (SELECT * FROM u)",
    "CREATE MACRO m() AS TABLE SELECT * FROM t", "CREATE TABLE copy AS (SELECT * FROM t)",
    // Wrappers that are left alone.
    "EXPLAIN SELECT * FROM t", "EXPLAIN ANALYZE SELECT * FROM t", "INSERT INTO t SELECT * FROM t", "INSERT INTO t BY NAME SELECT * FROM t", "PREPARE p AS SELECT * FROM t",
    "WITH c AS (SELECT 1 AS a) INSERT INTO u SELECT * FROM c", "SELECT * INTO copy FROM t", "SELECT * FROM t INTO copy",
    // Several statements, and what DuckDB does not parse or tokenize cleanly.
    "SELECT * FROM t; SELECT * FROM u", "SELECT * FROM", "SELECT * FROM t WHERE", "SELECT * FROM t WHERE c = 'never closed", "SELECT * FROM t /* never closed", "SELECT * FROM t SELECT a",
    "SELECT * FROM t)", "SELECT * FROM (t", "", "   ", "-- SELECT * FROM t", "'SELECT * FROM t'", "SELECT 'SELECT * FROM t'", "SELECT \"*\" FROM t", "SELECT * \"from\" t",
]

@Suite @MainActor struct TheModelsSelectStar {
    @Test func aBareSelectStarFromBecomesFromFirst() async throws {
        let scratch = try QAScratch()
        let (window, csv) = try await ducks(scratch)
        let syntax = window.engine.syntax
        for (written, expected) in rewritten {
            let written = written.replacingOccurrences(of: "$csv", with: csv), expected = expected.replacingOccurrences(of: "$csv", with: csv)
            #expect(AskSQL.fromFirst(written, syntax: syntax) == expected, "\(written)")
            #expect(AskSQL.idiomatic(written, syntax: syntax) == expected, "\(written)")
            // Once is enough: the FROM-first form is left as it is.
            #expect(AskSQL.fromFirst(expected, syntax: syntax) == nil, "\(expected)")
        }
        // Without DuckDB's tokens and parser nothing is rewritten.
        #expect(AskSQL.idiomatic("SELECT * FROM t", syntax: nil) == "SELECT * FROM t")
    }

    @Test func everythingElseIsLeftAsItWasWritten() async throws {
        let scratch = try QAScratch()
        let (window, _) = try await ducks(scratch)
        let syntax = window.engine.syntax
        for written in leftAlone {
            #expect(AskSQL.fromFirst(written, syntax: syntax) == nil, "\(written)")
            #expect(AskSQL.idiomatic(written, syntax: syntax) == written, "\(written)")
        }
    }

    /// Both forms on DuckDB itself, over a table and over a CSV file: the same columns with the same types and the same rows.
    @Test func bothFormsGiveTheSameColumnsAndRows() async throws {
        let scratch = try QAScratch()
        let (window, csv) = try await ducks(scratch)
        let syntax = window.engine.syntax
        let session = try #require(window.instance).newSession()
        func result(_ sql: String) async throws -> (columns: [String], rows: [String])? {
            let outcome = await session.run(sql, onProgress: nil)
            guard case .result(let handle) = outcome.status else { Issue.record("no rows from \(sql): \(outcome.status)"); return nil }
            defer { handle.dispose() }
            let page = try await handle.page(offset: 0, count: max(1, handle.rowCount))
            let rows = (0..<page.rowCount).map { row in (0..<handle.columns.count).map { page.text(row: row, column: $0) ?? "NULL" }.joined(separator: "\u{1F}") }
            return (handle.columns.map { $0.name + " " + $0.shortTypeName }, rows)
        }
        var compared = 0
        for (written, expected) in rewritten {
            var written = written.replacingOccurrences(of: "$csv", with: csv).trimmingCharacters(in: .whitespacesAndNewlines)
            var short = try #require(AskSQL.fromFirst(written, syntax: syntax))
            #expect(short == expected.replacingOccurrences(of: "$csv", with: csv).trimmingCharacters(in: .whitespacesAndNewlines))
            if written.uppercased().hasPrefix("CREATE") {
                // Each form makes its own table or view; what is in them is compared.
                for name in ["TABLE IF NOT EXISTS main.copy", "TEMP TABLE copy", "TABLE copy", "VIEW copy"] where written.contains(name + " AS") {
                    written = written.replacingOccurrences(of: name + " AS", with: name + "_w AS")
                    short = short.replacingOccurrences(of: name + " AS", with: name + "_s AS")
                    break
                }
                for statement in [written, short] {
                    if case .failed(let error) = await session.run(statement, onProgress: nil).status { Issue.record("\(statement): \(error)") }
                }
                written = "FROM copy_w ORDER BY ALL"
                short = "FROM copy_s ORDER BY ALL"
            }
            guard let first = try await result(written), let second = try await result(short) else { continue }
            #expect(first.columns == second.columns && !first.columns.isEmpty, "\(written)")
            // (Without an ORDER BY the rows come in any order: they are compared as a set of lines. With one, as they came.)
            let ordered = written.uppercased().contains("ORDER BY")
            #expect((ordered ? first.rows : first.rows.sorted()) == (ordered ? second.rows : second.rows.sorted()), "\(written)")
            #expect(!first.rows.isEmpty, "\(written)")
            if written.uppercased().hasPrefix("FROM COPY_W") {
                for name in ["copy_w", "copy_s"] {
                    for kind in ["TABLE", "VIEW"] { _ = await session.run("DROP \(kind) IF EXISTS \(name)", onProgress: nil) }
                    _ = await session.run("DROP TABLE IF EXISTS temp.\(name)", onProgress: nil)
                }
            }
            compared += 1
        }
        #expect(compared == rewritten.count)
    }

    /// run_query and propose_statement: what runs, what the rows are kept under, what a look is counted as.
    @Test func theToolsRunAndKeepTheFromFirstForm() async throws {
        let scratch = try QAScratch()
        let (window, csv) = try await ducks(scratch)
        let instance = try #require(window.instance)
        let tools = AskTools(instance: instance, session: try instance.newSession(), syntax: window.engine.syntax, policy: AskPolicy.policy(from: .standard), knowledge: nil)
        func call(_ name: String, _ sql: String, id: String = UUID().uuidString) -> ToolCall { ToolCall(id: id, name: name, arguments: ["sql": sql]) }
        let looked = await tools.call(call(ToolName.runQuery, "SELECT * FROM '\(csv)' LIMIT 3;"))
        let id = try #require(looked.resultID)
        #expect(!looked.isError && tools.rows(id)?.sql == "FROM '\(csv)' LIMIT 3" && tools.rows(id)?.handle.rowCount == 3)
        // The result says in which form the call ran, for the model to read its own call that way; nothing when it ran as written.
        #expect(looked.ranArguments == ["sql": "FROM '\(csv)' LIMIT 3;"])
        #expect((await tools.call(call(ToolName.runQuery, "SELECT a FROM t LIMIT 1"))).ranArguments == nil)
        // An error is said in the statement that ran.
        let failed = await tools.call(call(ToolName.runQuery, "SELECT * FROM t WHERE nope = 1"))
        #expect(failed.isError && failed.text.contains("LINE 1: FROM t WHERE nope = 1"), "\(failed.text)")
        // Both spellings are the same look at the same file: the third comes with the note, the fifth is not run.
        _ = await tools.call(call(ToolName.runQuery, "FROM '\(csv)' LIMIT 4"))
        let third = await tools.call(call(ToolName.runQuery, "select * from '\(csv)' limit 2"))
        #expect(third.text.contains("Note: This was your third look"), "\(third.text)")
        _ = await tools.call(call(ToolName.runQuery, "SELECT * FROM '\(csv)' LIMIT 1"))
        #expect((await tools.call(call(ToolName.runQuery, "SELECT * FROM '\(csv)' LIMIT 6"))).text.hasPrefix("Not run: you have looked at this data four times"))
        // What would change something is with the person in the same form (the step's statement is the proposal's).
        let refused = await tools.call(call(ToolName.runQuery, "CREATE TABLE deep AS SELECT * FROM '\(csv)' WHERE depth = 5", id: "c9"))
        #expect(refused.isError && tools.takeRefused("c9") == "CREATE TABLE deep AS FROM '\(csv)' WHERE depth = 5")
        let proposal = await tools.call(ToolCall(id: "c10", name: ToolName.proposeStatement, arguments: ["sql": "CREATE TABLE deep AS SELECT * FROM '\(csv)' WHERE depth = 5", "reason": "Keeps them."]))
        #expect(!proposal.isError && proposal.ranArguments == ["sql": "CREATE TABLE deep AS FROM '\(csv)' WHERE depth = 5", "reason": "Keeps them."])
        tools.disposeRemaining()

        // The step on screen says the same, and keeps what was written beside it.
        let syntax = window.engine.syntax
        let step = AskConversationModel.step(for: call(ToolName.runQuery, "SELECT * FROM t WHERE a > 3"), syntax: syntax).step
        #expect(step.sql == "FROM t WHERE a > 3" && step.written == "SELECT * FROM t WHERE a > 3")
        let proposed = AskConversationModel.step(for: call(ToolName.proposeStatement, "CREATE TABLE deep AS SELECT * FROM t"), syntax: syntax).step
        #expect(proposed.sql == "CREATE TABLE deep AS FROM t" && proposed.written == "CREATE TABLE deep AS SELECT * FROM t")
        let plain = AskConversationModel.step(for: call(ToolName.runQuery, "SELECT a FROM t"), syntax: syntax).step
        #expect(plain.sql == "SELECT a FROM t" && plain.written == nil)
        // (A credential is masked in both.)
        let secret = AskConversationModel.step(for: call(ToolName.runQuery, "SELECT * FROM read_csv('s3://b/x.csv', secret 'abc')"), syntax: syntax).step
        #expect(secret.sql == "FROM read_csv('s3://b/x.csv', secret '•••')" && secret.written == "SELECT * FROM read_csv('s3://b/x.csv', secret '•••')")
    }

    /// A turn of the tool session: the step, the result under the answer, what is kept, and what the model is told of it later.
    @Test func aTurnShowsRunsAndKeepsTheFromFirstForm() async throws {
        let scratch = try QAScratch()
        let (window, _) = try await ducks(scratch)
        let ask = window.ask
        ask.assistant = MockAssistant(library: MockModelLibrary(ready: ["slide-rule-12b"]), fallback: MockScript([
            .call(ToolName.runQuery, ["sql": "SELECT * FROM t WHERE b = 1 ORDER BY a LIMIT 4"]),
            .call(ToolName.runQuery, ["sql": "SELECT count(*) FROM t"]),
            .call(ToolName.proposeStatement, ["sql": "CREATE TABLE ones AS SELECT * FROM t WHERE b = 1", "reason": "Keeps them."]),
            .say("Here they are: {{result:r1}}"),
        ]))
        ask.knowledge = InMemoryKnowledgeSource()
        ask.usesToolSession = true
        ask.model = { MockModelLibrary.catalogue[1] }
        ask.ask("which have b = 1?")
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        #expect(turn.state == .finished, "\(turn.failure ?? "")")
        let steps = turn.steps.filter { $0.kind == .query || $0.kind == .propose }
        #expect(steps.map(\.sql) == ["FROM t WHERE b = 1 ORDER BY a LIMIT 4", "SELECT count(*) FROM t", "CREATE TABLE ones AS FROM t WHERE b = 1"])
        #expect(steps.map(\.written) == ["SELECT * FROM t WHERE b = 1 ORDER BY a LIMIT 4", nil, "CREATE TABLE ones AS SELECT * FROM t WHERE b = 1"])
        // The result under the answer (what "Open in SQL Editor" and a copy hand over) and the proposal.
        #expect(turn.dataBlocks.map(\.sql) == ["FROM t WHERE b = 1 ORDER BY a LIMIT 4"] && ask.slot(for: "r1")?.base.rowCount == 4)
        #expect(turn.proposals.map(\.sql) == ["CREATE TABLE ones AS FROM t WHERE b = 1"])
        // In a later turn the model is shown the statement as it ran.
        let replayed = turn.forHistory.steps.map { $0.arguments["sql"] ?? "" }
        #expect(replayed == ["FROM t WHERE b = 1 ORDER BY a LIMIT 4", "SELECT count(*) FROM t", "CREATE TABLE ones AS FROM t WHERE b = 1"])
        #expect(turn.forHistory.findings.first?.hasPrefix("run_query: FROM t WHERE b = 1") == true)
        // The command line's --json: `sql` is what ran, `written` the model's text, null when they are the same.
        let records = steps.map(\.jsonRecord)
        #expect(records[0]["sql"] as? String == "FROM t WHERE b = 1 ORDER BY a LIMIT 4" && records[0]["written"] as? String == "SELECT * FROM t WHERE b = 1 ORDER BY a LIMIT 4")
        #expect(records[1]["sql"] as? String == "SELECT count(*) FROM t" && records[1]["written"] is NSNull)
        #expect(JSONSerialization.isValidJSONObject(records))
    }

    /// The fixed pipeline: the draft is shown as it will run, and that is what runs.
    @Test func aDraftOfThePipelineRunsFromFirstToo() async throws {
        let scratch = try QAScratch()
        let (window, _) = try await ducks(scratch)
        let assistant = MockAssistant.demo()
        assistant.setSQLFallback(.statements(["SELECT * FROM t WHERE b = 2 ORDER BY a"]))
        let ask = window.ask
        ask.assistant = assistant
        ask.knowledge = InMemoryKnowledgeSource()
        ask.model = { MockModelLibrary.catalogue[1] }
        ask.ask("which have b = 2?")
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        #expect(turn.state == .finished && turn.pipeline == true, "\(turn.failure ?? "")")
        #expect(turn.steps.map(\.sql) == ["FROM t WHERE b = 2 ORDER BY a"] && turn.steps.map(\.written) == ["SELECT * FROM t WHERE b = 2 ORDER BY a"])
        #expect(turn.dataBlocks.map(\.sql) == ["FROM t WHERE b = 2 ORDER BY a"] && turn.dataBlocks.first?.rowCount == 6)
        #expect(turn.forFollowUp?.sql == "FROM t WHERE b = 2 ORDER BY a")
    }

    /// A conversation kept before steps had `written` is read as ever, and one with it comes back whole.
    @Test func aConversationFromBeforeIsStillRead() throws {
        let old = #"{"id":"c1","kind":"query","title":"Ran a query","sql":"SELECT * FROM t","outcome":"3 rows","isError":false,"isRepair":false,"isRunning":false,"resultID":"r1"}"#
        let step = try JSONDecoder().decode(AskStep.self, from: Data(old.utf8))
        // (What was kept is not touched: it is shown and run again as it was.)
        #expect(step.sql == "SELECT * FROM t" && step.written == nil && step.resultID == "r1")
        #expect(step.jsonRecord["written"] is NSNull)
        var new = AskStep(id: "c2", kind: .query, title: "Ran a query", sql: "FROM t")
        new.written = "SELECT * FROM t"
        let back = try JSONDecoder().decode(AskStep.self, from: JSONEncoder().encode(new))
        #expect(back == new && back.written == "SELECT * FROM t")
        var turn = AskTurn(question: "all of it?")
        turn.steps = [step, new]
        let conversation = PersistedConversation(turns: [turn])
        #expect(try JSONDecoder().decode(PersistedConversation.self, from: JSONEncoder().encode(conversation)) == conversation)
    }

    /// What a person typed is theirs: the SQL editor runs and keeps it letter for letter, a statement handed over from
    /// Ask is the text it was given, and no file outside Ask's own model-written paths names the rewrite at all.
    @Test func theEditorNeverRewritesWhatWasTyped() async throws {
        let scratch = try QAScratch()
        let (window, _) = try await ducks(scratch)
        let tab = try #require(window.selectedTab)
        let typed = "SELECT * FROM t WHERE b = 1 LIMIT 5"
        tab.text = typed
        await qaRun(window, typed)
        #expect(tab.text == typed)
        #expect(tab.history.entries.first?.sql == typed)
        let opened = window.openInEditor("SELECT * FROM t LIMIT 2")
        #expect(opened.text == "SELECT * FROM t LIMIT 2")
        // Capitals in a function's name are the person's too.
        let counted = "SELECT COUNT(*), MAX(a) FROM t WHERE b = 1"
        tab.text = counted
        await qaRun(window, counted, tab: tab)
        #expect(tab.text == counted && tab.history.entries.contains { $0.sql == counted } && !tab.history.entries.contains { $0.sql.contains("count(") }, "\(tab.history.entries.map(\.sql))")
        #expect(window.openInEditor("SELECT AVG(a) FROM t").text == "SELECT AVG(a) FROM t")

        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let allowed: Set<String> = ["Workbench/Ask/AskIdiom.swift", "Workbench/Ask/AskTools.swift", "Workbench/Ask/AskConversationModel.swift"]
        var callers: Set<String> = []
        var read = 0
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        for case let file as URL in files where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            read += 1
            if text.contains("idiomatic(") || text.contains("fromFirst(") || text.contains("lowerCaseFunctions(") { callers.insert(String(file.path.dropFirst(sources.path.count + 1))) }
        }
        #expect(read > 100 && callers == allowed, "\(callers.sorted())")
        // In the conversation's model it is called for the model's statements only: a tool call's step, a draft, the draft's run.
        let model = try String(contentsOf: sources.appendingPathComponent("Workbench/Ask/AskConversationModel.swift"), encoding: .utf8)
        #expect(model.components(separatedBy: "AskSQL.idiomatic(").count - 1 == 3 && !model.contains("fromFirst(") && !model.contains("lowerCaseFunctions("))
        let tools = try String(contentsOf: sources.appendingPathComponent("Workbench/Ask/AskTools.swift"), encoding: .utf8)
        // (In the tools: one place for the three calls that carry a statement of the model's, run_query, plot and propose_statement.)
        #expect(tools.components(separatedBy: "AskSQL.idiomatic(").count - 1 == 1 && !tools.contains("fromFirst(") && !tools.contains("lowerCaseFunctions("))
        #expect(tools.contains("case ToolName.runQuery, ToolName.plot, ToolName.proposeStatement:"))
    }
}

/// A table with a date, a macro that was created under a quoted name with capitals, and a table macro likewise.
@MainActor
private func events(_ scratch: QAScratch) async throws -> (window: DatabaseWindowModel, csv: String) {
    let (window, csv) = try await ducks(scratch)
    let session = try #require(window.selectedTab?.session)
    for statement in [
        "CREATE TABLE e AS SELECT DATE '2024-01-01' + (i * 9)::INTEGER AS d, i * 1.5 AS v, 'n' || (i % 4) AS s FROM range(30) r(i)",
        "CREATE MACRO \"MyFunc\"(x) AS x * 2 + 1",
        "CREATE MACRO \"Firsts\"(n) AS TABLE SELECT a, c FROM t ORDER BY a LIMIT n",
    ] {
        if case .failed(let error) = await session.run(statement, onProgress: nil).status { Issue.record("\(error)") }
    }
    await window.waitForCatalog()
    return (window, csv)
}

/// Written, and with the function names in lower case. `$csv` stands for the path of a small CSV file.
private let lowered: [(String, String)] = [
    ("SELECT COUNT(*) FROM t", "SELECT count(*) FROM t"),
    ("SELECT COUNT(*) FROM t;", "SELECT count(*) FROM t;"),
    ("SELECT AVG(a), SUM(a), MIN(a), MAX(a) FROM t", "SELECT avg(a), sum(a), min(a), max(a) FROM t"),
    ("SELECT DATE_TRUNC('month', d) AS month, COUNT(*) AS n FROM e GROUP BY month ORDER BY month", "SELECT date_trunc('month', d) AS month, count(*) AS n FROM e GROUP BY month ORDER BY month"),
    ("SELECT DATE_TRUNC('month', d), SUM(v) FROM e GROUP BY 1 ORDER BY 1", "SELECT date_trunc('month', d), sum(v) FROM e GROUP BY 1 ORDER BY 1"),
    ("SELECT STRFTIME(d, '%Y-%m'), COUNT(*) FROM e GROUP BY ALL ORDER BY ALL", "SELECT strftime(d, '%Y-%m'), count(*) FROM e GROUP BY ALL ORDER BY ALL"),
    ("select b, ROUND(AVG(a), 2) as mean from t group by b order by b", "select b, round(avg(a), 2) as mean from t group by b order by b"),
    ("SELECT b, COUNT(DISTINCT a) FROM t GROUP BY b ORDER BY b", "SELECT b, count(DISTINCT a) FROM t GROUP BY b ORDER BY b"),
    ("SELECT b FROM t GROUP BY b HAVING COUNT(*) > 6 ORDER BY SUM(a) DESC", "SELECT b FROM t GROUP BY b HAVING count(*) > 6 ORDER BY sum(a) DESC"),
    ("SELECT a, SUM(a) OVER (PARTITION BY b ORDER BY a), ROW_NUMBER() OVER (ORDER BY a) FROM t ORDER BY a", "SELECT a, sum(a) OVER (PARTITION BY b ORDER BY a), row_number() OVER (ORDER BY a) FROM t ORDER BY a"),
    ("SELECT MIN(a) FILTER (WHERE b = 1), ARRAY_AGG(a ORDER BY a) FROM t", "SELECT min(a) FILTER (WHERE b = 1), array_agg(a ORDER BY a) FROM t"),
    ("SELECT PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY a) FROM t", "SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY a) FROM t"),
    ("SELECT c.UPPER(), LENGTH(c) FROM t ORDER BY a LIMIT 2", "SELECT c.upper(), length(c) FROM t ORDER BY a LIMIT 2"),
    ("SELECT LEFT(c, 1), IF(a > 1, 'x', 'y') FROM t ORDER BY a LIMIT 3", "SELECT left(c, 1), if(a > 1, 'x', 'y') FROM t ORDER BY a LIMIT 3"),
    ("SELECT LIST_TRANSFORM([a, b], lambda x: ABS(x - 5)) FROM t ORDER BY a LIMIT 3", "SELECT list_transform([a, b], lambda x: abs(x - 5)) FROM t ORDER BY a LIMIT 3"),
    ("SELECT UNNEST([1, 2]) AS x, NOW() IS NOT NULL AS ok", "SELECT unnest([1, 2]) AS x, now() IS NOT NULL AS ok"),
    // Only the name: what stands around it, capitals in a string, a comment or a quoted name, and mixed case stay.
    ("SELECT UPPER(c) AS u, 'AVG(a)' AS s FROM t ORDER BY a LIMIT 2 -- SUM(a)", "SELECT upper(c) AS u, 'AVG(a)' AS s FROM t ORDER BY a LIMIT 2 -- SUM(a)"),
    ("SELECT MAX(a) AS \"MAX(a)\", Min(a), \"COUNT\"(*) FROM t", "SELECT max(a) AS \"MAX(a)\", Min(a), \"COUNT\"(*) FROM t"),
    ("SELECT CAST(MAX(a) AS DECIMAL(10,2)), TRY_CAST(MIN(c) AS INTEGER), MAX(a)::VARCHAR(20) FROM t", "SELECT CAST(max(a) AS DECIMAL(10,2)), TRY_CAST(min(c) AS INTEGER), max(a)::VARCHAR(20) FROM t"),
    ("SELECT COALESCE(MAX(a), 0), NULLIF(COUNT(*), 0) FROM t", "SELECT COALESCE(max(a), 0), NULLIF(count(*), 0) FROM t"),
    ("SELECT COUNT(*) FROM t WHERE a IN (SELECT MAX(a) FROM u) OR EXISTS (SELECT 1 FROM u WHERE d > ABS(-100))", "SELECT count(*) FROM t WHERE a IN (SELECT max(a) FROM u) OR EXISTS (SELECT 1 FROM u WHERE d > abs(-100))"),
    ("SELECT COUNT(*) FROM t JOIN u USING (a) JOIN e ON (e.v = u.d)", "SELECT count(*) FROM t JOIN u USING (a) JOIN e ON (e.v = u.d)"),
    ("WITH X(n) AS (SELECT COUNT(*) FROM t) SELECT SUM(n) FROM X", "WITH X(n) AS (SELECT count(*) FROM t) SELECT sum(n) FROM X"),
    ("FROM t SELECT COUNT(*), MAX(c)", "FROM t SELECT count(*), max(c)"),
    // Table functions, and macros a person created under a name with capitals: DuckDB finds a function whatever its case.
    ("SELECT * FROM READ_CSV('$csv') ORDER BY ALL", "SELECT * FROM read_csv('$csv') ORDER BY ALL"),
    ("FROM RANGE(3)", "FROM range(3)"),
    ("SELECT r FROM RANGE(3) AS T(r) ORDER BY r", "SELECT r FROM range(3) AS T(r) ORDER BY r"),
    ("SELECT MYFUNC(a), \"MyFunc\"(a) FROM t ORDER BY a LIMIT 3", "SELECT myfunc(a), \"MyFunc\"(a) FROM t ORDER BY a LIMIT 3"),
    ("SELECT c FROM FIRSTS(3)", "SELECT c FROM firsts(3)"),
    // The query of a statement that is more than a query.
    ("DESCRIBE SELECT COUNT(*), MAX(a) FROM t", "DESCRIBE SELECT count(*), max(a) FROM t"),
    ("SUMMARIZE SELECT MAX(a) AS most FROM t", "SUMMARIZE SELECT max(a) AS most FROM t"),
    ("CREATE TABLE copy AS SELECT b, COUNT(*) AS n, MAX(a) FROM t GROUP BY b", "CREATE TABLE copy AS SELECT b, count(*) AS n, max(a) FROM t GROUP BY b"),
    ("CREATE OR REPLACE TEMP TABLE copy AS FROM t SELECT MAX(a), MIN(c)", "CREATE OR REPLACE TEMP TABLE copy AS FROM t SELECT max(a), min(c)"),
    ("CREATE VIEW copy AS SELECT MAX(a) AS most, COUNT(*) FROM t", "CREATE VIEW copy AS SELECT max(a) AS most, count(*) FROM t"),
]

/// Left exactly as written.
private let notLowered: [String] = [
    // In lower case already, in mixed case, with a space before the parenthesis, or a quoted name.
    "SELECT count(*), avg(a) FROM t", "SELECT Count(*), Date_Trunc('month', d) FROM e", "SELECT COUNT (*) FROM t", "SELECT \"COUNT\"(*), \"MAX\"(a) FROM t",
    // What takes parentheses and is no function: casts, types, lists, subqueries, windows, joins.
    "SELECT CAST(a AS VARCHAR) FROM t", "SELECT TRY_CAST(c AS INTEGER) FROM t", "SELECT a::DECIMAL(10,2) FROM t", "SELECT CAST(a AS VARCHAR(20)) FROM t", "SELECT DECIMAL(10,2) '1.5'",
    "SELECT a FROM t WHERE a IN (1, 2)", "SELECT a FROM t WHERE a NOT IN (SELECT a FROM u)", "SELECT a FROM t WHERE EXISTS (SELECT 1)", "SELECT a FROM t WHERE a = ANY (SELECT a FROM u)",
    "SELECT a FROM t JOIN u USING (a)", "SELECT t.a FROM t JOIN u ON (t.a = u.a)", "VALUES (1), (2)", "SELECT a FROM (VALUES (1), (2)) AS V(a)", "WITH X(n) AS (SELECT 1) SELECT n FROM X",
    "SELECT a, row_number() OVER (PARTITION BY b) FROM t", "SELECT a, sum(a) OVER W FROM t WINDOW W AS (PARTITION BY b)", "SELECT min(a) FILTER (WHERE b = 1) FROM t",
    "SELECT quantile_cont(0.5) WITHIN GROUP (ORDER BY a) FROM t", "SELECT a FROM t WHERE NOT (a > 1) AND (a < 5)",
    // Constructs with a syntax of their own: keywords to DuckDB's grammar, and DuckDB names a column after them in capitals.
    "SELECT COALESCE(a, 0) FROM t", "SELECT NULLIF(a, 0) FROM t", "SELECT EXTRACT(year FROM d) FROM e", "SELECT SUBSTRING(c FROM 2) FROM t", "SELECT POSITION('n' IN c) FROM t",
    "SELECT TRIM(c) FROM t", "SELECT ROW(a, b) FROM t", "SELECT COLUMNS('a') FROM t", "SELECT b, GROUPING(b) FROM t GROUP BY b",
    // Strings, comments and quoted names.
    "SELECT 'COUNT(*)'", "SELECT 1 -- COUNT(*)", "SELECT 1 /* MAX(a) */",
    // A comment inside or before the statement: DuckDB's grammar names no function behind a comment, and the statement stays as it is.
    "SELECT /* the most */ MAX(a) FROM t", "SELECT COUNT(*) -- all of them\nFROM t", "SELECT MAX(a), /* and */ MIN(a) FROM t", "-- a look\nSELECT MAX(a) FROM t", "SELECT a AS \"MAX(a)\" FROM t", "SELECT a FROM t WHERE c = 'SUM(a)'",
    // GROUP BY is never touched.
    "SELECT b, count(*) FROM t GROUP BY b", "SELECT b, c, count(*) FROM t GROUP BY b, c ORDER BY b",
    // Statements whose query DuckDB gives no tree for.
    "COPY (SELECT MAX(a) FROM t) TO 'out.csv'", "CREATE TABLE x (a DECIMAL(10,2) DEFAULT ABS(1))", "INSERT INTO u VALUES (ABS(1), 2)", "UPDATE u SET d = ABS(d)", "CREATE MACRO M(x) AS UPPER(x)",
    // Several statements, and what DuckDB does not parse.
    "SELECT COUNT(*) FROM t; SELECT MAX(a) FROM t", "SELECT COUNT(*) FROM", "SELECT COUNT(* FROM t", "SELECT MAX(a)) FROM t", "SELECT MAX(a) FROM t WHERE c = 'never closed",
    "SELECT MAX(a) FROM t /* never closed", "", "   ", "-- COUNT(*)",
]

@Suite @MainActor struct TheModelsFunctionNames {
    @Test func functionNamesInCapitalsBecomeLowerCase() async throws {
        let scratch = try QAScratch()
        let (window, csv) = try await events(scratch)
        let syntax = window.engine.syntax
        for (written, expected) in lowered {
            let written = written.replacingOccurrences(of: "$csv", with: csv), expected = expected.replacingOccurrences(of: "$csv", with: csv)
            #expect(AskSQL.lowerCaseFunctions(written, syntax: syntax) == expected, "\(written)")
            // Once is enough: the lower-case form is left as it is.
            #expect(AskSQL.lowerCaseFunctions(expected, syntax: syntax) == nil, "\(expected)")
        }
        // With the FROM-first form, in one go: one form everywhere.
        #expect(AskSQL.idiomatic("SELECT COUNT(*) FROM t", syntax: syntax) == "SELECT count(*) FROM t")
        #expect(AskSQL.idiomatic("SELECT * FROM t WHERE a > ABS(-3) LIMIT 5", syntax: syntax) == "FROM t WHERE a > abs(-3) LIMIT 5")
        #expect(AskSQL.idiomatic("SELECT * FROM READ_CSV('\(csv)')", syntax: syntax) == "FROM read_csv('\(csv)')")
        #expect(AskSQL.idiomatic("FROM read_csv('\(csv)') LIMIT 5", syntax: syntax) == "FROM read_csv('\(csv)') LIMIT 5")
        // Without DuckDB's tokens and parser nothing is rewritten.
        #expect(AskSQL.idiomatic("SELECT COUNT(*) FROM t", syntax: nil) == "SELECT COUNT(*) FROM t")
    }

    @Test func whatIsNoFunctionNameInCapitalsIsLeftAsWritten() async throws {
        let scratch = try QAScratch()
        let (window, _) = try await events(scratch)
        let syntax = window.engine.syntax
        for written in notLowered {
            #expect(AskSQL.lowerCaseFunctions(written, syntax: syntax) == nil, "\(written)")
            #expect(AskSQL.idiomatic(written, syntax: syntax) == written, "\(written)")
        }
    }

    /// Both spellings on DuckDB itself: the same column NAMES (a column without an alias is named after the parsed
    /// expression: count_star(), avg(a), date_trunc('month', d)), the same types and the same rows.
    @Test func bothSpellingsGiveTheSameColumnsAndRows() async throws {
        let scratch = try QAScratch()
        let (window, csv) = try await events(scratch)
        let syntax = window.engine.syntax
        let session = try #require(window.instance).newSession()
        func result(_ sql: String) async throws -> (columns: [String], rows: [String])? {
            let outcome = await session.run(sql, onProgress: nil)
            guard case .result(let handle) = outcome.status else { Issue.record("no rows from \(sql): \(outcome.status)"); return nil }
            defer { handle.dispose() }
            let page = try await handle.page(offset: 0, count: max(1, handle.rowCount))
            let rows = (0..<page.rowCount).map { row in (0..<handle.columns.count).map { page.text(row: row, column: $0) ?? "NULL" }.joined(separator: "\u{1F}") }
            return (handle.columns.map { $0.name + " " + $0.shortTypeName }, rows)
        }
        var compared = 0, unnamed = 0
        for (written, expected) in lowered {
            var written = written.replacingOccurrences(of: "$csv", with: csv)
            var small = try #require(AskSQL.lowerCaseFunctions(written, syntax: syntax))
            #expect(small == expected.replacingOccurrences(of: "$csv", with: csv))
            if written.uppercased().hasPrefix("CREATE") {
                // Each form makes its own table or view; what is in them is compared (their columns are named by the statement).
                for name in ["TEMP TABLE copy", "TABLE copy", "VIEW copy"] where written.contains(name + " AS") {
                    written = written.replacingOccurrences(of: name + " AS", with: name + "_w AS")
                    small = small.replacingOccurrences(of: name + " AS", with: name + "_s AS")
                    break
                }
                for statement in [written, small] {
                    if case .failed(let error) = await session.run(statement, onProgress: nil).status { Issue.record("\(statement): \(error)") }
                }
                written = "FROM copy_w ORDER BY ALL"
                small = "FROM copy_s ORDER BY ALL"
            }
            guard let first = try await result(written), let second = try await result(small) else { continue }
            #expect(first.columns == second.columns && !first.columns.isEmpty, "\(written): \(first.columns) and \(second.columns)")
            if first.columns.contains(where: { $0.contains("(") }) { unnamed += 1 }
            // (now() is the transaction's time: each statement has its own, and the test compares what does not depend on it.)
            let ordered = written.uppercased().contains("ORDER BY")
            #expect((ordered ? first.rows : first.rows.sorted()) == (ordered ? second.rows : second.rows.sorted()), "\(written)")
            #expect(!first.rows.isEmpty, "\(written)")
            if written.uppercased().hasPrefix("FROM COPY_W") {
                for name in ["copy_w", "copy_s"] {
                    for kind in ["TABLE", "VIEW"] { _ = await session.run("DROP \(kind) IF EXISTS \(name)", onProgress: nil) }
                    _ = await session.run("DROP TABLE IF EXISTS temp.\(name)", onProgress: nil)
                }
            }
            compared += 1
        }
        // (Most of them have a column without an alias, whose name is DuckDB's.)
        #expect(compared == lowered.count && unnamed > 15)
        // The names themselves, once: DuckDB's, not the text's.
        let names = try #require(try await result("SELECT COUNT(*), AVG(v), DATE_TRUNC('month', d), MYFUNC(1) FROM e GROUP BY ALL"))
        let expected = ["count_star() ", "avg(v) ", "date_trunc('month', d) ", "myfunc(1) "]
        #expect(names.columns.count == 4 && zip(names.columns, expected).allSatisfy { $0.hasPrefix($1) }, "\(names.columns)")
    }

    /// run_query and propose_statement, the step on screen, a turn of the tool session and a draft of the pipeline.
    @Test func theLowerCaseFormRunsIsShownAndIsKept() async throws {
        let scratch = try QAScratch()
        let (window, _) = try await events(scratch)
        let instance = try #require(window.instance)
        let syntax = window.engine.syntax
        let tools = AskTools(instance: instance, session: try instance.newSession(), syntax: syntax, policy: AskPolicy.policy(from: .standard), knowledge: nil)
        func call(_ name: String, _ sql: String, id: String = UUID().uuidString) -> ToolCall { ToolCall(id: id, name: name, arguments: ["sql": sql]) }
        let counted = await tools.call(call(ToolName.runQuery, "SELECT COUNT(*) AS n, MAX(a) FROM t"))
        let id = try #require(counted.resultID)
        #expect(tools.rows(id)?.sql == "SELECT count(*) AS n, max(a) FROM t" && counted.text.contains("max(a)"), "\(counted.text)")
        // The model reads its call as it ran; with the FROM-first form, one statement.
        #expect(counted.ranArguments == ["sql": "SELECT count(*) AS n, max(a) FROM t"])
        #expect((await tools.call(call(ToolName.runQuery, "SELECT * FROM t WHERE a > ABS(-3) ORDER BY a LIMIT 2"))).ranArguments == ["sql": "FROM t WHERE a > abs(-3) ORDER BY a LIMIT 2"])
        #expect((await tools.call(call(ToolName.runQuery, "SELECT count(*), COALESCE(max(a), 0) FROM t"))).ranArguments == nil)
        // An error is said in the statement that ran.
        let failed = await tools.call(call(ToolName.runQuery, "SELECT SUM(nope) FROM t"))
        #expect(failed.isError && failed.text.contains("LINE 1: SELECT sum(nope) FROM t"), "\(failed.text)")
        let proposal = await tools.call(call(ToolName.proposeStatement, "CREATE TABLE per_b AS SELECT b, COUNT(*) AS n FROM t GROUP BY b"))
        #expect(!proposal.isError && proposal.ranArguments == ["sql": "CREATE TABLE per_b AS SELECT b, count(*) AS n FROM t GROUP BY b"])
        tools.disposeRemaining()

        let step = AskConversationModel.step(for: call(ToolName.runQuery, "SELECT COUNT(*) FROM t WHERE c <> 'MAX(a)'"), syntax: syntax).step
        #expect(step.sql == "SELECT count(*) FROM t WHERE c <> 'MAX(a)'" && step.written == "SELECT COUNT(*) FROM t WHERE c <> 'MAX(a)'")
        let plain = AskConversationModel.step(for: call(ToolName.runQuery, "SELECT count(*) FROM t"), syntax: syntax).step
        #expect(plain.sql == "SELECT count(*) FROM t" && plain.written == nil)
        #expect(AskConversationModel.step(for: call(ToolName.runQuery, "SELECT COUNT(*) FROM t")).step.written == nil)

        // A turn of the tool session.
        let ask = window.ask
        ask.assistant = MockAssistant(library: MockModelLibrary(ready: ["slide-rule-12b"]), fallback: MockScript([
            .call(ToolName.runQuery, ["sql": "SELECT b, COUNT(*) AS n, AVG(a) FROM t GROUP BY b ORDER BY b"]),
            .call(ToolName.runQuery, ["sql": "SELECT * FROM t WHERE a = (SELECT MAX(a) FROM t)"]),
            .call(ToolName.proposeStatement, ["sql": "CREATE VIEW per_b AS SELECT b, COUNT(*) AS n FROM t GROUP BY b", "reason": "Keeps them."]),
            .say("Here they are: {{result:r1}}"),
        ]))
        ask.knowledge = InMemoryKnowledgeSource()
        ask.usesToolSession = true
        ask.model = { MockModelLibrary.catalogue[1] }
        ask.ask("how many per b?")
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        #expect(turn.state == .finished, "\(turn.failure ?? "")")
        let steps = turn.steps.filter { $0.kind == .query || $0.kind == .propose }
        let ran = ["SELECT b, count(*) AS n, avg(a) FROM t GROUP BY b ORDER BY b", "FROM t WHERE a = (SELECT max(a) FROM t)", "CREATE VIEW per_b AS SELECT b, count(*) AS n FROM t GROUP BY b"]
        #expect(steps.map(\.sql) == ran)
        #expect(steps.map(\.written) == ["SELECT b, COUNT(*) AS n, AVG(a) FROM t GROUP BY b ORDER BY b", "SELECT * FROM t WHERE a = (SELECT MAX(a) FROM t)", "CREATE VIEW per_b AS SELECT b, COUNT(*) AS n FROM t GROUP BY b"])
        #expect(turn.dataBlocks.map(\.sql) == [ran[0]] && ask.slot(for: "r1")?.base.rowCount == 3 && turn.proposals.map(\.sql) == [ran[2]])
        // A later turn replays the statements as they ran; --json keeps the model's own text beside them.
        #expect(turn.forHistory.steps.map { $0.arguments["sql"] ?? "" } == ran)
        #expect(steps[0].jsonRecord["sql"] as? String == ran[0] && steps[0].jsonRecord["written"] as? String == "SELECT b, COUNT(*) AS n, AVG(a) FROM t GROUP BY b ORDER BY b")
    }

    @Test func aDraftOfThePipelineRunsInLowerCaseToo() async throws {
        let scratch = try QAScratch()
        let (window, _) = try await events(scratch)
        let assistant = MockAssistant.demo()
        assistant.setSQLFallback(.statements(["SELECT b, COUNT(*) AS n FROM t GROUP BY b ORDER BY b"]))
        let ask = window.ask
        ask.assistant = assistant
        ask.knowledge = InMemoryKnowledgeSource()
        ask.model = { MockModelLibrary.catalogue[1] }
        ask.ask("how many per b?")
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        #expect(turn.state == .finished && turn.pipeline == true, "\(turn.failure ?? "")")
        #expect(turn.steps.map(\.sql) == ["SELECT b, count(*) AS n FROM t GROUP BY b ORDER BY b"] && turn.steps.map(\.written) == ["SELECT b, COUNT(*) AS n FROM t GROUP BY b ORDER BY b"])
        #expect(turn.dataBlocks.map(\.sql) == ["SELECT b, count(*) AS n FROM t GROUP BY b ORDER BY b"] && turn.dataBlocks.first?.rowCount == 3)
    }
}
