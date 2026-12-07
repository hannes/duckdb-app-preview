// Asking: the second half of the Assistant contract. A question goes in with what the model
// should know; a stream of events comes out. The model never touches the database, the
// documentation or the disk: whatever it wants to know it asks for through TOOLS, which the
// app supplies with the question (`ToolExecutor`) and carries out itself. The runtime's whole
// part is to turn the request into the model's prompt, generate, recognise the model's tool
// calls, hand each to `ToolExecutor.call`, give the answer back to the model, and report
// what happens as `AssistantEvent`s.
//
// Runtime-neutral: nothing here names llama.cpp, GGUF sampling parameters or a prompt
// template. How tools are written into a prompt (a chat template with tool support, a
// grammar, JSON) is the runtime's business; `ToolSpec` has what any of them needs.
import Foundation

// MARK: tools

/// One argument of a tool. Arguments are text: a name, a number as digits, SQL.
public struct ToolParameter: Sendable, Equatable, Codable {
    public var name: String
    public var summary: String
    public var isRequired: Bool
    /// For an argument that is not plain text (a chart's spec): its JSON Schema, as JSON text. A runtime that holds
    /// the model's tool calls to a grammar makes the grammar from it; the app still receives the argument as text
    /// (the JSON of the value) and checks it itself. `nil`: a string.
    public var schema: String?
    public init(_ name: String, _ summary: String, required: Bool = true, schema: String? = nil) {
        self.name = name
        self.summary = summary
        self.isRequired = required
        self.schema = schema
    }
}

/// A tool as the model is told of it.
public struct ToolSpec: Sendable, Equatable, Codable {
    /// snake_case, as models are used to: "run_query".
    public var name: String
    /// What it does and when to use it, in a sentence or two (it is part of the prompt).
    public var summary: String
    public var parameters: [ToolParameter]
    public init(name: String, summary: String, parameters: [ToolParameter] = []) {
        self.name = name
        self.summary = summary
        self.parameters = parameters
    }
}

/// The model wants a tool used.
public struct ToolCall: Sendable, Equatable, Codable {
    /// Unique within one `ask` (the runtime numbers them): pairs a call with its result.
    public var id: String
    public var name: String
    public var arguments: [String: String]
    public init(id: String, name: String, arguments: [String: String] = [:]) {
        self.id = id
        self.name = name
        self.arguments = arguments
    }
}

/// What the app answers. `text` is what the model reads (kept short by the app: small models
/// have small contexts); the rest is for the runtime and the mock, not for the prompt.
public struct ToolResult: Sendable, Equatable, Codable {
    public var text: String
    /// The tool could not do it (an SQL error with DuckDB's words, a refusal, an unknown
    /// name): the model should read `text` and try something else.
    public var isError: Bool
    /// When the call produced rows: the name under which the model can place them in its
    /// answer (`{{result:r3}}`, see `AnswerMarkup`). Also said in `text`.
    public var resultID: String?
    /// The call's arguments as the app carried it out, when that is not what the model wrote (a bare
    /// `SELECT * FROM t` that ran as `FROM t`); `nil` when the call ran as written. The runtime keeps the call with
    /// these arguments in the conversation, so that the model reads its own statement the way it ran, in this turn
    /// as in later ones. An executor that changes nothing leaves it out.
    public var ranArguments: [String: String]?
    public init(text: String, isError: Bool = false, resultID: String? = nil, ranArguments: [String: String]? = nil) {
        self.text = text
        self.isError = isError
        self.resultID = resultID
        self.ranArguments = ranArguments
    }
}

/// The app's side of tool use. The runtime calls `call` for every tool call of the model, in
/// order, one at a time, and waits for the answer; it never interprets a tool itself.
public protocol ToolExecutor: Sendable {
    var tools: [ToolSpec] { get }
    func call(_ call: ToolCall) async -> ToolResult
}

// MARK: the request

/// One tool call of an earlier turn with what the model read as its answer (compact: the
/// columns, the count, the first rows with long values cut; or DuckDB's error).
public struct ConversationStep: Sendable, Equatable, Codable {
    public var tool: String
    public var arguments: [String: String]
    public var result: String
    public var isError: Bool
    public init(tool: String, arguments: [String: String] = [:], result: String, isError: Bool = false) {
        self.tool = tool
        self.arguments = arguments
        self.result = result
        self.isError = isError
    }
}

/// One earlier exchange. A conversation ACCUMULATES: every request carries all of it, the
/// questions, what the model ran with what came back, and its answers, so that a follow-up
/// ("its a csv file", "break that down by month") stands on what was established.
public struct ConversationTurn: Sendable, Equatable, Codable {
    public var question: String
    /// The answer's prose, with its markers (`AnswerMarkup`).
    public var answer: String
    /// What the model had found out by then, shortest form: one line per tool call that
    /// mattered ("run_query: SELECT ... → r3: 12 rows (country, revenue)").
    public var findings: [String]
    /// The turn's tool calls in order, with their results as the model read them. A runtime
    /// replays them as they were (which also keeps its prompt cache valid: the conversation
    /// only ever grows at its end).
    public var steps: [ConversationStep]
    /// The turn in a few lines, written by the app: what was asked, which places, tables and
    /// reader calls were established, the answer's first words. When the conversation no
    /// longer fits the model's context, the runtime replaces the OLDEST turns by their
    /// summaries (`.contextTrimmed`); it never drops a turn without one.
    public var summary: String
    public init(question: String, answer: String, findings: [String] = [], steps: [ConversationStep] = [], summary: String = "") {
        self.question = question
        self.answer = answer
        self.findings = findings
        self.steps = steps
        self.summary = summary
    }
}

public struct AskRequest: Sendable, Equatable {
    /// `ModelEntry.id` of the model to answer with.
    public var model: String
    public var question: String
    /// The earlier turns of the conversation, oldest first. The runtime drops the oldest
    /// when they do not fit (and says so with `.contextTrimmed`), never the brief.
    public var history: [ConversationTurn]
    /// The always-present instructions: who the model is here, the dialect cheat-sheet, how
    /// to place results and cite (`SystemBrief`), already cut to its budget by the app.
    public var brief: String
    /// What the question is about, in a few lines the app writes: the database's name, how
    /// many tables, the files that were dropped. (Details come through the tools.)
    public var context: String
    /// The most tool calls the model may make for this question before it must answer.
    public var maxToolCalls: Int

    public init(model: String, question: String, history: [ConversationTurn] = [], brief: String = "", context: String = "", maxToolCalls: Int = 12) {
        self.model = model
        self.question = question
        self.history = history
        self.brief = brief
        self.context = context
        self.maxToolCalls = maxToolCalls
    }
}

// MARK: what comes back

public enum AssistantError: Error, Sendable, Equatable {
    /// The model named in the request is not ready (not downloaded, deleted meanwhile).
    case noModel
    /// The model does not fit into memory now (or the system refused the allocation).
    case outOfMemory
    /// The question, the brief and the tools' answers no longer fit the model's context,
    /// even without the conversation's history.
    case contextFull
    /// Anything else, in the runtime's words.
    case runtime(String)

    public var message: String {
        switch self {
        case .noModel: return "No model is ready. Choose one in Models."
        case .outOfMemory: return "The model does not fit into this Mac’s memory right now. Close other apps, or choose a smaller model."
        case .contextFull: return "This got too long for the model to keep in mind. Start a new conversation, or ask about less at once."
        case .runtime(let text): return text
        }
    }
}

public struct AskUsage: Sendable, Equatable, Codable {
    public var promptTokens: Int
    public var answerTokens: Int
    public var seconds: Double
    public init(promptTokens: Int = 0, answerTokens: Int = 0, seconds: Double = 0) {
        self.promptTokens = promptTokens
        self.answerTokens = answerTokens
        self.seconds = seconds
    }
}

/// What happens while a question is answered, in order. Exactly one of `.finished`,
/// `.cancelled` and `.failed` comes, last.
public enum AssistantEvent: Sendable, Equatable {
    /// What the runtime is doing when it is not the model speaking: "Loading the model…".
    case status(String)
    /// The model's reasoning, when it has any to show, in pieces as it is generated.
    case thinking(String)
    /// The model asked for a tool. Reported BEFORE `ToolExecutor.call` is called.
    case toolCall(ToolCall)
    /// The app's answer to the call with this id. Reported when `call` has returned.
    case toolResult(id: String, ToolResult)
    /// The answer's prose, in pieces as it is generated (`AnswerMarkup` says what it may hold).
    case text(String)
    /// Older turns were left out of the prompt to make room (how many).
    case contextTrimmed(turns: Int)
    case finished(AskUsage)
    /// The consumer stopped listening (see `Assistant.ask`) and generation has stopped.
    case cancelled
    case failed(AssistantError)

    public var isLast: Bool {
        switch self {
        case .finished, .cancelled, .failed: return true
        default: return false
        }
    }
}

/// A local model. What a runtime MUST implement is `draft`: one generation that turns a
/// question and its context into one SQL statement (SQL.swift has the pipeline around it).
/// The tool session, `ask`, is a second capability a runtime MAY have.
public protocol Assistant: AnyObject, Sendable {
    /// Writes ONE statement for the question in `request` (or, for a question that is not
    /// about data, a short answer in words), given the schema, the brief, the documentation
    /// that was looked up, the previous statement of a follow-up, and the drafts that DuckDB
    /// refused so far with its messages. The stream starts when it is iterated; to cancel,
    /// stop iterating. The runtime touches no database: it only generates.
    func draft(_ request: SQLRequest) -> AsyncStream<DraftEvent>

    /// Whether `ask` is there.
    var supportsToolSession: Bool { get }

    /// Whether the app should answer through `ask` (the model works as an agent: it runs
    /// read-only SQL through the app's tool, as often as it needs, and then answers) rather
    /// than through the fixed pipeline around `draft`. A runtime whose loop holds says yes.
    var prefersToolSession: Bool { get }

    /// The optional tool session: answers one question by calling the app's tools as it sees fit. The stream starts when it is iterated. To CANCEL, stop
    /// iterating and let go of the stream (cancel the task that iterates): the runtime stops
    /// generating within a token or two, stops waiting for a tool, and frees what it holds.
    /// One question at a time per model: a second `ask` while one runs waits for it.
    func ask(_ request: AskRequest, tools: ToolExecutor) -> AsyncStream<AssistantEvent>

    /// Lets go of the loaded model's memory (the window was closed, another app needs room).
    /// The next `ask` loads it again. Never blocks.
    func unload()
}

public extension Assistant {
    func unload() {}
    var supportsToolSession: Bool { false }
    var prefersToolSession: Bool { false }
    func ask(_ request: AskRequest, tools: ToolExecutor) -> AsyncStream<AssistantEvent> {
        AsyncStream { continuation in
            continuation.yield(.failed(.runtime("This model has no tool session.")))
            continuation.finish()
        }
    }
}

// MARK: what an answer's text may contain

/// The answer is prose with light structure, written as a small subset of Markdown, and two
/// kinds of marker in double braces, which the app replaces:
///
///   {{result:r3}}          the rows of result r3 as a table, where the marker stands
///   {{result:r3|value}}    the one value of r3 (first row, first column), set large
///   {{result:r3|summary}}  a line of figures about r3 (rows, columns) instead of its rows
///   {{result:r3|chart}}    r3 as a chart (the one the `plot` tool made of it, else one chosen from its columns);
///                          its rows are behind the result's "Chart" switch
///   {{doc:csv/options}}    a reference to a passage of the documentation that was used
///
/// Markdown that is drawn: paragraphs, `#` headings, `-` and `1.` lists, **bold**, `code`,
/// and fenced code blocks. Anything else is shown as it is written. The brief tells the
/// model so; a model that ignores it still gets its text shown.
public enum AnswerMarkup {
    public enum ResultStyle: String, Sendable, Codable { case table, value, summary, chart }

    public static func resultMarker(_ id: String, _ style: ResultStyle = .table) -> String {
        style == .table ? "{{result:\(id)}}" : "{{result:\(id)|\(style.rawValue)}}"
    }
    public static func docMarker(_ id: String) -> String { "{{doc:\(id)}}" }
}

// MARK: the tools' names

/// The names of the tools the app supplies today, so that app, mock and a runtime's prompt
/// agree. A runtime must not assume this list: it takes `ToolExecutor.tools` as it comes.
public enum ToolName {
    public static let listTables = "list_tables"
    public static let describeTable = "describe_table"
    public static let sampleRows = "sample_rows"
    public static let profileTable = "profile_table"
    public static let runQuery = "run_query"
    /// A read-only statement and how to draw its rows: arguments `sql` and `chart` (a Vega-Lite spec without data, or "auto").
    public static let plot = "plot"
    public static let proposeStatement = "propose_statement"
    public static let searchDocumentation = "search_documentation"
    public static let readDocumentation = "read_documentation"
    public static let unpackArchive = "unpack_archive"
}
