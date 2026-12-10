// One database window without its views: the instance, the query tabs with their sessions,
// the catalog, and the tabs' texts on disk. The window's two modes hand the database file
// over (ARCHITECTURE.md, "Terminal and UI on one file"): `suspend` closes the instance and
// keeps the tabs, `resume` opens it again. A database in memory is never closed for that.
import DuckDBEngine
import Foundation

@MainActor
public final class DatabaseWindowModel {
    public enum Phase: Equatable, Sendable {
        case closed
        case opening
        case open
        /// The instance is closed while the terminal has the database.
        case suspended
        case failed(String)
    }

    public let engine: Engine
    public private(set) var location: DatabaseLocation
    /// "Scratch N": the window has no file of the user's (in memory, or a scratch file of the engine's).
    public var scratchNumber: Int?
    public private(set) var options: InstanceOptions
    public private(set) var phase = Phase.closed { didSet { settled() } }
    public private(set) var instance: Instance?
    public private(set) var tabs: [QueryTabModel] = []
    public private(set) var selectedIndex = 0
    public private(set) var catalog = CatalogSnapshot.empty
    /// Tabs that were closed in this window, newest last, so that a closed tab's text can be
    /// brought back (kept on disk with the open ones).
    public private(set) var closedTabs: [PersistedTab] = []
    public static let closedTabLimit = 20
    /// How much the kept results of all tabs of this window may take together.
    public let resultBudget = ResultBudget()
    /// Where kept results survive a relaunch; `nil` (today, and with "Keep results between
    /// launches" off) they live as long as the instance. Set before `open`.
    /// The tab an earlier result belongs to; `nil` when it is in none of the window's (its tab was closed).
    public func tab(owning entry: ResultEntry) -> QueryTabModel? {
        tabs.first { $0.history.entries.contains { $0 === entry } }
    }
    /// Pins or unpins it in its own tab. False: refused (`ResultHistory.pinRefusal`); `nil`: it belongs to no tab.
    @discardableResult
    public func setPinned(_ entry: ResultEntry, _ pinned: Bool) -> Bool? { tab(owning: entry)?.history.setPinned(entry, pinned) }
    public func remove(_ entry: ResultEntry) { tab(owning: entry)?.history.remove(entry) }

    public var resultPersistence: ResultPersisting? { didSet { for tab in tabs { tab.history.use(resultPersistence, tabID: tab.id) } } }
    /// The key of this window's workspace in a persistent result store: the same as that of
    /// its tabs' file, so a scratch window finds the results of its slot again.
    public var workspaceKey: String? { storeKey }

    /// Whether the window's own database holds tables or views (as the catalog last showed it).
    public var hasTables: Bool {
        catalog.databases.first(where: \.isMain).map { database in database.schemas.contains { !$0.tables.isEmpty } } ?? false
    }

    /// Whether any query tab holds text.
    public var hasText: Bool { tabs.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }
    /// Makes `resultPersistence` for the instance once it is open (the engine's store belongs to an instance).
    public var makeResultPersistence: ((Instance) -> ResultPersisting?)?

    /// The tabs, their order or the selection changed.
    public var onTabsChange: (() -> Void)?
    public var onCatalogChange: (() -> Void)?
    public var onPhaseChange: (() -> Void)?
    /// A change inside a tab, passed on (the window shows the selected one).
    public var onTabChange: ((QueryTabModel, QueryTabModel.Change) -> Void)?
    /// A statement of an explicit run of a tab has ended (true: it succeeded).
    public var onStatementFinished: ((QueryTabModel, StatementSpan, Bool) -> Void)?

    // What the last session had besides texts (SessionRestore.swift).
    /// The instance's part of the newest state a tab's session gave (attached databases,
    /// loaded extensions, settings of the whole instance): what the next launch puts back.
    public internal(set) var instanceState: SessionState?
    /// Remote databases of the last session that wait for "Allow" (their names).
    public internal(set) var remoteConsentNeeded: [String] = []
    /// The names of what was attached at some time since the instance was opened.
    var attachedInThisSession: Set<String> = []
    var captureTask: Task<Void, Never>?
    var captureAgain = false
    public internal(set) var restorePhase = SessionRestorePhase.idle { didSet { settled() } }
    /// The database is on its way: being opened, or open with the last session's attachments
    /// and settings still being put back (the engine only parses a statement it is asked to
    /// check then, and the sessions are not yet what they were).
    public var isSettling: Bool { phase == .opening || restorePhase == .restoring }
    private var settleWaiters: [CheckedContinuation<Void, Never>] = []

    /// Returns when the database is no longer on its way: open and restored, or failed, or
    /// closed. At once when it is not. What asks a question of the database before it is
    /// there (the conversation, right after the window came back) waits here.
    public func waitUntilSettled() async {
        while isSettling {
            await withCheckedContinuation { settleWaiters.append($0) }
        }
    }

    private func settled() {
        guard !isSettling, !settleWaiters.isEmpty else { return }
        let waiting = settleWaiters
        settleWaiters = []
        for waiter in waiting { waiter.resume() }
    }
    /// Attachments of the last session that could not be made again.
    public internal(set) var restoreNotices: [AttachmentNotice] = []
    /// The setting "Reattach databases from the last session".
    public var reattachesDatabases = true
    /// The restore started, went on (a notice came) or ended.
    public var onRestoreChange: (() -> Void)?
    /// False until the last session's state has been brought back: what the instance shows
    /// before that is not yet what should be remembered.
    var capturesSessionState = false
    var restoreTask: Task<Void, Never>?
    /// Whether a file is there (tests answer themselves).
    public var fileExists: @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }

    // The summary of a table or view in the window's one transient tab (TableSummaryModel.swift).
    public let summary = TableSummaryModel()
    /// The object the transient tab is about; `nil`: there is no such tab. Never written with the tabs.
    public internal(set) var summaryTab: TableSummaryTarget?
    /// The transient tab is in front (`selectedTab` stays the query tab that was, and is again when it goes).
    public internal(set) var isSummarySelected = false
    /// The summary that waits for the arrow keys to rest (`showSummary(of:after:)`).
    var pendingSummary: Task<Void, Never>?

    /// The window's conversations with the assistant (Ask/AskConversationModel.swift), each a
    /// tab of the Ask surface, kept with the query tabs (Ask/AskWindow.swift). Never empty.
    public internal(set) var conversations: [AskConversationModel] = [AskConversationModel()]
    public internal(set) var selectedConversation = 0
    /// The conversation in front.
    public var ask: AskConversationModel { conversations[min(max(0, selectedConversation), conversations.count - 1)] }
    /// The conversations, their order, names, working states or the selection changed.
    public var onConversationsChange: (() -> Void)?
    /// Conversations whose tabs were closed, newest last (File > Reopen Closed Tab), without their rows.
    public internal(set) var closedConversations: [PersistedConversation] = []
    /// What every conversation of the window is given, those to come too (`forEveryConversation`).
    var conversationSetups: [(AskConversationModel) -> Void] = []
    /// Conversations whose tabs were closed and whose last turn is still winding down.
    var retiringConversations: [AskConversationModel] = []

    /// The sidebar's open rows and selection, kept with the tabs (the view reads and writes them).
    public var sidebarExpanded: [[String]]? { didSet { if sidebarExpanded != oldValue { scheduleSave() } } }
    public var sidebarSelection: [String]? { didSet { if sidebarSelection != oldValue { scheduleSave() } } }
    /// Whether the sidebar has opened the database of the files' views by itself (`FileViewsReveal`), kept with the tabs.
    public internal(set) var fileViewsReveal = FileViewsReveal()

    private let store: TabStore?
    private var storeKey: String?
    private var scratchSlot: Int?
    private var nextNumber = 1
    private var saveTask: Task<Void, Never>?
    private var catalogTask: Task<Void, Never>?
    private var fingerprintTask: Task<Void, Never>?
    private var catalogFingerprint: String?
    private var catalogGeneration = 0
    private var catalogReading = false
    private var catalogReadAgain = false
    private var lastQuietRefresh = -Double.infinity
    public var quietRefreshInterval: TimeInterval = 5
    /// How often the catalog was read (for tests of the coalescing).
    public private(set) var catalogReads = 0
    /// Seconds after a change before the tabs are written.
    public var saveDelay: TimeInterval = 0.6

    /// - Parameter store: where the tabs' texts are kept; `nil` keeps nothing (tests).
    /// - Parameter key: the key of the window's workspace when it is not the file's own (a
    ///   scratch window's `SessionSnapshot.scratchKey`).
    public init(engine: Engine, location: DatabaseLocation, options: InstanceOptions = InstanceOptions(), store: TabStore? = nil, key: String? = nil) {
        self.engine = engine
        self.location = location
        self.options = options
        self.store = store
        if let store {
            if let key {
                storeKey = key
            } else if let file = location.fileURL {
                storeKey = TabStore.key(forFile: file)
            } else {
                let slot = store.claimScratchSlot()
                scratchSlot = slot
                storeKey = TabStore.key(forScratch: slot)
            }
        } else {
            storeKey = nil
        }
        restoreTabs()
    }

    /// Where the engine keeps this window's results between launches (before `open`).
    public func setResultStoreKey(_ key: ResultStoreKey?) {
        options.resultStoreKey = key
    }

    // MARK: names

    /// What the database is called in SQL: the file's name without its extension, or "memory".
    public var databaseName: String {
        instance?.databaseName ?? location.fileURL.map { $0.deletingPathExtension().lastPathComponent } ?? "memory"
    }

    /// The window's title: "Scratch 2" for a database without a file of the user's, else the database's name.
    public var title: String { scratchNumber.map { "Scratch \($0)" } ?? databaseName }

    /// The window's subtitle: the path with the home directory as "~"; for a scratch
    /// database where it is (never a path: the file is the app's own).
    public func subtitle(homeDirectory: String = NSHomeDirectory()) -> String {
        if scratchNumber != nil { return location.fileURL == nil ? "Unsaved database (in memory)" : "Unsaved database" }
        guard let file = location.fileURL else { return "In memory" }
        var path = file.path
        if path.hasPrefix(homeDirectory + "/") { path = "~" + path.dropFirst(homeDirectory.count) }
        return path + (options.readOnly ? " — read-only" : "")
    }

    /// "using sales.main" when the selected tab's session uses another database or schema than
    /// the one the window was opened on; else `nil`.
    public var usingNote: String? {
        guard let current = selectedTab?.current, phase == .open else { return nil }
        let primary = catalog.databases.first(where: \.isMain)?.name ?? databaseName
        return current.database == primary && current.schema == "main" ? nil : "using \(current.database).\(current.schema)"
    }

    public var selectedTab: QueryTabModel? {
        tabs.indices.contains(selectedIndex) ? tabs[selectedIndex] : nil
    }

    public var runningCount: Int { tabs.filter(\.isRunning).count }

    // MARK: the instance

    /// Opens the database and gives every tab a session. Throws what `Engine.open` throws
    /// (`alreadyOpen`, `cannotOpen`); the phase is `.failed` then.
    public func open(readOnly: Bool? = nil) async throws {
        guard instance == nil, phase != .opening else { return }
        if let readOnly { options.readOnly = readOnly }
        phase = .opening
        onPhaseChange?()
        openGeneration += 1
        let generation = openGeneration
        do {
            opensInFlight += 1
            let instance: Instance
            do { instance = try await engine.open(location, options: options) } catch { openEnded(); throw error }
            // The window was closed, or handed to the terminal, while the database was being
            // opened: the instance that arrives now is closed at once, so that the file is free.
            guard generation == openGeneration else {
                await instance.close()
                openEnded()
                return
            }
            openEnded()
            self.instance = instance
            summary.attach(instance, syntax: engine.syntax)
            for tab in tabs { tab.attach(try instance.newSession()) }
            if let makeResultPersistence { resultPersistence = makeResultPersistence(instance) }
            for conversation in conversations { conversation.attach(instance, syntax: engine.syntax, persistence: resultPersistence) }
            for tab in tabs { tab.restoreSavedCards(kept: resultPersistence != nil) }
            // What the tabs kept in an earlier session comes back into their stacks.
            if let records = await resultPersistence?.persistedResults() {
                guard generation == openGeneration else { return }
                for tab in tabs {
                    tab.history.restore(records)
                    tab.showSavedResult()
                }
                // What belongs to no tab of this window (a tab that is gone, a result nobody
                // claimed) would never be shown and never removed: it goes now.
                let mine = Set(tabs.map(\.id))
                let asked = conversations.reduce(into: Set<String>()) { $0.formUnion($1.restoreResults(records)) }
                // (Only in a launch whose session was read: after one that could not be read, or one of a newer
                // version that was left alone, the results belong to tabs that are not here and may come back.)
                for record in records where purgesUnclaimedResults && !asked.contains(record.id) && (record.clientInfo.map({ !mine.contains($0.tabID) }) ?? true) {
                    record.handle?.dispose()
                    resultPersistence?.discard(record.id)
                }
            }
            guard generation == openGeneration else { return }
            for tab in tabs { tab.awaitsKeptResults = false }
            phase = .open
            onPhaseChange?()
            refreshCatalog()
            restoreSession()
        } catch {
            guard generation == openGeneration else { return }
            if let instance { await instance.close() }
            instance = nil
            phase = .failed((error as? EngineError)?.description ?? error.localizedDescription)
            onPhaseChange?()
            throw error
        }
    }

    /// Whether the terminal's client needs what the instance holds: a database file, which
    /// only one of them can have. A database in memory cannot be handed over and nobody else
    /// could want it, so its instance stays as it is while the terminal is shown.
    public var handsOverToTerminal: Bool { location.fileURL != nil }

    /// The window turns to its terminal. For a database file: closes the instance (the file is
    /// free for the terminal's client afterwards) and keeps the tabs with their texts; their
    /// results come back when the store has kept them. For a database in memory: nothing is
    /// closed (QA-25: closing it was the loss of every table, without a question); tables,
    /// sessions, results and attachments are there when the editor comes back.
    public func suspend() async {
        saveNow()
        guard handsOverToTerminal else { return }
        await captureFinalState()
        await closeInstance()
        // An open that was under way still has the file, or is about to: the terminal's
        // client would find it in use. It is waited for (its instance is closed as it arrives).
        await waitForOpensInFlight()
        phase = .suspended
        onPhaseChange?()
    }

    public func resume() async throws {
        guard phase != .open, phase != .opening else { return }
        phase = .closed
        try await open()
    }

    /// The window is closing: the texts are written, sessions and instance closed.
    public func close() async {
        // (The transient tab goes without a word to the views, which are going themselves.)
        summaryTab = nil
        isSummarySelected = false
        pendingSummary?.cancel()
        await captureFinalState()
        saveNow()
        saveTask?.cancel()
        await closeInstance()
        if let scratchSlot { store?.releaseScratchSlot(scratchSlot) }
        scratchSlot = nil
        phase = .closed
        onTabsChange = nil
        onConversationsChange = nil
        onCatalogChange = nil
        onPhaseChange = nil
        onTabChange = nil
        onStatementFinished = nil
    }

    private var openGeneration = 0
    /// Calls of `Engine.open` that have not come back (or whose instance, come too late, is not closed yet).
    private var opensInFlight = 0
    private var openWaiters: [CheckedContinuation<Void, Never>] = []

    private func openEnded() {
        opensInFlight -= 1
        guard opensInFlight == 0 else { return }
        let waiting = openWaiters
        openWaiters = []
        for waiter in waiting { waiter.resume() }
    }

    private func waitForOpensInFlight() async {
        guard opensInFlight > 0 else { return }
        await withCheckedContinuation { openWaiters.append($0) }
    }

    /// Save Database As: `Instance.saveDatabase`, once the window's own reading is over. The
    /// engine refuses while any session is busy, and for some milliseconds after a statement
    /// the window itself keeps one busy (the session's state for the next launch, the
    /// database and schema in use): saving at that moment was refused with "A statement is
    /// running", though nothing of the person's ran. A statement of theirs that runs, and an
    /// open transaction, are refused as before.
    public func saveDatabase(to url: URL, replacing: Bool, onProgress: (@Sendable (QueryProgress) -> Void)?) async throws -> SaveOutcome {
        await waitForRestore()
        for tab in tabs { await tab.waitForCurrent() }
        await waitForCapture()
        guard let instance else { throw EngineError.failed("The database is not open.") }
        return try await instance.saveDatabase(to: url, replacing: replacing, onProgress: onProgress)
    }

    /// Before `relocate` of a window whose database is open (Save Database As): the sessions'
    /// states are asked one last time, then the instance is closed. The tabs stay.
    public func suspendForRelocation() async {
        saveNow()
        await captureFinalState()
        await closeInstance()
        // An open that was under way still has the file, or is about to: the terminal's
        // client would find it in use. It is waited for (its instance is closed as it arrives).
        await waitForOpensInFlight()
        phase = .suspended
    }

    /// The window goes on on another file: one that was located after it had moved, or the
    /// file a scratch database was saved to. Only while no instance is open. The tabs go
    /// with it, under the new file's key.
    public func relocate(to file: URL, readOnly: Bool? = nil) {
        guard instance == nil, phase != .opening else { return }
        let old = storeKey
        location = .file(file)
        scratchNumber = nil
        if let readOnly { options.readOnly = readOnly }
        if store != nil {
            storeKey = TabStore.key(forFile: file)
            if let old, old != storeKey { store?.backing?.setWorkspace(nil, for: old) }
        }
        phase = .closed
        saveNow()
        onPhaseChange?()
    }

    /// The database cannot be opened and nothing was tried (the file is gone): the window
    /// stays, with its tabs, and says why.
    public func fail(_ message: String) {
        guard instance == nil else { return }
        phase = .failed(message)
        onPhaseChange?()
    }

    /// Before the instance goes: what its sessions have set up is asked one last time (a
    /// capture that is under way is waited for), so that what is written is what was there.
    private func captureFinalState() async {
        guard capturesSessionState, phase == .open else { return }
        await waitForCapture()
        captureSessionState()
        await waitForCapture()
    }

    private func closeInstance() async {
        openGeneration += 1
        capturesSessionState = false
        restoreTask?.cancel()
        captureTask?.cancel()
        captureTask = nil
        captureAgain = false
        attachedInThisSession = []
        remoteConsentNeeded = []
        // (After a switch to the terminal and back, every tab's session is put back from its saved state.)
        for tab in tabs { tab.capturedRevision = nil }
        if restorePhase != .idle { restorePhase = .idle; onRestoreChange?() }
        catalogGeneration += 1
        catalogTask?.cancel()
        catalogReading = false
        catalogReadAgain = false
        // The order the kept results are looked at in goes with them (before the tabs let go of their rows).
        for tab in tabs { tab.history.writeViews() }
        for tab in tabs { tab.attach(nil) }
        for conversation in conversations + retiringConversations { conversation.detach() }
        retiringConversations = []
        // The summary is of the instance that goes: its tab goes with it.
        if summaryTab != nil { summaryTab = nil; isSummarySelected = false; onTabsChange?() }
        summary.attach(nil, syntax: nil)
        if let instance {
            self.instance = nil
            // What the store was told about kept results (an order set a moment ago) is in it before it closes.
            await resultPersistence?.settle()
            await instance.close()
        }
    }

    // MARK: the catalog

    /// Reads the catalog in the background; `onCatalogChange` is called only when it differs,
    /// so a refresh that finds nothing new is invisible. Requests that come while one is being
    /// read are answered by one more read afterwards, not by one each (many small statements in
    /// a row do not make a storm).
    public func refreshCatalog() {
        guard let instance else { return }
        guard !catalogReading else { catalogReadAgain = true; return }
        catalogReading = true
        catalogGeneration += 1
        let generation = catalogGeneration, catalog = instance.catalog
        catalogReads += 1
        catalogTask = Task { [weak self] in
            let snapshot = try? await catalog.snapshot()
            guard let self else { return }
            self.catalogReading = false
            if self.catalogGeneration == generation, let snapshot, snapshot != self.catalog {
                self.catalog = snapshot
                self.captureSessionState()
                self.reviewSummary()
                self.onCatalogChange?()
            }
            if self.catalogReadAgain {
                self.catalogReadAgain = false
                self.refreshCatalog()
            }
        }
    }

    /// A cheap look for changes that nobody announced (a preview that loaded an extension, a
    /// file changed from outside): at most one every `quietRefreshInterval` seconds.
    public func refreshCatalogQuietly(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard now - lastQuietRefresh >= quietRefreshInterval else { return }
        lastQuietRefresh = now
        refreshCatalog()
    }

    /// Looks whether the catalog is still what the sidebar shows, without reading it
    /// (`Catalog.fingerprint`): for changes nobody announced, such as a table made by another
    /// window's session, by a script, or by a preview that loaded an extension. A new snapshot
    /// is taken only when the fingerprint differs. Called on a timer while the window is up.
    public func checkCatalog() {
        guard let instance, phase == .open, !catalogReading, fingerprintTask == nil else { return }
        let catalog = instance.catalog
        fingerprintTask = Task { [weak self] in
            let mark = try? await catalog.fingerprint()
            guard let self else { return }
            self.fingerprintTask = nil
            guard self.instance === instance, let mark, mark != self.catalogFingerprint else { return }
            self.catalogFingerprint = mark
            self.refreshCatalog()
        }
    }

    public func waitForCatalogCheck() async {
        await fingerprintTask?.value
    }

    public func waitForCatalog() async {
        while catalogReading { await catalogTask?.value }
    }

    /// The name to attach a file under when the one DuckDB would take from the file's own is not free (the
    /// window's database, an attached one, or one of DuckDB's own); `nil` when that one is free.
    static func attachName(for file: URL, taken: Set<String>) -> String? {
        let base = file.deletingPathExtension().lastPathComponent
        guard !base.isEmpty, taken.contains(base.lowercased()) else { return nil }
        var number = 2
        while taken.contains("\(base)_\(number)".lowercased()) { number += 1 }
        return "\(base)_\(number)"
    }

    public func attach(_ file: URL, as alias: String? = nil, readOnly: Bool = false) async throws {
        guard let instance else { throw EngineError.closed }
        var alias = alias
        if alias == nil {
            // (Without a name the file's own is the database's: the file could not be attached at all when a
            // database of that name is there, and the panel has nowhere to give another.)
            let names = (try? await instance.catalog.snapshot())?.databases.map(\.name) ?? catalog.databases.map(\.name)
            alias = Self.attachName(for: file, taken: Set((names + ["temp", "system"]).map { $0.lowercased() }))
        }
        try await instance.catalog.attach(file, as: alias, readOnly: readOnly)
        refreshCatalog()
    }

    public func detach(_ name: String) async throws {
        guard let instance else { throw EngineError.closed }
        try await instance.catalog.detach(name)
        refreshCatalog()
    }

    // MARK: tabs

    private func adopt(_ tab: QueryTabModel) {
        tab.onChange = { [weak self, weak tab] change in
            guard let self, let tab else { return }
            if change == .text || change == .title || change == .namespace || change == .area || change == .view { self.scheduleSave() }
            // Whether the tab has something for a results area by now (or has lost all of it).
            if change != .area, change != .progress, change != .view { tab.reviewResultsArea(after: change) }
            // A run has ended: what the session has set up may have moved.
            if change == .running, !tab.isRunning { self.captureSessionState() }
            // ATTACH and USE in one run: the catalog is read again when the session's database changed.
            if change == .namespace { self.refreshCatalog() }
            self.onTabChange?(tab, change)
        }
        tab.onCatalogChange = { [weak self] in self?.refreshCatalog() }
        tab.onStatementFinished = { [weak self, weak tab] statement, succeeded in
            guard let self, let tab else { return }
            self.onStatementFinished?(tab, statement, succeeded)
        }
        tab.history.use(resultBudget)
        tab.history.use(resultPersistence, tabID: tab.id)
        if let instance, tab.session == nil, let session = try? instance.newSession() { tab.attach(session) }
    }

    /// False in a launch whose session could not be read, was set aside or is a newer version's: kept results that
    /// no tab here claims are left in their store.
    public var purgesUnclaimedResults = true

    private func restoreTabs() {
        if let storeKey, let saved = store?.load(storeKey), !saved.tabs.isEmpty {
            tabs = saved.tabs.map(QueryTabModel.init)
            selectedIndex = min(max(0, saved.selected), tabs.count - 1)
            nextNumber = max(saved.nextNumber, (saved.tabs.map(\.number).max() ?? 0) + 1)
            closedTabs = saved.closed ?? []
            instanceState = saved.instanceState ?? Self.state(fromLegacy: saved.attachments ?? [])
            sidebarExpanded = saved.sidebarExpanded
            sidebarSelection = saved.sidebarSelection
            fileViewsReveal = FileViewsReveal(restoring: saved.sidebarFilesOpened)
            restoreConversations(saved)
        } else {
            tabs = [QueryTabModel(number: 1)]
            nextNumber = 2
        }
        tabs.forEach(adopt)
        conversations.forEach(adopt)
    }

    /// A new tab after the selected one, selected. Untitled tabs are numbered in the order
    /// they were made ("Query 3"); a number is not used twice in one window.
    @discardableResult
    public func newTab(text: String = "", title: String? = nil) -> QueryTabModel {
        let tab = QueryTabModel(number: nextNumber, customTitle: title, text: text, selection: (text as NSString).length..<(text as NSString).length)
        nextNumber += 1
        let index = tabs.isEmpty ? 0 : min(selectedIndex + 1, tabs.count)
        tabs.insert(tab, at: index)
        selectedIndex = index
        isSummarySelected = false
        adopt(tab)
        scheduleSave()
        onTabsChange?()
        return tab
    }

    /// A new tab that shows something at once (the sidebar's Preview Data and Summarize):
    /// its statement is in the editor and its answer in the pane, without a key pressed.
    @discardableResult
    public func newTab(showing text: String, title: String?, _ showing: QueryTabModel.Showing) -> QueryTabModel {
        let tab = newTab(text: text, title: title)
        if phase == .open { tab.show(engine.syntax.statements(in: text), showing) }
        return tab
    }

    /// Closes a tab: its session and results go, its text is kept among the closed tabs when
    /// there is any. Returns false for the last tab: the window closes instead (and keeps it).
    @discardableResult
    public func closeTab(at index: Int) -> Bool {
        guard tabs.indices.contains(index), tabs.count > 1 else { return false }
        let tab = tabs.remove(at: index)
        if !tab.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            closedTabs.append(tab.persisted)
            if closedTabs.count > Self.closedTabLimit { closedTabs.removeFirst(closedTabs.count - Self.closedTabLimit) }
        }
        // Closed for good: its kept results go, in the store too. (A window that closes keeps
        // those of the tabs it will open with again.)
        tab.history.discardAll()
        tab.close()
        if selectedIndex > index || selectedIndex >= tabs.count { selectedIndex = max(0, selectedIndex - 1) }
        scheduleSave()
        onTabsChange?()
        return true
    }

    /// Brings the tab back that was closed last, with its text and name.
    @discardableResult
    public func reopenClosedTab() -> QueryTabModel? {
        guard let saved = closedTabs.popLast() else { return nil }
        var copy = saved
        copy.id = UUID()
        let tab = QueryTabModel(copy)
        let index = tabs.isEmpty ? 0 : min(selectedIndex + 1, tabs.count)
        tabs.insert(tab, at: index)
        selectedIndex = index
        isSummarySelected = false
        nextNumber = max(nextNumber, tab.number + 1)
        adopt(tab)
        scheduleSave()
        onTabsChange?()
        return tab
    }

    public func select(_ index: Int) {
        guard tabs.indices.contains(index), index != selectedIndex || isSummarySelected else { return }
        isSummarySelected = false
        selectedIndex = index
        scheduleSave()
        onTabsChange?()
    }

    /// ⌃⇥ and ⌃⇧⇥: the next or previous tab, around the ends.
    public func selectNeighbour(_ step: Int) {
        // (The transient tab stands behind the query tabs.)
        let count = tabs.count + (summaryTab == nil ? 0 : 1)
        guard count > 1 else { return }
        let next = (((isSummarySelected ? tabs.count : selectedIndex) + step) % count + count) % count
        if next == tabs.count { selectSummary() } else { select(next) }
    }

    /// A tab dragged to another place. `destination` is the index it has afterwards.
    public func moveTab(from source: Int, to destination: Int) {
        guard tabs.indices.contains(source), tabs.indices.contains(destination), source != destination else { return }
        let selected = selectedTab
        tabs.insert(tabs.remove(at: source), at: destination)
        if let selected, let index = tabs.firstIndex(where: { $0 === selected }) { selectedIndex = index }
        scheduleSave()
        onTabsChange?()
    }

    /// An empty name gives the tab its number back.
    public func rename(_ tab: QueryTabModel, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        tab.customTitle = trimmed.isEmpty || trimmed == "Query \(tab.number)" ? nil : trimmed
    }

    // MARK: the texts on disk

    public var persisted: PersistedTabs {
        var state = PersistedTabs(tabs: tabs.map(\.persisted), selected: selectedIndex, nextNumber: nextNumber, database: location.fileURL?.path)
        state.closed = closedTabs.isEmpty ? nil : closedTabs
        state.instanceState = instanceState
        state.sidebarExpanded = sidebarExpanded
        state.sidebarSelection = sidebarSelection
        state.sidebarFilesOpened = fileViewsReveal.kept
        persistConversations(into: &state)
        return state
    }

    /// Writes the tabs a moment from now; further changes until then are written with them.
    public func scheduleSave() {
        guard store != nil, saveTask == nil else { return }
        let delay = UInt64(max(0, saveDelay) * 1e9)
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else { return }
            self?.saveTask = nil
            self?.saveNow()
        }
    }

    public func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        guard let store, let storeKey else { return }
        store.save(persisted, as: storeKey)
    }
}
