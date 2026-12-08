// The editor's reading of SQL text: one tokenization, statements, colours, lines, key commands.
import Foundation
import Testing
import DuckDBEngine
@testable import Workbench

/// DuckDB's tokenizer, once for all editor tests (it needs no database).
let editorSyntax: SQLSyntax = try! DuckDBSyntax.make()

func snapshot(_ text: String) -> SyntaxSnapshot { SyntaxSnapshot(text: text, syntax: editorSyntax) }

/// A text with the cursor written as `|`, or a selection as `[` ... `]`.
func marked(_ text: String) -> (text: String, selection: NSRange) {
    if let open = text.range(of: "["), let close = text.range(of: "]") {
        let plain = text.replacingOccurrences(of: "[", with: "").replacingOccurrences(of: "]", with: "")
        let start = text[..<open.lowerBound].utf16.count
        let end = text[..<close.lowerBound].utf16.count - 1
        return (plain, NSRange(location: start, length: end - start))
    }
    let at = text.range(of: "|")!
    return (text.replacingOccurrences(of: "|", with: ""), NSRange(location: text[..<at.lowerBound].utf16.count, length: 0))
}

/// The reverse: the text with its selection marked.
func marking(_ text: String, _ selection: NSRange) -> String {
    let whole = text as NSString
    if selection.length == 0 { return whole.replacingCharacters(in: selection, with: "|") }
    return whole.substring(to: selection.location) + "[" + whole.substring(with: selection) + "]" + whole.substring(from: selection.location + selection.length)
}

@Suite struct EditorSyntaxSnapshot {
    static let texts = [
        "SELECT 1;\nSELECT 2;\n\nSELECT 3",
        "  -- first\nSELECT ';' AS a; /* ; */ INSERT INTO t VALUES (1) ;\n\nSELECT 2",
        "SELECT 'ü🦆' AS s, 42 -- note\nFROM \"my table\";\n\n\n",
        ";;\n\nFROM t;   \n  ;  SELECT 'open",
        "",
        "   \n -- nothing\n",
        "SELECT 1;   SELECT 2;\n-- c\n\nSELECT 3; -- tail\n",
    ]

    @Test func statementsAreTheEnginesStatements() {
        for text in Self.texts {
            #expect(snapshot(text).statements == editorSyntax.statements(in: text), "\(text)")
        }
    }

    @Test func theStatementUnderTheCursorIsTheEnginesAtEveryOffset() {
        for text in Self.texts {
            let snap = snapshot(text)
            for offset in 0...snap.length {
                #expect(snap.statement(at: offset) == editorSyntax.statement(at: offset, in: text), "\(text) at \(offset)")
            }
        }
    }

    @Test func aSelectionRunsEveryStatementItTouchesWhole() {
        let text = "SELECT 1;\nSELECT 2;\n\nSELECT 3"
        let snap = snapshot(text)
        #expect(snap.statements(touching: NSRange(location: 3, length: 0)).map(\.text) == ["SELECT 1"])
        #expect(snap.statements(touching: NSRange(location: 4, length: 9)).map(\.text) == ["SELECT 1", "SELECT 2"])
        #expect(snap.statements(touching: NSRange(location: 0, length: snap.length)).map(\.text) == ["SELECT 1", "SELECT 2", "SELECT 3"])
        // Only the semicolon and the line break selected: as a cursor there.
        #expect(snap.statements(touching: NSRange(location: 8, length: 2)).map(\.text) == ["SELECT 1"])
        #expect(snapshot("  ").statements(touching: NSRange(location: 0, length: 2)).isEmpty)
    }

    @Test func tokensAreFoundByOffset() {
        let snap = snapshot("SELECT ab, 'x' -- c")
        #expect(snap.tokenIndex(at: 0) == 0)
        #expect(snap.tokenIndex(at: 6) == nil)
        #expect(snap.tokenIndex(at: 6, touchingEnd: true) == 0)
        #expect(snap.tokenIndex(at: 8) == 1)
        #expect(snap.tokenIndexes(in: 7..<12) == 1..<4)
        #expect(snap.tokenIndexes(in: 6..<7).isEmpty)
    }

    @Test func commentsAndStringsHoldTheCursor() {
        let snap = snapshot("SELECT 'ab' -- note\n/* b */ x /* open")
        #expect(!snap.isInComment(at: 3))
        #expect(snap.isInComment(at: 15))
        #expect(snap.isInComment(at: 19))                 // at the end of a line comment
        #expect(!snap.isInComment(at: 20))                // before /* : not inside yet
        #expect(snap.isInComment(at: 22))
        #expect(!snap.isInComment(at: 27))                // behind */
        #expect(snap.isInComment(at: snap.length))        // the open block comment
        let lines = snapshot("-- one\n  x")
        #expect(lines.isInComment(at: 6))                 // at the end of the comment's line
        #expect(!lines.isInComment(at: 7))                // the next line is code
        #expect(!lines.isInComment(at: 8))
        #expect(snap.stringToken(at: 7) == nil)           // before the quote
        #expect(snap.stringToken(at: 9) != nil)
        #expect(snap.stringToken(at: 11) == nil)          // behind the closing quote
        let open = snapshot("SELECT 'abc")
        #expect(open.stringToken(at: open.length) != nil)
    }

    @Test func keywordsAreSuggestedInTheCaseOfTheText() {
        #expect(KeywordCase.detect(in: snapshot("SELECT a FROM t where x")) == .upper)
        #expect(KeywordCase.detect(in: snapshot("select a from t WHERE x")) == .lower)
        #expect(KeywordCase.detect(in: snapshot("")) == .upper)
        #expect(KeywordCase.detect(in: snapshot("sel"), typed: "sel") == .lower)
        #expect(KeywordCase.detect(in: snapshot("SEL"), typed: "SEL") == .upper)
        #expect(KeywordCase.lower.apply("GROUP BY") == "group by")
    }
}

@Suite struct EditorColouring {
    @Test func tokensGetTheRolesOfDuckDBsScheme() {
        let text = "SELECT count(*), 'a', 1.5 -- c\nFROM \"t\"(x) WHERE upper (y)"
        let snap = snapshot(text)
        let seen = SyntaxColoring.runs(in: snap).map { "\($0.role):\((text as NSString).substring(with: $0.range).trimmingCharacters(in: .newlines))" }
        // count( is a function; "t"( is a quoted name; upper ( with a space is a plain name.
        #expect(seen == ["keyword:SELECT", "function:count", "string:'a'", "number:1.5", "comment:-- c", "keyword:FROM", "keyword:WHERE"])
    }

    @Test func onlyTheAskedRangeIsReturned() {
        let snap = snapshot("SELECT 1;\nSELECT 'two';\nSELECT 3")
        #expect(SyntaxColoring.runs(in: snap, range: 10..<23).map(\.role) == [.keyword, .string])
    }

    /// Colours the old text in full, applies the edit as a text view would (attributes move
    /// with the text, new characters have none... or any: they are in the dirty range), colours
    /// the dirty range again, and compares with colouring the new text in full.
    private func check(_ old: String, replace range: NSRange, with replacement: String, sourceLocation: SourceLocation = #_sourceLocation) -> UTF16Range {
        let new = (old as NSString).replacingCharacters(in: range, with: replacement)
        let before = snapshot(old), after = snapshot(new)
        var roles = [SyntaxRole](repeating: .plain, count: before.length)
        for run in SyntaxColoring.runs(in: before) { for index in run.range.location..<(run.range.location + run.range.length) { roles[index] = run.role } }
        // The edit: characters go, characters come (with a role no test relies on).
        roles.replaceSubrange(range.location..<(range.location + range.length), with: [SyntaxRole](repeating: .comment, count: (replacement as NSString).length))
        let edited = NSRange(location: range.location, length: (replacement as NSString).length)
        let dirty = SyntaxColoring.dirtyRange(old: before.tokens, new: after.tokens, edited: edited, delta: edited.length - range.length, newLength: after.length)
        for index in dirty { roles[index] = .plain }
        for run in SyntaxColoring.runs(in: after, range: dirty) {
            for index in max(run.range.location, dirty.lowerBound)..<min(run.range.location + run.range.length, dirty.upperBound) { roles[index] = run.role }
        }
        var expected = [SyntaxRole](repeating: .plain, count: after.length)
        for run in SyntaxColoring.runs(in: after) { for index in run.range.location..<(run.range.location + run.range.length) { expected[index] = run.role } }
        #expect(roles == expected, "\(old) -> \(new), dirty \(dirty)", sourceLocation: sourceLocation)
        return dirty
    }

    @Test func afterAnEditOnlyWhatChangedIsColouredAgain() {
        let script = "SELECT a FROM t;\nSELECT 'x', count(b) FROM u; -- end\nSELECT 3"
        // Typing inside a word far from the end: a few characters.
        #expect(check(script, replace: NSRange(location: 8, length: 0), with: "b").count < 12)
        // Opening a string colours to the end; closing it gives the rest back.
        let opened = check(script, replace: NSRange(location: 7, length: 0), with: "'")
        #expect(opened.upperBound >= 30)
        _ = check((script as NSString).replacingCharacters(in: NSRange(location: 7, length: 0), with: "'"), replace: NSRange(location: 9, length: 0), with: "'")
        // A parenthesis behind a name makes it a function, and taking it away a name again.
        _ = check("SELECT upper x", replace: NSRange(location: 12, length: 1), with: "(")
        _ = check("SELECT upper(x", replace: NSRange(location: 12, length: 1), with: " ")
        // Deleting, replacing, pasting several statements, emptying.
        _ = check(script, replace: NSRange(location: 0, length: 17), with: "")
        _ = check(script, replace: NSRange(location: 17, length: 6), with: "/* SELECT */ FROM")
        _ = check(script, replace: NSRange(location: 16, length: 0), with: "\nSELECT 1; -- one\nSELECT '2';")
        _ = check(script, replace: NSRange(location: 0, length: (script as NSString).length), with: "")
        _ = check("", replace: NSRange(location: 0, length: 0), with: script)
        _ = check(script, replace: NSRange(location: 20, length: 20), with: "🦆 -- x\n")
    }

    @Test func everySingleCharacterEditOfAScriptColoursRight() {
        let script = "SELECT 'a' AS s, sum(x) -- c\nFROM t /* b */ WHERE y = 1.5;"
        let length = (script as NSString).length
        for offset in 0...length {
            for insert in ["'", "-", "(", " ", "x", "/*", "\n", ";"] { _ = check(script, replace: NSRange(location: offset, length: 0), with: insert) }
            if offset < length { _ = check(script, replace: NSRange(location: offset, length: 1), with: "") }
        }
    }

    @Test func linesAreCounted() {
        let index = LineIndex("a\nbc\r\nd\re\n")
        #expect(index.starts == [0, 2, 6, 8, 10])
        #expect(index.count == 5)
        #expect(index.line(at: 0) == 0)
        #expect(index.line(at: 2) == 1)
        #expect(index.line(at: 5) == 1)
        #expect(index.line(at: 10) == 4)
        #expect(index.range(of: 1) == NSRange(location: 2, length: 4))
        #expect(LineIndex("").starts == [0])
        let long = String(repeating: "SELECT 1;\r\n", count: 5_000)
        #expect(LineIndex(long).count == 5_001)
    }
}

@Suite struct EditorKeyCommands {
    private func apply(_ source: String, _ command: (String, NSRange) -> TextEdit) -> String {
        let (text, selection) = marked(source)
        let edit = command(text, selection)
        return marking(edit.applied(to: text), edit.selection)
    }

    @Test func returnKeepsTheIndentation() {
        #expect(apply("SELECT a,|", EditorCommands.newline) == "SELECT a,\n|")
        #expect(apply("    a,|", EditorCommands.newline) == "    a,\n    |")
        #expect(apply("    a,| b", EditorCommands.newline) == "    a,\n    | b")
        #expect(apply("\ta[, b]", EditorCommands.newline) == "\ta\n\t|")
    }

    @Test func returnAfterAnOpeningParenthesisIndentsAStepMore() {
        #expect(apply("  FROM (|", EditorCommands.newline) == "  FROM (\n      |")
        #expect(apply("  FROM (|)", EditorCommands.newline) == "  FROM (\n      |\n  )")
        #expect(apply("x = {|}", EditorCommands.newline) == "x = {\n    |\n}")
    }

    @Test func tabInsertsSpacesToTheNextStep() {
        #expect(apply("|x", EditorCommands.indent) == "    |x")
        #expect(apply("ab|x", EditorCommands.indent) == "ab  |x")
        #expect(apply("ab[cd]e", EditorCommands.indent) == "ab  |e")
        #expect(apply("🦆|", EditorCommands.indent) == "🦆   |")
    }

    @Test func tabIndentsTheLinesOfASelection() {
        #expect(apply("a\n[b\nc]\nd", EditorCommands.indent) == "a\n[    b\n    c]\nd")
        #expect(apply("[a\n\nb\n]c", EditorCommands.indent) == "[    a\n\n    b\n]c")      // not the empty line, not the line the selection only ends before
    }

    @Test func shiftTabTakesAStepAway() {
        #expect(apply("    a|", EditorCommands.outdent) == "a|")
        #expect(apply("      a|", EditorCommands.outdent) == "  a|")
        #expect(apply("  |a", EditorCommands.outdent) == "|a")
        #expect(apply("a|", EditorCommands.outdent) == "a|")
        #expect(apply("[    a\n  b\n\tc]", EditorCommands.outdent) == "[a\nb\nc]")
    }

    @Test func commandSlashTogglesLineComments() {
        #expect(apply("SELECT |1", EditorCommands.toggleComment) == "-- SELECT |1")
        #expect(apply("-- SELECT |1", EditorCommands.toggleComment) == "SELECT |1")
        #expect(apply("--SELECT |1", EditorCommands.toggleComment) == "SELECT |1")
        #expect(apply("[  a\n    b\n\n  c]", EditorCommands.toggleComment) == "[  -- a\n  --   b\n\n  -- c]")
        #expect(apply("[  -- a\n  --   b\n\n  -- c]", EditorCommands.toggleComment) == "[  a\n    b\n\n  c]")
        // One line already a comment, one not: both get a mark.
        #expect(apply("[-- a\nb]", EditorCommands.toggleComment) == "[-- -- a\n-- b]")
        #expect(apply("|", EditorCommands.toggleComment) == "-- |")
    }

    @Test func droppedFilesBecomeSQL() {
        func drop(_ source: String, _ paths: [String]) -> String {
            let (text, selection) = marked(source)
            let edit = EditorCommands.drop(files: paths, at: selection.location, in: snapshot(text))
            return marking(edit.applied(to: text), edit.selection)
        }
        #expect(drop("|", ["/data/a.parquet"]) == "FROM '/data/a.parquet'|")
        #expect(drop("SELECT 1;\n|", ["/data/it's.csv"]) == "SELECT 1;\nFROM '/data/it''s.csv'|")
        // In a statement: with the spaces it needs.
        #expect(drop("SELECT *|", ["/a.csv"]) == "SELECT * FROM '/a.csv'|")
        #expect(drop("SELECT * |WHERE x", ["/a.csv"]) == "SELECT * FROM '/a.csv' |WHERE x")
        // Behind FROM and JOIN only the path.
        #expect(drop("SELECT * FROM |", ["/a.csv"]) == "SELECT * FROM '/a.csv'|")
        #expect(drop("SELECT * FROM|", ["/a.csv", "/b.csv"]) == "SELECT * FROM '/a.csv', '/b.csv'|")
        #expect(drop("FROM t JOIN |USING (k)", ["/a.csv"]) == "FROM t JOIN '/a.csv' |USING (k)")
        // Into a string: the path as it is.
        #expect(drop("FROM read_csv('|')", ["/it's/a.csv"]) == "FROM read_csv('/it''s/a.csv|')")
        // Several into a string: each a string of its own, none left out.
        #expect(drop("FROM list_value('|')", ["/a.csv", "/it's/b.csv"]) == "FROM list_value('/a.csv', '/it''s/b.csv|')")
        // Several files of one kind are read together, of several kinds each by itself.
        #expect(drop("|", ["/a.parquet", "/b.parquet"]) == "FROM read_parquet(['/a.parquet', '/b.parquet'])|")
        #expect(drop("|", ["/a.csv", "/b.TSV"]) == "FROM read_csv(['/a.csv', '/b.TSV'])|")
        #expect(drop("|", ["/a.csv", "/b.json"]) == "FROM '/a.csv';\nFROM '/b.json';|")
        #expect(drop("SELECT 1|", []) == "SELECT 1|")
    }

    @Test func bracketsFindTheirPartners() {
        func pair(_ source: String) -> String? {
            let (text, selection) = marked(source)
            guard let (a, b) = EditorCommands.matchingPair(at: selection.location, in: snapshot(text)) else { return nil }
            return "\(a.location),\(b.location)"
        }
        #expect(pair("SELECT (|a + (b))") == "7,15")
        #expect(pair("SELECT |(a + (b))") == "7,15")
        #expect(pair("SELECT (a + (b)|)") == "12,14")       // the one before the cursor wins
        #expect(pair("SELECT (a + (b))|") == "7,15")
        #expect(pair("SELECT {'a': (2) |}") == "7,17")
        #expect(pair("SELECT ')' + (|'(' )") == "13,18")    // brackets in strings do not count
        #expect(pair("SELECT (|a /* ) */ ") == nil)
        #expect(pair("SELECT a|") == nil)
        #expect(pair("SELECT 'ab'|") == "7,10")              // the quotes of a string
        #expect(pair("SELECT |\"x y\" ") == "7,11")
        #expect(pair("SELECT 'open|") == nil)
    }
}
