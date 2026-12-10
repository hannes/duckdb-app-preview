// Suggestions: matching, where the cursor is, the order of the list, and the list itself
// against the mock engine and against an engine that answers when the test says so.
import Foundation
import Testing
import DuckDBEngine
import DuckDBEngineMock
@testable import Workbench

@Suite struct EditorFuzzyMatching {
    private func tier(_ pattern: String, _ label: String) -> MatchTier? { FuzzyMatcher.match(pattern, in: label)?.tier }
    private func bold(_ pattern: String, _ label: String) -> String {
        guard let match = FuzzyMatcher.match(pattern, in: label) else { return "-" }
        var out = "", last = 0
        let whole = label as NSString
        for range in match.ranges {
            out += whole.substring(with: NSRange(location: last, length: range.location - last)) + "<" + whole.substring(with: range) + ">"
            last = range.location + range.length
        }
        return out + whole.substring(from: last)
    }

    @Test func tiersFromExactToScattered() {
        #expect(tier("count", "COUNT") == .exact)
        #expect(tier("cou", "country") == .prefix)
        #expect(tier("cn", "customer_name") == .segments)
        #expect(tier("cuna", "customer_name") == .segments)
        #expect(tier("rp", "read_parquet") == .segments)
        #expect(tier("gb", "GROUP BY") == .segments)
        #expect(tier("ol", "orderLine") == .segments)
        #expect(tier("name", "customer_name") == .segments)        // a later word from its beginning
        #expect(tier("ustom", "customer_name") == .substring)
        #expect(tier("csnm", "customer_name") == .subsequence)
        #expect(tier("xyz", "customer_name") == nil)
        #expect(tier("x", "abcx") == .substring)
        #expect(tier("or", "customer_id") == nil)                   // scattered, and not from the beginning of a word
        #expect(tier("z", "abc") == nil)
        #expect(tier("", "anything") == .prefix)
        #expect(tier("longer_than", "short") == nil)
    }

    @Test func theMatchedCharactersAreMarked() {
        #expect(bold("cou", "country") == "<cou>ntry")
        #expect(bold("cuna", "customer_name") == "<cu>stomer_<na>me")
        #expect(bold("gb", "GROUP BY") == "<G>ROUP <B>Y")
        #expect(bold("ustom", "customer_name") == "c<ustom>er_name")
        #expect(bold("csnm", "customer_name") == "<c>u<s>tomer_<n>a<m>e")
        #expect(bold("", "x") == "x")
        #expect(bold("🦆", "a🦆b") == "a<🦆>b")
    }

    /// A letter that is longer in lower case (İ): what is marked is still what was typed, in the label as it is.
    @Test func theMarkedPlacesAreInTheLabelAsItIs() {
        #expect(FuzzyMatcher.match("bul", in: "İstanbul")?.ranges == [NSRange(location: 5, length: 3)])
        #expect(FuzzyMatcher.match("stan", in: "İstanbul")?.ranges == [NSRange(location: 1, length: 4)])
        #expect(FuzzyMatcher.match("İst", in: "İstanbul")?.ranges == [NSRange(location: 0, length: 3)])
        #expect(FuzzyMatcher.match("il", in: "İstanbul_il")?.ranges == [NSRange(location: 9, length: 2)])
        #expect(bold("STAN", "İSTANBUL") == "İ<STAN>BUL")
    }

    @Test func aBetterMatchHasALowerPenaltyWithinItsTier() {
        let short = FuzzyMatcher.match("co", in: "count")!, long = FuzzyMatcher.match("co", in: "coalesce")!
        #expect(short.penalty < long.penalty)
        let early = FuzzyMatcher.match("date", in: "a_date_b")!, late = FuzzyMatcher.match("date", in: "a_b_c_date")!
        #expect(early.penalty < late.penalty)
    }

    @Test func wordsBeginAtSeparatorsCapitalsAndDigits() {
        #expect(FuzzyMatcher.segmentStarts(Array("customer_name".utf16)) == [0, 9])
        #expect(FuzzyMatcher.segmentStarts(Array("orderLineNo2".utf16)) == [0, 5, 9, 11])
        #expect(FuzzyMatcher.segmentStarts(Array("GROUP BY".utf16)) == [0, 6])
        #expect(FuzzyMatcher.segmentStarts(Array("a.b".utf16)) == [0, 2])
    }
}

@Suite struct EditorCompletionPlaces {
    private func context(_ source: String) -> CompletionContext? {
        let (text, selection) = marked(source)
        return CompletionContext.at(selection.location, in: snapshot(text))
    }

    /// A quote written twice inside a quoted name or a string is a quote of the text, not its end.
    @Test func aDoubledQuoteIsPartOfTheNameAndOfTheString() {
        #expect(context("FROM \"a\"\"b\".c|")?.qualifier == ["a\"b"])
        #expect(context("FROM s.\"it\"\"s\".\"x\".c|")?.qualifier == ["s", "it\"s", "x"])
        // The string is still open after the doubled quote: nothing is offered in it.
        #expect(context("SELECT 'it''|") == nil)
        #expect(context("SELECT 'it'' sel|") == nil)
        #expect(context("SELECT 'it''s' , cou|")?.word == "cou")
        #expect(SyntaxSnapshot.isClosed(quoted: "'it'") && SyntaxSnapshot.isClosed(quoted: "''") && SyntaxSnapshot.isClosed(quoted: "'it''s'") && SyntaxSnapshot.isClosed(quoted: "''''"))
        #expect(!SyntaxSnapshot.isClosed(quoted: "'it''") && !SyntaxSnapshot.isClosed(quoted: "'") && !SyntaxSnapshot.isClosed(quoted: "'''") && !SyntaxSnapshot.isClosed(quoted: "\"a\"\""))
    }

    @Test func theWordAndWhatIsBeforeTheDot() {
        #expect(context("SELECT cou|")?.word == "cou")
        #expect(context("SELECT cou|")?.wordRange == 7..<10)
        #expect(context("SELECT cou|nt")?.word == "cou")                 // only what is before the cursor
        #expect(context("SELECT |")?.word == "")
        #expect(context("SELECT c.na|")?.qualifier == ["c"])
        #expect(context("SELECT c.|")?.qualifier == ["c"])
        #expect(context("FROM sales.orders.or|")?.qualifier == ["sales", "orders"])
        #expect(context("FROM \"my db\".ta|")?.qualifier == ["my db"])
        #expect(context("SELECT ünï|")?.word == "ünï")
    }

    @Test func nothingInCommentsStringsAndNumbers() {
        #expect(context("SELECT 1 -- sel|") == nil)
        #expect(context("SELECT /* fr| */ 1") == nil)
        #expect(context("SELECT 'sel|'") == nil)
        #expect(context("SELECT 'sel|") == nil)
        #expect(context("SELECT 12|") == nil)
        #expect(context("SELECT 1.|") == nil)
        #expect(context("SELECT \"my co|") == nil)
        #expect(context("SELECT 'a' |")?.word == "")                     // behind a closed string: code again
    }

    @Test func pathsInStringsAreAPlaceOfTheirOwn() {
        #expect(context("FROM '/Users/me/da|'")?.place == .filePath)
        #expect(context("FROM '/Users/me/da|'")?.word == "da")
        #expect(context("FROM '/Users/me/da|'")?.wordRange == 16..<18)
        #expect(context("FROM 'da|")?.place == .filePath)
        #expect(context("SELECT * FROM read_csv('da|")?.place == .filePath)
        #expect(context("COPY t TO 'out|")?.place == .filePath)
        #expect(context("SELECT '~/Do|")?.place == .filePath)
        #expect(context("WHERE name = 'da|") == nil)
        #expect(context("FROM 'https://example.org/da|") == nil)
    }

    @Test func whatOpensTheListByItself() {
        func opens(_ source: String, _ typed: String) -> Bool { context(source)?.opensAutomatically(after: typed) ?? false }
        #expect(opens("SELECT c|", "c"))
        #expect(opens("SELECT c.|", "."))
        #expect(!opens("SELECT |", " "))
        #expect(!opens("SELECT a,|", ","))
        #expect(!opens("SELECT (|", "("))
        #expect(!opens("SELECT 1.|", "."))
        #expect(opens("FROM '/tmp/|", "/"))
        #expect(!opens("SELECT ab|", "ab"))                               // pasted, not typed
    }

    @Test func theTablesOfAStatementAndTheirAliases() {
        func tables(_ text: String) -> [String] {
            let snap = snapshot(text)
            return StatementScope.tables(of: snap.statements[0], in: snap).map { $0.path.joined(separator: ".") + ($0.alias.map { " as " + $0 } ?? "") }
        }
        #expect(tables("SELECT * FROM customers c JOIN sales.orders AS o ON c.id = o.id") == ["customers as c", "sales.orders as o"])
        #expect(tables("FROM a, b x, \"my t\" WHERE 1") == ["a", "b as x", "my t"])
        #expect(tables("SELECT * FROM read_csv('x') r, t") == ["t"])
        #expect(tables("UPDATE notes SET body = 1") == ["notes"])
        #expect(tables("INSERT INTO db.main.t SELECT * FROM (SELECT 1) s LEFT JOIN u USING (k)") == ["db.main.t", "u"])
        #expect(tables("SELECT 1").isEmpty)
        #expect(tables("SELECT * FROM").isEmpty)
    }

    @Test func theCatalogIsLookedUpByNameAndPath() {
        let table = CatalogTable(name: "Orders", kind: .table, columns: [CatalogColumn(name: "id", typeName: "BIGINT", typeClass: .number)])
        let other = CatalogTable(name: "orders", kind: .view, columns: [CatalogColumn(name: "total", typeName: "DOUBLE", typeClass: .number)])
        let index = CatalogIndex(CatalogSnapshot(databases: [
            CatalogDatabase(name: "db", path: nil, isReadOnly: false, isMain: true, schemas: [CatalogSchema(name: "main", tables: [table]), CatalogSchema(name: "sales", tables: [other])]),
        ]))
        #expect(index.table(["orders"])?.schema == "main")
        #expect(index.table(["SALES", "orders"])?.table.kind == .view)
        #expect(index.table(["db", "sales", "orders"])?.schema == "sales")
        #expect(index.table(["nope"]) == nil)
        #expect(index.tables(inSchema: "Sales").map(\.table.name) == ["orders"])
        #expect(index.tables(withColumn: "ID").map(\.table.name) == ["Orders"])
        #expect(CatalogIndex.empty.isEmpty)
    }
}

@Suite struct EditorCompletionOrder {
    private func suggestion(_ kind: SuggestionKind, _ label: String, at start: Int = 0) -> Suggestion {
        Suggestion(kind: kind, label: label, insertText: label, replace: start..<start)
    }
    private func rank(_ candidates: [Suggestion], _ pattern: String, history: CompletionHistory? = nil, scope: Set<String> = [],
                      keywordCase: KeywordCase = .upper) -> [String] {
        CompletionRanker.rank(candidates.map { CompletionRanker.Candidate($0, inScope: scope.contains($0.label)) }, pattern: pattern, wordStart: 0,
                              cursor: pattern.utf16.count, text: pattern, history: history, keywordCase: keywordCase, limit: 50).map(\.suggestion.label)
    }

    @Test func prefixBeforeWordBeginningsBeforeSubstringBeforeScattered() {
        let all = [suggestion(.column, "discount"), suggestion(.column, "customer_name"), suggestion(.function, "count"), suggestion(.column, "account_number"),
                   suggestion(.column, "cn"), suggestion(.column, "can")]
        #expect(rank(all, "cn") == ["cn", "customer_name", "can", "count"])            // not "discount": its c is inside a word
        #expect(rank(all, "count") == ["count", "account_number", "discount"])
        #expect(rank(all, "zz").isEmpty)
    }

    @Test func recentlyAcceptedComesFirstAmongEquals() {
        let all = [suggestion(.function, "count"), suggestion(.column, "country"), suggestion(.function, "coalesce"), suggestion(.column, "discount")]
        #expect(rank(all, "co") == ["count", "country", "coalesce", "discount"])
        let history = CompletionHistory()
        history.record(all[2])
        history.record(all[3])
        // coalesce moves up among the prefix matches; discount stays behind them, recent or not.
        #expect(rank(all, "co", history: history) == ["coalesce", "count", "country", "discount"])
        history.record(all[1])
        #expect(rank(all, "co", history: history) == ["country", "coalesce", "count", "discount"])
    }

    @Test func historyForgetsTheOldest() {
        let history = CompletionHistory(capacity: 2)
        history.record(suggestion(.column, "a"))
        history.record(suggestion(.column, "b"))
        history.record(suggestion(.column, "c"))
        #expect(history.rank(of: suggestion(.column, "a")) == nil)
        #expect(history.rank(of: suggestion(.column, "C")) == 0)
        #expect(history.rank(of: suggestion(.table, "c")) == nil)       // a table of the same name is another thing
    }

    @Test func theTablesOfTheStatementComeBeforeTheRest() {
        let all = [suggestion(.column, "day"), suggestion(.column, "date_of_birth"), suggestion(.column, "data")]
        #expect(rank(all, "da") == ["day", "data", "date_of_birth"])
        #expect(rank(all, "da", scope: ["date_of_birth"]) == ["date_of_birth", "day", "data"])
    }

    @Test func withNothingTypedTheEnginesOrderStands() {
        let all = [suggestion(.column, "zebra"), suggestion(.column, "a_long_name"), suggestion(.column, "b")]
        #expect(rank(all, "") == ["zebra", "a_long_name", "b"])
    }

    @Test func keywordsTakeTheCaseOfTheTextAndDuplicatesGo() {
        let all = [suggestion(.keyword, "SELECT"), suggestion(.keyword, "select"), suggestion(.column, "selection"), suggestion(.table, "selection")]
        #expect(rank(all, "sel", keywordCase: .lower) == ["select", "selection", "selection"])
        #expect(rank(all, "sel", keywordCase: .upper) == ["SELECT", "selection", "selection"])
    }

    @Test func anItemIsMatchedAgainstWhatItReplaces() {
        // A path: the engine replaces from the last slash; the word typed there is "da".
        let text = "FROM '/tmp/da"
        let file = Suggestion(kind: .file, label: "data.csv", insertText: "data.csv", replace: 11..<13)
        var ranked = CompletionRanker.rank([CompletionRanker.Candidate(file)], pattern: "da", wordStart: 11, cursor: 13, text: text,
                                           history: nil, keywordCase: .upper, limit: 10)
        #expect(ranked.first?.replaceStart == 11)
        #expect(ranked.first?.matches == [NSRange(location: 0, length: 2)])
        // An engine that replaces more than the word (the whole quoted path) is matched
        // against all of that.
        let whole = Suggestion(kind: .file, label: "/tmp/data.csv", insertText: "/tmp/data.csv", replace: 6..<13)
        ranked = CompletionRanker.rank([CompletionRanker.Candidate(whole)], pattern: "da", wordStart: 11, cursor: 13, text: text,
                                       history: nil, keywordCase: .upper, limit: 10)
        #expect(ranked.first?.replaceStart == 6)
        #expect(ranked.first?.matches == [NSRange(location: 0, length: 7)])
        // An answer whose start is behind the word start (made for another cursor) replaces the word.
        let odd = Suggestion(kind: .column, label: "day", insertText: "day", replace: 13..<13)
        ranked = CompletionRanker.rank([CompletionRanker.Candidate(odd)], pattern: "da", wordStart: 11, cursor: 13, text: text,
                                       history: nil, keywordCase: .upper, limit: 10)
        #expect(ranked.first?.replaceStart == 11)
    }
}

/// Suggestions that arrive when the test says so.
final class ScriptedCompletion: Completion, @unchecked Sendable {
    struct Request { let text: String; let cursor: Int; let continuation: CheckedContinuation<[Suggestion], Never> }
    private let lock = NSLock()
    private var pending: [Request] = []
    private(set) var total = 0

    func suggestions(for text: String, cursor: Int, limit: Int) async -> [Suggestion] {
        await withCheckedContinuation { continuation in
            lock.withLock {
                pending.append(Request(text: text, cursor: cursor, continuation: continuation))
                total += 1
            }
        }
    }

    var waiting: [(text: String, cursor: Int)] { lock.withLock { pending.map { ($0.text, $0.cursor) } } }

    /// Lets the main actor run until `count` requests have arrived in all.
    @MainActor func arrived(_ count: Int) async {
        while lock.withLock({ total }) < count { await Task.yield() }
    }

    /// Answers the oldest request for this cursor.
    func answer(cursor: Int, _ labels: [(SuggestionKind, String)]) {
        let request: Request? = lock.withLock {
            guard let index = pending.firstIndex(where: { $0.cursor == cursor }) else { return nil }
            return pending.remove(at: index)
        }
        guard let request else { return }
        let word = max(0, request.cursor)
        request.continuation.resume(returning: labels.map { Suggestion(kind: $0.0, label: $0.1, insertText: $0.1, replace: word..<word) })
    }
    func answerAll(with suggestions: [Suggestion] = []) {
        let all = lock.withLock { let all = pending; pending = []; return all }
        for request in all { request.continuation.resume(returning: suggestions) }
    }
}

@MainActor @Suite struct EditorCompletionList {
    let engine = MockEngine()
    let controller = CompletionController()
    /// Keeps the instance alive for the test: its `completion` does not.
    final class Holder { var instance: Instance? }
    let holder = Holder()

    private func open() async throws -> Instance {
        engine.latency = 0
        let instance = try await engine.open(.memory, options: InstanceOptions())
        holder.instance = instance
        controller.provider = instance.completion
        controller.catalog = CatalogIndex(try await instance.catalog.snapshot())
        return instance
    }

    /// Types `source` up to its `|` one character at a time, as a person would.
    private func type(_ source: String, from start: String = "") async {
        let (text, selection) = marked(source)
        let whole = text as NSString
        let prefixLength = (start as NSString).length
        for end in (prefixLength + 1)...selection.location {
            let now = whole.substring(to: end) + whole.substring(from: selection.location)
            controller.update(snapshot: snapshot(now), cursor: end, trigger: .typed(whole.substring(with: NSRange(location: end - 1, length: 1))))
        }
        await controller.settle()
    }
    private var labels: [String] { controller.items.map(\.suggestion.label) }

    @Test func typingAWordOpensTheListWithMixedKinds() async throws {
        _ = try await open()
        await type("SELECT co|")
        #expect(controller.isVisible)
        // What starts with "co" first, in the engine's order (the mock's: catalog, then
        // functions); then what only contains or spells "co".
        #expect(Array(labels.prefix(3)) == ["country", "count", "coalesce"])
        let kinds = Set(controller.items.map(\.suggestion.kind))
        #expect(kinds.isSuperset(of: [.function, .column]))
        #expect(controller.items.first { $0.suggestion.label == "count" }?.suggestion.documentation?.isEmpty == false)
        #expect(controller.items.first?.matches == [NSRange(location: 0, length: 2)])
    }

    @Test func returnTakesARowOnlyFromSomebodyWhoIsLookingAtTheList() async throws {
        _ = try await open()
        // The list that the first letter opened: Return is still a new line.
        await type("SELECT * FROM c|")
        #expect(controller.isVisible && !controller.acceptsReturn)
        // Typed on: now the list is what is being worked with.
        await type("SELECT * FROM cu|", from: "SELECT * FROM c")
        #expect(controller.acceptsReturn)
        // The whole name is there already: Return has nothing to put in.
        await type("SELECT * FROM customers|", from: "SELECT * FROM cu")
        if controller.isVisible, controller.items[controller.selectedIndex].suggestion.insertText.trimmingCharacters(in: .whitespaces) == "customers" {
            #expect(!controller.acceptsReturn)
        }
        // Moved in the list: whatever was typed, it is meant.
        controller.dismiss()
        await type("SELECT * FROM c|")
        controller.moveSelection(by: 1)
        #expect(controller.acceptsReturn)
        controller.dismiss()
        #expect(!controller.acceptsReturn)
    }

    @Test func closedByHandItStaysClosedForThatWord() async throws {
        _ = try await open()
        await type("SELECT co|")
        #expect(controller.isVisible)
        controller.dismissByHand()
        await type("SELECT coun|", from: "SELECT co")
        #expect(!controller.isVisible)
        // Another word: the list is back. And asked for, it opens in any word.
        await type("SELECT coun, cu|", from: "SELECT coun")
        #expect(controller.isVisible)
        controller.dismissByHand()
        controller.update(snapshot: snapshot("SELECT coun, cu"), cursor: 15, trigger: .explicit)
        await controller.settle()
        #expect(controller.isVisible)
        // Only a row that was chosen by moving is taken by punctuation.
        #expect(!controller.commitsOnPunctuation)
        controller.moveSelection(by: 1)
        #expect(controller.commitsOnPunctuation)
    }

    @Test func fuzzyMatchesComeFromThePoolTheEngineWouldNotReturn() async throws {
        _ = try await open()
        // The mock engine only returns prefix matches for "cn": none. The pool (asked for at
        // the start of the word) has every name, and the editor's matcher finds these.
        await type("SELECT cn|")
        #expect(labels.contains("customer_name"))
        #expect(controller.items.first { $0.suggestion.label == "customer_name" }?.matches == [NSRange(location: 0, length: 1), NSRange(location: 9, length: 1)])
    }

    @Test func aSpaceEndsTheListAndNothingOpensInACommentOrString() async throws {
        _ = try await open()
        await type("SELECT co |")
        #expect(!controller.isVisible)
        await type("SELECT 1 -- co|")
        #expect(!controller.isVisible)
        await type("SELECT 'co|")
        #expect(!controller.isVisible)
        await type("SELECT 12|")
        #expect(!controller.isVisible)
    }

    @Test func keywordsFollowTheCaseOfTheText() async throws {
        _ = try await open()
        await type("select a from t wh|")
        #expect(Array(labels.prefix(2)) == ["where", "when"])
        controller.dismiss()
        await type("SELECT a FROM t wh|")
        #expect(Array(labels.prefix(2)) == ["WHERE", "WHEN"])
    }

    @Test func behindAnAliasOnlyItsColumnsWithTheirTypes() async throws {
        _ = try await open()
        await type("SELECT c.| FROM customers c JOIN sales.orders o USING (customer_id)")
        #expect(labels == ["customer_id", "customer_name", "country", "signup_date", "lifetime_value", "is_active"])
        #expect(controller.items[1].suggestion.detail == "VARCHAR · customers")
        controller.dismiss()
        await type("SELECT o.or| FROM customers c JOIN sales.orders o USING (customer_id)")
        #expect(labels == ["order_id", "ordered_at", "order_total"])
        controller.dismiss()
        await type("SELECT * FROM sales.|")
        #expect(labels == ["orders"])
    }

    @Test func columnsOfTheStatementsTablesComeFirst() async throws {
        _ = try await open()
        // "id" is a column of notes and of events; with notes in the statement, its own first.
        await type("SELECT bo| FROM notes")
        #expect(labels.first == "body")
        controller.dismiss()
        await type("SELECT or| FROM sales.orders")
        // The word itself, then what starts so in the engine's order (the mock knows nothing of
        // the statement's tables; DuckDB's own suggestions put their columns first).
        #expect(Array(labels.prefix(5)) == ["OR", "ordered_at", "orders", "order_id", "order_total"])
    }

    @Test func theEnginesWordAboutAColumnStandsAndTheCatalogFillsInWhatItLeftOut() async throws {
        _ = try await open()
        // The mock engine says which table (the first that has such a column): that stands.
        await type("SELECT cou| FROM customers c JOIN sales.orders o USING (customer_id)")
        #expect(controller.items.first { $0.suggestion.label == "country" }?.suggestion.detail == "VARCHAR · active_customers")
        controller.dismiss()
        // An engine that says nothing: the statement's own tables that have the column.
        let silent = ScriptedCompletion()
        controller.provider = silent
        let text = "SELECT cust FROM customers c JOIN sales.orders o USING (customer_id)"
        controller.update(snapshot: snapshot(text), cursor: 11, trigger: .explicit)
        await silent.arrived(2)
        silent.answer(cursor: 7, [])
        silent.answer(cursor: 11, [(.column, "customer_id"), (.column, "customer_name"), (.column, "score")])
        await controller.settle()
        #expect(controller.items.first { $0.suggestion.label == "customer_id" }?.suggestion.detail == "INTEGER · customers, orders")
        #expect(controller.items.first { $0.suggestion.label == "customer_name" }?.suggestion.detail == "VARCHAR · customers")
    }

    @Test func theEnginesOrderDecidesAmongWhatStartsWithTheWord() async throws {
        let scripted = ScriptedCompletion()
        controller.provider = scripted
        controller.update(snapshot: snapshot("SELECT co"), cursor: 9, trigger: .explicit)
        await scripted.arrived(2)
        // The pool, in no useful order; then the engine's answer for "co", ranked by it.
        scripted.answer(cursor: 7, [(.function, "cos"), (.column, "discount"), (.column, "country"), (.function, "count"), (.function, "concat_ws")])
        for _ in 0..<50 { await Task.yield() }                                        // (the answer for "co" is still out)
        #expect(labels == ["cos", "count", "country", "concat_ws", "discount"])       // nothing better known: shortest first
        scripted.answer(cursor: 9, [(.column, "country"), (.function, "count"), (.function, "cos")])
        await controller.settle()
        // The engine's three in its order, then what else starts so, then what only contains it.
        #expect(labels == ["country", "count", "cos", "concat_ws", "discount"])
        // What was accepted lately still comes first.
        controller.history.record(Suggestion(kind: .function, label: "cos", insertText: "cos(", replace: 0..<0))
        controller.update(snapshot: snapshot("SELECT cou"), cursor: 10, trigger: .typed("u"))
        controller.update(snapshot: snapshot("SELECT co"), cursor: 9, trigger: .deleted)
        #expect(labels == ["cos", "country", "count", "concat_ws", "discount"])
        // (Let what is still out come back, so that nothing waits when the test ends.)
        while controller.hasPendingRequests {
            scripted.answerAll()
            await Task.yield()
        }
    }

    @Test func theSameColumnOfTwoTablesIsTwoEntries() {
        let c = Suggestion(kind: .column, label: "customer_id", insertText: "c.customer_id", replace: 0..<0, detail: "INTEGER · customers")
        let o = Suggestion(kind: .column, label: "customer_id", insertText: "o.customer_id", replace: 0..<0, detail: "INTEGER · orders")
        let ranked = CompletionRanker.rank([c, o, c].enumerated().map { CompletionRanker.Candidate($1, engineRank: $0) }, pattern: "cu", wordStart: 0, cursor: 2,
                                           text: "cu", history: nil, keywordCase: .upper, limit: 10)
        #expect(ranked.map(\.suggestion.insertText) == ["c.customer_id", "o.customer_id"])
    }

    @Test func whatTheEngineInsertsIsNotDoubled() async throws {
        let scripted = ScriptedCompletion()
        controller.provider = scripted
        func accept(_ source: String, _ suggestion: Suggestion) async -> String {
            let (text, selection) = marked(source)
            controller.update(snapshot: snapshot(text), cursor: selection.location, trigger: .explicit)
            // Two requests per list: at the start of the word and at the cursor.
            await scripted.arrived(scripted.total + 2)
            while controller.hasPendingRequests {
                scripted.answerAll(with: [suggestion])
                await Task.yield()
            }
            guard let edit = controller.accept(cursor: selection.location, in: text) else { return "nothing accepted" }
            return marking(edit.applied(to: text), edit.selection)
        }
        // A function arrives as "name(": the cursor ends up inside the parentheses, and one
        // that is already there is not written again.
        #expect(await accept("SELECT cou|", Suggestion(kind: .function, label: "count", insertText: "count(", replace: 7..<10)) == "SELECT count(|")
        #expect(await accept("SELECT cou|(x)", Suggestion(kind: .function, label: "count", insertText: "count(", replace: 7..<10)) == "SELECT count|(x)")
        // A keyword arrives with its space: one space, not two.
        #expect(await accept("SELECT 1 FR| t", Suggestion(kind: .keyword, label: "FROM", insertText: "FROM ", replace: 9..<11)) == "SELECT 1 FROM| t")
        #expect(await accept("SELECT 1 FR|", Suggestion(kind: .keyword, label: "FROM", insertText: "FROM ", replace: 9..<11)) == "SELECT 1 FROM |")
        // A column that two tables share arrives with its alias; a name that needs quotes with them.
        #expect(await accept("SELECT cus| FROM a c JOIN b o", Suggestion(kind: .column, label: "customer_id", insertText: "c.customer_id", replace: 7..<10)) == "SELECT c.customer_id| FROM a c JOIN b o")
        #expect(await accept("SELECT tr|", Suggestion(kind: .column, label: "Trip Distance", insertText: "\"Trip Distance\"", replace: 7..<9)) == "SELECT \"Trip Distance\"|")
    }

    // MARK: columns from the live preview

    private func columns(_ names: [String]) -> [ResultColumn] {
        names.map { ResultColumn(name: $0, typeName: $0.hasSuffix("_at") ? "TIMESTAMP" : "VARCHAR", typeClass: .text) }
    }

    @Test func whatAPreviewReturnedIsOfferedWhereTheCatalogKnowsNothing() async throws {
        _ = try await open()
        // The statement reads a file; its preview came back with these columns.
        let previewed = snapshot("FROM 'trips.parquet'")
        controller.recordPreview(columns: columns(["pickup_at", "Trip Distance", "vendor"]), target: .whole(previewed.statements[0]),
                                 statement: previewed.statements[0], in: previewed)
        await type("FROM 'trips.parquet' WHERE pi|")
        #expect(labels.first == "pickup_at")
        #expect(controller.items.first?.suggestion.detail == "TIMESTAMP · preview")
        controller.dismiss()
        // A name that needs quotes gets them.
        let text = "FROM 'trips.parquet' WHERE tr"
        await type("FROM 'trips.parquet' WHERE tr|")
        #expect(labels.first == "Trip Distance")
        let edit = try #require(controller.accept(cursor: 29, in: text))
        #expect(edit.applied(to: text) == "FROM 'trips.parquet' WHERE \"Trip Distance\"")
        // Behind an alias of the file.
        await type("FROM 'trips.parquet' t WHERE t.|")
        #expect(labels == ["Trip Distance", "pickup_at", "vendor"])              // the one that was just accepted first
    }

    @Test func previewColumnsGoWhenTheSourcesOfTheStatementChange() async throws {
        _ = try await open()
        let previewed = snapshot("FROM 'trips.parquet'")
        controller.recordPreview(columns: columns(["pickup_at"]), target: .whole(previewed.statements[0]), statement: previewed.statements[0], in: previewed)
        // Another file: those were not its columns.
        await type("FROM 'other.parquet' WHERE pi|")
        #expect(!labels.contains("pickup_at"))
        controller.dismiss()
        // Another statement of the script.
        await type("FROM 'trips.parquet';\nFROM 'trips.parquet' WHERE pi|")
        #expect(!labels.contains("pickup_at"))
        controller.dismiss()
        // The same sources, more typed behind them: still good.
        await type("FROM 'trips.parquet' WHERE vendor = 1 AND pi|")
        #expect(labels.first == "pickup_at")
        controller.dismiss()
        controller.forgetPreviews()
        await type("FROM 'trips.parquet' WHERE pi|")
        #expect(!labels.contains("pickup_at"))
    }

    @Test func theColumnsOfAPreviewedCTEAreOfferedWhereItIsRead() async throws {
        _ = try await open()
        let text = "WITH monthly AS (SELECT 1) SELECT * FROM monthly m"
        let previewed = snapshot(text)
        let target = PreviewTargetInfo(kind: .cte, name: "monthly", range: NSRange(location: 17, length: 8), statementIndex: 0)
        controller.recordPreview(columns: columns(["month", "revenue"]), target: target, statement: previewed.statements[0], in: previewed)
        await type("WITH monthly AS (SELECT 1) SELECT m.| FROM monthly m")
        #expect(labels == ["month", "revenue"])
        #expect(controller.items[0].suggestion.detail == "VARCHAR · monthly")
        controller.dismiss()
        await type("WITH monthly AS (SELECT 1) SELECT rev| FROM monthly m")
        #expect(labels.first == "revenue")
    }

    @Test func whatAStatementReadsFromIsItsFirstFromClause() {
        func sources(_ text: String) -> String {
            let snap = snapshot(text)
            return StatementScope.sources(of: snap.statements[0], in: snap)
        }
        #expect(sources("SELECT a FROM t JOIN u USING (k) WHERE a > 1") == "from t join u using ( k )")
        #expect(sources("FROM 'Trips.parquet' WHERE x") == "from 'Trips.parquet'")
        #expect(sources("SELECT a FROM T  -- c\n ORDER BY a") == "from t")
        #expect(sources("SELECT * FROM (SELECT 1 FROM x WHERE y) s LIMIT 1") == "from ( select 1 from x where y ) s")
        #expect(sources("SELECT 1") == "")
    }

    @Test func namesOfTheStatementItselfAreOffered() async throws {
        _ = try await open()
        await type("WITH monthly_totals AS (SELECT 1) SELECT * FROM mon|")
        #expect(labels == ["monthly_totals"])
        #expect(controller.items[0].suggestion.detail == "in this statement")
    }

    @Test func arrowsMoveAndStopAtTheEnds() async throws {
        _ = try await open()
        await type("SELECT co|")
        #expect(controller.selectedIndex == 0)
        controller.moveSelection(by: -1)
        #expect(controller.selectedIndex == 0)
        controller.moveSelection(by: 2)
        #expect(controller.selectedIndex == 2)
        controller.moveSelection(by: 10_000)
        #expect(controller.selectedIndex == controller.items.count - 1)
    }

    @Test func acceptingReplacesTheWordAndRemembersTheChoice() async throws {
        _ = try await open()
        let text = "SELECT cou FROM customers"
        await type("SELECT cou| FROM customers")
        // The column of the statement's table comes before the function.
        #expect(Array(labels.prefix(2)) == ["country", "count"])
        let edit = try #require(controller.accept(cursor: 10, in: text))
        #expect(marking(edit.applied(to: text), edit.selection) == "SELECT country| FROM customers")
        #expect(!controller.isVisible)
        // Next time it is first, also where the statement has no table to prefer it for.
        await type("SELECT co|")
        #expect(Array(labels.prefix(2)) == ["country", "count"])
        #expect(controller.items.first?.isRecent == true)
    }

    @Test func aFunctionGetsItsParenthesisOnce() async throws {
        _ = try await open()
        await type("SELECT coa|")
        var text = "SELECT coa"
        var edit = try #require(controller.accept(cursor: 10, in: text))
        #expect(edit.applied(to: text) == "SELECT coalesce(")
        await type("SELECT coa|(x)")
        text = "SELECT coa(x)"
        edit = try #require(controller.accept(cursor: 10, in: text))
        #expect(marking(edit.applied(to: text), edit.selection) == "SELECT coalesce|(x)")
        // A keyword brings its space, unless one is there.
        await type("SELECT 1 FR| t")
        text = "SELECT 1 FR t"
        edit = try #require(controller.accept(cursor: 11, in: text))
        #expect(marking(edit.applied(to: text), edit.selection) == "SELECT 1 FROM| t")
    }

    @Test func theSelectionSurvivesFilteringOnceItWasMoved() async throws {
        _ = try await open()
        await type("SELECT c|")
        let target = try #require(controller.items.firstIndex { $0.suggestion.label == "country" })
        controller.select(target)
        await type("SELECT co|", from: "SELECT c")
        #expect(controller.selectedItem?.suggestion.label == "country")
    }

    @Test func deletingBackOverTheWordClosesTheList() async throws {
        _ = try await open()
        await type("SELECT co|")
        controller.update(snapshot: snapshot("SELECT c"), cursor: 8, trigger: .deleted)
        #expect(controller.isVisible)
        controller.update(snapshot: snapshot("SELECT "), cursor: 7, trigger: .deleted)
        #expect(!controller.isVisible)
        await type("SELECT co|")
        controller.update(snapshot: snapshot("SELECT co"), cursor: 3, trigger: .moved)
        #expect(!controller.isVisible)
    }

    @Test func aLoneExactMatchIsNotOffered() async throws {
        _ = try await open()
        await type("SELECT 1 FROM notes ORDER BY written|")
        #expect(!controller.isVisible)
    }

    @Test func askedForExplicitlyItOpensWithNothingTyped() async throws {
        _ = try await open()
        controller.update(snapshot: snapshot("SELECT "), cursor: 7, trigger: .explicit)
        await controller.settle()
        #expect(controller.isVisible)
        #expect(controller.items.count > 20)
        controller.update(snapshot: snapshot("SELECT  "), cursor: 8, trigger: .typed(" "))
        #expect(!controller.isVisible)
    }

    @Test func withoutAnEngineTheCatalogAndTheStatementAnswer() async throws {
        let instance = try await open()
        controller.provider = nil
        _ = instance
        await type("SELECT cu| FROM customers")
        // The columns of the statement's table first, then the tables; "country" spells c..u.
        #expect(labels == ["customer_id", "customer_name", "customers", "active_customers", "country"])
    }

    // MARK: stale answers

    @Test func theListStaysWhileTheNextAnswerIsOnItsWayAndStaleOnesAreDropped() async throws {
        let scripted = ScriptedCompletion()
        controller.provider = scripted
        var changes = 0
        controller.onChange = { changes += 1 }

        controller.update(snapshot: snapshot("SELECT c"), cursor: 8, trigger: .typed("c"))
        await scripted.arrived(2)                                   // the pool (cursor 7) and the word (cursor 8)
        #expect(!controller.isVisible)
        scripted.answer(cursor: 7, [(.column, "country"), (.column, "city"), (.function, "count"), (.column, "account")])
        scripted.answer(cursor: 8, [(.column, "country"), (.column, "city"), (.function, "count")])
        await controller.settle()
        #expect(labels == ["country", "city", "count", "account"])                   // the engine's order for "c"
        let before = changes

        // The next letter: the list is right at once, from the pool, before any answer.
        controller.update(snapshot: snapshot("SELECT co"), cursor: 9, trigger: .typed("o"))
        #expect(labels == ["country", "count", "account"])
        #expect(changes == before + 1)
        // And the next, while the answer for "co" is still out.
        controller.update(snapshot: snapshot("SELECT cou"), cursor: 10, trigger: .typed("u"))
        #expect(labels == ["country", "count", "account"])
        await scripted.arrived(4)
        // The answer for "co" arrives late: dropped, nothing changes.
        scripted.answer(cursor: 9, [(.keyword, "COPY"), (.keyword, "COMMIT")])
        scripted.answer(cursor: 10, [(.column, "country"), (.function, "count"), (.table, "counters")])
        await controller.settle()
        #expect(labels == ["country", "count", "counters", "account"])
        #expect(controller.droppedAnswers == 1)
    }

    @Test func answersForAClosedListAreDropped() async throws {
        let scripted = ScriptedCompletion()
        controller.provider = scripted
        controller.update(snapshot: snapshot("SELECT c"), cursor: 8, trigger: .typed("c"))
        await scripted.arrived(2)
        controller.dismiss()
        scripted.answer(cursor: 7, [(.column, "country")])
        scripted.answer(cursor: 8, [(.column, "country")])
        await controller.settle()
        #expect(!controller.isVisible)
        #expect(controller.items.isEmpty)
        #expect(controller.droppedAnswers == 2)
    }
}
