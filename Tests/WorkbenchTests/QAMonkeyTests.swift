// QA: a monkey at the window's models, with DuckDB itself: runs, cancels, previews, sorts,
// statistics, pages, kept results, tabs opened and closed, the terminal and back, in a random
// order that a seed fixes. It must not trap, must not hang (a watchdog ends the process with
// the step it was at), and must leave the window usable and nothing behind.
import Foundation
import Testing
import DuckDBEngine
@testable import Workbench

@Suite(.serialized) @MainActor struct QAMonkey {
    static let statements = [
        "SELECT range AS i, range % 7 AS g, 'n' || range AS s FROM range(50000)",
        "SELECT * FROM t ORDER BY i DESC",
        "SELECT g, count(*) AS n, avg(i) AS a FROM t GROUP BY ALL",
        "SELECT count(*) FROM range(100000000000)",                 // long: to be cancelled
        "SELECT nope FROM t",
        "INSERT INTO t SELECT range, range % 7, 'm' FROM range(100)",
        "CREATE TABLE IF NOT EXISTS u AS SELECT 1 AS one",
        "DROP TABLE IF EXISTS u",
        "BEGIN", "COMMIT", "ROLLBACK",
        "SELECT * FROM test_all_types()",
        "SELECT 1; SELECT 2; SELECT nope; SELECT 4",
        "EXPLAIN ANALYZE SELECT count(*) FROM t",
        "",
    ]

    func monkey(seed: UInt64, steps: Int, file: Bool) async throws -> [String] {
        var random = QARandom(state: seed)
        func pick(_ n: Int) -> Int { Int(random.next() % UInt64(n)) }
        let scratch = try QAScratch()
        let location: DatabaseLocation = file ? .file(scratch.file("monkey.duckdb")) : .memory
        let model = try await scratch.window(location, persistent: true)
        model.resultBudget.limit = 2 << 20
        await qaRun(model, "CREATE TABLE t AS SELECT range AS i, range % 7 AS g, 'n' || range AS s FROM range(50000)")
        let statistics = StatisticsModel()
        statistics.isActive = true
        var log: [String] = []
        var last = "start"
        // The watchdog: a step that does not come back in 60 s is a hang.
        let watchdog = Task.detached { [steps] in
            var seen = ""
            var stuck = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                let now = await MainActor.run { last }
                if now == seen { stuck += 1 } else { stuck = 0; seen = now }
                if stuck >= 30 { fatalError("QA monkey (seed \(seed), \(steps) steps) hangs at: \(now)") }
            }
        }
        defer { watchdog.cancel() }
        for step in 0..<steps {
            guard model.phase == .open || model.phase == .suspended else { log.append("phase \(model.phase) at \(step)"); break }
            let tab = model.tabs[pick(model.tabs.count)]
            let action = pick(16)
            last = "step \(step) action \(action)"
            switch action {
            case 0, 1, 2:
                guard model.phase == .open, !tab.isRunning else { continue }
                let sql = Self.statements[pick(Self.statements.count)]
                tab.text = sql
                tab.run(model.engine.syntax.statements(in: sql))
                if pick(3) == 0 { await tab.waitForRun() }
            case 3:
                tab.cancelRun()
                if pick(2) == 0 { await tab.waitForRun() }
            case 4:
                guard let session = tab.session, !tab.isInTransaction else { continue }
                let sql = Self.statements[pick(3)]
                guard let statement = model.engine.syntax.statements(in: sql).first else { continue }
                tab.previewChanged(.waiting)
                switch await session.preview(sql, policy: .patient) {
                case .result(let handle): tab.previewChanged(.result(handle, statement: statement, elapsed: 0.01))
                case .failed(let error): tab.previewChanged(.error(error, statement: statement))
                case .paused: tab.previewChanged(.paused(statement: statement))
                case .notPreviewable(let refusal): tab.previewChanged(.notPreviewable(refusal, statement: statement))
                case .interrupted: tab.previewChanged(.idle)
                }
            case 5:
                if let slot = tab.visibleSlot, !slot.base.columns.isEmpty {
                    let column = pick(slot.base.columns.count)
                    if pick(2) == 0 { await slot.toggleSort(column: column) } else { Task { await slot.toggleSort(column: column) } }
                    if let notice = slot.sortNotice, !notice.contains("closed"), !notice.contains("not available") { log.append("sort notice at \(step): \(notice)") }
                }
            case 6:
                statistics.show(tab.visibleSlot?.current)
                if pick(2) == 0 { statistics.isActive.toggle() }
            case 7:
                if let slot = tab.visibleSlot {
                    let handle = slot.current
                    let offset = pick(max(1, handle.rowCount))
                    do { _ = try await handle.page(offset: offset, count: 200) } catch {
                        // A page of the grid on screen that cannot be read: QA-02 / QA-03 when the rows were taken away.
                        if tab.history.viewed == nil, !tab.isRunning { log.append("page of the visible grid failed at \(step): \(error)") }
                    }
                }
            case 8:
                _ = tab.keepPreview(sql: "kept")
            case 9:
                if let entry = tab.history.entries.randomElement(using: &random) {
                    switch pick(4) {
                    case 0: tab.history.view(entry)
                    case 1: tab.history.setPinned(entry, !entry.isPinned)
                    case 2: tab.history.remove(entry)
                    default: tab.history.step(pick(2) == 0 ? 1 : -1)
                    }
                }
            case 10:
                if pick(4) == 0 { tab.history.clear(includingPinned: pick(2) == 0) } else { tab.history.view(nil) }
            case 11:
                if model.tabs.count < 6 { model.newTab(text: "SELECT 1") } else { model.select(pick(model.tabs.count)) }
            case 12:
                if model.tabs.count > 1 { model.closeTab(at: pick(model.tabs.count)) }
            case 13:
                // (Not in memory: the database does not survive a visit to the terminal there, QA-25.)
                if file, pick(6) == 0 {
                    statistics.show(nil)
                    await model.suspend()
                    try await model.resume()
                }
            case 14:
                if tab.runs.count > 1 { tab.selectRun(pick(tab.runs.count)) }
                _ = tab.paneState()
            default:
                model.refreshCatalog()
                if pick(3) == 0 { await model.waitForCatalog() }
            }
            _ = model.selectedTab?.paneState()
            if pick(4) == 0 { await Task.yield() }
        }
        last = "the end"
        for tab in model.tabs { tab.cancelRun(); await tab.waitForRun() }
        // Usable afterwards: every tab can leave a transaction and count.
        for tab in model.tabs {
            await qaRun(model, "ROLLBACK", tab: tab)
            await qaRun(model, "SELECT count(*) FROM t", tab: tab)
            if tab.visibleSlot == nil { log.append("a tab cannot run a query at the end: \(tab.paneState().status) \(String(describing: tab.runs.last?.outcome))") }
        }
        statistics.show(nil)
        await model.close()
        if case .file(let url) = location, scratch.engine.openInstance(at: url) != nil { log.append("the file is still open after close()") }
        return log
    }

    /// (More seeds with QA_SOAK=1.)
    @Test(arguments: (qaSoak ? [1, 2, 3, 4, 5, 6] : [1]) as [UInt64]) func inMemory(seed: UInt64) async throws {
        let log = try await monkey(seed: seed, steps: 400, file: false)
        // Pages of a visible grid whose rows were taken away are QA-02 and QA-03; anything else is new.
        let other = log.filter { !$0.hasPrefix("page of the visible grid failed") }
        #expect(other.isEmpty, "\(other)")
        if !log.isEmpty { print("QA monkey memory seed \(seed): \(log.count) notes, first: \(log.prefix(3))") }
    }

    @Test(arguments: (qaSoak ? [11, 12, 13, 14] : [11]) as [UInt64]) func onAFile(seed: UInt64) async throws {
        let log = try await monkey(seed: seed, steps: 400, file: true)
        let other = log.filter { !$0.hasPrefix("page of the visible grid failed") }
        #expect(other.isEmpty, "\(other)")
        if !log.isEmpty { print("QA monkey file seed \(seed): \(log.count) notes, first: \(log.prefix(3))") }
    }
}
