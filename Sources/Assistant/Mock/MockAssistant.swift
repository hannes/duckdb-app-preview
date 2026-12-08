// A stand-in for the model: it "answers" by playing a script. Deterministic and scriptable,
// for tests and pictures; it goes through the same contract as a real runtime (it announces
// tool calls, has the app carry them out, reads the answers), so that everything on the
// app's side of the contract is exercised for real.
import Foundation

/// One step of a scripted answer.
public enum MockStep: Sendable, Equatable {
    case status(String)
    case think(String)
    /// Prose of the answer, streamed in pieces. `$1`, `$2`, ... stand for the result ids the
    /// tool calls of this script got, in order; `$last` for the newest.
    case say(String)
    /// A tool call; the app carries it out.
    case call(String, [String: String])
    /// Only when the last tool call failed: think this, then call `run_query` with the SQL
    /// (how a model repairs a statement after reading the binder's error).
    case repair(thought: String, sql: String)
    /// Only when the last tool call failed: call this tool with these arguments (a chart that is repaired after the reader's words).
    case retry(String, [String: String])
    /// Only when the last tool call failed: say this and end the answer.
    case giveUp(String)
    case wait(Double)
    case fail(AssistantError)
    /// Generates forever (until cancelled): a run in flight.
    case hang
}

public struct MockScript: Sendable, Equatable {
    public var steps: [MockStep]
    public init(_ steps: [MockStep]) { self.steps = steps }
}

/// A scripted answer to `draft`: the statements the "model" writes, one per round (the
/// first, then one after each error it is shown; the last one again when asked for more).
public enum SQLScript: Sendable, Equatable {
    case statements([String])
    /// A short answer in words instead of a statement.
    case answer(String)
    case fail(AssistantError)
    /// Never comes to a statement (until cancelled).
    case hang
}

public final class MockAssistant: Assistant, @unchecked Sendable {
    public struct SQLRule: Sendable {
        public var matches: @Sendable (String) -> Bool
        public var script: @Sendable (SQLRequest) -> SQLScript
        public init(matches: @escaping @Sendable (String) -> Bool, script: @escaping @Sendable (SQLRequest) -> SQLScript) {
            self.matches = matches
            self.script = script
        }
        public static func words(_ words: String..., script: SQLScript) -> SQLRule {
            SQLRule(matches: { question in words.allSatisfy { question.lowercased().contains($0) } }, script: { _ in script })
        }
    }
    private var sqlRules: [SQLRule] = []
    private var sqlFallback: @Sendable (SQLRequest) -> SQLScript = { _ in .answer("I do not have a script for that question.") }
    private var drafted: [SQLRequest] = []
    public let supportsToolSession = true

    public func add(_ rule: SQLRule) { lock.withLock { sqlRules.append(rule) } }
    public func setSQLFallback(_ script: SQLScript) { lock.withLock { sqlFallback = { _ in script } } }
    /// Every request for a draft so far (what the app put into the prompt, round by round).
    public var draftRequests: [SQLRequest] { lock.withLock { drafted } }

    public func draft(_ request: SQLRequest) -> AsyncStream<DraftEvent> {
        let script: SQLScript = lock.withLock {
            drafted.append(request)
            return (sqlRules.first { $0.matches(request.question) }?.script ?? sqlFallback)(request)
        }
        return AsyncStream { continuation in
            let task = Task { [library, pace, pieceLength] in
                func end(_ event: DraftEvent?) {
                    if Task.isCancelled { continuation.yield(.cancelled) } else if let event { continuation.yield(event) }
                    continuation.finish()
                }
                guard await library.state(of: request.model).isReady, let entry = await library.entries().first(where: { $0.id == request.model }) else { return end(.failed(.noModel)) }
                guard ModelChoice.fits(entry, physicalMemory: library.physicalMemory) else { return end(.failed(.outOfMemory)) }
                if SystemBrief.estimatedTokens(request.brief + request.schema + request.question) > entry.contextTokens { return end(.failed(.contextFull)) }
                if pace > 0 { try? await Task.sleep(nanoseconds: UInt64(pace * 8e9)) }
                switch script {
                case .statements(let all):
                    guard !all.isEmpty else { return end(.failed(.runtime("no statement"))) }
                    end(.statement(all[min(request.attempts.count, all.count - 1)]))
                case .answer(let text):
                    var rest = Substring(text)
                    while !rest.isEmpty, !Task.isCancelled {
                        let piece = rest.prefix(pieceLength)
                        rest = rest.dropFirst(piece.count)
                        continuation.yield(.text(String(piece)))
                        if pace > 0 { try? await Task.sleep(nanoseconds: UInt64(pace * 1e9)) }
                    }
                    end(nil)
                case .fail(let error): end(.failed(error))
                case .hang:
                    continuation.yield(.status("Writing a query…"))
                    while !Task.isCancelled { try? await Task.sleep(nanoseconds: 50_000_000) }
                    end(nil)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public struct Rule: Sendable {
        public var matches: @Sendable (String) -> Bool
        public var script: MockScript
        public init(matches: @escaping @Sendable (String) -> Bool, script: MockScript) {
            self.matches = matches
            self.script = script
        }
        /// The question contains all of these words, whatever their case.
        public static func words(_ words: String..., script: MockScript) -> Rule {
            Rule(matches: { question in words.allSatisfy { question.lowercased().contains($0) } }, script: script)
        }
    }

    private let lock = NSLock()
    private var rules: [Rule]
    private var fallback: MockScript
    private var asked: [AskRequest] = []
    public let library: MockModelLibrary
    /// Seconds between the pieces of streamed text, and before each tool call; 0 in tests.
    public var pace: Double
    /// Characters per piece of streamed text.
    public var pieceLength = 14

    public init(library: MockModelLibrary = MockModelLibrary(), rules: [Rule] = [], fallback: MockScript = MockScript([.say("I do not have a script for that question.")]), pace: Double = 0) {
        self.library = library
        self.rules = rules
        self.fallback = fallback
        self.pace = pace
    }

    public func add(_ rule: Rule) { lock.withLock { rules.append(rule) } }
    /// The script for the next questions that no rule matches.
    public func setFallback(_ script: MockScript) { lock.withLock { fallback = script } }
    /// Every request so far (what the app put into the prompt: history, brief, context).
    public var requests: [AskRequest] { lock.withLock { asked } }

    public func ask(_ request: AskRequest, tools: ToolExecutor) -> AsyncStream<AssistantEvent> {
        let script: MockScript = lock.withLock {
            asked.append(request)
            return rules.first { $0.matches(request.question) }?.script ?? fallback
        }
        return AsyncStream { continuation in
            let task = Task { [library, pace, pieceLength] in
                func emit(_ event: AssistantEvent) { continuation.yield(event) }
                func rest(_ seconds: Double) async -> Bool {
                    if seconds > 0 { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
                    return !Task.isCancelled
                }
                func end(_ event: AssistantEvent) {
                    emit(Task.isCancelled ? .cancelled : event)
                    continuation.finish()
                }
                // As a runtime would: no model, or one that does not fit, before anything else.
                guard await library.state(of: request.model).isReady, let entry = await library.entries().first(where: { $0.id == request.model }) else {
                    return end(.failed(.noModel))
                }
                guard ModelChoice.fits(entry, physicalMemory: library.physicalMemory) else { return end(.failed(.outOfMemory)) }
                if SystemBrief.estimatedTokens(request.brief + request.context + request.question) > entry.contextTokens { return end(.failed(.contextFull)) }
                var results: [String] = []
                var lastFailed = false
                var calls = 0, answer = 0
                func call(_ name: String, _ arguments: [String: String]) async -> Bool {
                    guard calls < request.maxToolCalls else { return true }
                    calls += 1
                    let call = ToolCall(id: "call-\(calls)", name: name, arguments: arguments)
                    emit(.toolCall(call))
                    guard await rest(pace * 4) else { return false }
                    let result = await tools.call(call)
                    guard !Task.isCancelled else { return false }
                    lastFailed = result.isError
                    if let id = result.resultID { results.append(id) }
                    emit(.toolResult(id: call.id, result))
                    return true
                }
                for step in script.steps {
                    guard !Task.isCancelled else { break }
                    switch step {
                    case .status(let text): emit(.status(text))
                    case .think(let text):
                        emit(.thinking(text))
                        guard await rest(pace * 2) else { break }
                    case .say(var text):
                        if let last = results.last { text = text.replacingOccurrences(of: "$last", with: last) }
                        for (index, id) in results.enumerated().reversed() { text = text.replacingOccurrences(of: "$\(index + 1)", with: id) }
                        var rest_ = Substring(text)
                        while !rest_.isEmpty, !Task.isCancelled {
                            let piece = rest_.prefix(pieceLength)
                            rest_ = rest_.dropFirst(piece.count)
                            emit(.text(String(piece)))
                            answer += SystemBrief.estimatedTokens(String(piece))
                            if pace > 0 { _ = await rest(pace) }
                        }
                    case .call(let name, let arguments):
                        guard await call(name, arguments) else { break }
                    case .repair(let thought, let sql):
                        guard lastFailed else { continue }
                        emit(.thinking(thought))
                        guard await call(ToolName.runQuery, ["sql": sql]) else { break }
                    case .retry(let name, let arguments):
                        guard lastFailed else { continue }
                        guard await call(name, arguments) else { break }
                    case .giveUp(let text):
                        guard lastFailed else { continue }
                        emit(.text(text))
                        return end(.finished(AskUsage(answerTokens: answer)))
                    case .wait(let seconds):
                        guard await rest(seconds) else { break }
                    case .fail(let error):
                        return end(.failed(error))
                    case .hang:
                        while await rest(0.05) {}
                    }
                }
                end(.finished(AskUsage(promptTokens: SystemBrief.estimatedTokens(request.brief + request.context + request.question), answerTokens: answer)))
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

// MARK: canned answers

public extension MockAssistant {
    /// The stand-in with the answers the pictures and the demo use, on a database with the
    /// tables `customers` and `orders` (the mock engine's, and the ones the pictures make).
    static func demo(library: MockModelLibrary = MockModelLibrary(ready: ["slide-rule-12b"]), pace: Double = 0) -> MockAssistant {
        let assistant = MockAssistant(library: library, rules: DemoScripts.rules, fallback: DemoScripts.lookAround, pace: pace)
        for rule in DemoSQL.rules { assistant.add(rule) }
        assistant.setSQLFallback(DemoSQL.overview)
        return assistant
    }
}

public enum DemoScripts {
    static func query(_ sql: String) -> MockStep { .call(ToolName.runQuery, ["sql": sql]) }

    /// A chart that was asked for: a statement and how its rows are drawn.
    public static func plot(_ sql: String, _ chart: String? = nil) -> MockStep { .call(ToolName.plot, chart.map { ["sql": sql, "chart": $0] } ?? ["sql": sql]) }

    /// "Revenue by country as a bar chart", on the shop.
    public static let revenueChart = MockScript([
        plot("FROM orders JOIN customers USING (customer_id)\nSELECT country, sum(order_total) AS revenue\nGROUP BY ALL\nORDER BY revenue DESC",
             #"{"mark": "bar", "encoding": {"x": {"field": "country", "type": "nominal", "sort": null}, "y": {"field": "revenue", "type": "quantitative"}}}"#),
        .say("Revenue by country, the largest first:\n\n{{result:$last}}"),
    ])

    /// Charts of the Palmer penguins (a table `penguins`): how many of each species, body mass over the years, and the bills.
    public static let penguinBars = MockScript([
        plot("FROM penguins\nSELECT species, count(*) AS penguins\nGROUP BY ALL\nORDER BY penguins DESC",
             #"{"mark": "bar", "encoding": {"x": {"field": "species", "type": "nominal", "sort": null, "axis": {"labelAngle": 0}}, "y": {"field": "penguins", "type": "quantitative"}}}"#),
        .say("Adelie penguins are the most numerous of the three species, Chinstrap the fewest:\n\n{{result:$last}}"),
    ])
    public static let penguinLines = MockScript([
        plot("FROM penguins\nSELECT make_date(year, 1, 1) AS measured, species, avg(body_mass_g) AS body_mass_g\nGROUP BY ALL\nORDER BY measured",
             #"{"encoding": {"x": {"field": "measured", "type": "temporal", "timeUnit": "year", "title": "year"}, "y": {"field": "body_mass_g", "type": "quantitative", "scale": {"zero": false}}, "color": {"field": "species", "type": "nominal"}}, "layer": [{"mark": "line"}, {"mark": {"type": "point", "filled": true}}]}"#),
        .say("The average body mass of each species over the three years of the study. Gentoo penguins are by far the heaviest in every year:\n\n{{result:$last}}"),
    ])
    public static let penguinBills = MockScript([
        plot("FROM penguins\nSELECT bill_length_mm, bill_depth_mm, species\nWHERE bill_length_mm IS NOT NULL",
             #"{"mark": "point", "encoding": {"x": {"field": "bill_length_mm", "type": "quantitative", "scale": {"zero": false}}, "y": {"field": "bill_depth_mm", "type": "quantitative", "scale": {"zero": false}}, "color": {"field": "species", "type": "nominal"}}}"#),
        .say("Bill length against bill depth, one point for each penguin. The three species form three groups: within each, longer bills are also deeper.\n\n{{result:$last}}"),
    ])

    /// "What is in here?": look first, then speak.
    public static let lookAround = MockScript([
        .think("I should see which tables there are before saying anything."),
        .call(ToolName.listTables, [:]),
        .call(ToolName.describeTable, ["name": "orders"]),
        .call(ToolName.sampleRows, ["name": "orders", "limit": "5"]),
        query("SELECT count(*) AS orders, min(ordered_at)::DATE AS first_order, max(ordered_at)::DATE AS last_order FROM orders"),
        .say("""
            This database holds a shop's orders and the customers who placed them.

            - `customers`: one row per customer, with a country, a signup date and whether they are still active.
            - `orders`: one row per order, with its customer, its total and when it was placed.

            The orders span this period:

            {{result:$last}}

            The two tables join on `customer_id`. You could ask how revenue developed, which countries buy most, or whether anything in the data looks odd.
            """),
    ])

    /// A multi-step answer with two results.
    public static let revenueByCountry = MockScript([
        .think("Revenue is the sum of order totals. The country is on the customer, so I need the join."),
        .call(ToolName.listTables, [:]),
        .call(ToolName.describeTable, ["name": "orders"]),
        .call(ToolName.describeTable, ["name": "customers"]),
        query("SELECT sum(order_total) AS revenue FROM orders"),
        query("SELECT country, count(*) AS orders, sum(order_total) AS revenue\nFROM orders JOIN customers USING (customer_id)\nGROUP BY ALL\nORDER BY revenue DESC"),
        .say("""
            Total revenue across all orders:

            {{result:$1|value}}

            By country, most of it comes from a handful of markets:

            {{result:$2}}

            The top three countries account for well over half of the revenue. Ask me to break any of them down by month.
            """),
    ])

    /// The model invents a column; the binder says so; the model reads the error and repairs.
    public static let repaired = MockScript([
        .call(ToolName.describeTable, ["name": "orders"]),
        query("SELECT date_trunc('month', ordered_at) AS month, sum(amount) AS revenue\nFROM orders\nGROUP BY ALL\nORDER BY month"),
        .repair(thought: "There is no column amount. The error suggests order_total.",
                sql: "SELECT date_trunc('month', ordered_at) AS month, sum(order_total) AS revenue\nFROM orders\nGROUP BY ALL\nORDER BY month"),
        .say("""
            Revenue by month:

            {{result:$last}}

            (My first attempt used a column that does not exist; the query above is the corrected one.)
            """),
    ])

    /// Asked to change something: the model may only propose.
    public static let proposedWrite = MockScript([
        .call(ToolName.describeTable, ["name": "customers"]),
        query("SELECT count(*) AS inactive FROM customers WHERE NOT is_active"),
        .call(ToolName.proposeStatement, ["sql": "DELETE FROM customers WHERE NOT is_active", "reason": "Removes the customers that are marked inactive."]),
        .say("""
            This many customers are marked inactive:

            {{result:$1|value}}

            I cannot change your data myself; the statement below would remove them. Review it, and run it if it is what you want. Their orders would stay in `orders`.
            """),
    ])

    /// A question that needs no query: the documentation answers it.
    public static let howToReadCSV = MockScript([
        .call(ToolName.searchDocumentation, ["query": "read csv semicolon delimiter header"]),
        .call(ToolName.readDocumentation, ["id": "csv/options"]),
        .say("""
            DuckDB reads a CSV file as a table, and works out the delimiter, the header and the column types from a sample of the file {{doc:csv/overview}}:

            ```sql
            FROM 'measurements.csv';
            ```

            When it guesses wrong, say what you know {{doc:csv/options}}:

            ```sql
            FROM read_csv('measurements.csv', delim = ';', header = true, dateformat = '%d.%m.%Y');
            ```

            `DESCRIBE FROM 'measurements.csv'` shows the columns it found without reading the whole file. Drop the file on this window and I will look at it for you.
            """),
    ])

    public static let failsOutOfMemory = MockScript([.status("Loading the model…"), .wait(0.2), .fail(.outOfMemory)])
    public static let neverEnds = MockScript([
        .call(ToolName.listTables, [:]),
        .call(ToolName.describeTable, ["name": "orders"]),
        query("SELECT customer_id, count(*) AS orders FROM orders GROUP BY ALL ORDER BY orders DESC"),
        .hang,
    ])

    public static let rules: [MockAssistant.Rule] = [
        .words("penguin", "bar chart", script: penguinBars),
        .words("penguin", "line chart", script: penguinLines),
        .words("scatter", "bill", script: penguinBills),
        .words("bar chart", script: revenueChart),
        .words("csv", script: howToReadCSV),
        .words("month", script: repaired),
        .words("revenue", script: revenueByCountry),
        .words("delete", script: proposedWrite),
        .words("remove", script: proposedWrite),
        .words("memory", script: failsOutOfMemory),
        .words("every", "customer", script: neverEnds),
    ]
}

/// The canned statements of the pictures and the demonstration, for a database with the
/// tables `customers` and `orders`.
public enum DemoSQL {
    public static let overview = SQLScript.statements(["SELECT count(*) AS orders, min(ordered_at)::DATE AS first_order, max(ordered_at)::DATE AS last_order, sum(order_total) AS revenue\nFROM orders"])
    public static let revenueByCountry = SQLScript.statements(["SELECT country, count(*) AS orders, sum(order_total) AS revenue\nFROM orders JOIN customers USING (customer_id)\nGROUP BY ALL\nORDER BY revenue DESC"])
    /// A column that does not exist first; the right one after DuckDB's error.
    public static let revenueByMonth = SQLScript.statements([
        "SELECT date_trunc('month', ordered_at) AS month, sum(amount) AS revenue\nFROM orders\nGROUP BY ALL\nORDER BY month",
        "SELECT date_trunc('month', ordered_at) AS month, sum(order_total) AS revenue\nFROM orders\nGROUP BY ALL\nORDER BY month",
    ])
    public static let deleteInactive = SQLScript.statements(["DELETE FROM customers WHERE NOT is_active"])
    /// Never binds: the same made-up table every time.
    public static let hopeless = SQLScript.statements(["SELECT region, sum(profit) FROM sales_summary GROUP BY ALL"])
    public static let longRunning = SQLScript.statements(["SELECT count(*) AS pairs\nFROM range(4000000000) a, range(1000) b\nWHERE a.range % 7 = b.range % 7"])
    public static let readingCSV = SQLScript.answer("""
        DuckDB reads a CSV file as a table and works out the delimiter, the header and the column types from a sample of it {{doc:csv/overview}}. When it guesses wrong, say what you know {{doc:csv/options}}:

        ```sql
        FROM read_csv('measurements.csv', delim = ';', header = true);
        ```

        Drop the file on this window and ask about it.
        """)

    public static let rules: [MockAssistant.SQLRule] = [
        .words("csv", script: readingCSV),
        // A follow-up refines the statement before it.
        MockAssistant.SQLRule(matches: { $0.lowercased().contains("only for") }, script: { request in
            guard let previous = request.previous else { return .answer("Only for what? Ask a question first.") }
            let place = request.question.components(separatedBy: "only for ").last?.trimmingCharacters(in: CharacterSet(charactersIn: " ?.")) ?? ""
            return .statements(["FROM (\n\(previous.sql)\n)\nWHERE country = '\(place.replacingOccurrences(of: "'", with: "''", options: .literal))'"])
        }),
        .words("month", script: revenueByMonth),
        .words("revenue", script: revenueByCountry),
        .words("delete", script: deleteInactive),
        .words("profit", script: hopeless),
        .words("memory", script: .fail(.outOfMemory)),
        .words("pairs", script: longRunning),
    ]
}
