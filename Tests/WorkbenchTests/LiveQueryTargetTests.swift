// Live querying beyond the whole statement: when errors are shown while somebody types, the
// parts of a statement (CTEs, subqueries, branches), which of them is previewed, and the
// state machine with a part as its target.
import Foundation
import Testing
import DuckDBEngine
@testable import Workbench

@Suite struct LiveQueryErrorTiming {
    let policy = ErrorDisplayPolicy.standard

    /// What DuckDB's parser says about `text`, judged with the cursor at its end.
    private func unfinished(_ text: String) -> Bool? {
        guard let error = editorSyntax.syntaxError(in: text) else { return nil }
        return policy.isUnfinished(error, in: text, cursor: (text as NSString).length, syntax: editorSyntax)
    }

    @Test func aStatementThatStopsTooEarlyIsUnfinished() {
        for text in ["SELECT", "SELECT * FROM", "SELECT (1", "SELECT 'abc", "SELECT \"abc", "SELECT * FROM t WHERE", "SELECT * FROM t WHERE x =",
                     "SELECT * FROM t ORDER BY", "SELECT 1 +", "SELECT count(", "SELECT a FROM t JOIN", "SELECT 1 AS", "WITH x AS (", "SELECT * FROM t GROUP"] {
            #expect(unfinished(text) == true, "\(text)")
        }
    }

    @Test func aMistakeBeforeTheEndIsWrongNow() {
        // The parser stops at a token that is not the last one.
        for text in ["SELECT * FROM t WHERE AND x = 1", "SELEC 1 FROM t", "SELECT * FORM t WHERE x = 1", "SELECT 1 FROM FROM t"] {
            #expect(unfinished(text) == false, "\(text)")
        }
    }

    @Test func theWordUnderTheCursorIsStillBeingTyped() {
        let binder = SQLError(kind: .binding, type: "Binder", message: "Referenced column \"cust\" not found", range: 7..<11)
        #expect(policy.isUnfinished(binder, in: "SELECT cust FROM customers", cursor: 11, syntax: editorSyntax))
        // The same mistake with the cursor elsewhere is a mistake.
        #expect(!policy.isUnfinished(binder, in: "SELECT cust FROM customers", cursor: 26, syntax: editorSyntax))
        #expect(!policy.isUnfinished(binder, in: "SELECT cust FROM customers", cursor: nil, syntax: editorSyntax))
        let catalog = SQLError(kind: .catalog, type: "Catalog", message: "Table with name nope does not exist!", range: 14..<18)
        #expect(policy.timing(for: catalog, in: "SELECT * FROM nope WHERE x", cursor: 26, syntax: editorSyntax) == .immediately)
        #expect(policy.timing(for: catalog, in: "SELECT * FROM nope", cursor: 18, syntax: editorSyntax) == .afterPause(0.8))
    }

    @Test func aPolicyWithoutPauseShowsEverythingAtOnce() {
        let error = editorSyntax.syntaxError(in: "SELECT * FROM")!
        #expect(ErrorDisplayPolicy.immediate.timing(for: error, in: "SELECT * FROM", cursor: 13, syntax: editorSyntax) == .immediately)
        #expect(ErrorDisplayPolicy(pause: 2).timing(for: error, in: "SELECT * FROM", cursor: 13, syntax: editorSyntax) == .afterPause(2))
    }
}

@Suite struct LiveQueryNotes {
    @Test func everyReasonForNotPreviewingHasACalmLine() {
        let statement = StatementSpan(index: 0, range: 0..<1, text: "x")
        #expect(PreviewState.notPreviewable(.openTransaction, statement: statement).note == "Not previewed while a transaction is open. ⌘↩ to run")
        #expect(PreviewState.notPreviewable(.notAQuery(.insert), statement: statement).note == "Not previewed: this statement changes the session. ⌘↩ to run")
        #expect(PreviewState.notPreviewable(.remoteSource("md:"), statement: statement).note == "Not previewed: queries a server (md:…). ⌘↩ to run")
        #expect(PreviewState.notPreviewable(.foreignDatabase("pg"), statement: statement).note == "Not previewed: queries the server pg. ⌘↩ to run")
        #expect(PreviewState.notPreviewable(.remoteListing("s3://b/*.parquet"), statement: statement).note == "Not previewed: lists remote files. ⌘↩ to run")
        #expect(PreviewState.notPreviewable(.remotePreviewsOff("https://"), statement: statement).note == "Not previewed: previews of remote files are off. ⌘↩ to run")
        #expect(PreviewState.notPreviewable(.remoteNeedsConsent("s3://"), statement: statement).note?.hasPrefix("Not previewed yet: reads from s3://") == true)
        #expect(PreviewState.notPreviewable(.deniedFunction("nextval"), statement: statement).note == "Not previewed: nextval() does more than read. ⌘↩ to run")
        #expect(PreviewState.notPreviewable(.severalStatements, statement: statement).note == "Not previewed: more than one statement")
        #expect(PreviewState.notPreviewable(.empty, statement: statement).note == nil)
        #expect(PreviewState.paused(statement: statement).note?.hasPrefix("Preview paused") == true)
        #expect(PreviewState.idle.note == nil)
        #expect(PreviewState.waiting.note == nil)
        #expect(PreviewState.error(SQLError(kind: .syntax, type: "Parser", message: "m"), statement: statement).note == nil)
    }
}

@Suite struct PreviewCrumbLabels {
    @Test func theLeadInSaysWhatTheLineIsAbout() {
        // The rows below are the preview: the line captions them.
        let preview = PreviewCrumbLabel(isLive: true, paneShowsPreview: true)
        #expect(preview == PreviewCrumbLabel(leadIn: "Preview of", showsCrumbs: true, emphasisesCurrent: true))
        // The rows below are a run's result or a kept one: the line only names the target.
        let other = PreviewCrumbLabel(isLive: true, paneShowsPreview: false)
        #expect(other == PreviewCrumbLabel(leadIn: "Preview target:", showsCrumbs: true, emphasisesCurrent: false))
        // Off is off, whatever the pane shows.
        #expect(PreviewCrumbLabel(isLive: false, paneShowsPreview: true) == PreviewCrumbLabel(leadIn: "Live preview is off", showsCrumbs: false, emphasisesCurrent: false))
        #expect(PreviewCrumbLabel(isLive: false, paneShowsPreview: false).leadIn == "Live preview is off")
    }

    @Test func whatPointingAtACrumbSays() {
        let cte = PreviewTargetInfo(kind: .cte, name: "recent", range: NSRange(location: 0, length: 4), statementIndex: 0)
        let preview = PreviewCrumbLabel(isLive: true, paneShowsPreview: true), other = PreviewCrumbLabel(isLive: true, paneShowsPreview: false)
        #expect(preview.help(for: cte, isCurrent: true) == "The rows below are a preview of this.")
        #expect(preview.help(for: cte, isCurrent: false).hasPrefix("Preview this CTE ("))
        // Never "the rows below" while they are something else.
        #expect(other.help(for: cte, isCurrent: true) == "The live preview is of this. Click to show it below.")
        #expect(other.help(for: cte, isCurrent: false) == "Preview this CTE, and show it below.")
        var dependent = cte
        dependent.unavailable = "depends on the outer query"
        #expect(other.help(for: dependent, isCurrent: false) == "Cannot be previewed alone: depends on the outer query.")
    }
}

@MainActor @Suite struct LiveQueryErrorsWhileTyping {
    let scheduler = FakeScheduler()
    let session = ScriptedSession()
    let controller: LiveQueryController
    let log = StateLog()

    init() {
        let scheduler = scheduler
        controller = LiveQueryController(syntax: editorSyntax, scheduler: scheduler, now: { scheduler.now })
        log.attach(to: controller)
        controller.attach(session: session)
    }

    private func edit(_ source: String) {
        let (text, selection) = source.contains("|") ? marked(source) : (source, NSRange(location: (source as NSString).length, length: 0))
        controller.update(statement: snapshot(text).statement(at: selection.location), cursor: selection.location)
    }
    private func parserError(_ text: String) -> PreviewOutcome { .failed(editorSyntax.syntaxError(in: text)!) }

    @Test func anUnfinishedStatementIsNotCalledWrongUntilTheTypingPauses() async {
        edit("SELECT * FROM")
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        session.answer("SELECT * FROM", parserError("SELECT * FROM"))
        await controller.settle()
        #expect(log.words == ["waiting"])                    // the last result stays as it is
        scheduler.advance(by: 0.6)                           // 0.75 s after the keystroke
        #expect(log.words == ["waiting"])
        scheduler.advance(by: 0.1)
        #expect(log.words.count == 2)
        #expect(log.last.hasPrefix("error("))
        #expect(scheduler.pending == 0)
    }

    @Test func typingOnBeforeThePauseIsOverNeverShowsIt() async {
        edit("SELECT * FROM")
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        session.answer("SELECT * FROM", parserError("SELECT * FROM"))
        await controller.settle()
        scheduler.advance(by: 0.3)
        edit("SELECT * FROM t")
        scheduler.advance(by: 0.15)
        await session.arrived(2)
        session.answer("SELECT * FROM t", .result(FakeResult("t")))
        await controller.settle()
        scheduler.advance(by: 2)
        #expect(log.words == ["waiting", "result(t, SELECT * FROM t)"])
    }

    @Test func aRealMistakeIsShownAsSoonAsTheEngineSaysSo() async {
        edit("SELECT * FROM nope WHERE x = 1")
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        session.answer("SELECT * FROM nope WHERE x = 1", .failed(SQLError(kind: .catalog, type: "Catalog", message: "Table with name nope does not exist!", range: 14..<18)))
        await controller.settle()
        #expect(log.words == ["waiting", "error(14..<18, SELECT * FROM nope WHERE x = 1)"])
    }

    @Test func movingTheCursorDuringThePauseDoesNotAskAgain() async {
        edit("SELECT * FROM")
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        session.answer("SELECT * FROM", parserError("SELECT * FROM"))
        await controller.settle()
        edit("SELECT *| FROM")
        scheduler.advance(by: 1)
        #expect(session.calls.count == 1)
        #expect(log.last.hasPrefix("error("))
        // And afterwards it is the answer for this text, like any other.
        edit("SELECT| * FROM")
        scheduler.advance(by: 1)
        #expect(session.calls.count == 1)
    }

    @Test func anEngineThatAnswersLateShowsTheErrorAtOnceWhenThePauseIsAlreadyOver() async {
        edit("SELECT * FROM")
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        scheduler.advance(by: 1)                             // the engine takes its time
        session.answer("SELECT * FROM", parserError("SELECT * FROM"))
        await controller.settle()
        #expect(log.last.hasPrefix("error("))
        #expect(scheduler.pending == 0)
    }

    @Test func aRunCallsOffAnErrorThatWasWaiting() async {
        edit("SELECT * FROM")
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        session.answer("SELECT * FROM", parserError("SELECT * FROM"))
        await controller.settle()
        controller.isRunInFlight = true
        scheduler.advance(by: 2)
        controller.isRunInFlight = false
        #expect(log.words == ["waiting", "idle"])
    }
}

@MainActor @Suite struct LiveQueryOfRemoteFiles {
    let scheduler = FakeScheduler()
    let session = ScriptedSession()
    let controller: LiveQueryController
    let log = StateLog()
    let url = "SELECT * FROM 'https://example.org/data/a.parquet'"

    init() {
        let scheduler = scheduler
        controller = LiveQueryController(syntax: editorSyntax, scheduler: scheduler, now: { scheduler.now })
        log.attach(to: controller)
        controller.attach(session: session)
    }

    private func edit(_ source: String) {
        let (text, selection) = source.contains("|") ? marked(source) : (source, NSRange(location: (source as NSString).length, length: 0))
        controller.update(statement: snapshot(text).statement(at: selection.location), cursor: selection.location)
    }

    @Test func aStatementThatReadsARemoteFileWaitsLongerAndSaysWhatItFetches() async {
        edit(url)
        #expect(log.words == ["waiting"])
        scheduler.advance(by: 0.7)
        #expect(session.calls.isEmpty)
        #expect(controller.activity == nil)
        scheduler.advance(by: 0.1)
        await session.arrived(1)
        #expect(controller.activity == "Fetching preview from example.org…")
        #expect(log.words == ["waiting"])
        session.answer(url, .result(FakeResult("a")))
        await controller.settle()
        #expect(controller.activity == nil)
        #expect(log.last == "result(a, \(url))")
    }

    @Test func onceAFileWasPreviewedEditsElsewhereUseTheShortWait() async {
        edit(url)
        scheduler.advance(by: 0.8)
        await session.arrived(1)
        session.answer(url, .result(FakeResult("a")))
        await controller.settle()
        edit(url + " WHERE x > 1")
        scheduler.advance(by: 0.15)
        await session.arrived(2)
        #expect(controller.activity == nil)                       // cached by now: nothing to announce
        session.answer(url + " WHERE x > 1", .result(FakeResult("filtered")))
        await controller.settle()
        // Another address is new again.
        let other = url.replacingOccurrences(of: "a.parquet", with: "b.parquet")
        edit(other)
        scheduler.advance(by: 0.5)
        #expect(session.calls.count == 2)
        scheduler.advance(by: 0.3)
        await session.arrived(3)
        #expect(controller.activity == "Fetching preview from example.org…")
        session.answer(other, .failed(SQLError(kind: .io, type: "HTTP", message: "404")))
        await controller.settle()
        // It failed: not cached, the long wait stays.
        edit(other + " LIMIT 5")
        scheduler.advance(by: 0.5)
        #expect(session.calls.count == 3)
    }

    @Test func anAddressThatIsBeingTypedIsNeverAskedFor() async {
        for text in ["SELECT * FROM 'https://exa", "SELECT * FROM 'https://example.org/da", "SELECT * FROM 'https://example.org/data/a.parquet"] {
            edit(text)
            scheduler.advance(by: 2)
        }
        #expect(session.calls.isEmpty)
        // Not waiting for anything (the state never left idle), and saying why.
        #expect(StateLog.word(controller.state) == "idle")
        #expect(log.words.isEmpty)
        #expect(controller.activity == "The preview waits while the address is being edited")
        #expect(scheduler.pending == 0)
        // The cursor inside a finished address counts as well.
        edit("SELECT * FROM 'https://example.org/data/a|.parquet'")
        scheduler.advance(by: 2)
        #expect(session.calls.isEmpty)
        // The quote is closed and the cursor is behind it.
        edit(url)
        #expect(log.last == "waiting")
        #expect(controller.activity == nil)
        scheduler.advance(by: 0.8)
        await session.arrived(1)
        session.answer(url, .result(FakeResult("a")))
        await controller.settle()
        #expect(log.last == "result(a, \(url))")
    }

    @Test func theCursorGoingIntoAnAddressBeforeTheWaitIsOverHoldsThePreview() async {
        edit(url)
        scheduler.advance(by: 0.5)
        edit("SELECT * FROM 'https://example.org/da|ta/a.parquet'")
        scheduler.advance(by: 2)
        #expect(session.calls.isEmpty)
        #expect(log.last == "idle")
    }

    @Test func aKeystrokeInterruptsARemotePreviewLikeAnyOther() async {
        edit(url)
        scheduler.advance(by: 0.8)
        await session.arrived(1)
        edit(url + " LIMIT 1")
        #expect(session.interrupts == 1)
        #expect(controller.activity == nil)
        session.answer(url, .interrupted)
        await controller.settle()
    }

    @Test func aSlowRemotePreviewIsNotGivenUpOnBeforeTheEnginesOwnBudget() async {
        edit(url)
        scheduler.advance(by: 0.8)
        await session.arrived(1)
        scheduler.advance(by: 6)                                  // the engine allows 5 s for remote files
        #expect(log.last == "waiting")
        scheduler.advance(by: 1.5)
        #expect(log.last == "paused(\(url))")
        #expect(controller.activity == nil)
        session.answer(url, .interrupted)
        await controller.settle()
    }

    @Test func whereNothingIsFetchedTheShortWaitApplies() async {
        // Asking first: the engine refuses without touching the network.
        controller.policy = PreviewPolicy(remotePreviews: .ask)
        edit(url)
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        session.answer(url, .notPreviewable(.remoteNeedsConsent("https://")))
        await controller.settle()
        #expect(log.last == "no(remoteNeedsConsent(\"https://\"), \(url))")
        // Agreed: the policy changes, and the statement is previewed (after the long wait).
        controller.policy = PreviewPolicy(remotePreviews: .on)
        #expect(log.last == "waiting")
        scheduler.advance(by: 0.8)
        await session.arrived(2)
        session.answer(url, .result(FakeResult("a")))
        await controller.settle()
        #expect(log.last == "result(a, \(url))")
        // With live preview off a statement is only checked, which never reaches the network.
        controller.isLivePreviewEnabled = false
        edit(url + " ")
        scheduler.advance(by: 0.15)
        await session.arrived(3)
        #expect(session.calls.last == "check " + url)
        session.answer(url, check: .valid(kind: .select, columns: []))
        await controller.settle()
    }
}

@MainActor @Suite struct PreviewParts {
    let targeting = PreviewTargeting(syntax: editorSyntax)

    private func nodes(_ text: String) -> (SyntaxSnapshot, [PreviewNode]) {
        let snap = snapshot(text)
        return (snap, targeting.nodes(of: snap.statements.last!, in: snap))
    }
    private func describe(_ text: String) -> [String] {
        let (snap, nodes) = nodes(text)
        return nodes.map { node in
            let own = (snap.text as NSString).substring(with: NSRange(node.range))
            let parent = nodes.firstIndex { $0.id == node.parent }
            return "\(node.kind.rawValue)\(node.name.map { " " + $0 } ?? "")\(parent.map { " in \($0)" } ?? ""): \(own)"
        }
    }

    @Test func thePartsOfALongStatementWaitForAPause() {
        let short = snapshot("WITH a AS (SELECT 1 AS x) SELECT * FROM a")
        #expect(targeting.request(for: NSRange(location: 5, length: 0), in: short) != nil)
        #expect(targeting.nodes.count == 1 && !targeting.partsAreDue)
        // A long one: the request is there at once (the whole statement), its parts are not.
        let long = snapshot("WITH a AS (SELECT 1 AS x) SELECT " + (0..<200).map { "x + \($0) AS c\($0)" }.joined(separator: ", ") + " FROM a")
        let request = targeting.request(for: NSRange(location: 5, length: 0), in: long)
        #expect(request?.statement.range == long.statements[0].range && request?.part == nil)
        #expect(targeting.nodes.isEmpty && targeting.partsAreDue)
        #expect(targeting.crumbs(at: 15).count == 1)
        #expect(targeting.resolveParts(in: long))
        #expect(targeting.nodes.contains { $0.kind == .cte && $0.name == "a" } && !targeting.partsAreDue)
        #expect(targeting.crumbs(at: 15).count == 2)
        #expect(!targeting.resolveParts(in: long))
        // Known by now: the next request for the same text has them at once.
        _ = targeting.request(for: NSRange(location: 6, length: 0), in: long)
        #expect(!targeting.nodes.isEmpty && !targeting.partsAreDue)
    }

    @Test func thePartsOfAStatementAreTheEnginesWithoutTheWhole() {
        #expect(describe("SELECT 1").isEmpty)
        #expect(describe("INSERT INTO t VALUES (1)").isEmpty)
        #expect(describe("WITH a AS (SELECT 1 AS x), b AS (SELECT x + 1 AS y FROM a) SELECT * FROM b") == [
            "cte a: SELECT 1 AS x",
            "cte b: SELECT x + 1 AS y FROM a",
        ])
        #expect(describe("SELECT * FROM (SELECT a FROM (FROM t) u) s WHERE a IN (SELECT a FROM v)") == [
            "subquery: SELECT a FROM (FROM t) u",
            "subquery in 0: FROM t",
            "subquery: SELECT a FROM v",
        ])
        #expect(describe("SELECT 1 UNION ALL SELECT 2") == ["branch: SELECT 1", "branch: SELECT 2"])
        // Text that is not finished has the parts whose parentheses are closed.
        #expect(describe("WITH a AS (SELECT 1), b AS (SELECT") == ["cte a: SELECT 1"])
    }

    @Test func rangesAndHandlesAreInTheEditorText() {
        // The statement starts at 10 of the text.
        let text = "SELECT 0;\nWITH totals AS (SELECT 1 AS x) SELECT * FROM totals t JOIN ( SELECT 2) u ON 1 = 1 UNION SELECT 3, 4"
        let (snap, nodes) = nodes(text)
        func handles(_ node: PreviewNode) -> [String] { node.handles.map { "\($0.lowerBound):" + (snap.text as NSString).substring(with: NSRange($0)) } }
        #expect(nodes.map(\.kind) == [.cte, .branch, .subquery, .branch])
        // The name where it is defined and where it is read from.
        #expect(handles(nodes[0]) == ["15:totals", "55:totals"])
        #expect(nodes[0].range == 26..<39)
        // The first word of a branch; the parenthesis and the first word of a subquery.
        #expect(handles(nodes[1]) == ["41:SELECT"])
        #expect(handles(nodes[2]) == ["69:(", "71:SELECT"])
        #expect(handles(nodes[3]) == ["98:SELECT"])
        #expect(nodes[0].info(statement: snap.statements[1]) == PreviewTargetInfo(kind: .cte, name: "totals", range: NSRange(location: 26, length: 13), statementIndex: 1))
    }
}

@MainActor @Suite struct PreviewPartChoice {
    let targeting = PreviewTargeting(syntax: editorSyntax)
    let text = "SELECT 0;\nWITH a AS (SELECT 1 AS x), b AS (SELECT x FROM (SELECT x FROM a) s) SELECT * FROM b"

    private func request(_ text: String, at offset: Int) -> PreviewRequest? {
        targeting.request(for: NSRange(location: offset, length: 0), in: snapshot(text))
    }
    private func place(_ needle: String, in text: String) -> Int { (text as NSString).range(of: needle).location }

    @Test func theDefaultIsTheWholeStatement() {
        let request = request(text, at: 30)
        #expect(request?.target.kind == .wholeStatement)
        #expect(request?.part == nil)
        #expect(request?.key == request?.statement.text)
        #expect(!targeting.isNarrowed)
        #expect(targeting.nodes.map(\.kind) == [.cte, .cte, .subquery])
        #expect(self.request("  ", at: 0) == nil)
    }

    @Test func narrowingStepsInTowardsTheCursorAndWideningStepsOut() {
        let cursor = place("SELECT x FROM a", in: text) + 3
        _ = request(text, at: cursor)
        #expect(targeting.narrow(at: cursor))
        #expect(request(text, at: cursor)?.target.name == "b")
        #expect(targeting.narrow(at: cursor))
        var current = request(text, at: cursor)
        #expect(current?.target.kind == .subquery)
        #expect(current?.part?.kind == .subquery)
        // What produces the part names the request: the CTE before it and the part.
        #expect(current?.key.contains("a AS (SELECT 1 AS x)") == true)
        #expect(current?.key.contains("b AS") == false)
        #expect(!targeting.narrow(at: cursor))                                // nothing further in
        #expect(targeting.widen())
        #expect(request(text, at: cursor)?.target.name == "b")
        #expect(targeting.widen())
        current = request(text, at: cursor)
        #expect(current?.target.kind == .wholeStatement)
        #expect(!targeting.widen())
        // With the cursor in the main query there is nothing to narrow to.
        _ = request(text, at: place("SELECT * FROM b", in: text) + 2)
        #expect(!targeting.narrow(at: place("SELECT * FROM b", in: text) + 2))
    }

    @Test func aTargetedPartStaysWhileItIsEditedAndWhileTheCursorIsElsewhereInTheStatement() {
        let cursor = place("SELECT 1 AS x", in: text) + 8
        _ = request(text, at: cursor)
        #expect(targeting.narrow(at: cursor))
        let before = request(text, at: cursor)
        #expect(before?.target.name == "a")
        // Typing inside it: "1" becomes "12".
        let edited = (text as NSString).replacingCharacters(in: NSRange(location: cursor, length: 0), with: "2")
        targeting.textEdited(range: NSRange(location: cursor, length: 1), delta: 1)
        let after = request(edited, at: cursor + 1)
        #expect(after?.target.name == "a")
        #expect(after?.key != before?.key)
        #expect(after?.key.contains("SELECT 12 AS x") == true)
        // The cursor in the main query, and typing there: still the CTE, and the same rows.
        let main = edited + " WHERE x > 0"
        let elsewhere = request(main, at: place("SELECT * FROM b", in: main))
        #expect(elsewhere?.target.name == "a")
        #expect(elsewhere?.key == after?.key)
        // The cursor in another statement, without a change: still the CTE.
        #expect(request(edited, at: 3)?.target.name == "a")
        #expect(targeting.statement?.index == 1)
        // Typing in the main query of its statement: still the CTE.
        let at = (edited as NSString).length
        targeting.textEdited(range: NSRange(location: at, length: 1), delta: 1)
        #expect(request(edited + " ", at: at + 1)?.target.name == "a")
    }

    @Test func editingAnotherStatementEndsTheChoice() {
        let cursor = place("SELECT 1 AS x", in: text) + 8
        _ = request(text, at: cursor)
        #expect(targeting.narrow(at: cursor))
        #expect(request(text, at: 3)?.target.name == "a")
        // A character typed into the first statement: live preview follows what is typed.
        let edited = (text as NSString).replacingCharacters(in: NSRange(location: 8, length: 0), with: "0")
        targeting.textEdited(range: NSRange(location: 8, length: 1), delta: 1)
        let after = request(edited, at: 9)
        #expect(after?.target.kind == .wholeStatement)
        #expect(after?.statement.text == "SELECT 00")
        #expect(!targeting.isNarrowed)
    }

    @Test func theWholeOfAStatementTheCursorIsNotInCanBeChosen() {
        let snap = snapshot(text)
        _ = request(text, at: 3)
        targeting.pinWhole(snap.statements[1])
        let chosen = request(text, at: 3)
        #expect(chosen?.target.kind == .wholeStatement)
        #expect(chosen?.statement.index == 1)
        #expect(targeting.isNarrowed)
        // From there ⌃⌘↑ and Esc go back to following the cursor.
        #expect(targeting.widen())
        #expect(request(text, at: 3)?.statement.index == 0)
    }

    @Test func theTargetGoesWhenItsPartGoes() {
        let cursor = place("SELECT 1 AS x", in: text) + 8
        _ = request(text, at: cursor)
        #expect(targeting.narrow(at: cursor))
        // The CTE is renamed: a part of that name is gone.
        let renamed = text.replacingOccurrences(of: "WITH a AS", with: "WITH aa AS")
        targeting.textEdited(range: NSRange(location: place("WITH a AS", in: text) + 6, length: 1), delta: 1)
        #expect(request(renamed, at: cursor)?.target.kind == .wholeStatement)
        #expect(!targeting.isNarrowed)
    }

    @Test func aSubqueryIsFollowedByItsPlace() {
        let cursor = place("SELECT x FROM a", in: text) + 3
        _ = request(text, at: cursor)
        let subquery = targeting.nodes[2]
        #expect(targeting.pin(subquery))
        // Text is typed before it, inside the same statement.
        let at = place("SELECT 1 AS x", in: text)
        let edited = (text as NSString).replacingCharacters(in: NSRange(location: at, length: 0), with: "/* c */ ")
        targeting.textEdited(range: NSRange(location: at, length: 8), delta: 8)
        let after = request(edited, at: cursor + 8)
        #expect(after?.target.kind == .subquery)
        #expect(after?.target.range == NSRange(location: place("SELECT x FROM a", in: edited), length: 15))
        // The subquery is taken away.
        let gone = edited.replacingOccurrences(of: "(SELECT x FROM a) s", with: "a")
        #expect(request(gone, at: at)?.target.kind == .wholeStatement)
    }

    @Test func aPartThatTheEngineFoundUnableToRunAloneIsNotTargetedAgain() {
        let dependent = "SELECT * FROM t c WHERE EXISTS (SELECT 1 FROM u WHERE u.k = c.k)"
        let cursor = place("SELECT 1", in: dependent) + 2
        _ = request(dependent, at: cursor)
        // Nobody knows yet: it can be chosen.
        #expect(targeting.nodes[0].unavailable == nil)
        #expect(targeting.narrow(at: cursor))
        let tried = request(dependent, at: cursor)
        #expect(tried?.target.kind == .subquery)
        // The engine says it depends on the outer query.
        targeting.markUnavailable(tried!.target, reason: "depends on the outer query")
        #expect(!targeting.isNarrowed)
        #expect(request(dependent, at: cursor)?.target.kind == .wholeStatement)
        #expect(targeting.nodes[0].unavailable == "depends on the outer query")
        #expect(!targeting.pin(targeting.nodes[0]))
        #expect(!targeting.narrow(at: cursor))
        #expect(targeting.crumbs(at: cursor).last?.unavailable == "depends on the outer query")
        // Another text: it may be different now.
        let changed = dependent.replacingOccurrences(of: "c.k", with: "1")
        _ = request(changed, at: cursor)
        #expect(targeting.nodes[0].unavailable == nil)
    }

    @Test func whatWasReportedCanBeChosenAgainInARestoredText() throws {
        let cursor = place("SELECT x FROM a", in: text) + 3
        _ = request(text, at: cursor)
        #expect(targeting.narrow(at: cursor))
        let cte = try #require(request(text, at: cursor)?.target)
        #expect(targeting.narrow(at: cursor))
        let subquery = try #require(request(text, at: cursor)?.target)

        // Another editor with the same text (a relaunch), the cursor in the first statement.
        let restored = PreviewTargeting(syntax: editorSyntax)
        func choose(_ info: PreviewTargetInfo, in text: String, cursor: Int = 3) -> (exact: Bool, now: PreviewTargetInfo?) {
            let exact = restored.select(info, in: snapshot(text), cursor: cursor)
            return (exact, restored.request(for: NSRange(location: cursor, length: 0), in: snapshot(text))?.target)
        }
        var chosen = choose(cte, in: text)
        #expect(chosen.exact)
        #expect(chosen.now == cte)
        chosen = choose(subquery, in: text)
        #expect(chosen.exact)
        #expect(chosen.now == subquery)
        // The whole of a statement the cursor is not in is chosen; of the one it is in, nothing
        // needs choosing (the preview follows the cursor).
        chosen = choose(.whole(snapshot(text).statements[1]), in: text)
        #expect(chosen.exact)
        #expect(chosen.now?.statementIndex == 1)
        #expect(restored.isNarrowed)
        chosen = choose(.whole(snapshot(text).statements[0]), in: text)
        #expect(chosen.exact)
        #expect(chosen.now?.statementIndex == 0)
        #expect(!restored.isNarrowed)

        // The text is not what it was. A CTE is known by its name, wherever it is now.
        let moved = text.replacingOccurrences(of: "WITH a AS", with: "WITH   first AS (SELECT 0), a AS")
        chosen = choose(cte, in: moved)                                      // cte is "b"
        #expect(chosen.exact)
        #expect(chosen.now?.name == "b")
        #expect(chosen.now?.range != cte.range)
        // A subquery is known by its place: moved a little, it is still found.
        chosen = choose(subquery, in: text.replacingOccurrences(of: "(SELECT x FROM a)", with: "( SELECT x FROM a)"))
        #expect(chosen.exact)
        #expect(chosen.now?.kind == .subquery)
        // The part is gone: the whole query of its statement, and the caller is told so.
        chosen = choose(cte, in: text.replacingOccurrences(of: "b AS", with: "c AS").replacingOccurrences(of: "FROM b", with: "FROM c"))
        #expect(!chosen.exact)
        #expect(chosen.now?.kind == .wholeStatement)
        #expect(chosen.now?.statementIndex == 1)
        // The statement is gone: the preview follows the cursor.
        chosen = choose(cte, in: "SELECT 0")
        #expect(!chosen.exact)
        #expect(chosen.now?.statementIndex == 0)
        #expect(!restored.isNarrowed)
    }

    @Test func aScrollPositionIsLinesAndCharacters() throws {
        #expect(EditorScrollPosition.top == EditorScrollPosition(line: 0, column: 0))
        #expect(EditorScrollPosition(line: -3, column: -1) == .top)
        let position = EditorScrollPosition(line: 120, column: 12.5)
        #expect(try JSONDecoder().decode(EditorScrollPosition.self, from: JSONEncoder().encode(position)) == position)
    }

    @Test func whatThePointerOffersAndWhatTheCrumbsSay() {
        _ = request(text, at: place("SELECT x FROM a", in: text) + 3)
        // On the name of a CTE: that CTE. Inside its body: nothing, unless ⌘ is held.
        #expect(targeting.node(at: place("a AS", in: text), anywhereInside: false)?.name == "a")
        #expect(targeting.node(at: place("SELECT 1 AS x", in: text) + 9, anywhereInside: false) == nil)
        #expect(targeting.node(at: place("SELECT 1 AS x", in: text) + 9, anywhereInside: true)?.name == "a")
        // On the parenthesis of a subquery; inside it with ⌘: the innermost part.
        #expect(targeting.node(at: place("(SELECT x FROM a)", in: text), anywhereInside: false)?.kind == .subquery)
        #expect(targeting.node(at: place("SELECT x FROM a", in: text) + 9, anywhereInside: true)?.kind == .subquery)
        // Where a CTE is read from.
        #expect(targeting.node(at: place("FROM b", in: text) + 5, anywhereInside: false)?.name == "b")

        let cursor = place("SELECT x FROM a", in: text) + 3
        #expect(targeting.crumbs(at: cursor).map(\.title) == ["whole query", "b", "subquery"])
        #expect(targeting.crumbs(at: place("SELECT * FROM b", in: text)).map(\.title) == ["whole query"])
        // The targeted part is in the crumbs wherever the cursor is.
        #expect(targeting.pin(targeting.nodes[2]))
        _ = request(text, at: place("SELECT * FROM b", in: text))
        #expect(targeting.crumbs(at: place("SELECT * FROM b", in: text)).map(\.title) == ["whole query", "b", "subquery"])
    }
}

@MainActor @Suite struct LiveQueryOfAPart {
    let scheduler = FakeScheduler()
    let session = ScriptedSession()
    let targeting = PreviewTargeting(syntax: editorSyntax)
    let controller: LiveQueryController
    let log = StateLog()
    var targets: TargetLog

    @MainActor final class TargetLog { var titles: [String] = [] }

    init() {
        let scheduler = scheduler
        controller = LiveQueryController(syntax: editorSyntax, scheduler: scheduler, errorPolicy: .immediate, now: { scheduler.now })
        controller.targetStrategy = targeting
        log.attach(to: controller)
        let targets = TargetLog()
        self.targets = targets
        controller.onTargetChange = { targets.titles.append($0?.title ?? "nothing") }
        controller.attach(session: session)
    }

    private func edit(_ source: String) {
        let (text, selection) = marked(source)
        controller.update(snapshot: snapshot(text), selection: selection)
    }
    /// Lets the debounce pass and answers the call for `sql` with a result of that name.
    private func previewed(_ sql: String, _ name: String) async {
        let before = session.calls.count
        scheduler.advance(by: 0.15)
        await session.arrived(before + 1)
        session.answer(sql, .result(FakeResult(name)))
        await controller.settle()
    }

    @Test func aChosenPartIsPreviewedAndStaysTheTargetWhileItIsTypedIn() async {
        let whole = "WITH a AS (SELECT 1 AS x) SELECT * FROM a"
        edit("WITH a AS (SELECT 1| AS x) SELECT * FROM a")
        await previewed(whole, "whole")
        #expect(log.last == "result(whole, \(whole))")
        #expect(targets.titles == ["whole query"])

        // ⌃⌘↓
        #expect(targeting.narrow(at: 19))
        edit("WITH a AS (SELECT 1| AS x) SELECT * FROM a")
        #expect(targets.titles == ["whole query", "a"])
        #expect(controller.target?.kind == .cte)
        #expect(log.last == "waiting")
        // The engine is given the statement and the part.
        await previewed("[a] " + whole, "a")
        #expect(session.calls.last == "preview[a] " + whole)
        // The state still names the whole statement; the target says which part the rows are of.
        #expect(log.last == "result(a, \(whole))")

        // Typing inside the part: the part is previewed again, with the new text.
        let typed = "WITH a AS (SELECT 12 AS x) SELECT * FROM a"
        targeting.textEdited(range: NSRange(location: 19, length: 1), delta: 1)
        edit("WITH a AS (SELECT 12| AS x) SELECT * FROM a")
        await previewed("[a] " + typed, "a2")
        #expect(log.last == "result(a2, \(typed))")
        #expect(targets.titles == ["whole query", "a", "a"])                 // the same part, in a new place

        // Typing in the main query: what produces the part is the same, nothing is asked.
        let calls = session.calls.count
        edit("WITH a AS (SELECT 12 AS x) SELECT * FROM a |")
        scheduler.advance(by: 1)
        #expect(session.calls.count == calls)
        #expect(log.last == "result(a2, \(typed))")

        // Esc.
        targeting.reset()
        edit("WITH a AS (SELECT 12 AS x) SELECT * FROM a |")
        #expect(targets.titles.last == "whole query")
        await previewed(typed, "whole again")
        #expect(log.last == "result(whole again, \(typed))")
    }

    @Test func anErrorInAPartIsWhereItIsInTheText() async {
        let statement = "WITH a AS (SELECT nope) SELECT * FROM a"
        edit("SELECT 0;\nWITH a AS (SELECT nope|) SELECT * FROM a")
        #expect(targeting.narrow(at: 32))
        edit("SELECT 0;\nWITH a AS (SELECT nope|) SELECT * FROM a")
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        #expect(session.calls == ["preview[a] " + statement])
        // The engine reports places in the statement: "nope" is at 18 there and at 28 of the text.
        session.answer("[a] " + statement, .failed(SQLError(kind: .binding, type: "Binder", message: "no nope", range: 18..<22)))
        await controller.settle()
        #expect(log.last == "error(28..<32, \(statement))")
    }

    @Test func aPartThatDependsOnTheOuterQueryFallsBackToTheWholeStatement() async {
        let statement = "SELECT * FROM t c WHERE EXISTS (SELECT 1 FROM u WHERE u.k = c.k)"
        let targeting = targeting, controller = controller
        final class Notes { var said: [String] = [] }
        let notes = Notes()
        controller.onPartUnavailable = { target, reason in
            notes.said.append(reason ?? "gone")
            if let reason { targeting.markUnavailable(target, reason: reason) }
            targeting.reset()
            controller.update(snapshot: snapshot(statement), selection: NSRange(location: 40, length: 0))
        }
        edit("SELECT * FROM t c WHERE EXISTS (SELECT 1 |FROM u WHERE u.k = c.k)")
        #expect(targeting.narrow(at: 41))
        edit("SELECT * FROM t c WHERE EXISTS (SELECT 1 |FROM u WHERE u.k = c.k)")
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        session.answer("[subquery] " + statement, .failed(SQLError(kind: .binding, type: "Binder", subtype: SQLError.dependsOnOuterQuery, message: "depends", range: 32..<63)))
        await controller.settle()
        // No error is shown: it is not a mistake. The whole statement is asked for instead.
        #expect(notes.said == ["depends on the outer query"])
        #expect(log.words == ["waiting"])
        #expect(targets.titles == ["whole query", "subquery", "whole query"])
        await previewed(statement, "whole")
        #expect(log.words == ["waiting", "result(whole, \(statement))"])
        #expect(targeting.nodes[0].unavailable == "depends on the outer query")
    }

    @Test func aPartThatIsNoPartOfTheTextAnyMoreIsReportedAsGone() async {
        let statement = "WITH a AS (SELECT 1) SELECT * FROM a"
        final class Notes { var said: [String] = [] }
        let notes = Notes()
        controller.onPartUnavailable = { _, reason in notes.said.append(reason ?? "gone") }
        edit("WITH a AS (SELECT 1|) SELECT * FROM a")
        #expect(targeting.narrow(at: 19))
        edit("WITH a AS (SELECT 1|) SELECT * FROM a")
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        session.answer("[a] " + statement, .notPreviewable(.empty))
        await controller.settle()
        #expect(notes.said == ["gone"])
        // Nobody chose anything else: the state does not stay waiting.
        #expect(log.last == "paused(\(statement))")
    }

    @Test func withLivePreviewOffAChosenPartChangesNothingAboutTheCheck() async {
        let statement = "WITH a AS (SELECT 1) SELECT * FROM a"
        controller.isLivePreviewEnabled = false
        edit("WITH a AS (SELECT 1|) SELECT * FROM a")
        scheduler.advance(by: 0.15)
        await session.arrived(1)
        session.answer(statement, check: .valid(kind: .select, columns: []))
        await controller.settle()
        #expect(targeting.narrow(at: 19))
        edit("WITH a AS (SELECT 1|) SELECT * FROM a")
        scheduler.advance(by: 1)
        #expect(session.calls == ["check " + statement])
        #expect(log.words == ["waiting", "idle"])
    }

    @Test func whenThePartIsTakenAwayThePreviewIsOfTheWholeAgain() async {
        let statement = "WITH a AS (SELECT 1) SELECT * FROM a"
        edit("WITH a AS (SELECT 1|) SELECT * FROM a")
        #expect(targeting.narrow(at: 19))
        edit("WITH a AS (SELECT 1|) SELECT * FROM a")
        await previewed("[a] " + statement, "a")
        targeting.textEdited(range: NSRange(location: 0, length: 8), delta: -28)
        edit("SELECT 1|")
        #expect(targets.titles.last == "whole query")
        await previewed("SELECT 1", "one")
        #expect(log.last == "result(one, SELECT 1)")
    }
}
