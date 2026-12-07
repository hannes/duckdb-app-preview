// Files of one folder that differ in their columns are different tables (AskTables.swift): the line with a folder's
// columns, and the note under a statement that reads a pattern over them. A series of files with the same columns
// gets neither.
import Assistant
import DuckDBEngine
import Foundation
import Testing
@testable import Workbench

/// Two folders: `birds` with two Parquet files that hold the same rows under other column names, `months` with a
/// series of three CSV files with the same columns. And a turn's tools (they keep what was said in a turn).
@MainActor
private func folders(_ scratch: QAScratch) async throws -> (window: DatabaseWindowModel, birds: URL, months: URL, tools: () throws -> AskTools) {
    let window = try await scratch.window()
    let instance = try #require(window.instance)
    let session = try #require(window.selectedTab?.session)
    let birds = scratch.file("birds"), months = scratch.file("months")
    for folder in [birds, months] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    for statement in [
        "COPY (SELECT * FROM (VALUES ('Adelie', 3700), ('Gentoo', 5076)) t(species, body_mass_g)) TO '\(birds.path)/birds.parquet' (FORMAT parquet)",
        "COPY (SELECT * FROM (VALUES ('Adelie Penguin (Pygoscelis adeliae)', 3700, 'Dream'), ('Gentoo penguin (Pygoscelis papua)', 5076, 'Biscoe')) t(\"Species\", \"Body Mass (g)\", \"Island\")) TO '\(birds.path)/birds_raw.parquet' (FORMAT parquet)",
    ] {
        if case .failed(let error) = await session.run(statement, onProgress: nil).status { Issue.record("\(error)") }
    }
    for month in 1...3 { try Data("day,amount\n2025-0\(month)-01,\(month)0\n2025-0\(month)-02,\(month)5\n".utf8).write(to: months.appendingPathComponent("statement-2025-0\(month).csv")) }
    let syntax = window.engine.syntax
    return (window, birds, months, {
        var policy = AskPolicy.policy(from: .standard)
        // (No limits that the machine's load could reach.)
        policy.timeBudget = 600
        let tools = AskTools(instance: instance, session: try instance.newSession(), syntax: syntax, policy: policy, knowledge: nil)
        tools.factSeconds = 600
        tools.adviceSeconds = 600
        return tools
    })
}

private func run(_ sql: String) -> ToolCall { ToolCall(id: UUID().uuidString, name: ToolName.runQuery, arguments: ["sql": sql]) }

@Suite @MainActor struct FilesOfOneFolderThatAreDifferentTables {
    @Test func theLineNamesTheFilesWhoseColumnsDifferAndAtMostFourOfThem() {
        func file(_ name: String, _ columns: String...) -> AskTables.File { AskTables.File(name: name, columns: columns) }
        #expect(AskTables.lines(for: [file("a.parquet", "x", "y"), file("b.parquet", "X", "z")])
                == ["a.parquet and b.parquet have different columns: they are separate tables. Read the one that holds what is asked by its name; a pattern such as *.parquet would mix them."])
        // The same names (in other letters, in another order) are the same columns; files of another format are not read by the same pattern.
        #expect(AskTables.lines(for: [file("a.csv", "x", "y"), file("b.csv", "Y", "X")]).isEmpty)
        #expect(AskTables.lines(for: [file("a.csv", "x"), file("b.parquet", "y"), file("c.json", "z")]).isEmpty)
        #expect(AskTables.lines(for: [file("a.csv", "x"), file("sales-*.csv", "x"), file("c.csv", "y"), file("d.csv.gz", "z")]).first?.hasPrefix("a.csv and c.csv have different columns") == true)
        // A series is named by its pattern; of many tables four are named.
        #expect(AskTables.lines(for: [file("sales-*.csv", "day", "amount"), file("customers.csv", "id", "name"), file("items.csv", "id", "price")]).first?
            .hasPrefix("sales-*.csv, customers.csv and items.csv have different columns: they are separate tables.") == true)
        let many = AskTables.lines(for: (1...11).map { file("t\($0)x.csv", "c\($0)") })
        #expect(many.count == 1 && many[0].hasPrefix("t1x.csv, t2x.csv, t3x.csv, t4x.csv, … have different columns: they are separate tables.") && !many[0].contains("t5x"), "\(many)")
        #expect(AskTables.note(files: 2, names: ["a.parquet", "b.parquet"])
                == "this pattern reads 2 files with different columns as one table (a.parquet, b.parquet): rows of different tables are mixed. Read one file by its name.")
        #expect(AskTables.note(files: 11, names: ["a", "b", "c", "d", "e"]).contains("(a, b, c, d, …)"))
        #expect(AskTables.ending(of: "a.b.csv.gz") == "csv.gz" && AskTables.ending(of: "A.Parquet") == "parquet" && AskTables.ending(of: "readme") == "")
    }

    @Test func aPatternIsFoundInTheStringsOfAStatementByItsTokens() async throws {
        let scratch = try QAScratch()
        let syntax = try await scratch.window().engine.syntax
        func patterns(_ sql: String) -> [String] { AskTables.patterns(in: sql, syntax: syntax, home: "/h") }
        #expect(patterns("SELECT species, avg(m) FROM '~/d/*.parquet' GROUP BY ALL") == ["/h/d/*.parquet"])
        #expect(patterns("FROM read_csv('/d/**/*.csv', union_by_name = true) LIMIT 5") == ["/d/**/*.csv"])
        #expect(patterns("SELECT count(*) FROM read_json(['/d/a-*.json', '/d/b.json'])") == ["/d/a-*.json"])
        #expect(patterns("SELECT * FROM read_parquet('/d/*.parquet', filename = true) WHERE x = 1") == ["/d/*.parquet"])
        // One file by its name, a listing, the files told apart by their name, a remote place, a pattern that names no data files, and what only looks like one.
        for sql in ["FROM '/d/penguins.parquet'", "FROM glob('/d/*.parquet')", "SELECT file_name, num_rows FROM parquet_file_metadata('/d/*.parquet')",
                    "SELECT filename, count(*) FROM read_csv('/d/*.csv', union_by_name = true, filename = true) GROUP BY ALL", "SELECT filename, count(*) FROM '/d/*.parquet' GROUP BY ALL",
                    "FROM 's3://bucket/d/*.parquet'", "FROM '/d/*'", "SELECT 1 -- FROM '/d/*.parquet'", "SELECT \"/d/*.parquet\" FROM t", "SELECT * FROM t WHERE name LIKE '*.csv'"] {
            #expect(patterns(sql).isEmpty, "\(sql)")
        }
    }

    @Test func aFolderOfFilesWithDifferentColumnsIsSaidToHoldSeparateTablesAndASeriesIsReadTogether() async throws {
        let scratch = try QAScratch()
        let (_, birds, months, turn) = try await folders(scratch)
        let tools = try turn()
        let columns = (await tools.columnFacts(for: [birds.path])).components(separatedBy: "\n")
        #expect(columns.count == 3 && columns[0] == "birds.parquet and birds_raw.parquet have different columns: they are separate tables. "
                + "Read the one that holds what is asked by its name; a pattern such as *.parquet would mix them.", "\(columns)")
        #expect(columns[1].contains("birds.parquet (use these names exactly): species VARCHAR") && columns[2].contains("birds_raw.parquet (use these names exactly): Species VARCHAR"), "\(columns)")
        // A series by date has the same columns: it is read together, as before.
        let series = await tools.columnFacts(for: [months.path])
        #expect(!series.contains("different columns") && series.contains("(the first of 3 files statement-*-*.csv; all of them: FROM '"), "\(series)")
        #expect(AskFileFacts.facts(of: months.path).lines.contains("all of that kind: FROM '\(months.path)/statement-*-*.csv'"))
        // A table beside the series is one of its own, and the series is named by its pattern.
        try Data("id,name\n1,rent\n".utf8).write(to: months.appendingPathComponent("categories.csv"))
        let beside = await tools.columnFacts(for: [months.path])
        #expect(beside.hasPrefix("statement-*-*.csv and categories.csv have different columns: they are separate tables. ") && beside.contains("a pattern such as *.csv would mix them."), "\(beside)")
        tools.disposeRemaining()
    }

    @Test func aStatementOverAPatternOfDifferentTablesGetsOneNoteATurnAndASeriesNone() async throws {
        let scratch = try QAScratch()
        let (_, birds, months, turn) = try await folders(scratch)
        let note = "\nNote: this pattern reads 2 files with different columns as one table (birds.parquet, birds_raw.parquet): rows of different tables are mixed. Read one file by its name."
        // As DuckDB reads it: by name, and so with an error or with half the rows empty. The note stands under both, once.
        var tools = try turn()
        let plain = await tools.call(run("SELECT species, avg(body_mass_g) AS mass FROM '\(birds.path)/*.parquet' GROUP BY ALL"))
        #expect(plain.text.hasSuffix(note), "\(plain.text)")
        let union = await tools.call(run("SELECT species, count(*) AS n FROM read_parquet('\(birds.path)/*.parquet', union_by_name = true) GROUP BY ALL ORDER BY ALL"))
        #expect(!union.isError && union.text.contains("Adelie Penguin (Pygoscelis adeliae) | 1") && !union.text.contains("Note:"), "\(union.text)")
        tools.disposeRemaining()
        // Under a result, in a turn of its own; one file by its name, the files' own facts and the files told apart get none.
        tools = try turn()
        for sql in ["SELECT species, avg(body_mass_g) AS mass FROM '\(birds.path)/birds.parquet' GROUP BY ALL", "SELECT file_name, num_rows FROM parquet_file_metadata('\(birds.path)/*.parquet')",
                    "SELECT filename, count(*) AS n FROM read_parquet('\(birds.path)/*.parquet', union_by_name = true) GROUP BY ALL ORDER BY ALL"] {
            let result = await tools.call(run(sql))
            #expect(!result.isError && !result.text.contains("Note:"), "\(sql): \(result.text)")
        }
        let mixed = await tools.call(run("SELECT species, count(*) AS n FROM read_parquet('\(birds.path)/*.parquet', union_by_name = true) GROUP BY ALL ORDER BY ALL"))
        #expect(!mixed.isError && mixed.resultID != nil && mixed.text.hasSuffix(note), "\(mixed.text)")
        tools.disposeRemaining()

        // A series of files with the same columns is read together without a word.
        tools = try turn()
        let series = await tools.call(run("SELECT count(*) AS n, sum(amount) AS total FROM '\(months.path)/*.csv'"))
        #expect(!series.isError && series.text.contains("6 | 135") && !series.text.contains("Note:"), "\(series.text)")
        // More than eight files: the first of each kind of name is looked at. A long series alone is one kind; a table beside it is found.
        for day in 1...10 { try Data("day,amount\n2025-04-\(day),1\n".utf8).write(to: months.appendingPathComponent("day-\(String(format: "%02d", day)).csv")) }
        let long = await tools.call(run("SELECT count(*) AS n FROM '\(months.path)/*.csv'"))
        #expect(!long.isError && long.text.contains("16") && !long.text.contains("Note:"), "\(long.text)")
        tools.disposeRemaining()
        // (What a pattern matches is looked up once a turn: the table that is added now is seen by the next turn.)
        try Data("id,name\n1,rent\n".utf8).write(to: months.appendingPathComponent("categories.csv"))
        tools = try turn()
        let days = await tools.call(run("SELECT count(*) AS n FROM '\(months.path)/day-*.csv'"))
        #expect(!days.isError && days.text.contains("10") && !days.text.contains("Note:"), "\(days.text)")
        let all = await tools.call(run("SELECT count(*) AS n FROM read_csv('\(months.path)/*.csv', union_by_name = true)"))
        #expect(all.text.hasSuffix("\nNote: this pattern reads 14 files with different columns as one table (categories.csv, day-01.csv): rows of different tables are mixed. Read one file by its name."), "\(all.text)")
        tools.disposeRemaining()
    }
}
