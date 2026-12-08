// The built-in help on screen (Help > DuckDB Help, ⌘?): a list of topics with a search
// field over it, and beside it the topic. Stock AppKit; no web view.
//
// A topic is drawn with the pieces an answer in Ask is drawn with: its blocks are
// `AnswerText`'s (Workbench: Help/HelpDocument.swift), their words are `AskTheme.attributed`,
// a code block is the `CodeBoxView` with the editor's colours, a table is the
// `TypedTableView`. What the help adds is text that can be clicked (a paragraph is a text
// view here, so that a link is a link), places to open at, and the words of a search marked.
import AppKit
import DuckDBEngine
import LauncherCore
import Workbench

/// A paragraph, a heading or a list of a page: text that is as tall as its words at the width it is given.
@MainActor
final class HelpTextView: NSTextView {
    private var measuredWidth: CGFloat = -1

    static func make(_ text: NSAttributedString) -> HelpTextView {
        let storage = NSTextStorage(attributedString: text)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        let view = HelpTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 20), textContainer: container)
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.translatesAutoresizingMaskIntoConstraints = false
        view.linkTextAttributes = [.foregroundColor: NSColor.linkColor, .cursor: NSCursor.pointingHand]
        view.setContentHuggingPriority(.required, for: .vertical)
        view.setContentCompressionResistancePriority(.required, for: .vertical)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    override var intrinsicContentSize: NSSize {
        guard let layoutManager, let textContainer else { return super.intrinsicContentSize }
        layoutManager.ensureLayout(for: textContainer)
        return NSSize(width: NSView.noIntrinsicMetric, height: ceil(layoutManager.usedRect(for: textContainer).height))
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if newSize.width != measuredWidth {
            measuredWidth = newSize.width
            invalidateIntrinsicContentSize()
        }
    }

    /// Marks where the words of a search are; an empty list takes the marks away. Returns how many places.
    @discardableResult
    func mark(_ words: [String]) -> Int {
        guard let layoutManager, let textStorage else { return 0 }
        layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: textStorage.length))
        let ranges = HelpSearch.ranges(of: words, in: textStorage.string)
        for range in ranges { layoutManager.addTemporaryAttribute(.backgroundColor, value: NSColor.findHighlightColor.withAlphaComponent(0.55), forCharacterRange: range) }
        return ranges.count
    }
}

/// A topic: its title and its pieces, one under the other.
@MainActor
final class HelpPageView: NSView, NSTextViewDelegate {
    static let textSize: CGFloat = AskTheme.textSize
    /// The text is not set wider than this.
    static let columnWidth: CGFloat = 700
    private static let margins = NSEdgeInsets(top: 26, left: 36, bottom: 40, right: 36)

    private let stack = NSStackView()
    private let syntax: SQLSyntax?
    /// The view of each piece of the document, by the piece's index.
    private(set) var pieceViews: [NSView] = []
    private(set) var document = HelpDocument()
    var onLink: (String) -> Void = { _ in }

    init(syntax: SQLSyntax?) {
        self.syntax = syntax
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        let wide = stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.margins.right)
        wide.priority = .defaultHigh
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: Self.margins.top),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.margins.left),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Self.margins.right),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: Self.columnWidth),
            wide,
            bottomAnchor.constraint(equalTo: stack.bottomAnchor, constant: Self.margins.bottom),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func show(_ document: HelpDocument) {
        self.document = document
        for view in stack.arrangedSubviews { stack.removeArrangedSubview(view); view.removeFromSuperview() }
        pieceViews = []
        var previous: NSView?
        func add(_ view: NSView, above: CGFloat) {
            if let previous { stack.setCustomSpacing(above, after: previous) }
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            previous = view
        }
        let title = text(AskTheme.attributed([.text(document.title)], size: 25, weight: .bold))
        title.setAccessibilityRole(.staticText)
        add(title, above: 0)
        for piece in document.pieces {
            let view: NSView
            var above: CGFloat = 10
            switch piece.block {
            case .paragraph(let inlines):
                view = text(AskTheme.attributed(inlines, size: Self.textSize))
            case .heading(let level, let inlines):
                view = text(AskTheme.attributed(inlines, size: level <= 2 ? 18 : 15, weight: .semibold))
                above = level <= 2 ? 26 : 18
            case .list(let ordered, let items, let start):
                view = text(Self.list(items, ordered: ordered, start: start))
            case .code(let language, let code):
                let box = CodeBoxView(syntax: syntax)
                // (As written: a page of the help shows a statement the way it was typed into the file.)
                box.show(code, isSQL: language?.lowercased() == "sql", asWritten: true)
                view = box
                above = 12
            case .table(let table):
                view = TypedTableView(table)
                view.setAccessibilityLabel("Table")
                above = 12
            }
            if pieceViews.isEmpty { above = 14 }
            add(view, above: above)
            pieceViews.append(view)
        }
        needsLayout = true
    }

    private func text(_ attributed: NSAttributedString) -> HelpTextView {
        let view = HelpTextView.make(attributed)
        view.delegate = self
        return view
    }

    /// A list as one text: each item a paragraph that hangs from its mark.
    private static func list(_ items: [[ProseInline]], ordered: Bool, start: Int) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let indent: CGFloat = ordered ? 26 : 18
        for (index, item) in items.enumerated() {
            let line = NSMutableAttributedString(attributedString: AskTheme.attributed([.text(ordered ? "\(index + start).\t" : "•\t")], size: textSize, color: .secondaryLabelColor))
            line.append(AskTheme.attributed(item, size: textSize))
            if index < items.count - 1 { line.append(NSAttributedString(string: "\n")) }
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 3
            paragraph.paragraphSpacing = 5
            paragraph.headIndent = indent
            paragraph.tabStops = [NSTextTab(textAlignment: .left, location: indent)]
            line.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: line.length))
            out.append(line)
        }
        return out
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        if let destination = (link as? String) ?? (link as? URL)?.absoluteString { onLink(destination) }
        return true
    }

    /// Where a piece begins, in this view's coordinates (to scroll there).
    func top(ofPiece index: Int) -> CGFloat? {
        guard pieceViews.indices.contains(index) else { return nil }
        return convert(pieceViews[index].bounds, from: pieceViews[index]).minY
    }

    /// Marks the words of a search in the page's text; how many places.
    @discardableResult
    func mark(_ words: [String]) -> Int {
        textViews.reduce(0) { $0 + $1.mark(words) }
    }

    var textViews: [HelpTextView] { stack.arrangedSubviews.compactMap { $0 as? HelpTextView } }

    /// What the page shows, as plain text (its title first).
    var plainText: String {
        stack.arrangedSubviews.map { view -> String in
            if let text = view as? HelpTextView { return text.string }
            if let index = pieceViews.firstIndex(where: { $0 === view }) { return HelpDocument.plain(document.pieces[index].block) }
            return ""
        }.joined(separator: "\n")
    }
}

/// One line of the list at the left: a topic, or a place a search found.
private enum HelpRow {
    case topic(HelpTopic)
    case hit(HelpSearch.Hit)
    case nothing(String)
}

/// The list at the left; it gives the keys it does not use itself to the search field (typing searches).
private final class HelpListView: NSTableView {
    var onType: ((String) -> Void)?
    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .control, .option])
        if flags.isEmpty, let characters = event.characters, let first = characters.unicodeScalars.first, first.value >= 0x20, first.value != 0x7f,
           !(0xF700...0xF8FF).contains(first.value) {
            onType?(characters)
            return
        }
        super.keyDown(with: event)
    }
}

/// A line of the list. It draws what is chosen itself, so that it is as plain in a window
/// that is not in front, and in dark, as in the one being used.
private final class HelpRowView: NSTableRowView {
    override var isEmphasized: Bool { didSet { needsDisplay = true } }
    override func drawSelection(in dirtyRect: NSRect) {
        let colour: NSColor = isEmphasized ? .selectedContentBackgroundColor : .unemphasizedSelectedContentBackgroundColor
        colour.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 10, dy: 0.5), xRadius: 6, yRadius: 6).fill()
    }
}

/// The help's content: the list with its search field, and the page.
@MainActor
final class HelpBrowserView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    static let sidebarWidth: CGFloat = 236
    /// What a click on a web address does. (The tests put their own here: nothing is opened by them.)
    static var openInBrowser: (URL) -> Void = { NSWorkspace.shared.open($0) }

    let searchField = NSSearchField()
    private let list = HelpListView()
    private let listScroll = NSScrollView()
    private let pageScroll = NSScrollView()
    let page: HelpPageView
    private let sidebar = FilledView(.windowBackgroundColor)
    private let divider = WorkbenchTheme.separator(vertical: true)
    private var rows: [HelpRow] = HelpTopic.allCases.map { .topic($0) }
    private(set) var documents: [HelpTopic: HelpDocument] = [:]
    private(set) var topic = HelpTopic.gettingStarted
    private(set) var query = ""
    /// Off while the list is filled or its selection is set by the code: that is not a click.
    private var listens = true
    var onTitle: (String) -> Void = { _ in }

    /// - Parameter values: what fills the braces of the files (the menu bar and the figures).
    init(values: HelpValues, syntax: SQLSyntax? = try? DuckDBSyntax.make(), directory: URL? = HelpContent.directory()) {
        page = HelpPageView(syntax: syntax)
        super.init(frame: NSRect(x: 0, y: 0, width: 900, height: 640))
        documents = HelpContent.documents(values: values, in: directory)
        build()
        show(topic, piece: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        searchField.placeholderString = "Search Help"
        searchField.delegate = self
        searchField.sendsSearchStringImmediately = true
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.setAccessibilityLabel("Search Help")

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("help"))
        column.resizingMask = .autoresizingMask
        list.addTableColumn(column)
        list.headerView = nil
        list.style = .sourceList
        list.backgroundColor = .clear
        list.allowsEmptySelection = true
        list.allowsMultipleSelection = false
        list.intercellSpacing = NSSize(width: 0, height: 2)
        list.dataSource = self
        list.delegate = self
        list.setAccessibilityLabel("Help topics")
        list.onType = { [weak self] typed in
            guard let self else { return }
            self.window?.makeFirstResponder(self.searchField)
            self.searchField.stringValue += typed
            self.searchField.currentEditor()?.selectedRange = NSRange(location: (self.searchField.stringValue as NSString).length, length: 0)
            self.search(self.searchField.stringValue)
        }
        listScroll.documentView = list
        listScroll.drawsBackground = false
        listScroll.hasVerticalScroller = true
        listScroll.autohidesScrollers = true
        listScroll.translatesAutoresizingMaskIntoConstraints = false

        pageScroll.documentView = page
        pageScroll.drawsBackground = true
        pageScroll.backgroundColor = .textBackgroundColor
        pageScroll.hasVerticalScroller = true
        pageScroll.autohidesScrollers = true
        pageScroll.translatesAutoresizingMaskIntoConstraints = false
        page.onLink = { [weak self] in self?.follow($0) }

        for view in [sidebar, divider, pageScroll] as [NSView] { addSubview(view) }
        sidebar.addSubview(searchField)
        sidebar.addSubview(listScroll)
        NSLayoutConstraint.activate([
            sidebar.topAnchor.constraint(equalTo: topAnchor), sidebar.bottomAnchor.constraint(equalTo: bottomAnchor), sidebar.leadingAnchor.constraint(equalTo: leadingAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: Self.sidebarWidth),
            divider.topAnchor.constraint(equalTo: topAnchor), divider.bottomAnchor.constraint(equalTo: bottomAnchor), divider.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            pageScroll.topAnchor.constraint(equalTo: topAnchor), pageScroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            pageScroll.leadingAnchor.constraint(equalTo: divider.trailingAnchor), pageScroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            searchField.topAnchor.constraint(equalTo: sidebar.safeAreaLayoutGuide.topAnchor, constant: 10),
            searchField.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 10), searchField.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -10),
            listScroll.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 8), listScroll.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor),
            listScroll.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor), listScroll.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            page.topAnchor.constraint(equalTo: pageScroll.contentView.topAnchor), page.leadingAnchor.constraint(equalTo: pageScroll.contentView.leadingAnchor),
            page.widthAnchor.constraint(equalTo: pageScroll.contentView.widthAnchor),
        ])
    }

    // MARK: opening

    /// Opens a place of the help: the topic, at the heading of the anchor when there is one.
    func open(_ link: HelpLink) {
        if !query.isEmpty {
            searchField.stringValue = ""
            search("")
        }
        show(link.topic, piece: link.anchor.flatMap { documents[link.topic]?.anchors[$0] })
    }

    private func show(_ topic: HelpTopic, piece: Int?) {
        self.topic = topic
        let document = documents[topic] ?? HelpDocument()
        page.show(document)
        page.mark(HelpSearch.words(query))
        onTitle(document.title)
        select()
        layoutSubtreeIfNeeded()
        // (Twice: the texts are as tall as their words only once they know their width.)
        page.layoutSubtreeIfNeeded()
        var top: CGFloat = 0
        if let piece, piece > 0, let y = page.top(ofPiece: piece) { top = max(0, min(y - 14, page.frame.height - pageScroll.contentSize.height)) }
        pageScroll.contentView.scroll(to: NSPoint(x: 0, y: top))
        pageScroll.reflectScrolledClipView(pageScroll.contentView)
    }

    /// The line of the list that is the page on screen.
    private func select() {
        let index: Int? = rows.firstIndex { row in
            switch row {
            case .topic(let listed): return listed == topic
            case .hit(let hit): return hit.topic == topic && hit.piece == shownHitPiece
            case .nothing: return false
            }
        } ?? rows.firstIndex { if case .hit(let hit) = $0 { return hit.topic == topic } else { return false } }
        listens = false
        if let index { list.selectRowIndexes([index], byExtendingSelection: false) } else { list.deselectAll(nil) }
        listens = true
    }
    private var shownHitPiece: Int?

    private func follow(_ destination: String) {
        if let link = HelpLink(destination) {
            open(link)
        } else if destination.hasPrefix("https://"), let url = URL(string: destination), url.user == nil, let host = url.host?.lowercased(), Self.webHosts.contains(host) {
            Self.openInBrowser(url)
        }
    }
    /// The hosts the help's pages have links to. Nothing else is handed to the browser, whatever a page says.
    static let webHosts: Set<String> = ["github.com"]

    // MARK: searching

    /// The list becomes what the words find, best first; without words it is the topics again.
    func search(_ text: String) {
        query = text.trimmingCharacters(in: .whitespaces)
        if query.isEmpty {
            rows = HelpTopic.allCases.map { .topic($0) }
        } else {
            let hits = HelpSearch.hits(for: query, in: documents)
            rows = hits.isEmpty ? [.nothing("Nothing found for “\(query)”")] : hits.map { .hit($0) }
        }
        shownHitPiece = nil
        listens = false
        list.reloadData()
        listens = true
        page.mark(HelpSearch.words(query))
        // (Of what was found nothing is chosen yet: Return opens the best place, the first, not the one that
        // happens to be on the page that is open.)
        if query.isEmpty { select() } else { listens = false; list.deselectAll(nil); listens = true }
    }

    /// What the list shows, for the tests and the pictures: a topic's name, or a place found.
    var listedTitles: [String] { rows.map(title) }

    private func title(_ row: HelpRow) -> String {
        switch row {
        case .topic(let topic): return topic.title
        case .hit(let hit): return hit.topic.title + (hit.heading.map { " › " + $0 } ?? "")
        case .nothing(let words): return words
        }
    }

    /// Opens what line `index` of the list stands for, as a click on it does.
    func choose(row index: Int) {
        guard rows.indices.contains(index) else { return }
        switch rows[index] {
        case .topic(let topic):
            show(topic, piece: nil)
        case .hit(let hit):
            shownHitPiece = hit.piece
            show(hit.topic, piece: hit.piece)
        case .nothing: break
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        search(searchField.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)):
            let step = selector == #selector(NSResponder.moveDown(_:)) ? 1 : -1
            let next = min(max(list.selectedRow + step, 0), rows.count - 1)
            choose(row: next)
            list.scrollRowToVisible(next)
            return true
        case #selector(NSResponder.insertNewline(_:)):
            choose(row: max(0, list.selectedRow))
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            guard !searchField.stringValue.isEmpty else { return false }
            searchField.stringValue = ""
            search("")
            return true
        default:
            return false
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if flags == [.command], event.charactersIgnoringModifiers == "f" {
            window?.makeFirstResponder(searchField)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: the list

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .hit = rows[row] { return 42 }
        return 28
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { HelpRowView() }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if case .nothing = rows[row] { return false }
        return true
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = NSTableCellView()
        let name = WorkbenchTheme.label(size: 13)
        cell.addSubview(name)
        cell.textField = name
        switch rows[row] {
        case .topic(let topic):
            name.stringValue = topic.title
            let icon = NSImageView(image: WorkbenchTheme.symbol(topic.symbol, "", size: 13))
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.contentTintColor = .secondaryLabelColor
            cell.addSubview(icon)
            cell.imageView = icon
            NSLayoutConstraint.activate([
                icon.centerXAnchor.constraint(equalTo: cell.leadingAnchor, constant: 14), icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                name.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 30), name.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
                name.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
        case .hit(let hit):
            name.stringValue = title(rows[row])
            name.font = .systemFont(ofSize: 12.5, weight: .medium)
            let snippet = WorkbenchTheme.label(hit.snippet, size: 11.5, color: .secondaryLabelColor)
            cell.addSubview(snippet)
            cell.toolTip = hit.snippet
            NSLayoutConstraint.activate([
                name.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6), name.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
                name.topAnchor.constraint(equalTo: cell.topAnchor, constant: 4),
                snippet.leadingAnchor.constraint(equalTo: name.leadingAnchor), snippet.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
                snippet.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 2),
            ])
        case .nothing(let words):
            name.stringValue = words
            name.textColor = .secondaryLabelColor
            name.lineBreakMode = .byTruncatingMiddle
            NSLayoutConstraint.activate([
                name.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6), name.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
                name.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
        }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard listens, list.selectedRow >= 0 else { return }
        choose(row: list.selectedRow)
    }
}

/// A small "?" that opens the help at the place that explains what is beside it
/// (`HelpPlace`). Not a stop for the keyboard: the same page is in Help > DuckDB Help.
@MainActor
final class HelpButton: NSButton {
    let place: HelpPlace

    init(_ place: HelpPlace) {
        self.place = place
        super.init(frame: .zero)
        bezelStyle = .helpButton
        title = ""
        controlSize = .small
        refusesFirstResponder = true
        toolTip = place.label
        setAccessibilityLabel(place.label)
        translatesAutoresizingMaskIntoConstraints = false
        target = self
        action = #selector(open(_:))
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func open(_ sender: Any?) { HelpWindowController.show(place.link) }
}

/// The help's window: one for the app, made when it is first asked for.
@MainActor
final class HelpWindowController: NSObject, NSWindowDelegate {
    static let windowIdentifier = NSUserInterfaceItemIdentifier("HelpWindow")
    /// The menu bar as the app built it, read once at launch before anything renames a
    /// command for the window in front: the help names commands and their keys from it.
    static var menu = HelpMenu()
    private static var shared: HelpWindowController?

    let window: NSWindow
    let browser: HelpBrowserView

    /// Brings the help to the front: at `link` when one is given, else where it was.
    static func show(_ link: HelpLink? = nil) {
        let controller = shared ?? HelpWindowController()
        shared = controller
        if let link { controller.browser.open(link) }
        controller.window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private override init() {
        browser = HelpBrowserView(values: HelpFigures.values(menu: Self.menu))
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 680), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        super.init()
        window.title = "\(AppIdentity.name) Help"
        window.identifier = Self.windowIdentifier
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.minSize = NSSize(width: 620, height: 380)
        window.contentView = browser
        window.delegate = self
        window.center()
        // The window is where it was left, and as large.
        window.setFrameAutosaveName("HelpWindow")
        window.initialFirstResponder = browser.searchField
    }
}
