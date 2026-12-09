// DuckDB's formatter around the cursor: what the editor adds to it (see EngineFormatter.swift).
// The formatter itself is stood in for here by a small one with DuckDB's habits that matter:
// it drops trailing white space, upper-cases every word that can be a keyword, and puts
// clauses on lines. (The real one is held to the same in the engine's tests and, typed
// through key by key, in the demo's checks.)
import Foundation
import Testing
import DuckDBEngine
@testable import Workbench

private let keywords: Set<String> = ["select", "from", "where", "and", "or", "order", "by", "as", "in", "key", "first", "replace", "group", "limit", "window", "desc"]
private let clauses: Set<String> = ["from", "where", "order", "group", "limit"]

/// One line per clause, single spaces, keywords in upper case, nothing at the end.
private func standIn(_ statement: String, _ options: SQLFormatOptions) -> String? {
    let text = statement as NSString
    var out = ""
    var previous = ""
    for token in editorSyntax.tokens(in: statement) {
        var word = text.substring(with: NSRange(token.range))
        let isWord = token.kind == .keyword || token.kind == .identifier
        if isWord, keywords.contains(word.lowercased()), options.keywordCase != .keep { word = options.keywordCase == .lower ? word.lowercased() : word.uppercased() }
        if out.isEmpty {
        } else if isWord, clauses.contains(word.lowercased()) {
            out += "\n"
        } else if word == "," || word == ")" || word == ";" || word == "." || previous == "(" || previous == "." || (word == "(" && previous.lowercased() != "in") {
        } else {
            out += " "
        }
        out += word
        previous = word
    }
    return out
}

@Suite struct EditorEngineFormatting {
    let formatter = EngineFormatter(syntax: editorSyntax, raw: standIn)
    let options = SQLFormatOptions()

    private func live(_ marked: String) -> String {
        let caret = (marked as NSString).range(of: "|").location
        let text = marked.replacingOccurrences(of: "|", with: "")
        guard let result = formatter.formatLive(text, caret: caret, options: options) else { return marked }
        return (result.text as NSString).replacingCharacters(in: NSRange(location: result.caret, length: 0), with: "|")
    }

    /// Backspace at `|`: where the cursor goes instead of a character being deleted, in the
    /// same notation; `nil` for a plain Backspace.
    private func backspace(_ marked: String) -> String? {
        let cursor = (marked as NSString).range(of: "|").location
        let text = marked.replacingOccurrences(of: "|", with: "")
        let target = EditorCommands.backspaceMove(from: cursor, in: SyntaxSnapshot(text: text, syntax: editorSyntax)) { statement in
            formatter.guards(for: statement.text).isEmpty && formatter.format(statement.text, options: options) == statement.text
        }
        return target.map { (text as NSString).replacingCharacters(in: NSRange(location: $0, length: 0), with: "|") }
    }

    @Test func backspaceAtTheBeginningOfALineDeletesTheBreakUnlessTheFormatterWroteIt() {
        // A statement as the formatter writes it: the break would come back, so the key
        // goes to the end of the word before.
        #expect(backspace("SELECT a\n|FROM t") == "SELECT a|\nFROM t")
        #expect(backspace("SELECT a\nFROM t\n|WHERE b") == "SELECT a\nFROM t|\nWHERE b")
        // Lines of the person's own in a statement the formatter has not laid out (here one
        // that does not parse, with an empty line): the break is deleted like any character.
        #expect(backspace("SELECT 3\n\n|2;\nFROM duckdb_extension_repositories();") == nil)
        #expect(backspace("SELECT 3\n|\n2;") == nil)
        #expect(backspace("select a\n|from t") == nil)
        // Behind a statement and before the first one it always was a plain Backspace.
        #expect(backspace("SELECT a\nFROM t;\n|") == nil)
        #expect(backspace("\n|SELECT 1") == nil)
    }

    @Test func whatWasTypedInFrontOfTheCursorStays() {
        #expect(live("select a from t |") == "SELECT a\nFROM t |")
        #expect(live("select a from t\n|") == "SELECT a\nFROM t\n|")
        #expect(live("select a from t where |") == "SELECT a\nFROM t\nWHERE |")
        #expect(live("select a,|") == "SELECT a,|")
        #expect(live("select a, |") == "SELECT a, |")
        // In the middle: the space stays, and DuckDB's line break comes behind the cursor.
        #expect(live("select a |from t") == "SELECT a |\nFROM t")
        #expect(live("select a\n|from t") == "SELECT a\n|FROM t")
    }

    @Test func theWordUnderTheCursorKeepsItsSpelling() {
        // `or` on the way to `orders`, `in` on the way to `integer`.
        #expect(live("select a from t or|") == "SELECT a\nFROM t or|")
        #expect(live("select a from t where b in|") == "SELECT a\nFROM t\nWHERE b in|")
        #expect(live("select a fr|om t") == "SELECT a\nfr|om t")
        // Finished (something behind it was typed): now it is DuckDB's.
        #expect(live("select a from t where b or |") == "SELECT a\nFROM t\nWHERE b OR |")
    }

    @Test func namesKeepTheirSpellingWhateverTheFormatterMakesOfThem() {
        // By the token rules ...
        #expect(live("select key, first from t |") == "SELECT key, first\nFROM t |")
        #expect(live("select replace(a, 'x', 'y') from t |") == "SELECT replace(a, 'x', 'y')\nFROM t |")
        // ... and by DuckDB's own word, where it has one.
        let withRoles = EngineFormatter(syntax: editorSyntax, raw: standIn, roles: { statement in
            editorSyntax.tokens(in: statement).map { SemanticToken(role: ["select", "from"].contains((statement as NSString).substring(with: NSRange($0.range)).lowercased()) ? .keyword : .column, range: $0.range) }
        })
        #expect(withRoles.formatLive("select a as b from t ", caret: 21, options: options)?.text == "SELECT a as b\nFROM t ")
        // Keep as typed: nobody's spelling changes, the layout does.
        #expect(formatter.formatLive("Select a From t ", caret: 16, options: SQLFormatOptions(keywordCase: .keep))?.text == "Select a\nFrom t ")
    }

    @Test func aResultWithOtherTokensIsNotTaken() {
        // A hexadecimal number is two tokens to the tokenizer, and DuckDB's formatter puts a space between them.
        let apart = EngineFormatter(syntax: editorSyntax, raw: { statement, _ in statement.replacingOccurrences(of: "0x1F", with: "0 x1F").uppercased() })
        #expect(apart.formatLive("select 0x1F from t ", caret: 19, options: options)?.text == "SELECT 0x1F FROM t ")
        #expect(apart.format("select 0x1F from t", options: options) == "SELECT 0x1F FROM t")
        let broken = EngineFormatter(syntax: editorSyntax, raw: { statement, _ in statement.replacingOccurrences(of: "from", with: "from from") })
        #expect(broken.formatLive("select 1 from t ", caret: 16, options: options) == nil)
        #expect(broken.format("select 1 from t", options: options) == nil)
        let renamed = EngineFormatter(syntax: editorSyntax, raw: { statement, _ in statement.replacingOccurrences(of: "tab", with: "tub") })
        #expect(renamed.format("select 1 from tab", options: options) == nil)
        let none = EngineFormatter(syntax: editorSyntax, raw: { _, _ in nil })
        #expect(none.formatLive("select 1 ", caret: 9, options: options) == nil)
    }

    @Test func whatDuckDBLaysOutBadlyIsLeftAsTyped() {
        #expect(formatter.guards(for: "select a /* x */, b from t").isEmpty)
        #expect(formatter.guards(for: "select {'k': 1} from t").isEmpty)
        #expect(formatter.guards(for: "select a, from t") == [.emptyListItem])
        #expect(live("select a, from t |") == "select a, from t |")
        #expect(live("select a from t where b = 'open |") == "select a from t where b = 'open |")
    }

    /// Typed key by key: at every key the tokens are those that were typed, the cursor is
    /// behind what was typed, and nothing before the word being typed changes its spelling.
    @Test func typedKeyByKey() {
        for statement in ["select a, b from t where x = 1 and y = 2 order by a desc limit 10;",
                          "select key, first, orders.total from orders where key in (1, 2) or first = 'x' group by key;",
                          "select count(*) as n from t where name = 'it''s' order by n"] {
            var text = "", caret = 0
            for character in statement {
                text = (text as NSString).replacingCharacters(in: NSRange(location: caret, length: 0), with: String(character))
                caret += String(character).utf16.count
                // (As the editor does: nothing inside a word.)
                if character.isLetter || character.isNumber || character == "_" { continue }
                if let result = formatter.formatLive(text, caret: caret, options: options) {
                    text = result.text
                    caret = result.caret
                }
                #expect(caret == (text as NSString).length, "the cursor fell behind in: \(text)")
            }
            let squeezed = { (s: String) in s.lowercased().filter { !$0.isWhitespace } }
            #expect(squeezed(text) == squeezed(statement))
            #expect(!text.contains("KEY") && !text.contains("FIRST"), "a name was upper-cased: \(text)")
            #expect(text.hasPrefix("SELECT "))
        }
    }

    @Test func theCommandFormatsWhatParsesStatementByStatement() {
        let result = (formatter as SQLFormatting).format("select a from t;\nselect from where;\nselect key from u", options: options)
        #expect(result.text == "SELECT a\nFROM t;\nselect from where;\nSELECT key\nFROM u")
        #expect(result.untouched == 1 && result.statements == 3)
    }
}

/// Which words are grammar where they stand, by the token rules (what decides when DuckDB
/// does not say, and what `SQLCanon` compares statements by).
@Suite struct EditorKeywordRoles {
    private func upper(_ sql: String) -> String {
        let tokens = editorSyntax.tokens(in: sql)
        let grammar = TokenStatementStructure().grammarWords(in: sql, tokens: tokens)
        var result = sql as NSString
        for (index, token) in tokens.enumerated().reversed() where grammar[index] {
            result = result.replacingCharacters(in: NSRange(token.range), with: result.substring(with: NSRange(token.range)).uppercased()) as NSString
        }
        return result as String
    }

    @Test func grammarIsUpperCasedNamesAreNot() {
        #expect(upper("select a from t where b is not null and c in (1) order by a desc nulls last limit 1") == "SELECT a FROM t WHERE b IS NOT NULL AND c IN (1) ORDER BY a DESC NULLS LAST LIMIT 1")
        // The same words as names: columns, aliases, behind a dot, functions.
        #expect(upper("select name, year, value, key, type, date, first, last, filter, range, row, rows from t") == "SELECT name, year, value, key, type, date, first, last, filter, range, row, rows FROM t")
        #expect(upper("select t.select, 1 as end, 2 as from_x, t.order from t") == "SELECT t.select, 1 AS end, 2 AS from_x, t.order FROM t")
        #expect(upper("select left(a, 1), right(a, 1), replace(a, 'x', 'y'), if(a, 1, 2), first(a), filter(l, x -> x) from t") == "SELECT left(a, 1), right(a, 1), replace(a, 'x', 'y'), if(a, 1, 2), first(a), filter(l, x -> x) FROM t")
        // And as grammar.
        #expect(upper("select * from a left join b using (k) full outer join c on true") == "SELECT * FROM a LEFT JOIN b USING (k) FULL OUTER JOIN c ON TRUE")
        #expect(upper("select count(*) filter (where a), sum(x) over (order by y rows between unbounded preceding and current row) from t")
                == "SELECT count(*) FILTER (WHERE a), sum(x) OVER (ORDER BY y ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) FROM t")
        #expect(upper("select * exclude (a) replace (b as c) from t") == "SELECT * EXCLUDE (a) REPLACE (b AS c) FROM t")
        #expect(upper("create or replace table t (id integer primary key, name varchar)") == "CREATE OR REPLACE TABLE t (id integer PRIMARY KEY, name varchar)")
        #expect(upper("with a as materialized (select 1), b as not materialized (from a) select * from b") == "WITH a AS MATERIALIZED (SELECT 1), b AS NOT MATERIALIZED (FROM a) SELECT * FROM b")
        #expect(upper("select true, false, null, a::integer, cast(b as varchar), integer from t") == "SELECT TRUE, FALSE, NULL, a::INTEGER, CAST(b AS VARCHAR), integer FROM t")
        #expect(upper("select \"select\", 'from' from \"where\"") == "SELECT \"select\", 'from' FROM \"where\"")
    }
}

/// The wrapper around the real thing: DuckDB's formatter, typed through key by key.
@Suite struct EditorEngineFormattingWithDuckDB {
    let formatter = EngineFormatter(syntax: editorSyntax)

    private func type(_ statement: String) -> String {
        var text = "", caret = 0
        for character in statement {
            text = (text as NSString).replacingCharacters(in: NSRange(location: caret, length: 0), with: String(character))
            caret += String(character).utf16.count
            if character.isLetter || character.isNumber || character == "_" { continue }
            let before = editorSyntax.tokens(in: text).filter { $0.kind != .comment }.map { (text as NSString).substring(with: NSRange($0.range)).lowercased() }
            if let result = formatter.formatLive(text, caret: caret, options: .standard) {
                text = result.text
                caret = result.caret
            }
            let after = editorSyntax.tokens(in: text).filter { $0.kind != .comment }.map { (text as NSString).substring(with: NSRange($0.range)).lowercased() }
            #expect(before == after, "tokens changed: \(text)")
            #expect(caret == (text as NSString).length, "the cursor fell behind: \(text)")
        }
        return text
    }

    @Test func thereIsAFormatter() {
        #expect(formatter.isAvailable)
        #expect(formatter.format("select a, b from t where x = 1", options: .standard) == "SELECT a, b\nFROM t\nWHERE x = 1")
        #expect(formatter.format("SELECT a FROM t", options: SQLFormatOptions(keywordCase: .lower)) == "select a\nfrom t")
        #expect(formatter.format("Select a From t", options: SQLFormatOptions(keywordCase: .keep)) == "Select a\nFrom t")
    }

    @Test func aQueryTakesItsShapeAsItIsTyped() {
        #expect(type("select a, b from t where x = 1 and y = 2 order by a desc limit 10;") == "SELECT a, b\nFROM t\nWHERE x = 1 AND y = 2\nORDER BY a DESC\nLIMIT 10;")
        #expect(type("select region, count(*) as orders from sales group by region ") == "SELECT region, count(*) AS orders\nFROM sales\nGROUP BY region ")
        // Names that are also keywords, a function named like one, a hexadecimal number.
        #expect(type("select key, first, replace(name, 'a', 'b') from t where key = 1 ") == "SELECT key, first, replace(name, 'a', 'b')\nFROM t\nWHERE key = 1 ")
        // (DuckDB's formatter pulls `0x1F` apart; the engine does not take that, and the statement stays as typed from there on.)
        #expect(type("select a, 0x1F from t ").contains("0x1F"))
        // What is being typed stays: the space, the Return, the open string.
        #expect(type("select a from t\n") == "SELECT a\nFROM t\n")
        #expect(type("select 'it''s here, ") == "SELECT 'it''s here, ")
    }

    @Test func commentsStayWhereTheyStood() {
        func format(_ sql: String) -> String? { formatter.format(sql, options: .standard) }
        // Behind something: on its line. What follows a line comment starts a new line.
        #expect(format("select a, -- first\n b from t") == "SELECT a, -- first\n    b\nFROM t")
        #expect(format("select a from t -- the table\n where b") == "SELECT a\nFROM t -- the table\nWHERE b")
        #expect(format("select a /* x */, b from t") == "SELECT a /* x */, b\nFROM t")
        #expect(format("select /* all */ a from t") == "SELECT /* all */ a\nFROM t")
        // On a line of its own: it keeps one, with the indentation of what follows.
        #expect(format("select a\n-- now the table\nfrom t where b") == "SELECT a\n-- now the table\nFROM t\nWHERE b")
        // Before the statement and behind it: as they were.
        #expect(format("-- lead\nselect a from t -- tail") == "-- lead\nSELECT a\nFROM t -- tail")
        // While typing: the statement takes its shape around the comment.
        #expect(type("select a, -- first\nb from t where c ") == "SELECT a, -- first\n    b\nFROM t\nWHERE c ")
        #expect(type("select a /* why */ from t ") == "SELECT a /* why */\nFROM t ")
        // Formatting what was formatted changes nothing.
        for sql in ["select a, -- first\n b from t", "select a\n-- now the table\nfrom t where b", "select a /* x */, b from t"] {
            let once = format(sql)!
            #expect(format(once) == once)
        }
    }

    @Test func structLiteralsStayAsTypedAndTheStatementTakesItsShapeAroundThem() {
        func format(_ sql: String) -> String? { formatter.format(sql, options: .standard) }
        #expect(format("select {'k': 1}, b from t") == "SELECT {'k': 1}, b\nFROM t")
        #expect(format("select a, {'k': 1, 'j': {'x': 2}} as s from t where s.k = 1") == "SELECT a, {'k': 1, 'j': {'x': 2}} AS s\nFROM t\nWHERE s.k = 1")
        // Typed: nothing jumps while the literal is open, closed, or followed by a comma.
        #expect(type("select {'k': 1}, b from t where c ") == "SELECT {'k': 1}, b\nFROM t\nWHERE c ")
        #expect(type("select a, {'k': ") == "SELECT a, {'k': ")
        let once = format("select {'k': 1}, b from t")!
        #expect(format(once) == once)
    }

    /// A long statement with a letter outside ASCII in it takes about as long as the same without: not the square of its length.
    @Test func aLongStatementWithOtherLettersInItIsFormattedInItsTime() {
        func seconds(_ sql: String) -> Double {
            let started = Date()
            let formatted: String? = formatter.format(sql, options: .standard)
            _ = formatted
            return Date().timeIntervalSince(started)
        }
        let numbers = (1...20_000).map(String.init).joined(separator: ", ")
        let plain = seconds("select 'e', " + numbers), other = seconds("select 'é', " + numbers)
        print("format timing: plain \(plain) s, with another letter \(other) s")
        #expect(other < max(1, plain * 5), "plain \(plain) s, with another letter \(other) s")
    }

    @Test func theWindowClauseGetsALineOfItsOwn() {
        func format(_ sql: String) -> String? { formatter.format(sql, options: .standard) }
        #expect(format("select sum(a) over w from t window w as (order by b)") == "SELECT sum(a) OVER w\nFROM t\nWINDOW w as (order by b)")
        #expect(format("select sum(a) over w from t window w as (partition by c order by b) order by 1") == "SELECT sum(a) OVER w\nFROM t\nWINDOW w as (partition by c order by b)\nORDER BY 1")
        #expect(format("select sum(a) over w from t where x window w as (order by b);") == "SELECT sum(a) OVER w\nFROM t\nWHERE x\nWINDOW w as (order by b);")
        // While it is typed it stays where the cursor is; the rest of the statement keeps its shape.
        #expect(type("select sum(a) over w from t window w as (order by b) ").hasPrefix("SELECT sum(a) OVER w\nFROM t window w as (order by b)"))
        // Only its first word is a keyword, whatever follows it: a line break, a tab. The name and the text in it stay as typed.
        #expect(format("select sum(a) over w from t window\nmyWin as (order by b)")?.hasSuffix("WINDOW\nmyWin as (order by b)") == true)
        #expect(format("select sum(a) over w from t window\tw\tas\t(partition\tby\tb='x')")?.hasSuffix("WINDOW\tw\tas\t(partition\tby\tb='x')") == true)
        // A column called window is not one.
        #expect(format("select t.window from t") == "SELECT t.window\nFROM t")
        let once = format("select sum(a) over w from t window w as (order by b) order by 1")!
        #expect(format(once) == once)
    }

    @Test func orderAndGroupTakeTheirLineAtOnce() {
        #expect(type("select a from t where b order ") == "SELECT a\nFROM t\nWHERE b\nORDER ")
        #expect(type("select a from t group ") == "SELECT a\nFROM t\nGROUP ")
        #expect(type("select a from t where b order by a ") == "SELECT a\nFROM t\nWHERE b\nORDER BY a ")
        #expect(type("select sum(a) over (partition by b order by c) from t ").contains("PARTITION BY b\n        ORDER BY c"))
        // A column called order (behind a dot) is no clause.
        #expect(type("select t.order ") == "SELECT t.order ")
    }

    @Test func typingKeepsEveryToken() {
        for statement in ["with recent as (select * from orders where placed > date '2024-01-01') select c.name, r.total from customers c join recent r on c.id = r.customer left join regions g using (region_id) where r.total > 100 order by r.total desc;",
                          "select o.id, (select max(p.price) from products p where p.id = o.product) as top from orders o where o.customer in (select id from customers where country = 'NL');",
                          "insert into items values (1, 'a', 1.5), (2, 'b', 2.5);",
                          "select a, row_number() over (partition by b order by c desc) as n from t qualify n = 1;",
                          "select case when a > 1 then 'big' else 'small' end as size, coalesce(b, 0) from t;"] {
            let typed = type(statement)
            let squeezed = { (s: String) in s.lowercased().filter { !$0.isWhitespace } }
            #expect(squeezed(typed) == squeezed(statement))
        }
    }

    @Test func statementsOnOneLineGetTheirOwn() {
        #expect((formatter as SQLFormatting).format("select 1;select a,b from t where c", options: .standard).text == "SELECT 1;\nSELECT a, b\nFROM t\nWHERE c")
        #expect((formatter as SQLFormatting).format("select 1;  select 2;\n\nselect 3", options: .standard).text == "SELECT 1;\nSELECT 2;\n\nSELECT 3")
    }

    @Test func theCommandLeavesWhatDoesNotParse() {
        let result = (formatter as SQLFormatting).format("select a from t;\nselect from where;\nselect b from u", options: .standard)
        #expect(result.untouched == 1 && result.statements == 3)
        #expect(result.text.hasPrefix("SELECT a\nFROM t;") && result.text.contains("select from where;") && result.text.hasSuffix("SELECT b\nFROM u"))
    }
}
