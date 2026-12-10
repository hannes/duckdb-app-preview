// One turn of a conversation on screen: the question, a compact trace of what was done for
// the model (closed until asked for), then the answer: prose with the results where the
// model put them, each result in the window's own grid with its SQL one click away,
// proposals with "Run This", the sources, and what went wrong when something did.
import AppKit
import Assistant
import DuckDBEngine
import Workbench

@MainActor
final class AskActions {
    var toggleTrace: (UUID) -> Void = { _ in }
    /// A question offered under an answer was clicked: it is asked.
    var askSuggestion: (String, AskTurn) -> Void = { _, _ in }
    var setAttemptsShown: (Bool, UUID) -> Void = { _, _ in }
    /// The rows under a step were opened or shut (open, the step, the turn); the statement of a result was opened or
    /// folded (open, the result's place in the answer, the turn): kept with the turn (AskTurnViewState).
    var setRowsOpen: (Bool, String, UUID) -> Void = { _, _, _ in }
    var setStatementShown: (Bool, String, UUID) -> Void = { _, _, _ in }
    var edit: (AskTurn) -> Void = { _ in }
    var openInEditor: (String) -> Void = { _ in }
    var runProposal: (String) -> Void = { _ in }
    var dismissProposal: (String) -> Void = { _ in }
    var rerun: (String) -> Void = { _ in }
    var showCitation: (AskCitation, NSView) -> Void = { _, _ in }
    var showModels: () -> Void = {}
    var slot: (String) -> ResultSlot? = { _ in nil }
    /// The "Chart" switch of a result was used: what it shows now is kept with the result (AskChartView.swift).
    var setChart: (AskChart?, String) -> Void = { _, _ in }
    var syntax: SQLSyntax?
    /// The setting "Hide the query log in Ask".
    var hidesLog: () -> Bool = { false }
}

/// A result in an answer.
@MainActor
final class AskDataView: NSView, NSPopoverDelegate, ColumnExplorerDelegate {
    private let actions: AskActions
    private var block: AskDataBlock
    private let stack = AskTheme.stack(spacing: 6)
    private var grid: ResultGridViewController?
    private var gridHeight: NSLayoutConstraint?
    private let card = CardView()
    private let valueLabel = WorkbenchTheme.label(size: 30, weight: .semibold)
    private let caption = WorkbenchTheme.label(size: 11.5, color: .secondaryLabelColor)
    private let sqlBox: CodeBoxView
    private let sqlRow = AskTheme.stack(spacing: 6)
    private lazy var sqlButton = AskTheme.smallButton("SQL", symbol: "chevron.right", target: self, action: #selector(toggleSQL(_:)))
    private lazy var statsButton = AskTheme.smallButton("Columns", symbol: "chart.bar.xaxis", target: self, action: #selector(showStatistics(_:)))
    private lazy var rerunButton = AskTheme.smallButton("Run Again", symbol: "arrow.clockwise", target: self, action: #selector(rerun(_:)))
    private lazy var chartButton = AskTheme.smallButton("Chart", symbol: "chart.xyaxis.line", target: self, action: #selector(toggleChart(_:)))
    private let chartBox = AskChartBox()
    private var showsSQL = false
    private var shownSlot: ResultSlot?
    private var popover: NSPopover?
    /// The result the open Column Explorer is about.
    private var explorerSlot: ResultSlot?

    init(_ block: AskDataBlock, actions: AskActions) {
        self.block = block
        self.actions = actions
        sqlBox = CodeBoxView(syntax: actions.syntax)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        stack.pin(to: self)
        valueLabel.font = .monospacedDigitSystemFont(ofSize: 30, weight: .semibold)
        valueLabel.isSelectable = true
        let copy = AskTheme.smallButton("Copy", symbol: "doc.on.doc", target: self, action: #selector(copySQL(_:)))
        let open = AskTheme.smallButton("Open in SQL Editor", symbol: "square.and.pencil", target: self, action: #selector(openInEditor(_:)))
        // The statement first, in sight (it folds away), then what DuckDB returned for it.
        showsSQL = block.style == .table
        let tools = AskTheme.stack([caption, chartButton, statsButton, rerunButton], vertical: false, spacing: 8, alignment: .centerY)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        sqlRow.addArrangedSubview(AskTheme.stack([sqlButton, spacer, copy, open], vertical: false, spacing: 8, alignment: .centerY))
        sqlRow.addArrangedSubview(sqlBox)
        for view in sqlRow.arrangedSubviews { view.widthAnchor.constraint(equalTo: sqlRow.widthAnchor).isActive = true }
        for view in [valueLabel, sqlRow, chartBox, card, tools] as [NSView] { stack.addArrangedSubview(view) }
        card.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        chartBox.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        sqlRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        update(block)
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(_ new: AskDataBlock) {
        block = new
        let slot = actions.slot(block.id)
        let rows = "\(block.isComplete ? "" : "first ")\(block.rowCount.formatted()) \(block.rowCount == 1 ? "row" : "rows")"
        switch block.style {
        case .value:
            valueLabel.isHidden = false
            card.isHidden = true
            valueLabel.stringValue = block.valueText.map(Self.grouped) ?? "…"
            caption.stringValue = block.columnNames.first ?? ""
        case .summary:
            valueLabel.isHidden = true
            card.isHidden = true
            caption.stringValue = rows + " · " + block.columnNames.prefix(6).joined(separator: ", ") + (block.columnNames.count > 6 ? ", …" : "")
        case .table, .chart:
            valueLabel.isHidden = true
            // A chart that was asked for stands for its rows: they are behind the "Chart" switch.
            card.isHidden = slot == nil || (block.style == .chart && block.chart?.isShown == true)
            caption.stringValue = slot == nil ? "\(rows) · the rows are no longer kept" : rows
            if let slot, slot !== shownSlot { showGrid(slot) }
        }
        shownSlot = slot
        // The rows the open Column Explorer is about were kept anew (the same result, held by another handle): it is about
        // those now. They are gone: it closes.
        if let popover, slot !== explorerSlot {
            if let slot, let explorer = popover.contentViewController as? ColumnExplorerViewController {
                explorerSlot = slot
                explorer.show(slot.base)
            } else {
                closeStatistics()
            }
        }
        // The result as a chart when its switch is on: above its table, or in its place when the chart was asked for.
        let charted = block.style == .table || block.style == .chart
        let showsChart = charted && block.chart?.isShown == true && slot != nil
        chartBox.isHidden = !showsChart
        if showsChart, let slot, let chart = block.chart { chartBox.show(slot, spec: chart.spec) }
        chartButton.isHidden = !charted || slot == nil || (block.chart == nil && !(slot.map(AskCharts.mayHaveChart) ?? false))
        chartButton.state = showsChart ? .on : .off
        chartButton.contentTintColor = showsChart ? .controlAccentColor : nil
        statsButton.isHidden = slot == nil || block.style == .value
        rerunButton.isHidden = slot != nil || block.style == .value && block.valueText != nil
        sqlBox.show(block.sql, isSQL: true)
        sqlBox.isHidden = !showsSQL
        sqlButton.image = WorkbenchTheme.symbol(showsSQL ? "chevron.down" : "chevron.right", "SQL", size: 9.5)
    }

    /// A plain number with its thousands apart ("2288700.00" as "2,288,700.00"); anything else as it is.
    static func grouped(_ text: String) -> String {
        let parts = text.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard let whole = parts.first, parts.count <= 2, parts.allSatisfy({ !$0.isEmpty }) else { return text }
        let negative = whole.hasPrefix("-")
        let digits = negative ? whole.dropFirst() : whole
        guard digits.count > 4, digits.allSatisfy(\.isNumber), parts.dropFirst().allSatisfy({ $0.allSatisfy(\.isNumber) }) else { return text }
        var out = ""
        for (index, digit) in digits.enumerated() {
            if index > 0, (digits.count - index) % 3 == 0 { out.append(",") }
            out.append(digit)
        }
        return (negative ? "-" : "") + out + (parts.count == 2 ? "." + parts[1] : "")
    }

    private func showGrid(_ slot: ResultSlot) {
        let grid = self.grid ?? {
            let grid = ResultGridViewController()
            grid.view.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(grid.view)
            grid.view.pin(to: card)
            gridHeight = card.heightAnchor.constraint(equalToConstant: 120)
            gridHeight?.isActive = true
            self.grid = grid
            return grid
        }()
        // As high as its rows, up to ten of them; more scroll inside the box.
        let visible = min(max(slot.base.rowCount, 1), isCompact ? 6 : 10)
        gridHeight?.constant = ResultGridViewController.headerHeight + CGFloat(visible) * ResultGridViewController.rowHeight + (slot.base.rowCount > visible ? 12 : 3)
        grid.show(slot)
        if let kept = keptGrid {
            keptGrid = nil
            grid.restore(kept)
        }
    }

    var gridForShots: ResultGridViewController? { grid }
    var showsSQLForChecks: Bool { showsSQL }
    var showsValueForChecks: Bool { !valueLabel.isHidden }
    /// As a click on "SQL".
    func toggleSQLForChecks() { toggleSQL(nil) }

    @objc private func toggleSQL(_ sender: Any?) {
        showsSQL.toggle()
        update(block)
        statementToggled(showsSQL)
    }
    /// The person opened or folded the statement.
    var statementToggled: (Bool) -> Void = { _ in }
    /// How the grid was left by the views this turn had before: given to the grid, now or when it is made.
    var keptGrid: AskGridState? {
        didSet {
            guard let kept = keptGrid, let grid else { return }
            keptGrid = nil
            grid.restore(kept)
        }
    }
    /// How the grid is left now; nil when there is none or nothing in it was touched.
    var gridState: AskGridState? { grid?.leftState ?? keptGrid }
    func setShowsSQL(_ shows: Bool) { showsSQL = shows; update(block) }

    /// One of several tables of an answer: at most six rows in sight (more scroll inside), the statement folded.
    func setCompact(_ compact: Bool) {
        guard compact != isCompact else { return }
        isCompact = compact
        if compact { showsSQL = false }
        if let slot = shownSlot { showGrid(slot) }
        update(block)
    }
    private var isCompact = false

    @objc private func copySQL(_ sender: Any?) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(AskSQL.scrubbed(block.sql), forType: .string)
    }

    @objc private func openInEditor(_ sender: Any?) { actions.openInEditor(block.sql) }

    /// The "Chart" switch: the first time, a chart is chosen from the result's columns; after that the kept one is shown or hidden.
    @objc private func toggleChart(_ sender: Any?) { setChartShown(!(block.chart?.isShown ?? false)) }

    func setChartShown(_ shown: Bool) {
        if let chart = block.chart {
            actions.setChart(AskChart(spec: chart.spec, isShown: shown), block.id)
            return
        }
        guard shown, let slot = actions.slot(block.id) else { return }
        let id = block.id
        Task { [weak self] in
            switch await AskCharts.chooseSpec(for: slot, sql: self?.block.sql) {
            case .success(let spec): self?.actions.setChart(AskChart(spec: spec, isShown: true), id)
            case .failure(let error): self?.caption.stringValue = error.localizedDescription
            }
        }
    }

    var chartBoxForShots: AskChartBox { chartBox }
    /// For pictures and their checks: the buttons under the result that are in sight, and whether its Column Explorer is up.
    var buttonsForShots: [String] { [chartButton, statsButton, rerunButton].filter { !$0.isHidden }.map(\.title) }
    var explorerForShots: ColumnExplorerViewController? { popover?.isShown == true ? popover?.contentViewController as? ColumnExplorerViewController : nil }
    /// "Columns" is scrolled to (a popover opens on a button that is in sight) and pressed.
    func showStatisticsForShots() {
        statsButton.scrollToVisible(statsButton.bounds)
        showStatistics(nil)
    }
    var showsRowsForShots: Bool { !card.isHidden }
    /// For pictures and their checks: the popover of the Column Explorer is closed as a click beside it closes it.
    /// (Without its animation, which does not end for a window that is on no screen.)
    func closeStatisticsForShots() {
        popover?.animates = false
        popover?.performClose(nil)
    }
    @objc private func rerun(_ sender: Any?) { actions.rerun(block.id) }

    /// The Column Explorer of this result, in a popover: the statistics of its columns. They are computed while the
    /// popover is open, and for the result it was opened on; a click on a card shows that column in the result's rows.
    @objc func showStatistics(_ sender: Any?) {
        guard let slot = actions.slot(block.id) else { return }
        closeStatistics()
        let explorer = ColumnExplorerViewController()
        explorer.preferredContentSize = NSSize(width: 290, height: min(460, CGFloat(110 + slot.base.columns.count * 120)))
        explorer.delegate = self
        explorer.show(slot.base)
        // The column that is selected in the rows is the card that is marked, as beside the SQL editor's grid.
        if !card.isHidden, let selection = grid?.selection, selection.columns.count == 1 { explorer.highlight(column: selection.focus.column) }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = explorer
        popover.delegate = self
        self.popover = popover
        explorerSlot = slot
        popover.show(relativeTo: statsButton.bounds, of: statsButton, preferredEdge: .maxY)
        // Nothing is computed for an explorer that is not on screen (StatisticsModel): this one is, from here until its popover closes.
        // (A popover does not open on a button that is out of sight: then there is no explorer either.)
        guard popover.isShown else { closeStatistics(); return }
        explorer.model.isActive = true
    }

    /// The popover goes, however it was closed: its explorer computes nothing more (what runs for it is cancelled).
    private func closeStatistics() {
        guard let popover else { return }
        self.popover = nil
        explorerSlot = nil
        (popover.contentViewController as? ColumnExplorerViewController)?.model.isActive = false
        popover.delegate = nil
        if popover.isShown { popover.close() }
    }

    func popoverDidClose(_ notification: Notification) {
        guard notification.object as? NSPopover === popover else { return }
        closeStatistics()
    }

    func columnExplorer(_ explorer: ColumnExplorerViewController, didChoose column: Int) {
        guard !card.isHidden else { return }
        grid?.reveal(column: column)
        explorer.highlight(column: column)
    }

    // The answer goes (asked again, the conversation closed or changed for another) or is hidden with its surface: so does the explorer.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { closeStatistics() }
    }
    override func viewDidHide() {
        super.viewDidHide()
        closeStatistics()
    }
}

/// A statement the model proposed: the person runs it, or does not.
@MainActor
final class AskProposalView: NSView {
    private let actions: AskActions
    private var proposal: AskProposal
    private let reason = AskTheme.label(NSAttributedString())
    private let box: CodeBoxView
    private let status = WorkbenchTheme.label(size: 12, color: .secondaryLabelColor)
    private lazy var run = NSButton(title: "Run This", target: self, action: #selector(runIt(_:)))
    private lazy var dismiss = NSButton(title: "Dismiss", target: self, action: #selector(dismissIt(_:)))
    private let spinner = WorkbenchTheme.progress("Answering")

    init(_ proposal: AskProposal, actions: AskActions) {
        self.proposal = proposal
        self.actions = actions
        box = CodeBoxView(syntax: actions.syntax)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let card = CardView()
        addSubview(card)
        card.pin(to: self)
        let title = WorkbenchTheme.label("\(AppName.display) proposes a change. Nothing has been run.", size: 12, weight: .medium, color: .secondaryLabelColor)
        run.bezelStyle = .rounded
        run.keyEquivalent = ""
        run.bezelColor = .controlAccentColor
        dismiss.bezelStyle = .rounded
        spinner.style = .spinning
        spinner.controlSize = .small
        let buttons = AskTheme.stack([run, dismiss, spinner, status], vertical: false, spacing: 8, alignment: .centerY)
        let stack = AskTheme.stack([title, reason, box, buttons], spacing: 8)
        card.addSubview(stack)
        stack.pin(to: card, insets: NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14))
        box.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        update(proposal)
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(_ new: AskProposal) {
        proposal = new
        reason.attributedStringValue = AskTheme.attributed([.text(proposal.reason)])
        reason.isHidden = proposal.reason.isEmpty
        box.show(proposal.sql, isSQL: true)
        let running = proposal.state == .running
        run.isHidden = proposal.state == .done || proposal.state == .dismissed
        run.isEnabled = !running
        run.title = proposal.state == .failed ? "Run Again" : "Run This"
        dismiss.isHidden = proposal.state != .pending
        spinner.isHidden = !running
        if running { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        switch proposal.state {
        case .pending: status.stringValue = proposal.message ?? ""
        case .running: status.stringValue = "Running…"
        case .done: status.stringValue = "You ran this. " + (proposal.message ?? "")
        case .failed: status.stringValue = proposal.message ?? "It failed."
        case .dismissed: status.stringValue = "Dismissed. It was not run."
        }
        status.textColor = proposal.state == .failed ? .systemRed : .secondaryLabelColor
        status.isHidden = status.stringValue.isEmpty
    }

    @objc private func runIt(_ sender: Any?) { actions.runProposal(proposal.id) }
    @objc private func dismissIt(_ sender: Any?) { actions.dismissProposal(proposal.id) }
}

@MainActor
final class AskTurnView: NSView {
    private(set) var turn: AskTurn
    private let actions: AskActions
    private let stack = AskTheme.stack(spacing: 10)
    private let question = AskTheme.label(NSAttributedString())
    private lazy var editButton: NSButton = {
        let button = NSButton(image: WorkbenchTheme.symbol("pencil", "Edit and ask again", size: 11), target: self, action: #selector(edit(_:)))
        button.isBordered = false
        button.contentTintColor = .tertiaryLabelColor
        button.toolTip = "Edit this question and ask again"
        return button
    }()
    private lazy var traceButton: NSButton = {
        let button = NSButton(title: "", target: self, action: #selector(toggleTrace(_:)))
        button.isBordered = false
        button.imagePosition = .imageLeading
        button.font = .systemFont(ofSize: 12)
        button.contentTintColor = .secondaryLabelColor
        return button
    }()
    private let traceList = AskTheme.stack(spacing: 5)
    private let blocks = AskTheme.stack(spacing: 12)
    private var blockViews: [String: NSView] = [:]
    private var blockKeys: [String] = []
    private let sources = AskTheme.stack(vertical: false, spacing: 6, alignment: .centerY)
    private let failure = AskTheme.stack(vertical: false, spacing: 6, alignment: .centerY)
    private let note = WorkbenchTheme.label(size: 12, color: .secondaryLabelColor)
    private var shownSteps: [AskStep] = []
    private var shownExpanded = false
    private var showsFailedAttempts = false
    /// The steps whose result (what the model read of it) is open.
    private var openResults: Set<String> = []
    private var shownCitations: [AskCitation] = []
    private var shownFailure: String?
    private let unbound = AskTheme.stack(spacing: 8)
    private var failedSQL = ""
    /// The statement that is being checked or run, until its result is there.
    private lazy var pending = CodeBoxView(syntax: actions.syntax)

    init(_ turn: AskTurn, actions: AskActions) {
        self.turn = turn
        self.actions = actions
        // (As the views this turn had before left it.)
        openResults = Set(turn.viewState?.openRows ?? [])
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        stack.pin(to: self)
        let questionRow = AskTheme.stack([question, editButton], vertical: false, spacing: 6, alignment: .firstBaseline)
        traceList.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 2, right: 0)
        for view in [questionRow, traceButton, traceList, pending, blocks, sources, unbound, failure, note, suggestions] as [NSView] { stack.addArrangedSubview(view) }
        for view in [questionRow, traceList, pending, blocks, unbound] as [NSView] { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        stack.setCustomSpacing(4, after: questionRow)
        stack.setCustomSpacing(6, after: traceButton)
        update(turn, force: true)
    }
    required init?(coder: NSCoder) { fatalError() }

    private let suggestions = AskTheme.stack(spacing: AskTheme.suggestionSpacing)
    private var shownSuggestions: [String] = []
    @objc private func suggestion(_ sender: NSButton) {
        guard shownSuggestions.indices.contains(sender.tag) else { return }
        actions.askSuggestion(shownSuggestions[sender.tag], turn)
    }
    var suggestionCountForShots: Int { suggestions.isHidden ? 0 : suggestions.arrangedSubviews.count }

    @objc private func toggleTrace(_ sender: Any?) { actions.toggleTrace(turn.id) }
    @objc private func edit(_ sender: Any?) { actions.edit(turn) }
    @objc private func models(_ sender: Any?) { actions.showModels() }
    @objc private func openFailed(_ sender: Any?) { actions.openInEditor(failedSQL) }
    @objc private func citation(_ sender: NSButton) {
        guard turn.citations.indices.contains(sender.tag) else { return }
        actions.showCitation(turn.citations[sender.tag], sender)
    }

    func dataView(_ id: String) -> AskDataView? { blockViews["data-" + id] as? AskDataView }
    /// Every view of a result the answer names more than once, in the answer's order.
    func dataViews(_ id: String) -> [AskDataView] { blockKeys.filter { $0 == "data-" + id || $0.hasPrefix("data-" + id + "#") }.compactMap { blockViews[$0] as? AskDataView } }

    var openRowsForChecks: Set<String> { openResults }

    /// How the grids of this turn's results are left, by the result's place in the answer: those that were touched.
    var gridStates: [String: AskGridState] {
        var states: [String: AskGridState] = [:]
        for key in blockKeys {
            guard let view = blockViews[key] as? AskDataView, let state = view.gridState, !state.isUntouched else { continue }
            states[String(key.dropFirst("data-".count))] = state
        }
        return states
    }
    /// As a click on "Rows" beside a step.
    func toggleRowsForChecks(of stepID: String) {
        let button = NSButton()
        button.identifier = NSUserInterfaceItemIdentifier(stepID)
        toggleRows(button)
    }

    /// For pictures: the rows of a step's result are opened.
    func openRowsForShots(of stepID: String) {
        openResults.insert(stepID)
        update(turn, force: true)
    }

    /// Light or dark, as the statements of the query log were last coloured for.
    private var paintedFor: NSAppearance.Name?

    /// Light became dark or dark light: the statements in the query log are coloured for one of them, and are coloured again.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        guard let paintedFor, paintedFor != effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) else { return }
        update(turn, force: true)
    }

    func update(_ new: AskTurn, force: Bool = false) {
        let old = turn
        turn = new
        // (Whatever brings the turn here first after light became dark: all of it is made for what it is now.)
        let appearance = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
        let force = force || (paintedFor != nil && paintedFor != appearance)
        paintedFor = appearance
        // What the person revealed in this turn's log is the turn's (kept across launches).
        if new.attemptsShown == true { showsFailedAttempts = true }
        if force || old.question != new.question {
            question.attributedStringValue = AskTheme.attributed([.text(new.question)], size: 16, weight: .semibold)
        }
        editButton.isHidden = new.isRunning

        // The trace: one line when closed, its steps when open; not there when nothing was done.
        let summary = new.traceSummary
        let working = new.isRunning && summary.isEmpty && new.pipeline != true
        if new.pipeline == true, new.isRunning, new.dataBlocks.isEmpty, let sql = new.steps.last?.sql {
            pending.show(sql, isSQL: true)
            pending.isHidden = false
        } else {
            pending.isHidden = true
        }
        traceButton.isHidden = new.steps.isEmpty && !working
        traceButton.title = " " + (working ? "Working…" : (summary.isEmpty ? "Query log" : summary))
        // The query log: shown unless the setting hides it or the person folded this turn.
        let expanded = new.showsLog(hiddenBySetting: actions.hidesLog())
        traceButton.image = WorkbenchTheme.symbol(expanded ? "chevron.down" : "chevron.right", "Steps", size: 9.5, weight: .semibold)
        traceList.isHidden = !expanded || new.steps.isEmpty
        if expanded, force || new.steps != shownSteps || !shownExpanded {
            shownSteps = new.steps
            for view in traceList.arrangedSubviews { traceList.removeArrangedSubview(view); view.removeFromSuperview() }
            // The statements that ran; the attempts that failed are one quiet line that opens.
            for step in new.listedSteps(withFailedAttempts: showsFailedAttempts) {
                let row = stepView(step)
                traceList.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: traceList.widthAnchor, constant: -16).isActive = true
            }
            if let note = new.failedAttemptsNote {
                let button = NSButton(title: " " + (showsFailedAttempts ? "Hide the attempts that failed" : note), target: self, action: #selector(toggleFailedAttempts(_:)))
                button.isBordered = false
                button.font = .systemFont(ofSize: 11)
                button.contentTintColor = .tertiaryLabelColor
                button.image = WorkbenchTheme.symbol(showsFailedAttempts ? "chevron.down" : "chevron.right", "Attempts that failed", size: 8, weight: .semibold)
                button.imagePosition = .imageLeading
                traceList.addArrangedSubview(button)
            }
        }

        shownExpanded = expanded

        // The answer.
        var keys: [String] = []
        var proseIndex = 0
        for block in new.blocks {
            switch block {
            case .prose(let text):
                let key = "prose-\(proseIndex)"
                proseIndex += 1
                let view = blockViews[key] as? ProseView ?? ProseView(syntax: actions.syntax)
                view.show(AnswerText.blocks(of: text, citations: new.citations.map(\.id)))
                blockViews[key] = view
                keys.append(key)
            case .data(let data):
                // (An answer may name one result more than once, as a number and then as its rows, or as a chart and
                // as a table: each is a view of its own. Under one key the second took the first one's view, and
                // the number, or the rows, were not shown at all.)
                let again = keys.filter { $0 == "data-" + data.id || $0.hasPrefix("data-" + data.id + "#") }.count
                let key = "data-" + data.id + (again > 0 ? "#\(again + 1)" : "")
                var kept: Bool?
                if let view = blockViews[key] as? AskDataView { view.update(data) } else {
                    let view = AskDataView(data, actions: actions)
                    // As the views this turn had before left it: the statement open or folded, the grid where it was.
                    let place = String(key.dropFirst("data-".count)), id = new.id
                    kept = new.viewState?.statements?[place]
                    view.keptGrid = new.viewState?.grids?[place]
                    view.statementToggled = { [weak self] shown in self?.actions.setStatementShown(shown, place, id) }
                    // The statement is in the query log already, as its last entry, and the log is open: it is not shown a second time (its box is folded, one click away).
                    let normal: (String) -> String = { $0.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == ";" }).joined(separator: " ") }
                    if expanded, let last = new.steps.last(where: { $0.kind == .query && !$0.isError })?.sql, normal(last) == normal(data.sql) { view.setShowsSQL(false) }
                    blockViews[key] = view
                }
                // Several tables in one answer: each a few rows high with its statement folded, so that the answer stays readable.
                (blockViews[key] as? AskDataView)?.setCompact(new.dataBlocks.filter { $0.style == .table }.count > 1)
                if let kept { (blockViews[key] as? AskDataView)?.setShowsSQL(kept) }
                keys.append(key)
            case .proposal(let proposal):
                guard proposal.state != .dismissed || true else { continue }
                let key = "proposal-" + proposal.id
                if let view = blockViews[key] as? AskProposalView { view.update(proposal) } else { blockViews[key] = AskProposalView(proposal, actions: actions) }
                keys.append(key)
            }
        }
        if keys != blockKeys {
            for view in blocks.arrangedSubviews { blocks.removeArrangedSubview(view); view.removeFromSuperview() }
            for key in keys {
                guard let view = blockViews[key] else { continue }
                blocks.addArrangedSubview(view)
                view.widthAnchor.constraint(equalTo: blocks.widthAnchor).isActive = true
            }
            for key in blockKeys where !keys.contains(key) { blockViews[key] = nil }
            blockKeys = keys
        }
        blocks.isHidden = keys.isEmpty

        // The sources an answer cites: each opens its passage.
        if force || new.citations != shownCitations {
            shownCitations = new.citations
            for view in sources.arrangedSubviews { sources.removeArrangedSubview(view); view.removeFromSuperview() }
            if !new.citations.isEmpty { sources.addArrangedSubview(WorkbenchTheme.label("Sources", size: 11.5, color: .secondaryLabelColor)) }
            for (index, citation) in new.citations.enumerated() {
                let button = AskTheme.smallButton("\(index + 1)  \(citation.heading)", symbol: "book", target: self, action: #selector(citation(_:)))
                button.tag = index
                sources.addArrangedSubview(button)
            }
        }
        sources.isHidden = new.citations.isEmpty

        // Questions to go on with, under the answer of the conversation's last turn: a click asks one.
        let offered = new.state == .finished ? new.suggestions ?? [] : []
        if force || offered != shownSuggestions {
            shownSuggestions = offered
            for view in suggestions.arrangedSubviews { suggestions.removeArrangedSubview(view); view.removeFromSuperview() }
            for (index, text) in offered.enumerated() {
                let button = AskTheme.suggestionButton(text, target: self, action: #selector(suggestion(_:)))
                button.tag = index
                suggestions.addArrangedSubview(button)
            }
        }
        suggestions.isHidden = offered.isEmpty

        // What went wrong, said where it happened.
        if force || new.failure != shownFailure || old.state != new.state {
            shownFailure = new.failure
            for view in failure.arrangedSubviews + unbound.arrangedSubviews { (view.superview as? NSStackView)?.removeArrangedSubview(view); view.removeFromSuperview() }
            if new.state == .failed {
                let icon = NSImageView(image: WorkbenchTheme.tinted(WorkbenchTheme.symbol("exclamationmark.triangle.fill", "Failed", size: 13), .systemOrange))
                failure.addArrangedSubview(icon)
                failure.addArrangedSubview(AskTheme.label(AskTheme.attributed([.text(new.failure ?? "Something went wrong.")], size: 13)))
                if new.failureKind == "noModel" || new.failureKind == "outOfMemory" {
                    failure.addArrangedSubview(AskTheme.smallButton("Models…", target: self, action: #selector(models(_:))))
                }
                // A statement that DuckDB did not accept: the statement itself, DuckDB's words, and the way on.
                if new.failureKind == "unbound", let sql = new.steps.last(where: { $0.kind == .query })?.sql {
                    let box = CodeBoxView(syntax: actions.syntax)
                    box.show(sql, isSQL: true)
                    failedSQL = sql
                    let open = AskTheme.smallButton("Open in SQL Editor", symbol: "square.and.pencil", target: self, action: #selector(openFailed(_:)))
                    let said = WorkbenchTheme.label("The model could not write a query that DuckDB accepts. Its last attempt:", size: 13, color: .secondaryLabelColor)
                    blocks.isHidden = true
                    for view in [said, box, open] as [NSView] { unbound.addArrangedSubview(view) }
                    box.widthAnchor.constraint(equalTo: unbound.widthAnchor).isActive = true
                }
            }
        }
        failure.isHidden = new.state != .failed
        unbound.isHidden = unbound.arrangedSubviews.isEmpty
        switch new.state {
        case .cancelled: note.stringValue = "Cancelled."
        case .interrupted: note.stringValue = "This answer was not finished: \(AppName.display) was quit while it was working."
        default: note.stringValue = ""
        }
        note.isHidden = note.stringValue.isEmpty
    }

    private static func symbol(for step: AskStep) -> String {
        if step.isError { return "exclamationmark.circle" }
        switch step.kind {
        case .tables, .describe: return "tablecells"
        case .sample: return "list.bullet.rectangle"
        case .profile: return "chart.bar.xaxis"
        case .query: return step.isRepair ? "wrench.and.screwdriver" : "play"
        case .propose: return "square.and.pencil"
        case .search: return "magnifyingglass"
        case .read: return "book"
        case .thought: return "ellipsis.bubble"
        case .other: return "circle"
        }
    }

    private func stepView(_ step: AskStep) -> NSView {
        let icon = NSImageView(image: WorkbenchTheme.tinted(WorkbenchTheme.symbol(Self.symbol(for: step), step.kind.rawValue, size: 11), step.isError ? .systemRed : .secondaryLabelColor))
        icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        var title = step.kind == .thought || turn.pipeline == true ? step.title : (step.isRepair ? "Repaired the query and ran it again" : step.title)
        if let outcome = step.outcome, !step.isError { title += "  ·  " + outcome }
        let lines = AskTheme.stack(spacing: 3)
        let label = AskTheme.label(AskTheme.attributed([.text(title)], size: 12, color: step.kind == .thought ? .tertiaryLabelColor : .secondaryLabelColor))
        // The rows the model read of a result: one line, opened by its disclosure.
        let rows = step.isError ? nil : step.seen.flatMap { $0.contains("\n") ? $0 : nil }
        if rows != nil {
            let open = openResults.contains(step.id)
            let disclosure = NSButton(title: open ? "Hide rows" : "Rows", target: self, action: #selector(toggleRows(_:)))
            disclosure.isBordered = false
            disclosure.font = .systemFont(ofSize: 11)
            disclosure.contentTintColor = .tertiaryLabelColor
            disclosure.image = WorkbenchTheme.symbol(open ? "chevron.down" : "chevron.right", "Rows", size: 8, weight: .semibold)
            disclosure.imagePosition = .imageLeading
            disclosure.identifier = NSUserInterfaceItemIdentifier(step.id)
            disclosure.setContentHuggingPriority(.required, for: .horizontal)
            lines.addArrangedSubview(AskTheme.stack([label, disclosure], vertical: false, spacing: 8, alignment: .firstBaseline))
        } else {
            lines.addArrangedSubview(label)
        }
        if let sql = step.sql, let syntax = actions.syntax {
            // Long statements wrap; a very long one is cut after a dozen lines (the whole of it is in "Rows" of the answer's result, or in the editor).
            let code = AskTheme.label(AskTheme.sql(AskSQLDisplay.shared.text(sql, syntax: syntax), syntax: syntax, appearance: effectiveAppearance, font: .monospacedSystemFont(ofSize: 11.5, weight: .regular)))
            code.maximumNumberOfLines = 12
            code.lineBreakMode = .byCharWrapping
            lines.addArrangedSubview(code)
        }
        if step.isError, let outcome = step.outcome {
            let error = AskTheme.label(AskTheme.attributed([.text(outcome)], size: 12, color: .systemRed))
            error.maximumNumberOfLines = 4
            lines.addArrangedSubview(error)
        }
        if let rows, openResults.contains(step.id) {
            let text = NSAttributedString(string: rows, attributes: [.font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor])
            let shown = AskTheme.label(text)
            shown.maximumNumberOfLines = 24
            shown.lineBreakMode = .byCharWrapping
            lines.addArrangedSubview(shown)
        }
        return AskTheme.stack([icon, lines], vertical: false, spacing: 6, alignment: .top)
    }

    @objc private func toggleFailedAttempts(_ sender: Any?) {
        showsFailedAttempts.toggle()
        actions.setAttemptsShown(showsFailedAttempts, turn.id)
        update(turn, force: true)
    }

    /// For pictures: the attempts that failed are revealed.
    func showFailedAttemptsForShots() {
        showsFailedAttempts = true
        update(turn, force: true)
    }

    @objc private func toggleRows(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        if openResults.contains(id) { openResults.remove(id) } else { openResults.insert(id) }
        actions.setRowsOpen(openResults.contains(id), id, turn.id)
        update(turn, force: true)
    }
}
