// The lower part of a database window: what the selected query tab's statement returned.
// A header (Results | Execution, the progress of a run, the statements of a run), a line for
// hints, the grid or what stands in for it (an error, "42 rows inserted", the pipelines of a
// running statement), the Column Explorer beside it, and the status line underneath.
//
// Everything shown comes from `QueryTabModel.paneState()`; this file only lays it out.
import AppKit
import DuckDBEngine
import Workbench

@MainActor
protocol ResultsViewDelegate: AnyObject {
    func resultsViewCancelRun(_ results: ResultsViewController)
    func resultsView(_ results: ResultsViewController, installExtension name: String)
    func resultsView(_ results: ResultsViewController, selectStatement index: Int)
    /// A card of the stack was clicked (`nil`: back to the live result).
    func resultsView(_ results: ResultsViewController, view entry: ResultEntry?)
    func resultsView(_ results: ResultsViewController, perform action: ResultStackAction, on entry: ResultEntry)
    func resultsView(_ results: ResultsViewController, clearResults which: ResultStackClear)
    func resultsViewRunAbove(_ results: ResultsViewController)
    /// The answer to "Preview reads from https://…": Allow (true) or Not Now.
    func resultsView(_ results: ResultsViewController, allowRemotePreviews allow: Bool)
}

final class ResultsViewController: NSViewController, ResultGridDelegate, ColumnExplorerDelegate, NSSplitViewDelegate {
    /// The explorer is only shown when the results area is at least this wide.
    static let widthForExplorer: CGFloat = 640

    weak var delegate: ResultsViewDelegate?
    /// The selected tab's state, asked for on every `reload()`.
    var source: (() -> (state: ResultPaneState, progress: RunProgressState?, pipelines: [PipelineProgress]?))?
    /// The selected tab's stack of previous results.
    var history: (() -> ResultHistory?)?
    /// The pinned results alone are over the budget: the stack says so.
    var pinsExceedBudget = false { didSet { if pinsExceedBudget != oldValue, isViewLoaded { render() } } }
    let stack = ResultStackView()
    private var headerHeight: NSLayoutConstraint!
    /// What the pane shows, in a word, while there is no strip of results to say it.
    private let paneLabel = WorkbenchTheme.label("", size: 11, weight: .medium, color: .secondaryLabelColor)
    /// Whether there is a result for the Column Explorer to explain (rows, or a run that will bring some).
    private var hasResultToExplain = false
    private var isWaitingForResult = false

    let grid = ResultGridViewController()
    let explorer = ColumnExplorerViewController()
    private let execution = ExecutionViewController()

    private let modeControl = NSSegmentedControl(labels: ["Results", "Execution"], trackingMode: .selectOne, target: nil, action: nil)
    private let statementControl = NSSegmentedControl()
    private let statementLabel = WorkbenchTheme.label("", size: 11, color: .secondaryLabelColor)
    private let progressBar = WorkbenchTheme.progress("Progress of the statement")
    private let progressLabel = WorkbenchTheme.label("", size: 11, color: .secondaryLabelColor)
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private let previewSpinner = WorkbenchTheme.progress("Preparing the preview")
    private let banner = FilledView()
    private let bannerIcon = NSImageView()
    private let bannerLabel = WorkbenchTheme.label("", size: 11.5)
    private var bannerHeight: NSLayoutConstraint!
    private let allowButton = NSButton(title: "Allow", target: nil, action: nil)
    private let notNowButton = NSButton(title: "Not Now", target: nil, action: nil)
    private let split = ExplorerSplitView()
    private let body = NSView()
    private let statusLabel = WorkbenchTheme.label("", size: 11, color: .secondaryLabelColor)
    private let selectionLabel = WorkbenchTheme.label("", size: 11, color: .secondaryLabelColor)
    /// Says that the rows on screen are a preview, so that its first rows are not taken for the answer.
    private let previewBadge = WorkbenchTheme.label("", size: 9, weight: .bold, color: .controlAccentColor)

    private let messageIcon = NSImageView()
    private let messageLabel = WorkbenchTheme.label("", size: 15, weight: .medium, color: .secondaryLabelColor)
    private let messageDetail = WorkbenchTheme.label("", size: 12, color: .tertiaryLabelColor)
    private let messagePanel = NSView()
    /// Under the column names of a result that has no rows.
    private let noRowsLabel = WorkbenchTheme.label("No rows", size: 13, color: .tertiaryLabelColor)
    private let errorPanel = ErrorPanelView()

    private let toast = ToastView()
    private var toastChange: ExtensionNotice?
    private var toastTimer: Timer?
    /// "Show Extensions" in the notice about an extension that was installed automatically.
    var onShowExtensions: (() -> Void)?

    /// The Execution side is up instead of the rows (kept with the tab across launches).
    var showsExecution = false { didSet { if showsExecution != oldValue, isViewLoaded { modeControl.selectedSegment = showsExecution ? 1 : 0; render() } } }
    private var state = ResultPaneState(body: .empty)
    /// The person's wish (the toolbar button, ⌘I); the explorer shows when there is room, too.
    var isExplorerWanted = true { didSet { if isExplorerWanted != oldValue { layoutExplorer() } } }
    private(set) var isExplorerVisible = false
    private var explorerPlaced = false
    private var indeterminate = false

    override func loadView() {
        let root = NSView()

        // The header.
        modeControl.selectedSegment = 0
        modeControl.controlSize = .small
        modeControl.segmentStyle = .automatic
        modeControl.target = self
        modeControl.action = #selector(modeChosen(_:))
        modeControl.translatesAutoresizingMaskIntoConstraints = false
        modeControl.setAccessibilityLabel("Results or execution")

        statementControl.segmentCount = 2
        statementControl.trackingMode = .momentary
        statementControl.controlSize = .small
        statementControl.setImage(WorkbenchTheme.symbol("chevron.left", "Previous statement", size: 10, weight: .semibold), forSegment: 0)
        statementControl.setImage(WorkbenchTheme.symbol("chevron.right", "Next statement", size: 10, weight: .semibold), forSegment: 1)
        statementControl.target = self
        statementControl.action = #selector(statementStepped(_:))
        statementControl.translatesAutoresizingMaskIntoConstraints = false
        statementControl.setAccessibilityLabel("Statement of the run")

        progressBar.style = .bar
        progressBar.controlSize = .small
        progressBar.minValue = 0
        progressBar.maxValue = 1
        progressBar.isIndeterminate = false
        progressBar.translatesAutoresizingMaskIntoConstraints = false
        progressBar.setAccessibilityLabel("Progress of the running statement")
        progressLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        cancelButton.bezelStyle = .rounded
        cancelButton.controlSize = .small
        cancelButton.target = self
        cancelButton.action = #selector(cancelPressed(_:))
        cancelButton.toolTip = "Cancel the running statement (⌘.)"
        cancelButton.translatesAutoresizingMaskIntoConstraints = false
        previewSpinner.style = .spinning
        previewSpinner.controlSize = .small
        previewSpinner.isDisplayedWhenStopped = false
        previewSpinner.translatesAutoresizingMaskIntoConstraints = false
        previewSpinner.setAccessibilityLabel("Preview in progress")

        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false
        // One row between the editor and the rows: the strip of results at its leading end,
        // and at its trailing end what belongs to the run and the Results | Execution switch.
        let cluster = NSStackView(views: [statementControl, statementLabel, progressBar, progressLabel, cancelButton, previewSpinner, modeControl])
        cluster.orientation = .horizontal
        cluster.spacing = 8
        cluster.alignment = .centerY
        cluster.translatesAutoresizingMaskIntoConstraints = false
        cluster.setContentHuggingPriority(.required, for: .horizontal)
        cluster.setContentCompressionResistancePriority(.required, for: .horizontal)
        cluster.setCustomSpacing(14, after: previewSpinner)
        cluster.setCustomSpacing(14, after: cancelButton)
        statementLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        header.addSubview(stack)
        header.addSubview(paneLabel)
        header.addSubview(cluster)

        // The line of hints.
        bannerIcon.translatesAutoresizingMaskIntoConstraints = false
        bannerIcon.imageScaling = .scaleProportionallyDown
        banner.addSubview(bannerIcon)
        banner.addSubview(bannerLabel)
        for (button, tag) in [(allowButton, 1), (notNowButton, 0)] {
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.tag = tag
            button.target = self
            button.action = #selector(consentAnswered(_:))
            button.translatesAutoresizingMaskIntoConstraints = false
            banner.addSubview(button)
        }
        allowButton.toolTip = "Preview remote files in this window from now on (Settings has the default)"
        banner.clipsToBounds = true
        bannerHeight = banner.heightAnchor.constraint(equalToConstant: 0)

        // The body: grid, error, message, execution; one of them at a time. The explorer beside it.
        body.translatesAutoresizingMaskIntoConstraints = false
        addChild(grid)
        addChild(execution)
        addChild(explorer)
        buildMessagePanel()
        for sub in [grid.view, execution.view, messagePanel, errorPanel] {
            body.addSubview(sub)
            sub.pin(to: body)
        }
        noRowsLabel.isHidden = true
        body.addSubview(noRowsLabel)
        NSLayoutConstraint.activate([
            noRowsLabel.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            noRowsLabel.topAnchor.constraint(equalTo: body.topAnchor, constant: 64),
        ])
        grid.delegate = self
        grid.onEscape = { [weak self] in
            guard let self, self.state.isHistorical else { return }
            self.delegate?.resultsView(self, view: nil)
        }
        explorer.delegate = self
        errorPanel.runAbove = { [weak self] in
            guard let self else { return }
            self.delegate?.resultsViewRunAbove(self)
        }
        errorPanel.install = { [weak self] name in
            guard let self else { return }
            self.delegate?.resultsView(self, installExtension: name)
        }

        split.isVertical = true
        split.dividerStyle = .thin
        split.delegate = self
        split.translatesAutoresizingMaskIntoConstraints = false
        split.addArrangedSubview(body)
        split.addArrangedSubview(explorer.view)
        explorer.view.isHidden = true           // shown when there is a result to explain and room for it (layoutExplorer)
        split.hidesDivider = true

        // The status line.
        let status = NSView()
        status.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        selectionLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        selectionLabel.alignment = .right
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        previewBadge.font = .systemFont(ofSize: 9, weight: .bold)
        previewBadge.textColor = .controlAccentColor
        previewBadge.setContentHuggingPriority(.required, for: .horizontal)
        previewBadge.toolTip = "The first rows of a live preview, not the whole result. ⌘↩ runs the statement in full."
        status.addSubview(previewBadge)
        status.addSubview(statusLabel)
        status.addSubview(selectionLabel)
        statusLabel.setAccessibilityLabel("Result status")

        headerHeight = header.heightAnchor.constraint(equalToConstant: 32)
        stack.choose = { [weak self] entry in
            guard let self else { return }
            self.delegate?.resultsView(self, view: entry)
        }
        stack.clear = { [weak self] which in
            guard let self else { return }
            self.delegate?.resultsView(self, clearResults: which)
        }
        stack.perform = { [weak self] action, entry in
            guard let self else { return }
            self.delegate?.resultsView(self, perform: action, on: entry)
        }
        let top = WorkbenchTheme.separator(), bottom = WorkbenchTheme.separator()
        for sub in [header, top, banner, split, bottom, status] { root.addSubview(sub) }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            headerHeight,
            cluster.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -10),
            cluster.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            progressBar.widthAnchor.constraint(equalToConstant: 150),
            stack.topAnchor.constraint(equalTo: header.topAnchor),
            stack.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            stack.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: 1),
            stack.trailingAnchor.constraint(equalTo: cluster.leadingAnchor, constant: -8),
            paneLabel.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 12),
            paneLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            paneLabel.trailingAnchor.constraint(lessThanOrEqualTo: cluster.leadingAnchor, constant: -8),

            top.topAnchor.constraint(equalTo: header.bottomAnchor),
            top.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            top.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            banner.topAnchor.constraint(equalTo: top.bottomAnchor),
            banner.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            banner.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bannerHeight,
            bannerIcon.leadingAnchor.constraint(equalTo: banner.leadingAnchor, constant: 12),
            bannerIcon.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
            bannerIcon.widthAnchor.constraint(equalToConstant: 14),
            bannerLabel.leadingAnchor.constraint(equalTo: bannerIcon.trailingAnchor, constant: 6),
            bannerLabel.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
            bannerLabel.trailingAnchor.constraint(lessThanOrEqualTo: banner.trailingAnchor, constant: -12),
            allowButton.leadingAnchor.constraint(equalTo: bannerLabel.trailingAnchor, constant: 10),
            allowButton.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
            notNowButton.leadingAnchor.constraint(equalTo: allowButton.trailingAnchor, constant: 6),
            notNowButton.centerYAnchor.constraint(equalTo: banner.centerYAnchor),

            split.topAnchor.constraint(equalTo: banner.bottomAnchor),
            split.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bottom.topAnchor.constraint(equalTo: split.bottomAnchor),
            bottom.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bottom.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            status.topAnchor.constraint(equalTo: bottom.bottomAnchor),
            status.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            status.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            status.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            status.heightAnchor.constraint(equalToConstant: 24),
            previewBadge.leadingAnchor.constraint(equalTo: status.leadingAnchor, constant: 12),
            previewBadge.centerYAnchor.constraint(equalTo: status.centerYAnchor),
            statusLabel.leadingAnchor.constraint(equalTo: previewBadge.trailingAnchor, constant: 6),
            statusLabel.centerYAnchor.constraint(equalTo: status.centerYAnchor),
            selectionLabel.trailingAnchor.constraint(equalTo: status.trailingAnchor, constant: -12),
            selectionLabel.centerYAnchor.constraint(equalTo: status.centerYAnchor),
            selectionLabel.leadingAnchor.constraint(greaterThanOrEqualTo: statusLabel.trailingAnchor, constant: 12),
            body.widthAnchor.constraint(greaterThanOrEqualToConstant: 200),
        ])
        toast.isHidden = true
        toast.action = { [weak self] in
            self?.dismissToast()
            self?.onShowExtensions?()
        }
        toast.dismiss = { [weak self] in self?.dismissToast() }
        root.addSubview(toast)
        NSLayoutConstraint.activate([
            // Over the last rows, never over the column names (V1); it goes by itself.
            toast.bottomAnchor.constraint(equalTo: split.bottomAnchor, constant: -22),
            toast.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            toast.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -40),
        ])
        view = root
        render()
    }

    // MARK: the notice about extensions

    /// DuckDB installed or loaded an extension by itself: a small notice over the results says
    /// so for a few seconds. Notices that come while one is up are told together.
    func announce(_ change: ExtensionNotice, duration: TimeInterval = 7) {
        _ = view
        let all = toast.isHidden ? change : (toastChange?.merged(with: change) ?? change)
        toastChange = all
        toast.show(all.message, link: "Show Extensions")
        toast.isHidden = false
        NSAccessibility.post(element: toast, notification: .announcementRequested, userInfo: [.announcement: all.message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        toastTimer?.invalidate()
        toastTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismissToast() }
        }
    }

    private func dismissToast() {
        toastTimer?.invalidate()
        toastTimer = nil
        toastChange = nil
        toast.isHidden = true
    }

    private func buildMessagePanel() {
        messagePanel.translatesAutoresizingMaskIntoConstraints = false
        messageIcon.translatesAutoresizingMaskIntoConstraints = false
        messageIcon.setAccessibilityElement(false)         // (an ornament: the line under it says what it stands for)
        messageIcon.contentTintColor = .tertiaryLabelColor
        messageLabel.alignment = .center
        messageDetail.alignment = .center
        messageDetail.maximumNumberOfLines = 0
        messageDetail.lineBreakMode = .byWordWrapping
        let stack = NSStackView(views: [messageIcon, messageLabel, messageDetail])
        stack.orientation = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        messagePanel.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: messagePanel.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: messagePanel.centerYAnchor, constant: -8),
            stack.widthAnchor.constraint(lessThanOrEqualTo: messagePanel.widthAnchor, constant: -48),
        ])
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        layoutExplorer()
    }

    // MARK: the explorer

    private func layoutExplorer() {
        guard isViewLoaded else { return }
        let hasRoom = view.bounds.width >= Self.widthForExplorer
        // Beside an error or a message there is nothing for it to explain (the wish is kept).
        // (While a statement runs it stays as it is: it neither comes for the wait nor goes with it.)
        let visible = isExplorerWanted && hasRoom && !showsExecution && (isWaitingForResult ? isExplorerVisible : hasResultToExplain)
        if visible != isExplorerVisible {
            isExplorerVisible = visible
            // The explorer is always a pane of the split view and hidden when it is not shown
            // (the split view then gives its room to the grid and draws no divider for it).
            // Its panes are never added or removed: a split view whose panes change while
            // the window animates its frames (the sidebar sliding in or out) loses count of
            // them and throws from its next layout.
            explorer.view.isHidden = !visible
            split.hidesDivider = !visible
            if visible { explorerPlaced = false }
            split.needsLayout = true
            split.layoutSubtreeIfNeeded()
            split.needsDisplay = true
        }
        // (Squeezed to less than it can be, by a window that changed its width under it: placed again.)
        if visible, explorerPlaced, explorer.view.frame.width < ColumnExplorerViewController.minimumWidth - 1 { explorerPlaced = false }
        if visible, !explorerPlaced, split.bounds.width > 0 {
            explorerPlaced = true
            split.setHoldingPriority(.defaultLow, forSubviewAt: 0)
            split.setHoldingPriority(.defaultHigh, forSubviewAt: 1)
            split.setPosition(split.bounds.width - ColumnExplorerViewController.preferredWidth - split.dividerThickness, ofDividerAt: 0)
        }
        explorer.model.isActive = visible
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        splitView.bounds.width - ColumnExplorerViewController.minimumWidth
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        max(200, splitView.bounds.width - 460)
    }

    func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool { false }

    // MARK: showing a state

    /// Asks the source for the selected tab's state and shows it.
    func reload() {
        _ = view
        render()
    }

    /// Only the progress of the run changed (ten times a second while a statement runs).
    func reloadProgress() {
        guard let current = source?() else { return }
        showProgress(current.progress, isRunning: current.state.isRunning)
        execution.executionIsChosen = showsExecution
        if case .running = current.state.body {
            execution.show(trace: nil, pipelines: current.pipelines, isRunning: true)
        } else if showsExecution {
            execution.show(trace: current.state.trace, note: current.state.traceNote, pipelines: current.pipelines, isRunning: current.state.isRunning)
        }
    }

    private func render() {
        let current = source?() ?? (state: ResultPaneState(body: .empty), progress: nil, pipelines: nil)
        state = current.state

        // Which of the body's views is up.
        var gridSlot: ResultSlot?
        var showsError = false, showsMessage = false, showsRunning = false
        switch state.body {
        case .grid(let slot):
            gridSlot = slot
        case .error(let presentation):
            showsError = true
            errorPanel.show(presentation)
        case .message(let text):
            showsMessage = true
            messageIcon.image = WorkbenchTheme.symbol(text == "Cancelled" ? "stop.circle" : "checkmark.circle", "", size: 30, weight: .light)
            messageLabel.stringValue = text
            messageDetail.stringValue = ""
        case .empty:
            showsMessage = true
            messageIcon.image = WorkbenchTheme.symbol("tablecells", "", size: 30, weight: .light)
            messageLabel.stringValue = "No result yet"
            messageDetail.stringValue = "Queries are previewed as you type. ⌘↩ runs the statement under the cursor, ⇧⌘↩ all of them."
        case .running:
            showsRunning = true
        }
        let executionUp = showsExecution || showsRunning
        grid.show(gridSlot)
        grid.view.isHidden = gridSlot == nil || executionUp
        grid.view.alphaValue = state.isDimmed ? 0.45 : 1
        errorPanel.isHidden = !showsError || executionUp
        messagePanel.isHidden = !showsMessage || executionUp
        execution.view.isHidden = !executionUp
        execution.executionIsChosen = showsExecution
        execution.show(trace: state.trace, note: state.traceNote, pipelines: current.pipelines, isRunning: state.isRunning)
        // Beside a result without rows there is nothing to explain either: the grid has its
        // column names and one calm line, and the explorer is away until there are rows again.
        let isEmptyResult = gridSlot.map { $0.base.rowCount == 0 } ?? false
        noRowsLabel.isHidden = !isEmptyResult || executionUp
        hasResultToExplain = StatisticsModel.describes(gridSlot?.base)
        isWaitingForResult = showsRunning
        explorer.show(gridSlot?.base)
        explorer.view.alphaValue = state.isDimmed ? 0.6 : 1
        layoutExplorer()

        // The header.
        let several = state.statementCount > 1
        statementControl.isHidden = !several
        statementLabel.isHidden = !several
        statementLabel.stringValue = several ? "Statement \(state.statementIndex + 1) of \(state.statementCount)" : ""
        statementControl.setEnabled(several && !state.isRunning && state.statementIndex > 0, forSegment: 0)
        statementControl.setEnabled(several && !state.isRunning, forSegment: 1)
        showProgress(current.progress, isRunning: state.isRunning)
        if state.isPreviewing, !state.isRunning { previewSpinner.startAnimation(nil) } else { previewSpinner.stopAnimation(nil) }

        // The line of hints.
        if let text = state.banner, !executionUp {
            let isError = state.bannerStyle == .error
            bannerLabel.stringValue = text
            bannerLabel.textColor = isError ? .labelColor : .secondaryLabelColor
            bannerIcon.image = WorkbenchTheme.symbol(isError ? "exclamationmark.triangle.fill" : "info.circle", isError ? "Error" : "Hint", size: 12)
            bannerIcon.contentTintColor = isError ? .systemRed : .secondaryLabelColor
            banner.fill = isError ? NSColor.systemRed.withAlphaComponent(0.12) : NSColor.quaternaryLabelColor.withAlphaComponent(0.08)
            bannerHeight.constant = state.remoteConsent == nil ? 26 : 30
            bannerLabel.toolTip = text
            allowButton.isHidden = state.remoteConsent == nil
            notNowButton.isHidden = state.remoteConsent == nil
        } else {
            bannerHeight.constant = 0
        }
        // The stack of previous results: there once the tab has one.
        let past = history?()
        let entries = past?.entries ?? []
        headerHeight.constant = entries.isEmpty ? 32 : ResultStackView.height
        stack.isHidden = entries.isEmpty
        paneLabel.isHidden = !entries.isEmpty
        paneLabel.stringValue = state.paneTitle
        stack.show(entries, rows: past?.listRows() ?? [], viewed: past?.viewed, hasNewerPreview: past?.hasNewerPreview ?? false, pinsExceedBudget: pinsExceedBudget)
        var isPreviewGrid = false
        if case .grid = state.body, state.source == .preview { isPreviewGrid = true }
        previewBadge.stringValue = isPreviewGrid ? "PREVIEW" : ""
        grid.isPreview = isPreviewGrid
        statusLabel.stringValue = isPreviewGrid && state.status.hasPrefix("Preview · ") ? String(state.status.dropFirst("Preview · ".count)) : state.status
        statusLabel.toolTip = state.status
        resultGridSelectionDidChange(grid)
    }

    private func showProgress(_ progress: RunProgressState?, isRunning: Bool) {
        progressBar.isHidden = !isRunning
        progressLabel.isHidden = !isRunning
        cancelButton.isHidden = !isRunning
        guard isRunning else {
            if indeterminate { progressBar.stopAnimation(nil); indeterminate = false }
            return
        }
        switch progress?.bar ?? .indeterminate {
        case .indeterminate:
            if !indeterminate {
                indeterminate = true
                progressBar.isIndeterminate = true
                progressBar.startAnimation(nil)
            }
        case .determinate(let fraction):
            if indeterminate {
                indeterminate = false
                progressBar.stopAnimation(nil)
                progressBar.isIndeterminate = false
            }
            progressBar.doubleValue = fraction
        }
        progressLabel.stringValue = progress?.label ?? ""
    }

    // MARK: actions

    @objc private func modeChosen(_ sender: Any?) {
        showsExecution = modeControl.selectedSegment == 1
    }

    /// For screenshots: the details of some operators open.
    func openExecutionDetails(ofRows indexes: [Int]) { execution.openDetails(ofRows: indexes) }
    func zoomExecution(toFit: Bool) { if toFit { execution.zoomToFit() } else { execution.setMagnification(1) } }
    func selectRankedOperator(_ place: Int) { execution.selectRanked(place) }
    func setExecutionRun(_ place: Int, open: Bool) { execution.setRun(place, open: open) }
    func selectRankedOperatorInsideRun() -> Bool { execution.selectRankedInsideRun() }

    /// For screenshots: the Execution side.
    func showExecution(_ shows: Bool) {
        _ = view
        modeControl.selectedSegment = shows ? 1 : 0
        modeChosen(nil)
    }

    @objc private func statementStepped(_ sender: Any?) {
        delegate?.resultsView(self, selectStatement: state.statementIndex + (statementControl.selectedSegment == 0 ? -1 : 1))
    }

    @objc private func consentAnswered(_ sender: NSButton) {
        delegate?.resultsView(self, allowRemotePreviews: sender.tag == 1)
    }

    @objc private func cancelPressed(_ sender: Any?) {
        delegate?.resultsViewCancelRun(self)
    }

    // MARK: the grid and the explorer talk to each other

    func resultGrid(_ grid: ResultGridViewController, didClickHeaderOf column: Int) {
        guard case .grid(let slot) = state.body else { return }
        Task { [weak self] in
            await slot.toggleSort(column: column)
            self?.render()
        }
    }

    func resultGridSelectionDidChange(_ grid: ResultGridViewController) {
        if let selection = grid.selection {
            if selection.isSingleCell {
                selectionLabel.stringValue = "row \(Words.count(selection.focus.row + 1))"
            } else {
                var text = "\(Words.count(selection.rows.count)) × \(Words.count(selection.columns.count)) cells"
                if let selected = grid.selectedValues() { text += " · " + SelectionAggregate.summary(values: selected.values, numeric: selected.numeric) }
                selectionLabel.stringValue = text
            }
        } else {
            selectionLabel.stringValue = ""
        }
        explorer.highlight(column: grid.selection.map { $0.columns.count == 1 ? $0.focus.column : nil } ?? nil)
    }

    func resultGrid(_ grid: ResultGridViewController, failedWith error: Error) {
        // The result is gone (its instance was closed): nothing to page from any more.
        statusLabel.stringValue = "The result is no longer available: \((error as? EngineError)?.description ?? error.localizedDescription)"
    }

    func columnExplorer(_ explorer: ColumnExplorerViewController, didChoose column: Int) {
        grid.reveal(column: column)
    }
}

/// An error in place of the grid: what kind, DuckDB's message, where in the statement, and
/// the button that installs a missing extension.
final class ErrorPanelView: NSView {
    var install: ((String) -> Void)?
    var runAbove: (() -> Void)?
    private let runAboveButton = NSButton(title: "Run Statements Above First", target: nil, action: nil)
    private let runAboveHint = WorkbenchTheme.label("This statement may need the ones before it (an ATTACH, a CREATE).", size: 11, color: .secondaryLabelColor)
    private let icon = NSImageView()
    private let title = WorkbenchTheme.label("", size: 15, weight: .semibold)
    private let kind = WorkbenchTheme.label("", size: 12, color: .secondaryLabelColor)
    private let message = NSTextField(wrappingLabelWithString: "")
    private let context = NSTextField(wrappingLabelWithString: "")
    private let contextBox = FilledView(NSColor.quaternaryLabelColor.withAlphaComponent(0.1))
    private let installButton = NSButton(title: "", target: nil, action: nil)
    private let installHint = WorkbenchTheme.label("Then run the statement again.", size: 11, color: .secondaryLabelColor)
    private var extensionName: String?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        icon.image = WorkbenchTheme.symbol("exclamationmark.triangle.fill", "Error", size: 22)
        icon.contentTintColor = .systemRed
        icon.translatesAutoresizingMaskIntoConstraints = false
        message.font = .systemFont(ofSize: 13)
        message.isSelectable = true
        message.maximumNumberOfLines = 14
        message.translatesAutoresizingMaskIntoConstraints = false
        message.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        context.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        context.isSelectable = true
        context.maximumNumberOfLines = 3
        context.lineBreakMode = .byClipping
        context.translatesAutoresizingMaskIntoConstraints = false
        context.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        contextBox.layer?.cornerRadius = 6
        contextBox.addSubview(context)
        context.pin(to: contextBox, insets: NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10))
        installButton.bezelStyle = .rounded
        installButton.controlSize = .large
        installButton.keyEquivalent = ""
        installButton.target = self
        installButton.action = #selector(installPressed(_:))
        installButton.translatesAutoresizingMaskIntoConstraints = false
        installButton.image = WorkbenchTheme.symbol("arrow.down.circle", "", size: 13)
        installButton.imagePosition = .imageLeading
        let installRow = NSStackView(views: [installButton, installHint])
        installRow.spacing = 10
        runAboveButton.bezelStyle = .rounded
        runAboveButton.controlSize = .large
        runAboveButton.target = self
        runAboveButton.action = #selector(runAbovePressed(_:))
        runAboveButton.image = WorkbenchTheme.symbol("arrow.up.to.line", "", size: 12)
        runAboveButton.imagePosition = .imageLeading
        let aboveRow = NSStackView(views: [runAboveButton, runAboveHint])
        aboveRow.spacing = 10
        let texts = NSStackView(views: [title, kind, message, contextBox, installRow, aboveRow])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 6
        texts.setCustomSpacing(2, after: title)
        texts.setCustomSpacing(12, after: kind)
        texts.setCustomSpacing(12, after: message)
        texts.setCustomSpacing(16, after: contextBox)
        texts.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)
        addSubview(texts)
        NSLayoutConstraint.activate([
            icon.topAnchor.constraint(equalTo: topAnchor, constant: 24),
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24),
            icon.widthAnchor.constraint(equalToConstant: 28),
            texts.topAnchor.constraint(equalTo: topAnchor, constant: 22),
            texts.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            texts.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),
            texts.widthAnchor.constraint(lessThanOrEqualToConstant: 720),
            texts.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -12),
        ])
        setAccessibilityLabel("Error")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ presentation: ErrorPresentation) {
        title.stringValue = presentation.title
        kind.stringValue = presentation.kind
        message.stringValue = presentation.message
        if let lines = presentation.context {
            context.stringValue = lines.text
            contextBox.isHidden = false
            contextBox.toolTip = "Line \(lines.lineNumber) of the statement"
        } else {
            contextBox.isHidden = true
        }
        extensionName = presentation.installExtension
        installButton.superview?.isHidden = extensionName == nil
        runAboveButton.superview?.isHidden = !presentation.canRunAbove
        if let extensionName {
            installButton.title = "Install Extension “\(extensionName)”"
            installButton.setAccessibilityLabel("Install the extension \(extensionName)")
        }
    }

    @objc private func runAbovePressed(_ sender: Any?) {
        runAbove?()
    }

    @objc private func installPressed(_ sender: Any?) {
        if let extensionName { install?(extensionName) }
    }
}

/// A small notice that floats over the results for a few seconds: one line, a link, a close button.
final class ToastView: NSView {
    var action: (() -> Void)?
    var dismiss: (() -> Void)?
    private let icon = NSImageView()
    private let label = WorkbenchTheme.label("", size: 12)
    private let link = NSButton(title: "", target: nil, action: nil)
    private let close = NSButton()

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.borderWidth = 0.5
        shadow = {
            let shadow = NSShadow()
            shadow.shadowBlurRadius = 8
            shadow.shadowOffset = NSSize(width: 0, height: -2)
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.18)
            return shadow
        }()
        icon.image = WorkbenchTheme.symbol("puzzlepiece.extension.fill", "Extension", size: 13)
        icon.contentTintColor = .controlAccentColor
        icon.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        link.isBordered = false
        link.target = self
        link.action = #selector(linkPressed(_:))
        link.contentTintColor = .linkColor
        link.font = .systemFont(ofSize: 12, weight: .medium)
        link.translatesAutoresizingMaskIntoConstraints = false
        close.image = WorkbenchTheme.symbol("xmark", "Dismiss", size: 9, weight: .bold)
        close.isBordered = false
        close.contentTintColor = .tertiaryLabelColor
        close.target = self
        close.action = #selector(closePressed(_:))
        close.translatesAutoresizingMaskIntoConstraints = false
        close.setAccessibilityLabel("Dismiss")
        for sub in [icon, label, link, close] { addSubview(sub) }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 32),
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 7),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            link.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 12),
            link.centerYAnchor.constraint(equalTo: centerYAnchor),
            close.leadingAnchor.constraint(equalTo: link.trailingAnchor, constant: 10),
            close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            close.centerYAnchor.constraint(equalTo: centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 14),
        ])
        setAccessibilityRole(.group)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        layer?.borderColor = NSColor.separatorColor.cgColor
    }

    func show(_ text: String, link title: String) {
        label.stringValue = text
        label.toolTip = text
        link.title = title
        setAccessibilityLabel(text)
    }

    @objc private func linkPressed(_ sender: Any?) { action?() }
    @objc private func closePressed(_ sender: Any?) { dismiss?() }
}

/// The grid beside the Column Explorer. With the explorer hidden there is no divider either.
final class ExplorerSplitView: NSSplitView {
    var hidesDivider = false
    override var dividerThickness: CGFloat { hidesDivider ? 0 : super.dividerThickness }
    override func drawDivider(in rect: NSRect) {
        if !hidesDivider { super.drawDivider(in: rect) }
    }
}
