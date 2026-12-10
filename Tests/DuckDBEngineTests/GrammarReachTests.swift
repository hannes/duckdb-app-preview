// What is given to DuckDB's grammar (sql_tokenize, sql_auto_complete) and what is not: the time those take doubles
// with every level a call or a list is nested in another, and nothing ends them once they have begun.
import Foundation
import Testing
@testable import DuckDBEngine

@Suite struct WhatIsGivenToTheGrammar {
    private func nested(_ open: String, _ inner: String, _ close: String, _ depth: Int) -> String {
        "select " + String(repeating: open, count: depth) + inner + String(repeating: close, count: depth) + " as year from t"
    }

    @Test func howDeepATextGoes() {
        #expect(GrammarReach.depth(of: "select 1") == 0)
        #expect(GrammarReach.depth(of: "select f(a, g(b), [1, 2])") == 2)
        #expect(GrammarReach.depth(of: "select f(g(h(1))) + f(1)") == 3)
        // An arrow makes what follows it, where it stands, as costly as one level more; once for each place.
        #expect(GrammarReach.depth(of: "select list_transform(l, x -> x + 1)") == 2)
        #expect(GrammarReach.depth(of: "select list_transform(l, x -> list_transform(m, y -> y))") == 4)
        #expect(GrammarReach.depth(of: "select j->'a'->'b'->'c' from t") == 1)
        // What is in quotes and in comments is no nesting.
        let dollars = "$" + "$"
        #expect(GrammarReach.depth(of: "select '((((', \"[[[[\", \(dollars)(((\(dollars) -- ((((\n, /* [[[[ */ f(1)") == 1)
        #expect(GrammarReach.depth(of: "select 'it''s ((' || f(g(1))") == 2)
        // Text that is not finished counts as far as it goes.
        #expect(GrammarReach.depth(of: "select f(g(h(") == 3)
        #expect(GrammarReach.depth(of: "select )))) f(1)") == 1)
        #expect(GrammarReach.isWithin(nested("f(", "1", ")", GrammarReach.deepest)) && !GrammarReach.isWithin(nested("f(", "1", ")", GrammarReach.deepest + 1)))
    }

    /// A statement nested deeper than the grammar answers about in time is not given to it: the calls that ask it
    /// come back at once and say nothing. (Eighteen calls in one another took five seconds, every level more twice
    /// as long, and everything else that asks the engine about syntax waited behind it.)
    @Test func aDeeplyNestedStatementIsNotGivenToTheGrammar() throws {
        let scratch = try Scratch()
        let syntax = scratch.engine.syntax
        for text in [nested("f(", "1", ")", 18), nested("f(", "1", ")", 60), nested("[", "1", "]", 60), nested("list_transform([1], x -> ", "x", ")", 30),
                     "select " + String(repeating: "f(", count: 60)] {
            let started = Date()
            #expect(syntax.semanticTokens(in: text).isEmpty)
            let context = syntax.context(in: text, at: (text as NSString).length)
            #expect(context.expected.isEmpty)
            #expect(Date().timeIntervalSince(started) < 1.5, "\(Date().timeIntervalSince(started)) s for \(text.prefix(40))")
            // What does not ask the grammar is as it was: the tokens.
            #expect(!syntax.tokens(in: text).isEmpty)
        }
        // What is nested as statements are is asked about as before.
        let honest = nested("coalesce(", "a", ", 0)", 6)
        #expect(syntax.semanticTokens(in: honest).contains { $0.role == .column })
        #expect(!syntax.context(in: "select coalesce(round(sum(a), 2), ", at: 34).expected.isEmpty)
    }
}
