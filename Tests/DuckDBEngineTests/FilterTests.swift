// Filtering a result in the engine: conditions, their SQL, their errors, and what a filtered handle can do.
import Foundation
import Testing
@testable import DuckDBEngine
import DuckDBEngineMock

@Suite struct FilteredResults {
    typealias Condition = ResultFilter.Condition
    static let query = """
        SELECT i AS id, CASE WHEN i % 5 = 0 THEN NULL ELSE i % 5 END AS k, ['NL', 'DE', 'US'][1 + (i % 3)::INTEGER] AS country,
               CASE i WHEN 7 THEN '100% sure' WHEN 8 THEN 'under_score' WHEN 9 THEN 'it''s "quoted"' WHEN 10 THEN 'back\\slash' WHEN 11 THEN 'UPPER lower' ELSE 'row ' || i END AS note,
               i % 2 = 0 AS even, DATE '2026-01-01' + i::INTEGER AS day, {'city': 'c' || (i % 4), 'geo': {'lat': i / 10.0}} AS place, [i, i * 2] AS pair,
               MAP {'lang': CASE WHEN i % 2 = 0 THEN 'en' ELSE 'nl' END} AS tags, i / 4.0 AS ratio
        FROM range(1000) t(i)
        """
    static func count(_ result: ResultHandle, _ conditions: [Condition], search: String? = nil) async throws -> Int {
        let filtered = try await result.filtered(by: ResultFilter(conditions: conditions, search: search))
        defer { filtered.dispose() }
        return filtered.rowCount
    }

    @Test func conditionsOfEveryKind() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let result = try #require(await session.run(FilteredResults.query, onProgress: nil).result)
        func count(_ column: Int, _ test: ResultFilter.Test, path: [ResultFilter.PathStep] = []) async throws -> Int {
            try await FilteredResults.count(result, [Condition(column: column, path: path, test: test)])
        }
        // Values and NULL.
        #expect(try await count(0, .equals(.value("42"))) == 1)
        #expect(try await count(1, .equals(.null)) == 200)
        #expect(try await count(1, .notEquals(.null)) == 800)
        #expect(try await count(1, .notEquals(.value("1"))) == 800)                      // NULL is not 1
        #expect(try await count(1, .isIn([.value("1"), .value("2"), .null])) == 600)
        #expect(try await count(1, .isIn([])) == 0)
        #expect(try await count(1, .isNull) == 200)
        #expect(try await count(1, .isNotNull) == 800)
        // Comparisons: numbers as numbers, dates as dates.
        #expect(try await count(0, .less(.value("10"))) == 10)
        #expect(try await count(0, .greaterOrEqual(.value("990"))) == 10)
        #expect(try await count(0, .between(.value("9"), .value("100"))) == 92)
        #expect(try await count(9, .greater(.value("249.5"))) == 1)
        #expect(try await count(5, .between(.value("2026-01-01"), .value("2026-01-31"))) == 31)
        #expect(try await count(5, .lessOrEqual(.value("2026-01-02"))) == 2)
        #expect(try await count(2, .greater(.value("NL"))) == 333)
        // Text: nothing in what is looked for is a wildcard or ends the literal.
        #expect(try await count(3, .contains("100%", caseSensitive: true)) == 1)
        #expect(try await count(3, .contains("%", caseSensitive: true)) == 1)
        #expect(try await count(3, .contains("_", caseSensitive: true)) == 1)
        #expect(try await count(3, .contains("it's \"q", caseSensitive: true)) == 1)
        #expect(try await count(3, .contains("\\", caseSensitive: true)) == 1)
        #expect(try await count(3, .contains("upper LOWER", caseSensitive: false)) == 1)
        #expect(try await count(3, .contains("upper LOWER", caseSensitive: true)) == 0)
        #expect(try await count(3, .startsWith("row 1", caseSensitive: true)) == 109)
        #expect(try await count(3, .endsWith("99", caseSensitive: true)) == 10)
        #expect(try await count(3, .matches("^row [0-9]{3}$", caseSensitive: true)) == 900)
        #expect(try await count(3, .matches("^ROW 5$", caseSensitive: false)) == 1)
        #expect(try await count(0, .contains("99", caseSensitive: true)) == 19)               // a number as its text
        // Booleans.
        #expect(try await count(4, .isTrue) == 500)
        #expect(try await count(4, .isFalse) == 500)
        // Inside nested values.
        #expect(try await count(6, .equals(.value("c1")), path: [.field("city")]) == 250)
        #expect(try await count(6, .less(.value("1")), path: [.field("geo"), .field("lat")]) == 10)
        #expect(try await count(7, .equals(.value("10")), path: [.element(2)]) == 1)
        #expect(try await count(7, .listContains(.value("6"))) == 2)                      // [6, 12] and [3, 6]
        #expect(try await count(8, .equals(.value("nl")), path: [.key("lang")]) == 500)
        #expect(try await count(8, .isNull, path: [.key("nothing")]) == 1000)
        // Anywhere in the row, whatever its case; and together with conditions.
        #expect(try await FilteredResults.count(result, [], search: "UNDER_") == 1)
        #expect(try await FilteredResults.count(result, [], search: "2026-01-0") == 9)
        #expect(try await FilteredResults.count(result, [Condition(column: 2, test: .equals(.value("DE"))), Condition(column: 4, test: .isTrue)], search: "row") == 165)
        await instance.close()
    }

    @Test func whatIsWrongIsSaidByItsPlaceAndKind() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let result = try #require(await session.run(FilteredResults.query, onProgress: nil).result)
        let fine = Condition(column: 0, test: .greater(.value("1")))
        for (condition, reason) in [(Condition(column: 0, test: .equals(.value("abc"))), ResultFilterError.Reason.badValue),
                                    (Condition(column: 5, test: .less(.value("not a date"))), .badValue),
                                    (Condition(column: 3, test: .matches("(", caseSensitive: true)), .badPattern),
                                    (Condition(column: 6, path: [.field("nowhere")], test: .isNull), .badPath),
                                    (Condition(column: 0, path: [.field("x")], test: .isNull), .badPath),
                                    (Condition(column: 3, test: .isTrue), .wrongType),
                                    (Condition(column: 0, test: .listContains(.value("1"))), .wrongType),
                                    (Condition(column: 99, test: .isNull), .noSuchColumn)] {
            do {
                _ = try await result.filtered(by: ResultFilter(conditions: [fine, condition]))
                Issue.record("\(condition) passed")
            } catch let error as ResultFilterError {
                #expect(error.condition == 1 && error.reason == reason && !error.message.isEmpty, "\(condition): \(error)")
            }
        }
        // Nothing is left behind by a filter that failed.
        #expect(try await storeTables(instance) == 1)
        await instance.close()
    }

    @Test func aFilteredHandleIsAHandleLikeAnyOther() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let result = try #require(await session.run(FilteredResults.query, onProgress: nil).result)
        let filter = ResultFilter(conditions: [Condition(column: 2, test: .equals(.value("DE"))), Condition(column: 0, test: .less(.value("100")))])
        let filtered = try await result.filtered(by: filter)
        #expect(filtered.rowCount == 33 && filtered.profile == nil && filtered.persistentID == nil && filtered.columns == result.columns)
        #expect(filtered.approximateByteSize < result.approximateByteSize)
        // Pages in the result's order, anywhere; nested values; one cell; an empty page past the end.
        let page = try await filtered.page(offset: 0, count: 5, structured: true)
        #expect((0..<5).map { page.text(row: $0, column: 0) } == ["1", "4", "7", "10", "13"])
        #expect(page.nested(row: 1, column: 7) == .list([.scalar(text: "4", kind: .number), .scalar(text: "8", kind: .number)], count: 2))
        #expect(try await filtered.page(offset: 30, count: 10).rowCount == 3)
        #expect(try await filtered.page(offset: 33, count: 10).rowCount == 0)
        #expect(try await filtered.cellSQLText(row: 32, column: 0) == "97")
        // Filter, then sort; sort, then filter: the same rows in the same order.
        let sortedAfter = try await filtered.sorted(by: [SortKey(column: 1, ascending: false), SortKey(column: 0, ascending: false)])
        let sortedBefore = try await result.sorted(by: [SortKey(column: 1, ascending: false), SortKey(column: 0, ascending: false)]).filtered(by: filter)
        #expect(sortedAfter.rowCount == 33 && sortedBefore.rowCount == 33)
        let a = try await sortedAfter.page(offset: 0, count: 33), b = try await sortedBefore.page(offset: 0, count: 33)
        #expect((0..<33).map { a.text(row: $0, column: 0) } == (0..<33).map { b.text(row: $0, column: 0) })
        #expect(a.text(row: 0, column: 1) == "4" && a.text(row: 0, column: 0) == "94" && a.isNull(row: 32, column: 1))
        // The filtered rows in their own order again; a filter of a filter; an empty filter.
        #expect(try await sortedAfter.sorted(by: []).page(offset: 0, count: 1).text(row: 0, column: 0) == "1")
        let narrower = try await sortedAfter.filtered(by: ResultFilter(conditions: [Condition(column: 4, test: .isTrue)]))
        #expect(narrower.rowCount == 16)
        #expect(try await narrower.page(offset: 0, count: 1).text(row: 0, column: 0) == "94")
        #expect(try await filtered.filtered(by: ResultFilter()).rowCount == 33)

        // Statistics are about the rows that passed, also for what was sorted from them.
        let summary = try await sortedAfter.statistics.summary()
        #expect(sortedAfter.statistics.basis == .allRows(33) && summary[0].minimum == "1" && summary[0].maximum == "97" && summary[2].approximateDistinctCount == 1)
        #expect(try await result.statistics.summary()[0].maximum == "999")
        let top = try #require(try await filtered.statistics.topValues(limit: 3).first { $0.column == 1 })
        #expect(top.entries.reduce(0) { $0 + $1.count } + top.otherCount == 33)
        // A value of the column explorer becomes a condition, and a bin of a histogram becomes two.
        let chosen = try #require(top.condition(forEntry: 0))
        #expect(try await filtered.filtered(by: ResultFilter(conditions: [chosen])).rowCount == top.entries[0].count)
        for column in [0, 5] {
            let histogram = try #require(try await result.statistics.histograms(binCount: 10, columns: [column]).first)
            for bin in [0, 4, 9] {
                let rows = try await result.filtered(by: ResultFilter(conditions: histogram.conditions(forBin: bin, of: result.columns[column])))
                #expect(rows.rowCount == histogram.bins[bin].count, "column \(column), bin \(bin)")
            }
        }

        // The original may go; the filtered handles keep the rows; then everything goes.
        result.dispose()
        #expect(try await narrower.page(offset: 0, count: 1).rowCount == 1)
        #expect(try await narrower.statistics.summary()[0].rowCount == 16)
        for handle in [filtered, sortedAfter, sortedBefore, narrower] { handle.dispose() }
        await #expect(throws: EngineError.self) { _ = try await filtered.page(offset: 0, count: 1) }
        var left = -1
        for _ in 0..<Int(TestTiming.patience * 50) where left != 0 { try await Task.sleep(nanoseconds: 20_000_000); left = try await storeTables(instance) }
        #expect(left == 0)
        await instance.close()
    }

    @Test func asAWhereClauseAndAsAValueToKeep() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE source AS \(FilteredResults.query)", onProgress: nil)
        let result = try #require(await session.run("SELECT id, k, country, note AS \"the \"\"note\"\"\", even, day, place, pair, tags, ratio FROM source", onProgress: nil).result)
        let filter = ResultFilter(conditions: [
            Condition(column: 0, test: .between(.value("5"), .value("500"))), Condition(column: 1, test: .isIn([.value("1"), .null])),
            Condition(column: 3, test: .contains("'; DROP TABLE source; --", caseSensitive: false)), Condition(column: 3, test: .notEquals(.value("it's \"quoted\""))),
            Condition(column: 6, path: [.field("city")], test: .startsWith("c", caseSensitive: true)), Condition(column: 5, test: .greater(.epochSeconds(1_767_312_000))),
            Condition(column: 99, test: .isNull),
        ], search: "o'w")
        let predicate = filter.sqlPredicate(columns: result.columns)
        #expect(predicate.contains("\"id\" BETWEEN 5 AND 500") && predicate.contains("\"the \"\"note\"\"\"") && predicate.contains("'%''; DROP TABLE source; --%'"), "\(predicate)")
        #expect(ResultFilter().sqlPredicate(columns: result.columns) == "true")
        // The text is the filter: the same rows, by the statement and by the handle.
        var simple = filter
        simple.conditions.removeAll { $0.column == 3 || $0.column == 99 }
        simple.search = "ow"
        let viaHandle = try await result.filtered(by: simple).rowCount
        let viaSQL = try await scalar(session, "SELECT count(*) FROM (SELECT id, k, country, note AS \"the \"\"note\"\"\", even, day, place, pair, tags, ratio FROM source) WHERE \(simple.sqlPredicate(columns: result.columns))")
        #expect(viaHandle > 0 && viaSQL == String(viaHandle), "\(viaHandle) \(viaSQL ?? "")")
        #expect(try await scalar(session, "SELECT count(*) FROM source") == "1000")
        // Kept and read back, it is the same filter.
        let kept = try JSONDecoder().decode(ResultFilter.self, from: JSONEncoder().encode(filter))
        #expect(kept == filter && kept.sqlPredicate(columns: result.columns) == predicate)
        await instance.close()
    }

    @Test func aFilterCanBeCancelledAndReportsProgress() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let result = try #require(await session.run("SELECT i AS id, 'some text ' || i AS s FROM range(30000000) t(i)", onProgress: nil).result)
        let reports = Reports()
        let slow = ResultFilter(conditions: [.init(column: 1, test: .matches("9.*7.*5.*3$", caseSensitive: false))], search: "zzz")
        // Cancelled from its first report of progress, on the engine's own queue: this test's
        // task may not get the processor again before the filter is done, on a busy machine.
        final class Running: @unchecked Sendable {
            private let lock = NSLock()
            private var task: Task<ResultHandle, Error>?, wanted = false
            func set(_ new: Task<ResultHandle, Error>) { lock.withLock { task = new }; if lock.withLock({ wanted }) { new.cancel() } }
            func cancel() { lock.withLock { wanted = true; return task }?.cancel() }
        }
        let running = Running()
        let task = Task { try await result.filtered(by: slow) { reports.add($0); running.cancel() } }
        running.set(task)
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        // The engine is fine, and nothing of the attempt is left.
        #expect(try await result.filtered(by: ResultFilter(conditions: [.init(column: 0, test: .less(.value("5")))])).rowCount == 5)
        var left = -1
        // (Milliseconds on a free machine; the wait is for one that is not.)
        for _ in 0..<Int(TestTiming.patience * 50) where left != 1 { try await Task.sleep(nanoseconds: 20_000_000); left = try await storeTables(instance) }
        #expect(left == 1)
        await instance.close()
    }

    @Test func theMockFiltersItsCannedRows() async throws {
        let engine = MockEngine()
        engine.latency = 0.01
        let instance = try await engine.open(.memory, options: InstanceOptions())
        let session = try instance.newSession()
        let result = try #require(await session.run("SELECT * FROM customers", onProgress: nil).result)
        let first = try await result.page(offset: 0, count: 1)
        let column = try #require(result.columns.indices.first { first.text(row: 0, column: $0) != nil })
        let value = try #require(first.text(row: 0, column: column))
        let filtered = try await result.filtered(by: ResultFilter(conditions: [.init(column: column, test: .equals(.value(value)))]))
        #expect(filtered.rowCount >= 1 && filtered.rowCount <= result.rowCount)
        #expect(try await filtered.page(offset: 0, count: 1).text(row: 0, column: column) == value)
        #expect(try await result.filtered(by: ResultFilter(search: "no such text anywhere 12345")).rowCount == 0)
        #expect(try await filtered.sorted(by: [SortKey(column: 0)]).rowCount == filtered.rowCount)
        await #expect(throws: ResultFilterError.self) { _ = try await result.filtered(by: ResultFilter(conditions: [.init(column: column, test: .matches("(", caseSensitive: true))])) }
        await #expect(throws: ResultFilterError.self) { _ = try await result.filtered(by: ResultFilter(conditions: [.init(column: 999, test: .isNull)])) }
    }
}
