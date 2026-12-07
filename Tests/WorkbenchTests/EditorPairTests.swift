// Brackets and quotes that bring their partner, and what a double click takes.
import Foundation
import Testing
import DuckDBEngine
@testable import Workbench

@Suite struct EditorPairs {
    /// `text` with `|` for the cursor (two for a selection); the result in the same notation,
    /// or `nil` for plain typing.
    private func type(_ typed: String, _ marked: String) -> String? {
        let first = (marked as NSString).range(of: "|").location
        var text = (marked as NSString).replacingCharacters(in: NSRange(location: first, length: 1), with: "")
        var selection = NSRange(location: first, length: 0)
        let second = (text as NSString).range(of: "|")
        if second.location != NSNotFound {
            text = (text as NSString).replacingCharacters(in: second, with: "")
            selection.length = second.location - first
        }
        guard let edit = EditorCommands.pair(typed: typed, selection: selection, in: SyntaxSnapshot(text: text, syntax: editorSyntax)) else { return nil }
        return show(edit, in: text)
    }
    private func show(_ edit: TextEdit, in text: String) -> String {
        var result = edit.applied(to: text) as NSString
        if edit.selection.length > 0 { result = result.replacingCharacters(in: NSRange(location: edit.selection.location + edit.selection.length, length: 0), with: "|") as NSString }
        return result.replacingCharacters(in: NSRange(location: edit.selection.location, length: 0), with: "|")
    }
    private func backspace(_ marked: String) -> String? {
        let cursor = (marked as NSString).range(of: "|").location
        let text = marked.replacingOccurrences(of: "|", with: "")
        return EditorCommands.deletePair(at: cursor, in: SyntaxSnapshot(text: text, syntax: editorSyntax)).map { show($0, in: text) }
    }

    @Test func anOpenerBringsItsPartnerBeforeWhiteSpaceOrACloser() {
        #expect(type("(", "select count|") == "select count(|)")
        #expect(type("(", "select count| from t") == "select count(|) from t")
        #expect(type("[", "select (|)") == "select ([|])")
        #expect(type("{", "select |, 1") == "select {|}, 1")
        #expect(type("'", "where a = |") == "where a = '|'")
        #expect(type("\"", "select |;") == "select \"|\";")
        // Not before something that would end up inside.
        #expect(type("(", "select |a") == nil)
        #expect(type("'", "where a = |b") == nil)
        // An apostrophe behind a word is an apostrophe; a quote behind a quote is typing two.
        #expect(type("'", "select it|") == nil)
        #expect(type("'", "select ''|") == nil)
    }

    @Test func neverInsideStringsNamesAndComments() {
        #expect(type("(", "select 'a | b'") == nil)
        #expect(type("'", "select \"my | name\"") == nil)
        #expect(type("(", "select 1 -- see |") == nil)
        #expect(type("\"", "select 1 /* a | b */") == nil)
        #expect(type("(", "select 'open |") == nil)
        // Behind a comment that is over, and on the line after a line comment: code again.
        #expect(type("(", "select 1 /* a */ |") == "select 1 /* a */ (|)")
        #expect(type("(", "select 1 -- a\n|") == "select 1 -- a\n(|)")
    }

    @Test func typingThePartnerThatIsThereStepsOverIt() {
        #expect(type(")", "select count(|)") == "select count()|")
        #expect(type("]", "select [1|]") == "select [1]|")
        #expect(type("'", "where a = 'x|'") == "where a = 'x'|")
        #expect(type("\"", "select \"n|\"") == "select \"n\"|")
        // One is missing: it is typed.
        #expect(type(")", "select (count(|)") == nil)
        // A quote inside a string before its end is a quote.
        #expect(type("'", "where a = 'x| y'") == nil)
    }

    @Test func aSelectionIsWrapped() {
        #expect(type("(", "select |a + b| from t") == "select (|a + b|) from t")
        #expect(type("'", "select |paid|") == "select '|paid|'")
        #expect(type("\"", "select |my name| from t") == "select \"|my name|\" from t")
        #expect(type(")", "select |a| from t") == nil)             // a closer replaces, as typing does
        #expect(type("(", "select 'a |b| c'") == nil)
    }

    @Test func backspaceInAnEmptyPairDeletesBoth() {
        #expect(backspace("select count(|)") == "select count|")
        #expect(backspace("select [|]") == "select |")
        #expect(backspace("where a = '|'") == "where a = |")
        #expect(backspace("select \"|\"") == "select |")
        #expect(backspace("select count(|a)") == nil)
        #expect(backspace("select 'it(|)'") == nil)
        #expect(backspace("where a = 'x'|'y'") == nil)
    }

    @Test func aDoubleClickTakesTheWholeName() {
        func word(_ marked: String) -> String? {
            let offset = (marked as NSString).range(of: "|").location
            let text = marked.replacingOccurrences(of: "|", with: "")
            return EditorCommands.wordRange(at: offset, in: SyntaxSnapshot(text: text, syntax: editorSyntax)).map { (text as NSString).substring(with: $0) }
        }
        #expect(word("select order_to|tal_2 from t") == "order_total_2")
        #expect(word("select t1.cust|omer_id from t1") == "customer_id")
        #expect(word("select t|1.customer_id from t1") == "t1")
        #expect(word("select 12|3.45") == "123.45")
        #expect(word("sel|ect 1") == "select")
        // On a quote: what is between the quotes. Inside: a word, as anywhere.
        #expect(word("select |'paid in full'") == "paid in full")
        #expect(word("select 'paid in full|'") == "paid in full")
        #expect(word("select |\"my name\"") == "my name")
        #expect(word("select 'paid i|n full'") == nil)
        #expect(word("select 1 -- a com|ment") == nil)
        #expect(word("select 1 |+ 2") == nil)
    }
}
