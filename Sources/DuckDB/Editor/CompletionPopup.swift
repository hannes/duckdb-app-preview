// The list of suggestions under the cursor: a borderless child window with a table and,
// for a row that has documentation, a strip beside it. It never becomes the key window: the
// keys stay with the text view, which hands the ones that matter to CompletionController.
import AppKit
import Workbench
import DuckDBEngine

/// The window of the list: never key, never main, moves with its parent.
private final class CompletionPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// The selected row in the accent colour although the window is not key.
private final class CompletionRowView: NSTableRowView {
    override var isEmphasized: Bool { get { true } set {} }
    override func drawSelection(in dirtyRect: NSRect) {
        guard isSelected else { return }
        NSColor.selectedContentBackgroundColor.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 5, yRadius: 5).fill()
    }
}

private final class CompletionCellView: NSTableCellView {
    let icon = NSImageView()
    let label = NSTextField(labelWithString: "")
    let detail = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        for view in [icon, label, detail] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        icon.imageScaling = .scaleProportionallyDown
        label.lineBreakMode = .byTruncatingTail
        detail.lineBreakMode = .byTruncatingMiddle
        detail.alignment = .right
        label.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: CompletionPopup.iconLeading),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: CompletionPopup.iconWidth),
            icon.heightAnchor.constraint(equalToConstant: CompletionPopup.iconWidth),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: CompletionPopup.iconGap),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            detail.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 16),
            detail.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            detail.firstBaselineAnchor.constraint(equalTo: label.firstBaselineAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError("not used") }
}

@MainActor
final class CompletionPopup: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    static let iconLeading: CGFloat = 12
    static let iconWidth: CGFloat = 16
    static let iconGap: CGFloat = 7
    /// From the left edge of the window to where the labels start: the window is placed so
    /// that the labels stand exactly under the word that is being typed.
    static var labelInset: CGFloat { iconLeading + iconWidth + iconGap + 1 }
    static let maxRows = 10
    static let documentationWidth: CGFloat = 270

    private let panel: CompletionPanel
    private let background = NSVisualEffectView()
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let separator = NSBox()
    private let documentationTitle = NSTextField(wrappingLabelWithString: "")
    private let documentationBody = NSTextField(wrappingLabelWithString: "")
    private let documentation = NSView()

    private var items: [CompletionItem] = []
    private var theme = EditorTheme(dark: false)
    private var font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    private var listWidth: CGFloat = 320
    private weak var parent: NSWindow?

    /// A row was clicked (select it) or double-clicked (accept it).
    var onSelect: ((Int) -> Void)?
    var onAccept: (() -> Void)?

    var isShown: Bool { panel.parent != nil || panel.isVisible }
    /// The window's content, for drawing it into a picture without showing it.
    var contentView: NSView { background }
    var frame: NSRect { panel.frame }

    override init() {
        panel = CompletionPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200), styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: true)
        super.init()
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.setAccessibilityLabel("Suggestions")

        background.material = .menu
        background.state = .active
        background.blendingMode = .behindWindow
        background.wantsLayer = true
        background.layer?.cornerRadius = 8
        background.layer?.masksToBounds = true
        background.layer?.borderWidth = 0.5
        panel.contentView = background

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("suggestion"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.backgroundColor = .clear
        table.style = .plain
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.selectionHighlightStyle = .regular
        table.allowsEmptySelection = true
        table.allowsMultipleSelection = false
        table.refusesFirstResponder = true
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked(_:))
        table.doubleAction = #selector(doubleClicked(_:))
        table.setAccessibilityLabel("Suggestions")

        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.contentInsets = NSEdgeInsets(top: 5, left: 0, bottom: 5, right: 0)
        scroll.automaticallyAdjustsContentInsets = false
        background.addSubview(scroll)

        separator.boxType = .separator
        documentationTitle.isSelectable = false
        documentationBody.isSelectable = false
        documentationBody.textColor = .secondaryLabelColor
        documentationBody.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        documentation.addSubview(documentationTitle)
        documentation.addSubview(documentationBody)
        background.addSubview(separator)
        background.addSubview(documentation)
    }

    // MARK: content

    private var rowHeight: CGFloat { ceil(font.ascender - font.descender + font.leading) + 7 }

    func apply(theme: EditorTheme, font: NSFont) {
        self.theme = theme
        // A list is not the place for very large type.
        self.font = NSFont(descriptor: font.fontDescriptor, size: min(max(font.pointSize, 11), 16)) ?? font
        panel.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        background.layer?.borderColor = NSColor(white: theme.isDark ? 1 : 0, alpha: theme.isDark ? 0.18 : 0.12).cgColor
        table.rowHeight = rowHeight
        table.reloadData()
    }

    /// Shows the rows, with `selected` highlighted, with the labels under `anchor` (the
    /// rectangle of the start of the word on the screen). Called for every change of the list.
    func show(items: [CompletionItem], selected: Int, anchor: NSRect, in parent: NSWindow?) {
        let changed = items != self.items
        self.items = items
        if changed {
            table.reloadData()
            listWidth = measuredWidth()
        }
        if selected >= 0, selected < items.count {
            if table.selectedRow != selected { table.selectRowIndexes(IndexSet(integer: selected), byExtendingSelection: false) }
            table.scrollRowToVisible(selected)
        }
        let item = items.indices.contains(selected) ? items[selected] : nil
        let hasDocumentation = fillDocumentation(for: item)
        layout(anchor: anchor, hasDocumentation: hasDocumentation, screen: parent?.screen)
        guard let parent else { return }
        self.parent = parent
        if panel.parent !== parent {
            panel.parent?.removeChildWindow(panel)
            parent.addChildWindow(panel, ordered: .above)
        }
    }

    func hide() {
        guard isShown else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        items = []
    }

    private func attributedLabel(_ item: CompletionItem, selected: Bool) -> NSAttributedString {
        let color: NSColor = selected ? .alternateSelectedControlTextColor : .labelColor
        let text = NSMutableAttributedString(string: item.suggestion.label, attributes: [.font: font, .foregroundColor: color])
        let bold = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
        let length = (item.suggestion.label as NSString).length
        for range in item.matches where range.location + range.length <= length {
            text.addAttributes([.font: bold, .foregroundColor: selected ? color : (theme.color(.keyword) ?? color)], range: range)
        }
        return text
    }

    private var detailFont: NSFont { .systemFont(ofSize: max(10, font.pointSize - 2)) }

    private func measuredWidth() -> CGFloat {
        var widest: CGFloat = 0
        let bold = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
        // The best rows decide: measuring text is cheap, but not free, and this runs for
        // every keystroke.
        for item in items.prefix(60) {
            let label = (item.suggestion.label as NSString).size(withAttributes: [.font: bold]).width
            let detail = item.suggestion.detail.map { ($0 as NSString).size(withAttributes: [.font: detailFont]).width + 16 } ?? 0
            widest = max(widest, label + min(detail, 260))
        }
        return min(max(ceil(widest) + CompletionPopup.labelInset + 14, 260), 620)
    }

    /// The strip beside the list: the signature and what DuckDB says about the function.
    private func fillDocumentation(for item: CompletionItem?) -> Bool {
        guard let item, let text = item.suggestion.documentation, !text.isEmpty else { return false }
        let title = item.suggestion.detail ?? item.suggestion.label
        documentationTitle.attributedStringValue = NSAttributedString(string: title, attributes: [
            .font: NSFont(descriptor: font.fontDescriptor, size: max(10, font.pointSize - 1)) ?? font, .foregroundColor: NSColor.labelColor])
        documentationBody.stringValue = text
        return true
    }

    private func layout(anchor: NSRect, hasDocumentation: Bool, screen: NSScreen?) {
        let rows = min(items.count, CompletionPopup.maxRows)
        let listHeight = CGFloat(rows) * rowHeight + 10
        let width = listWidth + (hasDocumentation ? CompletionPopup.documentationWidth : 0)
        var height = listHeight
        if hasDocumentation {
            let inner = CompletionPopup.documentationWidth - 24
            let titleHeight = documentationTitle.sizeThatFits(NSSize(width: inner, height: 1_000)).height
            let bodyHeight = documentationBody.sizeThatFits(NSSize(width: inner, height: 1_000)).height
            // The strip may make a short list higher, up to the height of a full one.
            height = max(listHeight, min(titleHeight + bodyHeight + 26, CGFloat(CompletionPopup.maxRows) * rowHeight + 10))
            documentation.frame = NSRect(x: listWidth, y: 0, width: CompletionPopup.documentationWidth, height: height)
            documentationTitle.frame = NSRect(x: 12, y: height - 10 - titleHeight, width: inner, height: titleHeight)
            documentationBody.frame = NSRect(x: 12, y: max(8, height - 16 - titleHeight - bodyHeight), width: inner, height: min(bodyHeight, height - 24 - titleHeight))
            separator.frame = NSRect(x: listWidth, y: 8, width: 1, height: height - 16)
        }
        documentation.isHidden = !hasDocumentation
        separator.isHidden = !hasDocumentation
        scroll.frame = NSRect(x: 0, y: height - listHeight, width: listWidth, height: listHeight)

        // Under the word, labels aligned with it; above it when there is no room below.
        var origin = NSPoint(x: anchor.minX - CompletionPopup.labelInset, y: anchor.minY - height - 3)
        if let visible = (screen ?? NSScreen.main)?.visibleFrame {
            if origin.y < visible.minY { origin.y = anchor.maxY + 3 }
            origin.x = max(visible.minX + 4, min(origin.x, visible.maxX - width - 4))
        }
        panel.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)), display: true)
    }

    // MARK: table

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { CompletionRowView() }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("cell")
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? CompletionCellView ?? {
            let cell = CompletionCellView(frame: .zero)
            cell.identifier = identifier
            return cell
        }()
        configure(cell, row: row, selected: tableView.selectedRow == row)
        return cell
    }

    private func configure(_ cell: CompletionCellView, row: Int, selected: Bool) {
        guard items.indices.contains(row) else { return }
        let item = items[row]
        let kind = item.suggestion.kind
        let configuration = NSImage.SymbolConfiguration(pointSize: max(11, font.pointSize - 1), weight: .regular)
        let image = NSImage(systemSymbolName: kind.symbolName, accessibilityDescription: kind.spokenName)
            ?? NSImage(systemSymbolName: "circle", accessibilityDescription: kind.spokenName)
        cell.icon.image = image?.withSymbolConfiguration(configuration)
        cell.icon.contentTintColor = selected ? .alternateSelectedControlTextColor : theme.color(kind)
        cell.label.attributedStringValue = attributedLabel(item, selected: selected)
        cell.detail.stringValue = item.suggestion.detail ?? ""
        cell.detail.font = detailFont
        cell.detail.textColor = selected ? NSColor.alternateSelectedControlTextColor.withAlphaComponent(0.85) : .secondaryLabelColor
        cell.setAccessibilityLabel([kind.spokenName, item.suggestion.label, item.suggestion.detail].compactMap { $0 }.joined(separator: ", "))
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        // Text and icon of the selected row are white, of the others coloured.
        for row in 0..<table.numberOfRows {
            if let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? CompletionCellView {
                configure(cell, row: row, selected: table.selectedRow == row)
            }
        }
    }

    @objc private func clicked(_ sender: Any?) {
        if table.clickedRow >= 0 { onSelect?(table.clickedRow) }
    }

    @objc private func doubleClicked(_ sender: Any?) {
        guard table.clickedRow >= 0 else { return }
        onSelect?(table.clickedRow)
        onAccept?()
    }
}
