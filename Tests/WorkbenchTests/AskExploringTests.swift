// The model's instrument on DuckDB itself, for exploring files: a folder is listed and
// grouped with glob, sizes come without reading, one file is described, a refused statement
// comes back with DuckDB's error class and the line it points at, and file contents are
// only read whole when the file is small and named exactly. And the conversation carries
// what the model ran and read into the next question.
import Assistant
import DuckDBEngine
import Foundation
import Testing
@testable import Workbench

@MainActor
private func exploring(_ scratch: QAScratch) async throws -> (tools: AskTools, folder: URL) {
    let window = try await scratch.window()
    let instance = try #require(window.instance)
    let folder = scratch.file("weather data files")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for day in 1...12 {
        try Data("mmsi,ts,speed\n\(1000 + day),2025-07-\(String(format: "%02d", day)) 00:00:00,\(day).5\n\(2000 + day),2025-07-\(String(format: "%02d", day)) 00:01:00,3.0\n".utf8)
            .write(to: folder.appendingPathComponent("ais-2025-07-\(String(format: "%02d", day)).csv"))
    }
    try Data("notes about the data\n".utf8).write(to: folder.appendingPathComponent("README.txt"))
    try Data(count: Int(AskPeek.maxBytes) + 10).write(to: folder.appendingPathComponent("big.log"))
    var policy = AskPolicy.policy(from: .standard)
    // (No limits that the machine's load could reach: a test here failed at load 15, where a DESCRIBE took longer than three seconds.)
    policy.timeBudget = 600
    let tools = AskTools(instance: instance, session: try instance.newSession(), syntax: window.engine.syntax, policy: policy, knowledge: nil)
    tools.factSeconds = 600
    tools.adviceSeconds = 600
    return (tools, folder)
}

private func run(_ sql: String) -> ToolCall { ToolCall(id: UUID().uuidString, name: ToolName.runQuery, arguments: ["sql": sql]) }

@Suite @MainActor struct ExploringFilesWithDuckDB {
    @Test func aFolderIsFoundByAnApproximateNameListedAndGrouped() async throws {
        let scratch = try QAScratch()
        let (tools, folder) = try await exploring(scratch)
        let parent = folder.deletingLastPathComponent().path
        let grouped = await tools.call(run("SELECT regexp_replace(parse_filename(file), '[0-9]+', '#', 'g') AS kind, count(*) AS files, min(file) AS first_file FROM glob('\(parent)/*weather*data*/*') GROUP BY ALL ORDER BY files DESC"))
        #expect(!grouped.isError && grouped.text.hasPrefix("Result r1: 3 rows."))
        #expect(grouped.text.contains("ais-#-#-#.csv | 12 | "))
        // Sizes without reading anything.
        let sizes = await tools.call(run("SELECT parse_filename(filename) AS name, size FROM read_blob('\(folder.path)/*') ORDER BY size DESC LIMIT 2"))
        #expect(!sizes.isError && sizes.text.contains("big.log | \(AskPeek.maxBytes + 10)"))
        let columns = await tools.call(run("DESCRIBE FROM '\(folder.path)/ais-2025-07-01.csv'"))
        #expect(!columns.isError && columns.text.contains("mmsi | BIGINT") && columns.text.contains("ts | TIMESTAMP"))
        let ships = await tools.call(run("SELECT count(DISTINCT mmsi) AS ships FROM read_csv('\(folder.path)/ais-*.csv')"))
        #expect(ships.text.hasSuffix("24"))
        tools.disposeRemaining()
    }

    /// read_blob on an arbitrary file can be expensive, and the model often takes it as a first step.
    /// A data file opened as one blob or text to look at it is not read: the answer is what the app sees of
    /// the file and the call that reads it. Metadata alone, and a small text file, run as before.
    @Test func aDataFileIsNotReadWholeToLookAtIt() async throws {
        let scratch = try QAScratch()
        let (tools, folder) = try await exploring(scratch)
        let csv = "\(folder.path)/ais-2025-07-01.csv"
        for sql in ["SELECT * FROM read_blob('\(csv)')", "SELECT content FROM read_text('\(csv)')", "FROM read_text('\(csv)')", "select filename, content from read_blob( '\(csv)' ) limit 1"] {
            let refused = await tools.call(run(sql))
            #expect(refused.isError && refused.resultID == nil && refused.text.hasPrefix("Not run: this would read the whole file as one value"), "\(sql): \(refused.text)")
            #expect(refused.text.contains("CSV") && refused.text.contains("FROM '\(csv)' LIMIT 5") && refused.text.contains("DESCRIBE FROM '\(csv)'"), "\(refused.text)")
        }
        // What it was told to do instead works, and so does asking for the metadata only.
        #expect(await !tools.call(run("FROM '\(csv)' LIMIT 5")).isError)
        let meta = await tools.call(run("SELECT parse_filename(filename) AS name, size, last_modified FROM read_blob('\(csv)')"))
        #expect(!meta.isError && meta.text.contains("ais-2025-07-01.csv"), "\(meta.text)")
        #expect(await !tools.call(run("SELECT content FROM read_text('\(folder.path)/README.txt')")).isError)
        tools.disposeRemaining()

        // The facts: by the name, by the first bytes when the name says nothing, a folder grouped, something that is no data.
        let facts = AskFileFacts.facts(of: csv)
        #expect(facts.kind == .csv && facts.compression == nil && facts.bytes > 0 && facts.isDataFormat)
        #expect(AskFileFacts.kind(ofName: "ais-2025-06-30.csv.zst") == (.csv, "zstd") && AskFileFacts.kind(ofName: "a.tar.gz").kind == .archive && AskFileFacts.kind(ofName: "trips.duckdb").kind == .database)
        let bare = scratch.file("no-extension")
        try Data("PAR1 and then whatever".utf8).write(to: bare)
        #expect(AskFileFacts.facts(of: bare.path).kind == .parquet)
        let listing = AskFileFacts.facts(of: folder.path)
        #expect(listing.kind == .folder && listing.fileCount == 14 && listing.groups.first?.pattern == "ais-#-#-#.csv" && listing.groups.first?.count == 12)
        #expect(listing.lines.contains("12 files ais-#-#-#.csv") && listing.lines.contains("Read with:"), "\(listing.lines)")
        let block = AskFileFacts.block(for: [csv, folder.path + "/nope.csv"])
        #expect(block.hasPrefix("Files (looked at by the app") && block.contains("there is no such file"))
        // A question that names a file gets the block with it.
        // (A path with spaces in it has to be in quotes to be recognised; one without is found bare.)
        let named = AskFileFacts.paths(in: "what is in \"\(csv)\"? and in '\(folder.path)', and \(bare.path)?", home: "/nowhere")
        #expect(named == [csv, folder.path, bare.path], "\(named)")
    }

    @Test func wordsWithASlashInThemAndTheFoldersOfTheSystemAreNoPathsOfAQuestion() throws {
        // A slash inside a word is no beginning of a path: these are /var, /dev, /tmp and /Users, which are all there.
        #expect(AskFileFacts.paths(in: "the mean/var per prod/dev, and/or by TCP/tmp and orders/Users?") == [])
        // Named plainly, the folders of the system are still not looked into, and nothing below /dev is.
        #expect(AskFileFacts.paths(in: "what is in /var and in /dev/zero and in / and (/Users)?") == [])
        // Another person's home is not this one's.
        let scratch = try QAScratch()
        try Data("a\n1\n".utf8).write(to: scratch.file("home/x.csv"))
        let home = scratch.file("home").path
        #expect(AskFileFacts.paths(in: "see ~home/x.csv and ~x.csv", home: scratch.directory.path + "/") == [])
        // What is a path stays one: at the beginning, after a space, in parentheses, after an equals sign.
        #expect(AskFileFacts.paths(in: "~/x.csv and (\(home)/x.csv) path=\(home)", home: home) == [home + "/x.csv", home])
    }

    @Test func oneFileWrittenInSeveralWaysIsOnePath() throws {
        let scratch = try QAScratch()
        try Data("a\n1\n".utf8).write(to: scratch.file("home/x.csv"))
        let home = scratch.file("home").path
        #expect(AskFileFacts.paths(in: "\(home)/x.csv, \(home)/./x.csv, \(home)//x.csv and \(home)/../home/x.csv, ~/x.csv", home: home) == [home + "/x.csv"])
        #expect(AskFileFacts.paths(in: "'\(home)/' and '\(home)' and ~/", home: home) == [home])
    }

    @Test func fileContentsAreReadWholeOnlyWhenSmall() async throws {
        let scratch = try QAScratch()
        let (tools, folder) = try await exploring(scratch)
        let small = await tools.call(run("SELECT content FROM read_text('\(folder.path)/README.txt')"))
        #expect(!small.isError && small.text.contains("notes about the data"))
        // The engine refuses a larger file before it reads it, by name and size.
        let large = await tools.call(run("SELECT content FROM read_text('\(folder.path)/big.log')"))
        #expect(large.isError && large.text.contains("big.log"))
        let all = await tools.call(run("SELECT * FROM read_blob('\(folder.path)/*')"))
        #expect(all.isError && all.text.contains("big.log"))
        // Without the content it is a listing.
        let listing = await tools.call(run("SELECT count(*) AS files, sum(size) AS bytes FROM read_blob('\(folder.path)/*')"))
        #expect(!listing.isError && listing.text.contains("14 | "))
        tools.disposeRemaining()
    }

    @Test func whatWouldChangeSomethingIsRefusedByDuckDBAndKeptForARunButton() async throws {
        let scratch = try QAScratch()
        let (tools, folder) = try await exploring(scratch)
        let out = folder.appendingPathComponent("copy.csv").path
        for (number, sql) in ["CREATE TABLE t AS SELECT 1 AS x", "COPY (SELECT 1) TO '\(out)'", "WITH gone AS (DELETE FROM nothing RETURNING *) SELECT * FROM gone",
                              "ATTACH '\(folder.path)/other.duckdb' AS other", "SET threads = 1", "INSTALL spatial"].enumerated() {
            let call = ToolCall(id: "c\(number)", name: ToolName.runQuery, arguments: ["sql": sql])
            let result = await tools.call(call)
            #expect(result.isError && result.text.contains("NOT been run"), "\(sql): \(result.text)")
            // (Kept as it was run: the bare SELECT * FROM after the WITH in its FROM-first form, AskIdiom.swift.)
            #expect(tools.takeRefused("c\(number)") == sql.replacingOccurrences(of: "SELECT * FROM gone", with: "FROM gone"), "\(sql)")
            #expect(tools.takeRefused("c\(number)") == nil)
        }
        #expect(!FileManager.default.fileExists(atPath: out) && !FileManager.default.fileExists(atPath: folder.path + "/other.duckdb"))
        let tables = await tools.call(run("SELECT count(*) FROM duckdb_tables() WHERE table_name = 't'"))
        #expect(tables.text.hasSuffix("\n0"))
        // A query has the row cap around it, and says when there is more.
        let many = await tools.call(run("SELECT * FROM range(100000) t(i) ORDER BY i"))
        #expect(many.text.hasPrefix("Result r2: the first \(tools.policy.rowLimit) rows (there are more).") && tools.rows("r2")?.isCut == true)
        tools.disposeRemaining()
    }

    /// evaluation: a path was cut at 80 characters like any text, and the model made up the rest of the name.
    @Test func aPathIsShownWholeAndFromTheHomeFolder() async throws {
        let scratch = try QAScratch()
        let (tools, folder) = try await exploring(scratch)
        let deep = folder.appendingPathComponent("a folder with quite a long name for exports of the year 2025/and another level below it")
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        try Data("a,b\n1,2\n".utf8).write(to: deep.appendingPathComponent("the-file-with-the-data-2025-07-01.csv"))
        let whole = await tools.call(run("FROM glob('\(deep.path)/*')"))
        #expect(!whole.isError && whole.text.contains(deep.path + "/the-file-with-the-data-2025-07-01.csv") && !whole.text.contains("…"))
        // Under the home folder it reads as DuckDB takes it back: ~/...
        tools.homeDirectory = folder.path
        let short = await tools.call(run("SELECT file, repeat('x', 200) AS long_text FROM glob('\(deep.path)/*')"))
        #expect(short.text.contains("~/a folder with quite a long name for exports of the year 2025/and another level below it/the-file-with-the-data-2025-07-01.csv | "))
        #expect(!short.text.contains(folder.path))
        // Other text is still cut.
        #expect(short.text.contains(String(repeating: "x", count: 80) + "…"))
        #expect(tools.shownCell(folder.path + "x/y") == folder.path + "x/y" && tools.shownCell(folder.path) == folder.path)
        tools.disposeRemaining()
    }

    /// evaluation: `read_csv_gz(...)` came back as "would change something" and was offered with a Run button.
    @Test func aTableFunctionThatDoesNotExistIsSaidToNotExist() async throws {
        let scratch = try QAScratch()
        let (tools, folder) = try await exploring(scratch)
        let call = ToolCall(id: "c1", name: ToolName.runQuery, arguments: ["sql": "SELECT count(*) FROM read_csv_gz('\(folder.path)/ais-2025-07-01.csv')"])
        let result = await tools.call(call)
        #expect(result.isError && result.text.hasPrefix("Catalog Error: Table Function with name read_csv_gz does not exist!"), "\(result.text)")
        #expect(result.text.contains("read_csv") && !result.text.contains("NOT been run"))
        #expect(tools.takeRefused("c1") == nil)
        // A function that exists and writes is still a refusal with a Run button.
        let writes = ToolCall(id: "c2", name: ToolName.runQuery, arguments: ["sql": "CREATE TABLE t AS SELECT 1 AS x"])
        #expect((await tools.call(writes)).text.contains("NOT been run") && tools.takeRefused("c2") != nil)
        tools.disposeRemaining()
    }

    /// an evaluation run, the turns that stopped without an answer: the same mistake written again and again. The error now
    /// comes with the one thing to change, in the person's own names.
    @Test func anErrorThatIsMadeAgainAndAgainComesWithTheOneThingToChange() async throws {
        let scratch = try QAScratch()
        let (tools, folder) = try await exploring(scratch)
        let invoices = folder.appendingPathComponent("invoices.csv").path
        try Data("Invoice No;Customer;Date;Amount (EUR)\nINV-1;a;01.01.1996;116.560,95\nINV-2;b;02.01.1996;40.992,75\nINV-3;c;03.01.1996;1.110,18\n".utf8).write(to: URL(fileURLWithPath: invoices))
        let orders = folder.appendingPathComponent("orders.json").path
        try Data("""
            {"id": 1, "customer": {"name": "a", "nation": "PERU"}, "items": [{"price": 10.0, "shipmode": "RAIL"}, {"price": 5.0, "shipmode": "AIR"}], "tags": ["x", "y"]}
            {"id": 2, "customer": {"name": "b", "nation": "CHILE"}, "items": [{"price": 7.0, "shipmode": "RAIL"}], "tags": ["x"]}

            """.utf8).write(to: URL(fileURLWithPath: orders))
        func failure(_ sql: String) async -> String {
            let result = await tools.call(run(sql))
            #expect(result.isError, "\(sql): \(result.text)")
            return result.text
        }
        // A column with a space and a sign, written without quotes: DuckDB takes it for a function.
        var text = await failure("SELECT sum(CAST(Amount (EUR) AS DOUBLE)) FROM '\(invoices)'")
        #expect(text.contains("Scalar Function with name amount does not exist") && text.hasSuffix("A name with a space or a sign in it must stand in double quotes: \"Amount (EUR)\"."), "\(text)")
        // A number with a decimal comma: the expression that makes it one, and the reader's options.
        text = await failure("SELECT sum(\"Amount (EUR)\"::DOUBLE) FROM '\(invoices)'")
        #expect(text.contains("'116.560,95' is a number written with a decimal comma and points between the thousands. As a number: replace(replace(\"Amount (EUR)\", '.', ''), ',', '.')::DOUBLE."), "\(text)")
        #expect(text.contains("read_csv('\(invoices)', decimal_separator = ',', thousands = '.')"), "\(text)")
        // Both are true of DuckDB: the statements they give run.
        guard case let sum = await tools.call(run("SELECT sum(replace(replace(\"Amount (EUR)\", '.', ''), ',', '.')::DOUBLE) AS total FROM '\(invoices)'")), !sum.isError else { Issue.record("the expression fails"); return }
        #expect(sum.text.contains("158663.88"), "\(sum.text)")
        let read = await tools.call(run("SELECT sum(\"Amount (EUR)\") AS total FROM read_csv('\(invoices)', decimal_separator = ',', thousands = '.')"))
        #expect(!read.isError && read.text.contains("158663.88"), "\(read.text)")
        // A field asked of a list of structs, and a field that is inside a struct column.
        text = await failure("SELECT items.shipmode, sum(items.price) FROM '\(orders)' GROUP BY ALL")
        #expect(text.contains("items is a LIST of structs: a field cannot be taken from the list itself.") && text.contains("FROM (SELECT unnest(items) AS e FROM <the same source>)"), "\(text)")
        let unnested = await tools.call(run("SELECT e.shipmode, sum(e.price) AS revenue FROM (SELECT unnest(items) AS e FROM '\(orders)') GROUP BY ALL ORDER BY ALL"))
        #expect(!unnested.isError && unnested.text.contains("RAIL | 17.0"), "\(unnested.text)")
        text = await failure("SELECT nation, count(*) FROM '\(orders)' GROUP BY ALL")
        #expect(text.hasSuffix("nation is not a column of its own: it is a field inside the column customer. Write customer.nation."), "\(text)")
        text = await failure("SELECT shipmode FROM '\(orders)'")
        #expect(text.contains("it is a field of the structs in the list items. One row per element: SELECT e.shipmode FROM (SELECT unnest(items) AS e FROM <the same source>)."), "\(text)")
        // UNNEST where DuckDB does not take it.
        text = await failure("SELECT tag, count(*) FROM (SELECT id, tags FROM '\(orders)') UNNEST(tags) AS tag GROUP BY tag")
        #expect(text.contains("unnest is written in the SELECT list and gives one row per element"), "\(text)")
        // Dates and empty text.
        text = await failure("SELECT strptime(x, '%m/%d/%Y') FROM (VALUES ('3/8/1971'), ('')) t(x)")
        #expect(text.contains("Use try_strptime with the same arguments: it gives NULL for the values that do not parse (here: empty text)"), "\(text)")
        text = await failure("SELECT x::DATE FROM (VALUES ('3/8/1971')) t(x)")
        #expect(text.contains("is a date written with slashes: try_strptime("), "\(text)")
        // An error of another kind gets nothing added.
        text = await failure("SELECT nothing_here FROM '\(orders)'")
        #expect(!text.contains("double quotes") && !text.contains("unnest"), "\(text)")
        // A nested type that is cut keeps its end: a list is seen to be one.
        #expect(AskAdvice.cut("STRUCT(part BIGINT, qty BIGINT, price DOUBLE, discount DOUBLE, shipmode VARCHAR)[]", to: 28) == "STRUCT(part BIGINT, qty BIGI…)[]")
        #expect(AskAdvice.cut("a long text that is no type at all", to: 10) == "a long tex…" && AskAdvice.cut("short", to: 10) == "short")
        #expect(AskAdvice.fields(ofStruct: "STRUCT(a BIGINT, \"b c\" VARCHAR, d STRUCT(e INTEGER, f INTEGER))[]") == ["a", "b c", "d"])
        tools.disposeRemaining()
    }

    /// Build 17: "what's in ~/lego ?" (a folder of small CSVs, each a table of its own) was answered from one file, with the
    /// question whether to show the others. And evaluation: the amounts of a folder of invoices stayed text, because
    /// the line about the decimal comma came only for a file that was named.
    @Test func aFolderOfSeveralTablesIsSaidWholeAndASeriesWithItsNotation() async throws {
        let scratch = try QAScratch()
        let (tools, _) = try await exploring(scratch)
        let lego = scratch.file("lego")
        try FileManager.default.createDirectory(at: lego, withIntermediateDirectories: true)
        try Data("id,name,rgb\n1,Black,05131D\n2,Blue,0055BF\n".utf8).write(to: lego.appendingPathComponent("colors.csv"))
        try Data("set_num,name,year,theme_id\n001-1,Gears,1965,1\n".utf8).write(to: lego.appendingPathComponent("sets.csv"))
        try Data("id,name,parent_id\n1,Technic,\n2,Arctic,1\n3,City,\n".utf8).write(to: lego.appendingPathComponent("themes.csv"))
        let facts = AskFileFacts.facts(of: lego.path)
        #expect(facts.dataGroups.count == 3)
        let lines = facts.lines
        #expect(lines.contains("3 different data files, each a table of its own") && lines.contains("say what each one holds, not only one of them"), "\(lines)")
        #expect(!lines.contains("The first look in ONE statement"), "\(lines)")
        // The statement the facts give for the rows of every file runs, and counts each.
        let all = "SELECT filename, count(*) AS rows FROM read_csv('\(lego.path)/*.csv', union_by_name = true, all_varchar = true, filename = true) GROUP BY ALL ORDER BY ALL"
        #expect(lines.contains(all), "\(lines)")
        let counted = await tools.call(run(all))
        #expect(!counted.isError && counted.text.contains("colors.csv | 2") && counted.text.contains("sets.csv | 1") && counted.text.contains("themes.csv | 3"), "\(counted.text)")
        // The columns of every file go along with a question that names the folder.
        let columns = await tools.columnFacts(for: [lego.path])
        // (Before them: that they are separate tables, which no pattern reads as one. AskTablesTests.swift.)
        #expect(columns.components(separatedBy: "\n").count == 4 && columns.hasPrefix("colors.csv, sets.csv and themes.csv have different columns: they are separate tables."), "\(columns)")
        #expect(columns.contains("colors.csv (use these names exactly): id BIGINT, name VARCHAR, rgb VARCHAR") && columns.contains("sets.csv (use these names exactly): set_num VARCHAR")
                && columns.contains("themes.csv (use these names exactly): id BIGINT, name VARCHAR, parent_id BIGINT"), "\(columns)")

        // A series of files of one kind: the columns of the first, said for all, and the notation with the pattern that reads them.
        let invoices = scratch.file("invoices")
        try FileManager.default.createDirectory(at: invoices, withIntermediateDirectories: true)
        for month in 1...3 {
            try Data("Invoice No;Customer;Date;Amount (EUR)\nINV-\(month)1;a;01.0\(month).1996;116.560,95\nINV-\(month)2;b;02.0\(month).1996;40.992,75\nINV-\(month)3;c;03.0\(month).1996;1.110,18\n".utf8)
                .write(to: invoices.appendingPathComponent("invoices-1996-0\(month).csv"))
        }
        let series = await tools.columnFacts(for: [invoices.path])
        #expect(series.contains("invoices-1996-01.csv (the first of 3 files invoices-*-*.csv; all of them: FROM '") && series.contains("\"Amount (EUR)\" VARCHAR"), "\(series)")
        #expect(series.contains("\"Amount (EUR)\" holds numbers written with a decimal comma (116.560,95)") && series.contains("/invoices-*-*.csv', decimal_separator = ',', thousands = '.'"), "\(series)")
        #expect(AskFileFacts.facts(of: invoices.path).lines.contains("The first look in ONE statement"))
        // A text file beside the data is not what the folder is read with.
        try Data("notes\n".utf8).write(to: invoices.appendingPathComponent("zz-readme.txt"))
        try Data("more notes\n".utf8).write(to: invoices.appendingPathComponent("zz-notes.txt"))
        let withNotes = AskFileFacts.facts(of: invoices.path).lines
        #expect(withNotes.contains("all of that kind: FROM '\(invoices.path)/invoices-*-*.csv'") && !withNotes.contains("FROM '\(invoices.path)/zz-"), "\(withNotes)")
        tools.disposeRemaining()
    }

    /// evaluation: a count over fourteen day files was stopped at the time limit and then run file by file.
    @Test func whatWasStoppedAtTheTimeLimitIsNotGoneThroughFileByFile() async throws {
        let scratch = try QAScratch()
        let (_, folder) = try await exploring(scratch)
        let window = try await scratch.window()
        let instance = try #require(window.instance)
        // (No real time limit here: under load a short one stopped the small reads too. That a stop is noted is one line of `query`.)
        let tools = AskTools(instance: instance, session: try instance.newSession(), syntax: window.engine.syntax, policy: AskPolicy.policy(from: .standard), knowledge: nil)
        func day(_ number: Int) -> String { "\(folder.path)/ais-2025-07-\(String(format: "%02d", number)).csv" }
        // Before anything was stopped, files are read one after the other as the model likes.
        for number in 1...3 { #expect(!(await tools.call(run("SELECT count(*) FROM '\(day(number))'"))).isError) }
        tools.noteStopped("SELECT count(*) FROM '\(folder.path)/ais-*.csv'")
        // After the stop: two files for a sample (and the same file again), not a third.
        #expect(!(await tools.call(run("SELECT count(*) FROM '\(day(4))'"))).isError)
        #expect(!(await tools.call(run("SELECT count(*) AS n FROM read_csv('\(day(5))')"))).isError)
        #expect(!(await tools.call(run("SELECT max(speed) FROM '\(day(4))'"))).isError)
        let third = await tools.call(run("SELECT count(*) FROM '\(day(6))'"))
        #expect(third.isError && third.text.hasPrefix("Not run: this is the read that was stopped at the time limit, one file at a time (ais-2025-07-06.csv after ais-2025-07-04.csv and ais-2025-07-05.csv)."), "\(third.text)")
        // A file the stopped pattern does not cover is read as ever.
        #expect(!(await tools.call(run("SELECT content FROM read_text('\(folder.path)/README.txt')"))).isError)
        tools.disposeRemaining()
    }

    /// evaluation: after the stop of a count over fourteen day files the model counted single files until the guard
    /// stopped it (eight statements). The app counts one file itself, says what that makes for all, and no other is read.
    @Test func aStoppedCountOfManyFilesComesWithTheCountOfOneAndAnEstimate() async throws {
        let scratch = try QAScratch()
        let (tools, folder) = try await exploring(scratch)
        let all = "SELECT SUM(n) AS total FROM (SELECT count(*) AS n FROM '\(folder.path)/ais-*.csv')"
        // (No real time limit here: what the stop does is called as `query` calls it.)
        tools.noteStopped(all)
        let words = try #require(await tools.sampleWords(after: all))
        #expect(words.hasPrefix("Counted for you instead, ONE file: ais-2025-07-01.csv (1 KB) has 2 rows. The statement reads 12 such files"), "\(words)")
        #expect(words.contains("about 24 rows in all") && words.contains("ESTIMATE"), "\(words)")
        func day(_ number: Int) -> String { "\(folder.path)/ais-2025-07-\(String(format: "%02d", number)).csv" }
        // The file that was counted may be read again; another one is not.
        #expect(!(await tools.call(run("SELECT max(speed) FROM '\(day(1))'"))).isError)
        let second = await tools.call(run("SELECT count(*) FROM '\(day(2))'"))
        #expect(second.isError && second.text.hasPrefix("Not run: this is the read that was stopped at the time limit, one file at a time (ais-2025-07-02.csv after ais-2025-07-01.csv)."), "\(second.text)")
        // A statement that is no bare count, or that reads one file, gets no sample.
        #expect(await tools.sampleWords(after: "SELECT mmsi, count(*) FROM '\(folder.path)/ais-*.csv' GROUP BY mmsi") == nil)
        #expect(await tools.sampleWords(after: "SELECT count(*) FROM '\(day(3))'") == nil)
        tools.disposeRemaining()
    }

    /// evaluation: glob('folder/*') on hive-partitioned data lists nothing, and the model said the folder was empty.
    @Test func aListingThatFindsNothingSaysWhatIsThere() async throws {
        let scratch = try QAScratch()
        let (tools, folder) = try await exploring(scratch)
        let hive = folder.appendingPathComponent("shipments")
        for year in [2023, 2024] {
            let part = hive.appendingPathComponent("year=\(year)/month=1")
            try FileManager.default.createDirectory(at: part, withIntermediateDirectories: true)
            try Data("a,b\n1,2\n".utf8).write(to: part.appendingPathComponent("data_0.csv"))
        }
        let nothing = await tools.call(run("FROM glob('\(hive.path)/*')"))
        #expect(!nothing.isError && nothing.text.hasPrefix("Result r1: 0 rows."))
        #expect(nothing.text.contains("has no files of its own, but 2 folders: year=2023/, year=2024/") && nothing.text.contains("glob('\(hive.path)/**')"), "\(nothing.text)")
        let below = await tools.call(run("SELECT count(*) AS n FROM glob('\(hive.path)/**')"))
        #expect(below.text.hasSuffix("\n2"))
        // A name that was guessed: the names that exist beside it.
        let guessed = await tools.call(run("FROM '\(folder.path)/ais-2025-07-02-01.csv' LIMIT 1"))
        #expect(guessed.isError && guessed.text.hasPrefix("IO Error: No files found") && guessed.text.contains("ais-2025-07-01.csv, ais-2025-07-02.csv"), "\(guessed.text)")
        let noFolder = await tools.call(run("FROM glob('\(folder.path)/exports/2025/*.csv')"))
        #expect(noFolder.text.contains("There is no \(folder.path)/exports.") && noFolder.text.contains("README.txt"), "\(noFolder.text)")
        // A query whose filter leaves no rows is not a listing: nothing is added.
        let filtered = await tools.call(run("SELECT * FROM '\(folder.path)/ais-2025-07-01.csv' WHERE speed > 1000"))
        #expect(!filtered.isError && !filtered.text.contains("folder"))
        #expect(AskListingHint.paths(in: "SELECT 'it''s' , x FROM read_csv('~/a b/*.csv') WHERE y = 'DE'") == ["~/a b/*.csv"])
        tools.disposeRemaining()
    }

    /// evaluation: a folder of folders was "7 subfolders and no files. Would you like me to list them?".
    @Test func aFolderOfFoldersSaysWhatIsBelowAndHowToReadIt() async throws {
        let scratch = try QAScratch()
        let (_, folder) = try await exploring(scratch)
        let hive = folder.appendingPathComponent("shipments")
        for year in [2023, 2024] {
            for month in [1, 2] {
                let part = hive.appendingPathComponent("year=\(year)/month=\(month)")
                try FileManager.default.createDirectory(at: part, withIntermediateDirectories: true)
                try Data("PAR1".utf8).write(to: part.appendingPathComponent("data_0.parquet"))
            }
        }
        let facts = AskFileFacts.facts(of: hive.path)
        #expect(facts.below?.count == 4 && facts.below?.kind == "parquet" && facts.below?.example == "year=2023/month=1/data_0.parquet")
        #expect(facts.lines.contains("The data is in the folders below (year=2023, year=2024): 4 .parquet files") && facts.lines.contains("FROM '\(hive.path)/**/*.parquet'"), "\(facts.lines)")
        // A folder with files of its own is as before.
        #expect(AskFileFacts.facts(of: folder.path).below == nil)
    }

    /// A check of a larger model: asked to save some rows as a new table, it wrote INSERT INTO that table, which was not
    /// there, and the statement was shown with a Run button that could only fail.
    @Test func aProposalThatNamesATableThatIsNotThereIsNotShown() async throws {
        let scratch = try QAScratch()
        let (tools, folder) = try await exploring(scratch)
        let file = "\(folder.path)/ais-2025-07-01.csv"
        func propose(_ sql: String) async -> ToolResult { await tools.call(ToolCall(id: UUID().uuidString, name: ToolName.proposeStatement, arguments: ["sql": sql])) }
        // The statement as it was written then (the file is this test's own).
        let recorded = await propose("INSERT INTO penguins_clean SELECT * FROM '\(file)' WHERE speed IS NOT NULL;")
        #expect(recorded.isError && recorded.text.hasPrefix("Not shown to the person") && recorded.text.contains("penguins_clean") && recorded.text.contains("does not exist"), "\(recorded.text)")
        // The same asked through run_query (refused as a change, and shown from there): not kept for the person either.
        let asked = ToolCall(id: "c1", name: ToolName.runQuery, arguments: ["sql": "INSERT INTO penguins_clean SELECT * FROM '\(file)'"])
        let run = await tools.call(asked)
        #expect(run.isError && run.text.hasPrefix("Not shown to the person") && tools.takeRefused("c1") == nil, "\(run.text)")
        // What makes the table is shown; and so is an INSERT once the table is there, unless what it reads is wrong.
        #expect(!(await propose("CREATE TABLE penguins_clean AS SELECT * FROM '\(file)' WHERE speed IS NOT NULL")).isError)
        if case .failed(let error) = await try #require(tools.session).run("CREATE TABLE penguins_clean AS FROM '\(file)' LIMIT 0", onProgress: nil).status { Issue.record("\(error)") }
        #expect(!(await propose("INSERT INTO penguins_clean SELECT * FROM '\(file)' WHERE speed IS NOT NULL;")).isError)
        #expect(!(await propose("INSERT INTO penguins_clean (mmsi, speed) VALUES (1, 2.5)")).isError)
        let wrongColumn = await propose("INSERT INTO penguins_clean SELECT * FROM '\(file)' WHERE velocity > 3")
        #expect(wrongColumn.isError && wrongColumn.text.contains("velocity"), "\(wrongColumn.text)")
        // A table to change or to drop has to be there too; "IF EXISTS" says that it need not be.
        for statement in ["ALTER TABLE penguins_cleaned ADD COLUMN note VARCHAR", "DROP TABLE penguins_cleaned", "INSERT OR REPLACE INTO main.penguins_cleaned BY NAME FROM '\(file)'"] {
            let result = await propose(statement)
            #expect(result.isError && result.text.contains("penguins_cleaned"), "\(statement): \(result.text)")
        }
        for statement in ["ALTER TABLE penguins_clean ADD COLUMN note VARCHAR", "DROP TABLE penguins_clean", "DROP TABLE IF EXISTS penguins_cleaned", "DROP VIEW IF EXISTS nothing"] {
            let result = await propose(statement)
            #expect(!result.isError, "\(statement): \(result.text)")
        }
        #expect(AskTools.readingParts(of: "INSERT INTO t (a, b) SELECT 1, 2;", syntax: tools.syntax) == ["SELECT 1 FROM t", "SELECT 1, 2"])
        #expect(AskTools.readingParts(of: "INSERT INTO t VALUES (1)", syntax: tools.syntax) == ["SELECT 1 FROM t"] && AskTools.readingParts(of: "DROP TABLE IF EXISTS t", syntax: tools.syntax) == [])
        #expect(AskTools.readingParts(of: "ALTER TABLE s.t RENAME TO u", syntax: tools.syntax) == ["SELECT 1 FROM s.t"] && AskTools.readingParts(of: "CREATE VIEW v AS SELECT 1 AS x", syntax: tools.syntax) == ["SELECT 1 AS x"])
        tools.disposeRemaining()
    }

    /// The look at a proposal's table reads the statement with patterns, not with DuckDB's parser: a statement that is
    /// right must not be kept from the person because the pattern read it wrongly (a name in quotes with a space, a
    /// second table in an UPDATE or a DELETE, RETURNING, a WHERE inside a subquery), and one that is wrong is still caught.
    @Test func aRightProposalIsShownHoweverItsTableIsNamed() async throws {
        let scratch = try QAScratch()
        let (tools, _) = try await exploring(scratch)
        let session = try #require(tools.session)
        for statement in ["CREATE TABLE \"monthly totals\" (id INTEGER, total DOUBLE, note VARCHAR)", "CREATE SCHEMA \"my reports\"", "CREATE TABLE \"my reports\".\"q1 (draft)\" (id INTEGER, total DOUBLE)",
                          "CREATE TABLE rates (id INTEGER, rate DOUBLE)", "CREATE TABLE keyed (id INTEGER PRIMARY KEY)", "CREATE TEMP TABLE scratchpad (id INTEGER)", "CREATE VIEW \"all totals\" AS SELECT * FROM \"monthly totals\"",
                          "ATTACH ':memory:' AS \"other db\"", "CREATE TABLE \"other db\".main.kept (id INTEGER)"] {
            if case .failed(let error) = await session.run(statement, onProgress: nil).status { Issue.record("\(statement): \(error)") }
        }
        func propose(_ sql: String) async -> ToolResult { await tools.call(ToolCall(id: UUID().uuidString, name: ToolName.proposeStatement, arguments: ["sql": sql])) }
        let right = [
            "INSERT INTO \"monthly totals\" VALUES (1, 2.5, 'x')",
            "INSERT INTO \"monthly totals\" (id, total) SELECT id, rate FROM rates",
            "INSERT INTO main.\"monthly totals\" BY NAME SELECT 1 AS id",
            "INSERT INTO \"my reports\".\"q1 (draft)\" VALUES (1, 2.5)",
            "INSERT INTO \"my reports\" . \"q1 (draft)\"(id) VALUES (1)",
            "INSERT INTO temp.scratchpad VALUES (1)",
            "INSERT INTO scratchpad SELECT id FROM rates",
            "INSERT INTO \"other db\".main.kept VALUES (1)",
            "INSERT INTO \"other db\".kept SELECT id FROM rates RETURNING id",
            "INSERT INTO rates WITH rates AS (SELECT 1 AS id, 2.0 AS rate) SELECT * FROM rates",
            "INSERT INTO keyed VALUES (1) ON CONFLICT DO NOTHING",
            "INSERT INTO keyed SELECT id FROM rates ON CONFLICT (id) DO NOTHING RETURNING id",
            "ALTER TABLE \"monthly totals\" ADD COLUMN checked BOOLEAN",
            "ALTER TABLE \"my reports\".\"q1 (draft)\" RENAME TO q1",
            "ALTER TABLE IF EXISTS \"not there\" ADD COLUMN c INTEGER",
            "DROP TABLE \"monthly totals\" CASCADE",
            "DROP TABLE \"my reports\".\"q1 (draft)\"",
            "DROP VIEW \"all totals\"",
            "DROP TABLE IF EXISTS \"not there\"",
            "DROP TABLE scratchpad",
            "CREATE TABLE IF NOT EXISTS \"new totals\" AS SELECT * FROM \"monthly totals\"",
            "CREATE OR REPLACE TEMP TABLE scratchpad AS SELECT id FROM rates",
            "UPDATE \"monthly totals\" SET total = 0 WHERE id = 1",
            "UPDATE \"monthly totals\" AS m SET total = r.rate FROM rates r WHERE m.id = r.id",
            "UPDATE \"monthly totals\" SET total = (SELECT max(rate) FROM rates WHERE rates.id = \"monthly totals\".id)",
            "UPDATE rates SET rate = rate * 2 WHERE id > 3 RETURNING id",
            "DELETE FROM \"monthly totals\" WHERE id = 1",
            "DELETE FROM \"monthly totals\" USING rates WHERE \"monthly totals\".id = rates.id",
            "DELETE FROM rates WHERE id = 1 RETURNING *",
            "DELETE FROM rates",
            // With a comment before it or in it, and with a WITH before it.
            "-- save the rate\nINSERT INTO rates VALUES (1, 2.0)",
            "/* the old totals go */ DROP TABLE \"monthly totals\"",
            "insert into rates -- one row\n values (1, 2.0)",
            "WITH fresh AS (SELECT 1 AS id, 2.0 AS rate) INSERT INTO rates SELECT * FROM fresh",
            "WITH doomed AS (SELECT id FROM rates WHERE rate > 3) DELETE FROM \"monthly totals\" WHERE id IN (SELECT id FROM doomed)",
            "WITH r (id) AS MATERIALIZED (SELECT id FROM rates), s AS (SELECT 1) UPDATE \"monthly totals\" SET total = 0 WHERE id IN (SELECT id FROM r)",
            "INSERT INTO rates (SELECT id, rate FROM rates)",
            "ALTER VIEW \"all totals\" RENAME TO totals_view",
        ]
        for statement in right {
            let result = await propose(statement)
            #expect(!result.isError, "\(statement): \(result.text)")
        }
        let wrong = [
            ("INSERT INTO \"monthly total\" VALUES (1, 2.5, 'x')", "monthly total"),
            ("INSERT INTO \"my reports\".q2 VALUES (1)", "q2"),
            ("INSERT INTO \"monthly totals\" SELECT id, speed FROM rates", "speed"),
            ("ALTER TABLE \"monthly total\" ADD COLUMN c INTEGER", "monthly total"),
            ("DROP TABLE \"other db\".main.gone", "gone"),
            ("DROP VIEW \"no totals\"", "no totals"),
            ("UPDATE \"monthly total\" SET total = 0 WHERE id = 1", "monthly total"),
            ("UPDATE \"monthly totals\" SET total = 0 WHERE ident = 1", "ident"),
            ("DELETE FROM \"monthly totals\" WHERE ident = 1", "ident"),
            ("DELETE FROM gone USING rates WHERE gone.id = rates.id", "gone"),
            ("UPDATE gone SET total = r.rate FROM rates r WHERE gone.id = r.id", "gone"),
            ("-- save the rate\nINSERT INTO gone VALUES (1)", "gone"),
            ("WITH fresh AS (SELECT 1 AS id) INSERT INTO gone SELECT * FROM fresh", "gone"),
            // (A name the statement gives a WITH part is not a table to insert into.)
            ("WITH gone AS (SELECT 1 AS id) INSERT INTO gone SELECT * FROM gone", "gone"),
            ("WITH r AS (SELECT 1 AS id) DELETE FROM rates WHERE ident IN (SELECT id FROM r)", "ident"),
            ("WITH r AS (SELECT 1 AS id) UPDATE rates SET rate = 1 WHERE id IN (SELECT ident FROM r)", "ident"),
            // A view is not dropped or altered as a table, nor a table as a view.
            ("DROP TABLE \"all totals\"", "is a view"),
            ("DROP TABLE main.\"all totals\"", "is a view"),
            ("DROP VIEW rates", "is a table"),
            ("ALTER TABLE \"all totals\" ADD COLUMN c INTEGER", "is a view"),
        ]
        // (What this test calls right and wrong is what DuckDB does with each statement: run, and taken back.)
        func runs(_ statement: String) async -> Bool {
            _ = await session.run("BEGIN", onProgress: nil)
            let outcome = await session.run(statement, onProgress: nil)
            _ = await session.run("ROLLBACK", onProgress: nil)
            if case .failed = outcome.status { return false }
            return true
        }
        for statement in right { #expect(await runs(statement), "DuckDB does not run: \(statement)") }
        for (statement, _) in wrong { #expect(!(await runs(statement)), "DuckDB runs: \(statement)") }
        for (statement, word) in wrong {
            let result = await propose(statement)
            #expect(result.isError && result.text.hasPrefix("Not shown to the person") && result.text.contains(word), "\(statement): \(result.text)")
        }
        // Through run_query, which is given the text as the model wrote it, comment and all.
        let asked = await tools.call(ToolCall(id: "c9", name: ToolName.runQuery, arguments: ["sql": "-- add it\nINSERT INTO gone VALUES (1)"]))
        #expect(asked.isError && asked.text.hasPrefix("Not shown to the person") && tools.takeRefused("c9") == nil, "\(asked.text)")
        tools.disposeRemaining()
    }

    /// evaluation: a COPY from read_csv_gzip(...) was shown with a Run button; a count of 4 GB that nobody asked for.
    @Test func aProposalIsBoundBeforeItIsShownAndAnUnaskedCountIsNotRun() async throws {
        let scratch = try QAScratch()
        let (tools, folder) = try await exploring(scratch)
        let file = "\(folder.path)/ais-2025-07-01.csv"
        func propose(_ sql: String) async -> ToolResult { await tools.call(ToolCall(id: UUID().uuidString, name: ToolName.proposeStatement, arguments: ["sql": sql])) }
        let wrongFunction = await propose("COPY (SELECT * FROM read_csv_gzip('\(file)')) TO '\(folder.path)/out.parquet' (FORMAT parquet)")
        #expect(wrongFunction.isError && wrongFunction.text.hasPrefix("Not shown to the person") && wrongFunction.text.contains("read_csv_gzip"), "\(wrongFunction.text)")
        let wrongColumn = await propose("CREATE TABLE fast AS SELECT * FROM '\(file)' WHERE velocity > 3")
        #expect(wrongColumn.isError && wrongColumn.text.contains("velocity"))
        let right = await propose("CREATE TABLE fast AS SELECT * FROM '\(file)' WHERE speed > 3")
        #expect(!right.isError && right.text.contains("NOT been run"))
        #expect(AskTools.readingParts(of: "DELETE FROM orders WHERE year(o_orderdate) = 1992", syntax: tools.syntax) == ["SELECT 1 FROM orders WHERE year(o_orderdate) = 1992"])
        #expect(AskTools.readingParts(of: "UPDATE supplier SET s_acctbal = 0 WHERE s_acctbal < 0", syntax: tools.syntax) == ["SELECT 1 FROM supplier WHERE s_acctbal < 0"])
        #expect(AskTools.readingParts(of: "CREATE OR REPLACE VIEW v AS SELECT 1 AS x", syntax: tools.syntax) == ["SELECT 1 AS x"] && AskTools.readingParts(of: "ALTER VIEW IF EXISTS t RENAME TO u", syntax: tools.syntax) == [])
        // A bare count over text files is only refused when they are large and the question does not ask for rows.
        #expect(AskLargeCount.isBareCount("SELECT count(*) FROM '~/d/*.csv.zst'") && !AskLargeCount.isBareCount("SELECT count(*) FROM '~/d/a.csv' WHERE x > 1"))
        #expect(AskLargeCount.asksForRows("how many rows are there in all the files?") && !AskLargeCount.asksForRows("~/Documents/ais") && !AskLargeCount.asksForRows("what's in this folder"))
        #expect(AskLargeCount.words(for: "SELECT count(*) FROM '\(folder.path)/ais-*.csv'", question: "~/data", home: folder.path) == nil)
        tools.disposeRemaining()
    }

    /// Seen on build 16: a count, then min and max, then more, where one SUMMARIZE says all of it.
    @Test func theFirstLookAtAFileIsOneSummaryStatement() async throws {
        let scratch = try QAScratch()
        let (tools, folder) = try await exploring(scratch)
        let file = folder.appendingPathComponent("ais-2025-07-01.csv").path
        // The file facts give the statement; it runs, and its result has the row count and the period.
        let facts = AskFileFacts.facts(of: file).lines
        let statement = AskFileFacts.summaryStatement(source: "'\(file)'", sampled: false)
        #expect(facts.contains("The first look in ONE statement") && facts.contains(statement))
        let summary = await tools.call(run(statement))
        #expect(!summary.isError && summary.text.contains("column_name | column_type | min | max | approx_unique | null_percentage | count"))
        #expect(summary.text.contains("ts | TIMESTAMP | 2025-07-01 00:00:00 | 2025-07-01 00:01:00 | ") && summary.text.contains(" | 2\n") , "\(summary.text)")
        // A folder of files of one kind: one summary over the pattern.
        #expect(AskFileFacts.facts(of: folder.path).lines.contains("FROM (SUMMARIZE FROM '\(folder.path)/ais-*-*-*.csv')"))
        // A large text file is summarized from its first rows, and the facts say so; Parquet never is.
        #expect(AskFileFacts.summaryLine(source: "'big.csv'", isText: true, bytes: 2_000_000_000, compressed: false).contains("(FROM 'big.csv' LIMIT 100000)"))
        #expect(AskFileFacts.summaryLine(source: "'big.csv.zst'", isText: true, bytes: 200_000_000, compressed: true).contains("first 100000 rows only"))
        #expect(!AskFileFacts.summaryLine(source: "'big.parquet'", isText: false, bytes: 20_000_000_000, compressed: false).contains("LIMIT"))
        let sampled = await tools.call(run(AskFileFacts.summaryStatement(source: "'\(file)'", sampled: true)))
        #expect(!sampled.isError)
        // A wide table's summary is not cut after twenty columns, and a plain SUMMARIZE shows the same seven columns.
        let wide = await tools.call(run("SUMMARIZE SELECT " + (1...40).map { "\($0) AS c\($0)" }.joined(separator: ", ")))
        #expect(wide.text.contains("c40 | INTEGER | 40 | 40") && !wide.text.contains("q25"), "\(wide.text)")
        #expect(AskTools.isSummary("SELECT column_name FROM (SUMMARIZE FROM 'a.csv')") && !AskTools.isSummary("SELECT 'summarize' AS word"))
        tools.disposeRemaining()
    }

    @Test func theTimeLimitSaysTheCheaperFormAndPathsComeFromHome() {
        let csv = AskTools.timeLimitWords(seconds: 10, sql: "SELECT count(*) FROM '~/ais/ais-*.csv.zst'")
        #expect(csv.hasPrefix("The query took longer than 10 seconds") && csv.contains("do not run it file by file") && csv.contains("ONE file"))
        #expect(AskTools.timeLimitWords(seconds: 10, sql: "FROM '~/d/*.parquet'").contains("metadata"))
        #expect(AskFileFacts.fromHome("File /Users/x/Documents/a.csv: CSV\n  Look at it with: FROM '/Users/x/Documents/a.csv' LIMIT 5", home: "/Users/x")
                == "File ~/Documents/a.csv: CSV\n  Look at it with: FROM '~/Documents/a.csv' LIMIT 5")
        #expect(AskFileFacts.fromHome("/Users/xy/a.csv", home: "/Users/x") == "/Users/xy/a.csv")
    }

    @Test func aRefusedStatementComesBackWithItsClassAndLine() async throws {
        let scratch = try QAScratch()
        let (tools, folder) = try await exploring(scratch)
        let wrong = await tools.call(run("SELECT mmsi,\n  nope\nFROM '\(folder.path)/ais-2025-07-01.csv'"))
        #expect(wrong.isError && wrong.text.hasPrefix("Binder Error: Referenced column \"nope\" not found"))
        #expect(wrong.text.contains("LINE 2:   nope\n"))
        let missing = await tools.call(run("FROM '\(folder.path)/ais-2030-01-01.csv'"))
        #expect(missing.isError && missing.text.hasPrefix("IO Error: No files found"))
        let bound = await tools.bindingError(of: "SELECT nope FROM range(3)")
        #expect(bound?.hasPrefix("Binder Error:") == true && bound?.contains("LINE 1: SELECT nope FROM range(3)\n               ^") == true)
    }

    @Test func aTurnIsReplayedWithWhatTheModelRanAndRead() {
        var turn = AskTurn(question: "What is in ~/data?")
        var step = AskStep(id: "c1", kind: .query, title: "Ran a query", sql: "FROM glob('~/data/*')")
        step.outcome = "first 20 rows"
        step.seen = "Result r1: the first 20 rows (there are more).\nfile (VARCHAR)\n/Users/x/data/a.csv"
        var failed = AskStep(id: "c2", kind: .query, title: "Ran a query", sql: "FROM nope")
        failed.isError = true
        failed.seen = "Catalog Error: Table with name nope does not exist!"
        turn.steps = [step, failed]
        turn.answer = "There are CSV files."
        turn.state = .finished
        let history = turn.forHistory
        #expect(history.steps == [ConversationStep(tool: ToolName.runQuery, arguments: ["sql": "FROM glob('~/data/*')"], result: step.seen ?? ""),
                                  ConversationStep(tool: ToolName.runQuery, arguments: ["sql": "FROM nope"], result: "Catalog Error: Table with name nope does not exist!", isError: true)])
        // The summary keeps what was established (the place is in the statement that worked), not the mistakes.
        #expect(history.summary == "Asked: What is in ~/data?\nRan: FROM glob('~/data/*') → first 20 rows\nAnswered: There are CSV files.")
    }
}

@Suite @MainActor struct TheQueryLogSetting {
    @Test func theLogIsShownUnlessTheSettingHidesItOrThePersonFoldedTheTurn() throws {
        let store: UserDefaults = MemoryDefaults()
        let settings = AskSettings(store: store)
        #expect(!settings.hidesQueryLog)
        var turn = AskTurn(question: "q")
        #expect(turn.showsLog(hiddenBySetting: settings.hidesQueryLog))
        var posted = 0
        let observer = NotificationCenter.default.addObserver(forName: AskSettings.didChange, object: nil, queue: nil) { _ in posted += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }
        settings.hidesQueryLog = true
        settings.hidesQueryLog = true
        #expect(posted == 1 && AskSettings(store: store).hidesQueryLog && !turn.showsLog(hiddenBySetting: true))
        // The person's own choice for a turn stands, and is kept with the turn.
        turn.logShown = true
        #expect(turn.showsLog(hiddenBySetting: true))
        turn.logShown = false
        #expect(!turn.showsLog(hiddenBySetting: false))
        let back = try JSONDecoder().decode(AskTurn.self, from: JSONEncoder().encode(turn))
        #expect(back.logShown == false)
        // The attempts a person revealed are kept the same way; a turn written before has none.
        #expect(back.attemptsShown == nil)
        turn.attemptsShown = true
        #expect(try JSONDecoder().decode(AskTurn.self, from: JSONEncoder().encode(turn)).attemptsShown == true)
        // A turn kept by an earlier version has no choice in it: the setting decides.
        let old = try JSONDecoder().decode(AskTurn.self, from: Data(#"{"id":"0A5C0FFE-0000-4000-8000-00000000A15A","question":"q","askedAt":0,"state":"finished","steps":[],"answer":"","blocks":[],"citations":[],"isTraceExpanded":false}"#.utf8))
        #expect(old.logShown == nil && old.showsLog(hiddenBySetting: false))
    }
}

@Suite @MainActor struct WhatWentWrongInPlainWords {
    @Test func aMissingFileIsSaidAsThatNotAsAQueryDuckDBDoesNotAccept() async throws {
        let scratch = try QAScratch()
        let (tools, folder) = try await exploring(scratch)
        let missing = "\(folder.path)/customers.csv"
        let refusal = await tools.bindingError(of: "SELECT * FROM read_csv('\(missing)')")
        #expect(refusal?.hasPrefix("IO Error:") == true)
        let error = try #require(tools.lastBindingError)
        #expect(AskSQL.plainWords(for: error)?.kind == "file" && AskSQL.plainWords(for: error)?.text == "There is no file at \(missing).")
        _ = await tools.bindingError(of: "FROM '\(folder.path)/nothing-*.parquet'")
        #expect(AskSQL.plainWords(for: try #require(tools.lastBindingError))?.text == "No file matches \(folder.path)/nothing-*.parquet.")
        // A column that does not exist is DuckDB's to say, with its line.
        _ = await tools.bindingError(of: "SELECT nope FROM range(3)")
        #expect(AskSQL.plainWords(for: try #require(tools.lastBindingError)) == nil)
        // In a conversation: the turn fails with the plain words.
        let window = try await scratch.window()
        let assistant = MockAssistant.demo()
        assistant.setSQLFallback(.statements(["SELECT * FROM read_csv('\(missing)')"]))
        window.ask.assistant = assistant
        window.ask.model = { MockModelLibrary.catalogue[1] }
        window.ask.ask("who are the customers in that list?")
        await window.ask.waitUntilIdle()
        let turn = try #require(window.ask.turns.first)
        #expect(turn.state == .failed && turn.failureKind == "file" && turn.failure == "There is no file at \(missing).", "\(turn.state) \(turn.failureKind ?? "-"): \(turn.failure ?? "-") \(turn.steps.map { ($0.sql ?? "") + " => " + ($0.outcome ?? "") }) \(turn.blocks)")
    }
}

/// The real documentation pack (scripts/build-docs-pack.sh), when it has been built.
private let builtPack = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/knowledge/docs.duckdb")

@Suite @MainActor struct TheBuiltDocumentationPack {
    @Test(.enabled(if: FileManager.default.fileExists(atPath: builtPack.path), "run scripts/build-docs-pack.sh first")) func theBuiltPackIsSearchedWithItsIndexOnAnInstanceOfItsOwn() async throws {
        let scratch = try QAScratch()
        let pack = KnowledgePack(engine: scratch.engine, file: builtPack, options: scratch.options)
        let info = try #require(await pack.info())
        #expect(info.passageCount > 3_000 && info.licence.contains("MIT") && info.source.contains("duckdb-web"))
        let found = await pack.search("unpivot columns into rows", limit: 3, excerptCharacters: 700)
        #expect(await pack.usesFullTextIndex == true, "the full-text index does not answer (is fts linked?)")
        #expect(found.count == 3 && found.contains { $0.id.hasPrefix("sql/statements/unpivot") }, "\(found.map(\.id))")
        #expect(found.allSatisfy { $0.url?.hasPrefix("https://duckdb.org/docs/2.0/") == true && $0.text.count <= 720 })
        // As the model's tool gives it.
        let tools = AskTools(instance: nil, session: nil, syntax: scratch.engine.syntax, policy: AskPolicy.policy(from: .standard), knowledge: pack)
        let result = await tools.call(ToolCall(id: "c1", name: ToolName.searchDocumentation, arguments: ["query": "date_diff"]))
        #expect(!result.isError && result.text.contains("date_diff") && result.text.hasPrefix("["))
        await pack.close()
    }
}

@Suite struct WhatTheQueryLogLists {
    @Test func statementsThatFailedAreLeftOutAndCounted() {
        func step(_ id: String, error: Bool = false, seen: String? = nil) -> AskStep {
            var step = AskStep(id: id, kind: .query, title: "Ran a query", sql: "SELECT '\(id)'")
            step.isError = error
            step.seen = seen
            return step
        }
        var turn = AskTurn(question: "q")
        turn.steps = [step("a", seen: "Result r1: 1 row."), step("b", error: true, seen: "Binder Error: no such column"),
                      step("c", seen: "You already ran exactly this statement. It returned:\nResult r1: 1 row."),
                      step("d", error: true, seen: "This statement would change something"), step("e", seen: "Result r2: 3 rows.")]
        #expect(turn.logSteps.map(\.id) == ["a", "e"] && turn.failedAttempts.map(\.id) == ["b", "c", "d"])
        #expect(turn.failedAttemptsNote == "3 attempts that failed are not shown")
        turn.steps.removeSubrange(2...3)
        #expect(turn.failedAttemptsNote == "1 attempt that failed is not shown")
        turn.steps.remove(at: 1)
        #expect(turn.failedAttemptsNote == nil && turn.logSteps.count == 2)
        // What the model is given of the turn later is unchanged: every statement, the failed ones too.
        turn.steps.insert(step("b", error: true, seen: "Binder Error: no such column"), at: 1)
        #expect(turn.forHistory.steps.map(\.isError) == [false, true, false])
    }
}

@Suite struct StatementsAsAskShowsThem {
    @Test func aStatementIsLaidOutAsTheEditorDoesAndLeftAloneWhenItCannotBe() throws {
        let scratch = try QAScratch()
        let syntax = scratch.engine.syntax
        let display = AskSQLDisplay()
        let written = "select country, count(*) as n from customers where is_active group by all order by n desc"
        var options = SQLFormatOptions(keywordCase: .upper)
        let shown = display.text(written, syntax: syntax, options: options)
        // The same text as the SQL editor's Format SQL gives.
        let editors: SQLFormatResult = EngineFormatter(syntax: syntax).format(written, options: options)
        #expect(shown == editors.text.trimmingCharacters(in: .whitespacesAndNewlines))
        // A function keeps its spelling and its parenthesis, also one whose name is a keyword of the grammar.
        let listing = display.text("select file from glob('~/data/*') limit 5", syntax: syntax, options: options)
        #expect(listing.contains("FROM glob('~/data/*')") && !listing.contains("GLOB"), "\(listing)")
        #expect(shown != written && shown.contains("SELECT") && shown.contains("\n") && !shown.hasSuffix(";"))
        // "Open in SQL Editor" hands over that text, because it is the same statement token for token
        // (keywords in another case); one whose layout would change more than that goes as written.
        #expect(display.textForEditor(written, syntax: syntax, options: options) == shown)
        #expect(display.textForEditor(shown, syntax: syntax, options: options) == shown)
        let commented = "select 1 -- one\n, 'a  b' as \"Two Words\" from range(3)"
        let handed = display.textForEditor(commented, syntax: syntax, options: options)
        #expect(handed.contains("-- one") && handed.contains("'a  b'") && handed.contains("\"Two Words\""), "\(handed)")
        #expect(syntax.tokens(in: handed).count == syntax.tokens(in: commented).count)
        let broken = "select from where"
        #expect(display.textForEditor(broken, syntax: syntax, options: options) == display.text(broken, syntax: syntax, options: options) || display.textForEditor(broken, syntax: syntax, options: options) == broken)
        // The same tokens: only the layout and the case of keywords differ.
        let words: (String) -> [String] = { $0.lowercased().split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init) }
        #expect(words(shown) == words(written))
        // The keyword-case setting is honoured, and remembered apart.
        options.keywordCase = .lower
        #expect(display.text(written, syntax: syntax, options: options).contains("select") && display.text(written, syntax: syntax, options: options) != shown)
        // What does not parse is shown as written.
        #expect(display.text("SELEC nope FRM", syntax: syntax, options: options) == "SELEC nope FRM")
        #expect(display.text("", syntax: syntax, options: options) == "")
    }
}
