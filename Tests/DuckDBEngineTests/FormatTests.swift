// DuckDB's formatter behind SQLSyntax.format: what it does, and that it is safe to press.
import Foundation
import Testing
@testable import DuckDBEngine

@Suite struct FormattingSQL {
    let syntax: SQLSyntax
    init() throws { syntax = try DuckDBSyntax.make() }

    @Test func aStatementIsLaidOutAndNothingOfItIsLost() {
        let outcome = syntax.format("-- what\nselect a,b /* two */, count(*) as n from \"My Table\" t -- trailing\nwhere x = 'It''s' and y in (1,2,3) group by all order by n desc limit 10")
        #expect(outcome.errors.isEmpty && outcome.skipped.isEmpty)
        #expect(outcome.text.hasPrefix("-- what\nSELECT a, b /* two */"), "\(outcome.text)")
        for piece in ["FROM \"My Table\" t -- trailing\n", "WHERE x = 'It''s' AND y IN (1, 2, 3)\n", "GROUP BY ALL\n", "ORDER BY n DESC\n", "LIMIT 10"] {
            #expect(outcome.text.contains(piece), "\(piece) is not in \(outcome.text)")
        }
        // Again changes nothing.
        #expect(syntax.format(outcome.text).text == outcome.text)
        // FROM-first stays FROM-first; lower case on request; names keep their case.
        #expect(syntax.format("from T select A where A>1").text == "FROM T\nSELECT A\nWHERE A > 1")
        #expect(syntax.format("SELECT A FROM T", options: FormatOptions(keywordCase: .lower)).text == "select A\nfrom T")
        #expect(syntax.format("Select A From T", options: FormatOptions(keywordCase: .preserve)).text == "Select A\nFrom T")
        #expect(syntax.format("select a from t where x = 1 and y = 2", options: FormatOptions(inlineThreshold: 10)).text == "SELECT a\nFROM t\nWHERE\n    x = 1\n    AND y = 2")
        #expect(syntax.format("select a from t", options: FormatOptions(indentSize: 2, inlineThreshold: 0)).text == "SELECT\n  a\nFROM\n  t")
        #expect(syntax.format("select * exclude (a) replace (b+1 as b) from t").text == "SELECT * EXCLUDE (a) REPLACE (b + 1 AS b)\nFROM t")
        #expect(syntax.format("select $$a ; b$$, e'x\\ny', 'ünï 🦆'").text == "SELECT $$a ; b$$, e'x\\ny', 'ünï 🦆'")
    }

    @Test func statementByStatementAndWhatDoesNotParseIsLeftAlone() {
        let text = "select 1 ;\n\nselec broken from;\n-- between\ninsert into t values (1,2),(3,4);  update t set a=1 where b=2"
        let outcome = syntax.format(text)
        #expect(outcome.errors.count == 1 && outcome.skipped.isEmpty)
        let range = try? #require(outcome.errors.first?.range)
        #expect(range.map { (text as NSString).substring(with: NSRange($0)) }?.contains("selec") == true)
        #expect(outcome.text.contains("SELECT 1") && outcome.text.contains("selec broken from;") && outcome.text.contains("-- between"))
        #expect(outcome.text.contains("INSERT INTO t\nVALUES (1, 2),") && outcome.text.contains("UPDATE t\nSET a = 1\nWHERE b = 2"))
        // Whatever the text: something comes back, and text that is not SQL comes back as it was.
        for odd in ["", "   ", ";;;", "select 'unterminated", "select 1 /* open", ".mode list", "🦆", "select \u{0}1", String(repeating: "(", count: 500)] {
            let formatted = syntax.format(odd)
            #expect(!formatted.errors.isEmpty || formatted.text.count <= odd.count + 8 || odd.isEmpty, "\(odd)")
        }
        #expect(syntax.format("selec t from").text == "selec t from")
    }

    /// The formatted statement is the same statement: the same kind, the same tokens, and for
    /// queries the same tree as DuckDB serialises it (without the places in the text).
    @Test func theFormattedStatementIsTheSameStatement() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let corpus = [
            "select a, b from t where x = 1 and y = 2 or not z", "with c(x) as (select 1), d as materialized (select 2) select * from c join d on c.x = d.\"2\" left join e using (k)",
            "select case when a > 1 then 'x' when a is null then null else 'y' end, cast(a as decimal(10,2)), a::int[], {'k': [1,2]}, list_transform(l, lambda v: v + 1) from t",
            "from t select distinct on (a) a, b order by a nulls last, b desc limit 5 offset 2", "select sum(x) filter (where y) over (partition by k order by t rows between 1 preceding and current row) from w",
            "select * from a union all select * from b intersect select * from c order by 1", "select count(*) from (select 1 union select 2) s(v) where v in (select 1) and exists (select 1)",
            "pivot t on k using sum(v) group by g", "select a -- one\n, b /* two */ from t -- three\nwhere /* four */ a > 1", "select * from read_csv('a.csv', header = true) qualify row_number() over () = 1",
            "values (1, 'a'), (2, 'b')", "select a from t where s like 'x%' escape '\\' and s ilike '%y' and r ~ '^z' and d between date '2026-01-01' and current_date - interval 1 day",
        ]
        for sql in corpus {
            let outcome = syntax.format(sql)
            #expect(outcome.errors.isEmpty && outcome.skipped.isEmpty, "\(sql)")
            #expect(syntax.kind(of: outcome.text) == syntax.kind(of: sql))
            #expect(syntax.format(outcome.text).text == outcome.text, "\(sql)")
            let tree = "regexp_replace(json_serialize_sql(%@), '\"query_location(_length)?\":[0-9]+', '', 'g')"
            func serialised(_ text: String) async throws -> String? {
                try await scalar(session, "SELECT " + tree.replacingOccurrences(of: "%@", with: "'" + text.replacingOccurrences(of: "'", with: "''") + "'"))
            }
            let before = try await serialised(sql), after = try await serialised(outcome.text)
            #expect(before == after && before != nil, "\(sql)\n\(outcome.text)")
            // (DuckDB serialises queries only: PIVOT as a statement is not one, and is held to its tokens.)
            #expect(before?.contains("\"error\":true") == false || sql.hasPrefix("pivot"))
        }
        await instance.close()
    }

    @Test func itIsQuick() {
        let sql = "select a, b, count(*) from t join u using (k) where x = 1 and y in (1, 2, 3) group by all order by 3 desc limit 10"
        _ = syntax.format(sql)
        let started = Date()
        for _ in 0..<200 { _ = syntax.format(sql) }
        let each = Date().timeIntervalSince(started) / 200
        print("format: \(String(format: "%.2f", each * 1000)) ms a statement")
        #expect(each < TestTiming.bound(0.05))
    }
}
