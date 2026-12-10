// What Quick Look shows for a Parquet file: the first rows as a table, the columns' names and
// types in the header, counts and the file's size in a line below; or one plain sentence when
// there is no table to show. AppKit only, system colours (light and dark by themselves),
// nothing editable. A library of its own so that it is tested without the extension.
//
// Everything that comes from the file (names, types, values, DuckDB's words about it) is put
// on screen as plain text: `stringValue` of labels and attributed strings made here from
// plain strings. Nothing of it is parsed as markup, opened, or run.
import AppKit
import DatabasePreview
import ParquetPreview
import PreviewSupport

open class ParquetPreviewViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    public let table = NSTableView()
    /// "2,100,000 rows · 8 columns · 102.6 MB · the first 1,000 rows".
    public let footer = NSTextField(labelWithString: "")
    /// The sentence that stands in for the table.
    public let message = NSTextField(wrappingLabelWithString: "")
    public private(set) var shown: ParquetPreviewTable?
    private let scroll = NSScrollView()
    public var limits = ParquetPreviewLimits()
    /// The short overview in place of the table where the view is small (PreviewSizing).
    /// False for a table that is a part of another preview. Set before the view is loaded.
    public var adaptsToSize = true
    /// The size at which all of it shows, for whoever has a say in the size. (Not
    /// preferredContentSize: AppKit holds a controller's view to that, in a pane of 200
    /// points too, and what the pane then shows is a corner of a view that is far larger.)
    public private(set) var idealSize = NSSize.zero
    let faces = PreviewFaces()
    /// The short overview is what shows now.
    public var isCompact: Bool { faces.isCompact }
    /// What the short overview says.
    public var compact: CompactContent { faces.compact.content }

    /// Where the reader keeps its scratch folder: the process's temporary directory, which for
    /// the extension is inside its sandbox container.
    public static var scratchRoot: URL { FileManager.default.temporaryDirectory.appendingPathComponent("ParquetPreview", isDirectory: true) }
    /// For the check program and the tests: another place for the scratch folders.
    public var scratchRoot = ParquetPreviewViewController.scratchRoot

    open override func loadView() {
        let root = Backdrop(frame: NSRect(x: 0, y: 0, width: 900, height: 560))
        table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.allowsColumnReordering = false
        table.allowsMultipleSelection = false
        table.allowsTypeSelect = false
        table.rowHeight = 20
        table.intercellSpacing = NSSize(width: 12, height: 2)
        table.gridStyleMask = [.solidVerticalGridLineMask]
        table.gridColor = .separatorColor
        table.dataSource = self
        table.delegate = self
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        footer.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        footer.textColor = .secondaryLabelColor
        footer.lineBreakMode = .byTruncatingTail
        footer.translatesAutoresizingMaskIntoConstraints = false
        message.font = .systemFont(ofSize: 13)
        message.textColor = .secondaryLabelColor
        message.alignment = .center
        message.isSelectable = false
        message.translatesAutoresizingMaskIntoConstraints = false
        message.isHidden = true
        // (Neither line of text makes the view wider than it is given.)
        footer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        message.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        faces.install(in: root)
        let full = faces.full
        full.addSubview(scroll)
        full.addSubview(footer)
        full.addSubview(message)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: full.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: full.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: full.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -5),
            footer.leadingAnchor.constraint(equalTo: full.leadingAnchor, constant: 10),
            footer.trailingAnchor.constraint(equalTo: full.trailingAnchor, constant: -10),
            footer.bottomAnchor.constraint(equalTo: full.bottomAnchor, constant: -6),
            message.centerXAnchor.constraint(equalTo: full.centerXAnchor),
            message.centerYAnchor.constraint(equalTo: full.centerYAnchor),
            message.widthAnchor.constraint(lessThanOrEqualTo: full.widthAnchor, constant: -80),
        ])
        view = root
    }

    open override func viewDidLayout() {
        super.viewDidLayout()
        faces.update(size: view.bounds.size, adapts: adaptsToSize)
    }

    /// "1,000 rows × 8 columns", and the columns with their types.
    public nonisolated static func compact(_ outcome: Result<ParquetPreviewTable, ParquetPreviewError>) -> CompactContent {
        switch outcome {
        case .failure(let error): return CompactContent(sentence: error.sentence)
        case .success(let result):
            let numbers = NumberFormatter()
            numbers.numberStyle = .decimal
            func number(_ value: Int) -> String { numbers.string(from: NSNumber(value: value)) ?? String(value) }
            let columns = result.columnCount == 1 ? "1 column" : "\(number(result.columnCount)) columns"
            let headline = result.rowCount.map { ($0 == 1 ? "1 row" : "\(number($0)) rows") + " × " + columns } ?? columns
            return CompactContent(headline: headline,
                                  items: result.columns.map { .init(name: PreviewText.oneLine($0.name, limit: 80), value: PreviewText.oneLine($0.typeName, limit: 40)) },
                                  unlisted: max(0, result.columnCount - result.columns.count))
        }
    }

    /// Reads the file off the main thread and shows what came of it; `completion` is called on
    /// the main thread when the view is ready, table or sentence.
    public func preview(_ file: URL, completion: @escaping () -> Void) {
        _ = view
        let limits = limits
        let root = scratchRoot
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = ParquetPreview.read(file, scratchRoot: root, limits: limits)
            DispatchQueue.main.async {
                self.show(outcome)
                completion()
            }
        }
    }

    /// Fills the view. Main thread.
    public func show(_ outcome: Result<ParquetPreviewTable, ParquetPreviewError>) {
        _ = view
        faces.compact.content = Self.compact(outcome)
        for column in table.tableColumns { table.removeTableColumn(column) }
        switch outcome {
        case .failure(let error):
            shown = nil
            scroll.isHidden = true
            footer.stringValue = ""
            message.stringValue = error.sentence
            message.isHidden = false
        case .success(let result):
            shown = result
            message.isHidden = true
            scroll.isHidden = false
            let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            for (index, column) in result.columns.enumerated() {
                let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(String(index)))
                tableColumn.title = column.name
                tableColumn.headerCell.attributedStringValue = Self.header(column)
                tableColumn.headerCell.alignment = column.isNumber ? .right : .left
                tableColumn.headerToolTip = "\(column.name)  \(column.typeName)"
                tableColumn.isEditable = false
                tableColumn.width = Self.width(of: index, in: result, header: tableColumn.headerCell.attributedStringValue, font: font)
                tableColumn.minWidth = 40
                tableColumn.maxWidth = 1_200
                table.addTableColumn(tableColumn)
            }
            footer.stringValue = Self.footerText(result)
            let width = min(1_400, max(480, table.tableColumns.reduce(CGFloat(24)) { $0 + $1.width + table.intercellSpacing.width }))
            idealSize = NSSize(width: width, height: min(800, max(240, CGFloat(result.rows.count + 1) * 22 + 60)))
        }
        table.reloadData()
    }

    static func header(_ column: ParquetPreviewColumn) -> NSAttributedString {
        let name = column.name.count > 60 ? String(column.name.prefix(60)) + "…" : column.name
        let type = column.typeName.count > 40 ? String(column.typeName.prefix(40)) + "…" : column.typeName
        let text = NSMutableAttributedString(string: name, attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.labelColor])
        text.append(NSAttributedString(string: "  " + type, attributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.secondaryLabelColor]))
        return text
    }

    /// What stands in the cells of a column whose values could not be read within the memory
    /// a preview has.
    nonisolated static let tooLargeText = "too large to show"

    /// Wide enough for the header and for the widest of the first rows, within bounds.
    static func width(of column: Int, in result: ParquetPreviewTable, header: NSAttributedString, font: NSFont) -> CGFloat {
        var longest = ""
        for row in result.rows.prefix(100) {
            let text = row[column] ?? (result.tooLarge.contains(column) ? tooLargeText : "NULL")
            if text.utf16.count > longest.utf16.count { longest = text }
        }
        let sample = longest.count > 60 ? String(longest.prefix(60)) : longest
        let cell = (sample as NSString).size(withAttributes: [.font: font]).width
        return min(420, max(60, max(cell, header.size().width) + 14))
    }

    nonisolated static func footerText(_ result: ParquetPreviewTable) -> String {
        let numbers = NumberFormatter()
        numbers.numberStyle = .decimal
        func number(_ value: Int) -> String { numbers.string(from: NSNumber(value: value)) ?? String(value) }
        var parts: [String] = []
        if let rows = result.rowCount { parts.append(rows == 1 ? "1 row" : "\(number(rows)) rows") }
        parts.append(result.columnCount == 1 ? "1 column" : "\(number(result.columnCount)) columns")
        parts.append(ByteCountFormatter.string(fromByteCount: Int64(result.fileSize), countStyle: .file))
        if let rows = result.rowCount, rows > result.rows.count { parts.append("the first \(number(result.rows.count)) rows") }
        if result.columnCount > result.columns.count { parts.append("the first \(number(result.columns.count)) columns") }
        if !result.tooLarge.isEmpty { parts.append(result.tooLarge.count == 1 ? "1 column too large to show" : "\(number(result.tooLarge.count)) columns too large to show") }
        return parts.joined(separator: " · ")
    }

    // MARK: the table

    public func numberOfRows(in tableView: NSTableView) -> Int { shown?.rows.count ?? 0 }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let column = Int(tableColumn.identifier.rawValue), let shown, row < shown.rows.count, column < shown.columns.count else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("cell")
        let field = tableView.makeView(withIdentifier: identifier, owner: nil) as? NSTextField ?? {
            let field = NSTextField(labelWithString: "")
            field.identifier = identifier
            field.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            field.lineBreakMode = .byTruncatingTail
            field.isEditable = false
            field.isSelectable = false
            field.allowsEditingTextAttributes = false
            return field
        }()
        let text = shown.rows[row][column]
        field.stringValue = text ?? (shown.tooLarge.contains(column) ? Self.tooLargeText : "NULL")
        field.textColor = text == nil ? .tertiaryLabelColor : .labelColor
        field.alignment = shown.columns[column].isNumber ? .right : .left
        return field
    }

    public func tableView(_ tableView: NSTableView, shouldEdit tableColumn: NSTableColumn?, row: Int) -> Bool { false }

    // MARK: pictures

    /// The view as Quick Look would show it, as PNG, in the given appearance: for the pictures
    /// in build/quicklook-shots and for the tests. Needs no screen.
    public func png(size: NSSize, appearance: NSAppearance.Name) -> Data? {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
        window.appearance = NSAppearance(named: appearance)
        window.contentViewController = self
        window.setContentSize(size)
        // (In Quick Look the panel is behind the view; a picture has to bring its own.)
        (view as? Backdrop)?.paints = true
        faces.compact.paints = true
        defer { faces.compact.paints = false }
        view.layoutSubtreeIfNeeded()
        faces.update(size: view.bounds.size, adapts: adaptsToSize)
        // (Without a screen the table has made no rows yet for the size it has now.)
        table.reloadData()
        scroll.contentView.scroll(to: NSPoint(x: 0, y: -(table.headerView?.frame.height ?? 0)))
        scroll.reflectScrolledClipView(scroll.contentView)
        scroll.tile()
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        view.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        (view as? Backdrop)?.paints = false
        return rep.representation(using: .png, properties: [:])
    }
}

/// The root view of a preview: nothing of its own, except in a picture, where it is the
/// window's background. Says when light turns to dark.
final class Backdrop: NSView {
    var paints = false { didSet { needsDisplay = true } }
    var appearanceChanged: (() -> Void)?
    override func draw(_ dirtyRect: NSRect) {
        guard paints else { return }
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        appearanceChanged?()
    }
}

/// Which of the previews a file gets. By what it is, not by what it is called: a Parquet
/// file begins with the four bytes "PAR1", a SQLite database with "SQLite format 3", a DuckDB
/// database has "DUCK" after its checksum. A file that is only called one of them gets that
/// preview too, which then says that it cannot be read. Everything else is shown as SQL text.
public enum PreviewKind: Sendable, Equatable {
    case parquet, database, sql

    public static func of(_ file: URL) -> PreviewKind {
        // (Opened so that something that is not a file, a pipe for one, does not make this wait.)
        let descriptor = open(file.path, O_RDONLY | O_NONBLOCK)
        if descriptor >= 0 {
            defer { close(descriptor) }
            var status = stat()
            var magic = [UInt8](repeating: 0, count: 4)
            if fstat(descriptor, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG, read(descriptor, &magic, 4) == 4, magic == Array("PAR1".utf8) { return .parquet }
        }
        if DatabaseKind.of(file) != nil { return .database }
        let ending = file.pathExtension.lowercased()
        if ending == "parquet" { return .parquet }
        return DatabaseKind.endings.contains(ending) ? .database : .sql
    }
}
