// The stack of a query tab's previous results. The shell is linear: a result scrolls away
// and has to be asked for again. Here every explicit run (each statement of it) leaves an
// entry that can be clicked to see its rows again at once, without running anything; a live
// preview leaves one only when it is kept on purpose ("Keep Result"). Errors are entries too.
//
// The rows stay in the engine's result store for as long as an entry holds its handle, so the
// entries of a window share a budget (`ResultBudget`): over it, the unpinned entries that were
// looked at longest ago give their rows back and stay in the list as expired stubs, with
// their SQL, to be run again. Nothing survives the instance: results are gone when the window
// closes or hands its database to the terminal; the list of SQL is not kept across launches
// in this version (the tabs' texts are).
import DuckDBEngine
import Foundation

/// How much room a result takes. The contract has no size for a `ResultHandle` yet; until it
/// has, an estimate from the shape of the result stands in, behind this protocol.
public protocol ResultSizing: Sendable {
    func approximateBytes(of handle: ResultHandle) -> Int
}

/// Rows times columns times an average cell: 24 bytes, which is close for the mixed results
/// that were measured (numbers are smaller, text is larger).
public struct EstimatedResultSizing: ResultSizing {
    public var bytesPerCell: Int
    public init(bytesPerCell: Int = 24) {
        self.bytesPerCell = bytesPerCell
    }
    public func approximateBytes(of handle: ResultHandle) -> Int {
        handle.rowCount * max(1, handle.columns.count) * bytesPerCell
    }
}

@MainActor
public final class ResultEntry {
    public enum Content {
        case rows(ResultSlot)
        /// "42 rows inserted", "Table created", "Cancelled".
        case message(String)
        case failed(SQLError)
        /// The rows were given back to stay within the budget: the SQL is still here.
        case expired
    }
    public enum Origin: Sendable { case run, preview }

    public let id = UUID()
    /// The exact text of the statement.
    public let sql: String
    public let kind: StatementKind
    public let origin: Origin
    public let date: Date
    public let elapsed: TimeInterval
    public internal(set) var content: Content
    public internal(set) var isPinned = false
    public let trace: ExecutionTrace?
    /// The shape of the result, kept after the rows have expired.
    public let rowCount: Int
    public let columnCount: Int
    public let isComplete: Bool
    public internal(set) var bytes: Int
    /// A counter that rises with every look at any entry: the smallest is the stalest.
    internal(set) var lastViewed = 0
    /// The entry's name in the persistent result store, when its rows are kept there.
    public internal(set) var persistedID: String?
    /// The entry was brought back from the store at launch: it is shown dated, never as fresh.
    public internal(set) var isFromPreviousSession = false
    /// The order as the store has it (written again only when it changes).
    var storedView: PersistedResultView?
    /// The order of rows that are not here now (a stub left by a visit to the terminal): put
    /// back when the rows are.
    var expiredView: PersistedResultView?

    init(sql: String, kind: StatementKind, origin: Origin, date: Date, elapsed: TimeInterval, content: Content, trace: ExecutionTrace?, bytes: Int,
         shape: (rows: Int, columns: Int, isComplete: Bool)? = nil) {
        self.sql = sql
        self.kind = kind
        self.origin = origin
        self.date = date
        self.elapsed = elapsed
        self.content = content
        self.trace = trace
        self.bytes = bytes
        if case .rows(let slot) = content {
            rowCount = slot.base.rowCount
            columnCount = slot.base.columns.count
            isComplete = slot.base.isComplete
        } else {
            rowCount = shape?.rows ?? 0
            columnCount = shape?.columns ?? 0
            isComplete = shape?.isComplete ?? true
        }
    }

    public var slot: ResultSlot? {
        if case .rows(let slot) = content { return slot }
        return nil
    }

    public var isExpired: Bool {
        if case .expired = content { return true }
        return false
    }

    public var isError: Bool {
        if case .failed = content { return true }
        return false
    }

    /// A few words for the card: what the statement is and what it is about ("SELECT orders",
    /// "INSERT notes", "CREATE trips"), else its beginning.
    /// (Worked out once: it reads the whole statement, and the strip asks for it at every change of the tab.)
    public private(set) lazy var title: String = ResultEntry.title(for: sql)

    /// "1.2M rows", "42 rows inserted", "error", "expired".
    public var summary: String {
        switch content {
        case .rows: return (isComplete ? "" : "first ") + Words.compact(rowCount) + (rowCount == 1 ? " row" : " rows")
        case .message(let text): return text
        case .failed: return "error"
        case .expired: return rowCount > 0 ? "\(Words.compact(rowCount)) rows, expired" : "expired"
        }
    }

    public static func title(for sql: String) -> String {
        // A leading comment "-- title: Revenue by country" names the result.
        for line in sql.split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("--") else { break }
            let comment = text.dropFirst(2).trimmingCharacters(in: .whitespaces)
            if comment.lowercased().hasPrefix("title:") {
                let title = comment.dropFirst(6).trimmingCharacters(in: .whitespaces)
                if !title.isEmpty { return String(title.prefix(40)) }
            }
        }
        // Other comment lines do not name the statement.
        let code = sql.split(whereSeparator: \.isNewline).filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("--") }.joined(separator: " ")
        let words = code.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "_" || $0 == ".") }).map(String.init)
        guard let verb = words.first?.uppercased() else { return "Statement" }
        let markers: Set<String> = ["from", "into", "update", "table", "view", "summarize", "describe"]
        let fillers: Set<String> = ["if", "not", "exists", "or", "replace", "select", "as", "temp", "temporary"]
        for (index, word) in words.enumerated() where markers.contains(word.lowercased()) {
            if let object = words[(index + 1)...].first(where: { !fillers.contains($0.lowercased()) && !markers.contains($0.lowercased()) }) {
                return "\(verb) \(object)"
            }
        }
        return String(code.trimmingCharacters(in: .whitespaces).prefix(28))
    }
}

/// The engine's own figure for a result (its rows in the result store), with the estimate for
/// handles that have none.
public struct EngineResultSizing: ResultSizing {
    public init() {}
    public func approximateBytes(of handle: ResultHandle) -> Int {
        let size = handle.approximateByteSize
        return size > 0 ? size : EstimatedResultSizing().approximateBytes(of: handle)
    }
}

/// The budget of a window's kept results, shared by the histories of its tabs.
@MainActor
public final class ResultBudget {
    /// Bytes all kept results together may take; `nil` is unlimited.
    public var limit: Int? { didSet { enforce() } }
    public var entriesPerTab: Int
    public var sizing: ResultSizing
    private var histories: [WeakHistory] = []
    private struct WeakHistory { weak var history: ResultHistory? }
    private var clock = 0

    public init(limit: Int? = 1 << 30, entriesPerTab: Int = 50, sizing: ResultSizing = EngineResultSizing()) {
        self.limit = limit
        self.entriesPerTab = entriesPerTab
        self.sizing = sizing
    }

    func register(_ history: ResultHistory) {
        histories.removeAll { $0.history == nil || $0.history === history }
        histories.append(WeakHistory(history: history))
    }

    func tick() -> Int {
        clock += 1
        return clock
    }

    private var entries: [(ResultHistory, ResultEntry)] {
        histories.compactMap(\.history).flatMap { history in history.entries.map { (history, $0) } }
    }

    /// Bytes of the rows that are held now.
    public var usedBytes: Int {
        entries.reduce(0) { $0 + ($1.1.isExpired ? 0 : $1.1.bytes) }
    }

    /// The pinned results alone are over the budget: nothing can be given back for them, and
    /// the window says so.
    public var pinsExceedLimit: Bool {
        guard let limit else { return false }
        return entries.reduce(0) { $0 + ($1.1.isPinned && !$1.1.isExpired ? $1.1.bytes : 0) } > limit
    }

    /// Gives rows back until the budget holds: unpinned entries, least recently viewed first.
    /// The entry on screen and the newest of each tab are never taken.
    public func enforce() {
        guard let limit else { return }
        var used = usedBytes
        guard used > limit else { return }
        let candidates = entries.filter { history, entry in
            !entry.isPinned && entry.slot != nil && !history.isProtected(entry)
        }.sorted { $0.1.lastViewed < $1.1.lastViewed }
        for (history, entry) in candidates where used > limit {
            used -= entry.bytes
            history.expire(entry)
        }
    }
}

@MainActor
public final class ResultHistory {
    /// Newest first.
    public private(set) var entries: [ResultEntry] = []
    /// The older entry that is on screen; `nil` shows the live result.
    public private(set) var viewed: ResultEntry?
    /// A preview arrived while an older entry was on screen (it did not take the view away).
    public internal(set) var hasNewerPreview = false
    public var onChange: (() -> Void)?
    public private(set) var budget: ResultBudget
    private let now: () -> Date
    /// The time as the history has it (a test gives it a clock of its own).
    var currentDate: Date { now() }
    /// Where kept results outlive the session, if anywhere, and the tab they belong to there.
    public private(set) var persistence: ResultPersisting?
    public private(set) var tabID = UUID()

    public func use(_ persistence: ResultPersisting?, tabID: UUID) {
        self.persistence = persistence
        self.tabID = tabID
    }

    private func clientInfo(for entry: ResultEntry) -> ResultClientInfo {
        ResultClientInfo(tabID: tabID, isPinned: entry.isPinned, isPreview: entry.origin == .preview, order: entry.lastViewed, view: entry.slot?.persistedView ?? entry.expiredView)
    }

    /// The tab's hook for a slot the history makes itself (a kept result that comes back).
    public var prepare: ((ResultSlot) -> Void)?

    /// The order of a result changed: when it is a kept one, the store hears of it, so that
    /// the result comes back as it was looked at.
    func viewChanged(of slot: ResultSlot) {
        guard !slot.isSorting, let entry = entries.first(where: { $0.slot === slot }) else { return }
        writeView(of: entry)
    }

    private func writeView(of entry: ResultEntry) {
        guard let id = entry.persistedID else { return }
        let info = clientInfo(for: entry)
        guard info.view != entry.storedView else { return }
        entry.storedView = info.view
        persistence?.update(clientInfo: info, for: id)
    }

    /// The window closes or the app quits: the order of every kept result as it was asked
    /// for goes to the store now, also one the engine is still sorting (the rows are not
    /// needed to keep the wish). The caller then waits for the store (`ResultPersisting.settle`).
    public func writeViews() {
        for entry in entries where entry.slot != nil { writeView(of: entry) }
    }

    public init(budget: ResultBudget? = nil, now: @escaping () -> Date = Date.init) {
        let budget = budget ?? ResultBudget()
        self.budget = budget
        self.now = now
        budget.register(self)
    }

    /// The window's shared budget takes the place of the tab's own.
    public func use(_ budget: ResultBudget) {
        self.budget = budget
        budget.register(self)
    }

    /// Whether the tab shows this result now or can show it without asking the history: the
    /// live preview, and every statement of the run whose statements can be stepped through.
    /// Such rows are never given back, whatever the budget or the count says, and never
    /// disposed of by Clear or Remove: a grid on screen must stay a grid that scrolls.
    public var isShown: ((ResultSlot) -> Bool)?

    func isProtected(_ entry: ResultEntry) -> Bool {
        entry === viewed || entry === entries.first || entry.slot.map { isShown?($0) ?? false } == true
    }

    public func owns(_ slot: ResultSlot) -> Bool {
        entries.contains { $0.slot === slot }
    }

    /// Adds the newest entry. The budget and the count limit are applied afterwards.
    @discardableResult
    func add(sql: String, kind: StatementKind, origin: ResultEntry.Origin, elapsed: TimeInterval, content: ResultEntry.Content, trace: ExecutionTrace?, pinned: Bool = false) -> ResultEntry {
        var bytes = 0
        if case .rows(let slot) = content { bytes = budget.sizing.approximateBytes(of: slot.base) }
        let entry = ResultEntry(sql: sql, kind: kind, origin: origin, date: now(), elapsed: elapsed, content: content, trace: trace, bytes: bytes)
        entry.isPinned = pinned && canPin
        entry.lastViewed = budget.tick()
        if let slot = entry.slot {
            entry.persistedID = persistence?.keep(slot.base, sql: sql, date: entry.date, elapsed: elapsed, clientInfo: clientInfo(for: entry))
        }
        entries.insert(entry, at: 0)
        trim()
        budget.enforce()
        onChange?()
        return entry
    }

    /// At most `entriesPerTab`: the oldest go first, expired stubs before live ones, one that is looked at after
    /// those; a pinned one is not taken (there are never so many of them that one would have to go).
    private func trim() {
        while entries.count > max(1, budget.entriesPerTab) {
            // (A pinned one never, while there is another: `pinLimit` sees to it that there is. The newest never.)
            let index = entries.lastIndex { $0.isExpired && !$0.isPinned && !isProtected($0) } ?? entries.lastIndex { !$0.isPinned && !isProtected($0) }
                ?? entries.lastIndex { !$0.isPinned && $0 !== entries.first } ?? entries.count - 1
            let entry = entries.remove(at: index)
            forget(entry)
            if viewed === entry { viewed = nil }
        }
    }

    /// The rows of an entry are given back, in the store too.
    private func forget(_ entry: ResultEntry) {
        if let slot = entry.slot, isShown?(slot) == true {
            // On screen: the rows stay until the tab lets go of them (`letGo`).
            orphans[ObjectIdentifier(slot)] = entry.persistedID ?? ""
            entry.persistedID = nil
            return
        }
        entry.slot?.dispose()
        if let id = entry.persistedID {
            persistence?.discard(id)
            // A stub whose rows were only let go of (the terminal has the database): should the
            // store still have them when it is read again, they go then.
            if entry.slot == nil { discarded.insert(id) }
        }
        entry.persistedID = nil
    }

    /// Results the history has forgotten while they were on screen, with their names in the store.
    private var orphans: [ObjectIdentifier: String] = [:]
    /// Names of kept results that were removed while their rows could not be reached.
    private var discarded: Set<String> = []

    /// The tab no longer shows a result that the history does not own: its rows go, in the store too.
    func letGo(_ slot: ResultSlot) {
        slot.dispose()
        if let id = orphans.removeValue(forKey: ObjectIdentifier(slot)), !id.isEmpty { persistence?.discard(id) }
    }

    func expire(_ entry: ResultEntry) {
        forget(entry)
        entry.content = .expired
        onChange?()
    }

    // MARK: looking at entries

    /// Shows an entry again (`nil`, or the newest one: back to the live result).
    public func view(_ entry: ResultEntry?) {
        if let entry, entries.contains(where: { $0 === entry }) {
            entry.lastViewed = budget.tick()
            viewed = entry
        } else {
            viewed = nil
            hasNewerPreview = false
        }
        onChange?()
    }

    /// ⌥⌘← and ⌥⌘→: one entry older (+1) or newer (-1). Stepping newer from the newest one
    /// returns to the live result.
    public func step(_ direction: Int) {
        guard !entries.isEmpty else { return }
        guard let viewed, let index = entries.firstIndex(where: { $0 === viewed }) else {
            if direction > 0 { view(entries.first) }
            return
        }
        let next = index + (direction > 0 ? 1 : -1)
        if next < 0 { view(nil) } else if next < entries.count { view(entries[next]) }
    }

    /// How the entry on screen is placed: "Result from 14:02 · 3 runs ago".
    public func marker(for entry: ResultEntry, timeZone: TimeZone = .current) -> String {
        let age = entries.firstIndex { $0 === entry } ?? 0
        let ago = age == 0 ? "the latest" : age == 1 ? "1 result ago" : "\(age) results ago"
        var text = "\(entry.origin == .preview ? "Kept preview" : "Result") from \(ResultHistory.dated(entry.date, now: now(), timeZone: timeZone)) · \(ago)"
        if entry.isFromPreviousSession { text += " · from a previous session" }
        return text
    }

    /// "14:02" today, "yesterday 14:02", "12 Nov 14:02" before that.
    public static func dated(_ date: Date, now: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "HH:mm"
        let time = formatter.string(from: date)
        if calendar.isDate(date, inSameDayAs: now) { return time }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) { return "yesterday \(time)" }
        formatter.dateFormat = "d MMM HH:mm"
        return formatter.string(from: date)
    }

    // MARK: pinning, removing

    /// The most results of this tab that can be pinned: one place stays for the latest result, so that a new
    /// result never takes a pinned one's place.
    public var pinLimit: Int { max(0, max(1, budget.entriesPerTab) - 1) }
    public var canPin: Bool { entries.filter(\.isPinned).count < pinLimit }
    /// What is said when a pin is refused.
    public var pinRefusal: String {
        "This tab has \(pinLimit) pinned result\(pinLimit == 1 ? "" : "s"), the most it keeps beside the latest one. Unpin or remove one to pin another."
    }

    /// False: it was not pinned, because the tab has as many pinned results as it keeps (`pinRefusal` says so).
    @discardableResult
    public func setPinned(_ entry: ResultEntry, _ pinned: Bool) -> Bool {
        if pinned, !entry.isPinned, !canPin { return false }
        entry.isPinned = pinned
        if let id = entry.persistedID { persistence?.update(clientInfo: clientInfo(for: entry), for: id) }
        if !pinned { budget.enforce() }
        onChange?()
        return true
    }

    public func remove(_ entry: ResultEntry) {
        guard let index = entries.firstIndex(where: { $0 === entry }) else { return }
        entries.remove(at: index)
        forget(entry)
        if viewed === entry { viewed = nil }
        onChange?()
    }

    /// "Clear Results": every kept result of the tab goes, in the store too, and only the live
    /// result is left. Pinned ones stay unless `includingPinned`. The rows are gone for good.
    public func clear(includingPinned: Bool = false) {
        let going = entries.filter { includingPinned || !$0.isPinned }
        guard !going.isEmpty else { return }
        for entry in going { forget(entry) }
        entries.removeAll { entry in going.contains { $0 === entry } }
        if let viewed, going.contains(where: { $0 === viewed }) { self.viewed = nil; hasNewerPreview = false }
        onChange?()
    }

    /// The tab is closed for good: its results are disposed of, in the store too.
    public func discardAll() {
        for entry in entries { forget(entry) }
        entries = []
        viewed = nil
        hasNewerPreview = false
        onChange?()
    }

    /// At window open: the results this tab kept in an earlier session, newest first. Entries
    /// whose rows are gone (evicted, the store purged or discarded) come back as expired stubs
    /// with their SQL. Nothing restored is shown by itself: the live result starts empty.
    public func restore(_ records: [PersistedResultRecord]) {
        let mine = records.compactMap { record -> (PersistedResultRecord, ResultClientInfo)? in
            guard let info = record.clientInfo, info.tabID == tabID else { return nil }
            return (record, info)
        }.sorted { $0.0.date > $1.0.date }
        guard !mine.isEmpty else { return }
        for (record, info) in mine {
            if discarded.contains(record.id) {
                record.handle?.dispose()
                persistence?.discard(record.id)
                continue
            }
            if let known = entries.first(where: { $0.persistedID == record.id }) {
                // Back from the terminal: what was only let go of is in the store, and live again.
                if known.isExpired, let handle = record.handle {
                    let slot = ResultSlot(handle)
                    prepare?(slot)
                    known.content = .rows(slot)
                    if let view = known.expiredView ?? info.view { Task { await slot.restore(view) } }
                    known.expiredView = nil
                }
                continue
            }
            let slot = record.handle.map { ResultSlot($0) }
            if let slot { prepare?(slot) }
            let content: ResultEntry.Content = slot.map { .rows($0) } ?? .expired
            let entry = ResultEntry(sql: record.sql, kind: .select, origin: info.isPreview ? .preview : .run, date: record.date, elapsed: record.elapsed,
                                    content: content, trace: nil, bytes: record.bytes, shape: (record.rowCount, record.columnCount, record.isComplete))
            entry.isPinned = info.isPinned
            entry.persistedID = record.handle == nil ? nil : record.id
            entry.isFromPreviousSession = true
            entry.lastViewed = 0
            entry.storedView = info.view
            if let slot, let view = info.view { Task { await slot.restore(view) } } else { entry.expiredView = info.view }
            entries.append(entry)
        }
        discarded = []
        entries.sort { $0.date > $1.date }
        trim()
        budget.enforce()
        onChange?()
    }

    /// An entry of an earlier session that is not from the store (`restore(cards:)`).
    func append(restored entry: ResultEntry) {
        entries.append(entry)
        entries.sort { $0.date > $1.date }
        trim()
        onChange?()
    }

    /// The session is going away (the tab or the window closes, the terminal takes the
    /// database): every handle is disposed of. With `keepSQL` the entries stay as expired stubs.
    public func releaseAll(keepSQL: Bool) {
        for entry in entries {
            // A result that is kept in the store is only let go of: disposing would remove it for good.
            if entry.persistedID == nil { entry.slot?.dispose() }
            if keepSQL, !entry.isError, entry.slot != nil || entry.isExpired {
                if let view = entry.slot?.persistedView { entry.expiredView = view }
                entry.content = .expired
            }
        }
        if !keepSQL { entries = [] }
        viewed = nil
        hasNewerPreview = false
        onChange?()
    }
}

// MARK: - what a run left that has no rows

/// The card of a run that left no rows: an error, "42 rows changed", "Cancelled". It is in no result store (that
/// keeps rows); the tab keeps it with its text, so that the strip comes back whole: a failed statement beside
/// the results around it, with its words. A build that does not know the field leaves it out.
public struct PersistedCard: Codable, Equatable, Sendable {
    public var sql: String
    /// The statement's kind by its name ("select", "create", ...; `PersistedCard.kind(named:)`).
    public var kind: String
    /// Seconds since 1970, with their fraction: cards of one run are in their order.
    public var at: Double
    public var elapsed: Double
    /// "42 rows changed"; `nil` for an error.
    public var message: String?
    public var error: PersistedError?
    public var isPinned: Bool?

    /// An error as it was shown: DuckDB's words, the place, what it proposes, and which of the usual causes it is.
    public struct PersistedError: Codable, Equatable, Sendable {
        public var kind: String
        public var type: String
        public var subtype: String?
        public var message: String
        public var location: Int?
        public var length: Int?
        public var missingExtension: String?
        /// The cause by its name, and what it names (`cause(_:)`); `nil` for none of the usual ones.
        public var cause: [String]?
        public var name: String?
        public var candidates: [String]?
        public var lineContext: String?

        init(_ error: SQLError) {
            kind = error.kind.rawValue
            type = error.type
            subtype = error.subtype
            message = error.message
            location = error.range?.lowerBound
            length = error.range?.count
            missingExtension = error.missingExtension
            switch error.cause {
            case .fileNotFound(let path): cause = ["fileNotFound", path]
            case .noFilesMatch(let pattern): cause = ["noFilesMatch", pattern]
            case .permissionDenied(let path): cause = ["permissionDenied", path]
            case .missingExtension(let name): cause = ["missingExtension", name]
            case .fileTooLargeToRead(let path, let size, let limit): cause = ["fileTooLargeToRead", path, String(size), String(limit)]
            case .fileSizeUnknown(let location): cause = ["fileSizeUnknown", location]
            case .other: cause = nil
            }
            name = error.name
            candidates = error.candidates.isEmpty ? nil : error.candidates
            lineContext = error.lineContext
        }

        var error: SQLError {
            var read: SQLError.Cause = .other
            if let cause, let first = cause.first {
                let rest = Array(cause.dropFirst())
                switch (first, rest.count) {
                case ("fileNotFound", 1): read = .fileNotFound(rest[0])
                case ("noFilesMatch", 1): read = .noFilesMatch(rest[0])
                case ("permissionDenied", 1): read = .permissionDenied(rest[0])
                case ("missingExtension", 1): read = .missingExtension(rest[0])
                case ("fileTooLargeToRead", 3): read = .fileTooLargeToRead(path: rest[0], size: Int(rest[1]) ?? 0, limit: Int(rest[2]) ?? 0)
                case ("fileSizeUnknown", 1): read = .fileSizeUnknown(location: rest[0])
                default: break
                }
            }
            let range: UTF16Range? = location.flatMap { start in length.map { start..<(start + max(0, $0)) } }
            return SQLError(kind: SQLError.Kind(rawValue: kind) ?? .other, type: type, subtype: subtype, message: message, range: range,
                            missingExtension: missingExtension, cause: read, name: name, candidates: candidates ?? [], lineContext: lineContext)
        }
    }

    private static let kinds: [(String, StatementKind)] = [
        ("select", .select), ("insert", .insert), ("update", .update), ("delete", .delete), ("merge", .merge), ("create", .create), ("drop", .drop),
        ("alter", .alter), ("copy", .copy), ("export", .export), ("attach", .attach), ("detach", .detach), ("set", .set), ("pragma", .pragma), ("call", .call),
        ("explain", .explain), ("transaction", .transaction), ("load", .load), ("updateExtensions", .updateExtensions), ("prepare", .prepare),
        ("execute", .execute), ("vacuum", .vacuum), ("analyze", .analyze), ("multi", .multi), ("invalid", .invalid)]
    static func name(of kind: StatementKind) -> String {
        if case .other(let word) = kind { return "other:" + word }
        return kinds.first { $0.1 == kind }?.0 ?? "other:"
    }
    static func kind(named name: String) -> StatementKind {
        if name.hasPrefix("other:") { return .other(String(name.dropFirst(6))) }
        return kinds.first { $0.0 == name }?.1 ?? .other("")
    }
}

extension ResultHistory {
    /// The cards of runs that left no rows, newest first: what the tab writes with its text.
    public var cards: [PersistedCard] {
        entries.compactMap { entry in
            guard entry.origin == .run else { return nil }
            var card = PersistedCard(sql: entry.sql, kind: PersistedCard.name(of: entry.kind), at: entry.date.timeIntervalSince1970, elapsed: entry.elapsed)
            switch entry.content {
            case .message(let text): card.message = text
            case .failed(let error): card.error = PersistedCard.PersistedError(error)
            case .rows, .expired: return nil
            }
            card.isPinned = entry.isPinned ? true : nil
            return card
        }
    }

    /// At launch: the cards the tab wrote, as entries of an earlier session, in the order of their times with
    /// whatever is there already. (The kept results follow from the store: `restore(_:)` orders them all.)
    public func restore(cards: [PersistedCard]) {
        guard !cards.isEmpty else { return }
        for card in cards {
            let content: ResultEntry.Content
            if let error = card.error { content = .failed(error.error) } else if let message = card.message { content = .message(message) } else { continue }
            let entry = ResultEntry(sql: card.sql, kind: PersistedCard.kind(named: card.kind), origin: .run, date: Date(timeIntervalSince1970: card.at), elapsed: card.elapsed,
                                    content: content, trace: nil, bytes: 0)
            entry.isPinned = card.isPinned ?? false
            entry.isFromPreviousSession = true
            entry.lastViewed = 0
            append(restored: entry)
        }
    }
}

// MARK: - results that outlive the session

/// What the window keeps with a result in the store: which tab it belongs to and how it is
/// shown there. (The engine's side of a kept result is its rows and what it knows of the
/// statement; this is the client's.)
public struct ResultClientInfo: Codable, Equatable, Sendable {
    public var tabID: UUID
    public var isPinned: Bool
    public var isPreview: Bool
    public var order: Int
    /// The order the result was looked at in; `nil` for its own.
    public var view: PersistedResultView?
    public init(tabID: UUID, isPinned: Bool, isPreview: Bool, order: Int, view: PersistedResultView? = nil) {
        self.tabID = tabID
        self.isPinned = isPinned
        self.isPreview = isPreview
        self.order = order
        self.view = view
    }
}

/// A result as the persistent store gives it back at launch.
public struct PersistedResultRecord {
    public var id: String
    public var sql: String
    public var date: Date
    public var elapsed: TimeInterval
    public var rowCount: Int
    public var columnCount: Int
    public var isComplete: Bool
    public var bytes: Int
    /// The rows; `nil` when only the description is left (evicted, the store discarded).
    public var handle: ResultHandle?
    public var clientInfo: ResultClientInfo?
    public init(id: String, sql: String, date: Date, elapsed: TimeInterval, rowCount: Int, columnCount: Int, isComplete: Bool, bytes: Int,
                handle: ResultHandle?, clientInfo: ResultClientInfo?) {
        self.id = id; self.sql = sql; self.date = date; self.elapsed = elapsed; self.rowCount = rowCount; self.columnCount = columnCount
        self.isComplete = isComplete; self.bytes = bytes; self.handle = handle; self.clientInfo = clientInfo
    }
}

/// Kept results that survive a relaunch. The engine is getting a persistent result store per
/// workspace; until its API is in the contract, the window talks to this protocol (and tests
/// to `InMemoryResultPersistence`). Without one, results live as long as their instance.
@MainActor
public protocol ResultPersisting: AnyObject {
    /// Everything the workspace's store holds.
    func persistedResults() async -> [PersistedResultRecord]
    /// Marks a result to be kept across launches; returns its name in the store.
    func keep(_ handle: ResultHandle, sql: String, date: Date, elapsed: TimeInterval, clientInfo: ResultClientInfo) -> String?
    func update(clientInfo: ResultClientInfo, for id: String)
    /// Removes a result from the store.
    func discard(_ id: String)
    /// Bytes the store takes.
    var totalBytes: Int { get }
    /// "Clear Cached Results…".
    func clear()
    /// Returns when everything that was told to the store is in it (before an instance closes).
    func settle() async
}

public extension ResultPersisting {
    func settle() async {}
}

/// The store as a dictionary, for tests: what was kept can be asked for again as after a
/// relaunch, and a discarded store can be played (`loseRows`).
@MainActor
public final class InMemoryResultPersistence: ResultPersisting {
    public private(set) var records: [String: PersistedResultRecord] = [:]
    private var counter = 0
    private let sizing: ResultSizing
    public init(sizing: ResultSizing = EstimatedResultSizing()) { self.sizing = sizing }

    public func persistedResults() async -> [PersistedResultRecord] { Array(records.values) }

    public func keep(_ handle: ResultHandle, sql: String, date: Date, elapsed: TimeInterval, clientInfo: ResultClientInfo) -> String? {
        counter += 1
        let id = "result-\(counter)"
        records[id] = PersistedResultRecord(id: id, sql: sql, date: date, elapsed: elapsed, rowCount: handle.rowCount, columnCount: handle.columns.count,
                                            isComplete: handle.isComplete, bytes: sizing.approximateBytes(of: handle), handle: handle, clientInfo: clientInfo)
        return id
    }

    public func update(clientInfo: ResultClientInfo, for id: String) { records[id]?.clientInfo = clientInfo }
    public func discard(_ id: String) { records[id] = nil }
    public var totalBytes: Int { records.values.reduce(0) { $0 + ($1.handle == nil ? 0 : $1.bytes) } }
    public func clear() { records = [:] }

    /// The store had to be discarded: the descriptions are left, the rows are not.
    public func loseRows() {
        for id in records.keys { records[id]?.handle = nil }
    }
}

/// Kept results in the engine's persistent result store. What is kept there: the results of
/// explicit runs (they have a `persistentID`); previews do not, so a preview that was pinned
/// lives for the session only. Disposing of a kept result's handle removes it for good, which
/// is how `ResultHistory` forgets one; letting go of the handle keeps it.
@MainActor
public final class InstanceResultPersistence: ResultPersisting {
    private let instance: Instance
    public init(_ instance: Instance) { self.instance = instance }

    public func persistedResults() async -> [PersistedResultRecord] {
        guard let results = try? await instance.persistedResults() else { return [] }
        return results.map { result in
            let info = result.clientInfo.flatMap { try? JSONDecoder().decode(ResultClientInfo.self, from: Data($0.utf8)) }
            return PersistedResultRecord(id: result.id.uuidString, sql: result.statement, date: result.createdAt, elapsed: result.elapsed, rowCount: result.rowCount,
                                         columnCount: result.handle.columns.count, isComplete: result.isComplete, bytes: result.approximateByteSize,
                                         handle: result.handle, clientInfo: info)
        }
    }

    public func keep(_ handle: ResultHandle, sql: String, date: Date, elapsed: TimeInterval, clientInfo: ResultClientInfo) -> String? {
        guard let id = handle.persistentID else { return nil }
        update(clientInfo: clientInfo, for: id.uuidString)
        return id.uuidString
    }

    /// The newest text of each result is written, one after the other and in the order they
    /// were told (two writes for one result never overtake each other); `settle` waits for them.
    public func update(clientInfo: ResultClientInfo, for id: String) {
        guard let uuid = UUID(uuidString: id), let data = try? JSONEncoder().encode(clientInfo), let text = String(data: data, encoding: .utf8) else { return }
        if writes[uuid] == nil { writeOrder.append(uuid) }
        writes[uuid] = text
        guard writing == nil else { return }
        let instance = self.instance
        writing = Task { [weak self] in
            while let self, let next = self.writeOrder.first {
                self.writeOrder.removeFirst()
                guard let text = self.writes.removeValue(forKey: next) else { continue }
                try? await instance.setClientInfo(text, forResult: next)
            }
            self?.writing = nil
        }
    }
    private var writes: [UUID: String] = [:]
    private var writeOrder: [UUID] = []
    private var writing: Task<Void, Never>?

    /// An entry whose handle was disposed of is gone from the store already. One that had only
    /// been let go of (a stub left by a visit to the terminal) is still there: its rows are
    /// asked for again and disposed of, which removes the result for good.
    public func discard(_ id: String) {
        guard let uuid = UUID(uuidString: id) else { return }
        pending.insert(uuid)
        guard discarding == nil else { return }
        let instance = self.instance
        discarding = Task { [weak self] in
            while let self, !self.pending.isEmpty {
                let ids = self.pending
                self.pending = []
                for result in (try? await instance.persistedResults()) ?? [] where ids.contains(result.id) { result.handle.dispose() }
            }
            self?.discarding = nil
        }
    }
    private var pending: Set<UUID> = []
    private var discarding: Task<Void, Never>?
    /// For tests and closing: what was discarded is gone.
    public func settle() async {
        while writing != nil || discarding != nil {
            await writing?.value
            await discarding?.value
        }
    }
    public var totalBytes: Int { instance.resultStoreByteSize }
    public func clear() {}
}
