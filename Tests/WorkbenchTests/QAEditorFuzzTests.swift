// QA: the editor's text logic (the keys as text changes, statements and tokens at an offset,
// colours, completion contexts) against texts a person can paste: emoji, combining marks,
// right-to-left, CRLF, tabs, a BOM, NUL, unterminated strings and comments, dollar quotes.
// Every edit must stay inside the text and every range must be a range of it; nothing may trap.
import Foundation
import Testing
import DuckDBEngine
@testable import Workbench

struct QARandom: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        var x = state
        x ^= x >> 33; x = x &* 0xff51afd7ed558ccd; x ^= x >> 33
        return x
    }
}

let qaPieces: [String] = ["SELECT", "select", " ", " ", "\n", "\r\n", "\t", "*", "FROM", "t", "\"my table\"", "'text'", "'it''s", "$$dollar ; q$$", "$tag$", ";", ";", "--", "/*", "*/",
                          "(", ")", ",", ".", "a.b", "🦆", "👩‍👩‍👧‍👦", "e\u{301}", "שלום", "\u{FEFF}", "\0", "1e10", "::", "WITH x AS (", "UNION ALL", "'", "\"", "ß", "\u{2028}", "x'", "E'\\n'"]

func qaText(_ random: inout QARandom, pieces: Int) -> String {
    (0..<pieces).map { _ in qaPieces[Int(random.next() % UInt64(qaPieces.count))] }.joined()
}

@Suite @MainActor struct QAEditorFuzz {
    let syntax: SQLSyntax
    init() throws { syntax = try DuckDBSyntax.make() }

    func check(_ edit: TextEdit, _ text: String, _ what: String) -> Bool {
        let length = (text as NSString).length
        guard edit.range.location >= 0, NSMaxRange(edit.range) <= length else {
            Issue.record("\(what): edits \(edit.range) of a text of \(length): \(text.debugDescription)")
            return false
        }
        let after = edit.applied(to: text)
        let newLength = (after as NSString).length
        guard edit.selection.location >= 0, NSMaxRange(edit.selection) <= newLength else {
            Issue.record("\(what): selects \(edit.selection) in a text of \(newLength): \(text.debugDescription)")
            return false
        }
        return true
    }

    @Test(arguments: [1, 2, 3, 4]) func theKeysStayInsideTheText(seed: Int) {
        var random = QARandom(state: UInt64(seed) &* 0x9E3779B97F4A7C15)
        for _ in 0..<1_500 {
            let text = qaText(&random, pieces: Int(random.next() % 14))
            let length = (text as NSString).length
            let location = Int(random.next() % UInt64(length + 1))
            let selection = NSRange(location: location, length: Int(random.next() % UInt64(length - location + 1)))
            let snapshot = SyntaxSnapshot(text: text, syntax: syntax)
            _ = check(EditorCommands.newline(in: text, selection: selection), text, "newline")
            _ = check(EditorCommands.indent(in: text, selection: selection), text, "indent")
            _ = check(EditorCommands.outdent(in: text, selection: selection), text, "outdent")
            let commented = EditorCommands.toggleComment(in: text, selection: selection)
            _ = check(commented, text, "toggleComment")
            _ = check(EditorCommands.drop(files: ["/tmp/a b.csv", "/tmp/it's.parquet"], at: location, in: snapshot), text, "drop")
            if let (open, close) = EditorCommands.matchingPair(at: location, in: snapshot) {
                #expect(NSMaxRange(open) <= length && NSMaxRange(close) <= length)
            }
            // Statements, tokens, colours, contexts at every kind of offset.
            for token in snapshot.tokens { #expect(token.range.lowerBound >= 0 && token.range.upperBound <= length && token.range.lowerBound <= token.range.upperBound) }
            if let statement = snapshot.statement(at: location) { #expect(statement.range.upperBound <= length) }
            for statement in snapshot.statements(touching: selection) { #expect(statement.range.upperBound <= length) }
            _ = snapshot.tokenIndex(at: location)
            _ = snapshot.tokenIndex(at: location, touchingEnd: true)
            _ = snapshot.isInComment(at: location)
            _ = snapshot.stringToken(at: location)
            for run in SyntaxColoring.runs(in: snapshot) { #expect(NSMaxRange(run.range) <= length) }
            _ = SyntaxColoring.runs(in: snapshot, range: selection.location..<NSMaxRange(selection))
            if let context = CompletionContext.at(location, in: snapshot) {
                #expect(context.wordRange.lowerBound >= 0 && context.wordRange.upperBound <= length)
            }
            if let statement = snapshot.statement(at: location) {
                _ = StatementScope.tables(of: statement, in: snapshot)
                _ = StatementScope.sources(of: statement, in: snapshot)
                for target in syntax.previewTargets(in: statement.text) {
                    #expect(target.range.upperBound <= (statement.text as NSString).length)
                    _ = syntax.previewSQL(for: target, in: statement.text)
                }
            }
            let lines = LineIndex(text)
            #expect(lines.line(at: location) < lines.count)
            #expect(NSMaxRange(lines.range(of: lines.count - 1)) <= length)
            _ = KeywordCase.detect(in: snapshot)
            // An edit and the stretch to colour again.
            let insertion = qaPieces[Int(random.next() % UInt64(qaPieces.count))]
            let edited = (text as NSString).replacingCharacters(in: selection, with: insertion)
            let after = SyntaxSnapshot(text: edited, syntax: syntax)
            let inserted = (insertion as NSString).length
            let dirty = SyntaxColoring.dirtyRange(old: snapshot.tokens, new: after.tokens, edited: NSRange(location: selection.location, length: inserted),
                                                  delta: inserted - selection.length, newLength: (edited as NSString).length)
            #expect(dirty.lowerBound >= 0 && dirty.upperBound <= (edited as NSString).length, "dirty \(dirty) of \((edited as NSString).length): \(text.debugDescription) + \(insertion.debugDescription) at \(selection)")
        }
    }

    /// Commenting lines that are not comments, and taking the marks away again, gives the text back.
    @Test func commentingTwiceIsTheTextAgain() {
        var random = QARandom(state: 77)
        var broken: [String] = []
        for _ in 0..<800 {
            let text = qaText(&random, pieces: Int(random.next() % 10) + 1).replacingOccurrences(of: "\0", with: "")
            let length = (text as NSString).length
            // (Lines that are comments already lose their marks at the first toggle: not this test.)
            if text.components(separatedBy: "\n").contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("--") }) { continue }
            let once = EditorCommands.toggleComment(in: text, selection: NSRange(location: 0, length: length))
            let commented = once.applied(to: text)
            guard once.selection.location >= 0, NSMaxRange(once.selection) <= (commented as NSString).length else { continue }
            let twice = EditorCommands.toggleComment(in: commented, selection: once.selection).applied(to: commented)
            if twice != text, broken.count < 5 { broken.append("\(text.debugDescription) -> \(commented.debugDescription) -> \(twice.debugDescription)") }
        }
        #expect(broken.isEmpty, "\(broken)")
    }
}
