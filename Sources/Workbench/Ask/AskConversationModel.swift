// The conversation of a database window, without its views: questions go to the assistant
// with the app's tools, the events that come back become a turn (trace, prose, results), the
// results' rows are kept in the result store, and all of it is written with the window's
// workspace. Works without a database too (no instance: the tools that need one say so, the
// documentation and files that were added still answer).
import Assistant
import DuckDBEngine
import Foundation

@MainActor
public final class AskConversationModel {
    public enum Change: Equatable, Sendable {
        /// Turns were added or removed.
        case turns
        /// One turn's content changed (text arrived, a step, a result, a proposal's state).
        case turn(UUID)
        /// Running or not, and what the progress line says.
        case progress
        case subjects
        /// What waits to be sent changed (AskQueue.swift).
        case queue
    }

    public private(set) var id = UUID()
    public private(set) var turns: [AskTurn] = [] {
        didSet { if oldValue.first?.question != turns.first?.question { onTabChange?() } }
    }

    // The conversation as a tab of its window (several conversations: DatabaseWindowModel).
    /// What the tab is called when the person named it; `nil`: by its first question.
    public var customTitle: String? { didSet { if customTitle != oldValue { onTabChange?(); onSave?() } } }
    public static let untitled = "New Conversation"
    /// The tab's name: the person's, else the first question (shortened), else "New Conversation".
    public var title: String { customTitle ?? turns.first.map { Self.shortTitle($0.question) } ?? Self.untitled }
    /// A question as a tab's name: its first line, without the breaks and runs of spaces, cut at a word.
    public static func shortTitle(_ question: String, limit: Int = 44) -> String {
        let line = question.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let words = line.split(whereSeparator: \.isWhitespace)
        var out = ""
        for word in words {
            if out.isEmpty { out = String(word.prefix(limit)) + (word.count > limit ? "…" : ""); continue }
            if out.count + 1 + word.count > limit { return out + "…" }
            out += " " + word
        }
        return out.isEmpty ? untitled : out
    }
    /// The tab's name, whether it works, or whether it has something unseen changed: the window shows it in the tab.
    public var onTabChange: (() -> Void)?
    /// The conversation is the one its window shows. One that is not and ends a turn has something unseen.
    public var isInFront = true { didSet { if isInFront { hasUnseenAnswer = false } } }
    /// A turn ended by itself while another conversation was in front: its tab says so until it is looked at.
    public internal(set) var hasUnseenAnswer = false { didSet { if hasUnseenAnswer != oldValue { onTabChange?(); onSave?() } } }
    /// The line the turns of all conversations that share the assistant stand in (AskTurnLine.swift); `nil`: no line, a turn asks at once.
    public var line: AskTurnLine?
    /// The turn that stands in the line and has not been let through yet.
    private var lineTurn: UUID?
    /// The turn is behind another conversation's in the line (the progress line says so).
    public private(set) var isWaitingInLine = false
    static let waitingInLine = "Waiting for another conversation to finish…"
    /// The turn that is running (for the line, which knows turns by their ids).
    private var runningTurn: UUID?
    public private(set) var subjects: [AskSubject] = []
    /// What is typed and not sent: kept, so that a quit in the middle of a question loses nothing.
    public var draft = "" { didSet { if draft != oldValue { onSave?() } } }
    public var onChange: ((Change) -> Void)?
    /// Something that is kept changed: whoever holds the model writes the workspace.
    public var onSave: (() -> Void)?
    /// A proposal that was run may have changed the catalog.
    public var onCatalogMayHaveChanged: (() -> Void)?

    // What the window gives it.
    public var assistant: Assistant?
    /// The questions of a sample that is being tried, by its files (AskSample.swift).
    var sampleQuestions: [[String]: [String]] = [:]
    public var knowledge: KnowledgeSource?
    /// The model to ask, when one is chosen and ready.
    public var model: () -> ModelEntry? = { nil }
    /// The window's preview policy (the tools add their own limits: `AskPolicy`).
    public var basePolicy = PreviewPolicy.standard
    /// The rows of results an answer shows are kept in the result store (`keepRows`). Off:
    /// they live as long as the window, and come back as "Run again".
    public var keepsResults = true
    /// The optional tool session instead of the fixed pipeline (question, statement, result).
    /// Off: it is not what the app does, and is kept for a runtime that proves it useful.
    public var usesToolSession = false
    /// How many earlier turns go into a prompt, at most.
    public var historyLimit = 40
    /// The most statements the model may run for one question before it must answer.
    public var maxToolCalls = 8
    /// What ~ stands for (a test says something else).
    public var homeDirectory = NSHomeDirectory()
    /// The home the model is told and paths are shown from: the one DuckDB expands `~` to in the open
    /// database (its `home_directory`, or the home in effect), so that what the model reads and what it
    /// writes back mean the same folder. Without a database: `homeDirectory`.
    var homeInEffect: String { instance?.expandingHome("~") ?? homeDirectory }
    public var now: () -> Date = Date.init

    public private(set) var isRunning = false {
        didSet {
            guard oldValue != isRunning else { return }
            if !isRunning {
                // The model is free for the next conversation in the line.
                if let turn = runningTurn { line?.leave(turn) }
                runningTurn = nil
                if !isInFront, !wasStopped { hasUnseenAnswer = true }
                // What was sent or dropped while a question was being worked on is next (AskQueue.swift).
                turnEnded()
            }
            onTabChange?()
        }
    }
    /// What was sent while a question was being worked on, texts and drops in the order they came (AskQueue.swift).
    public internal(set) var queue: [AskQueued] = []
    /// The queue waits for the person's word (after a Stop, after a relaunch): no turn's end sends it.
    var queueIsHeld = false
    /// Stop was pressed on the turn that is running: its end sends nothing.
    var wasStopped = false
    /// A turn ended by itself and the queue is its next turn, in a moment.
    var queueTask: Task<Void, Never>?
    /// The line over the input while it works: "Looking at orders…".
    public private(set) var progressText: String?

    /// The window's database is being opened or restored (set by the window's model); a
    /// question waits with `waitForDatabase` until it is not.
    public var isDatabaseSettling: () -> Bool = { false }
    public var waitForDatabase: () async -> Void = {}

    private var instance: Instance?
    private var session: Session?
    private var syntax: SQLSyntax?
    private var persistence: ResultPersisting?
    private var slots: [String: ResultSlot] = [:]
    /// The statement behind each slot (the slot itself no longer carries it).
    private var slotSQL: [String: String] = [:]
    private var tools: AskTools?
    /// The views of the files are being made (AskFileViews.swift); one drop's after the other's.
    private var fileViewsTask: Task<Void, Never>?
    /// How many makings of views have not ended, and what tells them that the conversation was let go of.
    private var fileViewsPending = 0
    private var fileViewsStops: [Flag] = []
    /// The turn whose question waits for the database to be open and restored.
    private var waitingTurn: UUID?
    private var runTask: Task<Void, Never>?
    private var nextResult = 1
    private var settleTasks: [Task<Void, Never>] = []
    /// Headings of the passages the tools have shown, by id (for the list of sources).
    private var headings: [String: String] = [:]

    public init() {}

    // MARK: the database

    /// The window's database is open: the conversation gets a session of its own.
    public func attach(_ instance: Instance, syntax: SQLSyntax, persistence: ResultPersisting?) {
        self.instance = instance
        self.syntax = syntax
        self.persistence = persistence
        session = try? instance.newSession()
        // What the conversation is about has its views in this database too (a window that came back, or came back from the terminal).
        makeFileViews(for: ownFiles)
    }

    /// The instance goes (the window closes, the terminal takes the file): what runs is
    /// cancelled; rows that are kept in the store are let go of, the others disposed of.
    public func detach() {
        cancel()
        for block in turns.flatMap(\.dataBlocks) {
            guard let slot = slots.removeValue(forKey: block.id) else { continue }
            if block.keptID == nil { slot.dispose() }
        }
        slots = [:]
        fileViewsTask?.cancel()
        fileViewsTask = nil
        for stop in fileViewsStops { stop.set() }
        fileViewsStops = []
        session?.close()
        session = nil
        instance = nil
        persistence = nil
        onChange?(.turns)
    }

    /// The syntax without a database (a window whose database is not open yet still answers).
    public func use(syntax: SQLSyntax) { if self.syntax == nil { self.syntax = syntax } }

    // MARK: asking

    public var canAsk: Bool { !isRunning && assistant != nil }

    /// Asks. Returns the new turn's id, or `nil` when no turn began: the text was empty, or a
    /// question is being worked on and this one waits in the queue (AskQueue.swift).
    @discardableResult
    public func ask(_ text: String) -> UUID? {
        guard !mustWait else {
            enqueue(text: text, dropped: nil)
            return nil
        }
        return begin(text)
    }

    /// A turn begins. `heading` is what the turn is called on screen when that is not the
    /// question itself (the name of what was dropped); `instruction` is what the model is
    /// asked then; `prepare` runs once the database is there, before the model is asked, and
    /// may add to the instruction or end the turn itself (AskDrop.swift).
    @discardableResult
    func begin(_ text: String, heading: String? = nil, dropped: [String]? = nil, prepare: (@MainActor (UUID) async -> Preparation)? = nil) -> UUID? {
        let instruction = AskSQL.scrubbed(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !instruction.isEmpty, !isRunning else { return nil }
        var turn = AskTurn(question: heading ?? instruction, askedAt: now())
        if heading != nil { turn.instruction = instruction }
        turn.dropped = dropped
        let entry = model()
        turn.model = entry?.name
        turns.append(turn)
        draft = ""
        wasStopped = false
        onChange?(.turns)
        guard let assistant, let entry, let syntax else {
            fail(turn.id, .noModel)
            return turn.id
        }
        runningTurn = turn.id
        isRunning = true
        // A question asked while the database is on its way (a window that just came back: it
        // is shown before its database is open and before what was attached is back) waits
        // for it. Without a session nothing binds and nothing runs; while attachments are
        // restored the engine only parses: a statement that cannot work would be proposed.
        let settling = isDatabaseSettling()
        if settling { waitingTurn = turn.id }
        progressText = settling ? "Opening the database…" : "Thinking…"
        onChange?(.progress)
        // The conversation accumulates: every turn that came to something goes along (the runtime compacts the oldest when they no longer fit).
        let history = turns.dropLast().filter { $0.state == .finished || ($0.state == .failed && !$0.steps.isEmpty) }.suffix(historyLimit).map(\.forHistory)
        let brief = SystemBrief.standard.text(fittingTokens: SystemBrief.budget(forContextTokens: entry.contextTokens))
        let id = turn.id
        guard usesToolSession || assistant.prefersToolSession, assistant.supportsToolSession else {
            update(id) { $0.pipeline = true }
            if !settling { progressText = "Reading the tables…" }
            let previous = turns.dropLast().last(where: { $0.state == .finished })?.forFollowUp
            runTask = Task { [weak self, line] in
                // (Whatever becomes of the conversation meanwhile, the line goes on when this ends.)
                defer { line?.leave(id) }
                guard let tools = await self?.toolsOnceTheDatabaseIsThere(for: id, waits: settling, syntax: syntax) else { return }
                guard let question = await self?.prepared(instruction, for: id, with: prepare) else { return }
                let files = prepare == nil ? AskFileFacts.paths(in: question, home: self?.homeInEffect ?? NSHomeDirectory()) : []
                await self?.takeFiles(files, tools: tools)
                // (Stopped while the files it names became views: the model is not asked.)
                if !files.isEmpty, Task.isCancelled { self?.endStopped(id); return }
                if settling { self?.progress("Reading the tables…") }
                await self?.runPipeline(id, question: question, entry: entry, brief: brief, previous: previous, assistant: assistant, tools: tools)
            }
            return id
        }
        runTask = Task { [weak self, line] in
            defer { line?.leave(id) }
            guard var tools = await self?.toolsOnceTheDatabaseIsThere(for: id, waits: settling, syntax: syntax) else { return }
            guard let question = await self?.prepared(instruction, for: id, with: prepare) else { return }
            // (What was prepared may have changed what there is to ask about: a database that was attached.)
            if prepare != nil, let again = self?.makeTools(syntax: syntax) { tools = again }
            if settling { self?.progress("Thinking…") }
            // What there is, in full: the same for every question of the conversation (the stable head of the prompt).
            tools.question = question
            // Files the question names: what the app sees of them goes along with the question (the subjects' are in the context).
            var named = AskFileFacts.paths(in: question, home: self?.homeInEffect ?? NSHomeDirectory()).filter { path in !(self?.subjects.contains { $0.path == path } ?? false) }
            // A follow-up that names no file is about the files named before ("which was the coldest day in there?"): their
            // facts go along again, so that an archive's unpacked folder or a folder's pattern is at hand and the model does
            // not go looking on the disk (evaluation: it searched the home folder for the archive it had just read).
            if named.isEmpty, let self {
                let home = self.homeInEffect
                let before = self.turns.dropLast().reversed().flatMap { AskFileFacts.paths(in: $0.question, home: home) }
                named = before.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }.prefix(3).filter { path in !self.subjects.contains { $0.path == path } }
            }
            // A file the person names gets its view as a dropped one does, before the model reads what there is (not what
            // the app's own words about a drop name).
            await self?.takeFiles(prepare == nil ? named : [], tools: tools)
            // (Stopped while the files it names became views: the model is not asked.)
            if prepare == nil, !named.isEmpty, Task.isCancelled { self?.endStopped(id); return }
            let schema = await tools.schemaDigest(maxCharacters: max(2_000, entry.contextTokens), question: question)
            let context = await tools.contextSummary() + "\nThe person's home folder is \(self?.homeInEffect ?? NSHomeDirectory()) (~ stands for it in a path)." + "\n\n" + schema
            let columns = named.isEmpty ? "" : await tools.columnFacts(for: named)
            let asked = named.isEmpty ? question : question + "\n\n" + AskFileFacts.block(for: named, home: self?.homeInEffect ?? NSHomeDirectory(), views: await tools.viewNames()) + (columns.isEmpty ? "" : "\n" + columns)
            let request = AskRequest(model: entry.id, question: asked, history: Array(history), brief: brief, context: context, maxToolCalls: self?.maxToolCalls ?? 8)
            let started = Date()
            var last: AssistantEvent?
            for await event in assistant.ask(request, tools: tools) {
                guard let self, !Task.isCancelled else { break }
                self.take(event, in: id)
                last = event
                if event.isLast { break }
            }
            guard let self else { return }
            let state: AskTurn.State
            switch last {
            case .finished: state = .finished
            case .failed(let error): self.note(error, in: id); state = .failed
            default: state = .cancelled
            }
            await self.settle(id, state, seconds: Date().timeIntervalSince(started), tools: tools)
        }
        return turn.id
    }

    /// The tools of a question, made when the database has settled, so that they have the
    /// conversation's session and the instance as they are then. `nil` when the question was
    /// cancelled while it waited (`cancel` has marked the turn then).
    private func toolsOnceTheDatabaseIsThere(for id: UUID, waits: Bool, syntax: SQLSyntax) async -> AskTools? {
        if waits {
            guard waitingTurn == id else { return nil }
            await waitForDatabase()
            guard !Task.isCancelled, waitingTurn == id else { return nil }
            waitingTurn = nil
        }
        // Then for the model, when another conversation's turn has it (AskTurnLine.swift).
        if let line {
            let before = progressText
            lineTurn = id
            let mine = await line.enter(id) { [weak self] in
                self?.isWaitingInLine = true
                self?.progress(Self.waitingInLine)
            }
            // (Stopped while it waited: `cancel` has ended the turn and taken it out of the line.)
            guard mine, lineTurn == id else { return nil }
            lineTurn = nil
            if isWaitingInLine {
                isWaitingInLine = false
                if let before { progress(before) }
            }
        }
        // The model is told of the views of dropped files: the ones that are being made are there first, or are not to be.
        await waitForFileViews()
        return makeTools(syntax: syntax)
    }

    private func makeTools(syntax: SQLSyntax) -> AskTools {
        let tools = AskTools(instance: instance, session: session, syntax: syntax, policy: AskPolicy.policy(from: basePolicy), knowledge: knowledge,
                             subjects: subjects, firstResult: nextResult)
        tools.homeDirectory = homeInEffect
        tools.viewFiles = viewFiles
        tools.onViewsMade = { [weak self] in Task { @MainActor in self?.onCatalogMayHaveChanged?() } }
        self.tools = tools
        return tools
    }

    /// What `prepare` says: go on and ask this, or the turn is over already with these words.
    enum Preparation {
        case ask(String)
        case done(answer: String, failed: Bool)
    }

    /// The instruction as it goes to the model; `nil` when the turn ended here.
    /// A turn that was stopped before the model was asked ends here.
    private func endStopped(_ id: UUID) {
        update(id) { $0.state = .cancelled }
        isRunning = false
        progressText = nil
        runTask = nil
        onChange?(.progress)
        onSave?()
    }

    private func prepared(_ instruction: String, for id: UUID, with prepare: (@MainActor (UUID) async -> Preparation)?) async -> String? {
        guard let prepare else { return instruction }
        switch await prepare(id) {
        case .ask(let text):
            guard Task.isCancelled else { return text }
            // Stopped while what was dropped was being looked at: the turn ends here.
            endStopped(id)
            return nil
        case .done(let answer, let failed):
            update(id) { turn in
                turn.state = failed ? .failed : .finished
                if failed { turn.failure = answer; turn.failureKind = "runtime" } else { turn.answer = answer; turn.blocks = [.prose(answer)] }
            }
            isRunning = false
            progressText = nil
            runTask = nil
            onChange?(.progress)
            onSave?()
            return nil
        }
    }

    // MARK: the pipeline: question, statement, result

    private func runPipeline(_ id: UUID, question: String, entry: ModelEntry, brief: String, previous: PreviousStatement?, assistant: Assistant, tools: AskTools) async {
        let started = Date()
        // 1. What the model is told: the schema with sample values, and the documentation when the question asks how.
        let schema = await tools.schemaDigest(maxCharacters: max(2_000, entry.contextTokens * 2), question: question)
        var passages: [DocPassage] = []
        if AskPipeline.wantsDocumentation(question), let knowledge { passages = await knowledge.search(question, limit: 3, excerptCharacters: 500) }
        for passage in passages { headings[passage.id] = passage.heading }
        let request = SQLRequest(model: entry.id, question: question, brief: brief, schema: schema, documentation: passages, previous: previous)
        progress("Writing a query…")
        // 2 and 3. Drafts, bound by DuckDB, repaired from its errors.
        var last: SQLEvent?
        for await event in assistant.sql(for: request, binder: tools) {
            guard !Task.isCancelled else { break }
            take(event, in: id)
            last = event
            if event.isLast { break }
        }
        var state = AskTurn.State.cancelled
        switch last {
        case .final(let sql, _) where !Task.isCancelled: state = await execute(sql, in: id, tools: tools)
        case .answered: state = .finished
        case .unbound: state = .failed
        case .failed(let error): note(error, in: id); state = .failed
        default: break
        }
        update(id) { turn in
            turn.state = state
            turn.seconds = Date().timeIntervalSince(started)
            for index in turn.steps.indices { turn.steps[index].isRunning = false }
            AskDrop.takeSuggestions(&turn)
            self.takeSampleQuestions(&turn)
            if !turn.answer.isEmpty {
                let data = turn.blocks.filter { if case .prose = $0 { return false } else { return true } }
                turn.blocks = AnswerText.pieces(of: turn.answer).compactMap { if case .prose(let text) = $0 { return AskBlock.prose(text) } else { return nil } } + data
                turn.citations = AnswerText.citedDocuments(in: turn.answer).map { AskCitation(id: $0, heading: self.headings[$0] ?? $0) }
            }
        }
        isRunning = false
        progressText = nil
        runTask = nil
        onChange?(.progress)
        onSave?()
    }

    private func take(_ event: SQLEvent, in id: UUID) {
        switch event {
        case .status(let text): progress(text)
        case .candidate(let sql), .repaired(let sql):
            update(id) { turn in
                // (Shown as it will run: a bare SELECT * FROM in its FROM-first form, AskIdiom.swift.)
                let shown = AskSQL.idiomatic(sql, syntax: self.syntax)
                var step = AskStep(id: "draft-\(turn.steps.count + 1)", kind: .query, title: turn.steps.isEmpty ? "Wrote a query" : "Repaired the query", sql: AskSQL.scrubbed(shown))
                if shown != sql { step.written = AskSQL.scrubbed(sql) }
                step.isRepair = !turn.steps.isEmpty
                turn.steps.append(step)
            }
            progress("Checking the query…")
        case .bindError(_, let message), .unbound(_, let message):
            update(id) { turn in
                guard let index = turn.steps.indices.last else { return }
                turn.steps[index].isError = true
                turn.steps[index].outcome = message
                if case .unbound = event {
                    turn.failure = message
                    turn.failureKind = "unbound"
                    // A file that is not there (or may not be read) is said as that, not as a query DuckDB does not accept.
                    if let error = self.tools?.lastBindingError, let plain = AskSQL.plainWords(for: error) {
                        turn.failure = plain.text
                        turn.failureKind = plain.kind
                    }
                }
            }
            if case .bindError = event { progress("Fixing the query…") }
        case .text(let piece):
            update(id) { turn in
                turn.answer += piece
                turn.blocks = AnswerText.pieces(of: turn.answer, streaming: true).compactMap { if case .prose(let text) = $0 { return AskBlock.prose(text) } else { return nil } }
            }
            progress("Answering…")
        case .thinking, .final, .answered, .cancelled, .failed: break
        }
    }

    /// 4. DuckDB runs the statement that bound: a read at once, as a real run whose result
    /// is kept like any run's; anything else is shown with "Run This" and not run.
    private func execute(_ written: String, in id: UUID, tools: AskTools) async -> AskTurn.State {
        // What runs is what the step shows: the model's statement, FROM-first when it was a bare SELECT * FROM.
        let sql = AskSQL.idiomatic(written, syntax: syntax)
        if AskSQL.namesSecret(sql) {
            update(id) { $0.failure = "Statements with credentials are not written here. Add the secret in the Secrets form."; $0.failureKind = "runtime" }
            return .failed
        }
        guard await tools.isRead(sql) else {
            update(id) { turn in
                turn.blocks.append(.proposal(AskProposal(id: "p-\(id.uuidString.prefix(8))", sql: sql, reason: "This statement would change something, so it has not been run.")))
            }
            return .finished
        }
        progress("Running the query…")
        let outcome = await tools.run(sql) { [weak self] report in
            guard let fraction = report.fraction, report.elapsed > 0.5 else { return }
            Task { @MainActor in if self?.isRunning == true { self?.progress("Running the query… \(Int(fraction * 100))%") } }
        }
        switch outcome?.status {
        case .result(let handle):
            let name = "r\(nextResult)"
            nextResult += 1
            var block = AskDataBlock(id: name, sql: AskSQL.scrubbed(sql), style: .table)
            block.rowCount = handle.rowCount
            block.columnNames = handle.columns.map(\.name)
            block.isComplete = handle.isComplete
            block.keptID = persistence?.keep(handle, sql: sql, date: now(), elapsed: outcome?.elapsed ?? 0, clientInfo: ResultClientInfo(tabID: self.id, isPinned: false, isPreview: false, order: 0))
            slots[name] = ResultSlot(handle); slotSQL[name] = sql
            update(id) { turn in
                turn.blocks.append(.data(block))
                if let index = turn.steps.indices.last {
                    turn.steps[index].resultID = name
                    turn.steps[index].outcome = "\(handle.rowCount) \(handle.rowCount == 1 ? "row" : "rows")"
                }
            }
            return .finished
        case .failed(let error) where error.isReadOnlyRefusal:
            // DuckDB found that it would change something after all: shown with Run This, not run.
            update(id) { turn in
                turn.blocks.append(.proposal(AskProposal(id: "p-\(id.uuidString.prefix(8))", sql: sql, reason: "This statement would change something, so it has not been run.")))
            }
            return .finished
        case .failed(let error):
            // It bound and then failed while running (a cast, a file): said with the statement, never papered over.
            update(id) { turn in
                let plain = AskSQL.plainWords(for: error)
                turn.failure = plain?.text ?? error.message
                turn.failureKind = plain?.kind ?? "unbound"
                if let index = turn.steps.indices.last { turn.steps[index].isError = true; turn.steps[index].outcome = error.description }
            }
            return .failed
        case .interrupted: return .cancelled
        case .rowsChanged, .done: return .finished
        case nil:
            update(id) { $0.failure = "The database is not open."; $0.failureKind = "runtime" }
            return .failed
        }
    }

    /// Esc, the Cancel button: generation stops, a statement that runs for the model is interrupted.
    public func cancel() {
        guard isRunning else { return }
        // What waits stays, and is not sent when this turn ends (AskQueue.swift).
        wasStopped = true
        runTask?.cancel()
        if let id = waitingTurn ?? lineTurn {
            // It was still waiting for the database, which may take as long as it likes, or for
            // another conversation's turn to end: the turn ends now.
            waitingTurn = nil
            lineTurn = nil
            isWaitingInLine = false
            update(id) { $0.state = .cancelled }
            isRunning = false
            progressText = nil
            runTask = nil
            onChange?(.progress)
            onSave?()
            return
        }
        tools?.interrupt()
    }

    public func waitUntilIdle() async {
        // (The turn that is running, and the one the queue becomes when it ends by itself.)
        var waited: Set<Task<Void, Never>> = []
        while let task = [runTask, queueTask].compactMap({ $0 }).first(where: { !waited.contains($0) }) {
            waited.insert(task)
            await task.value
        }
        for task in settleTasks { await task.value }
        settleTasks = []
    }

    /// The question of a turn is changed and asked again: the turn and everything after it
    /// go (the later answers were given with the old one in mind), then it is asked anew.
    @discardableResult
    public func reask(_ id: UUID, _ question: String) -> UUID? {
        guard !isRunning, let index = turns.firstIndex(where: { $0.id == id }) else { return nil }
        for turn in turns[index...] { release(turn, staying: turns[..<index]) }
        turns.removeSubrange(index...)
        return begin(question)
    }

    /// "New Conversation": everything goes, the kept rows too. The files that were added stay.
    public func clear() {
        cancel()
        for turn in turns { release(turn) }
        turns = []
        id = UUID()
        onChange?(.turns)
        onSave?()
    }

    /// The conversation's tab is closed: what runs is stopped, the rows it kept go (in the
    /// store too), nothing is written or shown any more. The session is closed once the turn
    /// that was stopped has wound down.
    public func retire() {
        cancel()
        onChange = nil
        onSave = nil
        onTabChange = nil
        liveGrids = nil
        queueTask?.cancel()
        for turn in turns { release(turn) }
        persistence = nil
        keepsResults = false
        Task { [self] in
            await waitUntilIdle()
            detach()
        }
    }

    /// The rows of a turn that goes. A result that a turn which stays shows too (a later answer named it again) is
    /// that turn's still: its rows stay, here and in the store.
    private func release(_ turn: AskTurn, staying: ArraySlice<AskTurn> = []) {
        let shown = staying.flatMap(\.dataBlocks)
        for block in turn.dataBlocks {
            if !shown.contains(where: { $0.id == block.id }) { slots.removeValue(forKey: block.id)?.dispose() }
            if let kept = block.keptID, !shown.contains(where: { $0.keptID == kept }) { persistence?.discard(kept) }
        }
    }

    // MARK: files to ask about

    /// A file or folder was dropped on the window. False when it is nothing DuckDB reads.
    @discardableResult
    public func addSubject(_ url: URL) -> Bool {
        guard AskSubject.isReadable(url) else { return false }
        let subject = AskSubject(path: url.standardizedFileURL.path)
        if !subjects.contains(subject) { subjects.append(subject) }
        onChange?(.subjects)
        onSave?()
        makeFileViews(for: [subject.path])
        return true
    }

    /// The files as views, for the SQL editor and for the model (AskFileViews.swift): made by the app on a session of
    /// their own; the sidebar is told when there are new ones. A turn waits for them before it reads what there is
    /// (`toolsOnceTheDatabaseIsThere`), and nothing is said when one cannot be made: that file is read by its path.
    func makeFileViews(for paths: [String]) {
        guard let instance, !paths.isEmpty else { return }
        let home = homeInEffect, before = fileViewsTask, stop = Flag()
        fileViewsPending += 1
        fileViewsStops.append(stop)
        fileViewsTask = Task { [weak self] in
            defer {
                self?.fileViewsPending -= 1
                self?.fileViewsStops.removeAll { $0 === stop }
            }
            await before?.value
            if self?.isDatabaseSettling() == true { await self?.waitForDatabase() }
            guard !Task.isCancelled else { return }
            let outcome = await AskFileViews.make(for: paths, in: instance, home: home, isCancelled: { stop.isSet })
            if !outcome.made.isEmpty, !Task.isCancelled { self?.onCatalogMayHaveChanged?() }
        }
    }

    /// The files and folders that belong to this conversation: what it is about, what was dropped into it, what
    /// its questions name (as `AskFileFacts.paths` finds them: paths that are there on disk), and what its statements
    /// read and became views (`AskTurn.read`).
    var ownFiles: [String] {
        let home = homeInEffect
        let all = subjects.map(\.path) + turns.flatMap { ($0.dropped ?? []) + AskFileFacts.paths(in: $0.question, home: home) + ($0.read ?? []) }
        return all.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
    }

    /// The same, with the folders its archives were unpacked into: whose views the model is told about.
    private var viewFiles: [String] {
        let own = ownFiles
        return own + own.compactMap { AskFileFacts.facts(of: $0, home: homeInEffect).unpacked }
    }

    /// Files a question names get their views; then the tools know which views are this conversation's.
    private func takeFiles(_ paths: [String], tools: AskTools) async {
        if !paths.isEmpty {
            makeFileViews(for: paths)
            await waitForFileViews()
        }
        // (A file of the conversation that was written again since its view was made: the view has its columns as they are now.)
        if let instance, await AskFileViews.refresh(viewsOf: viewFiles, in: instance) { onCatalogMayHaveChanged?() }
        tools.viewFiles = viewFiles
    }

    /// The views of what was dropped so far are there, or could not be made.
    /// (A turn that is stopped does not wait on: the views go on being made for the editor, the question ends.)
    public func waitForFileViews() async {
        while fileViewsPending > 0, !Task.isCancelled { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    /// The views of dropped files there are in the window's database, by what they read.
    func fileViewNames() async -> [String: String] {
        guard let instance, let snapshot = try? await instance.catalog.snapshot() else { return [:] }
        return AskFileViews.names(in: snapshot)
    }

    /// What the conversation is about from now on (a drop replaces what it was about before).
    func setSubjects(_ new: [AskSubject]) {
        subjects = new
        onChange?(.subjects)
        onSave?()
    }

    func progressForDrop(_ text: String) { progress(text) }

    /// An archive over the limits: the turn offers to unpack it all the same.
    func offerUnpacking(of name: String, in id: UUID) {
        update(id) { $0.suggestions = [AskConversationModel.unpackAnyway(name)] }
    }

    /// The app's own first step of a turn that began with a drop.
    func noteFirstLook(_ text: String, in id: UUID) {
        update(id) { turn in
            var step = AskStep(id: "look-\(turn.steps.count + 1)", kind: .other, title: "Looked at what was dropped")
            step.seen = text
            step.outcome = turn.dropped.map { AskDrop.heading($0) }
            turn.steps.append(step)
        }
    }

    enum Attached {
        case attached(name: String, tables: Int)
        case failed(String)
    }

    /// A database file that was dropped is attached read-only, under a name made from the
    /// file's; one that is attached already (by its path) is not attached again.
    func attachDropped(_ path: String) async -> Attached {
        guard let instance, let session else { return .failed("no database is open in this window.") }
        let before = (try? await instance.catalog.snapshot()) ?? .empty
        func tables(_ database: CatalogDatabase) -> Int { database.schemas.reduce(0) { $0 + $1.tables.count } }
        if let there = before.databases.first(where: { $0.path.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == URL(fileURLWithPath: path).resolvingSymlinksInPath().path }) {
            return .attached(name: there.name, tables: tables(there))
        }
        let name = AskDrop.attachName(for: path, taken: Set(before.databases.map { $0.name.lowercased() }))
        let outcome = await session.run("ATTACH \(AskSQL.literal(path)) AS \(AskSQL.identifier(name)) (READ_ONLY)", onProgress: nil)
        if case .failed(let error) = outcome.status { return .failed(AskSQL.plainWords(for: error)?.text ?? error.message) }
        onCatalogMayHaveChanged?()
        let after = (try? await instance.catalog.snapshot()) ?? .empty
        return .attached(name: name, tables: after.databases.first { $0.name == name }.map(tables) ?? 0)
    }

    public func removeSubject(_ subject: AskSubject) {
        subjects.removeAll { $0 == subject }
        onChange?(.subjects)
        onSave?()
    }

    // MARK: events

    private func update(_ id: UUID, _ change: (inout AskTurn) -> Void) {
        guard let index = turns.firstIndex(where: { $0.id == id }) else { return }
        change(&turns[index])
        onChange?(.turn(id))
    }

    private func progress(_ text: String) {
        guard progressText != text else { return }
        progressText = text
        onChange?(.progress)
    }

    private func fail(_ id: UUID, _ error: AssistantError) {
        note(error, in: id)
        update(id) { $0.state = .failed }
        onSave?()
    }

    private func note(_ error: AssistantError, in id: UUID) {
        update(id) { turn in
            turn.failure = error.message
            switch error {
            case .noModel: turn.failureKind = "noModel"
            case .outOfMemory: turn.failureKind = "outOfMemory"
            case .contextFull: turn.failureKind = "contextFull"
            case .runtime: turn.failureKind = "runtime"
            }
        }
    }

    /// What a tool call is on screen: its line in the trace and the progress line while it runs.
    /// With `syntax`, a statement of the model's is shown as it runs (`AskTools.call` does the same to it): a bare
    /// `SELECT * FROM` FROM-first, and the step keeps what was written beside it.
    static func step(for call: ToolCall, syntax: SQLSyntax? = nil) -> (step: AskStep, progress: String) {
        let name = call.arguments["name"] ?? ""
        var step: AskStep
        let progress: String
        switch call.name {
        case ToolName.listTables: step = AskStep(id: call.id, kind: .tables, title: "Looked at the tables"); progress = "Looking at the tables…"
        case ToolName.describeTable: step = AskStep(id: call.id, kind: .describe, title: "Read the columns of \(name)"); progress = "Looking at \(name)…"
        case ToolName.sampleRows: step = AskStep(id: call.id, kind: .sample, title: "Looked at rows of \(name)"); progress = "Looking at rows of \(name)…"
        case ToolName.profileTable: step = AskStep(id: call.id, kind: .profile, title: "Profiled the columns of \(name)"); progress = "Profiling \(name)…"
        case ToolName.runQuery: step = AskStep(id: call.id, kind: .query, title: "Ran a query", sql: call.arguments["sql"]); progress = "Running a query…"
        case ToolName.plot:
            // A statement with a chart: a query in the log and for everything that follows from one.
            step = AskStep(id: call.id, kind: .query, title: "Drew a chart", sql: call.arguments["sql"]); progress = "Drawing a chart…"
            step.chart = call.arguments["chart"].flatMap { AskCharts.isAuto($0) ? nil : $0 } ?? "auto"
        case ToolName.proposeStatement: step = AskStep(id: call.id, kind: .propose, title: "Proposed a statement", sql: call.arguments["sql"]); progress = "Writing a statement for you…"
        case ToolName.searchDocumentation:
            step = AskStep(id: call.id, kind: .search, title: "Searched the documentation for “\(call.arguments["query"] ?? "")”"); progress = "Searching the documentation…"
        case ToolName.readDocumentation:
            step = AskStep(id: call.id, kind: .read, title: "Looked up: \(call.arguments["id"] ?? "")"); progress = "Reading the documentation…"
            step.docID = call.arguments["id"]
        default: step = AskStep(id: call.id, kind: .other, title: call.name); progress = "Working…"
        }
        if !name.isEmpty { step.subject = name }
        if let sql = step.sql, case let shown = AskSQL.idiomatic(sql, syntax: syntax), shown != sql {
            step.written = AskSQL.scrubbed(sql)
            step.sql = shown
        }
        step.sql = step.sql.map(AskSQL.scrubbed)
        step.isRunning = true
        return (step, progress)
    }

    private func take(_ event: AssistantEvent, in id: UUID) {
        switch event {
        case .status(let text): progress(text)
        case .thinking(let text):
            update(id) { turn in
                if let last = turn.steps.indices.last, turn.steps[last].kind == .thought {
                    turn.steps[last].title += text
                } else {
                    turn.steps.append(AskStep(id: "thought-\(turn.steps.count)", kind: .thought, title: text))
                }
            }
        case .toolCall(let call):
            let made = Self.step(for: call, syntax: syntax)
            update(id) { turn in
                var step = made.step
                // A query after a query that failed is the repair of it.
                if step.kind == .query, let before = turn.steps.last(where: { $0.kind == .query }), before.isError { step.isRepair = true }
                turn.steps.append(step)
            }
            progress(made.progress)
        case .toolResult(let callID, let result):
            let rows = result.resultID.flatMap { tools?.rows($0) }
            if let number = result.resultID?.dropFirst(), let value = Int(number) { nextResult = max(nextResult, value + 1) }
            update(id) { turn in
                guard let index = turn.steps.firstIndex(where: { $0.id == callID }) else { return }
                turn.steps[index].isRunning = false
                turn.steps[index].isError = result.isError
                turn.steps[index].resultID = result.resultID
                turn.steps[index].seen = AskSQL.scrubbed(result.text.count > 2_400 ? String(result.text.prefix(2_400)) + "…" : result.text)
                switch turn.steps[index].kind {
                case .query, .sample, .profile:
                    if let rows {
                        turn.steps[index].outcome = (rows.handle.isComplete && !rows.isCut ? "" : "first ") + "\(rows.handle.rowCount) \(rows.handle.rowCount == 1 ? "row" : "rows")"
                        if turn.steps[index].sql == nil { turn.steps[index].sql = rows.sql }
                    } else {
                        turn.steps[index].outcome = AskSQL.scrubbed(result.text)
                    }
                    // The same statement once more with a column added: the list shows the later one only (AskNear.swift).
                    if let syntax = self.syntax { turn.noteRefinements(by: callID, syntax: syntax) }
                    // A statement that would change something: DuckDB refused it, the person gets it with a Run button.
                    if let sql = self.tools?.takeRefused(callID) {
                        turn.steps[index].outcome = "Would change something: shown with Run This, not run"
                        turn.blocks.append(.proposal(AskProposal(id: Self.proposalID(callID, in: turn.id), sql: AskSQL.scrubbed(sql), reason: "\(AppName.display) wanted to run this, and it would change something. It has not been run.")))
                    }
                case .propose:
                    if result.isError {
                        turn.steps[index].outcome = result.text
                    } else if let sql = turn.steps[index].sql {
                        // (A statement that is waiting already, because DuckDB refused it when the model tried to run it, is not shown twice: it gets the model's reason.)
                        if let waiting = turn.blocks.firstIndex(where: { if case .proposal(let known) = $0 { return known.sql == sql && known.state == .pending } else { return false } }),
                           case .proposal(var known) = turn.blocks[waiting] {
                            if let reason = self.proposalReasons[callID], !reason.isEmpty { known.reason = reason }
                            turn.blocks[waiting] = .proposal(known)
                        } else {
                            turn.blocks.append(.proposal(AskProposal(id: Self.proposalID(callID, in: turn.id), sql: sql, reason: self.proposalReasons[callID] ?? "")))
                        }
                    }
                case .search:
                    // "[id] Title › Section: excerpt" per line: the headings are remembered for the sources.
                    for line in result.text.split(separator: "\n") where line.hasPrefix("[") {
                        guard let close = line.firstIndex(of: "]"), let colon = line[close...].range(of: ": ") else { continue }
                        self.headings[String(line[line.index(after: line.startIndex)..<close])] = line[line.index(close, offsetBy: 2)..<colon.lowerBound].trimmingCharacters(in: .whitespaces)
                    }
                    turn.steps[index].outcome = result.isError ? result.text : nil
                case .read:
                    if result.isError {
                        turn.steps[index].outcome = result.text
                    } else if let docID = turn.steps[index].docID, let heading = result.text.split(separator: "\n").first {
                        self.headings[docID] = String(heading)
                        turn.steps[index].title = "Looked up: \(heading)"
                    }
                default:
                    if result.isError { turn.steps[index].outcome = result.text }
                }
            }
            progress("Thinking…")
        case .text(let piece):
            update(id) { turn in
                turn.answer += piece
                self.layOut(&turn, streaming: true)
            }
            progress("Answering…")
        case .contextTrimmed, .finished, .cancelled, .failed:
            break
        }
        if case .toolCall(let call) = event, call.name == ToolName.proposeStatement { proposalReasons[call.id] = call.arguments["reason"] ?? "" }
    }
    private var proposalReasons: [String: String] = [:]

    /// The answer's text into blocks: prose and results in order, then the proposals (which
    /// keep their state). A result the answer names is the conversation's from here on.
    /// Results of earlier turns that a later answer may show again (set while a turn settles).
    private var reusable: [String: AskDataBlock] = [:]

    private func layOut(_ turn: inout AskTurn, streaming: Bool, isWhole: Bool = true) {
        let proposals = turn.blocks.filter { if case .proposal = $0 { return true } else { return false } }
        let before = Dictionary(turn.dataBlocks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var blocks: [AskBlock] = []
        // While it arrives, a table the model types out of one of this turn's results is that result already, at its
        // place (the answer itself is changed when the turn settles): no table of typed rows first and the result's after.
        let answer = streaming && turn.answer.contains("|") ? AskResults.withTablesForTypedRows(in: turn.answer, known: knownWhileArriving(turn), streaming: true) : turn.answer
        for piece in AnswerText.pieces(of: answer, streaming: streaming, isWhole: isWhole) {
            switch piece {
            case .prose(let text): blocks.append(.prose(text))
            case .result(let id, let style):
                if var known = before[id] {
                    place(&known, as: style)
                    blocks.append(.data(known))
                } else if var earlier = reusable[id], slots[id] != nil {
                    // An earlier turn's result whose rows are still held (the model typed its rows again: AskResults).
                    place(&earlier, as: style)
                    blocks.append(.data(earlier))
                } else if let rows = tools?.take(id) {
                    var block = AskDataBlock(id: id, sql: AskSQL.scrubbed(rows.sql), style: style)
                    block.rowCount = rows.handle.rowCount
                    block.columnNames = rows.handle.columns.map(\.name)
                    block.isComplete = rows.handle.isComplete && !rows.isCut
                    slots[id] = ResultSlot(rows.handle); slotSQL[id] = rows.sql
                    place(&block, as: style)
                    taken[id] = block
                    blocks.append(.data(block))
                } else if var again = taken[id], slots[id] != nil {
                    // Shown before in this answer and not in its last layout (a typed table that was a result's for a while).
                    place(&again, as: style)
                    blocks.append(.data(again))
                }
                // (A marker for a result that does not exist is the model's mistake: nothing is shown for it.)
            }
        }
        turn.blocks = blocks + proposals
        turn.citations = AnswerText.citedDocuments(in: turn.answer).map { AskCitation(id: $0, heading: headings[$0] ?? $0) }
    }

    /// How a result stands in the answer. One that `plot` drew is its chart wherever the answer names it (the model
    /// cites it like any result), and stays a chart when it is named again; its rows are behind the "Chart" switch.
    private func place(_ block: inout AskDataBlock, as style: AnswerMarkup.ResultStyle) {
        if block.chart == nil, let drawn = tools?.chart(block.id) { block.chart = drawn }
        let wasDrawn = tools?.chart(block.id) != nil || block.style == .chart
        block.style = style == .table && wasDrawn ? .chart : style
    }

    /// This turn's results as the model read them, while its answer arrives (made once for a turn's steps).
    private func knownWhileArriving(_ turn: AskTurn) -> [AskResults.Known] {
        if let made = arrivingKnown, made.turn == turn.id, made.steps == turn.steps.count { return made.known }
        let known = turn.steps.compactMap { step -> AskResults.Known? in
            guard step.kind == .query, !step.isError, let result = step.resultID, let seen = step.seen else { return nil }
            return AskResults.Known(id: result, seen: seen, canBeShown: tools?.rows(result) != nil || slots[result] != nil)
        }
        arrivingKnown = (turn.id, turn.steps.count, known)
        return known
    }
    private var arrivingKnown: (turn: UUID, steps: Int, known: [AskResults.Known])?
    /// The results whose rows a layout took from the tools, as their blocks were made.
    private var taken: [String: AskDataBlock] = [:]

    /// The turn is over, one way or another: the last touches that need the database.
    private func settle(_ id: UUID, _ state: AskTurn.State, seconds: Double, tools: AskTools) async {
        // What the model read in this conversation, to recognise rows it typed into its answer instead of citing the result:
        // this turn's results, and earlier turns' whose rows are still held.
        var known: [AskResults.Known] = []
        reusable = [:]
        for other in turns {
            let own = other.id == id
            if !own { for block in other.dataBlocks where slots[block.id] != nil { reusable[block.id] = block } }
            for step in other.steps where step.kind == .query && !step.isError {
                guard let result = step.resultID, let seen = step.seen else { continue }
                let held = own ? tools.rows(result) != nil || slots[result] != nil : reusable[result] != nil
                if let entry = AskResults.Known(id: result, seen: seen, canBeShown: held) { known.append(entry) }
            }
        }
        // (This turn's first: a row that two results share is taken for the newer one.)
        known = known.filter { entry in turns.first { $0.id == id }?.steps.contains { $0.resultID == entry.id } ?? false } + known.filter { entry in !(turns.first { $0.id == id }?.steps.contains { $0.resultID == entry.id } ?? false) }
        defer { reusable = [:] }
        let read = tools.readSources
        update(id) { turn in
            turn.state = state
            turn.seconds = seconds
            if !read.isEmpty { turn.read = (turn.read ?? []) + read.filter { !(turn.read ?? []).contains($0) } }
            for index in turn.steps.indices { turn.steps[index].isRunning = false }
            AskDrop.takeSuggestions(&turn)
            self.takeSampleQuestions(&turn)
            if state == .finished {
                // Rows typed into the answer ("• 1 | 1 | 7922-1") give way to the result's table at that place.
                let tabled = AskResults.withTablesForTypedRows(in: turn.answer, known: known)
                if tabled != turn.answer { turn.answer = tabled }
            }
            // (Stopped or failed half-way: what there is of the answer, without a marker it stopped in.)
            self.layOut(&turn, streaming: false, isWhole: state == .finished)
            // A chart that was asked for and drawn is shown, also when the answer does not name its result.
            if state == .finished, let drawn = turn.steps.last(where: { $0.chart != nil && !$0.isError })?.resultID, tools.chart(drawn) != nil,
               !turn.dataBlocks.contains(where: { $0.id == drawn }) {
                turn.answer += (turn.answer.isEmpty ? "" : "\n\n") + AnswerMarkup.resultMarker(drawn)
                self.layOut(&turn, streaming: false)
            }
            // A model that placed no result still has shown what its answer is about: one result under each item of
            // a list, all of them when it speaks of several, else the last query's rows (AskResults).
            if state == .finished, turn.dataBlocks.isEmpty {
                let candidates = turn.steps.compactMap { step -> AskResults.Candidate? in
                    guard step.kind == .query, !step.isError, let id = step.resultID, let sql = step.sql, let rows = tools.rows(id), rows.handle.rowCount > 0 else { return nil }
                    return AskResults.Candidate(id: id, sql: sql, rows: rows.handle.rowCount)
                }
                let placed = AskResults.placed(in: turn.answer, candidates: candidates, prefersSample: turn.dropped != nil)
                if placed != turn.answer {
                    turn.answer = placed
                    self.layOut(&turn, streaming: false)
                }
            }
        }
        tools.disposeRemaining()
        isRunning = false
        progressText = nil
        runTask = nil
        onChange?(.progress)
        onSave?()
        // Single values are read into the turn; the rows of every result shown are kept.
        guard let turn = turns.first(where: { $0.id == id }) else { return }
        let task = Task { [weak self] in
            for block in turn.dataBlocks {
                guard let self, let slot = self.slots[block.id] else { continue }
                if block.style == .value, let page = try? await slot.base.page(offset: 0, count: 1), page.rowCount > 0 {
                    self.updateBlock(block.id, in: id) { $0.valueText = page.text(row: 0, column: 0) ?? "NULL" }
                }
                // {{result:r3|chart}} of a result that was not plotted: the chart is chosen from its rows; without one it is its table.
                if block.style == .chart, block.chart == nil {
                    let chosen = (try? await AskCharts.table(of: slot.base)).flatMap { AskCharts.choose(for: $0, sql: block.sql, question: turn.question) }
                    self.updateBlock(block.id, in: id) { block in
                        if let chosen { block.chart = AskChart(spec: chosen.json, isShown: true) } else { block.style = .table }
                    }
                }
                await self.keepRows(of: block.id, in: id, tools: tools)
            }
            self?.onSave?()
        }
        settleTasks.append(task)
    }

    private func updateBlock(_ blockID: String, in id: UUID, _ change: (inout AskDataBlock) -> Void) {
        update(id) { turn in
            for index in turn.blocks.indices {
                if case .data(var block) = turn.blocks[index], block.id == blockID {
                    change(&block)
                    turn.blocks[index] = .data(block)
                }
            }
        }
    }

    /// The rows an answer shows go into the result store, so that they are there after a
    /// relaunch. The store only takes the results of statements that were RUN, and what the
    /// model's tool did was a preview; so the statement the preview has just let through and
    /// run (a single query without effects, by the gate's rules) is run once more by the app,
    /// with the preview's row cap and time budget. The model has no part in this step.
    private func keepRows(of blockID: String, in id: UUID, tools: AskTools) async {
        guard keepsResults, let persistence, let slot = slots[blockID], let sql = slotSQL[blockID] else { return }
        // What the model's tool ran was a real (read-only) run: its rows are kept as they are.
        // (Rows of a preview, which a stand-in's tools may still give, are run once more.)
        let info = ResultClientInfo(tabID: self.id, isPinned: false, isPreview: false, order: 0)
        if let name = persistence.keep(slot.base, sql: sql, date: now(), elapsed: 0, clientInfo: info) {
            updateBlock(blockID, in: id) { $0.keptID = name }
            return
        }
        guard let kept = await tools.runForKeeping(sql, complete: slot.base.isComplete) else { return }
        // (The turn may have been removed meanwhile.)
        guard slots[blockID] === slot, turns.contains(where: { $0.id == id }) else { kept.handle.dispose(); return }
        guard let name = persistence.keep(kept.handle, sql: sql, date: now(), elapsed: kept.elapsed, clientInfo: info) else { kept.handle.dispose(); return }
        slot.dispose()
        slots[blockID] = ResultSlot(kept.handle); slotSQL[blockID] = sql
        updateBlock(blockID, in: id) { $0.keptID = name; $0.rowCount = kept.handle.rowCount }
    }

    // MARK: results

    /// The rows of a result in an answer; `nil` when they are not here (not kept, or the
    /// database is closed): the block then offers "Run again".
    public func slot(for blockID: String) -> ResultSlot? { slots[blockID] }

    /// "Run again" on a result whose rows are gone: the same statement, through the same gate.
    public func rerun(_ blockID: String) async {
        guard let turn = turns.first(where: { $0.dataBlocks.contains { $0.id == blockID } }), let block = turn.dataBlocks.first(where: { $0.id == blockID }),
              slots[blockID] == nil, let syntax, session != nil else { return }
        let tools = AskTools(instance: instance, session: session, syntax: syntax, policy: AskPolicy.policy(from: basePolicy), knowledge: nil, firstResult: 1_000_000)
        let result = await tools.query(block.sql)
        guard let resultID = result.resultID, let rows = tools.take(resultID) else { return }
        slots[blockID] = ResultSlot(rows.handle); slotSQL[blockID] = block.sql
        updateBlock(blockID, in: turn.id) { $0.rowCount = rows.handle.rowCount; $0.isComplete = rows.handle.isComplete; $0.keptID = nil }
        await keepRows(of: blockID, in: turn.id, tools: tools)
        onSave?()
    }

    // MARK: proposals

    /// A proposal's name in the conversation: the call that made it, in its turn. (The calls of every turn are
    /// numbered from one: by the call alone the button under a later turn ran the statement of an earlier one.)
    static func proposalID(_ callID: String, in turn: UUID) -> String { "\(turn.uuidString.prefix(8))-\(callID)" }

    private func updateProposal(_ proposalID: String, _ change: (inout AskProposal) -> Void) {
        for turn in turns {
            guard turn.proposals.contains(where: { $0.id == proposalID }) else { continue }
            update(turn.id) { turn in
                for index in turn.blocks.indices {
                    if case .proposal(var proposal) = turn.blocks[index], proposal.id == proposalID {
                        change(&proposal)
                        turn.blocks[index] = .proposal(proposal)
                    }
                }
            }
        }
    }

    /// "Run this": the person runs a statement the model proposed. Their click, their statement.
    public func runProposal(_ proposalID: String) async {
        guard let proposal = turns.flatMap(\.proposals).first(where: { $0.id == proposalID }), proposal.state == .pending || proposal.state == .failed else { return }
        guard let session else {
            updateProposal(proposalID) { $0.state = .failed; $0.message = "The database is not open." }
            return
        }
        updateProposal(proposalID) { $0.state = .running; $0.message = nil }
        let outcome = await session.run(proposal.sql, onProgress: nil)
        updateProposal(proposalID) { proposal in
            switch outcome.status {
            case .rowsChanged(let count): proposal.state = .done; proposal.message = "\(count) \(count == 1 ? "row" : "rows") changed"
            case .done: proposal.state = .done; proposal.message = "Done"
            case .result(let handle): proposal.state = .done; proposal.message = "Returned \(handle.rowCount) \(handle.rowCount == 1 ? "row" : "rows")"; handle.dispose()
            case .failed(let error): proposal.state = .failed; proposal.message = error.message
            case .interrupted: proposal.state = .pending; proposal.message = "Cancelled"
            }
        }
        if outcome.catalogMayHaveChanged { onCatalogMayHaveChanged?() }
        onSave?()
    }

    public func dismissProposal(_ proposalID: String) {
        updateProposal(proposalID) { $0.state = .dismissed }
        onSave?()
    }

    public func setTraceExpanded(_ expanded: Bool, for id: UUID) {
        update(id) { $0.isTraceExpanded = expanded; $0.logShown = expanded }
        onSave?()
    }

    /// The rows under a step of a turn's query log were opened or shut: kept with the turn.
    public func setRowsOpen(_ open: Bool, ofStep step: String, in id: UUID) {
        changeViewState(of: id) { state in
            var rows = state.openRows ?? []
            rows.removeAll { $0 == step }
            if open { rows.append(step) }
            state.openRows = rows.isEmpty ? nil : rows
        }
        onSave?()
    }

    /// The statement of a result in an answer was opened or folded by the person: kept with the turn.
    public func setStatementShown(_ shown: Bool, of place: String, in id: UUID) {
        changeViewState(of: id) { state in
            var statements = state.statements ?? [:]
            statements[place] = shown
            state.statements = statements
        }
        onSave?()
    }

    /// How the grids of a turn were left, said when its views are let go: kept with the turn for the views that are
    /// made when it comes back. (Nothing is shown anew for it, and it is written with the next thing that is.)
    public func keepGrids(_ grids: [String: AskGridState], of id: UUID) {
        changeViewState(of: id) { $0.grids = grids.isEmpty ? nil : grids }
    }

    /// Without a word to the views: what changes here is what the views already show.
    private func changeViewState(of id: UUID, _ change: (inout AskTurnViewState) -> Void) {
        guard let index = turns.firstIndex(where: { $0.id == id }) else { return }
        var state = turns[index].viewState ?? AskTurnViewState()
        change(&state)
        turns[index].viewState = state.isEmpty ? nil : state
    }

    /// "N attempts failed" in a turn's query log was opened or closed: kept with the turn.
    public func setAttemptsShown(_ shown: Bool, for id: UUID) {
        update(id) { $0.attemptsShown = shown ? true : nil }
        onSave?()
    }

    /// The "Chart" switch of a result: what it shows is kept with the result's block.
    public func setChart(_ chart: AskChart?, for blockID: String) {
        for turn in turns where turn.dataBlocks.contains(where: { $0.id == blockID }) {
            update(turn.id) { turn in
                for index in turn.blocks.indices {
                    if case .data(var block) = turn.blocks[index], block.id == blockID {
                        block.chart = chart
                        turn.blocks[index] = .data(block)
                    }
                }
            }
        }
        onSave?()
    }

    // MARK: kept across launches

    /// How the grids of the turns whose views are live are now, by turn: only the views know, and they say it when
    /// their turn is let go. A conversation that is written, closed or switched away from while they are live asks here.
    public var liveGrids: (() -> [UUID: [String: AskGridState]])?

    public var persisted: PersistedConversation {
        if let liveGrids { for (id, grids) in liveGrids() { keepGrids(grids, of: id) } }
        var state = PersistedConversation(id: id, turns: turns)
        state.subjects = subjects.isEmpty ? nil : subjects
        state.draft = draft.isEmpty ? nil : AskSQL.scrubbed(draft)
        state.queued = queue.isEmpty ? nil : queue
        state.nextResult = nextResult
        state.title = customTitle
        state.unseen = hasUnseenAnswer ? true : nil
        return state
    }

    /// The conversation of the last session. A turn that was running when the app ended is
    /// marked so; its rows were never kept.
    public func restore(_ state: PersistedConversation) {
        id = state.id
        var proposals: Set<String> = []
        turns = state.turns.map { turn in
            var turn = turn
            if turn.state == .running {
                turn.state = .interrupted
                for index in turn.steps.indices { turn.steps[index].isRunning = false }
            }
            for index in turn.blocks.indices {
                guard case .proposal(var proposal) = turn.blocks[index] else { continue }
                if proposal.state == .running { proposal.state = .pending }
                // (Kept before proposals were named by their turn: two turns could hold one of the same name.)
                if !proposals.insert(proposal.id).inserted { proposal.id = Self.proposalID(proposal.id, in: turn.id); proposals.insert(proposal.id) }
                turn.blocks[index] = .proposal(proposal)
            }
            return turn
        }
        subjects = state.subjects ?? []
        draft = state.draft ?? ""
        // What waited at quit is back as it was, unsent: only the person sends it.
        queue = state.queued ?? []
        queueIsHeld = !queue.isEmpty
        nextResult = max(state.nextResult ?? 1, (turns.flatMap(\.dataBlocks).compactMap { Int($0.id.dropFirst()) }.max() ?? 0) + 1)
        customTitle = state.title
        hasUnseenAnswer = state.unseen ?? false
        onChange?(.turns)
    }

    /// At window open: the rows the store has kept for this conversation are back in its
    /// answers. Returns the ids of the records it took (the window removes what nobody claims).
    @discardableResult
    public func restoreResults(_ records: [PersistedResultRecord]) -> Set<String> {
        var taken: Set<String> = []
        let wanted = Dictionary(turns.flatMap(\.dataBlocks).compactMap { block in block.keptID.map { ($0, block) } }, uniquingKeysWith: { first, _ in first })
        for record in records {
            guard let block = wanted[record.id], let handle = record.handle else { continue }
            taken.insert(record.id)
            if slots[block.id] == nil { slots[block.id] = ResultSlot(handle); slotSQL[block.id] = block.sql }
        }
        if !taken.isEmpty { onChange?(.turns) }
        return taken
    }
}
