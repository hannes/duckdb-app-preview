// Previewing a PART of a statement: a CTE, a subquery, one branch of a UNION.
//
// By default live querying previews the whole statement under the cursor. The person at the
// keyboard can narrow that to a part of it (click its hint, ⌘-click inside it, ⌃⌘↓) and then
// keep typing inside the part while its rows are on screen; ⌃⌘↑ widens again, Esc goes back
// to the whole statement.
//
// What the parts of a statement are, and how one is run alone, is the engine's to say:
// `SQLSyntax.previewTargets(in:)` and `Session.preview(_:target:policy:)`. This file keeps
// which of them is chosen, across edits, and puts the engine's ranges (which are inside one
// statement) where they are in the editor text.
import Foundation
import DuckDBEngine

/// One part of a statement that can be previewed alone, as the editor sees it.
public struct PreviewNode: Sendable, Equatable {
    /// The engine's target, with ranges inside the statement. `engine.id` names the node
    /// among the nodes of its statement.
    public var engine: PreviewTarget
    public var kind: PreviewTargetInfo.Kind
    /// The name of a CTE, as written.
    public var name: String?
    /// The part's own SQL in the editor text (UTF-16): the body of a CTE or subquery without
    /// its parentheses, a branch from its first token to its last.
    public var range: UTF16Range
    /// Where pointing offers the part: the name of a CTE where it is defined and where it is
    /// read from, the opening parenthesis and the first word of a subquery, the first word of
    /// a branch.
    public var handles: [UTF16Range]
    /// The `id` of the part this one is inside of; `nil` directly inside the statement.
    public var parent: Int?
    /// Why the part cannot run alone ("depends on the outer query"); `nil` as long as nobody
    /// knows of a reason. Only the database can tell, so this is known after a preview of the
    /// part was tried, and until the statement's text changes.
    public var unavailable: String?

    public var id: Int { engine.id }

    public func info(statement: StatementSpan) -> PreviewTargetInfo {
        PreviewTargetInfo(kind: kind, name: name, range: NSRange(range), statementIndex: statement.index, unavailable: unavailable)
    }
}

/// What live querying is asked to preview: the statement, and the part of it (or all of it).
public struct PreviewRequest: Sendable, Equatable {
    /// The whole statement the target is (part of): what the engine is given.
    public var statement: StatementSpan
    public var target: PreviewTargetInfo
    /// The engine's target for a part (`Session.preview(_:target:policy:)`); `nil` for the
    /// whole statement.
    public var part: PreviewTarget?
    /// Two requests with the same key have the same rows: the statement's text for the whole,
    /// the SQL that produces the part for a part (typing elsewhere in the statement does not
    /// change it, and so does not ask the engine again).
    public var key: String

    public init(statement: StatementSpan, target: PreviewTargetInfo, part: PreviewTarget?, key: String) {
        self.statement = statement
        self.target = target
        self.part = part
        self.key = key
    }

    /// The statement as a whole.
    public init(statement: StatementSpan) {
        self.init(statement: statement, target: .whole(statement), part: nil, key: statement.text)
    }
}

// MARK: - which part is targeted

/// Keeps what is previewed, across edits and cursor movement. The default is the whole
/// statement under the cursor, and it follows the cursor. Once something was chosen (a part
/// of a statement, or the whole of a statement the cursor is not in: `pin`, `narrow`), it
/// stays chosen wherever the cursor goes; it is given up by `reset` (Esc, the crumb), by an
/// edit that removes the part, and by an edit anywhere outside its statement: live preview
/// follows what is being typed.
@MainActor public final class PreviewTargeting: PreviewTargetStrategy {
    // (`request(for:in:)` below is the strategy.)
    private let syntax: SQLSyntax
    /// What was chosen, as it was found last: its kind and name, where it is, and where its
    /// statement is.
    private var pinned: (kind: PreviewTargetInfo.Kind, name: String?, range: UTF16Range, statementRange: UTF16Range)?
    /// The parts of the statement that is previewed, for the last snapshot asked about.
    public private(set) var nodes: [PreviewNode] = []
    /// A statement longer than this gets its parts in a pause, not in the keystroke.
    public var deferLimit = 1_500
    /// The parts of the statement under the cursor have not been looked for yet.
    public private(set) var partsAreDue = false

    /// The parts that `request` left for later. True when there was something to do (the
    /// crumbs and markers may then have changed).
    @discardableResult public func resolveParts(in snapshot: SyntaxSnapshot) -> Bool {
        guard partsAreDue else { return false }
        partsAreDue = false
        guard pinned == nil, let statement, statement.range.upperBound <= snapshot.length,
              let current = snapshot.statement(at: statement.range.lowerBound), current.range == statement.range, current.text == statement.text else { return false }
        nodes = nodes(of: statement, in: snapshot)
        return true
    }
    /// The statement that is previewed: the one something was chosen in, else the cursor's.
    public private(set) var statement: StatementSpan?
    /// The targeted part among `nodes`; `nil`: the whole statement.
    public private(set) var targetedNode: PreviewNode?
    /// The engine's targets of statements that were looked at, by their text: moving the
    /// cursor and scrolling ask nothing, typing asks once per change of a statement.
    private var cache: [String: [PreviewTarget]] = [:]
    /// Parts of that statement that a preview found unable to run alone, by their range in it.
    private var unavailable: (text: String, reasons: [UTF16Range: String])?

    public init(syntax: SQLSyntax) {
        self.syntax = syntax
    }

    /// The parts of `statement` (any statement of the text, not only the cursor's).
    public func nodes(of statement: StatementSpan, in snapshot: SyntaxSnapshot) -> [PreviewNode] {
        let targets: [PreviewTarget]
        if let known = cache[statement.text] { targets = known } else {
            targets = syntax.previewTargets(in: statement.text)
            // (Every keystroke in a statement is a new text: the old ones are let go in bulk.)
            if cache.count >= 200 { cache = [:] }
            cache[statement.text] = targets
        }
        let base = statement.range.lowerBound
        let text = snapshot.source
        let reasons = unavailable?.text == statement.text ? unavailable?.reasons ?? [:] : [:]
        func moved(_ range: UTF16Range) -> UTF16Range { (range.lowerBound + base)..<(range.upperBound + base) }
        var nodes: [PreviewNode] = []
        for target in targets {
            let kind: PreviewTargetInfo.Kind
            var name: String?
            switch target.kind {
            case .statement: continue                      // the whole: not a part
            case .cte(let cte): kind = .cte; name = cte
            case .subquery: kind = .subquery
            case .setOperand: kind = .branch
            case .expression: continue                     // (not a part to mark: see `expressions(of:)`)
            }
            let range = moved(target.range)
            var handles: [UTF16Range] = []
            if kind == .cte {
                handles = (target.nameRange.map { [moved($0)] } ?? []) + target.references.map(moved)
            } else {
                // The first word, and for a subquery the parenthesis before it.
                if kind == .subquery {
                    var before = range.lowerBound - 1
                    while before >= base, let scalar = UnicodeScalar(text.character(at: before)), CharacterSet.whitespacesAndNewlines.contains(scalar) { before -= 1 }
                    if before >= base, text.character(at: before) == 0x28 { handles.append(before..<(before + 1)) }
                }
                if let first = snapshot.tokenIndex(at: range.lowerBound) { handles.append(snapshot.tokens[first].range) }
            }
            // Directly inside the statement: no parent among the parts.
            let parent = target.parent.flatMap { id in targets.first { $0.id == id }.flatMap { $0.kind == .statement ? nil : id } }
            nodes.append(PreviewNode(engine: target, kind: kind, name: name, range: range, handles: handles.sorted { $0.lowerBound < $1.lowerBound },
                                     parent: parent, unavailable: reasons[target.range]))
        }
        return nodes
    }

    /// The items of the select lists of `statement`: what can be previewed as one column.
    /// They are not parts with a marker; they are chosen by a click or a command.
    public func expressions(of statement: StatementSpan) -> [PreviewNode] {
        let targets: [PreviewTarget]
        if let known = cache[statement.text] { targets = known } else {
            targets = syntax.previewTargets(in: statement.text)
            if cache.count >= 200 { cache = [:] }
            cache[statement.text] = targets
        }
        let base = statement.range.lowerBound
        let reasons = unavailable?.text == statement.text ? unavailable?.reasons ?? [:] : [:]
        return targets.compactMap { target in
            guard case .expression(let alias) = target.kind else { return nil }
            let parent = target.parent.flatMap { id in targets.first { $0.id == id }.flatMap { $0.kind == .statement ? nil : id } }
            return PreviewNode(engine: target, kind: .expression, name: alias, range: (target.range.lowerBound + base)..<(target.range.upperBound + base),
                               handles: [], parent: parent, unavailable: reasons[target.range])
        }
    }

    /// The smallest part or expression of `statement` that holds `range` (an empty range: a
    /// place), and can be previewed alone.
    public func innermost(holding range: UTF16Range, of statement: StatementSpan, in snapshot: SyntaxSnapshot) -> PreviewNode? {
        (nodes(of: statement, in: snapshot) + expressions(of: statement))
            .filter { $0.unavailable == nil && $0.range.lowerBound <= range.lowerBound && range.upperBound <= $0.range.upperBound }
            .min { $0.range.count < $1.range.count }
    }

    /// Whether the statement is a query, as far as its first word tells: something a preview
    /// can show (the engine has targets for it).
    public func isQuery(_ statement: StatementSpan) -> Bool {
        if let known = cache[statement.text] { return !known.isEmpty }
        let targets = syntax.previewTargets(in: statement.text)
        if cache.count >= 200 { cache = [:] }
        cache[statement.text] = targets
        return !targets.isEmpty
    }

    /// A preview of this part (of the statement under the cursor) came back saying that it
    /// cannot run alone. It is remembered until the statement's text changes, and the target
    /// goes back to the whole statement.
    public func markUnavailable(_ target: PreviewTargetInfo, reason: String) {
        guard let statement, let node = nodes.first(where: { NSRange($0.range) == target.range && $0.kind == target.kind }) else { return }
        var reasons = unavailable?.text == statement.text ? unavailable?.reasons ?? [:] : [:]
        reasons[node.engine.range] = reason
        unavailable = (statement.text, reasons)
        if let pin = pinned, pin.range == node.range, pin.kind != .wholeStatement { pinned = nil }
    }

    private func node(_ id: Int?) -> PreviewNode? {
        guard let id else { return nil }
        return nodes.first { $0.id == id }
    }

    /// Whether something was chosen (and the preview does not simply follow the cursor).
    public var isNarrowed: Bool { pinned != nil }

    /// The text was edited (as `NSTextStorage` reports edits: the range of the new characters,
    /// and the change of length). An edit inside the chosen statement moves and resizes what
    /// was chosen with it; an edit anywhere else ends the choice.
    public func textEdited(range edited: NSRange, delta: Int) {
        guard var pin = pinned else { return }
        let replacedEnd = edited.location + edited.length - delta
        guard edited.location >= pin.statementRange.lowerBound, replacedEnd <= pin.statementRange.upperBound else {
            pinned = nil
            return
        }
        pin.statementRange = pin.statementRange.lowerBound..<max(pin.statementRange.lowerBound, pin.statementRange.upperBound + delta)
        if replacedEnd <= pin.range.lowerBound {
            pin.range = (pin.range.lowerBound + delta)..<(pin.range.upperBound + delta)
        } else if edited.location <= pin.range.upperBound {
            // Inside it, or at its end: it grows or shrinks with the edit.
            let lower = min(pin.range.lowerBound, edited.location)
            pin.range = lower..<max(lower, pin.range.upperBound + delta)
        }
        pinned = pin
    }

    /// What to preview: what was chosen while it is still there, else the whole statement
    /// under the cursor.
    public func request(for selection: NSRange, in snapshot: SyntaxSnapshot) -> PreviewRequest? {
        targetedNode = nil
        if let pin = pinned {
            // The statement that is where the chosen one was.
            let chosen = snapshot.statements.first { $0.range.lowerBound < pin.statementRange.upperBound && $0.range.upperBound > pin.statementRange.lowerBound }
            if let statement = chosen {
                let found = nodes(of: statement, in: snapshot) + (pin.kind == .expression ? expressions(of: statement) : [])
                if pin.kind == .wholeStatement {
                    self.statement = statement
                    nodes = found
                    pinned = (.wholeStatement, nil, statement.range, statement.range)
                    return PreviewRequest(statement: statement)
                }
                // The same kind of part (for a CTE: of the same name) that shares most with
                // where the chosen one was.
                var best: (node: PreviewNode, overlap: Int)?
                for node in found where node.kind == pin.kind && node.unavailable == nil {
                    if pin.kind == .cte, node.name?.lowercased() != pin.name?.lowercased() { continue }
                    let overlap = min(node.range.upperBound, pin.range.upperBound) - max(node.range.lowerBound, pin.range.lowerBound)
                    // A CTE is known by its name; anything else has to be in the same place.
                    guard overlap > 0 || pin.kind == .cte else { continue }
                    if best == nil || overlap > best!.overlap { best = (node, overlap) }
                }
                if let node = best?.node {
                    self.statement = statement
                    nodes = found
                    pinned = (node.kind, node.name, node.range, statement.range)
                    targetedNode = node
                    // What produces the part's rows names the request: unchanged by typing elsewhere.
                    let sql = syntax.previewSQL(for: node.engine, in: statement.text)?.sql ?? statement.text
                    return PreviewRequest(statement: statement, target: node.info(statement: statement), part: node.engine, key: "part of " + sql)
                }
            }
            // It is gone: the preview follows the cursor again.
            pinned = nil
        }
        guard let statement = snapshot.statement(at: selection.location) else {
            nodes = []
            self.statement = nil
            return nil
        }
        self.statement = statement
        // The parts of a long statement are not looked for at every keystroke (the engine
        // parses for them: 9 ms for 2.7 KB in a debug build): the whole statement is what
        // is previewed anyway, and `resolveParts` brings the parts when typing pauses.
        if statement.range.count > deferLimit, cache[statement.text] == nil {
            nodes = []
            partsAreDue = true
        } else {
            nodes = nodes(of: statement, in: snapshot)
            partsAreDue = false
        }
        return PreviewRequest(statement: statement)
    }

    /// Chooses `node`, a part of `statement` (any statement of the text). A part that cannot
    /// run alone is not chosen.
    @discardableResult public func pin(_ node: PreviewNode, of statement: StatementSpan) -> Bool {
        guard node.unavailable == nil else { return false }
        pinned = (node.kind, node.name, node.range, statement.range)
        return true
    }

    /// Chooses `node`, a part of the statement that is previewed now (`nodes`).
    @discardableResult public func pin(_ node: PreviewNode) -> Bool {
        guard let statement else { return false }
        return pin(node, of: statement)
    }

    /// Chooses the whole of `statement`, wherever the cursor is.
    public func pinWhole(_ statement: StatementSpan) {
        pinned = (.wholeStatement, nil, statement.range, statement.range)
    }

    /// Chooses again what `info` named (what `LiveQueryController.target` reported earlier,
    /// perhaps before a relaunch) in the text as it is now: the whole of the statement with
    /// that index, a CTE of that statement by its name, a subquery or branch by its place.
    /// When that statement has no such part any more, its whole query is chosen instead;
    /// when the text has no such statement, nothing is (the preview follows the cursor).
    ///
    /// - Parameter cursor: where the cursor is: the whole of the statement it is in needs no
    ///   choosing (and then the preview goes on following the cursor).
    /// - Returns: whether exactly what was named is chosen now.
    @discardableResult public func select(_ info: PreviewTargetInfo, in snapshot: SyntaxSnapshot, cursor: Int) -> Bool {
        guard snapshot.statements.indices.contains(info.statementIndex) else {
            reset()
            return false
        }
        let statement = snapshot.statements[info.statementIndex]
        func whole() {
            if snapshot.statement(at: cursor)?.index == statement.index { reset() } else { pinWhole(statement) }
        }
        if info.kind == .wholeStatement {
            whole()
            return true
        }
        let candidates = (info.kind == .expression ? expressions(of: statement) : nodes(of: statement, in: snapshot)).filter { $0.kind == info.kind && $0.unavailable == nil }
        var found: PreviewNode?
        if info.kind == .cte {
            found = candidates.first { $0.name?.lowercased() == info.name?.lowercased() }
        } else {
            // The one in the same place; failing that, the one that shares most with it.
            found = candidates.first { NSRange($0.range) == info.range }
            if found == nil {
                var best = 0
                for node in candidates {
                    let overlap = min(node.range.upperBound, info.range.location + info.range.length) - max(node.range.lowerBound, info.range.location)
                    if overlap > best { best = overlap; found = node }
                }
            }
        }
        guard let node = found else {
            whole()
            return false
        }
        pin(node, of: statement)
        return true
    }

    /// Back to the whole statement under the cursor.
    public func reset() {
        pinned = nil
    }

    /// The parts that hold the cursor, outermost first.
    public func path(at offset: Int) -> [PreviewNode] {
        nodes.filter { $0.range.lowerBound <= offset && offset <= $0.range.upperBound }
    }

    /// ⌃⌘↓: one step in, towards the cursor: from the whole statement to the outermost part
    /// that holds the cursor, from a part to its child that does. False when there is none.
    public func narrow(at offset: Int) -> Bool {
        let path = path(at: offset).filter { $0.unavailable == nil }
        if let current = targetedNode {
            guard let next = path.first(where: { $0.id > current.id && isInside($0, current) }) else { return false }
            return pin(next)
        }
        guard let first = path.first else { return false }
        return pin(first)
    }

    /// ⌃⌘↑: one step out: to the part this one is inside of, or to the whole statement.
    public func widen() -> Bool {
        guard let current = targetedNode else {
            // The whole of a statement that was chosen: back to following the cursor.
            guard pinned != nil else { return false }
            reset()
            return true
        }
        var parent = node(current.parent)
        while let outer = parent {
            if outer.unavailable == nil { return pin(outer) }
            parent = node(outer.parent)
        }
        reset()
        return true
    }

    private func isInside(_ node: PreviewNode, _ outer: PreviewNode) -> Bool {
        var parent = self.node(node.parent)
        while let up = parent {
            if up.id == outer.id { return true }
            parent = self.node(up.parent)
        }
        return false
    }

    /// The part to offer for the pointer at `offset`: the one whose handle is there; with ⌘
    /// held, the innermost part that holds the place.
    public func node(at offset: Int, anywhereInside: Bool) -> PreviewNode? {
        if let handle = nodes.last(where: { node in node.handles.contains { $0.lowerBound <= offset && offset < $0.upperBound } }) { return handle }
        guard anywhereInside else { return nil }
        return nodes.last { $0.range.lowerBound <= offset && offset < $0.range.upperBound }
    }

    /// The crumbs of the jump bar: the whole statement, then the parts that hold the cursor
    /// (and the targeted one, should the cursor be outside of it), outermost first.
    public func crumbs(at offset: Int) -> [PreviewTargetInfo] {
        guard let statement else { return [] }
        var chain = path(at: offset)
        if let target = targetedNode, !chain.contains(where: { $0.id == target.id }) {
            // The targeted part and what it is inside of.
            chain = []
            var next: PreviewNode? = target
            while let node = next {
                chain.insert(node, at: 0)
                next = self.node(node.parent)
            }
        }
        return [.whole(statement)] + chain.map { $0.info(statement: statement) }
    }
}
