// The sidebar of a database window: a source list of the attached databases, their schemas,
// tables and views, and columns with their types, under a filter field. The tree comes from
// Workbench.CatalogTree; rows that were open stay open when a new snapshot arrives.
import AppKit
import LauncherCore
import DuckDBEngine
import Workbench

@MainActor
protocol SidebarDelegate: AnyObject {
    /// A new query tab with this text (a double click on a table, "Preview data", "Summarize").
    /// `showing`: how its answer gets on screen without a key pressed (`nil`: the tab is only opened).
    func sidebar(_ sidebar: SidebarViewController, openQuery text: String, title: String?, showing: QueryTabModel.Showing?)
    /// A name into the editor at the cursor (a double click on a column, "Insert Name into Editor").
    func sidebar(_ sidebar: SidebarViewController, insert text: String)
    func sidebarRefresh(_ sidebar: SidebarViewController)
    func sidebarAttachDatabase(_ sidebar: SidebarViewController)
    func sidebar(_ sidebar: SidebarViewController, detach database: String)
    /// The summary of a table or view in the main area (a click; the arrow keys, `debounced`;
    /// "Preview Data" and "Show Definition" with the part to bring into view).
    func sidebar(_ sidebar: SidebarViewController, summarize path: [String], section: TableSummaryViewController.Section?, debounced: Bool)
    /// A query tab on a table or view (a double click, Return).
    func sidebar(_ sidebar: SidebarViewController, query path: [String])
    /// "Locate…" and "Remove" on the notice about a database of the last session that could not be attached again.
    func sidebar(_ sidebar: SidebarViewController, locate notice: AttachmentNotice)
    func sidebar(_ sidebar: SidebarViewController, remove notice: AttachmentNotice)
    /// "Allow" or "Not Now" on the line about remote databases of the last session.
    func sidebar(_ sidebar: SidebarViewController, allowRemoteRestore allow: Bool)
}

final class SidebarViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate, NSSearchFieldDelegate, NSMenuDelegate {
    weak var delegate: SidebarDelegate?
    private let syntax: SQLSyntax
    private let outline = SidebarOutlineView()
    /// Comments of tables, views and columns by path, from the catalog: the rows' tooltips.
    private var comments: [[String]: String] = [:]
    /// How many columns each table and view has, by path (asked for every table a filter leaves).
    private var columnCounts: [[String]: Int] = [:]
    /// Rows are being selected by the app (a new catalog, the last session's selection): no summary follows.
    private var isRestoringSelection = false
    private let scrollView = NSScrollView()
    private let filterField = NSSearchField()
    private let notice = WorkbenchTheme.label("", size: 12, color: .secondaryLabelColor)
    private var snapshot = CatalogSnapshot.empty
    /// The database and schema the query tab on screen uses: first in the list, open, marked.
    private var current: CurrentNamespace?
    private var roots: [CatalogNode] = []
    private var expanded: Set<[String]> = []
    private var hasShownCatalog = false
    private var isEnabled = true
    /// Under the list: what is being brought back from the last session, and what could not be.
    private let restoreStack = NSStackView()
    private var restoreNotices: [AttachmentNotice] = []

    init(syntax: SQLSyntax) {
        self.syntax = syntax
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView()

        filterField.placeholderString = "Filter"
        filterField.controlSize = .regular
        filterField.sendsSearchStringImmediately = true
        filterField.delegate = self
        filterField.target = self
        filterField.action = #selector(filterChanged(_:))
        filterField.translatesAutoresizingMaskIntoConstraints = false
        filterField.setAccessibilityLabel("Filter tables and columns")

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .sourceList
        outline.rowSizeStyle = .default
        outline.floatsGroupRows = false
        outline.indentationPerLevel = 10
        outline.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        outline.autoresizesOutlineColumn = false
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(clicked(_:))
        outline.doubleAction = #selector(doubleClicked(_:))
        outline.onReturn = { [weak self] in self?.returnPressed() ?? false }
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        outline.setDraggingSourceOperationMask(.copy, forLocal: true)
        outline.setAccessibilityLabel("Databases, tables and columns")
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu

        scrollView.documentView = outline
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.automaticallyAdjustsContentInsets = false

        notice.alignment = .center
        notice.maximumNumberOfLines = 0
        notice.lineBreakMode = .byWordWrapping

        restoreStack.orientation = .vertical
        restoreStack.alignment = .leading
        restoreStack.spacing = 6
        restoreStack.translatesAutoresizingMaskIntoConstraints = false
        for sub in [filterField, scrollView, notice, restoreStack] { root.addSubview(sub) }
        NSLayoutConstraint.activate([
            filterField.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor, constant: 4),
            filterField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            filterField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            scrollView.topAnchor.constraint(equalTo: filterField.bottomAnchor, constant: 6),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: restoreStack.topAnchor),
            restoreStack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            restoreStack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            restoreStack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            notice.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            notice.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            notice.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
        ])
        view = root
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        outline.sizeLastColumnToFit()
    }

    // MARK: the catalog

    /// A new snapshot of the catalog (or the same one with another filter).
    /// - Parameter opening: rows that are opened with it, as paths of names (`FileViewsReveal`: the database of the
    ///   files' views, the first time it holds one). Nothing else of the list changes for them: the selection and the
    ///   keyboard stay where they are, and the list stands where it stood, unless nothing is selected and the
    ///   opened row is out of sight.
    func show(_ new: CatalogSnapshot, current newCurrent: CurrentNamespace? = nil, opening: [[String]] = []) {
        _ = view
        guard new != snapshot || newCurrent != current || !hasShownCatalog || restoredPending || !opening.isEmpty else { return }
        // (The rows of the last session are opened by the first catalog that has rows.) Those of a database that is
        // not in it wait for theirs: the files of a conversation are attached again a moment after the window's own
        // database is read, and their rows were open when the app quit.
        let names = Set(new.databases.map(\.name))
        if restoredPending {
            if !new.databases.isEmpty {
                restoredPending = false
                restoredWaiting = expanded.filter { $0.first.map { !names.contains($0) } ?? false }
            }
        } else {
            rememberExpanded()
        }
        let arrived = restoredWaiting.filter { $0.first.map(names.contains) ?? true }
        expanded.formUnion(arrived)
        restoredWaiting.subtract(arrived)
        let selected = selectedPath ?? restoredSelection, origin = scrollView.contentView.bounds.origin
        let moved = newCurrent != current
        snapshot = new
        current = newCurrent
        comments = [:]
        columnCounts = [:]
        for database in new.databases {
            for schema in database.schemas {
                for table in schema.tables {
                    let path = [database.name, schema.name, table.name]
                    columnCounts[path] = table.columns.count
                    if let comment = table.comment, !comment.isEmpty { comments[path] = comment }
                    for column in table.columns { if let comment = column.comment, !comment.isEmpty { comments[path + [column.name]] = comment } }
                }
            }
        }
        // Whatever else is open or closed, the database in use and its schema are open after a change.
        if moved, let newCurrent {
            expanded.insert([newCurrent.database])
            expanded.insert([newCurrent.database, newCurrent.schema])
        }
        expanded.formUnion(opening)
        rebuild()
        restore(selection: selected, scroll: moved ? nil : origin)
        if !moved, selected == nil, let first = opening.first, let node = CatalogTree.nodes(at: [first], in: roots).first {
            let row = outline.row(forItem: node)
            if row >= 0, !outline.rect(ofRow: row).intersects(outline.visibleRect) {
                outline.scrollRowToVisible(min(outline.numberOfRows - 1, row + min(CatalogTree.schemaRows(of: node).reduce(0) { $0 + $1.children.count }, 8)))
                outline.scrollRowToVisible(row)
            }
        }
        if moved, let newCurrent, let schema = CatalogTree.nodes(at: [[newCurrent.database], [newCurrent.database, newCurrent.schema]], in: roots).last {
            let row = outline.row(forItem: schema)
            if row >= 0 {
                outline.scrollRowToVisible(min(outline.numberOfRows - 1, row + min(schema.children.count, 8)))
                outline.scrollRowToVisible(max(0, row - 1))
            }
        }
    }

    /// What is being brought back from the last session: a quiet line while attachments are
    /// made again, and one notice with its two ways out for each that could not be.
    func showRestore(_ phase: SessionRestorePhase, notices: [AttachmentNotice], remote: [String] = []) {
        _ = view
        restoreNotices = notices
        restoreStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let isEmpty = phase == .idle && notices.isEmpty && remote.isEmpty
        restoreStack.edgeInsets = isEmpty ? NSEdgeInsets() : NSEdgeInsets(top: 8, left: 12, bottom: 10, right: 12)
        if phase == .restoring {
            let spinner = WorkbenchTheme.progress("Restoring the session")
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.startAnimation(nil)
            let row = NSStackView(views: [spinner, WorkbenchTheme.label("Restoring attached databases…", size: 11, color: .secondaryLabelColor)])
            row.spacing = 6
            restoreStack.addArrangedSubview(row)
        }
        if !remote.isEmpty, phase == .idle {
            // Remote databases of the last session are attached only when the person says so: it uses the network.
            let names = remote.count <= 2 ? remote.joined(separator: " and ") : "\(remote.count) remote databases"
            let text = WorkbenchTheme.label("\(names) \(remote.count == 1 ? "was" : "were") attached from a server last time. Attach again?", size: 11, color: .secondaryLabelColor)
            text.lineBreakMode = .byWordWrapping
            text.maximumNumberOfLines = 3
            text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let allow = NSButton(title: "Allow", target: self, action: #selector(allowRemote(_:)))
            let later = NSButton(title: "Not Now", target: self, action: #selector(declineRemote(_:)))
            for button in [allow, later] { button.controlSize = .small; button.bezelStyle = .rounded }
            let buttons = NSStackView(views: [allow, later])
            buttons.spacing = 6
            let item = NSStackView(views: [text, buttons])
            item.orientation = .vertical
            item.alignment = .leading
            item.spacing = 4
            restoreStack.addArrangedSubview(item)
            text.widthAnchor.constraint(lessThanOrEqualTo: restoreStack.widthAnchor, constant: -24).isActive = true
        }
        for (index, notice) in notices.enumerated() {
            let text = WorkbenchTheme.label(notice.text, size: 11, color: .secondaryLabelColor)
            text.lineBreakMode = .byWordWrapping
            text.maximumNumberOfLines = 3
            text.toolTip = notice.attachment.path
            text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            func button(_ title: String, _ action: Selector) -> NSButton {
                let button = NSButton(title: title, target: self, action: action)
                button.controlSize = .small
                button.bezelStyle = .rounded
                button.tag = index
                return button
            }
            let buttons = NSStackView(views: [button("Locate…", #selector(locateNotice(_:))), button("Remove", #selector(removeNotice(_:)))])
            buttons.spacing = 6
            let item = NSStackView(views: [text, buttons])
            item.orientation = .vertical
            item.alignment = .leading
            item.spacing = 4
            restoreStack.addArrangedSubview(item)
            text.widthAnchor.constraint(lessThanOrEqualTo: restoreStack.widthAnchor, constant: -24).isActive = true
        }
    }

    @objc private func allowRemote(_ sender: Any?) { delegate?.sidebar(self, allowRemoteRestore: true) }
    @objc private func declineRemote(_ sender: Any?) { delegate?.sidebar(self, allowRemoteRestore: false) }

    @objc private func locateNotice(_ sender: NSButton) {
        guard restoreNotices.indices.contains(sender.tag) else { return }
        delegate?.sidebar(self, locate: restoreNotices[sender.tag])
    }

    @objc private func removeNotice(_ sender: NSButton) {
        guard restoreNotices.indices.contains(sender.tag) else { return }
        delegate?.sidebar(self, remove: restoreNotices[sender.tag])
    }

    /// While the terminal has the database the catalog cannot be read: the list is dimmed.
    func setEnabled(_ enabled: Bool, reason: String = "") {
        _ = view
        isEnabled = enabled
        outline.isEnabled = enabled
        scrollView.alphaValue = enabled ? 1 : 0.4
        filterField.isEnabled = enabled
        notice.stringValue = enabled ? "" : reason
        notice.isHidden = enabled
    }

    private var restoredPending = false
    private var restoredSelection: [String]?

    /// The rows that were open and the one that was selected in the last session: put back
    /// when the catalog arrives (before that there is nothing to open).
    func restoreState(expanded open: [[String]], selection: [String]?) {
        expanded = Set(open)
        restoredSelection = selection
        restoredPending = true
        hasShownCatalog = true
    }

    /// Rows the last session had open whose database has not been in a catalog since: they are opened when it is,
    /// and kept as open until then.
    private var restoredWaiting: Set<[String]> = []

    /// The rows that are open and the one that is selected, to be kept with the window.
    var stateToKeep: (expanded: [[String]], selection: [String]?)? {
        guard isViewLoaded, hasShownCatalog, !restoredPending, outline.numberOfRows > 0 else { return nil }
        rememberExpanded()
        return (expanded.union(restoredWaiting).sorted { $0.joined(separator: "\u{1}") < $1.joined(separator: "\u{1}") }, selectedPath)
    }

    /// The rows on screen are those of a filter: all of them open, whatever the person had open before it was typed.
    private var showsFiltered = false

    /// (Not from the rows of a filter, which are open because they match: when the filter is cleared, the field is
    /// empty and the rows are still the filter's. What was open before the filter was typed is what is kept.)
    private func rememberExpanded() {
        guard !showsFiltered, hasShownCatalog else { return }
        var open: Set<[String]> = []
        for row in 0..<outline.numberOfRows {
            if let node = outline.item(atRow: row) as? CatalogNode, outline.isItemExpanded(node) { open.formUnion(node.expansionPaths) }
        }
        expanded = open
    }

    private var selectedPath: [String]? {
        outline.selectedRow >= 0 ? (outline.item(atRow: outline.selectedRow) as? CatalogNode)?.path : nil
    }

    /// After the rows were made again: the row that was selected is selected (if it is still
    /// there and visible) and the list stands where it stood.
    private func restore(selection path: [String]?, scroll origin: NSPoint?) {
        if let path {
            isRestoringSelection = true
            for row in 0..<outline.numberOfRows where (outline.item(atRow: row) as? CatalogNode)?.path == path {
                outline.selectRowIndexes([row], byExtendingSelection: false)
                break
            }
            isRestoringSelection = false
        }
        if let origin {
            outline.layoutSubtreeIfNeeded()
            let limit = max(0, outline.frame.height - scrollView.contentView.bounds.height)
            scrollView.contentView.scroll(to: NSPoint(x: origin.x, y: min(origin.y, limit)))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    private func rebuild() {
        let filter = filterField.stringValue
        roots = CatalogTree.roots(of: snapshot, filter: filter, current: current)
        outline.reloadData()
        showsFiltered = !filter.trimmingCharacters(in: .whitespaces).isEmpty
        if showsFiltered {
            // Everything that matched is shown, down to the tables (columns when few).
            for root in roots {
                outline.expandItem(root)
                for schema in CatalogTree.schemaRows(of: root) {
                    outline.expandItem(schema)
                    // A table that was cut down to the columns that match is opened to show them.
                    guard schema.children.count <= 200 else { continue }
                    for table in schema.children where table.children.count < snapshotColumnCount(table) && table.children.count <= 12 { outline.expandItem(table) }
                }
            }
        } else if !hasShownCatalog, !roots.isEmpty {
            // The first look: every database and the schemas that have tables are open.
            hasShownCatalog = true
            for root in roots {
                outline.expandItem(root)
                for schema in CatalogTree.schemaRows(of: root) where !schema.children.isEmpty && schema.children.count <= 200 { outline.expandItem(schema) }
            }
        } else {
            for node in CatalogTree.nodes(at: expanded, in: roots) { outline.expandItem(node) }
            // The window's own database is never shut: its tables are there without a click.
            for root in roots where root.isMainDatabase && roots.count == 1 { outline.expandItem(root) }
        }
        if isEnabled {
            notice.stringValue = roots.isEmpty && !filter.isEmpty ? "No table or column matches “\(filter)”." : ""
            notice.isHidden = notice.stringValue.isEmpty
        }
    }

    /// How many columns the table has in the unfiltered snapshot: a table that was cut down to
    /// the columns that match is opened to show them.
    private func snapshotColumnCount(_ node: CatalogNode) -> Int {
        node.path.count == 3 ? columnCounts[node.path] ?? 0 : 0
    }

    @objc private func filterChanged(_ sender: Any?) {
        rememberExpanded()
        let selected = selectedPath
        rebuild()
        restore(selection: selected, scroll: nil)
    }

    @objc private func refreshPressed(_ sender: Any?) {
        delegate?.sidebarRefresh(self)
    }

    func focusFilter() {
        view.window?.makeFirstResponder(filterField)
    }

    /// For screenshots and checks: selects the row at this path, as the app does (no summary follows).
    func select(path: [String]) { restore(selection: path, scroll: nil) }

    /// For pictures and their checks: the rows on screen, each as its depth and name ("0 files", "1 ducks"), and
    /// whether the row at a path is open.
    var rowsForShots: [String] {
        (0..<outline.numberOfRows).compactMap { row in (outline.item(atRow: row) as? CatalogNode).map { "\(outline.level(forRow: row)) \($0.name)" } }
    }
    func isOpenForShots(path: [String]) -> Bool {
        CatalogTree.nodes(at: [path], in: roots).first.map { outline.isItemExpanded($0) } ?? false
    }
    /// For checks: the row at this path is folded shut, as a click on its triangle does.
    func collapseForShots(path: [String]) {
        if let node = CatalogTree.nodes(at: [path], in: roots).first { outline.collapseItem(node) }
    }
    var hasSelectionForShots: Bool { outline.selectedRow >= 0 }
    /// For checks: the filter gets this text as typing gives it, the list is scrolled to a share of its height, and how many rows it has.
    func filterForChecks(_ text: String) {
        filterField.stringValue = text
        filterChanged(nil)
    }
    func scrollForChecks(toShare share: CGFloat) {
        let limit = max(0, outline.frame.height - scrollView.contentView.bounds.height)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: limit * share))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }
    var rowCountForChecks: Int { outline.numberOfRows }
    /// For checks: the path of the selected row, and whether that row is in sight.
    var selectedPathForChecks: [String]? { selectedPath }
    var selectionIsInSightForChecks: Bool { outline.selectedRow >= 0 && scrollView.contentView.bounds.contains(outline.rect(ofRow: outline.selectedRow)) }

    /// Shows the table at this path, as asked for from the editor: what it stands in is opened, its row is selected
    /// and brought into sight. A filter that hides it is cleared (the person asked for this table, not for the filter).
    func reveal(path: [String]) {
        _ = view
        if showsFiltered, CatalogTree.nodes(at: [path], in: roots).isEmpty {
            filterField.stringValue = ""
            filterChanged(nil)
        }
        expand(path: Array(path.dropLast()))
        select(path: path)
        guard outline.selectedRow >= 0, selectedPath == path else { return }
        view.layoutSubtreeIfNeeded()
        outline.scrollRowToVisible(outline.selectedRow)
    }

    /// For screenshots: opens the table at this path.
    func expand(path: [String]) {
        for node in CatalogTree.nodes(at: Set((1...path.count).map { Array(path.prefix($0)) }), in: roots) { outline.expandItem(node) }
    }

    // MARK: NSOutlineView

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? CatalogNode)?.children.count ?? roots.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? CatalogNode)?.children[index] ?? roots[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? CatalogNode)?.isExpandable ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? CatalogNode else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("catalog")
        let cell = (outlineView.makeView(withIdentifier: identifier, owner: nil) as? CatalogCellView) ?? {
            let cell = CatalogCellView()
            cell.identifier = identifier
            return cell
        }()
        cell.show(node, comment: comments[node.path])
        return cell
    }

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let node = item as? CatalogNode else { return nil }
        if case .schema = node.kind { return SQLText.quoted(node.name, syntax: syntax) as NSString }
        return node.sqlName(syntax: syntax, current: current) as NSString
    }

    private var clickedNode: CatalogNode? {
        let row = outline.clickedRow >= 0 ? outline.clickedRow : outline.selectedRow
        return row >= 0 ? outline.item(atRow: row) as? CatalogNode : nil
    }

    /// One click on a table or view: its summary, at once.
    @objc private func clicked(_ sender: Any?) {
        guard outline.clickedRow >= 0, let node = outline.item(atRow: outline.clickedRow) as? CatalogNode, node.isTableOrView else { return }
        delegate?.sidebar(self, summarize: node.path, section: nil, debounced: false)
    }

    /// The arrow keys move the selection: the summary follows when they rest.
    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isRestoringSelection, NSApp.currentEvent?.type == .keyDown, outline.selectedRow >= 0,
              let node = outline.item(atRow: outline.selectedRow) as? CatalogNode, node.isTableOrView else { return }
        delegate?.sidebar(self, summarize: node.path, section: nil, debounced: true)
    }

    /// Return on a table or view: a query tab on it.
    private func returnPressed() -> Bool {
        guard outline.selectedRow >= 0, let node = outline.item(atRow: outline.selectedRow) as? CatalogNode, node.isTableOrView else { return false }
        delegate?.sidebar(self, query: node.path)
        return true
    }

    @objc private func doubleClicked(_ sender: Any?) {
        guard let node = clickedNode else { return }
        if node.isTableOrView {
            delegate?.sidebar(self, query: node.path)
        } else if case .column = node.kind {
            insertName(nil)
        } else if node.isExpandable {
            if outline.isItemExpanded(node) { outline.collapseItem(node) } else { outline.expandItem(node) }
        }
    }

    // MARK: the context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
        }
        if let node = clickedNode, outline.clickedRow >= 0 {
            if node.isTableOrView {
                add("Query in New Tab", #selector(queryInNewTab(_:)))
                add("Preview Data", #selector(previewData(_:)))
                add("Summarize", #selector(summarize(_:)))
                menu.addItem(.separator())
                add("Insert Name into Editor", #selector(insertName(_:)))
                add("Copy Name", #selector(copyName(_:)))
                add("Copy SELECT Statement", #selector(copySelect(_:)))
                add("Show Definition", #selector(showDefinition(_:)))
                menu.addItem(.separator())
            } else {
                add("Insert Name into Editor", #selector(insertName(_:)))
                add("Copy Name", #selector(copyName(_:)))
                menu.addItem(.separator())
            }
            if case .database(let isMain, _, _) = node.kind, !isMain {
                add("Detach “\(node.name)”", #selector(detach(_:)))
            }
        }
        // (No Refresh: the tree keeps itself current, by the catalog's fingerprint.)
        add("Attach Database…", #selector(attach(_:)))
    }

    @objc private func queryInNewTab(_ sender: Any?) {
        guard let node = clickedNode, node.isTableOrView else { return }
        delegate?.sidebar(self, query: node.path)
    }

    /// "Preview Data": the summary, with its first rows in view.
    @objc private func previewData(_ sender: Any?) {
        guard let node = clickedNode, node.isTableOrView else { return }
        delegate?.sidebar(self, summarize: node.path, section: .rows, debounced: false)
    }

    @objc private func summarize(_ sender: Any?) {
        guard let node = clickedNode, node.isTableOrView else { return }
        // Run at once: the summary is of the whole table, which a preview's time budget cuts short.
        delegate?.sidebar(self, openQuery: "SUMMARIZE \(node.sqlName(syntax: syntax, current: current));", title: "Summary of \(node.name)", showing: .run)
    }

    /// The name as a statement would write it, into the editor at the cursor: a column by its
    /// own name, a table relative to what the tab's session uses.
    @objc private func insertName(_ sender: Any?) {
        guard let node = clickedNode else { return }
        var text = node.sqlName(syntax: syntax, current: current)
        switch node.kind {
        case .column, .schema: text = SQLText.quoted(node.name, syntax: syntax)
        default: break
        }
        delegate?.sidebar(self, insert: text)
    }

    @objc private func copyName(_ sender: Any?) {
        guard let node = clickedNode else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(node.sqlName(syntax: syntax, current: current), forType: .string)
    }

    @objc private func copySelect(_ sender: Any?) {
        guard let node = clickedNode, node.isTableOrView else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(SQLText.select(columns: node.table?.columns.map(\.name) ?? [], from: node.sqlName(syntax: syntax, current: current), syntax: syntax), forType: .string)
    }

    @objc private func attach(_ sender: Any?) {
        delegate?.sidebarAttachDatabase(self)
    }

    @objc private func detach(_ sender: Any?) {
        guard let node = clickedNode, case .database(false, _, _) = node.kind else { return }
        delegate?.sidebar(self, detach: node.name)
    }

    /// "Show Definition": the summary, with its definition open and in view.
    @objc private func showDefinition(_ sender: Any?) {
        guard let node = clickedNode, node.isTableOrView else { return }
        delegate?.sidebar(self, summarize: node.path, section: .definition, debounced: false)
    }
}

/// A row of the sidebar: symbol, name, and at the right the detail (a column's type as a
/// badge, a table's row count).
/// The sidebar's list: Return on a row is the row's own action (a query tab on a table).
private final class SidebarOutlineView: NSOutlineView {
    var onReturn: (() -> Bool)?
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76, event.modifierFlags.intersection([.command, .option, .control]).isEmpty, onReturn?() == true { return }
        super.keyDown(with: event)
    }
}

private final class CatalogCellView: NSTableCellView {
    private let icon = NSImageView()
    private let name = WorkbenchTheme.label("", size: 13)
    private let detail = WorkbenchTheme.label("", size: 10, color: .tertiaryLabelColor)

    init() {
        super.init(frame: .zero)
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.imageScaling = .scaleProportionallyDown
        detail.alignment = .right
        detail.setContentHuggingPriority(.required, for: .horizontal)
        // The name counts: a long type gives way to it.
        detail.setContentCompressionResistancePriority(.init(200), for: .horizontal)
        name.setContentCompressionResistancePriority(.init(400), for: .horizontal)
        for sub in [icon, name, detail] { addSubview(sub) }
        imageView = icon
        textField = name
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5),
            name.centerYAnchor.constraint(equalTo: centerYAnchor),
            detail.leadingAnchor.constraint(greaterThanOrEqualTo: name.trailingAnchor, constant: 6),
            detail.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            detail.firstBaselineAnchor.constraint(equalTo: name.firstBaselineAnchor),
            detail.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.5),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ node: CatalogNode, comment: String? = nil) {
        name.stringValue = node.name
        name.lineBreakMode = .byTruncatingTail
        name.maximumNumberOfLines = 1
        name.usesSingleLineMode = true
        detail.stringValue = node.detail ?? ""
        var description = ""
        switch node.kind {
        case .database:
            description = node.isCurrent ? "Current database" : "Database"
            name.font = .systemFont(ofSize: 13, weight: .semibold)
            if let schema = node.foldedSchema {
                // "database › schema" in one row: the schema quieter, and the first to go when the sidebar is narrow.
                let style = NSMutableParagraphStyle()
                style.lineBreakMode = .byTruncatingTail
                let text = NSMutableAttributedString(string: node.name, attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.labelColor, .paragraphStyle: style])
                text.append(NSAttributedString(string: " › " + schema, attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style]))
                name.attributedStringValue = text
                description = (node.isCurrent ? "Current database" : "Database") + ", schema \(schema),"
            }
            detail.font = .systemFont(ofSize: 10)
            if node.isCurrent { detail.stringValue = node.detail.map { "in use · \($0)" } ?? "in use" }
        case .schema:
            description = node.isCurrent ? "Current schema" : "Schema"
            name.font = .systemFont(ofSize: 13, weight: node.isCurrent ? .semibold : .regular)
            detail.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        case .table, .view:
            description = node.kind == .view ? "View" : "Table"
            name.font = .systemFont(ofSize: 13)
            detail.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        case .column:
            description = "Column"
            name.font = .systemFont(ofSize: 12)
            detail.font = .monospacedSystemFont(ofSize: 9.5, weight: .regular)
        }
        // A long type gives way to a column's name; "in use" and "read-only" are short and stay whole
        // (the schema folded into a database's row is what is cut then).
        var yields = false
        if case .column = node.kind { yields = true }
        detail.setContentCompressionResistancePriority(.init(yields ? 200 : 600), for: .horizontal)
        icon.image = WorkbenchTheme.symbol(node.symbolName, description, size: node.isExpandable ? 13 : 11)
        if case .column = node.kind { icon.contentTintColor = .secondaryLabelColor } else { icon.contentTintColor = nil }
        detail.textColor = node.isCurrent && !node.isTableOrView ? .controlAccentColor : .tertiaryLabelColor
        // The comment, when there is one, under the name in full.
        let full = node.kind == .view || node.kind == .table ? node.path.joined(separator: ".") : (node.table == nil ? nil : node.name)
        if case .column = node.kind { toolTip = comment } else { toolTip = comment.map { (full.map { $0 + "\n" } ?? "") + $0 } ?? full }
        setAccessibilityLabel("\(description) \(node.name)" + (node.detail.map { ", \($0)" } ?? ""))
    }
}
