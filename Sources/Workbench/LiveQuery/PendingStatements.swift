// A script is run from the top; live querying looks at one statement. So a statement can be
// right and still fail while it is typed, because what it needs is made by a statement above
// it that has not been run: `ATTACH 'x.duckdb'; USE x;`, `CREATE TABLE t ...; FROM t`.
//
// Nothing is run by itself to cure that, and nothing is simulated. The editor keeps track of
// which statements of the tab were run (the window says so: `QueryEditing.noteExecuted`), calls
// the others that are not plain queries "pending", and when the check or preview of a
// statement fails because a name does not exist while pending statements stand above it, it
// says that instead of calling the statement wrong, and offers to run them.
import Foundation
import DuckDBEngine

/// Which statements were run in a session, by their text.
public struct ExecutionLedger: Sendable {
    private var executed = Set<String>()
    /// How a statement's text is compared (see `normalised`; the editor passes `SQLCanon.key`,
    /// which also ignores the case of keywords and comments).
    private let canonical: @Sendable (String) -> String

    public init(canonical: @escaping @Sendable (String) -> String = ExecutionLedger.normalised) {
        self.canonical = canonical
    }

    /// A statement's text as it is compared: without the white space around it, and with
    /// every run of white space as one space. (`CREATE  TABLE t` that was run is not pending
    /// because a line break was added to it.)
    public static func normalised(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The window ran these statements. Those that failed are not counted as run.
    public mutating func record(_ statements: [StatementSpan], succeeded: Bool) {
        guard succeeded else { return }
        for statement in statements { executed.insert(canonical(statement.text)) }
    }

    /// Another session: nothing was run in it.
    public mutating func reset() {
        executed = []
    }

    public func wasExecuted(_ statement: StatementSpan) -> Bool {
        !executed.isEmpty && executed.contains(canonical(statement.text))
    }

    /// Whether running a statement of this kind can change what later statements see.
    /// Queries do not; text that does not parse cannot be run at all.
    public static func changesTheSession(_ kind: StatementKind) -> Bool {
        switch kind {
        case .select, .explain, .invalid: return false
        default: return true
        }
    }

    /// The statements of the text that change the session and whose text, as it is now, was
    /// not run in it: in the order they stand. With `before`, only those above that statement.
    public func pending(in snapshot: SyntaxSnapshot, before statement: StatementSpan? = nil, syntax: SQLSyntax) -> [StatementSpan] {
        pending(in: snapshot, before: statement) { syntax.kind(of: $0) }
    }

    /// The same with the kinds of statements from elsewhere (a cache: asking the parser for
    /// every statement of a long script on every look would add up).
    ///
    /// With `reach`, only that many statements directly above `statement` are looked at: in a
    /// script of thousands of statements, what a statement waits for is near it, and asking
    /// the parser about all of them is not something to do while somebody types.
    public func pending(in snapshot: SyntaxSnapshot, before statement: StatementSpan? = nil, reach: Int? = nil, kind: (String) -> StatementKind) -> [StatementSpan] {
        let end = statement.map { min($0.index, snapshot.statements.count) } ?? snapshot.statements.count
        let start = reach.map { max(0, end - $0) } ?? 0
        return snapshot.statements[start..<end].filter { candidate in
            // (The kind first: it is the cheaper question, and most statements are queries.)
            ExecutionLedger.changesTheSession(kind(candidate.text)) && !wasExecuted(candidate)
        }
    }
}

/// What the editor says instead of an error, when the error is explained by something that
/// is not the statement's fault.
public enum PreviewErrorExplanation {
    public static let restoring = "Waiting for attached databases to be restored…"

    /// - Parameters:
    ///   - isRestoring: the window is still attaching the databases the session had before
    ///     (after a relaunch): what is missing may simply not be there yet.
    ///   - pending: the statements above that were not run.
    /// - Returns: the line to show, and the pending statements it blames (for their marks);
    ///   `nil` for an error that is one.
    public static func explain(_ error: SQLError, in statement: StatementSpan, pending: [StatementSpan], isRestoring: Bool,
                               syntax: SQLSyntax) -> (note: String, dependence: PendingDependence)? {
        if isRestoring, PendingDependence.isMissingName(error) { return (restoring, .none) }
        let dependence = PendingDependence.of(error, in: statement, pending: pending, syntax: syntax)
        return dependence.note(syntax: syntax).map { ($0, dependence) }
    }
}

/// Whether an error of a statement is explained by statements above it that were not run.
public enum PendingDependence: Sendable, Equatable {
    /// It is an error like any other.
    case none
    /// What the error misses is named in one of the pending statements (those, in order).
    case likely([StatementSpan])
    /// Something is missing, and statements above were not run; whether one of them would
    /// make it cannot be told.
    case possible([StatementSpan])

    public var statements: [StatementSpan] {
        switch self {
        case .none: return []
        case .likely(let statements), .possible(let statements): return statements
        }
    }

    /// The errors that say "this does not exist (yet)": a table, schema, database, function,
    /// type, setting or extension that is missing. DuckDB's Catalog errors, by the engine's
    /// kind; not a column that does not resolve or a type that does not fit (Binder errors),
    /// which no statement above would cure.
    public static func isMissingName(_ error: SQLError) -> Bool {
        error.kind == .catalog || error.kind == .missingExtension
    }

    /// - Parameters:
    ///   - error: of `statement`, with its range inside the statement (as the engine reports it).
    ///   - pending: the statements above it that were not run (`ExecutionLedger.pending`).
    public static func of(_ error: SQLError, in statement: StatementSpan, pending: [StatementSpan], syntax: SQLSyntax) -> PendingDependence {
        guard !pending.isEmpty, isMissingName(error) else { return .none }
        if error.kind == .missingExtension {
            let loads = pending.filter { syntax.kind(of: $0.text) == .load }
            return loads.isEmpty ? .possible(pending) : .likely(loads)
        }
        // What is missing: the names in the piece of the statement the error points at.
        guard let range = error.range, range.lowerBound >= 0, range.upperBound <= statement.range.count, !range.isEmpty else { return .possible(pending) }
        let text = statement.text as NSString
        let missing = Set(names(in: text.substring(with: NSRange(range)), syntax: syntax))
        guard !missing.isEmpty else { return .possible(pending) }
        let makers = pending.filter { candidate in !missing.isDisjoint(with: names(in: candidate.text, syntax: syntax)) }
        return makers.isEmpty ? .possible(pending) : .likely(makers)
    }

    /// The names a piece of SQL mentions, lower case and without quotes: its identifiers,
    /// and for a string literal the file's name without its extension (`ATTACH 'a/b/x.duckdb'`
    /// makes a database called x).
    static func names(in sql: String, syntax: SQLSyntax) -> [String] {
        let text = sql as NSString
        var names: [String] = []
        for token in syntax.tokens(in: sql) {
            let lexeme = text.substring(with: NSRange(token.range))
            switch token.kind {
            case .identifier:
                names.append(lexeme.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).lowercased())
            case .string:
                let inner = lexeme.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
                let file = (inner.components(separatedBy: "/").last ?? inner)
                let stem = (file as NSString).deletingPathExtension.lowercased()
                if !stem.isEmpty { names.append(stem) }
            default: break
            }
        }
        return names
    }

    /// The calm line that takes the place of the error. `throughHere`: the statement itself
    /// is pending as well (running "the statements above" would not be enough).
    public func note(syntax: SQLSyntax) -> String? {
        let pending = statements
        guard let first = pending.first else { return nil }
        let word = first.text.split(whereSeparator: \.isWhitespace).prefix(2).joined(separator: " ")
        let named = word + " …" + (pending.count > 1 ? ", \(pending.count - 1) more" : "")
        switch self {
        case .none: return nil
        case .likely: return "Depends on statements above that have not been run yet (\(named)). ⇧⌘↩ runs all"
        case .possible: return "May depend on statements above that have not been run yet (\(named)). ⇧⌘↩ runs all"
        }
    }
}
