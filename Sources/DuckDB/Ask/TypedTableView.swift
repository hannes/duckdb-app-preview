// A table the model typed into its answer (Workbench: TypedTable.swift), drawn as a table.
//
// It is the model's text, not rows from DuckDB, and looks it: the prose's font, no box
// around it, no row numbers, no types, no buttons; a line under the header and hairlines
// between the rows. (A result is a card with the grid in it, its statement and its tools.)
// Cells wrap; numbers are set right; a table with more columns than fit scrolls sideways.
// Every cell can be selected; the menu copies the whole table (as text with tabs between
// the cells, which a spreadsheet takes as cells).
import AppKit
import Workbench

@MainActor
final class TypedTableView: NSView {
    private static let padding = NSSize(width: 10, height: 5)
    /// A column of text is not squeezed below this (or its own width, when that is less).
    private static let least: CGFloat = 96
    private static let most: CGFloat = 420

    private let table: ProseTable
    private let scroll = SidewaysScrollView()
    private let content = RuledView()
    /// The header's cells first, when there is a header.
    private var fields: [[NSTextField]] = []
    private var natural: [CGFloat] = []
    private var height: NSLayoutConstraint?
    private var arrangedWidth: CGFloat = -1

    init(_ table: ProseTable) {
        self.table = table
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.horizontalScrollElasticity = .none
        scroll.verticalScrollElasticity = .none
        scroll.documentView = content
        scroll.autoresizingMask = [.width, .height]
        addSubview(scroll)
        let menu = NSMenu()
        let item = NSMenuItem(title: "Copy Table", action: #selector(copyTable(_:)), keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        self.menu = menu
        let count = table.isNumeric.count
        func row(_ cells: [[ProseInline]], header: Bool) -> [NSTextField] {
            (0..<count).map { column in
                let text = NSMutableAttributedString(attributedString: header
                    ? AskTheme.attributed(cells[column], size: 12.5, weight: .semibold)
                    : AskTheme.attributed(cells[column], size: 13))
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineSpacing = 2
                paragraph.alignment = table.isNumeric[column] ? .right : .left
                text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
                if table.isNumeric[column], !header {
                    // (Digits of one width, so that the numbers of a column stand under each other.)
                    text.enumerateAttribute(.font, in: NSRange(location: 0, length: text.length)) { value, range, _ in
                        guard let font = value as? NSFont, !font.isFixedPitch else { return }
                        text.addAttribute(.font, value: NSFont.monospacedDigitSystemFont(ofSize: font.pointSize, weight: .regular), range: range)
                    }
                }
                let field = AskTheme.label(text)
                field.menu = menu
                content.addSubview(field)
                return field
            }
        }
        if let header = table.header { fields.append(row(header, header: true)) }
        for cells in table.rows { fields.append(row(cells, header: false)) }
        content.hasHeader = table.header != nil
        natural = (0..<count).map { column in
            let widest = fields.map { ceil($0[column].cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: 10_000, height: 10_000)).width ?? 0) }.max() ?? 0
            return min(Self.most, widest) + 2 * Self.padding.width
        }
        height = heightAnchor.constraint(equalToConstant: arrange(AskTheme.columnWidth))
        height?.isActive = true
        setAccessibilityRole(.table)
        setAccessibilityLabel("Table written by the assistant")
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        guard bounds.width > 0, bounds.width != arrangedWidth else { return }
        let needed = arrange(bounds.width)
        if height?.constant != needed { height?.constant = needed }
    }

    /// The widths of the columns in `width`: as wide as their text when that fits; else the columns of text give way,
    /// each in proportion to what it has above the least; and when even that does not fit, the table is wider than its place.
    private func widths(in width: CGFloat) -> [CGFloat] {
        let total = natural.reduce(0, +)
        guard total > width else { return natural }
        let floors = natural.map { min($0, Self.least) }
        let spare = natural.enumerated().map { $1 - floors[$0] }
        let over = total - width, give = spare.reduce(0, +)
        guard give > over else { return floors }
        return natural.enumerated().map { floor($1 - spare[$0] * over / give) }
    }

    /// Places the cells for this width; the height the table has then.
    @discardableResult
    private func arrange(_ width: CGFloat) -> CGFloat {
        arrangedWidth = width
        let widths = widths(in: width)
        var y: CGFloat = 0
        var rules: [CGFloat] = []
        for row in fields {
            let heights = row.enumerated().map { column, field in
                ceil(field.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: widths[column] - 2 * Self.padding.width, height: 10_000)).height ?? 0)
            }
            let rowHeight = (heights.max() ?? 0) + 2 * Self.padding.height
            var x: CGFloat = 0
            for (column, field) in row.enumerated() {
                field.frame = NSRect(x: x + Self.padding.width, y: y + Self.padding.height, width: widths[column] - 2 * Self.padding.width, height: heights[column])
                x += widths[column]
            }
            y += rowHeight
            rules.append(y)
        }
        content.rules = rules
        content.frame = NSRect(x: 0, y: 0, width: widths.reduce(0, +), height: y + 1)
        return y + 1
    }

    @objc private func copyTable(_ sender: Any?) {
        let text = TypedTables.tabSeparated(table.typed)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        NSPasteboard.general.setString(text, forType: .tabularText)
    }

    /// For tests and pictures: the frames of the cells, row by row, and what "Copy Table" puts on the pasteboard.
    var cellFramesForTests: [[NSRect]] { fields.map { $0.map(\.frame) } }
    var alignmentsForTests: [NSTextAlignment] {
        (fields.last ?? []).map { ($0.attributedStringValue.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.alignment ?? .left }
    }
    var contentWidthForTests: CGFloat { content.frame.width }
}

/// The table's lines: one under the header, hairlines under the rows.
private final class RuledView: NSView {
    var rules: [CGFloat] = [] { didSet { needsDisplay = true } }
    var hasHeader = false
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        for (index, y) in rules.enumerated() {
            let isHeader = hasHeader && index == 0
            (isHeader ? NSColor.secondaryLabelColor.withAlphaComponent(0.55) : NSColor.separatorColor.withAlphaComponent(0.6)).setFill()
            NSRect(x: 0, y: y - (isHeader ? 0 : 0.5), width: bounds.width, height: isHeader ? 1 : 0.5).fill(using: .sourceOver)
        }
    }
}

/// Scrolls sideways only: the wheel's way up and down is the conversation's.
private final class SidewaysScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        let fits = (documentView?.frame.width ?? 0) <= contentSize.width + 0.5
        if fits || abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) { nextResponder?.scrollWheel(with: event) } else { super.scrollWheel(with: event) }
    }
}
