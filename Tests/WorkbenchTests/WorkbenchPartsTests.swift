// The smaller parts of the database window's models: the page cache, the grid's selection and
// clipboard formats, the progress bar's rules, statistics, the catalog tree, errors, the words
// of the status line, extensions, the mode switch, settings. And a few against the real engine.
import Foundation
import Testing
import DuckDBEngine
import DuckDBEngineMock
@testable import Workbench

@Suite @MainActor struct ThePageCache {
    @Test func pagesAreReadOnDemandKeptAndDroppedWhenFull() async throws {
        let (engine, model) = try await mockWindow()
        let tab = try #require(model.selectedTab)
        tab.run(spans(engine, "SELECT * FROM orders"))
        await tab.waitForRun()
        let handle = try #require(tab.visibleSlot?.current)
        let cache = ResultPageCache(handle: handle, capacity: 4)
        #expect(cache.pageSize == 500 && cache.rowCount == 1_000_000 && cache.columnCount == 30)
        // Wide results are read in smaller pages: at most about 20,000 cells each.
        #expect(ResultPageCache.pageSize(forColumns: 300) == 66 && ResultPageCache.pageSize(forColumns: 40) == 500 && ResultPageCache.pageSize(forColumns: 5_000) == 50)
        #expect(cache.text(row: 10, column: 0) == nil)             // not loaded, and asking starts nothing
        var loaded: [Range<Int>] = []
        cache.onLoad = { loaded.append($0) }
        cache.want(rows: 480..<520)
        try await waitUntil("two pages") { cache.fetchCount == 2 }
        #expect(Set(loaded) == [0..<500, 500..<1000])
        #expect(cache.text(row: 499, column: 0) == .some("500"))
        #expect(cache.text(row: 1, column: 12) == .some(nil))      // NULL is not "not loaded"
        cache.want(rows: 480..<520)
        #expect(cache.fetchCount == 2)                              // nothing is read twice
        // More pages than the cache holds: the ones used longest ago go.
        cache.want(rows: 10_000..<11_500)
        try await waitUntil("three more pages") { cache.fetchCount == 5 }
        #expect(!cache.isLoaded(row: 0) && cache.isLoaded(row: 11_000))
        #expect(cache.text(row: 1_000_000, column: 0) == nil && cache.text(row: 0, column: 30) == nil)
        await model.close()
    }

    @Test func aFastScrollReadsOnlyWhereItEndsUp() async throws {
        let (engine, model) = try await mockWindow()
        engine.latency = 0.02
        let tab = try #require(model.selectedTab)
        tab.run(spans(engine, "SELECT * FROM orders"))
        await tab.waitForRun()
        let cache = ResultPageCache(handle: try #require(tab.visibleSlot?.current), concurrency: 2)
        for position in stride(from: 0, to: 900_000, by: 3_000) { cache.want(rows: position..<(position + 1_000)) }
        cache.want(rows: 950_000..<950_040)
        try await waitUntil("the last rows") { cache.isLoaded(row: 950_020) }
        #expect(cache.fetchCount <= 6)                              // 300 positions were asked for
        #expect(cache.droppedRequests > 250)
        await model.close()
    }

    @Test func aDisposedResultFailsOnce() async throws {
        let (engine, model) = try await mockWindow()
        let tab = try #require(model.selectedTab)
        tab.run(spans(engine, "SELECT * FROM customers"))
        await tab.waitForRun()
        let handle = try #require(tab.visibleSlot?.current)
        let cache = ResultPageCache(handle: handle)
        var failures = 0
        cache.onFailure = { _ in failures += 1 }
        handle.dispose()
        cache.want(rows: 0..<2_000)
        try await waitUntil("the failure") { failures == 1 }
        cache.want(rows: 3_000..<4_000)
        #expect(failures == 1)
        await model.close()
    }
}

@Suite struct TheGrid {
    let columns = [ResultColumn(name: "id", typeName: "BIGINT", typeClass: .number), ResultColumn(name: "the name", typeName: "VARCHAR", typeClass: .text),
                   ResultColumn(name: "ok", typeName: "BOOLEAN", typeClass: .boolean)]
    let rows: [[String?]] = [["1", "plain", "true"], ["2", "a,b \"c\"\nd", nil], ["3", "it's\ttabbed|", "false"], ["4", "", "true"]]

    @Test func selectionsAreRectanglesThatGrowAndStayInside() {
        var selection = GridSelection(anchor: GridCell(row: 5, column: 2))
        #expect(selection.isSingleCell && selection.cellCount == 1)
        selection = selection.moved(rows: -2, columns: 1, extending: true, rowCount: 100, columnCount: 4)
        #expect(selection.rows == 3...5 && selection.columns == 2...3 && selection.cellCount == 6)
        #expect(selection.contains(row: 4, column: 3) && !selection.contains(row: 6, column: 3))
        selection = selection.moved(rows: -50, columns: 50, extending: false, rowCount: 100, columnCount: 4)
        #expect(selection == GridSelection(anchor: GridCell(row: 0, column: 3)))
        #expect(GridSelection.rows(2...4, columnCount: 3)?.cellCount == 9)
        #expect(GridSelection.column(1, rowCount: 10)?.rows == 0...9)
        #expect(GridSelection.all(rowCount: 0, columnCount: 3) == nil)
        #expect(GridSelection(anchor: GridCell(row: 9, column: 9)).clamped(rowCount: 3, columnCount: 2)?.focus == GridCell(row: 2, column: 1))
    }

    /// A comma, a quote or a bar with a combining mark on it is one character with the mark, and still the comma,
    /// the quote, the bar to whoever reads what was copied.
    @Test func aDelimiterWithACombiningMarkOnItIsStillADelimiter() {
        let text = ResultColumn(name: "t", typeName: "VARCHAR", typeClass: .text)
        #expect(ResultExport.csvField("a,\u{301}b") == "\"a,\u{301}b\"")
        #expect(ResultExport.csvField("say \"\u{301}x") == "\"say \"\"\u{301}x\"")
        #expect(ResultExport.markdownField("a|\u{301}b") == "a\\|\u{301}b")
        #expect(ResultExport.literal("it'\u{301}s", text) == "'it''\u{301}s'")
        #expect(NestedValue.scalar(text: "it'\u{301}s", kind: .string).sqlText == "'it''\u{301}s'")
        // And as they were without one.
        #expect(ResultExport.csvField("a,b") == "\"a,b\"" && ResultExport.csvField("plain") == "plain" && ResultExport.markdownField("a|b") == "a\\|b")
        #expect(ResultExport.literal("it's", text) == "'it''s'")
    }

    /// A column of very long texts: the card shows the beginning of the smallest and the largest, not megabytes.
    @Test func aCardShowsTheBeginningOfAVeryLongSmallestAndLargestValue() {
        let column = ResultColumn(name: "big", typeName: "VARCHAR", typeClass: .text)
        let long = String(repeating: "x", count: 3_000_000)
        var summary = ColumnSummary(column: 0, rowCount: 2, nullCount: 0, approximateDistinctCount: 2, minimum: long, maximum: long + "y", mean: nil, isDistinctCountExact: true)
        var card = ColumnCard(index: 0, column: column, summary: summary)
        #expect((card.minimumText?.count ?? 0) <= ColumnCard.boundLimit + 1 && card.minimumText?.hasSuffix("…") == true)
        #expect((card.rangeText?.count ?? 0) <= 2 * ColumnCard.boundLimit + 5 && card.rangeText?.contains(" – ") == true)
        // One value in all is said once; short ones and numbers are as they were.
        summary.maximum = long
        card.summary = summary
        #expect(card.rangeText == card.minimumText)
        let number = ColumnCard(index: 0, column: ResultColumn(name: "n", typeName: "BIGINT", typeClass: .number),
                                summary: ColumnSummary(column: 0, rowCount: 2, nullCount: 0, approximateDistinctCount: 2, minimum: "1000", maximum: "2500000", mean: nil, isDistinctCountExact: true))
        #expect(number.rangeText == "1,000 – 2,500,000")
    }

    /// Under a histogram stand its ends. They are the column's smallest and largest value, unless those are infinite
    /// or no number: the histogram is of the values between, and "-inf" and "nan" stood under bars from 2.5 to 2,500.
    @Test func theEndsUnderAHistogramAreTheHistogramsWhenTheColumnsAreInfinite() {
        let column = ResultColumn(name: "x", typeName: "DOUBLE", typeClass: .number)
        let bins = [ColumnHistogram.Bin(upperBound: 1000, label: "1000", count: 2), ColumnHistogram.Bin(upperBound: 2500, label: "2500", count: 1)]
        func card(_ minimum: String, _ maximum: String, low: String?) -> ColumnCard {
            var card = ColumnCard(index: 0, column: column, summary: ColumnSummary(column: 0, rowCount: 5, nullCount: 0, approximateDistinctCount: 5, minimum: minimum, maximum: maximum, mean: nil, isDistinctCountExact: true))
            card.histogram = ColumnHistogram(column: 0, bins: bins, lowLabel: low)
            return card
        }
        #expect(card("-inf", "nan", low: "2.5").histogramEnds == ["2.5", "2,500"])
        #expect(card("2.5", "inf", low: "2.5").histogramEnds == ["2.5", "2,500"])
        #expect(card("-inf", "2500", low: "2.5").histogramEnds == ["2.5", "2,500"])
        // Finite ends are the column's own, as they were, and so is everything where the histogram does not say its beginning.
        #expect(card("2.5", "2500.0", low: "2.5").histogramEnds == ["2.5", "2,500"])
        #expect(card("3", "2499.99", low: "2.5").histogramEnds == ["3", "2,499.99"])
        #expect(card("-inf", "nan", low: nil).histogramEnds == ["-inf", "nan"])
        let day = ResultColumn(name: "d", typeName: "DATE", typeClass: .temporal)
        var days = ColumnCard(index: 0, column: day, summary: ColumnSummary(column: 0, rowCount: 5, nullCount: 0, approximateDistinctCount: 5, minimum: "-infinity", maximum: "infinity", mean: nil, isDistinctCountExact: true))
        days.histogram = ColumnHistogram(column: 0, bins: [ColumnHistogram.Bin(upperBound: 1, label: "2024-12-31", count: 3)], lowLabel: "2024-01-01")
        #expect(days.histogramEnds == ["2024-01-01", "2024-12-31"])
    }

    @Test func theColumnOfRowNumbersHasRoomForTheLargestAsItIsWritten() {
        // "1,000" is five characters and "10,000,000" ten: the separators count.
        #expect(GridGutter.width(rowCount: 1_000) == ceil(5 * 7.5 + 22) && GridGutter.width(rowCount: 10_000_000) == ceil(10 * 7.5 + 22))
        #expect(GridGutter.width(rowCount: 0) == GridGutter.width(rowCount: 999) && GridGutter.width(rowCount: 100_000) > GridGutter.width(rowCount: 1_000))
    }

    @Test func aDragThatBeganOnARowNumberSelectsWholeRows() throws {
        let clicked = try #require(GridSelection.rows(2...2, columnCount: 6))
        // The pointer moves down the row numbers: rows 2 to 5, every column (it was the first column alone).
        let down = clicked.dragged(toRow: 5, tableColumn: 0, columnCount: 6, gutterRow: 2)
        #expect(down.rows == 2...5 && down.columns == 0...5)
        // And up past where it began, and over the cells: whole rows still.
        let up = down.dragged(toRow: 0, tableColumn: 3, columnCount: 6, gutterRow: 2)
        #expect(up.rows == 0...2 && up.columns == 0...5)
        // A drag that began in a cell is the cells from there to the pointer, as before.
        let cell = GridSelection(anchor: GridCell(row: 1, column: 3))
        #expect(cell.dragged(toRow: 4, tableColumn: 2, columnCount: 6) == GridSelection(anchor: GridCell(row: 1, column: 3), focus: GridCell(row: 4, column: 1)))
        #expect(cell.dragged(toRow: 4, tableColumn: 0, columnCount: 6).columns == 0...3)
        #expect(cell.dragged(toRow: 4, tableColumn: 9, columnCount: 6).columns == 3...3)
    }

    @Test func aPageThatArrivesAfterScrollingAwaySharesNoRowsWithTheScreen() {
        // The crash of 26 November: rows 0..<500 arrived while rows 4,217... were on screen.
        #expect(RowRanges.shared(0..<500, 4_217..<4_250) == nil)
        #expect(RowRanges.shared(4_000..<4_500, 4_217..<4_250) == 4_217..<4_250)
        #expect(RowRanges.shared(4_000..<4_230, 4_217..<4_250) == 4_217..<4_230)
        // What to load for what is on screen: with half a page around it, inside the result.
        #expect(RowRanges.wanted(visible: 4_217..<4_250, rowCount: 10_000, margin: 250) == 3_967..<4_500)
        #expect(RowRanges.wanted(visible: 0..<30, rowCount: 40, margin: 250) == 0..<40)
        // The table still shows row 49,750 of the result before, and this one has three rows: its first rows, not a range from 49,500 to 3.
        #expect(RowRanges.wanted(visible: 49_750..<49_800, rowCount: 3, margin: 250) == 0..<3)
        #expect(RowRanges.wanted(visible: 0..<0, rowCount: 2_000, margin: 250) == 0..<500)
        #expect(RowRanges.wanted(visible: 5..<9, rowCount: 0, margin: 250) == nil)
        #expect(RowRanges.shared(0..<0, 0..<10) == nil && RowRanges.shared(10..<20, 20..<30) == nil)
    }

    @Test func aBackslashBeforeABarStaysOneCellInMarkdown() {
        // "a\|b" must not come out as an escaped backslash and a bar that ends the cell.
        let text = ResultExport.markdown(columns: [columns[1]], rows: [["a\\|b"], ["c:\\dir"], ["x\\\\|"]])
        #expect(text == "| the name |\n| --- |\n| a\\\\\\|b |\n| c:\\dir |\n| x\\\\\\\\\\| |")
    }

    @Test @MainActor func aColumnNamedByAReservedWordIsQuotedInTheCopiedINSERT() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let session = try #require(window.selectedTab?.session)
        guard case .result(let handle) = await session.run("SELECT keyword_name FROM duckdb_keywords() WHERE keyword_category = 'reserved' ORDER BY 1", onProgress: nil).status else { Issue.record("no result"); return }
        defer { handle.dispose() }
        let page = try await handle.page(offset: 0, count: 500)
        let reserved = (0..<page.rowCount).compactMap { page.text(row: $0, column: 0) ?? nil }
        #expect(reserved.count > 50 && reserved.contains("for"))
        // Also without DuckDB's tokenizer at hand, as the copy of a selection writes the names.
        let bare = reserved.filter { !SQLText.quoted($0).hasPrefix("\"") }
        #expect(bare.isEmpty, "\(bare)")
        #expect(ResultExport.sqlInsert(columns: [ResultColumn(name: "for", typeName: "INTEGER", typeClass: .number)], rows: [["1"]]) == "INSERT INTO table_name (\"for\") VALUES\n  (1);")
        await window.close()
    }

    @Test func theSelectionAsTSVCSVMarkdownAndSQL() {
        #expect(ResultExport.tsv(columns: columns, rows: rows, includeHeader: false) == "1\tplain\ttrue\n2\ta,b \"c\" d\t\n3\tit's tabbed|\tfalse\n4\t\ttrue")
        #expect(ResultExport.tsv(columns: columns, rows: [], includeHeader: true) == "id\tthe name\tok")
        #expect(ResultExport.csv(columns: columns, rows: rows, includeHeader: true)
                == "id,the name,ok\r\n1,plain,true\r\n2,\"a,b \"\"c\"\"\nd\",\r\n3,it's\ttabbed|,false\r\n4,\"\",true")
        #expect(ResultExport.markdown(columns: columns, rows: Array(rows.prefix(3)))
                == "| id | the name | ok |\n| ---: | --- | --- |\n| 1 | plain | true |\n| 2 | a,b \"c\" d | NULL |\n| 3 | it's\ttabbed\\| | false |")
        #expect(ResultExport.sqlInsert(columns: columns, rows: Array(rows[1...2]))
                == "INSERT INTO table_name (id, \"the name\", ok) VALUES\n  (2, 'a,b \"c\"\nd', NULL),\n  (3, 'it''s\ttabbed|', false);")
        #expect(ResultExport.inList(column: columns[0], values: ["3", "1", nil, "3"]) == "(3, 1)")
        #expect(ResultExport.inList(column: columns[1], values: ["o'k", "x"]) == "('o''k', 'x')")
        #expect(ExportFormat.allCases.map(\.menuTitle).first == "Copy")
    }

    @Test func aggregatesOfSelectedCellsAreExactOrLeftOut() {
        #expect(SelectionAggregate.summary(values: ["1", "2", nil, "4.5"], numeric: true) == "count 3 · sum 7.5 · avg 2.5 · min 1 · max 4.5")
        // A HUGEINT and a DECIMAL(38,10) that a Double would round.
        #expect(SelectionAggregate.summary(values: ["170141183460469231731687303715884105727", "1"], numeric: true) == "count 2")
        #expect(SelectionAggregate.summary(values: ["12345678901234567890.1234567890", "0.0000000001"], numeric: true).contains("sum 12345678901234567890.1234567891"))
        #expect(SelectionAggregate.summary(values: ["1", "nan"], numeric: true) == "count 2")
        // A sum that does not fit exactly is not given rounded, as if it were the sum.
        #expect(SelectionAggregate.summary(values: Array(repeating: "99999999999999999999999999999999999999", count: 4), numeric: true) == "count 4")
        #expect(SelectionAggregate.summary(values: ["99999999999999999999999999999999999999", "0.5"], numeric: true) == "count 2")
        #expect(SelectionAggregate.summary(values: ["99999999999999999999999999999999999998", "1"], numeric: true).contains("sum 99999999999999999999999999999999999999"))
        #expect(SelectionAggregate.summary(values: ["a", nil], numeric: false) == "count 1")
    }

    @Test func cellsOfASelectionAreReadFromTheResult() async throws {
        let engine = MockEngine(); engine.latency = 0
        let instance = try await engine.open(.memory, options: InstanceOptions())
        let session = try instance.newSession()
        guard case .result(let handle) = await session.run("SELECT * FROM orders", onProgress: nil).status else { Issue.record("no result"); return }
        let selection = GridSelection(anchor: GridCell(row: 2_498, column: 0), focus: GridCell(row: 2_501, column: 2))
        let cells = try await ResultExport.cells(of: selection, in: handle, pageSize: 3)
        #expect(cells == [["2499", "customer_2498", "US"], ["2500", "customer_2499", "FR"], ["2501", "customer_2500", "JP"], ["2502", "customer_2501", "BR"]])
        await instance.close()
    }

    @Test func aCellCostsWhatIsShownNotWhatItHolds() {
        #expect(CellText.oneLine("plain") == "plain" && CellText.oneLine("two\nlines\r\nhere") == "two⏎lines⏎here")
        #expect(CellText.oneLine(String(repeating: "x", count: 300)).count == 300)
        #expect(CellText.oneLine(String(repeating: "x", count: 301)) == String(repeating: "x", count: 300) + "…")
        // Text that the engine has cut already: marked once, whether or not it brings its own mark.
        #expect(CellText.oneLine("cut by the engine", truncated: true) == "cut by the engine…" && CellText.oneLine("cut…", truncated: true) == "cut…")
        #expect(CellText.length("héllo", upTo: 80) == 5 && CellText.length(String(repeating: "é", count: 500), upTo: 80) == 80)
        // 64 MB in one cell (QA-21): drawing and fitting it take what 300 characters take.
        let huge = String(repeating: "0123456789abcdef", count: 4 << 20)
        let began = Date()
        for _ in 0..<1_000 {
            #expect(CellText.oneLine(huge).count == 301)
            #expect(CellText.length(huge, upTo: 80) == 80)
        }
        #expect(Date().timeIntervalSince(began) < 1, "a thousand cells of 64 MB took \(Date().timeIntervalSince(began)) s")
        // One endless character (a letter with a million accents) is cut inside it, not walked.
        let accents = "e" + String(repeating: "\u{301}", count: 1_000_000)
        #expect(CellText.oneLine(accents).unicodeScalars.count <= 300 * 8 + 1)
    }

    @Test @MainActor func aCopyIsWrittenPageByPageOffTheMainThreadWithProgressALimitAndAStop() async throws {
        let engine = MockEngine(); engine.latency = 0
        let instance = try await engine.open(.memory, options: InstanceOptions())
        let session = try instance.newSession()
        guard case .result(let handle) = await session.run("SELECT * FROM orders", onProgress: nil).status else { Issue.record("no result"); return }
        // The same text as the cells written at once.
        let selection = GridSelection(anchor: GridCell(row: 10, column: 0), focus: GridCell(row: 2_600, column: 3))
        let cells = try await ResultExport.cells(of: selection, in: handle)
        for format in ExportFormat.allCases {
            let whole = ResultExport.text(format, columns: Array(handle.columns[0...3]), rows: cells, includeHeader: true)
            #expect(await ResultExport.copy(selection, of: handle, as: format, includeHeader: true, pageSize: 700) == .text(whole), "\(format)")
        }
        // Limits: on cells before anything is read, on text as soon as it is passed.
        #expect(await ResultExport.copy(selection, of: handle, as: .tsv, includeHeader: false, cellLimit: 100) == .tooManyCells(selection.cellCount))
        let tooMuch = await ResultExport.copy(selection, of: handle, as: .tsv, includeHeader: false, pageSize: 100, textLimit: 5_000)
        guard case .tooMuchText(let rows) = tooMuch else { Issue.record("\(tooMuch)"); return }
        #expect(rows < 600 && tooMuch.message?.detail.contains("COPY") == true && CopyOutcome.cancelled.message == nil)

        // Called from the main actor, the pages are written elsewhere.
        final class Threads: @unchecked Sendable { var main = 0, other = 0 }
        let threads = Threads()
        _ = await ResultExport.copy(selection, of: handle, as: .tsv, includeHeader: false, pageSize: 500) { _, _ in
            if Thread.isMainThread { threads.main += 1 } else { threads.other += 1 }
        }
        #expect(threads.main == 0 && threads.other == 6)
        // From the main actor: the work is elsewhere, progress and the end come back here.
        let model = SelectionCopy()
        final class Seen: @unchecked Sendable { var onMain = true; var states: [SelectionCopy.State] = [] }
        let seen = Seen()
        let everything = try #require(GridSelection.all(rowCount: min(handle.rowCount, 60_000), columnCount: 4))
        let outcome: CopyOutcome = await withCheckedContinuation { continuation in
            Task { @MainActor in
                model.onChange = { seen.states.append(model.state); seen.onMain = seen.onMain && Thread.isMainThread }
                model.start(everything, of: handle, as: .csv, includeHeader: true, pageSize: 500) { continuation.resume(returning: $0) }
            }
        }
        guard case .text(let text) = outcome else { Issue.record("\(outcome)"); return }
        #expect(text.split(separator: "\r\n").count == everything.rows.count + 1)
        #expect(seen.onMain && seen.states.first == .running(done: 0, total: everything.rows.count) && seen.states.last == .idle && seen.states.count > 3)
        #expect(!model.isRunning)

        // Stopped in the middle: nothing on the clipboard, the model idle again; a second
        // copy started over a running one silences the first.
        engine.latency = 0.02
        let stopped: CopyOutcome = await withCheckedContinuation { continuation in
            Task { @MainActor in
                model.onChange = { if case .running(let done, _) = model.state, done > 0 { model.cancel() } }
                model.start(everything, of: handle, as: .tsv, includeHeader: false, pageSize: 50) { continuation.resume(returning: $0) }
            }
        }
        #expect(stopped == .cancelled)
        #expect(model.progressText == "" && !model.isRunning)
        await instance.close()
    }

    @Test func filesTheAppIsAskedToOpen() {
        #expect(OpenedFile.kind(of: URL(fileURLWithPath: "/data/Sales.DuckDB")) == .database && OpenedFile.kind(of: URL(fileURLWithPath: "/x/old.db")) == .database)
        #expect(OpenedFile.kind(of: URL(fileURLWithPath: "/q/report.sql")) == .sql)
        #expect(OpenedFile.kind(of: URL(fileURLWithPath: "/d/lineitem.parquet")) == .data && OpenedFile.kind(of: URL(fileURLWithPath: "/d/noextension")) == .data)
        #expect(OpenedFile.query(for: URL(fileURLWithPath: "/My Data/it's here.csv")) == "FROM '/My Data/it''s here.csv';")
    }

    @Test func namesAreQuotedWhenSQLNeedsIt() throws {
        let syntax = try DuckDBSyntax.make()
        #expect(SQLText.quoted("orders", syntax: syntax) == "orders")
        #expect(SQLText.quoted("Order Lines", syntax: syntax) == "\"Order Lines\"")
        #expect(SQLText.quoted("select", syntax: syntax) == "\"select\"")
        #expect(SQLText.quoted("say \"hi\"") == "\"say \"\"hi\"\"\"")
        #expect(SQLText.quoted("2fast") == "\"2fast\"" && SQLText.quoted("table") == "\"table\"")
        #expect(SQLText.qualified(database: "memory", isMainDatabase: true, schema: "main", table: "t") == "t")
        #expect(SQLText.qualified(database: "memory", isMainDatabase: true, schema: "sales", table: "orders") == "sales.orders")
        #expect(SQLText.qualified(database: "other db", isMainDatabase: false, schema: "main", table: "t") == "\"other db\".main.t")
        #expect(SQLText.select(columns: ["id", "the name"], from: "t") == "SELECT\n    id,\n    \"the name\"\nFROM t;")
        #expect(SQLText.select(columns: [], from: "t") == "FROM t;")
        let table = CatalogTable(name: "t", kind: .table, columns: [CatalogColumn(name: "id", typeName: "BIGINT", typeClass: .number, isNullable: false),
                                                                     CatalogColumn(name: "the name", typeName: "VARCHAR", typeClass: .text)])
        #expect(SQLText.definition(of: table, named: "t") == "CREATE TABLE t (\n    id         BIGINT NOT NULL,\n    \"the name\" VARCHAR\n);")
    }
}

@Suite struct ProgressAndWords {
    @Test func theBarTurnsIndeterminateWhenTheFractionIsMissingOrStandsStill() {
        var tracker = RunProgressTracker(startedAt: 100)
        #expect(tracker.state(at: 100.1).bar == .indeterminate)                       // nothing known yet
        tracker.update(QueryProgress(fraction: 0, elapsed: 0.2), at: 100.2)
        #expect(tracker.state(at: 100.2).bar == .indeterminate)                       // 0% is not progress
        tracker.update(QueryProgress(fraction: 0.25, rowsProcessed: 15_000_000, totalRows: 60_000_000, elapsed: 1), at: 101)
        #expect(tracker.state(at: 101).bar == .determinate(0.25))
        #expect(tracker.state(at: 101).label == "25% · 1.00 s · 15M of 60M rows")
        tracker.update(QueryProgress(fraction: 0.25, elapsed: 2.5), at: 102.5)         // the same again: not a move
        #expect(tracker.state(at: 102.9).bar == .determinate(0.25))
        #expect(tracker.state(at: 103.0).bar == .indeterminate)                       // two seconds without a move
        #expect(tracker.state(at: 103.0).label == "3.00 s")
        tracker.update(QueryProgress(fraction: 0.2, elapsed: 3.1), at: 103.1)          // never backwards
        #expect(tracker.state(at: 103.1).bar == .indeterminate)
        tracker.update(QueryProgress(fraction: 0.4, elapsed: 3.2), at: 103.2)
        #expect(tracker.state(at: 103.2).bar == .determinate(0.4))                    // moving again
        tracker.update(QueryProgress(fraction: nil, elapsed: 3.3), at: 103.3)
        #expect(tracker.state(at: 103.3).bar == .indeterminate)
        #expect(abs(tracker.state(at: 110).elapsed - 10) < 1e-6)                                  // the clock goes on between reports
    }

    @Test func countsTimesAndOutcomesInWords() {
        #expect(Words.count(1_234_567) == "1,234,567" && Words.count(-1_000) == "-1,000" && Words.count(999) == "999")
        // A mean beyond what a whole number holds (a column of hashes) is still a number to show.
        #expect(Words.number(1e20) == "1e+20" && Words.number(-9.3e18) == "-9.3e+18" && Words.number(123456.7) == "123,457" && Words.number(2.5) == "2.5")
        #expect(Words.compact(950) == "950" && Words.compact(12_340) == "12.3K" && Words.compact(60_000_000) == "60M" && Words.compact(1_200_000) == "1.2M")
        #expect(Words.rows(1) == "1 row" && Words.columns(30) == "30 columns")
        #expect(Words.elapsed(0.0004) == "0.4 ms" && Words.elapsed(0.012) == "12 ms" && Words.elapsed(2.345) == "2.35 s" && Words.elapsed(72) == "1 min 12 s")
        #expect(Words.percent(0) == "0%" && Words.percent(0.0004) == "<0.1%" && Words.percent(0.032) == "3.2%" && Words.percent(0.5) == "50%")
        // Nearly all is not all: 100% is said of the whole only.
        #expect(Words.percent(0.996) == "99.6%" && Words.percent(0.9951) == "99.5%" && Words.percent(0.9996) == ">99.9%" && Words.percent(1) == "100%" && Words.percent(0.994) == "99%")
        #expect(Words.outcome(kind: .insert, statement: "INSERT INTO t VALUES (1)", rowsChanged: 12) == "12 rows inserted")
        #expect(Words.outcome(kind: .delete, statement: "DELETE FROM t", rowsChanged: 1) == "1 row deleted")
        #expect(Words.outcome(kind: .create, statement: "CREATE OR REPLACE TEMP TABLE t (i INT)", rowsChanged: nil) == "Table created")
        #expect(Words.outcome(kind: .create, statement: "CREATE VIEW v AS SELECT 1", rowsChanged: nil) == "View created")
        #expect(Words.outcome(kind: .drop, statement: "DROP SCHEMA IF EXISTS s", rowsChanged: nil) == "Schema dropped")
        #expect(Words.outcome(kind: .transaction, statement: "BEGIN", rowsChanged: nil) == "Transaction started")
        #expect(Words.outcome(kind: .set, statement: "USE sales", rowsChanged: nil) == "Schema changed")
        #expect(Words.refusal(.remoteSource("postgres:")) == "Not previewed: queries a server (postgres:). ⌘↩ to run")
        #expect(Words.refusal(.remotePreviewsOff("https://")) == "Remote previews are off. ⌘↩ to run" && Words.refusal(.remoteListing("s3://")).contains("lists remote files"))
        #expect(Words.refusal(.openTransaction).contains("transaction is open") && Words.refusal(.empty).isEmpty)
        #expect(Words.basis(.firstRows(1_000)) == "exact, 1,000 preview rows" && Words.basis(.allRows(1)) == "exact, 1 row")
        #expect(Words.basis(.sample(rows: 100_000, of: 80_000_000)) == "sample of 100,000 of 80,000,000 rows")
    }

    @Test func errorsAreShownWithTheirKindTheirPlaceAndTheExtensionToInstall() {
        let statement = "SELECT id,\n       nope_column\nFROM customers"
        let error = SQLError(kind: .binding, type: "Binder", subtype: "COLUMN_NOT_FOUND", message: "Referenced column \"nope_column\" not found\n", range: 18..<29)
        let shown = ErrorPresentation(error, statement: statement)
        #expect(shown.title == "Binder Error" && shown.kind == "A name or type does not fit" && shown.message == "Referenced column \"nope_column\" not found")
        #expect(shown.context?.lineNumber == 2 && shown.context?.text == "       nope_column\n       ^^^^^^^^^^^")
        #expect(shown.installExtension == nil)
        let missing = SQLError(kind: .missingExtension, type: "Extension Autoloading", message: "needs spatial", range: 500..<510, missingExtension: "spatial")
        let offer = ErrorPresentation(missing, statement: statement)
        #expect(offer.installExtension == "spatial" && offer.context == nil)           // a range outside the text is not shown
        #expect(ErrorPresentation(SQLError(kind: .other, type: "", message: "x"), statement: nil).title == "Error")
        #expect(ErrorPresentation(SQLError(kind: .io, type: "IO", message: "x", missingExtension: "httpfs"), statement: nil).installExtension == nil)
    }

    @Test func aColumnCardHasOneFormatForItsNumbers() {
        let integer = ResultColumn(name: "id", typeName: "BIGINT", typeClass: .number), day = ResultColumn(name: "d", typeName: "DATE", typeClass: .temporal)
        #expect(Words.bound("1.0", of: integer) == "1" && Words.bound("4996.0", of: integer) == "4,996" && Words.bound("199999", of: integer) == "199,999")
        #expect(Words.bound("-1234567.250", of: integer) == "-1,234,567.250" && Words.bound("0.5", of: integer) == "0.5")
        #expect(Words.bound("nan", of: integer) == "nan" && Words.bound("1e+20", of: integer) == "1e+20" && Words.bound("2024-01-01", of: day) == "2024-01-01")
        #expect(Words.compact(4_996) == "5K" && Words.compact(5_000) == "5K" && Words.compact(12_340) == "12.3K" && Words.compact(950) == "950" && Words.compact(1_000_000) == "1M")
    }

    @Test @MainActor func thePaneSaysWhatItShows() {
        var state = ResultPaneState(body: .empty)
        #expect(state.paneTitle == "")
        state.body = .message("42 rows inserted"); state.source = .run
        #expect(state.paneTitle == "Result of the run")
        state.body = .error(ErrorPresentation(SQLError(kind: .catalog, type: "Catalog", message: "x"), statement: nil))
        #expect(state.paneTitle == "Error of the run")
        state.source = .preview
        #expect(state.paneTitle == "Error of the preview")
        state.isHistorical = true
        #expect(state.paneTitle == "Kept error")
        state.body = .running; state.isHistorical = false
        #expect(state.paneTitle == "Running…")
    }

    @Test func nestedValuesAreLaidOutAndOthersLeftAlone() {
        #expect(ValueLayout.pretty("{'city': Amsterdam, 'at': 2024-01-01 10:30:00, 'tags': [a, b], 'none': []}")
                == "{\n  'city': Amsterdam,\n  'at': 2024-01-01 10:30:00,\n  'tags': [\n    a,\n    b\n  ],\n  'none': []\n}")
        #expect(ValueLayout.pretty("{\"a\":1,\"b\":{\"c\":\"x, {y}\"}}") == "{\n  \"a\": 1,\n  \"b\": {\n    \"c\": \"x, {y}\"\n  }\n}")
        #expect(ValueLayout.pretty("['it''s, here']") == "[\n  'it''s, here'\n]")
        #expect(ValueLayout.pretty("plain text") == nil && ValueLayout.pretty("[unbalanced") == nil && ValueLayout.pretty("{a]") == nil)
    }
}

@Suite @MainActor struct StatisticsCatalogExtensions {
    @Test func cardsFillInStageByStageAndANewResultCancelsTheOld() async throws {
        let (engine, model) = try await mockWindow()
        let tab = try #require(model.selectedTab)
        tab.run(spans(engine, "SELECT * FROM customers"))
        await tab.waitForRun()
        let customers = try #require(tab.visibleSlot?.base)
        let statistics = StatisticsModel()
        var phases: [StatisticsModel.Phase] = []
        statistics.onChange = { if phases.last != statistics.phase { phases.append(statistics.phase) } }
        statistics.show(customers)
        #expect(statistics.cards.count == 6 && statistics.phase == .idle)      // nothing is computed while hidden
        statistics.isActive = true
        try await waitUntil("the statistics") { statistics.phase == .complete }
        #expect(phases == [.idle, .loading(stage: 1), .loading(stage: 2), .loading(stage: 3), .complete])
        #expect(statistics.basis == "exact, 5,000 rows" && statistics.stageSeconds.count == 3)
        #expect(statistics.cards[0].summary?.nullCount == 0 && statistics.cards[0].histogram?.bins.count == StatisticsModel.binCount)
        #expect(statistics.cards[2].topValues?.entries.count == 5 && statistics.cards[2].histogram == nil)
        #expect(statistics.cards[4].summary?.nullFraction ?? 0 > 0.05)
        #expect(statistics.cards[3].rangeText?.contains(" – ") == true)

        // A new result while the old one is being computed.
        tab.run(spans(engine, "SELECT * FROM orders"))
        await tab.waitForRun()
        let orders = try #require(tab.visibleSlot?.base)
        statistics.show(customers)                                              // the same handle: nothing happens
        #expect(statistics.phase == .complete)
        statistics.show(orders)
        #expect(statistics.cards.count == 30 && statistics.cards[0].summary == nil)
        statistics.show(customers)
        try await waitUntil("the statistics of the last result") { statistics.phase == .complete }
        #expect(statistics.cards.count == 6 && statistics.cards[0].summary != nil)
        statistics.isActive = false
        statistics.show(nil)
        #expect(statistics.cards.isEmpty && statistics.phase == .idle)
        await model.close()
    }

    @Test func theCatalogTreeIsLazyFilteredAndRefreshedAfterDDL() async throws {
        let (engine, model) = try await mockWindow()
        await model.waitForCatalog()
        let roots = CatalogTree.roots(of: model.catalog)
        #expect(roots.map(\.name) == ["memory"] && roots[0].isMainDatabase)
        #expect(roots[0].children.map(\.name) == ["analytics", "main", "sales"])
        let main = roots[0].children[1]
        #expect(main.children.map(\.name) == ["active_customers", "customers", "events", "notes"] && main.detail == "4")
        let events = main.children[2]
        #expect(events.kind == .table && events.detail == "60M" && events.symbolName == "tablecells" && events.children.count == 15)
        #expect(events.sqlName(syntax: engine.syntax) == "events" && roots[0].children[2].children[0].sqlName(syntax: engine.syntax) == "sales.orders")
        #expect(events.children[10].detail == "STRUCT" && !events.children[0].isExpandable)
        #expect(CatalogTree.shortType("TIMESTAMP WITH TIME ZONE") == "TIMESTAMPTZ" && CatalogTree.shortType("DECIMAL(12,2)") == "DECIMAL(12,2)")
        #expect(CatalogTree.shortType("STRUCT(sku VARCHAR, quantity INTEGER)[]") == "STRUCT[]")

        // A table that matches keeps its columns; a column that matches brings its table with only that column.
        let filtered = CatalogTree.roots(of: model.catalog, filter: " SIGNUP ")
        #expect(filtered[0].children.map(\.name) == ["main"])
        #expect(filtered[0].children[0].children.map(\.name) == ["customers"] && filtered[0].children[0].children[0].children.map(\.name) == ["signup_date"])
        #expect(CatalogTree.roots(of: model.catalog, filter: "notes")[0].children[0].children[0].children.count == 3)
        #expect(CatalogTree.roots(of: model.catalog, filter: "zzz").isEmpty)
        let open = CatalogTree.nodes(at: [["memory"], ["memory", "main"], ["memory", "main", "events"], ["memory", "gone"]], in: CatalogTree.roots(of: model.catalog))
        #expect(open.map(\.name) == ["memory", "main", "events"])

        var changes = 0
        model.onCatalogChange = { changes += 1 }
        let tab = try #require(model.selectedTab)
        tab.run(spans(engine, "CREATE TABLE fresh (id INTEGER)"))
        await tab.waitForRun()
        await model.waitForCatalog()
        #expect(changes == 1 && model.catalog.databases[0].schemas[1].tables.map(\.name).contains("fresh"))
        model.refreshCatalog()
        await model.waitForCatalog()
        #expect(changes == 1)                                                    // the same snapshot is not news
        try await model.attach(URL(fileURLWithPath: "/tmp/other.duckdb"), readOnly: true)
        await model.waitForCatalog()
        #expect(model.catalog.databases.map(\.name) == ["memory", "other"])
        try await model.detach("other")
        await model.waitForCatalog()
        #expect(model.catalog.databases.count == 1)
        await model.close()
    }

    @Test func aCatalogOfThousandsOfTablesCostsWhatIsOpened() throws {
        let tables = (0..<5_000).map { (index: Int) -> CatalogTable in
            CatalogTable(name: "table_\(index)", kind: .table, columns: (0..<20).map { CatalogColumn(name: "c\($0)", typeName: "INTEGER", typeClass: .number) }, estimatedRowCount: index)
        }
        let snapshot = CatalogSnapshot(databases: [CatalogDatabase(name: "big", path: nil, isReadOnly: false, isMain: true, schemas: [CatalogSchema(name: "main", tables: tables)])])
        let began = Date()
        let roots = CatalogTree.roots(of: snapshot)
        let schema = try #require(roots.first)                                    // its only schema is folded into the database's row
        #expect(schema.foldedSchema == "main" && schema.children.count == 5_000)
        #expect(schema.children[4_999].children.count == 20)
        #expect(CatalogTree.roots(of: snapshot, filter: "table_4999").first?.children.map(\.name) == ["table_4999"])
        // 100,000 columns were never made into nodes: far below a second even on a busy machine.
        #expect(Date().timeIntervalSince(began) < 5)
    }

    @Test func extensionsAreListedInstalledLoadedUpdatedAndFiltered() async throws {
        let engine = MockEngine(); engine.latency = 0
        let instance = try await engine.open(.memory, options: InstanceOptions())
        let model = ExtensionsModel()
        model.attach(instance.extensions)
        await model.wait()
        #expect(model.phase == .ready && model.rows.count == 14)
        let excel = try #require(model.rows.first { $0.info.name == "excel" })
        #expect(excel.canInstall && !excel.canLoad && excel.stateText == "Not installed" && excel.sourceText == "core")
        #expect(model.rows.first { $0.info.name == "httpfs" }?.sourceText == "built-in")
        #expect(model.rows.first { $0.info.name == "h3" }?.sourceText == "community")
        #expect(model.rows.first { $0.info.name == "json" }?.stateText == "Built-in")
        model.filter = "SQLite3"                                                      // an alias
        #expect(model.visibleRows.map(\.info.name) == ["sqlite_scanner"])
        model.filter = ""

        model.install("excel")
        #expect(model.isBusy && model.rows.first { $0.info.name == "excel" }?.stateText == "Installing…")
        model.load("fts")                                                        // refused while busy
        await model.wait()
        #expect(!model.isBusy && model.rows.first { $0.info.name == "excel" }?.info.state == .loaded)
        #expect(model.rows.first { $0.info.name == "fts" }?.info.state == .installed)

        model.update("fts")
        await model.wait()
        #expect(model.rows.first { $0.info.name == "fts" }?.note == "Updated to 951051f")
        model.updateAll()
        await model.wait()
        #expect(model.summary == "1 updated, 3 up to date")
        #expect(model.rows.first { $0.info.name == "h3" }?.note == "Up to date")

        model.install("delta")
        try await Task.sleep(nanoseconds: 300_000_000)                           // the download (1.5 s in the mock) is under way
        model.cancel()
        await model.wait()
        #expect(model.rows.first { $0.info.name == "delta" }?.info.state == .available)
        #expect(model.rows.first { $0.info.name == "delta" }?.note == "Cancelled")
        model.attach(nil)
        #expect(model.rows.isEmpty && model.phase == .idle)
        await instance.close()
    }

    /// The window's database was closed and opened again (the Terminal and back, Save Database As): the list is
    /// of the instance that is gone, and says so of itself, so that the window lists the new one's.
    @Test func theExtensionsOfAnInstanceThatIsGoneAreNotTakenForTheWindows() async throws {
        let engine = MockEngine(); engine.latency = 0
        let instance = try await engine.open(.memory, options: InstanceOptions())
        let model = ExtensionsModel()
        model.attach(instance.extensions)
        await model.wait()
        #expect(model.shows(instance.extensions) && !model.shows(nil))
        await instance.close()
        let again = try await engine.open(.memory, options: InstanceOptions())
        #expect(!model.shows(again.extensions))
        model.attach(again.extensions)
        await model.wait()
        #expect(model.shows(again.extensions) && !model.shows(instance.extensions) && model.phase == .ready)
        await again.close()
    }

    @Test func anAutomaticInstallIsNoticedOnceAndManualOnesAreNot() async throws {
        let engine = MockEngine(); engine.latency = 0
        let instance = try await engine.open(.memory, options: InstanceOptions())
        let watcher = PollingExtensionWatcher()
        watcher.settleDelay = 0
        var changes: [ExtensionNotice] = []
        watcher.onChange = { changes.append($0) }
        watcher.attach(instance.extensions)
        await watcher.settle()
        watcher.statementFinished(explicit: true)
        await watcher.settle()
        #expect(changes.isEmpty)
        // What DuckDB would do by itself when a statement needs excel (the mock has no such
        // statement: the install is made behind the watcher's back).
        try await instance.extensions.install("excel")
        try await instance.extensions.load("excel")
        watcher.statementFinished(explicit: true)
        watcher.statementFinished(explicit: true)                               // one look for both
        await watcher.settle()
        #expect(changes == [ExtensionNotice(installed: ["excel"], loaded: ["excel"], sources: ["excel": "core"])])
        #expect(changes.first?.message == "Installed and loaded extension excel (core)")
        watcher.statementFinished(explicit: true)
        await watcher.settle()
        #expect(changes.count == 1)
        // Installed on purpose in the Extensions window: not news.
        try await instance.extensions.load("fts")
        watcher.rebase()
        await watcher.settle()
        watcher.statementFinished(explicit: true)
        await watcher.settle()
        #expect(changes.count == 1)
        let both = ExtensionNotice(installed: ["a"], loaded: ["a", "b"]).merged(with: ExtensionNotice(installed: ["c"]))
        #expect(both.message == "Installed and loaded extension a; installed extension c; loaded extension b")
        await instance.close()
    }

    @Test func theEnginesEventBecomesANoticeOnlyWhenAStatementCausedIt() async throws {
        let (engine, model) = try await mockWindow()
        let watcher = EngineExtensionWatcher()
        var notices: [ExtensionNotice] = []
        watcher.onChange = { notices.append($0) }
        watcher.attach(model.instance)
        let tab = try #require(model.selectedTab)
        tab.run(spans(engine, "SELECT inet_fn('127.0.0.1')"))       // the mock "installs and loads" inet for it
        await tab.waitForRun()
        try await waitUntil("the notice") { !notices.isEmpty }
        #expect(notices.first?.installed == ["inet"] && notices.first?.loaded == ["inet"])
        #expect(notices.first?.message.hasPrefix("Installed and loaded extension inet") == true)
        // Installed on purpose (no statement): no notice.
        try await model.instance?.extensions.install("tpch")
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(notices.count == 1)
        #expect(EngineExtensionWatcher.notice(for: ExtensionChange(installed: [], loaded: [], statement: "SELECT 1")) == nil)
        watcher.attach(nil)
        await model.close()
    }

    /// Update All marks every row it looks at, and takes the marks away with the new list. Where that list could
    /// not be read (the look was interrupted, the database was closing) the rows stayed at "Checking for an update…".
    @Test func rowsAreNotLeftCheckingWhenTheListAfterUpdateAllCannotBeRead() async throws {
        final class Failing: Extensions, @unchecked Sendable {
            let inner: Extensions
            private let lock = NSLock()
            private var failure: Error?
            init(_ inner: Extensions) { self.inner = inner }
            func fail(with error: Error?) { lock.withLock { failure = error } }
            func list() async throws -> [ExtensionInfo] {
                if let failure = lock.withLock({ failure }) { throw failure }
                return try await inner.list()
            }
            func install(_ name: String) async throws { try await inner.install(name) }
            func load(_ name: String) async throws { try await inner.load(name) }
            func update(_ name: String) async throws -> ExtensionUpdate { try await inner.update(name) }
            func updateAll() async throws -> [ExtensionUpdate] { try await inner.updateAll() }
            func cancel() { inner.cancel() }
        }
        let engine = MockEngine(); engine.latency = 0
        let instance = try await engine.open(.memory, options: InstanceOptions())
        for failure in [CancellationError() as Error, EngineError.failed("The database is closed.")] {
            let extensions = Failing(instance.extensions)
            let model = ExtensionsModel()
            model.attach(extensions)
            await model.wait()
            #expect(model.rows.contains { $0.canUpdate })
            extensions.fail(with: failure)
            model.updateAll()
            #expect(model.rows.contains { $0.activity == .updating })
            await model.wait()
            #expect(!model.isBusy)
            #expect(model.rows.filter { $0.activity != .none }.map(\.info.name) == [], "\(failure)")
            #expect(model.rows.contains { $0.canUpdate })
        }
    }

    @Test func previewsCauseAtMostOneLookInAWhile() async throws {
        final class Counting: Extensions, @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            var lists: Int { lock.withLock { count } }
            func list() async throws -> [ExtensionInfo] { lock.withLock { count += 1 }; return [] }
            func install(_ name: String) async throws {}
            func load(_ name: String) async throws {}
            func update(_ name: String) async throws -> ExtensionUpdate { ExtensionUpdate(name: name, updated: false, previousVersion: nil, currentVersion: nil, result: "") }
            func updateAll() async throws -> [ExtensionUpdate] { [] }
            func cancel() {}
        }
        final class Time: @unchecked Sendable { var now: TimeInterval = 1_000 }
        let time = Time(), extensions = Counting()
        let watcher = PollingExtensionWatcher(clock: { time.now })
        watcher.settleDelay = 0
        watcher.attach(extensions)
        await watcher.settle()
        #expect(extensions.lists == 1)
        time.now += 10
        for _ in 0..<50 { watcher.statementFinished(explicit: false) }          // typing
        await watcher.settle()
        #expect(extensions.lists == 2)
        time.now += 10
        watcher.statementFinished(explicit: false)
        await watcher.settle()
        #expect(extensions.lists == 3)
    }

    @Test func modesHandTheFileOverAndAskOnlyWhenSomethingWouldEnd() {
        #expect(ModeSwitch.question(from: .editor, to: .terminal, runningQueries: 0, terminalIsRunning: false, confirmClose: true) == .none)
        #expect(ModeSwitch.question(from: .editor, to: .terminal, runningQueries: 2, terminalIsRunning: false, confirmClose: false) == .queriesRunning(2))
        #expect(ModeSwitch.question(from: .terminal, to: .editor, runningQueries: 0, terminalIsRunning: true, confirmClose: true) == .terminalRunning)
        #expect(ModeSwitch.question(from: .terminal, to: .editor, runningQueries: 0, terminalIsRunning: true, confirmClose: false) == .none)
        #expect(ModeSwitch.question(from: .editor, to: .editor, runningQueries: 5, terminalIsRunning: true, confirmClose: true) == .none)
        #expect(ModeSwitch.Question.queriesRunning(1).title == "A query is still running")
        #expect(ModeSwitch.clientArguments(for: .memory, readOnly: false).isEmpty)
        #expect(ModeSwitch.clientArguments(for: .file(URL(fileURLWithPath: "/data/my db.duckdb")), readOnly: true) == ["-readonly", "/data/my db.duckdb"])
        #expect(ModeSwitch.banner(for: .memory) == ModeSwitch.memoryBanner && ModeSwitch.banner(for: .file(URL(fileURLWithPath: "/x"))) == nil)
        // The views of dropped files are the editor's too: the line says so, in a window on a file as well.
        #expect(ModeSwitch.banner(for: .memory, fileViews: ["files.penguins"])
                == "This terminal is a separate in-memory session: it does not see the editor's tables, nor the views of dropped files (files.penguins).")
        #expect(ModeSwitch.banner(for: .memory, attached: ["side"], fileViews: ["files.a", "files.b", "files.c", "files.d", "files.e"])
                == "This terminal is a separate in-memory session: it does not see the editor's tables, nor the views of dropped files (files.a, files.b, files.c and 2 more)."
                + " The attached database side stays open in the editor and is not attached here.")
        #expect(ModeSwitch.banner(for: .file(URL(fileURLWithPath: "/x")), fileViews: ["files.penguins"])
                == "This terminal has the database file: it does not see the views of dropped files (files.penguins).")

        var machine = ModeMachine(.editor)
        let again = machine.begin(.editor)
        let started = machine.begin(.terminal)
        #expect(!again && started && machine.isSwitching && machine.mode == .editor)
        let meanwhile = machine.begin(.editor)                                   // not in the middle of a switch
        #expect(!meanwhile)
        machine.finish(success: true)
        #expect(machine.state == .settled(.terminal))
        let back = machine.begin(.editor)
        #expect(back)
        machine.finish(success: false)                                           // the database could not be opened again
        #expect(machine.mode == .terminal && !machine.isSwitching)
    }

    @Test func theEditorHasAToolbarAndTheTerminalIsAPlainTerminalWindow() {
        let editor = ToolbarItems.identifiers(for: .editor)
        #expect(editor.last == ToolbarItems.mode && Array(editor.prefix(2)) == [ToolbarItems.sidebar, ToolbarItems.sidebarSeparator])
        #expect(editor.contains(ToolbarItems.run) && editor.contains(ToolbarItems.livePreview) && editor.contains(ToolbarItems.columnExplorer))
        #expect(ToolbarItems.identifiers(for: .terminal).isEmpty)
        // While the window asks, what belongs to the SQL editor is not in the toolbar (not greyed: gone); the rest is where it was,
        // the switch last, after the flexible space, so that it does not move when the surface changes.
        let asking = ToolbarItems.identifiers(for: .editor, asking: true)
        #expect(asking == [ToolbarItems.sidebar, ToolbarItems.sidebarSeparator, ToolbarItems.flexibleSpace, ToolbarItems.mode])
        #expect(asking == editor.filter { !ToolbarItems.ofTheEditor.contains($0) && $0 != ToolbarItems.space } && ToolbarItems.ofTheEditor.allSatisfy(editor.contains))
        #expect(ToolbarItems.identifiers(for: .editor, asking: false) == editor && ToolbarItems.identifiers(for: .terminal, asking: true).isEmpty)

        let inEditor = WindowChrome.chrome(for: .editor), inTerminal = WindowChrome.chrome(for: .terminal)
        #expect(inEditor.hasToolbar && !inEditor.hasTitleBarSwitch && inEditor.allowsSidebar && inEditor.contentUnderTitleBar && inEditor.title == .database)
        // The terminal: a title bar of the standard height (no toolbar, nothing under it), no
        // sidebar, the terminal's own title, and the switch inside the title bar.
        #expect(!inTerminal.hasToolbar && inTerminal.hasTitleBarSwitch && !inTerminal.allowsSidebar && !inTerminal.contentUnderTitleBar && inTerminal.title == .terminal)
        // The switch is in exactly one place in each mode, and has a symbol per mode.
        for mode in WindowMode.allCases {
            let chrome = WindowChrome.chrome(for: mode)
            #expect(chrome.hasTitleBarSwitch != ToolbarItems.identifiers(for: mode).contains(ToolbarItems.mode))
            #expect(!WindowChrome.switchSymbol(for: mode).isEmpty)
        }
        #expect(WindowChrome.switchSymbol(for: .editor) != WindowChrome.switchSymbol(for: .terminal))
    }

    @Test func theTreeFollowsTheDatabaseAndSchemaInUse() async throws {
        let (engine, model) = try await mockWindow()
        try await model.attach(URL(fileURLWithPath: "/tmp/zeta.duckdb"))
        try await model.attach(URL(fileURLWithPath: "/tmp/alpha.duckdb"))
        await model.waitForCatalog()
        // The tab is told what its session would answer (the session's own word is what it starts with).
        let tab = try #require(model.selectedTab)
        await tab.waitForCurrent()
        #expect(tab.current == CurrentNamespace(database: "memory", schema: "main"))
        final class Answer: @unchecked Sendable { var value: CurrentNamespace? = CurrentNamespace(database: "memory", schema: "main") }
        let answer = Answer()
        tab.resolveCurrent = { _ in answer.value }
        var changes = 0
        model.onTabChange = { _, change in if change == .namespace { changes += 1 } }
        tab.refreshCurrent()
        await tab.waitForCurrent()
        #expect(tab.current == CurrentNamespace(database: "memory", schema: "main") && changes == 0 && model.usingNote == nil)

        answer.value = CurrentNamespace(database: "zeta", schema: "main")
        tab.run(spans(engine, "USE zeta"))                                         // read again after every run
        await tab.waitForRun()
        await tab.waitForCurrent()
        #expect(tab.current?.database == "zeta" && changes == 1 && model.usingNote == "using zeta.main")
        tab.refreshCurrent()
        await tab.waitForCurrent()
        #expect(changes == 1)                                                       // the same answer is not news

        let roots = CatalogTree.roots(of: model.catalog, current: tab.current)
        #expect(roots.map(\.name) == ["zeta", "alpha", "memory"])                  // the one in use first, the others by name
        #expect(roots.map(\.isCurrent) == [true, false, false] && CatalogTree.schemaRows(of: roots[0]).first?.isCurrent == true)
        #expect(CatalogTree.roots(of: model.catalog).map(\.name) == ["memory", "zeta", "alpha"])     // without one: as the snapshot has them
        // Names are written relative to what the session resolves them against.
        let orders = try #require(roots[2].children.first { $0.name == "sales" }?.children.first)
        #expect(orders.sqlName(syntax: engine.syntax, current: tab.current) == "memory.sales.orders")
        #expect(orders.sqlName(syntax: engine.syntax, current: CurrentNamespace(database: "memory", schema: "main")) == "sales.orders")
        #expect(orders.sqlName(syntax: engine.syntax, current: CurrentNamespace(database: "memory", schema: "sales")) == "orders")
        #expect(orders.sqlName(syntax: engine.syntax) == "sales.orders")

        // Each tab has its own session, and so its own database in use.
        let other = model.newTab()
        other.resolveCurrent = { _ in CurrentNamespace(database: "alpha", schema: "main") }
        other.refreshCurrent()
        await other.waitForCurrent()
        #expect(model.usingNote == "using alpha.main")
        model.select(0)
        #expect(model.usingNote == "using zeta.main")
        await model.close()
    }

    @Test func aSchemaThatIsTheOnlyOneHasNoRowOfItsOwn() throws {
        let syntax = MockEngine().syntax
        func table(_ name: String) -> CatalogTable {
            CatalogTable(name: name, kind: .table, columns: [CatalogColumn(name: "id", typeName: "INTEGER", typeClass: .number), CatalogColumn(name: "main_office", typeName: "VARCHAR", typeClass: .text)])
        }
        func snapshot(_ schemas: [String]) -> CatalogSnapshot {
            CatalogSnapshot(databases: [
                CatalogDatabase(name: "shop", path: "/data/shop.duckdb", isReadOnly: false, isMain: true,
                                schemas: schemas.map { CatalogSchema(name: $0, tables: $0 == "main" ? [table("orders"), table("riders")] : [table("raw_" + $0)]) }),
                CatalogDatabase(name: "lake", path: nil, isReadOnly: true, isMain: false, schemas: [CatalogSchema(name: "bronze", tables: [table("events")]), CatalogSchema(name: "gold", tables: [])]),
            ])
        }
        func tablePaths(_ roots: [CatalogNode]) -> [[String]] {
            roots.flatMap { root in CatalogTree.schemaRows(of: root).flatMap { $0.children.filter(\.isTableOrView).map(\.path) } }
        }
        let inMain = CurrentNamespace(database: "shop", schema: "main")

        // One schema: the database's row stands for it, and the tables are directly under it.
        let folded = CatalogTree.roots(of: snapshot(["main"]), current: inMain)
        let shop = folded[0]
        #expect(shop.foldedSchema == "main" && shop.children.map(\.name) == ["orders", "riders"] && shop.children.allSatisfy { $0.kind == .table })
        #expect(shop.schemaPath == ["shop", "main"] && shop.isCurrent && shop.expansionPaths == [["shop"], ["shop", "main"]])
        // Nothing of the model is folded: paths keep the schema, names are written as before.
        let orders = shop.children[0]
        #expect(orders.path == ["shop", "main", "orders"] && orders.database === shop && orders.isMainDatabase)
        #expect(orders.sqlName(syntax: syntax, current: inMain) == "orders" && orders.sqlName(syntax: syntax) == "orders")
        #expect(orders.sqlName(syntax: syntax, current: CurrentNamespace(database: "shop", schema: "other")) == "main.orders")
        #expect(orders.sqlName(syntax: syntax, current: CurrentNamespace(database: "lake", schema: "bronze")) == "shop.main.orders")
        #expect(orders.children.map(\.path) == [["shop", "main", "orders", "id"], ["shop", "main", "orders", "main_office"]])
        // Two schemas (one of them empty): the level is there.
        let lake = folded[1]
        #expect(lake.foldedSchema == nil && lake.schemaPath == nil && lake.children.map(\.name) == ["bronze", "gold"] && lake.children.allSatisfy { $0.kind == .schema })
        #expect(lake.children[0].children[0].sqlName(syntax: syntax, current: inMain) == "lake.bronze.events")

        // A second schema appears: the level appears, and what was open is open in the right schema.
        var open = Set(shop.expansionPaths + [orders.path])
        let unfolded = CatalogTree.roots(of: snapshot(["main", "staging"]), current: inMain)
        #expect(unfolded[0].foldedSchema == nil && unfolded[0].children.map(\.name) == ["main", "staging"] && unfolded[0].children[0].isCurrent)
        #expect(CatalogTree.nodes(at: open, in: unfolded).map(\.path) == [["shop"], ["shop", "main"], ["shop", "main", "orders"]])
        #expect(tablePaths(unfolded).filter { $0[1] == "main" } == tablePaths(folded).filter { $0[0] == "shop" })
        // The current schema is not the only one, and not the first.
        let inStaging = CatalogTree.roots(of: snapshot(["main", "staging"]), current: CurrentNamespace(database: "shop", schema: "staging"))
        #expect(inStaging[0].children.map(\.isCurrent) == [false, true])
        // It is dropped again: folded, with the same rows open.
        open = Set(CatalogTree.nodes(at: open, in: unfolded).flatMap(\.expansionPaths))
        let again = CatalogTree.roots(of: snapshot(["main"]), current: inMain)
        #expect(again[0].foldedSchema == "main" && CatalogTree.nodes(at: open, in: again).map(\.path) == [["shop"], ["shop", "main", "orders"]])

        // The filter looks at tables and columns, folded or not: the name of a schema matches
        // nothing by itself, a column that matches brings its table, and the fold stays as the
        // catalog has it whatever the filter leaves.
        for schemas in [["main"], ["main", "staging"]] {
            let byColumn = CatalogTree.roots(of: snapshot(schemas), filter: "main")
            #expect(tablePaths(byColumn).count == schemas.count + 2 && byColumn[0].foldedSchema == (schemas.count == 1 ? "main" : nil))
            let byTable = CatalogTree.roots(of: snapshot(schemas), filter: "rider")
            #expect(byTable.map(\.name) == ["shop"] && tablePaths(byTable) == [["shop", "main", "riders"]])
            #expect(CatalogTree.roots(of: snapshot(schemas), filter: "bronze").isEmpty)
        }
        #expect(CatalogTree.roots(of: snapshot(["main", "staging"]), filter: "raw_")[0].children.map(\.name) == ["staging"])
    }

    @Test func manyRequestsForTheCatalogMakeFewReads() async throws {
        let (engine, model) = try await mockWindow()
        await model.waitForCatalog()
        engine.latency = 0.05
        let before = model.catalogReads
        var changes = 0
        model.onCatalogChange = { changes += 1 }
        for _ in 0..<40 { model.refreshCatalog() }
        await model.waitForCatalog()
        #expect(model.catalogReads - before == 2 && changes == 0)                   // one read, and one more for all that came meanwhile
        // The quiet look: at most one in a while.
        model.refreshCatalogQuietly(now: 100)
        model.refreshCatalogQuietly(now: 101)
        await model.waitForCatalog()
        #expect(model.catalogReads - before == 3)
        // A statement that fails changes nothing; DDL on one tab is seen by the window, whichever tab is in front.
        let second = model.newTab()
        second.run(spans(engine, "CREATE TABLE nope (id INTEGER)"))
        await second.waitForRun()
        await model.waitForCatalog()
        #expect(changes == 0)
        second.run(spans(engine, "CREATE TABLE seen_by_all (id INTEGER)"))
        await second.waitForRun()
        await model.waitForCatalog()
        #expect(changes == 1 && model.catalog.databases[0].schemas[1].tables.contains { $0.name == "seen_by_all" })
        await model.close()
    }

    /// Live Preview and the Column Explorer: switched in Settings, the open windows follow; any other change leaves a window's own switch alone.
    @Test func aWindowFollowsASettingThatIsChangedAndKeepsItsOwnSwitchOtherwise() {
        var live = FollowedSetting(true)
        #expect(live.changed(to: true) == nil)          // another setting changed
        #expect(live.changed(to: false) == false)       // switched off in Settings
        #expect(live.changed(to: false) == nil)         // the window's switch has it on again; Settings says nothing new
        #expect(live.changed(to: true) == true)
    }

    /// The Settings window and the database windows each have their object over the one store.
    @Test func aChangeMadeThroughAnotherObjectOverTheSameStoreIsHeard() {
        let store: UserDefaults = MemoryDefaults()
        let ofTheWindows = WorkbenchSettings(store: store), ofSettings = WorkbenchSettings(store: store), elsewhere = WorkbenchSettings(store: MemoryDefaults())
        var heard = 0, others = 0
        let observer = NotificationCenter.default.addObserver(forName: WorkbenchSettings.didChange, object: nil, queue: nil) { notification in
            if ofTheWindows.isChanged(by: notification) { heard += 1 } else { others += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        ofSettings.previewRowLimit = 50
        #expect(heard == 1 && ofTheWindows.previewRowLimit == 50)
        ofTheWindows.livePreview = false
        #expect(heard == 2)
        elsewhere.previewRowLimit = 7
        #expect(heard == 2 && others >= 1)
    }

    @Test func settingsHaveTheirDefaultsAndRecentFilesAreKeptInOrder() {
        let store: UserDefaults = MemoryDefaults()
        let settings = WorkbenchSettings(store: store)
        #expect(settings.defaultMode == .editor && settings.livePreview && settings.showColumnExplorer && settings.autoinstallExtensions)
        #expect(settings.previewPolicy == PreviewPolicy(rowLimit: 1_000, timeBudget: 0.4) && settings.remotePreviews == .on)
        #expect(settings.resultCacheLimit == 1 << 30 && settings.keepResultsBetweenLaunches)
        var notified = 0
        let observer = NotificationCenter.default.addObserver(forName: WorkbenchSettings.didChange, object: settings, queue: nil) { _ in notified += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }
        settings.defaultMode = .terminal
        settings.livePreview = false
        settings.previewRowLimit = 5
        settings.previewTimeBudget = 99
        settings.resultCacheMegabytes = 0
        settings.autoinstallExtensions = false
        settings.keepResultsBetweenLaunches = false
        settings.remotePreviews = .ask
        #expect(settings.defaultMode == .terminal && !settings.livePreview && settings.previewRowLimit == 10 && settings.previewTimeBudget == 10)
        #expect(settings.resultCacheLimit == nil && !settings.autoinstallExtensions && !settings.keepResultsBetweenLaunches && notified == 8)
        #expect(settings.previewPolicy.remotePreviews == .ask)

        // The editor's settings: what the editor itself starts with, until chosen otherwise.
        #expect(settings.autoFormat == .asYouType && settings.formatOnPaste && settings.keywordCase == .upper && settings.formatOptions == .standard)
        #expect(settings.showHoverDocumentation && settings.showSignatureHelp && settings.autoClosePairs)
        settings.autoFormat = .onRun
        settings.formatOnPaste = false
        settings.keywordCase = .lower
        settings.showHoverDocumentation = false
        settings.showSignatureHelp = false
        settings.autoClosePairs = false
        #expect(settings.autoFormat == .onRun && !settings.formatOnPaste && settings.formatOptions.keywordCase == .lower && settings.formatOptions.indent == SQLFormatOptions.standard.indent)
        #expect(!settings.showHoverDocumentation && !settings.showSignatureHelp && !settings.autoClosePairs && notified == 14)
        #expect(WorkbenchSettings(store: store).autoFormat == .onRun && WorkbenchSettings(store: store).keywordCase == .lower)
        settings.autoFormat = .asYouType
        settings.keywordCase = .upper
        #expect(store.object(forKey: WorkbenchSettings.Key.autoFormat) == nil && store.object(forKey: WorkbenchSettings.Key.keywordCase) == nil)

        settings.noteOpened(URL(fileURLWithPath: "/data/a.duckdb"))
        settings.noteOpened(URL(fileURLWithPath: "/data/b.duckdb"))
        settings.noteOpened(URL(fileURLWithPath: "/data/./a.duckdb"))
        #expect(settings.recentDatabases == ["/data/a.duckdb", "/data/b.duckdb"])
        #expect(RecentList.adding("/x", to: (0..<20).map { "/f\($0)" }).count == RecentList.limit)
        let titles = RecentList.menuTitles(for: ["/Users/me/a/sales.duckdb", "/Users/me/b/sales.duckdb", "/tmp/other.db"], homeDirectory: "/Users/me")
        #expect(titles.map(\.title) == ["sales.duckdb — ~/a", "sales.duckdb — ~/b", "other.db"])
        // A folder whose path only begins like the home folder's is not in it.
        let beside = RecentList.menuTitles(for: ["/Users/someoneelse/sales.duckdb", "/Users/someone/sales.duckdb"], homeDirectory: "/Users/someone")
        #expect(beside.map(\.title) == ["sales.duckdb — /Users/someoneelse", "sales.duckdb — ~"])
    }
}

/// The same models on the engine that is linked in. Every database is opened with its
/// extension directory, home and result store inside a temporary directory.
@Suite @MainActor struct OnTheRealEngine {
    final class Sandbox {
        let directory = temporaryDirectory()
        let engine: LocalEngine
        init() throws {
            engine = try LocalEngine(configuration: .init(resultStoreDirectory: directory.appendingPathComponent("results"), threads: TestTiming.threads))
        }
        deinit { try? FileManager.default.removeItem(at: directory) }
        var options: InstanceOptions {
            InstanceOptions(autoinstallExtensions: false, extensionDirectory: directory.appendingPathComponent("extensions"),
                            settings: ["home_directory": directory.path, "secret_directory": directory.appendingPathComponent("secrets").path,
                                       "temp_directory": directory.appendingPathComponent("tmp").path])
        }
    }

    /// QA-25: Editor, Terminal, Editor on a database in memory lost every table. There is no
    /// file to hand to the terminal's client, so nothing is closed.
    @Test func anInMemoryDatabaseSurvivesAVisitToTheTerminal() async throws {
        let sandbox = try Sandbox()
        let model = DatabaseWindowModel(engine: sandbox.engine, location: .memory, options: sandbox.options)
        try await model.open()
        await model.waitForRestore()
        let tab = try #require(model.selectedTab)
        let side = sandbox.directory.appendingPathComponent("side.duckdb")
        tab.text = "CREATE TABLE ducks AS SELECT i AS id, 'duck ' || i AS name FROM range(1000) t(i); ATTACH '\(side.path)' AS side; CREATE TABLE side.eggs AS SELECT 1 AS egg; SET VARIABLE answer = 42; SELECT * FROM ducks ORDER BY id;"
        tab.run(spans(sandbox.engine, tab.text))
        await tab.waitForRun()
        guard case .grid(let slot) = tab.paneState().body else { Issue.record("no rows"); return }
        let instance = try #require(model.instance), session = try #require(tab.session)
        #expect(!model.handsOverToTerminal)

        await model.suspend()                       // the window shows its terminal
        #expect(model.phase == .open && model.instance === instance && tab.session === session)
        #expect(try await slot.current.page(offset: 999, count: 1).text(row: 0, column: 1) == "duck 999")
        try await model.resume()                    // and the editor again
        #expect(model.phase == .open && model.instance === instance && tab.session === session)
        #expect(tab.history.entries.last?.isExpired == false)
        // The table, the attached file with its table, and the session's variable are as they were.
        tab.text = "SELECT count(*) + getvariable('answer') + (SELECT egg FROM side.eggs) FROM ducks"
        tab.run(spans(sandbox.engine, tab.text))
        await tab.waitForRun()
        guard case .grid(let after) = tab.paneState().body else { Issue.record("the tables are gone: \(tab.paneState().body)"); return }
        #expect(try await after.current.page(offset: 0, count: 1).text(row: 0, column: 0) == "1043")
        #expect(sandbox.engine.openInstance(at: side) === instance)

        // Nothing to ask before the switch (what runs goes on), and the terminal says what it does not have.
        #expect(ModeSwitch.question(from: .editor, to: .terminal, runningQueries: 2, terminalIsRunning: false, confirmClose: true, handsOver: false) == .none)
        #expect(ModeSwitch.banner(for: .memory, attached: ["side"]) == ModeSwitch.memoryBanner + " The attached database side stays open in the editor and is not attached here.")
        #expect(ModeSwitch.banner(for: .memory, attached: ["a", "b"])?.hasSuffix("The attached databases a, b stay open in the editor and are not attached here.") == true)
        #expect(ModeSwitch.banner(for: .file(side), attached: ["a"]) == nil)

        // The window closes: the instance is closed, its rows and the attached file are let go of.
        await model.close()
        #expect(model.instance == nil)
        await #expect(throws: EngineError.self) { _ = try await after.current.page(offset: 0, count: 1) }
        try await waitUntil("the attached file to be free") { sandbox.engine.openInstance(at: side) == nil }
    }

    @Test func aWindowRunsPagesAndRefreshesItsCatalog() async throws {
        let sandbox = try Sandbox()
        let model = DatabaseWindowModel(engine: sandbox.engine, location: .file(sandbox.directory.appendingPathComponent("w.duckdb")), options: sandbox.options)
        try await model.open()
        #expect(model.databaseName == "w")
        let tab = try #require(model.selectedTab)
        tab.text = "CREATE TABLE t AS SELECT i AS id, 'row ' || i AS label, i % 3 = 0 AS third FROM range(2000) r(i); INSERT INTO t VALUES (-1, NULL, false); SELECT * FROM t ORDER BY id; SELECT * FROM missing"
        tab.run(spans(sandbox.engine, tab.text))
        await tab.waitForRun()
        await model.waitForCatalog()
        #expect(tab.runs.count == 4)
        #expect(model.catalog.databases.first?.schemas.first { $0.name == "main" }?.tables.map(\.name) == ["t"])
        tab.selectRun(1)
        if case .message(let text) = tab.paneState().body { #expect(text == "1 row inserted") } else { Issue.record("no message") }
        tab.selectRun(2)
        guard case .grid(let slot) = tab.paneState().body else { Issue.record("no grid"); return }
        #expect(tab.paneState().status.hasPrefix("Run · 2,001 rows · 3 columns"))
        let cache = ResultPageCache(handle: slot.current)
        cache.want(rows: 0..<10)
        try await waitUntil("the first page") { cache.isLoaded(row: 0) }
        #expect(cache.text(row: 0, column: 0) == .some("-1") && cache.text(row: 0, column: 1) == .some(nil) && cache.text(row: 1, column: 1) == .some("row 0"))
        let cells = try await ResultExport.cells(of: GridSelection(anchor: GridCell(row: 0, column: 0), focus: GridCell(row: 1, column: 2)), in: slot.current)
        #expect(ResultExport.csv(columns: slot.current.columns, rows: cells, includeHeader: true) == "id,label,third\r\n-1,,false\r\n0,row 0,true")
        tab.selectRun(3)
        guard case .error(let error) = tab.paneState().body else { Issue.record("no error"); return }
        #expect(error.title == "Catalog Error" && error.context == nil)

        // What the real engine does not have yet is said, not thrown at the person.
        await slot.toggleSort(column: 0)
        if slot.sort.key == nil { #expect(slot.sortNotice == "Sorting is not available yet.") }
        let statistics = StatisticsModel()
        statistics.show(slot.base)
        statistics.isActive = true
        try await waitUntil("the statistics to end") { if case .loading = statistics.phase { return false } else { return true } }
        if statistics.phase != .complete { #expect(statistics.phase == .unavailable("Column statistics are not available yet.")) }
        let extensions = ExtensionsModel()
        extensions.attach(model.instance?.extensions)
        await extensions.wait()
        if extensions.phase != .ready { #expect(extensions.phase == .unavailable("The extension manager is not available yet.")) }
        await model.close()
        // The instance is closed: its result store is gone from the directory.
        let left = (try? FileManager.default.contentsOfDirectory(atPath: sandbox.directory.appendingPathComponent("results").path)) ?? []
        #expect(left.isEmpty)
    }

    /// The session could not be read, or a newer version's was left alone: the window's tabs did not come back or
    /// are others, and the kept results of the tabs that are not here are nobody's to remove. (In a launch that
    /// read its session, results no tab claims do go: `resultsOfATabThatIsGoneDoNotStayInTheStoreForEver`.)
    @Test func keptResultsOfTabsThatDidNotComeBackAreNotRemoved() async throws {
        let sandbox = try Sandbox()
        let file = sandbox.directory.appendingPathComponent("kept.duckdb")
        func window(_ tabs: TabStore, purges: Bool = true) async throws -> DatabaseWindowModel {
            let model = DatabaseWindowModel(engine: sandbox.engine, location: .file(file), options: sandbox.options, store: tabs)
            model.setResultStoreKey(.database)
            model.makeResultPersistence = { InstanceResultPersistence($0) }
            model.purgesUnclaimedResults = purges
            try await model.open()
            return model
        }
        func kept(_ model: DatabaseWindowModel) async -> Int { ((try? await model.instance?.persistedResults()) ?? []).count }
        let first = TabStore(directory: sandbox.directory.appendingPathComponent("tabs"))
        var model = try await window(first)
        guard model.instance?.resultStoreState == .persistent else { await model.close(); return }
        let tab = try #require(model.selectedTab)
        tab.text = "SELECT 42 AS answer"
        tab.run(spans(sandbox.engine, "SELECT 42 AS answer"))
        await tab.waitForRun()
        try await Task.sleep(nanoseconds: 200_000_000)
        await model.close()
        // No tabs to come back, in a launch that could not read the last session: a new tab, and the result stays in the store.
        model = try await window(TabStore(directory: sandbox.directory.appendingPathComponent("tabs-lost")), purges: false)
        #expect(await kept(model) == 1)
        // Tabs of another session came back, in a launch that could not read the last one: the same.
        let other = TabStore(directory: sandbox.directory.appendingPathComponent("tabs-other"))
        model.selectedTab?.text = "SELECT 1"
        model.saveNow()
        await model.close()
        let key = try #require(model.workspaceKey)
        let lost = try #require(TabStore(directory: sandbox.directory.appendingPathComponent("tabs-lost")).load(key))
        _ = other.save(lost, as: key)
        model = try await window(other, purges: false)
        #expect(await kept(model) == 1)
        await model.close()
        // The session it belongs to: the tab has its result again; and a tab that is gone from it takes its results along.
        model = try await window(first)
        #expect(model.selectedTab?.history.entries.count == 1 && model.tabs.count == 1)
        await model.close()
    }

    @Test func resultsOfRunsAreKeptInTheEnginesStoreAcrossReopening() async throws {
        let sandbox = try Sandbox()
        let tabs = TabStore(directory: sandbox.directory.appendingPathComponent("tabs"))
        let file = sandbox.directory.appendingPathComponent("kept.duckdb")
        func window() async throws -> DatabaseWindowModel {
            let model = DatabaseWindowModel(engine: sandbox.engine, location: .file(file), options: sandbox.options, store: tabs)
            model.setResultStoreKey(.database)
            model.makeResultPersistence = { InstanceResultPersistence($0) }
            try await model.open()
            return model
        }
        var model = try await window()
        guard model.instance?.resultStoreState == .persistent else { await model.close(); return }      // an engine without the store: nothing to test
        var tab = try #require(model.selectedTab)
        tab.text = "SELECT i, i * 2 AS twice FROM range(1000) r(i)"
        tab.run(spans(sandbox.engine, "SELECT i, i * 2 AS twice FROM range(1000) r(i); SELECT 42 AS answer"))
        await tab.waitForRun()
        tab.history.setPinned(tab.history.entries[1], true)
        try await Task.sleep(nanoseconds: 200_000_000)                 // the pin is written by a task
        await model.close()                                            // the window closes: its tab comes back, so do its results

        model = try await window()
        tab = try #require(model.selectedTab)
        #expect(tab.history.entries.map(\.sql) == ["SELECT 42 AS answer", "SELECT i, i * 2 AS twice FROM range(1000) r(i)"])
        #expect(tab.history.entries.map(\.isPinned) == [false, true])
        // The result that was on screen (the last statement's) is on screen again, as a kept one with its date.
        #expect(tab.history.entries.map(\.isFromPreviousSession) == [true, true] && tab.history.viewed === tab.history.entries[0])
        #expect(tab.paneState().isHistorical && tab.paneState().banner?.contains("from a previous session") == true)
        tab.history.view(tab.history.entries[1])
        guard case .grid(let slot) = tab.paneState().body else { Issue.record("no grid"); return }
        #expect(try await slot.current.page(offset: 999, count: 1).text(row: 0, column: 1) == "1998")
        // Removed on purpose: gone for good.
        tab.history.remove(tab.history.entries[0])
        await model.close()
        model = try await window()
        #expect(model.selectedTab?.history.entries.map(\.sql) == ["SELECT i, i * 2 AS twice FROM range(1000) r(i)"])
        // The tab is closed for good: so are its results.
        model.newTab()
        model.closeTab(at: 0)
        await model.close()
        model = try await window()
        #expect(model.tabs.allSatisfy { $0.history.entries.isEmpty })
        await model.close()
    }

    @Test func useAndAttachMoveTheDatabaseInUse() async throws {
        let sandbox = try Sandbox()
        let model = DatabaseWindowModel(engine: sandbox.engine, location: .memory, options: sandbox.options)
        try await model.open()
        let tab = try #require(model.selectedTab)
        await tab.waitForCurrent()
        #expect(tab.current == CurrentNamespace(database: "memory", schema: "main") && model.usingNote == nil)
        let other = sandbox.directory.appendingPathComponent("second.duckdb").path
        tab.run(spans(sandbox.engine, "ATTACH '\(other)' AS second; CREATE SCHEMA second.staging; CREATE TABLE second.staging.t (i INTEGER); USE second.staging"))
        await tab.waitForRun()
        await tab.waitForCurrent()
        await model.waitForCatalog()
        #expect(tab.current == CurrentNamespace(database: "second", schema: "staging") && model.usingNote == "using second.staging")
        let roots = CatalogTree.roots(of: model.catalog, current: tab.current)
        #expect(roots.first?.name == "second" && roots.first?.isCurrent == true)
        let table = try #require(roots.first?.children.first { $0.name == "staging" }?.children.first)
        #expect(table.sqlName(syntax: sandbox.engine.syntax, current: tab.current) == "t")
        // Another tab is another session: it still uses the window's own database.
        let second = model.newTab()
        await second.waitForCurrent()
        #expect(second.current == CurrentNamespace(database: "memory", schema: "main") && model.usingNote == nil)
        #expect(table.sqlName(syntax: sandbox.engine.syntax, current: second.current) == "\"second\".staging.t")     // SECOND is a keyword
        await model.close()
    }

    /// A report: after a restart queries fail because other databases are attached.
    /// Attachments and each tab's database in use are kept with the texts and brought back.
    @Test func attachmentsAndTheDatabaseInUseComeBackWithTheWindow() async throws {
        let sandbox = try Sandbox()
        let store = TabStore(directory: sandbox.directory.appendingPathComponent("tabs"))
        let file = sandbox.directory.appendingPathComponent("w.duckdb")
        let folder = sandbox.directory.resolvingSymlinksInPath()
        let sales = folder.appendingPathComponent("sales.duckdb"), archive = folder.appendingPathComponent("archive.duckdb")
        do {
            let model = DatabaseWindowModel(engine: sandbox.engine, location: .file(file), options: sandbox.options, store: store)
            try await model.open()
            await model.waitForRestore()
            let tab = try #require(model.selectedTab)
            tab.text = "ATTACH '\(sales.path)' AS sales; ATTACH '\(archive.path)' AS old; CREATE TABLE old.t (i INTEGER); DETACH old; ATTACH '\(archive.path)' AS old (READ_ONLY); ATTACH ':memory:' AS scratchpad; CREATE TABLE sales.orders AS SELECT 42 AS id; USE sales"
            tab.run(spans(sandbox.engine, tab.text))
            await tab.waitForRun()
            await tab.waitForCurrent()
            await model.waitForCatalog()
            #expect(tab.current?.database == "sales")
            // What can be made again is remembered: files, with their names and whether they were read-only.
            await model.waitForRestore()
            #expect(model.savedAttachments.map(\.name) == ["sales", "old"] && model.savedAttachments.map(\.readOnly) == [false, true])
            #expect(model.savedAttachments.map { ($0.path as NSString).lastPathComponent } == ["sales.duckdb", "archive.duckdb"])
            tab.text = "FROM orders"
            await model.close()
        }
        #expect(store.load(TabStore.key(forFile: file))?.instanceState?.attachments.count == 2)
        try FileManager.default.removeItem(at: archive)                           // one of them is gone meanwhile

        let model = DatabaseWindowModel(engine: sandbox.engine, location: .file(file), options: sandbox.options, store: store)
        var phases: [SessionRestorePhase] = []
        model.onRestoreChange = { phases.append(model.restorePhase) }
        try await model.open()                                                    // returns before anything is attached again
        #expect(model.restorePhase == .restoring)
        await model.waitForRestore()
        await model.waitForCatalog()
        #expect(phases.first == .restoring && phases.last == .idle && model.restorePhase == .idle)
        #expect(model.catalog.databases.map(\.name) == ["w", "sales"])
        #expect(model.restoreNotices.map(\.text) == ["Could not re-attach archive.duckdb: file not found"])
        let tab = try #require(model.selectedTab)
        #expect(tab.current == CurrentNamespace(database: "sales", schema: "main") && tab.pendingNamespace == nil)
        tab.run(spans(sandbox.engine, tab.text))                                 // the query of the last session works again
        await tab.waitForRun()
        if case .grid(let slot) = tab.paneState().body { #expect(slot.current.rowCount == 1) } else { Issue.record("FROM orders did not run") }
        // The one that is missing is tried again next time, until it is removed or found.
        #expect(model.savedAttachments.map(\.name) == ["sales", "old"])
        try FileManager.default.copyItem(at: sales, to: archive)
        let notice = try #require(model.restoreNotices.first)
        // (A copy of a file that is attached already is another file: DuckDB takes it.)
        await model.locate(notice, at: archive)
        #expect(model.restoreNotices.isEmpty && model.catalog.databases.map(\.name) == ["w", "old", "sales"])
        await model.close()

        // Switched off, nothing is attached and nothing is forgotten either.
        let plain = DatabaseWindowModel(engine: sandbox.engine, location: .file(file), options: sandbox.options, store: store)
        plain.reattachesDatabases = false
        try await plain.open()
        await plain.waitForRestore()
        await plain.waitForCatalog()
        #expect(plain.catalog.databases.map(\.name) == ["w"] && plain.restoreNotices.isEmpty)
        await plain.close()
    }

    /// A table that another window's session makes (or a script, or the terminal before) shows
    /// up by itself: the fingerprint is asked, and the catalog read only when it has changed.
    @Test func theCatalogIsReadAgainOnlyWhenItsFingerprintChanges() async throws {
        let sandbox = try Sandbox()
        let model = DatabaseWindowModel(engine: sandbox.engine, location: .memory, options: sandbox.options)
        try await model.open()
        await model.waitForCatalog()
        model.checkCatalog()                                                      // the first look takes the mark
        await model.waitForCatalogCheck()
        await model.waitForCatalog()
        let reads = model.catalogReads
        for _ in 0..<5 { model.checkCatalog(); await model.waitForCatalogCheck() }
        await model.waitForCatalog()
        #expect(model.catalogReads == reads)                                      // nothing changed: nothing read
        var changes = 0
        model.onCatalogChange = { changes += 1 }
        let elsewhere = try #require(model.instance).newSession()                 // not a tab of this window
        _ = await elsewhere.run("CREATE TABLE made_elsewhere (i INTEGER)", onProgress: nil)
        model.checkCatalog()
        await model.waitForCatalogCheck()
        await model.waitForCatalog()
        #expect(model.catalogReads == reads + 1 && changes == 1)
        #expect(model.catalog.databases.first?.schemas.first?.tables.map(\.name) == ["made_elsewhere"])
        elsewhere.close()
        await model.close()
    }

    /// QA-01: a window closed (or handed to the terminal) while its database opens lets go of the file.
    @Test func aWindowClosedWhileItsDatabaseOpensLetsGoOfTheFile() async throws {
        let sandbox = try Sandbox()
        let file = sandbox.directory.appendingPathComponent("slow.duckdb")
        for viaTerminal in [false, true] {
            let model = DatabaseWindowModel(engine: sandbox.engine, location: .file(file), options: sandbox.options)
            let opening = Task { try await model.open() }
            await Task.yield()
            if viaTerminal { await model.suspend() } else { await model.close() }
            try await opening.value
            #expect(model.instance == nil && model.phase == (viaTerminal ? .suspended : .closed))
            try await waitUntil("the file to be free") { sandbox.engine.openInstance(at: file) == nil }
            // Free for the next window (and for the command line client).
            let next = try await sandbox.engine.open(.file(file), options: sandbox.options)
            await next.close()
            await model.close()
        }
    }

    /// QA-02, QA-03, QA-04, QA-05: what is on screen keeps its rows; what was cleared stays cleared.
    @Test func resultsOnScreenStayUsableAndClearedOnesStayCleared() async throws {
        let sandbox = try Sandbox()
        let store = TabStore(directory: sandbox.directory.appendingPathComponent("tabs"))
        let file = sandbox.directory.appendingPathComponent("kept.duckdb")
        func window() async throws -> DatabaseWindowModel {
            let model = DatabaseWindowModel(engine: sandbox.engine, location: .file(file), options: sandbox.options, store: store)
            model.setResultStoreKey(.database)
            model.makeResultPersistence = { InstanceResultPersistence($0) }
            try await model.open()
            await model.waitForRestore()
            return model
        }
        func lastRow(_ slot: ResultSlot) async -> String? {
            (try? await slot.current.page(offset: slot.current.rowCount - 1, count: 1))?.text(row: 0, column: 0)
        }
        var model = try await window()
        var tab = try #require(model.selectedTab)
        model.resultBudget.entriesPerTab = 5

        // A script of more statements than the stack keeps: every statement of the run can be stepped to and scrolled.
        tab.text = (0..<8).map { "SELECT i + \($0) AS n FROM range(3000) t(i)" }.joined(separator: ";\n")
        tab.run(spans(sandbox.engine, tab.text))
        await tab.waitForRun()
        #expect(tab.runs.count == 8 && tab.history.entries.count == 5)
        for index in [0, 7] {
            tab.selectRun(index)
            guard case .grid(let slot) = tab.paneState().body else { Issue.record("statement \(index + 1) has no grid"); continue }
            #expect(await lastRow(slot) == String(2999 + index))
        }
        // The same under a budget of nothing.
        model.resultBudget.limit = 1
        tab.selectRun(3)
        if case .grid(let slot) = tab.paneState().body { #expect(await lastRow(slot) == "3002") } else { Issue.record("evicted on screen") }
        model.resultBudget.limit = nil

        // Clear Results: the grid on screen goes on scrolling; its rows go with the next run.
        tab.history.clear(includingPinned: true)
        guard case .grid(let shown) = tab.paneState().body else { Issue.record("no grid after Clear"); return }
        #expect(tab.history.entries.isEmpty)
        #expect(await lastRow(shown) == "3002")
        tab.text = "SELECT 42 AS answer"
        tab.run(spans(sandbox.engine, tab.text))
        await tab.waitForRun()
        #expect(await lastRow(shown) == nil)                                      // given back
        #expect(tab.history.entries.count == 1)

        // To the terminal and back: the kept result is live again, not an expired stub.
        await model.suspend()
        #expect(tab.history.entries.first?.isExpired == true)
        try await model.resume()
        await model.waitForRestore()
        let back = try #require(tab.history.entries.first)
        #expect(!back.isExpired && back.slot != nil)
        // And once more, cleared while it is a stub: it stays cleared after a relaunch.
        await model.suspend()
        tab.history.clear(includingPinned: true)
        try await model.resume()
        await model.waitForRestore()
        #expect(tab.history.entries.isEmpty)
        await (model.resultPersistence as? InstanceResultPersistence)?.settle()
        await model.close()

        model = try await window()
        tab = try #require(model.selectedTab)
        #expect(tab.history.entries.isEmpty)
        // The window's own question about the database in use is not kept either, and a tab that is gone leaves nothing.
        tab.text = "SELECT 1 AS one"
        tab.run(spans(sandbox.engine, tab.text))
        await tab.waitForRun()
        await tab.waitForCurrent()
        let other = model.newTab(text: "SELECT 2 AS two")
        other.run(spans(sandbox.engine, other.text))
        await other.waitForRun()
        await other.waitForCurrent()
        let instance = try #require(model.instance)
        #expect(try await instance.persistedResults().map(\.statement).sorted() == ["SELECT 1 AS one", "SELECT 2 AS two"])
        await model.close()
        // (The second tab's file entry is removed by hand: as if the tab had gone without the window knowing.)
        var saved = try #require(store.load(TabStore.key(forFile: file)))
        saved.tabs.removeAll { $0.text == "SELECT 2 AS two" }
        saved.selected = 0
        store.save(saved, as: TabStore.key(forFile: file))
        model = try await window()
        let left = try await #require(model.instance).persistedResults()
        #expect(left.map(\.statement) == ["SELECT 1 AS one"])
        await model.close()
    }

    /// QA-24: the title of a statement is looked up near the statement, not in the whole text before it.
    @Test func aLargeScriptCostsEachStatementTheSame() async throws {
        let (engine, model) = try await mockWindow()
        let tab = try #require(model.selectedTab)
        tab.text = (0..<6_000).map { "-- title: Step \($0)\nCREATE TABLE t\($0) (i INTEGER);" }.joined(separator: "\n")
        let statements = spans(engine, tab.text)
        let began = Date()
        for statement in [statements[0], statements[2_999], statements[5_999]] {
            for _ in 0..<2_000 { _ = QueryTabModel.titleComment(before: statement, in: tab.text as NSString) }
        }
        #expect(Date().timeIntervalSince(began) < 5)
        #expect(QueryTabModel.titleComment(before: statements[5_999], in: tab.text) == "-- title: Step 5999\n")
        #expect(QueryTabModel.titleComment(before: statements[0], in: tab.text) == "-- title: Step 0\n")
        await model.close()
    }

    /// A script as it is pasted: ATTACH, then USE of what was attached (a local file stands
    /// in for the URL). ⌘↩ on the second line alone runs only USE, which fails because the
    /// ATTACH has not run: a true error, with the offer to run the statements above first.
    @Test func aUseOfADatabaseThatIsAttachedOneLineAbove() async throws {
        let sandbox = try Sandbox()
        let file = sandbox.directory.appendingPathComponent("harbour.duckdb")
        do {    // the database to attach
            let maker = try await sandbox.engine.open(.file(file), options: sandbox.options)
            let session = try maker.newSession()
            _ = await session.run("CREATE TABLE ships (name VARCHAR)", onProgress: nil)
            await maker.close()
        }
        let model = DatabaseWindowModel(engine: sandbox.engine, location: .memory, options: sandbox.options)
        try await model.open()
        let tab = try #require(model.selectedTab)
        var executed: [(String, Bool)] = []
        model.onStatementFinished = { _, statement, succeeded in executed.append((statement.text, succeeded)) }
        tab.text = "ATTACH '\(file.path)';\nUSE harbour;"
        let statements = spans(sandbox.engine, tab.text)
        await tab.waitForCurrent()
        // Nothing has run by itself: pasting the text starts no statement on the window's side.
        #expect(tab.runs.isEmpty && tab.history.entries.isEmpty && !tab.isRunning)

        tab.run([statements[1]])                                    // ⌘↩ with the caret in the second line
        await tab.waitForRun()
        guard case .error(let error) = tab.paneState().body else { Issue.record("USE without the ATTACH fails"); return }
        #expect(error.canRunAbove && error.title == "Catalog Error")
        tab.run(Array(statements.prefix(2)))                        // "Run Statements Above First"
        await tab.waitForRun()
        await tab.waitForCurrent()
        await model.waitForCatalog()
        #expect(executed.map(\.1) == [false, true, true])
        #expect(tab.current == CurrentNamespace(database: "harbour", schema: "main"))
        #expect(model.catalog.databases.map(\.name).contains("harbour"))
        if case .message(let text) = tab.paneState().body { #expect(text == "Schema changed") } else { Issue.record("the USE succeeded") }

        // The editor's "Run statements above" prepares without taking the pane: entries are left, the view is not.
        tab.run(spans(sandbox.engine, "SELECT 42"))
        await tab.waitForRun()
        let entries = tab.history.entries.count
        tab.run([StatementSpan(index: 0, range: 0..<12, text: "USE memory")], showing: false)
        await tab.waitForRun()
        #expect(tab.history.entries.count == entries + 1)
        if case .grid = tab.paneState().body {} else { Issue.record("the result of SELECT 42 stays on screen") }
        await model.close()
    }

    @Test func aPreviewAndASlowRunThatIsCancelled() async throws {
        let sandbox = try Sandbox()
        let model = DatabaseWindowModel(engine: sandbox.engine, location: .memory, options: sandbox.options)
        try await model.open()
        let tab = try #require(model.selectedTab)
        let session = try #require(tab.session)
        let statement = spans(sandbox.engine, "SELECT i FROM range(5000) r(i)")[0]
        guard case .result(let handle) = await session.preview(statement.text, policy: .standard) else { Issue.record("no preview"); return }
        tab.previewChanged(.result(handle, statement: statement, elapsed: 0.003))
        #expect(tab.paneState().status == "Preview · first 1,000 rows · 1 column · 3 ms")

        tab.tickInterval = 0.01
        tab.run(spans(sandbox.engine, "SELECT count(*) FROM range(100000000000) a(i) WHERE i % 7 = 3"))
        // Cancelled as soon as the statement was handed over, possibly before the engine has started it: it must still end.
        try await waitUntil("the statement to be handed to the session") { tab.runs.count == 1 }
        tab.cancelRun()
        await tab.waitForRun()
        #expect(tab.paneState().status.hasPrefix("Run · cancelled after"))
        await model.close()
    }
}
