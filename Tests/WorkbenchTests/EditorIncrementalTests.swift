// The editor's reading of a text kept up to date edit by edit: after every edit the tokens,
// the statements and the line starts must be exactly what reading the whole text again gives.
import Foundation
import Testing
import DuckDBEngine
@testable import Workbench

@Suite struct EditorIncrementalSyntax {
    /// A text that is edited in place, as the text view's storage is.
    private func check(_ start: String, edits: [(NSRange, String)], limit: Int = 200_000, sourceLocation: SourceLocation = #_sourceLocation) -> [UTF16Range?] {
        let storage = NSMutableString(string: start)
        var snap = SyntaxSnapshot(source: storage, tokens: editorSyntax.tokens(in: start),
                                  statements: SyntaxSnapshot.statements(of: editorSyntax.tokens(in: start)[...], in: storage, firstIndex: 0))
        var lines = LineIndex(source: storage)
        var dirties: [UTF16Range?] = []
        for (range, replacement) in edits {
            let before = storage as String
            let old = snapshot(before)
            storage.replaceCharacters(in: range, with: replacement)
            let edited = NSRange(location: range.location, length: (replacement as NSString).length)
            let delta = edited.length - range.length
            let dirty = snap.apply(edited: edited, delta: delta, syntax: editorSyntax, limit: limit)
            lines.apply(edited: edited, delta: delta, in: storage)
            dirties.append(dirty)
            let now = storage as String
            let fresh = snapshot(now)
            #expect(lines == LineIndex(now), "lines after \(range) -> \(replacement.debugDescription) in \(before.debugDescription)", sourceLocation: sourceLocation)
            guard let dirty else { 
                // Given up: the snapshot is as it was; start again from the whole text.
                #expect(snap.tokens == old.tokens, sourceLocation: sourceLocation)
                snap = SyntaxSnapshot(source: storage, tokens: fresh.tokens, statements: fresh.statements)
                continue
            }
            #expect(snap.tokens == fresh.tokens, "tokens after \(range) -> \(replacement.debugDescription) in \(before.debugDescription)", sourceLocation: sourceLocation)
            #expect(snap.statements == fresh.statements, "statements after \(range) -> \(replacement.debugDescription) in \(before.debugDescription)", sourceLocation: sourceLocation)
            #expect(snap.length == fresh.length, sourceLocation: sourceLocation)
            // Outside the dirty stretch no colour changed.
            var was = [SyntaxRole](repeating: .plain, count: old.length), expected = [SyntaxRole](repeating: .plain, count: fresh.length)
            for run in SyntaxColoring.runs(in: old) { for index in run.range.location..<NSMaxRange(run.range) { was[index] = run.role } }
            for run in SyntaxColoring.runs(in: fresh) { for index in run.range.location..<NSMaxRange(run.range) { expected[index] = run.role } }
            was.replaceSubrange(range.location..<NSMaxRange(range), with: [SyntaxRole](repeating: .plain, count: edited.length))
            for index in 0..<fresh.length where !dirty.contains(index) {
                if was[index] != expected[index] {
                    Issue.record("colour at \(index) changed outside \(dirty) after \(range) -> \(replacement.debugDescription) in \(before.debugDescription)", sourceLocation: sourceLocation)
                    break
                }
            }
        }
        return dirties
    }

    @Test func typingInOneStatementOfAScriptReadsOnlyThatStatement() {
        let script = "SELECT 1;\nSELECT 'two' AS t, count(x) FROM u; -- end\nSELECT 3;\nSELECT 4"
        let dirty = check(script, edits: [(NSRange(location: 22, length: 0), "x")])
        #expect((dirty[0]?.count ?? 99) < 12)
        _ = check(script, edits: [
            (NSRange(location: 0, length: 0), "-- first\n"), (NSRange(location: 9, length: 9), ""), (NSRange(location: 9, length: 1), ""),          // a statement goes, a semicolon goes
            (NSRange(location: 20, length: 0), ";"), (NSRange(location: 20, length: 1), ""), (NSRange(location: 5, length: 3), "/* ; */"),
        ])
    }

    @Test func openingAStringOrACommentReachesAsFarAsItMust() {
        let script = "SELECT 1;\nSELECT 'two';\nSELECT 3;\nSELECT 4; SELECT 5; SELECT 'six'; SELECT 7"
        let dirty = check(script, edits: [(NSRange(location: 7, length: 0), "'"), (NSRange(location: 9, length: 0), "'"),
                                          (NSRange(location: 0, length: 0), "/*"), (NSRange(location: 4, length: 0), "*/"), (NSRange(location: 30, length: 0), "$$"), (NSRange(location: 40, length: 0), "$$")])
        #expect((dirty[0]?.upperBound ?? 0) >= 20)
    }

    @Test func aLimitThatDoesNotSufficeChangesNothing() {
        let script = "SELECT 1;\n" + String(repeating: "SELECT 'x';\n", count: 50)
        // The quote pairs up with every quote that follows: the piece to read is the whole rest.
        let dirty = check(script, edits: [(NSRange(location: 7, length: 0), "'")], limit: 100)
        #expect(dirty == [nil])
    }

    @Test func emptyTextsWholeReplacementsAndTheEnds() {
        _ = check("", edits: [(NSRange(location: 0, length: 0), "S"), (NSRange(location: 1, length: 0), "ELECT 1;\r\nSELECT 2"), (NSRange(location: 0, length: 19), ""),
                              (NSRange(location: 0, length: 0), "a;b;c"), (NSRange(location: 5, length: 0), ";"), (NSRange(location: 6, length: 0), "\n\n"), (NSRange(location: 0, length: 8), "🦆")])
        _ = check("SELECT 1\r\n;\rSELECT 2", edits: [(NSRange(location: 9, length: 1), ""), (NSRange(location: 8, length: 0), "\n"), (NSRange(location: 8, length: 2), "\r")])
    }

    @Test func manyRandomEditsOfAScript() {
        var generator = SystemRandomNumberGenerator()
        let pieces = ["'", "--", "(", ")", "x", "\n", "\r\n", "\r", "/*", "*/", ";", " SELECT ", "\"", "1.5", " ", "count(", "🦆", "$$", ";;", "\u{2028}", "WITH a AS (", "FROM t;\n"]
        var text = (0..<40).map { "SELECT \($0), 'text \($0)' AS t -- c\nFROM t\($0) WHERE x > \($0);" }.joined(separator: "\n\n")
        var edits: [(NSRange, String)] = []
        var length = (text as NSString).length
        for _ in 0..<1_500 {
            let location = Int.random(in: 0...length, using: &generator)
            var range = NSRange(location: location, length: Bool.random(using: &generator) ? 0 : min(length - location, Int.random(in: 0...15, using: &generator)))
            range = (text as NSString).rangeOfComposedCharacterSequences(for: range)
            let insert = Bool.random(using: &generator) ? pieces.randomElement(using: &generator)! : ""
            edits.append((range, insert))
            text = (text as NSString).replacingCharacters(in: range, with: insert)
            length = (text as NSString).length
        }
        let start = (0..<40).map { "SELECT \($0), 'text \($0)' AS t -- c\nFROM t\($0) WHERE x > \($0);" }.joined(separator: "\n\n")
        _ = check(start, edits: edits, limit: 600)                 // a small limit: giving up is exercised as well
    }
}
