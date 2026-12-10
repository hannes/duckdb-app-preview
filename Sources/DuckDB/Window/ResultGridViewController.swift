// The result grid: a view-based NSTableView with a fixed row height over a `ResultPageCache`.
// Cells draw their text themselves (no text fields), rows that are not loaded yet show a
// placeholder, and the selection is a rectangle of cells as in a spreadsheet, kept by the
// grid, not by the table (whose own row selection is off).
import AppKit
import DuckDBEngine
import Workbench

@MainActor
protocol ResultGridDelegate: AnyObject {
    /// A click on a column header: sort.
    func resultGrid(_ grid: ResultGridViewController, didClickHeaderOf column: Int)
    func resultGridSelectionDidChange(_ grid: ResultGridViewController)
    /// A page could not be read.
    func resultGrid(_ grid: ResultGridViewController, failedWith error: Error)
}

final class ResultGridViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuItemValidation {
    static let rowHeight: CGFloat = 22
    static let headerHeight: CGFloat = 36
    static let cellFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    private static let gutterIdentifier = NSUserInterfaceItemIdentifier("gutter")
    private static let cellIdentifier = NSUserInterfaceItemIdentifier("cell")

    weak var delegate: ResultGridDelegate?
    private let scrollView = NSScrollView()
    private let tableView = GridTableView()
    /// For checks: how many cells have views, and whether the cell of a row and a column of the result has one.
    var cellViewCountForChecks: Int {
        var count = 0
        tableView.enumerateAvailableRowViews { rowView, _ in
            for index in 0..<rowView.numberOfColumns where rowView.view(atColumn: index) != nil { count += 1 }
        }
        return count
    }
    func hasCellViewForChecks(row: Int, column: Int) -> Bool {
        tableView.view(atColumn: column + 1, row: row, makeIfNecessary: false) is GridCellView
    }
    /// For checks: how wide the columns are (the row numbers' column first).
    var columnWidths: [CGFloat] { tableView.tableColumns.map(\.width) }
    private var slot: ResultSlot?
    private var handle: ResultHandle?
    private(set) var cache: ResultPageCache?
    private var columns: [ResultColumn] = []
    private var widthsFitted = false
    /// Columns whose width the user set by hand: those are never fitted again.
    private var userSized: Set<NSUserInterfaceItemIdentifier> = []
    private var isFitting = false
    /// The table columns whose cells have views: those in sight and some way to both sides, besides the row
    /// numbers. A table view makes a view for every cell of a row it shows, in sight or not: with two thousand
    /// columns that was eighty thousand views in the window, a minute to show them and most of a gigabyte.
    private var viewedColumns: Range<Int> = 0..<0
    /// How far to both sides of what is in sight the cells have views.
    private static let columnReach: CGFloat = 1_200
    /// The table says it has no rows while many of its columns change: every change of a column goes through the rows that have views.
    private var holdsRowsBack = false
    /// Counts the changes of what the cells show (a new result, the rows that replace the
    /// ones shown meanwhile): a nested cell is the same as before when its place and this
    /// number are, without comparing the values.
    private var contentToken = 0
    /// The rows of the result before this one, shown until this one's first page has arrived.
    private var fallback: ResultPageCache?
    private var boundsObserver: NSObjectProtocol?
    private var popover: NSPopover?
    private let copying = SelectionCopy()
    private let copyProgress = CopyProgressView()
    private var copyProgressDelay: DispatchWorkItem?
    private(set) var selection: GridSelection? {
        didSet {
            guard selection != oldValue else { return }
            refreshSelection()
            delegate?.resultGridSelectionDidChange(self)
        }
    }

    deinit {
        if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
    }

    override func loadView() {
        tableView.grid = self
        tableView.dataSource = self
        tableView.delegate = self
        tableView.rowHeight = Self.rowHeight
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.gridStyleMask = []       // the cells draw their own hairline (see GridCellView)
        tableView.allowsColumnReordering = false
        tableView.allowsColumnResizing = true
        tableView.allowsColumnSelection = false
        tableView.allowsMultipleSelection = false
        tableView.selectionHighlightStyle = .none
        tableView.style = .plain
        tableView.usesAutomaticRowHeights = false
        tableView.headerView = NSTableHeaderView(frame: NSRect(x: 0, y: 0, width: 0, height: Self.headerHeight))
        tableView.setAccessibilityLabel("Result rows")
        tableView.menu = makeMenu()
        tableView.target = self
        tableView.doubleAction = #selector(inspectValue(_:))

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.contentView.postsBoundsChangedNotifications = true
        boundsObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scrollView.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.wantVisibleRows() }
        }
        // The scroll view under a strip that is only there while a long copy runs.
        let root = NSView()
        root.addSubview(scrollView)
        scrollView.pin(to: root)
        copyProgress.isHidden = true
        copyProgress.onCancel = { [weak self] in self?.copying.cancel() }
        root.addSubview(copyProgress)
        NSLayoutConstraint.activate([
            copyProgress.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            copyProgress.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -26),
            copyProgress.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -24),
        ])
        copying.onChange = { [weak self] in self?.copyStateChanged() }
        view = root
    }

    // MARK: the result

    /// Shows a result (or none). The same slot again only looks whether its order changed.
    func show(_ new: ResultSlot?) {
        _ = view
        let newHandle = new?.current
        if new === slot, newHandle === handle {
            refreshHeaders()
            return
        }
        // The same result in another order, or another result with the same columns (the next
        // preview of a query that is being typed): widths, the scroll position across and the
        // selection stay, and the old rows stay on screen until the new ones are there.
        let sameColumns = new === slot || (!columns.isEmpty && newHandle.map { $0.columns == columns } == true)
        fallback = sameColumns && new !== slot ? cache : nil
        popover?.close()
        cache?.cancel()
        contentToken += 1
        slot = new
        handle = newHandle
        if let newHandle {
            let cache = ResultPageCache(handle: newHandle)
            cache.onLoad = { [weak self, weak cache] rows in
                guard let self, cache === self.cache else { return }
                self.loaded(rows)
            }
            cache.onFailure = { [weak self] error in
                guard let self else { return }
                self.delegate?.resultGrid(self, failedWith: error)
            }
            self.cache = cache
        } else {
            cache = nil
        }
        if sameColumns {
            // (The same columns with another number of rows: the row numbers may need more room, or less.)
            if let gutter = tableView.tableColumns.first(where: { $0.identifier == Self.gutterIdentifier }) {
                let width = GridGutter.width(rowCount: cache?.rowCount ?? 0)
                if gutter.width != width {
                    gutter.minWidth = min(gutter.minWidth, width)
                    gutter.maxWidth = max(gutter.maxWidth, width)
                    gutter.width = width
                    gutter.minWidth = width
                    gutter.maxWidth = width
                }
            }
            let wasSorted = fallback == nil
            tableView.reloadData()
            if wasSorted { tableView.scrollRowToVisible(0) }
            selection = selection?.clamped(rowCount: rowCount, columnCount: columnCount)
            refreshHeaders()
        } else {
            columns = newHandle?.columns ?? []
            selection = nil
            widthsFitted = false
            userSized = []
            withoutRows(when: max(columns.count, tableView.numberOfColumns) > Self.manyColumns) {
                if columns.count > Self.manyColumns, (cache?.rowCount ?? 0) > 0 {
                    // (Very many columns are made once, with their widths, when the first rows are there: a table
                    // view goes through all its columns for each one it is given.)
                    removeColumns()
                } else {
                    rebuildColumns()
                    // (A result without rows has its widths at once: those its column names need.)
                    if cache?.rowCount == 0 { fitWidthsToFirstRows() }
                }
            }
            viewedColumns = columnsInReach()
            tableView.reloadData()
            if tableView.numberOfRows > 0 { tableView.scrollRowToVisible(0) }
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: scrollView.contentView.bounds.origin.y))
        }
        wantVisibleRows()
    }

    /// Where each table column is among them, by its name (asked for every cell).
    private var columnIndexes: [NSUserInterfaceItemIdentifier: Int] = [:]

    /// A nested column says its shape in short (STRUCT(a, b)[]); the tool tip has all of it.
    private func headerCell(for column: ResultColumn) -> GridHeaderCell {
        GridHeaderCell(name: column.name, type: column.nestedKind != nil ? column.shortTypeName : CatalogTree.shortType(column.typeName), alignment: column.alignment == .trailing ? .right : .left)
    }

    private func removeColumns() {
        for column in tableView.tableColumns.reversed() { tableView.removeTableColumn(column) }
        columnIndexes = [:]
    }

    /// - Parameter widths: how wide the columns of the result are to be, when that is known (else as wide as their names need).
    private func rebuildColumns(widths: [CGFloat]? = nil) {
        removeColumns()
        defer { for (index, column) in tableView.tableColumns.enumerated() { columnIndexes[column.identifier] = index } }
        guard handle != nil else { return }
        let gutter = NSTableColumn(identifier: Self.gutterIdentifier)
        gutter.width = GridGutter.width(rowCount: cache?.rowCount ?? 0)
        gutter.minWidth = gutter.width
        gutter.maxWidth = gutter.width
        gutter.resizingMask = []
        gutter.headerCell = GridHeaderCell(name: "", type: "", alignment: .right)
        tableView.addTableColumn(gutter)
        for (index, column) in columns.enumerated() {
            let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c\(index)"))
            let header = headerCell(for: column)
            tableColumn.headerCell = header
            tableColumn.headerToolTip = "\(column.name)\n\(column.typeName)"
            tableColumn.width = widths.flatMap { $0.indices.contains(index) ? $0[index] : nil } ?? min(max(header.preferredWidth, 70), 260)
            tableColumn.minWidth = 36
            tableColumn.maxWidth = 4000
            tableColumn.resizingMask = .userResizingMask
            header.isPreview = isPreview
            tableView.addTableColumn(tableColumn)
        }
        // An empty last column takes the room that is left: without it the header view draws
        // the last column's title once more over the empty part.
        let filler = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("filler"))
        filler.headerCell = GridHeaderCell(name: "", type: "", alignment: .left)
        (filler.headerCell as? GridHeaderCell)?.isFiller = true
        filler.minWidth = 0
        filler.width = 10
        filler.maxWidth = 10_000
        filler.resizingMask = .autoresizingMask
        tableView.addTableColumn(filler)
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.sizeLastColumnToFit()
        refreshHeaders()
    }

    /// From this many columns on the rows are taken away while the columns change.
    private static let manyColumns = 60

    /// Changes the columns with no row in the table, when `many`; the caller reloads the rows afterwards.
    private func withoutRows(when many: Bool, _ change: () -> Void) {
        guard many, !holdsRowsBack else { return change() }
        holdsRowsBack = true
        tableView.reloadData()
        change()
        holdsRowsBack = false
    }

    /// The table columns in sight and `columnReach` to both sides of it.
    private func columnsInReach(_ reach: CGFloat = ResultGridViewController.columnReach) -> Range<Int> {
        var sight = tableView.visibleRect
        // (Before the table is in a window it has nothing in sight: what a window of the usual size would show.)
        if sight.width < 1 { sight = NSRect(x: 0, y: 0, width: 1_600, height: 1) }
        let indexes = tableView.columnIndexes(in: sight.insetBy(dx: -reach, dy: 0))
        guard let first = indexes.first, let last = indexes.last else { return 0..<0 }
        return first..<(last + 1)
    }

    /// After scrolling sideways, a change of widths or of the window's size: the cells that came into reach get
    /// their views and those that left it lose them. (Not at every step: when what is in sight comes near the edge.)
    private func updateViewedColumns() {
        guard !holdsRowsBack, tableView.numberOfColumns > 0 else { return }
        let needed = columnsInReach(Self.columnReach / 3)
        guard needed.lowerBound < viewedColumns.lowerBound || needed.upperBound > viewedColumns.upperBound else { return }
        let old = viewedColumns, new = columnsInReach()
        viewedColumns = new
        var changed = IndexSet(integersIn: old).symmetricDifference(IndexSet(integersIn: new))
        changed.remove(0)
        var rows = IndexSet()
        tableView.enumerateAvailableRowViews { _, row in rows.insert(row) }
        guard !changed.isEmpty, !rows.isEmpty else { return }
        tableView.reloadData(forRowIndexes: rows, columnIndexes: changed)
    }

    private func refreshHeaders() {
        let sort = slot?.sort ?? SortState()
        for (index, column) in tableView.tableColumns.enumerated() where index > 0 {
            (column.headerCell as? GridHeaderCell)?.indicator = sort.indicator(for: index - 1)
        }
        tableView.headerView?.needsDisplay = true
    }

    private var visibleRows: Range<Int> {
        let rows = tableView.rows(in: tableView.visibleRect)
        return rows.location..<(rows.location + rows.length)
    }

    private func wantVisibleRows() {
        guard let cache else { return }
        // Half a page above and below, so that slow scrolling never shows a placeholder. (RowRanges.wanted: the rows
        // on screen may still be those of the result that was shown before.)
        guard let rows = RowRanges.wanted(visible: visibleRows, rowCount: cache.rowCount, margin: cache.pageSize / 2) else { return }
        cache.want(rows: rows)
        if widthsFitted { growWidthsToVisibleRows() }
        updateViewedColumns()
    }

    private func loaded(_ rows: Range<Int>) {
        if fallback != nil {
            fallback = nil
            contentToken += 1
            for row in visibleRows { configureRow(row) }
        }
        if !widthsFitted, rows.lowerBound == 0 {
            if columns.count > Self.manyColumns {
                withoutRows(when: true) { fitWidthsToFirstRows() }
                viewedColumns = columnsInReach()
                tableView.reloadData()
            } else {
                fitWidthsToFirstRows()
                updateViewedColumns()
            }
            applyKeptOrigin()
        }
        // Every row that has a view, in sight or not: a grid inside something that scrolls (an answer with several
        // tables) has rows that were made while they were out of sight, and they are not made again when the outer
        // view brings them in. Left to the rows in sight, those stayed placeholders for good.
        var shown: [Int] = []
        tableView.enumerateAvailableRowViews { _, row in if rows.contains(row) { shown.append(row) } }
        guard !shown.isEmpty else { return }
        for row in shown { configureRow(row) }
        if widthsFitted { growWidthsToVisibleRows() }
    }

    /// The width a column needs for a cell, from its characters: close enough, and it takes
    /// microseconds for hundreds of columns.
    private func neededWidth(row: Int, column: Int, in cache: ResultPageCache) -> CGFloat {
        var characters = 0
        if let nested = cache.nested(row: row, column: column) {
            characters = nested == .null ? 4 : NestedFormatter.standard.oneLine(nested, budget: 80).plainText.count
        } else if case .some(.some(let text)) = cache.text(row: row, column: column) {
            characters = CellText.length(text, upTo: 80)
        }
        return CGFloat(characters) * 7.2 + 18
    }

    /// The widths of the columns from the first rows that are loaded (up to 200 of them).
    private func fitWidthsToFirstRows() {
        guard let cache else { return }
        widthsFitted = true
        let sample = min(cache.rowCount, cache.pageSize, 200)
        isFitting = true
        defer { isFitting = false }
        var fitted: [CGFloat] = []
        fitted.reserveCapacity(columns.count)
        let tableColumns = tableView.tableColumns
        // (Without table columns yet, `show`: the widths their names need are asked of headers made for that.)
        let made = tableColumns.count == columns.count + 2
        for (index, column) in columns.enumerated() {
            let tableColumn = made ? tableColumns[index + 1] : nil
            if let tableColumn, userSized.contains(tableColumn.identifier) { fitted.append(tableColumn.width); continue }
            var widest: CGFloat = 0
            for row in 0..<sample { widest = max(widest, neededWidth(row: row, column: index, in: cache)) }
            let header = ((tableColumn?.headerCell as? GridHeaderCell) ?? headerCell(for: column)).preferredWidth
            fitted.append(ceil(min(max(header, widest, 56), Self.fittedWidthLimit)))
        }
        if columns.count > Self.manyColumns || !made {
            // (A table view goes through all its columns for every width that is set: with thousands of columns
            // they are made anew with their widths instead.)
            rebuildColumns(widths: fitted)
        } else {
            for (index, width) in fitted.enumerated() where tableColumns[index + 1].width != width { tableColumns[index + 1].width = width }
        }
        applyKeptWidths()
    }
    private static let fittedWidthLimit: CGFloat = 340

    /// Scrolling brought longer values on screen than the first rows had (V7): the columns
    /// that are visible grow to them, up to the limit. Never narrower than they are, and
    /// never a column the user sized by hand.
    private func growWidthsToVisibleRows() {
        guard let cache, !isFitting else { return }
        let rows = visibleRows
        guard !rows.isEmpty, cache.isLoaded(row: rows.lowerBound) else { return }
        isFitting = true
        defer { isFitting = false }
        for index in tableView.columnIndexes(in: tableView.visibleRect) where index > 0 && index <= columns.count {
            let tableColumn = tableView.tableColumns[index]
            guard tableColumn.width < Self.fittedWidthLimit, !userSized.contains(tableColumn.identifier) else { continue }
            var widest: CGFloat = 0
            for row in rows.prefix(120) { widest = max(widest, neededWidth(row: row, column: index - 1, in: cache)) }
            let wanted = ceil(min(widest, Self.fittedWidthLimit))
            if wanted > tableColumn.width + 1 { tableColumn.width = wanted }
        }
    }

    func tableViewColumnDidResize(_ notification: Notification) {
        guard !isFitting, let column = notification.userInfo?["NSTableColumn"] as? NSTableColumn, column.resizingMask.contains(.userResizingMask) else { return }
        // (The filler column follows the others; only a drag of a divider is the user's.)
        if NSApp.currentEvent?.type == .leftMouseDragged || NSApp.currentEvent?.type == .leftMouseUp { userSized.insert(column.identifier) }
    }

    // MARK: NSTableView

    func numberOfRows(in tableView: NSTableView) -> Int {
        holdsRowsBack ? 0 : cache?.rowCount ?? 0
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let index = columnIndexes[tableColumn.identifier] else { return nil }
        // (No view for a cell far out of sight to the side: `viewedColumns`.)
        guard index == 0 || viewedColumns.contains(index) else { return nil }
        let cell = (tableView.makeView(withIdentifier: Self.cellIdentifier, owner: nil) as? GridCellView) ?? {
            let cell = GridCellView()
            cell.identifier = Self.cellIdentifier
            return cell
        }()
        configure(cell, row: row, tableColumn: index)
        return cell
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
        guard let index = tableView.tableColumns.firstIndex(of: tableColumn), index > 0, index <= columns.count else { return }
        delegate?.resultGrid(self, didClickHeaderOf: index - 1)
    }

    /// A double click on a column's divider: the width of the widest loaded cell on screen.
    func tableView(_ tableView: NSTableView, sizeToFitWidthOfColumn column: Int) -> CGFloat {
        guard column > 0, column <= columns.count, let cache else { return tableView.tableColumns[column].width }
        var widest = (tableView.tableColumns[column].headerCell as? GridHeaderCell)?.preferredWidth ?? 60
        let attributes: [NSAttributedString.Key: Any] = [.font: Self.cellFont]
        for row in visibleRows {
            if let nested = cache.nested(row: row, column: column - 1), nested != .null {
                widest = max(widest, NestedPalette.attributed(NestedFormatter.standard.oneLine(nested, budget: 400), font: Self.cellFont).size().width + 18)
            } else if case .some(.some(let text)) = cache.text(row: row, column: column - 1) {
                widest = max(widest, (String(text.prefix(400)) as NSString).size(withAttributes: attributes).width + 18)
            }
        }
        return min(ceil(widest), 1200)
    }

    private func configure(_ cell: GridCellView, row: Int, tableColumn: Int) {
        if tableColumn == 0 {
            cell.content = .gutter(Words.count(row + 1))
            cell.alignment = .right
            // The gutter marks the rows of a selection, unless that is every row (a whole column).
            cell.isSelected = selection.map { $0.rows.contains(row) && $0.rows.count < rowCount } ?? false
            cell.isFocus = false
        } else if tableColumn > columns.count {
            cell.content = .filler
            cell.isSelected = false
            cell.isFocus = false
        } else {
            let column = tableColumn - 1
            // A nested value is drawn from its structure (the typed values), not from its text.
            if let nested = cache?.nested(row: row, column: column) ?? (cache?.isLoaded(row: row) == true ? nil : fallback?.nested(row: row, column: column)), nested != .null {
                cell.content = .nested(NestedCell(row: row, column: column, token: contentToken, value: nested))
            } else {
            let source = cache?.text(row: row, column: column) != nil ? cache : fallback
            switch source?.text(row: row, column: column) {
            case .none: cell.content = .loading
            case .some(.none): cell.content = .null
            // Cut here, once: the cell keeps, compares and draws only what it can show. Text
            // that the engine cut on its way into the page is marked the same way.
            case .some(.some(let text)): cell.content = .text(CellText.oneLine(text, truncated: source?.isCut(row: row, column: column) ?? false))
            }
            }
            cell.alignment = columns.indices.contains(column) && columns[column].alignment == .trailing ? .right : .left
            cell.isSelected = selection?.contains(row: row, column: column) ?? false
            cell.isFocus = selection?.focus == GridCell(row: row, column: column)
        }
    }

    private func configureRow(_ row: Int) {
        guard let rowView = tableView.rowView(atRow: row, makeIfNecessary: false) else { return }
        let count = rowView.numberOfColumns
        var indexes = IndexSet(integersIn: viewedColumns)
        indexes.insert(0)
        for index in indexes where index < count {
            if let cell = rowView.view(atColumn: index) as? GridCellView { configure(cell, row: row, tableColumn: index) }
        }
    }

    private func refreshSelection() {
        for row in visibleRows { configureRow(row) }
    }

    // MARK: selection, keyboard and mouse (called by the table)

    var rowCount: Int { cache?.rowCount ?? 0 }
    var columnCount: Int { columns.count }

    fileprivate func mouseDown(row: Int, tableColumn: Int, extending: Bool, clicks: Int) {
        guard row >= 0, tableColumn >= 0, tableColumn <= columns.count else { selection = nil; return }
        gutterRow = nil
        if tableColumn == 0 {
            let anchorRow = extending ? (selection?.anchor.row ?? row) : row
            selection = GridSelection.rows(min(anchorRow, row)...max(anchorRow, row), columnCount: columnCount)
            gutterRow = anchorRow
            return
        }
        let cell = GridCell(row: row, column: tableColumn - 1)
        if extending, let selection {
            self.selection = GridSelection(anchor: selection.anchor, focus: cell)
        } else {
            selection = GridSelection(anchor: cell)
        }
    }

    fileprivate func mouseDragged(row: Int, tableColumn: Int) {
        guard let selection, row >= 0 else { return }
        self.selection = selection.dragged(toRow: row, tableColumn: tableColumn, columnCount: columnCount, gutterRow: gutterRow)
    }
    /// The row on whose number the click was that began the selection (whole rows), for the drag that follows.
    private var gutterRow: Int?

    fileprivate func move(rows: Int, columns: Int, extending: Bool) {
        guard rowCount > 0, columnCount > 0 else { return }
        let current = selection ?? GridSelection(anchor: GridCell(row: max(0, visibleRows.lowerBound), column: 0))
        let next = selection == nil ? current : current.moved(rows: rows, columns: columns, extending: extending, rowCount: rowCount, columnCount: columnCount)
        selection = next
        tableView.scrollRowToVisible(next.focus.row)
        tableView.scrollColumnToVisible(next.focus.column + 1)
    }

    fileprivate var pageRows: Int { max(1, Int(tableView.visibleRect.height / Self.rowHeight) - 1) }

    func selectAllCells() {
        selection = GridSelection.all(rowCount: rowCount, columnCount: columnCount)
    }

    /// The Column Explorer asks for a column: it is scrolled to and selected.
    func reveal(column: Int) {
        guard columns.indices.contains(column) else { return }
        tableView.scrollColumnToVisible(column + 1)
        selection = GridSelection.column(column, rowCount: rowCount)
    }

    /// The text of the selected cells if every one of them is loaded and they are few enough to
    /// add up at once (the status line's aggregates); else `nil`.
    func selectedValues(limit: Int = 20_000) -> (values: [String?], numeric: Bool)? {
        guard let selection, let cache, selection.cellCount > 1, selection.cellCount <= limit else { return nil }
        var values: [String?] = []
        values.reserveCapacity(selection.cellCount)
        for row in selection.rows {
            for column in selection.columns {
                guard case .some(let value) = cache.text(row: row, column: column) else { return nil }
                values.append(value)
            }
        }
        return (values, columns[selection.columns].allSatisfy { $0.typeClass == .number })
    }

    /// The rows are a live preview: the header is tinted, so that it does not look like a run's result.
    var isPreview = false {
        didSet {
            guard isPreview != oldValue else { return }
            for column in tableView.tableColumns { (column.headerCell as? GridHeaderCell)?.isPreview = isPreview }
            tableView.headerView?.needsDisplay = true
        }
    }

    /// Esc in the grid: back to the latest result when an older one is shown.
    var onEscape: (() -> Void)?

    /// The column the selection's focus is in.
    var focusedColumn: Int? { selection?.focus.column }

    func focus() {
        view.window?.makeFirstResponder(tableView)
    }

    /// For the checks: the keys go to the grid; a cell's value shows.
    var hasTheKeyboard: Bool { view.window?.firstResponder === tableView }
    func isTable(_ view: NSView) -> Bool { view === tableView }
    var isInspecting: Bool { popover?.isShown == true }
    var shownRows: Range<Int> { visibleRows }
    func closeInspector() { popover?.close() }

    // MARK: left and taken up again

    /// How the grid is left: where it is scrolled to, what is selected, and the widths the person gave its columns.
    var leftState: AskGridState? {
        guard handle != nil, isViewLoaded else { return nil }
        // (A grid that was given a state it has not yet come to, because its rows are not there: that state.)
        let origin = keptOrigin ?? scrollView.contentView.bounds.origin
        var widths = keptWidths.mapValues { Double($0) }
        for column in tableView.tableColumns where userSized.contains(column.identifier) {
            if let index = columnIndexes[column.identifier], index >= 1, index <= columns.count { widths[index - 1] = Double(column.width) }
        }
        return AskGridState(x: Double(max(0, origin.x)), y: Double(max(0, origin.y)), selection: selection, widths: widths)
    }

    /// Takes up the state another grid of the same result was left in. The widths and the selection at once (the
    /// widths again when the columns are made, which for very many is when the first rows are there); the place it
    /// was scrolled to when the first rows are there and the columns have their widths.
    func restore(_ state: AskGridState) {
        guard handle != nil else { return }
        keptWidths = (state.widths ?? [:]).reduce(into: [:]) { $0[$1.key] = CGFloat($1.value) }
        applyKeptWidths()
        selection = state.gridSelection?.clamped(rowCount: rowCount, columnCount: columnCount)
        keptOrigin = state.x > 0 || state.y > 0 ? NSPoint(x: state.x, y: state.y) : nil
        if widthsFitted { applyKeptOrigin() }
    }
    private var keptWidths: [Int: CGFloat] = [:]
    private var keptOrigin: NSPoint?

    /// The widths the person had given: the columns have them, and are the person's again (never fitted).
    private func applyKeptWidths() {
        guard !keptWidths.isEmpty, tableView.tableColumns.count == columns.count + 2 else { return }
        let fitting = isFitting
        isFitting = true
        for (index, width) in keptWidths where index >= 0 && index < columns.count {
            let column = tableView.tableColumns[index + 1]
            if column.width != width { column.width = width }
            userSized.insert(column.identifier)
        }
        isFitting = fitting
        keptWidths = [:]
    }

    private func applyKeptOrigin() {
        guard let origin = keptOrigin else { return }
        keptOrigin = nil
        view.layoutSubtreeIfNeeded()
        scrollView.contentView.scroll(to: origin)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        updateViewedColumns()
        wantVisibleRows()
    }

    var scrollOriginForChecks: NSPoint { scrollView.contentView.bounds.origin }
    /// As the person scrolls the grid.
    func scrollForChecks(to point: NSPoint) {
        scrollView.contentView.scroll(to: point)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        wantVisibleRows()
    }
    /// As a drag of the divider behind a column.
    func setWidthForChecks(_ width: CGFloat, ofColumn column: Int) {
        guard tableView.tableColumns.indices.contains(column + 1) else { return }
        isFitting = true
        tableView.tableColumns[column + 1].width = width
        isFitting = false
        userSized.insert(tableView.tableColumns[column + 1].identifier)
    }
    /// As a click and a shift-click.
    func selectForChecks(_ new: GridSelection) { selection = new.clamped(rowCount: rowCount, columnCount: columnCount) }

    /// For screenshots and tests: scrolls so that `row` is the first visible one.
    func scroll(toRow row: Int, column: Int = 0) {
        guard rowCount > 0 else { return }
        let rect = tableView.rect(ofRow: min(max(0, row), rowCount - 1))
        var origin = NSPoint(x: 0, y: rect.minY - Self.headerHeight)
        if column > 0, column < tableView.numberOfColumns { origin.x = tableView.rect(ofColumn: column).minX }
        tableView.scroll(NSPoint(x: origin.x, y: origin.y))
        wantVisibleRows()
    }

    // MARK: copy

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        for (index, format) in ExportFormat.allCases.enumerated() {
            let item = menu.addItem(withTitle: format.menuTitle, action: #selector(copyAs(_:)), keyEquivalent: "")
            item.tag = index
            item.target = self
            if format == .tsv {
                let headers = menu.addItem(withTitle: "Copy with Column Names", action: #selector(copyWithHeaders(_:)), keyEquivalent: "")
                headers.target = self
            }
        }
        menu.addItem(.separator())
        let inspect = menu.addItem(withTitle: "Inspect Value", action: #selector(inspectValue(_:)), keyEquivalent: "")
        inspect.target = self
        return menu
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(copyAs(_:)) where ExportFormat.allCases.indices.contains(menuItem.tag) && ExportFormat.allCases[menuItem.tag] == .inList:
            return selection?.columns.count == 1
        case #selector(copyAs(_:)), #selector(copyWithHeaders(_:)), #selector(copy(_:)): return selection != nil
        case #selector(inspectValue(_:)): return selection != nil
        default: return true
        }
    }

    @objc func copy(_ sender: Any?) {
        copySelection(.tsv, includeHeader: false)
    }

    @objc private func copyWithHeaders(_ sender: Any?) {
        copySelection(.tsv, includeHeader: true)
    }

    @objc private func copyAs(_ sender: NSMenuItem) {
        let format = ExportFormat.allCases[min(max(0, sender.tag), ExportFormat.allCases.count - 1)]
        copySelection(format, includeHeader: format == .csv)
    }

    /// The selection as text on the clipboard. The cells are read from the result (not from
    /// what happens to be cached) and written as text off the main thread; a copy that takes
    /// longer than a moment shows how far it is and can be stopped (the button, or Esc).
    private func copySelection(_ format: ExportFormat, includeHeader: Bool) {
        guard let selection, let handle else { return }
        copying.start(selection, of: handle, as: format, includeHeader: includeHeader) { [weak self] outcome in
            switch outcome {
            case .text(let text):
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            case .cancelled:
                break
            case .tooManyCells, .tooMuchText, .failed:
                NSSound.beep()
                guard let self, let message = outcome.message else { return }
                let alert = NSAlert()
                alert.messageText = message.title
                alert.informativeText = message.detail
                if let window = self.view.window { alert.beginSheetModal(for: window) } else { alert.runModal() }
            }
        }
    }

    /// A copy is running (Esc stops it before it does anything else).
    var isCopying: Bool { copying.isRunning }
    func cancelCopy() { copying.cancel() }

    private func copyStateChanged() {
        guard copying.isRunning else {
            copyProgressDelay?.cancel()
            copyProgressDelay = nil
            copyProgress.isHidden = true
            return
        }
        copyProgress.show(copying.progressText, fraction: copying.fraction)
        // Most copies are done before anybody could read a word about them.
        guard copyProgress.isHidden, copyProgressDelay == nil else { return }
        let delay = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.copyProgressDelay = nil
            if self.copying.isRunning { self.copyProgress.isHidden = false }
        }
        copyProgressDelay = delay
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: delay)
    }

    /// For screenshots: the strip as it is in the middle of a long copy.
    func showCopyProgressForShots(done: Int, total: Int) {
        copyProgress.show("Copying \(Words.count(done)) of \(Words.rows(total))…", fraction: Double(done) / Double(max(1, total)))
        copyProgress.isHidden = false
    }

    // MARK: the inspector

    /// A double click or Space: the whole value of the focused cell in a popover. It shows
    /// what the page has at once and asks the result for the whole cell where that may be more.
    @objc func inspectValue(_ sender: Any?) {
        guard let cell = selection?.focus, let cache, columns.indices.contains(cell.column),
              case .some(let text) = cache.text(row: cell.row, column: cell.column) else { return }
        let column = columns[cell.column]
        let value: NestedValue, isPartial: Bool
        if let nested = cache.nested(row: cell.row, column: cell.column) {
            value = nested
            isPartial = nested.isCut(at: .page)
        } else if let text {
            value = .scalar(text: text, kind: Self.scalarKind(of: column))
            // The page says when it carries only the beginning of the text.
            isPartial = cache.isCut(row: cell.row, column: cell.column)
        } else {
            value = .null
            isPartial = false
        }
        popover?.close()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = CellInspectorViewController(column: column, columnIndex: cell.column, row: cell.row, value: value, isPartial: isPartial, handle: handle)
        var rect = tableView.frameOfCell(atColumn: cell.column + 1, row: cell.row)
        rect = rect.intersection(tableView.visibleRect)
        guard !rect.isEmpty else { return }
        popover.show(relativeTo: rect, of: tableView, preferredEdge: .maxY)
        self.popover = popover
    }

    private static func scalarKind(of column: ResultColumn) -> ScalarKind {
        if column.typeName.uppercased() == "JSON" { return .json }
        switch column.typeClass {
        case .number: return .number
        case .text: return .string
        case .boolean: return .boolean
        case .temporal: return .temporal
        case .binary: return .blob
        case .nested, .other: return .other
        }
    }
}

// MARK: - the table

private final class GridTableView: NSTableView {
    weak var grid: ResultGridViewController?

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        grid?.mouseDown(row: row(at: point), tableColumn: column(at: point), extending: event.modifierFlags.contains(.shift), clicks: event.clickCount)
        if event.clickCount == 2, row(at: point) >= 0, column(at: point) > 0, column(at: point) <= (grid?.columnCount ?? 0) { grid?.inspectValue(nil) }
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let inside = NSPoint(x: min(max(point.x, visibleRect.minX + 1), visibleRect.maxX - 1), y: min(max(point.y, visibleRect.minY + 1), visibleRect.maxY - 1))
        grid?.mouseDragged(row: row(at: inside), tableColumn: column(at: inside))
        autoscroll(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let row = row(at: point), column = column(at: point)
        // A right click outside the selection selects the cell under it first.
        if row >= 0, column > 0, column <= (grid?.columnCount ?? 0), grid?.selection?.contains(row: row, column: column - 1) != true {
            grid?.mouseDown(row: row, tableColumn: column, extending: false, clicks: 1)
        }
        return menu
    }

    override func keyDown(with event: NSEvent) {
        guard let grid else { return super.keyDown(with: event) }
        let extending = event.modifierFlags.contains(.shift)
        let command = event.modifierFlags.contains(.command)
        switch event.keyCode {
        case 123: grid.move(rows: 0, columns: command ? -grid.columnCount : -1, extending: extending)
        case 124: grid.move(rows: 0, columns: command ? grid.columnCount : 1, extending: extending)
        case 125: grid.move(rows: command ? grid.rowCount : 1, columns: 0, extending: extending)
        case 126: grid.move(rows: command ? -grid.rowCount : -1, columns: 0, extending: extending)
        case 121: grid.move(rows: grid.pageRows, columns: 0, extending: extending)
        case 116: grid.move(rows: -grid.pageRows, columns: 0, extending: extending)
        case 115: grid.move(rows: -grid.rowCount, columns: 0, extending: extending)
        case 119: grid.move(rows: grid.rowCount, columns: 0, extending: extending)
        case 49, 36: grid.inspectValue(nil)
        case 53: if grid.isCopying { grid.cancelCopy() } else { grid.onEscape?() }
        default: super.keyDown(with: event)
        }
    }

    @objc func copy(_ sender: Any?) { grid?.copy(sender) }
    override func selectAll(_ sender: Any?) { grid?.selectAllCells() }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) { return grid?.selection != nil }
        if item.action == #selector(selectAll(_:)) { return (grid?.rowCount ?? 0) > 0 }
        return super.validateUserInterfaceItem(item)
    }
}

// MARK: - a copy in progress

/// The strip over the bottom of the grid while a long copy runs: how far it is, and Cancel.
final class CopyProgressView: NSVisualEffectView {
    var onCancel: (() -> Void)?
    private let label = WorkbenchTheme.label("", size: 11.5)
    private let bar = WorkbenchTheme.progress("Copying")

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        material = .popover
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.separatorColor.cgColor
        bar.style = .bar
        bar.controlSize = .small
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 1
        bar.translatesAutoresizingMaskIntoConstraints = false
        label.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelCopy(_:)))
        cancel.bezelStyle = .rounded
        cancel.controlSize = .small
        cancel.translatesAutoresizingMaskIntoConstraints = false
        cancel.setAccessibilityLabel("Cancel copying")
        for sub in [bar, label, cancel] as [NSView] { addSubview(sub) }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 34),
            bar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            bar.widthAnchor.constraint(equalToConstant: 90),
            bar.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: bar.trailingAnchor, constant: 10),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            cancel.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 12),
            cancel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            cancel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Copying")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.borderColor = NSColor.separatorColor.cgColor }
    }

    func show(_ text: String, fraction: Double) {
        label.stringValue = text
        bar.doubleValue = min(max(fraction, 0), 1)
    }

    @objc private func cancelCopy(_ sender: Any?) { onCancel?() }
}

// MARK: - cells

/// One cell. Draws its text itself: a text field per cell costs several times as much when
/// thousands of cells scroll by.
final class GridCellView: NSView {
    enum Content: Equatable {
        case loading
        case null
        case text(String)
        /// A list, struct, map or union, drawn from its structure.
        case nested(NestedCell)
        case gutter(String)
        /// The empty column after the last one.
        case filler
    }

    var content = Content.loading { didSet { if content != oldValue { needsDisplay = true } } }
    var alignment = NSTextAlignment.left { didSet { if alignment != oldValue { needsDisplay = true } } }
    var isSelected = false { didSet { if isSelected != oldValue { needsDisplay = true } } }
    var isFocus = false { didSet { if isFocus != oldValue { needsDisplay = true } } }

    private static let nullFont: NSFont = {
        let base = NSFont.systemFont(ofSize: 11)
        return NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask)
    }()
    private static let gutterFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
    private static func style(_ alignment: NSTextAlignment) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        return style
    }
    private static let left = style(.left), right = style(.right)

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        if content == .filler { return }
        if isSelected {
            if case .gutter = content {
                NSColor.selectedContentBackgroundColor.withAlphaComponent(0.18).setFill()
            } else {
                NSColor.selectedContentBackgroundColor.withAlphaComponent(0.28).setFill()
            }
            bounds.fill(using: .sourceOver)
        }
        if isFocus {
            NSColor.controlAccentColor.setStroke()
            let path = NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1))
            path.lineWidth = 1.5
            path.stroke()
        }
        NSColor.separatorColor.setFill()
        NSRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height).fill(using: .sourceOver)
        let paragraph = alignment == .right ? Self.right : Self.left
        let inner = bounds.insetBy(dx: 7, dy: 0)
        switch content {
        case .loading:
            // A short grey bar where the text will be.
            let width = min(inner.width, 28 + CGFloat(abs(Int(frame.minX) % 5)) * 9)
            let bar = NSRect(x: alignment == .right ? inner.maxX - width : inner.minX, y: bounds.midY - 3, width: max(0, width), height: 6)
            NSColor.quaternaryLabelColor.setFill()
            NSBezierPath(roundedRect: bar, xRadius: 3, yRadius: 3).fill()
        case .null:
            draw("NULL", font: Self.nullFont, color: .tertiaryLabelColor, paragraph: paragraph, in: inner)
        case .text(let text):
            draw(text, font: ResultGridViewController.cellFont, color: .labelColor, paragraph: paragraph, in: inner)
        case .nested(let cell):
            let text = nestedText(cell, width: inner.width)
            let font = ResultGridViewController.cellFont
            let height = ceil(font.ascender - font.descender)
            text.draw(with: NSRect(x: inner.minX, y: inner.midY - height / 2 - 0.5, width: inner.width, height: height + 1), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        case .gutter(let text):
            draw(text, font: Self.gutterFont, color: .tertiaryLabelColor, paragraph: Self.right, in: inner)
        case .filler:
            break
        }
    }

    private var nestedDrawn: (cell: NestedCell, width: CGFloat, text: NSAttributedString)?

    /// The value on one line for this width: written for about as many characters as fit,
    /// and again for fewer when it came out too wide, so that it ends at an element with its
    /// closing bracket instead of being cut by the cell's edge. Kept until the cell shows
    /// something else or changes its width.
    private func nestedText(_ cell: NestedCell, width: CGFloat) -> NSAttributedString {
        if let drawn = nestedDrawn, drawn.cell == cell, drawn.width == width { return drawn.text }
        var budget = min(CellText.cellLimit, max(8, Int(width / 6.4)))
        var text = NestedPalette.attributed(NestedFormatter.standard.oneLine(cell.value, budget: budget), font: ResultGridViewController.cellFont, paragraph: Self.left)
        for _ in 0..<3 {
            let measured = text.size().width
            guard measured > width, budget > 8 else { break }
            budget = max(8, min(budget - 1, Int(CGFloat(budget) * width / measured)))
            text = NestedPalette.attributed(NestedFormatter.standard.oneLine(cell.value, budget: budget), font: ResultGridViewController.cellFont, paragraph: Self.left)
        }
        nestedDrawn = (cell, width, text)
        return text
    }

    private func draw(_ text: String, font: NSFont, color: NSColor, paragraph: NSParagraphStyle, in rect: NSRect) {
        let height = ceil(font.ascender - font.descender)
        let line = NSRect(x: rect.minX, y: rect.midY - height / 2 - 0.5, width: rect.width, height: height + 1)
        (text as NSString).draw(with: line, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                attributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph])
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .cell }
    // (The room behind the last column is no cell to anybody.)
    override func isAccessibilityElement() -> Bool { content != .filler }
    override func isAccessibilitySelected() -> Bool { isSelected }
    override func accessibilityValue() -> Any? {
        switch content {
        case .loading: return "loading"
        case .null: return "NULL"
        case .text(let text), .gutter(let text): return text
        case .nested(let cell): return NestedFormatter.standard.oneLine(cell.value, budget: 200).plainText
        case .filler: return ""
        }
    }
}

/// A column header: the name, the type under it in the secondary colour, and the sort arrow.
final class GridHeaderCell: NSTableHeaderCell {
    private let name: String
    private let typeName: String
    var indicator = SortState.Indicator.none
    var isPreview = false
    var isFiller = false
    private static let nameFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
    private static let typeFont = NSFont.monospacedSystemFont(ofSize: 9.5, weight: .regular)

    init(name: String, type: String, alignment: NSTextAlignment) {
        self.name = name
        typeName = type
        super.init(textCell: name)
        self.alignment = alignment
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    var preferredWidth: CGFloat {
        let nameWidth = (name as NSString).size(withAttributes: [.font: Self.nameFont]).width
        let typeWidth = (typeName as NSString).size(withAttributes: [.font: Self.typeFont]).width
        return ceil(max(nameWidth, typeWidth)) + 30
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        if isPreview {
            NSColor.controlAccentColor.withAlphaComponent(0.07).setFill()
            cellFrame.fill(using: .sourceOver)
        }
        if isFiller { return }
        // The divider at the right edge.
        NSColor.separatorColor.withAlphaComponent(0.5).setFill()
        NSRect(x: cellFrame.maxX - 1, y: cellFrame.minY + 6, width: 1, height: cellFrame.height - 12).fill()
        drawInterior(withFrame: cellFrame, in: controlView)
    }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        var inner = cellFrame.insetBy(dx: 7, dy: 0)
        if indicator != .none {
            let symbol = WorkbenchTheme.symbol(indicator == .ascending ? "chevron.up" : "chevron.down", indicator == .ascending ? "sorted ascending" : "sorted descending", size: 9, weight: .bold)
            let size = symbol.size
            let rect = NSRect(x: alignment == .right ? inner.minX : inner.maxX - size.width, y: cellFrame.minY + 9, width: size.width, height: size.height)
            let tinted = WorkbenchTheme.tinted(symbol, .controlAccentColor)
            tinted.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            if alignment == .right { inner.origin.x += size.width + 4 }
            inner.size.width -= size.width + 4
        }
        (name as NSString).draw(with: NSRect(x: inner.minX, y: cellFrame.minY + 4, width: inner.width, height: 16), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                attributes: [.font: Self.nameFont, .foregroundColor: NSColor.labelColor, .paragraphStyle: style])
        (typeName as NSString).draw(with: NSRect(x: inner.minX, y: cellFrame.minY + 20, width: inner.width, height: 12), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                attributes: [.font: Self.typeFont, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style])
    }
}

/// A nested value in a cell. Two are the same when they are at the same place of the same
/// content (`token`): the values themselves, which may be large, are not compared.
struct NestedCell: Equatable {
    let row: Int
    let column: Int
    let token: Int
    let value: NestedValue

    static func == (a: NestedCell, b: NestedCell) -> Bool {
        a.row == b.row && a.column == b.column && a.token == b.token
    }
}
