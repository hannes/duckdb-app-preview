// One query tab: its text, its own session, and its results. A tab keeps two results apart,
// the live preview's and the last explicit run's (one per statement of the run), and the pane
// shows whichever is newer and says which. Everything the result pane displays is computed
// here as a `ResultPaneState`, so the rules can be tested without a window.
import DuckDBEngine
import Foundation

/// A result with the order the grid shows it in. Sorting is the engine's, over all rows; the
/// slot keeps the handle of the sorted view and what was asked.
@MainActor
public final class ResultSlot {
    /// The result as the statement returned it.
    public let base: ResultHandle
    public private(set) var sort = SortState()
    private var sorted: ResultHandle?
    /// Why the last click on a header changed nothing ("Sorting is not available yet.").
    public private(set) var sortNotice: String?
    public private(set) var isSorting = false
    private var generation = 0
    private var work: Task<Void, Never>?
    /// The order was asked to change, or the rows for it have arrived: the pane is drawn
    /// again and what was asked is kept (with the result, or with the tab).
    public var onViewChange: (() -> Void)?

    public init(_ base: ResultHandle) {
        self.base = base
    }

    /// What the grid pages from: the sorted copy if there is one.
    public var current: ResultHandle { sorted ?? base }

    /// The order as it is kept across a relaunch; `nil` for the result's own. While the
    /// engine sorts, it is the order that was asked for.
    public var persistedView: PersistedResultView? {
        (isSorting ? wanted : sort).key.map { PersistedResultView(sort: $0, columns: base.columns) }
    }
    private var wanted = SortState()

    /// A click on the header of `column`. Returns when the new order is there (or refused).
    public func toggleSort(column: Int) async {
        var next = sort
        next.toggle(column: column)
        await apply(next)
    }

    /// After a relaunch (or for the next preview of a statement that is being typed): the
    /// order the result was looked at in. An order made for other columns is not applied.
    public func restore(_ view: PersistedResultView?) async {
        guard let view, let key = view.sort, view.fits(base.columns) else { return }
        await apply(SortState(key: key))
    }

    private func apply(_ wanted: SortState) async {
        // What was asked before is given up: its answer would be thrown away.
        work?.cancel()
        generation += 1
        let generation = generation
        isSorting = !wanted.keys.isEmpty
        self.wanted = wanted
        let base = base
        let task = Task { [weak self] in
            do {
                let ordered: ResultHandle? = wanted.keys.isEmpty ? nil : try await base.sorted(by: wanted.keys)
                guard let self, generation == self.generation else { ordered?.dispose(); return }
                self.sorted?.dispose()
                self.sorted = ordered
                self.sort = wanted
                self.sortNotice = nil
            } catch {
                guard let self, generation == self.generation else { return }
                if error is CancellationError {
                    // (Given up for a newer wish, which has its own generation; or the slot is gone.)
                } else if case EngineError.unavailable = error {
                    self.sortNotice = "Sorting is not available yet."
                } else {
                    self.sortNotice = "Could not sort: " + ((error as? EngineError)?.description ?? error.localizedDescription)
                }
            }
            guard let self, generation == self.generation else { return }
            self.isSorting = false
            self.onViewChange?()
        }
        work = task
        await task.value
    }

    /// For tests and for closing: returns when nothing is being sorted any more.
    public func waitForView() async {
        while let task = work, isSorting { await task.value }
    }

    public func dispose() {
        generation += 1
        work?.cancel()
        isSorting = false
        sorted?.dispose()
        sorted = nil
        base.dispose()
    }
}

/// How a result was looked at: its order. Kept with a kept result (in the window's own text in
/// the result store, `ResultClientInfo`) and, for the live preview, with the tab, so that it
/// is back after a relaunch.
public struct PersistedResultView: Codable, Equatable, Sendable {
    public var sortColumn: Int?
    public var sortAscending: Bool?
    /// Name and type of every column the view was made for. An order is only put back on a
    /// result with exactly these columns: it goes by a column's index.
    public var columns: [String]

    public init(sort: SortKey?, columns: [ResultColumn]) {
        sortColumn = sort?.column
        sortAscending = sort?.ascending
        self.columns = PersistedResultView.signature(columns)
    }

    public var sort: SortKey? { sortColumn.map { SortKey(column: $0, ascending: sortAscending ?? true) } }

    public static func signature(_ columns: [ResultColumn]) -> [String] { columns.map { $0.name + "\t" + $0.typeName } }
    public func fits(_ columns: [ResultColumn]) -> Bool { self.columns == PersistedResultView.signature(columns) }

    // Missing keys have defaults and unknown ones are ignored: a later version can add to this,
    // and what one build wrote beside the order (a filter of the rows, for a short while) is passed over.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        sortColumn = try values.decodeIfPresent(Int.self, forKey: .sortColumn)
        sortAscending = try values.decodeIfPresent(Bool.self, forKey: .sortAscending)
        columns = try values.decodeIfPresent([String].self, forKey: .columns) ?? []
    }
}

/// One statement of an explicit run and how it ended.
@MainActor
public struct StatementRun {
    public enum Outcome {
        case running
        case result(ResultSlot)
        /// "42 rows inserted", "Table created".
        case message(String)
        case failed(SQLError)
        case interrupted
    }
    public let statement: StatementSpan
    public var outcome: Outcome
    public var kind: StatementKind = .invalid
    public var elapsed: TimeInterval = 0
    /// How the statement was executed, when the engine says.
    public var trace: ExecutionTrace?
}

/// What the live preview last said about the statement under the cursor, besides its rows.
public enum PreviewNote: Sendable {
    case none
    /// A newer text is being previewed: the last result stays, dimmed.
    case waiting
    case paused
    case notPreviewable(PreviewRefusal)
    case error(SQLError, statement: StatementSpan)
}

/// Everything the result pane shows for a tab at one moment.
@MainActor
public struct ResultPaneState {
    public enum Source: Equatable, Sendable { case preview, run }
    public enum Body {
        /// Nothing has been run or previewed yet.
        case empty
        case grid(ResultSlot)
        /// A statement without rows: what it did.
        case message(String)
        case error(ErrorPresentation)
        /// The first statement of a run is still going and there is nothing older to show.
        case running
    }
    public enum BannerStyle: Equatable, Sendable { case hint, error }

    public var body: Body
    public var source: Source?
    /// The grid is the last good result, not the one of the text as it is now.
    public var isDimmed = false
    /// One line over the grid: "Preview paused: press ⌘↩ to run", a preview's error.
    public var banner: String?
    public var bannerStyle = BannerStyle.hint
    /// The line under the grid.
    public var status = ""
    /// For a run of several statements: which one is shown (from 0) and how many there are.
    public var statementIndex = 0
    public var statementCount = 0
    public var isRunning = false
    /// A preview is being computed (a small activity indicator, never the progress bar).
    public var isPreviewing = false
    /// How what is shown was made: the trace of the run or of the preview on screen, or the
    /// plan of the statement under the cursor when that is not previewed.
    public var trace: ExecutionTrace?
    /// Why there is no trace or plan, when there is a reason beyond "nothing was run yet".
    public var traceNote: String?
    /// An older entry of the tab's history is shown, not the live result.
    public var isHistorical = false
    /// The preview would read from this remote place and remote previews ask first: the line
    /// over the grid offers Allow and Not Now.
    public var remoteConsent: String?

    /// What the pane shows, in a word or two (V4: the pane says itself whether its rows are
    /// a live preview, the result of a run, a kept result or an error).
    public var paneTitle: String {
        let kept = isHistorical ? "Kept " : ""
        switch body {
        case .empty: return ""
        case .running: return "Running…"
        case .grid: return isHistorical ? "Kept result" : source == .preview ? (isDimmed ? "Last live preview" : "Live preview") : "Result of the run"
        case .message: return kept.isEmpty ? "Result of the run" : "Kept result"
        // (Without a source it is not a statement's error: the database could not be opened.)
        case .error: return kept.isEmpty ? (source == .preview ? "Error of the preview" : source == .run ? "Error of the run" : "") : "Kept error"
        }
    }

    public init(body: Body) {
        self.body = body
    }
}

/// What unqualified names resolve to in a session: its current database and schema (they
/// change with USE and SET schema).
public struct CurrentNamespace: Equatable, Sendable {
    public var database: String
    public var schema: String
    public init(database: String, schema: String) {
        self.database = database
        self.schema = schema
    }
}

@MainActor
public final class QueryTabModel {
    public enum Change: Sendable {
        case title, text, results, progress, running, namespace
        /// How a result is looked at changed (its order): nothing new to show
        /// beyond `.results`, which is told as well, but something to keep.
        case view
        /// The tab got its results area, or lost it (`resultsArea`).
        case area
    }

    public let id: UUID
    public private(set) var number: Int
    /// The name the person gave the tab.
    public var customTitle: String? { didSet { if customTitle != oldValue { onChange?(.title) } } }
    public var title: String { customTitle ?? "Query \(number)" }
    /// The tab's session is inside a transaction the person opened.
    public var isInTransaction: Bool { session?.isInTransaction ?? false }
    public var text: String { didSet { if text != oldValue { editedSinceRun = true; consentDeclined = false; onChange?(.text) } } }
    /// The text was changed after the last explicit run started. Until it is, a preview does not
    /// take the place of the run's result: it would show the first rows of the same statement.
    private var editedSinceRun = true
    /// The selection in the editor, UTF-16.
    public var selection: Range<Int>

    public private(set) var session: Session?
    /// The session's current database and schema, read after every run (`nil` until known).
    public private(set) var current: CurrentNamespace?
    /// How they are read: the session says (`Session.currentDatabase`, `currentSchema`, as of
    /// its last run; nothing is asked of the database). Tests put their own here.
    public var resolveCurrent: (Session) async -> CurrentNamespace? = QueryTabModel.askCurrent
    /// What the tab's session had set up when it was last asked (`Session.captureState()`
    /// without the instance's part): written with the tab's text, put back into a new session
    /// (SessionRestore.swift).
    public internal(set) var savedState: SessionState?
    /// `Session.stateRevision` as of `savedState`; `nil` for a session that was not asked yet.
    var capturedRevision: Int?
    /// The database and schema the last session used, until this one says its own.
    public var pendingNamespace: CurrentNamespace? {
        guard current == nil, let database = savedState?.currentDatabase else { return nil }
        return CurrentNamespace(database: database, schema: savedState?.currentSchema ?? "main")
    }
    // What the editor and the pane showed, kept with the text (the views read and write them).
    public var scrollPosition: EditorScrollPosition?
    public var savedPreviewTarget: PersistedPreviewTarget?
    public var savedShownResult: String?
    /// The tab came back with a result on screen, and its kept results have not been read
    /// from the store yet: until they are, what is kept of it is what was kept.
    var awaitsKeptResults = false
    public var savedPaneMode: String?
    /// The order the live preview was looked at in: the next preview with the same columns
    /// has it again (the statement is being typed, the order stays), and so has the first
    /// preview after a relaunch.
    public private(set) var previewView: PersistedResultView?
    /// Whether the tab has a results area under its editor: not until something has produced
    /// a result or a message, then for good, until everything was cleared away.
    public private(set) var resultsArea = ResultsAreaVisibility()
    private var currentTask: Task<Void, Never>?
    /// Called on the main actor after every change; the argument says what kind.
    public var onChange: ((Change) -> Void)?
    /// A statement of this tab may have changed the catalog: take a new snapshot.
    public var onCatalogChange: (() -> Void)?
    /// A statement of an explicit run has ended (true: it succeeded). The editor is told, for
    /// its marks of what has run.
    public var onStatementFinished: ((StatementSpan, Bool) -> Void)?

    // The live preview.
    public private(set) var previewSlot: ResultSlot?
    public private(set) var previewElapsed: TimeInterval = 0
    public private(set) var previewNote = PreviewNote.none
    /// The part of the statement the editor previews (a CTE, a subquery), when it is not the
    /// whole statement: the status line names it.
    public var previewTarget: PreviewTargetInfo? { didSet { if previewTarget != oldValue { onChange?(.results) } } }
    /// The editor's own line about the preview (`QueryEditing.previewNote`): "Fetching preview
    /// from example.org…", why a statement is not previewed, that a chosen part fell back to
    /// the whole query. It stands there only: the status line under the rows does not say it
    /// a second time.
    public var editorNote: String? { didSet { if editorNote != oldValue { onChange?(.results) } } }
    /// Whether the line over the grid repeats why a statement is not previewed. The editor
    /// says so itself, along its own lower edge; a window without that line switches this on.
    public var showsPreviewNotes = false
    /// The rules previews run by (the window keeps it equal to the editor's): plans of
    /// statements that are not previewed are asked for under the same rules.
    public var previewPolicy = PreviewPolicy.standard
    /// The plan of the statement under the cursor when it is not previewed (`Session.explain`).
    public private(set) var estimate: (sql: String, plan: OperatorProfile)?
    private var estimateTask: Task<Void, Never>?
    private var estimateGeneration = 0
    /// "Not Now" was answered to the question about a remote preview; asked again after the next edit.
    public var consentDeclined = false { didSet { if consentDeclined != oldValue { onChange?(.results) } } }

    // The last explicit run.
    public private(set) var runs: [StatementRun] = []
    /// How many statements the run was asked to execute (some may not have been reached).
    public private(set) var runTotal = 0
    public private(set) var selectedRun = 0
    public private(set) var isRunning = false
    public private(set) var progress: RunProgressState?
    public private(set) var pipelines: [PipelineProgress]?

    /// Which of the two results is the newer one.
    public private(set) var shown: ResultPaneState.Source?
    /// The results of earlier runs (and previews that were kept), newest first. The history
    /// owns the handles of run results; `runs` only refers to them.
    public let history = ResultHistory()

    private var tracker: RunProgressTracker?
    private var runTask: Task<Void, Never>?
    private var ticker: Task<Void, Never>?
    private var cancelRequested = false
    private var cancelledInTransaction = false
    private var runGeneration = 0
    /// Seconds between two looks at the clock and the pipelines while a statement runs.
    public var tickInterval: TimeInterval = 0.1
    private let clock: @Sendable () -> TimeInterval

    public init(id: UUID = UUID(), number: Int, customTitle: String? = nil, text: String = "", selection: Range<Int> = 0..<0,
                clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.id = id
        self.number = number
        self.customTitle = customTitle
        self.text = text
        self.selection = selection
        self.clock = clock
        history.onChange = { [weak self] in self?.onChange?(.results) }
        history.isShown = { [weak self] slot in self?.shows(slot) ?? false }
        history.prepare = { [weak self] slot in self?.watch(slot) }
    }

    /// A slot of this tab: when its order changes, the pane follows and the change
    /// is kept, with the result when it is a kept one and with the tab when it is the preview.
    private func watch(_ slot: ResultSlot) {
        slot.onViewChange = { [weak self, weak slot] in
            guard let self, let slot else { return }
            if slot === self.previewSlot, !slot.isSorting { self.previewView = slot.persistedView }
            self.history.viewChanged(of: slot)
            self.onChange?(.results)
            self.onChange?(.view)
        }
    }

    /// The live preview, or a statement of the run on screen.
    private func shows(_ slot: ResultSlot) -> Bool {
        if previewSlot === slot { return true }
        return runs.contains { if case .result(let shown) = $0.outcome { return shown === slot } else { return false } }
    }

    /// The cards an earlier session wrote, until the window has opened its database (`restoreSavedCards`).
    private var savedCards: [PersistedCard]?
    private var awaitsCards = false

    /// The window has its database: the cards of an earlier session come back when it keeps results, with the
    /// kept results that follow from the store; when it does not, they are let go as those are.
    public func restoreSavedCards(kept: Bool) {
        guard awaitsCards else { return }
        awaitsCards = false
        if kept { history.restore(cards: savedCards ?? []) }
        savedCards = nil
    }

    public convenience init(_ persisted: PersistedTab) {
        let length = (persisted.text as NSString).length
        let start = min(max(0, persisted.selectionLocation), length)
        self.init(id: persisted.id, number: persisted.number, customTitle: persisted.title, text: persisted.text,
                  selection: start..<min(length, start + max(0, persisted.selectionLength)))
        savedState = persisted.sessionState
        // (A file of an earlier version has the database and schema in use and nothing else.)
        if savedState == nil, let database = persisted.database, let schema = persisted.schema { savedState = SessionState(currentDatabase: database, currentSchema: schema) }
        // (Versions before kept the first character on screen: the line it is in.)
        scrollPosition = persisted.scroll ?? persisted.scrollLocation.map { EditorScrollPosition(line: LineIndex(persisted.text).line(at: $0)) }
        savedPreviewTarget = persisted.previewTarget
        savedCards = persisted.cards
        awaitsCards = persisted.cards != nil
        savedShownResult = persisted.shownResult
        awaitsKeptResults = persisted.shownResult != nil
        savedPaneMode = persisted.paneMode
        // (An order only: a view without one, as a build with filters may have left it, is none.)
        previewView = persisted.previewView.flatMap { $0.sort == nil ? nil : $0 }
        resultsArea = ResultsAreaVisibility(restoring: persisted.hasResultsArea, hadResultOnScreen: persisted.shownResult != nil)
    }

    public var persisted: PersistedTab {
        var saved = PersistedTab(id: id, title: customTitle, number: number, text: text, selectionLocation: selection.lowerBound, selectionLength: selection.count)
        saved.sessionState = savedState
        saved.scroll = scrollPosition == .top ? nil : scrollPosition
        saved.previewTarget = savedPreviewTarget
        // The kept result that is looked at (it has a place in the store), else whatever is newest.
        // (A tab that came back has its session before its kept results are read from the store: written in
        // between, by a quit at once after the launch, it still names the result that was on screen.)
        saved.shownResult = session == nil || awaitsKeptResults ? savedShownResult : shownPersistedID
        saved.paneMode = savedPaneMode
        saved.previewView = previewView
        saved.hasResultsArea = resultsArea.isShown
        // The cards of runs without rows are kept where results are kept (not with the setting off, or an engine
        // without a store); until the window knows which, what was read stays as it was.
        let cards = awaitsCards ? savedCards ?? [] : (history.persistence == nil ? [] : history.cards)
        saved.cards = cards.isEmpty ? nil : cards
        return saved
    }

    /// The kept result the pane shows, by its name in the result store: one that is looked
    /// at in the stack, or the result of the last run.
    private var shownPersistedID: String? {
        if let viewed = history.viewed { return viewed.persistedID }
        guard shown == .run, runs.indices.contains(selectedRun), case .result(let slot) = runs[selectedRun].outcome else { return nil }
        return history.entries.first { entry in
            if case .rows(let kept) = entry.content { return kept === slot }
            return false
        }?.persistedID
    }

    /// After a relaunch: the kept result that was on screen is on screen again, dated.
    func showSavedResult() {
        guard let id = savedShownResult, history.viewed == nil, let entry = history.entries.first(where: { $0.persistedID == id }) else { return }
        history.view(entry)
    }

    // MARK: the session

    /// Gives the tab its session (when the window's database is open) or takes it away (when
    /// the database is handed to the terminal): results go with the session, text stays.
    public func attach(_ session: Session?) {
        guard session !== self.session else { return }
        dropResults()
        self.session?.close()
        self.session = session
        if session == nil, current != nil { current = nil; onChange?(.namespace) }
        onChange?(.results)
        refreshCurrent()
    }

    /// Reads the session's current database and schema again, when no run is going.
    public func refreshCurrent() {
        guard let session, !isRunning else { return }
        let resolve = resolveCurrent
        currentTask = Task { [weak self] in
            let found = await resolve(session)
            guard let self, self.session === session, let found, found != self.current else { return }
            self.current = found
            self.onChange?(.namespace)
        }
    }

    public func waitForCurrent() async {
        await currentTask?.value
    }

    /// What the session says of itself. An engine that does not say (an empty name) gives no answer.
    public static func askCurrent(_ session: Session) async -> CurrentNamespace? {
        let database = session.currentDatabase, schema = session.currentSchema
        guard !database.isEmpty, !schema.isEmpty else { return nil }
        return CurrentNamespace(database: database, schema: schema)
    }

    /// The tab is being closed.
    public func close() {
        attach(nil)
        history.releaseAll(keepSQL: false)
        history.onChange = nil
        onChange = nil
        onCatalogChange = nil
    }

    private func dropResults() {
        runGeneration += 1
        cancelRequested = true
        session?.interrupt()
        runTask?.cancel(); runTask = nil
        ticker?.cancel(); ticker = nil
        if let previewSlot, !history.owns(previewSlot) { history.letGo(previewSlot) }
        previewSlot = nil
        disposeRuns()
        // The rows go with the session; what was asked stays in the list, to be run again.
        history.releaseAll(keepSQL: true)
        previewNote = .none
        forgetEstimate()
        shown = nil
        if isRunning { isRunning = false; onChange?(.running) }
        progress = nil
        pipelines = nil
        tracker = nil
    }

    /// Forgets the last run. Its results stay with the history, which owns them; rows the
    /// history has let go of meanwhile (Clear Results, the count limit) while they were on
    /// screen go now.
    private func disposeRuns() {
        let old = runs
        runs = []
        for run in old {
            if case .result(let slot) = run.outcome, !history.owns(slot), slot !== previewSlot { history.letGo(slot) }
        }
        runTotal = 0
        selectedRun = 0
    }

    // MARK: opened to show something

    /// How a tab that was opened to show something (the sidebar's Preview Data, Summarize)
    /// gets it on screen.
    public enum Showing: Sendable, Equatable {
        /// By its live preview, which is capped and reads only; should the preview not come
        /// (it is refused, paused, or there is no editor to ask for it), by running the statement.
        case preview(orRunAfter: TimeInterval)
        /// By running the statement at once: what was asked for is its whole answer (SUMMARIZE
        /// reads the whole table, which a preview's time budget would cut short).
        case run
    }

    /// Shows what the tab was opened for. The run is an explicit one: it has progress and
    /// Cancel, leaves its result in the stack and counts as executed for the editor's marks.
    public func show(_ statements: [StatementSpan], _ showing: Showing) {
        guard !statements.isEmpty else { return }
        switch showing {
        case .run:
            run(statements)
        case .preview(let grace):
            let asked = text
            showingTask = Task { [weak self] in
                let deadline = Date().addingTimeInterval(grace)
                while Date() < deadline {
                    try? await Task.sleep(nanoseconds: 40_000_000)
                    guard let self, !Task.isCancelled, self.text == asked else { return }
                    if self.previewSlot != nil || self.isRunning { return }
                    // Refused or paused: no need to wait for the rest of the time.
                    switch self.previewNote { case .paused, .notPreviewable, .error: break; default: continue }
                    break
                }
                guard let self, !Task.isCancelled, self.text == asked, self.previewSlot == nil, !self.isRunning else { return }
                if case .error = self.previewNote { return }      // wrong is wrong: the editor says so
                self.run(statements)
            }
        }
    }
    private var showingTask: Task<Void, Never>?

    public func waitForShowing() async {
        await showingTask?.value
        await waitForRun()
    }

    // MARK: the results area

    /// Whether there is anything for a results area: the live preview's rows, the rows or the
    /// message of a run, a kept result. An error is not (the editor shows it at its statement).
    public var hasResultContent: Bool {
        previewSlot != nil || runs.contains { ResultsAreaVisibility.isContent($0.outcome) } || hasKeptContent
    }

    private var hasKeptContent: Bool { history.entries.contains { ResultsAreaVisibility.isContent($0.content) } }
    private var textIsBlank: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Looks whether the tab has got something for a results area (it opens, and stays), or
    /// has had its editor emptied with nothing kept (the last live result goes, and the area
    /// with it). Called after every change of the tab, with the change; tells `.area` when
    /// the area came or went.
    public func reviewResultsArea(after change: Change = .results) {
        let emptied = change == .text && textIsBlank && !isRunning && !hasKeptContent
        if emptied, resultsArea.isShown { dropLiveResults() }
        let outcome = hasResultContent ? resultsArea.contentArrived() : (emptied ? resultsArea.contentCleared(somethingLeft: false) : .none)
        if outcome != .none {
            onChange?(.area)
            if outcome == .hide { onChange?(.results) }
        }
    }

    /// Query > Clear Results: the kept results go (the pinned ones too when asked), and when
    /// none is left, the live one goes as well and the tab is its editor again.
    public func clearResults(includingPinned: Bool = false) {
        history.clear(includingPinned: includingPinned)
        guard !isRunning, !hasKeptContent else { return }
        dropLiveResults()
        if resultsArea.contentCleared(somethingLeft: false) != .none { onChange?(.area) }
        onChange?(.results)
    }

    /// The live preview's result and the last run's go (kept results are the history's).
    private func dropLiveResults() {
        if let previewSlot, !history.owns(previewSlot) { history.letGo(previewSlot) }
        previewSlot = nil
        disposeRuns()
        history.view(nil)
        shown = nil
    }

    // MARK: the live preview

    /// What the editor's live querying reports. The tab owns a result handle from here on and
    /// disposes of it when the next one arrives.
    public func previewChanged(_ state: PreviewState) {
        switch state {
        case .idle:
            previewNote = .none
            forgetEstimate()
        case .waiting:
            previewNote = .waiting
        case .result(let handle, _, let elapsed):
            forgetEstimate()
            if let old = previewSlot, old.base !== handle, !history.owns(old) { history.letGo(old) }
            if previewSlot?.base !== handle {
                let slot = ResultSlot(handle)
                watch(slot)
                previewSlot = slot
                // The order of the preview before it, as far as the columns are the same.
                // (A preview with other columns is another question: the order is not kept for it.)
                if let view = previewView, view.fits(handle.columns) { Task { await slot.restore(view) } } else { previewView = nil }
            }
            if history.viewed != nil { history.hasNewerPreview = true }
            previewElapsed = elapsed
            previewNote = .none
            if !isRunning, editedSinceRun || shown != .run { shown = .preview }
        case .paused(let statement):
            previewNote = .paused
            estimatePlan(of: statement.text)
        case .notPreviewable(let refusal, let statement):
            previewNote = .notPreviewable(refusal)
            estimatePlan(of: statement.text)
        case .error(let error, let statement):
            previewNote = .error(error, statement: statement)
            forgetEstimate()
        }
        onChange?(.results)
    }

    private func forgetEstimate() {
        estimateGeneration += 1
        estimate = nil
    }

    /// Asks for the plan of a statement that is not previewed, so that the Execution side has
    /// something to show for it. Nothing runs; the engine answers `nil` where even planning
    /// would act or reach the network.
    private func estimatePlan(of sql: String) {
        guard estimate?.sql != sql else { return }
        forgetEstimate()
        guard let session, !isRunning else { return }
        let generation = estimateGeneration, policy = previewPolicy
        estimateTask = Task { [weak self] in
            let plan = await session.explain(sql, policy: policy)
            guard let self, self.estimateGeneration == generation, self.session === session, let plan else { return }
            self.estimate = (sql, plan)
            self.onChange?(.results)
        }
    }

    public func waitForEstimate() async {
        await estimateTask?.value
    }

    // MARK: explicit runs

    /// Runs the statements in order on the tab's session, stopping at the first that fails or
    /// is cancelled. Each statement's result is kept until the next run. Returns at once; the
    /// work goes on in a task (`waitForRun` waits for it).
    ///
    /// `showing: false` is for statements that are run to prepare for another one ("Run
    /// statements above"): each leaves its entry in the stack, but when all of them succeed the
    /// pane goes back to what it showed before instead of ending on "Database attached".
    public func run(_ statements: [StatementSpan], showing: Bool = true) {
        guard !isRunning, let session, !statements.isEmpty else { return }
        // (One copy of the text for the whole run: the title of each statement is looked up in it.)
        let source = NSString(string: text)
        runGeneration += 1
        let generation = runGeneration
        let before = showing ? nil : (runs: runs, total: runTotal, selected: selectedRun, shown: shown, edited: editedSinceRun)
        disposeRuns()
        runTotal = statements.count
        isRunning = true
        cancelRequested = false
        cancelledInTransaction = false
        editedSinceRun = false
        history.view(nil)
        shown = .run
        previewNote = .none
        // A preview that is being computed gives way: its call returns `.interrupted`.
        session.interrupt()
        onChange?(.running)
        onChange?(.results)
        startTicker(session, generation: generation)
        runTask = Task { [weak self] in
            for statement in statements {
                guard let self, self.runGeneration == generation, !self.cancelRequested else { break }
                self.runs.append(StatementRun(statement: statement, outcome: .running))
                self.selectedRun = self.runs.count - 1
                self.tracker = RunProgressTracker(startedAt: self.clock())
                self.progress = self.tracker?.state(at: self.clock())
                self.onChange?(.results)
                let outcome = await session.run(statement.text) { [weak self] report in
                    Task { @MainActor in self?.reported(report, generation: generation) }
                }
                // A result carries its own trace; for statements without rows the session has the last one.
                var profile: ExecutionTrace?
                switch outcome.status {
                case .result(let handle):
                    profile = handle.profile.map(ExecutionTrace.init)
                    if profile == nil, let operators = await session.lastProfile() { profile = ExecutionTrace(kind: .run, operators: operators, statistics: await session.lastRunStatistics()) }
                case .rowsChanged, .done:
                    if let operators = await session.lastProfile() { profile = ExecutionTrace(kind: .run, operators: operators, statistics: await session.lastRunStatistics()) }
                case .failed, .interrupted: break
                }
                guard self.runGeneration == generation, !self.runs.isEmpty else {
                    if case .result(let handle) = outcome.status { handle.dispose() }
                    return
                }
                let stop = self.finished(outcome, profile: profile, statement: statement, source: source)
                if stop { break }
            }
            guard let self, self.runGeneration == generation else { return }
            if let before, let last = self.runs.last, self.runs.count == statements.count {
                var failed = false
                switch last.outcome { case .failed, .interrupted, .running: failed = true; default: break }
                if !failed {
                    self.runs = before.runs
                    self.runTotal = before.total
                    self.selectedRun = before.selected
                    self.shown = before.shown
                    self.editedSinceRun = before.edited
                }
            }
            self.isRunning = false
            self.tracker = nil
            self.progress = nil
            self.pipelines = nil
            self.ticker?.cancel(); self.ticker = nil
            self.runTask = nil
            self.onChange?(.running)
            self.onChange?(.results)
            // USE, SET schema or ATTACH may have changed what names resolve to.
            self.refreshCurrent()
        }
    }

    /// True when the run must not go on to the next statement.
    private func finished(_ outcome: RunOutcome, profile: ExecutionTrace?, statement: StatementSpan, source: NSString) -> Bool {
        let index = runs.count - 1
        runs[index].kind = outcome.kind
        runs[index].elapsed = outcome.elapsed
        runs[index].trace = profile
        var stop = false
        let content: ResultEntry.Content
        switch outcome.status {
        case .result(let handle):
            let slot = ResultSlot(handle)
            watch(slot)
            runs[index].outcome = .result(slot)
            content = .rows(slot)
        case .rowsChanged(let count):
            let text = Words.outcome(kind: outcome.kind, statement: statement.text, rowsChanged: count)
            runs[index].outcome = .message(text)
            content = .message(text)
        case .done:
            let text = Words.outcome(kind: outcome.kind, statement: statement.text, rowsChanged: nil)
            runs[index].outcome = .message(text)
            content = .message(text)
        case .failed where cancelRequested:
            // Cancel was pressed and the engine reports the interrupt as the statement's error.
            runs[index].outcome = .interrupted; stop = true
            content = .message(ResultsAreaVisibility.cancelledMessage)
        case .failed(let error):
            runs[index].outcome = .failed(error); stop = true
            content = .failed(error)
        case .interrupted:
            runs[index].outcome = .interrupted; stop = true
            content = .message(ResultsAreaVisibility.cancelledMessage)
        }
        // Every statement of a run leaves an entry in the stack of results.
        history.add(sql: QueryTabModel.titleComment(before: statement, in: source) + statement.text, kind: outcome.kind, origin: .run, elapsed: outcome.elapsed, content: content, trace: profile)
        if outcome.catalogMayHaveChanged { onCatalogChange?() }
        onStatementFinished?(statement, !stop)
        onChange?(.results)
        return stop
    }

    /// The line "-- title: ..." directly over a statement, with its line break, else nothing:
    /// it names the statement's result in the stack (a statement's own text starts at its
    /// first token, without the comments before it).
    static func titleComment(before statement: StatementSpan, in text: String) -> String {
        titleComment(before: statement, in: NSString(string: text))
    }

    /// Looks at the line the statement starts on and the one before it, and nothing else: a
    /// run of thousands of statements asks this once per statement.
    static func titleComment(before statement: StatementSpan, in whole: NSString) -> String {
        let start = statement.range.lowerBound
        guard start > 0, start <= whole.length else { return "" }
        // The statement starts on a line of its own, and the line over it is the comment.
        let lineStart = whole.lineRange(for: NSRange(location: start, length: 0)).location
        guard lineStart > 0, start - lineStart <= 200,
              whole.substring(with: NSRange(location: lineStart, length: start - lineStart)).allSatisfy(\.isWhitespace) else { return "" }
        let above = whole.lineRange(for: NSRange(location: lineStart - 1, length: 0))
        guard above.length <= 400 else { return "" }
        let line = whole.substring(with: above).trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasPrefix("--"), line.dropFirst(2).trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("title:") else { return "" }
        return line + "\n"
    }

    private func reported(_ report: QueryProgress, generation: Int) {
        guard generation == runGeneration, isRunning, tracker != nil else { return }
        let now = clock()
        tracker?.update(report, at: now)
        progress = tracker?.state(at: now)
        onChange?(.progress)
    }

    /// While a statement runs: the elapsed time goes on between the engine's reports, a bar
    /// that stands still turns indeterminate, and the pipelines are looked at.
    private func startTicker(_ session: Session, generation: Int) {
        ticker?.cancel()
        let interval = UInt64(max(0.01, tickInterval) * 1e9)
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: interval)
                guard let self, self.runGeneration == generation, self.isRunning else { return }
                // Cancel was asked for: the interrupt is repeated until the run has ended. (One
                // that arrives before the statement has started does nothing, and the statement
                // would run to its end.)
                if self.cancelRequested { session.interrupt() }
                self.progress = self.tracker?.state(at: self.clock())
                self.pipelines = session.pipelineProgress()
                self.onChange?(.progress)
            }
        }
    }

    /// ⌘. : the running statement is interrupted and the rest of the run is not started.
    public func cancelRun() {
        guard isRunning else { return }
        // An interrupt ends a transaction the person opened: the status says so afterwards.
        cancelledInTransaction = session?.isInTransaction ?? false
        cancelRequested = true
        session?.interrupt()
    }

    /// For tests and for closing: returns when the run that is going has ended.
    public func waitForRun() async {
        await runTask?.value
    }

    /// Which statement of the last run the pane shows.
    public func selectRun(_ index: Int) {
        guard runs.indices.contains(index), index != selectedRun else { return }
        selectedRun = index
        shown = .run
        onChange?(.results)
    }

    /// "Keep Result": the preview on screen becomes a pinned entry of the history, so that
    /// the next keystroke does not replace it. False when there is no preview to keep.
    @discardableResult
    public func keepPreview(sql: String) -> Bool {
        guard let slot = previewSlot, !history.owns(slot), history.canPin else { return false }
        history.add(sql: sql, kind: .select, origin: .preview, elapsed: previewElapsed, content: .rows(slot), trace: slot.base.profile.map(ExecutionTrace.init), pinned: true)
        return true
    }

    /// Whether the pane is showing the live preview (`QueryEditing.resultPaneShowsPreview`):
    /// false while it shows a run's result or error, or a result that was kept.
    public var paneShowsPreview: Bool {
        history.viewed == nil && !(shown == .run && (isRunning || !runs.isEmpty))
    }

    /// The pane goes back to the live preview: a part to preview was chosen in the editor
    /// while the pane showed something else.
    public func showPreview() {
        guard !isRunning, !paneShowsPreview else { return }
        history.view(nil)
        shown = previewSlot == nil ? nil : .preview
        // (From here on the preview speaks about the text again, as after an edit.)
        editedSinceRun = true
        onChange?(.results)
    }

    /// The result the grid shows now, if it shows one.
    public var visibleSlot: ResultSlot? {
        if case .grid(let slot) = paneState().body { return slot }
        return nil
    }

    // MARK: what the pane shows

    public func paneState() -> ResultPaneState {
        var state = ResultPaneState(body: .empty)
        state.isRunning = isRunning
        state.statementCount = runTotal
        state.statementIndex = selectedRun
        if case .waiting = previewNote { state.isPreviewing = true }

        // An older result that was clicked in the stack: shown as it was, and marked as such.
        if let entry = history.viewed {
            state.isHistorical = true
            state.source = entry.origin == .preview ? .preview : .run
            state.trace = entry.trace
            let time = Words.elapsed(entry.elapsed)
            switch entry.content {
            case .rows(let slot):
                state.body = .grid(slot)
                let rows = entry.isComplete ? Words.rows(entry.rowCount) : "first \(Words.rows(entry.rowCount))"
                state.banner = slot.sortNotice
                state.status = "\(entry.origin == .preview ? "Preview" : "Run") · \(rows) · \(Words.columns(entry.columnCount)) · \(time)"
            case .message(let text):
                state.body = .message(text)
                state.status = "Run · \(text) · \(time)"
            case .failed(let error):
                state.body = .error(ErrorPresentation(error, statement: entry.sql))
                state.status = "Run · failed after \(time)"
            case .expired:
                state.body = .message("This result has expired")
                state.status = "The rows were given back to make room. Run the statement again to see them."
            }
            let notice = state.banner
            state.banner = history.marker(for: entry) + (history.hasNewerPreview ? " · a newer preview is waiting" : "") + (notice.map { " · " + $0 } ?? "")
            return state
        }

        if shown == .run, runs.indices.contains(selectedRun) {
            let run = runs[selectedRun]
            state.source = .run
            state.trace = run.trace
            let time = Words.elapsed(run.elapsed)
            switch run.outcome {
            case .running:
                state.body = .running
                state.status = runTotal > 1 ? "Running statement \(selectedRun + 1) of \(runTotal)…" : "Running…"
            case .result(let slot):
                state.body = .grid(slot)
                let handle = slot.current
                let rows = handle.isComplete ? Words.rows(handle.rowCount) : "\(Words.count(handle.rowCount))+ rows"
                state.status = "Run · \(rows) · \(Words.columns(handle.columns.count)) · \(time)"
                if let notice = slot.sortNotice { state.banner = notice }
            case .message(let text):
                state.body = .message(text)
                state.status = "Run · \(text) · \(time)"
            case .failed(let error):
                var presentation = ErrorPresentation(error, statement: run.statement.text)
                // Alone and not the first statement of its text: what it needs may be above it.
                presentation.canRunAbove = runTotal == 1 && run.statement.index > 0 && [.catalog, .binding].contains(error.kind)
                // (Where in the statement: the editor marks the place itself, by the statement; the
                // pane says what is wrong once, and does not draw the line a second time.)
                presentation.context = nil
                state.body = .error(presentation)
                state.status = "Run · failed after \(time)"
            case .interrupted:
                state.body = .message("Cancelled")
                state.status = "Run · cancelled after \(time)" + (cancelledInTransaction ? " · the open transaction was rolled back" : "")
            }
            if runTotal > 1, !isRunning || selectedRun < runs.count - 1 {
                state.status += " · statement \(selectedRun + 1) of \(runTotal)"
            }
        } else if let slot = previewSlot {
            state.source = .preview
            state.body = .grid(slot)
            state.trace = slot.base.profile.map(ExecutionTrace.init)
            let handle = slot.current
            let rows = handle.isComplete ? Words.rows(handle.rowCount) : "first \(Words.rows(handle.rowCount))"
            let part = previewTarget.flatMap { $0.isWholeStatement ? nil : " of \($0.kind == .cte ? "CTE " : "")\($0.title)" } ?? ""
            state.status = "Preview\(part) · \(rows) · \(Words.columns(handle.columns.count)) · \(Words.elapsed(previewElapsed))"
            if let notice = slot.sortNotice { state.banner = notice }
        }

        // What the preview says about the text as it is now, over whichever result is shown.
        guard !isRunning, editedSinceRun || shown != .run else { return state }
        // A statement that is not previewed has no trace; its plan stands in (the rows on screen are older).
        switch previewNote {
        case .paused, .notPreviewable:
            state.trace = estimate.map { ExecutionTrace(kind: .estimated, operators: $0.plan) }
            if state.trace == nil { state.traceNote = "This statement is not previewed, and there is no plan for it without running it.\n⌘↩ runs it and shows how it was executed." }
        default: break
        }
        switch previewNote {
        case .none:
            break
        case .waiting:
            state.isDimmed = true
        case .paused:
            if showsPreviewNotes { state.banner = Words.previewPaused }
        case .notPreviewable(.remoteNeedsConsent(let what)) where !consentDeclined:
            state.remoteConsent = what
            state.banner = "Preview reads from \(what)…"
        case .notPreviewable(let refusal):
            let text = Words.refusal(refusal)
            if showsPreviewNotes, !text.isEmpty { state.banner = text }
        case .error:
            // The editor shows a preview's error where it is, by the statement: the pane only
            // dims what it has (the last good result), and says nothing a second time.
            if case .empty = state.body { state.status = "Preview · error" } else { state.isDimmed = true }
        }
        return state
    }
}
