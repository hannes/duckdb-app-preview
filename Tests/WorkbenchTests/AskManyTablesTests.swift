// What the model is told about a database of more tables than its context holds: the tables that fit with their
// columns, then names as far as their share of the context goes, then how many more there are and how to find one.
// And that nothing of this touches a database that fits: its text is pinned here to the byte.
import Assistant
import DuckDBEngine
import Foundation
import Testing
@testable import Workbench

@MainActor
private func tools(_ window: DatabaseWindowModel) throws -> AskTools {
    let instance = try #require(window.instance)
    let tools = AskTools(instance: instance, session: try instance.newSession(), syntax: window.engine.syntax, policy: AskPolicy.policy(from: .standard), knowledge: nil)
    // (Not the machine's load: the two seconds for a table's first rows run out when all tests run at once.)
    tools.sampleSeconds = 600
    return tools
}

@MainActor
private func window(_ scratch: QAScratch, _ statements: [String]) async throws -> DatabaseWindowModel {
    let window = try await scratch.window(.memory, persistent: false)
    let session = try #require(window.selectedTab?.session)
    for statement in statements {
        if case .failed(let error) = await session.run(statement, onProgress: nil).status { Issue.record("\(error)") }
    }
    await window.waitForCatalog()
    return window
}

private let small = [
    "CREATE TABLE customers AS SELECT i AS customer_id, ['Germany', 'Netherlands', 'France', 'Japan'][1 + i % 4] AS country FROM range(1, 201) t(i)",
    "CREATE TABLE orders AS SELECT i AS order_id, 1 + i % 200 AS customer_id, (10 + i % 90)::DECIMAL(12,2) AS order_total FROM range(1, 5001) t(i)",
    "COMMENT ON COLUMN orders.order_total IS 'in euros'",
    "CREATE TABLE returns AS SELECT i AS order_id, 'broken' AS reason FROM range(1, 4) t(i)",
    "CREATE TABLE stock (item VARCHAR, pieces INTEGER)",
]

/// Tables of two columns, their names of 28 characters: 3,000 of them are 90,000 characters of names alone.
private func many(_ count: Int) -> [String] {
    (0..<count).map { "CREATE TABLE shipment_ledger_archive_\(String(format: "%04d", $0)) (parcel BIGINT, weight_\($0) DOUBLE)" }
}

@Suite @MainActor struct AskingWithManyTables {
    /// The text for a database that fits, as it was before the list of names had an end: with every table in full, and
    /// with a context so small that three of the four are only named. A question that names a table changes neither.
    @Test func aDatabaseThatFitsIsToldAsBeforeToTheByte() async throws {
        let scratch = try QAScratch()
        let tools = try tools(try await window(scratch, small))
        let full = """
        Tables by size: orders (5K rows), customers (200 rows), returns (3 rows), stock (0 rows). Use the table the question is about (its name says so); a much smaller table with similar columns is usually a selection from it, not the data.

        customers (table, about 200 rows)
          customer_id BIGINT  e.g. 1, 2, 3
          country VARCHAR  e.g. Netherlands, France, Japan

        orders (table, about 5K rows)
          order_id BIGINT  e.g. 1, 2, 3
          customer_id BIGINT  e.g. 2, 3, 4
          order_total DECIMAL(12,2) -- in euros  e.g. 11.00, 12.00, 13.00

        returns (table, about 3 rows)
          order_id BIGINT  e.g. 1, 2, 3
          reason VARCHAR  e.g. broken

        stock (table, about 0 rows)
          item VARCHAR
          pieces INTEGER
        """
        let cut = """
        Tables by size: orders (5K rows), customers (200 rows), returns (3 rows), stock (0 rows). Use the table the question is about (its name says so); a much smaller table with similar columns is usually a selection from it, not the data.

        customers (table, about 200 rows)
          customer_id BIGINT  e.g. 1, 2, 3
          country VARCHAR  e.g. Netherlands, France, Japan

        More tables (ask about them by name): orders, returns, stock
        """
        let whole = await tools.schemaDigest()
        #expect(whole == full, "\(whole)")
        let short = await tools.schemaDigest(maxCharacters: 100)
        #expect(short == cut, "\(short)")
        #expect(await tools.schemaDigest(question: "How many pieces of stock are there, and how many returns?") == full)
        #expect(await tools.schemaDigest(maxCharacters: 100, question: "How many pieces of stock are there, and how many returns?") == cut)
    }

    /// A list of names that fits its share of the context is given whole, as it was: here 100 names of 2,890 characters
    /// in a share of 8,192.
    @Test func aListOfNamesThatFitsIsGivenWhole() async throws {
        let scratch = try QAScratch()
        let tools = try tools(try await window(scratch, many(100)))
        let digest = await tools.schemaDigest(maxCharacters: 16_384, sampledTables: 0)
        let names = (0..<100).map { "shipment_ledger_archive_\(String(format: "%04d", $0))" }
        let blocks = names.map { name in "\(name) (table, about 0 rows)\n  parcel BIGINT\n  weight_\(Int(name.suffix(4))!) DOUBLE" }
        #expect(digest.hasSuffix(blocks.joined(separator: "\n\n")) && !digest.contains("More tables"), "\(digest.suffix(300))")
        let tight = await tools.schemaDigest(maxCharacters: 6_000, sampledTables: 0)
        let told = tight.components(separatedBy: " (table, about 0 rows)").count - 1
        #expect(told > 20 && told < 100)
        #expect(tight.hasSuffix("\n\nMore tables (ask about them by name): " + names.dropFirst(told).joined(separator: ", ")), "\(tight.suffix(300))")
        #expect(await tools.schemaDigest(maxCharacters: 6_000, sampledTables: 0, question: "What is in shipment_ledger_archive_0099?") == tight)
    }

    /// evaluation: in a database of 5,000 tables every question ended "This got too long for the model to keep in mind".
    @Test func thousandsOfTablesFitTheModelAndATableNamedInTheQuestionIsTold() async throws {
        let scratch = try QAScratch()
        let window = try await window(scratch, many(3_000))
        let tools = try tools(window)
        let digest = await tools.schemaDigest(maxCharacters: 16_384, sampledTables: 0)
        // The tables in full (one may go over), the names in half as much again, and the two sentences around them.
        #expect(digest.count < 16_384 + 8_192 + 2_000, "\(digest.count)")
        let tail = String(digest.suffix(400))
        let match = try #require(tail.range(of: #", and ([0-9,]+) more tables \(.*\)$"#, options: .regularExpression), "\(tail)")
        // Every table is told in full, named, or counted.
        let counted = Int(tail[match].split(separator: " ")[2].replacingOccurrences(of: ",", with: ""))!
        let full = digest.components(separatedBy: " (table, about 0 rows)").count - 1
        let list = try #require(digest.range(of: "More tables (ask about them by name): "))
        let named = digest[list.upperBound...].components(separatedBy: ", ").filter { $0.hasPrefix("shipment_ledger_archive_") }.count
        #expect(full + named + counted == 3_000 && named > 100, "\(full) \(named) \(counted)")
        // How the model finds a table it was not told of: it is said, with the statement.
        #expect(tail.contains("SELECT table_name, column_name, data_type FROM duckdb_columns() WHERE table_name ILIKE"))
        #expect(!digest.contains("shipment_ledger_archive_2987") && !digest.contains("weight_2987"))

        // A table past the end of the list that the question names is told with its columns; one it does not name is not.
        let asked = await tools.schemaDigest(maxCharacters: 16_384, sampledTables: 0, question: "What is the heaviest parcel in Shipment_Ledger_Archive_2987?")
        #expect(asked.contains("Named in the question:\nshipment_ledger_archive_2987 (table, about 0 rows)\n  parcel BIGINT\n  weight_2987 DOUBLE"), "\(asked.suffix(600))")
        #expect(!asked.contains("weight_2986") && asked.count < digest.count + 200)
        // A question that names very many of them does not bring the length back.
        let all = await tools.schemaDigest(maxCharacters: 16_384, sampledTables: 0, question: (2_000..<3_000).map { "shipment_ledger_archive_\($0)" }.joined(separator: " "))
        #expect(all.count < digest.count + 2_000, "\(all.count)")

        // The question itself, with the scripted model of 16,384 tokens: it is answered, not refused for its length.
        let assistant = MockAssistant.demo()
        let ask = window.ask
        ask.assistant = assistant
        ask.knowledge = InMemoryKnowledgeSource()
        ask.model = { MockModelLibrary.catalogue[1] }
        _ = try #require(ask.ask("How many parcels are in shipment_ledger_archive_2987?"))
        await ask.waitUntilIdle()
        let turn = try #require(ask.turns.last)
        #expect(turn.failureKind != "contextFull", "\(turn.failure ?? "")")
    }

    /// One table of very long column types and comments (a nested type of 400 fields, a comment of 5,000 characters)
    /// took as much as it was long, whatever the model's context: it is cut to its share where it does not fit, and
    /// told to the byte as it was where it does.
    @Test func oneTableOfVeryLongTypesAndCommentsIsCutToItsShare() async throws {
        let scratch = try QAScratch()
        let fields = (0..<400).map { "field_\($0) INTEGER" }.joined(separator: ", ")
        let note = String(repeating: "measured at the gate ", count: 250)
        let statements = ["CREATE TABLE a_first (id BIGINT, name VARCHAR)",
                          "CREATE TABLE b_wide (id BIGINT, payload STRUCT(\(fields)), remark VARCHAR, " + (0..<50).map { "extra_\($0) STRUCT(\(fields))" }.joined(separator: ", ") + ")",
                          "COMMENT ON COLUMN b_wide.remark IS '\(note)'",
                          "COMMENT ON TABLE b_wide IS '\(note)'",
                          "CREATE TABLE c_last (id BIGINT, day DATE)"]
        let tools = try tools(try await window(scratch, statements))
        let type = "STRUCT(\(fields))"
        let whole = "a_first (table, about 0 rows)\n  id BIGINT\n  name VARCHAR\n\n"
            + "b_wide (table, about 0 rows) -- \(note)\n  id BIGINT\n  payload \(type)\n  remark VARCHAR -- \(note)\n"
            + (0..<50).map { "  extra_\($0) \(type)" }.joined(separator: "\n")
            + "\n\nc_last (table, about 0 rows)\n  id BIGINT\n  day DATE"
        // Under the budget: as it always was.
        let roomy = await tools.schemaDigest(maxCharacters: 1_000_000, sampledTables: 0)
        #expect(roomy.hasSuffix("\n\n" + whole), "\(roomy.count) \(roomy.prefix(600))")

        // Over it: the table's part is cut, and says what it left out.
        for budget in [2_000, 12_000, 32_768] {
            let digest = await tools.schemaDigest(maxCharacters: budget, sampledTables: 0)
            let overview = try #require(digest.range(of: "\n\n"))
            let tables = digest[overview.upperBound...]
            #expect(tables.count <= budget + max(budget / 4, 2_000) + 200, "\(budget): \(tables.count)")
            #expect(tables.hasPrefix("a_first (table, about 0 rows)\n  id BIGINT\n  name VARCHAR\n\nb_wide (table, about 0 rows) -- \(note.prefix(120))…\n  id BIGINT\n  payload \(type.prefix(60))…\n  remark VARCHAR -- \(note.prefix(60))…\n  extra_0 \(type.prefix(60))…\n"), "\(tables.prefix(700))")
            #expect(tables.contains("c_last"))
            #expect(!tables.contains("field_20 "))
        }
        // The columns that do not fit even so are counted, with the way to see them.
        let tight = await tools.schemaDigest(maxCharacters: 2_000, sampledTables: 0)
        let count = try #require(tight.range(of: #"\n  and \d+ more columns \(see them with DESCRIBE b_wide\)"#, options: .regularExpression), "\(tight.suffix(500))")
        let left = Int(tight[count].split(separator: " ")[2]) ?? -1
        #expect(tight.components(separatedBy: "\n  extra_").count - 1 + 3 + left == 53, "\(left)")

        // A table named in the question, past the tables told in full, is held to its share too.
        let named = await tools.schemaDigest(maxCharacters: 20, sampledTables: 0, question: "what is in b_wide?")
        #expect(named.contains("Named in the question:\nb_wide (table, about 0 rows) -- \(note.prefix(120))…\n  id BIGINT\n  payload \(type.prefix(60))…"), "\(named.prefix(900))")
        #expect(named.count < 3_000, "\(named.count)")
    }
}
