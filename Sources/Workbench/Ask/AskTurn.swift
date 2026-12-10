// A conversation as values: what is asked, what the app did for the model on the way (the
// trace), and the answer as prose with results in it. All of it Codable: a conversation is
// part of the window's workspace in the session store and comes back after a quit, an update
// or a crash. Rows are never in here; they are in the engine's result store, named by
// `AskDataBlock.keptID`.
import Assistant
import DuckDBEngine
import Foundation

/// One thing that was done for the model while it worked on a question.
public struct AskStep: Codable, Equatable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case tables, describe, sample, profile, query, propose, search, read, thought, other
        /// (A kind that a later build wrote is a step of no particular kind here, not a session that cannot be read.)
        public init(from decoder: Decoder) throws { self = Kind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .other }
    }
    public var id: String
    public var kind: Kind
    /// "Looked at the tables", "Ran a query", "Looked up: Reading CSV Files › Options".
    public var title: String
    /// The statement, for the steps that have one.
    public var sql: String?
    /// The statement as the model wrote it, when `sql` is its FROM-first form (`AskSQL.idiomatic`: a bare
    /// `SELECT * FROM ...`); `nil` when the statement is as it was written. For counting what the model writes.
    public var written: String?
    /// "12 rows", or what went wrong in DuckDB's words.
    public var outcome: String?
    public var isError = false
    /// This query came after one that failed: the model read the error and tried again.
    public var isRepair = false
    public var resultID: String?
    public var docID: String?
    /// The table, view or file the step was about.
    public var subject: String?
    public var isRunning = false
    /// What the model read as the step's result (compact, cut): replayed to it in later turns.
    public var seen: String?
    /// For a statement that came with a chart (the `plot` tool): the chart as the model asked for it, a spec or "auto".
    /// Such a step is a query in every other respect.
    public var chart: String?
    /// The id of a later step of the turn whose statement refines this one (the same rows, and all of this one's
    /// columns among its own: `AskNear`). Such a step is not listed; it stays in the turn. `nil`: there is none.
    public var refinedBy: String?

    public init(id: String, kind: Kind, title: String, sql: String? = nil) {
        self.id = id
        self.kind = kind
        self.title = title
        self.sql = sql
    }
}

public extension AskStep {
    /// The step as the command line writes it with --json (`duckdb-ask`): `sql` is the statement that ran and is
    /// shown, `written` the model's own text when the two differ (a bare `SELECT * FROM` that ran FROM-first), else null.
    /// A step of the plot tool says so (`tool`) and has the chart as it was asked for (`chart`: a spec or "auto"); else both are null.
    /// Every step of the turn is written; `superseded` says that a later statement refined this one, so that the list
    /// a person sees leaves it out (`AskNear`): an evaluation counts such steps by it.
    var jsonRecord: [String: Any] {
        ["kind": kind.rawValue, "title": title, "sql": sql as Any? ?? NSNull(), "written": written as Any? ?? NSNull(), "outcome": outcome as Any? ?? NSNull(),
         "seen": seen as Any? ?? NSNull(), "isError": isError, "isRepair": isRepair, "superseded": refinedBy != nil,
         "tool": chart != nil ? ToolName.plot : NSNull(), "chart": chart as Any? ?? NSNull()]
    }
}

/// Rows in an answer.
public struct AskDataBlock: Codable, Equatable, Sendable, Identifiable {
    /// The result's name in the conversation ("r3").
    public var id: String
    public var sql: String
    public var style: AnswerMarkup.ResultStyle
    public var rowCount = 0
    public var columnNames: [String] = []
    public var isComplete = true
    /// For a single value: its text, kept here so that a number in a sentence survives
    /// even when its rows are no longer kept.
    public var valueText: String?
    /// The rows' name in the persistent result store; `nil` when they are not kept there.
    public var keptID: String?
    /// The result's chart, once its "Chart" switch was used: the spec and whether it is shown (AskCharts.swift).
    public var chart: AskChart?

    public init(id: String, sql: String, style: AnswerMarkup.ResultStyle) {
        self.id = id
        self.sql = sql
        self.style = style
    }
}

/// A statement the model may not run: shown with "Run this".
public struct AskProposal: Codable, Equatable, Sendable, Identifiable {
    public enum State: String, Codable, Sendable { case pending, running, done, failed, dismissed }
    public var id: String
    public var sql: String
    public var reason: String
    public var state = State.pending
    /// "42 rows changed", or DuckDB's error.
    public var message: String?

    public init(id: String, sql: String, reason: String) {
        self.id = id
        self.sql = sql
        self.reason = reason
    }
}

public enum AskBlock: Codable, Equatable, Sendable {
    case prose(String)
    case data(AskDataBlock)
    case proposal(AskProposal)
}

public struct AskCitation: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var heading: String
    public init(id: String, heading: String) {
        self.id = id
        self.heading = heading
    }
}

/// How a result's grid was left: where it was scrolled to, what was selected in it, and the widths the person gave
/// its columns.
public struct AskGridState: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    /// The selection's anchor and focus: row, column, row, column.
    public var selection: [Int]?
    /// The widths of the columns the person sized, by the column's place in the result.
    public var widths: [Int: Double]?

    public init(x: Double = 0, y: Double = 0, selection: GridSelection? = nil, widths: [Int: Double] = [:]) {
        self.x = x
        self.y = y
        self.selection = selection.map { [$0.anchor.row, $0.anchor.column, $0.focus.row, $0.focus.column] }
        self.widths = widths.isEmpty ? nil : widths
    }

    public var gridSelection: GridSelection? {
        guard let selection, selection.count == 4 else { return nil }
        return GridSelection(anchor: GridCell(row: selection[0], column: selection[1]), focus: GridCell(row: selection[2], column: selection[3]))
    }
    /// Nothing was scrolled, selected or sized: there is nothing to keep.
    public var isUntouched: Bool { x <= 0 && y <= 0 && selection == nil && widths == nil }
}

/// What the person did to a turn's views that is not the turn's content: kept with the turn, because the views of a
/// turn that is scrolled out of the window are let go, and the turn is to look as it was left when they are made anew.
public struct AskTurnViewState: Codable, Equatable, Sendable {
    /// The steps of the query log whose rows are open.
    public var openRows: [String]?
    /// The results whose statement the person opened or folded (by the result's place in the answer): true is open.
    public var statements: [String: Bool]?
    /// The grids that were scrolled, selected in or had columns sized (by the result's place in the answer).
    public var grids: [String: AskGridState]?
    public init() {}
    public var isEmpty: Bool { (openRows ?? []).isEmpty && (statements ?? [:]).isEmpty && (grids ?? [:]).isEmpty }
}

public struct AskTurn: Codable, Equatable, Sendable, Identifiable {
    public enum State: String, Codable, Sendable {
        case running, finished, cancelled, failed
        /// It was running when the app ended: what had arrived is kept, the rest never came.
        case interrupted
    }
    public var id: UUID
    public var question: String
    public var askedAt: Date
    public var state = State.running
    /// What went wrong, for `.failed`; and which kind (`noModel`, `outOfMemory`, `contextFull`, `runtime`).
    public var failure: String?
    public var failureKind: String?
    public var steps: [AskStep] = []
    /// The answer as the model wrote it, markers included.
    public var answer = ""
    /// The answer for the screen: `answer` taken apart, plus the proposals.
    public var blocks: [AskBlock] = []
    public var citations: [AskCitation] = []
    /// The model that answered (`ModelEntry.name`).
    public var model: String?
    public var isTraceExpanded = false
    /// The person opened or folded this turn's query log themselves: that stands for the
    /// turn, whatever the setting says. `nil`: the setting decides (shown, unless hidden).
    public var logShown: Bool?
    /// What was dropped on the window to begin this turn (paths); the turn's `question` is its name then.
    public var dropped: [String]?
    /// The files (paths, or patterns of files) that statements of this turn read and that became views by it.
    public var read: [String]?
    /// What the model was asked when that is not `question` (a turn that began with a drop).
    public var instruction: String?
    /// Questions to go on with, offered under the answer; a click asks one.
    public var suggestions: [String]?
    /// The person revealed the attempts that failed in this turn's query log (kept like the
    /// log's own fold). `nil` and `false`: only what worked is listed.
    public var attemptsShown: Bool?
    /// How the person left this turn's views; `nil` when nothing of it was touched.
    public var viewState: AskTurnViewState?
    public var seconds: Double?
    /// The turn went through the fixed pipeline (question, statement, result): its steps are
    /// the drafts of the statement. `nil` for a turn of the tool session.
    public var pipeline: Bool?

    public init(id: UUID = UUID(), question: String, askedAt: Date = Date()) {
        self.id = id
        self.question = question
        self.askedAt = askedAt
    }

    public var isRunning: Bool { state == .running }

    /// A step that did not come to a result: DuckDB refused the statement (an error, a
    /// missing file, something that would change data), or it was a repetition that was not run.
    public static func isFailedAttempt(_ step: AskStep) -> Bool {
        step.isError || (step.seen?.hasPrefix("You already ran exactly this statement") ?? false)
    }
    /// What the query log lists: the statements that ran, with what came back (and the model's thoughts). Of a statement
    /// and a later one that refines it (the same once more with a column added: `AskNear`), the later one.
    public var logSteps: [AskStep] { listedSteps(withFailedAttempts: false) }
    /// The list as it is shown: with the attempts that failed when the person revealed them; never with a step that a later one refined.
    public func listedSteps(withFailedAttempts: Bool) -> [AskStep] {
        steps.filter { $0.refinedBy == nil && (withFailedAttempts || !Self.isFailedAttempt($0)) }
    }
    /// What it leaves out, for the one line under it that reveals them.
    public var failedAttempts: [AskStep] { steps.filter(Self.isFailedAttempt) }
    /// "2 attempts that failed are not shown"; `nil` when there are none.
    public var failedAttemptsNote: String? {
        let count = failedAttempts.count
        return count == 0 ? nil : count == 1 ? "1 attempt that failed is not shown" : "\(count) attempts that failed are not shown"
    }

    /// Whether the query log is open: as the person left it, else as the setting says.
    public func showsLog(hiddenBySetting: Bool) -> Bool { logShown ?? !hiddenBySetting }

    public var dataBlocks: [AskDataBlock] {
        blocks.compactMap { if case .data(let block) = $0 { return block } else { return nil } }
    }
    public var proposals: [AskProposal] {
        blocks.compactMap { if case .proposal(let proposal) = $0 { return proposal } else { return nil } }
    }

    /// The steps that are worth a line in the trace (thoughts are shown, too, when there are any).
    public var traceSteps: [AskStep] { steps }

    /// One line for the collapsed trace: "Looked at 2 tables · ran 3 queries, 1 repaired · read 2 passages".
    public var traceSummary: String {
        // It counts what the log lists: the statements that ran. (Those that failed are the note under the log.)
        if pipeline == true {
            let ran = logSteps.filter { $0.kind == .query }.count
            return ran == 0 ? AskPipeline.attemptsSummary(steps, fixed: state != .failed) : "Ran \(ran) \(ran == 1 ? "query" : "queries")"
        }
        let steps = logSteps
        func count(_ kinds: AskStep.Kind...) -> Int { steps.filter { kinds.contains($0.kind) }.count }
        var parts: [String] = []
        let looked = Set(steps.filter { [.describe, .sample, .profile].contains($0.kind) }.compactMap { $0.subject?.lowercased() }).count
        if looked > 0 || count(.tables) > 0 { parts.append(looked > 0 ? "Looked at \(looked) \(looked == 1 ? "table" : "tables")" : "Looked at the tables") }
        let queries = count(.query)
        if queries > 0 { parts.append("ran \(queries) \(queries == 1 ? "query" : "queries")") }
        let docs = Set(steps.compactMap(\.docID)).count
        if docs > 0 { parts.append("read \(docs) \(docs == 1 ? "passage" : "passages") of the documentation") } else if count(.search) > 0 { parts.append("searched the documentation") }
        if count(.propose) > 0 { parts.append("proposed a change") }
        guard var first = parts.first else { return "" }
        first = first.prefix(1).uppercased() + first.dropFirst()
        return ([first] + parts.dropFirst()).joined(separator: " · ")
    }

    /// What the model is told of this turn when a later question is asked.
    /// The statement of this turn for a follow-up to refine; `nil` when it came to none.
    public var forFollowUp: PreviousStatement? {
        guard pipeline == true, state == .finished, let block = dataBlocks.last else { return nil }
        return PreviousStatement(question: question, sql: block.sql, columns: block.columnNames)
    }

    public var forHistory: ConversationTurn {
        let findings = steps.compactMap { step -> String? in
            guard step.kind == .query, !step.isError, let sql = step.sql, let outcome = step.outcome else { return nil }
            return "run_query: \(sql.replacingOccurrences(of: "\n", with: " ")) → \(step.resultID.map { $0 + ": " } ?? "")\(outcome)"
        }
        let replay = steps.compactMap { step -> ConversationStep? in
            guard let sql = step.sql, step.kind == .query || step.kind == .propose else { return nil }
            let result = step.seen ?? step.outcome ?? ""
            var arguments = ["sql": sql]
            if let chart = step.chart, step.kind == .query, !AskCharts.isAuto(chart) { arguments["chart"] = chart }
            return ConversationStep(tool: step.kind != .query ? ToolName.proposeStatement : step.chart != nil ? ToolName.plot : ToolName.runQuery, arguments: arguments,
                                    result: result.count > Self.replayedCharacters ? String(result.prefix(Self.replayedCharacters)) + "…" : result, isError: step.isError)
        }
        var said = AnswerText.plain(answer, citations: citations.map(\.id))
        if said.isEmpty, let failure { said = "(No answer: \(failure))" }
        return ConversationTurn(question: instruction ?? question, answer: said, findings: Array(findings.suffix(6)), steps: replay, summary: summary(answer: said))
    }
}

extension AskTurn {
    /// The most characters of a step's result that are replayed in a later turn.
    static let replayedCharacters = 1_200

    /// The turn in a few lines, for when the conversation has to be compacted: the question,
    /// the statements that worked (they carry the places, tables and reader calls that were
    /// established) with what they returned, and the answer's first words.
    func summary(answer: String) -> String {
        var lines = ["Asked: " + question]
        let worked = steps.filter { $0.kind == .query && !$0.isError && $0.sql != nil }
        for step in worked.suffix(4) {
            let sql = (step.sql ?? "").replacingOccurrences(of: "\n", with: " ")
            lines.append("Ran: " + (sql.count > 300 ? String(sql.prefix(300)) + "…" : sql) + (step.outcome.map { " → " + $0 } ?? ""))
        }
        if !answer.isEmpty { lines.append("Answered: " + (answer.count > 400 ? String(answer.prefix(400)) + "…" : answer).replacingOccurrences(of: "\n", with: " ")) }
        return lines.joined(separator: "\n")
    }
}

/// Something sent while a question was being worked on: a text, something dropped, or what
/// was dropped with the question typed for it. It waits and is part of the next turn (AskQueue.swift).
public struct AskQueued: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var text: String?
    /// Paths of what was dropped.
    public var dropped: [String]?

    public init(id: UUID = UUID(), text: String? = nil, dropped: [String]? = nil) {
        self.id = id
        self.text = text
        self.dropped = dropped
    }

    /// One line for the list of what waits: the text, the name of what was dropped, or both.
    public var words: String {
        let name = dropped.map { AskDrop.heading($0) }
        return [name, text].compactMap { $0 }.joined(separator: ": ")
    }
}

/// The conversation of a window, as it is kept.
public struct PersistedConversation: Codable, Equatable, Sendable {
    public var version = 1
    /// Under this id its results are kept in the result store (`ResultClientInfo.tabID`).
    public var id: UUID
    public var turns: [AskTurn]
    public var subjects: [AskSubject]?
    /// What was typed and not sent.
    public var draft: String?
    /// What was sent while a question was being worked on and has not been asked yet.
    public var queued: [AskQueued]?
    public var nextResult: Int?
    /// The name the person gave its tab; `nil`: it is called by its first question.
    public var title: String?
    /// A turn ended while another conversation was in front, and it has not been looked at since.
    public var unseen: Bool?

    public init(id: UUID = UUID(), turns: [AskTurn] = []) {
        self.id = id
        self.turns = turns
    }

    /// A turn that cannot be read (a value in it that a later build wrote) is left out: the conversation, its
    /// window and the session it is in are read without it.
    public init(from decoder: Decoder) throws {
        struct Readable: Decodable {
            var turn: AskTurn?
            // (Not counted as something lost: a turn with a value a later build wrote is left out without a word.)
            init(from decoder: Decoder) throws { turn = try? AskTurn(from: decoder) }
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // (Each part for itself: one that is of another kind than it should be is as if it were not there. A
        // conversation without its id gets a new one; the rows that were kept under the old one are let go.)
        version = ReadLosses.lenient(decoder) { try values.decodeIfPresent(Int.self, forKey: .version) } ?? 1
        id = ReadLosses.lenient(decoder) { try values.decode(UUID.self, forKey: .id) } ?? UUID()
        turns = (ReadLosses.lenient(decoder) { try values.decode([Readable].self, forKey: .turns) } ?? []).compactMap(\.turn)
        subjects = ReadLosses.lenient(decoder) { try values.decodeIfPresent([AskSubject].self, forKey: .subjects) }
        draft = ReadLosses.lenient(decoder) { try values.decodeIfPresent(String.self, forKey: .draft) }
        queued = ReadLosses.lenient(decoder) { try values.decodeIfPresent([AskQueued].self, forKey: .queued) }
        nextResult = ReadLosses.lenient(decoder) { try values.decodeIfPresent(Int.self, forKey: .nextResult) }
        title = ReadLosses.lenient(decoder) { try values.decodeIfPresent(String.self, forKey: .title) }
        unseen = ReadLosses.lenient(decoder) { try values.decodeIfPresent(Bool.self, forKey: .unseen) }
    }

    /// As it is kept when its tab is closed, to be brought back: under a new id and without
    /// the rows, which went with the tab (its results offer "Run Again").
    public var forReopening: PersistedConversation {
        var copy = self
        copy.id = UUID()
        copy.unseen = nil
        for turn in copy.turns.indices {
            for block in copy.turns[turn].blocks.indices {
                if case .data(var data) = copy.turns[turn].blocks[block], data.keptID != nil {
                    data.keptID = nil
                    copy.turns[turn].blocks[block] = .data(data)
                }
            }
        }
        return copy
    }

    public var isEmpty: Bool { turns.isEmpty && (subjects ?? []).isEmpty && (draft ?? "").isEmpty && (queued ?? []).isEmpty }
}

/// Which of the two surfaces of a database window is up: asking, or the SQL editor.
public enum WorkSurface: String, Codable, Sendable, CaseIterable {
    case ask, sql

    /// What a window shows: what it showed last; a new window asks when a model is ready
    /// and is the SQL editor when none is (with a quiet offer to get one).
    public static func initial(saved: String?, modelReady: Bool, assistantAvailable: Bool = true) -> WorkSurface {
        guard assistantAvailable else { return .sql }
        if let saved, let surface = WorkSurface(rawValue: saved) { return surface }
        return modelReady ? .ask : .sql
    }
}
