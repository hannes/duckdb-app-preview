// A result without rows has nothing for column statistics to say: none are asked for, and
// the window shows no Column Explorer beside it.
import DuckDBEngine
import DuckDBEngineMock
import Foundation
import Testing
@testable import Workbench

/// A result that counts what is asked of its statistics.
private final class WatchedResult: ResultHandle, @unchecked Sendable {
    final class Statistics: ColumnStatistics, @unchecked Sendable {
        // (Asked from the model's task, read by the test: behind a lock.)
        private let lock = NSLock()
        private var made: [String] = []
        var calls: [String] { lock.withLock { made } }
        private func note(_ call: String) { lock.withLock { made.append(call) } }
        var basis: StatisticsBasis { note("basis"); return .allRows(0) }
        func summary() async throws -> [ColumnSummary] { note("summary"); return [] }
        func histograms(binCount: Int) async throws -> [ColumnHistogram] { note("histograms"); return [] }
        func topValues(limit: Int) async throws -> [ColumnTopValues] { note("topValues"); return [] }
        func cancel() { note("cancel") }
    }
    let columns: [ResultColumn]
    let rowCount: Int
    let isComplete = true
    let watched = Statistics()
    private let lock = NSLock()
    private var asked = 0
    var statisticsAsked: Int { lock.withLock { asked } }

    init(like other: ResultHandle, rowCount: Int, columns: [ResultColumn]? = nil) {
        self.columns = columns ?? other.columns
        self.rowCount = rowCount
    }

    var statistics: ColumnStatistics { lock.withLock { asked += 1 }; return watched }
    func page(offset: Int, count: Int) async throws -> ResultPage { throw EngineError.closed }
    func page(offset: Int, count: Int, structured: Bool, textLimit: Int?) async throws -> ResultPage { throw EngineError.closed }
    func cell(row: Int, column: Int) async throws -> NestedValue { throw EngineError.closed }
    func cellSQLText(row: Int, column: Int) async throws -> String { throw EngineError.closed }
    func sorted(by keys: [SortKey]) async throws -> ResultHandle { self }
    func dispose() {}
}

@Suite @MainActor struct AResultWithoutRows {
    private func someResult() async throws -> ResultHandle {
        let (engine, model) = try await mockWindow()
        let tab = try #require(model.selectedTab)
        tab.run(spans(engine, "SELECT * FROM customers"))
        await tab.waitForRun()
        return try #require(tab.visibleSlot?.base)
    }

    @Test func hasNothingToDescribe() {
        #expect(!StatisticsModel.describes(rowCount: 0, columnCount: 6))
        #expect(!StatisticsModel.describes(rowCount: 12, columnCount: 0))
        #expect(StatisticsModel.describes(rowCount: 1, columnCount: 1))
        #expect(!StatisticsModel.describes(nil))
    }

    @Test func asksNothingOfColumnStatistics() async throws {
        let empty = WatchedResult(like: try await someResult(), rowCount: 0)
        #expect(empty.columns.count == 6)
        let statistics = StatisticsModel()
        // Shown while the explorer is wanted and on screen, and for a while.
        statistics.isActive = true
        statistics.show(empty)
        statistics.visibleColumns = 0..<6
        try await Task.sleep(nanoseconds: 100_000_000)
        statistics.isActive = false
        statistics.isActive = true
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(empty.statisticsAsked == 0 && empty.watched.calls.isEmpty)
        #expect(statistics.cards.isEmpty && statistics.phase == .idle && statistics.stageSeconds.isEmpty && statistics.histogramColumns.isEmpty)
    }

    @Test func aResultWithoutColumnsAsksNothingEither() async throws {
        let message = WatchedResult(like: try await someResult(), rowCount: 3, columns: [])
        let statistics = StatisticsModel()
        statistics.isActive = true
        statistics.show(message)
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(message.statisticsAsked == 0 && statistics.cards.isEmpty && statistics.phase == .idle)
    }

    @Test func theNextResultWithRowsIsDescribedAgain() async throws {
        let rows = try await someResult()
        let empty = WatchedResult(like: rows, rowCount: 0)
        let statistics = StatisticsModel()
        statistics.isActive = true
        statistics.show(rows)
        try await waitUntil("the statistics") { statistics.phase == .complete }
        #expect(statistics.cards.count == 6)
        // The empty one takes its place: the cards go, nothing runs.
        statistics.show(empty)
        #expect(statistics.cards.isEmpty && statistics.phase == .idle)
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(empty.statisticsAsked == 0)
        // And the one with rows again.
        statistics.show(rows)
        try await waitUntil("the statistics again") { statistics.phase == .complete }
        #expect(statistics.cards.count == 6 && statistics.cards[0].summary != nil)
    }

    @Test func aWatchedResultWithRowsIsAsked() async throws {
        // (The watch itself works: with rows the statistics are asked for.)
        let rows = WatchedResult(like: try await someResult(), rowCount: 5)
        let statistics = StatisticsModel()
        statistics.isActive = true
        statistics.show(rows)
        try await waitUntil("the statistics") { rows.watched.calls.contains("summary") }
        #expect(rows.statisticsAsked == 1)
    }
}
