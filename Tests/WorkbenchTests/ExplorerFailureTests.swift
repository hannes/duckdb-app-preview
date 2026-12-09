// The Column Explorer when one of its stages fails: what was computed stays, and it can be asked again.
import Foundation
import Testing
import DuckDBEngine
import DuckDBEngineMock
@testable import Workbench

/// A result whose statistics fail where the test says, and are another result's otherwise.
private final class FailingResult: ResultHandle, @unchecked Sendable {
    final class Statistics: ColumnStatistics, @unchecked Sendable {
        let inner: ColumnStatistics
        private let lock = NSLock()
        private var failing: Set<String> = []
        init(_ inner: ColumnStatistics) { self.inner = inner }
        func fail(_ stages: Set<String>) { lock.withLock { failing = stages } }
        private func stage(_ name: String) throws {
            if lock.withLock({ failing.contains(name) }) { throw EngineError.failed("Out of Memory Error: could not allocate what \(name) needs") }
        }
        var basis: StatisticsBasis { inner.basis }
        func summary() async throws -> [ColumnSummary] { try stage("summary"); return try await inner.summary() }
        func histograms(binCount: Int) async throws -> [ColumnHistogram] { try stage("histograms"); return try await inner.histograms(binCount: binCount) }
        func histograms(binCount: Int, columns: [Int]) async throws -> [ColumnHistogram] { try stage("histograms"); return try await inner.histograms(binCount: binCount, columns: columns) }
        func topValues(limit: Int) async throws -> [ColumnTopValues] { try stage("topValues"); return try await inner.topValues(limit: limit) }
        func cancel() { inner.cancel() }
    }
    let other: ResultHandle
    let failing: Statistics
    init(_ other: ResultHandle) { self.other = other; failing = Statistics(other.statistics) }
    var columns: [ResultColumn] { other.columns }
    var rowCount: Int { other.rowCount }
    var isComplete: Bool { other.isComplete }
    var statistics: ColumnStatistics { failing }
    func page(offset: Int, count: Int) async throws -> ResultPage { try await other.page(offset: offset, count: count) }
    func page(offset: Int, count: Int, structured: Bool, textLimit: Int?) async throws -> ResultPage { try await other.page(offset: offset, count: count, structured: structured, textLimit: textLimit) }
    func cell(row: Int, column: Int) async throws -> NestedValue { try await other.cell(row: row, column: column) }
    func cellSQLText(row: Int, column: Int) async throws -> String { try await other.cellSQLText(row: row, column: column) }
    func sorted(by keys: [SortKey]) async throws -> ResultHandle { self }
    func dispose() {}
}

@Suite @MainActor struct TheExplorerWhenAStageFails {
    private func result() async throws -> FailingResult {
        let (engine, model) = try await mockWindow()
        let tab = try #require(model.selectedTab)
        tab.run(spans(engine, "SELECT * FROM customers"))
        await tab.waitForRun()
        return FailingResult(try #require(tab.visibleSlot?.base))
    }

    private func settle(_ model: StatisticsModel) async throws {
        for _ in 0..<Int(TestTiming.patience * 50) {
            if case .loading = model.phase { try await Task.sleep(nanoseconds: 20_000_000) } else { return }
        }
    }

    /// The most frequent values could not be computed: the counts and ranges that were are still there, and asking
    /// again computes the rest. (Everything was taken away, with no way to ask again but running the statement.)
    @Test func whatWasComputedStaysAndTheRestCanBeAskedAgain() async throws {
        let result = try await result()
        let model = StatisticsModel()
        result.failing.fail(["topValues"])
        model.isActive = true
        model.show(result)
        try await settle(model)
        guard case .failed(let text) = model.phase else { Issue.record("not failed: \(model.phase)"); return }
        #expect(text.contains("Out of Memory"))
        #expect(model.cards.count == result.columns.count && model.cards.allSatisfy { $0.summary != nil })
        #expect(model.hasSummaries)
        result.failing.fail([])
        model.retry()
        try await settle(model)
        #expect(model.phase == .complete)
        #expect(model.cards.contains { $0.topValues != nil })
        #expect(model.cards.contains { $0.histogram != nil })
        // Asking again where nothing failed changes nothing.
        model.retry()
        #expect(model.phase == .complete)
    }

    /// Nothing at all could be computed: there is nothing to keep, and asking again starts from the beginning.
    @Test func aFailureOfTheFirstStageCanBeAskedAgainToo() async throws {
        let result = try await result()
        let model = StatisticsModel()
        result.failing.fail(["summary"])
        model.isActive = true
        model.show(result)
        try await settle(model)
        guard case .failed = model.phase else { Issue.record("not failed: \(model.phase)"); return }
        #expect(!model.hasSummaries)
        result.failing.fail([])
        // Taking the explorer away and showing it again asks again as well.
        model.isActive = false
        model.isActive = true
        try await settle(model)
        #expect(model.phase == .complete && model.hasSummaries)
    }
}
