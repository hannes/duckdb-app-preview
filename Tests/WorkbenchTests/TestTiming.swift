// Time in the Workbench tests: the same rule and the same names as in the engine's tests
// (Tests/DuckDBEngineTests/EngineTests.swift, `TestTiming` and `PreviewPolicy.patient`; a test
// target cannot use another's helpers, so the two lines that are needed are here again).
//
// This Mac is shared: other builds and test runs take its cores at any moment. The app
// previews within 0.4 s (`PreviewPolicy.standard`) and pauses what takes longer; a preview of
// a few thousand rows on the real engine can miss that then, and a test that expects its
// rows fails for a reason it is not about. A test whose subject is NOT the budget asks with
// `PreviewPolicy.patient`. The app's defaults are untouched, and the tests whose subject IS
// the budget (a preview that pauses, a part of a summary that is not previewed in time) set
// their own, short one.
import DuckDBEngine
import Foundation

enum TestTiming {
    /// Seconds a test waits, at most, for something that takes milliseconds on a free machine.
    static let patience = 120.0
    /// Threads of each database of a test's engine. (Tests run side by side, hundreds of instances at a time: with a
    /// thread per core in each of their databases the process ran more than ten thousand threads, and every timing in it suffered.)
    static let threads = 2
}

extension PreviewPolicy {
    /// The app's default policy with a budget no loaded machine runs into.
    static let patient = PreviewPolicy(timeBudget: TestTiming.patience, remoteTimeBudget: TestTiming.patience)
}
