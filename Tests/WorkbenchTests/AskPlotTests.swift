// A chart the model draws when the person asks for one (the `plot` tool): the statement goes through the
// gate of run_query, the chart is read and compiled against the result's columns, what is wrong with it
// goes back in the reader's words and is repaired, too many rows come back as advice, the chart stands in
// the answer where the result is named, is kept with the conversation and comes back in any tab. On DuckDB
// itself, with the scripted assistant.
import Assistant
import DuckDBEngine
import Foundation
import Testing
import VegaLite
@testable import Workbench

@MainActor
private func shop(_ scratch: QAScratch, _ location: DatabaseLocation = .memory, persistent: Bool = false) async throws -> DatabaseWindowModel {
    let window = try await scratch.window(location, persistent: persistent)
    let session = try #require(window.selectedTab?.session)
    for statement in [
        "CREATE TABLE customers AS SELECT i AS customer_id, ['DE', 'NL', 'FR', 'US'][1 + i % 4] AS country, i % 5 <> 0 AS is_active FROM range(1, 201) t(i)",
        "CREATE TABLE orders AS SELECT i AS order_id, 1 + i % 200 AS customer_id, (10 + i % 90)::DECIMAL(12,2) AS order_total, TIMESTAMP '2026-01-01' + INTERVAL (i) HOUR AS ordered_at FROM range(1, 5001) t(i)",
    ] {
        if case .failed(let error) = await session.run(statement, onProgress: nil).status { Issue.record("\(error)") }
    }
    return window
}

/// Every conversation of the window, the ones to come too, asks the scripted assistant.
@MainActor
private func asking(_ window: DatabaseWindowModel, _ script: MockScript) {
    let assistant = MockAssistant(library: MockModelLibrary(ready: ["slide-rule-12b"]), fallback: script)
    window.forEveryConversation { conversation in
        conversation.assistant = assistant
        conversation.knowledge = InMemoryKnowledgeSource()
        conversation.usesToolSession = true
        conversation.model = { MockModelLibrary.catalogue[1] }
        // (No test here is about the time limit: with all tests running at once a small statement can take longer than ten seconds.)
        conversation.basePolicy.timeBudget = 600
    }
}

@MainActor private func newTools(_ window: DatabaseWindowModel) throws -> AskTools { try tools(window) }

@MainActor
private func tools(_ window: DatabaseWindowModel) throws -> AskTools {
    let instance = try #require(window.instance)
    var policy = AskPolicy.policy(from: .standard)
    policy.timeBudget = 600
    return AskTools(instance: instance, session: try instance.newSession(), syntax: window.engine.syntax, policy: policy, knowledge: nil)
}

private let byCountry = "FROM orders JOIN customers USING (customer_id)\nSELECT country, count(*) AS orders, sum(order_total) AS revenue\nGROUP BY ALL\nORDER BY revenue DESC"
private let bars = #"{"mark": "bar", "encoding": {"x": {"field": "country", "type": "nominal"}, "y": {"field": "revenue", "type": "quantitative"}}}"#
private func plot(_ sql: String, _ chart: String? = nil, id: String = UUID().uuidString) -> ToolCall {
    ToolCall(id: id, name: ToolName.plot, arguments: chart.map { ["sql": sql, "chart": $0] } ?? ["sql": sql])
}

@Suite @MainActor struct AChartThatWasAskedFor {
    @Test func aRequestForAChartEndsWithTheChartWhereTheAnswerNamesTheResult() async throws {
        let scratch = try QAScratch()
        let window = try await shop(scratch)
        asking(window, MockScript([DemoScripts.plot(byCountry, bars), .say("Revenue by country:\n\n{{result:$last}}\n\nGermany leads.")]))
        let ask = window.ask
        ask.ask("revenue by country as a bar chart")
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        #expect(turn.state == .finished && turn.steps.count == 1)
        // The call is a query in the log, with the chart as it was asked for; the model read the rows and the chart in one line.
        let step = turn.steps[0]
        #expect(step.kind == .query && step.title == "Drew a chart" && step.chart == bars && step.sql == byCountry && !step.isError && step.resultID == "r1" && step.outcome == "4 rows")
        #expect(step.seen?.hasPrefix("Result r1: 4 rows.\ncountry (VARCHAR) | orders (BIGINT) | revenue (DECIMAL(38,2))") == true, "\(step.seen ?? "")")
        #expect(step.seen?.contains("Drawn as chart r1: bar, x = country, y = revenue, 4 marks. The person sees the chart where your answer has {{result:r1}}.") == true, "\(step.seen ?? "")")
        // In the answer: prose, the chart, prose. The spec is kept with the block, as wide as its place, without data.
        let kinds = turn.blocks.map { block -> String in if case .data(let data) = block { return data.style.rawValue } else { return "prose" } }
        #expect(kinds == ["prose", "chart", "prose"])
        let block = try #require(turn.dataBlocks.first)
        let chart = try #require(block.chart)
        #expect(chart.isShown && block.sql == byCountry && block.rowCount == 4 && block.keptID == nil)
        let spec = try VegaLiteSpec(json: chart.spec)
        #expect(spec.width == .container && spec.height == .points(240) && spec.data == .supplied && spec.layers.first?.mark.kind == .bar)
        // The text form, for a program without a screen: the one line, the mark and what is on the channels.
        let slot = try #require(ask.slot(for: "r1"))
        let table = try await AskCharts.table(of: slot.base)
        #expect(AskCharts.line(id: "r1", scene: try AskCharts.scene(spec: chart.spec, table: table)) == "chart r1: bar, x = country, y = revenue, 4 marks")
        let facts = try #require(AskCharts.facts(ofSpec: chart.spec))
        #expect(facts.mark == "bar" && facts.channels == ["x": "country", "y": "revenue"])
        // A later question replays the call as it was made: the tool, the statement, the chart.
        let replayed = try #require(turn.forHistory.steps.first)
        #expect(replayed.tool == ToolName.plot && replayed.arguments == ["sql": byCountry, "chart": bars] && !replayed.isError)

        // An answer that names no result still shows the chart that was drawn; the switch hides it and shows the rows.
        asking(window, MockScript([DemoScripts.plot(byCountry, bars), .call(ToolName.runQuery, ["sql": "SELECT count(*) AS n FROM orders"]), .say("Here is the chart.")]))
        ask.ask("once more")
        await ask.waitUntilIdle()
        let again = try #require(ask.turns.last)
        #expect(again.dataBlocks.map(\.style) == [.chart] && again.dataBlocks.first?.chart?.isShown == true && again.answer.hasSuffix("{{result:r2}}"), "\(again.dataBlocks) \(again.answer)")
        ask.setChart(AskChart(spec: chart.spec, isShown: false), for: "r2")
        #expect(ask.turns.last?.dataBlocks.first?.chart?.isShown == false && ask.turns.last?.dataBlocks.first?.style == .chart)
        await window.close()
    }

    @Test func aFieldThatIsNotAColumnComesBackInTheReadersWordsAndIsRepaired() async throws {
        let scratch = try QAScratch()
        let window = try await shop(scratch)
        let wrong = bars.replacingOccurrences(of: "\"revenue\"", with: "\"amount\"")
        asking(window, MockScript([DemoScripts.plot(byCountry, wrong), .retry(ToolName.plot, ["sql": byCountry, "chart": bars]), .say("{{result:$last}}")]))
        let ask = window.ask
        ask.ask("revenue by country as a bar chart")
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        #expect(turn.state == .finished && turn.steps.count == 2)
        let first = turn.steps[0], second = turn.steps[1]
        // The reader names the field, the columns there are, and what to do; nothing of the failed call is kept or shown.
        #expect(first.isError && first.resultID == nil && first.seen?.hasPrefix("No chart was drawn.") == true, "\(first.seen ?? "")")
        #expect(first.seen?.contains("encoding.y.field: field 'amount' is not a column") == true, "\(first.seen ?? "")")
        #expect(first.seen?.contains("The statement's columns are: country (text), orders (number), revenue (number). Call plot again with the same sql and a corrected chart.") == true, "\(first.seen ?? "")")
        // The second call is the repair of the first, like a statement after DuckDB's error; the log lists what worked.
        #expect(!second.isError && second.isRepair && second.resultID == "r2" && turn.logSteps.map(\.id) == [second.id] && turn.failedAttemptsNote == "1 attempt that failed is not shown")
        #expect(turn.dataBlocks.map(\.id) == ["r2"] && turn.dataBlocks.first?.style == .chart && turn.dataBlocks.first?.chart != nil)
        await window.close()
    }

    @Test func aMarkThatIsNotDrawnIsRefusedWithTheMarksThereAre() async throws {
        let scratch = try QAScratch()
        let window = try await shop(scratch)
        var tools = try newTools(window)
        let pie = await tools.call(plot(byCountry, #"{"mark": "arc", "encoding": {"theta": {"field": "revenue", "type": "quantitative"}, "color": {"field": "country", "type": "nominal"}}}"#))
        #expect(pie.isError && pie.resultID == nil)
        #expect(pie.text.contains("mark: pie and donut charts (arc) are not supported yet; a bar chart shows the same shares; marks are bar, line, area, point, circle, square, rect, rule, tick, text"), "\(pie.text)")
        let unknown = await tools.call(plot(byCountry, #"{"mark": "bars", "encoding": {"x": {"field": "country"}, "y": {"field": "revenue"}}}"#))
        #expect(unknown.isError && unknown.text.contains("unknown mark 'bars' (did you mean 'bar'?); marks are bar, line, area"), "\(unknown.text)")
        // Nothing of these is held: the rows of a chart that was not drawn are let go at once.
        #expect((1...2).allSatisfy { tools.rows("r\($0)") == nil && tools.chart("r\($0)") == nil })
        tools.disposeRemaining()
        // Not JSON, a type that does not exist: each in the reader's words, with the columns. (Another turn: its tools are new.)
        tools = try newTools(window)
        let broken = await tools.call(plot(byCountry, #"{"mark": "bar", "#))
        #expect(broken.isError && broken.text.contains("the spec is not valid JSON") && broken.text.contains("The statement's columns are: country (text)"), "\(broken.text)")
        let type = await tools.call(plot(byCountry, #"{"mark": "bar", "encoding": {"x": {"field": "country", "type": "category"}, "y": {"field": "revenue"}}}"#))
        #expect(type.isError && type.text.contains("encoding.x.type: unknown type 'category'; types are quantitative, temporal, nominal, ordinal"), "\(type.text)")
        // A spec with rows of its own, a schema and a width is the model's habit: the rows are the result's all the same.
        let habits = await tools.call(plot(byCountry, #"{"$schema": "https://vega.github.io/schema/vega-lite/v5.json", "data": {"values": [{"country": "XX", "revenue": 1}]}, "width": 400, "mark": "bar", "encoding": {"y": {"field": "country", "type": "nominal"}, "x": {"field": "revenue", "type": "quantitative"}}}"#))
        let id = try #require(habits.resultID)
        #expect(!habits.isError && habits.text.contains("Drawn as chart \(id): bar, x = revenue, y = country, 4 marks"), "\(habits.text)")
        let keptSpec = try #require(tools.chart(id)).spec
        let kept = try VegaLiteSpec(json: keptSpec)
        // (Bars that lie take a step each: no height is put on them.)
        #expect(kept.data == .supplied && kept.width == .container && kept.height == nil)
        tools.disposeRemaining()
    }

    @Test func moreRowsThanAChartIsDrawnFromComeBackAsAdviceAndTheTurnGoesOn() async throws {
        let scratch = try QAScratch()
        let window = try await shop(scratch)
        let all = "FROM orders SELECT ordered_at, order_total"
        let monthly = "FROM orders SELECT date_trunc('month', ordered_at) AS month, sum(order_total) AS revenue GROUP BY ALL ORDER BY month"
        let line = #"{"mark": "line", "encoding": {"x": {"field": "month", "type": "temporal"}, "y": {"field": "revenue", "type": "quantitative"}}}"#
        asking(window, MockScript([DemoScripts.plot(all, #"{"mark": "line", "encoding": {"x": {"field": "ordered_at", "type": "temporal"}, "y": {"field": "order_total", "type": "quantitative"}}}"#),
                                   .retry(ToolName.plot, ["sql": monthly, "chart": line]), .say("Revenue over time:\n\n{{result:$last}}")]))
        let ask = window.ask
        ask.ask("show revenue over time as a line chart")
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        #expect(turn.state == .finished && turn.failure == nil && turn.steps.count == 2)
        let advice = try #require(turn.steps[0].seen)
        #expect(turn.steps[0].isError && advice.hasPrefix("No chart was drawn: the statement returns more than 1,000 rows, and a chart is drawn from at most 1,000."), "\(advice)")
        #expect(advice.contains("aggregate") && advice.contains("bin a number") && advice.contains("LIMIT") && advice.contains("For example: FROM orders SELECT date_trunc('month', ordered_at) AS month, sum(order_total) AS revenue GROUP BY ALL ORDER BY month."), "\(advice)")
        #expect(turn.dataBlocks.count == 1 && turn.dataBlocks[0].style == .chart && turn.dataBlocks[0].rowCount == 7)
        #expect(turn.steps[1].seen?.contains("Drawn as chart r2: line, x = month, y = revenue, 1 line through 7 points") == true, "\(turn.steps[1].seen ?? "")")
        // With the row limit of the settings above the chart's own cap, the cap is what is said.
        #expect(AskCharts.tooManyRowsWords(count: 6200, isCut: false, limit: 5000).hasPrefix("No chart was drawn: the statement returns 6,200 rows, and a chart is drawn from at most 5,000."))
        await window.close()
    }

    @Test func aStatementThatWritesIsProposedAndNeverRun() async throws {
        let scratch = try QAScratch()
        let window = try await shop(scratch)
        let out = scratch.file("out.csv").path
        let tools = try tools(window)
        for sql in ["DELETE FROM customers", "CREATE TABLE top AS FROM customers", "COPY orders TO '\(out)'", "SELECT 1; DROP TABLE orders", "INSTALL spatial"] {
            let result = await tools.call(plot(sql, bars))
            #expect(result.isError && result.resultID == nil, "\(sql) was not refused: \(result.text)")
        }
        #expect(!FileManager.default.fileExists(atPath: out))
        let count = await tools.call(ToolCall(id: "n", name: ToolName.runQuery, arguments: ["sql": "SELECT (SELECT count(*) FROM customers) AS customers, (SELECT count(*) FROM orders) AS orders"]))
        #expect(count.text.hasSuffix("200 | 5000"), "\(count.text)")
        tools.disposeRemaining()
        // In a conversation the statement is with the person, with a Run button, as when run_query is asked to write.
        asking(window, MockScript([DemoScripts.plot("DELETE FROM customers WHERE NOT is_active", bars), .say("I cannot change your data; the statement is shown for you to run.")]))
        let ask = window.ask
        ask.ask("delete the inactive customers and chart the rest")
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        #expect(turn.state == .finished && turn.dataBlocks.isEmpty && turn.proposals.map(\.sql) == ["DELETE FROM customers WHERE NOT is_active"] && turn.proposals.first?.state == .pending)
        #expect(turn.steps.first?.isError == true && turn.steps.first?.outcome == "Would change something: shown with Run This, not run")
        await window.close()
    }

    @Test func withoutASpecTheAppChoosesAndTakesTheNumberTheStatementIsAbout() async throws {
        let scratch = try QAScratch()
        let window = try await shop(scratch)
        let tools = try tools(window)
        // country, orders, revenue: the statement ends with what it is about (it used to be the first number, orders).
        for chart in [nil, "auto", "\"auto\"", ""] as [String?] {
            let chosen = await tools.call(plot(byCountry + (chart.map { " -- \($0)" } ?? ""), chart))
            let id = try #require(chosen.resultID)
            #expect(!chosen.isError && chosen.text.contains("Drawn as chart \(id): bar, x = country, y = revenue, 4 marks"), "\(chosen.text)")
            let spec = try #require(tools.chart(id)).spec
            #expect(AskCharts.facts(ofSpec: spec)?.channels == ["x": "country", "y": "revenue"])
        }
        // The question names the number; else the one the statement orders by; a key at the end is not it.
        tools.question = "how many orders per country? as a chart"
        let asked = await tools.call(plot("FROM orders JOIN customers USING (customer_id) SELECT country, count(*) AS orders, sum(order_total) AS revenue GROUP BY ALL"))
        #expect(asked.text.contains("bar, x = country, y = orders, 4 marks"), "\(asked.text)")
        tools.question = nil
        let ordered = await tools.call(plot("FROM orders JOIN customers USING (customer_id) SELECT country, count(*) AS orders, sum(order_total) AS revenue GROUP BY ALL ORDER BY orders DESC"))
        #expect(ordered.text.contains("bar, x = country, y = orders, 4 marks"), "\(ordered.text)")
        // One row, or columns no chart suggests itself for: said, with the columns and how to say which chart.
        let single = await tools.call(plot("SELECT count(*) AS n FROM orders"))
        #expect(single.isError && single.text.hasPrefix("No chart was drawn: none suggests itself for these rows. The statement's columns are: n (number).") && single.text.contains("call plot again with chart"), "\(single.text)")
        let empty = await tools.call(plot("FROM orders WHERE order_id < 0", bars))
        #expect(empty.isError && empty.text.hasPrefix("No chart was drawn: the statement returned no rows."))
        tools.disposeRemaining()

        // {{result:r1|chart}} of a result that run_query made: the chart is chosen once the turn has ended, and kept.
        asking(window, MockScript([.call(ToolName.runQuery, ["sql": byCountry]), .call(ToolName.runQuery, ["sql": "SELECT count(*) AS n FROM orders"]),
                                   .say("By country:\n\n{{result:$1|chart}}\n\nIn all:\n\n{{result:$2|chart}}")]))
        let ask = window.ask
        ask.ask("revenue by country")
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        // (A single number has no chart: it is its table.)
        #expect(turn.dataBlocks.map(\.style) == [.chart, .table] && turn.dataBlocks[1].chart == nil, "\(turn.dataBlocks)")
        let chosen = try #require(turn.dataBlocks[0].chart).spec
        #expect(AskCharts.facts(ofSpec: chosen)?.channels == ["x": "country", "y": "revenue"])
        await window.close()
    }

    @Test func theChartComesBackWithItsConversationInAnyTab() async throws {
        let scratch = try QAScratch()
        let file = scratch.file("shop.duckdb")
        var window = try await shop(scratch, .file(file), persistent: true)
        // (With a table of the model's own under the chart: it is prose, and a table again when it is read.)
        let own = "| Country | Note |\n|---|---|\n| DE | the home market |"
        asking(window, MockScript([DemoScripts.plot(byCountry, bars), .say("Revenue by country:\n\n{{result:$last}}\n\n\(own)")]))
        let first = window.ask
        first.ask("how many orders are there?")
        await first.waitUntilIdle()
        let second = window.newConversation()
        second.ask("revenue by country as a bar chart")
        await second.waitUntilIdle()
        let turn = try #require(second.turns.first)
        let block = try #require(turn.dataBlocks.first)
        #expect(block.style == .chart && block.chart?.isShown == true && block.keptID != nil, "\(block)")
        // The person looks at the rows of the first tab's chart instead: that is kept too.
        let other = try #require(first.turns.first?.dataBlocks.first)
        let otherChart = try #require(other.chart)
        first.setChart(AskChart(spec: otherChart.spec, isShown: false), for: other.id)
        window.selectConversation(1)
        window.saveNow()
        await window.close()

        // After a quit (an update, a crash: what was written at each change is what there is) both tabs are back, each with its chart and its rows.
        window = try await scratch.window(.file(file), persistent: true)
        #expect(window.conversations.count == 2 && window.selectedConversation == 1)
        let back = try #require(window.conversations[1].turns.first?.dataBlocks.first)
        #expect(back == block)
        let slot = try #require(window.conversations[1].slot(for: back.id))
        #expect(slot.base.rowCount == 4)
        let backChart = try #require(back.chart)
        let scene = try AskCharts.scene(spec: backChart.spec, table: try await AskCharts.table(of: slot.base))
        #expect(AskCharts.line(id: back.id, scene: scene) == "chart \(back.id): bar, x = country, y = revenue, 4 marks")
        let hidden = try #require(window.conversations[0].turns.first?.dataBlocks.first)
        #expect(hidden.style == .chart && hidden.chart?.isShown == false && window.conversations[0].slot(for: hidden.id)?.base.rowCount == 4)
        guard case .prose(let under)? = window.conversations[0].turns.first?.blocks.last else { Issue.record("\(window.conversations[0].turns)"); return }
        #expect(AnswerText.blocks(of: under) == [.table(ProseTable(TypedTable(header: ["Country", "Note"], rows: [["DE", "the home market"]])))])
        await window.close()
    }

    @Test func aStateFromBeforeTheToolLoadsAsItWasAndAChartStyleIsRead() throws {
        // A step and a block as they were written before `plot`: nothing is missing, nothing is added when they are written again.
        let step = #"{"id":"c1","kind":"query","title":"Ran a query","sql":"SELECT 1","outcome":"1 row","isError":false,"isRepair":false,"resultID":"r1","isRunning":false,"seen":"Result r1: 1 row."}"#
        let old = try JSONDecoder().decode(AskStep.self, from: Data(step.utf8))
        let written = String(decoding: try JSONEncoder().encode(old), as: UTF8.self)
        #expect(old.chart == nil && old.seen == "Result r1: 1 row." && !written.contains("chart"))
        let block = #"{"id":"r1","sql":"SELECT 1","style":"table","rowCount":3,"columnNames":["a"],"isComplete":true,"keptID":"k1"}"#
        let plain = try JSONDecoder().decode(AskDataBlock.self, from: Data(block.utf8))
        #expect(plain.style == .table)
        let charted = try JSONDecoder().decode(AskDataBlock.self, from: Data(block.replacingOccurrences(of: "\"table\"", with: "\"chart\"").utf8))
        #expect(charted.style == .chart && charted.chart == nil)
        // The marker: the chart beside the value and the summary; an unknown style is the table, as before.
        #expect(AnswerText.pieces(of: "a {{result:r1|chart}} b {{result:r2|pie}}") == [.prose("a "), .result(id: "r1", style: .chart), .prose(" b "), .result(id: "r2", style: .table)])
        #expect(AnswerMarkup.resultMarker("r1", .chart) == "{{result:r1|chart}}")
        // A turn of before is told to the model as it always was; one with a chart names the tool.
        var turn = AskTurn(question: "q")
        turn.steps = [old]
        #expect(turn.forHistory.steps.map(\.tool) == [ToolName.runQuery] && turn.forHistory.steps[0].arguments == ["sql": "SELECT 1"])
        turn.steps[0].chart = "auto"
        #expect(turn.forHistory.steps.map(\.tool) == [ToolName.plot] && turn.forHistory.steps[0].arguments == ["sql": "SELECT 1"])
    }

    @Test func ofSeveralNumbersTheOneTheQuestionOrTheStatementIsAbout() {
        let columns = ["country", "orders", "revenue", "customer_id"]
        #expect(AskCharts.preferred(among: columns, sql: nil, question: "What is our revenue by country?") == ["country", "revenue"])
        #expect(AskCharts.preferred(among: columns, sql: "SELECT 1 ORDER BY x) ORDER BY orders DESC", question: nil) == ["orders"])
        #expect(AskCharts.preferred(among: ["order_total"], sql: "select * from t order by \"order_total\"", question: "the order total, please") == ["order_total"])
        #expect(AskCharts.preferred(among: columns, sql: "FROM t", question: nil).isEmpty)
        func c(_ name: String, _ kind: ColumnKind, _ distinct: Int? = nil) -> DataTable.Column { DataTable.Column(name: name, kind: kind, distinct: distinct) }
        func y(_ columns: [DataTable.Column], preferring: [String] = []) -> String? {
            ChartChooser.choose(columns: columns, rowCount: 6, preferring: preferring).flatMap { AskCharts.facts(ofSpec: $0.json)?.channels["y"] }
        }
        // The statement ends with what it is about; a key at its end is not that; a preferred column wins; one number is that number.
        #expect(y([c("country", .text, 6), c("orders", .number), c("revenue", .number)]) == "revenue")
        #expect(y([c("country", .text, 6), c("orders", .number), c("revenue", .number), c("region_id", .number, 3)]) == "orders")
        #expect(y([c("country", .text, 6), c("orders", .number), c("revenue", .number), c("note", .other)]) == "orders")
        #expect(y([c("country", .text, 6), c("orders", .number), c("revenue", .number)], preferring: ["country", "Orders"]) == "orders")
        #expect(y([c("month", .date, 6), c("orders", .number), c("revenue", .number)]) == "revenue")
        #expect(y([c("country", .text, 6), c("revenue", .number)]) == "revenue")
    }

    @Test func theToolTakesItsChartAsAnObjectInAnyOrder() throws {
        // The helper's grammar is made from this: an object, with nothing said about its members (a schema that names
        // them holds them to one order, and the model writes "mark" first: AskCharts.schema).
        let spec = try #require(AskTools.specs.first { $0.name == ToolName.plot })
        #expect(spec.parameters.map(\.name) == ["sql", "chart"] && spec.parameters.map(\.isRequired) == [true, false] && spec.parameters[0].schema == nil)
        let text = try #require(spec.parameters[1].schema)
        let schema = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(schema.count == 1 && schema["type"] as? String == "object")
    }

    @Test func theThirdChartThatCannotBeDrawnIsChosenByTheApp() async throws {
        let scratch = try QAScratch()
        let window = try await shop(scratch)
        let tools = try tools(window)
        // Members written as paths, as a 9B model writes them once it has begun to: put where they point, and drawn.
        let paths = await tools.call(plot(byCountry, #"{"mark": "bar", "encoding.x": {"field": "country", "type": "nominal"}, "encoding.y.field": "revenue", "encoding.y.type": "quantitative"}"#))
        #expect(!paths.isError && paths.text.contains("bar, x = country, y = revenue, 4 marks"), "\(paths.text)")
        // What cannot be read however it is put: the same broken shape again and again.
        let broken = [#"{"mark": "bar", "encoding_x": {"field": "country"}, "encoding_y": {"field": "revenue"}}"#, #"{"mark": "bar", "x": {"field": "country"}}"#,
                      #"{"mark": "bar", "encoding.type": "bar"}"#]
        let first = await tools.call(plot(byCountry, broken[0])), second = await tools.call(plot(byCountry, broken[1]))
        #expect(first.isError && second.isError && first.text.contains("unknown member 'encoding_x'"), "\(first.text)")
        let third = await tools.call(plot(byCountry, broken[2]))
        let id = try #require(third.resultID)
        #expect(!third.isError && third.text.contains("Your chart could not be drawn again ("), "\(third.text)")
        #expect(third.text.contains("so the app chose one for these rows. Drawn as chart \(id): bar, x = country, y = revenue, 4 marks"), "\(third.text)")
        #expect(tools.chart(id) != nil)
        // The statement's own LIMIT of as many rows as the cap is not "more rows than the cap"; without it the same rows are.
        let limited = await tools.call(plot("FROM orders SELECT order_id, order_total ORDER BY order_id LIMIT 1000", #"{"mark": "point", "encoding": {"x": {"field": "order_id"}, "y": {"field": "order_total"}}}"#))
        #expect(!limited.isError && limited.text.contains("1000 marks"), "\(limited.text)")
        let whole = await tools.call(plot("FROM orders SELECT order_id, order_total ORDER BY order_id", #"{"mark": "point", "encoding": {"x": {"field": "order_id"}, "y": {"field": "order_total"}}}"#))
        #expect(whole.isError && whole.text.contains("more than 1,000 rows"))
        #expect(AskCharts.limitsItself("FROM t LIMIT 20;", to: 1000) && !AskCharts.limitsItself("FROM t LIMIT 2000", to: 1000) && !AskCharts.limitsItself("FROM (FROM t LIMIT 5) SELECT a", to: 1000))
        tools.disposeRemaining()
    }

    @Test func barsThatCountTheRowsAtEachValueOfANumberAreAHistogram() async throws {
        let scratch = try QAScratch()
        let window = try await shop(scratch)
        let tools = try tools(window)
        let counted = #"{"mark": "bar", "encoding": {"x": {"field": "order_total", "type": "quantitative"}, "y": {"aggregate": "count", "type": "quantitative"}}}"#
        // 90 different totals: binned, not a bar for each (what the model writes for "a histogram of").
        let many = await tools.call(plot("FROM orders SELECT order_total LIMIT 900", counted))
        let id = try #require(many.resultID)
        #expect(!many.isError && tools.chart(id)?.spec.contains("\"bin\"") == true, "\(many.text)")
        let marks = try #require(many.text.range(of: "([0-9]+) marks", options: .regularExpression).flatMap { Int(many.text[$0].prefix { $0.isNumber }) })
        #expect(marks <= 25, "\(many.text)")
        // A number of a few values keeps a bar for each; so does a chart that says how it bins, and one that counts nothing.
        let few = await tools.call(plot("FROM orders SELECT order_total WHERE order_total < 15 LIMIT 500", counted))
        let fewID = try #require(few.resultID)
        #expect(!few.isError && few.text.contains("5 marks") && tools.chart(fewID)?.spec.contains("\"bin\"") == false, "\(few.text)")
        #expect(AskCharts.countedNumber(ofSpec: counted) == "order_total")
        #expect(AskCharts.countedNumber(ofSpec: #"{"mark": "bar", "encoding.y": {"field": "order_total"}, "encoding.x": {"aggregate": "count"}}"#) == "order_total")
        for other in [#"{"mark": "bar", "encoding": {"x": {"field": "order_total", "bin": {"maxbins": 40}}, "y": {"aggregate": "count"}}}"#,
                      #"{"mark": "bar", "encoding": {"x": {"field": "country", "type": "nominal"}, "y": {"aggregate": "count"}}}"#,
                      #"{"mark": "bar", "encoding": {"x": {"field": "order_total"}, "y": {"field": "n"}}}"#,
                      #"{"mark": "point", "encoding": {"x": {"field": "order_total"}, "y": {"aggregate": "count"}}}"#, "auto"] {
            #expect(AskCharts.countedNumber(ofSpec: other) == nil, "\(other)")
        }
        // More rows than a chart is drawn from: the statement that counts by bin, with a width from the rows that are there.
        let whole = await tools.call(plot("FROM orders SELECT order_total", counted))
        #expect(whole.isError && whole.text.contains("more than 1,000 rows") && whole.text.contains("For a histogram")
                && whole.text.contains("SELECT floor(order_total / 5) * 5 AS order_total, count(*) AS n FROM <the table> GROUP BY ALL ORDER BY 1"), "\(whole.text)")
        #expect(AskCharts.binWidth(from: -4.9, to: 25) == 1 && AskCharts.binWidth(from: 2700, to: 6300) == 200 && AskCharts.binWidth(from: 0, to: 10) == 0.5 && AskCharts.binWidth(from: 3, to: 3) == nil)
        tools.disposeRemaining()
    }
}
