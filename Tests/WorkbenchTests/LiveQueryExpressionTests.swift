// An item of a select list previewed alone: found, chosen, followed through edits, and
// answered by DuckDB with that one column.
import Foundation
import Testing
import DuckDBEngine
@testable import Workbench

@MainActor @Suite struct PreviewExpressions {
    let targeting = PreviewTargeting(syntax: editorSyntax)
    let text = "WITH s AS (SELECT region, amount * 2 AS doubled FROM sales) SELECT region, sum(doubled) AS revenue, count(*) FROM s GROUP BY region"

    private func snap(_ text: String) -> SyntaxSnapshot { SyntaxSnapshot(text: text, syntax: editorSyntax) }
    private func place(_ needle: String, in text: String) -> Int { (text as NSString).range(of: needle).location }
    private func own(_ node: PreviewNode?, in text: String) -> String? { node.map { (text as NSString).substring(with: NSRange($0.range)) } }

    @Test func theItemsOfSelectListsAreNotPartsButCanBeFound() {
        let snapshot = snap(text)
        let statement = snapshot.statements[0]
        #expect(targeting.nodes(of: statement, in: snapshot).map(\.kind) == [.cte])
        let expressions = targeting.expressions(of: statement)
        #expect(expressions.map { own($0, in: text) } == ["region", "amount * 2", "region", "sum(doubled)", "count(*)"])
        #expect(expressions.map(\.name) == [nil, "doubled", nil, "revenue", nil])
        #expect(expressions.allSatisfy { $0.kind == .expression && $0.handles.isEmpty })
        // The first two are inside the CTE, the others directly in the statement.
        #expect(expressions.map { $0.parent != nil } == [true, true, false, false, false])
    }

    @Test func theInnermostThingAtAPlace() {
        let snapshot = snap(text)
        let statement = snapshot.statements[0]
        func at(_ needle: String, _ offset: Int = 1, length: Int = 0) -> PreviewNode? {
            let start = place(needle, in: text) + offset
            return targeting.innermost(holding: start..<(start + length), of: statement, in: snapshot)
        }
        #expect(own(at("amount"), in: text) == "amount * 2")
        #expect(at("FROM sales")?.kind == .cte)                       // in the CTE, in no item
        #expect(own(at("sum(doubled)", 5), in: text) == "sum(doubled)")
        #expect(at("GROUP BY") == nil)                                // the query itself
        // A selection: what holds all of it.
        #expect(own(at("sum(doubled)", 0, length: 12), in: text) == "sum(doubled)")
        #expect(at("amount * 2 AS doubled FROM", 0, length: 26)?.kind == .cte)
        #expect(at("region, sum", 0, length: 11) == nil)
    }

    @Test func aChosenExpressionIsPreviewedAndFollowedThroughEdits() {
        var snapshot = snap(text)
        let chosen = targeting.innermost(holding: (place("sum(", in: text) + 1)..<(place("sum(", in: text) + 1), of: snapshot.statements[0], in: snapshot)!
        #expect(targeting.pin(chosen, of: snapshot.statements[0]))
        var request = targeting.request(for: NSRange(location: 3, length: 0), in: snapshot)
        #expect(request?.target.kind == .expression && request?.target.name == "revenue")
        #expect(request?.target.title == "expr: revenue" && request?.target.hint == "Preview this expression")
        if case .expression(let alias)? = request?.part?.kind { #expect(alias == "revenue") } else { Issue.record("no expression part") }
        #expect(targeting.crumbs(at: 3).map(\.title) == ["whole query", "expr: revenue"])
        // Typed in front of it: it is still the target, where it is now.
        let edited = text.replacingOccurrences(of: "SELECT region, sum", with: "SELECT region, 1 AS one, sum")
        targeting.textEdited(range: NSRange(location: place("sum(doubled)", in: text), length: 10), delta: 10)
        snapshot = snap(edited)
        request = targeting.request(for: NSRange(location: 3, length: 0), in: snapshot)
        #expect(request?.target.kind == .expression && request?.target.name == "revenue")
        #expect(request.map { (edited as NSString).substring(with: $0.target.range) } == "sum(doubled)")
        // Out again.
        #expect(targeting.widen())
        #expect(targeting.request(for: NSRange(location: 3, length: 0), in: snapshot)?.target.kind == .wholeStatement)
        // An expression inside a CTE has the CTE between it and the whole query.
        let inner = targeting.innermost(holding: (place("amount", in: edited))..<(place("amount", in: edited)), of: snapshot.statements[0], in: snapshot)!
        targeting.pin(inner, of: snapshot.statements[0])
        _ = targeting.request(for: NSRange(location: 3, length: 0), in: snapshot)
        #expect(targeting.crumbs(at: 3).map(\.title) == ["whole query", "s", "expr: doubled"])
        // What was reported can be chosen again (a restored tab).
        let info = targeting.request(for: NSRange(location: 3, length: 0), in: snapshot)!.target
        targeting.reset()
        #expect(targeting.select(info, in: snapshot, cursor: 3))
        #expect(targeting.request(for: NSRange(location: 3, length: 0), in: snapshot)?.target == info)
    }

    @Test func duckDBAnswersWithThatColumn() async throws {
        let scratch = try EditorScratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE sales AS SELECT 'r' || (range % 3) AS region, range AS amount FROM range(30)", onProgress: nil)
        let real = PreviewTargeting(syntax: scratch.engine.syntax)
        let snapshot = SyntaxSnapshot(text: text, syntax: scratch.engine.syntax)
        let node = real.innermost(holding: (place("sum(", in: text) + 1)..<(place("sum(", in: text) + 1), of: snapshot.statements[0], in: snapshot)!
        let outcome = await session.preview(text, target: node.engine, policy: .patient)
        guard case .result(let handle) = outcome else {
            Issue.record("no result: \(outcome)")
            return
        }
        // (An aggregate comes with what it is grouped by.)
        #expect(handle.columns.map(\.name) == ["region", "revenue"])
        let page = try await handle.page(offset: 0, count: 10)
        #expect(page.rowCount == 3)
        await session.close()
    }
}
