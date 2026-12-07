// `DuckDB --ask "<question>" [--then "<follow-up>"]... [--database <file>]`, and the same as
// a program of its own, `duckdb-ask "<question>" ...` (Sources/DuckDBAsk; it builds on
// Linux too): a conversation without a window, through exactly what the Ask surface uses
// (`AskConversationModel`, the app's tools on the engine, the real assistant): the model works as an agent, running
// read-only DuckDB statements until it can answer. For every question the steps (the
// statement, what came back), the answer, the result under it and the timings are printed.
//
//   --then <question>   a follow-up in the same conversation (any number)
//   --database <file>   the DuckDB file to ask about (opened read-only); without it, an empty database in memory
//   --model <file>      a GGUF file to answer with; without it, the first model that is ready
//                       (the catalogue's order, then imported files; see LlamaRuntime.swift for where they are looked for)
//   --rows <n>          how many rows of a result to print (default 20)
//   --steps <n>         the most statements the model may run for a question (default 8)
//   --pipeline          the fixed pipeline (one statement, bound and repaired) instead of the agent
//   --json <file>       also write the conversation as JSON (for evaluation: every turn with its steps as the
//                       model read them, the answer, the results with up to --json-rows rows (default 200), the proposals;
//                       a step of the plot tool with the chart as it was asked for, a result that is shown as a chart
//                       with its spec, mark, channels, the rows it is drawn from and its line of text)
//
// Where things are, for a run that is not on the Mac the app is installed on (each is also an
// environment variable, see LlamaRuntime.swift; nothing below changes what the model is asked
// or how its answer is treated):
//   --llama-server <file>   the helper program (DUCKDB_APP_LLAMA_SERVER)
//   --knowledge <folder>    the folder with duckdb-cheatsheet.md and docs.duckdb (DUCKDB_APP_ASSISTANT_RESOURCES)
//   --models <folder>       a folder of GGUF files to choose from (DUCKDB_APP_MODELS_DIR)
//   --cache <folder>        where everything this run writes goes: the helper's pid file, the
//                           results' scratch files, unpacked archives (DUCKDB_APP_CACHE_DIR; without it:
//                           the app's own folder, the temporary folder, the account's caches)
//   --gpu-layers <n>        how many of the model's layers the helper puts on the GPU (DUCKDB_APP_GPU_LAYERS);
//                           without it all of them, as in the app; 0 is the processor only
//
// Exits 0 when every question was answered, 1 otherwise. The helper is stopped before leaving.
import Assistant
import AssistantLlama
import DuckDBEngine
import Foundation
import Workbench

public enum AskCommand {
    public static let argument = "--ask"

    /// `home`: the home folder in effect (what ~ means to DuckDB and to the model). `program`:
    /// how the command is spelled, for the usage line.
    public static func run(_ arguments: [String], home: String, program: String = "DuckDB --ask") -> Never {
        var questions: [String] = []
        var database: String?
        var model: String?
        var places: [String: String] = [:]
        var rows = 20, steps = 8
        var pipeline = false
        var json: String?
        var jsonRows = 200
        var index = 0
        while index < arguments.count {
            let next = index + 1 < arguments.count ? arguments[index + 1] : nil
            switch arguments[index] {
            case "--database": database = next; index += 1
            case "--model": model = next; index += 1
            case "--rows": rows = next.flatMap(Int.init) ?? rows; index += 1
            case "--steps": steps = next.flatMap(Int.init) ?? steps; index += 1
            case "--then": if let next { questions.append(next) }; index += 1
            case "--pipeline": pipeline = true
            case "--json": json = next; index += 1
            case "--json-rows": jsonRows = next.flatMap(Int.init) ?? jsonRows; index += 1
            case "--llama-server": places["DUCKDB_APP_LLAMA_SERVER"] = next; index += 1
            case "--knowledge": places["DUCKDB_APP_ASSISTANT_RESOURCES"] = next; index += 1
            case "--models": places["DUCKDB_APP_MODELS_DIR"] = next; index += 1
            case "--cache": places["DUCKDB_APP_CACHE_DIR"] = next; index += 1
            case "--gpu-layers": places["DUCKDB_APP_GPU_LAYERS"] = next.flatMap(Int.init).map(String.init); index += 1
            default: questions.append(arguments[index])
            }
            index += 1
        }
        guard !questions.isEmpty else {
            print("usage: \(program) \"<question>\" [--then \"<follow-up>\"]... [--database <file>] [--model <file.gguf>] [--rows <n>] [--steps <n>] [--pipeline]")
            exit(2)
        }
        Task { @MainActor in
            let code = await converse(questions, home: home, places: places, database: database, model: model, rows: rows, steps: steps, pipeline: pipeline, json: json, jsonRows: jsonRows)
            exit(code)
        }
        dispatchMain()
    }

    @MainActor
    private static func converse(_ questions: [String], home: String, places: [String: String], database: String?, model: String?, rows: Int, steps: Int, pipeline: Bool,
                                 json: String? = nil, jsonRows: Int = 200) async -> Int32 {
        var record: [[String: Any]] = []
        defer {
            if let json, let data = try? JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: json), options: .atomic)
            }
        }
        var environment = ProcessInfo.processInfo.environment
        if let model { environment["DUCKDB_APP_MODEL_PATH"] = model }
        environment.merge(places) { _, given in given }
        guard let runtime = LlamaRuntime.make(home: home, environment: environment) else {
            print("failed: the model's helper is not in this build (scripts/build-llama.sh)")
            return 1
        }
        let entries = await runtime.library.entries()
        let wanted = model.map { URL(fileURLWithPath: $0).standardizedFileURL }
        guard let entry = entries.first(where: { entry in
            guard let file = runtime.library.modelFile(for: entry.id)?.file else { return false }
            return wanted == nil || file.standardizedFileURL == wanted
        }), let file = runtime.library.modelFile(for: entry.id)?.file else {
            print("failed: no model file is ready (set DUCKDB_APP_MODEL_PATH or pass --model <file.gguf>)")
            return 1
        }
        runtime.assistant.usesAgent = !pipeline
        // (--cache: this run's scratch files and unpacked archives are kept there and nowhere else.)
        let cache = LlamaRuntime.setting("CACHE_DIR", environment).map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let cache { AskFileFacts.archiveRoot = cache.appendingPathComponent("Unpacked", isDirectory: true) }
        let scratch = (cache ?? URL(fileURLWithPath: NSTemporaryDirectory())).appendingPathComponent("duckdb-ask-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        var failed = false
        do {
            let engine = try LocalEngine(configuration: .init(resultStoreDirectory: scratch.appendingPathComponent("results")))
            var options = InstanceOptions(readOnly: database != nil)
            options.autoinstallExtensions = false
            options.extensionDirectory = scratch.appendingPathComponent("extensions")
            let instance = try await engine.open(database.map { .file(URL(fileURLWithPath: $0)) } ?? .memory, options: options)
            let conversation = AskConversationModel()
            conversation.assistant = runtime.assistant
            if let pack = LlamaRuntime.docsPack(environment: environment) {
                conversation.knowledge = KnowledgePack(engine: engine, file: pack)
                print("documentation: \(pack.path)")
            }
            conversation.model = { entry }
            conversation.keepsResults = false
            conversation.maxToolCalls = steps
            // (The home in effect: DuckDB expands ~ with it, so the model must be told the same one.)
            conversation.homeDirectory = home
            conversation.attach(instance, syntax: engine.syntax, persistence: nil)
            print("model: \(entry.name) (\(file.path)), \(pipeline ? "fixed pipeline" : "agent, at most \(steps) steps a question")")
            for question in questions {
                print("\n=== \(question)")
                // "drop:<path>" is a file or folder dropped on the conversation: it is investigated without a question.
                let asked = question.hasPrefix("drop:") ? conversation.investigate([URL(fileURLWithPath: String(question.dropFirst(5)))]) : conversation.ask(question)
                guard let id = asked else { print("failed: could not ask"); failed = true; continue }
                await conversation.waitUntilIdle()
                guard let turn = conversation.turns.first(where: { $0.id == id }) else { continue }
                for (number, step) in turn.steps.enumerated() where step.kind != .thought {
                    print("step \(number + 1): \(step.title)" + (step.isError ? " (failed)" : ""))
                    if let sql = step.sql { print(indented(sql, by: "    ")) }
                    if let seen = step.seen ?? step.outcome { print(indented(seen.split(separator: "\n", omittingEmptySubsequences: false).prefix(8).joined(separator: "\n"), by: "    > ")) }
                }
                if let failure = turn.failure { print("failed: \(failure)"); failed = true }
                if turn.state != .finished { failed = true }
                let prose = turn.blocks.compactMap { block -> String? in if case .prose(let text) = block { return text } else { return nil } }.joined(separator: "\n")
                print("answer (\(turn.state.rawValue), \(turn.steps.filter { $0.kind != .thought }.count) steps, \(String(format: "%.1f", turn.seconds ?? 0)) s):")
                // (A table the model typed is printed as aligned text; the record for --json keeps the prose as it is.)
                print(indented(prose.isEmpty ? "(none)" : TypedTables.withAlignedTables(prose), by: "  "))
                for block in turn.dataBlocks {
                    guard let slot = conversation.slot(for: block.id) else { continue }
                    let handle = slot.base
                    print("result \(block.id): \(handle.rowCount) \(handle.rowCount == 1 ? "row" : "rows")\(handle.isComplete ? "" : " (the first)") of")
                    print(indented(block.sql, by: "    "))
                    if let page = try? await handle.page(offset: 0, count: min(rows, handle.rowCount)) {
                        print("  " + handle.columns.map(\.name).joined(separator: " | "))
                        for row in 0..<page.rowCount {
                            print("  " + (0..<handle.columns.count).map { cut(page.text(row: row, column: $0) ?? "NULL") }.joined(separator: " | "))
                        }
                        if handle.rowCount > page.rowCount { print("  … \(handle.rowCount - page.rowCount) more") }
                    }
                    // A result that is shown as a chart, in one line: "chart r3: bar, x = region, y = revenue, 12 marks".
                    if let chart = await chartFacts(of: block, handle: handle) { print(chart["line"] as? String ?? "") }
                }
                for proposal in turn.proposals { print("proposed (not run):\n" + indented(proposal.sql, by: "    ")) }
                if let suggestions = turn.suggestions, !suggestions.isEmpty { print("offered:\n" + indented(suggestions.joined(separator: "\n"), by: "  - ")) }
                if json != nil {
                    var results: [[String: Any]] = []
                    for block in turn.dataBlocks {
                        guard let slot = conversation.slot(for: block.id) else { continue }
                        let handle = slot.base
                        var entry: [String: Any] = ["id": block.id, "sql": block.sql, "rowCount": handle.rowCount, "complete": handle.isComplete,
                                                    "columns": handle.columns.map(\.name), "types": handle.columns.map(\.shortTypeName)]
                        if let page = try? await handle.page(offset: 0, count: min(jsonRows, handle.rowCount)) {
                            entry["rows"] = (0..<page.rowCount).map { row in (0..<handle.columns.count).map { page.text(row: row, column: $0) as Any? ?? NSNull() } }
                        }
                        if let chart = await chartFacts(of: block, handle: handle) { entry["chart"] = chart }
                        results.append(entry)
                    }
                    record.append([
                        "question": question, "state": turn.state.rawValue, "failure": turn.failure as Any? ?? NSNull(), "seconds": turn.seconds ?? 0,
                        "answer": turn.answer, "prose": prose,
                        "steps": turn.steps.map(\.jsonRecord),
                        "results": results,
                        "proposals": turn.proposals.map { ["sql": $0.sql, "reason": $0.reason] },
                    ])
                }
            }
            conversation.detach()
        } catch {
            print("failed: \(error)")
            failed = true
        }
        await runtime.assistant.helper.stop()
        return failed ? 1 : 0
    }

    /// What a program without a screen can say of a result's chart (one the model drew with `plot`, or `{{result:r3|chart}}`):
    /// the one line, the spec, its mark, what stands on its channels, and how many rows it is drawn from. `nil`: no chart is shown.
    private static func chartFacts(of block: AskDataBlock, handle: any ResultHandle) async -> [String: Any]? {
        guard let chart = block.chart, chart.isShown else { return nil }
        var facts: [String: Any] = ["rows": handle.rowCount, "spec": (try? JSONSerialization.jsonObject(with: Data(chart.spec.utf8))) ?? chart.spec]
        if let known = AskCharts.facts(ofSpec: chart.spec) { facts["mark"] = known.mark; facts["channels"] = known.channels }
        do {
            let scene = try AskCharts.scene(spec: chart.spec, table: try await AskCharts.table(of: handle))
            facts["line"] = AskCharts.line(id: block.id, scene: scene)
            facts["valid"] = true
        } catch {
            facts["line"] = "chart \(block.id): not drawn: \(error.localizedDescription)"
            facts["valid"] = false
        }
        return facts
    }

    private static func cut(_ text: String) -> String { text.count > 60 ? String(text.prefix(60)) + "…" : text }
    private static func indented(_ text: String, by prefix: String) -> String { text.split(separator: "\n", omittingEmptySubsequences: false).map { prefix + $0 }.joined(separator: "\n") }
}
