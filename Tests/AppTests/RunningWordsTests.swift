// What the pane under the editor says while a statement runs (ExecutionViewController.swift).
import Testing
@testable import DuckDB

@Suite struct ThePaneWhileAStatementRuns {
    /// The pane that shows speaks of what it is: on the Results side of the rows that will come, on the Execution
    /// side of the operators. (Under "Results" stood the words about the operators and their times.)
    @Test func itSpeaksOfTheSideThatIsChosen() {
        let results = ExecutionViewController.runningWords(executionIsChosen: false)
        #expect(results == "Running… The rows appear when the statement finishes.")
        #expect(!results.contains("operators"))
        #expect(ExecutionViewController.runningWords(executionIsChosen: true) == "Running… The operators with their times appear when the statement finishes.")
    }
}
