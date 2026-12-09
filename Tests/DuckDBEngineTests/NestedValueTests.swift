// Nested values as structure: read from the typed values, leaves as DuckDB writes them.
import Foundation
import Testing
@testable import DuckDBEngine
import DuckDBEngineMock

@Suite struct NestedValues {
    static func text(_ value: NestedValue) -> String {
        switch value {
        case .null: return "∅"
        case .truncated: return "✂"
        case .scalar(let text, let kind): return "\(text)·\(kind.rawValue.prefix(1))"
        case .list(let elements, let count): return "[" + elements.map(text).joined(separator: " ") + "]" + (elements.count < count ? "/\(count)" : "")
        case .structure(let fields): return "{" + fields.map { "\($0.name)=\(text($0.value))" }.joined(separator: " ") + "}"
        case .map(let entries, let count): return "<" + entries.map { "\(text($0.key))→\(text($0.value))" }.joined(separator: " ") + ">" + (entries.count < count ? "/\(count)" : "")
        case .union(let tag, let value): return "\(tag):\(text(value))"
        }
    }

    @Test func handMadeCases() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let result = try #require(await session.run("""
            SELECT * FROM (VALUES
              (1, [{'a': 1, 'b': 'x, "y" {z}'}, {'a': NULL, 'b': NULL}, NULL], {'l': [1.50::DECIMAL(9,2), NULL], 'm': MAP {'k': [true]}}, [[1, 2], [], NULL, [3]],
               MAP {{'p': 1}: DATE '2024-02-29'}, union_value(num := 170141183460469231731687303715884105727::HUGEINT)::UNION(num HUGEINT, str VARCHAR), [1, 2, 3]::INTEGER[3], 'plain'),
              (2, [], {'l': [], 'm': MAP {}}, [], MAP {}, union_value(str := 'it''s')::UNION(num HUGEINT, str VARCHAR), [NULL, 5, 6]::INTEGER[3], NULL),
              (3, NULL, NULL, NULL, NULL, NULL, NULL, 'x')
            ) t(id, list_of_structs, struct_of_lists, nested_lists, map_with_struct_keys, a_union, fixed, s)
            ORDER BY id
            """, onProgress: nil).result)
        #expect(result.columns.map(\.nestedKind) == [nil, .list, .structure, .list, .map, .union, .array, nil])
        let page = try await result.page(offset: 0, count: 10, structured: true)
        #expect(page.structuredColumns == [1, 2, 3, 4, 5, 6])
        #expect(page.nested(row: 0, column: 0) == nil && page.nested(row: 0, column: 7) == nil)          // not nested: text only
        func show(_ row: Int, _ column: Int) -> String { page.nested(row: row, column: column).map(NestedValues.text) ?? "-" }
        // Strings with commas, quotes and braces are one leaf each; NULLs at every level.
        #expect(show(0, 1) == "[{a=1·n b=x, \"y\" {z}·s} {a=∅ b=∅} ∅]")
        #expect(show(0, 2) == "{l=[1.50·n ∅] m=<k·s→[true·b]>}")
        #expect(show(0, 3) == "[[1·n 2·n] [] ∅ [3·n]]")
        #expect(show(0, 4) == "<{p=1·n}→2024-02-29·t>")
        #expect(show(0, 5) == "num:170141183460469231731687303715884105727·n")         // exact
        #expect(show(0, 6) == "[1·n 2·n 3·n]")
        #expect(show(1, 1) == "[]" && show(1, 2) == "{l=[] m=<>}" && show(1, 4) == "<>")
        #expect(show(1, 5) == "str:it's·s" && show(1, 6) == "[∅ 5·n 6·n]")
        for column in 1...6 { #expect(show(2, column) == "∅") }
        // The text of the page is DuckDB's own, as before.
        #expect(page.text(row: 0, column: 3) == "[[1, 2], [], NULL, [3]]")
        // One cell on its own, and in SQL for copying.
        #expect(try await result.cell(row: 0, column: 3) == page.nested(row: 0, column: 3))
        #expect(try await result.cell(row: 0, column: 7) == .scalar(text: "plain", kind: .string))
        #expect(try await result.cell(row: 1, column: 7) == .null)
        #expect(try await result.cellSQLText(row: 0, column: 1) == "[{'a': 1, 'b': 'x, \"y\" {z}'}, {'a': NULL, 'b': NULL}, NULL]")
        #expect(try await result.cellSQLText(row: 0, column: 2) == "{'l': [1.50, NULL], 'm': MAP {'k': [true]}}")
        #expect(try await result.cellSQLText(row: 1, column: 5) == "union_value(\"str\" := 'it''s')")
        #expect(try await result.cellSQLText(row: 0, column: 0) == "1")
        #expect(try await result.cellSQLText(row: 0, column: 7) == "'plain'")
        #expect(try await result.cellSQLText(row: 2, column: 1) == "NULL")
        // What was copied gives the value back.
        let list = try await result.cellSQLText(row: 0, column: 1), structure = try await result.cellSQLText(row: 0, column: 2)
        #expect(try await scalar(session, "SELECT (\(list))[1].b || '|' || (\(structure)).l[1]::VARCHAR") == "x, \"y\" {z}|1.50")
        // A sorted handle gives the same structure in its own order.
        let backwards = try await result.sorted(by: [SortKey(column: 0, ascending: false)])
        #expect(try await backwards.page(offset: 2, count: 1, structured: true).nested(row: 0, column: 3) == page.nested(row: 0, column: 3))
        // Without asking, a page has none.
        #expect(try await result.page(offset: 0, count: 1).structuredColumns.isEmpty)
        await instance.close()
    }

    /// The instant of "[1970-01-01 09:00:00+09·t …": the first element of a list of TIMESTAMPTZ as it is shown, with its offset.
    private static func instant(ofFirstElement text: String) -> Date? {
        guard let match = text.firstMatch(of: #/^\[(\d{4})-(\d\d)-(\d\d) (\d\d):(\d\d):(\d\d)([+-])(\d\d)(?::(\d\d))?(?::(\d\d))?·t/#) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let parts = DateComponents(year: Int(match.1), month: Int(match.2), day: Int(match.3), hour: Int(match.4), minute: Int(match.5), second: Int(match.6))
        guard let written = calendar.date(from: parts) else { return nil }
        let offset = (Int(match.8) ?? 0) * 3600 + (match.9.flatMap { Int($0) } ?? 0) * 60 + (match.10.flatMap { Int($0) } ?? 0)
        return written.addingTimeInterval(TimeInterval(match.7 == "-" ? offset : -offset))
    }

    @Test func theTagOfAUnionIsANameInTheSQLThatIsCopied() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        for tag in ["my tag", "select", "Order", "it\"s", "plain"] {
            let quoted = "\"" + tag.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            let written = NestedValue.union(tag: tag, value: .scalar(text: "1", kind: .number)).sqlText
            #expect(written == "union_value(\(quoted) := 1)")
            // DuckDB reads it back as the same value.
            #expect(try await scalar(session, "SELECT union_tag(\(written))") == tag, "\(written)")
        }
        await instance.close()
    }

    @Test func everyNestedTypeOfDuckDBsOwnTestRows() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let result = try #require(await session.run("SELECT * FROM test_all_types()", onProgress: nil).result)
        let page = try await result.page(offset: 0, count: 3, structured: true)
        let nested = result.columns.indices.filter { result.columns[$0].nestedKind != nil }
        #expect(page.structuredColumns == nested)
        #expect(nested.count >= 18)
        func column(_ name: String) throws -> Int { try #require(result.columns.firstIndex { $0.name == name }) }
        func show(_ name: String, _ row: Int) throws -> String { NestedValues.text(try #require(page.nested(row: row, column: try column(name)))) }
        #expect(try show("int_array", 1) == "[42·n 999·n ∅ ∅ -42·n]")
        #expect(try show("double_array", 1) == "[42.0·n nan·n inf·n -inf·n ∅ -42.0·n]")
        // A TIMESTAMPTZ is shown in the time zone of the Mac (the epoch is 31 December 1969 west of
        // Greenwich, "1970-01-01 09:00:00+09" in Tokyo): what is held is the instant, not the day it is written with.
        let instants = try show("timestamptz_array", 1)
        #expect(Self.instant(ofFirstElement: instants) == Date(timeIntervalSince1970: 0), "\(instants)")
        #expect(Self.instant(ofFirstElement: "[1969-12-31 16:00:00-08·t ∅]") == Date(timeIntervalSince1970: 0) && Self.instant(ofFirstElement: "[1970-01-01 05:30:00+05:30·t]") == Date(timeIntervalSince1970: 0))
        #expect(try show("struct", 1) == "{a=42·n b=🦆🦆🦆🦆🦆🦆·s}")
        #expect(try show("struct_of_arrays", 0) == "{a=∅ b=∅}")
        #expect(try show("array_of_structs", 1) == "[{a=∅ b=∅} {a=42·n b=🦆🦆🦆🦆🦆🦆·s} ∅]")
        #expect(try show("map", 1) == "<key1·s→🦆🦆🦆🦆🦆🦆·s key2·s→goose·s>")
        #expect(try show("union", 0) == "name:Frank·s" && (try show("union", 1)) == "age:5·n")
        #expect(try show("fixed_nested_int_array", 0) == "[[∅ 2·n 3·n] ∅ [∅ 2·n 3·n]]")
        #expect(try show("list_of_fixed_int_array", 1) == "[[4·n 5·n 6·n] [∅ 2·n 3·n] [4·n 5·n 6·n]]")
        #expect(try show("nested_int_array", 0) == "[]")
        // The third row of the test rows is NULL everywhere.
        for index in nested { #expect(page.nested(row: 2, column: index) == .null, "\(result.columns[index].name)") }
        // No structured value was cut, and every one in SQL is accepted by DuckDB as a value.
        for index in nested {
            for row in 0..<2 {
                let value = try #require(page.nested(row: row, column: index))
                #expect(!value.isTruncated)
                #expect(await session.check("SELECT \(value.sqlText)", policy: .standard).isValidForTests, "\(result.columns[index].name): \(value.sqlText)")
            }
        }
        await instance.close()
    }

    @Test func boundsHoldAndTheInspectorSeesItAll() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let result = try #require(await session.run("""
            SELECT range(5000) AS long, [[[[[[[[[[[[[[[[[[[[1]]]]]]]]]]]]]]]]]]]] AS deep, repeat('ü', 10000) AS wide, [repeat('x', 10000)] AS wide_leaf,
                   list_transform(range(600), lambda i: {'n': i, 'tags': [i, i + 1, i + 2]}) AS many
            """, onProgress: nil).result)
        let page = try await result.page(offset: 0, count: 1, structured: true)
        guard case .list(let elements, let count)? = page.nested(row: 0, column: 0) else { Issue.record("not a list"); return }
        #expect(elements.count == 200 && count == 5000)                  // the first 200, and the real length
        #expect(page.nested(row: 0, column: 0)?.isTruncated == true)
        // Deeper than the bound: cut, and marked.
        var depth = 0
        var value = try #require(page.nested(row: 0, column: 1))
        while case .list(let inner, _) = value, let first = inner.first { value = first; depth += 1 }
        #expect(value == .truncated && depth == 17)
        // A long leaf is cut; so is a cell with too many values in all.
        guard case .list(let leaves, _)? = page.nested(row: 0, column: 3), case .scalar(let cut, _)? = leaves.first else { Issue.record("no leaf"); return }
        #expect(cut.count == 4001 && cut.hasSuffix("…"))
        #expect(page.nested(row: 0, column: 4)?.isTruncated == true)
        #expect(page.nested(row: 0, column: 2) == nil)                   // text is not nested; a page has its beginning
        #expect(page.text(row: 0, column: 2)?.count == ResultPage.defaultTextLimit && page.fullLength(row: 0, column: 2) == 10000)
        // The inspector's cell is the whole value.
        guard case .list(let all, let total) = try await result.cell(row: 0, column: 0) else { Issue.record("not a list"); return }
        #expect(all.count == 5000 && total == 5000)
        let whole = try await result.cell(row: 0, column: 4)
        #expect(!whole.isTruncated)
        guard case .list(let structs, _) = whole, case .structure(let fields)? = structs.last else { Issue.record("no structs"); return }
        #expect(fields.map(\.name) == ["n", "tags"] && NestedValues.text(fields[1].value) == "[599·n 600·n 601·n]")
        var deepest = try await result.cell(row: 0, column: 1)
        while case .list(let inner, _) = deepest, let first = inner.first { deepest = first }
        #expect(deepest == .scalar(text: "1", kind: .number))
        await instance.close()
    }

    /// One cell is read at the bounds of a cell whatever its type: a text of more than they allow comes as its
    /// beginning, marked, and not as hundreds of megabytes for an inspector to lay out.
    @Test func aTextLongerThanACellIsReadAtIsCutLikeALeaf() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let bound = NestedBounds.cell.textLength
        let result = try #require(await session.run("SELECT repeat('x', \(bound + 100)) AS t, repeat('y', 5000) AS s", onProgress: nil).result)
        guard case .scalar(let text, _) = try await result.cell(row: 0, column: 0) else { Issue.record("no text"); return }
        #expect(text.utf16.count == bound + 1 && text.hasSuffix("…"))
        #expect(try await result.cell(row: 0, column: 0).isCut(at: .cell))
        // One that fits is whole, and a page without a limit still has all of the long one.
        #expect(try await result.cell(row: 0, column: 1) == .scalar(text: String(repeating: "y", count: 5000), kind: .string))
        #expect(try await result.page(offset: 0, count: 1, structured: false, textLimit: nil).text(row: 0, column: 0)?.utf16.count == bound + 100)
        await instance.close()
    }

    /// The most frequent values of a column are for a line each on a card: of texts of megabytes their beginnings
    /// are kept, marked, and not five whole ones a column for as long as the result is there.
    @Test func theMostFrequentValuesOfAColumnOfLongTextsAreKeptAsTheirBeginnings() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let bound = LocalStatistics.topValueLength
        let result = try #require(await session.run("SELECT repeat(chr(97 + (range % 3)::INTEGER), 2000000) AS t, 'short' AS s FROM range(9)", onProgress: nil).result)
        let top = try await result.statistics.topValues(limit: 5)
        let long = try #require(top.first { $0.column == 0 })
        #expect(long.entries.map(\.count) == [3, 3, 3])
        #expect(long.entries.allSatisfy { ($0.value ?? "").utf16.count == bound + 1 && ($0.value ?? "").hasSuffix("…") })
        #expect(long.entries.map { $0.value?.first } == ["a", "b", "c"])
        #expect(top.first { $0.column == 1 }?.entries == [.init(value: "short", count: 9)])
        await instance.close()
    }

    /// A number too large for the arithmetic of the Column Explorer costs its own mean and histogram, not the
    /// cards of every column.
    @Test func aNumberBeyondTheRangeOfADoubleDoesNotFailTheStatisticsOfEveryColumn() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let result = try #require(await session.run("SELECT range AS a, ('1' || repeat('0', 400))::BIGNUM AS b FROM range(10)", onProgress: nil).result)
        let summary = try await result.statistics.summary()
        #expect(summary.count == 2 && summary[0].mean == 4.5 && summary[1].rowCount == 10 && summary[1].mean == nil, "\(summary)")
        let histograms = try await result.statistics.histograms(binCount: 5)
        #expect(histograms.first { $0.column == 0 }?.bins.count == 5)
        await instance.close()
    }

    @Test func columnHeadersJSONAndResultsInMemory() async throws {
        #expect(ResultColumn(name: "c", typeName: "STRUCT(a INTEGER, b VARCHAR, \"c d\" DECIMAL(12,2)[], e MAP(VARCHAR, INTEGER), f DATE)[]", typeClass: .nested).shortTypeName == "STRUCT(a, b, c d, … 5 fields)[]")
        #expect(ResultColumn(name: "c", typeName: "STRUCT(a INTEGER, b VARCHAR)", typeClass: .nested).shortTypeName == "STRUCT(a, b)")
        #expect(ResultColumn(name: "c", typeName: "MAP(VARCHAR, STRUCT(x INTEGER))", typeClass: .nested).shortTypeName == "MAP(VARCHAR, …)")
        #expect(ResultColumn(name: "c", typeName: "MAP(VARCHAR, INTEGER[])", typeClass: .nested).shortTypeName == "MAP(VARCHAR, …)")
        #expect(ResultColumn(name: "c", typeName: "UNION(num HUGEINT, str VARCHAR)", typeClass: .nested).nestedKind == .union)
        #expect(ResultColumn(name: "c", typeName: "INTEGER[3][]", typeClass: .nested).shortTypeName == "INTEGER[3][]")
        #expect(ResultColumn(name: "c", typeName: "ENUM('a,b', 'c(d')", typeClass: .other).nestedKind == nil)
        #expect(ResultColumn(name: "c", typeName: "DECIMAL(12,2)", typeClass: .number).shortTypeName == "DECIMAL(12,2)")

        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        // JSON is a scalar whose kind says that it is JSON; inside a struct too.
        let json = try #require(await session.run("SELECT '{\"a\": [1, 2]}'::JSON AS j, {'doc': '[1]'::JSON} AS s", onProgress: nil).result)
        #expect(json.columns[0].nestedKind == nil)
        #expect(try await json.cell(row: 0, column: 0) == .scalar(text: "{\"a\": [1, 2]}", kind: .json))
        #expect(try await json.page(offset: 0, count: 1, structured: true).nested(row: 0, column: 1) == .structure([NestedField(name: "doc", value: .scalar(text: "[1]", kind: .json))]))
        // Inside a transaction of the user's as well.
        _ = await session.run("BEGIN", onProgress: nil)
        let inside = try #require(await session.run("SELECT [1, 2] AS l, 5 AS n", onProgress: nil).result)
        #expect(try await inside.page(offset: 0, count: 1, structured: true).structuredColumns == [0])
        #expect(try await inside.cellSQLText(row: 0, column: 1) == "5")
        _ = await session.run("ROLLBACK", onProgress: nil)
        // And for the rows of a statement that is not a query.
        _ = await session.run("CREATE TABLE things (n INTEGER, tags VARCHAR[])", onProgress: nil)
        let returned = try #require(await session.run("INSERT INTO things VALUES (1, ['a', 'b']) RETURNING n, tags, {'n': n} AS s", onProgress: nil).result)
        #expect(returned.columns.map(\.typeName) == ["INTEGER", "VARCHAR[]", "STRUCT(n INTEGER)"] && returned.columns[1].nestedKind == .list)
        let rows = try await returned.page(offset: 0, count: 1, structured: true)
        #expect(rows.structuredColumns == [1, 2])
        #expect(rows.nested(row: 0, column: 1) == .list([.scalar(text: "a", kind: .string), .scalar(text: "b", kind: .string)], count: 2))
        #expect(try await returned.cellSQLText(row: 0, column: 2) == "{'n': 1}")
        await instance.close()
    }

    @Test func aPageOfListsOfAHundredStructsIsStillQuick() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let result = try #require(await session.run("""
            SELECT i, list_transform(range(100), lambda j: {'id': i * 100 + j, 'name': 'item ' || j, 'price': (j * 1.25)::DECIMAL(9,2)}) AS items,
                   {'a': i, 'b': [i, i + 1], 'c': 'text'} AS s, MAP {'k' || i: i} AS m, 'plain ' || i AS t
            FROM range(5000) r(i)
            """, onProgress: nil).result)
        func time(_ structured: Bool) async throws -> Double {
            var best = Double.infinity
            for offset in [0, 1500, 3000, 4500] {
                let started = Date()
                let page = try await result.page(offset: offset, count: 500, structured: structured)
                best = min(best, Date().timeIntervalSince(started))
                #expect(page.rowCount == 500 && page.structuredColumns == (structured ? [1, 2, 3] : []))
            }
            return best
        }
        let plain = try await time(false), structured = try await time(true)
        print("page of 500 rows, three nested columns (lists of 100 structs): text \(String(format: "%.1f", plain * 1000)) ms, with structure \(String(format: "%.1f", structured * 1000)) ms")
        #expect(structured < TestTiming.bound(2.0))
        await instance.close()
    }

    @Test func theMockHasStructureForItsNestedColumns() async throws {
        let engine = MockEngine()
        let instance = try await engine.open(.memory, options: InstanceOptions())
        let result = try #require(await (try instance.newSession()).run("SELECT * FROM orders", onProgress: nil).result)
        let page = try await result.page(offset: 10, count: 5, structured: true)
        #expect(page.structuredColumns == [9, 10, 24, 25])
        #expect(page.nested(row: 0, column: 9) == .list([.scalar(text: "tag_0", kind: .string), .scalar(text: "tag_3", kind: .string)], count: 2))
        guard case .structure(let fields)? = page.nested(row: 0, column: 10) else { Issue.record("no struct"); return }
        #expect(fields.map(\.name) == ["city", "zip"])
        #expect(try await result.cell(row: 10, column: 9) == page.nested(row: 0, column: 9))
        #expect(try await result.cellSQLText(row: 10, column: 10) == "{'city': 'Amsterdam', 'zip': '1010'}")
        #expect(try await result.cellSQLText(row: 10, column: 0) == "11")
    }
}

extension StatementCheck {
    var isValidForTests: Bool { if case .valid = self { return true }; return false }
}
