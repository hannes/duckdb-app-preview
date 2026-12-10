// What Quick Look shows for a database file, DuckDB's or SQLite's: a line about the file (its
// name, what it is, its size, how many tables and views), at the left the list of its tables
// and views (by schema, with their row counts), and at the right the one that is chosen: a
// table's columns with their types and what matters about them, its indexes, and its first
// rows in the table view of the Parquet preview; a view's statement, laid out and coloured
// by the SQL preview and never run. Or one plain sentence when there is nothing to show.
// AppKit only, system colours, nothing editable.
//
// The list is the stock control to choose with: a table view with one column, the arrow keys
// and a click work as everywhere. A list at the left and the chosen thing at the right is how
// the system's own previews of things with parts are laid out (an archive, a package), and
// it stays readable when the panel is small: the list keeps its width, the rest gives way.
//
// Everything that comes from the file (names, types, values, statements, the library's words
// about it) is put on screen as plain text. Nothing of it is parsed as markup, opened, or run.
import AppKit
import DatabasePreview
import ParquetPreview
import PreviewSupport
import SQLPreview

open class DatabasePreviewViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    /// "sales.duckdb   DuckDB database · written by DuckDB v1.4.0 · 12 MB · 5 tables · 1 view".
    public let header = NSTextField(labelWithString: "")
    /// "2 sequences: a, b · 1 macro: m", and what the person should know about what is shown.
    public let details = NSTextField(labelWithString: "")
    /// The tables and views.
    public let list = NSTableView()
    /// "main.orders   table · about 5,000 rows · 6 columns".
    public let entryTitle = NSTextField(labelWithString: "")
    /// The chosen table's columns: name, type, what matters.
    public let columnsTable = NSTableView()
    /// The chosen table's indexes and constraints.
    public let facts = NSTextField(labelWithString: "")
    /// The chosen table's first rows.
    public let rowsController = ParquetPreviewViewController()
    /// The chosen view's statement.
    public let definitionController = SQLPreviewViewController()
    /// The sentence that stands in for everything.
    public let message = NSTextField(wrappingLabelWithString: "")
    /// The sentence that stands in for the chosen entry's rows.
    public let entryMessage = NSTextField(wrappingLabelWithString: "")

    public private(set) var shown: DatabaseDocument?
    /// The place in the summary's entries of what the right side shows.
    public private(set) var selected: Int?
    /// A table or a statement is being read for the right side.
    public private(set) var isLoading = false
    public var limits = DatabasePreviewLimits()
    /// Reads what is chosen on the thread that chooses it, and not behind it: for the check
    /// program and the tests, which have no run loop to come back on.
    public var readsInline = false

    /// The short overview in place of the list and the table where the view is small (PreviewSizing).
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

    private var file: URL?
    private var shownName = ""
    private var tables: [Int: Result<DatabaseTable, DatabasePreviewError>] = [:]
    private var definitions: [Int: Result<SQLPreviewDocument, SQLPreviewError>] = [:]
    private var rows: [ListRow] = []
    private var asked = 0
    private let listScroll = NSScrollView()
    private let columnsScroll = NSScrollView()
    private let separator = NSBox()
    private let pane = NSView()
    private let content = NSView()
    private var columnsHeight: NSLayoutConstraint?
    private var noList: NSLayoutConstraint?
    private var messageInPane: NSLayoutConstraint?
    private var messageInRows: NSLayoutConstraint?

    enum ListRow: Equatable {
        case schema(String)
        case entry(Int)
        /// "and 8,000 more".
        case more(String)
    }

    /// Where the reader keeps its scratch folder: the process's temporary directory, which for
    /// the extension is inside its sandbox container.
    public static var scratchRoot: URL { FileManager.default.temporaryDirectory.appendingPathComponent("DatabasePreview", isDirectory: true) }
    /// For the check program and the tests: another place for the scratch folders.
    public var scratchRoot = DatabasePreviewViewController.scratchRoot

    open override func loadView() {
        let root = Backdrop(frame: NSRect(x: 0, y: 0, width: 900, height: 560))
        for label in [header, details, entryTitle, facts] {
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byTruncatingTail
            label.translatesAutoresizingMaskIntoConstraints = false
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        for label in [message, entryMessage] {
            label.font = .systemFont(ofSize: 13)
            label.textColor = .secondaryLabelColor
            label.alignment = .center
            label.isSelectable = false
            label.translatesAutoresizingMaskIntoConstraints = false
            // (A sentence wraps where the panel is narrow; it does not make the panel wide.)
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            label.isHidden = true
        }

        list.headerView = nil
        list.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("entry")))
        list.tableColumns[0].isEditable = false
        list.tableColumns[0].resizingMask = .autoresizingMask
        list.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        list.rowHeight = 22
        list.intercellSpacing = NSSize(width: 0, height: 0)
        list.allowsMultipleSelection = false
        list.allowsEmptySelection = true
        list.allowsTypeSelect = true
        list.backgroundColor = .clear
        list.floatsGroupRows = false
        list.style = .inset
        list.dataSource = self
        list.delegate = self
        list.setAccessibilityLabel("Tables and views")
        listScroll.documentView = list
        listScroll.hasVerticalScroller = true
        listScroll.autohidesScrollers = true
        listScroll.borderType = .noBorder
        listScroll.drawsBackground = false
        listScroll.translatesAutoresizingMaskIntoConstraints = false

        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        for (identifier, title, width) in [("name", "Column", 180.0), ("type", "Type", 150.0), ("attributes", "", 320.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(identifier))
            column.title = title
            column.width = width
            column.minWidth = 60
            column.isEditable = false
            columnsTable.addTableColumn(column)
        }
        columnsTable.usesAlternatingRowBackgroundColors = true
        columnsTable.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        columnsTable.allowsColumnReordering = false
        columnsTable.allowsMultipleSelection = false
        columnsTable.allowsTypeSelect = false
        columnsTable.selectionHighlightStyle = .none
        columnsTable.rowHeight = 19
        columnsTable.intercellSpacing = NSSize(width: 12, height: 1)
        columnsTable.style = .plain
        columnsTable.dataSource = self
        columnsTable.delegate = self
        columnsTable.setAccessibilityLabel("Columns")
        columnsScroll.documentView = columnsTable
        columnsScroll.hasVerticalScroller = true
        columnsScroll.autohidesScrollers = true
        columnsScroll.borderType = .noBorder
        columnsScroll.translatesAutoresizingMaskIntoConstraints = false

        definitionController.showsHeader = false
        // (Parts of this preview: they stay what they are when they are small.)
        definitionController.adaptsToSize = false
        rowsController.adaptsToSize = false
        addChild(rowsController)
        addChild(definitionController)
        let rowsView = rowsController.view, definitionView = definitionController.view
        (rowsView as? Backdrop)?.paints = false
        for view in [rowsView, definitionView, pane, content] { view.translatesAutoresizingMaskIntoConstraints = false }

        faces.install(in: root)
        let full = faces.full
        full.addSubview(header)
        full.addSubview(details)
        full.addSubview(content)
        full.addSubview(message)
        content.addSubview(listScroll)
        content.addSubview(separator)
        content.addSubview(pane)
        for view in [entryTitle, columnsScroll, facts, rowsView, definitionView, entryMessage] { pane.addSubview(view) }

        let listWidth = listScroll.widthAnchor.constraint(equalToConstant: 210)
        // (Both wishes give way to the size the panel has: below the priority a window is sized with.)
        listWidth.priority = NSLayoutConstraint.Priority(490)
        let height = columnsScroll.heightAnchor.constraint(equalToConstant: 120)
        height.priority = NSLayoutConstraint.Priority(490)
        columnsHeight = height
        noList = listScroll.widthAnchor.constraint(equalToConstant: 0)
        messageInPane = entryMessage.centerYAnchor.constraint(equalTo: pane.centerYAnchor)
        messageInRows = entryMessage.centerYAnchor.constraint(equalTo: rowsView.centerYAnchor)
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: full.leadingAnchor, constant: 10),
            header.trailingAnchor.constraint(equalTo: full.trailingAnchor, constant: -10),
            header.topAnchor.constraint(equalTo: full.topAnchor, constant: 6),
            details.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            details.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            details.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 2),
            content.leadingAnchor.constraint(equalTo: full.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: full.trailingAnchor),
            content.topAnchor.constraint(equalTo: details.bottomAnchor, constant: 5),
            content.bottomAnchor.constraint(equalTo: full.bottomAnchor),

            listScroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            listScroll.topAnchor.constraint(equalTo: content.topAnchor),
            listScroll.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            listWidth,
            listScroll.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor, multiplier: 0.36),
            separator.leadingAnchor.constraint(equalTo: listScroll.trailingAnchor),
            separator.topAnchor.constraint(equalTo: content.topAnchor),
            separator.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            separator.widthAnchor.constraint(equalToConstant: 1),
            pane.leadingAnchor.constraint(equalTo: separator.trailingAnchor),
            pane.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            pane.topAnchor.constraint(equalTo: content.topAnchor),
            pane.bottomAnchor.constraint(equalTo: content.bottomAnchor),

            entryTitle.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 10),
            entryTitle.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -10),
            entryTitle.topAnchor.constraint(equalTo: pane.topAnchor, constant: 4),
            columnsScroll.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            columnsScroll.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            columnsScroll.topAnchor.constraint(equalTo: entryTitle.bottomAnchor, constant: 5),
            height,
            columnsScroll.heightAnchor.constraint(lessThanOrEqualTo: pane.heightAnchor, multiplier: 0.36),
            facts.leadingAnchor.constraint(equalTo: entryTitle.leadingAnchor),
            facts.trailingAnchor.constraint(equalTo: entryTitle.trailingAnchor),
            facts.topAnchor.constraint(equalTo: columnsScroll.bottomAnchor, constant: 4),
            rowsView.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            rowsView.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            rowsView.topAnchor.constraint(equalTo: facts.bottomAnchor, constant: 4),
            rowsView.bottomAnchor.constraint(equalTo: pane.bottomAnchor),
            definitionView.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            definitionView.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            definitionView.topAnchor.constraint(equalTo: entryTitle.bottomAnchor, constant: 5),
            definitionView.bottomAnchor.constraint(equalTo: pane.bottomAnchor),
            entryMessage.centerXAnchor.constraint(equalTo: pane.centerXAnchor),
            entryMessage.widthAnchor.constraint(lessThanOrEqualTo: pane.widthAnchor, constant: -40),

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

    /// "DuckDB database · 2 tables · 1 view", then the tables with their row counts, the
    /// one with the most rows first where every count is known (else as the file has them),
    /// and after them the views.
    public nonisolated static func compact(_ outcome: Result<DatabaseDocument, DatabasePreviewError>) -> CompactContent {
        switch outcome {
        case .failure(let error): return CompactContent(sentence: error.sentence)
        case .success(let document):
            let summary = document.summary
            var parts = [summary.facts.first ?? "Database"]
            parts.append(counted(summary.tableCount, "table", "tables"))
            if summary.viewCount > 0 { parts.append(counted(summary.viewCount, "view", "views")) }
            let headline = parts.joined(separator: " · ")
            if summary.entries.isEmpty { return CompactContent(headline: headline, items: [.init(name: "No tables and no views", value: "")]) }
            var tables = summary.entries.filter { $0.kind != .view }
            if tables.allSatisfy({ $0.rows != nil || $0.kind == .virtualTable }) {
                // (Stable: tables with the same count stay in the file's order.)
                tables = tables.enumerated().sorted { ($0.element.rows ?? -1, -$0.offset) > ($1.element.rows ?? -1, -$1.offset) }.map(\.element)
            }
            func item(_ entry: DatabaseEntry) -> CompactContent.Item {
                // (As in the full preview's title: the main schema goes without saying.)
                let name = (entry.schema.isEmpty || entry.schema == "main" ? "" : entry.schema + ".") + entry.name
                let value: String
                switch entry.kind {
                case .view: value = "view"
                case .virtualTable: value = "virtual"
                case .table: value = entry.rows.map { EntryCell.short($0) + ($0 == 1 ? " row" : " rows") } ?? ""
                }
                return .init(name: PreviewText.oneLine(name, limit: 80), value: value)
            }
            let listed = tables + summary.entries.filter { $0.kind == .view }
            return CompactContent(headline: headline, items: listed.map(item), unlisted: max(0, summary.tableCount + summary.viewCount - listed.count))
        }
    }

    /// Reads the file off the main thread and shows what came of it; `completion` is called on
    /// the main thread when the view is ready.
    public func preview(_ file: URL, completion: @escaping () -> Void) {
        _ = view
        let limits = limits
        let root = scratchRoot
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = DatabasePreview.read(file, scratchRoot: root, limits: limits)
            // The statement of a view that is shown first, laid out before the view appears.
            var definition: Result<SQLPreviewDocument, SQLPreviewError>?
            if case .success(let document) = outcome, let selected = document.selected, document.table == nil, let text = document.summary.entries[selected].definition {
                definition = SQLPreview.read(text: text)
            }
            DispatchQueue.main.async {
                self.show(outcome, file: file, definition: definition)
                completion()
            }
        }
    }

    /// Fills the view. Main thread. `file` is asked again when the person chooses another
    /// table; its name is for the header only.
    public func show(_ outcome: Result<DatabaseDocument, DatabasePreviewError>, file: URL, definition: Result<SQLPreviewDocument, SQLPreviewError>? = nil) {
        _ = view
        faces.compact.content = Self.compact(outcome)
        self.file = file
        shownName = PreviewText.oneLine(file.lastPathComponent, limit: 80)
        tables = [:]
        definitions = [:]
        asked += 1
        isLoading = false
        switch outcome {
        case .failure(let error):
            shown = nil
            selected = nil
            rows = []
            content.isHidden = true
            header.stringValue = ""
            details.stringValue = ""
            message.stringValue = error.sentence
            message.isHidden = false
        case .success(let document):
            shown = document
            message.isHidden = true
            content.isHidden = false
            header.attributedStringValue = Self.headerLine(document.summary, name: shownName)
            details.stringValue = Self.detailsText(document.summary)
            details.toolTip = details.stringValue
            rows = Self.listRows(document.summary)
            if let selected = document.selected {
                if let table = document.table { tables[selected] = .success(table) }
                if let definition { definitions[selected] = definition }
            }
            idealSize = NSSize(width: 900, height: 560)
        }
        // (A database with nothing in it has no list.)
        noList?.isActive = rows.isEmpty
        listScroll.isHidden = rows.isEmpty
        separator.isHidden = rows.isEmpty
        list.reloadData()
        if let selected = shown?.selected, let row = rows.firstIndex(of: .entry(selected)) {
            list.selectRowIndexes([row], byExtendingSelection: false)
            list.scrollRowToVisible(row)
        }
        choose(shown?.selected)
    }

    /// Shows the entry at `index` at the right, reading it first when it has not been read.
    public func choose(_ index: Int?) {
        selected = index
        asked += 1
        isLoading = false
        guard let document = shown, let index, document.summary.entries.indices.contains(index) else {
            showEntry(title: NSAttributedString(), table: nil, definition: nil,
                      sentence: shown.map { $0.summary.entries.isEmpty ? "This database has no tables and no views." : "" })
            return
        }
        let entry = document.summary.entries[index]
        let title = Self.title(entry, table: tables[index].flatMap { try? $0.get() })
        switch entry.kind {
        case .table:
            if let known = tables[index] {
                switch known {
                case .success(let table): showEntry(title: title, table: (entry, table), definition: nil, sentence: table.rowsProblem)
                case .failure(let error): showEntry(title: title, table: nil, definition: nil, sentence: error.sentence)
                }
                return
            }
            guard let file else { return }
            showEntry(title: title, table: nil, definition: nil, sentence: nil)
            let ticket = asked, limits = limits, root = scratchRoot
            if readsInline {
                tables[index] = DatabasePreview.table(entry, of: file, scratchRoot: root, limits: limits)
                choose(index)
                return
            }
            isLoading = true
            DispatchQueue.global(qos: .userInitiated).async {
                let outcome = DatabasePreview.table(entry, of: file, scratchRoot: root, limits: limits)
                DispatchQueue.main.async {
                    self.tables[index] = outcome
                    if self.asked == ticket { self.choose(index) }
                }
            }
        case .view, .virtualTable:
            guard let text = entry.definition, !text.isEmpty else {
                showEntry(title: title, table: nil, definition: nil, sentence: "The file has no statement for this \(entry.kind == .view ? "view" : "table").")
                return
            }
            if let known = definitions[index] {
                showEntry(title: title, table: nil, definition: known, sentence: nil)
                return
            }
            showEntry(title: title, table: nil, definition: nil, sentence: nil)
            let ticket = asked
            if readsInline {
                definitions[index] = SQLPreview.read(text: text)
                choose(index)
                return
            }
            isLoading = true
            DispatchQueue.global(qos: .userInitiated).async {
                let outcome = SQLPreview.read(text: text)
                DispatchQueue.main.async {
                    self.definitions[index] = outcome
                    if self.asked == ticket { self.choose(index) }
                }
            }
        }
    }

    private var shownTable: DatabaseTable?

    private func showEntry(title: NSAttributedString, table: (DatabaseEntry, DatabaseTable)?, definition: Result<SQLPreviewDocument, SQLPreviewError>?, sentence: String?) {
        entryTitle.attributedStringValue = title
        shownTable = table?.1
        columnsTable.reloadData()
        columnsScroll.isHidden = table == nil
        facts.isHidden = table == nil
        rowsController.view.isHidden = true
        definitionController.view.isHidden = true
        entryMessage.isHidden = true
        if let (entry, table) = table {
            facts.stringValue = Self.factsText(table)
            facts.toolTip = facts.stringValue
            // As high as its first eight columns (the rest scrolls), where the panel has the room.
            let last = min(8, table.columns.count) - 1
            columnsHeight?.constant = (columnsTable.headerView?.frame.height ?? 24) + (last >= 0 ? columnsTable.rect(ofRow: last).maxY : 0) + 1
            columnsTable.sizeToFit()
            if table.rowsProblem == nil {
                rowsController.show(.success(Self.grid(table, entry: entry)))
                rowsController.footer.stringValue = Self.footerText(table, entry: entry)
                rowsController.view.isHidden = false
            }
        }
        if let definition {
            definitionController.show(definition, name: "")
            definitionController.view.isHidden = false
        }
        if let sentence, !sentence.isEmpty {
            // In the middle of what is free: below the columns of a table, else of the whole side.
            messageInPane?.isActive = false
            messageInRows?.isActive = false
            (table == nil ? messageInPane : messageInRows)?.isActive = true
            entryMessage.stringValue = sentence
            entryMessage.isHidden = false
        }
    }

    // MARK: words

    private nonisolated static func number(_ value: Int) -> String {
        let numbers = NumberFormatter()
        numbers.numberStyle = .decimal
        return numbers.string(from: NSNumber(value: value)) ?? String(value)
    }

    private nonisolated static func counted(_ count: Int, _ one: String, _ many: String) -> String { count == 1 ? "1 \(one)" : "\(number(count)) \(many)" }

    static func headerLine(_ summary: DatabaseSummary, name: String) -> NSAttributedString {
        let size = NSFont.smallSystemFontSize
        let line = NSMutableAttributedString(string: name, attributes: [.font: NSFont.systemFont(ofSize: size, weight: .semibold), .foregroundColor: NSColor.labelColor])
        line.append(NSAttributedString(string: "   " + headerText(summary), attributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.secondaryLabelColor]))
        return line
    }

    /// "DuckDB database · written by DuckDB v1.4.0 · storage version v1.4.0+ · 12 MB · 5 tables · 1 view".
    public nonisolated static func headerText(_ summary: DatabaseSummary) -> String {
        var parts = summary.facts
        parts.append(ByteCountFormatter.string(fromByteCount: Int64(summary.fileSize), countStyle: .file))
        if summary.schemas.count > 1 { parts.append(counted(summary.schemas.count, "schema", "schemas")) }
        parts.append(counted(summary.tableCount, "table", "tables"))
        parts.append(counted(summary.viewCount, "view", "views"))
        return parts.joined(separator: " · ")
    }

    /// "3 indexes · 2 sequences: a, b · 1 macro: m", then the notes.
    public nonisolated static func detailsText(_ summary: DatabaseSummary) -> String {
        var parts: [String] = []
        if summary.indexCount > 0 { parts.append(counted(summary.indexCount, "index", "indexes")) }
        for other in summary.others {
            let label = other.count == 1 ? String(other.label.dropLast()) : other.label
            let names = other.names.joined(separator: ", ") + (other.count > other.names.count ? ", …" : "")
            parts.append("\(number(other.count)) \(label)\(other.names.isEmpty ? "" : ": " + names)")
        }
        parts.append(contentsOf: summary.notes)
        return parts.joined(separator: " · ")
    }

    /// The list: a line for each schema where there is more than the main one, the entries,
    /// and a last line that says how many are not listed.
    nonisolated static func listRows(_ summary: DatabaseSummary) -> [ListRow] {
        var rows: [ListRow] = []
        let named = Set(summary.entries.map(\.schema)).count > 1 || summary.entries.contains { !$0.schema.isEmpty && $0.schema != "main" }
        var schema: String?
        for (index, entry) in summary.entries.enumerated() {
            if named, entry.schema != schema {
                schema = entry.schema
                rows.append(.schema(entry.schema))
            }
            rows.append(.entry(index))
        }
        let all = summary.tableCount + summary.viewCount
        if all > summary.entries.count { rows.append(.more("and \(number(all - summary.entries.count)) more")) }
        return rows
    }

    static func title(_ entry: DatabaseEntry, table: DatabaseTable?) -> NSAttributedString {
        let size = NSFont.smallSystemFontSize
        let name = (entry.schema.isEmpty || entry.schema == "main" ? "" : entry.schema + ".") + entry.name
        let line = NSMutableAttributedString(string: name, attributes: [.font: NSFont.systemFont(ofSize: size, weight: .semibold), .foregroundColor: NSColor.labelColor])
        line.append(NSAttributedString(string: "   " + titleText(entry, table: table), attributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.secondaryLabelColor]))
        return line
    }

    /// "table · about 5,000 rows · 6 columns", "view · its statement, not run".
    public nonisolated static func titleText(_ entry: DatabaseEntry, table: DatabaseTable?) -> String {
        switch entry.kind {
        case .view: return "view · its statement, which is not run"
        case .virtualTable: return "virtual table · its statement; it is not read"
        case .table:
            var parts = ["table"]
            if let rows = entry.rows { parts.append((entry.rowsAreEstimated && rows > 0 ? "about " : "") + counted(rows, "row", "rows")) }
            if let columns = table?.columnCount ?? entry.columnCount { parts.append(counted(columns, "column", "columns")) }
            return parts.joined(separator: " · ")
        }
    }

    /// "Indexes: ix (name), unique ux (a, b) · foreign key (a) references t (id)".
    public nonisolated static func factsText(_ table: DatabaseTable) -> String {
        var parts: [String] = []
        if !table.indexes.isEmpty {
            parts.append((table.indexes.count == 1 ? "Index: " : "Indexes: ") + table.indexes.map { ($0.isUnique ? "unique " : "") + $0.name + " " + $0.columns }.joined(separator: ", "))
        } else {
            parts.append("No indexes")
        }
        parts.append(contentsOf: table.constraints)
        return parts.joined(separator: " · ")
    }

    /// "the first 100 rows · 3 of 250 columns · generated columns are not computed".
    public nonisolated static func footerText(_ table: DatabaseTable, entry: DatabaseEntry) -> String {
        var parts: [String] = []
        if table.rows.isEmpty {
            parts.append("no rows")
        } else if let rows = entry.rows, rows <= table.rows.count, !entry.rowsAreEstimated {
            parts.append(counted(table.rows.count, "row", "rows"))
        } else {
            parts.append(table.rows.count == 1 ? "the first row" : "the first \(number(table.rows.count)) rows")
        }
        let generated = table.columns.filter { $0.attributes.contains("generated") }.count
        if table.shown.count + generated < table.columnCount { parts.append("the first \(number(table.shown.count)) of \(number(table.columnCount)) columns") }
        if generated > 0 { parts.append(generated == 1 ? "1 generated column is not computed" : "\(number(generated)) generated columns are not computed") }
        if !table.tooLarge.isEmpty { parts.append(table.tooLarge.count == 1 ? "1 value too large to show" : "\(number(table.tooLarge.count)) values too large to show") }
        return parts.joined(separator: " · ")
    }

    /// The table's rows as the Parquet preview's table view takes them.
    nonisolated static func grid(_ table: DatabaseTable, entry: DatabaseEntry) -> ParquetPreviewTable {
        let columns = table.shown.enumerated().map { place, column in
            ParquetPreviewColumn(name: table.columns[column].name, typeName: table.columns[column].type, isNumber: table.numeric.contains(place))
        }
        var rows = table.rows
        for cell in table.tooLarge where rows.indices.contains(cell.row) && rows[cell.row].indices.contains(cell.column) {
            rows[cell.row][cell.column] = ParquetPreviewViewController.tooLargeText
        }
        return ParquetPreviewTable(columns: columns, columnCount: table.columnCount, rows: rows, rowCount: entry.rows, fileSize: 0, seconds: 0)
    }

    // MARK: the tables

    public func numberOfRows(in tableView: NSTableView) -> Int {
        tableView === list ? rows.count : (shownTable?.columns.count ?? 0)
    }

    public func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        guard tableView === list, rows.indices.contains(row) else { return false }
        if case .schema = rows[row] { return true }
        return false
    }

    public func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        guard tableView === list, rows.indices.contains(row) else { return false }
        if case .entry = rows[row] { return true }
        return false
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === list {
            guard rows.indices.contains(row), let summary = shown?.summary else { return nil }
            switch rows[row] {
            case .schema(let name):
                let field = label(in: tableView, "schema")
                field.stringValue = name
                field.font = .systemFont(ofSize: 11, weight: .semibold)
                field.textColor = .secondaryLabelColor
                return field
            case .more(let text):
                let field = label(in: tableView, "more")
                field.stringValue = text
                field.font = .systemFont(ofSize: 11)
                field.textColor = .tertiaryLabelColor
                return field
            case .entry(let index):
                let cell = tableView.makeView(withIdentifier: EntryCell.identifier, owner: nil) as? EntryCell ?? EntryCell()
                cell.show(summary.entries[index])
                return cell
            }
        }
        guard let tableColumn, let table = shownTable, table.columns.indices.contains(row) else { return nil }
        let column = table.columns[row]
        let field = label(in: tableView, "cell")
        field.font = .systemFont(ofSize: 12)
        switch tableColumn.identifier.rawValue {
        case "name": field.stringValue = column.name; field.textColor = .labelColor
        case "type": field.stringValue = column.type; field.textColor = .secondaryLabelColor
        default: field.stringValue = column.attributes.joined(separator: ", "); field.textColor = .secondaryLabelColor
        }
        field.toolTip = field.stringValue
        return field
    }

    private func label(in tableView: NSTableView, _ name: String) -> NSTextField {
        let identifier = NSUserInterfaceItemIdentifier(name)
        if let field = tableView.makeView(withIdentifier: identifier, owner: nil) as? NSTextField { return field }
        let field = NSTextField(labelWithString: "")
        field.identifier = identifier
        field.lineBreakMode = .byTruncatingTail
        field.isEditable = false
        field.isSelectable = false
        field.allowsEditingTextAttributes = false
        return field
    }

    public func tableView(_ tableView: NSTableView, shouldEdit tableColumn: NSTableColumn?, row: Int) -> Bool { false }

    public func tableViewSelectionDidChange(_ notification: Notification) {
        guard notification.object as? NSTableView === list else { return }
        let row = list.selectedRow
        guard rows.indices.contains(row), case .entry(let index) = rows[row] else { return }
        if index != selected { choose(index) }
    }

    // MARK: pictures

    /// The view as Quick Look would show it, as PNG, in the given appearance: for pictures
    /// and for the tests. Needs no screen. Waits for what is being read for the right side.
    public func png(size: NSSize, appearance: NSAppearance.Name) -> Data? {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
        window.appearance = NSAppearance(named: appearance)
        window.contentViewController = self
        window.setContentSize(size)
        (view as? Backdrop)?.paints = true
        faces.compact.paints = true
        defer { faces.compact.paints = false }
        let deadline = Date().addingTimeInterval(limits.seconds + limits.graceSeconds + 5)
        while isLoading, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        window.setContentSize(size)
        view.layoutSubtreeIfNeeded()
        faces.update(size: view.bounds.size, adapts: adaptsToSize)
        list.reloadData()
        if let selected, let row = rows.firstIndex(of: .entry(selected)) { list.selectRowIndexes([row], byExtendingSelection: false) }
        columnsTable.reloadData()
        columnsScroll.tile()
        // (Without a screen the tables have made no rows yet for the size they have now.)
        rowsController.table.reloadData()
        if let scroll = rowsController.table.enclosingScrollView {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: -(rowsController.table.headerView?.frame.height ?? 0)))
            scroll.reflectScrolledClipView(scroll.contentView)
            scroll.tile()
        }
        if !definitionController.view.isHidden {
            if let container = definitionController.textView.textContainer { definitionController.textView.layoutManager?.ensureLayout(for: container) }
            definitionController.textView.sizeToFit()
        }
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        view.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        (view as? Backdrop)?.paints = false
        return rep.representation(using: .png, properties: [:])
    }
}

/// A table or a view in the list: a small picture of what it is, its name, and at the right
/// how many rows it has.
final class EntryCell: NSView {
    static let identifier = NSUserInterfaceItemIdentifier("entry")
    private let icon = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let count = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.contentTintColor = .secondaryLabelColor
        icon.imageScaling = .scaleProportionallyDown
        name.font = .systemFont(ofSize: 12)
        name.lineBreakMode = .byTruncatingMiddle
        name.translatesAutoresizingMaskIntoConstraints = false
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        count.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        count.textColor = .secondaryLabelColor
        count.alignment = .right
        count.translatesAutoresizingMaskIntoConstraints = false
        count.setContentCompressionResistancePriority(.required, for: .horizontal)
        count.setContentHuggingPriority(.required, for: .horizontal)
        addSubview(icon)
        addSubview(name)
        addSubview(count)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 15),
            icon.heightAnchor.constraint(equalToConstant: 15),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5),
            name.centerYAnchor.constraint(equalTo: centerYAnchor),
            count.leadingAnchor.constraint(greaterThanOrEqualTo: name.trailingAnchor, constant: 6),
            count.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            count.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not from a nib") }

    func show(_ entry: DatabaseEntry) {
        let symbol: String, what: String
        switch entry.kind {
        case .table: symbol = "tablecells"; what = "table"
        case .view: symbol = "eye"; what = "view"
        case .virtualTable: symbol = "tablecells.badge.ellipsis"; what = "virtual table"
        }
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: what) ?? NSImage(systemSymbolName: "tablecells", accessibilityDescription: what)
        name.stringValue = entry.name
        toolTip = entry.name
        count.stringValue = entry.rows.map { Self.short($0) } ?? ""
    }

    /// "5,000", "1.2M": as much as fits beside a name.
    static func short(_ rows: Int) -> String {
        if rows >= 1_000_000_000 { return String(format: "%.1fB", Double(rows) / 1e9) }
        if rows >= 10_000_000 { return String(format: "%.0fM", Double(rows) / 1e6) }
        if rows >= 1_000_000 { return String(format: "%.1fM", Double(rows) / 1e6) }
        let numbers = NumberFormatter()
        numbers.numberStyle = .decimal
        return numbers.string(from: NSNumber(value: rows)) ?? String(rows)
    }
}
