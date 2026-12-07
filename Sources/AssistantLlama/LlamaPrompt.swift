// From an `SQLRequest` to what the helper is asked: the messages and the grammar.
//
// The wording is the one that was measured (Qwen3.5-9B, cheat-sheet and repair loop: 71% of
// 62 questions): the instruction, the dialect cheat-sheet (Resources/Assistant/
// duckdb-cheatsheet.md, a versioned resource) as the system message, the schema and the
// question as the user's, and every refused draft as an exchange of its own with DuckDB's
// message. The system message never changes between questions, so the helper evaluates it
// once and keeps it (its prompt cache); the schema follows first in the user's message for
// the same reason.
//
// The output is constrained by a grammar: one fenced SQL block and nothing else, or, when
// the app looked up documentation for the question, alternatively a short answer in words.
// DuckDB has no use for a backtick in SQL, so the block's body is "anything but a backtick".
import Assistant
import Foundation

public enum LlamaPrompt {
    /// The instruction as it was measured.
    public static let instruction = "You are the SQL assistant inside a DuckDB query editor. Answer the user's question with ONE DuckDB SQL "
        + "statement that returns exactly the columns asked for, in the order asked. Reply with the SQL in a "
        + "```sql code block and nothing else."

    static let wordsNote = "If the question asks how DuckDB works rather than something about the data, answer instead in at most four short "
        + "sentences of plain text, from the documentation above, and name the passage you used as {{doc:ID}}. Otherwise reply with the SQL only."

    public static let sqlGrammar = "root ::= \"```sql\\n\" body \"```\"\nbody ::= [^`]+"
    /// The same, or words: text that does not begin with a backtick.
    public static let sqlOrWordsGrammar = "root ::= sql | words\nsql ::= \"```sql\\n\" body \"```\"\nbody ::= [^`]+\nwords ::= [^` \\t\\n] [^\\x00]*"

    /// The system message: the instruction and the cheat-sheet; without a cheat-sheet (the
    /// resource is missing) the app's own brief stands in.
    public static func system(cheatSheet: String?, brief: String) -> String {
        let knowledge = (cheatSheet?.isEmpty == false ? cheatSheet : nil) ?? brief
        return knowledge.isEmpty ? instruction : instruction + "\n\n" + knowledge.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func fenced(_ sql: String) -> String { "```sql\n" + sql + "\n```" }

    static func userMessage(_ request: SQLRequest, documentation: [DocPassage]) -> String {
        var parts: [String] = []
        if !request.schema.isEmpty { parts.append(request.schema) }
        if !documentation.isEmpty {
            parts.append("Documentation:\n" + documentation.map { "## \($0.heading) (ID: \($0.id))\n\($0.text)" }.joined(separator: "\n\n") + "\n\n" + wordsNote)
        }
        if let previous = request.previous {
            var text = "The question before this one was: \(previous.question)\nIt was answered with:\n\(fenced(previous.sql))"
            if !previous.columns.isEmpty { text += "\nwhich returned the columns: " + previous.columns.joined(separator: ", ") }
            text += "\nThe new question may build on it."
            parts.append(text)
        }
        parts.append("Question: " + request.question)
        return parts.joined(separator: "\n\n")
    }

    /// `repeated`: the model wrote a statement again that DuckDB had refused already (seen
    /// with the 9B: the same draft four times). It is told so in plain words.
    static func repairMessage(_ error: String, repeated: Bool = false) -> String {
        (repeated ? "That is the same statement as before, and DuckDB rejects it again:\n" : "DuckDB rejected that statement:\n") + String(error.prefix(1_200))
            + (repeated ? "\n\nWriting it again cannot work. Write it in a different way (see the cheat-sheet for the function or syntax that fits) and reply with the new SQL statement in a ```sql code block and nothing else."
                        : "\n\nFix it and reply with the corrected SQL statement in a ```sql code block and nothing else.")
    }

    /// Whether the newest refused draft is one that was refused before.
    static func repeats(_ attempts: [SQLAttempt]) -> Bool {
        guard let last = attempts.last else { return false }
        return attempts.dropLast().contains { $0.sql == last.sql }
    }

    /// About three and a half characters to a token for SQL and schema text: errs high.
    static func estimatedTokens(_ messages: [LlamaMessage]) -> Int { messages.reduce(0) { $0 + ($1.content.utf8.count * 2 + 6) / 7 + 8 } }

    /// The request for the helper. What does not fit the model's context is left out in this
    /// order: the documentation, then the oldest refused drafts (the last one always stays).
    /// `nil`: even the instruction, the schema and the question alone are too long.
    public static func chat(for request: SQLRequest, cheatSheet: String?, contextTokens: Int, maxTokens: Int = 1024) -> LlamaChat? {
        let system = LlamaMessage("system", system(cheatSheet: cheatSheet, brief: request.brief))
        var documentation = request.documentation
        var attempts = request.attempts
        // A model that repeats itself at temperature 0 would do so for ever: it is told, and
        // this one generation samples (with another seed each time).
        let repeated = repeats(request.attempts)
        while true {
            var messages = [system, LlamaMessage("user", userMessage(request, documentation: documentation))]
            for (index, attempt) in attempts.enumerated() {
                messages.append(LlamaMessage("assistant", fenced(attempt.sql)))
                messages.append(LlamaMessage("user", repairMessage(attempt.error, repeated: repeated && index == attempts.count - 1)))
            }
            if estimatedTokens(messages) + maxTokens <= contextTokens {
                var chat = LlamaChat(messages: messages, grammar: documentation.isEmpty ? sqlGrammar : sqlOrWordsGrammar)
                chat.maxTokens = maxTokens
                if repeated {
                    chat.temperature = 0.7
                    chat.seed = request.attempts.count
                }
                return chat
            }
            if !documentation.isEmpty { documentation.removeLast() }
            else if attempts.count > 1 { attempts.removeFirst() }
            else { return nil }
        }
    }

    /// What the model wrote, once it is complete: the statement of a fenced block, or `nil`
    /// when it wrote words.
    public static func statement(in output: String) -> String? {
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("```") else {
            // (Without the grammar a model may write bare SQL: taken as such when it reads like one.)
            let first = text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "(" }).first.map { $0.uppercased() } ?? ""
            return ["SELECT", "FROM", "WITH", "PIVOT", "UNPIVOT", "DESCRIBE", "SUMMARIZE", "SHOW", "VALUES"].contains(first) ? SQLText.statement(in: text) : nil
        }
        var sql = SQLText.statement(in: text)
        // A block that was cut before its closing fence.
        if sql.hasPrefix("```") { sql = sql.split(separator: "\n", omittingEmptySubsequences: false).dropFirst().joined(separator: "\n") }
        return sql.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
