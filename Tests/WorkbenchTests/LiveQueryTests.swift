// Live querying: the state machine with time driven by hand, against a session that answers
// when the test says so, against the mock engine, and (the happy path) against DuckDB itself.
import Foundation
import Testing
import DuckDBEngine
import DuckDBEngineMock
@testable import Workbench

/// Time that passes only when the test says so.
@MainActor final class FakeScheduler: LiveQueryScheduler {
    private final class Item: LiveQueryTimer {
        let due: TimeInterval
        var action: (@MainActor () -> Void)?
        init(due: TimeInterval, action: @escaping @MainActor () -> Void) {
            self.due = due
            self.action = action
        }
        func cancel() { action = nil }
    }
    private(set) var now: TimeInterval = 0
    private var items: [Item] = []

    func schedule(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> LiveQueryTimer {
        let item = Item(due: now + delay, action: action)
        items.append(item)
        return item
    }

    /// How many timers are still to fire.
    var pending: Int { items.filter { $0.action != nil }.count }

    func advance(by seconds: TimeInterval) {
        now += seconds
        while let index = items.firstIndex(where: { $0.action != nil && $0.due <= now + 1e-9 }) {
            let action = items[index].action
            items[index].action = nil
            action?()
        }
        items.removeAll { $0.action == nil }
    }
}

/// A result that only knows whether it was disposed of.
final class FakeResult: ResultHandle, @unchecked Sendable {
    let name: String
    private let lock = NSLock()
    private var disposed = false
    init(_ name: String) { self.name = name }
    var isDisposed: Bool { lock.withLock { disposed } }
    let columns: [ResultColumn] = []
    let rowCount = 1
    let isComplete = true
    func page(offset: Int, count: Int) async throws -> ResultPage { ResultPage(offset: 0, columnCount: 0, cells: []) }
    func sorted(by keys: [SortKey]) async throws -> ResultHandle { self }
    var statistics: ColumnStatistics { fatalError("not used") }
    func dispose() { lock.withLock { disposed = true } }
}

/// A session whose answers the test gives, in any order, whenever it likes.
final class ScriptedSession: Session, @unchecked Sendable {
    enum Call { case preview(CheckedContinuation<PreviewOutcome, Never>), check(CheckedContinuation<StatementCheck, Never>) }
    private let lock = NSLock()
    private var pending: [(sql: String, call: Call)] = []
    private var log: [String] = []
    private var interruptCount = 0

    /// Every call so far: "preview SELECT 1", "check SELECT 1".
    var calls: [String] { lock.withLock { log } }
    var interrupts: Int { lock.withLock { interruptCount } }
    var waiting: [String] { lock.withLock { pending.map(\.sql) } }

    func preview(_ sql: String, policy: PreviewPolicy) async -> PreviewOutcome {
        await withCheckedContinuation { continuation in
            lock.withLock { pending.append((sql, .preview(continuation))); log.append("preview " + sql) }
        }
    }
    /// A part: logged as "preview[<kind>] <statement>", answered by "[<kind>] <statement>".
    func preview(_ statement: String, target: PreviewTarget, policy: PreviewPolicy) async -> PreviewOutcome {
        let name: String
        switch target.kind {
        case .statement: name = "statement"
        case .cte(let cte): name = cte
        case .subquery: name = "subquery"
        case .setOperand: name = "branch"
        case .expression(let alias): name = "expr " + (alias ?? "?")
        }
        return await withCheckedContinuation { continuation in
            lock.withLock { pending.append(("[\(name)] " + statement, .preview(continuation))); log.append("preview[\(name)] " + statement) }
        }
    }
    func check(_ sql: String, policy: PreviewPolicy) async -> StatementCheck {
        await withCheckedContinuation { continuation in
            lock.withLock { pending.append((sql, .check(continuation))); log.append("check " + sql) }
        }
    }
    @MainActor func arrived(_ count: Int) async {
        while lock.withLock({ log.count }) < count { await Task.yield() }
    }
    private func take(_ sql: String) -> Call? {
        lock.withLock {
            guard let index = pending.firstIndex(where: { $0.sql == sql }) else { return nil }
            return pending.remove(at: index).call
        }
    }
    func answer(_ sql: String, _ outcome: PreviewOutcome) {
        guard case .preview(let continuation)? = take(sql) else { Issue.record("no preview of \(sql) is waiting"); return }
        continuation.resume(returning: outcome)
    }
    func answer(_ sql: String, check: StatementCheck) {
        guard case .check(let continuation)? = take(sql) else { Issue.record("no check of \(sql) is waiting"); return }
        continuation.resume(returning: check)
    }

    func interrupt() { lock.withLock { interruptCount += 1 } }
    var isBusy: Bool { lock.withLock { !pending.isEmpty } }
    var isInTransaction: Bool { false }
    func run(_ sql: String, onProgress: (@Sendable (QueryProgress) -> Void)?) async -> RunOutcome {
        RunOutcome(status: .done, kind: .select, elapsed: 0, catalogMayHaveChanged: false)
    }
    func lastProfile() async -> OperatorProfile? { nil }
    func pipelineProgress() -> [PipelineProgress]? { nil }
    func close() {}
}

/// What a delegate would have seen, as short words.
@MainActor final class StateLog {
    private(set) var states: [PreviewState] = []
    var words: [String] { states.map(StateLog.word) }
    var last: String { words.last ?? "-" }

    func attach(to controller: LiveQueryController) {
        controller.onStateChange = { [weak self] in self?.states.append($0) }
    }
    func clear() { states = [] }

    static func word(_ state: PreviewState) -> String {
        switch state {
        case .idle: return "idle"
        case .waiting: return "waiting"
        case .result(let handle, let statement, _): return "result(\((handle as? FakeResult)?.name ?? String(handle.rowCount)), \(statement.text))"
        case .paused(let statement): return "paused(\(statement.text))"
        case .notPreviewable(let refusal, let statement): return "no(\(refusal), \(statement.text))"
        case .error(let error, let statement): return "error(\(error.range.map { "\($0.lowerBound)..<\($0.upperBound)" } ?? "-"), \(statement.text))"
        }
    }
}

@MainActor @Suite struct LiveQueryMachine {
    let scheduler = FakeScheduler()
    let session = ScriptedSession()
    let controller: LiveQueryController
    let log = StateLog()

    init() {
        let scheduler = scheduler
        // Errors at once: these tests are about the machine. When errors are shown is tested
        // in LiveQueryErrorsWhileTyping.
        controller = LiveQueryController(syntax: editorSyntax, scheduler: scheduler, errorPolicy: .immediate, now: { scheduler.now })
        log.attach(to: controller)
        controller.attach(session: session)
    }

    /// The text is now this, with the cursor at its `|` (at the end without one).
    private func edit(_ source: String) {
        let (text, selection) = source.contains("|") ? marked(source) : (source, NSRange(location: (source as NSString).length, length: 0))
        controller.update(statement: snapshot(text).statement(at: selection.location), cursor: selection.location)
    }
    private func error(_ range: Range<Int>? = nil) -> SQLError { SQLError(kind: .syntax, type: "Parser", message: "wrong", range: range) }

    @Test func aStatementIsPreviewedAfterTheDebounce() async {
        edit("SELECT 1")
        #expect(log.words == ["waiting"])
        scheduler.advance(by: 0.149)
        #expect(session.calls.isEmpty)
        scheduler.advance(by: 0.001)
        await session.arrived(1)
        #expect(session.calls == ["preview SELECT 1"])
        scheduler.advance(by: 0.25)
        session.answer("SELECT 1", .result(FakeResult("one")))
        await controller.settle()
        #expect(log.words == ["waiting", "result(one, SELECT 1)"])
        if case .result(_, _, let elapsed) = controller.state { #expect(abs(elapsed - 0.25) < 1e-6) } else { Issue.record("no result") }
        #expect(scheduler.pending == 0)
    }

    @Test func everyKeystrokeStartsTheWaitAgainAndOnlyTheLastTextRuns() async {
        for text in ["S", "SE", "SEL", "SELECT", "SELECT 1"] {
            edit(text)
            scheduler.advance(by: 0.1)
        }
        #expect(session.calls.isEmpty)
        #expect(log.words == ["waiting"])                      // said once
        scheduler.advance(by: 0.05)
        await session.arrived(1)
        #expect(session.calls == ["preview SELECT 1"])
        session.answer("SELECT 1", .result(FakeResult("one")))
        await controller.settle()
        #expect(log.last == "result(one, SELECT 1)")
    }

    @Test func aChangeInterruptsThePreviewInFlightAndItsLateAnswerIsDropped() async {
        edit("SELECT 1")
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        #expect(session.interrupts == 0)
        edit("SELECT 12")
        #expect(session.interrupts == 1)                       // at once, not after the debounce
        scheduler.advance(by: 0.15)
        await session.arrived(2)
        // The old one comes back with a result after all: not shown, and disposed of.
        let stale = FakeResult("stale")
        session.answer("SELECT 1", .result(stale))
        session.answer("SELECT 12", .result(FakeResult("twelve")))
        await controller.settle()
        #expect(stale.isDisposed)
        #expect(log.words == ["waiting", "result(twelve, SELECT 12)"])
        #expect(controller.droppedAnswers == 1)
    }

    @Test func answersInTheWrongOrderDoNotConfuseIt() async {
        edit("SELECT 1")
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        edit("SELECT 2")
        scheduler.advance(by: 0.15)
        await session.arrived(2)
        let newer = FakeResult("two"), older = FakeResult("one")
        session.answer("SELECT 2", .result(newer))
        session.answer("SELECT 1", .interrupted)
        await controller.settle()
        #expect(log.last == "result(two, SELECT 2)")
        #expect(!newer.isDisposed)
        _ = older
    }

    @Test func movingTheCursorInsideTheStatementDoesNothing() async {
        edit("SELECT 1 + 2|")
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        session.answer("SELECT 1 + 2", .result(FakeResult("three")))
        await controller.settle()
        log.clear()
        for source in ["SELECT 1| + 2", "|SELECT 1 + 2", "SELECT 1 + 2|"] { edit(source) }
        scheduler.advance(by: 1)
        #expect(log.words.isEmpty)
        #expect(session.calls.count == 1)
        #expect(session.interrupts == 0)
    }

    @Test func movingToAnotherStatementPreviewsThatOneAndComingBackRunsAgain() async {
        edit("SELECT 1|;\nSELECT 2")
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        session.answer("SELECT 1", .result(FakeResult("one")))
        await controller.settle()
        edit("SELECT 1;\nSELECT 2|")
        #expect(log.last == "waiting")
        scheduler.advance(by: 0.15)
        await session.arrived(2)
        session.answer("SELECT 2", .result(FakeResult("two")))
        await controller.settle()
        #expect(log.last == "result(two, SELECT 2)")
        // The first one's result has left the screen by now: it is asked for again.
        edit("SELECT 1|;\nSELECT 2")
        scheduler.advance(by: 0.15)
        await session.arrived(3)
        #expect(session.calls == ["preview SELECT 1", "preview SELECT 2", "preview SELECT 1"])
        session.answer("SELECT 1", .result(FakeResult("one again")))
        await controller.settle()
    }

    @Test func typingACharacterAndTakingItBackShowsTheSameResultWithoutAsking() async {
        edit("SELECT 1")
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        let one = FakeResult("one")
        session.answer("SELECT 1", .result(one))
        await controller.settle()
        edit("SELECT 12")
        #expect(log.last == "waiting")
        edit("SELECT 1")
        #expect(log.last == "result(one, SELECT 1)")
        if case .result(let handle, _, _) = controller.state { #expect(handle === one) } else { Issue.record("no result") }
        scheduler.advance(by: 1)
        #expect(session.calls.count == 1)
        #expect(scheduler.pending == 0)
        #expect(!one.isDisposed)
    }

    @Test func anEditBeforeTheStatementMovesItsSpanWithoutRunningIt() async {
        edit("SELECT 1;\nSELECT 2|")
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        session.answer("SELECT 2", .failed(error(7..<8)))
        await controller.settle()
        #expect(log.last == "error(17..<18, SELECT 2)")            // moved to where the statement is in the text
        // A line is added above, the cursor stays in the second statement.
        edit("-- hello\nSELECT 1;\nSELECT 2|")
        #expect(log.last == "error(26..<27, SELECT 2)")
        #expect(session.calls.count == 1)
    }

    @Test func errorThenFixThenResult() async {
        edit("SELECT * FORM t")
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        session.answer("SELECT * FORM t", .failed(error(9..<13)))
        await controller.settle()
        edit("SELECT * FROM t")
        scheduler.advance(by: 0.15)
        await session.arrived(2)
        session.answer("SELECT * FROM t", .result(FakeResult("t")))
        await controller.settle()
        #expect(log.words == ["waiting", "error(9..<13, SELECT * FORM t)", "waiting", "result(t, SELECT * FROM t)"])
    }

    @Test func pausedAndRefusedAreReportedAndRemembered() async {
        edit("SELECT slow")
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        session.answer("SELECT slow", .paused(elapsed: 0.4))
        await controller.settle()
        #expect(log.last == "paused(SELECT slow)")
        edit("CREATE TABLE t (a INT)")
        scheduler.advance(by: 0.15)
        await session.arrived(2)
        session.answer("CREATE TABLE t (a INT)", .notPreviewable(.notAQuery(.create)))
        await controller.settle()
        #expect(log.last == "no(notAQuery(DuckDBEngine.StatementKind.create), CREATE TABLE t (a INT))")
        edit("CREATE TABLE t (a| INT)")
        scheduler.advance(by: 1)
        #expect(session.calls.count == 2)
    }

    @Test func emptyTextIsIdleAtOnce() async {
        edit("SELECT 1")
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        edit("   \n-- nothing")
        #expect(log.words == ["waiting", "idle"])
        #expect(session.interrupts == 1)
        let late = FakeResult("late")
        session.answer("SELECT 1", .result(late))
        await controller.settle()
        #expect(late.isDisposed)
        #expect(log.last == "idle")
        #expect(scheduler.pending == 0)
    }

    @Test func nothingHappensWhileARunIsInFlight() async {
        edit("SELECT 1")
        controller.isRunInFlight = true
        scheduler.advance(by: 1)
        #expect(session.calls.isEmpty)
        // The same statement was run: its result is on screen, so no preview follows; the
        // delegate is not left waiting.
        controller.isRunInFlight = false
        #expect(log.words == ["waiting", "idle"])
        edit("SELECT |1")
        scheduler.advance(by: 1)
        #expect(session.calls.isEmpty)
        // A change, and live querying is back.
        edit("SELECT 12")
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        session.answer("SELECT 12", .result(FakeResult("twelve")))
        await controller.settle()
        #expect(log.last == "result(twelve, SELECT 12)")
    }

    @Test func aRunDoesNotInterruptAndThePreviewItOvertookIsDropped() async {
        edit("SELECT 1")
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        controller.isRunInFlight = true
        edit("SELECT 1 ")                                  // typing during the run: no interrupt either
        #expect(session.interrupts == 0)
        let overtaken = FakeResult("overtaken")
        session.answer("SELECT 1", .result(overtaken))
        await controller.settle()
        #expect(overtaken.isDisposed)
        controller.isRunInFlight = false
        #expect(log.words == ["waiting", "idle"])
    }

    @Test func whatWasTypedDuringARunIsPreviewedWhenItEnds() async {
        edit("SELECT 1")
        controller.isRunInFlight = true
        edit("SELECT 2")
        scheduler.advance(by: 1)
        #expect(session.calls.isEmpty)
        controller.isRunInFlight = false
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        #expect(session.calls == ["preview SELECT 2"])
        session.answer("SELECT 2", .result(FakeResult("two")))
        await controller.settle()
        #expect(log.words == ["waiting", "result(two, SELECT 2)"])
    }

    @Test func aRunForgetsWhatWasKnown() async {
        edit("SELECT 1|;\nSELECT 2")
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        session.answer("SELECT 1", .result(FakeResult("one")))
        await controller.settle()
        controller.isRunInFlight = true
        controller.isRunInFlight = false
        // Away and back: the data may be different now, so it is asked for again.
        edit("SELECT 1;\nSELECT 2|")
        edit("SELECT 1|;\nSELECT 2")
        scheduler.advance(by: 0.15)
        await session.arrived(2)
        #expect(session.calls.last == "preview SELECT 1")
        session.answer("SELECT 1", .result(FakeResult("fresh")))
        await controller.settle()
        #expect(log.last == "result(fresh, SELECT 1)")
    }

    @Test func aChangedCatalogPreviewsAgain() async {
        edit("SELECT 1")
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        session.answer("SELECT 1", .failed(error()))
        await controller.settle()
        controller.catalogDidChange()
        #expect(log.last == "waiting")
        scheduler.advance(by: 0.15)
        await session.arrived(2)
        session.answer("SELECT 1", .result(FakeResult("now")))
        await controller.settle()
        #expect(log.last == "result(now, SELECT 1)")
    }

    @Test func anotherSessionStartsOver() async {
        edit("SELECT 1")
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        let other = ScriptedSession()
        controller.attach(session: other)
        #expect(session.interrupts == 1)                   // the old session's preview is ended
        scheduler.advance(by: 0.15)
        await other.arrived(1)
        let stale = FakeResult("old session")
        session.answer("SELECT 1", .result(stale))
        other.answer("SELECT 1", .result(FakeResult("new session")))
        await controller.settle()
        #expect(stale.isDisposed)
        #expect(log.words == ["waiting", "result(new session, SELECT 1)"])
        // The same session again: nothing.
        controller.attach(session: other)
        scheduler.advance(by: 1)
        #expect(other.calls.count == 1)
    }

    @Test func withoutASessionOnlyTheParserSpeaks() async {
        controller.attach(session: nil)
        edit("SELECT * FORM t")
        #expect(log.words == ["waiting"])
        scheduler.advance(by: 0.15)
        #expect(log.last.hasPrefix("error("))
        edit("SELECT 1")
        scheduler.advance(by: 0.15)
        #expect(log.last == "idle")
        #expect(session.calls.isEmpty)
    }

    @Test func withLivePreviewOffStatementsAreCheckedNotRun() async {
        controller.isLivePreviewEnabled = false
        edit("SELECT nope")
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        #expect(session.calls == ["check SELECT nope"])
        session.answer("SELECT nope", check: .invalid(error(7..<11)))
        await controller.settle()
        #expect(log.words == ["waiting", "error(7..<11, SELECT nope)"])
        edit("SELECT 1")
        scheduler.advance(by: 0.15)
        await session.arrived(2)
        session.answer("SELECT 1", check: .valid(kind: .select, columns: []))
        await controller.settle()
        #expect(log.last == "idle")
        // Switched on again: the statement under the cursor is previewed.
        controller.isLivePreviewEnabled = true
        scheduler.advance(by: 0.15)
        await session.arrived(3)
        #expect(session.calls.last == "preview SELECT 1")
        session.answer("SELECT 1", .result(FakeResult("one")))
        await controller.settle()
        #expect(log.last == "result(one, SELECT 1)")
    }

    @Test func anEngineThatNeverAnswersDoesNotLeaveItWaiting() async {
        edit("SELECT 1")
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        scheduler.advance(by: 4.9)
        #expect(log.last == "waiting")
        scheduler.advance(by: 0.2)
        #expect(log.last == "paused(SELECT 1)")
        // The answer, when it does come, is not shown.
        let late = FakeResult("late")
        session.answer("SELECT 1", .result(late))
        await controller.settle()
        #expect(late.isDisposed)
        #expect(log.last == "paused(SELECT 1)")
    }

    @Test func aPreviewInterruptedBySomebodyElseIsPausedNotLost() async {
        edit("SELECT 1")
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        session.answer("SELECT 1", .interrupted)
        await controller.settle()
        #expect(log.last == "paused(SELECT 1)")
        #expect(scheduler.pending == 0)
    }

    @Test func everySequenceOfEditsEndsOutOfWaiting() async {
        // A long session of typing, deleting and moving, with the engine answering some calls
        // late, some never until the end: afterwards the state is settled and belongs to the
        // last text.
        let texts = ["S", "SELECT", "SELECT 1", "SELECT 1;", "SELECT 1;\nS", "SELECT 1;\nSELECT x", "SELECT 1|;\nSELECT x", "", "FROM t", "FROM t WHERE", "FROM t"]
        for (index, text) in texts.enumerated() {
            edit(text)
            scheduler.advance(by: index % 3 == 0 ? 0.2 : 0.05)
            await Task.yield()
        }
        scheduler.advance(by: 0.2)
        // Let every call that was started reach the session.
        for _ in 0..<50 { await Task.yield() }
        #expect(session.waiting.contains("FROM t"))
        for sql in session.waiting { session.answer(sql, .result(FakeResult(sql))) }
        await controller.settle()
        #expect(log.last == "result(FROM t, FROM t)")
        #expect(scheduler.pending == 0)
    }
}

@MainActor @Suite struct LiveQueryWithTheMockEngine {
    let scheduler = FakeScheduler()
    let engine = MockEngine()
    let log = StateLog()

    private func start() async throws -> (LiveQueryController, Instance) {
        engine.latency = 0
        let instance = try await engine.open(.memory, options: InstanceOptions())
        // A short budget so that "slow" pauses soon; nothing here depends on how long it takes.
        let controller = LiveQueryController(syntax: engine.syntax, scheduler: scheduler, policy: PreviewPolicy(timeBudget: 0.05))
        log.attach(to: controller)
        controller.attach(session: try instance.newSession())
        return (controller, instance)
    }
    private func show(_ controller: LiveQueryController, _ source: String) async {
        let (text, selection) = source.contains("|") ? marked(source) : (source, NSRange(location: (source as NSString).length, length: 0))
        controller.update(statement: SyntaxSnapshot(text: text, syntax: engine.syntax).statement(at: selection.location), cursor: selection.location)
        scheduler.advance(by: 0.15)
        await controller.settle()
        // Long enough for an error that was held back as "not finished yet".
        scheduler.advance(by: 1)
    }

    @Test func aQueryShowsItsFirstThousandRows() async throws {
        let (controller, instance) = try await start()
        await show(controller, "SELECT * FROM customers")
        guard case .result(let handle, let statement, _) = controller.state else { Issue.record("\(log.words)"); return }
        #expect(handle.rowCount == 1_000)
        #expect(!handle.isComplete)
        #expect(statement.text == "SELECT * FROM customers")
        #expect(log.words.first == "waiting")
        handle.dispose()
        await instance.close()
    }

    @Test func errorsRefusalsAndPausesOfTheMock() async throws {
        let (controller, instance) = try await start()
        await show(controller, "SELECT 1;\nSELECT * FROM nope")
        // "nope" is at 14 of the statement, which starts at 10 of the text.
        #expect(log.last == "error(24..<28, SELECT * FROM nope)")
        await show(controller, "SELECT 1;\nSELECT * FROM")
        #expect(log.last.hasPrefix("error("))
        await show(controller, "INSERT INTO notes VALUES (1)")
        #expect(log.last == "no(notAQuery(DuckDBEngine.StatementKind.insert), INSERT INTO notes VALUES (1))")
        await show(controller, "SELECT * FROM 'md:shared'")
        #expect(log.last == "no(remoteSource(\"md:\"), SELECT * FROM 'md:shared')")
        await show(controller, "SELECT * FROM slow")
        #expect(log.last == "paused(SELECT * FROM slow)")
        await show(controller, "SELECT * FROM empty")
        #expect(log.last == "result(0, SELECT * FROM empty)")
        await instance.close()
    }

    @Test func typingOverASlowPreviewInterruptsIt() async throws {
        let (controller, instance) = try await start()
        // Long enough that only the interrupt ends it in time. (Should the interrupt arrive
        // before the mock has started the statement, it runs out its budget instead and its
        // answer is dropped all the same: the test is slower then, not wrong.)
        controller.policy = PreviewPolicy(timeBudget: 2)
        engine.slowSeconds = 30
        controller.update(statement: SyntaxSnapshot(text: "SELECT * FROM slow", syntax: engine.syntax).statement(at: 0))
        scheduler.advance(by: 0.15)
        // The engine is working on it now. The next keystroke:
        await show(controller, "SELECT * FROM customers")
        #expect(log.last == "result(1000, SELECT * FROM customers)")
        #expect(controller.droppedAnswers == 1)
        await instance.close()
    }

    @Test func withLivePreviewOffErrorsAreStillFound() async throws {
        let (controller, instance) = try await start()
        controller.isLivePreviewEnabled = false
        await show(controller, "SELECT * FROM nope")
        #expect(log.last == "error(14..<18, SELECT * FROM nope)")
        await show(controller, "SELECT * FROM customers")
        #expect(log.last == "idle")
        await instance.close()
    }
}

/// DuckDB itself, away from the home directory: its extension directory, home and result
/// store are in a temporary directory that is removed afterwards.
final class EditorScratch {
    let directory: URL
    let engine: LocalEngine
    init() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("duckdb-editor-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("home"), withIntermediateDirectories: true)
        engine = try LocalEngine(configuration: .init(resultStoreDirectory: directory.appendingPathComponent("results"), threads: TestTiming.threads))
    }
    deinit { try? FileManager.default.removeItem(at: directory) }
    func open() async throws -> Instance {
        try await engine.open(.memory, options: InstanceOptions(autoinstallExtensions: false, autoloadExtensions: true,
                                                                extensionDirectory: directory.appendingPathComponent("extensions"),
                                                                settings: ["home_directory": directory.appendingPathComponent("home").path,
                                                                           "secret_directory": directory.appendingPathComponent("home/secrets").path]))
    }
}

@MainActor @Suite struct LiveQueryWithDuckDB {
    @Test func typingAScriptPreviewsTheStatementUnderTheCursor() async throws {
        let scratch = try EditorScratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE ducks AS SELECT range AS id, 'duck ' || range AS name FROM range(5000)", onProgress: nil)
        let scheduler = FakeScheduler()
        let controller = LiveQueryController(syntax: scratch.engine.syntax, scheduler: scheduler, policy: .patient)
        let log = StateLog()
        log.attach(to: controller)
        controller.attach(session: session)
        func show(_ source: String) async {
            let (text, selection) = marked(source)
            controller.update(statement: SyntaxSnapshot(text: text, syntax: scratch.engine.syntax).statement(at: selection.location))
            scheduler.advance(by: 0.15)
            await controller.settle()
        }

        await show("SELECT id, name FROM ducks WHERE id < 3|;\nSELECT count(*) FROM ducks")
        guard case .result(let first, _, _) = controller.state else { Issue.record("\(log.words)"); return }
        #expect(first.rowCount == 3)
        #expect(first.columns.map(\.name) == ["id", "name"])
        #expect(try await first.page(offset: 2, count: 1).text(row: 0, column: 1) == "duck 2")

        // The other statement; a result of more rows than the limit is cut.
        await show("SELECT id, name FROM ducks WHERE id < 3;\nSELECT * FROM ducks|")
        guard case .result(let second, let statement, _) = controller.state else { Issue.record("\(log.words)"); return }
        #expect(second.rowCount == 1_000)
        #expect(!second.isComplete)
        #expect(statement.range.lowerBound == 41)
        first.dispose()

        // A mistake: the error has its place in the whole text.
        await show("SELECT id, name FROM ducks WHERE id < 3;\nSELECT nam| FROM ducks")
        guard case .error(let error, _) = controller.state else { Issue.record("\(log.words)"); return }
        #expect(error.range == 48..<51)
        #expect(error.kind == .binding)

        // Not a query: nothing runs, and the table is still there afterwards.
        await show("DROP TABLE ducks|")
        guard case .notPreviewable(.notAQuery(.drop), _) = controller.state else { Issue.record("\(log.words)"); return }
        await show("SELECT count(*) FROM ducks|")
        guard case .result(let third, _, _) = controller.state else { Issue.record("\(log.words)"); return }
        #expect(try await third.page(offset: 0, count: 1).text(row: 0, column: 0) == "5000")
        second.dispose()
        third.dispose()

        // Inside a transaction the user opened nothing is previewed, and the reason has a line.
        _ = await session.run("BEGIN", onProgress: nil)
        await show("SELECT count(*) FROM ducks WHERE id > 1|")
        guard case .notPreviewable(.openTransaction, _) = controller.state else { Issue.record("\(log.words)"); return }
        #expect(controller.state.note == "Not previewed while a transaction is open. ⌘↩ to run")
        // With live preview off the statement is still checked there, and a mistake is found
        // without ending the transaction.
        controller.isLivePreviewEnabled = false
        await show("SELECT nam FROM ducks WHERE id > 1|")
        guard case .error(let inTransaction, _) = controller.state else { Issue.record("\(log.words)"); return }
        #expect(inTransaction.range == 7..<10)
        #expect(session.isInTransaction)
        _ = await session.run("ROLLBACK", onProgress: nil)
        await instance.close()
    }
}

@MainActor @Suite struct LiveQueryOfAPartWithDuckDB {
    @Test func aCTEIsPreviewedAloneAndADependentSubqueryFallsBack() async throws {
        let scratch = try EditorScratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE ducks AS SELECT range AS id, 'duck ' || range AS name FROM range(5000)", onProgress: nil)
        let syntax = scratch.engine.syntax
        let scheduler = FakeScheduler()
        let controller = LiveQueryController(syntax: syntax, scheduler: scheduler, policy: .patient)
        let targeting = PreviewTargeting(syntax: syntax)
        controller.targetStrategy = targeting
        let log = StateLog()
        log.attach(to: controller)
        controller.attach(session: session)
        final class Shown { var text = ""; var cursor = 0; var said: [String] = [] }
        let shown = Shown()
        func show(_ source: String) async {
            let (text, selection) = marked(source)
            shown.text = text
            shown.cursor = selection.location
            controller.update(snapshot: SyntaxSnapshot(text: text, syntax: syntax), selection: selection)
            scheduler.advance(by: 0.15)
            await controller.settle()
            scheduler.advance(by: 1)
            // A fallback to the whole statement is a second round.
            scheduler.advance(by: 0.15)
            await controller.settle()
        }
        // What the editor does when a part cannot run alone.
        controller.onPartUnavailable = { target, reason in
            shown.said.append(reason ?? "gone")
            if let reason { targeting.markUnavailable(target, reason: reason) }
            targeting.reset()
            controller.update(snapshot: SyntaxSnapshot(text: shown.text, syntax: syntax), selection: NSRange(location: shown.cursor, length: 0))
        }

        let cte = "WITH small AS (SELECT id, name FROM ducks WHERE id| < 5) SELECT count(*) AS n FROM small"
        await show(cte)
        guard case .result(let whole, _, _) = controller.state else { Issue.record("\(log.words)"); return }
        #expect(whole.columns.map(\.name) == ["n"])
        #expect(try await whole.page(offset: 0, count: 1).text(row: 0, column: 0) == "5")

        #expect(targeting.narrow(at: shown.cursor))
        await show(cte)
        guard case .result(let part, let statement, _) = controller.state else { Issue.record("\(log.words)"); return }
        #expect(controller.target?.name == "small")
        #expect(part.columns.map(\.name) == ["id", "name"])
        #expect(part.rowCount == 5)
        #expect(statement.text.hasPrefix("WITH small AS"))                  // the state names the whole statement
        whole.dispose()

        // A mistake inside the part is where it is in the text.
        targeting.textEdited(range: NSRange(location: 25, length: 1), delta: 0)
        await show("WITH small AS (SELECT id, nam FROM ducks WHERE id| < 5) SELECT count(*) AS n FROM small")
        guard case .error(let error, _) = controller.state else { Issue.record("\(log.words)"); return }
        #expect(error.range == 26..<29)
        #expect(controller.target?.name == "small")
        part.dispose()

        // A subquery that uses the query around it: tried, found dependent, and the whole
        // statement is previewed instead.
        let dependent = "SELECT id FROM ducks d WHERE EXISTS (SELECT 1 FROM ducks e WHERE e.id| = d.id + 4999)"
        await show(dependent)
        #expect(targeting.narrow(at: shown.cursor))
        await show(dependent)
        #expect(shown.said == ["depends on the outer query"])
        guard case .result(let fallback, _, _) = controller.state else { Issue.record("\(log.words)"); return }
        #expect(controller.target?.kind == .wholeStatement)
        #expect(fallback.rowCount == 1)
        #expect(targeting.nodes.first?.unavailable == "depends on the outer query")
        fallback.dispose()
        await instance.close()
    }
}
