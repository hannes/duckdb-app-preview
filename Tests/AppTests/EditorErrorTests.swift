// The words of an error beside its line in the editor (EditorTextView.swift).
import Testing
@testable import DuckDB

@Suite struct TheErrorBesideALine {
    /// What DuckDB proposes is on the line too. (The line had the first line of the message alone: for the view of
    /// a file, which is `files.penguins` and not `penguins`, the one thing that helps was left out.)
    @Test func whatDuckDBProposesIsOnTheLine() {
        let missing = "Catalog Error: Table with name penguins does not exist!\nDid you mean \"files.penguins\"?\n\nLINE 1: SELECT island FROM penguins\n                           ^"
        #expect(EditorErrorMark.beside(missing) == "Catalog Error: Table with name penguins does not exist! Did you mean \"files.penguins\"?")
        let column = "Binder Error: Referenced column \"ilsand\" not found in FROM clause!\nCandidate bindings: \"island\", \"species\"\n\nLINE 1: SELECT ilsand"
        #expect(EditorErrorMark.beside(column) == "Binder Error: Referenced column \"ilsand\" not found in FROM clause! Candidate bindings: \"island\", \"species\"")
        // Nothing proposed: the first line, as before; the place and what else follows stay out.
        #expect(EditorErrorMark.beside("Parser Error: syntax error at or near \"FORM\"\n\nLINE 1: SELECT 1 FORM t\n                 ^") == "Parser Error: syntax error at or near \"FORM\"")
        #expect(EditorErrorMark.beside("Conversion Error: Could not convert string 'x' to INT32") == "Conversion Error: Could not convert string 'x' to INT32")
        #expect(EditorErrorMark.beside("") == "")
    }
}
