// A session whose attached databases are still being put back after a relaunch: what is
// missing meanwhile is not the statement's fault.
import Foundation
import Testing
import DuckDBEngine
import DuckDBEngineMock
@testable import Workbench

@MainActor @Suite struct RestoringASession {
    @Test func whatIsExplainedAndWhatIsNot() {
        let statement = snapshot("FROM ship.crew").statements[0]
        let missing = SQLError(kind: .catalog, type: "Catalog", message: "does not exist", range: 5..<14)
        let column = SQLError(kind: .binding, type: "Binder", subtype: "COLUMN_NOT_FOUND", message: "no such column", range: 0..<4)
        let restoring = PreviewErrorExplanation.explain(missing, in: statement, pending: [], isRestoring: true, syntax: editorSyntax)
        #expect(restoring?.note == "Waiting for attached databases to be restored…")
        #expect(restoring?.dependence == PendingDependence.none)
        // A mistake that no database would cure is a mistake while restoring as well.
        #expect(PreviewErrorExplanation.explain(column, in: statement, pending: [], isRestoring: true, syntax: editorSyntax) == nil)
        // Afterwards a missing name is an error again, unless statements above explain it.
        #expect(PreviewErrorExplanation.explain(missing, in: statement, pending: [], isRestoring: false, syntax: editorSyntax) == nil)
        let script = snapshot("ATTACH 'ship.duckdb'; FROM ship.crew")
        let waiting = PreviewErrorExplanation.explain(missing, in: script.statements[1], pending: [script.statements[0]], isRestoring: false, syntax: editorSyntax)
        #expect(waiting?.note.hasPrefix("Depends on statements above") == true)
        #expect(waiting?.dependence.statements.count == 1)
        // Restoring comes first: the databases are on their way whatever the script says.
        #expect(PreviewErrorExplanation.explain(missing, in: script.statements[1], pending: [script.statements[0]], isRestoring: true, syntax: editorSyntax)?.note == PreviewErrorExplanation.restoring)
    }

    @Test func theMocksMissingTableIsACalmNoteUntilTheRestoreIsOverAndThenLookedAtAgain() async throws {
        let engine = MockEngine()
        engine.latency = 0
        let instance = try await engine.open(.memory, options: InstanceOptions())
        let scheduler = FakeScheduler()
        let controller = LiveQueryController(syntax: engine.syntax, scheduler: scheduler)
        let log = StateLog()
        log.attach(to: controller)
        controller.attach(session: try instance.newSession())
        final class Window { var isRestoring = true }
        let window = Window()
        controller.explainError = { error, request in
            PreviewErrorExplanation.explain(error, in: request.statement, pending: [], isRestoring: window.isRestoring, syntax: engine.syntax)?.note
        }
        // The mock has no table called nope: a catalog error.
        let text = "SELECT * FROM nope WHERE x > 1"
        controller.update(statement: SyntaxSnapshot(text: text, syntax: engine.syntax).statements[0], cursor: 30)
        scheduler.advance(by: 0.15)
        await controller.settle()
        scheduler.advance(by: 1)
        #expect(log.words == ["waiting", "idle"])
        #expect(controller.activity == "Waiting for attached databases to be restored…")
        // The restore is over (what the editor does when `isRestoringSession` is cleared).
        window.isRestoring = false
        controller.catalogDidChange()
        #expect(log.last == "waiting")
        #expect(controller.activity == nil)
        scheduler.advance(by: 0.15)
        await controller.settle()
        scheduler.advance(by: 1)
        #expect(log.last == "error(14..<18, \(text))")
        await instance.close()
    }
}
