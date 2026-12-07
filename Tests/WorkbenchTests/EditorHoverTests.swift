// Which word is a function to describe, and where the description comes from.
import Foundation
import Testing
import DuckDBEngine
import DuckDBEngineMock
@testable import Workbench

private final class FixedCompletion: Completion, @unchecked Sendable {
    func suggestions(for text: String, cursor: Int, limit: Int) async -> [Suggestion] {
        guard text.hasPrefix("SELECT ") else { return [] }
        let word = String(text.dropFirst(7))
        let all = [
            Suggestion(kind: .column, label: "sum", insertText: "sum", replace: 7..<cursor, detail: "INTEGER, t"),
            Suggestion(kind: .function, label: "sum", insertText: "sum(", replace: 7..<cursor, detail: "sum(arg) → DECIMAL"),
            Suggestion(kind: .function, label: "sum(", insertText: "sum(", replace: 7..<cursor, detail: "sum(arg) → DECIMAL", documentation: "Calculates the sum of all non-NULL values in arg."),
            Suggestion(kind: .function, label: "summary", insertText: "summary(", replace: 7..<cursor, detail: "summary(t)"),
            Suggestion(kind: .tableFunction, label: "read_csv", insertText: "read_csv(", replace: 7..<cursor, detail: "read_csv(path)", documentation: "Reads CSV files."),
        ]
        return all.filter { $0.label.lowercased().hasPrefix(word.lowercased()) }
    }
}

@Suite struct EditorHoverDocumentation {
    private func call(_ marked: String) -> String? {
        let offset = (marked as NSString).range(of: "|").location
        let snapshot = SyntaxSnapshot(text: marked.replacingOccurrences(of: "|", with: ""), syntax: editorSyntax)
        return FunctionLookup.call(at: offset, in: snapshot)?.name
    }

    @Test func aFunctionIsAWordBeforeAParenthesisThatIsNotGrammar() {
        #expect(call("select su|m(a) from t") == "sum")
        #expect(call("select sum|(a) from t") == "sum")
        #expect(call("select |sum(a) from t") == "sum")
        #expect(call("select sum (a), cou|nt (*) from t") == "count")
        #expect(call("select * from read_c|sv('a.csv')") == "read_csv")
        #expect(call("select left|(a, 1), replace|(a, 'x', 'y') from t") == "left")
        // Not functions.
        #expect(call("select a from t where a i|n (1, 2)") == nil)
        #expect(call("select sum(a) ov|er (order by b) from t") == nil)
        #expect(call("insert into t valu|es (1)") == nil)
        #expect(call("create table item|s (id integer)") == nil)
        #expect(call("insert into item|s (id) values (1)") == nil)
        #expect(call("with total|s (a) as (select 1) select * from totals") == nil)
        #expect(call("select a|mount from t") == nil)
        #expect(call("select sum(a|) from t") == nil)
        #expect(call("select 'sum|(a)' from t") == nil)
        #expect(call("select \"su|m\"(a) from t") == nil)
    }

    @Test func theCallAroundTheCursorAndItsArgument() {
        func around(_ marked: String) -> String? {
            let offset = (marked as NSString).range(of: "|").location
            let snapshot = SyntaxSnapshot(text: marked.replacingOccurrences(of: "|", with: ""), syntax: editorSyntax)
            return FunctionLookup.enclosingCall(at: offset, in: snapshot).map { "\($0.name) \($0.argument)" }
        }
        #expect(around("select substr(|") == "substr 0")
        #expect(around("select substr(name, |") == "substr 1")
        #expect(around("select substr(name, 2, le|n") == "substr 2")
        #expect(around("select substr(upper(na|me), 2)") == "upper 0")
        #expect(around("select substr(upper(name), |2)") == "substr 1")
        #expect(around("select substr(coalesce(a, b), [1, 2], |") == "substr 2")
        #expect(around("select * from read_csv('a.csv', |") == "read_csv 1")
        // Not in a call.
        #expect(around("select substr(name, 2) |") == nil)
        #expect(around("select a from t where a in (1, |") == nil)
        #expect(around("select (a + |") == nil)
        #expect(around("select substr('a, |") == nil)
        #expect(around("select 1; select |") == nil)
    }

    @Test func theWaysOfCallingAFunction() {
        let short = FunctionSignature(name: "substr", kind: .scalar, parameters: [.init(name: "string", type: "VARCHAR"), .init(name: "start", type: "BIGINT")], returnType: "VARCHAR", description: "Extract a substring.", examples: ["substr('Hello', 2)"])
        let long = FunctionSignature(name: "substr", kind: .scalar, parameters: short.parameters + [.init(name: "length", type: "BIGINT")], returnType: "VARCHAR")
        let line = FunctionSignatures.line(for: long)
        #expect(line.text == "substr(string VARCHAR, start BIGINT, length BIGINT) → VARCHAR")
        #expect(line.positional.map { (line.text as NSString).substring(with: $0) } == ["string VARCHAR", "start BIGINT", "length BIGINT"])
        // The way that has the argument the cursor is in.
        #expect(FunctionSignatures.fitting(1, among: [short, long]) == 0)
        #expect(FunctionSignatures.fitting(2, among: [short, long]) == 1)
        #expect(FunctionSignatures.fitting(7, among: [short, long]) == 0)
        #expect(FunctionSignatures.strong(argument: 2, named: nil, in: line, of: long).map { (line.text as NSString).substring(with: $0) } == "length BIGINT")
        #expect(FunctionSignatures.strong(argument: 3, named: nil, in: line, of: long) == nil)
        // Any number of arguments, and arguments by name.
        let concat = FunctionSignature(name: "concat", kind: .scalar, parameters: [.init(name: "value", type: "ANY")], varargs: "ANY", returnType: "VARCHAR")
        let concatLine = FunctionSignatures.line(for: concat)
        #expect(concatLine.text == "concat(value ANY, ... ANY) → VARCHAR")
        #expect(FunctionSignatures.strong(argument: 5, named: nil, in: concatLine, of: concat).map { (concatLine.text as NSString).substring(with: $0) } == "... ANY")
        let csv = FunctionSignature(name: "read_csv", kind: .table, parameters: [.init(name: "path", type: "VARCHAR")],
                                    namedParameters: [.init(name: "header", type: "BOOLEAN"), .init(name: "delim", type: "VARCHAR"), .init(name: "skip", type: "BIGINT")], returnType: "TABLE")
        let csvLine = FunctionSignatures.line(for: csv, namedLimit: 2)
        #expect(csvLine.text == "read_csv(path VARCHAR, header := BOOLEAN, delim := VARCHAR, … 1 more) → TABLE")
        #expect(FunctionSignatures.strong(argument: 1, named: "DELIM", in: csvLine, of: csv).map { (csvLine.text as NSString).substring(with: $0) } == "delim := VARCHAR")
        #expect(FunctionSignatures.fitting(3, among: [csv]) == 0)
        // The card: every way, what it does, an example.
        let card = FunctionSignatures.card(for: [short, long], range: 7..<13)
        #expect(card?.signature == "substr(string VARCHAR, start BIGINT) → VARCHAR\nsubstr(string VARCHAR, start BIGINT, length BIGINT) → VARCHAR")
        #expect(card?.text == "Extract a substring.\nsubstr('Hello', 2)")
        #expect(FunctionSignatures.card(for: [], range: 0..<1) == nil)
    }

    @Test func theArgumentThatIsGivenByName() {
        func named(_ marked: String) -> String? {
            let offset = (marked as NSString).range(of: "|").location
            return FunctionLookup.namedArgument(at: offset, in: SyntaxSnapshot(text: marked.replacingOccurrences(of: "|", with: ""), syntax: editorSyntax))
        }
        #expect(named("from read_csv('a.csv', header = |") == "header")
        #expect(named("from read_csv('a.csv', delim := ';', header = tr|") == "header")
        #expect(named("from read_csv('a.csv', |") == nil)
        #expect(named("from read_csv('a.csv', columns = {'a': 'INT'}, |") == nil)
        #expect(named("select substr(name, |") == nil)
    }

    @Test func theParameterOfASignature() {
        func parameter(_ index: Int, _ signature: String) -> String? { FunctionLookup.parameter(index, of: signature).map { (signature as NSString).substring(with: $0) } }
        let signature = "substr(string VARCHAR, start BIGINT, length BIGINT) → VARCHAR"
        #expect(parameter(0, signature) == "string VARCHAR")
        #expect(parameter(2, signature) == "length BIGINT")
        #expect(parameter(3, signature) == nil)
        #expect(parameter(4, "concat(value ANY, ...) → VARCHAR") == "...")
        #expect(parameter(1, "f(a DECIMAL(10, 2), b INTEGER[]) → X") == "b INTEGER[]")
        #expect(parameter(0, "now() → TIMESTAMP") == nil)
        #expect(parameter(0, "no parentheses") == nil)
    }

    @Test func theDescriptionIsTheEnginesForThatVeryName() async {
        let completion = FixedCompletion()
        let sum = await FunctionLookup.documentation(of: "SUM", range: 7..<10, completion: completion)
        #expect(sum == FunctionDocumentation(name: "sum", signature: "sum(arg) → DECIMAL", text: "Calculates the sum of all non-NULL values in arg.", range: 7..<10))
        let table = await FunctionLookup.documentation(of: "read_csv", range: 0..<8, completion: completion)
        #expect(table?.text == "Reads CSV files.")
        // A name that only begins like one, and a name the engine does not know.
        #expect(await FunctionLookup.documentation(of: "summar", range: 0..<6, completion: completion) == nil)
        #expect(await FunctionLookup.documentation(of: "nothing", range: 0..<7, completion: completion) == nil)
    }
}

/// Tables, views and columns under the pointer, from the catalog (the mock's).
@MainActor @Suite struct EditorHoverNames {
    final class Holder { var instance: Instance? }
    let holder = Holder()

    private func catalog() async throws -> CatalogIndex {
        let engine = MockEngine()
        engine.latency = 0
        let instance = try await engine.open(.memory, options: InstanceOptions())
        holder.instance = instance
        return CatalogIndex(try await instance.catalog.snapshot())
    }
    private func card(_ marked: String, _ catalog: CatalogIndex) -> FunctionDocumentation? {
        let offset = (marked as NSString).range(of: "|").location
        let snapshot = SyntaxSnapshot(text: marked.replacingOccurrences(of: "|", with: ""), syntax: editorSyntax)
        return NameLookup.name(at: offset, in: snapshot, catalog: catalog)?.card
    }

    @Test func tablesViewsAndColumns() async throws {
        let catalog = try await catalog()
        // A table where one is read from, with what was said about it and its columns.
        let customers = card("SELECT * FROM custo|mers", catalog)
        #expect(customers?.signature?.hasPrefix("main.customers  ·  table, ~5") == true && customers?.signature?.hasSuffix("000 rows, 6 columns") == true)
        #expect(customers?.text?.hasPrefix("Everybody who ever ordered.\ncustomer_id INTEGER, customer_name VARCHAR") == true)
        #expect(card("SELECT * FROM sales.ord|ers", catalog)?.signature?.hasPrefix("sales.orders  ·  table") == true)
        // A column of the tables of the statement, bare and behind an alias.
        let value = card("SELECT lifetime|_value FROM customers", catalog)
        #expect(value?.signature == "customers.lifetime_value  DECIMAL(12,2)" && value?.text == "All orders, in euros.")
        #expect(card("SELECT c.customer|_id FROM customers c", catalog)?.signature == "customers.customer_id  INTEGER  NOT NULL")
        #expect(card("SELECT o.order_total FROM customers c JOIN sales.orders o USING (customer_id) WHERE o.ordered|_at > now()", catalog)?.signature == "orders.ordered_at  TIMESTAMP")
        // The alias is its table.
        #expect(card("SELECT c|.customer_id FROM customers c", catalog)?.name == "customers")
        // A view says that it is one, and where to ask for its query.
        let snapshot = SyntaxSnapshot(text: "FROM active_customers", syntax: editorSyntax)
        let view = NameLookup.name(at: 8, in: snapshot, catalog: catalog)
        #expect(view?.card.signature?.contains("view") == true && view?.view?.name == "active_customers" && view?.view?.schema == "main")
        #expect(NameLookup.adding(definition: "CREATE VIEW v AS SELECT 1;\n", to: view!.card).text?.hasSuffix("\n\nCREATE VIEW v AS SELECT 1;") == true)
    }

    @Test func nothingIsSaidAboutWhatIsNotKnown() async throws {
        let catalog = try await catalog()
        #expect(card("SELECT nothi|ng FROM customers", catalog) == nil)
        #expect(card("SELECT country AS custo|mers FROM notes", catalog) == nil)        // a name like a table's, where no table stands
        #expect(card("SELECT coun|t(*) FROM customers", catalog) == nil)               // a function: the other card
        #expect(card("SELECT 'custo|mers'", catalog) == nil)
        #expect(card("SELECT * FROM nowh|ere", catalog) == nil)
        #expect(card("SELECT * FROM custo|mers", .empty) == nil)
    }
}
