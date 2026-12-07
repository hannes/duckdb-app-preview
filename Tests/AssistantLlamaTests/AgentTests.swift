// The agent loop against the stand-in for the helper: a tool call and its result go back
// and forth as the model's template wants them, an error is a result the model repairs
// from, and the loop is held: a statement is never run twice, the steps are capped, and at
// the end the model must answer without tools and the answer says it was stopped. The
// conversation is replayed as it happened; old turns are compacted to their summaries.
import Assistant
@testable import AssistantLlama
import Foundation
import Testing

private func ask(_ question: String = "How many ducks?", history: [ConversationTurn] = [], steps: Int = 8) -> AskRequest {
    AskRequest(model: "test", question: question, history: history, brief: "the app's brief", context: "Database \"memory\": 1 table.\n\nmain.ducks (table)\n  id BIGINT", maxToolCalls: steps)
}

@Suite struct TheAgentLoop {
    @Test func theModelRunsAStatementReadsTheResultAndAnswers() async throws {
        let rig = try Rig(answers: [call("SELECT count(*) AS n FROM ducks", say: "Let me count."), "There are 42 ducks."])
        let tools = ScriptedTools(["SELECT count(*) AS n FROM ducks": ToolResult(text: "Result r1: 1 row.\nn (BIGINT)\n42", resultID: "r1")])
        let events = await rig.events(ask(), tools: tools).filter { !$0.isStatus }
        let made = ToolCall(id: "c1", name: ToolName.runQuery, arguments: ["sql": "SELECT count(*) AS n FROM ducks"])
        #expect(events.dropLast() == [.thinking("Let me count."), .toolCall(made), .toolResult(id: "c1", ToolResult(text: "Result r1: 1 row.\nn (BIGINT)\n42", resultID: "r1")), .text("There are 42 ducks.")])
        guard case .finished(let usage) = events.last else { Issue.record("\(events)"); return }
        #expect(usage.promptTokens == 200 && usage.answerTokens > 10)
        #expect(tools.calls == [made])
        // What the helper was sent: the method, the cheat-sheet and what there is as the system message; only the two tools; one call a step.
        let first = try #require(rig.requests.first)
        let system = try #require(rig.rawMessages(0).first?["content"] as? String)
        #expect(system.hasPrefix("You are a careful data analyst") && system.contains("glob lists FILES") && system.contains("GROUP BY ALL") && system.hasSuffix("main.ducks (table)\n  id BIGINT"))
        let names = (first["tools"] as? [[String: Any]] ?? []).compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
        #expect(names == [ToolName.runQuery, ToolName.proposeStatement] && first["parallel_tool_calls"] as? Bool == false && first["grammar"] == nil)
        // The second request carries the call and its result, appended.
        let second = rig.rawMessages(1)
        #expect(second.map { $0["role"] as? String } == ["system", "user", "assistant", "tool"])
        #expect(second[0]["content"] as? String == system && second[3]["tool_call_id"] as? String == "c1" && (second[3]["content"] as? String)?.hasSuffix("42") == true)
        let sent = try #require(((second[2]["tool_calls"] as? [[String: Any]])?.first?["function"] as? [String: Any])?["arguments"] as? String)
        #expect(sent.contains("SELECT count(*) AS n FROM ducks"))
        #expect(rig.assistant.prefersToolSession && rig.assistant.supportsToolSession)
        await rig.close()
    }

    @Test func anErrorIsAResultTheModelRepairsFrom() async throws {
        let rig = try Rig(answers: [call("SELECT nope FROM ducks"), call("SELECT id FROM ducks"), "Done."])
        let refusal = ToolResult(text: "Binder Error: Referenced column \"nope\" not found\n\nLINE 1: SELECT nope FROM ducks\n               ^", isError: true)
        let tools = ScriptedTools(["SELECT nope FROM ducks": refusal])
        let events = await rig.events(ask(), tools: tools)
        #expect(events.contains(.toolResult(id: "c1", refusal)) && events.compactMap(\.said) == ["Done."])
        #expect(tools.calls.map { $0.arguments["sql"] } == ["SELECT nope FROM ducks", "SELECT id FROM ducks"])
        #expect((rig.rawMessages(1).last?["content"] as? String)?.contains("LINE 1: SELECT nope") == true)
        await rig.close()
    }

    @Test func aStatementIsNotRunTwiceAndAskingForItAgainAndAgainEndsTheLoop() async throws {
        // A repetition is dropped and written again twice (sampled: 0.7, then 1.0) before the model is told; the fourth time
        // it asks for a result it has, it must answer.
        let rig = try Rig(answers: [call("SELECT 1"), call("select 1;"), call("SELECT  1"), call("SELECT 1"), call("select 1"), "I only know that it is 1."])
        let tools = ScriptedTools()
        let events = await rig.events(ask(), tools: tools)
        #expect(tools.calls.count == 1)
        #expect(rig.requests.count == 6)
        #expect(rig.requests.map { $0["temperature"] as? Double } == [0, 0, 0.7, 1.0, 0.7, 0])
        // What was dropped is not in the conversation: the two new tries see what the first repetition saw.
        #expect(rig.rawMessages(2).count == rig.rawMessages(1).count && rig.rawMessages(3).count == rig.rawMessages(1).count)
        let results = events.compactMap { event -> String? in if case .toolResult(_, let result) = event { return result.text } else { return nil } }
        #expect(results.count == 2 && results[1].hasPrefix("You already ran exactly this statement. It returned:\nResult r1: 1 row."))
        #expect(events.compactMap(\.said) == ["I only know that it is 1.\n\nStopped: the same statement was tried again and again."])
        // The last request: no more tools, and the model is told to answer.
        let last = try #require(rig.requests.last)
        #expect(last["tool_choice"] as? String == "none" && (rig.rawMessages(5).last?["content"] as? String)?.hasPrefix("Stop here") == true)
        guard case .finished = events.last else { Issue.record("\(events)"); return }
        await rig.close()
        // A statement that FAILED and is written again is not "asking for what it has": the second time the model is told ends the loop.
        let failing = ToolResult(text: "Parser Error: syntax error", isError: true)
        let stuck = try Rig(answers: [call("SELEC 1"), call("SELEC 1"), call("SELEC 1"), call("SELEC 1"), call("SELEC 1"), call("SELEC 1"), call("SELEC 1"), "It does not parse."])
        let broken = ScriptedTools(["SELEC 1": failing])
        let ended = await stuck.events(ask(), tools: broken)
        #expect(broken.calls.count == 1 && stuck.requests.count == 8)
        #expect(ended.compactMap(\.said) == ["It does not parse.\n\nStopped: the same statement was tried again and again."])
        await stuck.close()
    }

    @Test func aRepetitionThatIsWrittenAnewCostsNoStepAndLeavesNoTrace() async throws {
        let rig = try Rig(answers: [call("SELECT 1"), call("SELECT 1"), call("SELECT 2"), "It is 1, then 2."])
        let tools = ScriptedTools()
        let events = await rig.events(ask(), tools: tools)
        #expect(tools.calls.map { $0.arguments["sql"] } == ["SELECT 1", "SELECT 2"])
        let results = events.compactMap { event -> String? in if case .toolResult(_, let result) = event { return result.text } else { return nil } }
        #expect(results.count == 2 && !results.contains { $0.hasPrefix("You already ran") })
        #expect(events.compactMap(\.said) == ["It is 1, then 2."])
        await rig.close()
    }

    /// A statement the app ran in another form than it was written (a bare SELECT * FROM, FROM-first) stands in the
    /// conversation as it ran: the model reads its own call that way in the same turn, as a later turn replays it.
    @Test func theModelReadsItsOwnCallAsTheAppRanIt() async throws {
        let rig = try Rig(answers: [call("SELECT * FROM ducks LIMIT 5", say: "A look."), call("SELECT count(*) AS n FROM ducks"), "There are 42 ducks."])
        let tools = ScriptedTools(ran: ["SELECT * FROM ducks LIMIT 5": "FROM ducks LIMIT 5"])
        let events = await rig.events(ask(), tools: tools).filter { !$0.isStatus }
        func sent(_ request: Int, _ message: Int) -> (content: String?, arguments: [String: String]?) {
            let message = rig.rawMessages(request)[message]
            let text = ((message["tool_calls"] as? [[String: Any]])?.first?["function"] as? [String: Any])?["arguments"] as? String
            return (message["content"] as? String, text.flatMap(LlamaAgentPrompt.arguments))
        }
        // The second request: the same messages as the first, then the call as it ran (what the model said with it stays) and its result.
        #expect(rig.rawMessages(1).map { $0["role"] as? String } == ["system", "user", "assistant", "tool"])
        #expect(sent(1, 2).arguments == ["sql": "FROM ducks LIMIT 5"] && sent(1, 2).content == "A look.")
        #expect(rig.rawMessages(1)[3]["tool_call_id"] as? String == "c1")
        // It stays that way, and a call that ran as written is kept as written.
        #expect(sent(2, 2).arguments == ["sql": "FROM ducks LIMIT 5"] && sent(2, 4).arguments == ["sql": "SELECT count(*) AS n FROM ducks"])
        #expect(!rig.requests.contains { "\($0["messages"] ?? "")".contains("SELECT * FROM") })
        // The app is told what the model wrote (the step keeps it as `written`), and is asked to run that.
        let written = ToolCall(id: "c1", name: ToolName.runQuery, arguments: ["sql": "SELECT * FROM ducks LIMIT 5"])
        #expect(events.contains(.toolCall(written)) && tools.calls.first == written)
        #expect(events.compactMap(\.said) == ["There are 42 ducks."])
        await rig.close()
    }

    @Test func aStatementWrittenInTheFormItRanInIsTheSameStatement() async throws {
        // Written as it ran, and as it was first written: both are the statement that ran. Dropped and sampled again, like any repetition.
        let rig = try Rig(answers: [call("SELECT * FROM ducks LIMIT 5"), call("FROM ducks LIMIT 5"), call("select * from ducks limit 3;"), call("SELECT 2"), "Five ducks, and 2."])
        let tools = ScriptedTools(ran: ["SELECT * FROM ducks LIMIT 5": "FROM ducks LIMIT 5"])
        let events = await rig.events(ask(), tools: tools)
        #expect(tools.calls.map { $0.arguments["sql"] } == ["SELECT * FROM ducks LIMIT 5", "SELECT 2"])
        #expect(rig.requests.map { $0["temperature"] as? Double } == [0, 0, 0.7, 1.0, 0])
        #expect(rig.rawMessages(2).count == rig.rawMessages(1).count && rig.rawMessages(3).count == rig.rawMessages(1).count)
        #expect(events.compactMap(\.said) == ["Five ducks, and 2."])
        await rig.close()
        // When the new tries bring it again, the model is told, with what the statement returned.
        let stuck = try Rig(answers: [call("SELECT * FROM ducks LIMIT 5"), call("FROM ducks LIMIT 5"), call("FROM ducks LIMIT 5"), call("FROM ducks LIMIT 4"), "Five ducks."])
        let again = ScriptedTools(ran: ["SELECT * FROM ducks LIMIT 5": "FROM ducks LIMIT 5"])
        let told = await stuck.events(ask(), tools: again)
        #expect(again.calls.count == 1)
        let results = told.compactMap { event -> String? in if case .toolResult(_, let result) = event { return result.text } else { return nil } }
        #expect(results.count == 2 && results[1].hasPrefix("You already ran exactly this statement. It returned:\nResult r1: 1 row."))
        await stuck.close()
        // A call that ran as written has one key, as before.
        let plain = ToolCall(id: "c1", name: ToolName.runQuery, arguments: ["sql": "SELECT * FROM ducks LIMIT 5"]), short = ToolCall(id: "c2", name: ToolName.runQuery, arguments: ["sql": "FROM ducks LIMIT 5"])
        #expect(LlamaAgentPrompt.key(plain) != LlamaAgentPrompt.key(short))
    }

    /// evaluation: "create a view ..." was answered with "I cannot create views" twice, and nothing was proposed.
    @Test func aRequestForAChangeThatIsAnsweredWithICannotBecomesAProposal() async throws {
        let view = "CREATE VIEW monthly AS SELECT month, sum(revenue) FROM sales GROUP BY month"
        let shown = ToolResult(text: "The statement is shown to the person with a Run button. It has NOT been run; do not say that it was.")
        // The generation after the note is the statement itself, written under a grammar and without the tools; the app proposes it.
        let rig = try Rig(answers: [call("SELECT 1"), "I cannot create views: I can only read.", view + ";", "The view is proposed; it waits for you to run it."])
        let tools = ScriptedTools([view + ";": shown])
        let events = await rig.events(ask("create a view with the monthly revenue"), tools: tools)
        #expect(tools.calls.map(\.name) == [ToolName.runQuery, ToolName.proposeStatement] && tools.calls.last?.arguments["sql"] == view + ";")
        #expect(rig.requests.map { $0["grammar"] != nil } == [false, false, true, false] && rig.requests.map { $0["tools"] != nil } == [true, true, false, true])
        #expect((rig.rawMessages(2).last?["content"] as? String)?.hasPrefix("The person asked for a change.") == true)
        #expect(events.compactMap(\.said) == ["The view is proposed; it waits for you to run it."])
        await rig.close()
        // The same when the first answer claimed the change (the note is then the one about claims).
        let claimed = try Rig(answers: [call("SELECT 1"), "I've created a view with the monthly revenue.", view, "Proposed."])
        let again = ScriptedTools([view: shown])
        _ = await claimed.events(ask("create a view with the monthly revenue"), tools: again)
        #expect(claimed.requests.map { $0["grammar"] != nil } == [false, false, true, false] && again.calls.last?.name == ToolName.proposeStatement)
        // Not when no change was asked for, and not when a question that reads like one was answered with a result.
        let none = try Rig(answers: [call("SELECT 1"), "I have saved the result.", "It is 1."])
        _ = await none.events(ask("how many ducks?"), tools: ScriptedTools())
        let table = try Rig(answers: [call("SELECT 1"), "Here are the ducks per pond.", "Here they are."])
        _ = await table.events(ask("make a table of the ducks per pond"), tools: ScriptedTools())
        #expect(!none.requests.contains { $0["grammar"] != nil } && !table.requests.contains { $0["grammar"] != nil })
        await claimed.close(); await none.close(); await table.close()
    }

    /// A report: tables typed with bars, with a result's numbers rounded and its columns renamed. The working
    /// method asks for the marker where the table belongs, says one thing about several results, and is no longer than it was.
    @Test func theMethodAsksForTheMarkerWhereATableBelongs() {
        let method = LlamaAgentPrompt.method
        #expect(method.contains("Never write a table with | in your answer, also not with rounded numbers or nicer column names: write {{result:rN}} where the table belongs; "
            + "to compare several results, run one query that returns them together and cite that. Do not show SQL unless asked."))
        #expect(method.contains("Cite every result your answer talks about; several tables are fine. If you cite none, only the rows of your last query are shown."))
        #expect(!method.contains("combined query is not needed") && !method.contains("Never type a result's rows"))
        // (7082 bytes before the sentence was replaced; the paragraph about charts came later and is not counted here.
        // The app's name in the first line is DuckDB, six letters.)
        let withoutCharts = method.components(separatedBy: "\n").filter { !$0.hasPrefix("Charts: ") }.joined(separator: "\n")
        #expect(withoutCharts.utf8.count == 7059 && withoutCharts != method)
    }

    @Test func theStepsAreCappedAndTheAnswerSaysSo() async throws {
        // (A turn whose steps work goes on half as far again as the cap: 3 steps for a cap of 2.)
        let rig = try Rig(answers: [call("SELECT 1"), call("SELECT 2"), call("SELECT 3"), "So far: 1 and 2."])
        let tools = ScriptedTools()
        let events = await rig.events(ask(steps: 2), tools: tools)
        #expect(tools.calls.count == 3 && rig.requests.count == 4)
        #expect(events.compactMap(\.said) == ["So far: 1 and 2.\n\nStopped after 3 steps."])
        // A model that calls a tool all the same is not obeyed.
        let stubborn = try Rig(answers: [call("SELECT 1"), call("SELECT 2")])
        let more = ScriptedTools()
        let ended = await stubborn.events(ask(steps: 1), tools: more)
        #expect(more.calls.count == 1 && ended.compactMap(\.said) == ["Stopped after 1 steps."])
        await rig.close()
        await stubborn.close()
    }

    @Test func theTimeIsCappedToo() async throws {
        let rig = try Rig(answers: [call("SELECT 1"), "It is 1."])
        rig.assistant.agentSeconds = 0
        let events = await rig.events(ask(), tools: ScriptedTools())
        #expect(events.compactMap(\.said).first?.hasSuffix("Stopped after 0 seconds.") == true)
        await rig.close()
    }

    @Test func theConversationIsReplayedAsItHappened() async throws {
        let earlier = ConversationTurn(question: "What is in ~/data?", answer: "365 CSV files.",
                                       steps: [ConversationStep(tool: ToolName.runQuery, arguments: ["sql": "FROM glob('~/data/*')"], result: "Result r1: the first 20 rows…")],
                                       summary: "Asked: What is in ~/data?\nRan: FROM glob('~/data/*') → 365 rows\nAnswered: 365 CSV files.")
        let rig = try Rig(answers: ["They are CSV files."])
        _ = await rig.events(ask("its a csv file", history: [earlier]), tools: ScriptedTools())
        let sent = rig.rawMessages(0)
        #expect(sent.map { $0["role"] as? String } == ["system", "user", "assistant", "tool", "assistant", "user"])
        #expect(sent[1]["content"] as? String == "What is in ~/data?" && sent[3]["content"] as? String == "Result r1: the first 20 rows…" && sent[3]["tool_call_id"] as? String == "h1_1")
        #expect(sent[4]["content"] as? String == "365 CSV files." && sent[5]["content"] as? String == "its a csv file")
        await rig.close()
    }

    @Test func oldTurnsAreCompactedToTheirSummariesNeverDropped() {
        let long = String(repeating: "x", count: 6_000)
        let history = (1...4).map { number in
            ConversationTurn(question: "Question \(number)", answer: "Answer \(number)", steps: [ConversationStep(tool: ToolName.runQuery, arguments: ["sql": "SELECT \(number)"], result: long)],
                             summary: "Asked: Question \(number)\nRan: FROM glob('~/place-\(number)/*')\nAnswered: Answer \(number)")
        }
        #expect(LlamaAgentPrompt.compaction(system: "S", history: history, question: "now", budget: 100_000) == 0)
        let compacted = LlamaAgentPrompt.compaction(system: "S", history: history, question: "now", budget: 4_000)
        #expect(compacted == 2)
        let messages = LlamaAgentPrompt.messages(system: "S", history: history, question: "now", compacted: compacted)
        #expect(messages.map(\.role) == ["system", "user", "assistant", "user", "assistant", "tool", "assistant", "user", "assistant", "tool", "assistant", "user"])
        // The places that were established are still there, in the summary, and the head of the prompt is unchanged.
        #expect(messages[0].content == "S" && messages[1].content.contains("~/place-1/") && messages[1].content.contains("~/place-2/") && !messages[1].content.contains("place-3"))
        #expect(messages[3].content == "Question 3" && messages.last?.content == "now")
        #expect(LlamaAgentPrompt.compaction(system: "S", history: history, question: "now", budget: 10) == 4)
    }

    @Test func cancellingStopsTheLoop() async throws {
        let rig = try Rig(mode: "hang", answers: ["A long answer that never ends."])
        let tools = ScriptedTools()
        let task = Task { await rig.events(ask(), tools: tools) }
        #expect(await waitUntil { rig.requests.count == 1 })
        task.cancel()
        #expect(await waitUntil(3) { rig.notes.contains { $0["disconnected"] as? Bool == true } })
        let events = await task.value
        #expect(events.compactMap(\.said).isEmpty && tools.calls.isEmpty)
        await rig.close()
    }

    /// evaluation: "I've created a view" after a SELECT; a DELETE only in the prose; "<tool_call>" text in a stopped answer.
    @Test func aClaimOfAChangeIsRecognised() {
        for text in ["I've created a view with monthly web revenue.", "The table has been successfully created.", "I have saved the survivors into a new table.",
                     "The orders were deleted.", "The file was successfully written to your desktop."] {
            #expect(LlamaAgentPrompt.claimsAChange(text), "\(text)")
        }
        for text in ["I have proposed a statement to create the table; you can run it.", "The view has not been created yet.", "There are 342 survivors.",
                     "The file was last updated in 2024 according to its date.", "Orders that were deleted are not in the table."] {
            #expect(!LlamaAgentPrompt.claimsAChange(text), "\(text)")
        }
        #expect(LlamaAgentPrompt.showsAChange("You would need to run:\n```sql\nDELETE FROM orders WHERE o_orderdate < DATE '1993-01-01'\n```"))
        #expect(LlamaAgentPrompt.showsAChange("CREATE VIEW v AS SELECT 1") && !LlamaAgentPrompt.showsAChange("The update was in March.\nSELECT 1"))
        #expect(LlamaAgentPrompt.withoutCallText("I found 12 files.\n<tool_call>\n<function=run_query>") == "I found 12 files.\n")
        #expect(LlamaAgentPrompt.isBrokenToolCall("The model's helper reported: Failed to parse tool call arguments as JSON: [json.exception.parse_error.101]"))
    }

    /// evaluation: "save the survivors into a table" proposed as the whole file.
    @Test func aChangeWithoutTheConditionOfTheRequestIsAskedAbout() {
        let whole = "CREATE TABLE survivors AS SELECT * FROM '~/Documents/titanic.csv'"
        #expect(LlamaAgentPrompt.lacksACondition(whole, question: "Can you save the survivors from ~/Documents/titanic.csv into a new table called survivors?"))
        #expect(!LlamaAgentPrompt.lacksACondition(whole + " WHERE Survived = 1", question: "Can you save the survivors from ~/Documents/titanic.csv into a new table called survivors?"))
        #expect(LlamaAgentPrompt.lacksACondition("DELETE FROM orders", question: "delete all orders from 1992"))
        #expect(!LlamaAgentPrompt.lacksACondition("COPY (FROM 'a.csv.gz') TO 'a.parquet' (FORMAT parquet)", question: "convert ~/Downloads/a.csv.gz to parquet"))
        #expect(!LlamaAgentPrompt.lacksACondition("SELECT 1", question: "how many only children are there"))
    }

    @Test func aQuestionThatAsksForAChangeIsRecognised() {
        for question in ["delete all orders from 1992", "create a view with monthly web revenue", "Can you save the survivors from ~/Documents/titanic.csv into a new table called survivors?",
                         "can you write the top 100 packages to a parquet file on my desktop", "please update the rows where status is NULL",
                         "make me a table of the venues without duplicates\n\nFiles (looked at by the app):\nFile ~/x.csv: CSV"] {
            #expect(LlamaAgentPrompt.asksForAChange(question), "\(question)")
        }
        for question in ["how many orders were deleted in 1992?", "which table has the most rows", "what is in this file?", "show me the columns of the customer table",
                         "how many rows per year\n\nFiles (looked at by the app):\nFile ~/x.csv: CSV\n  create table hint"] {
            #expect(!LlamaAgentPrompt.asksForAChange(question), "\(question)")
        }
    }

    /// The cap is 8 steps, and up to 12 for a turn whose last step worked and was new.
    @Test func aTurnThatMakesProgressMayGoOnPastTheCap() {
        #expect(!LlamaAgentPrompt.atStepCap(calls: 7, cap: 8, lastWorked: false))
        #expect(LlamaAgentPrompt.atStepCap(calls: 8, cap: 8, lastWorked: false) && !LlamaAgentPrompt.atStepCap(calls: 8, cap: 8, lastWorked: true))
        #expect(!LlamaAgentPrompt.atStepCap(calls: 11, cap: 8, lastWorked: true) && LlamaAgentPrompt.atStepCap(calls: 10, cap: 8, lastWorked: false))
        #expect(LlamaAgentPrompt.atStepCap(calls: 12, cap: 8, lastWorked: true) && LlamaAgentPrompt.atStepCap(calls: 1, cap: 0, lastWorked: false))
    }

    @Test func argumentsThatAreNoJSONGoBackAsAnError() {
        #expect(LlamaAgentPrompt.arguments("{\"sql\": \"SELECT 1\", \"limit\": 5}") == ["sql": "SELECT 1", "limit": "5"])
        #expect(LlamaAgentPrompt.arguments("") == [:] && LlamaAgentPrompt.arguments("{\"sql\": ") == nil)
        let a = ToolCall(id: "c1", name: "run_query", arguments: ["sql": "SELECT  1;\n"]), b = ToolCall(id: "c2", name: "run_query", arguments: ["sql": "select 1"])
        #expect(LlamaAgentPrompt.key(a) == LlamaAgentPrompt.key(b))
        // A value spelled another way is another statement: the case inside quotes counts.
        let upper = ToolCall(id: "c3", name: "run_query", arguments: ["sql": "SELECT count(*) FROM t WHERE severity = 'FATAL'"])
        let fixed = ToolCall(id: "c4", name: "run_query", arguments: ["sql": "select COUNT(*) from t where severity = 'Fatal'"])
        let same = ToolCall(id: "c5", name: "run_query", arguments: ["sql": "select COUNT(*)  from T where Severity = 'Fatal'"])
        #expect(LlamaAgentPrompt.key(upper) != LlamaAgentPrompt.key(fixed) && LlamaAgentPrompt.key(fixed) == LlamaAgentPrompt.key(same))
    }

    @Test func aChartIsAnObjectForTheModelAndItsJSONForTheApp() throws {
        // What the model writes as an object reaches the app as that object's JSON; a later turn replays it as the object again.
        let written = #"{"sql": "FROM t SELECT a, b", "chart": {"mark": "bar", "encoding": {"x": {"field": "a"}}}}"#
        let arguments = try #require(LlamaAgentPrompt.arguments(written))
        #expect(arguments["sql"] == "FROM t SELECT a, b" && arguments["chart"] == #"{"encoding":{"x":{"field":"a"}},"mark":"bar"}"#)
        let replayed = try #require(try JSONSerialization.jsonObject(with: Data(LlamaAgentPrompt.json(arguments).utf8)) as? [String: Any])
        #expect((replayed["chart"] as? [String: Any])?["mark"] as? String == "bar" && replayed["sql"] as? String == "FROM t SELECT a, b")
        // Another chart of the same statement is another call (the repair of a chart is not a repetition).
        let other = ToolCall(id: "c2", name: ToolName.plot, arguments: ["sql": "FROM t SELECT a, b", "chart": #"{"mark":"line"}"#])
        #expect(LlamaAgentPrompt.key(ToolCall(id: "c1", name: ToolName.plot, arguments: arguments)) != LlamaAgentPrompt.key(other))
        // The helper is given the argument's own schema (it holds the call to it), a plain argument as a string; plot is among the tools offered.
        var chat = LlamaChat(messages: [LlamaMessage("user", "q")])
        chat.tools = [ToolSpec(name: ToolName.plot, summary: "Draws.", parameters: [ToolParameter("sql", "A statement."),
                                                                                  ToolParameter("chart", "A spec.", required: false, schema: #"{"type":"object","properties":{"mark":{"enum":["bar","line"]}}}"#)])]
        let body = try #require(try JSONSerialization.jsonObject(with: chat.body) as? [String: Any])
        let function = try #require(((body["tools"] as? [[String: Any]])?.first)?["function"] as? [String: Any])
        let parameters = try #require(function["parameters"] as? [String: Any])
        let properties = try #require(parameters["properties"] as? [String: Any])
        #expect((properties["sql"] as? [String: Any])?["type"] as? String == "string" && parameters["required"] as? [String] == ["sql"])
        let chart = try #require(properties["chart"] as? [String: Any])
        #expect(chart["type"] as? String == "object" && chart["description"] as? String == "A spec." && ((chart["properties"] as? [String: Any])?["mark"] as? [String: Any])?["enum"] as? [String] == ["bar", "line"])
        let offered = LlamaAssistant.offered([ToolSpec(name: ToolName.listTables, summary: ""), ToolSpec(name: ToolName.runQuery, summary: ""), ToolSpec(name: ToolName.plot, summary: "")])
        #expect(offered.map(\.name) == [ToolName.runQuery, ToolName.plot])
        #expect(LlamaAgentPrompt.method.contains("call plot instead of run_query") && LlamaAgentPrompt.method.contains("FROM orders SELECT region, sum(amount) AS revenue GROUP BY ALL ORDER BY revenue DESC"))
    }
}
