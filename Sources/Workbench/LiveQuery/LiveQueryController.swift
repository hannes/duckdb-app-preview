// Live querying: the timing. What may run by itself is decided by the engine
// (`Session.preview` with a `PreviewPolicy`); this decides WHEN it is asked, and turns its
// answers into the `PreviewState` the window shows. See ARCHITECTURE.md, "Live querying".
//
// The rules, in the order they are applied when what is to be previewed changes (the
// statement under the cursor, or the part of it that was chosen: a `PreviewRequest`):
//   1. Nothing to preview: `.idle`, at once.
//   2. An explicit run is in flight on the session: nothing happens until it ends.
//   3. The statement is the one that was just run explicitly: nothing (its result is on screen).
//   4. The request is for what the last answer was for (the same statement text; for a part,
//      the same SQL that produces it), and nothing that could change the answer happened
//      since: that answer again, at once, without asking the engine. (The cursor moving
//      inside a statement is the common case: the state does not change at all.)
//   5. Otherwise `.waiting`; the preview that is running is interrupted at once; and when
//      `debounce` seconds have passed without another change the engine is asked.
// An answer that arrives after a newer change is dropped (and its result disposed of).
// A statement that reads remote files (https://, s3://) waits longer, `policy.remoteDebounce`,
// and not at all while the cursor is inside one of its URLs: a half-typed address is never
// asked for. Once a location has been previewed in this tab the instance has it cached, and
// later edits elsewhere in the statement use the short wait again.
// An error that only says that the statement is not finished yet is held back until the
// typing has paused for longer (`ErrorDisplayPolicy`); until then the state stays `.waiting`.
//
// Everything here runs on the main actor; the engine's functions are `async` and do their
// work on the engine's queues. Time comes from outside (`LiveQueryScheduler`, `now`), so the
// tests do not wait.
import Foundation
import DuckDBEngine

/// Something that was scheduled and can be called off.
@MainActor public protocol LiveQueryTimer: AnyObject {
    func cancel()
}

/// Calls back on the main actor after a delay. `MainQueueScheduler` in the app; a hand-driven
/// one in the tests.
@MainActor public protocol LiveQueryScheduler: AnyObject {
    func schedule(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> LiveQueryTimer
}

@MainActor public final class MainQueueScheduler: LiveQueryScheduler {
    private final class Item: LiveQueryTimer {
        var work: DispatchWorkItem?
        func cancel() { work?.cancel(); work = nil }
    }
    public init() {}
    public func schedule(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> LiveQueryTimer {
        let item = Item()
        let work = DispatchWorkItem { MainActor.assumeIsolated { action() } }
        item.work = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        return item
    }
}

@MainActor public final class LiveQueryController {
    /// Called for every change of `state`, on the main actor.
    public var onStateChange: ((PreviewState) -> Void)?
    public private(set) var state: PreviewState = .idle
    /// Called when `target` changed, before the states that belong to the new one.
    public var onTargetChange: ((PreviewTargetInfo?) -> Void)?
    /// What the preview is of: the whole statement, or a part of it. `nil`: nothing.
    public var target: PreviewTargetInfo? { request?.target }

    /// Seconds without a change before the engine is asked.
    public let debounce: TimeInterval
    /// Seconds after which an answer is given up on (`.paused`). The engine ends a preview
    /// after `policy.timeBudget` by itself; this is for a session that is busy with something
    /// the controller was not told of.
    public let stallTimeout: TimeInterval
    public var policy: PreviewPolicy {
        didSet {
            guard policy != oldValue else { return }
            forget()
            restart()
        }
    }
    /// One line about what the controller is doing or waiting for when the state alone does
    /// not say it: "Fetching preview from example.org…" while a first preview of a remote
    /// file is on its way, or that the preview waits for the cursor to leave a URL. `nil`
    /// otherwise.
    public private(set) var activity: String? {
        didSet { if activity != oldValue { onActivityChange?(activity) } }
    }
    public var onActivityChange: ((String?) -> Void)?
    /// The remote locations that were previewed successfully through this controller (in
    /// this tab): the instance has them cached.
    private var previewedRemote = Set<String>()
    /// When errors are shown; see `ErrorDisplayPolicy`.
    public var errorPolicy: ErrorDisplayPolicy
    /// What is previewed for a cursor; see `PreviewTargetStrategy`.
    public var targetStrategy: PreviewTargetStrategy = StatementUnderCursor()

    /// Off: statements are checked (`Session.check`) instead of run.
    public var isLivePreviewEnabled = true {
        didSet {
            guard isLivePreviewEnabled != oldValue else { return }
            forget()
            restart()
        }
    }

    /// An explicit run is in flight on the session. See `QueryEditing.isRunInFlight`.
    public var isRunInFlight = false {
        didSet {
            guard isRunInFlight != oldValue else { return }
            if isRunInFlight {
                // What is on its way is not wanted any more. It is NOT interrupted: by the time
                // `interrupt()` arrived the session could be running the user's statement.
                cancelTimers()
                sequence += 1
                pendingSQL = nil
                activity = nil
                sqlAtRunStart = request.map(key)
            } else {
                // The run may have changed the data and the catalog.
                forget()
                if request.map(key) == sqlAtRunStart {
                    // What is under the cursor is as it was when the run began: the run's
                    // result is what the window shows now. Leave it alone.
                    suppressed = request.map(key)
                    if case .waiting = state { set(.idle) }
                } else {
                    // Typed on while it ran.
                    restart()
                    if request == nil, case .waiting = state { set(.idle) }
                }
                sqlAtRunStart = nil
            }
        }
    }
    private var sqlAtRunStart: String?

    private let syntax: SQLSyntax
    private let scheduler: LiveQueryScheduler
    private let now: () -> TimeInterval
    private var session: Session?

    private var request: PreviewRequest?
    /// The cursor as an offset into the request's statement, when it is in it.
    private var cursor: Int?
    /// Asked for every error before it is reported: a line to say instead (the statement is
    /// not wrong, something it needs has not been run yet; see PendingStatements.swift), or
    /// `nil` for an error that is one. With a line, the state is `.idle` and the line is
    /// `activity`. The error has its range inside the request's statement.
    public var explainError: ((SQLError, PreviewRequest) -> String?)?

    /// Called when the engine says that the part that was to be previewed cannot run alone
    /// (`reason`, in words), or is not a part of the text any more (`nil`). Whoever chose the
    /// part chooses again (`PreviewTargeting.markUnavailable`, then `update`); the state stays
    /// `.waiting` meanwhile. Without a handler the engine's error is reported like any other.
    public var onPartUnavailable: ((PreviewTargetInfo, String?) -> Void)?

    /// What names the answer to a request: with live preview off statements are checked
    /// whole, whichever part is chosen.
    ///
    /// Compared as tokens (`SQLCanon`): white space, comments and the case of keywords do not
    /// make a statement another one, so formatting it does not ask the engine again.
    private func key(_ request: PreviewRequest) -> String {
        canon.key(isLivePreviewEnabled ? request.key : request.statement.text)
    }
    private let canon: SQLCanon
    /// What the engine said last, and for which SQL.
    private enum Answer {
        case result(ResultHandle, elapsed: TimeInterval)
        case paused
        case notPreviewable(PreviewRefusal)
        case error(SQLError)                     // range inside the statement
        case fine                                // checked, nothing to show
        case gone                                // the part is not a part of this text
    }
    private var answered: (sql: String, answer: Answer)?
    /// An error that waits for the typing to pause.
    private var deferred: (sql: String, answer: Answer)?
    /// The request the current `state` was reported with.
    private var shown: PreviewRequest?
    private var suppressed: String?
    private var pendingSQL: String?
    private var lastChange: TimeInterval = 0
    private var debounceTimer: LiveQueryTimer?
    private var stallTimer: LiveQueryTimer?
    private var errorTimer: LiveQueryTimer?
    /// Counts every change that makes earlier work stale.
    private var sequence = 0
    private var calls: [Int: (sql: String, task: Task<Void, Never>)] = [:]
    /// For tests and measurements.
    public private(set) var engineCalls = 0
    public private(set) var droppedAnswers = 0

    public init(syntax: SQLSyntax, scheduler: LiveQueryScheduler, policy: PreviewPolicy = .standard, errorPolicy: ErrorDisplayPolicy = .standard,
                debounce: TimeInterval = 0.15, stallTimeout: TimeInterval = 5, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.syntax = syntax
        canon = SQLCanon(syntax: syntax)
        self.scheduler = scheduler
        self.policy = policy
        self.errorPolicy = errorPolicy
        self.debounce = debounce
        self.stallTimeout = stallTimeout
        self.now = now
    }

    // MARK: input

    /// The session whose state previews see. Another session: what is known is forgotten and
    /// the statement under the cursor is previewed there.
    public func attach(session: Session?) {
        if let old = self.session, let new = session, old === new { return }
        if self.session == nil, session == nil { return }
        interruptOwn()
        cancelTimers()
        sequence += 1
        pendingSQL = nil
        self.session = session
        previewedRemote = []
        forget()
        if request != nil { restart() } else if case .waiting = state { set(.idle) }
    }

    /// The text or the selection changed: asks `targetStrategy` what is to be previewed now.
    /// Call it for every such change; it is cheap when nothing changed.
    public func update(snapshot: SyntaxSnapshot, selection: NSRange) {
        update(request: targetStrategy.request(for: selection, in: snapshot), cursor: selection.location)
    }

    /// The statement under the cursor is now this one, as a whole (`nil`: the text holds none).
    /// `cursor` is the cursor's offset in the editor text.
    public func update(statement: StatementSpan?, cursor: Int? = nil) {
        update(request: statement.map { PreviewRequest(statement: $0) }, cursor: cursor)
    }

    /// What is to be previewed is now this (`nil`: nothing).
    public func update(request new: PreviewRequest?, cursor textCursor: Int? = nil) {
        let oldTarget = request?.target
        request = new
        cursor = new.flatMap { request in
            textCursor.flatMap { $0 >= request.statement.range.lowerBound && $0 <= request.statement.range.upperBound ? $0 - request.statement.range.lowerBound : nil }
        }
        if new?.target != oldTarget { onTargetChange?(new?.target) }
        guard let new else {
            cancelTimers()
            sequence += 1
            interruptOwn()
            pendingSQL = nil
            activity = nil
            answered = nil
            suppressed = nil
            if case .idle = state { return }
            return set(.idle)
        }
        if isRunInFlight { return }
        let sql = key(new)
        if let suppressed {
            if suppressed == sql { return }
            self.suppressed = nil
        }
        // An error for exactly this SQL is waiting for its moment: let it.
        if let deferred, deferred.sql == sql { return }
        if let answered, answered.sql == sql {
            // The same SQL as the answer on screen: at most its place changed.
            let wasWaiting: Bool
            if case .waiting = state { wasWaiting = true } else { wasWaiting = false }
            if wasWaiting || pendingSQL != nil || !calls.isEmpty {
                cancelTimers()
                sequence += 1
                interruptOwn()
                pendingSQL = nil
            }
            if wasWaiting || shown != new { report(answered.answer, for: new) }
            return
        }
        // Already waiting for exactly this SQL: let the clock run on.
        if pendingSQL == sql, debounceTimer != nil, !cursorIsInRemoteSource(new) { return }
        if calls[sequence]?.sql == sql { return }
        begin(sql)
    }

    /// Something outside changed what statements see (attach, detach, another tab's CREATE).
    public func catalogDidChange() {
        forget()
        restart()
    }

    /// Waits until no call of the engine is on its way (tests, and closing a tab).
    public func settle() async {
        while let call = calls.values.first { await call.task.value }
    }

    // MARK: the machine

    private func forget() {
        answered = nil
        suppressed = nil
    }

    /// As if what is to be previewed had just changed.
    private func restart() {
        guard let request, !isRunInFlight else { return }
        begin(key(request))
    }

    /// The files (not servers) a request would read from the network when it is previewed.
    private func remoteFiles(_ request: PreviewRequest) -> [RemoteSource] {
        guard isLivePreviewEnabled, session != nil, policy.remotePreviews == .on else { return [] }
        return policy.remoteSources(in: request.statement.text, syntax: syntax).filter { !$0.isServer }
    }

    /// Whether the cursor is inside one of the request's remote literals: between its quotes,
    /// or at the end of one that is not closed yet.
    private func cursorIsInRemoteSource(_ request: PreviewRequest) -> Bool {
        guard let cursor else { return false }
        let text = request.statement.text as NSString
        return remoteFiles(request).contains { source in
            guard cursor > source.range.lowerBound, cursor <= source.range.upperBound else { return false }
            if cursor < source.range.upperBound { return true }
            let closed = source.range.count >= 2 && text.character(at: source.range.upperBound - 1) == text.character(at: source.range.lowerBound)
            return !closed
        }
    }

    private static func host(of location: String) -> String {
        if let host = URLComponents(string: location)?.host, !host.isEmpty { return host }
        // s3://bucket/key and the like: what stands behind the scheme.
        let rest = location.components(separatedBy: "://").last ?? location
        return rest.split(separator: "/").first.map(String.init) ?? location
    }

    private func begin(_ sql: String) {
        cancelTimers()
        sequence += 1
        interruptOwn()
        lastChange = now()
        activity = nil
        var wait = debounce
        if let request {
            if cursorIsInRemoteSource(request) {
                // An address that is being typed is not asked for. Nothing is pending, so the
                // state is not "waiting"; the next change of text or cursor comes back here.
                pendingSQL = nil
                activity = "The preview waits while the address is being edited"
                return set(.idle)
            }
            if remoteFiles(request).contains(where: { !previewedRemote.contains($0.location) }) { wait = max(debounce, policy.remoteDebounce) }
        }
        pendingSQL = sql
        set(.waiting)
        debounceTimer = scheduler.schedule(after: wait) { [weak self] in self?.fire() }
    }

    private func cancelTimers() {
        debounceTimer?.cancel()
        debounceTimer = nil
        stallTimer?.cancel()
        stallTimer = nil
        errorTimer?.cancel()
        errorTimer = nil
        deferred = nil
    }

    /// Interrupts the session when a call of this controller is on it, and only then.
    private func interruptOwn() {
        guard !calls.isEmpty, !isRunInFlight else { return }
        session?.interrupt()
    }

    private func fire() {
        debounceTimer = nil
        pendingSQL = nil
        guard let request, !isRunInFlight else { return }
        // The cursor went into an address meanwhile (without a change of the text).
        if cursorIsInRemoteSource(request) { return begin(key(request)) }
        let sql = key(request)
        let statement = request.statement.text
        let remote = remoteFiles(request)
        let fresh = remote.first { !previewedRemote.contains($0.location) }
        guard let session else {
            // Without a database only the parser can be asked. It answers at once.
            let error = syntax.syntaxError(in: statement)
            return conclude(sql, error.map { Answer.error($0) } ?? .fine)
        }
        sequence += 1
        let mine = sequence
        let policy = policy, live = isLivePreviewEnabled, started = now(), part = request.part
        engineCalls += 1
        activity = fresh.map { "Fetching preview from \(LiveQueryController.host(of: $0.location))…" }
        // A preview of remote files may take the engine's longer budget before it is given up on.
        stallTimer = scheduler.schedule(after: remote.isEmpty ? stallTimeout : max(stallTimeout, policy.remoteTimeBudget + 2)) { [weak self] in
            guard let self, mine == self.sequence else { return }
            // Nobody answered. Whatever arrives later is stale.
            self.sequence += 1
            self.stallTimer = nil
            self.activity = nil
            if let request = self.request { self.shown = request; self.set(.paused(statement: request.statement)) } else { self.set(.idle) }
        }
        let task = Task { [weak self] in
            let answer: Answer?
            if live {
                let outcome = if let part { await session.preview(statement, target: part, policy: policy) } else { await session.preview(statement, policy: policy) }
                switch outcome {
                case .result(let handle): answer = .result(handle, elapsed: 0)
                case .paused: answer = .paused
                case .failed(let error): answer = .error(error)
                // For a part, "no statement" means that the part is not one of this text.
                case .notPreviewable(let refusal): answer = refusal == .empty ? (part == nil ? .fine : .gone) : .notPreviewable(refusal)
                case .interrupted: answer = nil
                }
            } else {
                switch await session.check(statement, policy: policy) {
                case .valid, .empty: answer = .fine
                case .invalid(let error): answer = .error(error)
                }
            }
            guard let self else {
                if case .result(let handle, _)? = answer { handle.dispose() }
                return
            }
            self.calls[mine] = nil
            guard mine == self.sequence else {
                // A newer change took over while the engine worked.
                self.droppedAnswers += 1
                if case .result(let handle, _)? = answer { handle.dispose() }
                return
            }
            self.stallTimer?.cancel()
            self.stallTimer = nil
            self.activity = nil
            // What was read is cached by the instance now.
            if case .result? = answer { for source in remote { self.previewedRemote.insert(source.location) } }
            switch answer {
            case .result(let handle, _)?: self.conclude(sql, .result(handle, elapsed: self.now() - started))
            case let answer?: self.conclude(sql, answer)
            // Interrupted, and not by this controller (it would have moved on): somebody
            // cancelled. Say so rather than wait for nothing.
            case nil: self.conclude(sql, .paused, remember: false)
            }
        }
        calls[mine] = (sql, task)
    }

    private func conclude(_ sql: String, _ answer: Answer, remember: Bool = true) {
        guard let request, key(request) == sql else {
            if case .result(let handle, _) = answer { handle.dispose() }
            return set(.idle)
        }
        // A part that cannot run alone, or is no part any more: not the user's mistake.
        // Whoever chose it chooses again; the answer for that follows.
        if request.part != nil, let onPartUnavailable {
            var reason: String??
            if case .error(let error) = answer, error.subtype == SQLError.dependsOnOuterQuery { reason = .some("depends on the outer query") }
            if case .gone = answer { reason = .some(nil) }
            if let reason {
                let before = sequence
                onPartUnavailable(request.target, reason)
                // Nothing was chosen instead: do not wait for an answer that nobody asked for.
                if sequence == before, case .waiting = state { set(.paused(statement: request.statement)) }
                return
            }
        }
        if case .error(let error) = answer,
           case .afterPause(let pause) = errorPolicy.timing(for: error, in: request.statement.text, cursor: cursor, syntax: syntax) {
            let wait = lastChange + pause - now()
            if wait > 1e-6 {
                // Not finished rather than wrong, as far as anybody can tell: say nothing
                // until the typing has paused for longer. Any change calls this off.
                deferred = (sql, answer)
                let mine = sequence
                errorTimer = scheduler.schedule(after: wait) { [weak self] in
                    guard let self, mine == self.sequence, let deferred = self.deferred, let request = self.request, self.key(request) == deferred.sql else { return }
                    self.errorTimer = nil
                    self.deferred = nil
                    self.answered = deferred
                    self.report(deferred.answer, for: request)
                }
                return
            }
        }
        if remember { answered = (sql, answer) }
        report(answer, for: request)
    }

    private func report(_ answer: Answer, for request: PreviewRequest) {
        shown = request
        let statement = request.statement
        switch answer {
        case .result(let handle, let elapsed): set(.result(handle, statement: statement, elapsed: elapsed))
        case .paused: set(.paused(statement: statement))
        case .notPreviewable(let refusal): set(.notPreviewable(refusal, statement: statement))
        case .error(let error):
            if let explanation = explainError?(error, request) {
                // Not wrong: waiting for something that has not been run.
                activity = explanation
                return set(.idle)
            }
            // From a place in the statement to the place in the editor text.
            set(.error(error.shifted(by: statement.range.lowerBound), statement: statement))
        case .fine, .gone: set(.idle)
        }
    }

    private func set(_ new: PreviewState) {
        // `.waiting` and `.idle` are said once, not for every keystroke.
        switch (state, new) {
        case (.waiting, .waiting), (.idle, .idle): return
        default: break
        }
        state = new
        onStateChange?(new)
    }
}
