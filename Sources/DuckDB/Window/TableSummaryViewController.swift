// The summary of a table or view in the main area (the window's one transient tab): a header
// with what it is and what can be done with it, its columns with a profile of each, its
// first rows in the standard grid, and its definition. The data is Workbench's
// `TableSummaryModel`; every part is drawn as soon as it is there.
import AppKit
import DuckDBEngine
import Workbench

@MainActor
protocol TableSummaryDelegate: AnyObject {
    /// "Query": a query tab on the object; the summary's tab stays.
    func tableSummaryQuery(_ summary: TableSummaryViewController)
    /// "Keep": the transient tab becomes a query tab.
    func tableSummaryKeep(_ summary: TableSummaryViewController)
    /// "Summarize": SUMMARIZE as an explicit run in a query tab.
    func tableSummarySummarize(_ summary: TableSummaryViewController)
}

final class TableSummaryViewController: NSViewController, ResultGridDelegate {
    enum Section { case rows, definition }

    weak var delegate: TableSummaryDelegate?
    private let model: TableSummaryModel
    private let syntax: SQLSyntax
    let grid = ResultGridViewController()
    private let scrollView = NSScrollView()
    private let stack = NSStackView()

    private let icon = NSImageView()
    private let nameLabel = WorkbenchTheme.label("", size: 18, weight: .semibold)
    private let factsLabel = WorkbenchTheme.label("", size: 12, color: .secondaryLabelColor)
    private let commentLabel = WorkbenchTheme.label("", size: 12.5, color: .labelColor)
    private let countSpinner = WorkbenchTheme.progress("Counting the rows")

    private let columnsTitle = WorkbenchTheme.label("Columns", size: 13, weight: .semibold)
    private let basisLabel = WorkbenchTheme.label("", size: 11, color: .secondaryLabelColor)
    let columnsView = SummaryColumnsView()

    private let rowsTitle = WorkbenchTheme.label("First rows", size: 13, weight: .semibold)
    private let rowsBox = NSView()
    private let rowsState = SummaryStateView()
    private var rowsHeight: NSLayoutConstraint!

    private let definitionToggle = NSButton()
    private let definitionCopy = NSButton(title: "Copy", target: nil, action: nil)
    private let definitionBox = FilledView()
    private let definitionText = NSTextField(wrappingLabelWithString: "")
    private var definitionHeader: NSView!
    private var rowsHeader: NSView!
    /// Open or shut by hand for the object on screen; `nil`: as its kind has it (a view's is open).
    private var definitionChosen: Bool?
    private var shownPath: [String]?
    private var shownDefinition: String?
    private var shownDark: Bool?

    init(model: TableSummaryModel, syntax: SQLSyntax) {
        self.model = model
        self.syntax = syntax
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func button(_ title: String, _ action: Selector, tip: String) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        button.controlSize = .regular
        button.toolTip = tip
        return button
    }

    private func row(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .firstBaseline
        row.spacing = spacing
        return row
    }

    override func loadView() {
        let root = SummaryRootView()
        root.onAppearanceChange = { [weak self] in self?.refresh() }

        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.contentTintColor = .secondaryLabelColor
        nameLabel.isSelectable = true
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        commentLabel.lineBreakMode = .byWordWrapping
        commentLabel.maximumNumberOfLines = 4
        commentLabel.isSelectable = true
        commentLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        countSpinner.style = .spinning
        countSpinner.controlSize = .mini
        countSpinner.isDisplayedWhenStopped = false
        let title = NSStackView(views: [icon, nameLabel])
        title.spacing = 8
        title.alignment = .centerY
        let facts = NSStackView(views: [factsLabel, countSpinner])
        facts.spacing = 6
        facts.alignment = .centerY

        let keep = button("Keep", #selector(keepPressed(_:)), tip: "Keep as a query tab (a double click on the tab does the same)")
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let actions = NSStackView(views: [
            button("Query", #selector(queryPressed(_:)), tip: "A new query tab on it (Return in the sidebar)"),
            button("Copy Name", #selector(copyName(_:)), tip: "Its name as a statement writes it"),
            button("Copy SELECT", #selector(copySelect(_:)), tip: "A SELECT that names every column"),
            button("Summarize", #selector(summarizePressed(_:)), tip: "Runs SUMMARIZE in a query tab"),
            spacer, keep,
        ])
        actions.spacing = 8
        let header = NSStackView(views: [title, facts, commentLabel, actions])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 6
        header.setCustomSpacing(10, after: commentLabel)
        header.setCustomSpacing(10, after: facts)

        let columnsHeader = row([columnsTitle, basisLabel])
        rowsHeader = row([rowsTitle])

        rowsBox.translatesAutoresizingMaskIntoConstraints = false
        rowsBox.wantsLayer = true
        rowsBox.layer?.cornerRadius = 6
        rowsBox.layer?.borderWidth = 0.5
        rowsBox.layer?.masksToBounds = true
        addChild(grid)
        grid.delegate = self
        rowsBox.addSubview(grid.view)
        grid.view.pin(to: rowsBox)
        rowsBox.addSubview(rowsState)
        rowsState.pin(to: rowsBox)
        rowsState.onRun = { [weak self] in self?.model.runAnyway() }
        rowsHeight = rowsBox.heightAnchor.constraint(equalToConstant: 120)
        rowsHeight.isActive = true

        definitionToggle.bezelStyle = .disclosure
        definitionToggle.setButtonType(.pushOnPushOff)
        definitionToggle.title = ""
        definitionToggle.target = self
        definitionToggle.action = #selector(toggleDefinition(_:))
        definitionToggle.setAccessibilityLabel("Show the definition")
        definitionCopy.bezelStyle = .rounded
        definitionCopy.controlSize = .small
        definitionCopy.target = self
        definitionCopy.action = #selector(copyDefinition(_:))
        let definitionTitle = WorkbenchTheme.label("Definition", size: 13, weight: .semibold)
        let definitionRow = NSStackView(views: [definitionToggle, definitionTitle, definitionCopy])
        definitionRow.spacing = 6
        definitionRow.alignment = .centerY
        definitionRow.setCustomSpacing(12, after: definitionTitle)
        definitionHeader = definitionRow
        definitionText.isSelectable = true
        definitionText.translatesAutoresizingMaskIntoConstraints = false
        definitionText.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        definitionText.setAccessibilityLabel("Definition")
        definitionBox.translatesAutoresizingMaskIntoConstraints = false
        definitionBox.wantsLayer = true
        definitionBox.layer?.cornerRadius = 6
        definitionBox.addSubview(definitionText)
        definitionText.pin(to: definitionBox, insets: NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12))

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 24, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        for sub in [header, columnsHeader, columnsView, rowsHeader, rowsBox, definitionRow, definitionBox] as [NSView] { stack.addArrangedSubview(sub) }
        stack.setCustomSpacing(20, after: header)
        stack.setCustomSpacing(20, after: columnsView)
        stack.setCustomSpacing(20, after: rowsBox)
        for wide in [header, columnsView, rowsBox, definitionBox] as [NSView] {
            wide.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true
        }

        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        stack.pin(to: document)
        scrollView.documentView = document
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            document.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),
        ])
        root.addSubview(scrollView)
        scrollView.pin(to: root)
        root.setAccessibilityLabel("Table summary")
        view = root
        refresh()
    }

    // MARK: what the model has

    /// Draws what the model has now. Called after every change of it.
    func refresh() {
        guard isViewLoaded, let target = model.target else { return }
        if shownPath != target.path {
            shownPath = target.path
            definitionChosen = nil
            scrollView.contentView.scroll(to: .zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
        let isView = target.kind == .view
        icon.image = WorkbenchTheme.symbol(isView ? "eye" : "tablecells", isView ? "View" : "Table", size: 17, weight: .medium)
        nameLabel.stringValue = target.qualifiedName
        var facts = [isView ? "View" : "Table"]
        switch model.rowCount {
        case .exact(let count): facts.append(Words.rows(count))
        case .estimate(let count), .counting(let count?): facts.append("about " + Words.rows(count))
        case .unknown, .counting(nil): break
        }
        facts.append(Words.columns(target.columns.count))
        if target.databasePath == nil, !target.isMainDatabase { facts.append("in memory") }
        factsLabel.stringValue = facts.joined(separator: " · ")
        if case .counting = model.rowCount { countSpinner.startAnimation(nil) } else { countSpinner.stopAnimation(nil) }
        commentLabel.stringValue = model.comment ?? ""
        commentLabel.isHidden = model.comment == nil

        // The columns: from the catalog at once, their profile as it arrives.
        let cards = model.statistics.cards
        columnsView.show(target.columns.enumerated().map { index, column in
            let card = cards.indices.contains(index) && cards[index].column.name == column.name ? cards[index] : cards.first { $0.column.name == column.name }
            return SummaryColumnsView.Row(name: column.name, typeName: column.typeName, typeClass: column.typeClass, isNullable: column.isNullable,
                                          comment: column.comment, card: card, distinct: model.exactDistinct[column.name])
        }, profile: model.profileState)
        switch model.profileState {
        case .ready: basisLabel.stringValue = "profile of " + model.profileBasis
        case .loading: basisLabel.stringValue = "reading…"
        case .notPreviewed: basisLabel.stringValue = "not profiled"
        case .failed, .idle: basisLabel.stringValue = ""
        }

        // The rows.
        var gridRows = 0
        switch model.rowsState {
        case .ready:
            let slot = model.rows
            grid.show(slot)
            let count = slot?.current.rowCount ?? 0
            gridRows = count
            let complete = slot?.current.isComplete ?? true
            rowsTitle.stringValue = count == 0 ? "No rows" : complete && count <= TableSummaryModel.rowLimit ? "All \(Words.rows(count))" : "First \(Words.rows(count))"
            rowsState.show(nil)
            grid.view.isHidden = false
        case .loading, .idle:
            rowsTitle.stringValue = "First rows"
            grid.show(nil)
            grid.view.isHidden = true
            rowsState.show(.loading)
        case .notPreviewed(let reason):
            rowsTitle.stringValue = "First rows"
            grid.show(nil)
            grid.view.isHidden = true
            rowsState.show(.notPreviewed(reason))
        case .failed(let message):
            rowsTitle.stringValue = "First rows"
            grid.show(nil)
            grid.view.isHidden = true
            rowsState.show(.failed(message))
        }
        // As high as its rows, up to twelve of them (the grid scrolls the rest).
        let wanted = ResultGridViewController.headerHeight + CGFloat(min(max(gridRows, 1), 12)) * ResultGridViewController.rowHeight + 1
        let height = grid.view.isHidden ? 96 : wanted
        if rowsHeight.constant != height { rowsHeight.constant = height }
        view.effectiveAppearance.performAsCurrentDrawingAppearance { rowsBox.layer?.borderColor = NSColor.separatorColor.cgColor }

        // The definition: a view's is what it is, and open; a table's is a click away.
        let open = definitionChosen ?? isView
        definitionToggle.state = open ? .on : .off
        definitionBox.isHidden = !open || model.definition == nil
        definitionCopy.isHidden = model.definition == nil
        let dark = WorkbenchTheme.isDark(view.effectiveAppearance)
        if model.definition != shownDefinition || shownDark != dark {
            shownDefinition = model.definition
            shownDark = dark
            let theme = EditorTheme(dark: dark)
            definitionBox.fill = theme.background
            let text = model.definition ?? ""
            let attributed = NSMutableAttributedString(string: text, attributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), .foregroundColor: theme.foreground])
            for run in SyntaxColoring.runs(in: SyntaxSnapshot(text: text, syntax: syntax)) {
                if let color = theme.color(run.role) { attributed.addAttribute(.foregroundColor, value: color, range: run.range) }
            }
            definitionText.attributedStringValue = attributed
        }
    }

    /// "Preview Data" and "Show Definition" of the sidebar: the part comes into view.
    func reveal(_ section: Section) {
        _ = view
        if section == .definition, definitionChosen != true {
            definitionChosen = true
            refresh()
        }
        view.layoutSubtreeIfNeeded()
        guard let document = scrollView.documentView else { return }
        let anchor: NSView = section == .rows ? rowsHeader : definitionHeader
        let top = anchor.convert(anchor.bounds, to: document).minY - 12
        let limit = max(0, document.frame.height - scrollView.contentView.bounds.height)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: min(max(0, top), limit)))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    // MARK: actions

    @objc private func queryPressed(_ sender: Any?) { delegate?.tableSummaryQuery(self) }
    @objc private func keepPressed(_ sender: Any?) { delegate?.tableSummaryKeep(self) }
    @objc private func summarizePressed(_ sender: Any?) { delegate?.tableSummarySummarize(self) }

    private func put(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func copyName(_ sender: Any?) {
        if let target = model.target { put(target.sqlName(syntax: syntax)) }
    }

    @objc private func copySelect(_ sender: Any?) {
        if let target = model.target { put(SQLText.select(columns: target.columns.map(\.name), from: target.sqlName(syntax: syntax), syntax: syntax)) }
    }

    @objc private func copyDefinition(_ sender: Any?) {
        if let text = model.definition { put(text) }
    }

    @objc private func toggleDefinition(_ sender: Any?) {
        definitionChosen = definitionToggle.state == .on
        refresh()
    }

    // MARK: ResultGridDelegate

    func resultGrid(_ grid: ResultGridViewController, didClickHeaderOf column: Int) {
        guard let slot = model.rows else { return }
        Task { [weak self] in
            await slot.toggleSort(column: column)
            guard let self, self.model.rows === slot else { return }
            self.grid.show(slot)
        }
    }

    func resultGridSelectionDidChange(_ grid: ResultGridViewController) {}
    func resultGrid(_ grid: ResultGridViewController, failedWith error: Error) {}
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

private final class SummaryRootView: NSView {
    var onAppearanceChange: (() -> Void)?
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }
}

/// In place of the rows while there are none to show: that they are being read, why they
/// were not, or what went wrong.
final class SummaryStateView: NSView {
    enum State: Equatable {
        case loading
        case notPreviewed(String)
        case failed(String)
    }
    var onRun: (() -> Void)?
    private let spinner = WorkbenchTheme.progress("Reading the table")
    private let label = WorkbenchTheme.label("", size: 12, color: .secondaryLabelColor)
    private let run = NSButton(title: "Run", target: nil, action: nil)

    init() {
        super.init(frame: .zero)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 3
        label.alignment = .center
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        run.bezelStyle = .rounded
        run.target = self
        run.action = #selector(runPressed(_:))
        run.toolTip = "Reads its first rows and a profile of some thousand rows now"
        let stack = NSStackView(views: [spinner, label, run])
        stack.spacing = 10
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ state: State?) {
        isHidden = state == nil
        switch state {
        case .loading:
            spinner.startAnimation(nil)
            label.stringValue = "Reading the first rows…"
            run.isHidden = true
        case .notPreviewed(let reason):
            spinner.stopAnimation(nil)
            label.stringValue = reason
            run.isHidden = false
        case .failed(let message):
            spinner.stopAnimation(nil)
            label.stringValue = message
            run.isHidden = true
        case nil:
            spinner.stopAnimation(nil)
        }
    }

    @objc private func runPressed(_ sender: Any?) { onRun?() }
}

/// The columns of the object, one line each: name, type, comment (when any column has one),
/// and the profile as far as it has arrived: the share of NULLs, the number of distinct
/// values, smallest and largest value or the most frequent ones, and a small histogram.
final class SummaryColumnsView: NSView, NSViewToolTipOwner {
    struct Row: Equatable {
        var name: String
        var typeName: String
        var typeClass: ColumnClass
        var isNullable: Bool
        var comment: String?
        var card: ColumnCard?
        /// The number of distinct values, counted; `nil`: the profile's estimate is shown, marked.
        var distinct: Int?
    }

    private(set) var rows: [Row] = []
    private var profile = TableSummaryModel.SectionState.idle
    private static let headerHeight: CGFloat = 24
    private static let rowHeight: CGFloat = 30
    private static let nameFont = NSFont.systemFont(ofSize: 12.5, weight: .medium)
    private static let badgeFont = NSFont.monospacedSystemFont(ofSize: 9.5, weight: .medium)
    private static let smallFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    private static let captionFont = NSFont.systemFont(ofSize: 10.5, weight: .medium)

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: Self.headerHeight + CGFloat(rows.count) * Self.rowHeight)
    }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .vertical)
        setAccessibilityRole(.list)
        setAccessibilityLabel("Columns")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ new: [Row], profile newProfile: TableSummaryModel.SectionState) {
        guard new != rows || newProfile != profile else { return }
        let count = rows.count
        rows = new
        profile = newProfile
        if count != new.count { invalidateIntrinsicContentSize() }
        needsDisplay = true
        updateToolTips()
    }

    private struct Layout {
        var name: NSRect, type: NSRect, comment: NSRect?, nulls: NSRect, distinct: NSRect, values: NSRect, histogram: NSRect
    }

    /// Where the parts of a line are, for a line whose top is at `y`.
    private func layout(y: CGFloat, height: CGFloat) -> Layout {
        let gap: CGFloat = 14, width = bounds.width
        let name = min(max(width * 0.2, 110), 230), type: CGFloat = 104, nulls: CGFloat = 96, distinct: CGFloat = 70, histogram: CGFloat = min(120, max(70, width * 0.12))
        let hasComments = rows.contains { $0.comment != nil }
        let flexible = max(0, width - name - type - nulls - distinct - histogram - gap * (hasComments ? 6 : 5))
        let comment = hasComments ? flexible * 0.45 : 0
        var x: CGFloat = 0
        func next(_ w: CGFloat) -> NSRect {
            defer { x += w + gap }
            return NSRect(x: x, y: y, width: max(0, w), height: height)
        }
        let nameRect = next(name), typeRect = next(type)
        let commentRect = hasComments ? next(comment) : nil
        let nullsRect = next(nulls), distinctRect = next(distinct), valuesRect = next(flexible - comment)
        return Layout(name: nameRect, type: typeRect, comment: commentRect, nulls: nullsRect, distinct: distinctRect, values: valuesRect, histogram: next(histogram))
    }

    private func text(_ string: String, _ font: NSFont, _ color: NSColor, in rect: NSRect, alignment: NSTextAlignment = .left, truncation: NSLineBreakMode = .byTruncatingTail) {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = truncation
        let size = (string as NSString).size(withAttributes: [.font: font])
        let line = NSRect(x: rect.minX, y: rect.midY - ceil(size.height) / 2, width: rect.width, height: ceil(size.height))
        (string as NSString).draw(with: line, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    }

    /// "Command 34% · Science 33% · Operations 33%", or smallest and largest value.
    static func valuesText(_ card: ColumnCard) -> String {
        guard let summary = card.summary else { return "" }
        if card.column.typeClass != .number, card.column.typeClass != .temporal, let top = card.topValues, ColumnCardView.isTelling(top), summary.rowCount > 0 {
            return top.entries.prefix(3).map { "\(CellText.oneLine($0.value ?? "NULL")) \(Words.percent(Double($0.count) / Double(summary.rowCount)))" }.joined(separator: " · ")
        }
        return card.rangeText.map { CellText.oneLine($0) } ?? ""
    }

    override func draw(_ dirtyRect: NSRect) {
        let captions = layout(y: 0, height: Self.headerHeight - 4)
        text("Name", Self.captionFont, .secondaryLabelColor, in: captions.name)
        text("Type", Self.captionFont, .secondaryLabelColor, in: captions.type)
        if let comment = captions.comment { text("Comment", Self.captionFont, .secondaryLabelColor, in: comment) }
        text("NULLs", Self.captionFont, .secondaryLabelColor, in: captions.nulls)
        text("Distinct", Self.captionFont, .secondaryLabelColor, in: captions.distinct, alignment: .right)
        text("Values", Self.captionFont, .secondaryLabelColor, in: captions.values)
        text("Distribution", Self.captionFont, .secondaryLabelColor, in: captions.histogram)
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: Self.headerHeight - 0.5, width: bounds.width, height: 0.5).fill()

        for (index, row) in rows.enumerated() {
            let y = Self.headerHeight + CGFloat(index) * Self.rowHeight
            guard NSRect(x: 0, y: y, width: bounds.width, height: Self.rowHeight).intersects(dirtyRect) else { continue }
            let cells = layout(y: y, height: Self.rowHeight)
            NSColor.separatorColor.withAlphaComponent(0.5).setFill()
            NSRect(x: 0, y: y + Self.rowHeight - 0.5, width: bounds.width, height: 0.5).fill()

            text(row.name, Self.nameFont, .labelColor, in: cells.name, truncation: .byTruncatingMiddle)
            // The type as a badge: short for nested types (the whole type is the tooltip).
            let badge = CatalogTree.shortType(row.typeName)
            let badgeWidth = min(ceil((badge as NSString).size(withAttributes: [.font: Self.badgeFont]).width) + 10, cells.type.width)
            let badgeRect = NSRect(x: cells.type.minX, y: cells.type.midY - 8, width: badgeWidth, height: 16)
            NSColor.quaternaryLabelColor.setFill()
            NSBezierPath(roundedRect: badgeRect, xRadius: 4, yRadius: 4).fill()
            text(badge, Self.badgeFont, .secondaryLabelColor, in: badgeRect.insetBy(dx: 5, dy: 0), alignment: .center, truncation: .byTruncatingMiddle)
            if let rect = cells.comment, let comment = row.comment { text(CellText.oneLine(comment), NSFont.systemFont(ofSize: 12), .secondaryLabelColor, in: rect) }

            guard let card = row.card, let summary = card.summary else {
                // Not there (yet): a quiet line while it is read, nothing when it will not come.
                if profile == .loading || profile == .ready {
                    NSColor.quaternaryLabelColor.setFill()
                    for rect in [cells.nulls, cells.distinct, cells.values] {
                        NSBezierPath(roundedRect: NSRect(x: rect.minX, y: rect.midY - 3, width: min(rect.width * 0.6, 90), height: 6), xRadius: 3, yRadius: 3).fill()
                    }
                }
                continue
            }
            // NULLs: a short bar, filled for the values that are there, and the share.
            let track = NSRect(x: cells.nulls.minX, y: cells.nulls.midY - 2, width: 34, height: 4)
            NSColor.quaternaryLabelColor.setFill()
            NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
            let present = 1 - summary.nullFraction
            if present > 0 {
                NSColor.controlAccentColor.withAlphaComponent(0.75).setFill()
                NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: max(3, track.width * present), height: 4), xRadius: 2, yRadius: 2).fill()
            }
            let nulls = summary.nullCount == 0 ? "none" : Words.percent(summary.nullFraction)
            text(nulls, Self.smallFont, summary.nullCount == 0 ? .tertiaryLabelColor : .labelColor, in: NSRect(x: track.maxX + 8, y: cells.nulls.minY, width: cells.nulls.width - 42, height: cells.nulls.height))
            text(row.distinct.map(Words.compact) ?? (summary.isDistinctCountExact ? "" : "≈ ") + Words.compact(summary.approximateDistinctCount), Self.smallFont, .labelColor, in: cells.distinct, alignment: .right)
            text(Self.valuesText(card), Self.smallFont, .secondaryLabelColor, in: cells.values)

            let area = cells.histogram.insetBy(dx: 0, dy: 6)
            if let histogram = card.histogram, !histogram.bins.isEmpty {
                let most = max(1, histogram.bins.map(\.count).max() ?? 1)
                let step = area.width / CGFloat(histogram.bins.count)
                NSColor.controlAccentColor.withAlphaComponent(0.8).setFill()
                for (bin, value) in histogram.bins.enumerated() where value.count > 0 {
                    let height = max(1.5, area.height * CGFloat(value.count) / CGFloat(most))
                    NSRect(x: area.minX + CGFloat(bin) * step, y: area.maxY - height, width: max(1, step - 1), height: height).fill()
                }
            } else if card.column.typeClass != .number, card.column.typeClass != .temporal, let top = card.topValues, ColumnCardView.isTelling(top), summary.rowCount > 0 {
                // The most frequent values as shares of one bar; what is left of it is everything else.
                var x = area.minX
                let bar = NSRect(x: area.minX, y: area.midY - 4, width: area.width, height: 8)
                NSColor.quaternaryLabelColor.setFill()
                NSBezierPath(roundedRect: bar, xRadius: 2, yRadius: 2).fill()
                for (place, entry) in top.entries.prefix(5).enumerated() {
                    let width = bar.width * CGFloat(entry.count) / CGFloat(summary.rowCount)
                    NSColor.controlAccentColor.withAlphaComponent(max(0.25, 0.85 - 0.15 * CGFloat(place))).setFill()
                    NSRect(x: x, y: bar.minY, width: max(0, width - 1), height: bar.height).fill()
                    x += width
                }
            }
        }
    }

    // Tooltips: the whole type, the whole comment.

    override func layout() {
        super.layout()
        updateToolTips()
    }

    private func updateToolTips() {
        removeAllToolTips()
        for index in rows.indices {
            let cells = layout(y: Self.headerHeight + CGFloat(index) * Self.rowHeight, height: Self.rowHeight)
            addToolTip(cells.type, owner: self, userData: UnsafeMutableRawPointer(bitPattern: index * 2 + 1))
            if let comment = cells.comment, rows[index].comment != nil { addToolTip(comment, owner: self, userData: UnsafeMutableRawPointer(bitPattern: index * 2 + 2)) }
        }
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData: UnsafeMutableRawPointer?) -> String {
        let code = Int(bitPattern: userData) - 1
        guard code >= 0, rows.indices.contains(code / 2) else { return "" }
        let row = rows[code / 2]
        return code % 2 == 0 ? row.typeName + (row.isNullable ? "" : " NOT NULL") : row.comment ?? ""
    }

    /// One sentence per column, for VoiceOver.
    static func sentence(_ row: Row) -> String {
        var parts = ["\(row.name), \(row.typeName)"]
        if let comment = row.comment { parts.append(comment) }
        if let card = row.card, let summary = card.summary {
            parts.append(summary.nullCount == 0 ? "no NULLs" : "\(Words.percent(summary.nullFraction)) NULL")
            parts.append(row.distinct.map { "\(Words.compact($0)) distinct" } ?? "about \(Words.compact(summary.approximateDistinctCount)) distinct")
            let values = valuesText(card)
            if !values.isEmpty { parts.append(values) }
        }
        return parts.joined(separator: ", ")
    }

    override func accessibilityChildren() -> [Any]? {
        rows.enumerated().map { index, row in
            let element = NSAccessibilityElement()
            element.setAccessibilityRole(.staticText)
            element.setAccessibilityLabel(Self.sentence(row))
            element.setAccessibilityParent(self)
            element.setAccessibilityFrameInParentSpace(NSRect(x: 0, y: bounds.height - Self.headerHeight - CGFloat(index + 1) * Self.rowHeight, width: bounds.width, height: Self.rowHeight))
            return element
        }
    }
    override func isAccessibilityElement() -> Bool { true }
}
