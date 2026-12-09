// The Column Explorer's data: one card per column of the result on screen, filled in as the
// engine's three stages return (summary, histograms, most frequent values). A new result
// cancels the computation of the one before it; nothing is computed while the explorer is hidden.
import DuckDBEngine
import Foundation

public struct ColumnCard: Equatable, Sendable {
    public var index: Int
    public var column: ResultColumn
    public var summary: ColumnSummary?
    public var histogram: ColumnHistogram?
    public var topValues: ColumnTopValues?

    /// "min – max" where the type has an order, with the mean for numbers.
    public var rangeText: String? {
        guard let minimum = minimumText, let maximum = maximumText else { return nil }
        return summary?.minimum == summary?.maximum ? minimum : "\(minimum) – \(maximum)"
    }
    /// The smallest and the largest value, numbers in the card's one format (`Words.bound`). Of a text only its
    /// beginning: the card has a line for it, and a text of megabytes was laid out whole each time the card was drawn.
    public var minimumText: String? { summary?.minimum.map { Words.bound(CellText.oneLine($0, limit: Self.boundLimit), of: column) } }
    public var maximumText: String? { summary?.maximum.map { Words.bound(CellText.oneLine($0, limit: Self.boundLimit), of: column) } }
    /// What stands under the two ends of the histogram: the column's smallest and largest value. Where one of them is
    /// infinite or no number the histogram is of the values between, and its own ends stand there.
    public var histogramEnds: [String] {
        let last = histogram?.bins.last.map { Words.bound($0.label, of: column) }
        guard let low = histogram?.lowLabel, let last, [summary?.minimum, summary?.maximum].contains(where: { $0.map(Self.hasNoPlace) ?? false }) else {
            return [minimumText ?? "", maximumText ?? last ?? ""]
        }
        return [Words.bound(low, of: column), last]
    }
    /// A value that is in no bin of a histogram: infinite, or no number.
    static func hasNoPlace(_ value: String) -> Bool { ["inf", "-inf", "nan", "-nan", "infinity", "-infinity"].contains(value.lowercased()) }
    /// The most characters of a smallest or largest value that a card shows.
    public static let boundLimit = 200
}

@MainActor
public final class StatisticsModel {
    public enum Phase: Equatable, Sendable {
        /// No result, or the explorer is hidden.
        case idle
        /// Stage 1, 2 or 3 is being computed.
        case loading(stage: Int)
        case complete
        /// The engine has no statistics (yet): say so kindly, with its reason.
        case unavailable(String)
        case failed(String)
    }

    public static let binCount = 24
    public static let topValueLimit = 5
    /// The cards whose histograms are computed before anybody has said which are on screen.
    public static let initialCardCount = 12

    /// The cards that are on screen (by column index), with whatever margin the view likes:
    /// histograms are computed for these only, and for more as they scroll into view (a
    /// result can have thousands of columns). `nil` until the view says: the first few.
    public var visibleColumns: Range<Int>? {
        didSet { if visibleColumns != oldValue { loadMoreHistograms() } }
    }
    /// The columns whose histogram was asked for (for tests: never one that was not shown).
    public private(set) var histogramColumns: Set<Int> = []

    public private(set) var cards: [ColumnCard] = []
    public private(set) var phase: Phase = .idle
    /// "exact, 1,000 preview rows"; empty until the first stage has returned.
    public private(set) var basis = ""
    /// Called on the main actor after every change.
    public var onChange: (() -> Void)?
    /// Seconds from the start of the computation to the end of each stage that has returned
    /// (for the measurements in the report).
    public private(set) var stageSeconds: [TimeInterval] = []

    private var handle: ResultHandle?
    private var statistics: ColumnStatistics?
    private var generation = 0
    private var task: Task<Void, Never>?
    /// The explorer is on screen.
    public var isActive = false {
        didSet {
            guard isActive != oldValue else { return }
            if isActive { start() } else { stop() }
        }
    }

    public init() {}

    /// Whether a result has anything for column statistics to say: rows, in columns. A
    /// result without rows (or without columns: a statement that only says something) gets
    /// no cards and nothing is computed for it; the window shows no Column Explorer beside it.
    public static func describes(rowCount: Int, columnCount: Int) -> Bool { rowCount > 0 && columnCount > 0 }
    public static func describes(_ handle: ResultHandle?) -> Bool {
        handle.map { describes(rowCount: $0.rowCount, columnCount: $0.columns.count) } ?? false
    }

    /// The result whose columns the cards are about (`nil`: none). The same handle again
    /// changes nothing.
    public func show(_ new: ResultHandle?) {
        if let new, let handle, new === handle { return }
        stop()
        // (A result with nothing to describe is no result here: its statistics are never asked for.)
        let new = Self.describes(new) ? new : nil
        handle = new
        cards = (new?.columns ?? []).enumerated().map { ColumnCard(index: $0, column: $1) }
        basis = ""
        phase = .idle
        stageSeconds = []
        histogramColumns = []
        // (Another result has other columns; the view says anew what is on screen.)
        visibleColumns = nil
        onChange?()
        if isActive { start() }
    }

    private func stop() {
        generation += 1
        task?.cancel()
        task = nil
        statistics?.cancel()
        statistics = nil
        if case .loading = phase { phase = .idle; onChange?() }
        // (What failed is asked again when the explorer is next on screen.)
        if case .failed = phase { phase = .idle; histogramColumns = []; stageSeconds = []; onChange?() }
    }

    /// Something of the cards is there: counts and ranges, whatever came after them.
    public var hasSummaries: Bool { cards.contains { $0.summary != nil } }

    /// After a failure: asks again, from the beginning. What was computed stays on the cards until it is computed anew.
    public func retry() {
        guard case .failed = phase else { return }
        stop()
        if isActive { start() }
    }

    private func start() {
        guard let handle, task == nil, phase == .idle else { return }
        generation += 1
        let generation = self.generation, statistics = handle.statistics
        self.statistics = statistics
        phase = .loading(stage: 1)
        onChange?()
        let began = Date()
        task = Task { [weak self, handle] in
            // The result stays alive until its computation has ended, also after another result
            // has taken its place: a stage that is still running reads from it. (The mock
            // engine's statistics crashed the process otherwise: crash report of 15:03:34.)
            defer { withExtendedLifetime(handle) {} }
            do {
                let summaries = try await statistics.summary()
                guard let self, self.generation == generation else { return }
                self.basis = Words.basis(statistics.basis)
                for summary in summaries where self.cards.indices.contains(summary.column) { self.cards[summary.column].summary = summary }
                self.stageSeconds.append(Date().timeIntervalSince(began))
                self.phase = .loading(stage: 2)
                self.onChange?()

                try await self.loadHistograms(statistics, generation: generation)
                guard self.generation == generation else { return }
                self.stageSeconds.append(Date().timeIntervalSince(began))
                self.phase = .loading(stage: 3)
                self.onChange?()

                let top = try await statistics.topValues(limit: StatisticsModel.topValueLimit)
                guard self.generation == generation else { return }
                for values in top where self.cards.indices.contains(values.column) { self.cards[values.column].topValues = values }
                self.stageSeconds.append(Date().timeIntervalSince(began))
                // Cards that were scrolled to meanwhile.
                try await self.loadHistograms(statistics, generation: generation)
                guard self.generation == generation else { return }
                self.phase = .complete
                self.task = nil
                self.onChange?()
            } catch {
                guard let self, self.generation == generation else { return }
                self.task = nil
                switch error {
                case is CancellationError:
                    self.phase = .idle
                case EngineError.unavailable:
                    self.phase = .unavailable("Column statistics are not available yet.")
                case EngineError.closed:
                    self.phase = .idle
                default:
                    self.phase = .failed((error as? EngineError)?.description ?? error.localizedDescription)
                }
                self.onChange?()
            }
        }
    }

    /// The visible cards that could have a histogram and were not asked about yet.
    private var missingHistograms: [Int] {
        let wanted = visibleColumns ?? 0..<StatisticsModel.initialCardCount
        return cards.indices.filter { index in
            wanted.contains(index) && !histogramColumns.contains(index) && (cards[index].column.typeClass == .number || cards[index].column.typeClass == .temporal)
        }
    }

    /// Stage 2 for what is on screen, again until nothing on screen is missing (the view may
    /// scroll while the engine computes).
    private func loadHistograms(_ statistics: ColumnStatistics, generation: Int) async throws {
        while generation == self.generation {
            let columns = missingHistograms
            guard !columns.isEmpty else { return }
            histogramColumns.formUnion(columns)
            let histograms = try await statistics.histograms(binCount: StatisticsModel.binCount, columns: columns)
            guard generation == self.generation else { return }
            for histogram in histograms where cards.indices.contains(histogram.column) { cards[histogram.column].histogram = histogram }
            if phase == .complete { onChange?() }
        }
    }

    /// Other cards came on screen after the stages were through: their histograms follow.
    /// (While the stages run, they pick up what is missing themselves.)
    private func loadMoreHistograms() {
        guard isActive, phase == .complete, task == nil, let handle, let statistics, !missingHistograms.isEmpty else { return }
        let generation = self.generation
        task = Task { [weak self, handle] in
            defer { withExtendedLifetime(handle) {} }
            try? await self?.loadHistograms(statistics, generation: generation)
            guard let self, self.generation == generation else { return }
            self.task = nil
            self.loadMoreHistograms()
        }
    }
}
