// How a statement was executed, for every result (previews too), and its plan without running it.
import Foundation
import Testing
@testable import DuckDBEngine
import DuckDBEngineMock

@Suite struct ExecutionTraces {
    static func names(_ node: OperatorProfile) -> [String] { [node.name] + node.children.flatMap(names) }

    @Test func theStatementsTimeIsTheOneOfTheGroupWithItsText() {
        // The groups come without names and in no fixed order; three of them have a "total_time".
        let planner = ["binding_time": "0.0001", "total_time": "0.00012"]
        let optimizer = ["join_order": "0.00003", "total_time": "0.00009"]
        let query = ["sql": "SELECT 1", "cpu_time": "0.2", "total_time": "0.041"]
        let memory = ["peak_buffer_memory": "1024"]
        for order in [[planner, optimizer, query, memory], [query, planner, memory, optimizer], [optimizer, memory, planner, query]] {
            var totals: [String: String] = [:]
            for group in order { NativeConnection.add(group: group, to: &totals) }
            #expect(totals["total_time"] == "0.041" && totals["cpu_time"] == "0.2" && totals["binding_time"] == "0.0001" && totals["peak_buffer_memory"] == "1024")
        }
        // Without the query's group there is no time rather than another group's.
        var totals: [String: String] = [:]
        NativeConnection.add(group: planner, to: &totals)
        #expect(totals["total_time"] == nil && totals["binding_time"] == "0.0001")
    }

    @Test func everyResultHasItsOwnAlsoPreviewsAndParts() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE big AS SELECT i AS id, i % 100 AS k FROM range(500000) t(i)", onProgress: nil)
        _ = await session.run("CREATE TABLE dim AS SELECT i AS k, 'g' || (i % 7) AS grp FROM range(100) t(i)", onProgress: nil)
        let text = "SELECT grp, count(*) AS n FROM big JOIN dim USING (k) GROUP BY grp ORDER BY n DESC"

        let run = try #require(await session.run(text, onProgress: nil).result)
        let full = try #require(run.profile)
        #expect(!full.isPreview && full.rowLimit == nil)
        #expect(full.operators == (await session.lastProfile()))
        #expect((full.statistics?.seconds ?? 0) > 0)
        // The statement's time, not the planner's or the optimizer's: it holds at least the time of binding.
        let binding = try #require(full.statistics?.metrics["binding_time"].flatMap { Double($0) })
        #expect((full.statistics?.seconds ?? 0) >= binding, "\(String(describing: full.statistics?.seconds)) \(binding)")

        // A preview has its own, marked, without the engine's table and limit; the session's "last" stays the run's.
        guard case .result(let preview) = await session.preview("SELECT * FROM big WHERE id >= 1000", policy: PreviewPolicy(rowLimit: 50, timeBudget: TestTiming.patience)) else { Issue.record("no preview"); return }
        let limited = try #require(preview.profile)
        #expect(limited.isPreview && limited.rowLimit == 50)
        let operators = ExecutionTraces.names(limited.operators)
        #expect(!operators.contains { $0.contains("CREATE_TABLE") || $0 == "QUERY" || $0.contains("LIMIT") }, "\(operators)")
        #expect(operators.contains { $0.contains("SCAN") }, "\(operators)")
        // It stopped early: far fewer rows than the table has.
        let scan = try #require(([limited.operators] + limited.operators.children).first { $0.name.contains("SCAN") } ?? limited.operators.children.first?.children.first)
        #expect(scan.rows < 500_000, "\(scan)")
        #expect(await session.lastProfile() == full.operators)
        // Two results, two traces, whatever came later.
        #expect(run.profile == full && preview.profile == limited)

        // A part of a statement: the plan of that part.
        let withCTE = "WITH counts AS (SELECT k, count(*) AS n FROM big GROUP BY k) SELECT grp, sum(n) FROM counts JOIN dim USING (k) GROUP BY grp"
        let target = scratch.engine.syntax.previewTargets(in: withCTE)[1]
        guard case .result(let part) = await session.preview(withCTE, target: target, policy: PreviewPolicy(rowLimit: 500, timeBudget: TestTiming.patience)) else { Issue.record("no preview of the part"); return }
        let partOperators = ExecutionTraces.names(try #require(part.profile).operators)
        #expect(partOperators.contains { $0.contains("GROUP_BY") || $0.contains("AGGREGATE") } && !partOperators.contains { $0.contains("JOIN") }, "\(partOperators)")

        // Results in memory and rows of statements that are not queries have one too; a sorted view has none of its own.
        _ = await session.run("BEGIN", onProgress: nil)
        #expect(await session.run("SELECT count(*) FROM big", onProgress: nil).result?.profile?.isPreview == false)
        _ = await session.run("ROLLBACK", onProgress: nil)
        #expect(try await run.sorted(by: [SortKey(column: 1)]).profile == nil)
        await instance.close()
    }

    @Test func thePlanWithoutRunning() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE big AS SELECT i AS id, i % 100 AS k FROM range(500000) t(i)", onProgress: nil)
        _ = await session.run("CREATE TABLE dim AS SELECT i AS k, 'g' || (i % 7) AS grp FROM range(100) t(i)", onProgress: nil)
        let plan = try #require(await session.explain("SELECT grp, count(*) FROM big JOIN dim USING (k) WHERE id > 10 GROUP BY grp", policy: .standard))
        func all(_ node: OperatorProfile) -> [OperatorProfile] { [node] + node.children.flatMap(all) }
        let nodes = all(plan)
        #expect(nodes.contains { $0.name.contains("JOIN") } && nodes.filter { $0.name.contains("SCAN") }.count == 2, "\(nodes.map(\.name))")
        #expect(nodes.allSatisfy { $0.seconds == 0 && $0.rows == 0 })
        #expect(nodes.contains { ($0.estimatedRows ?? 0) > 0 })
        #expect(nodes.contains { $0.details["Table"]?.hasSuffix("big") == true })
        // A statement that changes something has a plan, and planning it changes nothing.
        let delete = try #require(await session.explain("DELETE FROM big WHERE id < 1000", policy: .standard))
        #expect(ExecutionTraces.names(delete).contains { $0.contains("DELETE") })
        #expect(try await scalar(session, "SELECT count(*) FROM big") == "500000")
        // None where it is not safe or not possible.
        #expect(await session.explain("SELECT * FROM 'https://example.com/x.parquet'", policy: .standard) == nil)
        #expect(await session.explain("SELECT * FROM no_such_table", policy: .standard) == nil)
        #expect(await session.explain("COPY big TO '\(scratch.file("never.csv").path)'", policy: .standard) == nil)
        #expect(await session.explain("SELECT 1; SELECT 2", policy: .standard) == nil)
        #expect(!FileManager.default.fileExists(atPath: scratch.file("never.csv").path))
        await instance.close()
    }

    @Test func whatProfilingCostsAPreview() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE t AS SELECT i AS id, i % 100 AS k, 'name ' || i AS name FROM range(200000) r(i)", onProgress: nil)
        let text = "SELECT k, count(*) AS n, max(name) FROM t WHERE id > 1000 GROUP BY k ORDER BY n DESC"
        func previews(_ count: Int) async -> Double {
            let started = Date()
            for _ in 0..<count {
                guard case .result(let handle) = await session.preview(text, policy: PreviewPolicy(timeBudget: TestTiming.patience)) else { continue }
                handle.dispose()
            }
            return Date().timeIntervalSince(started) / Double(count)
        }
        _ = await previews(20)
        let with = await previews(150)
        _ = await session.run("SET enable_profiling = 'no_output'", onProgress: nil)       // as it is
        _ = await session.run("PRAGMA disable_profiling", onProgress: nil)
        let without = await previews(150)
        print("a preview with profiling: \(String(format: "%.2f", with * 1000)) ms; without: \(String(format: "%.2f", without * 1000)) ms")
        #expect(with < TestTiming.bound(1))
        await instance.close()
    }

    @Test func theMockHasTracesAndPlans() async throws {
        let engine = MockEngine()
        let instance = try await engine.open(.memory, options: InstanceOptions())
        let session = try instance.newSession()
        let run = try #require(await session.run("SELECT * FROM customers", onProgress: nil).result)
        #expect(run.profile?.isPreview == false && run.profile?.operators.children.isEmpty == false)
        guard case .result(let preview) = await session.preview("SELECT * FROM customers", policy: PreviewPolicy(rowLimit: 100, timeBudget: TestTiming.patience)) else { Issue.record("no preview"); return }
        #expect(preview.profile?.isPreview == true && preview.profile?.rowLimit == 100)
        let plan = try #require(await session.explain("DELETE FROM customers", policy: .standard))
        #expect(plan.seconds == 0 && plan.estimatedRows != nil)
        #expect(await session.explain("SELECT * FROM nope", policy: .standard) == nil)
        #expect(await session.explain("SELECT * FROM 'https://example.com/x.csv'", policy: .standard) == nil)
    }
}
