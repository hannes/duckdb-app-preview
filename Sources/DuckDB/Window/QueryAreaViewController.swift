// The upper part of a database window: the strip of query tabs and, under it, the editor of
// the selected tab. The strip is built from plain views in system colours, in the manner of
// Safari's compact tabs: equal widths, a close button that shows on the selected or hovered
// tab, a spinner while the tab's statement runs, "+" at the end; a double click renames, a
// drag reorders. The conversations of the Ask surface are tabs of the same strip
// (Ask/AskAreaViewController.swift), which says what its tabs are (`kind`).
import AppKit
import DuckDBEngine
import LauncherCore
import Workbench

@MainActor
protocol QueryTabStripDelegate: AnyObject {
    func tabStrip(_ strip: QueryTabStripView, select index: Int)
    func tabStrip(_ strip: QueryTabStripView, close index: Int)
    func tabStrip(_ strip: QueryTabStripView, move source: Int, to destination: Int)
    func tabStrip(_ strip: QueryTabStripView, rename index: Int, to title: String)
    func tabStripNewTab(_ strip: QueryTabStripView)
    /// A double click on the transient tab: it becomes a query tab.
    func tabStripKeep(_ strip: QueryTabStripView, index: Int)
}

final class QueryTabStripView: NSView {
    struct Item: Equatable {
        var title: String
        var isRunning: Bool
        var isInTransaction = false
        /// The summary's tab: its name in italics, replaced by the next object clicked;
        /// behind the query tabs, not renamed or dragged; a double click keeps it.
        var isTransient = false
        /// Something happened in the tab while another was in front (an answer came): a dot
        /// in the accent colour, until the tab is looked at.
        var isUnseen = false
    }
    static let height: CGFloat = 34
    /// What the tabs of a strip are, in its words for the "+" and for assistive technology.
    struct Kind {
        var newTab = "New Query Tab"
        var group = "Query tabs"
        /// The widest a tab gets (a conversation is called by its question, which is longer than "Query 3").
        var widest: CGFloat = 190
        static let queries = Kind()
        static let conversations = Kind(newTab: "New Conversation", group: "Conversations", widest: 250)
    }

    weak var delegate: QueryTabStripDelegate?
    private var items: [Item] = []
    private var selected = 0
    private var views: [QueryTabItemView] = []
    private let addButton = NSButton()
    private var queryTabCount: Int { items.filter { !$0.isTransient }.count }

    private let kind: Kind

    init(_ kind: Kind = .queries) {
        self.kind = kind
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        addButton.image = WorkbenchTheme.symbol("plus", kind.newTab, size: 12, weight: .medium)
        addButton.isBordered = false
        addButton.bezelStyle = .accessoryBarAction
        addButton.target = self
        addButton.action = #selector(addPressed(_:))
        addButton.toolTip = "\(kind.newTab) (⌘T)"
        addButton.setAccessibilityLabel(kind.newTab)
        addButton.contentTintColor = .secondaryLabelColor
        addSubview(addButton)
        setAccessibilityRole(.tabGroup)
        setAccessibilityLabel(kind.group)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.height) }
    override var isFlipped: Bool { true }

    func show(_ items: [Item], selected: Int) {
        guard items != self.items || selected != self.selected || views.count != items.count else { return }
        self.items = items
        self.selected = selected
        while views.count > items.count { views.removeLast().removeFromSuperview() }
        while views.count < items.count {
            let view = QueryTabItemView()
            view.strip = self
            views.append(view)
            addSubview(view)
        }
        for (index, view) in views.enumerated() {
            view.index = index
            view.title = items[index].title
            view.isRunning = items[index].isRunning
            view.isInTransaction = items[index].isInTransaction
            view.isSelected = index == selected
            view.isTransient = items[index].isTransient
            view.isUnseen = items[index].isUnseen
            view.canClose = items[index].isTransient || queryTabCount > 1
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let inset: CGFloat = 8, gap: CGFloat = 4, top: CGFloat = 5
        let addWidth: CGFloat = 28
        let available = bounds.width - inset * 2 - addWidth - gap
        let count = CGFloat(max(1, views.count))
        let width = min(kind.widest, max(64, (available - gap * (count - 1)) / count))
        var x = inset
        for view in views where !view.isDragging {
            view.frame = NSRect(x: x, y: top, width: width, height: bounds.height - top * 2)
            x += width + gap
        }
        if let dragged = views.first(where: \.isDragging) {
            // The dragged tab follows the pointer; the others are laid out around its place.
            x = inset
            for view in views {
                if view !== dragged { view.frame = NSRect(x: x, y: top, width: width, height: bounds.height - top * 2) }
                x += width + gap
            }
            dragged.frame.size = NSSize(width: width, height: bounds.height - top * 2)
        }
        addButton.frame = NSRect(x: min(inset + (width + gap) * count, bounds.width - inset - addWidth), y: top, width: addWidth, height: bounds.height - top * 2)
    }

    @objc private func addPressed(_ sender: Any?) {
        delegate?.tabStripNewTab(self)
    }

    fileprivate func select(_ view: QueryTabItemView) { delegate?.tabStrip(self, select: view.index) }
    fileprivate func close(_ view: QueryTabItemView) { delegate?.tabStrip(self, close: view.index) }
    fileprivate func rename(_ view: QueryTabItemView, to title: String) { delegate?.tabStrip(self, rename: view.index, to: title) }
    fileprivate func keep(_ view: QueryTabItemView) { delegate?.tabStripKeep(self, index: view.index) }

    /// A tab is being dragged along the strip: when its middle passes a neighbour's, the two
    /// change places (in the model, which calls `show` again).
    fileprivate func dragged(_ view: QueryTabItemView, toMidX midX: CGFloat) {
        guard queryTabCount > 1, !view.isTransient else { return }
        let width = view.frame.width + 4
        let target = min(max(0, Int((midX - 8) / width)), queryTabCount - 1)
        guard target != view.index else { return }
        // The views follow the model: the dragged view stays the dragged tab's.
        let source = view.index
        views.insert(views.remove(at: source), at: target)
        for (index, view) in views.enumerated() { view.index = index }
        delegate?.tabStrip(self, move: source, to: target)
    }

    /// For screenshots: start renaming a tab.
    func beginRenaming(_ index: Int) {
        if views.indices.contains(index) { views[index].beginRenaming() }
    }
}

final class QueryTabItemView: NSView, NSTextFieldDelegate {
    weak var strip: QueryTabStripView?
    var index = 0
    var title = "" { didSet { if title != oldValue { label.stringValue = title; setAccessibilityLabel(title) } } }
    var isSelected = false { didSet { if isSelected != oldValue { refresh() } } }
    var isRunning = false { didSet { if isRunning != oldValue { refresh() } } }
    var canClose = true { didSet { if canClose != oldValue { refresh() } } }
    var isTransient = false { didSet { if isTransient != oldValue { refresh() } } }
    /// A transaction is open in the tab's session: the name is marked.
    var isInTransaction = false { didSet { if isInTransaction != oldValue { refresh() } } }
    /// Something in the tab has not been seen: a dot where the close button is (which takes its place under the pointer).
    var isUnseen = false { didSet { if isUnseen != oldValue { refresh() } } }
    private let dot = FilledView()
    private(set) var isDragging = false
    private var isHovered = false { didSet { if isHovered != oldValue { refresh() } } }
    private let label = WorkbenchTheme.label("", size: 12)
    private let closeButton = NSButton()
    private let spinner = WorkbenchTheme.progress("Running")
    private var editor: NSTextField?
    private var tracking: NSTrackingArea?
    private var dragOffset: CGFloat = 0
    private var dragStart: NSPoint?

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        label.alignment = .center
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        closeButton.image = WorkbenchTheme.symbol("xmark", "Close Tab", size: 8.5, weight: .bold)
        closeButton.isBordered = false
        closeButton.target = self
        closeButton.action = #selector(closePressed(_:))
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.setAccessibilityLabel("Close Tab")
        closeButton.toolTip = "Close Tab (⌘W)"
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.setAccessibilityLabel("Running")
        dot.fill = .controlAccentColor
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.5
        dot.layer?.masksToBounds = true
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.setAccessibilityElement(false)
        for sub in [label, closeButton, spinner, dot] { addSubview(sub) }
        NSLayoutConstraint.activate([
            dot.centerXAnchor.constraint(equalTo: closeButton.centerXAnchor),
            dot.centerYAnchor.constraint(equalTo: centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 7),
            dot.heightAnchor.constraint(equalToConstant: 7),
            closeButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 16),
            closeButton.heightAnchor.constraint(equalToConstant: 16),
            spinner.centerXAnchor.constraint(equalTo: closeButton.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
            spinner.widthAnchor.constraint(equalToConstant: 14),
            spinner.heightAnchor.constraint(equalToConstant: 14),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -24),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityRole(.radioButton)
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let color: NSColor
        if isSelected {
            color = NSColor.labelColor.withAlphaComponent(WorkbenchTheme.isDark(effectiveAppearance) ? 0.16 : 0.09)
        } else if isHovered {
            color = NSColor.labelColor.withAlphaComponent(0.05)
        } else {
            color = .clear
        }
        layer?.backgroundColor = color.cgColor
    }

    private func refresh() {
        needsDisplay = true
        label.textColor = isInTransaction ? .systemOrange : isSelected ? .labelColor : .secondaryLabelColor
        label.stringValue = isInTransaction ? "● " + title : title
        toolTip = isInTransaction ? "A transaction is open in this tab (COMMIT or ROLLBACK ends it). Previews are off meanwhile."
            : isTransient ? "Summary of \(title): the next table or view clicked takes this tab. Double-click to keep it as a query tab." : nil
        let font = NSFont.systemFont(ofSize: 12, weight: isSelected ? .medium : .regular)
        label.font = isTransient ? NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) : font
        setAccessibilityLabel(isTransient ? "Summary of \(title)" : title)
        if isRunning { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        closeButton.isHidden = isRunning || !canClose || !(isSelected || isHovered)
        dot.isHidden = !isUnseen || isRunning || !closeButton.isHidden
        if isUnseen { setAccessibilityLabel(title + ", new answer") }
        setAccessibilityValue(isSelected ? 1 : 0)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            if isTransient { strip?.keep(self) } else { beginRenaming() }
            return
        }
        strip?.select(self)
        dragStart = event.locationInWindow
        dragOffset = convert(event.locationInWindow, from: nil).x
    }

    override func mouseDragged(with event: NSEvent) {
        guard let strip, let dragStart, !isTransient else { return }
        if !isDragging {
            guard abs(event.locationInWindow.x - dragStart.x) > 5 else { return }
            isDragging = true
            layer?.zPosition = 1
        }
        let x = strip.convert(event.locationInWindow, from: nil).x - dragOffset
        frame.origin.x = min(max(4, x), strip.bounds.width - frame.width - 36)
        strip.dragged(self, toMidX: frame.midX)
        strip.needsLayout = true
    }

    override func mouseUp(with event: NSEvent) {
        dragStart = nil
        guard isDragging else { return }
        isDragging = false
        layer?.zPosition = 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            context.allowsImplicitAnimation = true
            strip?.needsLayout = true
            strip?.layoutSubtreeIfNeeded()
        }
    }

    override func accessibilityPerformPress() -> Bool {
        strip?.select(self)
        return true
    }

    @objc private func closePressed(_ sender: Any?) {
        strip?.close(self)
    }

    // Renaming in place.

    func beginRenaming() {
        guard editor == nil else { return }
        let field = NSTextField(string: title)
        field.font = .systemFont(ofSize: 12)
        field.alignment = .center
        field.isBordered = false
        field.focusRingType = .none
        field.drawsBackground = true
        field.backgroundColor = .textBackgroundColor
        field.delegate = self
        field.frame = bounds.insetBy(dx: 20, dy: 3)
        field.autoresizingMask = [.width]
        field.setAccessibilityLabel("Tab name")
        addSubview(field)
        editor = field
        label.isHidden = true
        window?.makeFirstResponder(field)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = editor else { return }
        editor = nil
        let cancelled = (notification.userInfo?["NSTextMovement"] as? Int) == NSTextMovement.cancel.rawValue
        field.removeFromSuperview()
        label.isHidden = false
        if !cancelled { strip?.rename(self, to: field.stringValue) }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            // Escape: the old name stays.
            editor?.stringValue = title
            window?.makeFirstResponder(nil)
            return true
        }
        return false
    }
}

// MARK: - the query area

@MainActor
protocol QueryAreaDelegate: AnyObject {
    /// The editor of `tab` asks for a run (⌘↩, ⇧⌘↩).
    func queryArea(_ area: QueryAreaViewController, run statements: [StatementSpan], in tab: QueryTabModel)
    /// The editor's "Run statements above": to prepare for the statement under the cursor.
    func queryArea(_ area: QueryAreaViewController, runPending statements: [StatementSpan], in tab: QueryTabModel)
    /// A table or view (database, schema, name) is to be shown in the sidebar.
    func queryArea(_ area: QueryAreaViewController, revealTable path: [String])
}

final class QueryAreaViewController: NSViewController, QueryTabStripDelegate, QueryEditorDelegate {
    weak var delegate: QueryAreaDelegate?
    let strip = QueryTabStripView()
    private let model: DatabaseWindowModel
    private let syntax: SQLSyntax
    private let appSettings: AppSettings
    private let settings: WorkbenchSettings
    private let editorContainer = NSView()
    /// One editor per tab, made when the tab is first shown: each keeps its own undo history.
    private var editors: [UUID: QueryEditorViewController] = [:]
    private var shown: QueryEditorViewController?
    /// The summary of a table or view, in the editor's place while the transient tab is in front.
    private(set) lazy var summary: TableSummaryViewController = {
        let controller = TableSummaryViewController(model: model.summary, syntax: syntax)
        model.summary.onChange = { [weak controller] in controller?.refresh() }
        return controller
    }()
    weak var summaryDelegate: TableSummaryDelegate? { didSet { summary.delegate = summaryDelegate } }
    /// The rules of the live preview: the settings' limits, with remote previews allowed for
    /// this window once "Allow" was answered.
    var remotePreviewsAllowed = false { didSet { applyPolicy() } }
    var previewPolicy: PreviewPolicy {
        var policy = settings.previewPolicy
        if remotePreviewsAllowed, policy.remotePreviews == .ask { policy.remotePreviews = .on }
        return policy
    }

    func applyPolicy() {
        let policy = previewPolicy, markers = settings.showPreviewMarkers
        model.summary.policy = policy
        for tab in model.tabs where tab.previewPolicy != policy { tab.previewPolicy = policy }
        for editor in editors.values {
            // (Setting the policy previews the statement again under the new rules.)
            if editor.previewPolicy != policy { editor.previewPolicy = policy }
            if editor.showsPreviewMarkers != markers { editor.showsPreviewMarkers = markers }
            applyEditorSettings(to: editor)
        }
    }

    /// The settings of the editor itself (Settings > Format SQL, Editor), for an editor that
    /// is made and for all of them when a setting changes.
    private func applyEditorSettings(to editor: QueryEditorViewController) {
        if editor.autoFormat != settings.autoFormat { editor.autoFormat = settings.autoFormat }
        if editor.formatOnPaste != settings.formatOnPaste { editor.formatOnPaste = settings.formatOnPaste }
        if editor.formatOptions != settings.formatOptions { editor.formatOptions = settings.formatOptions }
        if editor.showsHoverDocumentation != settings.showHoverDocumentation { editor.showsHoverDocumentation = settings.showHoverDocumentation }
        if editor.showsSignatureHelp != settings.showSignatureHelp { editor.showsSignatureHelp = settings.showSignatureHelp }
        if editor.autoClosesPairs != settings.autoClosePairs { editor.autoClosesPairs = settings.autoClosePairs }
    }

    /// The window is still putting back what the last session had (attached databases): every
    /// editor shows what is missing meanwhile as waiting, not as wrong.
    var isRestoringSession = false { didSet { for editor in editors.values where editor.isRestoringSession != isRestoringSession { editor.isRestoringSession = isRestoringSession } } }

    var isLivePreviewEnabled: Bool { didSet { for editor in editors.values { editor.isLivePreviewEnabled = isLivePreviewEnabled } } }

    init(model: DatabaseWindowModel, syntax: SQLSyntax, appSettings: AppSettings, settings: WorkbenchSettings) {
        self.model = model
        self.syntax = syntax
        self.appSettings = appSettings
        self.settings = settings
        isLivePreviewEnabled = settings.livePreview
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView()
        let line = WorkbenchTheme.separator()
        editorContainer.translatesAutoresizingMaskIntoConstraints = false
        strip.delegate = self
        for sub in [strip, line, editorContainer] { root.addSubview(sub) }
        NSLayoutConstraint.activate([
            strip.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            strip.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            strip.heightAnchor.constraint(equalToConstant: QueryTabStripView.height),
            line.topAnchor.constraint(equalTo: strip.bottomAnchor),
            line.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            editorContainer.topAnchor.constraint(equalTo: line.bottomAnchor),
            editorContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            editorContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            editorContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            editorContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 60),
        ])
        view = root
        reloadTabs()
    }

    /// The editor of the selected tab.
    var editor: QueryEditorViewController? { shown }

    func editor(for tab: QueryTabModel) -> QueryEditorViewController {
        if let editor = editors[tab.id] { return editor }
        let editor = QueryEditorViewController(syntax: syntax, settings: appSettings)
        editor.isLivePreviewEnabled = isLivePreviewEnabled
        editor.previewPolicy = previewPolicy
        editor.showsPreviewMarkers = settings.showPreviewMarkers
        applyEditorSettings(to: editor)
        editor.isRestoringSession = isRestoringSession
        editor.resultPaneShowsPreview = tab.paneShowsPreview
        // The delegate before the text (the editor reports what it makes of the text as it is
        // set), and the tab's own state put into the editor is not an edit of the person's:
        // the tab keeps its selection, its part of the statement and what its pane shows.
        let target = tab.savedPreviewTarget
        editors[tab.id] = editor
        fillingEditor = editor
        editor.delegate = self
        editor.text = tab.text
        editor.selectedRange = NSRange(tab.selection)
        // The part of a statement the preview was of, and how far the text was scrolled
        // (kept by the editor until its view is laid out in the window).
        if let info = target?.info(statementAt: { [syntax] offset in syntax.statement(at: offset, in: tab.text)?.index }) { editor.selectPreviewTarget(info) }
        if let position = tab.scrollPosition { editor.scrollPosition = position }
        fillingEditor = nil
        editor.attach(session: tab.session, catalog: model.instance?.catalog)
        editor.completion = model.instance?.completion
        return editor
    }
    /// The editor that is being given its tab's text and state right now.
    private weak var fillingEditor: QueryEditorViewController?

    private func tab(of editor: QueryEditing) -> QueryTabModel? {
        guard let id = editors.first(where: { $0.value === editor })?.key else { return nil }
        return model.tabs.first { $0.id == id }
    }

    /// The tabs, their order, names, running states or the selection changed.
    func reloadTabs() {
        _ = view
        var items = model.tabs.map { QueryTabStripView.Item(title: $0.title, isRunning: $0.isRunning, isInTransaction: $0.isInTransaction) }
        if let object = model.summaryTab { items.append(QueryTabStripView.Item(title: object.name, isRunning: false, isTransient: true)) }
        strip.show(items, selected: model.isSummarySelected ? model.tabs.count : model.selectedIndex)
        // Editors of tabs that are gone.
        let alive = Set(model.tabs.map(\.id))
        for id in editors.keys where !alive.contains(id) {
            let editor = editors.removeValue(forKey: id)
            editor?.attach(session: nil, catalog: nil)
            editor?.completion = nil
            editor?.delegate = nil
        }
        guard let tab = model.selectedTab else { return }
        let editor = editor(for: tab)
        if model.isSummarySelected {
            // The summary in the editor's place: the editor keeps its text, cursor and place, off screen.
            if let old = shown {
                rememberSelection()
                rememberScroll()
                old.view.removeFromSuperview()
                old.removeFromParent()
                shown = nil
            }
            if summary.parent == nil {
                addChild(summary)
                editorContainer.addSubview(summary.view)
                summary.view.pin(to: editorContainer)
            }
            summary.refresh()
            return
        }
        if summary.parent != nil {
            summary.view.removeFromSuperview()
            summary.removeFromParent()
        }
        guard editor !== shown else { return }
        let hadFocus = shown.map { old in view.window?.firstResponder.map { ($0 as? NSView)?.isDescendant(of: old.view) ?? false } ?? false } ?? false
        if let old = shown {
            rememberSelection()
            rememberScroll()
            old.view.removeFromSuperview()
            old.removeFromParent()
        }
        addChild(editor)
        editorContainer.addSubview(editor.view)
        editor.view.pin(to: editorContainer)
        shown = editor
        if hadFocus { editor.focus() }
    }

    /// What the pane under the editor shows changed: the editor's line of crumbs captions the
    /// rows only while they are the live preview.
    func paneChanged(for tab: QueryTabModel) {
        guard let editor = editors[tab.id] else { return }
        let showsPreview = tab.paneShowsPreview
        if editor.resultPaneShowsPreview != showsPreview { editor.resultPaneShowsPreview = showsPreview }
    }

    /// Text into the editor on screen as one step that can be undone: in place of the
    /// selection, or at the cursor (`onOwnLine`: on a line of its own).
    func insert(_ text: String, onOwnLine: Bool = false) {
        guard let editor = shown else { return }
        let range = editor.selectedRange
        let before = range.location > 0 ? (editor.text as NSString).character(at: range.location - 1) : 10
        let needsBreak = onOwnLine && range.length == 0 && before != 10
        editor.insert((needsBreak ? "\n" : "") + text, replacing: nil)
        editor.focus()
    }

    /// The tabs' sessions changed (the database was opened, or handed to the terminal).
    func sessionsChanged() {
        for tab in model.tabs {
            editors[tab.id]?.attach(session: tab.session, catalog: model.instance?.catalog)
            editors[tab.id]?.completion = model.instance?.completion
        }
    }

    /// The catalog has changed (DDL, attach, detach): the editors' names are stale.
    func catalogChanged() {
        for editor in editors.values { editor.catalogDidChange() }
    }

    /// The cursor of the editor on screen goes into its tab, to be kept with the text.
    func rememberSelection() {
        guard let shown, let tab = tab(of: shown) else { return }
        let range = shown.selectedRange
        tab.selection = range.location..<(range.location + range.length)
    }

    /// How far the editor on screen is scrolled goes into its tab as well. True when it moved.
    @discardableResult func rememberScroll() -> Bool {
        guard let shown, shown.view.window != nil, let tab = tab(of: shown) else { return false }
        let position = shown.scrollPosition
        guard (tab.scrollPosition ?? .top) != position else { return false }
        tab.scrollPosition = position
        return true
    }

    // MARK: QueryTabStripDelegate

    func tabStrip(_ strip: QueryTabStripView, select index: Int) {
        if index == model.tabs.count { model.selectSummary() } else { model.select(index) }
    }
    func tabStrip(_ strip: QueryTabStripView, close index: Int) {
        if index == model.tabs.count { model.closeSummary() } else { model.closeTab(at: index) }
    }
    func tabStripKeep(_ strip: QueryTabStripView, index: Int) {
        guard index == model.tabs.count else { return }
        model.keepSummary()
        shown?.focus()
    }
    func tabStrip(_ strip: QueryTabStripView, move source: Int, to destination: Int) { model.moveTab(from: source, to: destination) }
    func tabStrip(_ strip: QueryTabStripView, rename index: Int, to title: String) {
        if model.tabs.indices.contains(index) { model.rename(model.tabs[index], to: title) }
    }
    func tabStripNewTab(_ strip: QueryTabStripView) {
        model.newTab()
        shown?.focus()
    }

    // MARK: QueryEditorDelegate

    func queryEditor(_ editor: QueryEditing, previewDidChange state: PreviewState) {
        guard let tab = tab(of: editor) else {
            if case .result(let handle, _, _) = state { handle.dispose() }
            return
        }
        tab.previewChanged(state)
    }

    func queryEditor(_ editor: QueryEditing, requestsRun statements: [StatementSpan], scope: RunScope) {
        guard let tab = tab(of: editor) else { return }
        delegate?.queryArea(self, run: statements, in: tab)
    }

    func queryEditor(_ editor: QueryEditing, requestsRunPending statements: [StatementSpan]) {
        guard let tab = tab(of: editor) else { return }
        delegate?.queryArea(self, runPending: statements, in: tab)
    }

    func queryEditor(_ editor: QueryEditing, previewTargetDidChange target: PreviewTargetInfo?) {
        guard let tab = tab(of: editor) else { return }
        tab.previewTarget = target
        // (A tab that is being put back: what was kept for it stays kept, and so does what its pane shows.)
        guard editor !== fillingEditor else { return }
        let kept = target.map(PersistedPreviewTarget.init)
        if tab.savedPreviewTarget != kept {
            tab.savedPreviewTarget = kept
            model.scheduleSave()
        }
        // A part was chosen while the pane showed a run's result or a kept one: back to the
        // live preview, which is what the choice is about.
        if !editor.resultPaneShowsPreview, !tab.isRunning {
            tab.showPreview()
            editor.resultPaneShowsPreview = tab.paneShowsPreview
        }
    }

    /// Go to Definition on a table or view of the catalog: the sidebar shows it.
    func queryEditor(_ editor: QueryEditing, requestsRevealOfTable name: String, schema: String, database: String) {
        delegate?.queryArea(self, revealTable: [database, schema, name])
    }

    func queryEditor(_ editor: QueryEditing, previewNoteDidChange note: String?) {
        tab(of: editor)?.editorNote = note
    }

    func queryEditorTextDidChange(_ editor: QueryEditing) {
        guard editor !== fillingEditor, let tab = tab(of: editor) else { return }
        tab.text = editor.text
        let range = editor.selectedRange
        tab.selection = range.location..<(range.location + range.length)
    }
}
