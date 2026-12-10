// One conversation of the Ask surface of a database window (the surface shows the selected
// one of its tabs: AskAreaViewController.swift): the conversation, and under it one input. Nothing
// else: what is empty is not there (no trace without steps, no sources without citations,
// no progress line while nothing runs). Without a model it says what a model is for and
// offers the one for this Mac; the SQL editor stays one click away in the mode switch.
import AppKit
import AppViews
import Assistant
import DuckDBEngine
import Workbench

/// The input: Return (and ⌘↩) sends, ⇧↩ and ⌥↩ make a new line, Esc cancels a run.
@MainActor
final class AskInputView: NSTextView {
    var onSend: () -> Void = {}
    var onCancel: () -> Void = {}
    var placeholder = "" { didSet { needsDisplay = true } }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.shift, .option, .command, .control])
        if event.keyCode == 36 || event.keyCode == 76, !hasMarkedText() {
            if flags.isEmpty || flags == .command { onSend(); return }
            if flags == .shift || flags == .option { insertNewlineIgnoringFieldEditor(nil); return }
        }
        if event.keyCode == 53 { onCancel(); return }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // ⌘↩ arrives here first when a menu item has it (Run Statement, in the SQL editor's menu).
        if window?.firstResponder === self, event.keyCode == 36, event.modifierFlags.intersection([.shift, .option, .command, .control]) == .command {
            onSend()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty else { return }
        let attributes: [NSAttributedString.Key: Any] = [.font: font ?? .systemFont(ofSize: AskTheme.textSize), .foregroundColor: NSColor.placeholderTextColor]
        placeholder.draw(at: NSPoint(x: textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0), y: textContainerInset.height), withAttributes: attributes)
    }
}

/// Takes files and folders that are dropped anywhere on the conversation.
@MainActor
final class AskDropView: NSView {
    var onDrop: ([URL]) -> Bool = { _ in false }
    var onHover: (Bool) -> Void = { _ in }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError() }

    private func files(_ info: NSDraggingInfo) -> [URL] {
        // Whatever is a file or a folder: what cannot be read as data is said to be what it is.
        (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []).filter { FileManager.default.fileExists(atPath: $0.path) }
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let can = !files(sender).isEmpty
        onHover(can)
        return can ? .copy : []
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { onHover(false) }
    override func draggingEnded(_ sender: NSDraggingInfo) { onHover(false) }

    /// While something that can be dropped is over the conversation: the standard ring of a drop target, around all of it.
    var isTarget = false { didSet { if isTarget != oldValue { needsDisplay = true; ring.isHidden = !isTarget } } }
    private lazy var ring: NSView = {
        let ring = DropRingView()
        ring.translatesAutoresizingMaskIntoConstraints = false
        ring.isHidden = true
        addSubview(ring, positioned: .above, relativeTo: nil)
        ring.pin(to: self)
        return ring
    }()
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onHover(false)
        return onDrop(files(sender))
    }
}

/// The ring of a drop target, in the accent colour, with a light wash; it takes no clicks.
@MainActor
final class DropRingView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 5), xRadius: 10, yRadius: 10)
        NSColor.controlAccentColor.withAlphaComponent(0.07).setFill()
        path.fill()
        NSColor.controlAccentColor.setStroke()
        path.lineWidth = 3
        path.stroke()
    }
}

@MainActor
final class AskViewController: NSViewController, NSTextViewDelegate {
    static let suggestions = ["What is in here?", "Anything odd in this data?", "How do these tables relate?", "How do I read a CSV file that uses semicolons?"]

    private let model: DatabaseWindowModel
    let conversation: AskConversationModel
    private let services: AskServices
    private var logObserver: NSObjectProtocol?
    /// What was opened recently changes while the start page shows (a file opened in another window, Clear Menu): its cards follow.
    private var recentsObserver: NSObjectProtocol?
    private let syntax: SQLSyntax
    private let actions = AskActions()
    /// "Open in SQL Editor": the window shows the editor with the new tab.
    var onOpenInEditor: (String) -> Void = { _ in }
    var onShowModels: () -> Void = {}
    /// "New Conversation": a new tab beside this one (⌘T).
    var onNewConversation: () -> Void = {}
    /// "Open…" on the start page: the app's one Open panel, for files, folders and databases.
    var onOpen: () -> Void = {}
    /// For the start page (AskStartPage.swift): the paths of what was opened recently, newest first, and opening one of them again.
    var recentPaths: () -> [String] = { [] }
    var onOpenRecent: (String) -> Void = { _ in }
    /// The sample that comes with the app, when it does (pictures put their own here).
    var sample: AskSample? = AskSample.penguins(resources: Bundle.main.resourceURL)
    private(set) var startPage: AskStartPageView?
    private var emptyWidth: NSLayoutConstraint!
    /// What the start page shows of the recent paths: what each is, found out off the main
    /// thread (a look at the file), for the paths it was found out for.
    private var recents: [RecentItem] = []
    private var recentsOf: [String]?
    private var recentsTask: Task<Void, Never>?
    /// The start page scrolls when the window is too small for it: nothing of it is cut off.
    private let emptyScroll = NSScrollView()
    private let emptyDocument = AskFlippedView()

    private let scroll = NSScrollView()
    private let document = AskFlippedView()
    private let column = AskTurnColumn(spacing: 30)
    private var turnViews: [UUID: AskTurnView] = [:]
    private let empty = AskTheme.stack(spacing: 14, alignment: .centerX)
    private let setupBox = AskTheme.stack(spacing: 10, alignment: .centerX)
    private let bottom = AskTheme.stack(spacing: 8)
    private let subjectRow = AskTheme.stack(vertical: false, spacing: 6, alignment: .centerY)
    /// What was sent while a turn runs and waits to be the next one (AskQueueView.swift): over the progress line.
    private let queueView = AskQueueView()
    /// The progress line: what is being done, shown as going on (AppViews/WorkingLineView.swift), and Cancel.
    /// Directly over the input, under the queue.
    private let progressRow = AskTheme.stack(vertical: false, spacing: 8, alignment: .centerY)
    private let workingLine = WorkingLineView()
    private let editingRow = AskTheme.stack(vertical: false, spacing: 8, alignment: .centerY)
    private let inputCard = CardView()
    let input = AskInputView()
    private let inputScroll = NSScrollView()
    private var inputHeight: NSLayoutConstraint!
    private lazy var sendButton: NSButton = {
        let button = NSButton(image: WorkbenchTheme.symbol("arrow.up.circle.fill", "Ask", size: 22), target: self, action: #selector(send(_:)))
        button.isBordered = false
        button.toolTip = "Ask (Return)"
        return button
    }()
    private let footRow = AskTheme.stack(vertical: false, spacing: 8, alignment: .centerY)
    private lazy var modelButton = AskTheme.smallButton("", target: self, action: #selector(showModels(_:)))
    private lazy var newButton = AskTheme.smallButton("New Conversation", symbol: "plus.bubble", target: self, action: #selector(newConversation(_:)))
    private var editing: AskTurn?
    private var citationPopover: NSPopover?
    /// Whether an answer that arrives is followed to its end: not while the person has scrolled away from it.
    private var following = EndFollowing()
    private var followsEnd: Bool {
        get { following.follows }
        set { if newValue { following.followAgain() } }
    }
    private var scrollsItself = false
    private var scrollObserver: NSObjectProtocol?
    private var setupToken: UUID?
    private var emptyKey = ""
    private var offerView: ModelOfferView?

    init(model: DatabaseWindowModel, conversation: AskConversationModel, services: AskServices, syntax: SQLSyntax) {
        self.model = model
        self.conversation = conversation
        self.services = services
        self.syntax = syntax
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The conversation's tab was closed: nothing reaches this view any more.
    func retire() {
        if let setupToken { services.setup?.stopObserving(setupToken) }
        setupToken = nil
        if let logObserver { NotificationCenter.default.removeObserver(logObserver) }
        logObserver = nil
        if let recentsObserver { NotificationCenter.default.removeObserver(recentsObserver) }
        recentsObserver = nil
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
        scrollObserver = nil
        citationPopover?.close()
    }

    override func loadView() {
        let root = AskDropView()
        root.onDrop = { [weak self] urls in
            guard let self else { return false }
            return self.dropped(urls)
        }
        root.onHover = { [weak root, weak self] over in
            root?.isTarget = over
            self?.startPage?.isDropTarget = over
        }

        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        document.addSubview(column)
        root.addSubview(scroll)

        bottom.edgeInsets = NSEdgeInsets(top: 8, left: 0, bottom: 12, right: 0)
        root.addSubview(bottom)
        emptyScroll.drawsBackground = false
        emptyScroll.automaticallyAdjustsContentInsets = false
        emptyScroll.hasVerticalScroller = true
        emptyScroll.autohidesScrollers = true
        emptyScroll.translatesAutoresizingMaskIntoConstraints = false
        emptyDocument.translatesAutoresizingMaskIntoConstraints = false
        emptyScroll.documentView = emptyDocument
        emptyDocument.addSubview(empty)
        root.addSubview(emptyScroll)

        // The input: a text view that grows with what is typed, up to a few lines.
        input.isRichText = false
        input.font = .systemFont(ofSize: AskTheme.textSize)
        input.textContainerInset = NSSize(width: 6, height: 7)
        input.drawsBackground = false
        input.placeholder = "Ask about your data"
        input.isAutomaticQuoteSubstitutionEnabled = false
        input.isAutomaticDashSubstitutionEnabled = false
        input.allowsUndo = true
        input.delegate = self
        input.onSend = { [weak self] in self?.send(nil) }
        input.onCancel = { [weak self] in self?.cancel(nil) }
        input.isVerticallyResizable = true
        input.autoresizingMask = [.width]
        input.textContainer?.widthTracksTextView = true
        input.setAccessibilityLabel("Ask about your data")
        inputScroll.documentView = input
        inputScroll.drawsBackground = false
        inputScroll.hasVerticalScroller = false
        inputScroll.translatesAutoresizingMaskIntoConstraints = false
        sendButton.translatesAutoresizingMaskIntoConstraints = false
        inputCard.addSubview(inputScroll)
        inputCard.addSubview(sendButton)
        inputHeight = inputScroll.heightAnchor.constraint(equalToConstant: 32)

        let cancelButton = AskTheme.smallButton("Cancel", target: self, action: #selector(cancel(_:)))
        cancelButton.toolTip = "Stop (Esc)"
        for view in [workingLine, cancelButton] as [NSView] { progressRow.addArrangedSubview(view) }
        let editingLabel = WorkbenchTheme.label("Asking again replaces this answer and the ones after it.", size: 12, color: .secondaryLabelColor)
        editingRow.addArrangedSubview(editingLabel)
        editingRow.addArrangedSubview(AskTheme.smallButton("Keep as It Is", target: self, action: #selector(stopEditing(_:))))
        modelButton.isBordered = false
        modelButton.contentTintColor = .secondaryLabelColor
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        for view in [modelButton, spacer, newButton] as [NSView] { footRow.addArrangedSubview(view) }
        queueView.onRemove = { [weak self] id in self?.conversation.removeQueued(id) }
        queueView.onSend = { [weak self] in self?.conversation.sendQueued() }
        // From the top: what the conversation is about, what waits to be sent, the progress line, the input.
        for view in [subjectRow, queueView, progressRow, editingRow, inputCard, footRow] as [NSView] { bottom.addArrangedSubview(view) }
        for view in [queueView, inputCard, footRow] as [NSView] { view.widthAnchor.constraint(equalTo: bottom.widthAnchor).isActive = true }

        emptyWidth = empty.widthAnchor.constraint(lessThanOrEqualToConstant: 560)
        let emptyFits = emptyDocument.heightAnchor.constraint(equalTo: emptyScroll.contentView.heightAnchor)
        emptyFits.priority = .init(200)
        let emptyMiddle = empty.centerYAnchor.constraint(equalTo: emptyDocument.centerYAnchor, constant: 6)
        emptyMiddle.priority = .init(250)
        // (A wish that never moves the window's edge: weaker than what holds a window at its size, so that a
        // window narrower than the column stays as narrow as it was made, also when it comes back.)
        let wish = NSLayoutConstraint.Priority(NSLayoutConstraint.Priority.windowSizeStayPut.rawValue - 10)
        let width = bottom.widthAnchor.constraint(equalToConstant: AskTheme.columnWidth)
        width.priority = wish
        let columnWidth = column.widthAnchor.constraint(equalToConstant: AskTheme.columnWidth)
        columnWidth.priority = wish
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: root.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottom.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            column.topAnchor.constraint(equalTo: document.topAnchor, constant: 24),
            column.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -20),
            column.centerXAnchor.constraint(equalTo: document.centerXAnchor),
            column.widthAnchor.constraint(lessThanOrEqualTo: document.widthAnchor, constant: -48),
            columnWidth,
            bottom.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            bottom.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            bottom.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -48),
            width,
            inputScroll.leadingAnchor.constraint(equalTo: inputCard.leadingAnchor, constant: 6),
            inputScroll.topAnchor.constraint(equalTo: inputCard.topAnchor, constant: 3),
            inputScroll.bottomAnchor.constraint(equalTo: inputCard.bottomAnchor, constant: -3),
            inputScroll.trailingAnchor.constraint(equalTo: sendButton.leadingAnchor, constant: -4),
            sendButton.trailingAnchor.constraint(equalTo: inputCard.trailingAnchor, constant: -8),
            sendButton.bottomAnchor.constraint(equalTo: inputCard.bottomAnchor, constant: -7),
            sendButton.widthAnchor.constraint(equalToConstant: 24),
            inputHeight,
            emptyScroll.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            emptyScroll.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            emptyScroll.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            emptyScroll.bottomAnchor.constraint(equalTo: scroll.bottomAnchor),
            emptyDocument.leadingAnchor.constraint(equalTo: emptyScroll.contentView.leadingAnchor),
            emptyDocument.trailingAnchor.constraint(equalTo: emptyScroll.contentView.trailingAnchor),
            emptyDocument.topAnchor.constraint(equalTo: emptyScroll.contentView.topAnchor),
            // In the middle while there is room; from the top, and scrolling, when there is not.
            emptyDocument.heightAnchor.constraint(greaterThanOrEqualTo: emptyScroll.contentView.heightAnchor),
            emptyFits,
            empty.centerXAnchor.constraint(equalTo: emptyDocument.centerXAnchor),
            empty.topAnchor.constraint(greaterThanOrEqualTo: emptyDocument.topAnchor, constant: 14),
            empty.bottomAnchor.constraint(lessThanOrEqualTo: emptyDocument.bottomAnchor, constant: -10),
            emptyMiddle,
            emptyWidth,
            empty.widthAnchor.constraint(lessThanOrEqualTo: emptyDocument.widthAnchor, constant: -48),
        ])
        view = root

        actions.syntax = syntax
        actions.slot = { [weak self] in self?.conversation.slot(for: $0) }
        actions.toggleTrace = { [weak self] id in
            guard let self, let turn = self.conversation.turns.first(where: { $0.id == id }) else { return }
            self.conversation.setTraceExpanded(!turn.showsLog(hiddenBySetting: self.services.settings.hidesQueryLog), for: id)
        }
        actions.setAttemptsShown = { [weak self] shown, id in self?.conversation.setAttemptsShown(shown, for: id) }
        actions.setRowsOpen = { [weak self] open, step, id in self?.conversation.setRowsOpen(open, ofStep: step, in: id) }
        actions.setStatementShown = { [weak self] shown, place, id in self?.conversation.setStatementShown(shown, of: place, in: id) }
        actions.setChart = { [weak self] chart, id in self?.conversation.setChart(chart, for: id) }
        actions.hidesLog = { [weak self] in self?.services.settings.hidesQueryLog ?? false }
        logObserver = NotificationCenter.default.addObserver(forName: AskSettings.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                for turn in self.conversation.turns { self.turnViews[turn.id]?.update(turn, force: true) }
            }
        }
        recentsObserver = NotificationCenter.default.addObserver(forName: WorkbenchSettings.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                // (Only when the list is another one and the start page is what shows: the page is built again then.)
                guard let self, self.startPage != nil, self.recentPaths() != self.recentsOf else { return }
                self.reviewState()
            }
        }
        actions.askSuggestion = { [weak self] text, turn in
            guard let self, !self.conversation.isRunning else { return }
            self.conversation.askSuggestion(text, of: turn)
        }
        actions.edit = { [weak self] turn in self?.beginEditing(turn) }
        // The statement as Ask showed it, when that is the same statement token for token (Copy stays as written).
        actions.openInEditor = { [weak self] sql in
            guard let self else { return }
            self.onOpenInEditor(AskSQLDisplay.shared.textForEditor(sql, syntax: self.syntax))
        }
        actions.runProposal = { [weak self] id in Task { await self?.conversation.runProposal(id) } }
        actions.dismissProposal = { [weak self] id in self?.conversation.dismissProposal(id) }
        actions.rerun = { [weak self] id in Task { await self?.conversation.rerun(id) } }
        actions.showModels = { [weak self] in self?.onShowModels() }
        actions.showCitation = { [weak self] citation, view in self?.show(citation, from: view) }

        conversation.onChange = { [weak self] change in self?.changed(change) }
        // (The grids of the turns in the window, for a conversation that is written, closed or left while they are there.)
        conversation.liveGrids = { [weak self] in self?.turnViews.mapValues(\.gridStates) ?? [:] }
        // Turns above what shows that turn out higher or lower than they were taken to be: what shows stays what it is.
        column.onChangeAbove = { [weak self] change in
            guard let self else { return }
            let before = self.scrollsItself
            self.scrollsItself = true
            self.scroll.contentView.scroll(to: NSPoint(x: 0, y: self.scroll.contentView.bounds.origin.y + change))
            self.scroll.reflectScrolledClipView(self.scroll.contentView)
            self.scrollsItself = before
        }
        column.onBring = { [weak self] frame in
            guard let self else { return }
            self.scroll { frame.minY + self.column.frame.minY - self.scroll.contentInsets.top }
        }
        scroll.contentView.postsBoundsChangedNotifications = true
        scrollObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let furthest = max(0, self.document.frame.height - self.scroll.contentView.bounds.height + self.scroll.contentInsets.bottom)
                self.following.scrolled(to: self.scroll.contentView.bounds.origin.y, furthest: furthest, byItself: self.scrollsItself)
                // (Other turns are near what shows now: the column sees to their views.)
                self.column.needsLayout = true
            }
        }
        setupToken = services.setup?.observe { [weak self] in self?.reviewState() }
        input.string = conversation.draft
        rebuild()
        reviewState()
    }

    // MARK: what is on screen

    private func changed(_ change: AskConversationModel.Change) {
        switch change {
        case .turns: rebuild()
        case .turn(let id):
            guard let turn = conversation.turns.first(where: { $0.id == id }) else { return }
            // (The model that was chosen is not there, its file was taken away while the app ran, say: the list of
            // models is read again, so that it says what is there and offers what can be done.)
            if turn.state == .failed, turn.failureKind == "noModel", missedModel.insert(id).inserted, let setup = services.setup {
                Task { await setup.reload() }
            }
            // An answer arrives in hundreds of pieces a second, and laying it out takes longer the longer it is:
            // while it runs it is laid out a few times a second, and what ends a run at once.
            switch pacers[id, default: UpdatePacer()].change(at: ProcessInfo.processInfo.systemUptime, urgent: turn.state != .running) {
            case .now: show(id)
            case .after(let delay): DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.showIfWaiting(id) }
            case .waiting: break
            }
        case .subjects: chipDetails.keep(only: [])      // (what the conversation is about has changed, or was unpacked: looked at anew)
        case .progress, .queue: break
        }
        reviewState()
    }

    private var pacers: [UUID: UpdatePacer] = [:]
    /// The turns that failed for want of a model and for which the list of models was read again.
    private var missedModel: Set<UUID> = []
    /// The rows each turn's results had when the turns were last gone through (rows that come back change no turn).
    private var rowsAtRebuild: [UUID: [ObjectIdentifier?]] = [:]

    /// The turn as it is now, laid out.
    private func show(_ id: UUID) {
        guard let turn = conversation.turns.first(where: { $0.id == id }), let view = turnViews[id] else { pacers[id] = nil; return }
        let began = ProcessInfo.processInfo.systemUptime
        view.update(turn)
        if followsEnd { scrollToEnd() }
        pacers[id, default: UpdatePacer()].done(began: began, cost: ProcessInfo.processInfo.systemUptime - began)
        if turn.state != .running { pacers[id] = nil }
    }

    private func showIfWaiting(_ id: UUID) {
        guard pacers[id]?.isWaiting == true else { return }
        show(id)
        reviewState()
    }

    /// The turns there are, in their order. A turn that is still there keeps its place, and its view (if it has
    /// one: only the turns in and near what shows do) takes what has changed of it; a turn that is new gets a
    /// place, and a view when the column asks for one. (Every question is such a change: laying all turns out
    /// again made a question in a long conversation take longer the longer the conversation was.)
    private func rebuild() {
        pacers = [:]
        let turns = conversation.turns
        let stays = AskTurnOrder.kept(shown: placed, now: turns.map(\.id))
        column.removeTurns(from: stays)
        placed.removeSubrange(stays...)
        for (index, turn) in turns.enumerated() {
            let id = turn.id
            let rows = turn.dataBlocks.map { conversation.slot(for: $0.id).map(ObjectIdentifier.init) }
            defer { rowsAtRebuild[id] = rows }
            if index < stays {
                // (A turn that is as its view has it, with the rows it had, is left alone: its view is not laid out again.)
                if let existing = turnViews[id], existing.turn != turn || rowsAtRebuild[id] != rows { existing.update(turn) }
                continue
            }
            placed.append(id)
            column.append(make: { [weak self] in
                guard let self, let turn = self.conversation.turns.first(where: { $0.id == id }) else { return NSView() }
                let view = AskTurnView(turn, actions: self.actions)
                self.turnViews[id] = view
                return view
            }, letGo: { [weak self] view in
                // (How its grids were left goes to the turn: the views that are made when it comes back begin there.)
                if let view = view as? AskTurnView { self?.conversation.keepGrids(view.gridStates, of: id) }
                if self?.turnViews[id] === view { self?.turnViews[id] = nil }
            }, summary: { [weak self] in
                self?.conversation.turns.first { $0.id == id }?.question ?? ""
            })
        }
        let there = Set(placed)
        rowsAtRebuild = rowsAtRebuild.filter { there.contains($0.key) }
        followsEnd = true
        scrollToEnd()
    }

    /// The turns that have a place in the column, in their order.
    private var placed: [UUID] = []

    func turnView(_ id: UUID) -> AskTurnView? {
        showIfWaiting(id)
        return turnViews[id]
    }

    /// Scrolls with `place` until the conversation is where that puts it: the turns that come into sight are
    /// laid out then, and may be higher or lower than they were taken to be.
    private func scroll(to place: () -> CGFloat) {
        scrollsItself = true
        defer { scrollsItself = false }
        for _ in 0..<6 {
            view.layoutSubtreeIfNeeded()
            let height = document.frame.height
            scroll.contentView.scroll(to: NSPoint(x: 0, y: place()))
            scroll.reflectScrolledClipView(scroll.contentView)
            column.needsLayout = true
            view.layoutSubtreeIfNeeded()
            if document.frame.height == height { break }
        }
    }

    private func scrollToEnd() {
        scroll {
            let visible = scroll.contentView.bounds.height
            let y = max(0, document.frame.height - visible + scroll.contentInsets.bottom)
            return y - (y > 0 ? 0 : scroll.contentInsets.top)
        }
    }

    /// For checks: how far down the conversation is scrolled, how far it can be, and a scroll as the person's wheel makes it.
    var scrollOffsetForChecks: CGFloat { scroll.contentView.bounds.origin.y }
    var furthestScrollOffsetForChecks: CGFloat { max(-scroll.contentInsets.top, document.frame.height - scroll.contentView.bounds.height + scroll.contentInsets.bottom) }
    var turnsInTheWindowForChecks: Int { column.installedCount }
    /// For checks: which turn stands at the top of what shows (counted from the first), where the turns stand in the
    /// conversation, a scroll that puts a turn's start at the top, and the column that holds them.
    var topTurnForChecks: Int? { column.index(at: scroll.contentView.bounds.origin.y + scroll.contentInsets.top - column.frame.minY) }
    var turnFramesForChecks: [NSRect] { column.frames }
    func scrollForChecks(toTurn index: Int) {
        guard column.frames.indices.contains(index) else { return }
        scrollForChecks(to: column.frames[index].minY + column.frame.minY - scroll.contentInsets.top)
    }
    var columnForChecks: NSView { column }
    func scrollForChecks(to y: CGFloat) {
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    /// For pictures: the start of the newest turn at the top of the view.
    /// For pictures: the end of the conversation in sight.
    func scrollToEndForShots() {
        scroll { max(-scroll.contentInsets.top, document.frame.height - scroll.contentView.bounds.height) }
    }

    func scrollToLastTurn() {
        view.layoutSubtreeIfNeeded()
        guard column.count > 0 else { return }
        scroll {
            let top = (column.frames.last?.minY ?? 0) + column.frame.minY - 24 - scroll.contentInsets.top
            let most = max(-scroll.contentInsets.top, document.frame.height - scroll.contentView.bounds.height)
            return min(max(-scroll.contentInsets.top, top), most)
        }
    }

    /// What the chips say, kept for a moment: this runs with every key that is typed.
    private let chipDetails = AskChipDetails()

    /// Everything that depends on whether there is a model, a conversation, a run.
    private func reviewState() {
        guard isViewLoaded else { return }
        let setup = services.setup
        let ready = setup?.activeModel
        let hasTurns = !conversation.turns.isEmpty
        scroll.isHidden = !hasTurns
        emptyScroll.isHidden = hasTurns
        if !hasTurns { fillEmptyState(ready: ready != nil) } else { emptyKey = "" }

        // The files that were added, as chips over the input.
        for view in subjectRow.arrangedSubviews { subjectRow.removeArrangedSubview(view); view.removeFromSuperview() }
        // What the conversation is about: its name, kind and size (a click shows it in the Finder), and an x that takes it away.
        chipDetails.keep(only: conversation.subjects)
        for (index, subject) in conversation.subjects.enumerated() {
            let detail = chipDetails.detail(of: subject)
            let chip = AskTheme.smallButton("\(subject.name)  ·  \(detail)", symbol: detail == "not found" ? "questionmark.folder" : subject.isFolder ? "folder" : "doc", target: self, action: #selector(revealSubject(_:)))
            chip.tag = index
            chip.toolTip = detail == "not found" ? "\(subject.path) is not there any more" : subject.path + " — click to show it in the Finder"
            if detail == "not found" { chip.contentTintColor = .systemOrange }
            let remove = NSButton(image: WorkbenchTheme.symbol("xmark", "Remove", size: 8.5, weight: .semibold), target: self, action: #selector(removeSubject(_:)))
            remove.isBordered = false
            remove.contentTintColor = .tertiaryLabelColor
            remove.tag = index
            remove.toolTip = "No longer ask about \(subject.name)"
            remove.setAccessibilityLabel("Remove \(subject.name)")
            let pair = AskTheme.stack([chip, remove], vertical: false, spacing: 2, alignment: .centerY)
            subjectRow.addArrangedSubview(pair)
        }
        subjectRow.isHidden = conversation.subjects.isEmpty

        let running = conversation.isRunning
        // What waits to be sent (texts and drops, in order), over the progress line.
        queueView.show(conversation.queue, held: conversation.queueWaitsForThePerson, canSend: !running)
        progressRow.isHidden = !running
        // Nothing moves once the turn has ended (nil), nor while the row or the window cannot be seen.
        workingLine.show(running ? conversation.progressText ?? "" : nil)
        editingRow.isHidden = editing == nil || running
        inputCard.isHidden = ready == nil
        footRow.isHidden = ready == nil
        input.isEditable = ready != nil
        // While it works, what is sent waits (the queue); with nothing typed and nothing running, Return sends what waits.
        let typed = !input.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        sendButton.isEnabled = typed || (!running && !conversation.queue.isEmpty)
        sendButton.toolTip = running ? "Send when \(AppName.display) is ready (Return)" : "Ask (Return)"
        sendButton.contentTintColor = sendButton.isEnabled ? .controlAccentColor : .tertiaryLabelColor
        modelButton.title = ready.map { "\($0.name) · on this Mac" } ?? ""
        modelButton.toolTip = "Models…"
        // (Also while it works: the new conversation is another tab, and this one goes on.)
        newButton.isHidden = !hasTurns
        newButton.toolTip = "New Conversation (⌘T)"
        bottom.isHidden = ready == nil && !hasTurns
    }

    private func fillEmptyState(ready: Bool) {
        // Built once per state: a download's progress only moves the bar that is there.
        if ready { lookAtRecents() }
        let key = "\(ready)-\(model.hasTables || !conversation.subjects.isEmpty)" + (ready ? "|" + recents.map(\.path).joined(separator: ":") + "|" + (sample?.title ?? "") : "")
        if key == emptyKey {
            offerView?.refresh()
            return
        }
        emptyKey = key
        offerView = nil
        startPage = nil
        emptyWidth.constant = ready ? 720 : 560
        for view in empty.arrangedSubviews { empty.removeArrangedSubview(view); view.removeFromSuperview() }
        if ready {
            // The start page (AskStartPage.swift): where files go, with Open…; the suggestions; what was opened recently.
            let hasData = model.hasTables || !conversation.subjects.isEmpty
            let page = AskStartPageView(hasData: hasData, recents: recents, sample: sample,
                                        suggestions: hasData ? Array(Self.suggestions.prefix(3)) : [Self.suggestions[3], "What changed in DuckDB 2.0?"],
                                        appName: AppName.display)
            page.onSuggest = { [weak self] text in
                self?.input.string = text
                self?.send(nil)
            }
            page.onOpen = { [weak self] in self?.onOpen() }
            page.onOpenRecent = { [weak self] path in self?.onOpenRecent(path) }
            page.onSample = { [weak self] sample in self?.trySample(sample) }
            page.isDropTarget = (view as? AskDropView)?.isTarget ?? false
            startPage = page
            fittedRoom = -1
            empty.addArrangedSubview(page)
            view.needsLayout = true
        } else {
            empty.addArrangedSubview(WorkbenchTheme.label("\(AppName.display) answers questions about your data", size: 22, weight: .semibold))
            let subtitle = AskTheme.label(AskTheme.attributed([.text("It uses a model that runs on this Mac. Your data and your questions never leave it. Without a model, the SQL editor and the terminal work as always.")],
                                                              color: .secondaryLabelColor), selectable: false)
            subtitle.alignment = .center
            empty.addArrangedSubview(subtitle)
            empty.setCustomSpacing(20, after: subtitle)
            if let setup = services.setup {
                let box = ModelOfferView(setup: setup, showAll: { [weak self] in self?.onShowModels() })
                offerView = box
                empty.addArrangedSubview(box)
                box.widthAnchor.constraint(equalTo: empty.widthAnchor).isActive = true
            }
        }
    }

    // MARK: actions

    /// What each of the recent paths is (a database by its first bytes, a folder, a file) is
    /// found out off the main thread; the page is built again when that is known. Asked for
    /// again only when the paths have changed.
    private func lookAtRecents() {
        let paths = recentPaths()
        guard paths != recentsOf else { return }
        recentsOf = paths
        recentsTask?.cancel()
        guard !paths.isEmpty else { recents = []; return }
        let home = conversation.homeDirectory
        recentsTask = Task { [weak self] in
            let items = await Task.detached(priority: .userInitiated) { RecentList.items(for: paths, homeDirectory: home, limit: 4) }.value
            guard !Task.isCancelled, let self, self.recentsOf == paths, items != self.recents else { return }
            self.recents = items
            self.reviewState()
        }
    }

    /// "Try it with …" on the start page: the sample's files are looked into, as files that were dropped are.
    private func trySample(_ sample: AskSample) {
        guard conversation.assistant != nil, editing == nil else { return }
        conversation.trySample(sample)
        view.window?.makeFirstResponder(input)
        reviewState()
    }

    @objc private func showModels(_ sender: Any?) { onShowModels() }

    @objc private func removeSubject(_ sender: NSButton) {
        guard conversation.subjects.indices.contains(sender.tag) else { return }
        conversation.removeSubject(conversation.subjects[sender.tag])
    }

    /// Files or a folder were dropped on the conversation (or opened with the app while it is in front): they are
    /// looked at at once. A question that is typed and not sent is asked about them, and leaves the field.
    @discardableResult
    func dropped(_ urls: [URL]) -> Bool {
        let files = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !files.isEmpty, conversation.assistant != nil, editing == nil else { return false }
        let typed = input.string.trimmingCharacters(in: .whitespacesAndNewlines)
        conversation.investigate(files, question: typed.isEmpty ? nil : typed)
        if !typed.isEmpty {
            input.string = ""
            textDidChange(Notification(name: NSText.didChangeNotification))
        }
        view.window?.makeFirstResponder(input)
        reviewState()
        return true
    }

    /// For pictures and checks: the lines of what waits to be sent, and whether "Send" is offered.
    var queueRowCountForShots: Int { queueView.rowCountForShots }
    var queueOffersSendForShots: Bool { queueView.offersSendForShots }

    /// For pictures: the conversation as a drop target.
    func showDropTargetForShots(_ shows: Bool) {
        (view as? AskDropView)?.isTarget = shows
        startPage?.isDropTarget = shows
    }
    /// For pictures and checks: the start page is built again, with these recent items as they are (nothing is looked at).
    func showRecentsForShots(_ items: [RecentItem]) {
        recentPaths = { items.map(\.path) }
        recentsOf = items.map(\.path)
        recentsTask?.cancel()
        recents = items
        emptyKey = "?"
        reviewState()
    }
    /// For checks: how much of the start page is outside what can be seen without scrolling (0: all of it is in sight).
    var startPageOverflowForShots: CGFloat {
        view.layoutSubtreeIfNeeded()
        fitStartPage()
        view.layoutSubtreeIfNeeded()
        guard let page = startPage else { return 0 }
        let frame = page.convert(page.bounds, to: emptyScroll), seen = emptyScroll.bounds
        return max(0, frame.maxY - seen.maxY) + max(0, seen.minY - frame.minY) + max(0, frame.maxX - seen.maxX) + max(0, seen.minX - frame.minX)
    }

    /// The start page is as much of itself as the window has room for (AskStartPageView.fit).
    private func fitStartPage() {
        guard let page = startPage, !emptyScroll.isHidden else { return }
        let room = emptyScroll.contentView.bounds.height - 24
        guard room > 0, room != fittedRoom else { return }
        fittedRoom = room
        page.fit(height: room)
    }
    private var fittedRoom: CGFloat = -1

    override func viewDidLayout() {
        super.viewDidLayout()
        fitStartPage()
    }

    @objc private func revealSubject(_ sender: NSButton) {
        guard conversation.subjects.indices.contains(sender.tag) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: conversation.subjects[sender.tag].path)])
    }

    @objc func send(_ sender: Any?) {
        let text = input.string
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            // Nothing typed: what waits unsent (after a Stop, after a relaunch) is asked now.
            conversation.sendQueued()
            return
        }
        // While a turn runs the text waits in the queue and is part of the next turn (Workbench: AskQueue.swift).
        if let editing, !conversation.isRunning { conversation.reask(editing.id, text) } else { conversation.ask(text) }
        editing = nil
        input.string = ""
        textDidChange(Notification(name: NSText.didChangeNotification))
    }

    @objc func cancel(_ sender: Any?) {
        if conversation.isRunning { conversation.cancel() } else if editing != nil { stopEditing(nil) }
    }

    @objc private func newConversation(_ sender: Any?) {
        onNewConversation()
    }

    private func beginEditing(_ turn: AskTurn) {
        guard !conversation.isRunning else { return }
        editing = turn
        input.string = turn.question
        textDidChange(Notification(name: NSText.didChangeNotification))
        view.window?.makeFirstResponder(input)
        reviewState()
    }

    @objc private func stopEditing(_ sender: Any?) {
        editing = nil
        input.string = ""
        textDidChange(Notification(name: NSText.didChangeNotification))
    }

    func textDidChange(_ notification: Notification) {
        if editing == nil { conversation.draft = input.string }
        if let container = input.textContainer, let manager = input.layoutManager {
            manager.ensureLayout(for: container)
            inputHeight.constant = min(150, max(32, manager.usedRect(for: container).height + 14))
        }
        input.needsDisplay = true
        reviewState()
    }

    func focus() {
        if services.setup?.activeModel != nil { view.window?.makeFirstResponder(input) }
    }

    /// A passage of the documentation, natively: its heading, its text, where it is from.
    private func show(_ citation: AskCitation, from anchor: NSView) {
        Task { [weak self] in
            guard let self, let passage = await self.services.knowledge?.read(citation.id) else { return }
            let info = await self.services.knowledge?.info()
            let title = WorkbenchTheme.label(passage.heading, size: 13, weight: .semibold)
            let prose = ProseView(syntax: self.syntax)
            prose.show(AnswerText.blocks(of: passage.text))
            let source = WorkbenchTheme.label("DuckDB \(info?.duckdbVersion ?? "") documentation, on this Mac" + ((info?.licence).map { " · \($0)" } ?? ""), size: 11, color: .tertiaryLabelColor)
            source.lineBreakMode = .byWordWrapping
            source.maximumNumberOfLines = 2
            let stack = AskTheme.stack([title, prose, source], spacing: 8)
            let controller = NSViewController()
            let content = NSView()
            content.addSubview(stack)
            stack.pin(to: content, insets: NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16))
            stack.widthAnchor.constraint(equalToConstant: 420).isActive = true
            prose.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            controller.view = content
            let popover = NSPopover()
            popover.behavior = .transient
            popover.contentViewController = controller
            popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
            self.citationPopover = popover
        }
    }
}

/// Where the text of a question can come from besides the keyboard. The hook for voice
/// input (the `VoiceInput` contract is defined elsewhere): whatever hears the person says
/// so here, and the words appear in the question field as they are understood.
@MainActor
protocol QuestionTextSource: AnyObject {
    /// Called with the text so far; `isFinal` when the person has stopped (the question is
    /// then in the field, to be read and sent with Return: never sent by itself).
    var onText: ((_ text: String, _ isFinal: Bool) -> Void)? { get set }
}

extension AskViewController {
    func attach(_ source: QuestionTextSource) {
        source.onText = { [weak self] text, _ in self?.setQuestion(text) }
    }

    /// Puts a question into the field, as if typed.
    func setQuestion(_ text: String) {
        input.string = text
        textDidChange(Notification(name: NSText.didChangeNotification))
    }
}
