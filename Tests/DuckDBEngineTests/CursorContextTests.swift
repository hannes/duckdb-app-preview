// What DuckDB's autocomplete extension says about unfinished SQL: the roles of names, the
// place of the cursor; and the syntax without the v2 calls.
import Foundation
import Testing
@testable import DuckDBEngine

@Suite struct TheCursorsPlace {
    let syntax: SQLSyntax
    init() throws { syntax = try DuckDBSyntax.make() }
    /// The context at the "|" in the text.
    func at(_ marked: String) -> CursorContext {
        let cursor = (marked as NSString).range(of: "|").location
        return syntax.context(in: marked.replacingOccurrences(of: "|", with: ""), at: cursor)
    }

    @Test func whatTheGrammarExpects() {
        #expect(at("|").position == .keyword)
        #expect(at("select 1; |").position == .keyword)
        #expect(at("select |").position == .expression)
        #expect(at("select a from t where |").position == .expression)
        #expect(at("select * from |").position == .relation)
        #expect(at("select * from a join |").position == .relation)
        #expect(at("select cast(x as |").position == .type)
        #expect(at("set |").position == .setting)
        #expect(at("set thr|").position == .setting)
        #expect(at("insert into |").position == .name)
        #expect(at("select * from 'da|").position == .file)
        #expect(at("select * from t order by a |").position == .keyword)
        #expect(at("select * from t where |").expected.contains("scalar_function"))
        // The word that is being typed, also behind text that is not ASCII.
        #expect(at("select 'ü🦆', sub|").wordRange == 14..<17)
        #expect(at("select * from cu| where x").wordRange == 14..<16)
        #expect(at("select * from |").wordRange == 14..<14)
    }

    @Test func theClauseTheCallAndTheNamesBeforeADot() {
        for (text, clause) in [("select a, |", "SELECT"), ("select a from t, |", "FROM"), ("select a from t where x = 1 and |", "WHERE"), ("select a from t group by |", "GROUP BY"),
                               ("select a from t order by a, |", "ORDER BY"), ("select a from t join u on |", "ON"), ("select a from t having |", "HAVING"), ("update t set a = |", "SET"),
                               ("insert into t values (|", nil), ("insert into |", "INSERT INTO"), ("from t select |", "SELECT"), ("select a from t where x in (select | from u)", "SELECT"),
                               ("select a from (select b from u where |", "WHERE"), ("select a from (select b from u) s where |", "WHERE"), ("with c as (select 1) select | from c", "SELECT"),
                               ("select \"from\", | from t", "SELECT"), ("select a from t; select b from u where |", "WHERE"), ("select a from t qualify |", "QUALIFY")] as [(String, String?)] {
            #expect(at(text).clause == clause, "\(text): \(String(describing: at(text).clause))")
        }
        // The call and the argument.
        let inside = at("select substr(name, |) from t")
        #expect(inside.function?.name == "substr" && inside.function?.argument == 1 && inside.function?.isTableFunction == false && inside.function?.nameRange == 7..<13)
        #expect(at("select coalesce(a, nullif(b, |").function?.name == "nullif")
        #expect(at("select coalesce(a, nullif(b, |").function?.argument == 1)
        #expect(at("select coalesce(a, nullif(b, c), |").function?.name == "coalesce")
        #expect(at("select coalesce(a, nullif(b, c), |").function?.argument == 2)
        #expect(at("select * from read_csv('a.csv', |").function?.isTableFunction == true)
        #expect(at("select f(a, 'x, y', [1, 2], |").function?.argument == 3)
        #expect(at("select (a + |").function == nil)
        #expect(at("select count(*) from t where |").function == nil)
        #expect(at("select a from t where x in (1, |").depth == 1)
        // Names before a dot.
        #expect(at("select c.| from customers c").qualifier == ["c"])
        #expect(at("select c.na| from customers c").qualifier == ["c"])
        #expect(at("select * from db.main.|").qualifier == ["db", "main"])
        #expect(at("select \"my t\".|").qualifier == ["my t"])
        #expect(at("select c|").qualifier.isEmpty)
        // Strings and comments.
        #expect(at("select 'abc|").isInString)
        #expect(!at("select 'abc' |").isInString)
        #expect(at("select 'it''s|").isInString)
        #expect(at("select 1 -- note|").isInComment)
        #expect(at("select 1 /* open |").isInComment)
        #expect(!at("select 1 /* closed */ |").isInComment)
    }

    @Test func namesHaveTheirRoles() {
        let text = "select c.name, count(*) from sch.customers c join read_csv('x.csv') r on c.id = r.id where c.city = 'Ü' -- done"
        let roles = Dictionary(syntax.semanticTokens(in: text).map { ((text as NSString).substring(with: NSRange($0.range)), $0.role) }, uniquingKeysWith: { a, _ in a })
        #expect(roles["select"] == .keyword && roles["name"] == .column && roles["count"] == .function && roles["sch"] == .schema && roles["customers"] == .table)
        #expect(roles["read_csv"] == .tableFunction && roles["'x.csv'"] == .string && roles["'Ü'"] == .string && roles["-- done"] == .comment && roles["="] == .operator)
        // Unfinished text still has roles for what fits; text that fits nothing has plain names.
        #expect(syntax.semanticTokens(in: "select a from t where x = 'unterm").last?.role == .string)
        #expect(syntax.semanticTokens(in: "selec a frm t").allSatisfy { $0.role == .identifier || $0.role == .column })
        #expect(syntax.semanticTokens(in: "").isEmpty)
        #expect(syntax.semanticTokens(in: "set threads = 4").map(\.role) == [.keyword, .setting, .operator, .number])
    }

    @Test func itIsQuickEnoughForEveryKeystroke() {
        let text = "with recent as (select * from orders where total > 5) select city, sum(total) from recent join customers using (id) where coalesce(city, "
        _ = syntax.context(in: text, at: (text as NSString).length); _ = syntax.semanticTokens(in: text)
        var started = Date()
        for _ in 0..<100 { _ = syntax.context(in: text, at: (text as NSString).length) }
        let context = Date().timeIntervalSince(started) / 100
        started = Date()
        for _ in 0..<100 { _ = syntax.semanticTokens(in: text) }
        let tokens = Date().timeIntervalSince(started) / 100
        print("context: \(String(format: "%.2f", context * 1000)) ms; semantic tokens: \(String(format: "%.2f", tokens * 1000)) ms")
        #expect(context < TestTiming.bound(0.2) && tokens < TestTiming.bound(0.2))
    }
}

/// The syntax from DuckDB's v2 calls and the one from SQL functions alone give the same answers.
@Suite struct SyntaxByEitherWay {
    static let corpus = [
        "select a, b from t where x = 1", "SELECT 'it''s', $$d ; q$$, e'x\\ny', 1.5e3, -2 FROM \"My Table\" -- c\n/* b */", "from t select a; insert into t values (1, 'ü🦆'); update t set a = 1;",
        "create table x(a int primary key, b varchar default 'q'); drop table x; alter table x add column c int", "with c as (select 1) select * from c union all select 2",
        "copy t to 'f.csv' (header); attach 'f.duckdb' as d; detach d; use d; set threads = 4; reset threads", "pragma version; call pragma_version(); explain select 1; begin; commit; rollback",
        "load httpfs; install spatial; prepare p as select $1; execute p(1); vacuum; analyze; checkpoint", "delete from t where a = 1; merge into t using u on t.k = u.k when matched then update set a = 1",
        "", "   ", ";", "select", "select a from", "selec broken", "select 'unterminated", "select 1 /* open", "select (((", "select a from t where", "x y z", "select 1;;select 2",
        "describe t; show tables; summarize t; values (1), (2); table t", "export database 'd'; update extensions",
    ]

    @Test func tokensStatementsKindsAndErrorsAgree() throws {
        let v2 = try DuckDBSyntax.make(), sql = try DuckDBSyntax.makeUsingSQLFunctions()
        #expect((sql as? LocalSyntax)?.usesSQLFunctions == true && (v2 as? LocalSyntax)?.usesSQLFunctions == false)
        for text in SyntaxByEitherWay.corpus {
            let whole = text as NSString
            // The same pieces of text; the same kinds, except that the grammar knows a keyword used as a name for a name.
            let a = v2.tokens(in: text), b = sql.tokens(in: text)
            #expect(a.map(\.range) == b.map(\.range), "\(text): \(a.map { whole.substring(with: NSRange($0.range)) }) / \(b.map { whole.substring(with: NSRange($0.range)) })")
            for (left, right) in zip(a, b) where left.kind != right.kind {
                #expect([left.kind, right.kind].allSatisfy { $0 == .keyword || $0 == .identifier }, "\(text): \(whole.substring(with: NSRange(left.range))) is \(left.kind) / \(right.kind)")
            }
            #expect(v2.statements(in: text) == sql.statements(in: text), "\(text)")
            // Whether it parses; where it does, what it is.
            #expect((v2.syntaxError(in: text) == nil) == (sql.syntaxError(in: text) == nil), "\(text): \(String(describing: v2.syntaxError(in: text))) / \(String(describing: sql.syntaxError(in: text)))")
            for span in v2.statements(in: text) where v2.syntaxError(in: span.text) == nil {
                let one = v2.kind(of: span.text), other = sql.kind(of: span.text)
                if case .other = one { continue }
                #expect(one == other, "\(span.text): \(one) / \(other)")
            }
        }
        // The stand-in says where, too.
        #expect(sql.syntaxError(in: "select 1; selec broken")?.range != nil)
        #expect(sql.format("select a from t").text == "SELECT a\nFROM t")
    }
}
