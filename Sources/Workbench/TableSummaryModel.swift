// The summary of one table or view, which a click in the sidebar shows: what it is, its
// columns with a profile of each, its first rows and its definition. Every part is asked of
// the engine on a session of the summary's own (never a query tab's), fills in as it arrives
// and is dropped when another object is chosen. What reads rows goes through the live
// preview's rules (`Session.preview`: capped, read-only, nothing of a server's without the
// person's word), so a click is as safe as typing; what the rules refuse is said ("Not
// previewed") with a Run button, which is the asking. Nothing here is kept: not in the stack
// of results, not in the store, not with the tabs.
import DuckDBEngine
import Foundation

/// The table or view a summary is about, as the catalog has it.
public struct TableSummaryTarget: Equatable, Sendable {
    /// Database, schema, name.
    public var path: [String]
    public var kind: CatalogTable.Kind
    public var columns: [CatalogColumn]
    /// DuckDB's estimate; `nil` for views.
    public var estimatedRowCount: Int?
    public var isMainDatabase: Bool
    /// The file or URL of its database; `nil` in memory.
    public var databasePath: String?
    /// What COMMENT ON said about it (the columns carry their own).
    public var comment: String?

    public init(path: [String], kind: CatalogTable.Kind, columns: [CatalogColumn], estimatedRowCount: Int? = nil, isMainDatabase: Bool = true, databasePath: String? = nil,
                comment: String? = nil) {
        self.comment = comment
        self.path = path
        self.kind = kind
        self.columns = columns
        self.estimatedRowCount = estimatedRowCount
        self.isMainDatabase = isMainDatabase
        self.databasePath = databasePath
    }

    public var name: String { path.last ?? "" }
    /// "schema.table" in the window's own database, "database.schema.table" in an attached one.
    public var qualifiedName: String { (isMainDatabase ? Array(path.dropFirst()) : path).joined(separator: ".") }
    /// The database is read over the network (attached from a URL): what is read of it is kept small.
    public var isRemote: Bool { databasePath?.contains("://") ?? false }

    /// The name in full, for the summary's own session (which uses no database of its own choosing).
    public func fullSQLName(syntax: SQLSyntax?) -> String { path.map { SQLText.quoted($0, syntax: syntax) }.joined(separator: ".") }
    /// The name as a new query tab writes it (`SQLText.qualified`).
    public func sqlName(syntax: SQLSyntax?) -> String {
        guard path.count == 3 else { return fullSQLName(syntax: syntax) }
        return SQLText.qualified(database: path[0], isMainDatabase: isMainDatabase, schema: path[1], table: path[2], syntax: syntax)
    }

    public static func find(_ path: [String], in snapshot: CatalogSnapshot) -> TableSummaryTarget? {
        guard path.count == 3, let database = snapshot.databases.first(where: { $0.name == path[0] }),
              let table = database.schemas.first(where: { $0.name == path[1] })?.tables.first(where: { $0.name == path[2] }) else { return nil }
        return TableSummaryTarget(path: path, kind: table.kind, columns: table.columns, estimatedRowCount: table.estimatedRowCount,
                                  isMainDatabase: database.isMain, databasePath: database.path, comment: table.comment)
    }
}

@MainActor
public final class TableSummaryModel {
    public enum SectionState: Equatable, Sendable {
        case idle
        case loading
        case ready
        /// The preview's rules did not let it be read (why, in a line): the Run button asks.
        case notPreviewed(String)
        case failed(String)
    }

    public enum RowCount: Equatable, Sendable {
        case unknown
        /// The catalog's estimate.
        case estimate(Int)
        /// `count(*)` is being asked; the estimate meanwhile.
        case counting(estimate: Int?)
        case exact(Int)
    }

    /// The rows the grid shows.
    public static let rowLimit = 100
    /// Up to this many rows a table is profiled whole.
    public static let wholeTableLimit = 200_000
    /// The sample of a larger one.
    public static let sampleSize = 100_000
    /// What an explicit Run profiles of an object the preview's rules refuse.
    public static let consentedProfileRows = 10_000

    /// The window's rules for previews (remote ones on, asked for, or off); the row limit and
    /// the time are the summary's own.
    public var policy = PreviewPolicy.standard
    public var rowsBudget: TimeInterval = 2
    public var profileBudget: TimeInterval = 3
    public var countBudget: TimeInterval = 5
    /// Called on the main actor after every change.
    public var onChange: (() -> Void)?

    public private(set) var target: TableSummaryTarget?
    public private(set) var rowsState = SectionState.idle
    public private(set) var profileState = SectionState.idle
    public private(set) var definitionState = SectionState.idle
    /// The first rows, for the grid.
    public private(set) var rows: ResultSlot?
    /// The profile of the columns: the Column Explorer's statistics, on `profileBasis`.
    public let statistics = StatisticsModel()
    /// "all 900 rows", "sample of 100,000 of 22,000,000 rows", "first 100 rows".
    public private(set) var profileBasis = ""
    public private(set) var rowCount = RowCount.unknown
    public private(set) var definition: String?
    /// False when the definition is only the columns as the catalog lists them.
    public private(set) var definitionIsDuckDBs = false
    /// The number of distinct values of each column, counted (by column name): there when the
    /// profile is of the whole table; else the profile's own number stands, which is an estimate.
    public private(set) var exactDistinct: [String: Int] = [:]
    /// How often a summary was loaded (for tests of the debouncing and the cancelling).
    public private(set) var loads = 0

    public var comment: String? { target?.comment }
    public func comment(ofColumn name: String) -> String? { target?.columns.first { $0.name == name }?.comment }
    public var isLoading: Bool { task != nil }

    private var instance: Instance?
    private var syntax: SQLSyntax?
    private var session: Session?
    private var generation = 0
    private var task: Task<Void, Never>?
    private var owned: [ResultHandle] = []

    public init() {
        statistics.onChange = { [weak self] in self?.onChange?() }
    }

    /// The instance the summaries are read from (`nil`: the database is closed; what was shown goes).
    public func attach(_ new: Instance?, syntax: SQLSyntax?) {
        guard new !== instance else { return }
        show(nil)
        session?.close()
        session = nil
        instance = new
        self.syntax = syntax
    }

    // MARK: showing

    /// The object to summarize (`nil`: none). What was being read for the one before is
    /// interrupted and let go of. The same object again changes nothing.
    public func show(_ new: TableSummaryTarget?) {
        if new == target, new != nil { return }
        drop()
        target = new
        guard let new else { onChange?(); return }
        load(new, explicit: false)
    }

    /// The catalog was read again and the object is still there: what changed of it that needs
    /// no reading (a comment, the estimate of its rows) is shown as it is now; other columns
    /// or another kind are read anew.
    public func update(_ new: TableSummaryTarget) {
        guard let old = target, old != new else { return }
        func shape(_ target: TableSummaryTarget) -> [String] { target.path + [target.kind.rawValue] + target.columns.flatMap { [$0.name, $0.typeName] } }
        guard shape(old) == shape(new) else { show(new); return }
        target = new
        onChange?()
    }

    /// Reads everything again (the table's rows have changed, or its columns).
    public func reload() {
        guard let target else { return }
        drop()
        load(target, explicit: false)
    }

    /// The Run button of a part that was not previewed: the person asks for this object's
    /// rows, so they are read by a run (a hundred for the grid, some thousands for the profile).
    public func runAnyway() {
        guard let target else { return }
        drop()
        load(target, explicit: true)
    }

    public func waitUntilLoaded() async {
        while let task { await task.value; if task == self.task { break } }
    }

    private func drop() {
        generation += 1
        task?.cancel()
        task = nil
        session?.interrupt()
        statistics.isActive = false
        statistics.show(nil)
        for handle in owned { handle.dispose() }
        owned = []
        rows = nil
        rowsState = .idle
        profileState = .idle
        definitionState = .idle
        profileBasis = ""
        rowCount = .unknown
        definition = nil
        definitionIsDuckDBs = false
        exactDistinct = [:]
    }

    private enum Answer {
        case result(ResultHandle)
        case refused(PreviewRefusal)
        case paused
        case failed(String)
        case interrupted
    }

    /// One statement on the summary's session: by the preview (its rules, `limit` rows,
    /// `budget` seconds), or with the person's word by a run.
    private nonisolated static func ask(_ session: Session, _ sql: String, policy: PreviewPolicy, limit: Int, budget: TimeInterval, explicit: Bool) async -> Answer {
        if explicit {
            switch await session.run(sql, onProgress: nil).status {
            case .result(let handle): return .result(handle)
            case .failed(let error): return .failed(error.message)
            case .interrupted: return .interrupted
            case .rowsChanged, .done: return .failed("The statement returned no rows.")
            }
        }
        var policy = policy
        policy.rowLimit = limit
        policy.timeBudget = budget
        policy.remoteTimeBudget = max(policy.remoteTimeBudget, budget)
        switch await session.preview(sql, policy: policy) {
        case .result(let handle): return .result(handle)
        case .paused: return .paused
        case .failed(let error): return .failed(error.message)
        case .notPreviewable(let refusal): return .refused(refusal)
        case .interrupted: return .interrupted
        }
    }

    static func reason(_ refusal: PreviewRefusal) -> String {
        Words.refusal(refusal).replacingOccurrences(of: " ⌘↩ to run", with: "")
    }

    private func load(_ target: TableSummaryTarget, explicit: Bool) {
        loads += 1
        let generation = self.generation
        rowCount = target.estimatedRowCount.map { .estimate($0) } ?? .unknown
        guard let instance else {
            onChange?()
            return
        }
        if session == nil { session = try? instance.newSession() }
        guard let session else {
            rowsState = .failed("The database is closed.")
            onChange?()
            return
        }
        rowsState = .loading
        profileState = .loading
        definitionState = .loading
        onChange?()
        let syntax = self.syntax, policy = self.policy
        let name = target.fullSQLName(syntax: syntax)
        task = Task { [weak self] in
            @MainActor func alive() -> Bool { self?.generation == generation && !Task.isCancelled }
            defer { if let self, self.generation == generation { self.task = nil; self.onChange?() } }

            // The definition: DuckDB's own text when it has one.
            let ddl = target.path.count == 3 ? try? await instance.catalog.definition(database: target.path[0], schema: target.path[1], name: target.path[2]) : nil
            guard let self, alive() else { return }
            self.definition = ddl ?? SQLText.definition(of: CatalogTable(name: target.name, kind: target.kind, columns: target.columns), named: target.sqlName(syntax: syntax), syntax: syntax)
            self.definitionIsDuckDBs = ddl != nil
            self.definitionState = .ready
            self.onChange?()

            // The first rows.
            let first = await Self.ask(session, explicit ? "FROM \(name) LIMIT \(Self.rowLimit)" : "FROM \(name)", policy: policy,
                                       limit: Self.rowLimit, budget: self.rowsBudget, explicit: explicit)
            guard alive() else { if case .result(let handle) = first { handle.dispose() }; return }
            let firstRows: ResultHandle
            switch first {
            case .result(let handle):
                self.owned.append(handle)
                self.rows = ResultSlot(handle)
                self.rowsState = .ready
                firstRows = handle
            case .refused(let refusal):
                self.rowsState = .notPreviewed(Self.reason(refusal))
                self.profileState = self.rowsState
                return
            case .paused:
                self.rowsState = .notPreviewed("Not previewed: reading the first rows took longer than \(String(format: "%g", self.rowsBudget)) s.")
                self.profileState = self.rowsState
                return
            case .failed(let message):
                self.rowsState = .failed(message)
                self.profileState = .failed(message)
                return
            case .interrupted:
                return
            }
            self.onChange?()

            // How many rows there are: of a table, which knows (a view would have to be run).
            if target.kind == .table, explicit || !target.isRemote {
                self.rowCount = .counting(estimate: target.estimatedRowCount)
                self.onChange?()
                let counted = await Self.ask(session, "SELECT count(*) AS summary_row_count FROM \(name)", policy: policy, limit: 1, budget: self.countBudget, explicit: explicit)
                var exact: Int?
                if case .result(let handle) = counted {
                    if handle.columns.map(\.name) == ["summary_row_count"], handle.rowCount == 1, let page = try? await handle.page(offset: 0, count: 1) {
                        exact = page.text(row: 0, column: 0).flatMap { Int($0) }
                    }
                    handle.dispose()
                }
                guard alive() else { return }
                self.rowCount = exact.map { .exact($0) } ?? target.estimatedRowCount.map { .estimate($0) } ?? .unknown
                self.onChange?()
            } else if firstRows.isComplete, !explicit || firstRows.rowCount < Self.rowLimit {
                // (A view of at most a hundred rows has said how many it has.)
                self.rowCount = .exact(firstRows.rowCount)
            }

            // The profile: of the whole table when that is cheap, else of a sample, else of the first rows.
            var known: Int?
            if case .exact(let count) = self.rowCount { known = count }
            let total = known ?? target.estimatedRowCount
            var basis: (handle: ResultHandle, words: String)?
            func words(_ handle: ResultHandle) -> String {
                handle.isComplete ? "all \(Words.rows(handle.rowCount))" : "first \(Words.rows(handle.rowCount))"
            }
            @MainActor func take(_ answer: Answer) -> ResultHandle? {
                guard case .result(let handle) = answer else { return nil }
                guard alive() else { handle.dispose(); return nil }
                self.owned.append(handle)
                return handle
            }
            if explicit {
                if firstRows.rowCount < Self.rowLimit {
                    basis = (firstRows, "all \(Words.rows(firstRows.rowCount))")
                } else if let handle = take(await Self.ask(session, "FROM \(name) LIMIT \(Self.consentedProfileRows)", policy: policy, limit: 0, budget: 0, explicit: true)) {
                    basis = (handle, handle.rowCount < Self.consentedProfileRows ? "all \(Words.rows(handle.rowCount))" : "first \(Words.rows(handle.rowCount))")
                } else {
                    basis = (firstRows, "first \(Words.rows(firstRows.rowCount))")
                }
            } else if firstRows.isComplete || target.isRemote {
                basis = (firstRows, words(firstRows))
            } else {
                if let total, total > Self.wholeTableLimit {
                    if let handle = take(await Self.ask(session, "FROM \(name) USING SAMPLE reservoir(\(Self.sampleSize) ROWS)", policy: policy,
                                                         limit: Self.sampleSize, budget: self.profileBudget, explicit: false)) {
                        basis = (handle, "sample of \(Words.count(handle.rowCount)) of \(known == nil ? "about " : "")\(Words.rows(total))")
                    } else if alive(), let handle = take(await Self.ask(session, "FROM \(name)", policy: policy, limit: Self.sampleSize, budget: self.profileBudget, explicit: false)) {
                        basis = (handle, words(handle))
                    }
                } else if let handle = take(await Self.ask(session, "FROM \(name)", policy: policy, limit: Self.wholeTableLimit, budget: self.profileBudget, explicit: false)) {
                    basis = (handle, words(handle))
                }
            }
            guard alive() else { return }
            // (What could not be had in its time: the rows that are there.)
            let chosen = basis ?? (firstRows, words(firstRows))
            // (A view that was read whole for its profile has said how many rows it has.)
            if known == nil, !explicit, chosen.handle.isComplete, chosen.words.hasPrefix("all ") { self.rowCount = .exact(chosen.handle.rowCount) }
            self.profileBasis = chosen.words
            self.profileState = .ready
            self.statistics.show(chosen.handle)
            self.statistics.visibleColumns = 0..<min(target.columns.count, 400)
            self.statistics.isActive = true
            self.onChange?()

            // Read whole, the distinct values are counted and not estimated (the estimate was 894 of 900).
            guard !explicit, chosen.handle.isComplete, chosen.words.hasPrefix("all "), !target.columns.isEmpty else { return }
            let counts = target.columns.enumerated().map { "count(DISTINCT \(SQLText.quoted($1.name, syntax: syntax))) AS summary_distinct_\($0)" }
            if case .result(let handle) = await Self.ask(session, "SELECT \(counts.joined(separator: ", ")) FROM \(name)", policy: policy, limit: 1, budget: self.profileBudget, explicit: false) {
                defer { handle.dispose() }
                guard alive(), handle.rowCount == 1, handle.columns.map(\.name) == target.columns.indices.map({ "summary_distinct_\($0)" }),
                      let page = try? await handle.page(offset: 0, count: 1), alive() else { return }
                for (index, column) in target.columns.enumerated() {
                    if let count = page.text(row: 0, column: index).flatMap({ Int($0) }) { self.exactDistinct[column.name] = count }
                }
            }
        }
    }

}

// MARK: - the window's one transient tab

/// The rule of the summary's tab, with the window's tabs: there is at most one; the next
/// object clicked takes it over; it is never written with the tabs, has no session of a query
/// tab's and leaves the editors' texts alone; "Keep" makes a query tab of it.
extension DatabaseWindowModel {
    /// A click on a table or view: its summary in the transient tab, in front.
    @discardableResult
    public func showSummary(of path: [String]) -> Bool {
        pendingSummary?.cancel()
        pendingSummary = nil
        guard phase == .open, let target = TableSummaryTarget.find(path, in: catalog) else { return false }
        let changed = summaryTab != target || !isSummarySelected
        summaryTab = target
        isSummarySelected = true
        summary.show(target)
        if changed { onTabsChange?() }
        return true
    }

    /// The selection in the sidebar moved by the arrow keys: the summary follows once they
    /// rest for `delay` seconds, so that holding a key down reads nothing on the way.
    public func showSummary(of path: [String], after delay: TimeInterval) {
        pendingSummary?.cancel()
        pendingSummary = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1e9))
            guard !Task.isCancelled, let self else { return }
            self.showSummary(of: path)
        }
    }

    public func waitForPendingSummary() async {
        while let task = pendingSummary { await task.value; if task == pendingSummary { pendingSummary = nil } }
    }

    /// A query tab on a table or view (a double click or Return in the sidebar, "Query"): its
    /// transient tab, if it is the one, becomes that tab.
    @discardableResult
    public func openQuery(onObject path: [String], keeping: Bool = true) -> QueryTabModel? {
        guard let target = TableSummaryTarget.find(path, in: catalog) else { return nil }
        if keeping, summaryTab?.path == path { return keepSummary() }
        return newTab(showing: summaryQuery(target), title: target.name, .preview(orRunAfter: 1.2))
    }

    /// The transient tab comes to the front (a click on it).
    public func selectSummary() {
        guard summaryTab != nil, !isSummarySelected else { return }
        isSummarySelected = true
        onTabsChange?()
    }

    /// The transient tab goes; the query tab that was in front before is in front again.
    public func closeSummary() {
        guard summaryTab != nil else { return }
        summaryTab = nil
        isSummarySelected = false
        summary.show(nil)
        onTabsChange?()
    }

    /// The statement a query tab on the object begins with.
    public func summaryQuery(_ target: TableSummaryTarget) -> String { "FROM \(target.sqlName(syntax: engine.syntax));" }

    /// "Keep", or a double click on the transient tab: a normal query tab with `FROM schema.table`
    /// takes its place, showing its rows.
    @discardableResult
    public func keepSummary() -> QueryTabModel? {
        guard let target = summaryTab else { return nil }
        summaryTab = nil
        isSummarySelected = false
        summary.show(nil)
        return newTab(showing: summaryQuery(target), title: target.name, .preview(orRunAfter: 1.2))
    }

    /// The catalog was read again: an object that is gone takes its summary with it, one
    /// whose columns changed is read again.
    func reviewSummary() {
        guard let shown = summaryTab else { return }
        guard let now = TableSummaryTarget.find(shown.path, in: catalog) else { closeSummary(); return }
        guard now != shown else { return }
        summaryTab = now
        summary.update(now)
    }
}
