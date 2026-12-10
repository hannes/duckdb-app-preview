// Suggestions: DuckDB's list, ordered by what the statement reads, with detail and documentation.
import Foundation
import Testing
@testable import DuckDBEngine

@Suite struct Suggestions {
    static func prepared() async throws -> (Scratch, Instance) {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        for sql in ["CREATE SCHEMA sales",
                    "CREATE TABLE customers (customer_id INTEGER, customer_name VARCHAR, country VARCHAR, \"Sign Up\" DATE)",
                    "CREATE TABLE sales.orders (order_id BIGINT, customer_id INTEGER, order_total DECIMAL(12,2), ordered_at TIMESTAMP)",
                    "CREATE TABLE unrelated (customer_code VARCHAR, other INTEGER)",
                    "CREATE VIEW customer_names AS SELECT customer_name FROM customers"] {
            _ = await session.run(sql, onProgress: nil)
        }
        return (scratch, instance)
    }
    /// Suggestions for the text up to the `|` in it.
    static func ask(_ instance: Instance, _ marked: String, limit: Int = 12) async -> (text: String, items: [Suggestion]) {
        let cursor = (marked as NSString).range(of: "|").location
        let text = marked.replacingOccurrences(of: "|", with: "")
        return (text, await instance.completion.suggestions(for: text, cursor: cursor, limit: limit))
    }

    @Test func behindAnAliasOnlyThatTablesColumns() async throws {
        let (_, instance) = try await Suggestions.prepared()
        let (text, items) = await Suggestions.ask(instance, "SELECT * FROM customers c JOIN sales.orders o ON c.|")
        #expect(items.map(\.label) == ["customer_id", "customer_name", "country", "Sign Up"])
        #expect(items.allSatisfy { $0.kind == .column })
        #expect(items[0].detail == "INTEGER · customers")
        #expect(items[3].insertText == "\"Sign Up\"")                // a name that needs quotes gets them
        #expect(items[0].replace == (text as NSString).length..<(text as NSString).length)
        let orders = await Suggestions.ask(instance, "SELECT o.ord| FROM customers c JOIN sales.orders o USING (customer_id)").items
        #expect(orders.map(\.label) == ["order_id", "order_total", "ordered_at"])
        #expect(orders[1].detail == "DECIMAL(12,2) · orders")
        // By the table's own name, and a schema gives its tables.
        #expect(await Suggestions.ask(instance, "SELECT customers.cou| FROM customers").items.map(\.label) == ["country"])
        let schema = await Suggestions.ask(instance, "SELECT * FROM sales.|").items
        #expect(schema.map(\.label) == ["orders"])
        #expect(schema[0].kind == .table && schema[0].detail?.hasPrefix("sales · table") == true)
        await instance.close()
    }

    /// A table whose name has a quote in it, written with the quote twice: the name before the dot is the whole name.
    @Test func aQuotedNameWithAQuoteInItIsTheNameBeforeTheDot() async throws {
        let (_, instance) = try await Suggestions.prepared()
        let session = try instance.newSession()
        for sql in ["CREATE TABLE \"six\"\"inch\" (width INTEGER, weight INTEGER)", "CREATE TABLE inch (other INTEGER)"] { _ = await session.run(sql, onProgress: nil) }
        let items = await Suggestions.ask(instance, "SELECT \"six\"\"inch\".w| FROM \"six\"\"inch\"").items
        #expect(items.map(\.label) == ["width", "weight"])
        #expect(await Suggestions.ask(instance, "SELECT \"Sign Up\" FROM customers WHERE customers.cou|").items.map(\.label) == ["country"])
        await instance.close()
    }

    @Test func theStatementsOwnColumnsComeFirstWithTheirTypes() async throws {
        let (_, instance) = try await Suggestions.prepared()
        let (text, items) = await Suggestions.ask(instance, "SELECT 'ü🦆', cust| FROM customers c JOIN sales.orders o USING (customer_id)", limit: 20)
        // customer_id is in both tables: once for each, written with its alias; customer_name is in one.
        #expect(Array(items.prefix(3)).map(\.insertText) == ["c.customer_id", "customer_name", "o.customer_id"])
        #expect(items[1].detail == "VARCHAR · customers")
        #expect(substring(text, items[0].replace) == "cust")
        // The table and the view of that name follow; the column of a table that is not read comes last, marked.
        #expect(items.contains { $0.label == "customers" && $0.kind == .table && $0.detail?.contains("table") == true })
        #expect(items.contains { $0.label == "customer_names" && $0.kind == .view })
        // (DuckDB's own list is a best-of; when the column of the table that is not read is in it, it is behind and marked.)
        if let stranger = items.firstIndex(where: { $0.label == "customer_code" }) {
            #expect(stranger > 2 && items[stranger].detail == "not in this statement's tables")
        }
        #expect(!items.dropFirst(3).contains { $0.label == "customer_name" })          // not twice
        // After WHERE with nothing typed: the columns of the statement's tables.
        let empty = await Suggestions.ask(instance, "SELECT * FROM unrelated WHERE |").items
        #expect(Array(empty.prefix(2)).map(\.label) == ["customer_code", "other"])
        await instance.close()
    }

    @Test func functionsKeywordsAndCTEs() async throws {
        let (_, instance) = try await Suggestions.prepared()
        let functions = await Suggestions.ask(instance, "SELECT strft|").items
        let strftime = try #require(functions.first { $0.label == "strftime" })
        #expect(strftime.kind == .function && strftime.insertText == "strftime(")
        #expect(strftime.detail?.hasPrefix("strftime(") == true && strftime.detail?.contains("→ VARCHAR") == true)
        #expect(strftime.documentation?.isEmpty == false)
        let tableFunction = try #require(await Suggestions.ask(instance, "SELECT * FROM read_cs|").items.first { $0.label == "read_csv" })
        #expect(tableFunction.kind == .tableFunction)
        // Keywords in the case that was begun, with the space DuckDB wants after them.
        #expect(await Suggestions.ask(instance, "SEL|").items.first?.insertText == "SELECT ")
        #expect(await Suggestions.ask(instance, "sel|").items.first?.insertText == "select ")
        let order = await Suggestions.ask(instance, "SELECT * FROM customers ORDER BY country DE|").items
        #expect(order.first?.label == "DESC")
        // A CTE of the statement is a table, and says where it is from.
        let cte = await Suggestions.ask(instance, "WITH recent AS (SELECT * FROM sales.orders) SELECT * FROM rec|").items
        let recent = try #require(cte.first { $0.label == "recent" })
        #expect(recent.kind == .table && recent.detail == "defined in this statement (WITH)")
        // Settings and the limit.
        #expect(await Suggestions.ask(instance, "SET enable_prog|").items.first?.kind == .setting)
        #expect(await Suggestions.ask(instance, "SELECT c| FROM customers", limit: 3).items.count == 3)
        #expect(await Suggestions.ask(instance, "SELECT c| FROM customers", limit: 0).items.isEmpty)
        await instance.close()
    }

    /// A table or view of another database that is attached (the views of dropped files are in one, `files`): it is
    /// offered by its name where a table goes, and what is put in is the name that runs, `files.penguins`.
    @Test func aViewOfAnAttachedDatabaseIsOfferedWithItsDatabase() async throws {
        let (scratch, instance) = try await Suggestions.prepared()
        defer { _ = scratch }
        let session = try instance.newSession()
        for sql in ["ATTACH ':memory:' AS files", "CREATE VIEW files.penguins AS SELECT 1 AS island, 2 AS \"body mass\"", "CREATE TABLE files.\"pen pals\" (a INTEGER)"] {
            #expect(await session.run(sql, onProgress: nil).error == nil)
        }
        let (text, items) = await Suggestions.ask(instance, "SELECT * FROM pen|")
        let view = try #require(items.first { $0.label == "penguins" }, "\(items.map(\.label))")
        #expect(view.kind == .table || view.kind == .view)
        #expect(view.insertText == "files.penguins")
        #expect(view.detail?.contains("files") == true, "\(view.detail ?? "")")
        #expect(view.replace == (text as NSString).length - 3..<(text as NSString).length)
        #expect(items.first { $0.label == "pen pals" }?.insertText == "files.\"pen pals\"")
        // The statement that is completed that way runs, and its columns are known behind it.
        let ran = await session.run("SELECT island FROM files.penguins", onProgress: nil)
        #expect(ran.error == nil)
        let columns = await Suggestions.ask(instance, "SELECT isl| FROM files.penguins").items
        #expect(columns.first?.label == "island")
        // Behind the database's name: its tables, as they are.
        let behind = await Suggestions.ask(instance, "SELECT * FROM files.pen|").items
        #expect(behind.map(\.label).sorted() == ["pen pals", "penguins"] && behind.first { $0.label == "penguins" }?.insertText == "penguins")
        // A table of the window's own database stays as it is; one in another schema of it is written with the schema.
        let own = await Suggestions.ask(instance, "SELECT * FROM cust|").items
        #expect(own.first { $0.label == "customers" }?.insertText == "customers")
        let other = await Suggestions.ask(instance, "SELECT * FROM ord|").items
        #expect(other.first { $0.label == "orders" }?.insertText == "sales.orders")
        await instance.close()
    }

    @Test func aNewTableIsKnownAfterTheStatementThatMadeIt() async throws {
        let (_, instance) = try await Suggestions.prepared()
        #expect(!(await Suggestions.ask(instance, "SELECT * FROM brand_n|").items.contains { $0.label == "brand_new" }))
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE brand_new (fresh_column INTEGER)", onProgress: nil)
        let items = await Suggestions.ask(instance, "SELECT fre| FROM brand_new").items
        #expect(items.first?.label == "fresh_column" && items.first?.detail == "INTEGER · brand_new")
        await instance.close()
    }

    @Test func theyAreQuickEnoughForEveryKeystroke() async throws {
        let (_, instance) = try await Suggestions.prepared()
        let typed = "SELECT c.customer_name, sum(o.order_total) AS total FROM customers c JOIN sales.orders o ON c.customer_id = o.customer_id WHERE c.country = 'NL' GROUP BY ALL ORDER BY total DESC"
        _ = await instance.completion.suggestions(for: typed, cursor: 5, limit: 20)        // the first call reads the catalog and the functions
        let started = Date()
        for cursor in 1...(typed as NSString).length { _ = await instance.completion.suggestions(for: typed, cursor: cursor, limit: 20) }
        let each = Date().timeIntervalSince(started) / Double((typed as NSString).length)
        print("suggestions: \(String(format: "%.2f", each * 1000)) ms per keystroke over \((typed as NSString).length) prefixes")
        #expect(each < TestTiming.bound(0.05))
        await instance.close()
    }
}
