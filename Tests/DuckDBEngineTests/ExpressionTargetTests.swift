// The items of a select list as preview targets, and the statement that shows one alone.
import Foundation
import Testing
@testable import DuckDBEngine

@Suite struct ExpressionsAsTargets {
    let syntax: SQLSyntax
    init() throws { syntax = try DuckDBSyntax.make() }
    func expressions(_ sql: String) -> [(text: String, alias: String?, target: PreviewTarget)] {
        syntax.previewTargets(in: sql).compactMap { target in
            guard case .expression(let alias) = target.kind else { return nil }
            return ((sql as NSString).substring(with: NSRange(target.range)), alias, target)
        }
    }
    func statement(_ sql: String, _ item: Int) -> String? { syntax.previewSQL(for: expressions(sql)[item].target, in: sql)?.sql }

    @Test func theItemsOfEveryList() {
        // Commas inside calls, CASE, lists, structs and strings are not between items; aliases with and without AS.
        var sql = "select a, f(b, c) as x, case when a in (1, 2) then 'p, q' else '' end label, [1, 2] l, {'k': 1, 'm': 2} as s, 'x, y', t.b, \"q c\" as \"Q C\", count(*) filter (where a > 1) n, a::decimal(10, 2) from t"
        #expect(expressions(sql).map(\.text) == ["a", "f(b, c)", "case when a in (1, 2) then 'p, q' else '' end", "[1, 2]", "{'k': 1, 'm': 2}", "'x, y'", "t.b", "\"q c\"", "count(*) filter (where a > 1)", "a::decimal(10, 2)"])
        #expect(expressions(sql).map(\.alias) == [nil, "x", "label", "l", "s", nil, nil, "Q C", "n", nil])
        // The star in its forms is the query, not an item; COLUMNS(...) is one.
        sql = "select *, t.*, * exclude (a), * replace (a + 1 as a), columns('x.*'), 1 + 1 from t"
        #expect(expressions(sql).map(\.text) == ["columns('x.*')", "1 + 1"])
        #expect(expressions("select * from t").isEmpty && expressions("from t").isEmpty && expressions("insert into t select 1").isEmpty)
        // DISTINCT, DISTINCT ON, FROM-first, no FROM.
        #expect(expressions("select distinct a, b from t").map(\.text) == ["a", "b"])
        #expect(expressions("select distinct on (k, j) a + 1 as x from t").map(\.text) == ["a + 1"])
        #expect(expressions("from t select a, b + 1 as c where a > 1").map(\.text) == ["a", "b + 1"])
        #expect(expressions("select 1, 'two'").map(\.text) == ["1", "'two'"])
        // Every SELECT: of a CTE, a subquery, each branch of a union; each item knows its query.
        sql = "with c as (select k, sum(v) as total from t group by k) select k, (select max(x) from u) as top from c union all select 0, 1"
        let found = expressions(sql)
        #expect(found.map(\.text) == ["k", "sum(v)", "k", "(select max(x) from u)", "max(x)", "0", "1"])
        let all = syntax.previewTargets(in: sql)
        #expect(found.map { all[$0.target.parent!].kind } == [.cte(name: "c"), .cte(name: "c"), .setOperand, .setOperand, .subquery, .setOperand, .setOperand])
        // They stand behind the other targets, whose ids and parents are what they were.
        let others = all.filter { if case .expression = $0.kind { return false }; return true }
        #expect(others.map(\.id) == Array(0..<others.count) && all.map(\.id) == Array(0..<all.count))
        #expect(others.allSatisfy { target in target.parent.map { parent in others.contains { $0.id == parent } } ?? true })
        // Text that does not parse yet still has its items.
        #expect(expressions("select a, f(b, from t").isEmpty)
        #expect(expressions("select a, b + from t where").map(\.text) == ["a", "b +"])
    }

    @Test func theStatementThatShowsOneAlone() {
        #expect(statement("select a, b + 1 as c from t where a > 1 order by c limit 5", 1) == "SELECT b + 1 AS c\nfrom t\nwhere a > 1")
        #expect(statement("select a, b from t", 0) == "SELECT a\nfrom t")
        #expect(statement("select 1 + 1 as two", 0) == "SELECT 1 + 1 AS two")
        #expect(statement("from t select a, b + 1 c where a > 1", 1) == "SELECT b + 1 AS c\nfrom t\nwhere a > 1")
        // A query that groups: its keys before the expression, and GROUP BY ALL.
        #expect(statement("select city, count(*) as n, max(total) from orders where total > 0 group by city having count(*) > 1 order by n", 1)
                == "SELECT city, count(*) AS n\nfrom orders\nwhere total > 0\nGROUP BY ALL\nhaving count(*) > 1")
        #expect(statement("select city, country, sum(total) from orders group by 1, 2", 2) == "SELECT city, country, sum(total)\nfrom orders\nGROUP BY ALL")
        #expect(statement("select city, country, sum(total) from orders group by 1, 2", 0) == "SELECT country, city\nfrom orders\nGROUP BY ALL")
        #expect(statement("select city, upper(country) as c, sum(total) s from orders group by all", 2) == "SELECT city, sum(total) AS s\nfrom orders\nGROUP BY ALL")
        #expect(statement("select date_trunc('month', d) as m, count(*) from t group by date_trunc('month', d), k", 1) == "SELECT date_trunc('month', d), k, count(*)\nfrom t\nGROUP BY ALL")
        // Windows, QUALIFY, named windows come along.
        #expect(statement("select id, row_number() over w as r from t window w as (partition by k order by id) qualify r = 1", 1)
                == "SELECT row_number() over w AS r\nfrom t\nwindow w as (partition by k order by id)\nqualify r = 1")
        // The CTEs in scope come along; the pieces know where they came from.
        let sql = "with c as (select 1 as x) select x, x * 2 as y from c"
        let derived = syntax.previewSQL(for: expressions(sql)[2].target, in: sql)
        #expect(derived?.sql == "WITH c as (select 1 as x)\nSELECT x * 2 AS y\nfrom c")
        let place = ((derived?.sql ?? "") as NSString).range(of: "x * 2")
        #expect(derived?.originalRange(of: place.location..<(place.location + 5)) == expressions(sql)[2].target.range)
        // An item of a subquery: the subquery's own FROM.
        #expect(statement("select a from (select b + 1 as c, d from u where d > 0) s", 1) == "SELECT b + 1 AS c\nfrom u\nwhere d > 0")
    }

    @Test func itsRowsAreTheQuerysRowsWithThatColumn() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE orders AS SELECT i AS id, ['Utrecht', 'Delft', 'Leiden'][1 + (i % 3)::INTEGER] AS city, i * 1.5 AS total FROM range(30) t(i)", onProgress: nil)
        let sql = "SELECT city, count(*) AS n, round(avg(total), 1) AS mean, upper(city) || '!' AS loud FROM orders WHERE id >= 3 GROUP BY city ORDER BY n DESC"
        let targets = syntax.previewTargets(in: sql).filter { if case .expression = $0.kind { return true }; return false }
        #expect(targets.count == 4)
        // The aggregate, per group as in the query.
        guard case .result(let counts) = await session.preview(sql, target: targets[1], policy: PreviewPolicy(timeBudget: TestTiming.patience)) else { Issue.record("no preview of count(*)"); return }
        #expect(counts.columns.map(\.name) == ["city", "n"] && counts.rowCount == 3)
        #expect(try await counts.sorted(by: [SortKey(column: 0)]).page(offset: 0, count: 3).row(0).map { $0 } == ["Delft", "9"])
        // A plain column of a grouped query: once per group.
        guard case .result(let cities) = await session.preview(sql, target: targets[0], policy: PreviewPolicy(timeBudget: TestTiming.patience)) else { Issue.record("no preview of city"); return }
        #expect(cities.rowCount == 3 && cities.columns.count == 1)
        guard case .result(let loud) = await session.preview(sql, target: targets[3], policy: PreviewPolicy(timeBudget: TestTiming.patience)) else { Issue.record("no preview of the expression"); return }
        #expect(loud.rowCount == 3 && loud.columns.map(\.name) == ["city", "loud"])
        // Not grouped: one value per row of the query.
        let plain = "SELECT id, total * 2 AS double FROM orders WHERE id < 10 ORDER BY id LIMIT 3"
        let item = try #require(syntax.previewTargets(in: plain).last)
        guard case .result(let doubled) = await session.preview(plain, target: item, policy: PreviewPolicy(timeBudget: TestTiming.patience)) else { Issue.record("no preview"); return }
        #expect(doubled.rowCount == 10 && doubled.columns.map(\.name) == ["double"])
        // An error in the expression points into the original text.
        let wrong = "SELECT id, nope + 1 AS x FROM orders"
        let broken = try #require(syntax.previewTargets(in: wrong).last)
        guard case .failed(let error) = await session.preview(wrong, target: broken, policy: .patient) else { Issue.record("it ran"); return }
        #expect(error.range == 11..<15)
        // The rules hold for a part as for the whole.
        let risky = "SELECT id, nextval('s') AS n FROM orders"
        guard case .notPreviewable(.deniedFunction) = await session.preview(risky, target: try #require(syntax.previewTargets(in: risky).last), policy: .patient) else { Issue.record("previewed nextval"); return }
        await instance.close()
    }

    /// SUMMARIZE, DESCRIBE and SHOW are queries to DuckDB's parser, and are previewed like any.
    @Test func summarizeDescribeAndShowArePreviewed() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE t AS SELECT i AS id, 'x' || i AS s FROM range(100) r(i)", onProgress: nil)
        for sql in ["SUMMARIZE t", "SUMMARIZE SELECT * FROM t WHERE id > 5", "DESCRIBE t", "DESCRIBE SELECT id FROM t", "SHOW TABLES", "SHOW ALL TABLES", "SHOW DATABASES", "summarize memory.main.t", "FROM (SUMMARIZE t)"] {
            #expect(PreviewPolicy.standard.refusal(of: sql, syntax: syntax) == nil, "\(sql)")
            let outcome = await session.preview(sql, policy: PreviewPolicy(timeBudget: TestTiming.patience))
            guard case .result(let rows) = outcome else { Issue.record("\(sql): \(outcome)"); continue }
            #expect(rows.rowCount >= 1, "\(sql)")
            let ran = await session.run(sql, onProgress: nil)
            #expect(ran.result?.rowCount == rows.rowCount && ran.kind == .select, "\(sql): \(ran.status)")
        }
        guard case .result(let summary) = await session.preview("SUMMARIZE t", policy: PreviewPolicy(timeBudget: TestTiming.patience)) else { return }
        #expect(summary.rowCount == 2 && summary.columns.first?.name == "column_name")
        await instance.close()
    }

    @Test func textThatDoesNotParseYetCanBeLaidOut() {
        let partial = syntax.format("select a,b from t where x=1 and", options: .standard, allowUnparsed: true)
        #expect(partial.text == "SELECT a, b\nFROM t\nWHERE x = 1 AND" && partial.errors.count == 1 && partial.skipped.isEmpty)
        #expect(syntax.format("select a,b from t where x=1 and", options: .standard, allowUnparsed: false).text == "select a,b from t where x=1 and")
        #expect(syntax.format("select a from t;  selec b frm", options: .standard, allowUnparsed: true).text == "SELECT a\nFROM t;  selec b frm")
        #expect(syntax.format("select count( from t /* c */ where 'open", options: .standard, allowUnparsed: true).text.contains("/* c */"))
        // The formatter splits a hexadecimal number in two: that is another statement, so the text is left as it was and the statement is named.
        let hex = syntax.format("select 0x1F, a from t", options: .standard, allowUnparsed: true)
        #expect(hex.text == "select 0x1F, a from t" && hex.skipped == [0])
        #expect(syntax.format("select 0x1F, a from t").skipped == [0])
    }
}
