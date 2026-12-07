// Looking again and again at the same data has an end (evaluation).
import Assistant
import DuckDBEngine
import Foundation
import Testing
@testable import Workbench

@Suite @MainActor struct LookingAgainAndAgain {
    @Test func whatIsALook() {
        for sql in ["DESCRIBE FROM 'a.csv'", "FROM 'a.csv' LIMIT 5", "SELECT column_name FROM (SUMMARIZE FROM 'a.csv') WHERE column_name LIKE '%Age%'", "SELECT DISTINCT a, b FROM t LIMIT 5",
                    "SELECT * FROM (SELECT * FROM 'a.csv' LIMIT 1)", "summarize t"] { #expect(AskLooks.isLook(sql), "\(sql)") }
        for sql in ["SELECT count(*) FROM 'a.csv'", "SELECT DISTINCT status FROM t", "SELECT a FROM t WHERE b = 'limit 5' LIMIT 5", "SELECT a, sum(b) FROM t GROUP BY a LIMIT 5",
                    "SELECT a FROM t ORDER BY b DESC", "SELECT * FROM a JOIN b USING (id) LIMIT 5"] { #expect(!AskLooks.isLook(sql), "\(sql)") }
        #expect(AskLooks.source(of: "FROM '~/d/a.csv' LIMIT 5", home: "/h") == "/h/d/a.csv")
        #expect(AskLooks.source(of: "SELECT x FROM (SUMMARIZE FROM '~/d/a.csv')", home: "/h") == "/h/d/a.csv")
        #expect(AskLooks.source(of: "SELECT DISTINCT a FROM main.trips LIMIT 5", home: "/h") == "main.trips")
    }

    @Test func theThirdLookComesWithTheQuestionAndTheFifthIsNotRun() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let instance = try #require(window.instance)
        let file = scratch.file("items.csv"), other = scratch.file("other.csv")
        try Data("orderkey,partkey,quantity\n1,10,5\n1,11,2\n2,10,1\n".utf8).write(to: file)
        try Data("a,b\n1,2\n".utf8).write(to: other)
        let tools = AskTools(instance: instance, session: try instance.newSession(), syntax: window.engine.syntax, policy: AskPolicy.policy(from: .standard), knowledge: nil)
        func run(_ sql: String) -> ToolCall { ToolCall(id: UUID().uuidString, name: ToolName.runQuery, arguments: ["sql": sql]) }
        let first = await tools.call(run("DESCRIBE FROM '\(file.path)'"))
        let second = await tools.call(run("FROM '\(file.path)' LIMIT 5"))
        #expect(!first.isError && !second.isError && !first.text.contains("Note:") && !second.text.contains("Note:"))
        // A statement that counts is no look, and a look that fails is not counted.
        #expect(!(await tools.call(run("SELECT count(DISTINCT orderkey) FROM '\(file.path)'"))).text.contains("Note:"))
        #expect((await tools.call(run("SELECT customer FROM '\(file.path)' LIMIT 5"))).isError)
        let third = await tools.call(run("SELECT DISTINCT orderkey FROM '\(file.path)' LIMIT 5"))
        #expect(!third.isError && third.text.contains("\nNote: This was your third look at the same data"), "\(third.text)")
        let fourth = await tools.call(run("SELECT DISTINCT orderkey, partkey FROM '\(file.path)' LIMIT 5"))
        #expect(!fourth.isError && !fourth.text.contains("Note:"))
        let fifth = await tools.call(run("SELECT * FROM '\(file.path)' LIMIT 1"))
        #expect(fifth.isError && fifth.resultID == nil && fifth.text.hasPrefix("Not run: you have looked at this data four times already"), "\(fifth.text)")
        // Another file is looked at as ever, and the first one is still counted and filtered.
        #expect(!(await tools.call(run("FROM '\(other.path)' LIMIT 5"))).isError)
        #expect(!(await tools.call(run("SELECT sum(quantity) FROM '\(file.path)' WHERE orderkey = 1"))).isError)
        tools.disposeRemaining()
    }
}
