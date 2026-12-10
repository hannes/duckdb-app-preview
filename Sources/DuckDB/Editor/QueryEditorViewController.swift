// The SQL editor of a query tab: a text view with DuckDB's colours, line numbers, completion
// and live querying. The window around it talks to it through `QueryEditing` and hears from
// it through `QueryEditorDelegate` (Sources/Workbench/Editor/EditorInterface.swift).
//
// What happens on a keystroke, in order, all on the main thread and none of it waiting for
// the database:
//   1. the text is tokenized (DuckDB's tokenizer; in the background for very long texts);
//   2. the tokens that changed are coloured again (temporary attributes: no layout, no undo);
//   3. the statement under the cursor goes to LiveQueryController, which asks the engine
//      150 ms after the last change;
//   4. the list of suggestions is filtered, and the engine is asked for more.
import AppKit
import DuckDBEngine
import LauncherCore
import Workbench

/// Gutter and scroll view side by side, the crumbs of the preview target under them; says
/// when its appearance changes.
private final class EditorContainerView: NSView {
    let gutter: EditorGutterView
    let scroll: NSScrollView
    let crumbs: EditorCrumbBar
    var appearanceChanged: (() -> Void)?

    init(gutter: EditorGutterView, scroll: NSScrollView, crumbs: EditorCrumbBar) {
        self.gutter = gutter
        self.scroll = scroll
        self.crumbs = crumbs
        super.init(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        addSubview(scroll)
        addSubview(gutter)
        addSubview(crumbs)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        let bar = crumbs.isHidden ? 0 : min(EditorCrumbBar.height, bounds.height / 3)
        let width = min(gutter.preferredWidth, bounds.width / 2)
        crumbs.frame = NSRect(x: 0, y: 0, width: bounds.width, height: bar)
        gutter.frame = NSRect(x: 0, y: bar, width: width, height: bounds.height - bar)
        scroll.frame = NSRect(x: width, y: bar, width: bounds.width - width, height: bounds.height - bar)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        appearanceChanged?()
    }
}

/// Something the person can choose to preview: a query, or a part of it.
struct PreviewChoice: Equatable {
    var statement: StatementSpan
    /// `nil`: the whole query.
    var node: PreviewNode?
    var info: PreviewTargetInfo { node?.info(statement: statement) ?? .whole(statement) }
    var range: NSRange { info.range }
}

@MainActor
final class QueryEditorViewController: NSViewController, QueryEditing, NSTextViewDelegate, NSTextStorageDelegate, EditorTextViewCommands {
    // MARK: QueryEditing

    weak var delegate: QueryEditorDelegate?

    var text: String {
        get { textView.string }
        set { replaceText(newValue) }
    }

    var selectedRange: NSRange {
        get { textView.selectedRange() }
        set {
            let length = textView.textStorage?.length ?? 0
            let location = max(0, min(newValue.location, length))
            textView.setSelectedRange(NSRange(location: location, length: max(0, min(newValue.length, length - location))))
            textView.scrollRangeToVisible(textView.selectedRange())
        }
    }

    var isLivePreviewEnabled: Bool {
        get { liveQuery.isLivePreviewEnabled }
        set {
            liveQuery.isLivePreviewEnabled = newValue
            if isViewLoaded { showTarget() }
        }
    }

    var isRunInFlight: Bool {
        get { liveQuery.isRunInFlight }
        set {
            let ended = liveQuery.isRunInFlight && !newValue
            liveQuery.isRunInFlight = newValue
            // What ran may have made or dropped tables.
            if ended { readCatalog() }
            if ended, repreviewAfterRun {
                repreviewAfterRun = false
                liveQuery.catalogDidChange()
            }
        }
    }

    var completion: Completion? {
        get { completionController.provider }
        set { completionController.provider = newValue }
    }

    var currentPreviewTarget: PreviewTargetInfo? { liveQuery.target }

    var previewPolicy: PreviewPolicy {
        get { liveQuery.policy }
        set { liveQuery.policy = newValue }
    }

    var showsPreviewMarkers = true {
        didSet {
            guard showsPreviewMarkers != oldValue else { return }
            gutter.showsMarkers = showsPreviewMarkers
            refreshMarkers()
            if isViewLoaded { view.needsLayout = true }
        }
    }

    var previewNote: String? { liveQuery.activity ?? partNote ?? liveQuery.state.note ?? pasteNote }

    // MARK: formatting

    /// DuckDB's own formatter: the layout is DuckDB's, for the command and while typing.
    /// (With an engine that has none, the mock, nothing is ever formatted.)
    private lazy var formatter = EngineFormatter(syntax: syntax)
    private var commandFormatter: any SQLFormatting { formatter }
    /// Whether the engine has a formatter (the mock has none).
    var hasFormatter: Bool { formatter.isAvailable }
    private func liveFormat(_ text: String, caret: Int, options: SQLFormatOptions) -> EngineFormatter.Live? {
        formatter.formatLive(text, caret: caret, options: options)
    }
    /// A statement nobody is typing in, laid out though it may not parse.
    private func settledFormat(_ text: String, options: SQLFormatOptions) -> String? {
        guard formatter.guards(for: text).isEmpty, let formatted = formatter.format(text, options: options), formatted != text else { return nil }
        return formatted
    }
    var autoFormat = AutoFormatMode.asYouType
    var formatOnPaste = true
    var formatOptions = SQLFormatOptions.standard
    /// An edit that the formatter makes is being applied (it is not to be formatted again).
    private var isFormatting = false
    private var isSettingText = false
    private var typedWithSeveralCursors = false
    /// Where a word stood that the cursor was in when its statement was last formatted
    /// while typing: when the cursor leaves it, the word is finished and gets its turn.
    private var unfinishedWord: Int?
    /// Statements (as `SQLCanon` compares them) whose automatic formatting was undone: left
    /// alone until they are edited.
    private var leftAlone = Set<String>()
    /// The last formatting the editor did by itself as a step of undo of its own: the text
    /// generation it left, and the statement.
    private var lastAutomatic: (generation: Int, key: String)?
    /// The last change the formatter made while typing: the text generation it left, and
    /// where its statement starts. Undone at once, it means "not here": the formatter keeps
    /// out of that statement (`pausedStatement`) until the cursor is in another one.
    private var lastLive: (generation: Int, statement: Int)?
    private var pausedStatement: Int?
    /// A statement longer than this is not formatted while it is typed (the command does it).
    static let liveFormatLimit = 20_000
    /// While typing, the statement is laid out again at every word that is finished: only
    /// while that is quick (a statement of some 100 lines). A longer one keeps its shape
    /// until its semicolon, the command, or a run.
    static let typingFormatLimit = 4_000
    /// For the demo's measurements: seconds the last look at formatting after a keystroke took.
    private(set) var lastFormatTime: TimeInterval = 0

    @discardableResult func formatSQL(scope: FormatScope) -> Bool {
        let snap = currentSnapshot()
        let range: NSRange
        switch scope {
        case .all:
            range = NSRange(location: 0, length: source.length)
        case .selectionOrStatement:
            let statements = snap.statements(touching: textView.selectedRange())
            guard let first = statements.first, let last = statements.last else {
                NSSound.beep()
                return false
            }
            range = NSRange(first.range.lowerBound..<last.range.upperBound)
        }
        let original = source.substring(with: range)
        var options = formatOptions
        let result = commandFormatter.format(original, options: options)
        let note = result.untouched == 0 ? nil
            : (result.statements == 1 ? "Not formatted: the statement does not parse" : "\(result.untouched) of \(result.statements) statements were not formatted: they do not parse")
        guard result.text != original else {
            partNote = note
            if isViewLoaded { showTarget() }
            return false
        }
        completionController.dismiss()
        replace(range, original, with: result.text, quietly: false)
        textView.scrollRangeToVisible(textView.selectedRange())
        partNote = note
        if isViewLoaded { showTarget() }
        return true
    }

    func editorFormat(_ scope: FormatScope) {
        formatSQL(scope: scope)
    }

    /// Puts `new` in place of `old` (the text of `range`), changing only what differs, with
    /// the cursor where it was among the tokens (or at `caret`).
    private func replace(_ range: NSRange, _ old: String, with new: String, caret: Int? = nil, quietly: Bool) {
        let before = old as NSString, after = new as NSString
        var prefix = 0
        let shortest = min(before.length, after.length)
        while prefix < shortest, before.character(at: prefix) == after.character(at: prefix) { prefix += 1 }
        var suffix = 0
        while suffix < shortest - prefix, before.character(at: before.length - 1 - suffix) == after.character(at: after.length - 1 - suffix) { suffix += 1 }
        // Where the cursor goes: in the same token; behind the range it moves with the text.
        let selection = textView.selectedRange()
        var location = caret ?? selection.location
        if caret == nil {
            if selection.location >= range.location + range.length {
                location = selection.location + after.length - before.length
            } else if selection.location > range.location {
                location = range.location + formatter.position(of: selection.location - range.location, in: old, after: new)
            }
        }
        let edit = TextEdit(range: NSRange(location: range.location + prefix, length: before.length - prefix - suffix),
                            replacement: after.substring(with: NSRange(location: prefix, length: after.length - prefix - suffix)),
                            selection: NSRange(location: max(0, min(location, source.length + after.length - before.length)), length: 0))
        isFormatting = true
        if quietly { textView.applyQuietly(edit) } else { textView.apply(edit) }
        isFormatting = false
    }

    /// Whether a `-- fmt: off` comment above `statement` (and no `-- fmt: on` behind it) asks
    /// for it to be left as it is.
    private func isFormattingOff(for statement: StatementSpan) -> Bool {
        var index = snapshot.tokenIndexes(in: 0..<statement.range.lowerBound).upperBound - 1
        var looked = 0
        while index >= 0, looked < 2_000 {
            let token = snapshot.tokens[index]
            if token.kind == .comment {
                let text = snapshot.lexeme(token).lowercased()
                if text.range(of: "fmt:\\s*off", options: .regularExpression) != nil { return true }
                if text.range(of: "fmt:\\s*on", options: .regularExpression) != nil { return false }
            }
            index -= 1
            looked += 1
        }
        return false
    }

    /// The editor's own formatting after an edit (the new characters are in `edited`):
    /// while typing, at the end of a statement, of pasted statements. True when it changed
    /// the text (that change has then gone through `textChanged` itself).
    private func formatAutomatically(after edited: NSRange) -> Bool {
        let undo = textView.undoManager
        if undo?.isUndoing == true || undo?.isRedoing == true {
            // Undone: the formatter keeps out until the next edit; and when what was undone
            // was a formatting of its own, that statement is left alone until it is edited.
            if undo?.isUndoing == true, let last = lastAutomatic, last.generation + 1 == textGeneration { leftAlone.insert(last.key) }
            if undo?.isUndoing == true, let last = lastLive, last.generation + 1 == textGeneration { pausedStatement = snapshot.statement(at: last.statement)?.index }
            lastLive = nil
            lastAutomatic = nil
            unfinishedWord = nil
            return false
        }
        guard !isSettingText, !typedWithSeveralCursors, !textView.hasMarkedText(), textView.selectedRanges.count == 1, textView.selectedRange().length == 0 else { return false }
        let caret = textView.selectedRange().location
        guard let trigger = typingTrigger else {
            // Text that arrived in one piece: a paste, an accepted suggestion, an insert.
            guard edited.length > 1 else { return false }
            if formatOnPaste, formatPasted(edited) { return true }
            return autoFormat == .asYouType ? formatWhileTyping(caret) : false
        }
        switch autoFormat {
        case .asYouType:
            if case .typed(let typed) = trigger {
                // Inside a word nothing is moved: the word under the cursor is never touched,
                // and what is before it was laid out when the word before was finished. (A
                // list that has grown too long for its line breaks when the word is done,
                // not under the fingers.)
                if typed.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "_" }) {
                    noteUnfinishedWord(at: caret)
                    return false
                }
                if typed == ";" { return formatFinished(endingAt: caret, quietly: true) }
            }
            return formatWhileTyping(caret)
        case .onStatementEnd:
            if case .typed(";") = trigger {
                // A step of undo of its own: after the keystroke's.
                let generation = textGeneration
                DispatchQueue.main.async { [weak self] in
                    guard let self, generation == self.textGeneration, self.snapshotIsCurrent else { return }
                    self.formatFinished(endingAt: self.textView.selectedRange().location, quietly: false)
                }
            }
            return false
        case .onRun, .never:
            return false
        }
    }

    /// The word under the cursor is not finished: remembered, for when the cursor leaves it.
    private func noteUnfinishedWord(at caret: Int) {
        if let index = snapshot.tokenIndex(at: caret, touchingEnd: true), [.keyword, .identifier].contains(snapshot.tokens[index].kind), snapshot.tokens[index].range.upperBound == caret {
            unfinishedWord = snapshot.tokens[index].range.lowerBound
        } else {
            unfinishedWord = nil
        }
    }

    /// The statement the cursor is in, kept in shape while it is typed.
    private func formatWhileTyping(_ caret: Int) -> Bool {
        guard let statement = snapshot.statement(at: caret), caret >= statement.range.lowerBound else { return false }
        // Overruled here (the formatter's last step was undone): not again in this statement.
        if let paused = pausedStatement {
            if paused == statement.index { return false }
            pausedStatement = nil
        }
        let lower = statement.range.lowerBound
        var upper = statement.range.upperBound
        if caret > upper {
            // Behind the statement, with nothing but white space typed since: still in it.
            let between = source.substring(with: NSRange(location: upper, length: caret - upper))
            guard between.unicodeScalars.allSatisfy({ CharacterSet.whitespacesAndNewlines.contains($0) }) else { return false }
            upper = caret
        }
        guard upper - lower <= QueryEditorViewController.typingFormatLimit, !isFormattingOff(for: statement) else { return false }
        let text = source.substring(with: NSRange(location: lower, length: upper - lower))
        var options = formatOptions
        noteUnfinishedWord(at: caret)
        guard let live = liveFormat(text, caret: caret - lower, options: options) else { return false }
        if let word = unfinishedWord { unfinishedWord = lower + formatter.position(of: word - lower, in: text, after: live.text) }
        replace(NSRange(location: lower, length: upper - lower), text, with: live.text, caret: lower + live.caret, quietly: true)
        lastLive = (textGeneration, lower)
        return true
    }

    /// The statement that ends before `caret` (its semicolon was just typed, or the cursor
    /// left it), with every word finished.
    @discardableResult private func formatFinished(endingAt caret: Int, quietly: Bool) -> Bool {
        guard let statement = snapshot.statement(at: caret), statement.range.count <= QueryEditorViewController.liveFormatLimit,
              !isFormattingOff(for: statement), !leftAlone.contains(canon.key(statement.text)), !(quietly && pausedStatement == statement.index) else { return false }
        var options = formatOptions
        var formatted: String?
        if quietly {
            formatted = settledFormat(statement.text, options: options)
        } else {
            // At the end of a statement, as the command does it: only what parses.
            let result = commandFormatter.format(statement.text, options: options)
            formatted = result.untouched == 0 && result.text != statement.text ? result.text : nil
        }
        guard let formatted else { return false }
        replace(NSRange(statement.range), statement.text, with: formatted, quietly: quietly)
        if !quietly { lastAutomatic = (textGeneration, canon.key(formatted)) }
        return true
    }

    /// Pasted text that is whole statements (none of them reaches beyond what was pasted, and
    /// the paste did not land inside one) is formatted as the command would.
    private func formatPasted(_ pasted: NSRange) -> Bool {
        let start = pasted.location, end = pasted.location + pasted.length
        var first: StatementSpan?, last: StatementSpan?
        for statement in snapshot.statements where statement.range.upperBound > start && statement.range.lowerBound < end {
            guard statement.range.lowerBound >= start, statement.range.upperBound <= end else { return false }     // a fragment of a statement
            if first == nil { first = statement }
            last = statement
        }
        guard let first, let last, last.range.upperBound - first.range.lowerBound <= 10 * QueryEditorViewController.liveFormatLimit else { return false }
        let range = NSRange(first.range.lowerBound..<last.range.upperBound)
        let text = source.substring(with: range)
        var options = formatOptions
        let result = commandFormatter.format(text, options: options)
        guard result.text != text else { return false }
        replace(range, text, with: result.text, quietly: true)
        return true
    }

    /// The cursor moved without an edit: a word it was in while typing is finished now.
    private func cursorLeftWord() {
        guard autoFormat == .asYouType, let word = unfinishedWord, snapshotIsCurrent, !isFormatting else { return }
        let selection = textView.selectedRange()
        if let index = snapshot.tokenIndex(at: word), selection.length == 0, selection.location >= snapshot.tokens[index].range.lowerBound,
           selection.location <= snapshot.tokens[index].range.upperBound { return }       // still in it
        unfinishedWord = nil
        guard !textView.hasMarkedText(), textView.selectedRanges.count == 1, textView.undoManager?.isUndoing != true, textView.undoManager?.isRedoing != true,
              let statement = snapshot.statement(at: word), statement.range.contains(word), pausedStatement != statement.index, statement.range.count <= QueryEditorViewController.liveFormatLimit,
              !isFormattingOff(for: statement), !leftAlone.contains(canon.key(statement.text)) else { return }
        var options = formatOptions
        guard let formatted = settledFormat(statement.text, options: options) else { return }
        replace(NSRange(statement.range), statement.text, with: formatted, quietly: true)
        lastAutomatic = (textGeneration, canon.key(formatted))
    }

    func editorBackspaceMove(from location: Int) -> Int? {
        guard autoFormat == .asYouType, snapshotIsCurrent else { return nil }
        // Only where the statement stands as the formatter writes it is the line break the
        // formatter's. One it has not laid out (it does not parse, it is left alone, it has
        // lines of the person's own) loses the break like any other character.
        return EditorCommands.backspaceMove(from: location, in: snapshot) { statement in
            guard !isFormattingOff(for: statement), statement.range.count <= QueryEditorViewController.liveFormatLimit else { return false }
            // (White space at the end of what is being typed is not the formatter's business.)
            var text = statement.text
            while let last = text.unicodeScalars.last, CharacterSet.whitespacesAndNewlines.contains(last) { text.unicodeScalars.removeLast() }
            return formatter.guards(for: text).isEmpty && formatter.format(text, options: formatOptions) == text
        }
    }

    // MARK: what was run, and what waits for it

    private lazy var canon = SQLCanon(syntax: syntax)
    private lazy var ledger: ExecutionLedger = { [canon] in ExecutionLedger(canonical: { canon.key($0) }) }()
    private weak var attachedSession: AnyObject?
    /// Why the statement that is previewed is not called wrong although the engine says so:
    /// the statements above it that were not run (PendingStatements.swift).
    private var dependence = PendingDependence.none
    private var dependenceNote: String?
    private var repreviewAfterRun = false
    /// Said once after a paste brought statements that have to be run first.
    private var pasteNote: String?
    private var pendingCount = 0
    /// How many statements above one are looked at for what it may be waiting for.
    private static let pendingReach = 500
    private var kinds: [String: StatementKind] = [:]

    private func kind(of statement: String) -> StatementKind {
        if let known = kinds[statement] { return known }
        if kinds.count > 4_000 { kinds = [:] }
        let kind = syntax.kind(of: statement)
        kinds[statement] = kind
        return kind
    }

    func noteExecuted(_ statements: [StatementSpan], succeeded: Bool) {
        ledger.record(statements, succeeded: succeeded)
        guard succeeded else { return }
        if snapshotIsCurrent, snapshot.statements.count <= 200 { pendingCount = ledger.pending(in: snapshot, kind: kind(of:)).count }
        refreshMarkers()
        // What ran may be what the statement under the cursor was waiting for: look again,
        // unless that statement is itself what ran (its result is on screen).
        let own = snapshotIsCurrent ? snapshot.statement(at: textView.selectedRange().location) : nil
        let ranOwn = own.map { own in statements.contains { canon.key($0.text) == canon.key(own.text) } } ?? false
        guard !ranOwn else { return }
        if liveQuery.isRunInFlight { repreviewAfterRun = true } else { liveQuery.catalogDidChange() }
    }

    /// The statements "Run statements above" asks for, and what the button says: the pending
    /// ones above the statement that waits, and that statement too when it is pending itself.
    private var pendingRun: (title: String, statements: [StatementSpan])? {
        guard dependenceNote != nil, liveQuery.activity == dependenceNote, snapshotIsCurrent, let statement = targeting.statement else { return nil }
        var statements = ledger.pending(in: snapshot, before: statement, reach: QueryEditorViewController.pendingReach, kind: kind(of:))
        guard !statements.isEmpty else { return nil }
        if ExecutionLedger.changesTheSession(kind(of: statement.text)), !ledger.wasExecuted(statement) {
            statements.append(statement)
            return ("Run through here", statements)
        }
        return ("Run statements above", statements)
    }

    private var lastPreviewNote: String?

    func attach(session: Session?, catalog: Catalog?) {
        self.catalog = catalog
        completionController.catalog = .empty
        completionController.forgetPreviews()
        // Another session: nothing was run in it.
        if attachedSession !== session {
            attachedSession = session
            ledger.reset()
            if isViewLoaded { refreshMarkers() }
        }
        readCatalog()
        liveQuery.attach(session: session)
    }

    func catalogDidChange() {
        readCatalog()
        liveQuery.catalogDidChange()
    }

    func showRunError(_ error: SQLError?, in statement: StatementSpan?) {
        guard let error else {
            runError = nil
            return refreshErrorMarks()
        }
        runError = mark(for: error, fallback: statement.map { NSRange($0.range) })
        refreshErrorMarks()
    }

    func focus() {
        view.window?.makeFirstResponder(textView)
    }

    // MARK: parts

    let textView = EditorTextView.make()
    private let gutter = EditorGutterView()
    private let scroll = NSScrollView()
    private let popup = CompletionPopup()
    private let crumbBar = EditorCrumbBar()
    private let hintPill = PreviewHintPill()
    /// Which part of the statement under the cursor is previewed (the whole, by default).
    let targeting: PreviewTargeting
    /// The part the pointer rests on, of whichever statement, and the wait before it is offered.
    private var offered: PreviewChoice?
    private var offerTimer: DispatchWorkItem?
    /// Said beside the crumbs after a part turned out not to run alone, until the next change.
    private var partNote: String?
    let completionController = CompletionController()
    let liveQuery: LiveQueryController
    private let syntax: SQLSyntax
    private let settings: AppSettings
    private var catalog: Catalog?
    private var catalogRequest = 0

    private(set) var theme = EditorTheme(dark: false)
    /// The tokens of the text. Behind the text only while a very long text is being
    /// tokenized in the background (`snapshotIsCurrent`).
    private(set) var snapshot = SyntaxSnapshot.empty
    private var snapshotIsCurrent = true
    /// Texts up to this many UTF-16 units are tokenized on the main thread, in the keystroke
    /// (measured: under 4 ms for 4,000 lines); longer ones in the background, the newest
    /// text only.
    var synchronousLimit = 250_000
    private let tokenizeQueue = DispatchQueue(label: "org.duckdb.DuckDB.editor.tokenize", qos: .userInitiated)
    private var textGeneration = 0
    private var isTokenizing = false
    /// The edits since the tokens that are coloured were made: their extent in the text as it
    /// is now, and how much the length changed.
    private var pendingEdit: (range: NSRange, delta: Int)?
    /// The stretch of the text that still has to be coloured (see `recolour`), in the text as
    /// it is now.
    private var colourBacklog: UTF16Range?
    private var backlogScheduled = false
    private var editInProgress = false
    private var typingTrigger: CompletionController.Trigger?
    private var bracketRanges: [NSRange] = []
    private var liveError: EditorErrorMark?
    private var runError: EditorErrorMark?
    private var isReplacingText = false
    private var completionWasVisible = false
    private var hasErrorToolTips = false
    /// Where the tool tips of the error marks were put, and how much text has been edited
    /// since: they are taken away from there (and that much around it), not from the whole
    /// text (in a script of 5 MB that walk took 30 ms, at every keystroke while a mistake
    /// was marked).
    private var toolTipRanges: [NSRange] = []
    private var toolTipSlack = 0
    private var lastEditTime: TimeInterval = 0
    /// Measurements of the last keystroke, in seconds (for `--editor-demo --measure`).
    private(set) var lastTokenizeTime: TimeInterval = 0
    private(set) var lastRecolourTime: TimeInterval = 0
    private(set) var lastDirtyLength = 0

    /// - Parameter scheduler: the clock of live querying; the tests of the views pass their own.
    init(syntax: SQLSyntax, settings: AppSettings, scheduler: LiveQueryScheduler? = nil) {
        self.syntax = syntax
        self.settings = settings
        liveQuery = LiveQueryController(syntax: syntax, scheduler: scheduler ?? MainQueueScheduler())
        targeting = PreviewTargeting(syntax: syntax)
        super.init(nibName: nil, bundle: nil)
        // Before the view exists: a session may be attached, and text set, before it is shown
        // (and every edit of the text has to be seen: the line starts and the tokens follow them).
        textView.delegate = self
        textView.textStorage?.delegate = self
        textView.commands = self
        liveQuery.targetStrategy = targeting
        liveQuery.onStateChange = { [weak self] state in self?.previewChanged(state) }
        liveQuery.onPartUnavailable = { [weak self] target, reason in
            guard let self else { return }
            // The engine tried the part and it cannot run alone (or is gone): back to the
            // whole statement; the part is shown as unavailable from now on.
            if let reason { self.targeting.markUnavailable(target, reason: reason) }
            self.targeting.reset()
            self.partNote = reason.map { "That part \($0): previewing the whole query" }
            self.targetChosen()
        }
        liveQuery.explainError = { [weak self] error, request in
            guard let self, self.snapshotIsCurrent else { return nil }
            let pending = self.ledger.pending(in: self.snapshot, before: request.statement, reach: QueryEditorViewController.pendingReach, kind: self.kind(of:))
            let explanation = PreviewErrorExplanation.explain(error, in: request.statement, pending: pending, isRestoring: self.isRestoringSession, syntax: self.syntax)
            self.dependence = explanation?.dependence ?? .none
            self.dependenceNote = explanation?.dependence == PendingDependence.none ? nil : explanation?.note
            return explanation?.note
        }
        liveQuery.onActivityChange = { [weak self] _ in
            guard let self, self.isViewLoaded else { return }
            self.showTarget()
        }
        liveQuery.onTargetChange = { [weak self] target in
            guard let self else { return }
            self.targetWasReported = true
            self.delegate?.queryEditor(self, previewTargetDidChange: target)
        }
        completionController.onChange = { [weak self] in self?.showCompletion() }
        popup.onSelect = { [weak self] row in self?.completionController.select(row) }
        popup.onAccept = { [weak self] in self?.acceptCompletion() }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        completionController.dismiss()
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    var placeholder: String? = "Type a query: results appear as you type. ⌘↩ runs it." {
        didSet { if isViewLoaded { textView.placeholder = placeholder } }
    }
    private var showedPlaceholder = true
    var gutterLineCount: Int { gutter.lineIndex.count }
    func revealCaret() {
        guard isViewLoaded else { return }
        view.layoutSubtreeIfNeeded()
        textView.scrollRangeToVisible(textView.selectedRange())
    }

    override func loadView() {
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        gutter.textView = textView
        crumbBar.isHidden = true
        crumbBar.onChoose = { [weak self] index in self?.crumbChosen(index) }
        crumbBar.onAction = { [weak self] in
            guard let self, let run = self.pendingRun else { return }
            self.delegate?.queryEditor(self, requestsRunPending: run.statements)
            self.focus()
        }
        hintPill.target = self
        hintPill.action = #selector(hintClicked(_:))
        textView.addSubview(hintPill)
        textView.hintView = hintPill
        gutter.onChooseMarker = { [weak self] token in self?.markerChosen(token) }
        gutter.onHoverMarker = { [weak self] token in
            guard let self else { return }
            // What the marker under the pointer would preview is tinted and named, as when
            // the pointer rests on it in the text.
            self.withdrawOffer()
            guard let token, self.markerChoices.indices.contains(token) else { return }
            let choice = self.markerChoices[token]
            self.offer(choice, beside: choice.range.location)
        }
        let container = EditorContainerView(gutter: gutter, scroll: scroll, crumbs: crumbBar)
        container.appearanceChanged = { [weak self] in self?.applyTheme() }
        view = container


        // (Observers by selector: AppKit posts these on the main thread, in the middle of
        // layout, and nothing has to be assumed about actors to receive them.)
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(settingsChanged(_:)), name: AppSettings.didChange, object: settings)
        scroll.contentView.postsBoundsChangedNotifications = true
        center.addObserver(self, selector: #selector(clipBoundsChanged(_:)), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        textView.postsFrameChangedNotifications = true
        center.addObserver(self, selector: #selector(textFrameChanged(_:)), name: NSView.frameDidChangeNotification, object: textView)
        textView.placeholder = placeholder
        applyFont()
        applyTheme()
    }

    @objc private func settingsChanged(_ notification: Notification) {
        // (The settings may be changed from anywhere.)
        if Thread.isMainThread { applyFont() } else { DispatchQueue.main.async { [weak self] in self?.applyFont() } }
    }
    @objc private func textFrameChanged(_ notification: Notification) { gutter.needsDisplay = true }
    @objc private func clipBoundsChanged(_ notification: Notification) {
        gutter.scrolled()
        documentationTimer?.cancel()
        // (Typing at the bottom scrolls with every line: the markers wait for the pause
        // then as they do for the typing itself, instead of parsing at every key.)
        refreshMarkers(afterTyping: ProcessInfo.processInfo.systemUptime - lastEditTime < 0.15)
        // The message beside an error is cut where the visible part ends.
        if textView.errorMarks.isEmpty == false { textView.needsDisplay = true }
        completionScrolled()
    }

    // MARK: look

    private func applyTheme() {
        theme = EditorTheme(appearance: view.effectiveAppearance)
        textView.theme = theme
        textView.backgroundColor = theme.background
        textView.textColor = theme.foreground
        textView.insertionPointColor = theme.foreground
        textView.typingAttributes = [.font: textView.font ?? EditorTheme.font(settings), .foregroundColor: theme.foreground]
        scroll.backgroundColor = theme.background
        gutter.theme = theme
        crumbBar.theme = theme
        withdrawOffer()
        popup.apply(theme: theme, font: textView.font ?? EditorTheme.font(settings))
        // (While a long text's tokens are on their way the old ones do not fit the text;
        // the colours come with the new ones.)
        if snapshotIsCurrent { recolour(0..<snapshot.length) }
        refreshBracketMatch(afterEdit: true)
    }

    private func applyFont() {
        let font = EditorTheme.font(settings)
        guard textView.font != font else { return }
        textView.font = font
        textView.typingAttributes = [.font: font, .foregroundColor: theme.foreground]
        gutter.font = font
        popup.apply(theme: theme, font: font)
        view.needsLayout = true
    }

    // MARK: text changes

    func insert(_ text: String, replacing range: NSRange?) {
        let length = source.length
        var range = range ?? textView.selectedRange()
        range.location = max(0, min(range.location, length))
        range.length = max(0, min(range.length, length - range.location))
        completionController.dismiss()
        textView.apply(TextEdit(range: range, replacement: text, selection: NSRange(location: range.location + (text as NSString).length, length: 0)))
    }

    @discardableResult func selectPreviewTarget(_ target: PreviewTargetInfo) -> Bool {
        guard snapshotIsCurrent else {
            // A long text whose tokens are still on their way: when they are here.
            targetToSelect = target
            return false
        }
        targetToSelect = nil
        let exact = targeting.select(target, in: snapshot, cursor: textView.selectedRange().location)
        withdrawOffer()
        targetWasReported = false
        liveQuery.update(snapshot: snapshot, selection: textView.selectedRange())
        // Not what was asked for: whoever asked has to hear what it is instead.
        if !exact, !targetWasReported { delegate?.queryEditor(self, previewTargetDidChange: liveQuery.target) }
        if isViewLoaded { showTarget() }
        return exact
    }
    private var targetToSelect: PreviewTargetInfo?

    var scrollPosition: EditorScrollPosition {
        get {
            if let positionToRestore { return positionToRestore }
            guard isViewLoaded, let layout = textView.layoutManager, let container = textView.textContainer, source.length > 0 else { return .top }
            let visible = textView.visibleRect
            let origin = textView.textContainerOrigin
            // The line whose top is at (or just above) the top of what is visible.
            let glyph = layout.glyphIndex(for: NSPoint(x: 0, y: max(0, visible.minY - origin.y) + 1), in: container)
            let line = gutter.lineIndex.line(at: layout.characterIndexForGlyph(at: glyph))
            return EditorScrollPosition(line: visible.minY <= origin.y ? 0 : line, column: Double(visible.minX / characterWidth))
        }
        set {
            positionToRestore = newValue
            restoreScrollPosition()
        }
    }
    private var positionToRestore: EditorScrollPosition?

    private var characterWidth: CGFloat {
        let font = textView.font ?? EditorTheme.font(settings)
        return max(1, ("0" as NSString).size(withAttributes: [.font: font]).width)
    }

    /// Scrolls to the position that was set, once the view is where that can be done: in a
    /// window, laid out.
    private func restoreScrollPosition() {
        guard let position = positionToRestore, isViewLoaded, isLaidOutInWindow, view.window != nil, scroll.contentView.bounds.height > 1,
              let layout = textView.layoutManager else { return }
        positionToRestore = nil
        let lines = gutter.lineIndex
        let length = source.length
        // Lines are laid out as they are needed, and the text view is as high as what was
        // laid out so far: lay out as far as the place and a screenful more, and let the view
        // take its size from that, before asking where the line is and how far one can scroll.
        if length > 0 {
            let last = min(lines.count - 1, position.line + 200)
            let reach = last + 1 < lines.count ? lines.starts[last + 1] : length
            layout.ensureLayout(forCharacterRange: NSRange(location: 0, length: reach))
            textView.sizeToFit()
        }
        var y: CGFloat = 0
        if position.line > 0, length > 0 {
            let line = min(position.line, lines.count - 1)
            let start = min(lines.starts[line], length - 1)
            y = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: start), effectiveRange: nil).minY + textView.textContainerOrigin.y
        }
        // Not beyond the end of what there is to scroll.
        let maxY = max(0, textView.frame.height - scroll.contentView.bounds.height)
        let maxX = max(0, textView.frame.width - scroll.contentView.bounds.width)
        let point = NSPoint(x: min(CGFloat(position.column) * characterWidth, maxX), y: min(y, maxY))
        scroll.contentView.scroll(to: point)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    /// True once the view has been through a whole pass of layout inside a window: the
    /// scroll view lays itself out after this view does, and puts its content back to the
    /// top when it does so for the first time, so a position set earlier has to wait for
    /// the pass to be over.
    private var isLaidOutInWindow = false

    override func viewDidLayout() {
        super.viewDidLayout()
        guard !isLaidOutInWindow || positionToRestore != nil, view.window != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.view.window != nil else { return }
            self.isLaidOutInWindow = true
            self.restoreScrollPosition()
        }
    }

    var resultPaneShowsPreview = true {
        didSet {
            guard resultPaneShowsPreview != oldValue, isViewLoaded else { return }
            showTarget()
        }
    }
    /// Set when `previewTargetDidChange` went to the delegate (to tell a choice that changed
    /// the target from one that confirmed it).
    private var targetWasReported = false

    var isRestoringSession = false {
        didSet {
            guard isRestoringSession != oldValue, !isRestoringSession else { return }
            // What was missing may be there now: the names for completion, and the statement
            // under the cursor.
            readCatalog()
            liveQuery.catalogDidChange()
        }
    }

    /// The whole text is replaced from outside: no undo across it, colours at once.
    private func replaceText(_ new: String) {
        guard new != textView.string else { return }
        isSettingText = true
        defer { isSettingText = false }
        unfinishedWord = nil
        isReplacingText = true
        completionController.dismiss()
        textView.string = new
        textView.undoManager?.removeAllActions()
        isReplacingText = false
        liveError = nil
        runError = nil
        pendingEdit = (NSRange(location: 0, length: (new as NSString).length), (new as NSString).length - snapshot.length)
        editInProgress = false
        textChanged()
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        delegate?.queryEditorTextDidChange(self)
    }

    /// A text storage may be edited from any thread as far as its protocol knows; this one
    /// belongs to a text view and is only ever edited on the main thread (checked here).
    nonisolated func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions, range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        MainActor.assumeIsolated { storageEdited(range: editedRange, delta: delta) }
    }

    private func storageEdited(range editedRange: NSRange, delta: Int) {
        editInProgress = true
        // The line starts follow every edit at once, whatever becomes of the tokens.
        gutter.lineIndex.apply(edited: editedRange, delta: delta, in: source)
        targeting.textEdited(range: editedRange, delta: delta)
        // The markers move with their lines until they are found again.
        let replacedEnd = editedRange.location + editedRange.length - delta
        gutter.markers = gutter.markers.compactMap { marker in
            if marker.lineStart < editedRange.location || (marker.lineStart == editedRange.location && replacedEnd > marker.lineStart) { return marker }
            guard marker.lineStart >= replacedEnd else { return nil }           // its line start was replaced
            var moved = marker
            moved.lineStart += delta
            return moved
        }
        gutter.runMarks = gutter.runMarks.compactMap { mark in
            if mark.lineStart < editedRange.location || (mark.lineStart == editedRange.location && replacedEnd > mark.lineStart) { return mark }
            guard mark.lineStart >= replacedEnd else { return nil }
            var moved = mark
            moved.lineStart += delta
            return moved
        }
        if let backlog = colourBacklog {
            // What is still to be coloured moves with the text.
            let lower = backlog.lowerBound > editedRange.location ? max(editedRange.location, backlog.lowerBound + delta) : backlog.lowerBound
            let upper = backlog.upperBound >= editedRange.location ? max(editedRange.location + editedRange.length, backlog.upperBound + delta) : backlog.upperBound
            colourBacklog = lower < upper ? lower..<upper : nil
        }
        moveErrorMarks(edited: editedRange, delta: delta)
        toolTipSlack += editedRange.length + abs(delta)
        lastEditTime = ProcessInfo.processInfo.systemUptime
        if let pending = pendingEdit {
            // Two edits before the tokens were made again: one stretch that covers both.
            let start = min(pending.range.location, editedRange.location)
            var end = pending.range.location + pending.range.length
            if end >= editedRange.location { end = max(editedRange.location, end + delta) }
            end = max(end, editedRange.location + editedRange.length)
            pendingEdit = (NSRange(location: start, length: end - start), pending.delta + delta)
        } else {
            pendingEdit = (editedRange, delta)
        }
    }

    func textDidChange(_ notification: Notification) {
        guard !isReplacingText else { return }
        editInProgress = false
        textChanged()
        delegate?.queryEditorTextDidChange(self)
    }

    /// The text is another one: tokens, colours, and everything that hangs on them.
    /// The text as the text view holds it, read in place: nothing of a long script is copied
    /// for a keystroke.
    private var source: NSString { textView.textStorage?.mutableString ?? NSMutableString() }

    /// The text is another one: tokens, colours, and everything that hangs on them.
    ///
    /// After an edit only the statements around it are tokenized again
    /// (`SyntaxSnapshot.apply`), here and now; measured in a script of 20,000 statements
    /// (4.9 MB): under a millisecond. Only when that does not suffice (an edit that opens a
    /// string or a comment over more than 200,000 characters, a text that was set as a
    /// whole) the whole text is tokenized again, in the background when it is long.
    private func textChanged() {
        textGeneration += 1
        documentationTimer?.cancel()
        if shownSignature == nil { hideDocumentation() }
        if textView.showsPlaceholder != showedPlaceholder {
            showedPlaceholder.toggle()
            textView.needsDisplay = true
        }
        // (The list of suggestions was made from the snapshot that is about to change.)
        completionController.releaseSnapshot()
        if snapshotIsCurrent, let edit = pendingEdit {
            let started = ProcessInfo.processInfo.systemUptime
            if let dirty = snapshot.apply(edited: edit.range, delta: edit.delta, syntax: syntax) {
                lastTokenizeTime = ProcessInfo.processInfo.systemUptime - started
                pendingEdit = nil
                // Formatting in the wake of the edit is an edit of its own, which comes back
                // here and does the rest; the colours of this one are due all the same.
                let formatStarted = ProcessInfo.processInfo.systemUptime
                if !isFormatting {
                    recolour(dirty)
                    let formatted = formatAutomatically(after: edit.range)
                    lastFormatTime = ProcessInfo.processInfo.systemUptime - formatStarted
                    if formatted { return }
                }
                return installed(dirty)
            }
        }
        snapshotIsCurrent = false
        if source.length <= synchronousLimit {
            let started = ProcessInfo.processInfo.systemUptime
            var text = textView.string
            text.makeContiguousUTF8()                      // DuckDB's tokenizer wants UTF-8: one conversion
            let tokens = syntax.tokens(in: text)
            let old = snapshot.tokens
            snapshot = SyntaxSnapshot(source: source, tokens: tokens, statements: SyntaxSnapshot.statements(of: tokens[...], in: source, firstIndex: 0))
            lastTokenizeTime = ProcessInfo.processInfo.systemUptime - started
            let edit = pendingEdit ?? (NSRange(location: 0, length: snapshot.length), 0)
            pendingEdit = nil
            snapshotIsCurrent = true
            installed(SyntaxColoring.dirtyRange(old: old, new: tokens, edited: edit.range, delta: edit.delta, newLength: snapshot.length))
        } else {
            view.needsLayout = true
            tokenizeInBackground()
        }
    }

    /// One tokenization of the whole text at a time, always of the newest text: while one is
    /// running, edits only add up; when it is done and the text has changed again, the next
    /// one starts. What has to be coloured again is found there as well.
    private func tokenizeInBackground() {
        guard !isTokenizing else { return }
        isTokenizing = true
        let bridged = textView.string, generation = textGeneration, syntax = syntax
        let old = snapshot.tokens
        let edit = pendingEdit ?? (NSRange(location: 0, length: source.length), 0)
        tokenizeQueue.async { [weak self] in
            let started = ProcessInfo.processInfo.systemUptime
            var text = bridged
            text.makeContiguousUTF8()
            let tokens = syntax.tokens(in: text)
            let statements = SyntaxSnapshot.statements(of: tokens[...], in: text as NSString, firstIndex: 0)
            let dirty = SyntaxColoring.dirtyRange(old: old, new: tokens, edited: edit.range, delta: edit.delta, newLength: (text as NSString).length)
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isTokenizing = false
                    guard generation == self.textGeneration else { return self.tokenizeInBackground() }
                    self.lastTokenizeTime = elapsed
                    self.snapshot = SyntaxSnapshot(source: self.source, tokens: tokens, statements: statements)
                    self.snapshotIsCurrent = true
                    self.pendingEdit = nil
                    self.installed(dirty)
                }
            }
        }
    }

    /// The snapshot is of the text as it is now; `dirty` is what may have another colour.
    private func installed(_ dirty: UTF16Range) {
        let started = ProcessInfo.processInfo.systemUptime
        recolour(dirty)
        lastRecolourTime = ProcessInfo.processInfo.systemUptime - started
        lastDirtyLength = dirty.count
        if abs(gutter.frame.width - gutter.preferredWidth) > 0.5 { view.needsLayout = true }
        scheduleBacklog()
        refreshErrorMarks()
        cursorContextChanged(textChanged: true)
        if let target = targetToSelect { selectPreviewTarget(target) }
    }

    /// Colours `range`: at once when it is short (typing); for a long stretch (a large paste,
    /// a file that was opened, another appearance) the visible part at once and the rest in
    /// slices between events, so that the main thread is never held for long (measured:
    /// colouring 10,000 lines in one go takes 90 ms; a slice takes about 5).
    private func recolour(_ range: UTF16Range) {
        guard range.count > QueryEditorViewController.colourSlice else { return paint(range) }
        if let layout = textView.layoutManager, let container = textView.textContainer {
            let origin = textView.textContainerOrigin
            let glyphs = layout.glyphRange(forBoundingRect: textView.visibleRect.offsetBy(dx: -origin.x, dy: -origin.y), in: container)
            let visible = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            let lower = max(range.lowerBound, visible.location), upper = min(range.upperBound, visible.location + visible.length)
            if lower < upper { paint(lower..<upper) }
        }
        colourBacklog = colourBacklog.map { min($0.lowerBound, range.lowerBound)..<max($0.upperBound, range.upperBound) } ?? range
        scheduleBacklog()
    }

    private static let colourSlice = 20_000

    private func scheduleBacklog() {
        guard colourBacklog != nil, !backlogScheduled else { return }
        backlogScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.backlogScheduled = false
                // While a long text's tokens are on their way there is nothing to paint with;
                // `install` comes back here.
                guard self.snapshotIsCurrent, let backlog = self.colourBacklog else { return }
                let lower = min(backlog.lowerBound, self.snapshot.length), upper = min(backlog.upperBound, self.snapshot.length)
                let end = min(upper, lower + QueryEditorViewController.colourSlice)
                self.paint(lower..<end)
                self.colourBacklog = end < upper ? end..<upper : nil
                self.scheduleBacklog()
            }
        }
    }

    /// For the demo's measurements: whether everything is coloured.
    var isColouringComplete: Bool { colourBacklog == nil && snapshotIsCurrent }

    /// Paints the tokens in `range` in their colours and takes the colour off everything else there.
    private func paint(_ range: UTF16Range) {
        guard let layout = textView.layoutManager, !range.isEmpty, range.upperBound <= (textView.textStorage?.length ?? 0) else { return }
        let whole = NSRange(range)
        layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: whole)
        var colors: [NSColor?] = []
        for role in SyntaxRole.allCases { colors.append(theme.color(role)) }
        for run in SyntaxColoring.runs(in: snapshot, range: range) {
            guard let color = colors[Int(run.role.rawValue)] else { continue }
            let clipped = NSIntersectionRange(run.range, whole)
            if clipped.length > 0 { layout.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: clipped) }
        }
        paintNames(in: range, layout: layout, keyword: colors[Int(SyntaxRole.keyword.rawValue)], plain: colors[Int(SyntaxRole.plain.rawValue)], askEngine: typingTrigger == nil)
        if typingTrigger != nil {
            // While typing DuckDB is not asked at every key (0.3 ms and more): in the pause.
            namesWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.snapshotIsCurrent, let layout = self.textView.layoutManager else { return }
                let caret = min(self.textView.selectedRange().location, self.snapshot.length)
                self.paintNames(in: caret..<caret, layout: layout, keyword: self.theme.color(.keyword), plain: self.theme.color(.plain), askEngine: true)
            }
            namesWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
        }
    }
    private var namesWork: DispatchWorkItem?

    /// Keywords that are names where they stand (`year` as a column) get the colour of
    /// names: in every statement that `range` touches, over the whole statement, because
    /// what a word is can change with what is typed behind it. Only statements of a size
    /// that somebody types in, and what is known about a text is kept.
    private var doubtfulKeywords: [String: [(range: UTF16Range, isName: Bool)]] = [:]
    private func paintNames(in range: UTF16Range, layout: NSLayoutManager, keyword: NSColor?, plain: NSColor?, askEngine: Bool) {
        guard range.count <= QueryEditorViewController.typingFormatLimit * 4 else { return }
        for statement in snapshot.statements(touching: NSRange(range)) where statement.range.count <= QueryEditorViewController.typingFormatLimit {
            let base = statement.range.lowerBound
            let text = statement.text
            let doubtful: [(range: UTF16Range, isName: Bool)]
            if let known = doubtfulKeywords[text] { doubtful = known } else {
                guard askEngine else { continue }
                let local = snapshot.tokens[snapshot.tokenIndexes(in: statement.range)].map { Token(kind: $0.kind, range: ($0.range.lowerBound - base)..<($0.range.upperBound - base)) }
                doubtful = SemanticColoring.doubtfulKeywords(in: text, tokens: local, syntax: syntax)
                if doubtfulKeywords.count >= 300 { doubtfulKeywords = [:] }
                doubtfulKeywords[text] = doubtful
            }
            for word in doubtful {
                let place = NSRange(location: word.range.lowerBound + base, length: word.range.count)
                // Only what has the wrong colour is touched: every change of a colour moves
                // the colours of all the text behind it (a millisecond near the start of 5 MB).
                let wanted = word.isName ? plain : keyword
                let has = layout.temporaryAttribute(.foregroundColor, atCharacterIndex: place.location, effectiveRange: nil) as? NSColor
                guard has != wanted else { continue }
                layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: place)
                if let wanted { layout.addTemporaryAttribute(.foregroundColor, value: wanted, forCharacterRange: place) }
            }
        }
    }

    /// False only while a very long text is being tokenized in the background.
    var isSnapshotCurrent: Bool { snapshotIsCurrent }

    /// Colours the whole text again (a change of appearance does this; the demo measures it).
    func recolourAll() {
        guard snapshotIsCurrent else { return }
        paint(0..<snapshot.length)
    }

    /// The colour of every character as it is drawn now, as roles (for the self-check of the
    /// demo: colouring only what changed must give what colouring everything gives).
    func paintedRoles() -> [SyntaxRole] {
        guard let layout = textView.layoutManager else { return [] }
        var byColor: [NSColor: SyntaxRole] = [:]
        for role in SyntaxRole.allCases { if let color = theme.color(role) { byColor[color] = role } }
        var roles = [SyntaxRole](repeating: .plain, count: snapshot.length)
        var index = 0
        while index < roles.count {
            var effective = NSRange()
            let color = layout.temporaryAttribute(.foregroundColor, atCharacterIndex: index, effectiveRange: &effective) as? NSColor
            let end = min(roles.count, effective.location + effective.length)
            if let color, let role = byColor[color] { for position in index..<end { roles[position] = role } }
            index = max(end, index + 1)
        }
        return roles
    }

    // MARK: cursor

    func textViewDidChangeSelection(_ notification: Notification) {
        // During an edit the selection moves before the tokens are new; textDidChange follows.
        guard !editInProgress, !isReplacingText, snapshotIsCurrent else { return }
        cursorContextChanged(textChanged: false)
    }

    /// The cursor is somewhere else, or the text around it is another: the statement it is
    /// in, the bracket beside it, the suggestions for it.
    private func cursorContextChanged(textChanged: Bool) {
        let selection = textView.selectedRange()
        // The hint beside a part is for a pointer at rest, not for somebody who is typing.
        if textChanged {
            withdrawOffer()
            refreshMarkers(afterTyping: true)
        }
        partNote = nil
        pasteNote = nil
        if textChanged, typingTrigger == nil, snapshot.statements.count <= 200 {
            // Statements that arrived in one piece (a paste, a file) and have to be run
            // before others make sense: said once, calmly, instead of any error.
            let pending = ledger.pending(in: snapshot, kind: kind(of:)).count
            if pending > pendingCount, snapshot.statements.count > 1 {
                pasteNote = "\(pending) statement\(pending == 1 ? " has" : "s have") not been run yet. ⇧⌘↩ runs all"
            }
            pendingCount = pending
        }
        refreshBracketMatch(afterEdit: textChanged)
        // What is previewed: the statement under the cursor, or the part of it that was chosen.
        liveQuery.update(snapshot: snapshot, selection: selection)
        showTarget()
        if textChanged {
            let trigger = typingTrigger ?? .moved
            typingTrigger = nil
            if selection.length == 0 { completionController.update(snapshot: snapshot, cursor: selection.location, trigger: trigger) } else { completionController.dismiss() }
        } else if completionController.isActive {
            completionController.dismiss()
        }
        if !textChanged { cursorLeftWord() }
        refreshSignature()
    }

    /// Shows what the preview is of and what ⌘↩ would run: the bar in the gutter and the band
    /// in the text for the statement under the cursor, the brighter piece and the tint for a
    /// part that is previewed (in whichever statement it is), the crumbs, the markers.
    private func showTarget() {
        let statement = targeting.statement
        let part = targeting.targetedNode.map { NSRange($0.range) }
        let own = snapshotIsCurrent ? snapshot.statement(at: textView.selectedRange().location) : statement
        gutter.statementRange = own.map { NSRange($0.range) }
        gutter.targetRange = part ?? (statement.flatMap { $0.index != own?.index ? NSRange($0.range) : nil })
        gutter.needsDisplay = true
        // A band behind the statement only where there is more than one to tell apart, and
        // not while a part of it is marked.
        textView.statementBand = part == nil && snapshot.statements.count > 1 ? own.map { NSRange($0.range) } : nil
        textView.targetedPart = part
        // (After typing the markers wait for a pause; otherwise they follow at once.)
        if markerTimer == nil { refreshMarkers() }
        let wasHidden = crumbBar.isHidden
        crumbBar.isHidden = statement == nil
        crumbBar.show(targeting.crumbs(at: textView.selectedRange().location), current: liveQuery.target, live: liveQuery.isLivePreviewEnabled,
                      note: previewNote, action: pendingRun?.title, paneShowsPreview: resultPaneShowsPreview)
        if previewNote != lastPreviewNote {
            lastPreviewNote = previewNote
            delegate?.queryEditor(self, previewNoteDidChange: previewNote)
        }
        if wasHidden != crumbBar.isHidden { view.needsLayout = true }
    }

    // MARK: the markers of what can be previewed alone

    /// What a marker (or an entry of its menu) chooses, by the token the gutter hands back.
    private var markerChoices: [PreviewChoice] = []
    private var markerTimer: DispatchWorkItem?
    /// The markers of statements as they were when their text last parsed, by statement
    /// index: shown while a statement is in the middle of being changed, so that the eyes do
    /// not come and go with every parenthesis that is typed.
    private var steadyParts: [Int: (text: String, nodes: [PreviewNode], start: Int)] = [:]
    private var parses: [String: Bool] = [:]
    /// For the demo's measurements: seconds the last look for markers took.
    private(set) var lastMarkerTime: TimeInterval = 0

    /// Finds the markers of the statements in view. After typing it waits for a pause (the
    /// old ones have moved with their lines meanwhile); scrolling and choosing do it at once.
    private func refreshMarkers(afterTyping: Bool = false) {
        markerTimer?.cancel()
        markerTimer = nil
        guard showsPreviewMarkers else {
            gutter.runMarks = []
            return gutter.markers = []
        }
        guard afterTyping else { return findMarkers() }
        let work = DispatchWorkItem { [weak self] in self?.findMarkers() }
        markerTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func findMarkers() {
        markerTimer = nil
        guard snapshotIsCurrent, isViewLoaded, let layout = textView.layoutManager, let container = textView.textContainer, snapshot.length > 0 else {
            if snapshot.length == 0 {
                gutter.markers = []
                gutter.runMarks = []
            }
            return
        }
        let started = ProcessInfo.processInfo.systemUptime
        let origin = textView.textContainerOrigin
        let glyphs = layout.glyphRange(forBoundingRect: textView.visibleRect.offsetBy(dx: -origin.x, dy: -origin.y), in: container)
        let visible = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let lines = gutter.lineIndex
        let current = liveQuery.target
        var choices: [PreviewChoice] = []
        var byLine: [Int: [EditorGutterView.Marker.Entry]] = [:]
        if parses.count > 400 { parses = [:] }
        for statement in snapshot.statements where statement.range.lowerBound < visible.location + visible.length && statement.range.upperBound > visible.location {
            var nodes = targeting.nodes(of: statement, in: snapshot)
            // A statement that does not parse right now keeps the parts it had when it did
            // (moved to where it is now): typing "(" does not make every eye below vanish.
            let parsing: Bool
            if let known = parses[statement.text] { parsing = known } else {
                parsing = syntax.syntaxError(in: statement.text) == nil
                parses[statement.text] = parsing
            }
            if parsing {
                steadyParts[statement.index] = (statement.text, nodes, statement.range.lowerBound)
            } else if let steady = steadyParts[statement.index], steady.nodes.count > nodes.count {
                let shift = statement.range.lowerBound - steady.start
                nodes = steady.nodes.compactMap { node in
                    // Still found: as it is now. Not found: where it was, as long as that is inside the statement.
                    if let now = nodes.first(where: { $0.kind == node.kind && $0.name == node.name && ($0.kind == .cte || $0.range.lowerBound == node.range.lowerBound + shift) }) { return now }
                    var old = node
                    old.range = (node.range.lowerBound + shift)..<min(node.range.upperBound + shift, statement.range.upperBound)
                    old.unavailable = old.unavailable ?? "is being edited"
                    return old.range.lowerBound < statement.range.upperBound && !old.range.isEmpty ? old : nil
                }
            }
            // Every query has an eye for itself, with parts or without; what is not a query
            // (it runs only when asked to) has none.
            guard !nodes.isEmpty || targeting.isQuery(statement) else { continue }
            func add(_ entry: EditorGutterView.Marker.Entry, at offset: Int, _ node: PreviewNode?) {
                var entry = entry
                entry.token = choices.count
                choices.append(PreviewChoice(statement: statement, node: node))
                byLine[lines.starts[lines.line(at: min(offset, snapshot.length))], default: []].append(entry)
            }
            let whole = PreviewTargetInfo.whole(statement)
            add(.init(title: "whole query", help: nodes.isEmpty ? "Preview this query" : "Preview the whole query", isCurrent: current == whole, unavailable: nil, range: whole.range, token: 0),
                at: statement.range.lowerBound, nil)
            for node in nodes {
                let info = node.info(statement: statement)
                let name = node.kind == .cte ? (node.name ?? "CTE") : info.title
                add(.init(title: name, help: node.kind == .cte ? "Preview \(name)" : info.hint, isCurrent: current?.range == info.range && current?.kind == info.kind,
                          unavailable: node.unavailable, range: info.range, token: 0), at: node.range.lowerBound, node)
            }
        }
        // Statements that change the session: run or not yet, and whether one below waits for them.
        let needed = liveQuery.activity != nil && liveQuery.activity == dependenceNote ? Set(dependence.statements.map(\.index)) : []
        var runMarks: [EditorGutterView.RunMark] = []
        for statement in snapshot.statements where statement.range.lowerBound < visible.location + visible.length && statement.range.upperBound > visible.location {
            guard ExecutionLedger.changesTheSession(kind(of: statement.text)) else { continue }
            runMarks.append(.init(lineStart: lines.starts[lines.line(at: statement.range.lowerBound)], isDone: ledger.wasExecuted(statement), isNeeded: needed.contains(statement.index)))
        }
        gutter.runMarks = runMarks
        markerChoices = choices
        gutter.markers = byLine.keys.sorted().map { EditorGutterView.Marker(lineStart: $0, entries: byLine[$0] ?? []) }
        lastMarkerTime = ProcessInfo.processInfo.systemUptime - started
        // The parts of a long statement, which the keystroke left for this pause: the crumbs.
        if targeting.resolveParts(in: snapshot) { showTarget() }
    }

    // For the demo's checks and pictures.
    var isHintShown: Bool { !hintPill.isHidden }
    var isCompletionVisible: Bool { completionController.isVisible }
    var isHintEnabled: Bool { hintPill.isEnabled }
    var hintFrameInWindow: NSRect? { hintPill.isHidden ? nil : textView.convert(hintPill.frame, to: nil) }
    var gutterMarkers: [EditorGutterView.Marker] { gutter.markers }
    var gutterRunMarks: [EditorGutterView.RunMark] { gutter.runMarks }
    var pendingRunTitle: String? { pendingRun?.title }
    func runPending() { crumbBar.onAction?() }
    func chooseMarker(_ token: Int) { markerChosen(token) }
    /// As if the pointer were on the marker of the line that starts at `lineStart`.
    func hoverMarker(lineStart: Int) {
        guard let marker = gutter.markers.first(where: { $0.lineStart == lineStart }) else { return }
        gutter.showHover(lineStart: lineStart)
        if let token = marker.entries.first(where: { $0.unavailable == nil })?.token, markerChoices.indices.contains(token) {
            offer(markerChoices[token], beside: markerChoices[token].range.location)
        }
    }

    private func markerChosen(_ token: Int) {
        guard markerChoices.indices.contains(token), snapshotIsCurrent else { return }
        choose(markerChoices[token])
    }

    // MARK: previewing a part

    /// The preview target was changed by hand (a click, a key): preview it.
    private func targetChosen() {
        withdrawOffer()
        guard snapshotIsCurrent else { return }
        targetWasReported = false
        liveQuery.update(snapshot: snapshot, selection: textView.selectedRange())
        // The pane below shows something else than the preview, and what was chosen is what
        // the target was already: say it all the same, the window brings the preview back.
        if !resultPaneShowsPreview, !targetWasReported {
            delegate?.queryEditor(self, previewTargetDidChange: liveQuery.target)
        }
        showTarget()
    }

    func editorNarrowPreview(_ inwards: Bool) {
        guard snapshotIsCurrent else { return }
        targeting.resolveParts(in: snapshot)                 // (asked for: now, not in the next pause)
        let changed = inwards ? targeting.narrow(at: textView.selectedRange().location) : targeting.widen()
        if changed { targetChosen() } else { NSSound.beep() }
    }

    func editorCancel() -> Bool {
        if shownDocumentation != nil {
            hideDocumentation()
            return true
        }
        if shownSignature != nil {
            hideSignature()
            return true
        }
        guard targeting.isNarrowed else { return false }
        targeting.reset()
        targetChosen()
        return true
    }

    private func crumbChosen(_ index: Int) {
        let crumbs = targeting.crumbs(at: textView.selectedRange().location)
        guard crumbs.indices.contains(index) else { return }
        if index == 0 {
            targeting.reset()
        } else if let node = targeting.nodes.first(where: { NSRange($0.range) == crumbs[index].range && $0.kind == crumbs[index].kind }) {
            targeting.pin(node)
        }
        targetChosen()
        focus()
    }

    /// The parts of the statement that holds `character` (any statement, not only the
    /// cursor's), and that statement.
    private func parts(at character: Int) -> (statement: StatementSpan, nodes: [PreviewNode])? {
        guard snapshotIsCurrent, let statement = snapshot.statement(at: character), statement.range.contains(character) else { return nil }
        return (statement, targeting.nodes(of: statement, in: snapshot))
    }

    /// What the pointer at `character` offers: the part whose handle is there (a CTE's name,
    /// a subquery's parenthesis or first word), the whole query on a statement's first word;
    /// with ⌘ held, the innermost part that holds the place, or the query.
    private func choice(at character: Int, anywhereInside: Bool) -> PreviewChoice? {
        guard let (statement, nodes) = parts(at: character) else { return nil }
        if let node = nodes.last(where: { node in node.handles.contains { $0.contains(character) } }) { return PreviewChoice(statement: statement, node: node) }
        guard targeting.isQuery(statement) else { return nil }
        if let first = snapshot.tokenIndex(at: statement.range.lowerBound), snapshot.tokens[first].range.contains(character) {
            return PreviewChoice(statement: statement, node: nil)
        }
        guard anywhereInside else { return nil }
        // The innermost thing there: an item of a select list, else the part, else the query.
        return PreviewChoice(statement: statement, node: targeting.innermost(holding: character..<character, of: statement, in: snapshot))
    }

    /// Whether this is what was chosen already (not merely what the cursor happens to show).
    private func isChosen(_ choice: PreviewChoice) -> Bool {
        guard targeting.isNarrowed, let target = liveQuery.target else { return false }
        return target.kind == choice.info.kind && target.range == choice.range
    }

    // MARK: what a function is

    var showsHoverDocumentation = true { didSet { if !showsHoverDocumentation { hideDocumentation() } } }
    private let documentationCard = FunctionDocumentationCard()
    private var documentationTimer: DispatchWorkItem?
    private var documentationRequest = 0
    /// For the checks: what the card shows now.
    var shownDocumentation: FunctionDocumentation? { documentationCard.isHidden || shownSignature != nil ? nil : documentationCard.documentation }
    var documentationCardFrame: NSRect { documentationCard.frame }

    // The signature of the call the cursor is in, above its line.
    var showsSignatureHelp = true { didSet { if !showsSignatureHelp { hideSignature() } } }
    /// What is known about the functions that were asked about: DuckDB's ways of calling
    /// them, or (where the catalog has none: the mock, a temporary macro) the one line the
    /// list of suggestions has.
    private var signatures: [String: (ways: [FunctionSignature], fallback: FunctionDocumentation?)] = [:]
    private var signatureRequest = 0
    /// The way of calling that was chosen by hand (⌃⌥↑/↓) for the call at this place.
    private var chosenWay: (call: Int, index: Int)?
    /// What the tip shows: the function, the parameter in bold, which way of how many (for the checks).
    private(set) var shownSignature: (name: String, parameter: String?, way: Int, ways: Int)?

    private func lookUp(_ name: String) async -> (ways: [FunctionSignature], fallback: FunctionDocumentation?) {
        let ways = (try? await catalog?.functions(named: name)) ?? []
        if !ways.isEmpty { return (ways, nil) }
        guard let completion else { return ([], nil) }
        return ([], await FunctionLookup.documentation(of: name, range: 0..<0, completion: completion))
    }

    /// The cursor or the text changed: the tip follows the call the cursor is in.
    private func refreshSignature() {
        guard showsSignatureHelp, isViewLoaded, snapshotIsCurrent, textView.selectedRange().length == 0,
              let call = FunctionLookup.enclosingCall(at: textView.selectedRange().location, in: snapshot) else { return hideSignature() }
        let key = call.name.lowercased()
        if let known = signatures[key] {
            if known.ways.isEmpty {
                guard var documentation = known.fallback, let signature = documentation.signature else { return hideSignature() }
                documentation.range = call.range
                documentation.text = nil
                return presentSignature(documentation, strong: FunctionLookup.parameter(call.argument, of: signature), way: 0, ways: 1)
            }
            if chosenWay?.call != call.range.lowerBound { chosenWay = nil }
            let named = FunctionLookup.namedArgument(at: textView.selectedRange().location, in: snapshot)
            // The way that has the argument that is being written, by name or by position.
            let byName = named.flatMap { name in known.ways.firstIndex { $0.namedParameters.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame } } }
            let index = min(known.ways.count - 1, chosenWay?.index ?? byName ?? FunctionSignatures.fitting(call.argument, among: known.ways))
            var way = known.ways[index]
            // (Of many named arguments the line shows the first few: the one being written among them.)
            if let named, let position = way.namedParameters.firstIndex(where: { $0.name.caseInsensitiveCompare(named) == .orderedSame }), position > 0 {
                way.namedParameters.insert(way.namedParameters.remove(at: position), at: 0)
            }
            let line = FunctionSignatures.line(for: way)
            let strong = FunctionSignatures.strong(argument: call.argument, named: named, in: line, of: way)
            let counter = known.ways.count > 1 ? "\(index + 1) of \(known.ways.count)  ⌃⌥↑↓" : nil
            return presentSignature(FunctionDocumentation(name: way.name, signature: line.text, text: counter, range: call.range), strong: strong, way: index, ways: known.ways.count)
        }
        signatureRequest += 1
        let request = signatureRequest
        Task { @MainActor [weak self] in
            guard let found = await self?.lookUp(call.name), let self else { return }
            if self.signatures.count >= 200 { self.signatures = [:] }
            self.signatures[key] = found
            if request == self.signatureRequest { self.refreshSignature() }
        }
    }

    /// ⌃⌥↓ / ⌃⌥↑: the next or the previous way of calling the function. False when the tip is not there or has one way.
    func editorCycleSignature(_ forward: Bool) -> Bool {
        guard let shown = shownSignature, shown.ways > 1, let call = FunctionLookup.enclosingCall(at: textView.selectedRange().location, in: snapshot) else { return false }
        chosenWay = (call.range.lowerBound, (shown.way + (forward ? 1 : shown.ways - 1)) % shown.ways)
        refreshSignature()
        return true
    }

    private func presentSignature(_ documentation: FunctionDocumentation, strong: NSRange?, way: Int, ways: Int) {
        guard let layout = textView.layoutManager, let container = textView.textContainer, documentation.range.upperBound <= source.length else { return }
        // (What the pointer asked for stays until the pointer or a key takes it away.)
        if shownSignature == nil, shownDocumentation != nil { return }
        if documentationCard.superview == nil { textView.addSubview(documentationCard) }
        documentationCard.show(documentation, strong: strong, theme: theme, font: textView.font ?? .monospacedSystemFont(ofSize: 13, weight: .regular))
        let origin = textView.textContainerOrigin
        let name = layout.boundingRect(forGlyphRange: layout.glyphRange(forCharacterRange: NSRange(documentation.range), actualCharacterRange: nil), in: container).offsetBy(dx: origin.x, dy: origin.y)
        let caretLine = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: max(0, min(textView.selectedRange().location, source.length - 1))), effectiveRange: nil).offsetBy(dx: origin.x, dy: origin.y)
        let visible = textView.visibleRect
        let size = documentationCard.frame.size
        // Above the line that is being typed; under it only at the very top.
        var y = min(name.minY, caretLine.minY) - 3 - size.height
        if y < visible.minY { y = caretLine.maxY + 3 }
        documentationCard.setFrameOrigin(NSPoint(x: round(max(visible.minX + 4, min(name.minX, visible.maxX - size.width - 4))), y: round(y)))
        shownSignature = (documentation.name, strong.flatMap { range in documentation.signature.map { ($0 as NSString).substring(with: range) } }, way, ways)
    }

    private func hideSignature() {
        signatureRequest += 1
        guard shownSignature != nil else { return }
        shownSignature = nil
        if !documentationCard.isHidden { documentationCard.hide() }
    }

    /// The pointer is over `character`: over a function's name it has to rest there for a
    /// moment; anywhere else the card goes.
    private func pointerMovedForDocumentation(to character: Int?) {
        guard let character, snapshotIsCurrent, let subject = documentationSubject(at: character) else {
            documentationTimer?.cancel()
            return hideDocumentation()
        }
        if shownDocumentation?.range == subject { return }
        documentationTimer?.cancel()
        hideDocumentation()
        guard showsHoverDocumentation else { return }
        let work = DispatchWorkItem { [weak self] in self?.showDocumentation(at: subject.lowerBound, asked: false) }
        documentationTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    /// The name at `character` that there is something to say about: a function before its
    /// parenthesis, a table, view or column the catalog knows.
    private func documentationSubject(at character: Int) -> UTF16Range? {
        if completion != nil, let call = FunctionLookup.call(at: character, in: snapshot) { return call.range }
        return NameLookup.name(at: character, in: snapshot, catalog: completionController.catalog)?.card.range
    }

    /// Shows what the function, table or column at `offset` is. Unasked (the pointer rested)
    /// not while somebody is typing or choosing a suggestion.
    func showDocumentation(at offset: Int, asked: Bool) {
        guard isViewLoaded, snapshotIsCurrent else { return }
        if !asked, ProcessInfo.processInfo.systemUptime - lastEditTime < 1 || completionController.isVisible { return }
        documentationRequest += 1
        let request = documentationRequest, generation = textGeneration
        guard let completion, let call = FunctionLookup.call(at: offset, in: snapshot) else {
            // A table, a view, a column: the catalog has it at hand; a view's query is asked for.
            guard let found = NameLookup.name(at: offset, in: snapshot, catalog: completionController.catalog) else {
                if asked { NSSound.beep() }
                return
            }
            present(found.card)
            if let view = found.view, let catalog {
                Task { @MainActor [weak self] in
                    let definition = try? await catalog.definition(database: view.database, schema: view.schema, name: view.name)
                    guard let self, request == self.documentationRequest, generation == self.textGeneration, self.shownDocumentation == found.card else { return }
                    self.present(NameLookup.adding(definition: definition, to: found.card))
                }
            }
            return
        }
        _ = completion
        Task { @MainActor [weak self] in
            guard let known = await self?.lookUp(call.name), let self, request == self.documentationRequest, generation == self.textGeneration else { return }
            var card = FunctionSignatures.card(for: known.ways, range: call.range) ?? known.fallback
            card?.range = call.range
            guard let card else {
                if asked { NSSound.beep() }
                return
            }
            self.present(card)
        }
    }

    private func present(_ documentation: FunctionDocumentation) {
        shownSignature = nil
        guard let layout = textView.layoutManager, let container = textView.textContainer, documentation.range.upperBound <= source.length else { return }
        if documentationCard.superview == nil { textView.addSubview(documentationCard) }
        documentationCard.show(documentation, theme: theme, font: textView.font ?? .monospacedSystemFont(ofSize: 13, weight: .regular))
        let origin = textView.textContainerOrigin
        let name = layout.boundingRect(forGlyphRange: layout.glyphRange(forCharacterRange: NSRange(documentation.range), actualCharacterRange: nil), in: container)
            .offsetBy(dx: origin.x, dy: origin.y)
        let visible = textView.visibleRect
        let size = documentationCard.frame.size
        // Under the name; above it when there is no room below.
        var y = name.maxY + 4
        if y + size.height > visible.maxY - 2, name.minY - 4 - size.height >= visible.minY { y = name.minY - 4 - size.height }
        let x = max(visible.minX + 4, min(name.minX, visible.maxX - size.width - 4))
        documentationCard.setFrameOrigin(NSPoint(x: round(x), y: round(y)))
    }

    private func hideDocumentation() {
        documentationRequest += 1
        // (The signature of the call being typed is not the pointer's to take away.)
        if !documentationCard.isHidden, shownSignature == nil { documentationCard.hide() }
    }

    func editorOptionClick(at character: Int) -> Bool {
        guard snapshotIsCurrent, documentationSubject(at: character) != nil else { return false }
        documentationTimer?.cancel()
        showDocumentation(at: character, asked: true)
        return true
    }

    func editorQuickHelp() {
        documentationTimer?.cancel()
        showDocumentation(at: textView.selectedRange().location, asked: true)
    }

    func editorPointerMoved(to character: Int?, command: Bool) {
        pointerMovedForDocumentation(to: character)
        guard let character, let found = choice(at: character, anywhereInside: command), !isChosen(found) else { return withdrawOffer() }
        if let offered, offered == found { return }
        offerTimer?.cancel()
        // With ⌘ held the person is asking; otherwise the pointer has to rest a moment.
        let work = DispatchWorkItem { [weak self] in self?.offer(found, beside: character) }
        offerTimer = work
        if textView.offeredPart != nil { withdrawOffer(keepTimer: true) }
        DispatchQueue.main.asyncAfter(deadline: .now() + (command ? 0 : 0.35), execute: work)
    }

    func offer(_ node: PreviewNode, of statement: StatementSpan, beside character: Int) {
        offer(PreviewChoice(statement: statement, node: node), beside: character)
    }

    /// Tints what would be previewed and puts the hint at the end of the line of `character`.
    func offer(_ choice: PreviewChoice, beside character: Int) {
        guard snapshotIsCurrent, let layout = textView.layoutManager, snapshot.length > 0, choice.range.location + choice.range.length <= snapshot.length else { return }
        offered = choice
        textView.offeredPart = choice.range
        let glyph = layout.glyphIndexForCharacter(at: min(character, max(0, snapshot.length - 1)))
        let used = layout.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
        let origin = textView.textContainerOrigin
        hintPill.show(choice.info.hint, unavailable: choice.node?.unavailable, theme: theme, fontSize: textView.font?.pointSize ?? 13)
        var x = used.maxX + origin.x + 14
        // Beside a message of the engine on the same line, not on top of it.
        let line = snapshot.source.lineRange(for: NSRange(location: min(character, snapshot.length), length: 0))
        if textView.errorMarks.contains(where: { NSLocationInRange($0.range.location, line) }) { x += 260 }
        let room = textView.visibleRect.maxX - 8 - hintPill.frame.width
        var y = used.minY + origin.y + (used.height - hintPill.frame.height) / 2
        if x > room {
            // No room behind the text of this line: at the right edge, one line up (or down,
            // from the first line), where lines seldom reach.
            x = max(textView.visibleRect.minX + 8, room)
            y += used.minY + origin.y >= used.height ? -used.height : used.height
        }
        hintPill.setFrameOrigin(NSPoint(x: x, y: y))
    }

    private func withdrawOffer(keepTimer: Bool = false) {
        if !keepTimer {
            offerTimer?.cancel()
            offerTimer = nil
        }
        offered = nil
        textView.offeredPart = nil
        hintPill.isHidden = true
    }

    @objc private func hintClicked(_ sender: Any?) {
        guard let offered else { return }
        choose(offered)
    }

    @discardableResult func previewSelection() -> Bool {
        let selection = textView.selectedRange()
        guard snapshotIsCurrent, let statement = snapshot.statement(at: selection.location), targeting.isQuery(statement) else {
            NSSound.beep()
            return false
        }
        // (Without the white space at the ends of what was dragged over.)
        var lower = selection.location, upper = selection.location + selection.length
        while lower < upper, let scalar = UnicodeScalar(source.character(at: lower)), CharacterSet.whitespacesAndNewlines.contains(scalar) { lower += 1 }
        while upper > lower, let scalar = UnicodeScalar(source.character(at: upper - 1)), CharacterSet.whitespacesAndNewlines.contains(scalar) { upper -= 1 }
        guard let node = targeting.innermost(holding: lower..<upper, of: statement, in: snapshot) else {
            NSSound.beep()
            return false
        }
        choose(PreviewChoice(statement: statement, node: node))
        return true
    }

    func editorCommandClick(at character: Int) -> Bool {
        guard let found = choice(at: character, anywhereInside: true), found.node?.unavailable == nil else { return false }
        choose(found)
        return true
    }

    func choose(_ node: PreviewNode, of statement: StatementSpan) {
        choose(PreviewChoice(statement: statement, node: node))
    }

    /// Chooses a query, or a part of one, of any statement of the text. The cursor stays
    /// where it is: this is previewed until something else is chosen, Esc, or text is edited
    /// outside its statement.
    func choose(_ choice: PreviewChoice) {
        guard choice.node?.unavailable == nil, snapshotIsCurrent else { return }
        if let node = choice.node { targeting.pin(node, of: choice.statement) } else { targeting.pinWhole(choice.statement) }
        targetChosen()
        focus()
    }

    func editorDropped(files: [URL], at character: Int) {
        textView.apply(EditorCommands.drop(files: files.map(\.path), at: character, in: currentSnapshot()))
    }

    private func refreshBracketMatch(afterEdit: Bool) {
        guard let layout = textView.layoutManager else { return }
        let length = textView.textStorage?.length ?? 0
        for range in bracketRanges {
            // After an edit the old places are somewhere else: one character around is cleared too.
            let wide = afterEdit ? NSRange(location: max(0, range.location - 1), length: range.length + 2) : range
            let clipped = NSIntersectionRange(wide, NSRange(location: 0, length: length))
            if clipped.length > 0 { layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: clipped) }
        }
        bracketRanges = []
        let selection = textView.selectedRange()
        guard selection.length == 0, snapshotIsCurrent, let (first, second) = EditorCommands.matchingPair(at: selection.location, in: snapshot) else { return }
        for range in [first, second] where range.location + range.length <= length {
            layout.addTemporaryAttribute(.backgroundColor, value: theme.bracketMatch, forCharacterRange: range)
            bracketRanges.append(range)
        }
    }

    // MARK: errors

    /// - Parameter fallback: where to put the mark when the error has no place of its own.
    private func mark(for error: SQLError, fallback: NSRange?) -> EditorErrorMark {
        let length = textView.textStorage?.length ?? 0
        var range: NSRange
        if let place = error.range {
            range = NSRange(location: max(0, min(place.lowerBound, length)), length: max(0, min(place.upperBound, length) - max(0, min(place.lowerBound, length))))
        } else if let fallback {
            // DuckDB did not say where: the first line of the statement (or of the part of it).
            let whole = NSIntersectionRange(fallback, NSRange(location: 0, length: length))
            let line = source.lineRange(for: NSRange(location: whole.location, length: 0))
            range = NSIntersectionRange(whole, line)
            while range.length > 0, let scalar = UnicodeScalar(source.character(at: range.location + range.length - 1)), CharacterSet.whitespacesAndNewlines.contains(scalar) {
                range.length -= 1
            }
        } else {
            range = NSRange(location: 0, length: 0)
        }
        return EditorErrorMark(range: range, message: error.description)
    }

    /// The marks move with the text; one whose text is edited is gone (the next answer of the
    /// engine brings a new one if the mistake is still there).
    private func moveErrorMarks(edited: NSRange, delta: Int) {
        // What was replaced, in the text before the edit.
        let replacedStart = edited.location, replacedEnd = edited.location + edited.length - delta
        func moved(_ mark: EditorErrorMark?) -> EditorErrorMark? {
            guard var mark else { return nil }
            if replacedEnd <= mark.range.location {
                // Before the mark (typing directly in front of it included): it moves along.
                mark.range.location += delta
                return mark
            }
            // Behind it, and not touching it: typing at its end changes the word it is under.
            if replacedStart > mark.range.location + mark.range.length { return mark }
            return nil
        }
        liveError = moved(liveError)
        runError = moved(runError)
    }

    private func refreshErrorMarks() {
        // While the list of suggestions is open the word under the cursor is half typed:
        // what the engine says about it meanwhile is not news. A run's error stays.
        let marks = [runError, completionController.isVisible ? nil : liveError].compactMap { $0 }
        textView.errorMarks = marks
        // Nothing marked before, nothing now (every keystroke of a text without mistakes):
        // there is no tool tip to take away, and looking for one walks the whole text.
        guard hasErrorToolTips || !marks.isEmpty, let layout = textView.layoutManager else { return }
        hasErrorToolTips = !marks.isEmpty
        let length = textView.textStorage?.length ?? 0
        if toolTipSlack > 100_000 {
            layout.removeTemporaryAttribute(.toolTip, forCharacterRange: NSRange(location: 0, length: length))
        } else {
            for old in toolTipRanges {
                let lower = max(0, min(length, old.location - toolTipSlack - 1)), upper = max(0, min(length, old.location + old.length + toolTipSlack + 1))
                if lower < upper { layout.removeTemporaryAttribute(.toolTip, forCharacterRange: NSRange(location: lower, length: upper - lower)) }
            }
        }
        toolTipRanges = []
        toolTipSlack = 0
        for mark in marks {
            var range = NSIntersectionRange(mark.range, NSRange(location: 0, length: length))
            if range.length == 0, length > 0 { range = NSRange(location: max(0, min(mark.range.location, length) - 1), length: 1) }
            if range.length > 0 {
                layout.addTemporaryAttribute(.toolTip, value: mark.message, forCharacterRange: range)
                toolTipRanges.append(range)
            }
        }
    }

    // MARK: live preview

    private func previewChanged(_ state: PreviewState) {
        switch state {
        case .error(let error, let statement):
            liveError = mark(for: error, fallback: liveQuery.target?.range ?? NSRange(statement.range))
        case .waiting:
            break                                   // the mark stays until the answer (it moves with the text)
        case .result(let handle, let statement, _):
            liveError = nil
            // What the statement returns is what can be typed next, whatever the catalog knows.
            if snapshotIsCurrent {
                completionController.recordPreview(columns: handle.columns, target: liveQuery.target ?? .whole(statement), statement: statement, in: snapshot)
            }
        case .idle, .paused, .notPreviewable:
            liveError = nil
        }
        refreshErrorMarks()
        if isViewLoaded { showTarget() }
        delegate?.queryEditor(self, previewDidChange: state)
    }

    private func readCatalog() {
        catalogRequest += 1
        let request = catalogRequest
        guard let catalog else { return }
        Task { [weak self] in
            let snapshot = try? await catalog.snapshot()
            guard let self, request == self.catalogRequest, let snapshot else { return }
            self.completionController.catalog = CatalogIndex(snapshot)
        }
    }

    /// The tokens of the text as it is at this moment (made now if a long text's are still
    /// on their way).
    private func currentSnapshot() -> SyntaxSnapshot {
        snapshotIsCurrent ? snapshot : SyntaxSnapshot(text: textView.string, syntax: syntax)
    }

    // MARK: EditorTextViewCommands

    // MARK: navigation, renaming, the fix of an error

    /// The selections that ⌃⇧→ grew from, for ⌃⇧← (forgotten when the selection is changed otherwise).
    private var selectionSteps: [NSRange] = []
    private var lastExpanded: NSRange?

    func editorNavigate(_ move: EditorTextView.Navigation) {
        guard snapshotIsCurrent else { return NSSound.beep() }
        let selection = textView.selectedRange()
        func go(to range: NSRange) {
            textView.setSelectedRange(range)
            textView.scrollRangeToVisible(range)
        }
        switch move {
        case .definition:
            if !goToDefinition() { NSSound.beep() }
        case .matchingBracket:
            guard let pair = EditorCommands.matchingPair(at: selection.location, in: snapshot) else { return NSSound.beep() }
            // To the other one: behind a closing bracket, before an opening one.
            let near = abs(pair.0.location - selection.location) <= 1 ? pair.1 : pair.0
            go(to: NSRange(location: near.location > min(pair.0.location, pair.1.location) ? near.location + 1 : near.location, length: 0))
        case .nextStatement, .previousStatement:
            guard let start = QueryNavigation.statementStart(from: selection.location, forward: move == .nextStatement, in: snapshot) else { return NSSound.beep() }
            go(to: NSRange(location: start, length: 0))
        case .expandSelection:
            guard let wider = QueryNavigation.expanded(selection, in: snapshot) else { return NSSound.beep() }
            if lastExpanded != selection { selectionSteps = [] }
            selectionSteps.append(selection)
            lastExpanded = wider
            textView.setSelectedRange(wider)
        case .shrinkSelection:
            guard lastExpanded == selection, let back = selectionSteps.popLast(), back.location + back.length <= snapshot.length else { return NSSound.beep() }
            lastExpanded = back
            textView.setSelectedRange(back)
        }
    }

    var renamableName: String? { snapshotIsCurrent ? QueryNavigation.symbol(at: textView.selectedRange().location, in: snapshot)?.name : nil }

    @discardableResult func rename(to newName: String) -> Bool {
        guard snapshotIsCurrent, let edit = QueryNavigation.rename(at: textView.selectedRange().location, to: newName, in: snapshot) else { return false }
        completionController.dismiss()
        textView.apply(edit)
        return true
    }

    @discardableResult func goToDefinition() -> Bool {
        guard snapshotIsCurrent else { return false }
        let caret = textView.selectedRange().location
        if let symbol = QueryNavigation.symbol(at: caret, in: snapshot) {
            textView.setSelectedRange(NSRange(symbol.definition))
            textView.scrollRangeToVisible(NSRange(symbol.definition))
            return true
        }
        // A table or a view: the window shows it.
        guard let found = NameLookup.table(at: caret, in: snapshot, catalog: completionController.catalog) else { return false }
        delegate?.queryEditor(self, requestsRevealOfTable: found.table.name, schema: found.schema, database: found.database)
        return true
    }

    /// The fix for the error on the cursor's line (a run's error first), if its message has one.
    private var errorFix: (title: String, edit: TextEdit)? {
        guard snapshotIsCurrent, snapshot.length > 0 else { return nil }
        let line = source.lineRange(for: NSRange(location: min(textView.selectedRange().location, snapshot.length), length: 0))
        for mark in [runError, liveError].compactMap({ $0 }) where NSIntersectionRange(mark.range, line).length > 0 || NSLocationInRange(mark.range.location, line) {
            if let fix = ErrorFix.fix(message: mark.message, marked: mark.range, in: snapshot) { return fix }
        }
        return nil
    }
    var errorFixTitle: String? { errorFix?.title }
    /// For checks: what is said beside the line of a run's error.
    var runErrorBesideForChecks: String? { runError.map { EditorErrorMark.beside($0.message) } }
    /// For checks: where the words of the errors are (`EditorTextView.messagePlacesForChecks`).
    var errorWordsPlacesForChecks: [String] { textView.messagePlacesForChecks }

    @discardableResult func applyErrorFix() -> Bool {
        guard let fix = errorFix else { return false }
        completionController.dismiss()
        textView.apply(fix.edit)
        return true
    }
    func editorApplyErrorFix() -> Bool { applyErrorFix() }

    var autoClosesPairs = true

    func editorPairEdit(typed: String) -> TextEdit? {
        guard autoClosesPairs, snapshotIsCurrent else { return nil }
        return EditorCommands.pair(typed: typed, selection: textView.selectedRange(), in: snapshot)
    }

    func editorPairDelete() -> TextEdit? {
        guard autoClosesPairs, snapshotIsCurrent else { return nil }
        return EditorCommands.deletePair(at: textView.selectedRange().location, in: snapshot)
    }

    func editorWordRange(at character: Int) -> NSRange? {
        guard snapshotIsCurrent else { return nil }
        return EditorCommands.wordRange(at: character, in: snapshot)
    }

    func editorSelectStatement(at character: Int) -> Bool {
        guard snapshotIsCurrent, let statement = snapshot.statement(at: character) else { return false }
        hideDocumentation()
        textView.setSelectedRange(NSRange(statement.range))
        return true
    }

    @discardableResult func selectStatement() -> Bool {
        editorSelectStatement(at: textView.selectedRange().location)
    }

    /// A character that ends a word is about to be typed while a row of the list is chosen
    /// (the list was moved in): the row is taken first. True when the character is then
    /// already there (the parenthesis a function brings).
    func editorCommit(before typed: String) -> Bool {
        guard [".", ",", " ", "("].contains(typed), completionController.commitsOnPunctuation else { return false }
        acceptCompletion()
        let caret = textView.selectedRange().location
        return typed == "(" && caret > 0 && source.character(at: caret - 1) == 0x28
    }

    func editorWillType(_ inserted: String?) {
        // (Asked here, before the edit: afterwards the view has one cursor again.)
        typedWithSeveralCursors = textView.selectedRanges.count > 1
        typingTrigger = inserted.map { .typed($0) } ?? .deleted
    }

    func editorRun(_ scope: RunScope) {
        // What is about to run is put in shape first, where that is asked for.
        if autoFormat == .onRun { formatSQL(scope: scope == .all ? .all : .selectionOrStatement) }
        let snapshot = currentSnapshot()
        let statements = scope == .all ? snapshot.statements : snapshot.statements(touching: textView.selectedRange())
        completionController.dismiss()
        guard !statements.isEmpty else { return NSSound.beep() }
        delegate?.queryEditor(self, requestsRun: statements, scope: scope)
    }

    func editorToggleCompletion() {
        if completionController.isVisible { return completionController.dismiss() }
        let selection = textView.selectedRange()
        guard selection.length == 0 else { return }
        completionController.update(snapshot: currentSnapshot(), cursor: selection.location, trigger: .explicit)
    }

    func editorHandleCompletionKey(_ key: EditorTextView.CompletionKey) -> Bool {
        guard completionController.isVisible else {
            // A list that is open but has no rows: Esc ends it too, and goes on to mean more.
            if key == .dismiss { completionController.dismiss() }
            return false
        }
        switch key {
        case .up: completionController.moveSelection(by: -1)
        case .down: completionController.moveSelection(by: 1)
        case .pageUp: completionController.moveSelection(by: -(CompletionPopup.maxRows - 1))
        case .pageDown: completionController.moveSelection(by: CompletionPopup.maxRows - 1)
        case .accept: acceptCompletion()
        case .acceptWithReturn:
            // Return takes a row only from somebody who is looking at the list.
            guard completionController.acceptsReturn else {
                completionController.dismiss()
                return false
            }
            acceptCompletion()
        case .dismiss: completionController.dismissByHand()
        }
        return true
    }

    func editorDidResignFirstResponder() {
        completionController.dismiss()
        withdrawOffer()
    }

    private func acceptCompletion() {
        let selection = textView.selectedRange()
        guard let edit = completionController.accept(cursor: selection.location, in: source) else { return }
        textView.apply(edit)
    }

    /// The text was scrolled under the list: it follows its word (typing at the right edge
    /// scrolls with every character), and closes when the word leaves the visible part.
    private func completionScrolled() {
        guard completionController.isVisible, let item = completionController.selectedItem ?? completionController.items.first,
              let layout = textView.layoutManager, let container = textView.textContainer else { return }
        let length = textView.textStorage?.length ?? 0
        let glyphs = layout.glyphRange(forCharacterRange: NSRange(location: max(0, min(item.replaceStart, length)), length: 0), actualCharacterRange: nil)
        var place = layout.boundingRect(forGlyphRange: glyphs, in: container)
        place.origin.x += textView.textContainerOrigin.x
        place.origin.y += textView.textContainerOrigin.y
        place.size.width = max(place.width, 1)
        if textView.visibleRect.intersects(place) { showCompletion() } else { completionController.dismiss() }
    }

    /// The list follows its controller: shown under the start of the word, or hidden.
    private func showCompletion() {
        if completionController.isVisible != completionWasVisible {
            completionWasVisible = completionController.isVisible
            refreshErrorMarks()
        }
        guard completionController.isVisible, let first = completionController.items.first else { return popup.hide() }
        let start = completionController.selectedItem?.replaceStart ?? first.replaceStart
        popup.show(items: completionController.items, selected: completionController.selectedIndex, anchor: anchorRect(at: start), in: view.window)
    }

    /// The rectangle of the character position on the screen (in the window when it is not
    /// on a screen, as when the views are drawn into a picture).
    func anchorRect(at location: Int) -> NSRect {
        let length = textView.textStorage?.length ?? 0
        let rect = textView.firstRect(forCharacterRange: NSRange(location: max(0, min(location, length)), length: 0), actualRange: nil)
        return rect
    }

    /// For drawing the list into a picture: its content view and where it is on the screen.
    var completionPopupForSnapshot: (view: NSView, frame: NSRect)? {
        completionController.isVisible ? (popup.contentView, popup.frame) : nil
    }
}
