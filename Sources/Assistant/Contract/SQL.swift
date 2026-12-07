// The primary call of the contract: a question in plain language becomes ONE SQL statement.
//
// The pipeline is fixed and the app's, not a loop the model steers:
//   1. the app gathers the context (the catalog with columns, types, comments and a few
//      sample values; the dialect brief; passages of the documentation when the question
//      asks how something works; for a follow-up, the previous question with its SQL);
//   2. the model writes one statement (`Assistant.draft`);
//   3. the app binds it (`StatementBinder`: nothing runs); when DuckDB refuses it, DuckDB's
//      message goes back to the model for another draft, at most `repairRounds` times;
//   4. the app runs the statement that bound (a read by itself, anything else only when the
//      person says so) and shows DuckDB's result.
// Steps 2 and 3 are `Assistant.sql(for:binder:)` below, written once for every runtime.
//
// Why fixed (measured on the candidate models): the repair
// loop lifts a 9B model from 60% to 71% correct statements, while a free tool loop adds
// nothing and fails to stop in 16 to 31% of the runs. The tool session (`Assistant.ask`)
// stays in the contract as a second, optional capability.
import Foundation

/// The statement of the turn before, for follow-ups ("only for 2024", "by month instead").
public struct PreviousStatement: Sendable, Equatable, Codable {
    public var question: String
    public var sql: String
    /// The columns its result had, with their types ("country VARCHAR").
    public var columns: [String]
    public init(question: String, sql: String, columns: [String] = []) {
        self.question = question
        self.sql = sql
        self.columns = columns
    }
}

/// A draft that DuckDB refused, with DuckDB's words.
public struct SQLAttempt: Sendable, Equatable, Codable {
    public var sql: String
    public var error: String
    public init(sql: String, error: String) {
        self.sql = sql
        self.error = error
    }
}

public struct SQLRequest: Sendable, Equatable {
    /// `ModelEntry.id`.
    public var model: String
    public var question: String
    /// The always-present instructions, already cut to their budget (`SystemBrief`).
    public var brief: String
    /// What there is to query, as text the app wrote: every table and file with its columns,
    /// types, comments and a few sample values. Already cut to what the model's context takes.
    public var schema: String
    /// Passages of the documentation the app looked up for this question; often none.
    public var documentation: [DocPassage]
    public var previous: PreviousStatement?
    /// The drafts of this question that did not bind, oldest first; empty for the first draft.
    public var attempts: [SQLAttempt]

    public init(model: String, question: String, brief: String = "", schema: String = "", documentation: [DocPassage] = [], previous: PreviousStatement? = nil, attempts: [SQLAttempt] = []) {
        self.model = model
        self.question = question
        self.brief = brief
        self.schema = schema
        self.documentation = documentation
        self.previous = previous
        self.attempts = attempts
    }
}

/// What one generation gives. Exactly one of `.statement`, `.cancelled` and `.failed` ends
/// it, or the stream ends after `.text` pieces (a short answer in words, for a question that
/// is not about data: "how do I read this kind of file?").
public enum DraftEvent: Sendable, Equatable {
    case status(String)
    case thinking(String)
    /// The one statement, whole, without fences or commentary.
    case statement(String)
    /// A piece of an answer in words (`AnswerMarkup`: light Markdown and `{{doc:id}}`).
    case text(String)
    case cancelled
    case failed(AssistantError)
}

/// The app's side of step 3: is this a statement DuckDB accepts? Nothing is run by it.
public protocol StatementBinder: Sendable {
    /// `nil` when the statement parses and binds; else DuckDB's message.
    func bindingError(of sql: String) async -> String?
}

/// What `Assistant.sql(for:binder:)` reports, in order. It ends with exactly one of
/// `.final`, `.unbound`, `.answered`, `.cancelled` and `.failed`.
public enum SQLEvent: Sendable, Equatable {
    case status(String)
    case thinking(String)
    /// The model's first statement for the question.
    case candidate(String)
    /// DuckDB refused the statement: it goes back to the model with this message.
    case bindError(sql: String, message: String)
    /// The model's next statement, after reading the error.
    case repaired(String)
    /// A statement that binds, after this many drafts (1: the first one did). The app runs it.
    case final(sql: String, drafts: Int)
    /// No draft bound: the last one with DuckDB's error. Nothing is run and nothing made up.
    case unbound(sql: String, message: String)
    /// A piece of an answer in words, and its end.
    case text(String)
    case answered
    case cancelled
    case failed(AssistantError)

    public var isLast: Bool {
        switch self {
        case .final, .unbound, .answered, .cancelled, .failed: return true
        default: return false
        }
    }
}

public extension Assistant {
    /// Steps 2 and 3 of the pipeline: drafts, binds, and has the model repair what does not
    /// bind, at most `repairRounds` times after the first draft. Cancel as for `ask`: stop
    /// iterating.
    func sql(for request: SQLRequest, binder: StatementBinder, repairRounds: Int = 3) -> AsyncStream<SQLEvent> {
        AsyncStream { continuation in
            let task = Task {
                var request = request
                var drafts = 0
                rounds: while true {
                    var statement: String?
                    var spoke = false
                    for await event in self.draft(request) {
                        switch event {
                        case .status(let text): continuation.yield(.status(text))
                        case .thinking(let text): continuation.yield(.thinking(text))
                        case .text(let piece): spoke = true; continuation.yield(.text(piece))
                        case .statement(let sql): statement = SQLText.statement(in: sql)
                        case .cancelled: continuation.yield(.cancelled); break rounds
                        case .failed(let error): continuation.yield(.failed(error)); break rounds
                        }
                        if statement != nil { break }
                    }
                    if Task.isCancelled { continuation.yield(.cancelled); break }
                    guard let sql = statement, !sql.isEmpty else {
                        // Words instead of a statement: an answer; nothing at all: the runtime's fault.
                        continuation.yield(spoke ? .answered : .failed(.runtime("The model returned neither a statement nor an answer.")))
                        break
                    }
                    drafts += 1
                    continuation.yield(drafts == 1 ? .candidate(sql) : .repaired(sql))
                    let problem = await binder.bindingError(of: sql)
                    if Task.isCancelled { continuation.yield(.cancelled); break }
                    guard let problem else {
                        continuation.yield(.final(sql: sql, drafts: drafts))
                        break
                    }
                    if drafts > repairRounds {
                        continuation.yield(.unbound(sql: sql, message: problem))
                        break
                    }
                    continuation.yield(.bindError(sql: sql, message: problem))
                    request.attempts.append(SQLAttempt(sql: sql, error: problem))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

public enum SQLText {
    /// The statement in what a model returned: without a Markdown fence around it, without
    /// "sql" as its first line, without white space and semicolons at its end.
    public static func statement(in text: String) -> String {
        var lines = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if let first = lines.first, first.hasPrefix("```") {
            lines.removeFirst()
            if let end = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }) { lines.removeSubrange(end...) }
        }
        var sql = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        while sql.hasSuffix(";") { sql = String(sql.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        return sql
    }
}
