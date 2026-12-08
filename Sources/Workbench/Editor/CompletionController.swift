// The list of suggestions under the cursor, without its window: what is in it, in which
// order, which row is selected, and what accepting a row does to the text.
//
// Where the items come from:
//   - the engine (`Completion.suggestions`), asked twice per list: once at the start of the
//     word (everything that could stand there: the pool, kept while the word is typed, so that
//     most keystrokes need no answer from the engine at all and the list follows within the
//     same pass of the run loop) and once at the cursor (what the engine itself finds for the
//     word so far), merged when it arrives;
//   - the catalog snapshot, for the columns behind `alias.` and the types beside columns;
//   - the names already written in the statement (aliases, CTEs), which no catalog has;
//   - the columns of the last live preview of the statement (or of one of its CTEs): for
//     `FROM 'file.parquet'` or a subquery the catalog knows nothing, but the preview has
//     just shown what the columns are.
// On top comes the order: how well the typed word matches (FuzzyMatcher), what was accepted
// recently, what belongs to the tables of the statement, and then the engine's own order.
import Foundation
import DuckDBEngine

/// A row of the list.
public struct CompletionItem: Sendable, Equatable {
    public var suggestion: Suggestion
    /// The characters of `suggestion.label` that the typed word matched (UTF-16), to be set bold.
    public var matches: [NSRange]
    /// Where the replacement starts when this row is accepted; it ends at the cursor.
    public var replaceStart: Int
    public var isRecent: Bool
}

/// What was accepted lately: those come first among equally good matches.
public final class CompletionHistory: @unchecked Sendable {
    private let lock = NSLock()
    private var recent: [String] = []
    public let capacity: Int
    public init(capacity: Int = 50) { self.capacity = capacity }

    private static func key(_ suggestion: Suggestion) -> String { suggestion.kind.rawValue + ":" + suggestion.label.lowercased() }

    public func record(_ suggestion: Suggestion) {
        let key = CompletionHistory.key(suggestion)
        lock.withLock {
            recent.removeAll { $0 == key }
            recent.insert(key, at: 0)
            if recent.count > capacity { recent.removeLast(recent.count - capacity) }
        }
    }

    /// 0 for the item accepted last; `nil` when it was not accepted lately.
    public func rank(of suggestion: Suggestion) -> Int? {
        let key = CompletionHistory.key(suggestion)
        return lock.withLock { recent.firstIndex(of: key) }
    }
}

public enum CompletionRanker {
    public struct Candidate: Sendable {
        public var suggestion: Suggestion
        /// Belongs to a table of the statement.
        public var inScope: Bool
        /// Its place in the engine's answer for the word as it is typed (best first); `nil`
        /// for what did not come from that answer (the pool, the editor's own).
        public var engineRank: Int?
        public init(_ suggestion: Suggestion, inScope: Bool = false, engineRank: Int? = nil) {
            self.suggestion = suggestion
            self.inScope = inScope
            self.engineRank = engineRank
        }
    }

    /// The candidates that match `pattern`, best first, at most `limit`, each label once per
    /// kind and inserted text. Order: match tier (exact, prefix, word beginnings, substring,
    /// scattered), then recently accepted. Among what starts with the typed word the
    /// engine's own order decides next (it knows the statement's tables, and ranks for them):
    /// first what the editor alone knows to belong to the statement (columns a preview
    /// showed), then the engine's answer in its order, then the rest. Only where the engine
    /// has no say (its answer is not in yet, or the word matches in another way than as a
    /// beginning) the editor's own order applies: the tables of the statement, the closeness
    /// of the match, the order the candidates came in.
    public static func rank(_ candidates: [Candidate], pattern: String, wordStart: Int, cursor: Int, text: String,
                            history: CompletionHistory?, keywordCase: KeywordCase, limit: Int) -> [CompletionItem] {
        rank(candidates, pattern: pattern, wordStart: wordStart, cursor: cursor, source: text as NSString, history: history, keywordCase: keywordCase, limit: limit)
    }

    /// The same with the text as a string that is read in place.
    public static func rank(_ candidates: [Candidate], pattern: String, wordStart: Int, cursor: Int, source whole: NSString,
                            history: CompletionHistory?, keywordCase: KeywordCase, limit: Int) -> [CompletionItem] {
        struct Scored {
            var item: CompletionItem
            var tier: MatchTier, recency: Int, group: Int, rank: Int, scope: Int, penalty: Int, order: Int
        }
        var seen = Set<String>()
        var scored: [Scored] = []
        for (order, candidate) in candidates.enumerated() {
            var suggestion = candidate.suggestion
            if suggestion.kind == .keyword {
                suggestion.label = keywordCase.apply(suggestion.label)
                suggestion.insertText = keywordCase.apply(suggestion.insertText)
            }
            // What this item replaces decides what it is matched against. Usually that is the
            // word; an engine that replaces more (a whole quoted path) starts earlier, and
            // then all of that is the pattern. A start behind the word's is an answer made
            // for another cursor: the word it is.
            let start = suggestion.replace.lowerBound >= 0 && suggestion.replace.lowerBound < wordStart ? suggestion.replace.lowerBound : wordStart
            let own = start == wordStart ? pattern : whole.substring(with: NSRange(location: start, length: cursor - start))
            guard let match = FuzzyMatcher.match(own, in: suggestion.label) else { continue }
            // (The same column of two tables is two entries: `c.id` and `o.id`.)
            let key = suggestion.kind.rawValue + ":" + suggestion.label.lowercased() + ":" + suggestion.insertText.lowercased()
            guard seen.insert(key).inserted else { continue }
            let recency = history?.rank(of: suggestion)
            let begins = match.tier <= .prefix
            let group = !begins ? 0 : (candidate.engineRank != nil ? 1 : (candidate.inScope ? 0 : 2))
            scored.append(Scored(item: CompletionItem(suggestion: suggestion, matches: match.ranges, replaceStart: start, isRecent: recency != nil),
                                 tier: match.tier, recency: recency ?? Int.max, group: group, rank: begins ? candidate.engineRank ?? 0 : 0,
                                 scope: candidate.inScope ? 0 : 1,
                                 // With nothing typed there is no closeness: the engine's order stands.
                                 penalty: own.isEmpty ? 0 : match.penalty, order: order))
        }
        scored.sort { a, b in
            if a.tier != b.tier { return a.tier < b.tier }
            if a.recency != b.recency { return a.recency < b.recency }
            if a.group != b.group { return a.group < b.group }
            if a.rank != b.rank { return a.rank < b.rank }
            if a.group == 1 { return a.order < b.order }
            if a.scope != b.scope { return a.scope < b.scope }
            if a.penalty != b.penalty { return a.penalty < b.penalty }
            return a.order < b.order
        }
        return scored.prefix(limit).map(\.item)
    }
}

@MainActor
public final class CompletionController {
    public enum Trigger: Sendable, Equatable {
        /// Text was typed (the characters).
        case typed(String)
        /// Text was deleted.
        case deleted
        /// ⌃Space or Esc: open whatever the word.
        case explicit
        /// The cursor moved without the text changing, or the text changed in another way
        /// (paste, undo): the list closes.
        case moved
    }

    /// The engine's suggestions; without it the catalog and the statement's own names are used.
    public var provider: Completion?
    public var catalog = CatalogIndex.empty
    public let history: CompletionHistory
    /// Called whenever `items`, `selectedIndex` or `isVisible` changed.
    public var onChange: (() -> Void)?

    public private(set) var items: [CompletionItem] = []
    public private(set) var selectedIndex = 0
    /// Whether a list is open. It is drawn when it also has rows (`isVisible`).
    public private(set) var isActive = false
    public var isVisible: Bool { isActive && !items.isEmpty }
    public var selectedItem: CompletionItem? { isVisible && items.indices.contains(selectedIndex) ? items[selectedIndex] : nil }

    /// How many rows the list holds at most, how many candidates are asked for at the start
    /// of a word, and how many at the cursor.
    public var displayLimit = 200
    public var poolLimit = 2_000
    public var requestLimit = 200

    // One list from opening to closing: the same word, from its start.
    private struct Session: Equatable {
        var wordStart: Int
        var place: CompletionContext.Place
        var qualifier: [String]
    }
    private var session: Session?
    private var sessionNumber = 0
    private var pool: [Suggestion] = []
    private var latest: [Suggestion] = []
    private var local: [CompletionRanker.Candidate] = []
    /// The columns the live preview showed, that apply at the cursor: before the engine's.
    private var fromPreview: [CompletionRanker.Candidate] = []
    /// What live previews returned, per statement (by its index in the text): for the whole
    /// statement, with what it read from at that time, and for its CTEs by name.
    private struct PreviewedColumns {
        var whole: (sources: String, columns: [ResultColumn])?
        var ctes: [String: [ResultColumn]] = [:]
    }
    private var previewed: [Int: PreviewedColumns] = [:]
    private var scopeColumns = Set<String>()
    private var scopeTables = Set<String>()
    private var context: CompletionContext?
    private var snapshot = SyntaxSnapshot.empty
    private var keywordCase = KeywordCase.upper
    private var requestNumber = 0
    private var selectionWasMoved = false
    /// Characters typed into the word since the list opened.
    private var typedSinceOpen = 0

    /// The start of the word for which the list was closed by hand (Esc): typing on in that
    /// word does not bring it back; ⌃Space does.
    private var closedForWord: Int?

    /// Esc: closes the list, and it stays closed while this word is typed.
    public func dismissByHand() {
        let word = isActive ? context?.wordRange.lowerBound : nil
        dismiss()
        closedForWord = word
    }

    /// Whether the row was chosen by moving in the list: then a character that ends a word
    /// (a dot, a comma, a space, a parenthesis) takes the row before it is typed.
    public var commitsOnPunctuation: Bool { isVisible && selectionWasMoved }

    /// Whether Return means "take this row" (Tab always does). Only when the person has
    /// shown that the list is what they are looking at: moved in it, or typed on after it
    /// opened; and never for a row that would put in what is typed already. Otherwise
    /// Return is a new line: at the end of `FROM t` the list that `t` opened must not take
    /// the key that ends the line.
    public var acceptsReturn: Bool {
        guard isVisible, items.indices.contains(selectedIndex) else { return false }
        if selectionWasMoved { return true }
        guard typedSinceOpen > 0 else { return false }
        let insert = items[selectedIndex].suggestion.insertText.trimmingCharacters(in: .whitespaces)
        return insert.caseInsensitiveCompare(context?.word ?? "") != .orderedSame
    }
    private var tasks: [Int: Task<Void, Never>] = [:]
    private var taskNumber = 0
    /// For measurements: how many answers of the engine were dropped as stale.
    public private(set) var droppedAnswers = 0

    public init(history: CompletionHistory = CompletionHistory()) {
        self.history = history
    }

    // MARK: columns from the live preview

    /// A live preview returned these columns for `target` of `statement`. They are offered
    /// in that statement from now on: a CTE's columns while it has a CTE of that name, the
    /// whole statement's while it still reads from the same sources (`StatementScope.sources`).
    public func recordPreview(columns: [ResultColumn], target: PreviewTargetInfo, statement: StatementSpan, in snapshot: SyntaxSnapshot) {
        // A script is edited in one place at a time: what was learned about statements that
        // are no longer there (by their number) is of no use.
        previewed = previewed.filter { $0.key < snapshot.statements.count }
        var entry = previewed[statement.index] ?? PreviewedColumns()
        switch target.kind {
        case .cte:
            if let name = target.name { entry.ctes[unquoted(name).lowercased()] = columns }
        case .wholeStatement:
            entry.whole = (StatementScope.sources(of: statement, in: snapshot), columns)
        case .subquery, .branch, .expression:
            return                      // nothing in the text names their columns
        }
        previewed[statement.index] = entry
    }

    /// Forgets what previews returned (another session: other tables behind the same names).
    public func forgetPreviews() {
        previewed = [:]
    }

    private func unquoted(_ name: String) -> String {
        name.hasPrefix("\"") && name.hasSuffix("\"") && name.utf16.count >= 2 ? String(name.dropFirst().dropLast()).replacingOccurrences(of: "\"\"", with: "\"") : name
    }

    // MARK: input

    /// The text or the cursor changed. `snapshot` is the text as it is now.
    public func update(snapshot: SyntaxSnapshot, cursor: Int, trigger: Trigger) {
        guard let context = CompletionContext.at(cursor, in: snapshot) else { return dismiss() }
        // (The text before the word cannot change while a list is open: every change that is
        // not typing at the cursor closes it. So the start of the word names the list.)
        let next = Session(wordStart: context.wordRange.lowerBound, place: context.place, qualifier: context.qualifier)
        // Closed with Esc: closed for this word, until it is asked for.
        if let closed = closedForWord, closed != context.wordRange.lowerBound { closedForWord = nil }
        if !isActive {
            switch trigger {
            case .explicit: closedForWord = nil
            case .typed(let inserted): guard closedForWord == nil, context.opensAutomatically(after: inserted) else { return }
            case .deleted, .moved: return
            }
        } else {
            switch trigger {
            case .moved: return dismiss()
            case .deleted:
                // Deleted back over the start of the word, or to nothing where nothing was asked for.
                if next != session || (context.word.isEmpty && context.qualifier.isEmpty && context.place == .code) { return dismiss() }
            case .typed(let inserted):
                // A space or an operator ends the word: the list has done its work.
                if next != session, !context.opensAutomatically(after: inserted) { return dismiss() }
            case .explicit: break
            }
        }
        if isActive, next == session, case .typed = trigger { typedSinceOpen += 1 }
        self.snapshot = snapshot
        isSuspended = false
        self.context = context
        if next != session || !isActive {
            session = next
            sessionNumber += 1
            pool = []
            latest = []
            selectionWasMoved = false
            typedSinceOpen = 0
            prepareLocal(context, cursor: cursor)
            keywordCase = KeywordCase.detect(in: snapshot, typed: context.word, around: cursor)
            requestPool(context, number: sessionNumber)
        }
        isActive = true
        // Keep the engine's last answer while the next one is on its way: it is filtered by
        // the word as it is now, so nothing flickers and nothing wrong is shown.
        rebuild(resetSelection: true)
        requestLatest(context)
    }

    /// Closes the list. Answers that are still on their way are dropped.
    public func dismiss() {
        guard isActive || !items.isEmpty else { return }
        isActive = false
        session = nil
        sessionNumber += 1
        requestNumber += 1
        items = []
        pool = []
        latest = []
        selectedIndex = 0
        onChange?()
    }

    public func moveSelection(by delta: Int) {
        guard isVisible else { return }
        // The arrows stop at the ends, as in a menu.
        let next = max(0, min(items.count - 1, selectedIndex + delta))
        select(next)
    }

    public func select(_ index: Int) {
        guard isVisible, items.indices.contains(index), index != selectedIndex else { return }
        selectedIndex = index
        selectionWasMoved = true
        onChange?()
    }

    /// The change that puts the selected row into the text, with the cursor at `cursor`.
    /// The list closes and the row is remembered as recently used.
    public func accept(cursor: Int, in text: String) -> TextEdit? {
        accept(cursor: cursor, in: text as NSString)
    }

    public func accept(cursor: Int, in whole: NSString) -> TextEdit? {
        guard let item = selectedItem else { return nil }
        let start = max(0, min(item.replaceStart, cursor))
        var insert = item.suggestion.insertText
        if (item.suggestion.kind == .function || item.suggestion.kind == .tableFunction) && !insert.hasSuffix("(") { insert += "(" }
        // What is there already is not written twice: `count|(x)`, `FROM| t`.
        if cursor < whole.length {
            let next = whole.character(at: cursor)
            if insert.hasSuffix("("), next == 0x28 { insert.removeLast() }
            if insert.hasSuffix(" "), next == 0x20 { insert.removeLast() }
        }
        if item.suggestion.kind == .directory, !insert.hasSuffix("/") { insert += "/" }
        history.record(item.suggestion)
        dismiss()
        return TextEdit(range: NSRange(location: start, length: cursor - start), replacement: insert,
                        selection: NSRange(location: start + insert.utf16.count, length: 0))
    }

    /// Whether an answer of the engine is still on its way.
    public var hasPendingRequests: Bool { !tasks.isEmpty }

    /// Waits for every answer of the engine that is on its way (tests, measurements).
    public func settle() async {
        while let task = tasks.values.first { await task.value }
    }

    // MARK: candidates

    /// What the editor itself knows for this place: the columns of the table before the dot,
    /// the tables of a schema before the dot, the names the statement already uses.
    private func prepareLocal(_ context: CompletionContext, cursor: Int) {
        local = []
        fromPreview = []
        scopeColumns = []
        scopeTables = []
        guard context.place == .code else { return }
        let replace = context.wordRange
        let statement = snapshot.statement(at: cursor)
        let scoped = statement.map { StatementScope.tables(of: $0, in: snapshot) } ?? []
        // What the live preview showed for this statement, as far as it still applies.
        let known = statement.flatMap { previewed[$0.index] }
        func previewColumns(_ columns: [ResultColumn], of source: String) -> [CompletionRanker.Candidate] {
            columns.map {
                CompletionRanker.Candidate(Suggestion(kind: .column, label: $0.name, insertText: quoted($0.name), replace: replace,
                                                      detail: "\($0.typeName) · \(source)"), inScope: true)
            }
        }
        var wholeColumns: [CompletionRanker.Candidate] = []
        if let statement, let whole = known?.whole {
            // Good while the statement still reads from what it read from then; an alias or
            // a join added behind that takes nothing away.
            let now = StatementScope.sources(of: statement, in: snapshot)
            if now == whole.sources || (!whole.sources.isEmpty && now.hasPrefix(whole.sources + " ")) {
                wholeColumns = previewColumns(whole.columns, of: "preview")
            }
        }
        for table in scoped {
            scopeTables.insert(table.name.lowercased())
            if let entry = catalog.table(table.path) { for column in entry.table.columns { scopeColumns.insert(column.name.lowercased()) } }
        }
        func columns(of entry: CatalogIndex.Entry) -> [CompletionRanker.Candidate] {
            entry.table.columns.map {
                CompletionRanker.Candidate(Suggestion(kind: .column, label: $0.name, insertText: quoted($0.name), replace: replace,
                                                      detail: "\($0.typeName) · \(entry.table.name)"), inScope: true)
            }
        }
        if let last = context.qualifier.last {
            // alias. or table. : its columns; schema. : its tables.
            let name = last.lowercased()
            let table = scoped.first { ($0.alias ?? $0.name).lowercased() == name } ?? scoped.first { $0.name.lowercased() == name }
            if let table, table.path.count == 1, let columns = known?.ctes[table.name.lowercased()] {
                // A CTE of this statement that was previewed.
                local = previewColumns(columns, of: table.name)
            } else if let entry = table.flatMap({ catalog.table($0.path) }) ?? (table == nil ? catalog.table(context.qualifier) : nil) {
                local = columns(of: entry)
            } else if !wholeColumns.isEmpty, catalog.tables(inSchema: last).isEmpty {
                // A name for something the catalog does not have (the alias of a file or of a
                // subquery): what the statement returned is the best there is.
                local = wholeColumns
            } else {
                local = catalog.tables(inSchema: last).map {
                    CompletionRanker.Candidate(Suggestion(kind: $0.table.kind == .view ? .view : .table, label: $0.table.name, insertText: quoted($0.table.name),
                                                          replace: replace, detail: $0.schema))
                }
            }
            return
        }
        // The CTEs the statement reads from, then what the statement itself returned.
        for table in scoped where table.path.count == 1 {
            if let columns = known?.ctes[table.name.lowercased()] { fromPreview += previewColumns(columns, of: table.name) }
        }
        fromPreview += wholeColumns
        for candidate in fromPreview { scopeColumns.insert(candidate.suggestion.label.lowercased()) }
        // The names of the statement itself: aliases and CTEs are in no catalog.
        guard let statement else { return }
        var seen = Set<String>()
        for index in snapshot.tokenIndexes(in: statement.range) {
            let token = snapshot.tokens[index]
            guard token.kind == .identifier, token.range.upperBound != cursor else { continue }
            let lexeme = snapshot.lexeme(token)
            guard lexeme.utf16.count > 1, seen.insert(lexeme.lowercased()).inserted else { continue }
            local.append(CompletionRanker.Candidate(Suggestion(kind: .other, label: lexeme, insertText: lexeme, replace: replace, detail: "in this statement")))
            if seen.count >= 200 { break }
        }
        // Without an engine the catalog has to do.
        if provider == nil {
            for entry in catalog.allTables.sorted(by: { $0.table.name.lowercased() < $1.table.name.lowercased() }) {
                local.append(CompletionRanker.Candidate(Suggestion(kind: entry.table.kind == .view ? .view : .table, label: entry.table.name,
                                                                   insertText: quoted(entry.table.name), replace: replace,
                                                                   detail: entry.schema == "main" ? nil : entry.schema)))
                if scopeTables.contains(entry.table.name.lowercased()) { local.append(contentsOf: columns(of: entry)) }
            }
        }
    }

    /// A name as SQL takes it: in double quotes when it is not a plain lower-case word.
    private func quoted(_ name: String) -> String {
        let plain = name.utf16.allSatisfy { ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x5F || ($0 >= 0x41 && $0 <= 0x5A) }
            && !(name.utf16.first.map { $0 >= 0x30 && $0 <= 0x39 } ?? true)
        return plain ? name : "\"" + name.replacingOccurrences(of: "\"", with: "\"\"", options: .literal) + "\""
    }

    /// The engine's suggestion with what the catalog adds: the type and table of a column.
    private func candidate(_ suggestion: Suggestion, engineRank: Int? = nil) -> CompletionRanker.Candidate {
        var suggestion = suggestion
        let name = suggestion.label.lowercased()
        var inScope = false
        switch suggestion.kind {
        case .column:
            inScope = scopeColumns.contains(name)
            let owners = catalog.tables(withColumn: name)
            let scoped = owners.filter { scopeTables.contains($0.table.name.lowercased()) }
            // The engine's word about a column stands. Where it says nothing, the catalog
            // does: the statement's own table(s) that have such a column, else the only
            // table that has one.
            if suggestion.detail == nil {
                if let owner = scoped.first, let column = owner.table.columns.first(where: { $0.name.lowercased() == name }) {
                    suggestion.detail = "\(column.typeName) · " + scoped.map(\.table.name).joined(separator: ", ")
                } else if owners.count == 1, let column = owners[0].table.columns.first(where: { $0.name.lowercased() == name }) {
                    suggestion.detail = "\(column.typeName) · \(owners[0].table.name)"
                }
            }
        case .table, .view:
            inScope = scopeTables.contains(name)
            if suggestion.detail == nil, let entry = catalog.table([suggestion.label]), entry.schema != "main" { suggestion.detail = entry.schema }
        default: break
        }
        return CompletionRanker.Candidate(suggestion, inScope: inScope, engineRank: engineRank)
    }

    /// The text is being edited: the snapshot the list was made from is let go (it reads the
    /// editor's text in place, and is not to be kept across an edit). Until the next `update`
    /// the list stays as it is and answers of the engine are kept but not shown.
    public func releaseSnapshot() {
        snapshot = .empty
        isSuspended = true
    }
    private var isSuspended = false

    /// What the engine is given: the text of the statement up to the cursor, not the whole
    /// script (only what stands before the cursor in the statement decides, and a script can
    /// be megabytes). `base` is where that text starts in the editor text.
    private func piece(upTo cursor: Int) -> (text: String, base: Int) {
        var index = snapshot.tokenIndexes(in: 0..<max(0, cursor)).upperBound - 1
        var base = 0
        while index >= 0 {
            let token = snapshot.tokens[index]
            if token.kind == .terminator, token.range.upperBound <= cursor {
                base = token.range.upperBound
                break
            }
            index -= 1
        }
        return (snapshot.source.substring(with: NSRange(location: base, length: max(0, min(cursor, snapshot.length) - base))), base)
    }

    private func moved(_ suggestions: [Suggestion], by base: Int) -> [Suggestion] {
        guard base != 0 else { return suggestions }
        return suggestions.map { suggestion in
            var suggestion = suggestion
            suggestion.replace = (suggestion.replace.lowerBound + base)..<(suggestion.replace.upperBound + base)
            return suggestion
        }
    }

    private func rebuild(resetSelection: Bool) {
        guard let context, isActive, !isSuspended else { return }
        let selected = selectedItem
        var candidates: [CompletionRanker.Candidate] = []
        let resolvedQualifier = !context.qualifier.isEmpty && !local.isEmpty
        if resolvedQualifier {
            // Behind `alias.` only what belongs to it; the engine's list for that place is
            // every name there is.
            candidates = local
        } else {
            var engine = latest + pool
            let ranked = latest.count
            if context.place == .filePath { engine = engine.filter { $0.kind == .file || $0.kind == .directory } }
            // What the preview showed first: it is what these names mean in this statement,
            // and the engine's entry of the same name may be another table's column.
            candidates = fromPreview + engine.enumerated().map { index, suggestion in
                // (In a path nothing was filtered out of the answer's order that matters.)
                candidate(suggestion, engineRank: index < ranked && context.place == .code ? index : nil)
            }
            // The statement's own names last, and only where the engine has not got them.
            var known = Set(engine.map { $0.label.lowercased() })
            for item in fromPreview { known.insert(item.suggestion.label.lowercased()) }
            for item in local where item.suggestion.kind != .other { known.insert(item.suggestion.label.lowercased()) }
            candidates += local.filter { $0.suggestion.kind != .other || !known.contains($0.suggestion.label.lowercased()) }
        }
        var ranked = CompletionRanker.rank(candidates, pattern: context.word, wordStart: context.wordRange.lowerBound, cursor: context.cursor,
                                           source: snapshot.source, history: history, keywordCase: keywordCase, limit: displayLimit)
        var index = 0
        // The first row is selected unless the person chose another: then that one stays
        // selected wherever the list puts it (an answer of the engine may reorder the rows).
        if selectionWasMoved, let selected,
           let same = ranked.firstIndex(where: { $0.suggestion.label == selected.suggestion.label && $0.suggestion.kind == selected.suggestion.kind }) {
            index = same
        } else if resetSelection {
            selectionWasMoved = false
        }
        // A word that is already complete and the only thing on offer: nothing to choose, and
        // Return should be a new line.
        if ranked.count == 1, !context.word.isEmpty, ranked[0].suggestion.label.lowercased() == context.word.lowercased() { ranked = [] }
        let changed = ranked != items || index != selectedIndex
        items = ranked
        selectedIndex = index
        if changed { onChange?() }
    }

    // MARK: the engine

    private func track(_ work: @escaping @MainActor () async -> Void) {
        taskNumber += 1
        let number = taskNumber
        tasks[number] = Task { [weak self] in
            await work()
            self?.tasks[number] = nil
        }
    }

    private func requestPool(_ context: CompletionContext, number: Int) {
        // In a path the start of the word is no place the engine knows better than the cursor;
        // with nothing typed the request at the cursor is the same one.
        guard let provider, context.place == .code, !context.word.isEmpty else { return }
        let (text, base) = piece(upTo: context.wordRange.lowerBound)
        let start = context.wordRange.lowerBound - base, limit = poolLimit
        track { [weak self] in
            let answer = await provider.suggestions(for: text, cursor: start, limit: limit)
            guard let self else { return }
            guard number == self.sessionNumber, self.isActive else { self.droppedAnswers += 1; return }
            self.pool = self.moved(answer, by: base)
            self.rebuild(resetSelection: false)
        }
    }

    private func requestLatest(_ context: CompletionContext) {
        guard let provider else { return }
        requestNumber += 1
        let (text, base) = piece(upTo: context.cursor)
        let number = requestNumber, cursor = context.cursor - base, limit = requestLimit
        track { [weak self] in
            let answer = await provider.suggestions(for: text, cursor: cursor, limit: limit)
            guard let self else { return }
            // An answer for a text that has changed since: a newer one is on its way.
            guard number == self.requestNumber, self.isActive else { self.droppedAnswers += 1; return }
            self.latest = self.moved(answer, by: base)
            self.rebuild(resetSelection: false)
        }
    }
}
