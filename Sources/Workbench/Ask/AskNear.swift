// A refined repeat is one step, not two. Seen: the model ran an aggregate (a name, two averages and a correlation
// for each group) and then the same statement once more with `count(*) AS n` added, and answered from the second.
// An exact repeat is not run a second time (the agent refuses it); this one runs, and the list of what was done
// showed both. The later statement holds all that the earlier one gave, so the list shows the later one only
// (`AskTurn.logSteps`); the turn keeps both, and so does the record of `duckdb-ask --json`.
//
// Whether a statement refines an earlier one is told from DuckDB's tokens, never from a pattern over the text:
// the same rows (everything from FROM up to ORDER BY and LIMIT is the same, token by token) and all the earlier
// select items among the later ones. Whatever is not split cleanly that way is no refinement.
import DuckDBEngine
import Foundation

public enum AskNear {
    struct Word: Equatable {
        /// As it is compared: a string as written, everything else in lower case (DuckDB's names do not tell case apart).
        var text: String
        var kind: TokenKind
    }

    /// A statement taken apart at its top level: `[WITH ...] SELECT items FROM ... [ORDER BY ...] [LIMIT ...] [OFFSET ...]`,
    /// or the same without a select list (`FROM t WHERE x`: its one item is `*`).
    struct Parts {
        /// What stands before SELECT: nothing or a WITH clause.
        var before: [Word]
        var items: [[Word]]
        var isDistinct: Bool
        /// From FROM up to ORDER BY, LIMIT or OFFSET: the tables, WHERE, GROUP BY, HAVING and what else decides the rows.
        var rows: [Word]
        /// GROUP BY ALL: the select list itself says by what is grouped.
        var groupsByAll = false
        /// GROUP BY 1, 2: the places in the select list say by what is grouped.
        var groupsByPlace = false
    }

    /// Functions that make one value of many rows: an item that is built of them alone does not change by what `GROUP BY ALL` groups.
    static let aggregates: Set<String> = ["count", "sum", "avg", "mean", "min", "max", "median", "mode", "stddev", "stddev_samp", "stddev_pop", "variance", "var_samp", "var_pop",
                                          "corr", "covar_samp", "covar_pop", "quantile", "quantile_cont", "quantile_disc", "list", "array_agg", "string_agg", "arg_max", "arg_min",
                                          "max_by", "min_by", "approx_count_distinct", "any_value", "first", "last", "bool_and", "bool_or", "product", "count_if", "count_star"]

    private static func opens(_ word: Word) -> Int {
        guard word.kind == .operator else { return 0 }
        return word.text.reduce(0) { $0 + ("([{".contains($1) ? 1 : ")]}".contains($1) ? -1 : 0) }
    }

    /// The parts between the commas outside all parentheses.
    static func split(_ words: ArraySlice<Word>) -> [[Word]] {
        var parts: [[Word]] = [[]], depth = 0
        for word in words {
            depth += opens(word)
            if depth == 0, word.kind == .operator, word.text == "," { parts.append([]) } else { parts[parts.count - 1].append(word) }
        }
        return parts.filter { !$0.isEmpty }
    }

    /// `nil`: not one statement of that form.
    static func parts(of sql: String, syntax: SQLSyntax) -> Parts? {
        let spans = syntax.statements(in: sql)
        guard spans.count == 1, let span = spans.first else { return nil }
        let text = sql as NSString
        let words: [Word] = syntax.tokens(in: sql)
            .filter { $0.range.lowerBound >= span.range.lowerBound && $0.range.upperBound <= span.range.upperBound && $0.kind != .comment && $0.kind != .terminator }
            .map { token in
                let word = text.substring(with: NSRange(token.range))
                return Word(text: token.kind == .string ? word : word.lowercased(), kind: token.kind)
            }
        // The words outside all parentheses, by their place.
        var top: [Int] = [], depth = 0
        for (index, word) in words.enumerated() {
            let change = opens(word)
            if depth == 0, change == 0 { top.append(index) }
            depth += change
            guard depth >= 0 else { return nil }
        }
        guard depth == 0, !words.isEmpty else { return nil }
        func isWord(_ index: Int, _ text: String) -> Bool { index < words.count && (words[index].kind == .keyword || words[index].kind == .identifier) && words[index].text == text }
        // One SELECT there, and no set operation.
        guard !top.contains(where: { index in ["union", "intersect", "except"].contains { isWord(index, $0) } }) else { return nil }
        let selects = top.filter { isWord($0, "select") }
        guard selects.count <= 1 else { return nil }
        var parts: Parts
        let from: Int
        if let select = selects.first {
            guard select == 0 || isWord(0, "with"), let found = top.first(where: { $0 > select && isWord($0, "from") }) else { return nil }
            from = found
            // (DISTINCT is said of the whole list, not of its first item; DISTINCT ON (...) is left alone.)
            let isDistinct = isWord(select + 1, "distinct")
            guard !isDistinct || !isWord(select + 2, "on") else { return nil }
            let items = split(words[(select + (isDistinct ? 2 : 1))..<from])
            guard !items.isEmpty else { return nil }
            parts = Parts(before: Array(words[..<select]), items: items, isDistinct: isDistinct, rows: [])
        } else {
            guard isWord(0, "from") else { return nil }
            from = 0
            parts = Parts(before: [], items: [[Word(text: "*", kind: .operator)]], isDistinct: false, rows: [])
        }
        // Where the order and the cut begin: ORDER BY, LIMIT, or OFFSET with its number (a column may be called offset).
        let end = top.first { index in
            index > from && ((isWord(index, "order") && isWord(index + 1, "by")) || isWord(index, "limit")
                             || (isWord(index, "offset") && index + 1 < words.count && words[index + 1].kind == .number))
        } ?? words.count
        parts.rows = Array(words[from..<end])
        if let group = top.first(where: { $0 > from && $0 < end && isWord($0, "group") && isWord($0 + 1, "by") }) {
            let until = top.first { index in index > group + 1 && index < end && ["having", "qualify", "window"].contains { isWord(index, $0) } } ?? end
            let by = split(words[(group + 2)..<until])
            parts.groupsByAll = by.count == 1 && by[0].count == 1 && by[0][0].text == "all" && by[0][0].kind != .string
            parts.groupsByPlace = by.contains { $0.count == 1 && $0[0].kind == .number }
        }
        return parts
    }

    /// An item whose columns all stand inside aggregate functions: `count(*) AS n`, `round(avg(x), 1)`.
    static func isAggregate(_ item: [Word]) -> Bool {
        var depth = 0, inside: Int?, found = false
        for (index, word) in item.enumerated() {
            let next = index + 1 < item.count ? item[index + 1] : nil
            let calls = next.map { $0.kind == .operator && $0.text.hasPrefix("(") } ?? false
            if inside == nil, calls, word.kind != .string, aggregates.contains(word.text) { inside = depth; found = true }
            else if inside == nil, word.kind == .identifier || word.kind == .keyword, !calls, word.text != "as" {
                // (A name after AS or after a closing parenthesis, at the end, is the item's own name, not a column.)
                let before = index > 0 ? item[index - 1] : nil
                let isName = before.map { ($0.kind != .string && $0.text == "as") || ($0.kind == .operator && $0.text.hasSuffix(")")) } ?? false
                if !isName || index != item.count - 1 { return false }
            } else if inside == nil, word.kind == .operator, word.text == "*" { return false }
            depth += opens(word)
            if let level = inside, depth <= level, opens(word) < 0 { inside = nil }
        }
        return found
    }

    /// Whether `later` refines `earlier`: it reads the same rows (the same FROM, WHERE, GROUP BY and HAVING, token by token;
    /// the order and the cut may differ) and its select list holds every item of the earlier one, with its name. So the
    /// later result says all that the earlier one said. The two as the same statement count as well.
    public static func refines(_ later: String, _ earlier: String, syntax: SQLSyntax) -> Bool {
        guard let new = parts(of: later, syntax: syntax), let old = parts(of: earlier, syntax: syntax) else { return false }
        guard new.before == old.before, new.rows == old.rows else { return false }
        let added = new.items.filter { !old.items.contains($0) }
        guard old.items.allSatisfy(new.items.contains) else { return false }
        // DISTINCT, GROUP BY ALL and GROUP BY 1: another select list may be other rows.
        if new.isDistinct || old.isDistinct { return added.isEmpty && new.isDistinct == old.isDistinct }
        if new.groupsByAll, !added.allSatisfy(isAggregate) { return false }
        if new.groupsByPlace, Array(new.items.prefix(old.items.count)) != old.items { return false }
        return true
    }
}

public extension AskTurn {
    /// A statement has just run and given a result (the step `id`): the earlier statements of this turn that it refines
    /// are marked, and are no longer listed (`logSteps`). They stay in `steps`, with their results.
    mutating func noteRefinements(by id: String, syntax: SQLSyntax) {
        func ran(_ step: AskStep) -> Bool { step.kind == .query && !AskTurn.isFailedAttempt(step) && step.resultID != nil && step.sql != nil }
        guard let index = steps.firstIndex(where: { $0.id == id }), ran(steps[index]), let sql = steps[index].sql else { return }
        for earlier in steps.indices.prefix(index) where ran(steps[earlier]) && steps[earlier].refinedBy == nil {
            if AskNear.refines(sql, steps[earlier].sql ?? "", syntax: syntax) { steps[earlier].refinedBy = id }
        }
    }
}
