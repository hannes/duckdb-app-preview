// Where the charts (the `plot` tool, the "Chart" switch, {{result:r3|chart}}) meet the tables the model types into
// its answers (TypedTable.swift, AskResults) and the FROM-first form of its statements (AskIdiom.swift): one copy of
// the data in an answer, the chart where the result is cited; the statement of a chart run, shown and kept like any
// other; markers with a style and typed tables left to themselves; all of it back after a quit. On DuckDB itself,
// with the scripted assistant.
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
@discardableResult
private func asking(_ window: DatabaseWindowModel, _ script: MockScript, pieceLength: Int? = nil) -> MockAssistant {
    let assistant = MockAssistant(library: MockModelLibrary(ready: ["slide-rule-12b"]), fallback: script)
    if let pieceLength { assistant.pieceLength = pieceLength }
    window.forEveryConversation { conversation in
        conversation.assistant = assistant
        conversation.knowledge = InMemoryKnowledgeSource()
        conversation.usesToolSession = true
        conversation.model = { MockModelLibrary.catalogue[1] }
        conversation.basePolicy.timeBudget = 600
    }
    return assistant
}

private let byCountry = "FROM orders JOIN customers USING (customer_id)\nSELECT country, count(*) AS orders, sum(order_total) AS revenue\nGROUP BY ALL\nORDER BY revenue DESC"
private let bars = #"{"mark": "bar", "encoding": {"x": {"field": "country", "type": "nominal"}, "y": {"field": "revenue", "type": "quantitative"}}}"#

/// The rows of a statement as the model types them: a markdown table under other names, the numbers written for a person.
@MainActor
private func typed(_ window: DatabaseWindowModel, _ sql: String, as names: [String]) async throws -> String {
    let session = try #require(window.selectedTab?.session)
    guard case .result(let handle) = await session.run(sql, onProgress: nil).status else { Issue.record("no rows for \(sql)"); return "" }
    defer { handle.dispose() }
    let page = try await handle.page(offset: 0, count: handle.rowCount)
    var lines = ["| " + names.joined(separator: " | ") + " |", "|" + names.map { _ in "---" }.joined(separator: "|") + "|"]
    for row in 0..<page.rowCount {
        let cells = (0..<names.count).map { column -> String in
            let text = page.text(row: row, column: column) ?? "-"
            // "1234567.00" as "1,234,567".
            guard text.contains("."), let value = Double(text) else { return text }
            let whole = String(format: "%.0f", value)
            var out = ""
            for (index, digit) in whole.enumerated() {
                if index > 0, (whole.count - index) % 3 == 0 { out.append(",") }
                out.append(digit)
            }
            return out
        }
        lines.append("| " + cells.joined(separator: " | ") + " |")
    }
    return lines.joined(separator: "\n")
}

private func kinds(_ turn: AskTurn) -> [String] {
    turn.blocks.map { block -> String in
        switch block {
        case .prose: return "prose"
        case .data(let data): return data.style.rawValue
        case .proposal: return "proposal"
        }
    }
}

private func tables(_ turn: AskTurn) -> [ProseTable] {
    turn.blocks.flatMap { block -> [ProseTable] in
        guard case .prose(let text) = block else { return [] }
        return AnswerText.blocks(of: text, citations: turn.citations.map(\.id)).compactMap { if case .table(let table) = $0 { return table } else { return nil } }
    }
}

/// What would be on screen as bars: a paragraph, a heading or a list item with a "|" in it.
private func barsOnScreen(_ turn: AskTurn) -> [String] {
    var out: [String] = []
    func plain(_ inlines: [ProseInline]) -> String { inlines.map { if case .text(let text) = $0 { return text } else { return "" } }.joined() }
    for block in turn.blocks {
        guard case .prose(let prose) = block else { continue }
        for block in AnswerText.blocks(of: prose) {
            switch block {
            case .paragraph(let inlines), .heading(_, let inlines): out.append(plain(inlines))
            case .list(_, let items, _): out += items.map(plain)
            case .code, .table: break
            }
        }
    }
    return out.filter { $0.contains("|") }
}

@Suite @MainActor struct AChartAndATableOfTheSameResult {
    /// The model plots and types the rows as well: the chart is the one copy, where the result is cited.
    @Test func aPlottedResultThatIsAlsoTypedIsItsChartOnceWhereItIsCited() async throws {
        let scratch = try QAScratch()
        let window = try await shop(scratch)
        let table = try await typed(window, byCountry, as: ["Country", "Orders", "Revenue"])
        #expect(table.components(separatedBy: "\n").count == 6, "\(table)")
        let ask = window.ask

        // Cited and typed: the table gives way, the chart stays at the marker.
        asking(window, MockScript([DemoScripts.plot(byCountry, bars), .say("Revenue by country:\n\n{{result:$last}}\n\nThe same as a table:\n\n\(table)\n\nGermany leads.")]))
        ask.ask("revenue by country as a bar chart")
        await ask.waitUntilIdle()
        var turn = try #require(ask.turns.last)
        #expect(turn.state == .finished && kinds(turn) == ["prose", "chart", "prose"], "\(turn.blocks)")
        var block = try #require(turn.dataBlocks.first)
        #expect(turn.dataBlocks.count == 1 && block.id == "r1" && block.chart?.isShown == true && block.rowCount == 4 && ask.slot(for: "r1")?.base.rowCount == 4)
        #expect(!turn.answer.contains("|---") && tables(turn).isEmpty && barsOnScreen(turn).isEmpty, "\(turn.answer)")
        guard case .prose(let before) = turn.blocks[0], case .prose(let after) = turn.blocks[2] else { Issue.record("\(turn.blocks)"); return }
        #expect(before == "Revenue by country:" && after.hasPrefix("The same as a table:") && after.hasSuffix("Germany leads."))
        // The rows are behind the switch: off shows them, and it is still the one block.
        ask.setChart(AskChart(spec: try #require(block.chart).spec, isShown: false), for: "r1")
        #expect(ask.turns.last?.dataBlocks.map(\.style) == [.chart] && ask.turns.last?.dataBlocks.first?.chart?.isShown == false)

        // Typed and not cited: the chart stands where the table was typed, and not once more at the end.
        asking(window, MockScript([DemoScripts.plot(byCountry, bars), .say("Revenue by country:\n\n\(table)\n\nGermany leads.")]))
        ask.ask("once more")
        await ask.waitUntilIdle()
        turn = try #require(ask.turns.last)
        block = try #require(turn.dataBlocks.first)
        #expect(kinds(turn) == ["prose", "chart", "prose"] && turn.dataBlocks.count == 1 && block.id == "r2" && block.chart?.isShown == true, "\(turn.blocks)")
        #expect(turn.answer == "Revenue by country:\n\n{{result:r2}}\n\n\nGermany leads." && tables(turn).isEmpty, "\(turn.answer)")

        // What the model read of a chart is its rows and, under them, one line about the chart: the line is none of the rows.
        let seen = try #require(turn.steps.first?.seen)
        let known = try #require(AskResults.Known(id: "r2", seen: seen, canBeShown: true))
        #expect(seen.contains("\nDrawn as chart r2: bar") && known.rows.count == 4 && known.rows.allSatisfy { $0.count == 3 } && known.columns == ["country", "orders", "revenue"], "\(known)")
        #expect(AskTools.isChartLine("Drawn as chart r2: bar, x = country, y = revenue, 4 marks. The person sees the chart where your answer has {{result:r2}}."))
        #expect(AskTools.isChartLine("Your chart could not be drawn again (mark: unknown), so the app chose one for these rows. Drawn as chart r2: bar") && !AskTools.isChartLine("DE | 1250 | 68750.00"))
        await window.close()
    }

    /// A table of the model's own in a turn that plots is the lighter table, beside the chart.
    @Test func aTypedTableWithNoResultBehindItStaysTheModelsOwnBesideTheChart() async throws {
        let scratch = try QAScratch()
        let window = try await shop(scratch)
        let own = "| Country | Note |\n|---|---|\n| DE | the home market |\n| US | growing |"
        asking(window, MockScript([DemoScripts.plot(byCountry, bars), .say("Revenue by country:\n\n{{result:$last}}\n\nWhat to know about two of them:\n\n\(own)")]))
        let ask = window.ask
        ask.ask("revenue by country as a bar chart")
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        #expect(kinds(turn) == ["prose", "chart", "prose"] && turn.dataBlocks.count == 1 && turn.answer.contains(own), "\(turn.blocks)")
        #expect(tables(turn).map(\.typed) == [TypedTable(header: ["Country", "Note"], rows: [["DE", "the home market"], ["US", "growing"]])] && barsOnScreen(turn).isEmpty)
        await window.close()
    }

    /// The statement of a chart is the model's statement like run_query's: a bare SELECT * FROM runs, is shown and is kept FROM-first.
    @Test func theStatementOfAChartIsFromFirstLikeAnyOtherTheModelWrites() async throws {
        let scratch = try QAScratch()
        let window = try await shop(scratch)
        let syntax = window.engine.syntax
        let written = "SELECT * FROM (FROM orders JOIN customers USING (customer_id) SELECT country, sum(order_total) AS revenue GROUP BY ALL) ORDER BY revenue DESC"
        let shown = "FROM (FROM orders JOIN customers USING (customer_id) SELECT country, sum(order_total) AS revenue GROUP BY ALL) ORDER BY revenue DESC"
        // The tool: what runs and what the rows are kept under.
        let instance = try #require(window.instance)
        var policy = AskPolicy.policy(from: .standard)
        policy.timeBudget = 600
        let tools = AskTools(instance: instance, session: try instance.newSession(), syntax: syntax, policy: policy, knowledge: nil)
        let drawn = await tools.call(ToolCall(id: "p1", name: ToolName.plot, arguments: ["sql": written + ";", "chart": bars]))
        let id = try #require(drawn.resultID)
        #expect(!drawn.isError && tools.rows(id)?.sql == shown && tools.chart(id) != nil && drawn.text.contains("Drawn as chart \(id): bar, x = country, y = revenue, 4 marks"), "\(drawn.text)")
        // An error is said in the statement that ran; what would change something is with the person in the same form.
        let failed = await tools.call(ToolCall(id: "p2", name: ToolName.plot, arguments: ["sql": "SELECT * FROM orders WHERE nope = 1", "chart": bars]))
        #expect(failed.isError && failed.text.contains("LINE 1: FROM orders WHERE nope = 1"), "\(failed.text)")
        let refused = await tools.call(ToolCall(id: "p3", name: ToolName.plot, arguments: ["sql": "CREATE TABLE top AS SELECT * FROM customers", "chart": bars]))
        #expect(refused.isError && tools.takeRefused("p3") == "CREATE TABLE top AS FROM customers")
        tools.disposeRemaining()
        // The step on screen: FROM-first, with what was written and the chart beside it; a statement that is left alone has no `written`.
        let step = AskConversationModel.step(for: ToolCall(id: "p4", name: ToolName.plot, arguments: ["sql": written, "chart": bars]), syntax: syntax).step
        #expect(step.sql == shown && step.written == written && step.chart == bars && step.title == "Drew a chart" && step.kind == .query)
        let plain = AskConversationModel.step(for: ToolCall(id: "p5", name: ToolName.plot, arguments: ["sql": byCountry]), syntax: syntax).step
        #expect(plain.sql == byCountry && plain.written == nil && plain.chart == "auto")

        // A turn: the log, the result under the answer, what a later turn is told, and the command line's --json.
        asking(window, MockScript([DemoScripts.plot(written, bars), .say("{{result:$last}}")]))
        let ask = window.ask
        ask.ask("revenue by country as a bar chart")
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        #expect(turn.state == .finished && turn.steps.map(\.sql) == [shown] && turn.steps.map(\.written) == [written] && turn.steps.first?.chart == bars, "\(turn.steps)")
        #expect(turn.dataBlocks.map(\.sql) == [shown] && turn.dataBlocks.map(\.style) == [.chart] && ask.slot(for: "r1")?.base.rowCount == 4)
        let replayed = try #require(turn.forHistory.steps.first)
        #expect(replayed.tool == ToolName.plot && replayed.arguments == ["sql": shown, "chart": bars])
        let record = try #require(turn.steps.first?.jsonRecord)
        #expect(record["sql"] as? String == shown && record["written"] as? String == written && record["tool"] as? String == ToolName.plot && record["chart"] as? String == bars)
        // (A step of run_query has the same members, the chart's two empty: --json is as it was apart from them.)
        var query = AskStep(id: "c1", kind: .query, title: "Ran a query", sql: "FROM t")
        query.written = "SELECT * FROM t"
        let other = query.jsonRecord
        #expect(Set(other.keys) == ["kind", "title", "sql", "written", "outcome", "seen", "isError", "isRepair", "superseded", "tool", "chart"] && other["tool"] is NSNull && other["chart"] is NSNull && other["written"] as? String == "SELECT * FROM t")
        #expect(JSONSerialization.isValidJSONObject([record, other]))
        await window.close()
    }

    /// {{result:r3|chart}} and the matching of typed tables leave each other alone.
    @Test func aMarkerWithAStyleIsNoRowOfATableAndATypedTableIsNoChart() async throws {
        // The bar of a marker divides nothing: under a table it is not its last row, and three of them are no table.
        let lines = ["| a | b |", "|---|---|", "| 1 | 2 |", "| 3 | 4 |", "{{result:r1|chart}}"]
        #expect(TypedTables.find(in: lines).map(\.lines) == [0..<4] && TypedTables.find(in: lines).first?.table.rows == [["1", "2"], ["3", "4"]])
        let three = ["{{result:r1|chart}}", "{{result:r2|chart}}", "{{result:r3|value}}"]
        #expect(TypedTables.find(in: three).isEmpty && TypedTables.cells(three[0]) == nil && AskResults.cells(of: three[0]) == nil)
        #expect(AnswerText.pieces(of: three.joined(separator: "\n")) == [.result(id: "r1", style: .chart), .result(id: "r2", style: .chart), .result(id: "r3", style: .value)])
        // (A cell with a bar in code, and a row that names a marker in a cell, are as they were.)
        #expect(TypedTables.cells("| `a | b` | c |")?.cells == ["`a | b`", "c"] && TypedTables.cells("| {{doc:csv}} | x |")?.cells == ["{{doc:csv}}", "x"])
        let known = [AskResults.Known(id: "r1", seen: "Result r1: 2 rows.\na (INTEGER) | b (INTEGER)\n1 | 2\n3 | 4", canBeShown: true)!]
        // The typed rows of a result that is cited as a chart give way; the marker is left as it is, style and all, once.
        let cited = "As a chart:\n" + lines.joined(separator: "\n") + "\nDone."
        #expect(AskResults.withTablesForTypedRows(in: cited, known: known) == "As a chart:\n{{result:r1|chart}}\nDone.")
        let above = "{{result:r1|chart}}\n\n" + lines.prefix(4).joined(separator: "\n")
        #expect(AskResults.withTablesForTypedRows(in: above, known: known) == "{{result:r1|chart}}\n")
        // Not cited: the marker that is put in is the plain one (a table), never a chart.
        #expect(AskResults.withTablesForTypedRows(in: lines.prefix(4).joined(separator: "\n"), known: known) == "{{result:r1}}\n")
        // A table that is no result's stays whole with a chart marker under it.
        let own = "| a | b |\n|---|---|\n| 7 | 8 |\n{{result:r1|chart}}"
        #expect(AskResults.withTablesForTypedRows(in: own, known: known) == own)

        // In a turn: the typed rows of one result are its table, the marker of the other its chart; neither takes the other's form.
        let scratch = try QAScratch()
        let window = try await shop(scratch)
        let perCountry = "SELECT country, count(*) AS customers FROM customers GROUP BY ALL ORDER BY country"
        let table = try await typed(window, perCountry, as: ["Country", "Customers"])
        asking(window, MockScript([.call(ToolName.runQuery, ["sql": perCountry]), .call(ToolName.runQuery, ["sql": byCountry]),
                                   .say("Customers:\n\n\(table)\n{{result:$2|chart}}\n\nThat is all.")]))
        let ask = window.ask
        ask.ask("customers and revenue by country")
        await ask.waitUntilIdle()
        try await waitUntil("the chart to be chosen") { ask.turns.first?.dataBlocks.last?.chart != nil }
        let turn = try #require(ask.turns.first)
        #expect(turn.dataBlocks.map(\.id) == ["r1", "r2"] && turn.dataBlocks.map(\.style) == [.table, .chart] && turn.dataBlocks[0].chart == nil && turn.dataBlocks[1].chart?.isShown == true, "\(turn.dataBlocks)")
        #expect(turn.answer == "Customers:\n\n{{result:r1}}\n\n{{result:r2|chart}}\n\nThat is all." && tables(turn).isEmpty && barsOnScreen(turn).isEmpty, "\(turn.answer)")
        await window.close()
    }

    /// While the answer of a turn that plots arrives: no bars, no table of typed rows, and the chart is there from the
    /// table's first row on and stays.
    @Test func whileAnAnswerWithAChartArrivesItsTypedTableIsNeverBarsAndTheChartStays() async throws {
        let scratch = try QAScratch()
        let window = try await shop(scratch)
        let table = try await typed(window, byCountry, as: ["Country", "Orders", "Revenue"])
        for answer in ["Revenue by country:\n\n\(table)\n\nAs a chart:\n\n{{result:$last|chart}}\n\nGermany leads.", "Revenue by country:\n\n\(table)\n{{result:$last}}", "{{result:$last}}\n\n\(table)\n\nDone."] {
            asking(window, MockScript([DemoScripts.plot(byCountry, bars), .say(answer)]), pieceLength: 1)
            let ask = window.newConversation()
            var layouts: [AskTurn] = []
            let before = ask.onChange
            ask.onChange = { change in
                before?(change)
                if let turn = ask.turns.last, !turn.answer.isEmpty, layouts.last != turn { layouts.append(turn) }
            }
            ask.ask("revenue by country as a bar chart")
            await ask.waitUntilIdle()
            #expect(layouts.count > answer.count / 2, "\(layouts.count) layouts")
            var sawChart = false
            for turn in layouts {
                #expect(barsOnScreen(turn).isEmpty && tables(turn).isEmpty, "\(turn.answer.suffix(60)): \(turn.blocks)")
                #expect(turn.dataBlocks.count <= 1 && turn.dataBlocks.allSatisfy { $0.style == .chart && $0.chart?.isShown == true }, "\(turn.answer.suffix(60)): \(turn.dataBlocks)")
                if sawChart { #expect(turn.dataBlocks.count == 1, "the chart went away at: \(turn.answer.suffix(60))") }
                if !turn.dataBlocks.isEmpty { sawChart = true }
                // (No half of a marker either.)
                #expect(!turn.blocks.contains { if case .prose(let text) = $0 { return text.contains("{{result") } else { return false } }, "\(turn.blocks)")
            }
            let turn = try #require(ask.turns.last)
            #expect(sawChart && turn.state == .finished && turn.dataBlocks.count == 1 && !turn.answer.contains("|---"), "\(turn.answer)")
        }
        // The same by the text alone, letter by letter, with what the model read of a chart: the result is there once its
        // first row is, also while a marker with a style is being written under the table.
        let seen = "Result r1: 2 rows.\na (INTEGER) | b (INTEGER)\n1 | 2\n3 | 4\nDrawn as chart r1: bar, x = a, y = b, 2 marks. The person sees the chart where your answer has {{result:r1}}."
        let known = [try #require(AskResults.Known(id: "r1", seen: seen, canBeShown: true))]
        let answer = "Both:\n\n| a | b |\n|---|---|\n| 1 | 2 |\n| 3 | 4 |\n{{result:r1|chart}}\nDone."
        var sawResult = false
        for end in answer.indices {
            let live = AskResults.withTablesForTypedRows(in: String(answer[...end]), known: known, streaming: true)
            let results = AnswerText.pieces(of: live, streaming: true).compactMap { piece -> String? in if case .result(let id, _) = piece { return id } else { return nil } }
            if sawResult { #expect(results == ["r1"], "\(answer[...end].suffix(30)): \(live)") }
            if !results.isEmpty { sawResult = true }
            #expect(results.count <= 1 && !AnswerText.pieces(of: live, streaming: true).contains { if case .prose(let text) = $0 { return text.contains("|") } else { return false } }, "\(live)")
        }
        #expect(sawResult)
        await window.close()
    }

    /// The "Chart" switch of a result that stands where the model typed its rows.
    @Test func theChartSwitchWorksOnAResultThatTookTheTypedTablesPlace() async throws {
        let scratch = try QAScratch()
        let window = try await shop(scratch)
        let table = try await typed(window, byCountry, as: ["Country", "Orders", "Revenue"])
        asking(window, MockScript([.call(ToolName.runQuery, ["sql": byCountry]), .say("Revenue by country:\n\n\(table)\n\nGermany leads.")]))
        let ask = window.ask
        ask.ask("revenue by country")
        await ask.waitUntilIdle()
        var block = try #require(ask.turns.first?.dataBlocks.first)
        #expect(ask.turns.first.map(kinds) == ["prose", "table", "prose"] && block.chart == nil && block.sql == byCountry)
        // The switch: a chart chosen from the rows that are held, kept with the block; the result stays a table with its chart above it.
        let slot = try #require(ask.slot(for: block.id))
        let choice = try #require(AskCharts.choose(for: try await AskCharts.table(of: slot.base), sql: block.sql))
        ask.setChart(AskChart(spec: choice.json, isShown: true), for: block.id)
        block = try #require(ask.turns.first?.dataBlocks.first)
        #expect(block.style == .table && block.chart?.isShown == true && AskCharts.facts(ofSpec: choice.json)?.channels == ["x": "country", "y": "revenue"])
        let scene = try AskCharts.scene(spec: choice.json, table: try await AskCharts.table(of: slot.base))
        #expect(AskCharts.line(id: block.id, scene: scene) == "chart r1: bar, x = country, y = revenue, 4 marks")
        #expect(ask.persisted.turns.first?.dataBlocks.first?.chart == block.chart)
        // Off again: the spec is kept, the table is what there is.
        ask.setChart(AskChart(spec: choice.json, isShown: false), for: block.id)
        #expect(ask.turns.first?.dataBlocks.first?.chart == AskChart(spec: choice.json, isShown: false) && ask.turns.first?.dataBlocks.first?.style == .table)
        // A later turn that types the same rows again shows the result again, with the switch as it was left.
        asking(window, MockScript([.say("As before:\n\n\(table)")]))
        ask.ask("again")
        await ask.waitUntilIdle()
        #expect(ask.turns.last?.dataBlocks.map(\.id) == ["r1"] && ask.turns.last?.dataBlocks.first?.chart?.isShown == false && ask.turns.last.map(tables)?.isEmpty == true, "\(String(describing: ask.turns.last?.blocks))")
        await window.close()
    }

    /// What the command line prints for a turn with a chart and a table of the model's own: the table as aligned text in
    /// the answer, the chart in its one line under the result's rows.
    @Test func theCommandLineHasTheChartsLineAndTheTypedTablesText() async throws {
        let scratch = try QAScratch()
        let window = try await shop(scratch)
        let own = "| Country | Note |\n|---|---|\n| DE | the home market |\n| US | growing |"
        let table = try await typed(window, byCountry, as: ["Country", "Orders", "Revenue"])
        asking(window, MockScript([DemoScripts.plot("SELECT * FROM (\(byCountry.replacingOccurrences(of: "\n", with: " ")))", bars), .say("Revenue by country:\n\n\(table)\n\nTwo of them:\n\n\(own)")]))
        let ask = window.ask
        ask.ask("revenue by country as a bar chart")
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        // (As AskCommand prints an answer: the prose blocks, with their typed tables aligned.)
        let prose = turn.blocks.compactMap { block -> String? in if case .prose(let text) = block { return text } else { return nil } }.joined(separator: "\n")
        #expect(TypedTables.withAlignedTables(prose) == "Revenue by country:\nTwo of them:\n\nCountry | Note\nDE      | the home market\nUS      | growing", "\(TypedTables.withAlignedTables(prose))")
        let block = try #require(turn.dataBlocks.first)
        let slot = try #require(ask.slot(for: block.id))
        let chart = try #require(block.chart)
        #expect(turn.dataBlocks.count == 1 && chart.isShown && block.sql.hasPrefix("FROM (FROM orders JOIN customers"))
        #expect(AskCharts.line(id: block.id, scene: try AskCharts.scene(spec: chart.spec, table: try await AskCharts.table(of: slot.base))) == "chart r1: bar, x = country, y = revenue, 4 marks")
        // --json: the answer as it is kept (the typed table of the result gone, the model's own as typed), the step with what was written and the chart.
        #expect(turn.answer == "Revenue by country:\n\n{{result:r1}}\n\n\nTwo of them:\n\n\(own)" && prose.contains(own))
        let record = try #require(turn.steps.first?.jsonRecord)
        #expect((record["written"] as? String)?.hasPrefix("SELECT * FROM (FROM orders") == true && (record["sql"] as? String)?.hasPrefix("FROM (FROM orders") == true && record["tool"] as? String == ToolName.plot)
        await window.close()
    }
}

@Suite @MainActor struct ChartsAndTypedTablesAcrossLaunches {
    /// Three tabs: a chart that was asked for (its statement written with a star), a result where a table was typed with
    /// its "Chart" switch on, a table of the model's own. After a quit each is back as it was drawn.
    @Test func aChartATypedTableAndTabsComeBackAsTheyWereDrawn() async throws {
        let scratch = try QAScratch()
        let file = scratch.file("shop.duckdb")
        var window = try await shop(scratch, .file(file), persistent: true)
        let table = try await typed(window, byCountry, as: ["Country", "Orders", "Revenue"])
        let own = "| Table | Rows |\n|---|---|\n| **customers** | 200 |\n| orders | 5,000 |"
        let written = "SELECT * FROM (\(byCountry.replacingOccurrences(of: "\n", with: " ")))"

        asking(window, MockScript([DemoScripts.plot(written, bars), .say("Revenue by country:\n\n{{result:$last}}\n\n\(table)")]))
        let first = window.ask
        first.ask("revenue by country as a bar chart")
        await first.waitUntilIdle()
        asking(window, MockScript([.call(ToolName.runQuery, ["sql": byCountry]), .say("Revenue by country:\n\n\(table)\n\nGermany leads.")]))
        let second = window.newConversation()
        second.ask("revenue by country")
        await second.waitUntilIdle()
        let slot = try #require(second.slot(for: "r1"))
        let choice = try #require(AskCharts.choose(for: try await AskCharts.table(of: slot.base), sql: byCountry))
        second.setChart(AskChart(spec: choice.json, isShown: true), for: "r1")
        window.rename(second, to: "With a table")
        asking(window, MockScript([.say("Two tables:\n\n\(own)\n\nThat is the shop.")]))
        let third = window.newConversation()
        third.ask("what is in here?")
        await third.waitUntilIdle()
        try await waitUntil("the rows to be kept") { (first.turns + second.turns).flatMap(\.dataBlocks).allSatisfy { $0.keptID != nil } }
        window.selectConversation(1)
        window.saveNow()
        let before = window.conversations.map(\.turns)
        #expect(before.map { $0.map(kinds) } == [[["prose", "chart"]], [["prose", "table", "prose"]], [["prose"]]], "\(before.map { $0.map(kinds) })")
        await window.close()

        window = try await scratch.window(.file(file), persistent: true)
        #expect(window.conversations.count == 3 && window.selectedConversation == 1 && window.conversations.map(\.title) == ["revenue by country as a bar chart", "With a table", "what is in here?"])
        func same(_ turn: AskTurn, _ other: AskTurn) -> Bool {
            var turn = turn
            turn.askedAt = other.askedAt
            return turn == other
        }
        for (index, conversation) in window.conversations.enumerated() {
            #expect(conversation.turns.count == 1 && same(conversation.turns[0], before[index][0]), "tab \(index + 1): \(conversation.turns)")
        }
        // The chart that was asked for: its block, its rows, the statement as it ran and as it was written.
        let plotted = try #require(window.conversations[0].turns.first)
        let chart = try #require(plotted.dataBlocks.first)
        #expect(chart.style == .chart && chart.chart?.isShown == true && chart.sql.hasPrefix("FROM (FROM orders") && plotted.steps.first?.written == written && plotted.steps.first?.chart == bars)
        #expect(window.conversations[0].slot(for: chart.id)?.base.rowCount == 4 && tables(plotted).isEmpty)
        // The result where the table was typed: a table with its chart on, drawn from the rows that came back.
        let replaced = try #require(window.conversations[1].turns.first)
        let block = try #require(replaced.dataBlocks.first)
        let back = try #require(window.conversations[1].slot(for: block.id))
        #expect(block.style == .table && block.chart == AskChart(spec: choice.json, isShown: true) && tables(replaced).isEmpty && barsOnScreen(replaced).isEmpty)
        #expect(AskCharts.line(id: block.id, scene: try AskCharts.scene(spec: choice.json, table: try await AskCharts.table(of: back.base))) == "chart r1: bar, x = country, y = revenue, 4 marks")
        // The model's own table: prose that is drawn as a table again.
        let typedTurn = try #require(window.conversations[2].turns.first)
        #expect(typedTurn.dataBlocks.isEmpty && tables(typedTurn).map(\.typed) == [TypedTable(header: ["Table", "Rows"], rows: [["**customers**", "200"], ["orders", "5,000"]])])
        await window.close()
    }

    /// States of before: without `written`, without `chart`, without either; each is read as it was and written back the same.
    @Test func statesOfBeforeLoadUnchanged() throws {
        let plain = #"{"id":"c1","kind":"query","title":"Ran a query","sql":"SELECT * FROM t","outcome":"3 rows","isError":false,"isRepair":false,"isRunning":false,"resultID":"r1","seen":"Result r1: 3 rows."}"#
        let withChart = #"{"id":"c2","kind":"query","title":"Drew a chart","sql":"SELECT * FROM t","outcome":"3 rows","isError":false,"isRepair":false,"isRunning":false,"resultID":"r2","chart":"auto"}"#
        let withWritten = #"{"id":"c3","kind":"query","title":"Ran a query","sql":"FROM t","written":"SELECT * FROM t","outcome":"3 rows","isError":false,"isRepair":false,"isRunning":false,"resultID":"r3"}"#
        func members(_ json: String) throws -> NSDictionary { try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? NSDictionary) }
        for (json, written, chart) in [(plain, nil, nil), (withChart, nil, "auto"), (withWritten, "SELECT * FROM t", nil)] as [(String, String?, String?)] {
            let step = try JSONDecoder().decode(AskStep.self, from: Data(json.utf8))
            #expect(step.written == written && step.chart == chart)
            // (Nothing is added and nothing is lost: a statement kept with its star stays as it was kept.)
            #expect(try members(String(decoding: try JSONEncoder().encode(step), as: UTF8.self)) == members(json))
        }
        // A block of before the charts, and a conversation of before the tabs, the tables and the charts with a table typed into its prose.
        let block = #"{"id":"r1","sql":"SELECT * FROM t","style":"table","rowCount":3,"columnNames":["a"],"isComplete":true,"keptID":"k1"}"#
        let kept = try JSONDecoder().decode(AskDataBlock.self, from: Data(block.utf8))
        #expect(kept.chart == nil && kept.style == .table && kept.sql == "SELECT * FROM t")
        #expect(try members(String(decoding: try JSONEncoder().encode(kept), as: UTF8.self)) == members(block))
        var turn = AskTurn(question: "what is there?")
        turn.steps = [try JSONDecoder().decode(AskStep.self, from: Data(plain.utf8))]
        turn.answer = "Two tables:\n\n| Table | Rows |\n|---|---|\n| customers | 400 |\n\n{{result:r1}}"
        turn.blocks = [.prose("Two tables:\n\n| Table | Rows |\n|---|---|\n| customers | 400 |"), .data(kept)]
        turn.state = .finished
        let conversation = PersistedConversation(turns: [turn])
        let back = try JSONDecoder().decode(PersistedConversation.self, from: JSONEncoder().encode(conversation))
        #expect(back == conversation && back.turns.first.map(kinds) == ["prose", "table"] && back.turns.first.map(tables)?.first?.typed.rows == [["customers", "400"]])
        #expect(back.turns.first?.forHistory.steps.map(\.tool) == [ToolName.runQuery] && back.turns.first?.forHistory.steps.first?.arguments == ["sql": "SELECT * FROM t"])
    }
}
