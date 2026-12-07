// What the tests of the runtime share: a scratch folder with a stand-in for the helper
// (Fixtures/fake-llama-server.py: the same command line and endpoints as llama-server, and
// its ways of failing), a model file that is only a name, and reading what the stand-in saw.
import Assistant
@testable import AssistantLlama
import Foundation
import Testing

final class Rig: @unchecked Sendable {
    let folder: URL
    let state: URL
    let modelFile: URL
    let helper: LlamaHelper
    let assistant: LlamaAssistant
    static let cheatSheet = "# DuckDB 2.0 SQL cheat-sheet\n- GROUP BY ALL"

    struct Models: LlamaModelFiles {
        var file: URL
        var context = 16_384
        func modelFile(for id: String) -> LlamaModelFile? {
            id == "missing" ? nil : LlamaModelFile(id: id, name: "Test Model", file: id == "gone" ? file.appendingPathExtension("gone") : file, contextTokens: context)
        }
    }

    static var fake: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/fake-llama-server.py") }

    init(mode: String = "ok", answers: [Any]? = nil, idleSeconds: Double = 0, executable: URL? = nil, context: Int = 16_384,
         gpuLayers: Int = LlamaHelperConfiguration.allLayers) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("assistant-llama-\(UUID().uuidString)", isDirectory: true)
        state = folder.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        modelFile = folder.appendingPathComponent("model.gguf")
        try Data("GGUF".utf8).write(to: modelFile)
        var environment = ["FAKE_LLAMA_MODE": mode, "FAKE_LLAMA_STATE": state.path]
        if let answers {
            let file = folder.appendingPathComponent("answers.json")
            try JSONSerialization.data(withJSONObject: answers).write(to: file)
            environment["FAKE_LLAMA_ANSWERS"] = file.path
        }
        helper = LlamaHelper(configuration: LlamaHelperConfiguration(executable: executable ?? Self.fake, idleSeconds: idleSeconds, startTimeout: 20,
                                                                     stateDirectory: folder.appendingPathComponent("run"), environment: environment,
                                                                     gpuLayers: gpuLayers))
        assistant = LlamaAssistant(helper: helper, models: Models(file: modelFile, context: context), cheatSheet: Self.cheatSheet)
    }

    func close() async {
        await helper.stop()
        try? FileManager.default.removeItem(at: folder)
    }

    /// Everything the stand-in wrote down: its starts and the requests it got.
    var notes: [[String: Any]] {
        guard let text = try? String(contentsOf: state.appendingPathComponent("requests.jsonl"), encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }
    var requests: [[String: Any]] { notes.compactMap { $0["body"] as? [String: Any] } }
    var launches: [[String]] { notes.compactMap { $0["start"] as? [String] } }

    func messages(_ request: Int) -> [(role: String, content: String)] {
        guard requests.indices.contains(request) else { return [] }
        return (requests[request]["messages"] as? [[String: Any]] ?? []).map { (($0["role"] as? String) ?? "", ($0["content"] as? String) ?? "") }
    }

    func events(_ request: SQLRequest) async -> [DraftEvent] {
        var out: [DraftEvent] = []
        for await event in assistant.draft(request) { out.append(event) }
        return out
    }
}

func request(_ question: String = "How many ducks?", model: String = "test", schema: String = "main.ducks (table)\n  id BIGINT", attempts: [SQLAttempt] = [],
             previous: PreviousStatement? = nil, documentation: [DocPassage] = []) -> SQLRequest {
    SQLRequest(model: model, question: question, brief: "the app's brief", schema: schema, documentation: documentation, previous: previous, attempts: attempts)
}

func isAlive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 }

func waitUntil(_ seconds: Double = 5, _ condition: () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 30_000_000)
    }
    return await condition()
}

/// A binder that refuses what it is told to.
struct ScriptedBinder: StatementBinder {
    var refusals: [String: String]
    func bindingError(of sql: String) async -> String? { refusals[sql] }
}

/// The app's side of the loop, scripted: what each statement returns, and what was asked for.
final class ScriptedTools: ToolExecutor, @unchecked Sendable {
    let tools = [ToolSpec(name: ToolName.listTables, summary: "Lists the tables."),
                 ToolSpec(name: ToolName.runQuery, summary: "Runs one read-only query.", parameters: [ToolParameter("sql", "One statement.")]),
                 ToolSpec(name: ToolName.proposeStatement, summary: "Proposes a change.", parameters: [ToolParameter("sql", "One statement."), ToolParameter("reason", "Why.", required: false)])]
    private let lock = NSLock()
    private var made: [ToolCall] = []
    var results: [String: ToolResult]
    /// Statements the app runs in another form than they were written: written, and as run (`ToolResult.ranArguments`).
    var ran: [String: String]
    init(_ results: [String: ToolResult] = [:], ran: [String: String] = [:]) { self.results = results; self.ran = ran }
    var calls: [ToolCall] { lock.withLock { made } }
    func call(_ call: ToolCall) async -> ToolResult {
        lock.withLock { made.append(call) }
        let sql = call.arguments["sql"] ?? ""
        var result = results[sql] ?? ToolResult(text: "Result r1: 1 row.\nn (BIGINT)\n1", resultID: "r1")
        if let other = ran[sql] { result.ranArguments = call.arguments.merging(["sql": other]) { $1 } }
        return result
    }
}

func call(_ sql: String, say: String? = nil) -> [String: Any] {
    var object: [String: Any] = ["tool": ToolName.runQuery, "arguments": ["sql": sql]]
    if let say { object["say"] = say }
    return object
}

extension Rig {
    func events(_ request: AskRequest, tools: ToolExecutor) async -> [AssistantEvent] {
        var out: [AssistantEvent] = []
        for await event in assistant.ask(request, tools: tools) { out.append(event) }
        return out
    }
    func rawMessages(_ request: Int) -> [[String: Any]] {
        requests.indices.contains(request) ? (requests[request]["messages"] as? [[String: Any]] ?? []) : []
    }
}

extension AssistantEvent {
    var isStatus: Bool { if case .status = self { return true } else { return false } }
    var said: String? { if case .text(let text) = self { return text } else { return nil } }
}
