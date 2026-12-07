// The "Execution" side of the results area: how whatever result is selected was made. The
// trace of a run, the trace of a live preview (marked as the plan of the capped preview), or
// the estimated plan of a statement that is not previewed. One view draws the whole tree, so
// that a new trace while typing changes the numbers in place and nothing flickers or jumps.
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
    private let tree = OperatorTreeView()
    private let scrollView = NSScrollView()
    private let pipelineView = PipelineListView()
    private let pipelineTitle = WorkbenchTheme.label("Pipelines", size: 11, weight: .semibold, color: .secondaryLabelColor)
    private let notice = WorkbenchTheme.label("", size: 12, color: .secondaryLabelColor)
    private let titleLabel = WorkbenchTheme.label("", size: 12, weight: .semibold)
    private let badge = BadgeLabel()
    private let captionLabel = WorkbenchTheme.label("", size: 11, color: .secondaryLabelColor)
    private let copyButton = NSButton(title: "Copy as Text", target: nil, action: nil)
    private let header = NSView()
    private var trace: ExecutionTrace?

    override func loadView() {
        let root = NSView()
        root.setAccessibilityLabel("Execution")

        scrollView.documentView = tree
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        tree.autoresizingMask = [.width]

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
        for sub in [titleLabel, badge, captionLabel, copyButton] { header.addSubview(sub) }

        pipelineView.translatesAutoresizingMaskIntoConstraints = false
        notice.alignment = .center
        notice.maximumNumberOfLines = 0
        notice.lineBreakMode = .byWordWrapping

        for sub in [header, scrollView, pipelineTitle, pipelineView, notice] { root.addSubview(sub) }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 34),
            titleLabel.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 16),
            titleLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            badge.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 8),
            badge.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            captionLabel.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 8),
            captionLabel.firstBaselineAnchor.constraint(equalTo: titleLabel.firstBaselineAnchor),
            captionLabel.trailingAnchor.constraint(lessThanOrEqualTo: copyButton.leadingAnchor, constant: -12),
            copyButton.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -14),
            copyButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            scrollView.topAnchor.constraint(equalTo: header.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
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
    func show(trace: ExecutionTrace?, note: String? = nil, pipelines: [PipelineProgress]?, isRunning: Bool) {
        _ = view
        // The public API of DuckDB has no progress per pipeline, so the engine reports none and
        // the list is not part of the interface; the mock's canned pipelines show only with the
        // developer switch (`defaults write <bundle id> DeveloperShowPipelines -bool true`).
        let showsPipelines = isRunning && !(pipelines ?? []).isEmpty && UserDefaults.standard.bool(forKey: "DeveloperShowPipelines")
        pipelineView.pipelines = showsPipelines ? pipelines ?? [] : []
        pipelineView.isHidden = !showsPipelines
        pipelineTitle.isHidden = !showsPipelines
        let showsTree = !isRunning && trace != nil
        if showsTree, let trace, trace != self.trace {
            self.trace = trace
            tree.show(trace)
            titleLabel.stringValue = trace.title
            captionLabel.stringValue = trace.caption
            captionLabel.toolTip = trace.caption
            switch trace.kind {
            case .run: badge.show(nil)
            case .preview(let limit): badge.show(limit.map { "LIMIT \(Words.count($0))" } ?? "PREVIEW", color: .controlAccentColor)
            case .estimated: badge.show("NOT RUN", color: .secondaryLabelColor)
            }
        }
        scrollView.isHidden = !showsTree
        header.isHidden = !showsTree
        if isRunning {
            notice.stringValue = showsPipelines ? "" : "Running… The operators with their times appear when the statement finishes."
        } else {
            notice.stringValue = showsTree ? "" : note ?? "Nothing to show yet: the execution of a query appears here as you type it or run it with ⌘↩."
        }
        notice.isHidden = notice.stringValue.isEmpty
    }

    /// For screenshots: opens the details of the operators at these rows.
    func openDetails(ofRows indexes: [Int]) { tree.open(rows: indexes) }

    @objc private func copyAsText(_ sender: Any?) {
        guard let trace else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(OperatorTree.text(of: trace), forType: .string)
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

/// The operator tree, drawn as one view: a row per operator with its place in the tree at the
/// left (chains of single inputs straight down, a step to the right only where an operator
/// has several inputs), then its time as a bar, its rows, and what the planner expected.
/// A click on a row opens what DuckDB says about the operator.
final class OperatorTreeView: NSView {
    private var rows: [OperatorRow] = []
    private var isEstimated = false
    /// The rows whose details are open, by place in the tree and name: they stay open while
    /// the plan keeps its shape, from one preview to the next.
    private var open: Set<String> = []
    private var tops: [CGFloat] = []

    private static let headerHeight: CGFloat = 24
    private static let rowHeight: CGFloat = 38
    private static let detailLine: CGFloat = 16
    private static let step: CGFloat = 20
    private static let nameFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .semibold)
    private static let smallFont = NSFont.systemFont(ofSize: 10.5)
    private static let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
    private static let headerFont = NSFont.systemFont(ofSize: 10.5, weight: .medium)
    private static let detailFont = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)

    override var isFlipped: Bool { true }

    private func key(_ row: OperatorRow) -> String { row.path.map(String.init).joined(separator: ".") + "/" + row.name }

    func show(_ trace: ExecutionTrace) {
        rows = OperatorTree.rows(of: trace)
        isEstimated = trace.isEstimated
        open.formIntersection(Set(rows.map(key)))
        layoutRows()
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Operators of the statement")
        setAccessibilityValue(OperatorTree.text(of: trace))
        needsDisplay = true
    }

    func open(rows indexes: [Int]) {
        for index in indexes where rows.indices.contains(index) && !rows[index].details.isEmpty { open.insert(key(rows[index])) }
        layoutRows()
        needsDisplay = true
    }

    private func height(of row: OperatorRow) -> CGFloat {
        Self.rowHeight + (open.contains(key(row)) ? CGFloat(row.details.count) * Self.detailLine + 8 : 0)
    }

    private func layoutRows() {
        var y = Self.headerHeight
        tops = rows.map { row in defer { y += height(of: row) }; return y }
        let size = NSSize(width: frame.width, height: y + 10)
        if frame.size != size { setFrameSize(size) }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let index = tops.lastIndex(where: { $0 <= point.y }), rows.indices.contains(index), point.y < tops[index] + height(of: rows[index]),
              !rows[index].details.isEmpty else { return }
        let name = key(rows[index])
        if open.contains(name) { open.remove(name) } else { open.insert(name) }
        layoutRows()
        needsDisplay = true
    }

    private func text(_ string: String, _ font: NSFont, _ color: NSColor, _ rect: NSRect, _ alignment: NSTextAlignment = .left) {
        guard rect.width > 4 else { return }
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        (string as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    }

    override func draw(_ dirtyRect: NSRect) {
        let width = bounds.width
        // The columns, from the right: what the planner expected, the rows, the time with its bar.
        let estimateColumn = NSRect(x: width - 16 - 128, y: 0, width: 128, height: 0)
        let rowsColumn = NSRect(x: estimateColumn.minX - 12 - 118, y: 0, width: 118, height: 0)
        let timeText = NSRect(x: rowsColumn.minX - 12 - 104, y: 0, width: 104, height: 0)
        let barWidth = min(170, max(60, width * 0.16))
        let bar = NSRect(x: timeText.minX - 8 - barWidth, y: 0, width: barWidth, height: 0)
        let treeRight = (isEstimated ? estimateColumn.minX : bar.minX) - 14

        let header = NSColor.secondaryLabelColor
        text("Operator", Self.headerFont, header, NSRect(x: 16, y: 6, width: 200, height: 14))
        if !isEstimated {
            text("Time", Self.headerFont, header, NSRect(x: bar.minX, y: 6, width: timeText.maxX - bar.minX, height: 14))
            text("Rows", Self.headerFont, header, NSRect(x: rowsColumn.minX, y: 6, width: rowsColumn.width, height: 14), .right)
        }
        text(isEstimated ? "Estimated rows" : "Estimated", Self.headerFont, header, NSRect(x: estimateColumn.minX, y: 6, width: estimateColumn.width, height: 14), .right)
        NSColor.separatorColor.setFill()
        NSRect(x: 12, y: Self.headerHeight - 1, width: width - 24, height: 1).fill()

        func x(_ depth: Int) -> CGFloat { 24 + CGFloat(depth) * Self.step }
        let line = NSColor.tertiaryLabelColor
        for (index, row) in rows.enumerated() {
            let top = tops[index], full = height(of: row)
            guard top + full >= dirtyRect.minY, top <= dirtyRect.maxY else { continue }
            let middle = top + 19
            if row.isSlow {
                NSColor.systemOrange.withAlphaComponent(0.09).setFill()
                NSBezierPath(roundedRect: NSRect(x: 8, y: top + 2, width: width - 16, height: Self.rowHeight - 4), xRadius: 6, yRadius: 6).fill()
            }

            // The tree: lines of operators further up that pass, the elbow of a branch, the line of a chain.
            line.setStroke()
            let path = NSBezierPath()
            path.lineWidth = 1
            for depth in row.guides {
                path.move(to: NSPoint(x: x(depth) + 0.5, y: top))
                path.line(to: NSPoint(x: x(depth) + 0.5, y: top + full))
            }
            let dot = x(row.depth)
            if row.isBranch {
                let from = x(row.depth - 1) + 0.5
                path.move(to: NSPoint(x: from, y: top))
                path.line(to: NSPoint(x: from, y: row.isLastBranch ? middle - 5 : top + full))
                path.move(to: NSPoint(x: from, y: middle - 5))
                path.curve(to: NSPoint(x: from + 5, y: middle + 0.5), controlPoint1: NSPoint(x: from, y: middle + 0.5), controlPoint2: NSPoint(x: from, y: middle + 0.5))
                path.line(to: NSPoint(x: dot - 5, y: middle + 0.5))
            }
            if row.continuesChain {
                path.move(to: NSPoint(x: dot + 0.5, y: top))
                path.line(to: NSPoint(x: dot + 0.5, y: middle - 5))
            }
            if row.hasInputs {
                path.move(to: NSPoint(x: dot + 0.5, y: middle + 5))
                path.line(to: NSPoint(x: dot + 0.5, y: top + full))
            }
            path.stroke()
            (row.isSlow ? NSColor.systemOrange : NSColor.secondaryLabelColor).setFill()
            NSBezierPath(ovalIn: NSRect(x: dot - 3, y: middle - 3, width: 7, height: 7)).fill()

            // The name with what it works on under it; a mark when there is more to open.
            let left = dot + 12
            let nameWidth = max(0, treeRight - left)
            let isOpen = open.contains(key(row))
            let name = NSAttributedString(string: row.name, attributes: [.font: Self.nameFont])
            if row.summary.isEmpty {
                text(row.name, Self.nameFont, .labelColor, NSRect(x: left, y: middle - 8, width: nameWidth, height: 16))
            } else {
                text(row.name, Self.nameFont, .labelColor, NSRect(x: left, y: top + 4, width: nameWidth, height: 15))
                text(row.summary, Self.smallFont, .secondaryLabelColor, NSRect(x: left, y: top + 20, width: nameWidth, height: 14))
            }
            if !row.details.isEmpty {
                let markX = min(left + ceil(name.size().width) + 6, treeRight - 10)
                // A small chevron: to the right when closed, down when open.
                let centre = NSPoint(x: markX + 4, y: row.summary.isEmpty ? middle + 0.5 : top + 12)
                let chevron = NSBezierPath()
                chevron.lineWidth = 1.4
                chevron.lineCapStyle = .round
                chevron.lineJoinStyle = .round
                if isOpen {
                    chevron.move(to: NSPoint(x: centre.x - 3.5, y: centre.y - 1.5))
                    chevron.line(to: NSPoint(x: centre.x, y: centre.y + 2))
                    chevron.line(to: NSPoint(x: centre.x + 3.5, y: centre.y - 1.5))
                } else {
                    chevron.move(to: NSPoint(x: centre.x - 1.5, y: centre.y - 3.5))
                    chevron.line(to: NSPoint(x: centre.x + 2, y: centre.y))
                    chevron.line(to: NSPoint(x: centre.x - 1.5, y: centre.y + 3.5))
                }
                NSColor.secondaryLabelColor.setStroke()
                chevron.stroke()
            }

            if !isEstimated {
                let track = NSRect(x: bar.minX, y: middle - 3, width: bar.width, height: 6)
                NSColor.quaternaryLabelColor.setFill()
                NSBezierPath(roundedRect: track, xRadius: 3, yRadius: 3).fill()
                if row.share > 0 {
                    (row.isSlow ? NSColor.systemOrange : NSColor.controlAccentColor.withAlphaComponent(0.85)).setFill()
                    NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: max(3, track.width * min(1, row.share)), height: 6), xRadius: 3, yRadius: 3).fill()
                }
                text("\(Words.elapsed(row.seconds))  \(Words.percent(row.fraction))", Self.numberFont, .labelColor, NSRect(x: timeText.minX, y: middle - 8, width: timeText.width, height: 16), .right)
                if let scanned = row.rowsScanned, scanned != row.rows {
                    text(Words.count(row.rows), Self.numberFont, .labelColor, NSRect(x: rowsColumn.minX, y: top + 4, width: rowsColumn.width, height: 15), .right)
                    text("of \(Words.count(scanned)) scanned", Self.smallFont, .secondaryLabelColor, NSRect(x: rowsColumn.minX, y: top + 20, width: rowsColumn.width, height: 14), .right)
                } else {
                    text(Words.count(row.rows), Self.numberFont, .labelColor, NSRect(x: rowsColumn.minX, y: middle - 8, width: rowsColumn.width, height: 16), .right)
                }
            }
            let estimate = row.estimatedRows.map(Words.count) ?? "–"
            if let note = row.estimateNote {
                text(estimate, Self.numberFont, .secondaryLabelColor, NSRect(x: estimateColumn.minX, y: top + 4, width: estimateColumn.width, height: 15), .right)
                text(note, Self.smallFont, .systemOrange, NSRect(x: estimateColumn.minX - 40, y: top + 20, width: estimateColumn.width + 40, height: 14), .right)
            } else {
                text(estimate, Self.numberFont, isEstimated ? .labelColor : .secondaryLabelColor, NSRect(x: estimateColumn.minX, y: middle - 8, width: estimateColumn.width, height: 16), .right)
            }

            if isOpen {
                var y = top + Self.rowHeight + 1
                let keyWidth: CGFloat = 96
                for detail in row.details {
                    text(detail.key, Self.smallFont, .tertiaryLabelColor, NSRect(x: left, y: y, width: keyWidth, height: 14))
                    text(detail.value, Self.detailFont, .secondaryLabelColor, NSRect(x: left + keyWidth + 6, y: y, width: max(0, width - 16 - left - keyWidth - 6), height: 14))
                    y += Self.detailLine
                }
            }
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = newSize.width != frame.width
        super.setFrameSize(newSize)
        if widthChanged { needsDisplay = true }
    }
}

extension NSLayoutConstraint {
    func withPriority(_ priority: NSLayoutConstraint.Priority) -> NSLayoutConstraint {
        self.priority = priority
        return self
    }
}
