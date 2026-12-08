// The popover of one cell: the whole value. Text as text (JSON laid out over several lines),
// a nested value as an outline of its fields, elements and entries, read from the typed
// values. "Copy value" and "Copy path" work on the selected row, or on the whole cell.
import AppKit
import DuckDBEngine
import LauncherCore
import Workbench

/// The colours and fonts of nested values, for the grid's cells and the inspector.
@MainActor
enum NestedPalette {
    private static func dynamic(_ light: NSColor, _ dark: NSColor) -> NSColor {
        NSColor(name: nil) { WorkbenchTheme.isDark($0) ? dark : light }
    }
    /// Map keys: the blue DuckDB's shell gives to names.
    static let mapKey = dynamic(WorkbenchTheme.color(DuckDBColors.light.schemaName), WorkbenchTheme.color(DuckDBColors.dark.schemaName))
    /// Field names: the same hue, quieter (half way to the grey of comments).
    static let fieldName = dynamic(WorkbenchTheme.color(0x4A6F94), WorkbenchTheme.color(0x7FA6C4))

    static func color(_ role: NestedRole) -> NSColor {
        switch role {
        case .punctuation: return .secondaryLabelColor
        case .fieldName: return fieldName
        case .mapKey: return mapKey
        case .value: return .labelColor
        case .null, .more: return .tertiaryLabelColor
        }
    }

    static func italic(_ font: NSFont) -> NSFont {
        NSFontManager.shared.convert(.systemFont(ofSize: font.pointSize - 1), toHaveTrait: .italicFontMask)
    }

    static func attributed(_ runs: [NestedRun], font: NSFont, paragraph: NSParagraphStyle? = nil) -> NSMutableAttributedString {
        let out = NSMutableAttributedString()
        let nullFont = italic(font)
        for run in runs {
            var attributes: [NSAttributedString.Key: Any] = [.font: run.role == .null ? nullFont : font, .foregroundColor: color(run.role)]
            if let paragraph { attributes[.paragraphStyle] = paragraph }
            out.append(NSAttributedString(string: run.text, attributes: attributes))
        }
        return out
    }
}

final class CellInspectorViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuItemValidation {
    private let column: ResultColumn
    private let row: Int
    private let columnIndex: Int
    private let handle: ResultHandle?
    private var value: NestedValue
    /// The value on screen is what a page carries, and that was cut: the whole one is on its way.
    private var isPartial: Bool
    private var nodes: [NestedNode] = []
    private var load: Task<Void, Never>?

    private let detail = WorkbenchTheme.label("", size: 10.5, color: .secondaryLabelColor)
    private let body = NSView()
    private var outline: NSOutlineView?
    private var textView: NSTextView?
    private static let rowFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    private static let rowHeight: CGFloat = 19
    private static let rowIdentifier = NSUserInterfaceItemIdentifier("node")

    /// - Parameters:
    ///   - value: what the grid has of the cell: its structure, or its text as a scalar.
    ///   - isPartial: `value` may be cut (a page's bounds); the whole cell is asked for.
    ///   - handle: where to ask; `nil` shows `value` as it is (pictures, tests).
    init(column: ResultColumn, columnIndex: Int, row: Int, value: NestedValue, isPartial: Bool, handle: ResultHandle?) {
        self.column = column
        self.columnIndex = columnIndex
        self.row = row
        self.value = value
        self.isPartial = isPartial && handle != nil
        self.handle = handle
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit { load?.cancel() }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 200))
        let title = WorkbenchTheme.label(column.name, size: 12, weight: .semibold)
        func button(_ title: String, _ action: Selector) -> NSButton {
            let button = NSButton(title: title, target: self, action: action)
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.translatesAutoresizingMaskIntoConstraints = false
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            return button
        }
        let copy = button("Copy value", #selector(copyValue(_:)))
        let path = button("Copy path", #selector(copyPath(_:)))
        copy.toolTip = "Copies the selected row’s value, or the whole cell: text as it is, a nested value in SQL notation"
        path.toolTip = "Copies the expression that leads to the selected row, starting at the column"
        body.translatesAutoresizingMaskIntoConstraints = false
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for sub in [title, detail, copy, path, body] as [NSView] { root.addSubview(sub) }
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            title.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            title.trailingAnchor.constraint(lessThanOrEqualTo: copy.leadingAnchor, constant: -8),
            // The line of type, row and size has the whole width, under the name and the buttons.
            detail.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 5),
            detail.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            detail.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -12),
            path.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            path.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            copy.trailingAnchor.constraint(equalTo: path.leadingAnchor, constant: -6),
            copy.centerYAnchor.constraint(equalTo: path.centerYAnchor),
            body.topAnchor.constraint(equalTo: detail.bottomAnchor, constant: 8),
            body.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            body.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            body.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10),
        ])
        view = root
        showValue()
        guard isPartial, let handle else { return }
        let row = row, columnIndex = columnIndex
        load = Task { [weak self] in
            guard let whole = try? await handle.cell(row: row, column: columnIndex), !Task.isCancelled, let self else { return }
            self.isPartial = false
            if whole != self.value {
                self.value = whole
                self.showValue()
            } else {
                self.showDetail()
            }
        }
    }

    // MARK: the value

    private var isNested: Bool {
        switch value {
        case .list, .structure, .map, .union: return true
        case .null, .scalar, .truncated: return false
        }
    }

    private func showDetail() {
        var parts = [column.typeName.count > 60 ? column.shortTypeName : column.typeName, "row \(Words.count(row + 1))"]
        switch value {
        case .scalar(let text, _): parts.append("\(Words.count(text.utf16.count)) characters")
        case .list(_, let count): parts.append(count == 1 ? "1 element" : "\(Words.count(count)) elements")
        case .map(_, let count): parts.append(count == 1 ? "1 entry" : "\(Words.count(count)) entries")
        case .structure(let fields): parts.append(fields.count == 1 ? "1 field" : "\(fields.count) fields")
        case .union(let tag, _): parts.append("member \(tag)")
        case .null, .truncated: break
        }
        if isPartial { parts.append("reading the whole value…") } else if value.isTruncated { parts.append("too large to show whole") }
        detail.stringValue = parts.joined(separator: " · ")
    }

    private func showValue() {
        showDetail()
        body.subviews.forEach { $0.removeFromSuperview() }
        outline = nil
        textView = nil
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        var size: NSSize
        if isNested {
            nodes = NestedOutline.rows(column: column.name, value: value)
            let outline = NSOutlineView()
            outline.headerView = nil
            outline.rowHeight = Self.rowHeight
            outline.indentationPerLevel = 14
            outline.style = .plain
            outline.backgroundColor = .clear
            outline.intercellSpacing = NSSize(width: 0, height: 0)
            outline.allowsMultipleSelection = false
            outline.usesAutomaticRowHeights = false
            let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("value"))
            tableColumn.width = 2_000
            tableColumn.resizingMask = []
            outline.addTableColumn(tableColumn)
            outline.outlineTableColumn = tableColumn
            outline.columnAutoresizingStyle = .noColumnAutoresizing
            outline.dataSource = self
            outline.delegate = self
            outline.setAccessibilityLabel("Value")
            let menu = NSMenu()
            menu.addItem(withTitle: "Copy Value", action: #selector(copyValue(_:)), keyEquivalent: "").target = self
            menu.addItem(withTitle: "Copy Path", action: #selector(copyPath(_:)), keyEquivalent: "").target = self
            outline.menu = menu
            scroll.documentView = outline
            self.outline = outline
            outline.reloadData()
            // Small values are shown open; of large ones the first level, to be opened where wanted.
            let all = NestedOutline.rowCount(nodes, limit: 60)
            if all <= 60 { outline.expandItem(nil, expandChildren: true) } else if nodes.count <= 12 { for node in nodes { outline.expandItem(node) } }
            var widest: CGFloat = 0
            for index in 0..<min(outline.numberOfRows, 200) {
                guard let node = outline.item(atRow: index) as? NestedNode else { continue }
                widest = max(widest, Self.text(of: node).size().width + CGFloat(outline.level(forRow: index) + 1) * 14 + 24)
            }
            tableColumn.width = max(widest, 200)
            size = NSSize(width: min(max(widest + 24, 360), 620), height: min(max(CGFloat(outline.numberOfRows) * Self.rowHeight + 82, 120), 460))
        } else {
            let text = NSTextView()
            text.isEditable = false
            text.isSelectable = true
            text.drawsBackground = false
            text.isRichText = false
            text.textContainerInset = NSSize(width: 4, height: 2)
            text.isHorizontallyResizable = true
            text.isVerticallyResizable = true
            text.autoresizingMask = [.width]
            text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            text.textContainer?.widthTracksTextView = false
            text.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            text.setAccessibilityLabel("Value")
            var lines = 1, longest = 4
            if case .scalar(let whole, _) = value {
                // JSON (and text that is a bracketed value) is laid out over lines; the rest is as it is.
                let shown = ValueLayout.pretty(whole) ?? whole
                text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
                text.textColor = .labelColor
                text.string = shown
                // (Measured on the start only: a value of megabytes is not walked for its size.)
                let start = CellText.head(shown, limit: 20_000).text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                lines = start.count
                longest = start.map(\.count).max() ?? 4
            } else {
                text.font = NestedPalette.italic(.systemFont(ofSize: 13))
                text.textColor = .tertiaryLabelColor
                text.string = value == .null ? "NULL" : "…"
            }
            scroll.documentView = text
            textView = text
            size = NSSize(width: min(max(CGFloat(longest) * 7.3 + 52, 360), 620), height: min(max(CGFloat(lines) * 16 + 82, 120), 460))
        }
        body.addSubview(scroll)
        scroll.pin(to: body)
        preferredContentSize = size
    }

    // MARK: the outline

    private static func text(of node: NestedNode) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let out = NestedPalette.attributed(node.label, font: rowFont, paragraph: paragraph)
        guard !node.isNote else { return out }
        out.append(NSAttributedString(string: "  ", attributes: [.font: rowFont]))
        // A row that can be opened says in short what is inside; a leaf is there in full
        // (as far as a line goes: Copy value has all of it).
        out.append(NestedPalette.attributed(NestedFormatter.standard.oneLine(node.value, budget: node.isContainer ? 64 : NestedFormatter.leafLimit), font: rowFont, paragraph: paragraph))
        return out
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? NestedNode)?.children.count ?? nodes.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? NestedNode)?.children[index] ?? nodes[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let node = item as? NestedNode else { return false }
        return node.isContainer && !node.children.isEmpty
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? NestedNode else { return nil }
        let field = (outlineView.makeView(withIdentifier: Self.rowIdentifier, owner: nil) as? NSTextField) ?? {
            let field = NSTextField(labelWithString: "")
            field.identifier = Self.rowIdentifier
            field.lineBreakMode = .byTruncatingTail
            field.cell?.usesSingleLineMode = true
            return field
        }()
        field.attributedStringValue = Self.text(of: node)
        field.toolTip = node.isNote ? nil : node.path
        return field
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        (item as? NestedNode)?.isNote == false
    }

    /// The row the commands are about: the one under a right click, else the selected one.
    private var chosenNode: NestedNode? {
        guard let outline else { return nil }
        let index = outline.clickedRow >= 0 ? outline.clickedRow : outline.selectedRow
        guard index >= 0, let node = outline.item(atRow: index) as? NestedNode, !node.isNote else { return nil }
        return node
    }

    // MARK: copying

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { chosenNode != nil }

    private func put(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func copyValue(_ sender: Any?) {
        if let node = chosenNode {
            put(node.copyText)
            return
        }
        switch value {
        // (An inspector shows up to 16 million characters of a text; a copy is of all of it.)
        case .scalar(let text, _) where !isPartial && text.utf16.count < NestedBounds.cell.textLength: put(text)
        case .null: put("NULL")
        default:
            // The whole cell, from the engine: what is shown here may be cut. Text as it is, a
            // nested value in SQL.
            guard let handle else { put(value.sqlText); return }
            let row = row, columnIndex = columnIndex, isScalar = !isNested
            Task { [weak self] in
                if isScalar, let text = try? await ResultExport.wholeText(row: row, column: columnIndex, of: handle) { self?.put(text) } else if !isScalar, let text = try? await ResultExport.wholeSQLText(row: row, column: columnIndex, of: handle) { self?.put(text) } else { NSSound.beep() }
            }
        }
    }

    @objc private func copyPath(_ sender: Any?) {
        put(chosenNode?.path ?? SQLText.quoted(column.name))
    }
}
