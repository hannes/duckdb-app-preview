// The real thing behind `Assistant`: a model that runs on this Mac writes the statement.
//
// `draft` is the fixed pipeline's call: one generation, from
// an `SQLRequest` to one statement (or a short answer in words). The repair loop is not
// here: it is the contract's `Assistant.sql(for:binder:)`, which calls `draft` again with
// DuckDB's message in `SQLRequest.attempts`. `ask`, the agent loop the app asks through,
// is in LlamaAgent.swift.
//
// This touches no database, no file of the person's and no network: it starts the helper
// (LlamaHelper.swift) with the chosen model file and talks to it on 127.0.0.1.
import Assistant
import Foundation

/// What one generation cost, for a log, a test or a command line.
public struct LlamaDraftReport: Sendable, Equatable {
    public var usage: LlamaUsage
    /// Seconds the model took to load, when this draft had to start the helper.
    public var loadSeconds: Double?
    /// Seconds from the request to the last token, loading included.
    public var seconds: Double
}

public final class LlamaAssistant: Assistant, @unchecked Sendable {
    public let helper: LlamaHelper
    let models: LlamaModelFiles
    let cheatSheet: String?
    private let lock = NSLock()
    private var reporter: (@Sendable (LlamaDraftReport) -> Void)?
    private var traceFolder: URL?
    private var agent = true
    /// How long one question may take as an agent, unless set otherwise (`agentSeconds`). The help quotes it.
    public static let defaultAgentSeconds = 180.0
    private var agentBudget = LlamaAssistant.defaultAgentSeconds
    private var traced = 0

    /// - Parameters:
    ///   - models: where a model's file is (the library).
    ///   - cheatSheet: the dialect cheat-sheet (`LlamaRuntime.cheatSheet`); `nil`: the request's brief is used.
    public init(helper: LlamaHelper, models: LlamaModelFiles, cheatSheet: String?) {
        self.helper = helper
        self.models = models
        self.cheatSheet = cheatSheet
    }

    /// Called after every generation that ended by itself.
    public var onDraft: (@Sendable (LlamaDraftReport) -> Void)? {
        get { lock.withLock { reporter } }
        set { lock.withLock { reporter = newValue } }
    }

    /// For development (`DUCKDB_APP_LLAMA_TRACE`, a folder): every request as it is sent to the
    /// helper and what the model wrote, one JSON file a generation. Never set in the app.
    public var traceDirectory: URL? {
        get { lock.withLock { traceFolder } }
        set { lock.withLock { traceFolder = newValue } }
    }

    func trace(_ chat: LlamaChat, output: String, usage: LlamaUsage? = nil) {
        let (folder, number): (URL?, Int) = lock.withLock { traced += 1; return (traceFolder, traced) }
        guard let folder, var object = (try? JSONSerialization.jsonObject(with: chat.body)) as? [String: Any] else { return }
        object["output"] = output
        // (What the helper counted: the prompt's size in tokens is measured here, not estimated.)
        if let usage { object["usage"] = ["promptTokens": usage.promptTokens, "answerTokens": usage.answerTokens] }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]).write(to: folder.appendingPathComponent(String(format: "draft-%03d.json", number)))
    }

    /// The agent loop (LlamaAgent.swift) is what the app asks through.
    public var supportsToolSession: Bool { true }
    public var prefersToolSession: Bool { lock.withLock { agent } }
    /// Off: the app goes back to the fixed pipeline around `draft`.
    public var usesAgent: Bool {
        get { lock.withLock { agent } }
        set { lock.withLock { agent = newValue } }
    }
    /// The most seconds one question may take in the loop before the model must answer.
    public var agentSeconds: Double {
        get { lock.withLock { agentBudget } }
        set { lock.withLock { agentBudget = newValue } }
    }

    public func unload() { helper.stopSoon() }

    public func draft(_ request: SQLRequest) -> AsyncStream<DraftEvent> {
        AsyncStream { continuation in
            let task = Task {
                let event = await self.generate(request) { continuation.yield($0) }
                if let event { continuation.yield(event) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// One generation. Returns the event that ends it (`nil` after words: the stream just ends).
    private func generate(_ request: SQLRequest, yield: @escaping @Sendable (DraftEvent) -> Void) async -> DraftEvent? {
        guard let model = models.modelFile(for: request.model) else { return .failed(.noModel) }
        guard let chat = LlamaPrompt.chat(for: request, cheatSheet: cheatSheet, contextTokens: model.contextTokens) else { return .failed(.contextFull) }
        let began = Date()
        await helper.begin()
        var loadSeconds: Double?
        // Twice at most: a helper that died under the question is started again once.
        for attempt in 0..<2 {
            let endpoint: LlamaEndpoint
            do {
                let wasRunning = await helper.isRunning
                endpoint = try await helper.ready(model: model.file, context: model.contextTokens, holding: true) { yield(.status("Loading \(model.name)…")) }
                if !wasRunning { loadSeconds = await helper.lastLoadSeconds }
            } catch {
                await helper.end()
                if Task.isCancelled { return .cancelled }
                return .failed((error as? AssistantError) ?? .runtime(error.localizedDescription))
            }
            if Task.isCancelled { await helper.end(); return .cancelled }
            if loadSeconds != nil { yield(.status("Writing a query…")) }
            var output = ""
            var streamedWords = 0
            var isWords: Bool?
            do {
                for try await piece in LlamaClient.chat(chat, at: endpoint) {
                    switch piece {
                    case .reasoning(let text): yield(.thinking(text))
                    case .toolCall: break
                    case .content(let text):
                        output += text
                        // Words are passed on as they come; a statement is given whole, at the end.
                        if isWords == nil {
                            let start = output.drop { $0 == " " || $0 == "\n" }
                            if start.hasPrefix("`") { isWords = false }
                            else if start.count >= 12 { isWords = LlamaPrompt.statement(in: String(start)) == nil }
                        }
                        if isWords == true {
                            let fresh = String(output.dropFirst(streamedWords))
                            streamedWords = output.count
                            yield(.text(fresh))
                        }
                    case .done(let usage):
                        await helper.end()
                        trace(chat, output: output)
                        onDraft?(LlamaDraftReport(usage: usage, loadSeconds: loadSeconds, seconds: Date().timeIntervalSince(began)))
                        if isWords == true { return nil }
                        if isWords == nil, !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, LlamaPrompt.statement(in: output) == nil {
                            // A few words only.
                            yield(.text(output))
                            return nil
                        }
                        guard let sql = LlamaPrompt.statement(in: output), !sql.isEmpty else {
                            return .failed(.runtime(usage.finishReason == "length" ? "The model's answer was cut off before it wrote a statement." : "The model wrote no statement."))
                        }
                        return .statement(sql)
                    }
                }
                throw LlamaClientError.connection("the answer broke off")
            } catch is CancellationError {
                await helper.end()
                return .cancelled
            } catch let error as LlamaClientError {
                if Task.isCancelled { await helper.end(); return .cancelled }
                if error.isContextOverflow { await helper.end(); return .failed(.contextFull) }
                // The connection broke: the helper died (killed for memory, crashed, ended by
                // hand). Once, it is started again and the question asked again.
                if case .connection = error, attempt == 0, isWords != true {
                    await helper.stop()
                    yield(.status("The model stopped. Starting it again…"))
                    continue
                }
                await helper.end()
                switch error {
                case .server(_, let message): return .failed(.runtime("The model's helper reported: \(message)"))
                case .connection(let message): return .failed(.runtime("The model stopped while it was answering (\(message))."))
                }
            } catch {
                await helper.end()
                return .failed(.runtime(error.localizedDescription))
            }
        }
        await helper.end()
        return .failed(.runtime("The model stopped while it was answering."))
    }
}
