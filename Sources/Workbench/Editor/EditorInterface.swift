// The interface between the SQL editor (Sources/DuckDB/Editor, Sources/Workbench/Editor,
// Sources/Workbench/LiveQuery) and the window around it (the query tab, the result grid).
//
// The editor owns the text, the colours, completion and the timing of live querying. It does
// not own results: it reports what the live preview shows (`PreviewState`) and what the person
// asked to run (`requestsRun`); the window runs statements, shows results and messages.
//
// RANGES: every range that crosses this interface is in UTF-16 code units of the WHOLE editor
// text (`QueryEditing.text`), never of one statement. `Session.run` and `Session.preview` are
// given one statement and report ranges inside it: `SQLError.shifted(by:)` moves such an error
// to where the statement is in the text (`statement.range.lowerBound`).
//
// RESULT HANDLES: the `ResultHandle` of `PreviewState.result` belongs to the delegate from the
// moment it is delivered; the editor never disposes of a handle it has delivered. The same
// handle (`===`) is delivered again when the text comes back to the statement it was made for
// before anything else was previewed (typing a character and deleting it again): it is then
// still the newest result the delegate was given, so a delegate that disposes of a handle only
// when a newer one arrives is right. Results that arrive too late to be shown are disposed of
// by the editor itself.
import Foundation
import DuckDBEngine

/// What the live preview currently shows for the statement under the cursor.
public enum PreviewState: Sendable {
    /// Nothing to preview: the text holds no statement, there is no session, live preview is
    /// off and the statement checks out, or an explicit run has just taken the place of a
    /// preview that was due. Keep whatever is on screen.
    case idle
    /// Debounce or run in flight; keep showing the last result. Always followed by another
    /// state: when the engine has not answered after `LiveQueryController.stallTimeout`
    /// seconds, `.paused` follows.
    case waiting
    /// The first rows of the statement. `elapsed` is the time from the call of the engine to
    /// its answer, in seconds.
    case result(ResultHandle, statement: StatementSpan, elapsed: TimeInterval)
    /// Over the time budget: "preview paused: ⌘↩ to run".
    case paused(statement: StatementSpan)
    /// The statement is not one that runs by itself (not a query, remote, inside a
    /// transaction, ...). Not an error.
    case notPreviewable(PreviewRefusal, statement: StatementSpan)
    /// The statement is wrong; keep the last good result, dimmed. `SQLError.range` is in the
    /// whole editor text. The editor underlines it itself.
    case error(SQLError, statement: StatementSpan)
}

public enum RunScope: Sendable { case statementOrSelection, all }

/// What the live preview is a preview OF: the whole statement under the cursor, or a part of
/// it that the person chose (clicking the hint beside a CTE or subquery, ⌘-click inside it,
/// ⌃⌘↓; ⌃⌘↑ and Esc go back). The states of `PreviewState` always name the whole statement;
/// this says which part of it the rows belong to, so that the window can label the grid.
public struct PreviewTargetInfo: Sendable, Equatable {
    public enum Kind: String, Sendable {
        case wholeStatement
        /// A common table expression (`WITH name AS (...)`): `name` is set.
        case cte
        case subquery
        /// One side of a UNION, INTERSECT or EXCEPT.
        case branch
        /// One item of a select list: its values alone, for the rows its query returns.
        /// `name` is its alias when it has one. Chosen by ⌘-click on it or by
        /// `previewSelection()`; it has no marker in the gutter.
        case expression
    }
    public var kind: Kind
    public var name: String?
    /// The part's own SQL in the editor text (UTF-16); for the whole statement its range.
    public var range: NSRange
    /// `StatementSpan.index` of the statement it is (part of).
    public var statementIndex: Int
    /// Why the part cannot be previewed alone ("depends on the outer query"); such a part is
    /// shown in the editor but never becomes the target.
    public var unavailable: String?

    public init(kind: Kind, name: String? = nil, range: NSRange, statementIndex: Int, unavailable: String? = nil) {
        self.kind = kind
        self.name = name
        self.range = range
        self.statementIndex = statementIndex
        self.unavailable = unavailable
    }

    public static func whole(_ statement: StatementSpan) -> PreviewTargetInfo {
        PreviewTargetInfo(kind: .wholeStatement, range: NSRange(statement.range), statementIndex: statement.index)
    }

    public var isWholeStatement: Bool { kind == .wholeStatement }

    /// A short name for a crumb or a label: "whole query", the CTE's name, "subquery", "branch".
    public var title: String {
        switch kind {
        case .wholeStatement: return "whole query"
        case .cte: return name ?? "CTE"
        case .subquery: return "subquery"
        case .branch: return "branch"
        case .expression: return name.map { "expr: " + $0 } ?? "expression"
        }
    }

    /// What the hint beside the part says.
    public var hint: String {
        switch kind {
        case .wholeStatement: return "Preview this query"
        case .cte: return "Preview this CTE"
        case .subquery: return "Preview subquery"
        case .branch: return "Preview this branch"
        case .expression: return "Preview this expression"
        }
    }
}

@MainActor public protocol QueryEditorDelegate: AnyObject {
    /// The live preview changed. Called on the main actor, never re-entrantly from a setter of
    /// `QueryEditing` except `text`, `selectedRange`, `isRunInFlight` and `attach`, which may
    /// report `.idle` or `.waiting` before they return.
    func queryEditor(_ editor: QueryEditing, previewDidChange state: PreviewState)
    /// ⌘↩ (statementOrSelection) or ⇧⌘↩ (all). `statements` are the statements to run, in
    /// order, each with its range in the editor text. Never empty.
    ///
    /// With a selection, ⌘↩ means every statement the selection touches, whole, however little
    /// of it is selected: a statement cut off in the middle is rarely one that runs, and what
    /// was run should be what the marker in the gutter showed. Without a selection it is the
    /// statement under the cursor.
    func queryEditor(_ editor: QueryEditing, requestsRun statements: [StatementSpan], scope: RunScope)
    /// The text changed: by typing, a command, undo, `QueryEditing.insert`, or by setting
    /// `QueryEditing.text` to another text. In the last case it is called before the setter
    /// returns (after `.idle` or `.waiting` of the preview for the new text); setting the
    /// text it already has changes nothing and reports nothing. A window that sets the text
    /// itself (restoring a tab) and must not take that for an edit has to know that it is
    /// setting it. (And the delegate has to be set before the text is, to hear of it at all.)
    func queryEditorTextDidChange(_ editor: QueryEditing)
    /// The live preview is now of another part of the text (or of nothing: `nil`). Called
    /// before the `previewDidChange` calls that belong to the new target. Optional: there is
    /// a default that does nothing.
    func queryEditor(_ editor: QueryEditing, previewTargetDidChange target: PreviewTargetInfo?)
    /// `QueryEditing.previewNote` changed. Optional: there is a default that does nothing.
    func queryEditor(_ editor: QueryEditing, previewNoteDidChange note: String?)
    /// "Run statements above" (or "Run through here") was chosen for a statement that depends
    /// on statements that were not run yet: run these, in order, stopping at the first that
    /// fails, and say what ran with `noteExecuted`. The statement under the cursor is not
    /// among them unless it is pending itself. Optional: the default asks for an ordinary run
    /// of them (`requestsRun` with `.statementOrSelection`).
    func queryEditor(_ editor: QueryEditing, requestsRunPending statements: [StatementSpan])
    /// "Go to definition" on a table or view of the catalog: show it in the sidebar.
    /// Optional: the default does nothing.
    func queryEditor(_ editor: QueryEditing, requestsRevealOfTable name: String, schema: String, database: String)
    // What happens after "Install extension X?" and the like is the window's business; the
    // editor only reports.
}

@MainActor public protocol QueryEditing: AnyObject {
    var delegate: QueryEditorDelegate? { get set }
    var text: String { get set }
    var selectedRange: NSRange { get set }
    /// On by default. Off: nothing runs by itself, but statements are still checked (parsed and,
    /// where safe, bound) on the same debounce, so that errors are underlined.
    var isLivePreviewEnabled: Bool { get set }
    /// The session whose state previews must see (the query tab's own session); nil = no
    /// previews (syntax errors are still found, they need no database). The catalog is read
    /// for completion (types of columns, the columns of the tables of a statement).
    func attach(session: Session?, catalog: Catalog?)
    /// Marks or clears an error from an explicit run (range relative to the whole text; see
    /// `SQLError.shifted(by:)`). The mark stays until the text of that place is edited or
    /// `showRunError(nil, in: nil)` is called.
    func showRunError(_ error: SQLError?, in statement: StatementSpan?)
    /// Called by the window while an explicit run is in flight on the same session: previews
    /// are suspended. Set it BEFORE calling `Session.run` and clear it after the outcome: the
    /// editor interrupts its own previews with `Session.interrupt()`, and must know that
    /// what runs is not its own. When it is cleared the editor forgets what it knew of the
    /// data (the run may have changed it) and does not preview the statement under the cursor
    /// again until the text changes or the cursor moves to another statement: the result of
    /// the run is on screen, and a preview of the same statement would only replace it with
    /// its first rows.
    var isRunInFlight: Bool { get set }
    func focus()

    // Added to the brief's shape:

    /// Where suggestions come from (`Instance.completion`); nil = keywords typed so far and
    /// the names of the catalog only. Not part of `attach` in the brief because `Catalog` has
    /// no suggestions; set it together with `attach`.
    var completion: Completion? { get set }
    /// Tell the editor that the catalog may have changed by other means than a run it was told
    /// of (attach, detach, another tab's CREATE): it reads a new snapshot for completion and
    /// previews the statement under the cursor again.
    func catalogDidChange()
    /// What the live preview is of right now: the whole statement under the cursor, or the
    /// part of it that was chosen. `nil` when the text holds no statement. An explicit run
    /// (⌘↩) is never of a part: it runs whole statements.
    var currentPreviewTarget: PreviewTargetInfo? { get }
    /// The rules previews are run by (`PreviewPolicy.standard` to begin with). Set it to
    /// change them: after the person agreed to previews of remote files
    /// (`.notPreviewable(.remoteNeedsConsent)`), a copy with `remotePreviews = .on`; the
    /// statement under the cursor is previewed again.
    var previewPolicy: PreviewPolicy { get set }
    /// One line for a status display about the preview, when there is something to say that
    /// the state alone does not: "Fetching preview from example.org…" while the first preview
    /// of a remote file is on its way (the state is `.waiting`), why a statement is not
    /// previewed (`PreviewState.note`), that a chosen part fell back to the whole query.
    /// The editor shows the same line beside its crumbs.
    var previewNote: String? { get }
    /// Whether what can be previewed alone (CTEs, subqueries, branches) is marked in the gutter
    /// with a small eye to click. On by default; a setting for the window to offer.
    var showsPreviewMarkers: Bool { get set }
    /// Tell the editor what was run: call it after every explicit run, for the statements
    /// that ran, with whether they succeeded (per statement, or once for a batch that all
    /// succeeded). The editor keeps, for the session that is attached, which statements were
    /// run. A statement that changes the session (ATTACH, USE, CREATE, SET, INSTALL, ...) and
    /// was not run is "pending": it gets a small mark in the gutter, and an error of a later
    /// statement that only misses what a pending one would make is not shown as an error but
    /// as a line offering to run them. Another session (`attach`) starts with nothing run.
    func noteExecuted(_ statements: [StatementSpan], succeeded: Bool)
    /// Puts `text` in place of `range` (the selection when `nil`), as one step that can be
    /// undone, with the cursor behind it. Unlike setting `text`, it keeps the undo history
    /// and everything else of the editor's state: for "Insert SQL into Editor" and the like.
    func insert(_ text: String, replacing range: NSRange?)
    /// Set while the window is still putting back what the session had before a relaunch
    /// (attached databases). Until it is cleared, an error that says something does not exist
    /// is shown as "Waiting for attached databases to be restored…" instead of an error;
    /// when it is cleared, the statement under the cursor is checked or previewed again.
    var isRestoringSession: Bool { get set }
    /// Whether the result pane under the editor is showing the live preview (the default).
    /// The window clears it while the pane shows something else: the result or the error of
    /// a run, a result that was kept. The line of crumbs then no longer says "Preview of"
    /// (which would read as a caption of that grid) but names, dimmed, what the preview
    /// target is. Choosing a crumb, a marker or a hint in that state is reported through
    /// `previewTargetDidChange` even when the target is the one it was: the window switches
    /// its pane back to the live preview and sets this again.
    var resultPaneShowsPreview: Bool { get set }
    /// Chooses again what `currentPreviewTarget` reported earlier (before a relaunch, say),
    /// in the text as it is now: the whole query of the statement with `statementIndex`, a
    /// CTE of that statement by `name`, a subquery or branch by `range` (the one in that
    /// place, else the one that shares most with it). If that statement has no such part any
    /// more, its whole query is chosen; if the text has no such statement, the preview goes
    /// on following the cursor. Whenever what is chosen is not exactly what was named, or the
    /// target changed, `previewTargetDidChange` says what it is now. Set `text` (and the
    /// selection) first.
    /// - Returns: whether exactly what was named is the target now.
    @discardableResult func selectPreviewTarget(_ target: PreviewTargetInfo) -> Bool
    /// Where the text is scrolled to. Set it to restore a tab; before the view is in a window
    /// it is kept and takes effect when the view is first laid out there.
    var scrollPosition: EditorScrollPosition { get set }
    /// Previews the smallest thing the selection lies in (the cursor, when nothing is
    /// selected): an item of a select list, a subquery, a CTE, a branch. As with any chosen
    /// part, the cursor is free afterwards, and Esc goes back to the whole query.
    /// - Returns: false when the selection is in nothing that can be previewed alone.
    @discardableResult func previewSelection() -> Bool
    /// Whether a function's signature and description appear under its name when the pointer
    /// rests on it (never while typing). On by default; ⌥-click on the name and ⌃⌘? with the
    /// cursor in it show them at once, whatever this says.
    var showsHoverDocumentation: Bool { get set }
    /// Whether, while the cursor is inside the parentheses of a function call, a small line
    /// above it shows the function's signature with the parameter the cursor is in set in
    /// bold. On by default.
    var showsSignatureHelp: Bool { get set }
    /// Whether `(`, `[`, `{`, `'` and `"` bring their partner (only before white space, a
    /// closing bracket, a comma or the end), wrap what is selected, and are stepped over
    /// when typed where the partner already is; Backspace between an empty pair deletes
    /// both. Never inside strings and comments. On by default.
    var autoClosesPairs: Bool { get set }
    /// The CTE or table alias under the cursor that `rename(to:)` would rename, or `nil`.
    var renamableName: String? { get }
    /// Renames the CTE or alias under the cursor in every place of its statement: one step
    /// of undo. False (and nothing changes) when there is none, when the statement defines
    /// the name twice, or when the new name is in use there already. Asking for the new
    /// name is the window's business.
    @discardableResult func rename(to newName: String) -> Bool
    /// ⌃⌘J: to where the CTE or alias under the cursor is defined; for a table or view of
    /// the catalog the delegate is asked to reveal it. False when the name is neither.
    @discardableResult func goToDefinition() -> Bool
    /// What ⌥↩ on the line of an error would do ("Change to notes"), when DuckDB's message
    /// proposes a name; `nil` otherwise. `applyErrorFix()` does it, as one step of undo.
    var errorFixTitle: String? { get }
    @discardableResult func applyErrorFix() -> Bool
    /// Selects the statement the cursor is in (a menu item; ⌥ double click does the same).
    @discardableResult func selectStatement() -> Bool
    /// Scrolls so that the cursor is in view (after the editor's height changed, when the
    /// results open under it). Nothing happens when it is in view already.
    func revealCaret()
    /// One quiet line shown while the editor is empty, gone with the first character. `nil`
    /// for none. By default "Type a query: results appear as you type. ⌘↩ runs it."
    var placeholder: String? { get set }
    /// How many line numbers the gutter has: the lines of the text (1 for an empty text).
    var gutterLineCount: Int { get }
    /// Format SQL: lays out the statements the selection touches (the statement under the
    /// cursor without one), or the whole text, one clause per line. One step of undo; the
    /// cursor stays in the word it was in. A statement that does not parse is left as it is
    /// (the line beside the crumbs says so). Nothing but white space and the case of
    /// keywords ever changes.
    /// - Returns: whether the text changed.
    @discardableResult func formatSQL(scope: FormatScope) -> Bool
    /// When the editor formats by itself. `.asYouType` to begin with.
    var autoFormat: AutoFormatMode { get set }
    /// Whether pasted text that is whole statements is formatted. On to begin with.
    var formatOnPaste: Bool { get set }
    /// The case of keywords (upper to begin with), the width at which lists are opened up
    /// (100), the indentation: for the command and for formatting while typing.
    var formatOptions: SQLFormatOptions { get set }
}

public enum FormatScope: Sendable {
    /// The statements the selection touches; without a selection the statement under the cursor.
    case selectionOrStatement
    case all
}

public enum AutoFormatMode: String, Sendable, CaseIterable {
    /// The statement that is being typed is kept formatted, keystroke by keystroke, and the
    /// cursor goes along: a clause word moves to its own line and takes the keywords' case
    /// when the space behind it says that it is finished.
    case asYouType
    /// A statement is formatted when its semicolon is typed.
    case onStatementEnd
    /// The statements that ⌘↩ or ⇧⌘↩ are about to run are formatted first.
    case onRun
    case never
}

/// How far a text is scrolled, in lines and characters rather than points: the same place
/// whatever the font size is.
public struct EditorScrollPosition: Sendable, Equatable, Codable {
    /// The line (from 0) that is at the top of the visible part.
    public var line: Int
    /// How far the text is scrolled sideways, in widths of a character of the (monospaced) font.
    public var column: Double

    public init(line: Int = 0, column: Double = 0) {
        self.line = max(0, line)
        self.column = max(0, column)
    }

    public static let top = EditorScrollPosition()
}

/// What the line of crumbs under the editor says before the crumbs.
public struct PreviewCrumbLabel: Sendable, Equatable {
    /// "Preview of", "Preview target:", "Live preview is off".
    public var leadIn: String
    /// Whether crumbs follow the lead-in.
    public var showsCrumbs: Bool
    /// The crumb of what is previewed stands out (it captions the rows below); otherwise all
    /// crumbs are quiet: they name a target, not what is on screen.
    public var emphasisesCurrent: Bool

    /// - Parameters:
    ///   - isLive: live preview is on.
    ///   - paneShowsPreview: `QueryEditing.resultPaneShowsPreview`.
    public init(isLive: Bool, paneShowsPreview: Bool) {
        if !isLive {
            self.init(leadIn: "Live preview is off", showsCrumbs: false, emphasisesCurrent: false)
        } else if paneShowsPreview {
            self.init(leadIn: "Preview of", showsCrumbs: true, emphasisesCurrent: true)
        } else {
            self.init(leadIn: "Preview target:", showsCrumbs: true, emphasisesCurrent: false)
        }
    }

    public init(leadIn: String, showsCrumbs: Bool, emphasisesCurrent: Bool) {
        self.leadIn = leadIn
        self.showsCrumbs = showsCrumbs
        self.emphasisesCurrent = emphasisesCurrent
    }

    /// What pointing at a crumb says.
    public func help(for crumb: PreviewTargetInfo, isCurrent: Bool) -> String {
        if let reason = crumb.unavailable { return "Cannot be previewed alone: \(reason)." }
        if !emphasisesCurrent { return isCurrent ? "The live preview is of this. Click to show it below." : "\(crumb.hint), and show it below." }
        return isCurrent ? "The rows below are a preview of this." : "\(crumb.hint) (⌃⌘↓ and ⌃⌘↑ step in and out; Esc goes back to the whole query)."
    }
}

extension QueryEditorDelegate {
    public func queryEditor(_ editor: QueryEditing, previewTargetDidChange target: PreviewTargetInfo?) {}
    public func queryEditor(_ editor: QueryEditing, previewNoteDidChange note: String?) {}
    public func queryEditor(_ editor: QueryEditing, requestsRevealOfTable name: String, schema: String, database: String) {}
    public func queryEditor(_ editor: QueryEditing, requestsRunPending statements: [StatementSpan]) {
        queryEditor(editor, requestsRun: statements, scope: .statementOrSelection)
    }
}

extension PreviewState {
    /// One calm line for the states in which nothing new is shown although there is a
    /// statement: why not, and what to do. `nil` for the others (a result speaks for itself,
    /// an error is shown where it is). The editor shows it beside its crumbs; the window may
    /// use it for its status line.
    public var note: String? {
        switch self {
        case .idle, .waiting, .result, .error: return nil
        case .paused: return "Preview paused: this takes longer than a preview may. ⌘↩ runs it"
        case .notPreviewable(let refusal, _): return PreviewState.note(for: refusal)
        }
    }

    /// The line for a reason the engine gave for not previewing. A reason this version does
    /// not know (the engine's list grows) is shown in the engine's own words.
    public static func note(for refusal: PreviewRefusal) -> String? {
        if case .empty = refusal { return nil }
        if case .openTransaction = refusal { return "Not previewed while a transaction is open. ⌘↩ to run" }
        if case .notAQuery = refusal { return "Not previewed: this statement changes the session. ⌘↩ to run" }
        if case .severalStatements = refusal { return "Not previewed: more than one statement" }
        if case .remoteSource(let scheme) = refusal { return "Not previewed: queries a server (\(scheme)…). ⌘↩ to run" }
        if case .foreignDatabase(let name) = refusal { return "Not previewed: queries the server \(name). ⌘↩ to run" }
        if case .remoteListing = refusal { return "Not previewed: lists remote files. ⌘↩ to run" }
        if case .remotePreviewsOff = refusal { return "Not previewed: previews of remote files are off. ⌘↩ to run" }
        if case .remoteNeedsConsent(let scheme) = refusal { return "Not previewed yet: reads from \(scheme)… Allow previews of remote files, or ⌘↩ to run" }
        if case .deniedFunction(let name) = refusal { return "Not previewed: \(name)() does more than read. ⌘↩ to run" }
        if case .restoringAttachments = refusal { return "Waiting for attached databases to be restored…" }
        if case .computedLocation = refusal { return "Not previewed: the file location is computed. ⌘↩ to run" }
        return "Not previewed (\(String(describing: refusal))). ⌘↩ to run"
    }
}

extension SQLError {
    /// The same error with its range moved by `offset` UTF-16 units: from a range inside one
    /// statement (what `Session.run`, `preview` and `check` report for the text they were
    /// given) to the range in the text the statement is part of.
    public func shifted(by offset: Int) -> SQLError {
        var copy = self
        copy.range = range.map { ($0.lowerBound + offset)..<($0.upperBound + offset) }
        return copy
    }
}
