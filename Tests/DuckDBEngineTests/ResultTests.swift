// Sorting, column statistics, the operators of a finished statement, extensions, https.
import Foundation
import Testing
@testable import DuckDBEngine

@Suite struct SortedResults {
    @Test func aSortedHandleSharesTheRowsAndOutlivesItsOrigin() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let result = try #require(await session.run("""
            SELECT i AS id, (i * 7919) % 1000 AS bucket, CASE WHEN i % 10 = 0 THEN NULL ELSE 'name ' || (i % 97) END AS name, [i % 3, i] AS tags
            FROM range(200000) t(i)
            """, onProgress: nil).result)
        let byBucket = try await result.sorted(by: [SortKey(column: 1, ascending: false), SortKey(column: 0, ascending: true)])
        #expect(byBucket.rowCount == 200_000)
        #expect(byBucket.columns == result.columns)
        let top = try await byBucket.page(offset: 0, count: 3)
        #expect((0..<3).map { top.text(row: $0, column: 1) } == ["999", "999", "999"])
        let ids = (0..<3).compactMap { top.text(row: $0, column: 0).flatMap { Int($0) } }
        #expect(ids == ids.sorted() && ids.count == 3)                    // the second key
        let deep = try await byBucket.page(offset: 199_998, count: 10)
        #expect(deep.rowCount == 2)
        #expect(deep.text(row: 1, column: 1) == "0")
        // NULLs last, in both directions.
        let byName = try await result.sorted(by: [SortKey(column: 2, ascending: true)])
        #expect(try await byName.page(offset: 0, count: 1).text(row: 0, column: 2) == "name 0")
        #expect(try await byName.page(offset: 199_999, count: 1).isNull(row: 0, column: 2))
        let byNameDown = try await result.sorted(by: [SortKey(column: 2, ascending: false)])
        #expect(try await byNameDown.page(offset: 0, count: 1).text(row: 0, column: 2) == "name 96")
        #expect(try await byNameDown.page(offset: 199_999, count: 1).isNull(row: 0, column: 2))
        // A nested column sorts too; no keys is the original order.
        _ = try await result.sorted(by: [SortKey(column: 3)]).page(offset: 0, count: 1)
        let original = try await byBucket.sorted(by: [])
        #expect(try await original.page(offset: 5, count: 1).text(row: 0, column: 0) == "5")
        // The origin goes, the sorted handles stay.
        result.dispose()
        await #expect(throws: EngineError.self) { _ = try await result.page(offset: 0, count: 1) }
        #expect(try await byBucket.page(offset: 100, count: 5).rowCount == 5)
        #expect(try await original.page(offset: 0, count: 1).rowCount == 1)
        await instance.close()
    }

    @Test func duplicateColumnNamesAndPreviewsSort() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let result = try #require(await session.run("SELECT i AS a, -i AS a FROM range(10) t(i)", onProgress: nil).result)
        let second = try await result.sorted(by: [SortKey(column: 1)])
        #expect(Array(try await second.page(offset: 0, count: 1).row(0)) == ["9", "-9"])
        guard case .result(let preview) = await session.preview("SELECT * FROM range(5000) t(i)", policy: PreviewPolicy(rowLimit: 100, timeBudget: TestTiming.patience)) else { Issue.record("no preview"); return }
        let down = try await preview.sorted(by: [SortKey(column: 0, ascending: false)])
        #expect(down.rowCount == 100)
        #expect(try await down.page(offset: 0, count: 1).text(row: 0, column: 0) == "99")      // of the rows that are held, not of the table
        await instance.close()
    }

    @Test func resultsInsideATransactionSortAsWell() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("BEGIN", onProgress: nil)
        let result = try #require(await session.run("SELECT i AS n, CASE WHEN i = 3 THEN NULL ELSE 'v' || i END AS s FROM range(12) t(i)", onProgress: nil).result)
        let numbers = try await result.sorted(by: [SortKey(column: 0, ascending: false)])
        #expect(try await numbers.page(offset: 0, count: 2).text(row: 1, column: 0) == "10")      // 11, 10: as numbers, not as text
        let text = try await result.sorted(by: [SortKey(column: 1)])
        #expect(try await text.page(offset: 11, count: 1).isNull(row: 0, column: 1))
        _ = await session.run("ROLLBACK", onProgress: nil)
        await instance.close()
    }
}

@Suite struct Statistics {
    static let query = """
        SELECT i AS id, (i * 7919) % 1000 AS bucket, CASE WHEN i % 13 = 0 THEN NULL ELSE (i % 101)::INTEGER END AS score,
               'customer_' || (i % 5000) AS customer, ['NL','DE','US','FR','JP','BR'][1 + (i % 6)::INTEGER] AS country,
               DATE '2020-01-01' + (i % 2000)::INTEGER AS day, TIMESTAMP '2024-01-01' + INTERVAL (i) SECOND AS ts,
               i % 3 = 0 AS flag, (i % 100000 / 100.0)::DECIMAL(12,2) AS price, [i % 5, i % 7] AS tags, NULL::VARCHAR AS nothing,
               i % 4 AS quarter
        FROM range(300000) t(i)
        """

    @Test func theThreeStages() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let result = try #require(await session.run(Statistics.query, onProgress: nil).result)
        let statistics = result.statistics
        #expect(statistics.basis == .allRows(300_000))
        func column(_ name: String) throws -> Int { try #require(result.columns.firstIndex { $0.name == name }) }

        let summary = try await statistics.summary()
        #expect(summary.count == result.columns.count)
        #expect(summary.map(\.column) == Array(0..<result.columns.count))
        let id = summary[try column("id")]
        #expect(id.rowCount == 300_000 && id.nullCount == 0)
        #expect(id.minimum == "0" && id.maximum == "299999")
        #expect(abs((id.mean ?? 0) - 149_999.5) < 0.01)
        #expect(abs(id.approximateDistinctCount - 300_000) < 30_000)            // approximate
        let score = summary[try column("score")]
        #expect(score.nullCount == 23_077)                                      // every 13th row
        #expect(abs(score.nullFraction - 1.0 / 13) < 0.001)
        #expect(score.minimum == "0" && score.maximum == "100")
        let country = summary[try column("country")]
        #expect(country.approximateDistinctCount == 6)
        #expect(country.minimum == "BR" && country.maximum == "US" && country.mean == nil)
        #expect(summary[try column("day")].minimum == "2020-01-01")
        #expect(summary[try column("flag")].approximateDistinctCount == 2)
        let tags = summary[try column("tags")]
        #expect(tags.minimum == nil && tags.maximum == nil && tags.nullCount == 0)
        let nothing = summary[try column("nothing")]
        #expect(nothing.nullCount == 300_000 && nothing.minimum == nil && nothing.approximateDistinctCount == 0)

        let histograms = try await statistics.histograms(binCount: 20)
        let withHistogram = Set(histograms.map { result.columns[$0.column].name })
        #expect(withHistogram == ["id", "bucket", "score", "day", "ts", "price", "quarter"])
        let idBins = try #require(histograms.first { $0.column == id.column }).bins
        #expect(idBins.count == 20)
        #expect(idBins.reduce(0) { $0 + $1.count } == 300_000)
        #expect(idBins.allSatisfy { $0.count == 15_000 })
        #expect(idBins.last?.upperBound == 299_999)
        #expect(zip(idBins, idBins.dropFirst()).allSatisfy { $0.upperBound < $1.upperBound })
        let scoreBins = try #require(histograms.first { $0.column == score.column }).bins
        #expect(scoreBins.reduce(0) { $0 + $1.count } == 300_000 - 23_077)       // NULLs are in no bin
        let dayBins = try #require(histograms.first { $0.column == (try? column("day")) }).bins
        #expect(dayBins.last?.label == "2025-06-22")
        #expect(dayBins.reduce(0) { $0 + $1.count } == 300_000)
        #expect(try await statistics.histograms(binCount: 5).first?.bins.count == 5)

        let top = try await statistics.topValues(limit: 3)
        let withTop = Set(top.map { result.columns[$0.column].name })
        #expect(withTop == ["customer", "country", "flag", "nothing", "quarter"])  // text and booleans; numbers only with few values
        let countries = try #require(top.first { $0.column == country.column })
        #expect(countries.entries.count == 3)
        #expect(countries.entries.allSatisfy { $0.count == 50_000 })
        #expect(countries.entries.map(\.value) == ["BR", "DE", "FR"])             // ties in the order of the values
        #expect(countries.otherCount == 150_000)
        let flags = try #require(top.first { $0.column == (try? column("flag")) })
        #expect(flags.entries.map(\.value) == ["false", "true"] && flags.otherCount == 0)
        #expect(flags.entries.map(\.count) == [200_000, 100_000])
        let nulls = try #require(top.first { $0.column == nothing.column })
        #expect(nulls.entries.count == 1 && nulls.entries[0].value == nil && nulls.entries[0].count == 300_000)

        // A second call answers from memory, and a sorted handle has the same statistics.
        #expect(try await statistics.summary() == summary)
        let sorted = try await result.sorted(by: [SortKey(column: 1)])
        #expect(try await sorted.statistics.summary() == summary)
        await instance.close()
    }

    /// A column with infinite values and values that are no number: its histogram is of the values that can be
    /// placed, and says where it begins and ends. (The column's smallest and largest value, -inf and nan, stood under it.)
    @Test func aHistogramSaysWhereItBeginsAndEndsWhenTheColumnHasInfiniteValues() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let result = try #require(await session.run("SELECT x, d FROM (VALUES ('-inf'::DOUBLE, '-infinity'::DATE), (2.5, '2024-01-01'), (4, '2024-03-01'), (10, '2024-12-31'), ('inf', 'infinity'), ('nan', NULL)) v(x, d)", onProgress: nil).result)
        let summary = try await result.statistics.summary()
        #expect(summary[0].minimum == "-inf" && summary[0].maximum == "nan")
        let histograms = try await result.statistics.histograms(binCount: 5)
        let numbers = try #require(histograms.first { $0.column == 0 })
        #expect(numbers.lowLabel == "2.5" && numbers.bins.last?.label == "10")
        #expect(numbers.bins.reduce(0) { $0 + $1.count } == 3)
        let days = try #require(histograms.first { $0.column == 1 })
        #expect(days.lowLabel == "2024-01-01" && days.bins.last?.label == "2024-12-31")
        await instance.close()
    }

    /// The ends of a histogram of days are the days DuckDB writes: in its calendar, which
    /// has no days left out in 1582, and with its mark for the years before the year 1.
    @Test func theEndsOfAHistogramOfOldDaysAreTheDaysDuckDBWrites() async throws {
        #expect(LocalStatistics.dateText(seconds: 0, withTime: false) == "1970-01-01")
        #expect(LocalStatistics.dateText(seconds: 1_709_302_745, withTime: true) == "2024-03-01 14:19:05")
        #expect(LocalStatistics.dateText(seconds: -1, withTime: true) == "1969-12-31 23:59:59")
        #expect(LocalStatistics.dateText(seconds: 86_400.0 * 2_932_896, withTime: false) == "9999-12-31")
        #expect(LocalStatistics.dateText(seconds: .infinity, withTime: false) == "inf" && LocalStatistics.dateText(seconds: 1e300, withTime: true) == "1e+300")
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let result = try #require(await session.run("""
            SELECT d, b, t FROM (VALUES ('-infinity'::DATE, '-infinity'::DATE, '-infinity'::TIMESTAMP),
              ('1400-01-01', '0045-03-15 (BC)', '1500-06-15 12:30:00'), ('1500-06-15', '0001-01-01', '1500-06-16 01:02:03'), ('1582-10-14', '0001-12-31 (BC)', '1500-06-17 00:00:00'),
              ('infinity', 'infinity', 'infinity')) v(d, b, t)
            """, onProgress: nil).result)
        let histograms = try await result.statistics.histograms(binCount: 4)
        let days = try #require(histograms.first { $0.column == 0 })
        #expect(days.lowLabel == "1400-01-01" && days.bins.last?.label == "1582-10-14")
        let before = try #require(histograms.first { $0.column == 1 })
        #expect(before.lowLabel == "0045-03-15 (BC)" && before.bins.last?.label == "0001-01-01")
        let moments = try #require(histograms.first { $0.column == 2 })
        #expect(moments.lowLabel == "1500-06-15 12:30:00" && moments.bins.last?.label == "1500-06-17 00:00:00")
        await instance.close()
    }

    @Test func aPreviewSaysThatItIsAboutTheFirstRows() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        guard case .result(let preview) = await session.preview("SELECT i, 'x' AS c FROM range(100000) t(i)", policy: PreviewPolicy(rowLimit: 500, timeBudget: TestTiming.patience)) else {
            Issue.record("no preview"); return
        }
        #expect(preview.statistics.basis == .firstRows(500))
        let summary = try await preview.statistics.summary()
        #expect(summary[0].rowCount == 500 && summary[0].maximum == "499")
        let empty = try #require(await session.run("SELECT 1 AS a, 'x' AS b WHERE false", onProgress: nil).result)
        #expect(try await empty.statistics.summary().map(\.rowCount) == [0, 0])
        #expect(try await empty.statistics.histograms(binCount: 10).isEmpty)
        #expect(try await empty.statistics.topValues(limit: 5).allSatisfy { $0.entries.isEmpty })
        // One value only is one bin.
        let single = try #require(await session.run("SELECT 5 AS five FROM range(10)", onProgress: nil).result)
        let bins = try #require(await single.statistics.histograms(binCount: 10).first).bins
        #expect(bins.count == 1 && bins[0].count == 10 && bins[0].upperBound == 5)
        await instance.close()
    }

    @Test func aStageCanBeCancelledAndAskedAgain() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let result = try #require(await session.run("SELECT i, md5(i::VARCHAR) AS h, i::VARCHAR AS s FROM range(6000000) t(i)", onProgress: nil).result)
        let statistics = result.statistics
        async let first: [ColumnTopValues] = statistics.topValues(limit: 10)
        // Cancel as soon as a stage runs (the summary comes first, then the top values).
        var cancelled = false
        for _ in 0..<400 where !cancelled {
            try await Task.sleep(nanoseconds: 5_000_000)
            statistics.cancel()
            cancelled = true
        }
        do {
            _ = try await first
            // On a fast machine the stage may be over before the cancel arrives: then it simply has its result.
        } catch is CancellationError {
        }
        // Whatever happened, asking again gives the full answer.
        let top = try await statistics.topValues(limit: 10)
        #expect(top.first { $0.column == 2 }?.entries.count == 10)
        await instance.close()
    }

    @Test func aVeryLargeResultIsSampled() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        // Just above the threshold; three narrow columns keep it quick.
        let rows = LocalStatistics.sampleAbove + 1000
        let result = try #require(await session.run("SELECT i AS id, i % 5 AS k FROM range(\(rows)) t(i)", onProgress: nil).result)
        #expect(result.statistics.basis == .sample(rows: LocalStatistics.sampleRows, of: rows))
        let summary = try await result.statistics.summary()
        #expect(summary[0].rowCount == LocalStatistics.sampleRows)
        #expect(abs((summary[0].mean ?? 0) - Double(rows) / 2) < Double(rows) * 0.01)
        let top = try #require(await result.statistics.topValues(limit: 5).first { $0.column == 1 })
        #expect(top.entries.count == 5 && top.entries.allSatisfy { abs($0.count - 200_000) < 5_000 })
        await instance.close()
    }

    /// One statement about all the columns at once went deeper into DuckDB than a thread of a queue has room for.
    @Test func aResultOfTwoThousandColumnsHasItsStatistics() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let columns = 2_000
        let sql = "SELECT " + (0..<columns).map { "range + \($0) AS c\($0)" }.joined(separator: ", ") + ", 'duck ' || (range % 3) AS name FROM range(500)"
        let result = try #require(await session.run(sql, onProgress: nil).result)
        let summary = try await result.statistics.summary()
        #expect(summary.count == columns + 1)
        #expect(summary.map(\.column) == Array(0...columns))
        #expect(summary.allSatisfy { $0.rowCount == 500 && $0.nullCount == 0 })
        #expect(summary[0].minimum == "0" && summary[0].maximum == "499" && summary[0].mean == 249.5)
        #expect(summary[columns - 1].minimum == "\(columns - 1)" && summary[columns - 1].maximum == "\(columns + 498)" && summary[columns - 1].approximateDistinctCount == 500)
        #expect(summary[columns].approximateDistinctCount == 3 && summary[columns].mean == nil)
        #expect(try await result.statistics.histograms(binCount: 10).count == columns)
        #expect(try await result.statistics.topValues(limit: 5).map(\.column) == [columns])
        await instance.close()
    }
}

@Suite struct TheOperatorsOfAStatement {
    @Test func areThereAfterARunAndAreTheUsersOwn() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        #expect(await session.lastProfile() == nil)
        _ = await session.run("CREATE TABLE big AS SELECT i AS id, i % 100 AS k FROM range(500000) t(i)", onProgress: nil)
        _ = await session.run("CREATE TABLE dim AS SELECT i AS k, 'g' || (i % 7) AS grp FROM range(100) t(i)", onProgress: nil)
        let result = try #require(await session.run("SELECT grp, count(*) AS n FROM big JOIN dim USING (k) WHERE id >= 100000 GROUP BY grp ORDER BY n DESC", onProgress: nil).result)
        #expect(result.rowCount == 7)
        let profile = try #require(await session.lastProfile())
        func all(_ node: OperatorProfile) -> [OperatorProfile] { [node] + node.children.flatMap(all) }
        let nodes = all(profile)
        let names = nodes.map(\.name)
        #expect(!names.contains("CREATE_TABLE_AS") && !names.contains("QUERY"), "\(names)")     // the engine's own wrapping is not shown
        #expect(names.contains { $0.contains("JOIN") }, "\(names)")
        #expect(names.contains { $0.contains("GROUP_BY") || $0.contains("AGGREGATE") }, "\(names)")
        #expect(names.contains { $0.contains("ORDER") || $0.contains("TOP") }, "\(names)")
        let scans = nodes.filter { $0.name.contains("SCAN") }
        #expect(scans.count == 2, "\(names)")
        #expect(scans.contains { $0.rows == 400_000 }, "\(scans)")              // the filtered scan of big
        #expect(nodes.allSatisfy { $0.seconds >= 0 })
        #expect(nodes.contains { $0.seconds > 0 })
        // What the operators say about themselves comes field by field.
        let big = try #require(scans.first { $0.rows == 400_000 })
        #expect(big.details["Table"]?.hasSuffix("big") == true, "\(big.details)")
        #expect((big.rowsScanned ?? 0) >= 400_000 && (big.rowsScanned ?? 0) <= 500_000)
        #expect(big.details["Filters"]?.contains("id") == true, "\(big.details)")
        #expect(big.details["info"] == nil)          // DuckDB's text of the description was taken apart: if this fails, its form has changed
        #expect(big.estimatedRows != nil && big.details["Estimated Cardinality"] == nil, "\(big.details)")
        #expect((big.bytes ?? 0) > 0)
        let join = try #require(nodes.first { $0.name.contains("JOIN") })
        #expect(join.details["Join Type"] == "INNER" && join.details["Conditions"] != nil, "\(join.details)")
        // And the statement as a whole.
        let statistics = try #require(await session.lastRunStatistics())
        print("run statistics: \(statistics.metrics.keys.sorted())")
        #expect((statistics.seconds ?? 0) > 0)
        #expect(statistics.cpuSeconds != nil)
        #expect(!statistics.metrics.isEmpty)
        // A preview does not replace it; the next run does.
        _ = await session.preview("SELECT * FROM dim", policy: .patient)
        #expect(await session.lastProfile() == profile)
        _ = await session.run("SELECT count(*) FROM dim", onProgress: nil)
        #expect(await session.lastProfile() != profile)
        await instance.close()
    }
}

@Suite struct TheTextOfAnOperatorsDescription {
    @Test func isTakenApartWhereItHasTheKnownForm() {
        #expect(ProfileText.fields("{Join Type=INNER, Conditions='k = k', Estimated Cardinality=102040}") == ["Join Type": "INNER", "Conditions": "k = k", "Estimated Cardinality": "102040"])
        #expect(ProfileText.fields("{Table=memory.main.big, Filters='(id >= 100000) AND name = \\'a, b\\'', Projections=k}")
                == ["Table": "memory.main.big", "Filters": "(id >= 100000) AND name = 'a, b'", "Projections": "k"])
        #expect(ProfileText.fields("{Projections=#1\n#2\n#0, Estimated Cardinality=5}") == ["Projections": "#1\n#2\n#0", "Estimated Cardinality": "5"])
        // Not of that form: left whole by the caller.
        #expect(ProfileText.fields("something else") == nil)
        #expect(ProfileText.fields("{}") == nil)
        #expect(ProfileText.fields("{no equals sign}") == nil)
        #expect(ProfileText.fields("{A='never closed}") == nil)
    }
}

@Suite struct TheExtensions {
    @Test func theListKnowsWhatIsBuiltInAndWhatIsAvailable() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let list = try await instance.extensions.list()
        #expect(list.map(\.name) == list.map(\.name).sorted())
        let builtIn = list.filter { $0.state == .builtIn }.map(\.name)
        #expect(builtIn == ["autocomplete", "core_functions", "fts", "httpfs", "icu", "json", "parquet"])
        let httpfs = try #require(list.first { $0.name == "httpfs" })
        #expect(httpfs.aliases.contains("https") && httpfs.aliases.contains("s3"))
        #expect(httpfs.version?.isEmpty == false && httpfs.source == nil)
        let spatial = try #require(list.first { $0.name == "spatial" })
        #expect(spatial.state == .available && spatial.version == nil && !spatial.description.isEmpty)
        #expect(list.count > 20)
        await #expect(throws: EngineError.self) { try await instance.extensions.install("not a name; DROP") }
        await instance.close()
    }

    @Test(.enabled(if: Scratch.online)) func installLoadUpdateAndTheNotice() async throws {
        try await NetworkTurn.shared.oneAtATime { try await self.installLoadUpdateAndTheNoticeAlone() }
    }
    private func installLoadUpdateAndTheNoticeAlone() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let extensions = instance.extensions
        final class Seen: @unchecked Sendable {
            private let lock = NSLock()
            private var changes: [ExtensionChange] = []
            func add(_ change: ExtensionChange) { lock.withLock { changes.append(change) } }
            var all: [ExtensionChange] { lock.withLock { changes } }
        }
        let seen = Seen()
        let listening = Task { for await change in instance.extensionChanges() { seen.add(change) } }
        func wait(_ condition: () -> Bool) async throws {
            for _ in 0..<Int(TestTiming.patience * 40) where !condition() { try await Task.sleep(nanoseconds: 25_000_000) }
        }

        // Pressed "Install": no statement behind it.
        try await extensions.install("tpch")
        #expect(try await extensions.list().first { $0.name == "tpch" }?.state == .installed)
        try await wait { seen.all.count >= 1 }
        #expect(seen.all.first?.installed.map(\.name) == ["tpch"])
        #expect(seen.all.first?.loaded.isEmpty == true)
        #expect(seen.all.first?.statement == nil)
        #expect(seen.all.first?.installed.first?.source == "core")
        try await extensions.load("tpch")
        let loaded = try #require(try await extensions.list().first { $0.name == "tpch" })
        #expect(loaded.state == .loaded && loaded.version?.isEmpty == false && loaded.source == "core")
        try await wait { seen.all.count >= 2 }
        #expect(seen.all.last?.loaded.map(\.name) == ["tpch"])
        let update = try await extensions.update("tpch")
        #expect(update.name == "tpch" && !update.updated && update.result == "NO_UPDATE_AVAILABLE")
        #expect(update.currentVersion == loaded.version)
        #expect(try await extensions.updateAll().map(\.name) == ["tpch"])
        await #expect(throws: EngineError.self) { _ = try await extensions.update("spatial") }      // not installed
        // The files are in the scratch directory, nowhere else.
        #expect(try FileManager.default.subpathsOfDirectory(atPath: scratch.extensionDirectory.path).contains { $0.hasSuffix("tpch.duckdb_extension") })
        await instance.close()
        await listening.value       // the stream ends with the instance
    }

    @Test(.enabled(if: Scratch.online)) func duckDBInstallingByItselfIsNoticedWithTheStatement() async throws {
        try await NetworkTurn.shared.oneAtATime { try await self.duckDBInstallingByItselfIsNoticedWithTheStatementAlone() }
    }
    private func duckDBInstallingByItselfIsNoticedWithTheStatementAlone() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open(autoinstall: true)
        let session = try instance.newSession()
        let stream = instance.extensionChanges()
        // A cast to INET needs the extension inet: DuckDB downloads, installs and loads it.
        let statement = "SELECT host('10.1.2.3/24'::INET) AS h"
        #expect(try await scalar(session, statement) == "10.1.2.3")
        var change: ExtensionChange?
        for await next in stream { change = next; break }
        #expect(change?.installed.map(\.name) == ["inet"])
        #expect(change?.loaded.map(\.name) == ["inet"])
        #expect(change?.statement == statement)
        #expect(change?.installed.first?.source == "core")
        // Nothing more to report for the next statement.
        #expect(try await scalar(session, "SELECT 1") == "1")
        await instance.close()
    }
}

@Suite struct HTTPS {
    @Test(.enabled(if: Scratch.online)) func aRemoteFileIsReadWithNothingInstalled() async throws {
        try await NetworkTurn.shared.oneAtATime { try await self.aRemoteFileIsReadWithNothingInstalledAlone() }
    }
    private func aRemoteFileIsReadWithNothingInstalledAlone() async throws {
        let scratch = try Scratch()
        // No automatic installs and an empty extension directory: only what is linked can answer.
        let instance = try await scratch.open(autoinstall: false)
        let session = try instance.newSession()
        #expect(try await scalar(session, "SELECT count(*) FROM 'https://blobs.duckdb.org/data/Star_Trek-Season_1.csv'") == "30")
        #expect(try await scalar(session, "SELECT install_mode || ' ' || loaded FROM duckdb_extensions() WHERE extension_name = 'httpfs'") == "STATICALLY_LINKED true")
        let downloaded = (try? FileManager.default.subpathsOfDirectory(atPath: scratch.extensionDirectory.path)) ?? []
        #expect(downloaded.filter { $0.hasSuffix(".duckdb_extension") }.isEmpty)
        // An explicit INSTALL httpfs still fetches DuckDB's loadable one into the extension
        // directory (as it does for any built-in extension); the one that is linked stays the
        // one in use, LOAD has nothing to do, and updates go on working.
        #expect(await session.run("INSTALL httpfs", onProgress: nil).error == nil)
        #expect(await session.run("LOAD httpfs", onProgress: nil).error == nil)
        #expect(try await instance.extensions.list().first { $0.name == "httpfs" }?.state == .builtIn)
        _ = try await instance.extensions.updateAll()
        #expect(try await scalar(session, "SELECT count(*) FROM 'https://blobs.duckdb.org/data/Star_Trek-Season_1.csv'") == "30")
        await instance.close()
    }

    @Test(.enabled(if: Scratch.online)) func certificatesAreChecked() async throws {
        try await NetworkTurn.shared.oneAtATime { try await self.certificatesAreCheckedAlone() }
    }
    private func certificatesAreCheckedAlone() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open(autoinstall: false)
        let session = try instance.newSession()
        // (No retries: a refused certificate is not worth trying again.)
        _ = await session.run("SET http_retries = 0", onProgress: nil)
        // (Short: while one request waits, DuckDB holds up the closing of connections in the whole process, and with them the other tests.)
        _ = await session.run("SET http_timeout = 8", onProgress: nil)
        // The same request to a host with a good certificate gets through to the server, which has no such file.
        let good = await session.run("SELECT * FROM read_csv('https://badssl.com/x.csv')", onProgress: nil).error
        // (When the site cannot be reached at all there is nothing to learn about certificates.)
        let text = (good?.message ?? "").lowercased()
        if text.contains("timeout") || text.contains("resolve") || text.contains("connect") { return }
        #expect(good?.message.contains("404") == true, "\(good?.message ?? "no error")")
        for host in ["expired.badssl.com", "self-signed.badssl.com", "wrong.host.badssl.com", "untrusted-root.badssl.com"] {
            let error = await session.run("SELECT * FROM read_csv('https://\(host)/x.csv')", onProgress: nil).error
            #expect(error != nil, "\(host) was accepted")
            #expect(error?.message.contains("404") != true, "\(host): the request went through: \(error?.message ?? "")")
            let text = (error?.message ?? "").lowercased()
            #expect(text.contains("ssl") || text.contains("certificate") || text.contains("tls"), "\(host): \(error?.message ?? "")")
        }
        await instance.close()
    }

    @Test func withRemotePreviewsOffTypingDoesNothingAndAChecksNeverBinds() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let text = "SELECT * FROM 'https://blobs.duckdb.org/data/Star_Trek-Season_1.csv'"
        guard case .notPreviewable(.remotePreviewsOff("https://")) = await session.preview(text, policy: PreviewPolicy(remotePreviews: .off)) else {
            Issue.record("a remote statement was previewed"); return
        }
        guard case .notPreviewable(.remoteNeedsConsent("https://")) = await session.preview(text, policy: PreviewPolicy(remotePreviews: .ask)) else {
            Issue.record("a remote statement was previewed without asking"); return
        }
        guard case .valid(.select, let columns) = await session.check(text, policy: .standard) else { Issue.record("not valid"); return }
        #expect(columns.isEmpty)        // only parsed
        #expect(await instance.remoteCacheStatistics() == RemoteCacheStatistics(bytes: 0, files: 0))
        await instance.close()
    }

    @Test(.enabled(if: Scratch.online)) func aRemoteFileIsPreviewedAndWhatWasReadIsKept() async throws {
        try await NetworkTurn.shared.oneAtATime { try await self.aRemoteFileIsPreviewedAndWhatWasReadIsKeptAlone() }
    }
    private func aRemoteFileIsPreviewedAndWhatWasReadIsKeptAlone() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let url = "https://blobs.duckdb.org/data/Star_Trek-Season_1.csv"
        let policy = PreviewPolicy(rowLimit: 10, remoteTimeBudget: 60)
        guard case .result(let first) = await session.preview("SELECT * FROM '\(url)'", policy: policy) else { Issue.record("no preview"); return }
        #expect(first.rowCount == 10 && !first.isComplete)
        let cached = await instance.remoteCacheStatistics()
        #expect(cached.files == 1 && cached.bytes > 1000)
        // A variation, and another session of the instance: answered from what is held.
        guard case .result(let filtered) = await session.preview("SELECT count(*) AS n FROM '\(url)' WHERE season_num = 1", policy: policy) else { Issue.record("no preview"); return }
        #expect(try await filtered.page(offset: 0, count: 1).text(row: 0, column: 0) == "30")
        let other = try instance.newSession()
        #expect(try await scalar(other, "SELECT count(*) FROM '\(url)'") == "30")
        #expect(await instance.remoteCacheStatistics() == cached)
        // A part of a statement that reads a remote file is previewed too.
        let text = "WITH st AS (FROM '\(url)') SELECT count(*) FROM st"
        guard case .result(let part) = await session.preview(text, target: scratch.engine.syntax.previewTargets(in: text)[1], policy: policy) else { Issue.record("no preview of the part"); return }
        #expect(part.rowCount == 10)
        await instance.clearRemoteCache()
        #expect(await instance.remoteCacheStatistics() == RemoteCacheStatistics(bytes: 0, files: 0))
        #expect(try await scalar(other, "SELECT count(*) FROM '\(url)'") == "30")       // read again
        #expect(await instance.remoteCacheStatistics().files == 1)
        await instance.close()
    }
}

@Suite struct ManyResultsAtOnce {
    @Test func resultsAreIndependentAndThePastStaysReadableWhileTheNextIsWritten() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        var handles: [ResultHandle] = []
        for index in 0..<150 {
            handles.append(try #require(await session.run("SELECT \(index) AS n, i FROM range(\(index + 1)) t(i)", onProgress: nil).result))
        }
        // None replaced another.
        #expect(try await handles[0].page(offset: 0, count: 1).text(row: 0, column: 0) == "0")
        #expect(try await handles[77].page(offset: 77, count: 1).text(row: 0, column: 1) == "77")
        #expect(handles[149].rowCount == 150)
        // An old result is paged, sorted and summarised while the session writes a large new one.
        async let writing = session.run("SELECT i, md5(i::VARCHAR) AS h FROM range(3000000) t(i)", onProgress: nil)
        let old = handles[100]
        for offset in stride(from: 0, to: 100, by: 10) {
            #expect(try await old.page(offset: offset, count: 10).rowCount == 10)
        }
        #expect(try await old.sorted(by: [SortKey(column: 1, ascending: false)]).page(offset: 0, count: 1).text(row: 0, column: 1) == "100")
        #expect(try await old.statistics.summary().first?.rowCount == 101)
        let large = try #require(await writing.result)
        #expect(large.rowCount == 3_000_000)
        // A page that is being fetched when its handle is disposed of still returns.
        async let page = large.page(offset: 2_999_000, count: 500)
        large.dispose()
        _ = try? await page
        for handle in handles { handle.dispose() }
        await instance.close()
    }

    @Test func sizesAreKnownAndTheStoreGivesSpaceBack() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let empty = instance.resultStoreByteSize
        let query = "SELECT i, i::VARCHAR AS s, random() AS d, md5(i::VARCHAR) AS h FROM range(2000000) t(i)"
        let first = try #require(await session.run(query, onProgress: nil).result)
        // About 55 MiB in the file; the estimate from the table's blocks is close to what the file grew by.
        let grown = instance.resultStoreByteSize - empty
        #expect(first.approximateByteSize > 20_000_000 && first.approximateByteSize < 150_000_000)
        #expect(abs(first.approximateByteSize - grown) < grown / 2, "estimate \(first.approximateByteSize), file grew by \(grown)")
        // A sorted view costs only its order, far less than the rows.
        let sorted = try await first.sorted(by: [SortKey(column: 2)])
        #expect(sorted.approximateByteSize > 0 && sorted.approximateByteSize < first.approximateByteSize / 2)
        // A small result has an estimate too.
        let small = try #require(await session.run("SELECT 1 AS a, 'x' AS b", onProgress: nil).result)
        #expect(small.approximateByteSize > 0 && small.approximateByteSize < 10_000)

        // Six more results of the same size, each disposed of before the next: the blocks of
        // a disposed result are used again, so the file stays near one result instead of
        // growing by 55 MiB each time. (It is cut back only when its end is free, so it does
        // not always return to its smallest size.)
        sorted.dispose()
        first.dispose()
        small.dispose()
        var peak = 0
        for _ in 0..<6 {
            let next = try #require(await session.run(query, onProgress: nil).result)
            peak = max(peak, instance.resultStoreByteSize)
            next.dispose()
            try await Task.sleep(nanoseconds: 150_000_000)        // space is given back behind the scenes
        }
        // Without reuse the file would have reached seven results; with it, it stays within a few
        // (a result that is disposed of while the next is being written is freed a little later).
        #expect(peak < empty + grown * 4, "peak \(peak), one result is \(grown)")
        var settled = instance.resultStoreByteSize
        for _ in 0..<100 where settled >= empty + grown * 2 {
            try await Task.sleep(nanoseconds: 50_000_000)
            settled = instance.resultStoreByteSize
        }
        #expect(settled < empty + grown * 2, "after everything was disposed of: \(settled)")

        await instance.close()
    }
}

@Suite struct LongValues {
    /// QA-21: 300 cells of 1 MB are not 300 MB in a page.
    @Test func aPageCarriesTheBeginningOfALongText() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let result = try #require(await session.run("""
            SELECT i AS id, repeat(chr(65 + (i % 26)::INTEGER), 1000000) AS big, 'short ' || i AS small, [repeat('y', 5000)] AS list, repeat('🦆', 1500) AS ducks,
                   CASE WHEN i % 2 = 0 THEN repeat('z', 1000) END AS exactly, DATE '2026-01-01' + i::INTEGER AS d
            FROM range(300) t(i)
            """, onProgress: nil).result)
        let started = Date()
        let page = try await result.page(offset: 0, count: 300)
        let seconds = Date().timeIntervalSince(started)
        var bytes = 0
        for row in 0..<300 { for column in 0..<7 { bytes += page.text(row: row, column: column)?.utf8.count ?? 0 } }
        #expect(bytes < 6_000_000, "\(bytes) bytes in a page")
        print("a page of 300 rows with 1 MB cells: \(String(format: "%.0f", seconds * 1000)) ms, \(bytes) bytes of text")
        #expect(page.hasCutText)
        #expect(page.text(row: 1, column: 1) == String(repeating: "B", count: 1000) && page.fullLength(row: 1, column: 1) == 1_000_000)
        #expect(page.text(row: 1, column: 2) == "short 1" && page.fullLength(row: 1, column: 2) == nil)
        #expect(page.text(row: 1, column: 3)?.count == 1000 && page.fullLength(row: 1, column: 3) == 5002)
        // Characters, not bytes: 1,500 ducks are cut to 1,000 ducks.
        #expect(page.text(row: 0, column: 4) == String(repeating: "🦆", count: 1000) && page.fullLength(row: 0, column: 4) == 1500)
        // Exactly at the limit is whole; NULL is NULL; what cannot be long is left alone.
        #expect(page.text(row: 0, column: 5)?.count == 1000 && page.fullLength(row: 0, column: 5) == nil && page.isNull(row: 1, column: 5))
        #expect(page.text(row: 2, column: 6) == "2026-01-03" && page.text(row: 2, column: 0) == "2")
        // Another limit, none at all, and the whole value of one cell.
        let wide = try await result.page(offset: 5, count: 2, structured: false, textLimit: 10)
        #expect(wide.text(row: 0, column: 1) == "FFFFFFFFFF" && wide.fullLength(row: 0, column: 2) == nil && wide.text(row: 1, column: 2) == "short 6")
        #expect(try await result.page(offset: 5, count: 1, structured: false, textLimit: nil).text(row: 0, column: 1)?.count == 1_000_000)
        guard case .scalar(let whole, _) = try await result.cell(row: 5, column: 1) else { Issue.record("no cell"); return }
        #expect(whole.count == 1_000_000)
        // Sorted handles page the same way.
        let sorted = try await result.sorted(by: [SortKey(column: 0, ascending: false)])
        let last = try await sorted.page(offset: 0, count: 1)
        #expect(last.text(row: 0, column: 0) == "299" && last.fullLength(row: 0, column: 1) == 1_000_000)
        await instance.close()
    }
}

@Suite struct HistogramsOfManyAndOddColumns {
    @Test func someColumnsOnlyAndExtremesInTheirOwnBins() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let result = try #require(await session.run("""
            SELECT i AS a, i % 10 AS b, 'x' AS t, CASE WHEN i = 0 THEN -1.7976931348623157e308 WHEN i = 1 THEN 1.7976931348623157e308 ELSE 0 END AS wide,
                   7 AS one, CASE WHEN i % 2 = 0 THEN 'inf'::DOUBLE ELSE i END AS infinite, NULL::INTEGER AS nothing
            FROM range(1000) r(i)
            """, onProgress: nil).result)
        // Only what is asked for, in the order of the columns; asking again costs nothing.
        let some = try await result.statistics.histograms(binCount: 10, columns: [1, 0, 2, 99])
        #expect(some.map(\.column) == [0, 1])
        #expect(some[0].bins.count == 10 && some[0].bins.allSatisfy { $0.count == 100 })
        #expect(some[1].bins.reduce(0) { $0 + $1.count } == 1000 && some[1].bins.first?.count == 100)
        let all = try await result.statistics.histograms(binCount: 10)
        #expect(all.map(\.column) == [0, 1, 3, 4, 5])
        #expect(all[0] == some[0])
        // The whole range of a double: the two ends in the first and last bin, the rest in the middle.
        let wide = all[2].bins.map(\.count)
        #expect(wide.first == 1 && wide.last == 1 && wide.reduce(0, +) == 1000 && all[2].bins.allSatisfy { $0.upperBound.isFinite })
        // One value: one bin. Infinite values are left out. A column of NULLs has none.
        #expect(all[3].bins.map(\.count) == [1000])
        #expect(all[4].bins.reduce(0) { $0 + $1.count } == 500)
        await instance.close()
    }
}

@Suite struct DistinctCounts {
    @Test func areCountedWhereTheResultIsReadWholeAndSaySo() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        // Values that an estimate gets nearly right: counted, they are right.
        let result = try #require(await session.run("SELECT i AS id, i % 4999 AS k, CASE WHEN i % 3 = 0 THEN NULL ELSE i % 7 END AS n, [i % 5] AS l FROM range(80000) t(i)", onProgress: nil).result)
        let summary = try await result.statistics.summary()
        #expect(summary.allSatisfy { $0.isDistinctCountExact })
        #expect(summary.map(\.approximateDistinctCount) == [80_000, 4999, 7, 5])
        // Of the rows that passed a filter as well.
        let filtered = try await result.filtered(by: ResultFilter(conditions: [.init(column: 0, test: .less(.value("1000")))]))
        let part = try await filtered.statistics.summary()
        #expect(part[1].approximateDistinctCount == 1000 && part[1].isDistinctCountExact)
        // A preview that was cut is the first rows only: what it counts is exact for those rows.
        guard case .result(let preview) = await session.preview("SELECT i % 10 AS d FROM range(5000) t(i)", policy: PreviewPolicy(rowLimit: 100, timeBudget: TestTiming.patience)) else { Issue.record("no preview"); return }
        #expect(preview.statistics.basis == .firstRows(100))
        let first = try await preview.statistics.summary()
        #expect(first[0].isDistinctCountExact == false)
        // Above the limit the count is an estimate, and says so.
        let large = try #require(await session.run("SELECT i % 1000 AS k FROM range(\(ColumnSummary.exactDistinctRowLimit + 1)) t(i)", onProgress: nil).result)
        let estimated = try await large.statistics.summary()[0]
        #expect(!estimated.isDistinctCountExact && abs(estimated.approximateDistinctCount - 1000) < 100)
        await instance.close()
    }
}
