// The real thing, end to end: the real helper, a real model, DuckDB through the engine's
// contract. Skipped unless DUCKDB_APP_MODEL_PATH names a GGUF file (the helper is the
// checkout's build/llama/out/universal/llama-server, or DUCKDB_APP_LLAMA_SERVER):
//
//   DUCKDB_APP_MODEL_PATH=/path/to/Qwen3.5-9B-Q4_K_M.gguf swift test --filter AssistantLlamaTests.TheRealModel
//
// Three questions and a follow-up against a small scratch database: every statement must
// bind (with the repair loop) and return rows. Then a question is cancelled in the middle
// of its answer, and the next one must be answered. Prints questions, SQL, rounds, rows
// and timings; the helper is stopped at the end.
import Assistant
@testable import AssistantLlama
#if canImport(Darwin)
import Darwin
#endif
import DuckDBEngine
import Foundation
import Testing
import Workbench

private let modelPath = ProcessInfo.processInfo.environment["DUCKDB_APP_MODEL_PATH"] ?? ""

@Suite struct TheRealModel {
    static let tables = [
        """
        CREATE TABLE customers AS
        SELECT i AS customer_id, 'Customer ' || i AS customer_name,
               ['Germany', 'Netherlands', 'France', 'United States', 'Japan', 'Brazil', 'Germany', 'United States'][1 + i % 8] AS country,
               DATE '2023-01-01' + CAST(i * 3 AS INTEGER) AS signup_date, i % 6 <> 0 AS is_active
        FROM range(1, 401) t(i)
        """,
        """
        CREATE TABLE orders AS
        SELECT i AS order_id, 1 + (i * 7) % 400 AS customer_id, (15 + (i * 37) % 480)::DECIMAL(12,2) AS order_total,
               TIMESTAMP '2026-01-01' + INTERVAL (i * 41) MINUTE AS ordered_at
        FROM range(1, 9001) t(i)
        """,
    ]

    struct Answer {
        var sql: String
        var drafts: Int
        var rows: Int
        var columns: [String]
        var first: [String]
        var seconds: Double
    }

    final class Reports: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [LlamaDraftReport] = []
        func add(_ report: LlamaDraftReport) { lock.withLock { list.append(report) } }
        func take() -> [LlamaDraftReport] { lock.withLock { defer { list = [] }; return list } }
    }

    /// The pipeline as the app runs it: schema, drafts bound by DuckDB and repaired, the run.
    static func ask(_ question: String, previous: PreviousStatement? = nil, model: LlamaModelFile, assistant: LlamaAssistant, tools: AskTools, reports: Reports) async throws -> Answer {
        let began = Date()
        let schema = await tools.schemaDigest(maxCharacters: max(2_000, model.contextTokens * 2))
        let request = SQLRequest(model: model.id, question: question, schema: schema, previous: previous)
        var bound: (sql: String, drafts: Int)?
        var trace: [String] = []
        for await event in assistant.sql(for: request, binder: tools) {
            switch event {
            case .candidate(let sql), .repaired(let sql): trace.append("    draft: " + sql.replacingOccurrences(of: "\n", with: " "))
            case .bindError(_, let message): trace.append("    DuckDB: " + (message.split(separator: "\n").first.map(String.init) ?? message))
            case .final(let sql, let drafts): bound = (sql, drafts)
            case .unbound(_, let message): trace.append("    unbound: " + message)
            case .failed(let error): trace.append("    failed: " + error.message)
            default: break
            }
            if event.isLast { break }
        }
        let generated = Date().timeIntervalSince(began)
        print("Q: \(question)")
        let final = try #require(bound, "no statement bound for: \(question)\n\(trace.joined(separator: "\n"))")
        if final.drafts > 1 { print(trace.joined(separator: "\n")) }
        print("  SQL: " + final.sql.replacingOccurrences(of: "\n", with: "\n       "))
        #expect(await tools.isRead(final.sql), "not a plain read: \(final.sql)")
        let outcome = try #require(await tools.run(final.sql, onProgress: nil))
        guard case .result(let handle) = outcome.status else { throw Failure(text: "no rows from: \(final.sql): \(outcome.status)") }
        defer { handle.dispose() }
        let page = try await handle.page(offset: 0, count: min(5, handle.rowCount))
        let first = (0..<page.rowCount).map { row in (0..<handle.columns.count).map { page.text(row: row, column: $0) ?? "NULL" }.joined(separator: " | ") }
        let drafts = reports.take()
        let load = drafts.compactMap(\.loadSeconds).reduce(0, +)
        print(String(format: "  rounds: %d, rows: %d, question to statement: %.2f s%@, DuckDB: %.3f s", final.drafts, handle.rowCount, generated - load,
                     load > 0 ? String(format: " (after %.2f s to load the model)", load) : "", outcome.elapsed))
        for draft in drafts {
            print(String(format: "    generation: prompt %d tokens (%d cached) in %.2f s, %d tokens written in %.2f s (%.0f tokens/s)", draft.usage.promptTokens, draft.usage.cachedTokens,
                         draft.usage.promptSeconds, draft.usage.answerTokens, draft.usage.answerSeconds, draft.usage.tokensPerSecond))
        }
        print("  " + handle.columns.map(\.name).joined(separator: " | "))
        for line in first { print("  " + line) }
        return Answer(sql: final.sql, drafts: final.drafts, rows: handle.rowCount, columns: handle.columns.map { "\($0.name) \($0.typeName)" }, first: first, seconds: generated)
    }

    struct Failure: Error, CustomStringConvertible {
        var text: String
        var description: String { text }
    }

    /// The helper's memory as the system counts it for memory pressure (its physical footprint).
    static func footprint(_ pid: Int32) -> UInt64? {
        #if canImport(Darwin)
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return status == 0 ? info.ri_phys_footprint : nil
        #else
        // Linux: what is resident (a model on the GPU is not in it).
        guard let status = try? String(contentsOfFile: "/proc/\(pid)/status", encoding: .utf8),
              let line = status.split(separator: "\n").first(where: { $0.hasPrefix("VmRSS:") }),
              let kilobytes = UInt64(line.split(separator: " ").dropFirst().first ?? "") else { return nil }
        return kilobytes * 1024
        #endif
    }

    @Test(.enabled(if: !modelPath.isEmpty, "set DUCKDB_APP_MODEL_PATH to a GGUF file")) func threeQuestionsAFollowUpAndACancel() async throws {
        let file = URL(fileURLWithPath: modelPath)
        let executable = try #require(LlamaRuntime.helper(), "no llama-server: run scripts/build-llama.sh or set DUCKDB_APP_LLAMA_SERVER")
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("assistant-llama-real-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let library = LlamaModelLibrary(directory: scratch.appendingPathComponent("Models"), files: [file])
        let entry = try #require(await library.entries().first { library.modelFile(for: $0.id)?.file == file }, "the library does not list \(file.path)")
        let model = try #require(library.modelFile(for: entry.id))
        let helper = LlamaHelper(configuration: LlamaHelperConfiguration(executable: executable, idleSeconds: 0, stateDirectory: scratch.appendingPathComponent("run")))
        let assistant = LlamaAssistant(helper: helper, models: library, cheatSheet: LlamaRuntime.cheatSheet())
        let reports = Reports()
        assistant.onDraft = { reports.add($0) }

        // The scratch database: a file, written by the engine, then asked about on a session of its own.
        let engine = try LocalEngine(configuration: .init(resultStoreDirectory: scratch.appendingPathComponent("results")))
        var options = InstanceOptions()
        options.autoinstallExtensions = false
        options.extensionDirectory = scratch.appendingPathComponent("extensions")
        let instance = try await engine.open(.file(scratch.appendingPathComponent("shop.duckdb")), options: options)
        let setup = try instance.newSession()
        for statement in Self.tables {
            if case .failed(let error) = await setup.run(statement, onProgress: nil).status { Issue.record("\(error)") }
        }
        let tools = AskTools(instance: instance, session: try instance.newSession(), syntax: engine.syntax, policy: AskPolicy.policy(from: .standard), knowledge: nil)
        print("model: \(entry.name) [\(entry.id)], \(ByteText.size(entry.downloadBytes)), context \(model.contextTokens)")

        do {
            let first = try await Self.ask("How many customers are there in each country? Most customers first.", model: model, assistant: assistant, tools: tools, reports: reports)
            #expect(first.rows == 6 && first.first.first?.contains("100") == true, "Germany and the United States have 100 customers each: \(first.first)")
            if let pid = helper.processIdentifier, let bytes = Self.footprint(pid) {
                print(String(format: "helper: load to ready %.2f s, memory footprint after the first answer %.2f GB", await helper.lastLoadSeconds ?? 0, Double(bytes) / 1e9))
            }
            let second = try await Self.ask("What was the total revenue per month in 2026?", model: model, assistant: assistant, tools: tools, reports: reports)
            #expect(second.rows >= 8 && second.rows <= 12)
            let third = try await Self.ask("Who are the top 5 customers by total order value? Show the name, the country and the total.", model: model, assistant: assistant, tools: tools, reports: reports)
            #expect(third.rows == 5 && third.columns.count == 3)
            // A follow-up: the previous statement goes with the question.
            let previous = PreviousStatement(question: "Who are the top 5 customers by total order value? Show the name, the country and the total.", sql: third.sql, columns: third.columns)
            let fourth = try await Self.ask("Only customers from Germany.", previous: previous, model: model, assistant: assistant, tools: tools, reports: reports)
            #expect(fourth.rows == 5 && fourth.first.allSatisfy { $0.contains("Germany") } || fourth.sql.contains("Germany"))

            // Cancelling: a long answer is asked for and dropped after its first status; the
            // helper must be free again at once (the next question is answered promptly).
            let long = SQLRequest(model: model.id, question: "Write a query with forty CTEs, one for each of forty different statistics of the orders table, and join them all.",
                                  schema: await tools.schemaDigest())
            let began = Date()
            let cancelled = Task {
                var count = 0
                for await _ in assistant.draft(long) { count += 1 }
                return count
            }
            try await Task.sleep(nanoseconds: 1_500_000_000)
            let stopAt = Date()
            cancelled.cancel()
            _ = await cancelled.value
            let stopped = Date().timeIntervalSince(stopAt)
            let after = try await Self.ask("How many orders are there?", model: model, assistant: assistant, tools: tools, reports: reports)
            print(String(format: "cancel: asked for a long answer, cancelled after %.1f s; the stream ended %.3f s later; the next question took %.2f s", stopAt.timeIntervalSince(began), stopped, after.seconds))
            #expect(stopped < 1 && after.rows == 1 && after.first == ["9000"] && after.seconds < 15)
            if let pid = helper.processIdentifier, let bytes = Self.footprint(pid) { print(String(format: "helper: memory footprint at the end %.2f GB", Double(bytes) / 1e9)) }
        } catch {
            await helper.stop()
            throw error
        }
        let pid = helper.processIdentifier
        await helper.stop()
        if let pid { #expect(kill(pid, 0) != 0, "the helper is still running") }
    }
}
