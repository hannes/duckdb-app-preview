// The "Execution" side of the results area: how whatever result is selected was made. The
// trace of a run, the trace of a live preview (marked as the plan of the capped preview), or
// the estimated plan of a statement that is not previewed. The picture takes its design from
// the pages DuckDB itself makes of a profile (Workbench/ProfileGraph.swift has the arithmetic
// and says which): figures of the statement, the operators as boxes in a tree coloured by
// their share of the time, and a list of where the time went. All of it is drawn here, with
// AppKit; one view draws the whole tree, so that a new trace while typing changes the numbers
// in place and nothing flickers or jumps.
import AppKit
import DuckDBEngine
import Workbench

/// The pipelines of the running statement: a chain of operator names and a bar per pipeline.
final class PipelineListView: NSView {
    var pipelines: [PipelineProgress] = [] {
        didSet {
            guard pipelines != oldValue else { return }
            invalidateIntrinsicContentSize()
            needsDisplay = true
            setAccessibilityLabel("Pipelines: " + pipelines.map { "\($0.operators.joined(separator: " to ")), \($0.isFinished ? "finished" : $0.fraction.map { Words.percent($0) } ?? "running")" }.joined(separator: "; "))
        }
    }
    static let rowHeight: CGFloat = 40
    private static let chainFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    private static let smallFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: CGFloat(pipelines.count) * Self.rowHeight)
    }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }

    override func draw(_ dirtyRect: NSRect) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        for (index, pipeline) in pipelines.enumerated() {
            let row = NSRect(x: 0, y: CGFloat(index) * Self.rowHeight, width: bounds.width, height: Self.rowHeight)
            let state = pipeline.isFinished ? "done" : (pipeline.fraction.map { $0 <= 0 ? "waiting" : Words.percent($0) } ?? "running")
            let stateWidth: CGFloat = 52
            let chain = pipeline.operators.joined(separator: "  →  ")
            let waiting = !pipeline.isFinished && (pipeline.fraction ?? 1) <= 0
            (chain as NSString).draw(with: NSRect(x: row.minX, y: row.minY + 6, width: row.width - stateWidth - 8, height: 15), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                     attributes: [.font: Self.chainFont, .foregroundColor: waiting ? NSColor.tertiaryLabelColor : NSColor.labelColor, .paragraphStyle: style])
            let right = NSMutableParagraphStyle()
            right.alignment = .right
            (state as NSString).draw(with: NSRect(x: row.maxX - stateWidth, y: row.minY + 6, width: stateWidth, height: 14), options: [.usesLineFragmentOrigin],
                                     attributes: [.font: Self.smallFont, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: right])
            let track = NSRect(x: row.minX, y: row.minY + 26, width: row.width, height: 4)
            NSColor.quaternaryLabelColor.setFill()
            NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
            let fraction = pipeline.isFinished ? 1 : min(max(pipeline.fraction ?? 0, 0), 1)
            if fraction > 0 {
                (pipeline.isFinished ? NSColor.systemGreen.withAlphaComponent(0.8) : NSColor.controlAccentColor).setFill()
                NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: max(4, track.width * fraction), height: 4), xRadius: 2, yRadius: 2).fill()
            }
        }
    }
}

final class ExecutionViewController: NSViewController {
    private let tree = ProfileTreeView()
    private let scrollView = NSScrollView()
    private let ranking = ProfileRankingViewController()
    private let rankingDivider = WorkbenchTheme.separator(vertical: true)
    private let pipelineView = PipelineListView()
    private let pipelineTitle = WorkbenchTheme.label("Pipelines", size: 11, weight: .semibold, color: .secondaryLabelColor)
    private let notice = WorkbenchTheme.label("", size: 12, color: .secondaryLabelColor)
    private let titleLabel = WorkbenchTheme.label("", size: 12, weight: .semibold)
    private let badge = BadgeLabel()
    private let figures = ProfileFiguresView()
    private let captionLabel = WorkbenchTheme.label("", size: 11, color: .secondaryLabelColor)
    private let zoomControl = NSSegmentedControl(labels: ["Fit", "100%"], trackingMode: .momentary, target: nil, action: nil)
    private let copyButton = NSButton(title: "Copy as Text", target: nil, action: nil)
    private let header = NSView()
    private var headerHeight: NSLayoutConstraint?
    private var treeToEdge: NSLayoutConstraint?
    private var treeToRanking: NSLayoutConstraint?
    private var trace: ExecutionTrace?
    private var showsTree = false
    /// A plan of a new shape has not been put in front of the person yet (the area had no size, or was being laid out).
    private var awaitsFirstView = false
    /// The plan is still as the first view put it: nobody has zoomed or scrolled it. While
    /// that is so, the first view is taken again when the area changes its width (the window,
    /// the list beside the tree, a pane that was laid out before it was seen).
    private var keepsFirstView = false
    private var firstViewWidth: CGFloat = 0

    private static let rankingWidth: CGFloat = 268

    override func loadView() {
        let root = NSView()
        root.setAccessibilityLabel("Execution")

        scrollView.documentView = tree
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 0.25
        scrollView.maxMagnification = 2
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged(_:)), name: NSView.frameDidChangeNotification, object: scrollView.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged(_:)), name: NSScrollView.didEndLiveMagnifyNotification, object: scrollView)
        NotificationCenter.default.addObserver(self, selector: #selector(personMoved(_:)), name: NSScrollView.didEndLiveMagnifyNotification, object: scrollView)
        NotificationCenter.default.addObserver(self, selector: #selector(personMoved(_:)), name: NSScrollView.didLiveScrollNotification, object: scrollView)
        tree.onSelect = { [weak self] index in
            self?.keepsFirstView = false
            self?.ranking.list.selected = index
        }
        ranking.list.onSelect = { [weak self] index in
            self?.keepsFirstView = false
            self?.tree.select(box: index, reveal: true)
        }

        header.translatesAutoresizingMaskIntoConstraints = false
        captionLabel.lineBreakMode = .byTruncatingTail
        captionLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        copyButton.bezelStyle = .rounded
        copyButton.controlSize = .small
        copyButton.target = self
        copyButton.action = #selector(copyAsText(_:))
        copyButton.toolTip = "Copy the operators with their numbers and details"
        copyButton.translatesAutoresizingMaskIntoConstraints = false
        copyButton.setContentHuggingPriority(.required, for: .horizontal)
        copyButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        zoomControl.controlSize = .small
        zoomControl.segmentStyle = .rounded
        zoomControl.target = self
        zoomControl.action = #selector(zoom(_:))
        zoomControl.translatesAutoresizingMaskIntoConstraints = false
        zoomControl.setContentHuggingPriority(.required, for: .horizontal)
        zoomControl.setContentCompressionResistancePriority(.required, for: .horizontal)
        zoomControl.setToolTip("Make the plan as wide as this area", forSegment: 0)
        zoomControl.setToolTip("Show the plan at its own size", forSegment: 1)
        zoomControl.setAccessibilityLabel("Size of the plan")
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        for sub in [titleLabel, badge, figures, captionLabel, zoomControl, copyButton] { header.addSubview(sub) }

        addChild(ranking)
        ranking.view.translatesAutoresizingMaskIntoConstraints = false
        pipelineView.translatesAutoresizingMaskIntoConstraints = false
        notice.alignment = .center
        notice.maximumNumberOfLines = 0
        notice.lineBreakMode = .byWordWrapping

        for sub in [header, scrollView, rankingDivider, ranking.view, pipelineTitle, pipelineView, notice] { root.addSubview(sub) }
        let headerHeight = header.heightAnchor.constraint(equalToConstant: 36)
        self.headerHeight = headerHeight
        let treeToEdge = scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor)
        let treeToRanking = scrollView.trailingAnchor.constraint(equalTo: rankingDivider.leadingAnchor)
        self.treeToEdge = treeToEdge
        self.treeToRanking = treeToRanking
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            headerHeight,
            titleLabel.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 16),
            titleLabel.centerYAnchor.constraint(equalTo: header.topAnchor, constant: 18),
            badge.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 8),
            badge.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            figures.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
            figures.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            figures.heightAnchor.constraint(equalToConstant: 22),
            figures.trailingAnchor.constraint(equalTo: zoomControl.leadingAnchor, constant: -10),
            zoomControl.trailingAnchor.constraint(equalTo: copyButton.leadingAnchor, constant: -8),
            zoomControl.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            copyButton.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -14),
            copyButton.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            captionLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            captionLabel.trailingAnchor.constraint(lessThanOrEqualTo: header.trailingAnchor, constant: -14),
            captionLabel.topAnchor.constraint(equalTo: header.topAnchor, constant: 34),
            scrollView.topAnchor.constraint(equalTo: header.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            treeToEdge,
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            rankingDivider.topAnchor.constraint(equalTo: header.bottomAnchor),
            rankingDivider.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            rankingDivider.trailingAnchor.constraint(equalTo: ranking.view.leadingAnchor),
            ranking.view.topAnchor.constraint(equalTo: header.bottomAnchor),
            ranking.view.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            ranking.view.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            ranking.view.widthAnchor.constraint(equalToConstant: Self.rankingWidth),
            pipelineTitle.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            pipelineTitle.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            pipelineView.topAnchor.constraint(equalTo: pipelineTitle.bottomAnchor, constant: 4),
            pipelineView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            pipelineView.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -20),
            pipelineView.widthAnchor.constraint(lessThanOrEqualToConstant: 620),
            pipelineView.widthAnchor.constraint(equalToConstant: 620).withPriority(.defaultHigh),
            notice.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            notice.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            notice.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -40),
        ])
        view = root
        show(trace: nil, pipelines: nil, isRunning: false)
    }

    /// What there is to show: the trace or plan of what is selected; while the first statement
    /// of a run is going, that it is going.
    /// While a statement runs this view is up on either side of the pane (it has the progress): what it says is
    /// about the side that is chosen, the rows under "Results", the operators under "Execution".
    static func runningWords(executionIsChosen: Bool) -> String {
        executionIsChosen ? "Running… The operators with their times appear when the statement finishes." : "Running… The rows appear when the statement finishes."
    }
    /// The pane's Execution side is the chosen one (set by the pane before it shows a run).
    var executionIsChosen = true

    func show(trace: ExecutionTrace?, note: String? = nil, pipelines: [PipelineProgress]?, isRunning: Bool) {
        _ = view
        // The public API of DuckDB has no progress per pipeline, so the engine reports none and
        // the list is not part of the interface; the mock's canned pipelines show only with the
        // developer switch (`defaults write <bundle id> DeveloperShowPipelines -bool true`).
        let showsPipelines = isRunning && !(pipelines ?? []).isEmpty && UserDefaults.standard.bool(forKey: "DeveloperShowPipelines")
        pipelineView.pipelines = showsPipelines ? pipelines ?? [] : []
        pipelineView.isHidden = !showsPipelines
        pipelineTitle.isHidden = !showsPipelines
        showsTree = !isRunning && trace != nil
        if showsTree, let trace, trace != self.trace {
            // A plan of another shape is looked at from its top again; new numbers in the same plan stay where they are.
            let sameShape = self.trace.map { OperatorTree.rows(of: $0).map(\.path) == OperatorTree.rows(of: trace).map(\.path) } ?? false
            self.trace = trace
            tree.show(trace)
            if let graph = tree.graph {
                ranking.show(graph)
                figures.figures = graph.figures
                captionLabel.stringValue = graph.notice ?? ""
                captionLabel.toolTip = graph.notice
                captionLabel.isHidden = graph.notice == nil
                headerHeight?.constant = graph.notice == nil ? 36 : 56
            }
            titleLabel.stringValue = trace.title
            switch trace.kind {
            case .run: badge.show(nil)
            case .preview(let limit): badge.show(limit.map { "LIMIT \(Words.count($0))" } ?? "PREVIEW", color: .controlAccentColor)
            case .estimated: badge.show("NOT RUN", color: .secondaryLabelColor)
            }
            if !sameShape { awaitsFirstView = true }
        }
        scrollView.isHidden = !showsTree
        header.isHidden = !showsTree
        placeRanking()
        showFirstView()
        if isRunning {
            notice.stringValue = showsPipelines ? "" : ExecutionViewController.runningWords(executionIsChosen: executionIsChosen)
        } else {
            notice.stringValue = showsTree ? "" : note ?? "Nothing to show yet: the execution of a query appears here as you type it or run it with ⌘↩."
        }
        notice.isHidden = notice.stringValue.isEmpty
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        placeRanking()
        updateViewport()
        showFirstView()
    }

    /// A plan is first seen whole in its width: at its own size when that fits beside the
    /// list, else made smaller until it does (down to `smallest`), from its top, with the
    /// operator that produces the result in the middle. Later the person's own zoom and place stay.
    private func showFirstView() {
        guard awaitsFirstView || keepsFirstView, showsTree, tree.graph != nil else { return }
        // (Not before the area is seen: a pane behind another one has a size that means nothing.)
        guard view.window != nil, !view.isHiddenOrHasHiddenAncestor else { return }
        if awaitsFirstView { view.layoutSubtreeIfNeeded() }
        let width = scrollView.frame.width
        guard width > 1, scrollView.frame.height > 1 else { return }
        guard awaitsFirstView || width != firstViewWidth else { return }
        awaitsFirstView = false
        setMagnification(fittingMagnification)
        keepsFirstView = true
        firstViewWidth = width
    }

    /// The person zoomed or scrolled: from here on the plan stays as they put it.
    @objc private func personMoved(_ notification: Notification) { keepsFirstView = false }

    private static let smallest: CGFloat = 0.4

    /// 1 when the plan is no wider than what is seen of it; else what makes it as wide, but not under `smallest`.
    private var fittingMagnification: CGFloat {
        guard let graph = tree.graph, graph.width > 0 else { return 1 }
        // (Beside a scroller that is always there, when the plan is taller than the area.)
        var room = scrollView.frame.width
        if scrollView.scrollerStyle == .legacy { room -= NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) }
        return min(1, max(Self.smallest, room / CGFloat(graph.width)))
    }

    /// The list of where the time went stands beside the tree when there are times and the
    /// area is wide enough for both.
    private func placeRanking() {
        let shows = showsTree && (tree.graph?.isTimed ?? false) && view.bounds.width >= 640
        guard ranking.view.isHidden == shows || treeToRanking?.isActive != shows else { return }
        ranking.view.isHidden = !shows
        rankingDivider.isHidden = !shows
        treeToEdge?.isActive = !shows
        treeToRanking?.isActive = shows
    }

    @objc private func viewportChanged(_ notification: Notification) { updateViewport() }

    /// The tree fills what is seen of it (and stands in the middle of it) when it is smaller.
    private func updateViewport() {
        tree.viewport = scrollView.contentView.bounds.size
    }

    @objc private func zoom(_ sender: NSSegmentedControl) {
        keepsFirstView = false
        if sender.selectedSegment == 0 { zoomToFit() } else { setMagnification(1) }
    }

    /// The plan as wide as what is seen of it, so that a wide plan is only scrolled down; never
    /// larger than its own size, and not so small that nothing can be read (a pinch goes further).
    func zoomToFit() { setMagnification(fittingMagnification) }

    func setMagnification(_ value: CGFloat) {
        scrollView.magnification = value
        updateViewport()
        // (The scrollers come and go with the new size, and with them what is seen.)
        scrollView.tile()
        updateViewport()
        tree.scrollToTop()
    }

    /// For screenshots: opens the details of the operators at these places (counted from the
    /// top of the plan, an operator before its inputs).
    func openDetails(ofRows indexes: [Int]) { tree.open(boxes: indexes) }
    /// For screenshots: the run of cheap operators at this place, opened into its boxes or closed.
    func setRun(_ place: Int, open: Bool) { tree.setRun(place, open: open) }
    /// For screenshots: the operator at this place of the list of where the time went, as a click on it.
    func selectRanked(_ place: Int) {
        guard let graph = tree.graph, graph.ranking.indices.contains(place) else { return }
        ranking.list.selected = graph.ranking[place].box
        keepsFirstView = false
        tree.select(box: graph.ranking[place].box, reveal: true)
    }

    /// For screenshots: the slowest operator that is inside a closed run of cheap operators, chosen in the list. False when there is none.
    @discardableResult
    func selectRankedInsideRun() -> Bool {
        guard let graph = tree.graph, let place = graph.ranking.firstIndex(where: { graph.boxes[$0.box].isHidden }) else { return false }
        selectRanked(place)
        return true
    }

    @objc private func copyAsText(_ sender: Any?) {
        guard let trace else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(OperatorTree.text(of: trace), forType: .string)
    }
}

/// The colours of the picture, each for a light and a dark window.
@MainActor
enum ProfilePalette {
    private static func dynamic(_ light: NSColor, _ dark: NSColor) -> NSColor {
        NSColor(name: nil) { WorkbenchTheme.isDark($0) ? dark : light }
    }
    static func kind(_ kind: OperatorKind) -> NSColor { WorkbenchTheme.color(kind.rgb) }
    /// A box: white on the light window, a step lighter than the dark one.
    static let box = dynamic(.white, WorkbenchTheme.color(0x2a2a2c))
    static let boxBorder = dynamic(WorkbenchTheme.color(0xd9d9d9), WorkbenchTheme.color(0x4a4a4c))
    /// The dashed line of a run of cheap operators.
    static let runBorder = dynamic(WorkbenchTheme.color(0xb4b4b8), WorkbenchTheme.color(0x6a6a6e))
    static let edge = dynamic(WorkbenchTheme.color(0xc4c4c6), WorkbenchTheme.color(0x5a5a5e))
    /// The outline and the bar of an operator that took time: gold, orange, red (DuckDB's page has the same steps).
    static func heat(_ heat: ProfileHeat) -> NSColor? {
        switch heat {
        case .none: return nil
        case .moderate: return dynamic(WorkbenchTheme.color(0xc9b900), WorkbenchTheme.color(0xd6c72a))
        case .high: return dynamic(WorkbenchTheme.color(0xff6900), WorkbenchTheme.color(0xff8a3d))
        case .critical: return dynamic(WorkbenchTheme.color(0xcc0000), WorkbenchTheme.color(0xff5a52))
        }
    }
    /// The same as the colour of a number: dark enough to read on the box.
    static func heatText(_ heat: ProfileHeat) -> NSColor {
        switch heat {
        case .none: return .labelColor
        case .moderate: return dynamic(WorkbenchTheme.color(0x7a6f00), WorkbenchTheme.color(0xe6d84a))
        case .high: return dynamic(WorkbenchTheme.color(0xc24e00), WorkbenchTheme.color(0xff9a57))
        case .critical: return dynamic(WorkbenchTheme.color(0xc00000), WorkbenchTheme.color(0xff6a62))
        }
    }
    /// How much of the heat's colour is mixed into the box.
    static func tint(_ heat: ProfileHeat, dark: Bool) -> CGFloat {
        switch heat {
        case .none: return 0
        case .moderate: return dark ? 0.10 : 0.09
        case .high: return dark ? 0.14 : 0.10
        case .critical: return dark ? 0.18 : 0.10
        }
    }
}

@MainActor
private func drawText(_ string: String, _ font: NSFont, _ color: NSColor, _ rect: NSRect, _ alignment: NSTextAlignment = .left, lineBreak: NSLineBreakMode = .byTruncatingTail) {
    guard rect.width > 4, !string.isEmpty else { return }
    let style = NSMutableParagraphStyle()
    style.alignment = alignment
    style.lineBreakMode = lineBreak
    (string as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
}

/// The figures of the statement as a row of small tiles: "TOTAL TIME 38 ms". Those that do
/// not fit are left out from the end; all of them are in the tooltip.
final class ProfileFiguresView: NSView {
    var figures: [ProfileFigure] = [] {
        didSet {
            guard figures != oldValue else { return }
            needsDisplay = true
            toolTip = figures.isEmpty ? nil : figures.map(\.detail).joined(separator: "\n")
            setAccessibilityValue(figures.map { "\($0.label): \($0.value)" }.joined(separator: ", "))
        }
    }
    private static let labelFont = NSFont.systemFont(ofSize: 9, weight: .semibold)
    private static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("Figures of the statement")
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        var x: CGFloat = 0
        for figure in figures {
            let label = NSAttributedString(string: figure.label.uppercased(), attributes: [.font: Self.labelFont, .foregroundColor: NSColor.secondaryLabelColor, .kern: 0.3])
            let value = NSAttributedString(string: figure.value, attributes: [.font: Self.valueFont, .foregroundColor: NSColor.labelColor])
            let labelWidth = ceil(label.size().width), valueWidth = ceil(value.size().width)
            let width = 8 + labelWidth + 6 + valueWidth + 8
            guard x + width <= bounds.width else { break }
            let tile = NSRect(x: x + 0.5, y: 1.5, width: width - 1, height: bounds.height - 3)
            let path = NSBezierPath(roundedRect: tile, xRadius: 5, yRadius: 5)
            NSColor.labelColor.withAlphaComponent(0.045).setFill()
            path.fill()
            NSColor.separatorColor.setStroke()
            path.lineWidth = 1
            path.stroke()
            let middle = bounds.midY
            label.draw(at: NSPoint(x: x + 8, y: middle - label.size().height / 2 + 0.5))
            value.draw(at: NSPoint(x: x + 8 + labelWidth + 6, y: middle - value.size().height / 2))
            x += width + 6
        }
    }
}

/// The operators as boxes in a tree, drawn as one view: the operator that produces the result
/// on top, its inputs below, lines between them as wide as the rows that flow. A box is tinted
/// and outlined by its share of the time. A click selects a box and opens what DuckDB says
/// about the operator.
final class ProfileTreeView: NSView {
    private(set) var graph: ProfileGraph?
    private var trace: ExecutionTrace?
    private let metrics = ProfileGraph.Metrics()
    /// The boxes whose details are open, by place in the tree and name: they stay open while
    /// the plan keeps its shape, from one preview to the next.
    private var open: Set<String> = []
    /// The runs of cheap operators that are opened into their boxes, by the key of their first operator.
    private var openRuns: Set<String> = []
    private var selectedKey: String?
    /// The box that was selected (its index), or `nil` when none is.
    var onSelect: ((Int?) -> Void)?
    /// How much of the view is seen: the picture fills it and stands in the middle of its width.
    var viewport: NSSize = .zero { didSet { if viewport != oldValue { place() } } }
    /// Where the picture's origin is in the view.
    private var offset = NSPoint.zero

    private static let titleFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    private static let subtitleFont = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
    private static let labelFont = NSFont.systemFont(ofSize: 8.5, weight: .semibold)
    private static let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
    private static let smallFont = NSFont.systemFont(ofSize: 10.5)
    private static let percentFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)
    private static let detailFont = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
    fileprivate static let runFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
    fileprivate static let runNumberFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)

    override var isFlipped: Bool { true }

    func show(_ trace: ExecutionTrace) {
        self.trace = trace
        rebuild()
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Operators of the statement")
        setAccessibilityValue(OperatorTree.text(of: trace))
    }

    private func rebuild() {
        guard let trace else { return }
        var graph = ProfileGraph(trace, open: open, openRuns: openRuns, metrics: metrics)
        let keys = Set(graph.boxes.map(\.key)), runKeys = Set(graph.runs.map(\.key))
        if !open.isSubset(of: keys) || !openRuns.isSubset(of: runKeys) {
            open.formIntersection(keys)
            openRuns.formIntersection(runKeys)
            graph = ProfileGraph(trace, open: open, openRuns: openRuns, metrics: metrics)
        }
        if let selectedKey, !keys.contains(selectedKey) { self.selectedKey = nil }
        self.graph = graph
        place()
        onSelect?(selectedIndex)
    }

    private var selectedIndex: Int? { selectedKey.flatMap { key in graph?.boxes.firstIndex { $0.key == key } } }

    private func place() {
        guard let graph else { return }
        let size = NSSize(width: max(ceil(CGFloat(graph.width)), viewport.width), height: max(ceil(CGFloat(graph.height)), viewport.height))
        if frame.size != size { setFrameSize(size) }
        offset = NSPoint(x: floor((size.width - CGFloat(graph.width)) / 2), y: 0)
        removeAllToolTips()
        for (index, box) in graph.boxes.enumerated() where !box.isHidden {
            addToolTip(rect(box.frame), owner: self, userData: UnsafeMutableRawPointer(bitPattern: index + 1))
        }
        // (A run's tooltips are told from the boxes' by a negative number.)
        for (index, run) in graph.runs.enumerated() {
            addToolTip(rect(run.frame), owner: self, userData: UnsafeMutableRawPointer(bitPattern: -(index + 1)))
        }
        needsDisplay = true
    }

    private func rect(_ frame: ProfileRect) -> NSRect {
        NSRect(x: offset.x + CGFloat(frame.x), y: offset.y + CGFloat(frame.y), width: CGFloat(frame.width), height: CGFloat(frame.height))
    }

    func open(boxes indexes: [Int]) {
        guard let graph else { return }
        for index in indexes where graph.boxes.indices.contains(index) && graph.boxes[index].hasDetails {
            open.insert(graph.boxes[index].key)
            if let run = graph.boxes[index].run { openRuns.insert(graph.runs[run].key) }
        }
        rebuild()
    }

    /// For screenshots: opens or closes the run of cheap operators at this place (counted from the top of the plan).
    func setRun(_ place: Int, open isOpen: Bool) {
        guard let graph, graph.runs.indices.contains(place) else { return }
        if isOpen { openRuns.insert(graph.runs[place].key) } else { openRuns.remove(graph.runs[place].key) }
        rebuild()
    }

    /// Marks a box. One that is inside a closed run of cheap operators is shown first: the run opens.
    func select(box index: Int?, reveal: Bool) {
        guard var graph else { return }
        selectedKey = index.flatMap { graph.boxes.indices.contains($0) ? graph.boxes[$0].key : nil }
        if let index = selectedIndex, graph.boxes[index].isHidden, let run = graph.boxes[index].run {
            openRuns.insert(graph.runs[run].key)
            rebuild()
            guard let rebuilt = self.graph else { return }
            graph = rebuilt
        }
        needsDisplay = true
        if reveal, let index = selectedIndex { scrollToVisible(rect(graph.boxes[index].frame).insetBy(dx: -24, dy: -24)) }
    }

    func scrollToTop() {
        guard let graph, let root = graph.boxes.first else { return }
        // The top of the plan, with the operator that produces the result in the middle of what is seen.
        let x = max(0, rect(root.frame).midX - viewport.width / 2)
        scroll(NSPoint(x: min(x, max(0, frame.width - viewport.width)), y: 0))
    }

    override func mouseDown(with event: NSEvent) {
        guard let graph else { return }
        let point = convert(event.locationInWindow, from: nil)
        // A click on a run of cheap operators opens it into its boxes; one on its header closes it.
        if let run = graph.run(atX: Double(point.x - offset.x), y: Double(point.y - offset.y)) {
            let key = graph.runs[run].key
            if openRuns.contains(key) { openRuns.remove(key) } else { openRuns.insert(key) }
            // (A box that goes out of sight with its run is not the selected one any more.)
            if let selected = selectedIndex, graph.boxes[selected].run == run, graph.runs[run].isOpen { selectedKey = nil }
            rebuild()
            return
        }
        guard let index = graph.box(atX: Double(point.x - offset.x), y: Double(point.y - offset.y)) else {
            selectedKey = nil
            needsDisplay = true
            onSelect?(nil)
            return
        }
        let box = graph.boxes[index]
        selectedKey = box.key
        if box.hasDetails {
            if open.contains(box.key) { open.remove(box.key) } else { open.insert(box.key) }
        }
        rebuild()
    }

    @objc func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData: UnsafeMutableRawPointer?) -> String {
        let number = Int(bitPattern: userData)
        guard let graph else { return "" }
        if number < 0 {
            guard graph.runs.indices.contains(-number - 1) else { return "" }
            let run = graph.runs[-number - 1]
            return run.description + "\n" + (run.isOpen ? "Click to show them as one again." : "Click to show each of them.")
        }
        guard graph.boxes.indices.contains(number - 1) else { return "" }
        return graph.boxes[number - 1].description
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let graph else { return }
        let dark = WorkbenchTheme.isDark(effectiveAppearance)

        // The lines first: the boxes stand on their ends.
        ProfilePalette.edge.setStroke()
        for edge in graph.edges {
            let start = NSPoint(x: offset.x + CGFloat(edge.startX), y: offset.y + CGFloat(edge.startY))
            let end = NSPoint(x: offset.x + CGFloat(edge.endX), y: offset.y + CGFloat(edge.endY))
            let path = NSBezierPath()
            path.lineWidth = CGFloat(edge.width)
            path.lineCapStyle = .butt
            path.move(to: start)
            path.curve(to: end, controlPoint1: NSPoint(x: start.x, y: start.y + CGFloat(edge.bend)), controlPoint2: NSPoint(x: end.x, y: end.y - CGFloat(edge.bend)))
            path.stroke()
        }

        let m = metrics
        for run in graph.runs { draw(run, dark: dark) }
        for box in graph.boxes where !box.isHidden {
            let frame = rect(box.frame)
            guard frame.insetBy(dx: -6, dy: -6).intersects(dirtyRect) else { continue }
            let outline = NSBezierPath(roundedRect: frame.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
            let heat = ProfilePalette.heat(box.heat)
            let kind = ProfilePalette.kind(box.kind)

            NSGraphicsContext.saveGraphicsState()
            outline.addClip()
            ProfilePalette.box.setFill()
            frame.fill()
            if let heat {
                heat.withAlphaComponent(ProfilePalette.tint(box.heat, dark: dark)).setFill()
                frame.fill(using: .sourceOver)
            }
            // From the separator down the box is the operator's details, a shade apart.
            if let separator = box.parts.first(where: { $0.content == .separator }) {
                let top = frame.minY + CGFloat(separator.y) + 4
                NSColor.labelColor.withAlphaComponent(dark ? 0.06 : 0.035).setFill()
                NSRect(x: frame.minX, y: top, width: frame.width, height: frame.maxY - top).fill(using: .sourceOver)
                NSColor.separatorColor.setFill()
                NSRect(x: frame.minX, y: top, width: frame.width, height: 1).fill(using: .sourceOver)
            }
            kind.setFill()
            NSRect(x: frame.minX, y: frame.minY, width: 4, height: frame.height).fill()
            NSGraphicsContext.restoreGraphicsState()

            (heat ?? ProfilePalette.boxBorder).setStroke()
            outline.lineWidth = heat == nil ? 1 : 1.5
            outline.stroke()
            if box.key == selectedKey {
                let ring = NSBezierPath(roundedRect: frame.insetBy(dx: -2, dy: -2), xRadius: 10, yRadius: 10)
                ring.lineWidth = 2.5
                NSColor.controlAccentColor.setStroke()
                ring.stroke()
            }

            let left = frame.minX + CGFloat(m.leading)
            let inner = frame.width - CGFloat(m.leading + m.trailing)
            for part in box.parts {
                let y = frame.minY + CGFloat(part.y)
                switch part.content {
                case .heading:
                    drawText(box.title, Self.titleFont, .labelColor, NSRect(x: left, y: y, width: inner - (box.hasDetails ? 16 : 0), height: CGFloat(m.titleHeight)))
                    if let subtitle = box.subtitle {
                        drawText(subtitle, Self.subtitleFont, .secondaryLabelColor, NSRect(x: left, y: y + CGFloat(m.titleHeight), width: inner, height: CGFloat(m.subtitleHeight)))
                    }
                    if box.hasDetails {
                        // A small chevron: down when closed (there is more), up when open.
                        let centre = NSPoint(x: frame.maxX - CGFloat(m.trailing) - 4, y: y + 8.5)
                        let chevron = NSBezierPath()
                        chevron.lineWidth = 1.4
                        chevron.lineCapStyle = .round
                        chevron.lineJoinStyle = .round
                        let tip: CGFloat = box.isOpen ? -2 : 2
                        chevron.move(to: NSPoint(x: centre.x - 3.5, y: centre.y - tip))
                        chevron.line(to: NSPoint(x: centre.x, y: centre.y + tip))
                        chevron.line(to: NSPoint(x: centre.x + 3.5, y: centre.y - tip))
                        NSColor.tertiaryLabelColor.setStroke()
                        chevron.stroke()
                    }
                case .metrics:
                    for metric in box.metrics {
                        let x = frame.minX + CGFloat(metric.x)
                        drawText(metric.label, Self.labelFont, .tertiaryLabelColor, NSRect(x: x, y: y + 2, width: CGFloat(metric.width) - 4, height: 11))
                        let color: NSColor = metric.role == .time ? ProfilePalette.heatText(box.heat) : metric.role == .rows ? .labelColor : .secondaryLabelColor
                        drawText(metric.value, Self.numberFont, color, NSRect(x: x, y: y + 12, width: CGFloat(metric.width) - 4, height: 16))
                    }
                case .bar:
                    let percentWidth: CGFloat = 40
                    let track = NSRect(x: left, y: y + 4, width: inner - percentWidth, height: 4)
                    NSColor.labelColor.withAlphaComponent(0.09).setFill()
                    NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
                    if box.fraction > 0 {
                        (heat ?? NSColor.secondaryLabelColor).setFill()
                        NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: max(3, track.width * CGFloat(min(1, box.fraction))), height: 4), xRadius: 2, yRadius: 2).fill()
                    }
                    drawText(Words.percent(box.fraction), Self.percentFont, box.heat == .none ? .secondaryLabelColor : ProfilePalette.heatText(box.heat),
                             NSRect(x: track.maxX, y: y - 1, width: percentWidth, height: 13), .right)
                case .note(let note):
                    drawText(note, Self.smallFont, .systemOrange, NSRect(x: left, y: y, width: inner, height: CGFloat(part.height)))
                case .separator:
                    break
                case .summary(let key, let value):
                    if key.isEmpty {
                        drawText(value, Self.smallFont, .tertiaryLabelColor, NSRect(x: left, y: y, width: inner, height: CGFloat(part.height)))
                    } else {
                        let keyWidth: CGFloat = 62
                        drawText(key, Self.smallFont, .secondaryLabelColor, NSRect(x: left, y: y, width: keyWidth, height: CGFloat(part.height)))
                        drawText(value, Self.detailFont, .labelColor, NSRect(x: left + keyWidth + 4, y: y, width: inner - keyWidth - 4, height: CGFloat(part.height)))
                    }
                case .detailKey(let key):
                    drawText(key.uppercased(), Self.labelFont, .tertiaryLabelColor, NSRect(x: left, y: y + 3, width: inner, height: 11))
                case .detailLine(let line):
                    drawText(line, Self.detailFont, .labelColor, NSRect(x: left, y: y, width: inner + CGFloat(m.trailing) - 4, height: CGFloat(part.height)), lineBreak: .byClipping)
                }
            }
        }
    }
}

extension ProfileTreeView {
    /// A run of cheap operators: closed, one node with a dot per operator, how many they are
    /// and their time together; open, the same as a header over its boxes, with a dashed
    /// line around all of them.
    fileprivate func draw(_ run: ProfileRun, dark: Bool) {
        let dashes: [CGFloat] = [4, 3]
        if let outline = run.outline {
            let path = NSBezierPath(roundedRect: rect(outline).insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12)
            NSColor.labelColor.withAlphaComponent(dark ? 0.05 : 0.03).setFill()
            path.fill()
            path.setLineDash(dashes, count: 2, phase: 0)
            path.lineWidth = 1
            ProfilePalette.runBorder.setStroke()
            path.stroke()
        }
        let frame = rect(run.frame)
        if !run.isOpen {
            let path = NSBezierPath(roundedRect: frame.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
            ProfilePalette.box.setFill()
            path.fill()
            NSColor.labelColor.withAlphaComponent(dark ? 0.05 : 0.03).setFill()
            path.fill()
            path.setLineDash(dashes, count: 2, phase: 0)
            path.lineWidth = 1
            ProfilePalette.runBorder.setStroke()
            path.stroke()
        }
        let middle = frame.midY
        var x = frame.minX + (run.isOpen ? 6 : 12)
        // A dot per operator in the colour of its kind; beyond eight, the eighth stands for the rest.
        for kind in run.kinds.prefix(8) {
            ProfilePalette.kind(kind).setFill()
            NSBezierPath(ovalIn: NSRect(x: x, y: middle - 3.5, width: 7, height: 7)).fill()
            x += 10
        }
        let chevronRoom: CGFloat = 20
        let words = NSMutableAttributedString(string: run.title, attributes: [.font: Self.runFont, .foregroundColor: NSColor.labelColor])
        words.append(NSAttributedString(string: "  ·  " + Words.elapsed(run.seconds), attributes: [.font: Self.runNumberFont, .foregroundColor: NSColor.secondaryLabelColor]))
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        words.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: words.length))
        words.draw(with: NSRect(x: x + 4, y: middle - 7.5, width: max(0, frame.maxX - chevronRoom - x - 4), height: 15), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        // The chevron: down while closed (there is more), up while open.
        let centre = NSPoint(x: frame.maxX - (run.isOpen ? 10 : 16), y: middle + 0.5)
        let chevron = NSBezierPath()
        chevron.lineWidth = 1.4
        chevron.lineCapStyle = .round
        chevron.lineJoinStyle = .round
        let tip: CGFloat = run.isOpen ? -2 : 2
        chevron.move(to: NSPoint(x: centre.x - 3.5, y: centre.y - tip))
        chevron.line(to: NSPoint(x: centre.x, y: centre.y + tip))
        chevron.line(to: NSPoint(x: centre.x + 3.5, y: centre.y - tip))
        NSColor.secondaryLabelColor.setStroke()
        chevron.stroke()
    }
}

/// The share of each kind of operator in the statement's time, as one bar in the kinds' colours.
final class ProfileKindBarView: NSView {
    var kinds: [ProfileKindShare] = [] {
        didSet {
            needsDisplay = true
            let words = kinds.filter { $0.seconds > 0 }.sorted { $0.seconds > $1.seconds }.map { "\($0.kind.label) (\($0.count)): \(Words.percent($0.fraction))" }
            toolTip = words.isEmpty ? nil : words.joined(separator: "\n")
            setAccessibilityValue(words.joined(separator: ", "))
        }
    }
    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("Time by kind of operator")
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let bar = bounds
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: bar, xRadius: bar.height / 2, yRadius: bar.height / 2).addClip()
        NSColor.labelColor.withAlphaComponent(0.09).setFill()
        bar.fill()
        var x = bar.minX
        for share in kinds where share.fraction > 0 {
            let width = bar.width * CGFloat(share.fraction)
            ProfilePalette.kind(share.kind).setFill()
            // A hairline of the track between two kinds.
            NSRect(x: x, y: bar.minY, width: max(0, width - 1), height: bar.height).fill()
            x += width
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// Beside the tree: where the time went. The kinds of operators as one bar, then every
/// operator with its time, the slowest first. A click on a row shows its box.
final class ProfileRankingViewController: NSViewController {
    let list = ProfileRankingView()
    private let kindBar = ProfileKindBarView()
    private let scrollView = NSScrollView()

    override func loadView() {
        let root = NSView()
        let title = WorkbenchTheme.label("Where the time went", size: 11, weight: .semibold, color: .secondaryLabelColor)
        scrollView.documentView = list
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        list.autoresizingMask = [.width]
        for sub in [title, kindBar, scrollView] { root.addSubview(sub) }
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            title.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            title.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -14),
            kindBar.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 7),
            kindBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            kindBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            kindBar.heightAnchor.constraint(equalToConstant: 6),
            scrollView.topAnchor.constraint(equalTo: kindBar.bottomAnchor, constant: 6),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        root.setAccessibilityLabel("Where the time went")
        view = root
    }

    func show(_ graph: ProfileGraph) {
        _ = view
        kindBar.kinds = graph.kinds
        list.ranking = graph.ranking
    }
}

final class ProfileRankingView: NSView {
    var ranking: [ProfileRank] = [] {
        didSet {
            guard ranking != oldValue else { return }
            setFrameSize(NSSize(width: frame.width, height: CGFloat(ranking.count) * Self.rowHeight + 6))
            needsDisplay = true
            setAccessibilityElement(true)
            setAccessibilityRole(.list)
            setAccessibilityLabel("Operators by time")
            setAccessibilityValue(ranking.map { "\($0.title)\($0.subtitle.map { " " + $0 } ?? ""): \(Words.elapsed($0.seconds)), \(Words.percent($0.fraction))" }.joined(separator: "; "))
        }
    }
    /// The box that is selected in the tree (its index), marked here.
    var selected: Int? {
        didSet {
            guard selected != oldValue else { return }
            needsDisplay = true
            if let row = ranking.firstIndex(where: { $0.box == selected }) { scrollToVisible(rowRect(row)) }
        }
    }
    /// A click on a row: the index of its box.
    var onSelect: ((Int) -> Void)?

    static let rowHeight: CGFloat = 36
    private static let titleFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
    private static let subtitleFont = NSFont.systemFont(ofSize: 10.5)
    private static let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    private static let percentFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)

    override var isFlipped: Bool { true }

    private func rowRect(_ row: Int) -> NSRect {
        NSRect(x: 0, y: CGFloat(row) * Self.rowHeight, width: bounds.width, height: Self.rowHeight)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let row = Int(point.y / Self.rowHeight)
        guard point.y >= 0, ranking.indices.contains(row) else { return }
        selected = ranking[row].box
        onSelect?(ranking[row].box)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = newSize.width != frame.width
        super.setFrameSize(newSize)
        if widthChanged { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        for (index, rank) in ranking.enumerated() {
            let row = rowRect(index)
            guard row.intersects(dirtyRect) else { continue }
            if rank.box == selected {
                NSColor.controlAccentColor.withAlphaComponent(0.16).setFill()
                NSBezierPath(roundedRect: row.insetBy(dx: 6, dy: 1), xRadius: 6, yRadius: 6).fill()
            }
            let left = row.minX + 14, right = row.maxX - 14
            ProfilePalette.kind(rank.kind).setFill()
            NSBezierPath(ovalIn: NSRect(x: left, y: row.minY + 9, width: 7, height: 7)).fill()
            let percentWidth: CGFloat = 42, timeWidth: CGFloat = 58
            let percentColor = rank.heat == .none ? NSColor.secondaryLabelColor : ProfilePalette.heatText(rank.heat)
            drawText(Words.percent(rank.fraction), Self.percentFont, percentColor, NSRect(x: right - percentWidth, y: row.minY + 5, width: percentWidth, height: 15), .right)
            drawText(Words.elapsed(rank.seconds), Self.numberFont, .labelColor, NSRect(x: right - percentWidth - timeWidth, y: row.minY + 5, width: timeWidth, height: 15), .right)
            // The name, and the operator behind a table's name, on one line.
            let nameLeft = left + 13
            let nameWidth = right - percentWidth - timeWidth - 4 - nameLeft
            let name = NSMutableAttributedString(string: rank.title, attributes: [.font: Self.titleFont, .foregroundColor: NSColor.labelColor])
            if let subtitle = rank.subtitle {
                name.append(NSAttributedString(string: "  " + subtitle, attributes: [.font: Self.subtitleFont, .foregroundColor: NSColor.secondaryLabelColor]))
            }
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            name.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: name.length))
            name.draw(with: NSRect(x: nameLeft, y: row.minY + 5, width: max(0, nameWidth), height: 15), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            let track = NSRect(x: nameLeft, y: row.minY + 25, width: right - nameLeft, height: 3)
            NSColor.labelColor.withAlphaComponent(0.09).setFill()
            NSBezierPath(roundedRect: track, xRadius: 1.5, yRadius: 1.5).fill()
            if rank.share > 0 {
                (ProfilePalette.heat(rank.heat) ?? NSColor.secondaryLabelColor).setFill()
                NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: max(2, track.width * CGFloat(min(1, rank.share))), height: 3), xRadius: 1.5, yRadius: 1.5).fill()
            }
        }
    }
}

/// A few words in a rounded outline ("LIMIT 1,000", "NOT RUN").
private final class BadgeLabel: NSView {
    private let label = WorkbenchTheme.label("", size: 9.5, weight: .semibold)
    private var color = NSColor.secondaryLabelColor

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 1.5),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1.5),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ text: String?, color: NSColor = .secondaryLabelColor) {
        isHidden = text == nil
        label.stringValue = text ?? ""
        label.textColor = color
        self.color = color
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        color.withAlphaComponent(0.6).setStroke()
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
        path.lineWidth = 1
        path.stroke()
    }
}

extension NSLayoutConstraint {
    func withPriority(_ priority: NSLayoutConstraint.Priority) -> NSLayoutConstraint {
        self.priority = priority
        return self
    }
}
