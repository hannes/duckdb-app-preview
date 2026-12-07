// Statements that have to be run before others make sense: which are pending, which errors
// they explain, and the whole story against DuckDB.
import Foundation
import Testing
import DuckDBEngine
@testable import Workbench

@Suite struct PendingStatements {
    private func pending(_ text: String, ledger: ExecutionLedger = ExecutionLedger(), before index: Int? = nil) -> [String] {
        let snap = snapshot(text)
        return ledger.pending(in: snap, before: index.map { snap.statements[$0] }, syntax: editorSyntax).map(\.text)
    }

    @Test func whatChangesTheSessionAndWasNotRunIsPending() {
        let script = "ATTACH 'x.duckdb'; USE x; SELECT 1; CREATE TABLE t (a INT); INSERT INTO t VALUES (1); SET VARIABLE v = 1; FROM t; INSTALL spatial; EXPLAIN SELECT 1; BEGIN"
        #expect(pending(script) == ["ATTACH 'x.duckdb'", "USE x", "CREATE TABLE t (a INT)", "INSERT INTO t VALUES (1)", "SET VARIABLE v = 1", "INSTALL spatial", "BEGIN"])
        // Only what stands above a statement counts for it.
        #expect(pending(script, before: 3) == ["ATTACH 'x.duckdb'", "USE x"])
        #expect(pending("SELECT 1; FROM t").isEmpty)
        #expect(pending("SELEC 1; CREATE").isEmpty)                      // what does not parse cannot be run
    }

    @Test func whatWasRunIsNotPendingUntilItIsEdited() {
        var ledger = ExecutionLedger()
        let snap = snapshot("CREATE TABLE t (a INT);\nUSE x;\nFROM t")
        ledger.record([snap.statements[0]], succeeded: true)
        ledger.record([snap.statements[1]], succeeded: false)            // it failed: still to be run
        #expect(pending("CREATE TABLE t (a INT);\nUSE x;\nFROM t", ledger: ledger) == ["USE x"])
        // White space does not make it another statement; another column does.
        #expect(pending("CREATE  TABLE t\n  (a INT);  USE x", ledger: ledger) == ["USE x"])
        #expect(pending("CREATE TABLE t (a INT, b INT); USE x", ledger: ledger) == ["CREATE TABLE t (a INT, b INT)", "USE x"])
        // Another session.
        ledger.reset()
        #expect(pending("CREATE TABLE t (a INT)", ledger: ledger) == ["CREATE TABLE t (a INT)"])
        #expect(ExecutionLedger.normalised("  a \n\t b  ") == "a b")
    }

    private func dependence(_ text: String, error: SQLError) -> PendingDependence {
        let snap = snapshot(text)
        let statement = snap.statements[snap.statements.count - 1]
        return PendingDependence.of(error, in: statement, pending: ExecutionLedger().pending(in: snap, before: statement, syntax: editorSyntax), syntax: editorSyntax)
    }
    private func missing(_ range: Range<Int>?, kind: SQLError.Kind = .catalog) -> SQLError {
        SQLError(kind: kind, type: "Catalog", subtype: "MISSING_ENTRY", message: "does not exist", range: range)
    }

    @Test func aMissingNameThatAPendingStatementMakesIsExplained() {
        // The table of a CREATE above.
        #expect(dependence("CREATE TABLE t AS SELECT 1; SELECT 1; FROM t", error: missing(5..<6)).statements.map(\.text) == ["CREATE TABLE t AS SELECT 1"])
        // The database of an ATTACH above, by the file's name; and by its alias.
        let attach = dependence("ATTACH 'https://example.org/data/harbour.duckdb'; FROM harbour.main.ships", error: missing(5..<23))
        #expect(attach == .likely(attach.statements))
        #expect(attach.statements.count == 1)
        #expect(dependence("ATTACH 'a.db' AS fleet; FROM fleet.ships", error: missing(5..<16)).statements.count == 1)
        // A function of a macro above; a quoted name.
        #expect(dependence("CREATE MACRO twice(x) AS x * 2; SELECT twice(2)", error: missing(7..<15)) == .likely(snapshot("CREATE MACRO twice(x) AS x * 2").statements))
        #expect(dependence("CREATE TABLE \"My T\" (a INT); FROM \"My T\"", error: missing(5..<11)).statements.count == 1)
        // An extension that is missing, and an INSTALL above.
        #expect(dependence("INSTALL spatial; LOAD spatial; SELECT st_point(1, 2)", error: missing(nil, kind: .missingExtension)).statements.map(\.text) == ["INSTALL spatial", "LOAD spatial"])
    }

    @Test func aMissingNameThatNoPendingStatementMentionsMayDependOnThem() {
        let unrelated = dependence("CREATE TABLE t AS SELECT 1; FROM other_table", error: missing(5..<16))
        #expect(unrelated == .possible(unrelated.statements))
        #expect(unrelated.note(syntax: editorSyntax) == "May depend on statements above that have not been run yet (CREATE TABLE …). ⇧⌘↩ runs all")
        // The engine did not say where.
        let nowhere = dependence("CREATE TABLE t AS SELECT 1; FROM t", error: missing(nil))
        #expect(nowhere == .possible(nowhere.statements))
    }

    @Test func otherErrorsAndScriptsWithoutPendingStatementsAreErrors() {
        // A column that does not resolve is a mistake whatever was run.
        #expect(dependence("CREATE TABLE t AS SELECT 1 AS a; SELECT b FROM (SELECT 1 AS a)", error: SQLError(kind: .binding, type: "Binder", subtype: "COLUMN_NOT_FOUND", message: "b", range: 7..<8)) == .none)
        #expect(dependence("CREATE TABLE t AS SELECT 1; SELECT 1 +", error: SQLError(kind: .syntax, type: "Parser", message: "syntax")) == .none)
        // Nothing pending above: nothing to wait for.
        #expect(dependence("SELECT 1; FROM t", error: missing(5..<6)) == .none)
        #expect(PendingDependence.none.note(syntax: editorSyntax) == nil)
    }

    @Test func theLineNamesTheFirstAndCountsTheRest() {
        let two = dependence("ATTACH 'x.duckdb'; CREATE TABLE x.t AS SELECT 1; FROM x.t", error: missing(5..<8))
        #expect(two.note(syntax: editorSyntax) == "Depends on statements above that have not been run yet (ATTACH 'x.duckdb' …, 1 more). ⇧⌘↩ runs all")
    }
}

@MainActor @Suite struct PendingStatementsWithDuckDB {
    /// The editor's wiring, without its views: the ledger explains errors to the controller.
    @MainActor final class Tab {
        var ledger = ExecutionLedger()
        var text = ""
        var explained: [PendingDependence] = []
    }

    @Test func aScriptWhoseStatementsDependOnEachOtherIsNotCalledWrong() async throws {
        let scratch = try EditorScratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let syntax = scratch.engine.syntax
        let scheduler = FakeScheduler()
        let controller = LiveQueryController(syntax: syntax, scheduler: scheduler, policy: .patient)
        let log = StateLog()
        log.attach(to: controller)
        controller.attach(session: session)
        let tab = Tab()
        controller.explainError = { error, request in
            let snap = SyntaxSnapshot(text: tab.text, syntax: syntax)
            let dependence = PendingDependence.of(error, in: request.statement, pending: tab.ledger.pending(in: snap, before: request.statement, syntax: syntax), syntax: syntax)
            tab.explained.append(dependence)
            return dependence.note(syntax: syntax)
        }
        func show(_ source: String) async {
            let (text, selection) = marked(source)
            tab.text = text
            controller.update(snapshot: SyntaxSnapshot(text: text, syntax: syntax), selection: selection)
            scheduler.advance(by: 0.15)
            await controller.settle()
            scheduler.advance(by: 1)
        }
        /// What the window does for ⌘↩: run, and tell.
        func run(_ index: Int) async {
            let statement = SyntaxSnapshot(text: tab.text, syntax: syntax).statements[index]
            controller.isRunInFlight = true
            let outcome = await session.run(statement.text, onProgress: nil)
            var succeeded = true
            if case .failed = outcome.status { succeeded = false }
            tab.ledger.record([statement], succeeded: succeeded)
            controller.isRunInFlight = false
            controller.catalogDidChange()
            scheduler.advance(by: 0.15)
            await controller.settle()
            scheduler.advance(by: 1)
        }

        // The pasted script, with a file of this test in place of the one on the network,
        // and a query on what it attaches.
        let file = scratch.directory.appendingPathComponent("harbour.duckdb").path
        let script = "ATTACH '\(file)';\nUSE harbour;\nCREATE TABLE ships AS SELECT 'Aurora' AS name;\nFROM harbour.ships"
        // In USE: not previewed, and no error (it is not a query; nothing is checked against the catalog).
        await show(script.replacingOccurrences(of: "USE harbour;", with: "USE harbour|;"))
        guard case .notPreviewable(.notAQuery, _) = controller.state else { Issue.record("\(log.words)"); return }
        #expect(controller.state.note == "Not previewed: this statement changes the session. ⌘↩ to run")
        // In the query: DuckDB says the table does not exist; the editor says what it waits for.
        await show(script + "|")
        #expect(StateLog.word(controller.state) == "idle")
        #expect(controller.activity == "Depends on statements above that have not been run yet (ATTACH '\(file)' …, 2 more). ⇧⌘↩ runs all")
        #expect(tab.explained.last?.statements.count == 3)
        // They are run, one by one; after the last the query is previewed by itself.
        await run(0)
        #expect(controller.activity?.hasPrefix("Depends on statements above that have not been run yet (USE harbour") == true)
        await run(1)
        await run(2)
        guard case .result(let rows, _, _) = controller.state else { Issue.record("\(log.words) \(controller.activity ?? "")"); return }
        #expect(controller.activity == nil)
        #expect(try await rows.page(offset: 0, count: 1).text(row: 0, column: 0) == "Aurora")
        rows.dispose()

        // A statement that was run and is edited afterwards is pending again.
        let edited = script.replacingOccurrences(of: "'Aurora' AS name", with: "'Borealis' AS name, 1 AS rank") + ";\nFROM harbour.ports"
        await show(edited + "|")
        #expect(tab.explained.last?.statements.map(\.index) == [2])
        #expect(controller.activity?.hasPrefix("May depend on") == true)        // nothing above mentions "ports"

        // A real mistake with nothing pending above is an error as before.
        tab.ledger.record(SyntaxSnapshot(text: edited, syntax: syntax).statements, succeeded: true)
        controller.catalogDidChange()                                     // (what the editor does when it is told of a run)
        await show(edited + "|")
        guard case .error(let error, _) = controller.state else { Issue.record("\(log.words)"); return }
        #expect(error.kind == .catalog)
        // A mistake that no statement above could cure is an error even when some are pending.
        tab.ledger.reset()
        await show(script + ";\nSELECT nam| FROM (SELECT 1 AS name)")
        guard case .error(let column, _) = controller.state else { Issue.record("\(log.words)"); return }
        #expect(column.kind == .binding)
        await instance.close()
    }

    @Test func createThenFromAndAVariable() async throws {
        let scratch = try EditorScratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let syntax = scratch.engine.syntax
        let scheduler = FakeScheduler()
        let controller = LiveQueryController(syntax: syntax, scheduler: scheduler, policy: .patient)
        controller.attach(session: session)
        let tab = Tab()
        controller.explainError = { error, request in
            let snap = SyntaxSnapshot(text: tab.text, syntax: syntax)
            return PendingDependence.of(error, in: request.statement, pending: tab.ledger.pending(in: snap, before: request.statement, syntax: syntax), syntax: syntax).note(syntax: syntax)
        }
        func show(_ text: String) async {
            tab.text = text
            controller.update(snapshot: SyntaxSnapshot(text: text, syntax: syntax), selection: NSRange(location: (text as NSString).length, length: 0))
            scheduler.advance(by: 0.15)
            await controller.settle()
            scheduler.advance(by: 1)
        }
        await show("CREATE TABLE t AS SELECT 42 AS answer;\nFROM t")
        #expect(StateLog.word(controller.state) == "idle")
        #expect(controller.activity == "Depends on statements above that have not been run yet (CREATE TABLE …). ⇧⌘↩ runs all")
        // A variable that was not set is no error in DuckDB (it is NULL): the preview simply shows that.
        await show("SET VARIABLE answer = 42;\nSELECT getvariable('answer') AS a")
        guard case .result(let rows, _, _) = controller.state else { Issue.record("\(controller.state)"); return }
        #expect(try await rows.page(offset: 0, count: 1).isNull(row: 0, column: 0))
        rows.dispose()
        await instance.close()
    }
}
