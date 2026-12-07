// Definitions, renaming, growing the selection, and the fix in an error message.
import Foundation
import Testing
import DuckDBEngine
@testable import Workbench

@Suite struct EditorNavigation {
    private func snap(_ text: String) -> SyntaxSnapshot { SyntaxSnapshot(text: text, syntax: editorSyntax) }
    private func split(_ marked: String) -> (String, Int) { (marked.replacingOccurrences(of: "|", with: ""), (marked as NSString).range(of: "|").location) }
    let query = "WITH recent AS (SELECT * FROM orders o WHERE o.total > 1), top AS (SELECT * FROM recent) SELECT t.total, r.total FROM top t JOIN recent r ON t.id = r.id"

    @Test func aCTEAndAnAliasAreKnownWithAllTheirPlaces() {
        let snapshot = snap(query)
        func symbol(_ needle: String, _ offset: Int = 1) -> QueryNavigation.Symbol? {
            QueryNavigation.symbol(at: (query as NSString).range(of: needle).location + offset, in: snapshot)
        }
        let recent = symbol("FROM recent", 7)
        #expect(recent?.kind == .cte && recent?.occurrences.count == 3)
        #expect(recent?.definition == 5..<11)
        let alias = symbol("r.total")
        #expect(alias?.kind == .alias && alias?.name == "r" && alias?.occurrences.count == 3)
        #expect(alias.map { (query as NSString).substring(with: NSRange(location: $0.definition.lowerBound - 7, length: 8)) } == "recent r")
        #expect(symbol("o.total")?.occurrences.count == 2)
        // Not symbols: a column behind a dot, a table, a keyword.
        #expect(symbol("t.total", 3) == nil)
        #expect(symbol("orders") == nil)
        #expect(symbol("SELECT t") == nil)
        // An alias that is defined twice is nobody's to rename.
        let twice = snap("SELECT * FROM a x WHERE EXISTS (SELECT 1 FROM b x WHERE x.id = 1)")
        #expect(QueryNavigation.symbol(at: 16, in: twice) == nil)
    }

    @Test func renamingChangesEveryPlaceAtOnce() {
        let snapshot = snap(query)
        let at = (query as NSString).range(of: "FROM recent").location + 8
        let edit = QueryNavigation.rename(at: at, to: "latest", in: snapshot)
        #expect(edit?.applied(to: query) == query.replacingOccurrences(of: "recent", with: "latest"))
        #expect(QueryNavigation.rename(at: at, to: "last 30 days", in: snapshot)?.applied(to: query) == query.replacingOccurrences(of: "recent", with: "\"last 30 days\""))
        // A name the statement uses already, nothing, and a place with nothing to rename.
        #expect(QueryNavigation.rename(at: at, to: "top", in: snapshot) == nil)
        #expect(QueryNavigation.rename(at: at, to: " ", in: snapshot) == nil)
        #expect(QueryNavigation.rename(at: 2, to: "x", in: snapshot) == nil)
        let alias = QueryNavigation.rename(at: (query as NSString).range(of: "r.total").location, to: "rec", in: snapshot)
        #expect(alias?.applied(to: query).hasSuffix("SELECT t.total, rec.total FROM top t JOIN recent rec ON t.id = rec.id") == true)
    }

    @Test func fromStatementToStatement() {
        let snapshot = snap("SELECT 1;\nSELECT 2;\n\nSELECT 3")
        #expect(QueryNavigation.statementStart(from: 12, forward: true, in: snapshot) == 21)
        #expect(QueryNavigation.statementStart(from: 12, forward: false, in: snapshot) == 10)
        #expect(QueryNavigation.statementStart(from: 10, forward: false, in: snapshot) == 0)
        #expect(QueryNavigation.statementStart(from: 0, forward: false, in: snapshot) == nil)
        #expect(QueryNavigation.statementStart(from: 25, forward: true, in: snapshot) == nil)
    }

    @Test func theSelectionGrowsByStructure() {
        let (text, at) = split("SELECT sum(a + coalesce(b|, 0)) FROM t; SELECT 2")
        let snapshot = snap(text)
        var selection = NSRange(location: at, length: 0)
        var steps: [String] = []
        while let next = QueryNavigation.expanded(selection, in: snapshot) {
            selection = next
            steps.append((text as NSString).substring(with: next))
        }
        #expect(steps == ["b", "b, 0", "(b, 0)", "a + coalesce(b, 0)", "(a + coalesce(b, 0))", "SELECT sum(a + coalesce(b, 0)) FROM t", text])
    }

    @Test func theFixAnErrorCarries() {
        #expect(ErrorFix.candidates(in: "Table with name nope does not exist!\nDid you mean \"notes\"?") == ["notes"])
        #expect(ErrorFix.candidates(in: "Referenced column \"amont\" not found in FROM clause!\nCandidate bindings: \"sales.amount\", \"sales.account\"") == ["sales.amount", "sales.account"])
        #expect(ErrorFix.candidates(in: "Scalar Function with name lenght does not exist!\nDid you mean \"length\"?") == ["length"])
        #expect(ErrorFix.candidates(in: "syntax error at or near \"FORM\"").isEmpty)
        let text = "SELECT amont FROM sales"
        let fix = ErrorFix.fix(message: "Referenced column \"amont\" not found!\nCandidate bindings: \"sales.amount\"", marked: NSRange(location: 7, length: 5), in: snap(text))
        #expect(fix?.title == "Change to amount" && fix?.edit.applied(to: text) == "SELECT amount FROM sales")
        #expect(ErrorFix.fix(message: "Did you mean \"notes\"?", marked: NSRange(location: 0, length: 0), in: snap(text)) == nil)
    }
}
