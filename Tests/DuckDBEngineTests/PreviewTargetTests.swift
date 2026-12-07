// The parts of a statement that can be previewed on their own.
import Foundation
import Testing
@testable import DuckDBEngine
import DuckDBEngineMock

@Suite struct PreviewTargets {
    let syntax: SQLSyntax
    init() throws { syntax = try DuckDBSyntax.make() }

    func describe(_ text: String) -> [String] {
        syntax.parts(of: text).compactMap { target -> String? in
            let kind: String
            switch target.kind {
            case .statement: kind = "statement"
            case .cte(let name): kind = "cte \(name)"
            case .subquery: kind = "subquery"
            case .setOperand: kind = "branch"
            case .expression: return nil            // (the items of select lists have tests of their own)
            }
            return "\(String(repeating: "  ", count: target.depth))\(kind): \(substring(text, target.range)!.replacingOccurrences(of: "\n", with: " "))"
        }
    }

    @Test func ctesSubqueriesAndBranchesWithTheirPlaces() throws {
        let text = """
            WITH big AS (SELECT * FROM orders WHERE total > 100),
                 per_customer AS (SELECT customer_id, count(*) AS n FROM big GROUP BY ALL)
            SELECT c.name, p.n
            FROM customers c JOIN per_customer p USING (customer_id)
            WHERE c.id IN (SELECT customer_id FROM big)
            """
        #expect(describe(text) == [
            "statement: " + text.replacingOccurrences(of: "\n", with: " "),
            "  cte big: SELECT * FROM orders WHERE total > 100",
            "  cte per_customer: SELECT customer_id, count(*) AS n FROM big GROUP BY ALL",
            "  subquery: SELECT customer_id FROM big",
        ])
        let targets = syntax.parts(of: text)
        #expect(targets.map(\.id) == [0, 1, 2, 3])
        #expect(targets.map(\.parent) == [nil, 0, 0, 0])
        let big = targets[1]
        #expect(substring(text, big.nameRange) == "big")
        #expect(big.nameRange?.lowerBound == 5)
        // Used in the second CTE and in the subquery.
        #expect(big.references.count == 2)
        #expect(big.references.allSatisfy { substring(text, $0) == "big" })
        #expect(big.references[0].lowerBound > big.range.upperBound)
        #expect(targets[2].references.count == 1 && substring(text, targets[2].references[0]) == "per_customer")
        #expect(!big.isRecursive)

        // What is run for each.
        #expect(syntax.previewSQL(for: targets[0], in: text)?.sql == text)
        #expect(syntax.previewSQL(for: big, in: text)?.sql == "WITH big AS (SELECT * FROM orders WHERE total > 100)\nFROM big")
        #expect(syntax.previewSQL(for: targets[2], in: text)?.sql ==
                "WITH big AS (SELECT * FROM orders WHERE total > 100),\nper_customer AS (SELECT customer_id, count(*) AS n FROM big GROUP BY ALL)\nFROM per_customer")
        let subquery = try #require(syntax.previewSQL(for: targets[3], in: text))
        #expect(subquery.sql.hasSuffix("\nFROM (\nSELECT customer_id FROM big\n)"))
        #expect(subquery.sql.hasPrefix("WITH big AS ("))
        // A place in the derived statement is a place in the original.
        let inDerived = (subquery.sql as NSString).range(of: "customer_id FROM big\n)")
        let back = try #require(subquery.originalRange(of: inDerived.location..<(inDerived.location + 11)))
        #expect(substring(text, back) == "customer_id")
        #expect(back.lowerBound > targets[2].range.upperBound)
        #expect(subquery.originalRange(of: 0..<4) == nil)                  // "WITH" was added
        // A target of another text is not answered.
        #expect(syntax.previewSQL(for: big, in: text + " ") != nil)
        #expect(syntax.previewSQL(for: big, in: "SELECT 1") == nil)
    }

    @Test func nestingShadowingAndSetOperations() {
        let text = """
            WITH a AS (SELECT 1 AS x),
                 b AS (WITH a AS (SELECT 2 AS x) SELECT * FROM a UNION ALL SELECT * FROM a)
            SELECT * FROM a UNION SELECT * FROM b EXCEPT (SELECT 3)
            """
        #expect(describe(text) == [
            "statement: " + text.replacingOccurrences(of: "\n", with: " "),
            "  cte a: SELECT 1 AS x",
            "  cte b: WITH a AS (SELECT 2 AS x) SELECT * FROM a UNION ALL SELECT * FROM a",
            "    cte a: SELECT 2 AS x",
            "    branch: SELECT * FROM a",
            "    branch: SELECT * FROM a",
            "  branch: SELECT * FROM a",
            "  branch: SELECT * FROM b",
            "  branch: (SELECT 3)",
            "    subquery: SELECT 3",
        ])
        let targets = syntax.parts(of: text)
        // The two uses inside b belong to the inner a; the one in the main query to the outer a.
        #expect(targets[3].references.count == 2)
        #expect(targets[1].references.count == 1)
        #expect(targets[1].references[0].lowerBound > targets[2].range.upperBound)
        #expect(targets.map(\.depth) == [0, 1, 1, 2, 2, 2, 1, 1, 1, 2])
        // The inner a hides the outer one in what is run for a branch inside b.
        #expect(syntax.previewSQL(for: targets[4], in: text)?.sql == "WITH a AS (SELECT 2 AS x)\nFROM (\nSELECT * FROM a\n)")
        // The inner CTE itself: the outer a is not in the way.
        #expect(syntax.previewSQL(for: targets[3], in: text)?.sql == "WITH a AS (SELECT 2 AS x)\nFROM a")
        // A branch of the main query sees both outer CTEs.
        #expect(syntax.previewSQL(for: targets[7], in: text)?.sql.hasSuffix("\nFROM (\nSELECT * FROM b\n)") == true)
    }

    @Test func fromFirstNonASCIIRecursiveAndThingsThatAreNotQueries() {
        let text = "FROM (FROM \"täble 🦆\" SELECT \"ü\") AS t SELECT count(*), trim(BOTH FROM name), extract(year FROM d), (1 + 2)"
        #expect(describe(text) == ["statement: " + text, "  subquery: FROM \"täble 🦆\" SELECT \"ü\""])
        let recursive = "WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM r WHERE n < 5), \"Ünï\" AS (FROM r) SELECT * FROM \"Ünï\", r"
        let targets = syntax.parts(of: recursive)
        #expect(targets[1].isRecursive)
        #expect(targets[1].references.count == 2)                    // in the second CTE and in the main query, not the one in its own body
        #expect(syntax.previewSQL(for: targets[1], in: recursive)?.sql.hasPrefix("WITH RECURSIVE r(n) AS (") == true)
        let quoted = targets.first { $0.kind == .cte(name: "\"Ünï\"") }
        #expect(quoted?.references.count == 1)
        #expect(syntax.previewSQL(for: quoted!, in: recursive)?.sql.hasSuffix("\nFROM \"Ünï\"") == true)
        // Not queries: nothing to preview.
        #expect(syntax.parts(of: "INSERT INTO t SELECT * FROM (SELECT 1)").isEmpty)
        #expect(syntax.parts(of: "CREATE TABLE t AS (SELECT 1)").isEmpty)
        #expect(syntax.parts(of: "").isEmpty)
        #expect(syntax.parts(of: "   -- nothing").isEmpty)
    }

    @Test func textThatDoesNotParseStillHasItsFinishedParts() {
        // The main query is being typed; the CTE is complete.
        let typing = "WITH done AS (SELECT 1 AS x) SELECT x, FROM done WHERE (x >"
        #expect(describe(typing) == ["statement: " + typing, "  cte done: SELECT 1 AS x"])
        #expect(syntax.parts(of: typing)[1].references.count == 1)
        // An open parenthesis: the part is not there yet, nothing crashes.
        #expect(describe("SELECT * FROM (SELECT 1").count == 1)
        #expect(describe("WITH a AS (SELECT 'unclosed").count == 1)
        #expect(describe("WITH a AS () SELECT 1").count == 1)
        #expect(describe(")))) SELECT ((((").isEmpty)
        _ = syntax.parts(of: "WITH , AS ( ( ) UNION UNION ALL")
    }

    @Test func findingThemIsCheap() {
        let cte = (0..<30).map { "c\($0) AS (SELECT a, b, c FROM t\($0) WHERE x IN (SELECT y FROM u\($0)) UNION ALL SELECT 1, 2, 3)" }.joined(separator: ",\n")
        let text = "WITH \(cte)\nSELECT * FROM c0 JOIN c29 USING (a)"
        // The best of twenty passes: what a pass costs, not what else the machine was doing.
        var count = 0, each = Double.infinity
        for _ in 0..<20 {
            let started = Date()
            count = syntax.parts(of: text).count
            each = min(each, Date().timeIntervalSince(started))
        }
        #expect(count == 1 + 30 * 4)
        print("previewTargets: \(text.utf8.count) bytes, \(count) targets, \(String(format: "%.2f", each * 1000)) ms")
        #expect(each < TestTiming.bound(0.05), "\(each) s for one pass")
    }
}

@Suite struct PreviewingAPart {
    @Test func aCTEAndASubqueryShowTheirOwnRows() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE orders AS SELECT i AS id, i % 10 AS customer_id, i * 1.5 AS total FROM range(1000) t(i)", onProgress: nil)
        let text = """
            WITH big AS (SELECT * FROM orders WHERE total > 1000),
                 per_customer AS (SELECT customer_id, count(*) AS n FROM big GROUP BY ALL ORDER BY customer_id)
            SELECT sum(n) FROM per_customer WHERE customer_id IN (SELECT customer_id FROM big WHERE id > 990)
            """
        let targets = instance.syntaxForTests.previewTargets(in: text)
        func rows(_ target: PreviewTarget) async throws -> ResultHandle {
            guard case .result(let handle) = await session.preview(text, target: target, policy: PreviewPolicy(rowLimit: 100, timeBudget: TestTiming.patience)) else {
                throw EngineError.failed("no preview of target \(target.id)")
            }
            return handle
        }
        #expect(try await rows(targets[0]).rowCount == 1)
        let big = try await rows(targets[1])
        #expect(big.rowCount == 100 && !big.isComplete)                 // 333 rows, cut at the limit
        #expect(big.columns.map(\.name) == ["id", "customer_id", "total"])
        let perCustomer = try await rows(targets[2])
        #expect(perCustomer.rowCount == 10 && perCustomer.columns.map(\.name) == ["customer_id", "n"])
        let subquery = try await rows(targets[3])
        #expect(subquery.rowCount == 9 && subquery.columns.map(\.name) == ["customer_id"])
        await instance.close()
    }

    @Test func errorsPointIntoTheOriginalAndOuterColumnsAreNotAMistake() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE orders AS SELECT i AS id, i % 10 AS customer_id FROM range(100) t(i)", onProgress: nil)
        _ = await session.run("CREATE TABLE customers AS SELECT i AS id, 'c' || i AS name FROM range(10) t(i)", onProgress: nil)
        let syntax = instance.syntaxForTests

        // A mistake inside a CTE: its place in the whole text.
        let wrong = "WITH ü AS (SELECT 'ü🦆' AS s, nope FROM orders) SELECT * FROM ü"
        let cte = syntax.parts(of: wrong)[1]
        guard case .failed(let error) = await session.preview(wrong, target: cte, policy: .patient) else { Issue.record("no error"); return }
        #expect(substring(wrong, error.range) == "nope")
        #expect(error.subtype != SQLError.dependsOnOuterQuery)

        // A correlated subquery cannot run alone.
        let correlated = "SELECT name, (SELECT count(*) FROM orders o WHERE o.customer_id = c.id) AS n FROM customers c"
        let part = try #require(syntax.parts(of: correlated).first { $0.kind == .subquery })
        guard case .failed(let depends) = await session.preview(correlated, target: part, policy: .patient) else { Issue.record("the correlated subquery ran"); return }
        #expect(depends.subtype == SQLError.dependsOnOuterQuery)
        #expect(depends.range == part.range)
        // The same subquery without the outer column runs.
        let plain = "SELECT name, (SELECT count(*) FROM orders o WHERE o.customer_id = 3) AS n FROM customers c"
        let alone = try #require(syntax.parts(of: plain).first { $0.kind == .subquery })
        guard case .result(let handle) = await session.preview(plain, target: alone, policy: .patient) else { Issue.record("no preview"); return }
        #expect(try await handle.page(offset: 0, count: 1).text(row: 0, column: 0) == "10")

        // The rules hold for parts too.
        let remote = "WITH r AS (SELECT * FROM 'https://example.com/x.csv') SELECT * FROM r"
        guard case .notPreviewable(.remotePreviewsOff) = await session.preview(remote, target: syntax.parts(of: remote)[1], policy: PreviewPolicy(remotePreviews: .off)) else { Issue.record("remote part previewed"); return }
        let stale = PreviewTarget(id: 7, kind: .subquery, range: 0..<3)
        guard case .notPreviewable(.empty) = await session.preview(plain, target: stale, policy: .patient) else { Issue.record("a stale target was run"); return }
        await instance.close()
    }

    @Test func theMockPreviewsPartsToo() async throws {
        let engine = MockEngine()
        let instance = try await engine.open(.memory, options: InstanceOptions())
        let session = try instance.newSession()
        let text = "WITH c AS (SELECT * FROM customers) SELECT * FROM c WHERE id IN (SELECT outer_ref FROM orders)"
        let targets = engine.syntax.parts(of: text)
        guard case .result(let handle) = await session.preview(text, target: targets[1], policy: .patient) else { Issue.record("no preview"); return }
        #expect(handle.columns.count == 6)
        guard case .failed(let error) = await session.preview(text, target: targets[2], policy: .patient) else { Issue.record("no refusal"); return }
        #expect(error.subtype == SQLError.dependsOnOuterQuery && error.range == targets[2].range)
    }
}

extension Instance {
    /// The engine's syntax, for tests that have only the instance at hand.
    var syntaxForTests: SQLSyntax { (self as! LocalInstance).syntax }
}

extension SQLSyntax {
    /// The targets that are parts of the statement's structure. (The items of select lists
    /// stand behind them and have tests of their own: `ExpressionsAsTargets`.)
    func parts(of text: String) -> [PreviewTarget] {
        previewTargets(in: text).filter { if case .expression = $0.kind { return false }; return true }
    }
}
