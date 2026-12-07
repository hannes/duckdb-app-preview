// The helper's HTTP interface, as far as it is used: one streamed chat completion
// (POST /v1/chat/completions, server-sent events). Requests go to 127.0.0.1 and nowhere
// else, directly (no proxy is ever asked), with the launch's key.
//
// Not on a Mac (Linux), Foundation's URLSession is in FoundationNetworking and has no
// `bytes(for:)`: there the same lines come from a data task's delegate (`LlamaLines`, at
// the end of this file). What is done with the lines is the same code.
import Assistant
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A tool call as the model made it: `arguments` is the JSON text of its arguments.
public struct LlamaToolCall: Sendable, Equatable, Codable {
    public var id: String
    public var name: String
    public var arguments: String
    public init(id: String, name: String, arguments: String) {
        self.id = id
        self.name = name
        self.arguments = arguments
    }
}

public struct LlamaMessage: Sendable, Equatable, Codable {
    public var role: String
    public var content: String
    /// Of an assistant message: the tool calls it made.
    public var toolCalls: [LlamaToolCall] = []
    /// Of a tool message: the call it answers.
    public var toolCallID: String?
    public init(_ role: String, _ content: String) {
        self.role = role
        self.content = content
    }
    public static func calling(_ calls: [LlamaToolCall], content: String = "") -> LlamaMessage {
        var message = LlamaMessage("assistant", content)
        message.toolCalls = calls
        return message
    }
    public static func tool(_ id: String, _ content: String) -> LlamaMessage {
        var message = LlamaMessage("tool", content)
        message.toolCallID = id
        return message
    }

    var json: [String: Any] {
        var object: [String: Any] = ["role": role, "content": content]
        if !toolCalls.isEmpty {
            object["tool_calls"] = toolCalls.map { ["id": $0.id, "type": "function", "function": ["name": $0.name, "arguments": $0.arguments]] as [String: Any] }
        }
        if let toolCallID { object["tool_call_id"] = toolCallID }
        return object
    }
}

/// One generation: what is asked of the helper.
public struct LlamaChat: Sendable, Equatable {
    public var messages: [LlamaMessage]
    /// A GBNF grammar the output must follow; `nil`: free text.
    public var grammar: String?
    public var maxTokens = 1024
    public var temperature = 0.0
    public var seed = 1
    /// The tools the model may call (the helper writes them into the model's own template
    /// and holds a call's arguments to their JSON schema).
    public var tools: [ToolSpec] = []
    /// "none": the tools stay in the prompt, but this answer must be text.
    public var toolChoice: String?
    public init(messages: [LlamaMessage], grammar: String? = nil) {
        self.messages = messages
        self.grammar = grammar
    }

    var body: Data {
        var object: [String: Any] = [
            "model": "local",
            "messages": messages.map(\.json),
            "temperature": temperature,
            "seed": seed,
            "max_tokens": maxTokens,
            "stream": true,
            "stream_options": ["include_usage": true],
            "cache_prompt": true,
            // Thinking off, where the model's template has the switch (measured that way).
            "chat_template_kwargs": ["enable_thinking": false, "reasoning_effort": "low"],
        ]
        if let grammar { object["grammar"] = grammar }
        if !tools.isEmpty {
            object["tools"] = tools.map { tool -> [String: Any] in
                var properties: [String: Any] = [:]
                for parameter in tool.parameters {
                    // An argument with a schema of its own (a chart's spec): the helper makes the grammar of the call from it.
                    if let schema = parameter.schema, var object = (try? JSONSerialization.jsonObject(with: Data(schema.utf8))) as? [String: Any] {
                        object["description"] = parameter.summary
                        properties[parameter.name] = object
                    } else {
                        properties[parameter.name] = ["type": "string", "description": parameter.summary]
                    }
                }
                return ["type": "function", "function": ["name": tool.name, "description": tool.summary,
                                                         "parameters": ["type": "object", "properties": properties, "required": tool.parameters.filter(\.isRequired).map(\.name)] as [String: Any]] as [String: Any]]
            }
            object["parallel_tool_calls"] = false
            if let toolChoice { object["tool_choice"] = toolChoice }
        }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }
}

public struct LlamaUsage: Sendable, Equatable {
    public var promptTokens = 0
    /// Of the prompt, what the helper still had from the request before (not evaluated again).
    public var cachedTokens = 0
    public var answerTokens = 0
    public var promptSeconds = 0.0
    public var answerSeconds = 0.0
    /// "length": the answer was cut at `maxTokens`.
    public var finishReason: String?
    public init() {}
    public var tokensPerSecond: Double { answerSeconds > 0 ? Double(answerTokens) / answerSeconds : 0 }
}

public enum LlamaPiece: Sendable, Equatable {
    case content(String)
    case reasoning(String)
    /// A piece of a tool call: `index` says which call of the answer; the id and the name
    /// come once, the arguments' JSON text in pieces.
    case toolCall(index: Int, id: String?, name: String?, arguments: String)
    case done(LlamaUsage)
}

public enum LlamaClientError: Error, Sendable, Equatable {
    /// The helper answered with an error (its status and what it said).
    case server(status: Int, message: String)
    /// No answer: the connection could not be made or broke off (the helper is gone).
    case connection(String)

    /// The prompt is longer than the model's context.
    public var isContextOverflow: Bool {
        guard case .server(_, let message) = self else { return false }
        let lower = message.lowercased()
        return lower.contains("context size") || lower.contains("exceed_context") || lower.contains("exceeds the available context") || lower.contains("context length")
    }
}

public enum LlamaClient {
    /// No proxy, no cache, no cookies, nothing kept: the only peer is the helper on this Mac.
    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 600
        #if canImport(Darwin)
        configuration.waitsForConnectivity = false
        #endif
        return configuration
    }
    static let session = URLSession(configuration: configuration)

    /// A small request and its whole answer (the helper's /health).
    static func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        #if canImport(Darwin)
        return try await session.data(for: request)
        #else
        return try await withCheckedThrowingContinuation { continuation in
            session.dataTask(with: request) { data, response, error in
                if let data, let response { continuation.resume(returning: (data, response)) }
                else { continuation.resume(throwing: error ?? URLError(.badServerResponse)) }
            }.resume()
        }
        #endif
    }

    /// Generates. The pieces come as the model writes them; `.done` is the last. To stop the
    /// generation, cancel the task that iterates: the connection is closed, and the helper
    /// stops at the next token.
    public static func chat(_ chat: LlamaChat, at endpoint: LlamaEndpoint) -> AsyncThrowingStream<LlamaPiece, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var request = URLRequest(url: endpoint.base.appendingPathComponent("v1/chat/completions"))
                    request.httpMethod = "POST"
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.setValue("Bearer \(endpoint.key)", forHTTPHeaderField: "Authorization")
                    request.httpBody = chat.body
                    #if canImport(Darwin)
                    let (bytes, response) = try await session.bytes(for: request)
                    let lines = bytes.lines
                    #else
                    let (lines, response) = try await LlamaLines.open(request)
                    #endif
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard status == 200 else {
                        var text = ""
                        for try await line in lines { text += line; if text.utf8.count > 4_000 { break } }
                        throw LlamaClientError.server(status: status, message: errorMessage(in: text))
                    }
                    var usage = LlamaUsage()
                    var complete = false
                    for try await line in lines {
                        guard line.hasPrefix("data:") else { continue }
                        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        if payload == "[DONE]" { complete = true; break }
                        guard let event = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else { continue }
                        if event["error"] != nil { throw LlamaClientError.server(status: 500, message: errorMessage(in: payload)) }
                        if let timings = event["timings"] as? [String: Any] {
                            usage.promptSeconds = ((timings["prompt_ms"] as? NSNumber)?.doubleValue ?? 0) / 1000
                            usage.answerSeconds = ((timings["predicted_ms"] as? NSNumber)?.doubleValue ?? 0) / 1000
                            usage.cachedTokens = (timings["cache_n"] as? NSNumber)?.intValue ?? usage.cachedTokens
                            if usage.answerTokens == 0 { usage.answerTokens = (timings["predicted_n"] as? NSNumber)?.intValue ?? 0 }
                        }
                        if let counts = event["usage"] as? [String: Any] {
                            usage.promptTokens = (counts["prompt_tokens"] as? NSNumber)?.intValue ?? usage.promptTokens
                            usage.answerTokens = (counts["completion_tokens"] as? NSNumber)?.intValue ?? usage.answerTokens
                        }
                        for choice in event["choices"] as? [[String: Any]] ?? [] {
                            if let reason = choice["finish_reason"] as? String { usage.finishReason = reason }
                            guard let delta = choice["delta"] as? [String: Any] else { continue }
                            if let text = delta["reasoning_content"] as? String, !text.isEmpty { continuation.yield(.reasoning(text)) }
                            if let text = delta["content"] as? String, !text.isEmpty { continuation.yield(.content(text)) }
                            for call in delta["tool_calls"] as? [[String: Any]] ?? [] {
                                let function = call["function"] as? [String: Any] ?? [:]
                                continuation.yield(.toolCall(index: (call["index"] as? NSNumber)?.intValue ?? 0, id: call["id"] as? String, name: function["name"] as? String,
                                                             arguments: function["arguments"] as? String ?? ""))
                            }
                        }
                    }
                    try Task.checkCancellation()
                    // An answer that just stops is a helper that died in the middle of it.
                    guard complete else { throw LlamaClientError.connection("the answer broke off") }
                    continuation.yield(.done(usage))
                    continuation.finish()
                } catch let error as LlamaClientError {
                    continuation.finish(throwing: error)
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch let error as URLError where error.code == .cancelled {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    continuation.finish(throwing: LlamaClientError.connection(error.localizedDescription))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// `{"error": {"message": "..."}}` as the helper writes it; else the text itself.
    static func errorMessage(in text: String) -> String {
        if let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] {
            if let error = object["error"] as? [String: Any], let message = error["message"] as? String { return message }
            if let message = object["error"] as? String { return message }
        }
        return String(text.prefix(400))
    }
}

#if !canImport(Darwin)
/// The lines of an answer as they arrive, where URLSession has no `bytes(for:)`: a data
/// task of a session of its own, whose delegate cuts what comes into lines. `open` returns
/// when the answer's head is there (or throws when there is none); ending the iteration of
/// the lines, or cancelling the task that iterates, cancels the request.
final class LlamaLines: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var head: CheckedContinuation<URLResponse, Error>?
    private var rest = Data()
    private let continuation: AsyncThrowingStream<String, Error>.Continuation
    let lines: AsyncThrowingStream<String, Error>

    private override init() {
        var made: AsyncThrowingStream<String, Error>.Continuation!
        lines = AsyncThrowingStream { made = $0 }
        continuation = made
    }

    static func open(_ request: URLRequest) async throws -> (AsyncThrowingStream<String, Error>, URLResponse) {
        let delegate = LlamaLines()
        let session = URLSession(configuration: LlamaClient.configuration, delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: request)
        // (The session holds its delegate until it is invalidated: when the task is over.)
        delegate.continuation.onTermination = { _ in
            task.cancel()
            session.finishTasksAndInvalidate()
        }
        do {
            let response = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URLResponse, Error>) in
                    delegate.lock.withLock { delegate.head = continuation }
                    task.resume()
                }
            } onCancel: {
                task.cancel()
            }
            return (delegate.lines, response)
        } catch {
            delegate.continuation.finish(throwing: error)
            throw error
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let waiting = lock.withLock { () -> CheckedContinuation<URLResponse, Error>? in defer { head = nil }; return head }
        waiting?.resume(returning: response)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        // Cut at the bytes of a line's end, then read as text: a character may arrive in two pieces.
        let complete: [Data] = lock.withLock {
            rest.append(data)
            var out: [Data] = []
            while let end = rest.firstIndex(of: 0x0A) {
                out.append(Data(rest[rest.startIndex..<end]))
                rest = Data(rest[rest.index(after: end)...])
            }
            return out
        }
        for line in complete { yield(line) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (waiting, last): (CheckedContinuation<URLResponse, Error>?, Data) = lock.withLock {
            defer { head = nil; rest = Data() }
            return (head, rest)
        }
        if let waiting {
            // It ended before any head came: there was no answer.
            waiting.resume(throwing: error ?? URLError(.networkConnectionLost))
            return
        }
        if !last.isEmpty { yield(last) }
        if let error { continuation.finish(throwing: error) } else { continuation.finish() }
    }

    private func yield(_ line: Data) {
        var line = line
        if line.last == 0x0D { line.removeLast() }
        guard !line.isEmpty else { return }
        continuation.yield(String(decoding: line, as: UTF8.self))
    }
}
#endif
