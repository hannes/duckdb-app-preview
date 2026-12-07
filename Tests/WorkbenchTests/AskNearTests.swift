// A refined repeat is one step, not two (AskNear.swift): which statement refines an earlier one, and that the list
// of what was done shows the later of the two while the turn, its results and the command line's record keep both.
import Assistant
import DuckDBEngine
import Foundation
import Testing
@testable import Workbench

@Suite @MainActor struct ARefinedRepeatIsOneStep {
    private static let first = "SELECT species, avg(bill_length_mm) AS bill, avg(bill_depth_mm) AS depth, corr(bill_length_mm, bill_depth_mm) AS r FROM birds GROUP BY species"

    @Test func aStatementRefinesAnEarlierOneWhenItReadsTheSameRowsAndHoldsAllItsColumns() async throws {
        let scratch = try QAScratch()
        let syntax = try await scratch.window().engine.syntax
        func refines(_ later: String, _ earlier: String = Self.first) -> Bool { AskNear.refines(later, earlier, syntax: syntax) }
        // The same once more with a column added (other letters in the keywords, other white space, a comment, a semicolon).
        #expect(refines("select species, avg(bill_length_mm) as bill, avg(bill_depth_mm) as depth, corr(bill_length_mm, bill_depth_mm) as r,\n  count(*) AS n -- how many\nfrom birds group by species;"))
        // The same list (also in another order), with another order and cut of the rows.
        #expect(refines(Self.first) && refines(Self.first + " ORDER BY bill DESC LIMIT 3"))
        #expect(refines("SELECT avg(bill_depth_mm) AS depth, species, corr(bill_length_mm, bill_depth_mm) AS r, avg(bill_length_mm) AS bill FROM birds GROUP BY species ORDER BY 1"))
        #expect(refines("SELECT a, b, c FROM t WHERE a > 1 ORDER BY b LIMIT 5 OFFSET 2", "SELECT a, b FROM t WHERE a > 1 ORDER BY a LIMIT 10"))
        // Fewer columns, or one of them under another name or as another expression.
        #expect(!refines("SELECT species, avg(bill_length_mm) AS bill FROM birds GROUP BY species"))
        #expect(!refines(Self.first.replacingOccurrences(of: "AS r", with: "AS correlation") + " ORDER BY species"))
        #expect(!refines("SELECT a + 1 AS x, b FROM t", "SELECT a + 2 AS x FROM t"))
        // Other rows: another WHERE, another GROUP BY, another HAVING, another table, another value in a string.
        #expect(!refines("SELECT a, b, c FROM t WHERE a > 2", "SELECT a, b FROM t WHERE a > 1") && !refines("SELECT a, b FROM t WHERE a > 1", "SELECT a FROM t"))
        #expect(!refines("SELECT species, island, count(*) AS n FROM birds GROUP BY species, island", "SELECT species, count(*) AS n FROM birds GROUP BY species"))
        #expect(!refines("SELECT b, count(*) AS n, sum(a) AS s FROM t GROUP BY b HAVING count(*) > 2", "SELECT b, count(*) AS n FROM t GROUP BY b HAVING count(*) > 1"))
        #expect(!refines("SELECT a, b FROM u", "SELECT a FROM t") && !refines("SELECT a, b FROM t WHERE c = 'Adelie'", "SELECT a FROM t WHERE c = 'adelie'"))
        // A column may be called offset: it is part of the rows, not of the cut.
        #expect(!refines("SELECT a, b FROM t WHERE offset > 7", "SELECT a FROM t WHERE offset > 5") && refines("SELECT a, b FROM t WHERE offset > 5", "SELECT a FROM t WHERE offset > 5"))
        // Subqueries and WITH clauses are part of what is compared; a statement around the earlier one is another statement.
        #expect(refines("SELECT b, n, n * 2 AS twice FROM (SELECT b, count(*) AS n FROM t GROUP BY b) WHERE n > 1", "SELECT b, n FROM (SELECT b, count(*) AS n FROM t GROUP BY b) WHERE n > 1 LIMIT 5"))
        #expect(!refines("SELECT b, n, 1 AS one FROM (SELECT b, count(*) AS n FROM t WHERE a > 3 GROUP BY b)", "SELECT b, n FROM (SELECT b, count(*) AS n FROM t GROUP BY b)"))
        #expect(!refines("SELECT * FROM (SELECT a FROM t) WHERE a > 1", "SELECT a FROM t"))
        #expect(refines("WITH x AS (SELECT a, b FROM t) SELECT a, b, a + b AS s FROM x", "WITH x AS (SELECT a, b FROM t) SELECT a, b FROM x"))
        #expect(!refines("WITH x AS (SELECT a, b FROM t WHERE a > 1) SELECT a, b FROM x", "WITH x AS (SELECT a, b FROM t) SELECT a FROM x"))
        #expect(refines("SELECT a, (SELECT max(d) FROM u) AS top FROM t", "SELECT a FROM t") && !refines("SELECT a, (SELECT max(d) FROM u) AS top FROM t", "SELECT a, (SELECT min(d) FROM u) AS top FROM t"))
        // Where the select list itself decides the rows: DISTINCT, GROUP BY ALL (a column more is another grouping; an aggregate more is not), GROUP BY 1.
        #expect(!refines("SELECT DISTINCT a, b FROM t", "SELECT DISTINCT a FROM t") && refines("SELECT DISTINCT a, b FROM t ORDER BY a", "SELECT DISTINCT b, a FROM t") && !refines("SELECT DISTINCT a FROM t", "SELECT a FROM t")
                && !refines("SELECT DISTINCT ON (a) a, b FROM t", "SELECT DISTINCT ON (a) a, b FROM t"))
        #expect(refines("SELECT b, avg(a) AS mean, count(*) AS n, round(max(a), 1) top FROM t GROUP BY ALL", "SELECT b, avg(a) AS mean FROM t GROUP BY ALL"))
        #expect(!refines("SELECT b, c, avg(a) AS mean FROM t GROUP BY ALL", "SELECT b, avg(a) AS mean FROM t GROUP BY ALL") && !refines("SELECT b, avg(a) AS mean, c || 'x' AS d FROM t GROUP BY ALL", "SELECT b, avg(a) AS mean FROM t GROUP BY ALL"))
        #expect(!refines("SELECT b, avg(a) AS mean, a - avg(a) AS off FROM t GROUP BY ALL", "SELECT b, avg(a) AS mean FROM t GROUP BY ALL"))
        #expect(refines("SELECT b, avg(a) AS mean, count(*) AS n FROM t GROUP BY 1", "SELECT b, avg(a) AS mean FROM t GROUP BY 1") && !refines("SELECT count(*) AS n, b, avg(a) AS mean FROM t GROUP BY 1", "SELECT b, avg(a) AS mean FROM t GROUP BY 1"))
        // A statement without a select list has the one item *.
        #expect(refines("FROM t LIMIT 20", "FROM t LIMIT 5") && refines("SELECT *, a + b AS s FROM t WHERE a > 1", "SELECT * FROM t WHERE a > 1") && !refines("FROM t WHERE a > 1", "FROM t") && !refines("SELECT a FROM t", "FROM t"))
        // What is not split cleanly is no refinement: set operations, two statements, parentheses that do not close, other kinds of statement.
        #expect(!refines("SELECT a, b FROM t UNION ALL SELECT a, b FROM u", "SELECT a FROM t UNION ALL SELECT a FROM u") && !refines("SELECT a FROM t; SELECT a, b FROM t", "SELECT a FROM t"))
        #expect(!refines("SELECT a, (b FROM t", "SELECT a FROM t") && !refines("DESCRIBE t", "DESCRIBE t") && !refines("FROM t SELECT a, b", "FROM t SELECT a") && !refines("", ""))
    }

    private func step(_ id: String, _ sql: String, result: String? = nil, error: Bool = false, seen: String? = nil) -> AskStep {
        var step = AskStep(id: id, kind: .query, title: "Ran a query", sql: sql)
        step.resultID = result
        step.isError = error
        step.seen = seen ?? result.map { "Result \($0): 3 rows." }
        step.outcome = result == nil ? seen : "3 rows"
        return step
    }

    @Test func theListShowsTheLaterOfTheTwoAndTheTurnKeepsBoth() async throws {
        let scratch = try QAScratch()
        let syntax = try await scratch.window().engine.syntax
        let more = Self.first.replacingOccurrences(of: " FROM", with: ", count(*) AS n FROM")
        var turn = AskTurn(question: "how do bill length and depth go together?")
        turn.steps = [step("look", "FROM birds LIMIT 5", result: "r1"), step("a", Self.first, result: "r2"), step("b", more, result: "r3")]
        turn.noteRefinements(by: "a", syntax: syntax)
        #expect(turn.logSteps.map(\.id) == ["look", "a", "b"])
        turn.noteRefinements(by: "b", syntax: syntax)
        #expect(turn.logSteps.map(\.id) == ["look", "b"] && turn.steps.map(\.refinedBy) == [nil, "b", nil])
        #expect(turn.traceSummary == "Ran 2 queries" && turn.failedAttemptsNote == nil && turn.listedSteps(withFailedAttempts: true).map(\.id) == ["look", "b"])
        // The turn keeps both: its steps with their results, what a later turn is told, and the record of --json, which says which one was refined.
        #expect(turn.steps.map(\.resultID) == ["r1", "r2", "r3"] && turn.forHistory.steps.count == 3 && turn.forHistory.findings.count == 3)
        let records = turn.steps.map(\.jsonRecord)
        #expect(records.count == 3 && records.map { $0["superseded"] as? Bool } == [false, true, false] && JSONSerialization.isValidJSONObject(records))
        // It is kept with the conversation, and a conversation from before is read as it was.
        #expect(try JSONDecoder().decode(AskTurn.self, from: JSONEncoder().encode(turn)).logSteps.map(\.id) == ["look", "b"])
        let old = #"{"id":"c1","kind":"query","title":"Ran a query","sql":"SELECT a FROM t","isError":false,"isRepair":false,"isRunning":false,"resultID":"r1"}"#
        #expect(try JSONDecoder().decode(AskStep.self, from: Data(old.utf8)).refinedBy == nil)

        // A first statement that failed is not one that was refined: it is an attempt that failed, as before. Nor is one that was not run.
        var failed = AskTurn(question: "q")
        failed.steps = [step("a", Self.first, error: true, seen: "Binder Error: no such column"), step("b", more, result: "r1"),
                        step("c", more, seen: "You already ran exactly this statement. It returned:\nResult r1: 3 rows."), step("d", more + " ORDER BY n", error: true, seen: "Binder Error")]
        for id in ["a", "b", "c", "d"] { failed.noteRefinements(by: id, syntax: syntax) }
        #expect(failed.steps.allSatisfy { $0.refinedBy == nil } && failed.logSteps.map(\.id) == ["b"] && failed.failedAttempts.map(\.id) == ["a", "c", "d"])
        // Three in a row: the last one stands. A statement over other rows between them stays.
        var chain = AskTurn(question: "q")
        chain.steps = [step("a", "SELECT a FROM t WHERE a > 1", result: "r1"), step("x", "SELECT a FROM t WHERE a > 2", result: "r2"),
                       step("b", "SELECT a, b FROM t WHERE a > 1", result: "r3"), step("c", "SELECT a, b, c FROM t WHERE a > 1 ORDER BY c", result: "r4")]
        for id in ["a", "x", "b", "c"] { chain.noteRefinements(by: id, syntax: syntax) }
        #expect(chain.logSteps.map(\.id) == ["x", "c"] && chain.steps.map(\.refinedBy) == ["b", nil, "c", nil])
    }

    /// A turn of the tool session on DuckDB: both statements run, the list shows the second, and a result of the first that the answer names is still there.
    @Test func aTurnListsTheRefinedStatementOnceAndBothResultsAreStillThere() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let session = try #require(window.selectedTab?.session)
        if case .failed(let error) = await session.run("CREATE TABLE t AS SELECT i AS a, i % 3 AS b FROM range(20) r(i)", onProgress: nil).status { Issue.record("\(error)") }
        await window.waitForCatalog()
        let ask = window.ask
        ask.assistant = MockAssistant(library: MockModelLibrary(ready: ["slide-rule-12b"]), fallback: MockScript([
            .call(ToolName.runQuery, ["sql": "SELECT b, avg(a) AS mean FROM t GROUP BY b ORDER BY b"]),
            .call(ToolName.runQuery, ["sql": "SELECT b, avg(a) AS mean, count(*) AS n FROM t GROUP BY b ORDER BY b"]),
            .say("First {{result:r1}} and with the counts {{result:r2}}"),
        ]))
        ask.knowledge = InMemoryKnowledgeSource()
        ask.usesToolSession = true
        ask.model = { MockModelLibrary.catalogue[1] }
        ask.ask("the mean of a by b?")
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        #expect(turn.state == .finished, "\(turn.failure ?? "")")
        let queries = turn.steps.filter { $0.kind == .query }
        #expect(queries.count == 2 && queries.allSatisfy { !$0.isError } && queries[0].refinedBy == queries[1].id && queries[1].refinedBy == nil, "\(queries)")
        #expect(turn.logSteps.filter { $0.kind == .query }.map(\.sql) == ["SELECT b, avg(a) AS mean, count(*) AS n FROM t GROUP BY b ORDER BY b"] && turn.traceSummary == "Ran 1 query")
        #expect(turn.dataBlocks.map(\.id) == ["r1", "r2"] && ask.slot(for: "r1")?.base.columns.count == 2 && ask.slot(for: "r2")?.base.columns.count == 3)
        #expect(turn.steps.map(\.jsonRecord).filter { $0["kind"] as? String == "query" }.map { $0["superseded"] as? Bool } == [true, false])
    }
}
