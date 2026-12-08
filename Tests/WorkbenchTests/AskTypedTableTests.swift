// Tables the model types into its answer (TypedTable.swift, AskResults, AnswerText). A report on build 0.1.1,
// tables not being rendered in the output: a markdown table with a result's numbers rounded and its columns
// renamed stood in the answer as one run of bars, and the result's table once more under it. The answers here are the
// local model's, shortened (evaluation runs).
import Assistant
import DuckDBEngine
import Foundation
import Testing
@testable import Workbench

@Suite @MainActor struct TablesTheModelTyped {
    /// A note of the app's under a result's rows ("Note: ...") and the hint under a listing that found nothing are none
    /// of its rows: with one counted in, the rows the model typed out of that result were not recognised as the result.
    @Test func aNoteUnderAResultIsNoneOfItsRows() throws {
        let rows = "Result r1: 2 rows.\nspecies (VARCHAR) | n (BIGINT)\nAdelie | 152\nGentoo | 124"
        let plain = try #require(AskResults.Known(id: "r1", seen: rows, canBeShown: true))
        let noted = try #require(AskResults.Known(id: "r1", seen: rows + "\nNote: you have looked at this data three times now; answer from what you have.", canBeShown: true))
        #expect(noted == plain && noted.rows == [["adelie", "152"], ["gentoo", "124"]])
        let both = try #require(AskResults.Known(id: "r1", seen: rows + "\nNote: one.\nNote: two.\nDrawn as chart r1: bar, x = species, y = n, 2 marks.", canBeShown: true))
        #expect(both == plain)
        #expect(AskTools.isNoteLine("Note: every group has the count 1.") && !AskTools.isNoteLine("Adelie | 152") && !AskTools.isNoteLine("a note | 1"))
        #expect(AskResults.Known(id: "r2", seen: "Result r2: 0 rows.\nfile (VARCHAR)\nNothing matches '~/Documents/x/*'. The folders there are: a, b.", canBeShown: true) == nil)
    }

    private static func known(_ id: String, _ header: String, _ rows: [String], shown: Bool = true) -> AskResults.Known {
        AskResults.Known(id: id, seen: (["Result \(id): \(rows.count) rows.", header] + rows).joined(separator: "\n"), canBeShown: shown)!
    }
    private static func tables(_ text: String) -> [ProseTable] {
        AnswerText.blocks(of: text).compactMap { if case .table(let table) = $0 { return table } else { return nil } }
    }
    /// What would be on screen as bars: a paragraph, a heading or a list item with a "|" in it.
    private static func bars(_ text: String, streaming: Bool = false) -> [String] {
        var out: [String] = []
        func plain(_ inlines: [ProseInline]) -> String { inlines.map { if case .text(let text) = $0 { return text } else { return "" } }.joined() }
        for piece in AnswerText.pieces(of: text, streaming: streaming) {
            guard case .prose(let prose) = piece else { continue }
            for block in AnswerText.blocks(of: prose) {
                switch block {
                case .paragraph(let inlines), .heading(_, let inlines): out.append(plain(inlines))
                case .list(_, let items, _): out += items.map(plain)
                case .code, .table: break
                }
            }
        }
        return out.filter { $0.contains("|") }
    }

    private static let penguins = "Here's how bill length and bill depth relate per species:\n\n| Species | Sample Size | Avg Bill Length (mm) | Avg Bill Depth (mm) | Correlation |\n|---|---|---|---|---|\n| Adelie | 152 | 38.79 | 18.35 | 0.39 |\n| Chinstrap | 68 | 48.83 | 18.42 | 0.65 |\n| Gentoo | 124 | 47.50 | 14.98 | 0.64 |\n\n**Key observations:**\n- Adelie has the weakest relation."
    private static let penguinResults = [
        known("r1", "species (VARCHAR) | avg_bill_length (DOUBLE) | avg_bill_depth (DOUBLE) | correlation (DOUBLE)",
              ["Adelie | 38.79139072847684 | 18.346357615894032 | 0.39149169183587634", "Chinstrap | 48.83382352941177 | 18.420588235294115 | 0.6535362081800422", "Gentoo | 47.504878048780476 | 14.982113821138206 | 0.6433839465253381"]),
        known("r2", "species (VARCHAR) | n (BIGINT) | avg_bill_length (DOUBLE) | avg_bill_depth (DOUBLE) | correlation (DOUBLE)",
              ["Adelie | 152 | 38.79139072847684 | 18.346357615894032 | 0.39149169183587634", "Chinstrap | 68 | 48.83382352941177 | 18.420588235294115 | 0.6535362081800422", "Gentoo | 124 | 47.504878048780476 | 14.982113821138206 | 0.6433839465253381"]),
    ]

    @Test func aResultsRowsWithRoundedNumbersUnderOtherNamesGiveWayToTheResult() {
        let tabled = AskResults.withTablesForTypedRows(in: Self.penguins, known: Self.penguinResults)
        // The result with the column the table has (n), at the table's place, once; nothing of the typed table is left.
        #expect(tabled == "Here's how bill length and bill depth relate per species:\n\n{{result:r2}}\n\n\n**Key observations:**\n- Adelie has the weakest relation.")
        #expect(Self.bars(tabled).isEmpty)
        // Before the fix the lines of the table were one paragraph of bars; now, also without a result, it is a table.
        #expect(Self.bars(Self.penguins).isEmpty && Self.tables(Self.penguins).first?.rows.count == 3)
    }

    @Test func numbersWrittenForAPersonAreTheResultsNumbers() {
        // Thousands apart, a currency sign, a percentage of a fraction and of a percentage, a unit, a minus sign.
        for (typed, actual) in [("640,415,110.07", "640415110.07"), ("$47,469,855.57", "47469855.57"), ("10.55%", "0.10549943883277217"), ("6.80%", "6.8"), ("38.79 mm", "38.79139072847684"),
                                ("−942.73", "-942.73"), ("28,810", "28810"), ("1970", "1970"), ("-", "null"), ("n/a", ""), ("2024-01-05", "2024-01-05 00:00:00"), ("lar deposits…", "lar deposits. blithely final")] {
            #expect(AskResults.says(typed, actual), "\(typed) for \(actual)")
        }
        // Not the same: another number, a rounding that is not one, a magnitude, a text for a number, nothing for something.
        for (typed, actual) in [("38.99", "38.79139072847684"), ("40", "38.79139072847684"), ("~601k", "600572"), ("47.5m", "47469855.57"), ("january", "1"), ("841.90", "-841.9"), ("-", "5"), ("5", "null"), ("12%", "0.5")] {
            #expect(!AskResults.says(typed, actual), "\(typed) for \(actual)")
        }
        let regions = Self.known("r1", "r_name (VARCHAR) | revenue (DECIMAL(38,4))", ["MIDDLE EAST | 640415110.0718", "AMERICA | 626225607.2000", "EUROPE | 615171494.6821"])
        let answer = "Revenue by region:\n\n| Region | Revenue |\n|--------|---------|\n| MIDDLE EAST | 640,415,110.07 |\n| AMERICA | 626,225,607.20 |\n| EUROPE | 615,171,494.68 |\n\n{{result:r1}}"
        // (The model cited the result as well: the typed table goes, the result stays where it was cited, once.)
        #expect(AskResults.withTablesForTypedRows(in: answer, known: [regions]) == "Revenue by region:\n\n\n{{result:r1}}")
        let shares = Self.known("r3", "pclass (BIGINT) | sex (VARCHAR) | n (BIGINT) | share (DOUBLE)", ["1 | female | 94 | 0.10549943883277217", "1 | male | 122 | 0.13692480359147025", "2 | female | 76 | 0.08529741863075196"])
        let typed = "| Class | Gender | Count | Share of Total |\n|-------|--------|-------|----------------|\n| 1 | female | 94 | 10.55% |\n| 1 | male | 122 | 13.69% |\n| 2 | female | 76 | 8.53% |"
        #expect(AskResults.withTablesForTypedRows(in: typed, known: [shares]) == "{{result:r3}}\n")
    }

    @Test func fewerColumnsInAnotherOrderFewerRowsEmphasisAndANumberingAreStillTheResult() {
        let suppliers = Self.known("r1", "s_suppkey (BIGINT) | s_name (VARCHAR) | s_acctbal (DECIMAL(15,2)) | nation (VARCHAR)",
                                   ["563 | Supplier#000000563 | -942.73 | GERMANY", "409 | Supplier#000000409 | -820.89 | GERMANY", "598 | Supplier#000000598 | -590.83 | GERMANY", "212 | Supplier#000000212 | -335.47 | GERMANY"])
        // A renamed header used to be left behind as a line of bars over the result's table.
        let renamed = "There are **4 suppliers**:\n\n| Supplier ID | Name | Account Balance |\n|-------------|------|-----------------|\n| 563 | Supplier#000000563 | -942.73 |\n| 409 | Supplier#000000409 | -820.89 |\n| 598 | Supplier#000000598 | -590.83 |\n| 212 | Supplier#000000212 | -335.47 |"
        #expect(AskResults.withTablesForTypedRows(in: renamed, known: [suppliers]) == "There are **4 suppliers**:\n\n{{result:r1}}\n")
        // Two of its columns the other way round, two of its rows, bold names, the rows numbered, "..." for the rest.
        let part = "| # | Balance | **Name** |\n|---|---|---|\n| 1 | -942.73 | **Supplier#000000563** |\n| 2 | -590.83 | `Supplier#000000598` |\n| ... | ... | ... |"
        #expect(AskResults.withTablesForTypedRows(in: part, known: [suppliers]) == "{{result:r1}}\n")
        // Without bars around the rows and without a rule, the names first.
        let bare = "Two of them:\n- s_suppkey | s_name | s_acctbal\n- 563 | Supplier#000000563 | -942.73\n- 409 | Supplier#000000409 | -820.89\nThat is it."
        #expect(AskResults.withTablesForTypedRows(in: bare, known: [suppliers]) == "Two of them:\n\n{{result:r1}}\n\nThat is it.")
    }

    @Test func aTableThatIsNoResultsIsNeverGivenAResult() {
        let counts = [Self.known("r3", "channel (VARCHAR) | num_sales (BIGINT) | net_paid (DECIMAL(38,2))", ["Store | 28810 | 47469855.57"]),
                      Self.known("r4", "channel (VARCHAR) | num_sales (BIGINT) | net_paid (DECIMAL(38,2))", ["Catalog | 14313 | 32696216.70"]),
                      Self.known("r5", "channel (VARCHAR) | num_sales (BIGINT) | net_paid (DECIMAL(38,2))", ["Web | 7212 | 16585941.38"])]
        // Rows of three results in one table: the model's comparison. It stays as typed and is drawn as a table.
        let compared = "Here's how the three sales channels compare:\n\n| Channel | Number of Sales | Net Paid |\n|---------|----------------|----------|\n| Store | 28,810 | $47,469,855.57 |\n| Catalog | 14,313 | $32,696,216.70 |\n| Web | 7,212 | $16,585,941.38 |\n\n{{result:r3}}\n{{result:r4}}\n{{result:r5}}"
        #expect(AskResults.withTablesForTypedRows(in: compared, known: counts) == compared)
        let table = Self.tables(compared).first
        #expect(table?.rows.count == 3 && table?.isNumeric == [false, true, true] && Self.bars(compared).isEmpty)
        // A column of the model's own beside a result's (descriptions), and approximate numbers.
        let rows = Self.known("r3", "tbl (VARCHAR) | count_star() (BIGINT)", ["region | 5", "nation | 25", "supplier | 1000"])
        let described = "| Table | Rows | Description |\n|-------|------|-------------|\n| region | 5 | Geographic regions |\n| nation | 25 | Nations with their region keys |\n| supplier | 1,000 | Suppliers with contact info |"
        #expect(AskResults.withTablesForTypedRows(in: described, known: [rows]) == described)
        let roughly = "| Table | Rows |\n|---|---|\n| supplier | ~1K |\n| nation | ~25 |"
        #expect(AskResults.withTablesForTypedRows(in: roughly, known: [rows]) == roughly)
        // Months named for their numbers and the sign left out: the model's reading of the result, not its rows.
        let months = Self.known("r10", "month (BIGINT) | total_groceries (DOUBLE)", ["1 | -841.9", "2 | -724.32", "3 | -1096.83"])
        let spent = "| Month | Total Spent |\n|-------|-------------|\n| January | $841.90 |\n| February | $724.32 |\n| March | $1,096.83 |\n\nTotal: **$2,663.05**\n\n{{result:r10}}"
        #expect(AskResults.withTablesForTypedRows(in: spent, known: [months]) == spent)
        // One number that is not the result's, a row of totals, a row twice: not the result.
        for changed in [Self.penguins.replacingOccurrences(of: "48.83", with: "48.38"), Self.penguins.replacingOccurrences(of: "| Gentoo | 124 | 47.50 | 14.98 | 0.64 |", with: "| Gentoo | 124 | 47.50 | 14.98 | 0.64 |\n| Total | 344 | 43.92 | 17.15 | 0.55 |"),
                        Self.penguins.replacingOccurrences(of: "| Gentoo | 124 | 47.50 | 14.98 | 0.64 |", with: "| Adelie | 152 | 38.79 | 18.35 | 0.39 |")] {
            #expect(AskResults.withTablesForTypedRows(in: changed, known: Self.penguinResults) == changed, "\(changed)")
            #expect(Self.bars(changed).isEmpty && Self.tables(changed).count == 1)
        }
        // A result whose rows are gone leaves the table as it was typed.
        let gone = Self.penguinResults.map { AskResults.Known(id: $0.id, seen: "Result \($0.id): 3 rows.\n" + $0.columns.joined(separator: " | ") + "\n" + $0.rows.map { $0.joined(separator: " | ") }.joined(separator: "\n"), canBeShown: false)! }
        #expect(AskResults.withTablesForTypedRows(in: Self.penguins, known: gone) == Self.penguins)
    }

    @Test func aTableWithoutAResultIsDrawnAsATableOfTheModelsOwn() {
        let answer = "This is a **benchmark database** with 8 tables:\n\n| Table | Rows | Key Columns |\n|-------|------|-------------|\n| **lineitem** | ~601K | `l_orderkey`, l_partkey |\n| orders | ~150K | o_orderkey, o_custkey |\n\nThat is all."
        let blocks = AnswerText.blocks(of: answer)
        guard blocks.count == 3, case .table(let table) = blocks[1] else { Issue.record("\(blocks)"); return }
        #expect(table.header == [[.text("Table")], [.text("Rows")], [.text("Key Columns")]])
        #expect(table.rows[0] == [[.bold("lineitem")], [.text("~601K")], [.code("l_orderkey"), .text(", l_partkey")]])
        #expect(table.isNumeric == [false, true, false])
        #expect(TypedTables.tabSeparated(table.typed) == "Table\tRows\tKey Columns\nlineitem\t~601K\tl_orderkey, l_partkey\norders\t~150K\to_orderkey, o_custkey")
        // What the fix before this one left behind in answers that are kept: a header without its rows, and "...": a small table, and nothing.
        #expect(Self.tables("| Supplier ID | Name | Account Balance |").first?.rows == [[[.text("Supplier ID")], [.text("Name")], [.text("Account Balance")]]])
        #expect(AnswerText.blocks(of: "| ... | ... |\n\n**Total: 4,113**") == [.paragraph([.bold("Total: 4,113")])])
        // A table that came on one line, and one whose rule and rows did.
        let joined = "| Year | Exposures | |---|---| | 2110 | 209 | | 2113 | 86 |"
        #expect(Self.tables(joined).first?.typed == TypedTable(header: ["Year", "Exposures"], rows: [["2110", "209"], ["2113", "86"]]))
        #expect(Self.tables("| Year | Exposures |\n|---|---| | 2110 | 209 | | 2113 | 86 |").first?.typed.rows.count == 2)
        let result = Self.known("r2", "year (BIGINT) | exposures (BIGINT)", ["2110 | 209", "2113 | 86"])
        #expect(AskResults.withTablesForTypedRows(in: joined, known: [result]) == "{{result:r2}}\n")
        // Rows of unequal length are filled up or cut to the header's.
        #expect(Self.tables("| a | b |\n|---|---|\n| 1 |\n| 1 | 2 | 3 |").first?.typed.rows == [["1", ""], ["1", "2"]])
    }

    /// A second case (0.1.1): the options of read_csv from the documentation, three columns under a rule with
    /// colons, cells of code with quotes, a backslash and \n in them, and one cell left empty; once on lines of its own and
    /// once as the prose renderer used to join it.
    @Test func aTableOfOptionsFromTheDocumentationIsATable() {
        let rows = ["| Parameter | Description | Default |", "| :--- | :--- | :--- |",
                    "| `auto_detect` | Enable automatic detection of CSV dialect and types. | `true` |",
                    "| `delim` or `sep` | Column delimiter character (e.g., `';'`, `','`). | (auto-detected) |",
                    "| `escape` | Escape character (e.g., `'\\'`). | `\"` |",
                    "| `new_line` | Newline character (`'\\r'`, `'\\n'`, `'\\r\\n'`). | (auto-detected) |",
                    "| `rejects_scan` | Name of temporary table for faulty scans. | `reject_scans` |",
                    "| `rejects_table` | Name of temporary table for rejected lines. | |",
                    "| `skip` or `skip_rows` | Number of rows to skip at the beginning. | `0` |"]
        let before = "Based on the DuckDB documentation, here is the complete list of `read_csv` configuration options:"
        let after = "**Example for semicolon-separated CSV:**"
        for table in [rows.joined(separator: "\n"), rows.joined(separator: " ")] {
            let blocks = AnswerText.blocks(of: before + "\n\n" + table + "\n\n" + after)
            guard blocks.count == 3, case .table(let found) = blocks[1] else { Issue.record("\(blocks)"); continue }
            #expect(found.typed.header == ["Parameter", "Description", "Default"], "\(found.typed)")
            guard found.typed.rows.count == 7 else { Issue.record("\(found.typed.rows.count) rows: \(found.typed.rows)"); continue }
            #expect(found.typed.rows.count == 7 && found.typed.rows.allSatisfy { $0.count == 3 })
            #expect(found.typed.rows[2] == ["`escape`", "Escape character (e.g., `'\\'`).", "`\"`"])
            #expect(found.typed.rows[5] == ["`rejects_table`", "Name of temporary table for rejected lines.", ""])
            #expect(found.rows[0][0] == [.code("auto_detect")])
        }
    }

    @Test func aTableThatCameOnOneLineIsCountedOffByItsRule() {
        func typed(_ text: String) -> TypedTable? { Self.tables(text).first?.typed }
        let header = "| Option | Meaning | Default |", rule = "|:---|:---:|---:|"
        // A cell left empty looks like the join between two rows: at the end of a row, at its beginning, in its middle, a whole row of them.
        let rows = ["| `all_varchar` | Every column as text. | |", "| | (as above) | `false` |", "| `comment` | | (none) |", "| | | |", "| `quote` | The quote, e.g. `'\"'` or `a | b`. | `\"` |"]
        let expected = TypedTable(header: ["Option", "Meaning", "Default"], rows: [["`all_varchar`", "Every column as text.", ""], ["", "(as above)", "`false`"], ["`comment`", "", "(none)"], ["", "", ""],
                                                                                    ["`quote`", "The quote, e.g. `'\"'` or `a | b`.", "`\"`"]])
        #expect(typed(([header, rule] + rows).joined(separator: " ")) == expected)
        #expect(typed(([header, rule] + rows).joined(separator: "\n")) == expected)
        // The header on its line and the rest joined; the joined rows without spaces between them is "||" and stays what it was.
        #expect(typed(header + "\n" + ([rule] + rows).joined(separator: " ")) == expected)
        // A row with an empty cell too many, and one a cell short, among rows that are right.
        #expect(typed("| a | b | c | |---|---|---| | 1 | 2 | 3 | | | 4 | 5 | 6 | | 7 | 8 | | 9 | 10 | 11 |")?.rows == [["1", "2", "3"], ["4", "5", "6"], ["7", "8", ""], ["9", "10", "11"]])
        // Where there are line breaks they are the rows: cells of dashes in a row are cells, and a row is never taken apart.
        #expect(typed("| a | b | c |\n|---|---|---|\n| x | --- | --- |\n| 1 | 2 | 3 | | 4 | 5 | 6 |")?.rows == [["x", "---", "---"], ["1", "2", "3"]])
        // Also at the beginning and at the end of a row: the values beside them stay in their columns.
        #expect(typed("| a | b | c | d |\n|---|---|---|---|\n| --- | --- | 5 | 6 |\n| 1 | 2 | --- | --- |")?.rows == [["---", "---", "5", "6"], ["1", "2", "---", "---"]])
        #expect(TypedTables.unjoined("| --- | --- | 5 | 6 |") == ["| --- | --- | 5 | 6 |"] && TypedTables.unjoined("| 1 | 2 | --- | --- |") == ["| 1 | 2 | --- | --- |"])
        // What does not come out by the count is left alone (and is no table with a header).
        #expect(TypedTables.unjoined("| a | b | |---|---| | 1 | 2 | 3 | 4 | 5 |") == ["| a | b | |---|---| | 1 | 2 | 3 | 4 | 5 |"])
        #expect(TypedTables.unjoined("Use --- or |---|---| as a rule.") == ["Use --- or |---|---| as a rule."])
    }

    @Test func theModelsTableIsKeptOnItsLines() async throws {
        // What is kept of an answer is its prose as the model wrote it: the rows of a table on lines of their own. (A table on
        // one line comes from the model itself, or from nowhere: the window used to join the lines only when it drew them.)
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let answer = "The options:\n\n| Parameter | Default |\n| :--- | :--- |\n| `delim` | (auto-detected) |\n| `header` | |\n\nThat is all."
        let ask = window.ask
        ask.assistant = MockAssistant(library: MockModelLibrary(ready: ["slide-rule-12b"]), fallback: MockScript([.say(answer)]))
        ask.knowledge = InMemoryKnowledgeSource()
        ask.usesToolSession = true
        ask.model = { MockModelLibrary.catalogue[1] }
        ask.ask("Which options does read_csv have?")
        await ask.waitUntilIdle()
        let turn = try #require(ask.persisted.turns.first)
        #expect(turn.answer == answer && turn.blocks == [.prose(answer)])
        #expect(Self.tables(answer).first?.typed == TypedTable(header: ["Parameter", "Default"], rows: [["`delim`", "(auto-detected)"], ["`header`", ""]]))
    }

    @Test func whatHasABarAndIsNoTableStaysWhatItIs() {
        for prose in ["Use `a | b` to pipe, or pick 1 | 2 | 3 as you like.", "- left | right", "Concatenate with a || b || c.\nAnd x || y || z.", "The pattern `^(a|b|c)$` matches one letter.\nSo does `[abc]`, and (a|b|c) without the anchors.",
                      "id | version | set_num", "Either yes | no\nor on | off.", "|x| is the absolute value."] {
            #expect(Self.tables(prose).isEmpty, "\(prose)")
            #expect(TypedTables.withAlignedTables(prose) == prose)
        }
        // A table inside a code fence is code, as it was written.
        let fenced = "As markdown:\n```\n| a | b |\n|---|---|\n| 1 | 2 |\n```\nDone."
        #expect(AnswerText.blocks(of: fenced) == [.paragraph([.text("As markdown:")]), .code(language: nil, text: "| a | b |\n|---|---|\n| 1 | 2 |"), .paragraph([.text("Done.")])])
        #expect(AskResults.withTablesForTypedRows(in: fenced, known: [Self.known("r1", "a (INTEGER) | b (INTEGER)", ["1 | 2"])]) == fenced)
        // SQL with a bar in a cell of a real table is a cell.
        #expect(Self.tables("| Operator | Example |\n|---|---|\n| concat | `a || b` |\n| or | a \\| b |").first?.typed.rows == [["concat", "`a || b`"], ["or", "a | b"]])
    }

    @Test func whileAnAnswerArrivesATableIsNeverBarsAndGrowsByWholeRows() {
        var rows: [Int] = []
        var sawResult = false
        for end in Self.penguins.indices {
            let soFar = String(Self.penguins[...end])
            #expect(Self.bars(soFar, streaming: true).isEmpty, "\(soFar.suffix(40))")
            let shown = AnswerText.pieces(of: soFar, streaming: true).compactMap { piece -> ProseTable? in if case .prose(let text) = piece { return Self.tables(text).first } else { return nil } }.first
            if let shown {
                // Only whole rows, never the header alone.
                #expect(shown.rows.count >= 1 && shown.rows.allSatisfy { $0.count == 5 && !$0.contains([]) }, "\(soFar.suffix(40))")
                if rows.last != shown.rows.count { rows.append(shown.rows.count) }
            }
            // With the result known, the table is the result as soon as its first row is there, and stays it.
            let live = AskResults.withTablesForTypedRows(in: soFar, known: Self.penguinResults, streaming: true)
            if live.contains("{{result:r2}}") { sawResult = true }
            #expect(live.contains("{{result:r2}}") == sawResult && !live.contains("{{result:r1}}"))
            if sawResult { #expect(Self.bars(live, streaming: true).isEmpty && AnswerText.pieces(of: live, streaming: true).allSatisfy { piece in if case .prose(let text) = piece { return Self.tables(text).isEmpty } else { return true } }, "\(live)") }
        }
        #expect(rows == [1, 2, 3] && sawResult)
        // What ends with a bar-less line is not held back, and a complete answer is shown whole.
        #expect(TypedTables.withoutUnfinishedTable("A | B are both fine") == "A | B are both fine")
        #expect(TypedTables.withoutUnfinishedTable("Text\n| a | b |") == "Text" && TypedTables.withoutUnfinishedTable("Text\n| a | b |\n|---|---|\n| 1 | 2 |\n| 3") == "Text\n| a | b |\n|---|---|\n| 1 | 2 |")
        #expect(AnswerText.pieces(of: "| a | b |") == [.prose("| a | b |")])
    }

    @Test func aKeptAnswerComesBackAsItWasDrawnAndAnOldOneIsDrawnAsATable() throws {
        // What is kept is the prose as text: a turn kept before this change, with its table as lines of bars, is a table when it is read.
        var turn = AskTurn(question: "What is in this database?")
        turn.answer = "Two tables:\n\n| Table | Rows |\n|---|---|\n| customers | 400 |\n| orders | 9,000 |"
        turn.blocks = [.prose(turn.answer)]
        turn.state = .finished
        let kept = try JSONEncoder().encode(PersistedConversation(turns: [turn]))
        let back = try JSONDecoder().decode(PersistedConversation.self, from: kept)
        guard case .prose(let text)? = back.turns.first?.blocks.first else { Issue.record("\(back)"); return }
        #expect(AnswerText.blocks(of: text) == AnswerText.blocks(of: turn.answer) && Self.tables(text).first?.typed == TypedTable(header: ["Table", "Rows"], rows: [["customers", "400"], ["orders", "9,000"]]))
        #expect(back.turns.first?.forHistory.answer == turn.answer)
    }

    @Test func theCommandLinePrintsATypedTableAsAlignedText() {
        let answer = "Two tables:\n\n| Table | Rows | Description |\n|---|---|---|\n| **customers** | 400 | Who buys |\n| orders | 9,000 | What was bought |\n\nDone."
        #expect(TypedTables.withAlignedTables(answer) == "Two tables:\n\nTable     |  Rows | Description\ncustomers |   400 | Who buys\norders    | 9,000 | What was bought\n\nDone.")
        #expect(TypedTables.withAlignedTables("No table here.") == "No table here.")
    }

    @Test func anAnswerWithATypedTableOfItsResultShowsTheResultOnceAtTheTablesPlace() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let values = "('Adelie', 152, 38.79139072847684::DOUBLE, 18.346357615894032::DOUBLE, 0.39149169183587634::DOUBLE), ('Chinstrap', 68, 48.83382352941177, 18.420588235294115, 0.6535362081800422), ('Gentoo', 124, 47.504878048780476, 14.982113821138206, 0.6433839465253381)"
        let queries = ["SELECT species, avg_bill_length, avg_bill_depth, correlation FROM (VALUES \(values)) t(species, n, avg_bill_length, avg_bill_depth, correlation)",
                       "SELECT species, n, avg_bill_length, avg_bill_depth, correlation FROM (VALUES \(values)) t(species, n, avg_bill_length, avg_bill_depth, correlation)"]
        let ask = window.ask
        ask.assistant = MockAssistant(library: MockModelLibrary(ready: ["slide-rule-12b"]), fallback: MockScript(queries.map { .call(ToolName.runQuery, ["sql": $0]) } + [.say(Self.penguins)]))
        ask.knowledge = InMemoryKnowledgeSource()
        ask.usesToolSession = true
        ask.model = { MockModelLibrary.catalogue[1] }
        ask.ask("How do bill length and bill depth relate, per species?")
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.first)
        // One result, the one with all five columns, between the sentence and the observations; its rows are held; no bars anywhere.
        #expect(turn.state == .finished && turn.dataBlocks.map(\.sql) == [queries[1]] && turn.dataBlocks.first.map { ask.slot(for: $0.id) != nil } == true, "\(turn.blocks)")
        guard turn.blocks.count == 3, case .prose(let before) = turn.blocks[0], case .data = turn.blocks[1], case .prose(let after) = turn.blocks[2] else { Issue.record("\(turn.blocks)"); return }
        #expect(before == "Here's how bill length and bill depth relate per species:" && after.hasPrefix("**Key observations:**") && !turn.answer.contains("|---"))
    }
}

/// The second case also had, under the table, an example the model wrote as `SELECT * FROM read_csv(...)`.
@Suite @MainActor struct SQLInAFenceOfAnAnswer {
    @Test func aBareSelectStarInAFenceIsDrawnFromFirstAndNothingElseIs() async throws {
        let scratch = try QAScratch()
        let window = try await scratch.window()
        let syntax = window.engine.syntax
        let example = "SELECT * FROM read_csv('data.csv', delim = ';', header = true);"
        #expect(AskSQL.idiomaticBlock(example, language: "sql", syntax: syntax) == "FROM read_csv('data.csv', delim = ';', header = true);")
        #expect(AskSQL.idiomaticBlock("select *\nfrom t\nwhere a > 3", language: nil, syntax: syntax) == "from t\nwhere a > 3")
        // Left as written: another language, no parser, more than the one statement, anything that is not a bare SELECT * FROM,
        // what begins with something else, what does not parse (the dots of a placeholder), and what is FROM-first already.
        #expect(AskSQL.idiomaticBlock(example, language: "python", syntax: syntax) == example && AskSQL.idiomaticBlock(example, language: "sql", syntax: nil) == example)
        for code in ["SELECT * FROM t; SELECT * FROM u;", "SELECT a, b FROM t", "SELECT DISTINCT * FROM t", "SELECT * EXCLUDE (a) FROM t", "SELECT * FROM t UNION ALL SELECT * FROM u",
                     "WITH x AS (SELECT 1) SELECT * FROM x", "CREATE TABLE c AS SELECT * FROM t", "DESCRIBE SELECT * FROM t", "SELECT * FROM read_csv(...)", "FROM t LIMIT 5",
                     "duckdb -c \"SELECT * FROM t\"", "Select the rows * from the table"] {
            #expect(AskSQL.idiomaticBlock(code, language: "sql", syntax: syntax) == code && AskSQL.idiomaticBlock(code, language: nil, syntax: syntax) == code, "\(code)")
        }
        // Only a fenced block is a block: code in a line of text stays as the model wrote it, and so does the answer that is kept.
        let answer = "Use `SELECT * FROM t` like this:\n```sql\nSELECT * FROM t\n```"
        #expect(AnswerText.blocks(of: answer) == [.paragraph([.text("Use "), .code("SELECT * FROM t"), .text(" like this:")]), .code(language: "sql", text: "SELECT * FROM t")])
    }
}
