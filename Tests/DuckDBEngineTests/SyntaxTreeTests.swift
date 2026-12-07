// DuckDB's parse of a statement as a tree with places, and what the preview targets take from it.
import Foundation
import Testing
@testable import DuckDBEngine

@Suite struct TheParseTree {
    let syntax: SQLSyntax
    init() throws { syntax = try DuckDBSyntax.make() }
    func text(_ node: SyntaxNode?, in sql: String) -> String? { node?.range.map { (sql as NSString).substring(with: NSRange($0)) } }

    @Test func aQueryWithEverythingInIt() throws {
        let sql = "with c as (select a, b as bb from t where x > 1), d(k) as materialized (select 1) select c.a, count(*) as n, f(a, b + 1) from c join u on c.a = u.a "
            + "left join (select 1 as k) s using (k) where c.a in (select z from v) group by c.a union all select 1, 2, 3 order by n desc limit 5"
        let tree = try #require(syntax.tree(of: sql))
        #expect(tree.root.isSetOperation && tree.root.attributes["setop_type"] != nil)
        #expect(text(tree.root, in: sql) == sql)
        // The branches: the first with everything up to UNION, the last without the ORDER BY that is the union's.
        let operands = tree.root.operands
        #expect(operands.count == 2)
        #expect(text(operands[0], in: sql)?.hasPrefix("select c.a, count(*) as n") == true && text(operands[0], in: sql)?.hasSuffix("group by c.a") == true)
        #expect(text(operands[1], in: sql) == "select 1, 2, 3" && !operands[1].isRangeExact)
        #expect(tree.root.orderBy.compactMap { text($0, in: sql) } == ["n"])
        // The WITH clause.
        let ctes = tree.root.commonTableExpressions + operands.flatMap(\.commonTableExpressions)
        #expect(ctes.compactMap { $0.attributes["name"] }.sorted() == ["c", "d"])
        let c = try #require(ctes.first { $0.attributes["name"] == "c" })
        #expect(text(c, in: sql) == "c as (select a, b as bb from t where x > 1)")
        #expect(text(c.children.first, in: sql) == "select a, b as bb from t where x > 1")
        #expect(text(ctes.first { $0.attributes["name"] == "d" }, in: sql) == "d(k) as materialized (select 1)")
        // A SELECT: its list with aliases, its FROM with joins and conditions, WHERE, GROUP BY.
        let first = operands[0]
        #expect(first.selectItems.compactMap { text($0, in: sql) } == ["c.a", "count(*)", "f(a, b + 1)"])
        #expect(first.selectItems.map(\.alias) == [nil, "n", nil])
        #expect(first.selectItems[0].columnPath == ["c", "a"])
        let call = first.selectItems[2]
        #expect(call.functionName == "f" && call.arguments.compactMap { text($0, in: sql) } == ["a", "b + 1"])
        #expect(call.arguments[1].attributes["is_operator"] == "true" && !call.arguments[1].isRangeExact)       // the place of an operator is worked out from its operands
        let outer = try #require(first.from)
        #expect(outer.kind == "JOIN" && text(outer, in: sql) == "left join (select 1 as k) s using (k)")
        let inner = try #require(outer.children.first { $0.kind == "JOIN" })
        #expect(text(inner.joinCondition, in: sql) == "c.a = u.a")
        #expect(first.all.filter { $0.kind == "BASE_TABLE" }.compactMap(\.tableName).sorted() == ["c", "u", "v"])
        #expect(first.all.filter { $0.kind == "SUBQUERY" }.compactMap { text($0, in: sql) }.sorted() == ["(select 1 as k)", "(select z from v)"])
        #expect(first.groupBy.compactMap { text($0, in: sql) } == ["c.a"])
        #expect(tree.selects.count == 6)
        // The node under the cursor.
        #expect(tree.node(at: (sql as NSString).range(of: "u.a").location + 1)?.columnPath == ["u", "a"])
    }

    @Test func placesAreInUTF16AndOddStatementsHaveTrees() throws {
        let sql = "select 'ü🦆' as s, \"my col\" from \"T\" -- note\n where é = 1"
        let tree = try #require(syntax.tree(of: sql))
        #expect(text(tree.root.selectItems.first, in: sql) == "'ü🦆'" && text(tree.root.selectItems.last, in: sql) == "\"my col\"")
        #expect(text(tree.root.whereClause, in: sql) == "é = 1" && text(tree.root, in: sql) == sql)
        // FROM-first; no FROM; a subquery that begins with FROM; VALUES.
        let fromFirst = try #require(syntax.tree(of: "from t select a where a > (from u select max(b))"))
        #expect(fromFirst.root.isSelect && fromFirst.root.from?.tableName == "t" && fromFirst.root.range == 0..<48)
        #expect(fromFirst.root.all.contains { $0.kind == "SUBQUERY" && $0.isRangeExact })
        #expect(syntax.tree(of: "select 1")?.root.from == nil)
        #expect(syntax.tree(of: "values (1), (2)") != nil)
        // Not a query, not SQL, several statements: no tree, and no error either.
        for text in ["insert into t values (1)", "create table t(a int)", "selec nope", "", "select 1; select 2", "select (", "pragma version"] { #expect(syntax.tree(of: text) == nil, "\(text)") }
    }

    @Test func itIsQuickAndRemembered() {
        let sql = "with recent as (select * from orders where total > 5) select city, sum(total) as s from recent join customers using (id) where city in (select c from v) group by city order by s desc limit 10"
        _ = syntax.tree(of: sql)
        var started = Date()
        for index in 0..<100 { _ = syntax.tree(of: sql + " offset \(index)") }
        let fresh = Date().timeIntervalSince(started) / 100
        started = Date()
        for _ in 0..<100 { _ = syntax.tree(of: sql) }
        let again = Date().timeIntervalSince(started) / 100
        print("tree: \(String(format: "%.2f", fresh * 1000)) ms for a new statement, \(String(format: "%.3f", again * 1000)) ms for one that was seen")
        #expect(fresh < TestTiming.bound(0.2) && again < fresh)
    }

    /// What the tokens alone could not tell.
    @Test func previewTargetsFollowTheParse() throws {
        let tokensOnly = try DuckDBSyntax.make()
        func byTokens(_ sql: String) -> [PreviewTarget] { PreviewTargetFinder(statement: sql, tokens: tokensOnly.tokens(in: sql)).targets }
        func part(_ target: PreviewTarget, _ sql: String) -> String { (sql as NSString).substring(with: NSRange(target.range)) }
        // 1. ORDER BY and LIMIT behind the last branch are the union's.
        var sql = "select a from t union all select b from u order by 1 limit 3"
        #expect(syntax.previewTargets(in: sql).filter { $0.kind == .setOperand }.map { part($0, sql) } == ["select a from t", "select b from u"])
        #expect(byTokens(sql).filter { $0.kind == .setOperand }.map { part($0, sql) } == ["select a from t", "select b from u order by 1 limit 3"])
        sql = "select a from t union (select b from u order by 1 limit 3)"
        #expect(syntax.previewTargets(in: sql).contains { part($0, sql) == "select b from u order by 1 limit 3" })
        // 2. A column that has a CTE's name is not a use of the CTE; the table is.
        sql = "with total as (select 1 as total) select total, x.total from total, other x where total > 0"
        let cte = try #require(syntax.previewTargets(in: sql).first { $0.kind == .cte(name: "total") })
        #expect(cte.references.map { $0.lowerBound } == [(sql as NSString).range(of: "from total,").location + 5])
        #expect(try #require(byTokens(sql).first { $0.kind == .cte(name: "total") }).references.count == 1)
        sql = "with a as (select 1 as b) select b from t, a"            // a table after a comma, a column after SELECT
        #expect(try #require(syntax.previewTargets(in: sql).first { $0.kind == .cte(name: "a") }).references.count == 1)
        sql = "with a as (select 1 as b) select * from t join a on true where exists (select 1 from a)"
        #expect(try #require(syntax.previewTargets(in: sql).first { $0.kind == .cte(name: "a") }).references.count == 2)
        // 3. A parenthesis that begins with FROM: a query where DuckDB says so, an argument where it does not.
        sql = "select * from x where k in (from y select k) and trim(both from s) = 'a' and extract(year from d) = (from z select max(y))"
        #expect(syntax.previewTargets(in: sql).filter { $0.kind == .subquery }.map { part($0, sql) } == ["from y select k", "from z select max(y)"])
        // Text that does not parse falls back to the tokens, as before.
        sql = "select a from (select b from u) s where"
        #expect(syntax.tree(of: sql) == nil && syntax.previewTargets(in: sql) == byTokens(sql))
        // Every target of the parse still has its statement.
        sql = "with c as (select 1 as x) select x from c union all select 2 order by 1"
        for target in syntax.previewTargets(in: sql) { #expect(syntax.previewSQL(for: target, in: sql) != nil) }
    }
}
