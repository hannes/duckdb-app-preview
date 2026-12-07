// The rows of a result as the grid asks for them: cached in pages of 500 rows, read from the
// engine in the background, at most a few pages at a time, and only pages that are still
// wanted when their turn comes (a fast scroll through a million rows asks for hundreds of
// pages and needs the last ones).
import DuckDBEngine
import Foundation

@MainActor
public final class ResultPageCache {
    public nonisolated static let defaultPageSize = 500
    /// Cells kept: 1.5 million strings, which is 100 pages of 30 columns or 10 of 300.
    public nonisolated static let cellBudget = 1_500_000

    public let handle: ResultHandle
    public let pageSize: Int
    public let rowCount: Int
    public let columnCount: Int
    /// Pages kept before the one used longest ago is dropped.
    public let capacity: Int
    /// How many pages are read at once.
    public let concurrency: Int
    /// Pages are asked for with their nested values as structure: only for a result that has
    /// a nested column (it costs a second pass over those columns, and nothing otherwise).
    public let structured: Bool

    /// Called on the main actor when rows have arrived: redraw them.
    public var onLoad: ((Range<Int>) -> Void)?
    /// Called once when a page could not be read (the result was disposed of, the instance closed).
    public var onFailure: ((Error) -> Void)?

    private var pages: [Int: ResultPage] = [:]
    /// Least recently used first.
    private var order: [Int] = []
    /// Pages that should be read, most wanted last.
    private var wanted: [Int] = []
    private var inFlight: Set<Int> = []
    private var generation = 0
    private var failed = false

    // For the measurements in the tests and the report.
    public private(set) var fetchCount = 0
    public private(set) var droppedRequests = 0
    public private(set) var fetchSeconds: [TimeInterval] = []

    /// The rows of a page for a result of this many columns: 500, fewer for wide results, so
    /// that a page is at most about 20,000 cells (measured: a page of 500 rows of 300 columns
    /// took 128 ms to read, against 22 ms for 30 columns).
    public nonisolated static func pageSize(forColumns columns: Int) -> Int {
        min(defaultPageSize, max(50, cellsPerPage / max(1, columns)))
    }
    public nonisolated static let cellsPerPage = 20_000

    public init(handle: ResultHandle, pageSize: Int? = nil, capacity: Int? = nil, concurrency: Int = 3) {
        self.handle = handle
        self.pageSize = max(1, pageSize ?? ResultPageCache.pageSize(forColumns: handle.columns.count))
        rowCount = handle.rowCount
        columnCount = handle.columns.count
        self.capacity = capacity ?? max(8, ResultPageCache.cellBudget / max(1, self.pageSize * max(1, handle.columns.count)))
        self.concurrency = max(1, concurrency)
        structured = handle.columns.contains { $0.nestedKind != nil }
    }

    public func pageIndex(ofRow row: Int) -> Int { row / pageSize }

    /// The text of a cell if its page is here: `.some(nil)` is NULL, `nil` is "not loaded".
    /// Does not start a read; `want(rows:)` does.
    public func text(row: Int, column: Int) -> String?? {
        guard row >= 0, row < rowCount, column >= 0, column < columnCount, let page = pages[row / pageSize] else { return nil }
        let local = row - page.offset
        guard local >= 0, local < page.rowCount else { return nil }
        return .some(page.text(row: local, column: column))
    }

    /// A cell of a nested column as structure, if its page is here: draw this instead of the text.
    public func nested(row: Int, column: Int) -> NestedValue? {
        guard structured, row >= 0, row < rowCount, let page = pages[row / pageSize] else { return nil }
        return page.nested(row: row - page.offset, column: column)
    }

    /// The page carries only the beginning of this cell's text (`ResultPage.isCut`): mark it,
    /// and ask the result for the whole value when it is wanted.
    public func isCut(row: Int, column: Int) -> Bool {
        guard row >= 0, row < rowCount, column >= 0, column < columnCount, let page = pages[row / pageSize] else { return false }
        let local = row - page.offset
        return local >= 0 && local < page.rowCount && page.isCut(row: local, column: column)
    }

    public func isLoaded(row: Int) -> Bool {
        pages[row / pageSize] != nil
    }

    /// The rows that are on screen (and a margin, if the caller likes): their pages are read,
    /// nearest to the middle of the range first, and reads that were asked for earlier and
    /// have not started are forgotten.
    public func want(rows: Range<Int>) {
        guard !failed, rowCount > 0, !rows.isEmpty else { return }
        let first = max(0, rows.lowerBound) / pageSize, last = min(rowCount - 1, rows.upperBound - 1) / pageSize
        guard first <= last else { return }
        let needed = (first...last).filter { pages[$0] == nil && !inFlight.contains($0) }
        droppedRequests += wanted.filter { !needed.contains($0) }.count
        // Most wanted last: the pages of the visible rows in reverse, so that the top one is read first.
        wanted = needed.reversed()
        for page in first...last where pages[page] != nil { touch(page) }
        pump()
    }

    /// Forgets everything that is waiting or being read; what arrives late is dropped.
    public func cancel() {
        generation += 1
        wanted = []
        inFlight = []
    }

    private func touch(_ page: Int) {
        if let index = order.firstIndex(of: page) { order.remove(at: index) }
        order.append(page)
    }

    private func pump() {
        while inFlight.count < concurrency, let page = wanted.popLast() {
            inFlight.insert(page)
            let offset = page * pageSize, count = pageSize, handle = self.handle, generation = self.generation, structured = self.structured
            Task { [weak self] in
                let began = Date()
                let result = await Result { try await handle.page(offset: offset, count: count, structured: structured) }
                self?.arrived(page, result, generation: generation, seconds: Date().timeIntervalSince(began))
            }
        }
    }

    private func arrived(_ index: Int, _ result: Result<ResultPage, Error>, generation: Int, seconds: TimeInterval) {
        guard generation == self.generation else { return }
        inFlight.remove(index)
        switch result {
        case .success(let page):
            fetchCount += 1
            fetchSeconds.append(seconds)
            pages[index] = page
            touch(index)
            while order.count > capacity, let oldest = order.first {
                order.removeFirst()
                pages[oldest] = nil
            }
            onLoad?(page.offset..<(page.offset + page.rowCount))
        case .failure(let error):
            if !failed {
                failed = true
                wanted = []
                onFailure?(error)
            }
        }
        pump()
    }
}

private extension Result where Failure == Error {
    init(_ body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}
