// Asking as an agent: `Assistant.ask`. The model works the way a person at a prompt would:
// it runs a read-only DuckDB statement through the app's tool, reads what came back, runs
// another, and answers when it knows. DuckDB is the instrument for everything, the file
// system included (glob, read_blob for sizes, sniff_csv, DESCRIBE).
//
// One conversation, accumulating: the prompt is the system message (the working method,
// the cheat-sheet, what there is), then every earlier turn as it happened (question, tool
// calls with their results, answer), then the new question; each step of the loop appends.
// Nothing before the end ever changes, so the helper evaluates only what is new (one
// exception, at the very end: a call that the app ran in another form than the model wrote
// is kept as it ran, see `ToolResult.ranArguments` below). When the
// conversation no longer fits, the OLDEST turns are replaced by the summaries the app
// wrote for them (`ConversationTurn.summary`): compacted, never dropped.
//
// The loop is held by the runtime, not trusted to the model (measured: a free loop of a 9B
// model does not stop by itself in one run of six, and repeats itself):
//   - a cap on the steps (`AskRequest.maxToolCalls`) and on the time (`agentSeconds`);
//   - a statement that was run already is not run again. The model writes another one first:
//     the repetition is dropped (it is not a step and does not stay in the conversation, where
//     it would be one more example of itself) and the generation is sampled again, twice at
//     most. Only when that brings the same statement again is the model told so, with what
//     it returned; the second such repetition ends the loop;
//   - at any of these ends the model must answer from what it has, without tools, and the
//     answer says that it was stopped;
//   - a failed statement is a tool result like any other: DuckDB's error goes back and the
//     model repairs it (the repair loop, inside the loop);
//   - cancelling closes the connection: generation stops at the next token.
import Assistant
import Foundation

public enum LlamaAgentPrompt {
    /// The working method. Few lines: the cheat-sheet and what there is follow it.
    public static let method = """
        You are a careful data analyst working on this person's Mac with DuckDB. You answer questions about their data and their files.
        Your one instrument is run_query: it runs ONE read-only DuckDB SQL statement and shows you its first rows. Look before you answer; never guess the name of a table, column, file or folder.

        How to work:
        - The tables of the open database are listed at the end of this message: query them directly.
        - Files are found with DuckDB too. glob lists FILES (not folders), so list what is inside a folder: FROM glob('~/Downloads/*'). When a name is approximate, put * around its words, in the folder's name as well: FROM glob('~/*weather*data*/*').
        - List and group before reading anything: SELECT regexp_replace(parse_filename(file), '[0-9]+', '#', 'g') AS kind, count(*) AS files, min(file) AS first_file, max(file) AS last_file FROM glob('<folder>/*') GROUP BY ALL ORDER BY files DESC. Sizes and dates without reading: SELECT filename, size, last_modified FROM read_blob('<folder>/*') ORDER BY size DESC LIMIT 50 (select only these three columns).
        - When a "Files" block describes a file or folder (its kind, size and how to read it), start from that: do not list or open it again to find out what it is.
        - To look INTO a file use its reader with a small LIMIT, DESCRIBE FROM '<file>', sniff_csv('<file>'), or parquet_schema('<file>') and parquet_metadata('<file>'). Never select content from read_blob or read_text to inspect a data file (CSV, Parquet, JSON, Excel, a database, also compressed): that reads the whole file. read_text is only for a small text file (a README, a .sql file, a log), and only to read its beginning.
        - Then look at ONE file of a kind: DESCRIBE FROM '<file>' gives its columns; FROM '<file>' LIMIT 5 shows rows. CSV (also compressed: .csv.gz, .csv.zst), Parquet and JSON files are read by their path in single quotes. All files of a kind at once: FROM read_csv('<folder>/name-*.csv.zst') or read_parquet('<folder>/*.parquet').
        - Only .csv, .tsv, .parquet, .json files (also compressed) are data to read; a file without an extension, a .duckdb, .sql, .sh, .js or .log file is not. Read a file plainly first, FROM '<file>'; add options such as ignore_errors or header only when DuckDB's error asks for them.
        - An archive (.zip, .tar, .tar.gz, .tgz, .7z) is not read by DuckDB: call unpack_archive with its path, if you have that tool. It answers with the folder the files are in now and what they are; then read them there like any folder. Tell the person the files' own names, not that folder.
        - "How many <things>" asks for distinct things, not rows: count(DISTINCT <the column that identifies one>), after you have seen the columns. When rows repeat (the same id many times), count and sum over the distinct things. When a column already holds a number of things (cases, seats, quantity, downloads), the answer is that value or its sum, not count(*).
        - When the person says "it" or "the file" after a listing, they mean the main kind of file there (the one with the most files), unless they name another.
        - Many files of one kind are read by ONE statement over their pattern, never file by file: SELECT count(*) FROM '<folder>/name-*.csv.zst', and with filename = true when the answer is per file: SELECT filename, count(*) FROM read_csv('<folder>/name-*.csv', filename = true) GROUP BY ALL. When a statement was stopped at the time limit, do not run it again and do not split it into one statement per file: say that the full read takes longer than the limit, and give what is cheap (one file, the sizes, a count from Parquet).
        - The file facts and the column names do not show the VALUES. Before you filter or group on a column's values, look at them: a few rows (LIMIT 5) or SELECT DISTINCT <column> ... LIMIT 20. A timestamp is not equal to a date: filter a day with <column>::DATE = DATE '2025-07-01' or a range.
        - A first look at a file or a table (what is in it, how many rows, which period, which columns are empty) is ONE statement: SELECT column_name, column_type, min, max, approx_unique, null_percentage, count FROM (SUMMARIZE FROM '<file>') (or SUMMARIZE <table>), as the file facts give it, plus FROM '<file>' LIMIT 5 for rows. Read the row count (count) and the period (min and max of the date column) from it; do not run count(*), min/max or NULL counts one by one.
        - Do not count or aggregate a large set of files that nobody asked about: to say what a folder holds, its file facts, one file's columns and five rows are enough.
        - Never read a large set of files just to look: no count(*) over hundreds of files unless the person asks for it. One file, or LIMIT.
        - When a statement fails, read DuckDB's error, change the statement and run it again. Never run the same statement twice.
        - When you are unsure how a DuckDB function or a piece of syntax works, or an error does not tell you what to change, look it up with search_documentation (a few words: "unpivot", "read_csv options", "date_diff"), if you have that tool. Do not look up what you know.
        - When more than one table could hold the answer, use the one the question names (a question about trips is about the table trips) and the complete table, not a smaller one made from it. Say which table you used.
        - When the same kind of error comes back a second time, stop guessing: DESCRIBE the table or file, or look at 5 rows of it, and write a simpler statement from what you see.
        - You can only read. To change something (CREATE, INSERT, UPDATE, DELETE, DROP, COPY ... TO, ATTACH, INSTALL) call propose_statement with the one complete statement, with every condition the person asked for: they get a Run button and decide. Never write that something was created, saved, changed or deleted, and do not put such a statement in your answer instead of proposing it.

        Your answer may state only what the results you got, or the passages you looked up, show. Every number in it must stand in a result: do not add up, subtract or average numbers yourself; if a total is wanted, run a query for it. Take every count from the result's rows (count them; do not estimate). Do not guess what a project, a folder or a file is for from its name: say what is there. In an answer from the documentation, give only syntax that appears in a passage, as it is written there; if the passages do not show it, say that you did not find it.
        When you know the answer, stop calling tools and answer in two to four short sentences with the numbers that matter. Every result you got has an id (r1, r2, ...). To show a result's rows to the person, write {{result:r2}} on a line of its own, directly under the sentence or the list item it belongs to: the app puts the table there. Cite every result your answer talks about; several tables are fine. If you cite none, only the rows of your last query are shown. Never write a table with | in your answer, also not with rounded numbers or nicer column names: write {{result:rN}} where the table belongs; to compare several results, run one query that returns them together and cite that. Do not show SQL unless asked.
        Charts: only when the person asks for a chart, plot or graph, or names one (bar chart, line, scatter, histogram), call plot instead of run_query: the statement (grouped in SQL, one row for each bar or point) and the chart as a Vega-Lite spec without data. "Revenue by region as a bar chart": sql FROM orders SELECT region, sum(amount) AS revenue GROUP BY ALL ORDER BY revenue DESC, chart {"mark": "bar", "encoding": {"x": {"field": "region", "type": "nominal"}, "y": {"field": "revenue", "type": "quantitative"}}}. Over time: mark line, x temporal. Scatter: mark point, two quantitative fields, color for a group. Cite the result as usual; the chart stands there. Never chart unasked.
        """

    public static func system(cheatSheet: String?, context: String) -> String {
        var parts = [method]
        if let cheatSheet, !cheatSheet.isEmpty { parts.append(cheatSheet.trimmingCharacters(in: .whitespacesAndNewlines)) }
        if !context.isEmpty { parts.append("## What there is\n" + context) }
        return parts.joined(separator: "\n\n")
    }

    /// The helper's words when a tool call's arguments were cut off or are not JSON.
    static func isBrokenToolCall(_ message: String) -> Bool {
        message.contains("Failed to parse tool call arguments") || message.contains("parse tool call")
    }
    static let brokenCallNote = "Your last tool call was cut off: the statement was far too long (something in it repeated). Nothing ran. "
        + "Write a short statement instead. If it had one expression for every column, DuckDB has a short form: "
        + "SUMMARIZE FROM '<file>' (or SUMMARIZE <table>) gives null_percentage, min, max, approx_unique for all columns at once; "
        + "SELECT count(*) - count(COLUMNS(*)) FROM <table> counts the NULLs of every column; COLUMNS('regex') picks columns by name. "
        + "Otherwise look at the columns first (DESCRIBE or LIMIT 5), then ask one simple thing."

    /// An answer that says something was changed: "I've created the view", "the table has been saved".
    static func claimsAChange(_ text: String) -> Bool {
        let done = "(created|saved|written|wrote|deleted|removed|dropped|inserted|updated|exported|added|stored)"
        let patterns = ["\\b(I|I've|I have|we|we've|we have)\\s+(have\\s+)?(now\\s+|just\\s+|successfully\\s+)*" + done + "\\b",
                        "\\b(has|have|was|were) (now\\s+|just\\s+|successfully\\s+)*been (successfully\\s+)?" + done + "\\b",
                        "\\b(is|are) now (created|saved|stored|deleted)\\b", "\\bsuccessfully " + done + "\\b",
                        // "The orders were deleted." (not "orders that were deleted are ...")
                        "(?<!that )(?<!which )\\b(was|were) (created|saved|written|deleted|removed|dropped|inserted|exported)\\b(?! (are|is|was|were|will|can|cannot)\\b)"]
        return patterns.contains { text.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    /// An answer that shows a statement which changes something (a line that begins with CREATE, INSERT, DELETE, ...).
    static func showsAChange(_ text: String) -> Bool {
        text.range(of: "(^|\\n)\\s*(CREATE|INSERT\\s+INTO|UPDATE\\s+\\S+\\s+SET|DELETE\\s+FROM|DROP|ALTER|COPY|TRUNCATE)\\b", options: [.regularExpression, .caseInsensitive]) != nil
    }

    static let claimNote = "Nothing has been changed, created, saved or deleted: you can only read, and run_query changes nothing. "
        + "If the person asked for a change, call propose_statement now with the one complete statement (they get a Run button and decide). "
        + "The statement must carry every condition of the request: a filter the person named (only the survivors, only 1992) belongs in its WHERE. "
        + "Then say that it is proposed and waits for them, not that it was done. If no change was asked for, answer again and do not say that anything was changed."
    static let proposedNotRun = "(The statement above is proposed, not run: nothing has been changed until you run it.)"

    /// The question restricts what it is about ("only the first class", "the survivors", "from 1992", "that never ordered")
    /// and the statement that changes something has no condition at all.
    static func lacksACondition(_ sql: String, question: String) -> Bool {
        let asked = question.components(separatedBy: "\n\n").first ?? question
        guard asksForAChange(asked) else { return false }
        let restricts = asked.range(of: "\\b(only|just|who|whose|that|which|where|with|without|never|not|from\\s+(19|20)\\d\\d|in\\s+(19|20)\\d\\d|before|after|older|younger|more than|less than|over|under|negative|positive|survivors?|fatal|top\\s+\\d+)\\b",
                                    options: [.regularExpression, .caseInsensitive]) != nil
        let conditioned = sql.range(of: "\\b(WHERE|HAVING|JOIN|LIMIT|QUALIFY|DISTINCT|GROUP\\s+BY)\\b", options: [.regularExpression, .caseInsensitive]) != nil
        return restricts && !conditioned
    }
    static let conditionAgainNote = "Still not shown: the statement has no condition, and the request names one. Do this now: run_query DESCRIBE (or 5 rows) of the table or file, "
        + "find the column that says what the person restricted (survived or not, a year, a kind, a status), and propose the statement with WHERE on that column."
    /// For a question that asks for a change and was answered without a proposal ("I cannot create views").
    static let proposeNote = "The person asked for a change. You cannot run it, but you CAN and must propose it: call propose_statement now with the one complete statement "
        + "(a view: CREATE VIEW name AS <the query you ran>; a file: COPY (<query>) TO 'path' (FORMAT ...); a table: CREATE TABLE name AS <query>), with every condition the request names. "
        + "Do not answer that you cannot change anything: the person gets a Run button and decides. Only if no statement could do it, say plainly why not."
    static let conditionNote = "Not shown yet. The request restricts what it is about (words such as only, the ones that, from a year, a kind of thing), "
        + "and this statement has no WHERE: it would take everything. If a condition belongs in it, look at the column's values if you have not, "
        + "and propose the statement again with the condition. If the request really means everything, propose the same statement again."

    /// A question that asks for a change to be made: "create a view ...", "delete all orders from 1992", "save ... to a parquet file".
    /// Its first paragraph only (the app's file facts may follow it).
    static func asksForAChange(_ question: String) -> Bool {
        let asked = question.components(separatedBy: "\n\n").first ?? question
        let verb = "(create|make|build|save|store|write|export|copy|dump|delete|remove|drop|update|insert|rename|add|load|import)"
        let object = "(table|view|file|rows?|records?|columns?|parquet|csv|json|database|index|schema)"
        let patterns = ["^\\s*(please\\s+|can you\\s+|could you\\s+|pls\\s+)?" + verb + "\\b.*\\b" + object + "\\b",
                        "\\b(can|could|would) you (please )?" + verb + "\\b", "^\\s*(please\\s+)?(delete|drop|update|insert|truncate)\\b"]
        return patterns.contains { asked.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }
    /// "I cannot create views", "I can only read": the answer to a request for a change that says no instead of proposing it.
    static func refusesAChange(_ text: String) -> Bool {
        text.range(of: "\\b(cannot|can't|can not|unable to|not able to|not allowed to|only read|read-only|only run read)\\b", options: [.regularExpression, .caseInsensitive]) != nil
    }
    /// One statement that changes something, as plain text: what the model writes when it must propose.
    static let statementGrammar = "root ::= (\"CREATE\" | \"COPY\" | \"INSERT\" | \"UPDATE\" | \"DELETE\" | \"DROP\" | \"ALTER\") \" \" [^;]+ \";\"?"
    static let nothingChanged = "(Nothing has been changed: I can only read. A statement that changes something is shown with a Run button, for you to run.)"

    /// A tool call the model wrote as text when it had no tools left ("<tool_call>...") is not part of an answer.
    static func withoutCallText(_ text: String) -> String {
        guard let start = text.range(of: "<tool_call>") else { return text }
        return String(text[..<start.lowerBound])
    }

    /// The cap on the steps of a question: `cap` (8), and half as many again (12) for a turn that is making progress,
    /// which is one whose last step ran without an error and was not a statement it had run before (evaluation:
    /// 36 of 195 turns were stopped, many of them one or two statements short of their answer).
    static func atStepCap(calls: Int, cap: Int, lastWorked: Bool) -> Bool {
        let cap = max(1, cap)
        if calls >= cap + cap / 2 { return true }
        return calls >= cap && !lastWorked
    }

    /// How often a generation that came out as a statement already run is thrown away and sampled again before the
    /// model is told (evaluation: 11 of 34 stopped turns ended on "the same statement again and again", most of
    /// them with steps to spare; at temperature 0 the model writes the statement it has just seen once more, after an
    /// error as after a result, and the note about it cost a step each time).
    static let resamples = 2
    /// The temperature of the n-th new try (1, 2): further from the statement it keeps writing each time.
    static func resampleTemperature(_ attempt: Int) -> Double { attempt <= 1 ? 0.7 : 1.0 }

    /// How often in a turn the model may ask again for a result it already has before it must answer.
    static let idleLimit = 4
    static let idleNote = "Stop here: do not call a tool again. You have asked several times for results you already have, so there is nothing more to find that way. "
        + "Answer the person now from the results you have: give the numbers you did find; if the data does not hold what was asked, say so plainly and name what there is instead. "
        + "Do not describe what you would try next."

    static let stopNote = "Stop here: do not call a tool again. Answer the person now from the results you have: give the numbers you did find, "
        + "say plainly which part of the question is still unanswered, and do not describe what you would try next."

    static func json(_ arguments: [String: String]) -> String {
        // An argument that is a JSON object as text (a chart's spec) goes back as the object the model wrote.
        let object = arguments.mapValues { value -> Any in
            guard value.hasPrefix("{"), let parsed = try? JSONSerialization.jsonObject(with: Data(value.utf8)), parsed is [String: Any] else { return value }
            return parsed
        }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    /// A turn as it happened: the question, each call with its result, the answer.
    static func replay(_ turn: ConversationTurn, number: Int) -> [LlamaMessage] {
        var messages = [LlamaMessage("user", turn.question)]
        for (index, step) in turn.steps.enumerated() {
            let id = "h\(number)_\(index + 1)"
            messages.append(.calling([LlamaToolCall(id: id, name: step.tool, arguments: json(step.arguments))]))
            messages.append(.tool(id, step.result))
        }
        messages.append(LlamaMessage("assistant", turn.answer.isEmpty ? "(No answer.)" : turn.answer))
        return messages
    }

    static func summary(of turn: ConversationTurn) -> String {
        if !turn.summary.isEmpty { return turn.summary }
        return "Asked: \(turn.question)\nAnswered: \(turn.answer.prefix(300))"
    }

    /// The conversation as messages, with the first `compacted` turns as their summaries.
    public static func messages(system: String, history: [ConversationTurn], question: String, compacted: Int) -> [LlamaMessage] {
        var messages = [LlamaMessage("system", system)]
        let old = history.prefix(compacted)
        if !old.isEmpty {
            messages.append(LlamaMessage("user", "Earlier in this conversation (a summary; the facts in it stand):\n\n" + old.map(summary(of:)).joined(separator: "\n\n")))
            messages.append(LlamaMessage("assistant", "Noted."))
        }
        for (index, turn) in history.enumerated().dropFirst(compacted) { messages += replay(turn, number: index + 1) }
        messages.append(LlamaMessage("user", question))
        return messages
    }

    static func estimatedTokens(_ messages: [LlamaMessage]) -> Int {
        messages.reduce(0) { $0 + (($1.content.utf8.count + $1.toolCalls.reduce(0) { $0 + $1.arguments.utf8.count + 24 }) * 2 + 6) / 7 + 8 }
    }

    /// How many of the oldest turns must be compacted for the conversation to fit `budget` tokens.
    public static func compaction(system: String, history: [ConversationTurn], question: String, budget: Int) -> Int {
        var compacted = 0
        while compacted < history.count, estimatedTokens(messages(system: system, history: history, question: question, compacted: compacted)) > budget { compacted += 1 }
        return compacted
    }

    /// A statement as it is compared with those that ran before: case, white space and a last semicolon do not make it another.
    static func key(_ call: ToolCall) -> String {
        let text = call.arguments.sorted { $0.key < $1.key }.map { $0.value }.joined(separator: " ")
        // Inside quotes the case is part of the statement: 'FATAL' and 'Fatal' are two different questions to the data
        // (evaluation: the corrected spelling of a value was refused as a repetition).
        var folded = ""
        var quote: Character?
        for character in text {
            if let open = quote {
                folded.append(character)
                if character == open { quote = nil }
            } else {
                if character == "'" || character == "\"" { quote = character }
                folded.append(contentsOf: String(character).lowercased())
            }
        }
        let words = folded.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" || $0 == ";" })
        // (Another LIMIT is the same look again.)
        return call.name + ":" + words.joined(separator: " ").replacingOccurrences(of: "limit [0-9]+", with: "limit n", options: .regularExpression)
    }

    /// The model's arguments (JSON text) as the contract's text arguments.
    static func arguments(_ text: String) -> [String: String]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [:] }
        guard let object = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [String: Any] else { return nil }
        return object.mapValues { value in
            if let text = value as? String { return text }
            // An object or a list (a chart's spec) is its JSON.
            if value is [String: Any] || value is [Any], let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) { return String(decoding: data, as: UTF8.self) }
            return (value as? NSNumber)?.stringValue ?? "\(value)"
        }
    }
}

extension LlamaAssistant {
    /// The tools the model is given: the SQL instrument and the proposal, when the app has
    /// them (more tools make a small model's loop worse, and the schema is in the prompt).
    static func offered(_ tools: [ToolSpec]) -> [ToolSpec] {
        guard tools.contains(where: { $0.name == ToolName.runQuery }) else { return tools }
        return tools.filter { $0.name == ToolName.runQuery || $0.name == ToolName.plot || $0.name == ToolName.proposeStatement || $0.name == ToolName.searchDocumentation || $0.name == ToolName.unpackArchive }
    }

    public func ask(_ request: AskRequest, tools: ToolExecutor) -> AsyncStream<AssistantEvent> {
        AsyncStream { continuation in
            let task = Task {
                let last = await self.runAgent(request, tools: tools) { continuation.yield($0) }
                continuation.yield(last)
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private struct Generation {
        var text = ""
        var calls: [LlamaToolCall] = []
        var usage = LlamaUsage()
    }

    private enum AgentFailure: Error {
        case ended(AssistantEvent)
    }

    /// One generation of the loop. A helper that died is started again once.
    private func generate(_ chat: LlamaChat, model: LlamaModelFile, yield: @escaping @Sendable (AssistantEvent) -> Void) async throws -> Generation {
        for attempt in 0..<2 {
            let endpoint: LlamaEndpoint
            do {
                endpoint = try await helper.ready(model: model.file, context: model.contextTokens, holding: true) { yield(.status("Loading \(model.name)…")) }
            } catch {
                throw AgentFailure.ended(Task.isCancelled ? .cancelled : .failed((error as? AssistantError) ?? .runtime(error.localizedDescription)))
            }
            if Task.isCancelled { throw AgentFailure.ended(.cancelled) }
            var out = Generation()
            var pieces: [Int: LlamaToolCall] = [:]
            do {
                for try await piece in LlamaClient.chat(chat, at: endpoint) {
                    switch piece {
                    case .reasoning(let text): yield(.thinking(text))
                    case .content(let text): out.text += text
                    case .toolCall(let index, let id, let name, let arguments):
                        var call = pieces[index] ?? LlamaToolCall(id: "", name: "", arguments: "")
                        if let id, !id.isEmpty { call.id = id }
                        if let name { call.name += name }
                        call.arguments += arguments
                        pieces[index] = call
                    case .done(let usage): out.usage = usage
                    }
                }
                out.calls = pieces.keys.sorted().compactMap { pieces[$0] }.filter { !$0.name.isEmpty }
                trace(chat, output: out.calls.isEmpty ? out.text : out.calls.map { "\($0.name) \($0.arguments)" }.joined(separator: "\n"), usage: out.usage)
                return out
            } catch is CancellationError {
                throw AgentFailure.ended(.cancelled)
            } catch let error as LlamaClientError {
                if Task.isCancelled { throw AgentFailure.ended(.cancelled) }
                if error.isContextOverflow { throw AgentFailure.ended(.failed(.contextFull)) }
                if case .connection = error, attempt == 0 {
                    await helper.stop()
                    yield(.status("The model stopped. Starting it again…"))
                    continue
                }
                switch error {
                case .server(_, let message): throw AgentFailure.ended(.failed(.runtime("The model's helper reported: \(message)")))
                case .connection(let message): throw AgentFailure.ended(.failed(.runtime("The model stopped while it was answering (\(message)).")))
                }
            }
        }
        throw AgentFailure.ended(.failed(.runtime("The model stopped while it was answering.")))
    }

    /// The loop. Returns the event that ends it.
    private func runAgent(_ request: AskRequest, tools: ToolExecutor, yield: @escaping @Sendable (AssistantEvent) -> Void) async -> AssistantEvent {
        guard let model = models.modelFile(for: request.model) else { return .failed(.noModel) }
        let began = Date()
        // (The cap counts time the Mac was awake: this clock stands still in sleep. A turn that slept was "Stopped after 180 seconds".)
        let awakeAtStart = DispatchTime.now().uptimeNanoseconds
        let specs = Self.offered(tools.tools)
        let system = LlamaAgentPrompt.system(cheatSheet: cheatSheet, context: request.context)
        let maxTokens = 1024
        // Room for this question's own steps is kept free.
        let budget = model.contextTokens - maxTokens - min(3_000, model.contextTokens / 4)
        var compacted = LlamaAgentPrompt.compaction(system: system, history: request.history, question: request.question, budget: budget)
        if compacted > 0 { yield(.contextTrimmed(turns: compacted)) }
        var messages = LlamaAgentPrompt.messages(system: system, history: request.history, question: request.question, compacted: compacted)
        if LlamaAgentPrompt.estimatedTokens(messages) + maxTokens > model.contextTokens { return .failed(.contextFull) }

        await helper.begin()
        var total = AskUsage()
        var results: [String: ToolResult] = [:]
        var calls = 0, repeats = 0
        var repeatedLast = false
        var resampled = 0, idle = 0
        var brokenCalls = 0
        var lastWorked = false
        var proposed = false, toldAboutClaim = false, conditionAsks = 0
        var mustCall = false
        var stopped: String?
        var compactedAll = false
        do {
            while true {
                if Task.isCancelled { await helper.end(); return .cancelled }
                if stopped == nil {
                    if LlamaAgentPrompt.atStepCap(calls: calls, cap: request.maxToolCalls, lastWorked: lastWorked) { stopped = "Stopped after \(calls) steps." }
                    else if repeats >= 2 { stopped = "Stopped: the same statement was tried again and again." }
                    else if Double(DispatchTime.now().uptimeNanoseconds - awakeAtStart) / 1e9 > agentSeconds { stopped = "Stopped after \(Int(agentSeconds)) seconds." }
                    if stopped != nil { messages.append(LlamaMessage("user", LlamaAgentPrompt.stopNote)) }
                }
                var chat = LlamaChat(messages: messages)
                chat.maxTokens = maxTokens
                chat.tools = specs
                // A model that repeats itself at temperature 0 does so for ever (evaluation: the same refused
                // statement three times, then the stop). After a repetition it has been told so, and this one
                // generation samples, as the fixed pipeline's repair does.
                if repeatedLast, stopped == nil {
                    chat.temperature = 0.7
                    chat.seed = calls
                }
                // A repetition that was dropped: the same conversation, sampled.
                if resampled > 0, stopped == nil {
                    chat.temperature = LlamaAgentPrompt.resampleTemperature(resampled)
                    chat.seed = 100 * resampled + calls
                }
                // After the note about a change that was asked for and not proposed, this one generation has to BE the statement:
                // told in words only, the model answered "I cannot create views" a second time and the turn ended without a
                // proposal (evaluation). The helper does not hold a model to a call (tool_choice "required" came
                // back as text, measured), so the statement is written under a grammar, without the tools (the helper takes no
                // grammar beside them), and the app makes the proposal of it.
                var forced = false
                if stopped != nil { chat.toolChoice = "none" }
                else if mustCall {
                    forced = true
                    chat.tools = []
                    chat.grammar = LlamaAgentPrompt.statementGrammar
                    chat.maxTokens = 600
                }
                mustCall = false
                var generation: Generation
                do {
                    generation = try await generate(chat, model: model, yield: yield)
                } catch AgentFailure.ended(.failed(.contextFull)) where !compactedAll && !request.history.isEmpty && compacted < request.history.count {
                    // The helper counted more than the estimate: everything earlier goes to its summary, this turn's steps stay.
                    compactedAll = true
                    let own = messages.suffix(from: LlamaAgentPrompt.messages(system: system, history: request.history, question: request.question, compacted: compacted).count)
                    compacted = request.history.count
                    yield(.contextTrimmed(turns: compacted))
                    messages = LlamaAgentPrompt.messages(system: system, history: request.history, question: request.question, compacted: compacted) + own
                    continue
                } catch AgentFailure.ended(.failed(.runtime(let message))) where LlamaAgentPrompt.isBrokenToolCall(message) && stopped == nil {
                    // Twice in a row: the turn does not end with nothing (seen in evaluation: three turns did). It answers from what it has.
                    if brokenCalls >= 1 {
                        calls += 1
                        stopped = "Stopped: the statement was too long to write, twice."
                        messages.append(LlamaMessage("user", LlamaAgentPrompt.stopNote))
                        continue
                    }
                    // A statement that ran on until the token limit cut it (evaluation: a regular expression repeated
                    // a hundred times): the helper cannot parse the call. That is the model's mistake to repair, not the
                    // end of the turn: it is told so, and the next generation samples.
                    brokenCalls += 1
                    calls += 1
                    repeatedLast = true
                    lastWorked = false
                    yield(.status("Trying again…"))
                    messages.append(LlamaMessage("user", LlamaAgentPrompt.brokenCallNote))
                    continue
                }
                catch AgentFailure.ended(.failed(.runtime(let message))) where LlamaAgentPrompt.isBrokenToolCall(message) && stopped != nil {
                    // Even the answer without tools came as a cut tool call (evaluation): the turn still ends with words.
                    await helper.end()
                    yield(.text("I could not write the statement for this: it came out too long each time. Ask for one part of it at a time, for example one column or one group.\n\n" + (stopped ?? "")))
                    total.seconds = Date().timeIntervalSince(began)
                    return .finished(total)
                }
                brokenCalls = 0
                if forced {
                    let statement = generation.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    generation.calls = statement.isEmpty ? [] : [LlamaToolCall(id: "", name: ToolName.proposeStatement, arguments: LlamaAgentPrompt.json(["sql": statement]))]
                    generation.text = ""
                }
                total.promptTokens += generation.usage.promptTokens
                total.answerTokens += generation.usage.answerTokens
                if generation.calls.isEmpty || stopped != nil {
                    await helper.end()
                    var text = LlamaAgentPrompt.withoutCallText(generation.text).trimmingCharacters(in: .whitespacesAndNewlines)
                    // "I've created a view" after a SELECT (evaluation), or a DELETE that stands only in the prose: nothing
                    // was changed and nothing was proposed. The model is told once, with its tools; if it says so again, the
                    // answer carries the app's own words about what is true.
                    // A question that asks for a change and got none proposed (seen in evaluation: "you would need a tool that writes") is sent back likewise.
                    if !proposed, LlamaAgentPrompt.claimsAChange(text) || LlamaAgentPrompt.showsAChange(text) || LlamaAgentPrompt.asksForAChange(request.question) {
                        if stopped == nil, !toldAboutClaim {
                            toldAboutClaim = true
                            messages.append(LlamaMessage("assistant", text))
                            let asked = !LlamaAgentPrompt.claimsAChange(text) && !LlamaAgentPrompt.showsAChange(text)
                            messages.append(LlamaMessage("user", asked ? LlamaAgentPrompt.proposeNote : LlamaAgentPrompt.claimNote))
                            // (Only when the model itself took the question for a change: it claimed or showed one, or said that it
                            // cannot. "Make a table of ..." that was answered with a result is not turned into a CREATE TABLE.)
                            mustCall = LlamaAgentPrompt.asksForAChange(request.question) && (!asked || LlamaAgentPrompt.refusesAChange(text))
                            continue
                        }
                        if LlamaAgentPrompt.claimsAChange(text) { text += "\n\n" + LlamaAgentPrompt.nothingChanged }
                    } else if proposed, LlamaAgentPrompt.claimsAChange(text) {
                        // Proposed is not done (seen in evaluation: the view was proposed and the prose said "I've created a view").
                        text += "\n\n" + LlamaAgentPrompt.proposedNotRun
                    }
                    if text.isEmpty, stopped == nil {
                        if calls == 0 { return .failed(.runtime("The model gave no answer.")) }
                        text = "I looked, but did not come to an answer."
                    }
                    if let stopped { text += (text.isEmpty ? "" : "\n\n") + stopped }
                    yield(.text(text))
                    total.seconds = Date().timeIntervalSince(began)
                    return .finished(total)
                }
                // What the model said before calling is its thought, not the answer.
                if !generation.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { yield(.thinking(generation.text)) }
                // One call a step (the helper is told so); a second one in the same answer is not carried out.
                let made = generation.calls[0]
                // The statement it has run already, written once more: dropped, and written again with sampling.
                if let again = LlamaAgentPrompt.arguments(made.arguments), let before = results[LlamaAgentPrompt.key(ToolCall(id: "", name: made.name, arguments: again))] {
                    // Asking again for a result it has (not for a statement that failed) is a model with nothing left to ask:
                    // made to write something else each time, it wanders until the cap (seen in evaluation: a question the
                    // data cannot answer took 12 statements and 54 s). The fourth such time in a turn it answers from what it has.
                    if !before.isError {
                        idle += 1
                        if idle >= LlamaAgentPrompt.idleLimit {
                            stopped = "Stopped: the same statement was tried again and again."
                            messages.append(LlamaMessage("user", LlamaAgentPrompt.idleNote))
                            continue
                        }
                    }
                    if resampled < LlamaAgentPrompt.resamples {
                        resampled += 1
                        continue
                    }
                }
                resampled = 0
                calls += 1
                let id = "c\(calls)"
                messages.append(.calling([LlamaToolCall(id: id, name: made.name, arguments: made.arguments)], content: generation.text))
                guard let arguments = LlamaAgentPrompt.arguments(made.arguments) else {
                    let call = ToolCall(id: id, name: made.name, arguments: ["sql": made.arguments])
                    let result = ToolResult(text: "The arguments of the call were not valid JSON. Call \(made.name) again with a JSON object.", isError: true)
                    yield(.toolCall(call)); yield(.toolResult(id: id, result))
                    messages.append(.tool(id, result.text))
                    continue
                }
                let call = ToolCall(id: id, name: made.name, arguments: arguments)
                yield(.toolCall(call))
                let key = LlamaAgentPrompt.key(call)
                let result: ToolResult
                repeatedLast = results[key] != nil
                if conditionAsks < 2, call.name == ToolName.proposeStatement || LlamaAgentPrompt.showsAChange(arguments["sql"] ?? ""),
                   LlamaAgentPrompt.lacksACondition(arguments["sql"] ?? "", question: request.question) {
                    // "Save the survivors into a table" proposed as the whole file, turn after turn (evaluation): asked before it is
                    // shown, and the same statement is not taken a second time without a look at the columns (seen in evaluation: it was).
                    conditionAsks += 1
                    result = ToolResult(text: conditionAsks == 1 ? LlamaAgentPrompt.conditionNote : LlamaAgentPrompt.conditionAgainNote, isError: true)
                } else if let before = results[key] {
                    repeats += 1
                    result = ToolResult(text: "You already ran exactly this statement. It returned:\n\(before.text)\n\nDo not run it again: use what you have, or write a different statement.", isError: before.isError)
                } else {
                    result = await tools.call(call)
                    results[key] = result
                    // The app ran the statement in another form than it was written (a bare SELECT * FROM as FROM-first): the
                    // call is kept as it RAN, so that what the model reads of itself in this turn is what a later turn replays,
                    // and what it copies from is the form the app wants. (The model's own text is with the app: the step's
                    // `written`.) Cheap for the helper's prompt cache: the message replaced is the one that was just generated,
                    // the last of the conversation; everything before it is as it was sent, so only this one call (a statement,
                    // some tens of tokens) is evaluated again, with the tool's result behind it, which is new in any case.
                    if let ran = result.ranArguments, ran != arguments {
                        messages[messages.count - 1] = .calling([LlamaToolCall(id: id, name: made.name, arguments: LlamaAgentPrompt.json(ran))], content: generation.text)
                        // Both spellings are this statement from now on: written again either way, it is a repetition.
                        results[LlamaAgentPrompt.key(ToolCall(id: id, name: made.name, arguments: ran))] = result
                    }
                }
                if Task.isCancelled { await helper.end(); return .cancelled }
                // A statement that changes something is with the person now (proposed, or refused by the read-only run and shown).
                if (call.name == ToolName.proposeStatement && !result.isError) || result.text.contains("has NOT been run") { proposed = true }
                lastWorked = !result.isError && !repeatedLast
                yield(.toolResult(id: id, result))
                messages.append(.tool(id, result.text))
            }
        } catch AgentFailure.ended(let event) {
            await helper.end()
            return event
        } catch {
            await helper.end()
            return .failed(.runtime(error.localizedDescription))
        }
    }
}
