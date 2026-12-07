// What a file is like beyond its columns, said with the file's facts (evaluation).
import Assistant
import DuckDBEngine
import Foundation
import Testing
@testable import Workbench

@Suite struct ASeriesOfColumnsSideBySide {
    @Test func monthsYearsAndQuartersAreSeenByTheirNames() {
        for (name, word) in [("Jan", "month"), ("december", "month"), ("2024-03", "month"), ("Mar 2024", "month"), ("2019", "year"), ("FY2021", "year"), ("Q3", "quarter"), ("2024Q1", "quarter"), ("Tue", "weekday")] {
            #expect(AskQuirks.seriesWord(name) == word, "\(name)")
        }
        for name in ["Department", "id", "march_madness", "total", "x1", "1500", "may_contain"] { #expect(AskQuirks.seriesWord(name) == nil, "\(name)") }
        func columns(_ names: [String], _ type: String = "BIGINT") -> [AskQuirks.Column] { names.map { AskQuirks.Column(name: $0, type: type) } }
        let wide = [AskQuirks.Column(name: "Department", type: "VARCHAR")] + columns(["Jan", "Feb", "Mar", "Apr"]) + columns(["note"], "VARCHAR")
        #expect(AskQuirks.sideBySide(wide)?.names == ["Jan", "Feb", "Mar", "Apr"] && AskQuirks.sideBySide(wide)?.word == "month")
        // Two such columns are no series; text columns named like months are not values.
        #expect(AskQuirks.sideBySide(columns(["id", "2019", "2020"])) == nil)
        #expect(AskQuirks.sideBySide(columns(["Jan", "Feb", "Mar"], "VARCHAR")) == nil)
    }
}

@Suite @MainActor struct WhatAFileIsLikeBeyondItsColumns {
    private func tools(_ scratch: QAScratch) async throws -> AskTools {
        let window = try await scratch.window()
        let instance = try #require(window.instance)
        var policy = AskPolicy.policy(from: .standard)
        policy.timeBudget = 600
        let tools = AskTools(instance: instance, session: try instance.newSession(), syntax: window.engine.syntax, policy: policy, knowledge: nil)
        tools.factSeconds = 600
        return tools
    }
    private func run(_ sql: String) -> ToolCall { ToolCall(id: UUID().uuidString, name: ToolName.runQuery, arguments: ["sql": sql]) }

    @Test func aTotalsRowAndMonthsSideBySideAreSaid() async throws {
        let scratch = try QAScratch()
        let tools = try await tools(scratch)
        let file = scratch.file("budget.csv")
        var text = "Department,Category,Jan,Feb,Mar,Apr\n"
        var sums = [0, 0, 0, 0]
        for (index, department) in ["Sales", "Ops", "IT"].enumerated() {
            for (second, category) in ["Travel", "Software"].enumerated() {
                let values = (0..<4).map { 10 + index * 7 + second * 3 + $0 * (index + 1) }
                for month in 0..<4 { sums[month] += values[month] }
                text += "\(department),\(category)," + values.map(String.init).joined(separator: ",") + "\n"
            }
        }
        text += "Total,," + sums.map(String.init).joined(separator: ",") + "\n"
        try Data(text.utf8).write(to: file)
        let facts = await tools.columnFacts(for: [file.path])
        #expect(facts.contains("The LAST row is not data: it holds the totals of the rows above it (Department = 'Total')") && facts.contains("WHERE Department <> 'Total'"), "\(facts)")
        #expect(facts.contains("The columns Jan, Feb, Mar, Apr are 4 months side by side"), "\(facts)")
        #expect(!facts.contains("repeats its rows") && !facts.contains("TEXT, but"), "\(facts)")
        // The statement the line gives runs as it is written, through the model's own instrument.
        let unpivot = "SELECT \"month\", sum(\"value\") AS total FROM (UNPIVOT (FROM '\(file.path)' WHERE Department <> 'Total') ON \"Jan\", \"Feb\", \"Mar\", \"Apr\" INTO NAME \"month\" VALUE \"value\") GROUP BY \"month\" ORDER BY total DESC LIMIT 1"
        let ranked = await tools.call(run(unpivot))
        #expect(!ranked.isError && ranked.text.contains("Apr | \(sums[3])"), "\(ranked.text)")
        // The same file without its last row: nothing is said about totals.
        let plain = scratch.file("plain.csv")
        try Data(text.split(separator: "\n").dropLast().joined(separator: "\n").appending("\n").utf8).write(to: plain)
        #expect(!(await tools.columnFacts(for: [plain.path])).contains("LAST row"))
        tools.disposeRemaining()
    }

    @Test func repeatedRowsNumbersKeptAsTextAndTimesAsNumbersAreSaid() async throws {
        let scratch = try QAScratch()
        let tools = try await tools(scratch)
        // Every venue eight times; seats are text because of \N.
        let venues = scratch.file("venues.csv")
        var text = "venueid|venuename|venueseats\n"
        for _ in 0..<8 { for id in 1...12 { text += "\(id)|Hall \(id)|\(id % 4 == 0 ? "\\N" : String(id * 1_000))\n" } }
        try Data(text.utf8).write(to: venues)
        let facts = await tools.columnFacts(for: [venues.path])
        #expect(facts.contains("The file repeats its rows: 96 rows, only 12 different ones") && facts.contains("FROM (SELECT DISTINCT * FROM '\(venues.path)')"), "\(facts)")
        #expect(facts.contains("venueseats is TEXT, but holds numbers, with '\\N' where there is none") && facts.contains("read_csv('\(venues.path)', nullstr = '\\N')"), "\(facts)")
        let seats = await tools.call(run("SELECT sum(venueseats) AS seats FROM (SELECT DISTINCT * FROM read_csv('\(venues.path)', nullstr = '\\N'))"))
        #expect(!seats.isError && seats.text.hasSuffix("54000"), "\(seats.text)")
        // A log whose rows are all different, with a text column of words and a time in milliseconds.
        let log = scratch.file("readings.csv")
        var lines = "device_id,ts_ms,value\n"
        for index in 0..<40 { lines += "dev-\(index % 4),\(1_740_787_200_000 + index * 3_600_000),\(Double(index) * 1.5)\n" }
        try Data(lines.utf8).write(to: log)
        let other = await tools.columnFacts(for: [log.path])
        #expect(other.contains("ts_ms is a time counted in milliseconds since 1970 (2025-03-01 00:00:00 to 2025-03-02 15:00:00 UTC): epoch_ms(ts_ms) gives the timestamp"), "\(other)")
        #expect(!other.contains("repeats its rows") && !other.contains("TEXT, but") && !other.contains("LAST row") && !other.contains("side by side"), "\(other)")
        tools.disposeRemaining()
    }
}

// MARK: rows that are no data, in a file and in a series

private func described(_ pairs: [(String, String)]) -> [AskQuirks.Column] { pairs.map { AskQuirks.Column(name: $0.0, type: $0.1) } }

/// What a look sees in a clean file of so many rows: every column filled, nothing odd.
private func clean(_ columns: [AskQuirks.Column], rows: Int) -> AskQuirks.Seen {
    let plan = AskQuirks.plan(columns)
    var seen = AskQuirks.Seen(rows: rows, different: rows)
    seen.fill = columns.map { _ in rows }
    seen.texts = plan.texts.map { AskQuirks.Seen.Text(name: $0, filled: rows) }
    seen.numbers = plan.numbers.map { AskQuirks.Seen.Number(name: $0) }
    seen.times = plan.times.map { AskQuirks.Seen.Time(name: $0) }
    return seen
}

private func said(_ columns: [AskQuirks.Column], _ seen: AskQuirks.Seen, source: String = "'x.csv'", isCSV: Bool = true) -> [String] {
    AskQuirks.lines(columns: columns, plan: AskQuirks.plan(columns), seen: seen, source: source, isCSV: isCSV)
}

@MainActor private func quirkTools(_ scratch: QAScratch) async throws -> AskTools {
    let window = try await scratch.window()
    let instance = try #require(window.instance)
    var policy = AskPolicy.policy(from: .standard)
    policy.timeBudget = 600
    let tools = AskTools(instance: instance, session: try instance.newSession(), syntax: window.engine.syntax, policy: policy, knowledge: nil)
    tools.factSeconds = 600
    return tools
}
private func query(_ sql: String) -> ToolCall { ToolCall(id: UUID().uuidString, name: ToolName.runQuery, arguments: ["sql": sql]) }

@Suite struct RowsThatAreNoData {
    private let sheet = described([("emp_no", "BIGINT"), ("name", "VARCHAR"), ("week", "VARCHAR"), ("hours", "DOUBLE")])

    @Test func aSummaryRowAfterEveryGroupIsSaidWithTheConditionThatLeavesItOut() {
        var seen = clean(sheet, rows: 533)
        #expect(said(sheet, seen).isEmpty)
        seen.fill[0] = 520
        seen.texts[0].labels = 13
        seen.marks = [AskQuirks.Seen.Mark(column: "name", value: "TOTAL", rows: 13, empty: [true, false, false, false])]
        #expect(said(sheet, seen) == ["13 rows are not data: name = 'TOTAL' (emp_no is empty in them; they hold sums or a balance of other rows). "
            + "Counted or summed with the others they give too much: leave them out with WHERE name <> 'TOTAL'."])
        // Two labels, and a label column with empty values (<> would drop those rows too); one row alone.
        seen.texts[0].filled = 500
        seen.marks = [AskQuirks.Seen.Mark(column: "name", value: "Subtotal", rows: 12, empty: [true, false, false, false]), AskQuirks.Seen.Mark(column: "name", value: "Grand Total", rows: 1, empty: [true, false, true, false])]
        #expect(said(sheet, seen).first?.contains("13 rows are not data: name IN ('Subtotal', 'Grand Total') (emp_no is empty in them") == true, "\(said(sheet, seen))")
        #expect(said(sheet, seen).first?.hasSuffix("WHERE coalesce(name, '') NOT IN ('Subtotal', 'Grand Total').") == true)
        seen.marks = [AskQuirks.Seen.Mark(column: "name", value: "Sum", rows: 1, empty: [false, false, true, false])]
        seen.fill[2] = 532
        #expect(said(sheet, seen) == ["1 row is not data: name = 'Sum' (week is empty in it; it holds a sum or a balance of other rows). "
            + "Counted or summed with the others it gives too much: leave it out with WHERE name IS DISTINCT FROM 'Sum'."])
    }

    @Test func aLabelInOrdinaryRowsOrInManyRowsSaysNothing() {
        var seen = clean(sheet, rows: 533)
        seen.texts[0].labels = 13
        // The label stands in rows that have their key (a person called Total, a transfer named after a balance).
        seen.marks = [AskQuirks.Seen.Mark(column: "name", value: "Total", rows: 13, empty: [false, false, false, false])]
        #expect(said(sheet, seen).isEmpty)
        // More than one row in twenty: a kind of row, not a summary of the others.
        seen.fill[0] = 433
        seen.marks = [AskQuirks.Seen.Mark(column: "name", value: "TOTAL", rows: 100, empty: [true, false, false, false])]
        #expect(said(sheet, seen).isEmpty)
        // The column that is empty in them is empty in many other rows too: it marks nothing.
        seen.fill[0] = 300
        seen.marks = [AskQuirks.Seen.Mark(column: "name", value: "TOTAL", rows: 13, empty: [true, false, false, false])]
        #expect(said(sheet, seen).isEmpty)
        // Labels counted, but the closer look did not come back (out of time): nothing is guessed.
        seen.marks = []
        #expect(said(sheet, seen).isEmpty)
    }

    @Test func theLastRowOfTotalsIsNotSaidTwice() {
        let budget = described([("Department", "VARCHAR"), ("Category", "VARCHAR"), ("Jan", "BIGINT"), ("Feb", "BIGINT")])
        var seen = clean(budget, rows: 31)
        seen.fill[1] = 30
        seen.texts[0].last = "Total"
        seen.texts[0].labels = 1
        seen.texts[1].filled = 30
        seen.numbers = [AskQuirks.Seen.Number(name: "Jan", sum: 3056, last: 1528), AskQuirks.Seen.Number(name: "Feb", sum: 3602, last: 1801)]
        seen.marks = [AskQuirks.Seen.Mark(column: "Department", value: "Total", rows: 1, empty: [false, true, false, false])]
        let one = said(budget, seen)
        #expect(one.count == 1 && one[0].hasPrefix("The LAST row is not data: it holds the totals of the rows above it (Department = 'Total')"), "\(one)")
        // A subtotal after every department and the same label in the last row: the rows are said together, once.
        seen.rows = 62
        seen.different = 62
        seen.fill = [62, 59, 62, 62]
        seen.marks = [AskQuirks.Seen.Mark(column: "Department", value: "Total", rows: 3, empty: [false, true, false, false])]
        let several = said(budget, seen)
        #expect(several.count == 1 && several[0].hasPrefix("3 rows are not data: Department = 'Total' (Category is empty in them"), "\(several)")
    }
}

@Suite @MainActor struct RowsThatAreNoDataOnDuckDB {
    @Test func whichValuesReadLikeASummaryLabel() async throws {
        let scratch = try QAScratch()
        let tools = try await quirkTools(scratch)
        let labels = ["TOTAL", "Total", "Grand Total", "Subtotal", "sub-total", "Week total", "Totals:", "CLOSING BALANCE", "Opening balance", "All", "Sum", "Average", "Overall", "mean"]
        let words = ["Totally Fine Ltd", "Allan", "All Saints", "Summer", "Sumatra", "balanced", "Meaning", "average joe", "Card payment", "internal", "A text of more than forty characters that speaks of a total"]
        let values = (labels + words).map { "('\($0)')" }.joined(separator: ", ")
        let found = await tools.call(query("SELECT v, count(*) OVER () AS n FROM (VALUES \(values)) AS t(v) WHERE \(AskQuirks.isLabel("v"))"))
        #expect(!found.isError && labels.allSatisfy { found.text.contains("\($0) | \(labels.count)") } && !words.contains { found.text.contains($0) }, "\(found.text)")
        tools.disposeRemaining()
    }

    @Test func aTotalAfterEveryWeekIsFoundAndTheConditionLeavesItOut() async throws {
        let scratch = try QAScratch()
        let tools = try await quirkTools(scratch)
        let file = scratch.file("hours.tsv")
        var text = "nr\tname\tweek\thours\tproject\n", plain = text, sum = 0.0
        for week in 1...4 {
            var total = 0.0
            for person in 1...24 {
                let hours = Double(30 + (person * week) % 11)
                total += hours
                let row = "\(100 + person)\tPerson \(person)\t2025-W0\(week)\t\(hours)\t\(person % 3 == 0 ? "internal" : "Total Care")\n"
                text += row
                plain += row
            }
            sum += total
            text += "\tTOTAL\t2025-W0\(week)\t\(total)\t\n"
        }
        try Data(text.utf8).write(to: file)
        try Data(plain.utf8).write(to: scratch.file("plain.tsv"))
        let facts = await tools.columnFacts(for: [file.path])
        #expect(facts.contains("4 rows are not data: name = 'TOTAL' (nr is empty in them; they hold sums or a balance of other rows)") && facts.contains("leave them out with WHERE name <> 'TOTAL'."), "\(facts)")
        #expect(!facts.contains("LAST row"), "\(facts)")
        let hours = await tools.call(query("SELECT count(*) AS n, sum(hours) AS hours FROM '\(file.path)' WHERE name <> 'TOTAL'"))
        #expect(!hours.isError && hours.text.contains("96 | \(sum)"), "\(hours.text)")
        // The same rows without the totals (a project named Total Care in ordinary rows): only the columns are said.
        let clean = await tools.columnFacts(for: [scratch.file("plain.tsv").path])
        #expect(clean.split(separator: "\n").count == 1 && clean.hasPrefix("Columns of"), "\(clean)")
        tools.disposeRemaining()
    }

    @Test func aRowThatEndsEveryFileOfASeriesIsCountedOverTheSeries() async throws {
        let scratch = try QAScratch()
        let tools = try await quirkTools(scratch)
        let folder = scratch.file("statements")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var balance = 1_000
        for month in 1...3 {
            var text = "day,time,description,party,cents\n"
            for row in 1...25 {
                let cents = (row % 5 == 0 ? 900 : -40) * row
                balance += cents
                text += "2025-0\(month)-\(String(format: "%02d", row)),2025-0\(month)-\(String(format: "%02d", row)) 10:00:00,\(row % 5 == 0 ? "Salary" : "Card payment"),Party \(row % 7),\(cents)\n"
            }
            text += "2025-0\(month)-28,,CLOSING BALANCE,,\(balance)\n"
            try Data(text.utf8).write(to: folder.appendingPathComponent("statement-2025-0\(month).csv"))
        }
        let facts = await tools.columnFacts(for: [folder.path])
        #expect(facts.contains("3 rows are not data: description = 'CLOSING BALANCE' (time is empty in them") && facts.contains("WHERE description <> 'CLOSING BALANCE'."), "\(facts)")
        #expect(!facts.contains("LAST row") && !facts.contains("repeats its rows"), "\(facts)")
        // One file alone: its one row.
        let one = await tools.columnFacts(for: [folder.appendingPathComponent("statement-2025-02.csv").path])
        #expect(one.contains("1 row is not data: description = 'CLOSING BALANCE' (time is empty in it"), "\(one)")
        // A series whose every file ends with the totals of its own rows is still known by its first file.
        let budgets = scratch.file("budgets")
        try FileManager.default.createDirectory(at: budgets, withIntermediateDirectories: true)
        for year in 1...2 {
            var text = "Department,Travel,Software\n", sums = [0, 0]
            for (index, department) in ["Sales", "Ops", "IT", "Legal"].enumerated() {
                let values = [10 * year + index, 7 * year + 3 * index]
                sums[0] += values[0]; sums[1] += values[1]
                text += "\(department),\(values[0]),\(values[1])\n"
            }
            text += "Total,\(sums[0]),\(sums[1])\n"
            try Data(text.utf8).write(to: budgets.appendingPathComponent("budget-202\(year).csv"))
        }
        let totals = await tools.columnFacts(for: [budgets.path])
        #expect(totals.contains("The LAST row is not data: it holds the totals of the rows above it (Department = 'Total')") && !totals.contains("rows are not data"), "\(totals)")
        tools.disposeRemaining()
    }
}

@Suite struct SomeRowsTwice {
    private let visits = described([("visit_id", "BIGINT"), ("patient", "BIGINT"), ("status", "VARCHAR")])

    @Test func copiesOfRowsThatHaveAnIdentifierAreSaid() {
        var seen = clean(visits, rows: 3_249)
        seen.different = 3_000
        seen.numbers[0].distinct = 3_000
        seen.numbers[1].distinct = 410
        seen.texts[0].distinct = 3
        #expect(said(visits, seen) == ["249 of 3,249 rows are exact copies of another row (the same visit_id and everything else): to count or sum, take each once: FROM (SELECT DISTINCT * FROM 'x.csv')."])
        // Most rows are copies: the older line says it, alone.
        seen.different = 1_200
        seen.numbers[0].distinct = 1_200
        let most = said(visits, seen)
        #expect(most.count == 1 && most[0].hasPrefix("The file repeats its rows: 3,249 rows, only 1,200 different ones"), "\(most)")
    }

    @Test func equalRowsWithoutAnIdentifierMayBothBeReal() {
        // A log: no column tells its different rows apart.
        var seen = clean(visits, rows: 3_249)
        seen.different = 3_000
        seen.numbers[0].distinct = 800
        seen.numbers[1].distinct = 410
        seen.texts[0].distinct = 3
        #expect(said(visits, seen).isEmpty)
        // The column that would is empty in some rows; and a file without copies says nothing.
        seen.numbers[0].distinct = 3_000
        seen.fill[0] = 3_240
        #expect(said(visits, seen).isEmpty)
        var plain = clean(visits, rows: 3_249)
        plain.numbers[0].distinct = 3_249
        #expect(said(visits, plain).isEmpty)
    }
}

@Suite @MainActor struct SomeRowsTwiceOnDuckDB {
    @Test func anExportAppendedTwiceInPartIsSaidAndTakenOnce() async throws {
        let scratch = try QAScratch()
        let tools = try await quirkTools(scratch)
        let file = scratch.file("visits.csv"), log = scratch.file("log.csv"), plain = scratch.file("plain.csv")
        var text = "visit_id,patient,minutes\n", events = "device,level\n"
        for id in 1...60 { text += "\(500 + id),\(id % 17),\(15 + id % 4 * 15)\n" }
        try Data(text.utf8).write(to: plain)
        for id in 1...9 { text += "\(500 + id),\(id % 17),\(15 + id % 4 * 15)\n" }
        try Data(text.utf8).write(to: file)
        for index in 0..<60 { events += "dev-\(index % 7),\(index % 5)\n" }
        try Data(events.utf8).write(to: log)
        let facts = await tools.columnFacts(for: [file.path])
        #expect(facts.contains("9 of 69 rows are exact copies of another row (the same visit_id and everything else): to count or sum, take each once: FROM (SELECT DISTINCT * FROM '\(file.path)')."), "\(facts)")
        let once = await tools.call(query("SELECT count(*) AS n, sum(minutes) AS minutes FROM (SELECT DISTINCT * FROM '\(file.path)')"))
        #expect(!once.isError && once.text.contains("60 | 2250"), "\(once.text)")
        // Without the copies, and a log whose equal rows have no identifier: only the columns.
        for other in [plain, log] {
            let clean = await tools.columnFacts(for: [other.path])
            #expect(clean.split(separator: "\n").count == 1 && clean.hasPrefix("Columns of"), "\(clean)")
        }
        tools.disposeRemaining()
    }
}

@Suite struct NumbersWrittenWithASignOrAUnit {
    private let visits = described([("visit_id", "BIGINT"), ("fee", "VARCHAR"), ("duration", "VARCHAR"), ("visitors", "VARCHAR")])

    @Test func theyAreSaidWithTheExpressionThatMakesThemNumbers() {
        var seen = clean(visits, rows: 3_000)
        #expect(said(visits, seen).isEmpty)
        seen.texts[0].filled = 2_600
        seen.texts[0].shaped = 2_600
        seen.texts[0].written = 2_600
        seen.texts[0].units = 1
        seen.texts[0].writtenExample = "€55.00"
        #expect(said(visits, seen) == ["fee is TEXT: numbers written like '€55.00'. As a number: TRY_CAST(regexp_replace(fee, '[^0-9.-]', '', 'g') AS DOUBLE); as text it does not sum or sort."])
        // A second column with a unit, a third with separators only, plain numbers below a thousand and a placeholder.
        seen.texts[1].shaped = 3_000
        seen.texts[1].written = 3_000
        seen.texts[1].units = 1
        seen.texts[1].writtenExample = "30 min"
        seen.texts[2].shaped = 2_900
        seen.texts[2].numbers = 400
        seen.texts[2].written = 2_500
        seen.texts[2].writtenExample = "23,760"
        seen.texts[2].others = 1
        seen.texts[2].other = "n/a"
        seen.texts[2].odd = 2_400
        #expect(said(visits, seen) == ["fee, duration, visitors are TEXT: numbers written like '€55.00', '30 min', '23,760' ('n/a' where there is none). "
            + "As a number: TRY_CAST(regexp_replace(fee, '[^0-9.-]', '', 'g') AS DOUBLE) (the same for duration, visitors); as text they do not sum or sort."])
        #expect(AskQuirks.owned(seen: seen) == ["fee", "duration", "visitors"])
    }

    @Test func twoUnitsFewSuchValuesOrManyOtherValuesSayNothing() {
        var seen = clean(visits, rows: 3_000)
        // Two units in one column do not add up ("10 kg", "3 lb"; "$5", "€5").
        seen.texts[0].shaped = 3_000; seen.texts[0].written = 3_000; seen.texts[0].units = 2; seen.texts[0].writtenExample = "10 kg"
        // House numbers: a letter behind a few of them.
        seen.texts[1].shaped = 3_000; seen.texts[1].written = 90; seen.texts[1].numbers = 2_910; seen.texts[1].units = 1; seen.texts[1].writtenExample = "12a"
        // Free text of which some values happen to be amounts.
        seen.texts[2].shaped = 2_500; seen.texts[2].written = 2_500; seen.texts[2].units = 1; seen.texts[2].writtenExample = "5 pcs"; seen.texts[2].others = 180; seen.texts[2].other = "a box"
        #expect(said(visits, seen).isEmpty && AskQuirks.owned(seen: seen).isEmpty)
    }

    @Test func aCommaBeforeThreeDigitsIsLeftToTheDecimalCommaWhereTheFileHasOne() {
        let columns = described([("weight", "VARCHAR"), ("price", "VARCHAR")])
        var seen = clean(columns, rows: 400)
        seen.texts[0].shaped = 400; seen.texts[0].written = 400; seen.texts[0].writtenExample = "7,056"
        // The first rows read both columns as decimal commas, and price ("12,5") can be nothing else: weight is one too.
        #expect(said(columns, seen).count == 1)
        #expect(AskQuirks.lines(columns: columns, plan: AskQuirks.plan(columns), seen: seen, source: "'x.csv'", isCSV: true, decimalCommas: ["weight", "price"]).isEmpty)
        #expect(AskQuirks.owned(seen: seen, decimalCommas: ["weight", "price"]).isEmpty)
        // Only this column looks like one in the first rows: separators between thousands, and the older hint is silent about it.
        #expect(AskQuirks.owned(seen: seen, decimalCommas: ["weight"]) == ["weight"])
        #expect(AskTools.localNotationHint(["weight": ["7,056", "10,375", "13,920"], "name": ["a", "b", "c"]], source: "'x.csv'", except: ["weight"]) == nil)
        #expect(AskTools.localNotationHint(["weight": ["7,056", "10,375", "13,920"]], source: "'x.csv'")?.contains("decimal comma") == true)
    }
}

@Suite @MainActor struct NumbersWrittenWithASignOrAUnitOnDuckDB {
    @Test func signsUnitsAndSeparatorsAreFoundAndNothingElseIs() async throws {
        let scratch = try QAScratch()
        let tools = try await quirkTools(scratch)
        let file = scratch.file("visits.csv")
        var text = "id,fee,duration,visitors,share,price,day,start,phone,room,week,seat,rank,version,amount,note\n"
        var fees = 0.0
        for row in 1...40 {
            let fee = 30 + Double(row % 4) * 7.5
            if row % 8 != 0 { fees += fee }
            text += ["\(row)", row % 8 == 0 ? "n/a" : (row % 2 == 0 ? "€\(String(format: "%.2f", fee))" : "€ \(String(format: "%.2f", fee))"), "\(15 + row % 3 * 15) min", row % 9 == 0 ? "n/a" : "\"\(1 + row % 5),\(String(format: "%03d", row * 19))\"",
                     "\(row % 60)%", "\"\(row),50\"", "\(1 + row % 28) Mar 2025", "0\(8 + row % 2):30", "+31 6 \(1000 + row) \(2000 + row)", "DR-0\(row % 9)", "2025-W\(String(format: "%02d", 1 + row % 50))",
                     "\(row)\(["A", "B", "C", "D", "E", "F"][row % 6])", "\(row)\(["st", "nd", "rd", "th"][row % 4])", "v\(row % 3).\(row)", "\(row * 11)", row % 3 == 0 ? "5 pcs" : "note \(row)"].joined(separator: ",") + "\n"
        }
        try Data(text.utf8).write(to: file)
        let facts = await tools.columnFacts(for: [file.path])
        #expect(facts.contains("fee, duration, visitors, share are TEXT: numbers written like '€") && facts.contains("('n/a' where there is none). As a number: TRY_CAST(regexp_replace(fee, '[^0-9.-]', '', 'g') AS DOUBLE) (the same for duration, visitors, share); as text they do not sum or sort."), "\(facts)")
        // The decimal comma and the dates stay the older hint's; nothing else is said of the file.
        #expect(facts.contains("price holds numbers written with a decimal comma"), "\(facts)")
        #expect(facts.split(separator: "\n").count == 3, "\(facts)")
        // The expression runs as it is written, also ordered by itself alone (DuckDB 2.0.1 reads a bare TRY_CAST of a CSV column in the reader, where it fails).
        let most = await tools.call(query("SELECT id, TRY_CAST(regexp_replace(visitors, '[^0-9.-]', '', 'g') AS DOUBLE) AS n FROM '\(file.path)' ORDER BY n DESC NULLS LAST LIMIT 1"))
        #expect(!most.isError && most.text.contains("39 | 5741"), "\(most.text)")
        let sum = await tools.call(query("SELECT sum(TRY_CAST(regexp_replace(fee, '[^0-9.-]', '', 'g') AS DOUBLE)) AS fees, count(TRY_CAST(regexp_replace(fee, '[^0-9.-]', '', 'g') AS DOUBLE)) AS n FROM '\(file.path)'"))
        #expect(!sum.isError && sum.text.contains("\(fees) | 35"), "\(sum.text)")
        tools.disposeRemaining()
    }
}

@Suite struct OneValueInSeveralSpellings {
    private let visits = described([("visit_id", "BIGINT"), ("status", "VARCHAR"), ("doctor", "VARCHAR")])
    private func spelled(_ column: String, _ values: [(String, Int)]) -> [AskQuirks.Seen.Spelling] { values.map { AskQuirks.Seen.Spelling(column: column, value: $0.0, rows: $0.1) } }

    @Test func aStatusWrittenInThreeWaysIsSaidWithTheKeyThatFoldsIt() {
        var seen = clean(visits, rows: 3_000)
        seen.texts[0].distinct = 6
        seen.texts[0].folded = 2
        seen.spellings = spelled("status", [("Completed", 510), ("completed", 1_773), ("COMPLETED", 254), ("cancelled", 312), ("Cancelled", 77), ("CANCELLED", 74)])
        #expect(said(visits, seen) == ["status writes the same value in several ways ('completed', 'Completed', 'COMPLETED'): compare and group by lower(status), e.g. WHERE lower(status) = 'completed'."])
        // A spelling that differs by a space at its end: lower() alone would not fold it.
        seen.texts[0].distinct = 3
        seen.spellings = spelled("status", [("open", 40), ("Open ", 12), ("closed", 30)])
        #expect(said(visits, seen) == ["status writes the same value in several ways ('open', 'Open '): compare and group by lower(trim(status)), e.g. WHERE lower(trim(status)) = 'open'."])
    }

    @Test func namesOneStrayRowAndValuesThatAreAllDifferentSayNothing() {
        var seen = clean(visits, rows: 3_000)
        // A column of names: many different values, of which some differ by a capital.
        seen.texts[1].distinct = 900
        seen.texts[1].folded = 880
        // One row of 3,000 written with a capital.
        seen.texts[0].distinct = 3
        seen.texts[0].folded = 2
        seen.spellings = spelled("status", [("open", 1_999), ("Open", 1), ("closed", 1_000)])
        #expect(said(visits, seen).isEmpty)
        // Every value in one spelling; and the closer look that did not come back.
        seen.texts[0].folded = 3
        seen.spellings = spelled("status", [("open", 1_999), ("Open", 100), ("closed", 901)])
        #expect(said(visits, seen).isEmpty)
        seen.texts[0].folded = 2
        seen.spellings = []
        #expect(said(visits, seen).isEmpty)
    }
}

@Suite @MainActor struct OneValueInSeveralSpellingsOnDuckDB {
    @Test func theSpellingsAreFoundAndTheKeyGroupsThem() async throws {
        let scratch = try QAScratch()
        let tools = try await quirkTools(scratch)
        let file = scratch.file("visits.csv"), plain = scratch.file("plain.csv")
        var text = "visit_id,status,person\n", same = text
        for row in 1...90 {
            let status = row % 3 == 0 ? "no-show" : "completed"
            text += "\(row),\(row % 10 == 0 ? status.uppercased() : row % 4 == 0 ? status.prefix(1).uppercased() + status.dropFirst() : status),\(row % 2 == 0 ? "Person" : "person") \(row)\n"
            same += "\(row),\(status),Person \(row)\n"
        }
        try Data(text.utf8).write(to: file)
        try Data(same.utf8).write(to: plain)
        let facts = await tools.columnFacts(for: [file.path])
        #expect(facts.contains("status writes the same value in several ways ('completed', 'Completed', 'COMPLETED'): compare and group by lower(status), e.g. WHERE lower(status) = 'completed'."), "\(facts)")
        #expect(facts.split(separator: "\n").count == 2, "\(facts)")
        let grouped = await tools.call(query("SELECT lower(status) AS status, count(*) AS n FROM '\(file.path)' GROUP BY ALL ORDER BY n DESC"))
        #expect(!grouped.isError && grouped.text.contains("completed | 60") && grouped.text.contains("no-show | 30") && grouped.text.contains("2 rows"), "\(grouped.text)")
        let clean = await tools.columnFacts(for: [plain.path])
        #expect(clean.split(separator: "\n").count == 1 && clean.hasPrefix("Columns of"), "\(clean)")
        tools.disposeRemaining()
    }
}

@Suite struct ANumberThatIsACode {
    private let answers = described([("resp_id", "INTEGER"), ("q1", "SMALLINT"), ("q2", "SMALLINT"), ("age", "INTEGER"), ("minutes", "DOUBLE")])
    private func code(_ value: Int, _ rows: Int) -> AskQuirks.Seen.Code { AskQuirks.Seen.Code(value: value, rows: rows) }

    @Test func aCodeBesideASmallScaleIsSaidWithTheConditionThatLeavesItOut() {
        var seen = clean(answers, rows: 1_500)
        #expect(said(answers, seen).isEmpty)
        seen.numbers[1].codes = [code(99, 89)]
        seen.numbers[1].low = 1; seen.numbers[1].high = 5; seen.numbers[1].values = 5
        #expect(said(answers, seen) == ["q1 holds 1 to 5, and 99 in 89 rows: 99 is a code (no answer, unknown), not a value: only in an average or a sum of q1 leave it out, avg(q1) FILTER (WHERE q1 <> 99); every other count takes these rows like the rest."])
        // A second column with the same code: one line for both. Two codes together.
        seen.numbers[2].codes = [code(99, 1)]
        seen.numbers[2].low = 0; seen.numbers[2].high = 10; seen.numbers[2].values = 11
        #expect(said(answers, seen) == ["q1 (1 to 5; 99 in 89 rows), q2 (0 to 10; 99 in 1 row): 99 is a code (no answer, unknown), not a value: only in an average or a sum of such a column leave it out, avg(q1) FILTER (WHERE q1 <> 99); every other count takes these rows like the rest."])
        seen.numbers[2].codes = []
        seen.numbers[1].codes = [code(98, 12), code(99, 89)]
        #expect(said(answers, seen) == ["q1 holds 1 to 5, and 98 in 12 rows, 99 in 89 rows: 98 and 99 are codes (no answer, unknown), not values: only in an average or a sum of q1 leave them out, avg(q1) FILTER (WHERE q1 NOT IN (98, 99)); every other count takes these rows like the rest."])
        // Below zero: -9 under a scale from 0, -1 under a scale from 1.
        seen.numbers[1].codes = [code(-1, 30)]
        #expect(said(answers, seen).first?.hasPrefix("q1 holds 1 to 5, and -1 in 30 rows: -1 is a code") == true)
        #expect(AskQuirks.codes(inMap: "{99=89, -9=3}") == [code(-9, 3), code(99, 89)] && AskQuirks.codes(inMap: nil).isEmpty)
    }

    @Test func aNumberAmongManyValuesOrCloseToThemIsAValue() {
        var seen = clean(answers, rows: 1_500)
        // Ages from 18 to 97, of which some are 99: a value. (The look gives the other values' range and number.)
        seen.numbers[3].codes = [code(99, 4)]
        seen.numbers[3].low = 18; seen.numbers[3].high = 97; seen.numbers[3].values = 70
        // A percentage in steps of 25 with 99 beside 100; -1, 0, 1 as a direction; two values and a 99 (no scale).
        seen.numbers[1].codes = [code(99, 40)]
        seen.numbers[1].low = 0; seen.numbers[1].high = 100; seen.numbers[1].values = 5
        seen.numbers[2].codes = [code(-1, 400)]
        seen.numbers[2].low = 0; seen.numbers[2].high = 1; seen.numbers[2].values = 2
        #expect(said(answers, seen).isEmpty)
        // Most rows hold it: whatever it is, it is no exception. An identifier is never a scale.
        seen.numbers[1] = AskQuirks.Seen.Number(name: "q1", codes: [code(99, 900)], low: 1, high: 5, values: 5)
        seen.numbers[2] = AskQuirks.Seen.Number(name: "q2")
        seen.numbers[0].codes = [code(99, 1)]
        seen.numbers[0].low = 1; seen.numbers[0].high = 9; seen.numbers[0].values = 9
        #expect(said(answers, seen).isEmpty)
        // A codebook's own column of codes lists them: 1 to 6 and 99 are all codes there.
        let book = described([("variable", "VARCHAR"), ("code", "BIGINT"), ("label", "VARCHAR")])
        var listed = clean(book, rows: 26)
        listed.numbers[0] = AskQuirks.Seen.Number(name: "code", codes: [code(99, 1)], low: 1, high: 6, values: 6)
        #expect(said(book, listed).isEmpty)
    }

    @Test func aFileNamedLikeACodebookIsSaidWithItsFolder() throws {
        #expect(AskFileFacts.codebook(among: ["codebook.csv", "questions.csv", "responses.parquet"]) == "codebook.csv")
        for name in ["data_dictionary.xlsx", "Data-Dictionary.csv", "lookup.csv", "value_labels.csv", "legend.json", "codes.tsv", "README.csv", "icd_codes.parquet"] {
            #expect(AskFileFacts.codebook(among: [name, "answers.parquet"]) == name, "\(name)")
        }
        // A text beside the data is not a table; a codebook alone explains no other file; ordinary names.
        #expect(AskFileFacts.codebook(among: ["README.txt", "codebook.pdf", "answers.parquet", "more.parquet"]) == nil)
        #expect(AskFileFacts.codebook(among: ["codebook.csv"]) == nil)
        #expect(AskFileFacts.codebook(among: ["encoded.csv", "labelsets.csv", "orders.csv", "barcodes.csv", "looking.csv"]) == nil)
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("codes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("variable,code,label\nq1,99,No answer\n".utf8).write(to: folder.appendingPathComponent("codebook.csv"))
        try Data("id,q1\n1,99\n".utf8).write(to: folder.appendingPathComponent("answers.csv"))
        let lines = AskFileFacts.facts(of: folder.path).lines
        #expect(lines.contains("\n  codebook.csv explains the codes used in the other files: read it before reporting a code as if it were a value or a name."), "\(lines)")
        try FileManager.default.removeItem(at: folder.appendingPathComponent("codebook.csv"))
        #expect(!AskFileFacts.facts(of: folder.path).lines.contains("explains the codes"))
    }
}

@Suite @MainActor struct ANumberThatIsACodeOnDuckDB {
    @Test func ninetyNineOnAScaleOfFiveIsFoundAndLeftOutOfTheAverage() async throws {
        let scratch = try QAScratch()
        let tools = try await quirkTools(scratch)
        let file = scratch.file("answers.csv"), plain = scratch.file("plain.csv")
        var text = "resp_id,satisfaction,recommend,age\n", clean = text
        for row in 1...120 {
            text += "\(row),\(row % 12 == 0 ? 99 : 1 + row % 5),\(row % 11),\(18 + row % 82)\n"
            clean += "\(row),\(1 + row % 5),\(row % 11),\(18 + row % 82)\n"
        }
        try Data(text.utf8).write(to: file)
        try Data(clean.utf8).write(to: plain)
        let facts = await tools.columnFacts(for: [file.path])
        #expect(facts.contains("satisfaction holds 1 to 5, and 99 in 10 rows: 99 is a code (no answer, unknown), not a value: only in an average or a sum of satisfaction leave it out, avg(satisfaction) FILTER (WHERE satisfaction <> 99); every other count takes these rows like the rest."), "\(facts)")
        #expect(facts.split(separator: "\n").count == 2, "\(facts)")
        let average = await tools.call(query("SELECT count(*) AS n, max(satisfaction) AS most FROM '\(file.path)' WHERE satisfaction <> 99"))
        #expect(!average.isError && average.text.contains("110 | 5"), "\(average.text)")
        // The same answers without the code (ages up to 99 among them): only the columns.
        let nothing = await tools.columnFacts(for: [plain.path])
        #expect(nothing.split(separator: "\n").count == 1 && nothing.hasPrefix("Columns of"), "\(nothing)")
        tools.disposeRemaining()
    }
}

@Suite struct DatesInTwoNotations {
    private let visits = described([("visit_id", "BIGINT"), ("day", "VARCHAR"), ("born", "VARCHAR")])

    @Test func bothNotationsAreSaidWithTheExpressionThatReadsBoth() {
        var seen = clean(visits, rows: 3_249)
        seen.texts[0].notations = ["%d.%m.%Y": 969, "%Y-%m-%d": 2_280]
        #expect(said(visits, seen) == ["day is TEXT: dates in two notations, 2,280 as year-month-day and 969 as day.month.year. "
            + "As a date: try_strptime(day, ['%Y-%m-%d', '%d.%m.%Y'])::DATE; one dateformat reads only a part of them, and as text they do not sort by date."])
        // The older hint, which saw twenty rows of one notation, leaves the column alone (it would give ONE dateformat).
        #expect(AskQuirks.owned(seen: seen) == ["day"])
        let first = ["day": ["02.01.2025", "03.01.2025", "04.01.2025"], "born": ["01.02.1980", "17.03.1975", "09.09.1981"]]
        let hint = AskTools.localNotationHint(first, source: "'x.csv'", except: AskQuirks.owned(seen: seen))
        #expect(hint?.contains("born holds dates as day.month.year") == true && hint?.contains("dateformat = '%d.%m.%Y'") == true && hint?.contains("day,") == false && hint?.contains("born, day") == false, "\(hint ?? "nil")")
        #expect(AskTools.localNotationHint(["day": first["day"]!], source: "'x.csv'", except: ["day"]) == nil)
        // Numbers with / that do not say which is the day take the order of those that do; three notations.
        seen.texts[0].notations = ["?/?/%Y": 400, "%m/%d/%Y": 600, "%d-%b-%y": 2_000, "%Y-%m-%d": 249]
        #expect(said(visits, seen).first?.contains("dates in three notations, 2,000 as day-Mon-yy, 1,000 as month/day/year and 249 as year-month-day. As a date: try_strptime(day, ['%d-%b-%y', '%m/%d/%Y', '%Y-%m-%d'])::DATE") == true, "\(said(visits, seen))")
        #expect(AskQuirks.counts(inMap: "{%Y-%m-%d=2280, %d %b %Y=969}") == ["%Y-%m-%d": 2_280, "%d %b %Y": 969] && AskQuirks.counts(inMap: nil).isEmpty)
    }

    @Test func oneNotationAStrayDateOrAnUndecidedOrderSayNothing() {
        var seen = clean(visits, rows: 3_249)
        // One notation: the older hint's (or the reader's own); nothing here, and the hint keeps the column.
        seen.texts[0].notations = ["%d.%m.%Y": 3_249]
        #expect(said(visits, seen).isEmpty && AskQuirks.owned(seen: seen).isEmpty)
        // One row in another notation; dates among much other text.
        seen.texts[0].notations = ["%d.%m.%Y": 3_248, "%Y-%m-%d": 1]
        #expect(said(visits, seen).isEmpty)
        seen.texts[0].notations = ["%d.%m.%Y": 200, "%Y-%m-%d": 300]
        #expect(said(visits, seen).isEmpty)
        // 3/4/2025 beside 2025-03-04: which of 3 and 4 is the day is not known; day first and month first in one column.
        seen.texts[0].notations = ["?/?/%Y": 1_000, "%Y-%m-%d": 2_249]
        #expect(said(visits, seen).isEmpty)
        seen.texts[0].notations = ["%d/%m/%Y": 1_000, "%m/%d/%Y": 2_249]
        #expect(said(visits, seen).isEmpty)
    }
}

@Suite @MainActor struct DatesInTwoNotationsOnDuckDB {
    @Test func aColumnThatChangesItsNotationIsReadWithBoth() async throws {
        let scratch = try QAScratch()
        let tools = try await quirkTools(scratch)
        let file = scratch.file("visits.csv"), plain = scratch.file("plain.csv")
        var text = "visit_id,day,room\n", one = text
        for row in 1...60 {
            let day = String(format: "%02d", 1 + row % 28)
            text += "\(row),\(row <= 30 ? "\(day).01.2025" : "2025-03-\(day)"),R\(row % 4)\n"
            one += "\(row),2025-03-\(day),R\(row % 4)\n"
        }
        try Data(text.utf8).write(to: file)
        try Data(one.utf8).write(to: plain)
        let facts = await tools.columnFacts(for: [file.path])
        #expect(facts.contains("day is TEXT: dates in two notations, 30 as year-month-day and 30 as day.month.year. As a date: try_strptime(day, ['%Y-%m-%d', '%d.%m.%Y'])::DATE"), "\(facts)")
        #expect(!facts.contains("dateformat =") && facts.split(separator: "\n").count == 2, "\(facts)")
        let read = await tools.call(query("SELECT min(try_strptime(day, ['%Y-%m-%d', '%d.%m.%Y'])::DATE) AS first, max(try_strptime(day, ['%Y-%m-%d', '%d.%m.%Y'])::DATE) AS last, count(try_strptime(day, ['%Y-%m-%d', '%d.%m.%Y'])) AS n FROM '\(file.path)'"))
        #expect(!read.isError && read.text.contains("2025-01-01 | 2025-03-28 | 60"), "\(read.text)")
        // One notation that DuckDB reads by itself: a DATE column, and only the columns are said.
        let nothing = await tools.columnFacts(for: [plain.path])
        #expect(nothing.split(separator: "\n").count == 1 && nothing.contains("day DATE"), "\(nothing)")
        tools.disposeRemaining()
    }
}

@Suite struct ColumnsThatAreMostlyThePlaceholder {
    private let sheet = described([("name", "VARCHAR"), ("Mon", "VARCHAR"), ("Tue", "VARCHAR"), ("Sat", "VARCHAR"), ("Sun", "VARCHAR"), ("note", "VARCHAR")])
    private func hours(_ name: String, numbers: Int) -> AskQuirks.Seen.Text { AskQuirks.Seen.Text(name: name, filled: 500, numbers: numbers, odd: numbers < 500 ? 1 : 0, example: numbers < 500 ? "-" : nil) }

    @Test func theyAreNamedWithTheOthersAndTheLineSaysWhatNullMeansWhenAdding() {
        var seen = clean(sheet, rows: 500)
        seen.texts = [AskQuirks.Seen.Text(name: "name", filled: 500, odd: 40, example: "Ada"), hours("Mon", numbers: 460), hours("Tue", numbers: 470), hours("Sat", numbers: 30), hours("Sun", numbers: 12),
                      AskQuirks.Seen.Text(name: "note", filled: 500, odd: 1, example: "-")]
        #expect(said(sheet, seen, source: "'hours.tsv'") == ["Mon, Tue, Sat, Sun are TEXT, but hold numbers, with '-' where there is none: as text they sort and compare by letters ('99' above '320'). "
            + "Read the file so that they are numbers (NULL where there is none): read_csv('hours.tsv', nullstr = '-'). Use coalesce(Mon, 0) when adding columns (Mon + NULL is NULL)."])
        // One such column alone: the line as it was.
        seen.texts = [seen.texts[0], hours("Mon", numbers: 460), hours("Tue", numbers: 500), hours("Sat", numbers: 500), hours("Sun", numbers: 500), seen.texts[5]]
        #expect(said(sheet, seen, source: "'hours.tsv'") == ["Mon is TEXT, but holds numbers, with '-' where there is none: as text it sorts and compares by letters ('99' above '320'). "
            + "Read the file so that it is a number (NULL where there is none): read_csv('hours.tsv', nullstr = '-')."])
    }

    @Test func aColumnOfThePlaceholderAloneOrOfAnotherOneIsNotNamed() {
        var seen = clean(sheet, rows: 500)
        // Sat holds another mark than the others, Sun no number at all; no column is mostly numbers: nothing is said of them.
        seen.texts = [AskQuirks.Seen.Text(name: "name", filled: 500, odd: 40, example: "Ada"), hours("Mon", numbers: 460), hours("Tue", numbers: 470),
                      AskQuirks.Seen.Text(name: "Sat", filled: 500, numbers: 30, odd: 1, example: "x"), hours("Sun", numbers: 0), AskQuirks.Seen.Text(name: "note", filled: 500, odd: 300, example: "a")]
        #expect(said(sheet, seen, source: "'hours.tsv'").first?.hasPrefix("Mon, Tue are TEXT, but hold numbers, with '-' where there is none") == true, "\(said(sheet, seen))")
        seen.texts[1] = hours("Mon", numbers: 20)
        seen.texts[2] = hours("Tue", numbers: 10)
        seen.texts[3] = hours("Sat", numbers: 30)
        #expect(said(sheet, seen).isEmpty)
    }
}

@Suite @MainActor struct ColumnsThatAreMostlyThePlaceholderOnDuckDB {
    @Test func theWeekendOfATimesheetIsNamedAndTheReadMakesItNumbers() async throws {
        let scratch = try QAScratch()
        let tools = try await quirkTools(scratch)
        let file = scratch.file("hours.tsv"), plain = scratch.file("plain.tsv")
        var text = "nr\tMon\tTue\tSat\tSun\n", numbers = text
        for row in 1...40 {
            text += "\(row)\t\(row % 9 == 0 ? "-" : "8")\t\(row % 7 == 0 ? "-" : "7.5")\t\(row % 10 == 0 ? "4" : "-")\t\(row == 13 ? "6" : "-")\n"
            numbers += "\(row)\t8\t7.5\t\(row % 10 == 0 ? 4 : 0)\t0\n"
        }
        try Data(text.utf8).write(to: file)
        try Data(numbers.utf8).write(to: plain)
        let facts = await tools.columnFacts(for: [file.path])
        #expect(facts.contains("Mon, Tue, Sat, Sun are TEXT, but hold numbers, with '-' where there is none") && facts.contains("read_csv('\(file.path)', nullstr = '-'). Use coalesce(Mon, 0) when adding columns (Mon + NULL is NULL)."), "\(facts)")
        let sum = await tools.call(query("SELECT sum(coalesce(Mon, 0) + coalesce(Tue, 0) + coalesce(Sat, 0) + coalesce(Sun, 0)) AS hours, sum(Mon + Tue + Sat + Sun) AS lost FROM read_csv('\(file.path)', nullstr = '-')"))
        #expect(!sum.isError && sum.text.contains("572.5 | NULL"), "\(sum.text)")
        // The same sheet with numbers throughout: nothing about text or NULL (its days side by side are another line's).
        let nothing = await tools.columnFacts(for: [plain.path])
        #expect(!nothing.contains("TEXT") && !nothing.contains("coalesce") && nothing.contains("Mon BIGINT"), "\(nothing)")
        tools.disposeRemaining()
    }
}
