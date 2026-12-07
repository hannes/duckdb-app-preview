// What the app says under a result before the model answers from it (evaluation).
import Assistant
import DuckDBEngine
import Foundation
import Testing
@testable import Workbench

private typealias Column = AskResultCheck.Column
private func texts(_ sql: String, _ columns: [Column], _ rows: [[String?]], summary: Bool = false) -> [String] {
    AskResultCheck.notes(sql: sql, columns: columns, rows: rows, isSummary: summary).map(\.text)
}

@Suite struct WhatAResultShowsByItself {
    @Test func anIndexOfZeroIsSaidWhenItGaveNull() {
        let columns = [Column(name: "rank", type: "INTEGER"), Column(name: "n", type: "BIGINT")]
        let said = texts("SELECT rank, length(track[0]) AS n FROM export WHERE rank = 1", columns, [["1", nil]])
        #expect(said.count == 1 && said[0].hasPrefix("Lists start at 1 in DuckDB"))
        // A value came: nothing is said. A [0] inside a string is not an index.
        #expect(texts("SELECT rank, m[0] AS n FROM t", columns, [["1", "4"]]).isEmpty)
        #expect(texts("SELECT rank, j->>'$[0]' AS n FROM t", columns, [["1", nil]]).isEmpty)
        #expect(texts("SELECT rank, track[1] AS n FROM t", columns, [["1", nil]]).isEmpty)
    }

    @Test func textThatHoldsNumbersIsNotOrderedOrMaximisedSilently() {
        let columns = [Column(name: "primaryTitle", type: "VARCHAR"), Column(name: "runtimeMinutes", type: "VARCHAR")]
        let rows: [[String?]] = [["The Sisters", "99"], ["Bors", "99"], ["A", "98"]]
        let said = texts("SELECT primaryTitle, runtimeMinutes FROM 'title.basics.tsv' WHERE runtimeMinutes != '\\N' ORDER BY runtimeMinutes DESC LIMIT 5", columns, rows)
        #expect(said.count == 1 && said[0].contains("runtimeMinutes is TEXT that holds numbers") && said[0].contains("ORDER BY TRY_CAST(runtimeMinutes AS DOUBLE)"), "\(said)")
        // A listing that is merely sorted (no LIMIT): nothing.
        #expect(texts("SELECT primaryTitle, runtimeMinutes FROM 'title.basics.tsv' ORDER BY runtimeMinutes DESC", columns, rows).isEmpty)
        // Ordered by a text column of words, or by a number column: nothing.
        #expect(texts("SELECT primaryTitle, runtimeMinutes FROM t ORDER BY primaryTitle LIMIT 5", columns, rows).isEmpty)
        #expect(texts("SELECT primaryTitle, runtimeMinutes FROM t ORDER BY runtimeMinutes DESC", [columns[0], Column(name: "runtimeMinutes", type: "BIGINT")], rows).isEmpty)
        #expect(texts("SELECT primaryTitle, TRY_CAST(runtimeMinutes AS INTEGER) AS runtimeMinutes FROM t ORDER BY 2 DESC", [columns[0], Column(name: "runtimeMinutes", type: "INTEGER")], rows).isEmpty)
        let most = texts("SELECT max(runtimeMinutes) FROM t", [Column(name: "max(runtimeMinutes)", type: "VARCHAR")], [["99"]])
        #expect(most.count == 1 && most[0].contains("max(TRY_CAST(runtimeminutes AS DOUBLE))"), "\(most)")
        let named = texts("SELECT MAX(runtimeMinutes) AS longest FROM t", [Column(name: "longest", type: "VARCHAR")], [["99"]])
        #expect(named.count == 1)
        #expect(texts("SELECT max(name) AS last FROM t", [Column(name: "last", type: "VARCHAR")], [["Zoe"]]).isEmpty)
    }

    @Test func datesKeptAsTextAreNotTheEarliestOrTheLatestByLetters() {
        let born = [Column(name: "oldest", type: "VARCHAR"), Column(name: "youngest", type: "VARCHAR")]
        let said = texts("SELECT min(dob) AS oldest, max(dob) AS youngest FROM 'patients.csv'", born, [["9/13/1981", "9/9/1981"]])
        #expect(said == ["dob is TEXT that holds dates written month/day/year: as text they are ordered by letters, not by date, so this is not the earliest date. As dates: min(try_strptime(dob, '%m/%d/%Y'))::DATE.",
                         "dob is TEXT that holds dates written month/day/year: as text they are ordered by letters, not by date, so this is not the latest date. As dates: max(try_strptime(dob, '%m/%d/%Y'))::DATE ('%d/%m/%Y' if the day comes first)."], "\(said)")
        // (The two notes have one key: a turn says the first.)
        #expect(Set(AskResultCheck.notes(sql: "SELECT min(dob) AS oldest, max(dob) AS youngest FROM t", columns: born, rows: [["9/13/1981", "9/9/1981"]]).map(\.key)) == ["textdate:dob"])
        // Ordered with a LIMIT: the same, with the ORDER BY that goes by date.
        let columns = [Column(name: "name", type: "VARCHAR"), Column(name: "start_date", type: "VARCHAR")]
        let first = texts("SELECT name, start_date FROM staff ORDER BY start_date LIMIT 3", columns, [["A", "01.02.2019"], ["B", "01.03.2012"], ["C", "02.01.2021"]])
        #expect(first == ["start_date is TEXT that holds dates written day.month.year: as text they are ordered by letters, not by date, so this is not the earliest or the latest. "
            + "As dates: ORDER BY try_strptime(start_date, '%d.%m.%Y') (NULL for what is no date: add NULLS LAST)."], "\(first)")
        #expect(AskResultCheck.dateNotation(of: ["5-Mar-81", "17-Nov-02"])?.format == "%d-%b-%y" && AskResultCheck.dateNotation(of: ["25/12/2020", "1/2/2021"])?.format == "%d/%m/%Y")
        #expect(AskResultCheck.dateNotation(of: ["03-04-2021"])?.format == "%d-%m-%Y" && AskResultCheck.dateNotation(of: ["03-04-2021"])?.other == "%m-%d-%Y")
        // Year first orders rightly as text; a DATE column, a listing without LIMIT, words, and a day above 12 on both sides say nothing.
        #expect(texts("SELECT min(dob) AS oldest, max(dob) AS youngest FROM t", born, [["1931-02-11", "2019-12-30"]]).isEmpty)
        #expect(texts("SELECT name, start_date FROM staff ORDER BY start_date LIMIT 3", columns, [["A", "2012-03-01"], ["B", "2019/02/01"]]).isEmpty)
        #expect(texts("SELECT name, start_date FROM staff ORDER BY start_date LIMIT 3", [columns[0], Column(name: "start_date", type: "DATE")], [["A", "2012-03-01"]]).isEmpty)
        #expect(texts("SELECT name, start_date FROM staff ORDER BY start_date", columns, [["A", "01.02.2019"], ["B", "01.03.2012"]]).isEmpty)
        #expect(texts("SELECT max(name) AS last FROM t", [Column(name: "last", type: "VARCHAR")], [["Zoe"]]).isEmpty)
        #expect(AskResultCheck.dateNotation(of: ["13/14/2020"]) == nil && AskResultCheck.dateNotation(of: ["9/9/1981", "n/a"]) == nil && AskResultCheck.dateNotation(of: []) == nil)
    }

    @Test func theSumOfIdentifiersIsSaid() {
        let columns = [Column(name: "venuecity", type: "VARCHAR"), Column(name: "total", type: "HUGEINT")]
        let said = texts("SELECT venuecity, SUM(venueid) AS total FROM v GROUP BY venuecity", columns, [["Chicago", "2406"]])
        #expect(said.count == 1 && said[0].hasPrefix("venueid is an identifier"))
        for name in ["id", "user_id", "userId", "l_orderkey", "ss_store_sk", "\"customer_id\""] { #expect(AskResultCheck.namesAnIdentifier(name), "\(name)") }
        for name in ["paid", "amount_paid", "bid", "price", "valid", "grid", "seats", "key"] { #expect(!AskResultCheck.namesAnIdentifier(name), "\(name)") }
        #expect(texts("SELECT sum(amount_paid) AS total FROM v", [columns[1]], [["12"]]).isEmpty)
        #expect(texts("SELECT count(venueid) AS total FROM v", [columns[1]], [["12"]]).isEmpty)
    }

    @Test func aTimeCountedSince1970IsSaidWithItsDateAndItsFunction() {
        #expect(AskResultCheck.time(1_740_787_201_827, .milliseconds) == "2025-03-01 00:00:01")
        #expect(AskResultCheck.time(951_782_400, .seconds) == "2000-02-29 00:00:00")
        #expect(AskResultCheck.time(1_741_996_228_804_000, .microseconds, dayOnly: true) == "2025-03-14")
        #expect(AskResultCheck.epochUnit(of: 1_740_787_201) == .seconds && AskResultCheck.epochUnit(of: 1_740_787_201_827_000_000) == .nanoseconds)
        #expect(AskResultCheck.epochUnit(of: 4_980) == nil && AskResultCheck.epochUnit(of: 20_232_012_892) == nil)
        let said = texts("SELECT min(ts_ms) AS min_ts, max(ts_ms) AS max_ts FROM 'readings.parquet'", [Column(name: "min_ts", type: "BIGINT"), Column(name: "max_ts", type: "BIGINT")],
                         [["1740787201827", "1741996228804"]])
        #expect(said.count == 2 && said[0].contains("milliseconds since 1970 (1740787201827 is 2025-03-01 00:00:01 UTC)") && said[0].contains("epoch_ms(min_ts)"), "\(said)")
        // Under a plain look at some rows the statement does not name the column: nothing (the note came back in answers to
        // questions that were not about time).
        #expect(texts("FROM 'readings.parquet' LIMIT 5", [Column(name: "ts_ms", type: "BIGINT")], [["1740787201827"]]).isEmpty)
        #expect(texts("SELECT ts_ms, value FROM 'readings.parquet' LIMIT 5", [Column(name: "ts_ms", type: "BIGINT")], [["1740787201827"]]).count == 1)
        // A number of that size in a column whose name says nothing about time: nothing.
        #expect(texts("SELECT phone FROM t", [Column(name: "phone", type: "BIGINT")], [["1740787201"]]).isEmpty)
        // In a SUMMARIZE: from the minimum and the maximum.
        let summary = [Column(name: "column_name", type: "VARCHAR"), Column(name: "column_type", type: "VARCHAR"), Column(name: "min", type: "VARCHAR"), Column(name: "max", type: "VARCHAR")]
        let rows: [[String?]] = [["device_id", "VARCHAR", "dev-01", "dev-12"], ["ts_ms", "BIGINT", "1740787201827", "1741996228804"], ["value", "DOUBLE", "1.5", "99.0"]]
        let found = texts("SELECT column_name, column_type, min, max FROM (SUMMARIZE FROM 'readings.parquet')", summary, rows, summary: true)
        #expect(found.count == 1 && found[0].contains("ts_ms is a time counted in milliseconds since 1970 (2025-03-01 00:00:01 to 2025-03-14 23:50:28 UTC here)") && found[0].contains("epoch_ms(ts_ms)"), "\(found)")
    }

    @Test func aNumberThatIsCastToATimeGetsTheFunction() {
        let advice = AskAdvice.words(error: "Conversion Error: Unimplemented type for cast (BIGINT -> TIMESTAMP) when casting from source column ts_ms\n\nLINE 1: SELECT ts_ms::TIMESTAMP", sql: "SELECT ts_ms::TIMESTAMP FROM t")
        #expect(advice?.contains("epoch_ms(ts_ms)") == true, "\(advice ?? "nil")")
    }
}

@Suite @MainActor struct WhatAResultShowsByItselfOnDuckDB {
    @Test func theNoteStandsUnderTheResultOnceATurn() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let instance = try #require(window.instance)
        let file = scratch.file("titles.tsv")
        try Data("title\truntime\nA\t320\nB\t99\nC\t\\N\nD\t45\n".utf8).write(to: file)
        let tools = AskTools(instance: instance, session: try instance.newSession(), syntax: window.engine.syntax, policy: AskPolicy.policy(from: .standard), knowledge: nil)
        func run(_ sql: String) -> ToolCall { ToolCall(id: UUID().uuidString, name: ToolName.runQuery, arguments: ["sql": sql]) }
        let first = await tools.call(run("SELECT title, runtime FROM '\(file.path)' WHERE runtime != '\\N' ORDER BY runtime DESC LIMIT 2"))
        #expect(!first.isError && first.text.contains("B | 99") && first.text.contains("\nNote: runtime is TEXT that holds numbers"), "\(first.text)")
        let again = await tools.call(run("SELECT title, runtime FROM '\(file.path)' WHERE runtime != '\\N' ORDER BY runtime DESC LIMIT 3"))
        #expect(!again.isError && !again.text.contains("Note:"), "\(again.text)")
        let right = await tools.call(run("SELECT title, runtime FROM '\(file.path)' ORDER BY TRY_CAST(runtime AS DOUBLE) DESC NULLS LAST LIMIT 1"))
        #expect(!right.isError && right.text.contains("A | 320") && !right.text.contains("Note:"), "\(right.text)")
        // DuckDB 2.0.1: a TRY_CAST of a CSV column that is used nowhere else fails in the reader. The words under it give the reader's option, which works.
        let pushed = await tools.call(run("SELECT title, TRY_CAST(runtime AS DOUBLE) AS minutes FROM '\(file.path)' ORDER BY minutes DESC NULLS LAST LIMIT 1"))
        if pushed.isError {
            #expect(pushed.text.contains("read_csv('\(file.path)', nullstr = '\\N')"), "\(pushed.text)")
        }
        let read = await tools.call(run("SELECT title, runtime FROM read_csv('\(file.path)', nullstr = '\\N') ORDER BY runtime DESC NULLS LAST LIMIT 1"))
        #expect(!read.isError && read.text.contains("A | 320") && read.text.contains("runtime (BIGINT)") && !read.text.contains("Note:"), "\(read.text)")
        // Dates written month/day/year, kept as text (JSON does not read them as dates): the oldest by letters is not the oldest.
        let people = scratch.file("people.jsonl")
        try Data("{\"name\": \"A\", \"dob\": \"9/9/1981\"}\n{\"name\": \"B\", \"dob\": \"10/2/1975\"}\n{\"name\": \"C\", \"dob\": \"12/30/1990\"}\n".utf8).write(to: people)
        let oldest = await tools.call(run("SELECT min(dob) AS oldest FROM '\(people.path)'"))
        #expect(!oldest.isError && oldest.text.contains("10/2/1975") && oldest.text.contains("\nNote: dob is TEXT that holds dates written month/day/year") && oldest.text.contains("min(try_strptime(dob, '%m/%d/%Y'))::DATE"), "\(oldest.text)")
        let youngest = await tools.call(run("SELECT max(try_strptime(dob, '%m/%d/%Y'))::DATE AS youngest FROM '\(people.path)'"))
        #expect(!youngest.isError && youngest.text.contains("1990-12-30") && !youngest.text.contains("Note:"), "\(youngest.text)")
        let zero = await tools.call(run("SELECT [10, 20, 30][0] AS first"))
        #expect(!zero.isError && zero.text.contains("\nNote: Lists start at 1 in DuckDB"), "\(zero.text)")
        tools.disposeRemaining()
    }
}
