// One database window: the standard modern macOS chrome (a split view with a full-height
// source-list sidebar, a unified toolbar over a full-size content view) around the query tabs
// with their editor, and the results under them. All stock AppKit; see ARCHITECTURE.md, "Look".
//
// The window has two modes, Editor and Terminal. They hand the database file over to each
// other (Workbench.ModeSwitch): in Terminal mode the instance is closed and the existing
// terminal view runs the bundled command line client on the file.
import AppKit
import DuckDBEngine
import LauncherCore
import Workbench

/// What a database window needs from the app around it.
@MainActor
struct WorkbenchEnvironment {
    var engine: Engine
    var appSettings: AppSettings
    var settings: WorkbenchSettings
    /// Says no to everything visible once the app is quitting (`QuitGate`); one for all windows.
    var quitGate = QuitGate()
    /// Asking in plain language (Sources/DuckDB/Ask): the assistant, its models, the documentation.
    var ask = AskServices.forApp
    /// Where the tabs' texts are kept; `nil` keeps nothing.
    var tabStore: TabStore?
    /// The session store the tabs' texts and the windows are in (`tabStore` is backed by it); `nil` in pictures and tests.
    var sessionStore: SessionStore?
    /// How databases are opened (the extension directory is DuckDB's own unless a test says otherwise).
    var instanceOptions: InstanceOptions
    /// The command line client for Terminal mode, and where it starts.
    var clientURL: URL
    var homeDirectory: String
    /// The app's folder under Caches (named after the bundle identifier): the engine keeps its
    /// result stores and what DuckDB spills to disk there (capped, removed on close).
    var cachesDirectory: URL?
    /// Calls back with the environment of the terminal's client as soon as it is known.
    var whenEnvironmentReady: (@escaping ([String: String]) -> Void) -> Void
}

@MainActor
final class DatabaseWindowController: NSObject, NSWindowDelegate, NSToolbarDelegate, NSMenuItemValidation,
                                      SidebarDelegate, QueryAreaDelegate, ResultsViewDelegate, TableSummaryDelegate {
    static let tabbingIdentifier = "DuckDBDatabase"
    private static let frameName = "DatabaseWindow"
    private static let editorHeightKey = "DatabaseWindowEditorHeight"

    let window: NSWindow
    let model: DatabaseWindowModel
    let sidebar: SidebarViewController
    let queryArea: QueryAreaViewController
    let results = ResultsViewController()
    private let environment: WorkbenchEnvironment
    private let splitController = WindowSplitViewController()
    private let contentSplit = NSSplitViewController()
    private let modeContainer = ModeContainerViewController()
    /// The editor's side of the window: the SQL editor and, over it, the conversation (Ask/AskWindowSupport.swift).
    private(set) var surfaces: SurfaceContainerViewController!
    private var sidebarItem: NSSplitViewItem!
    private(set) var machine: ModeMachine
    private(set) var terminal: TerminalWindowController?
    private var closed = false
    private var sidebarWidthPending = false
    private var sidebarWasCollapsed = false
    /// The chrome that is up (`WindowChrome`): that of the mode whose views are on screen.
    private var chromeMode: WindowMode?
    /// (An identifier of its own for every window: toolbars that share one are kept alike by AppKit, item for item, and
    /// a window that asks has other items than one with the SQL editor up. Nothing is saved under it: the toolbar
    /// cannot be customised and does not autosave.)
    private let toolbar = NSToolbar(identifier: "DatabaseWindowToolbar-\(UUID().uuidString)")
    private var switchAccessory: NSTitlebarAccessoryViewController?
    /// What the terminal calls its window, while this window is in Terminal mode.
    private var terminalTitle: String?
    private var closeConfirmed = false

    // Session restoration (WindowRestoration.swift).
    /// The window's identity in the session store, and which database it is on.
    let stateID: UUID
    var reference: DatabaseReference
    let workspaceKey: String
    /// The name of the result store when it is not the database file's own.
    private(set) var resultStoreName: String?
    /// The frame outside of full screen, as last seen.
    var normalFrame: NSRect?
    var restoredSidebarWidth: CGFloat?
    /// Whether the sidebar is there, and who said so (`SidebarVisibility`): hidden while the
    /// catalog has nothing to show, until the person shows or hides it by hand.
    var sidebarRule = SidebarVisibility()
    /// The rule is sliding the sidebar in or out: what moves meanwhile is not the person's doing.
    private var isApplyingSidebarRule = false
    var restoredEditorHeight: CGFloat?
    /// The editor's height is nobody's choice yet (not restored, not remembered from a divider that was dragged):
    /// it is its share of the window, taken when the results area opens. (Taken when the window is made, it was
    /// the share of a height the window does not keep: its toolbar has not taken its room then.)
    private var editorHeightIsItsShare = false
    private func editorShare(of height: CGFloat) -> CGFloat { max(150, height * 0.36) }
    /// The scratch database's tables were in memory in the last session: said once.
    var showsLostTables = false
    var restoredPreamble: String?
    var windowHadTables = false
    var scratchFileIsGone = false
    var scrolledTabs: Set<UUID> = []
    /// What closing the window means for its state: decided in the sheet, or without one.
    var closeChoice = SessionSnapshot.CloseChoice.discard
    var closeSheet: NSAlert?
    /// The query tabs with their editor, the window's notice line and the strip of a run under them.
    let editorPane: EditorPaneViewController
    var noticeBar: WindowNoticeBar { editorPane.notice }
    /// The results under the editor: not there for a tab in which nothing has produced a result yet.
    private var resultsItem: NSSplitViewItem!
    private var isAnimatingResultsArea = false
    /// The frame, a divider, the mode or the database changed.
    var onStateChange: ((DatabaseWindowController, SessionStore.Urgency) -> Void)?
    /// False when another window has this file (Locate…).
    var canRelocate: ((DatabaseWindowController, URL) -> Bool)?
    var onSavedAs: ((DatabaseWindowController, URL) -> Void)?
    /// The window's database was opened, closed or handed to the Terminal.
    var onInstanceChange: ((DatabaseWindowController) -> Void)?
    /// "Open…" on the start page of the conversation: the app's one Open panel (WorkbenchCoordinator.openFiles).
    var onOpenFiles: (() -> Void)?
    var environmentSettings: WorkbenchSettings { environment.settings }
    var isClosedForState: Bool { closed }
    var targetModeForState: WindowMode { targetMode }
    func showCatalogForState() { showCatalog() }
    /// For checks: the sidebar goes out of sight as it does by the rule, not by the person's hand.
    func collapseSidebarForChecks() {
        sidebarItem.isCollapsed = true
        sidebarRule = SidebarVisibility(isCollapsed: true, userDecided: sidebarRule.userDecided)
    }
    var sidebarIsCollapsedForState: Bool { chromeMode == .terminal ? sidebarWasCollapsed : sidebarItem.isCollapsed }
    var sidebarWidth: CGFloat? { sidebarItem.isCollapsed ? restoredSidebarWidth : sidebar.view.frame.width }
    /// (As it was when the results area was last there, while the tab in front has none.)
    var editorHeight: CGFloat? {
        machine.mode == .editor && editorPane.isViewLoaded && editorPane.view.frame.height > 0 && !resultsItem.isCollapsed && !isAnimatingResultsArea ? editorPane.view.frame.height
            : editorHeightIsItsShare ? nil : restoredEditorHeight
    }
    var gate: QuitGate { environment.quitGate }

    /// The app is quitting: the window is gone from the screen at once, with whatever sheet
    /// was on it (none of the sheet's actions run), and from here on nothing of it reacts to
    /// its model any more. What it has to keep was written before this is called.
    func vanishForQuit() {
        guard !closed, !vanished else { return }
        vanished = true
        if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .abort) }
        window.orderOut(nil)
        model.onTabsChange = nil
        model.onTabChange = nil
        model.onCatalogChange = nil
        model.onPhaseChange = nil
        model.onRestoreChange = nil
        model.onStatementFinished = nil
        catalogTimer?.invalidate()
        catalogTimer = nil
        if let settingsObserver { NotificationCenter.default.removeObserver(settingsObserver) }
        settingsObserver = nil
        NotificationCenter.default.removeObserver(self, name: NSSplitView.didResizeSubviewsNotification, object: nil)
        extensionWatcher.onChange = nil
        // The terminal's client ends without the window going back to the editor for it.
        terminal?.onClose = nil
        terminal?.onTitleChange = nil
    }
    private(set) var vanished = false

    /// The close that was asked about goes ahead.
    func confirmClose() {
        closeConfirmed = true
        window.close()
    }
    private var isLivePreviewEnabled: Bool
    private lazy var livePreviewSetting = FollowedSetting(environment.settings.livePreview)
    private lazy var explorerSetting = FollowedSetting(environment.settings.showColumnExplorer)
    private var settingsObserver: NSObjectProtocol?
    let extensionWatcher: ExtensionChangeWatching = EngineExtensionWatcher()
    /// Called once, when the window has closed.
    var onClose: ((DatabaseWindowController) -> Void)?
    /// The "+" of the window's tab bar.
    var onNewWindowTab: ((DatabaseWindowController) -> Void)?
    /// "Show Extensions" (the toolbar, the notice, an error's button): the name is the extension to install, if any.
    var onShowExtensions: ((DatabaseWindowController, String?) -> Void)?

    // Toolbar items that change with the state.
    // The switch between the modes: in the toolbar in Editor mode, in the title bar in Terminal mode.
    private let modeControl = DatabaseWindowController.makeModeSwitch(.regular)
    private let titleBarModeControl = DatabaseWindowController.makeModeSwitch(.small)
    private var runItem: NSToolbarItem?
    private var liveItem: NSToolbarItem?
    private var explorerItem: NSToolbarItem?
    private var extensionsItem: NSToolbarItem?

    /// - Parameter state: the window as the session store has it (a window that comes back,
    ///   or a new one the coordinator has given an identity); `nil` for pictures and tests,
    ///   which get a window on `location` that nobody keeps.
    /// - Parameter restoring: the window is one of an earlier session (it is shown as it was left).
    init(environment: WorkbenchEnvironment, location: DatabaseLocation, readOnly: Bool, mode: WindowMode, neighbour: NSWindow?, state: WindowState? = nil, restoring: Bool = false) {
        self.environment = environment
        var options = environment.instanceOptions
        options.readOnly = readOnly
        options.autoinstallExtensions = environment.settings.autoinstallExtensions
        let reference = state?.database ?? (location.fileURL.map { .file($0, readOnly: readOnly) } ?? DatabaseReference(kind: .memory))
        self.reference = reference
        // A window that was left in Terminal mode on a file that is gone meanwhile has nothing
        // to start a terminal on: it comes back in the editor, which says so and offers Locate.
        var mode = mode
        if restoring, mode == .terminal, reference.kind == .file, let path = reference.path, !FileManager.default.fileExists(atPath: path) { mode = .editor }
        stateID = state?.id ?? UUID()
        model = DatabaseWindowModel(engine: environment.engine, location: location, options: options, store: environment.tabStore, key: state?.workspace)
        workspaceKey = state?.workspace ?? model.workspaceKey ?? SessionSnapshot.scratchKey()
        // (The session store coalesces what is written; the model only has to pass it on.)
        if environment.sessionStore != nil { model.saveDelay = 0.1 }
        if reference.isScratch { model.scratchNumber = reference.scratchNumber }
        // Results of runs are kept between launches, in the engine's store for this database
        // file; a scratch window's in a store named after its workspace (so the rows of its
        // kept results come back even when its tables, in memory, do not), unless that is switched off.
        resultStoreName = state?.resultStore ?? (reference.isScratch || location.fileURL == nil ? workspaceKey : nil)
        if environment.settings.keepResultsBetweenLaunches, environment.tabStore != nil {
            model.setResultStoreKey(resultStoreName.map { .named($0) } ?? .database)
            model.makeResultPersistence = { InstanceResultPersistence($0) }
        }
        sidebar = SidebarViewController(syntax: environment.engine.syntax)
        queryArea = QueryAreaViewController(model: model, syntax: environment.engine.syntax, appSettings: environment.appSettings, settings: environment.settings)
        editorPane = EditorPaneViewController(queryArea: queryArea)
        machine = ModeMachine(mode)
        isLivePreviewEnabled = environment.settings.livePreview
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()
        // The way of the keyboard from one part of the window to the next (Tab; Control-Tab out of a text) follows
        // what the window shows: the editor, the results and the conversation come and go long after the window
        // was made, and the way that was laid out then knew none of them.
        window.autorecalculatesKeyViewLoop = true

        // The split views: sidebar | (query tabs over results).
        sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.minimumThickness = 190
        sidebarItem.maximumThickness = 460
        sidebarItem.canCollapse = true
        splitController.addSplitViewItem(sidebarItem)
        let contentItem = NSSplitViewItem(viewController: modeContainer)
        contentItem.minimumThickness = 420
        splitController.addSplitViewItem(contentItem)
        splitController.splitView.autosaveName = "DatabaseWindowSidebar"
        if UserDefaults.standard.object(forKey: "NSSplitView Subview Frames DatabaseWindowSidebar") == nil { sidebarWidthPending = true }

        contentSplit.splitView.isVertical = false
        contentSplit.splitView.dividerStyle = .thin
        let queryItem = NSSplitViewItem(viewController: editorPane)
        queryItem.minimumThickness = 110
        queryItem.holdingPriority = NSLayoutConstraint.Priority(260)       // the editor keeps its height when the window is resized
        resultsItem = NSSplitViewItem(viewController: results)
        resultsItem.minimumThickness = 150
        editorPane.progressStrip.onCancel = { [weak self] in self?.cancelRun(nil) }
        contentSplit.addSplitViewItem(queryItem)
        contentSplit.addSplitViewItem(resultsItem)
        surfaces = SurfaceContainerViewController(editor: contentSplit, model: model, services: environment.ask, syntax: environment.engine.syntax)
        surfaces.showInitial(saved: state?.surface)
        surfaces.onChange = { [weak self] in self?.updateChrome(); self?.stateChanged(.now) }
        wireSurfaces()
        modeContainer.show(editor: surfaces)

        window.contentViewController = splitController
        window.setContentSize(NSSize(width: 1180, height: 760))
        window.minSize = NSSize(width: 720, height: 420)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingIdentifier = Self.tabbingIdentifier
        window.titlebarSeparatorStyle = .automatic
        window.toolbarStyle = .unified
        window.delegate = self
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        for control in [modeControl, titleBarModeControl] {
            surfaces.configure(control)
            control.target = self
            control.action = #selector(modeChosen(_:))
        }
        if let state { apply(state) }
        if state?.frame != nil {
            // (Where it was in the last session.)
        } else if let neighbour {
            window.setFrame(neighbour.frame, display: false)
            window.setFrameTopLeftPoint(window.cascadeTopLeft(from: NSPoint(x: neighbour.frame.minX, y: neighbour.frame.maxY)))
        } else if !window.setFrameUsingName(Self.frameName) {
            window.center()
        }
        if let state { sidebarRule = SidebarVisibility(restoring: state, expectsContent: SidebarVisibility.expectsContent(state, attachments: environment.settings.reattachDatabases ? model.savedAttachments.count : 0)) }
        // The window appears as it will stay: the dividers, the sidebar and the mode are in
        // place before it is on screen (laid out here, as the editor's window; then the
        // terminal's chrome, when that is the mode).
        applyChrome(for: .editor)
        layOutBeforeShowing()
        if mode == .terminal {
            applyChrome(for: .terminal)
            // (DuckDB's background until the terminal's view is there, not the editor for a moment.)
            modeContainer.show(terminal: NSView(), banner: nil, appearance: window.effectiveAppearance)
        }
        splitController.onToggle = { [weak self] collapsed in
            guard let self else { return }
            self.sidebarRule.userChose(collapsed: collapsed)
            // (Shown again: the views of files that came while it was away are opened in it now.)
            if !collapsed, self.model.phase == .open, self.model.catalogIsKnown, !self.model.fileViewsReveal.isDone { self.showCatalog() }
            self.stateChanged(.now)
        }

        sidebar.delegate = self
        if let open = model.sidebarExpanded { sidebar.restoreState(expanded: open, selection: model.sidebarSelection) }
        queryArea.delegate = self
        queryArea.summaryDelegate = self
        model.summary.policy = queryArea.previewPolicy
        results.delegate = self
        results.isExplorerWanted = environment.settings.showColumnExplorer
        _ = (livePreviewSetting, explorerSetting)      // (as the settings are now)
        results.source = { [weak self] in self?.paneState() ?? (ResultPaneState(body: .empty), nil, nil) }
        results.history = { [weak self] in self?.model.selectedTab?.history }
        results.onShowExtensions = { [weak self] in
            guard let self else { return }
            self.onShowExtensions?(self, nil)
        }
        wireModel()
        extensionWatcher.onChange = { [weak self] change in self?.results.announce(change) }
        // (From whichever object over the same store: the Settings window has its own.)
        settingsObserver = NotificationCenter.default.addObserver(forName: WorkbenchSettings.didChange, object: nil, queue: .main) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self, self.environment.settings.isChanged(by: notification) else { return }
                // Live Preview and the Column Explorer were switched in Settings: this window follows (its own switches stand otherwise).
                if let live = self.livePreviewSetting.changed(to: self.environment.settings.livePreview), live != self.isLivePreviewEnabled {
                    self.isLivePreviewEnabled = live
                    self.queryArea.isLivePreviewEnabled = live
                }
                if let explorer = self.explorerSetting.changed(to: self.environment.settings.showColumnExplorer), explorer != self.results.isExplorerWanted {
                    self.results.isExplorerWanted = explorer
                }
                self.updateChrome()
            }
        }
        updateChrome()
        // The sidebar keeps itself current: every two seconds the engine is asked for the
        // catalog's fingerprint (cheap), and the catalog is read again only when it differs.
        catalogTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.closed, self.window.isVisible, self.window.occlusionState.contains(.visible), self.machine.mode == .editor else { return }
                self.model.checkCatalog()
            }
        }
    }

    private var catalogTimer: Timer?

    /// Once the views have their sizes, before the window is shown: a sidebar wide enough
    /// for column names with their types (or as wide as it was), there or not as the rule
    /// says, and an editor of about a third of the height (or as high as it was).
    private func layOutBeforeShowing() {
        let columns = splitController.splitView, rows = contentSplit.splitView
        // The divider between query and results is remembered by the system for new windows.
        let remembered = (UserDefaults.standard.object(forKey: Self.editorHeightKey) as? Double).flatMap { $0 >= 110 ? CGFloat($0) : nil }
        window.layoutIfNeeded()
        // The width first, with the sidebar there: it is the width it has when it is shown later.
        sidebarItem.isCollapsed = false
        columns.layoutSubtreeIfNeeded()
        if let width = restoredSidebarWidth { columns.setPosition(width, ofDividerAt: 0) }
        else if sidebarWidthPending || sidebar.view.frame.width < sidebarItem.minimumThickness { columns.setPosition(264, ofDividerAt: 0) }
        columns.layoutSubtreeIfNeeded()
        // (Kept while the sidebar is away: as wide as this when it comes, now or after a relaunch.)
        restoredSidebarWidth = sidebar.view.frame.width
        sidebarItem.isCollapsed = sidebarRule.isCollapsed
        columns.layoutSubtreeIfNeeded()
        rows.layoutSubtreeIfNeeded()
        // As high as it was; in a new window as high as the divider was last left; the first
        // time about a third of the height. (Kept by the app, not by the split view's own
        // memory: that would remember the editor of a tab without results, at full height.)
        editorHeightIsItsShare = restoredEditorHeight == nil && remembered == nil
        let height = restoredEditorHeight ?? remembered ?? editorShare(of: rows.bounds.height)
        rows.setPosition(min(height, max(queryItemMinimum, rows.bounds.height - resultsItem.minimumThickness - rows.dividerThickness)), ofDividerAt: 0)
        rows.layoutSubtreeIfNeeded()
        restoredEditorHeight = editorPane.view.frame.height
        // A tab in which nothing has produced a result is its editor alone.
        resultsItem.isCollapsed = !wantsResultsArea
        rows.layoutSubtreeIfNeeded()
        // From here on a divider that moves is something to keep.
        for split in [columns, rows] {
            NotificationCenter.default.addObserver(self, selector: #selector(dividerMoved(_:)), name: NSSplitView.didResizeSubviewsNotification, object: split)
        }
        // (The editor's text is laid out with the window's first display: its scroll position then.)
        modeContainer.onFirstLayout = { [weak self] in self?.restoreEditorScroll() }
    }

    @objc private func dividerMoved(_ notification: Notification) {
        // The sidebar's divider under the mouse: the person has made the sidebar theirs
        // (as wide as they want it, or dragged shut), and the rule leaves it alone from now on.
        if notification.object as? NSSplitView === splitController.splitView, chromeMode == .editor, !isApplyingSidebarRule, !machine.isSwitching,
           notification.userInfo?["NSSplitViewDividerIndex"] != nil, let event = NSApp.currentEvent, event.type == .leftMouseDragged || event.type == .leftMouseUp,
           event.window === window {
            sidebarRule.userChose(collapsed: sidebarItem.isCollapsed)
            if !sidebarItem.isCollapsed, model.phase == .open, model.catalogIsKnown, !model.fileViewsReveal.isDone { showCatalog() }
        }
        if notification.object as? NSSplitView === contentSplit.splitView, machine.mode == .editor, !resultsItem.isCollapsed, !isAnimatingResultsArea, editorPane.view.frame.height > 0 {
            restoredEditorHeight = editorPane.view.frame.height
            editorHeightIsItsShare = false
            // (Dragged by hand: the height the next new window begins with.)
            if notification.userInfo?["NSSplitViewDividerIndex"] != nil, let event = NSApp.currentEvent, event.type == .leftMouseDragged || event.type == .leftMouseUp, event.window === window {
                UserDefaults.standard.set(Double(editorPane.view.frame.height), forKey: Self.editorHeightKey)
            }
        }
        if notification.object as? NSSplitView === splitController.splitView, chromeMode == .editor, !sidebarItem.isCollapsed, !isApplyingSidebarRule,
           sidebar.view.frame.width >= sidebarItem.minimumThickness {
            restoredSidebarWidth = sidebar.view.frame.width
        }
        stateChanged()
    }

    /// Whether the results area is there: for the tab in front when something has produced
    /// a result or a message in it; and whenever the database itself has something to say
    /// (it could not be opened).
    private var wantsResultsArea: Bool {
        if case .failed = model.phase { return true }
        // (The summary of a table has the whole height: it has its own rows.)
        if model.isSummarySelected { return false }
        return model.selectedTab?.resultsArea.isShown ?? false
    }

    var resultsAreaIsShown: Bool { !resultsItem.isCollapsed }
    private let queryItemMinimum: CGFloat = 110

    /// The results area comes or goes with what the tab in front has. Animated when it is
    /// the tab's first result that brings it; not when another tab comes to the front, and
    /// not for a window that is being put back.
    private func syncResultsArea(animated: Bool) {
        let collapsed = !wantsResultsArea
        showRunStrip()
        guard resultsItem.isCollapsed != collapsed else { return }
        updateChrome()
        // (It comes back as high as it was: the editor has the height it had beside it.)
        let rows = contentSplit.splitView
        let editorHeight = (editorHeightIsItsShare ? editorShare(of: rows.bounds.height) : restoredEditorHeight).map { min($0, max(queryItemMinimum, rows.bounds.height - resultsItem.minimumThickness - rows.dividerThickness)) }
        guard animated, window.isVisible, !vanished, machine.mode == .editor else {
            isAnimatingResultsArea = true
            resultsItem.isCollapsed = collapsed
            if !collapsed, let editorHeight { rows.layoutSubtreeIfNeeded(); rows.setPosition(editorHeight, ofDividerAt: 0); rows.layoutSubtreeIfNeeded() }
            isAnimatingResultsArea = false
            if !collapsed { revealCaret() }
            return
        }
        isAnimatingResultsArea = true
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.18
            context.allowsImplicitAnimation = true
            resultsItem.isCollapsed = collapsed
            if !collapsed, let editorHeight { rows.layoutSubtreeIfNeeded(); rows.setPosition(editorHeight, ofDividerAt: 0) }
            rows.layoutSubtreeIfNeeded()
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isAnimatingResultsArea = false
                // The editor kept its top; the line the cursor is on is not left under the divider.
                if !collapsed { self.revealCaret() }
                self.stateChanged()
            }
        })
    }

    private func revealCaret() {
        guard let editor = queryArea.editor else { return }
        editor.view.layoutSubtreeIfNeeded()
        editor.revealCaret()
    }

    /// A run in flight under a tab without a results area: the slim strip at the editor's
    /// bottom edge (how long, how far, Cancel). The area itself opens when the result is there.
    private func showRunStrip() {
        guard let tab = model.selectedTab, tab.isRunning, !wantsResultsArea, machine.mode == .editor else {
            editorPane.progressStrip.show(nil)
            return
        }
        let progress = tab.progress ?? .starting
        let which = tab.runTotal > 1 ? "Running statement \(min(tab.runs.count, tab.runTotal)) of \(tab.runTotal)" : "Running"
        editorPane.progressStrip.show(progress, text: which)
    }

    /// The catalog was read, or what waits in the sidebar changed: the sidebar comes when
    /// there is something to show for the first time and goes when there is nothing again,
    /// with the standard animation, unless the person has shown or hidden it by hand.
    private func applySidebarRule() {
        guard !closed, !vanished, model.phase == .open, model.catalogIsKnown else { return }
        let change = sidebarRule.contentChanged(model.hasSidebarContent)
        guard change != .none else { return }
        let collapsed = change == .hide
        guard chromeMode == .editor else {
            // (Behind the terminal: it is there, or not, when the editor comes back.)
            sidebarWasCollapsed = collapsed
            return
        }
        guard sidebarItem.isCollapsed != collapsed else { return }
        isApplyingSidebarRule = true
        NSAnimationContext.runAnimationGroup({ _ in
            sidebarItem.animator().isCollapsed = collapsed
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isApplyingSidebarRule = false
                // (Shown or hidden by hand while it slid: what the person chose is what stays.)
                if self.chromeMode == .editor, self.sidebarItem.isCollapsed != self.sidebarRule.isCollapsed { self.sidebarItem.isCollapsed = self.sidebarRule.isCollapsed }
                self.stateChanged(.now)
            }
        })
    }

    private func wireModel() {
        model.onTabsChange = { [weak self] in
            guard let self else { return }
            self.showCatalog()          // each tab's session has its own current database
            self.queryArea.reloadTabs()
            self.restoreEditorScroll()
            self.results.reload()
            self.syncResultsArea(animated: false)
            self.updateChrome()
        }
        model.onTabChange = { [weak self] tab, change in self?.tabChanged(tab, change) }
        model.onStatementFinished = { [weak self] tab, statement, succeeded in
            self?.queryArea.editor(for: tab).noteExecuted([statement], succeeded: succeeded)
        }
        model.onCatalogChange = { [weak self] in
            guard let self else { return }
            self.stateChanged()         // whether the database has tables is part of what is kept
            self.showCatalog()
            self.applySidebarRule()
            self.queryArea.catalogChanged()
        }
        model.reattachesDatabases = environment.settings.reattachDatabases
        model.onRestoreChange = { [weak self] in
            guard let self else { return }
            self.sidebar.showRestore(self.model.restorePhase, notices: self.model.restoreNotices, remote: self.model.remoteConsentNeeded)
            self.queryArea.isRestoringSession = self.model.restorePhase == .restoring
            self.applySidebarRule()
        }
        model.onPhaseChange = { [weak self] in
            guard let self else { return }
            self.queryArea.sessionsChanged()
            self.extensionWatcher.attach(self.model.instance)
            self.onInstanceChange?(self)
            self.results.reload()
            self.syncResultsArea(animated: false)
            self.updateChrome()
        }
    }

    private func tabChanged(_ tab: QueryTabModel, _ change: QueryTabModel.Change) {
        let isSelected = tab === model.selectedTab
        switch change {
        case .namespace:
            if isSelected { showCatalog(); updateChrome() }
        case .title:
            queryArea.reloadTabs()
        case .text, .view:
            break
        case .area:
            if isSelected { syncResultsArea(animated: true) }
        case .results:
            queryArea.paneChanged(for: tab)
            if isSelected { results.reload() }
            if !tab.isRunning, tab.shown == .preview {
                extensionWatcher.statementFinished(explicit: false)
                model.refreshCatalogQuietly()
            }
        case .progress:
            if isSelected { results.reloadProgress(); showRunStrip() }
        case .running:
            queryArea.reloadTabs()
            let editor = queryArea.editor(for: tab)
            editor.isRunInFlight = tab.isRunning
            if !tab.isRunning {
                // The statement that failed is marked in the editor.
                if let last = tab.runs.last, case .failed(let error) = last.outcome {
                    editor.showRunError(error.shifted(by: last.statement.range.lowerBound), in: last.statement)
                }
                extensionWatcher.statementFinished(explicit: true)
            } else {
                editor.showRunError(nil, in: nil)
            }
            queryArea.paneChanged(for: tab)
            if isSelected {
                results.reload()
                showRunStrip()
                updateChrome()
            }
        }
    }

    /// What the results area shows: the selected tab's state, or how the database is doing.
    private func paneState() -> (state: ResultPaneState, progress: RunProgressState?, pipelines: [PipelineProgress]?) {
        switch model.phase {
        case .failed(let message):
            var presentation = ErrorPresentation(SQLError(kind: .io, type: "", message: message), statement: nil)
            presentation.title = "The database could not be opened"
            presentation.kind = model.location.fileURL?.path ?? model.title
            return (ResultPaneState(body: .error(presentation)), nil, nil)
        case .opening:
            var state = ResultPaneState(body: .empty)
            state.status = "Opening \(model.title)…"
            return (state, nil, nil)
        case .open, .closed, .suspended:
            guard let tab = model.selectedTab else { return (ResultPaneState(body: .empty), nil, nil) }
            return (tab.paneState(), tab.progress, tab.pipelines)
        }
    }

    /// The sidebar shows the catalog with the selected tab's database and schema in front.
    private func showCatalog() {
        // (The first view of a conversation's files: its database is opened in the list, once for the window.)
        // (Not while the person has put the sidebar away: then when it is shown again.)
        sidebar.show(model.catalog, current: model.selectedTab?.current, opening: model.fileViewsToOpen(sidebarHiddenByHand: sidebarRule.userDecided && sidebarRule.isCollapsed))
    }

    // MARK: showing and opening

    func show() {
        window.makeKeyAndOrderFront(nil)
        queryArea.editor?.focus()
        surfaces.focus()
    }

    /// Opens the database for the mode the window starts in. In Terminal mode the client gets
    /// the file and no instance is opened. Throws what `Engine.open` throws.
    func start() async throws {
        updateChrome()
        switch machine.mode {
        case .editor:
            try await model.open()
            showCatalog()
            if let state = model.instance?.resultStoreState, let note = OpenPlan.noteForResults(state, saidBefore: Self.saidResultsAreInMemory) {
                Self.saidResultsAreInMemory = true
                showSessionNotice(note)
            }
        case .terminal:
            applyChrome(for: .terminal)
            startTerminal()
        }
        updateChrome()
    }
    /// Said by one window of a launch, not by every one.
    private static var saidResultsAreInMemory = false

    /// Tries once more after the database could not be opened (read-only this time, maybe).
    func reopen(readOnly: Bool? = nil) async throws {
        try await model.open(readOnly: readOnly)
        updateChrome()
    }

    // MARK: the chrome

    private static func makeModeSwitch(_ size: NSControl.ControlSize) -> NSSegmentedControl {
        let images = WindowMode.allCases.map { WorkbenchTheme.symbol(WindowChrome.switchSymbol(for: $0), $0.title, size: size == .small ? 11 : 13) }
        let control = NSSegmentedControl(images: images, trackingMode: .selectOne, target: nil, action: nil)
        control.controlSize = size
        control.segmentDistribution = .fillEqually
        control.setAccessibilityLabel("Window mode")
        for (index, mode) in WindowMode.allCases.enumerated() {
            control.setToolTip(mode == .editor ? "Editor: queries with their results (⌘1)" : "Terminal: the DuckDB command line client (⌘2)", forSegment: index)
            control.setWidth(size == .small ? 30 : 36, forSegment: index)
        }
        return control
    }

    /// Puts up what is around the content in `mode` (`WindowChrome`). The window keeps its
    /// frame: going to the terminal and back neither resizes nor moves it.
    private func applyChrome(for mode: WindowMode) {
        guard mode != chromeMode, chromeMode == nil || gate.allows("chrome") else { return }
        let before = chromeMode.map(WindowChrome.chrome(for:))
        chromeMode = mode
        let chrome = WindowChrome.chrome(for: mode)
        let frame = window.frame
        if !chrome.allowsSidebar {
            if before?.allowsSidebar == true { sidebarWasCollapsed = sidebarItem.isCollapsed }
            sidebarItem.isCollapsed = true
        } else if before != nil {
            sidebarItem.isCollapsed = sidebarWasCollapsed
        }
        splitController.allowsSidebar = chrome.allowsSidebar
        if chrome.contentUnderTitleBar { window.styleMask.insert(.fullSizeContentView) } else { window.styleMask.remove(.fullSizeContentView) }
        if chrome.hasToolbar {
            if window.toolbar !== toolbar { window.toolbar = toolbar }
            window.toolbarStyle = .unified
        } else {
            window.toolbar = nil
            window.toolbarStyle = .automatic
        }
        if chrome.hasTitleBarSwitch, switchAccessory == nil {
            let accessory = NSTitlebarAccessoryViewController()
            accessory.layoutAttribute = .trailing
            let size = titleBarModeControl.fittingSize
            let holder = NSView(frame: NSRect(x: 0, y: 0, width: size.width + 8, height: size.height))
            titleBarModeControl.translatesAutoresizingMaskIntoConstraints = false
            holder.addSubview(titleBarModeControl)
            NSLayoutConstraint.activate([
                titleBarModeControl.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
                titleBarModeControl.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
            ])
            accessory.view = holder
            window.addTitlebarAccessoryViewController(accessory)
            switchAccessory = accessory
        } else if !chrome.hasTitleBarSwitch, let accessory = switchAccessory {
            accessory.removeFromParent()
            switchAccessory = nil
        }
        // The terminal window's colour is DuckDB's background (also behind its title bar).
        window.backgroundColor = chrome.title == .terminal
            ? NSColor(name: nil) { WorkbenchTheme.color(DuckDBColors.scheme(dark: WorkbenchTheme.isDark($0)).background) }
            : .windowBackgroundColor
        if window.frame != frame { window.setFrame(frame, display: true) }
    }

    /// For checks and pictures: what is up right now.
    var chromeState: (toolbar: Bool, titleBarSwitch: Bool, sidebarCollapsed: Bool, contentUnderTitleBar: Bool, titleBarHeight: CGFloat) {
        (window.toolbar != nil, switchAccessory != nil, sidebarItem.isCollapsed, window.styleMask.contains(.fullSizeContentView),
         window.frame.height - window.contentLayoutRect.height)
    }

    private func updateChrome() {
        guard !vanished else { return }
        queryArea.applyPolicy()
        if model.resultBudget.limit != environment.settings.resultCacheLimit { model.resultBudget.limit = environment.settings.resultCacheLimit }
        model.reattachesDatabases = environment.settings.reattachDatabases
        if chromeMode.map(WindowChrome.chrome(for:))?.title == .terminal {
            window.title = terminalTitle ?? TabTitle.base(database: nil)
            window.subtitle = ""
        } else {
            window.title = model.title
            window.subtitle = model.subtitle(homeDirectory: environment.homeDirectory) + (model.usingNote.map { " — \($0)" } ?? "")
        }
        syncToolbar()
        titleBarModeControl.selectedSegment = surfaces.segment(for: machine.isSwitching ? targetMode : machine.mode)
        titleBarModeControl.isEnabled = !machine.isSwitching
        window.tab.title = model.title
        window.tab.toolTip = reference.isScratch ? model.subtitle(homeDirectory: environment.homeDirectory) : (model.location.fileURL?.path ?? model.title)
        window.representedURL = reference.isScratch ? nil : model.location.fileURL
        let inEditor = machine.mode == .editor && !machine.isSwitching && surfaces.surface == .sql
        let isOpen = model.phase == .open
        modeControl.selectedSegment = surfaces.segment(for: machine.isSwitching ? targetMode : machine.mode)
        modeControl.isEnabled = !machine.isSwitching
        let running = model.selectedTab?.isRunning ?? false
        results.pinsExceedBudget = model.resultBudget.pinsExceedLimit
        if let runItem {
            runItem.image = WorkbenchTheme.symbol(running ? "stop.fill" : "play.fill", running ? "Cancel" : "Run")
            runItem.label = running ? "Cancel" : "Run"
            runItem.toolTip = running ? "Cancel the running statement (⌘.)" : "Run the statement under the cursor, or the selection (⌘↩)"
            runItem.isEnabled = inEditor && isOpen && !model.isSummarySelected       // (a summary in front has nothing to run)
        }
        if let liveItem {
            liveItem.image = WorkbenchTheme.symbol(isLivePreviewEnabled ? "bolt.fill" : "bolt.slash", "Live Preview")
            liveItem.toolTip = isLivePreviewEnabled ? "Live Preview is on: queries are previewed as you type" : "Live Preview is off: queries run with ⌘↩ only"
            liveItem.isEnabled = inEditor
        }
        if let explorerItem {
            explorerItem.isEnabled = inEditor && resultsAreaIsShown
            explorerItem.toolTip = results.isExplorerWanted ? "Hide the Column Explorer (⌘I)" : "Show the Column Explorer (⌘I)"
        }
        extensionsItem?.isEnabled = inEditor && isOpen
    }

    private var targetMode: WindowMode {
        if case .switching(_, let to) = machine.state { return to }
        return machine.mode
    }

    private enum Item {
        static let mode = NSToolbarItem.Identifier(ToolbarItems.mode)
        static let run = NSToolbarItem.Identifier(ToolbarItems.run)
        static let live = NSToolbarItem.Identifier(ToolbarItems.livePreview)
        static let explorer = NSToolbarItem.Identifier(ToolbarItems.columnExplorer)
        static let extensions = NSToolbarItem.Identifier("extensions")
    }

    private static func identifier(_ name: String) -> NSToolbarItem.Identifier {
        switch name {
        case ToolbarItems.sidebar: return .toggleSidebar
        case ToolbarItems.sidebarSeparator: return .sidebarTrackingSeparator
        case ToolbarItems.flexibleSpace: return .flexibleSpace
        case ToolbarItems.space: return .space
        default: return NSToolbarItem.Identifier(name)
        }
    }

    /// The items of the mode the window is in (or is switching to); see `ToolbarItems`.
    private var wantedToolbarItems: [NSToolbarItem.Identifier] {
        ToolbarItems.identifiers(for: .editor, asking: surfaces.hasAsk && surfaces.surface == .ask).map(Self.identifier)
    }

    /// For checks and pictures: where the mode switch is in the window, and whether Run, Live Preview and the Column Explorer can be used.
    var modeSwitchFrameForShots: NSRect { modeControl.convert(modeControl.bounds, to: nil) }
    var editorItemsEnabledForShots: [Bool] { [runItem, liveItem, explorerItem].map { $0?.isEnabled ?? false } }
    /// For checks and pictures: the toolbar's items now (none in Terminal mode, which has no toolbar).
    /// For pictures: the sidebar stands where its rule has it, without the slide (on a display that sleeps no animation
    /// runs, and the picture of the window would be of the moment before it).
    func settleSidebarForShots() {
        guard chromeMode == .editor else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            sidebarItem.isCollapsed = !sidebarRule.isCollapsed
            sidebarItem.isCollapsed = sidebarRule.isCollapsed
        }
        splitController.splitView.layoutSubtreeIfNeeded()
    }
    var toolbarItemsForShots: [String] { window.toolbar?.items.map(\.itemIdentifier.rawValue) ?? [] }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        wantedToolbarItems
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        (ToolbarItems.identifiers(for: .editor) + [Item.extensions.rawValue]).map(Self.identifier)
    }

    /// The toolbar has the items of what the window shows: the editor's, or without them while it asks (it is not
    /// there in Terminal mode). Items that come back are made anew by the delegate; `updateChrome` gives them their state.
    private func syncToolbar() {
        guard let toolbar = window.toolbar else { return }
        let wanted = wantedToolbarItems
        guard toolbar.items.map(\.itemIdentifier) != wanted else { return }
        if !wanted.contains(Item.run) { (runItem, liveItem, explorerItem) = (nil, nil, nil) }
        // From the end down to the first item that is already right.
        var keep = 0
        while keep < min(wanted.count, toolbar.items.count), toolbar.items[keep].itemIdentifier == wanted[keep] { keep += 1 }
        while toolbar.items.count > keep { toolbar.removeItem(at: toolbar.items.count - 1) }
        for (index, identifier) in wanted.enumerated() where index >= keep { toolbar.insertItem(withItemIdentifier: identifier, at: index) }
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.target = self
        item.autovalidates = false
        item.isBordered = true
        switch identifier {
        case Item.mode:
            item.view = modeControl
            item.label = "Mode"
            item.toolTip = "The editor with its results, or the DuckDB command line client"
        case Item.run:
            item.label = "Run"
            item.image = WorkbenchTheme.symbol("play.fill", "Run")
            item.action = #selector(toggleRun(_:))
            runItem = item
        case Item.live:
            item.label = "Live Preview"
            item.action = #selector(toggleLivePreview(_:))
            liveItem = item
        case Item.explorer:
            item.label = "Column Explorer"
            item.image = WorkbenchTheme.symbol("chart.bar.xaxis", "Column Explorer")
            item.action = #selector(toggleColumnExplorer(_:))
            explorerItem = item
        case Item.extensions:
            item.label = "Extensions"
            item.image = WorkbenchTheme.symbol("puzzlepiece.extension", "Extensions")
            item.toolTip = "Extensions"
            item.action = #selector(showExtensions(_:))
            extensionsItem = item
        default:
            return nil
        }
        return item
    }

    // MARK: running

    /// ⌘↩ and ⇧⌘↩ from the menu and the toolbar (the editor's own keys arrive through
    /// `queryArea(_:run:in:)`).
    private func run(_ scope: RunScope) {
        guard machine.mode == .editor, model.phase == .open, let tab = model.selectedTab, let editor = queryArea.editor, !tab.isRunning else { return }
        queryArea.rememberSelection()
        let statements = RunRequest.statements(in: editor.text, selection: editor.selectedRange, scope: scope, syntax: environment.engine.syntax)
        guard !statements.isEmpty else { NSSound.beep(); return }
        tab.run(statements)
    }

    func queryArea(_ area: QueryAreaViewController, run statements: [StatementSpan], in tab: QueryTabModel) {
        guard model.phase == .open, !tab.isRunning else { return }
        tab.run(statements)
    }

    func queryArea(_ area: QueryAreaViewController, runPending statements: [StatementSpan], in tab: QueryTabModel) {
        guard model.phase == .open, !tab.isRunning else { return }
        tab.run(statements, showing: false)
    }

    /// The error panel's "Run Statements Above First": everything from the top of the text
    /// through the statement that failed, in order.
    // MARK: the editor's commands (Query menu)

    /// Format SQL: the statement or selection (⌥⌘L), or with tag 1 the whole text (⇧⌥⌘L).
    @objc func formatSQL(_ sender: NSMenuItem) {
        queryArea.editor?.formatSQL(scope: sender.tag == 1 ? .all : .selectionOrStatement)
    }

    @objc func selectStatement(_ sender: Any?) {
        if queryArea.editor?.selectStatement() != true { NSSound.beep() }
    }

    /// ⌃⌘J: to where the name under the cursor is defined (a table of the catalog: in the sidebar).
    @objc func goToDefinition(_ sender: Any?) {
        if queryArea.editor?.goToDefinition() != true { NSSound.beep() }
    }

    @objc func applyErrorFix(_ sender: Any?) {
        if queryArea.editor?.applyErrorFix() != true { NSSound.beep() }
    }

    /// Rename…: asks for the new name of the CTE or alias under the cursor, then renames it
    /// in every place of its statement.
    @objc func renameSymbol(_ sender: Any?) {
        guard let editor = queryArea.editor, let old = editor.renamableName, gate.allows("sheet") else { NSSound.beep(); return }
        let alert = NSAlert()
        alert.messageText = "Rename “\(old)”"
        alert.informativeText = "Every place of its statement that uses the name is changed."
        let field = NSTextField(string: old)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        field.setAccessibilityLabel("New name")
        alert.accessoryView = field
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self, weak editor] response in
            let name = field.stringValue.trimmingCharacters(in: .whitespaces)
            guard response == .alertFirstButtonReturn, !name.isEmpty, name != old, let editor else { return }
            if !editor.rename(to: name) { self?.note("“\(old)” was not renamed: “\(name)” is in use in that statement, or the name is defined twice.") }
            editor.focus()
        }
    }

    func queryArea(_ area: QueryAreaViewController, revealTable path: [String]) {
        // (The sidebar comes for the table that was asked for: not as the person's word on how the window is to stay.)
        if chromeMode == .editor, sidebarItem.isCollapsed {
            sidebarRule.shownForAReveal()
            sidebarItem.isCollapsed = false
            stateChanged(.now)
        }
        sidebar.reveal(path: path)
    }

    func resultsViewRunAbove(_ results: ResultsViewController) {
        guard model.phase == .open, let tab = model.selectedTab, !tab.isRunning, let failed = tab.runs.last?.statement, let editor = queryArea.editor else { return }
        let statements = environment.engine.syntax.statements(in: editor.text).filter { $0.range.lowerBound <= failed.range.lowerBound }
        guard !statements.isEmpty else { return }
        tab.run(statements)
    }

    @objc func runStatement(_ sender: Any?) { run(.statementOrSelection) }
    @objc func runAllStatements(_ sender: Any?) { run(.all) }
    /// ⌘. : inside a transaction the person opened, an interrupt rolls the transaction back,
    /// so that is asked first.
    @objc func cancelRun(_ sender: Any?) {
        guard let tab = model.selectedTab, tab.isRunning else { return }
        guard tab.isInTransaction, window.attachedSheet == nil, gate.allows("sheet") else { tab.cancelRun(); return }
        let alert = NSAlert()
        alert.messageText = "Cancelling will roll back your open transaction"
        alert.informativeText = "DuckDB ends a transaction when a statement in it is interrupted. What the transaction changed so far is lost."
        alert.addButton(withTitle: "Cancel Statement")
        alert.addButton(withTitle: "Keep Running")
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { tab.cancelRun() }
        }
    }

    @objc private func toggleRun(_ sender: Any?) {
        if model.selectedTab?.isRunning == true { cancelRun(sender) } else { runStatement(sender) }
    }

    @objc func toggleLivePreview(_ sender: Any?) {
        isLivePreviewEnabled.toggle()
        queryArea.isLivePreviewEnabled = isLivePreviewEnabled
        updateChrome()
    }

    @objc func toggleColumnExplorer(_ sender: Any?) {
        guard resultsAreaIsShown else { return }
        results.isExplorerWanted.toggle()
        updateChrome()
        stateChanged()
    }

    @objc func showExtensions(_ sender: Any?) {
        onShowExtensions?(self, nil)
    }

    func resultsViewCancelRun(_ results: ResultsViewController) { cancelRun(nil) }

    func resultsView(_ results: ResultsViewController, installExtension name: String) {
        onShowExtensions?(self, name)
    }

    func resultsView(_ results: ResultsViewController, selectStatement index: Int) {
        model.selectedTab?.selectRun(index)
    }

    // MARK: the stack of previous results

    /// ⌥⌘← and ⌥⌘→ (the tag is the direction: 1 older, -1 newer), ⌥⌘↑ back to the latest.
    @objc func stepResult(_ sender: NSMenuItem) {
        guard let history = model.selectedTab?.history else { return }
        if sender.tag == 0 { history.view(nil) } else { history.step(sender.tag) }
    }

    /// Query > Earlier Results: one item for each earlier result of the tab in front; none outside the SQL editor.
    func earlierResultItems() -> [NSMenuItem] {
        guard machine.mode == .editor, !machine.isSwitching, surfaces.surface == .sql, let history = model.selectedTab?.history else { return [] }
        return ResultStackView.listItems(for: history.entries, rows: history.listRows(), choose: { [weak history] entry in history?.view(entry) },
                                         perform: { [weak self] action, entry in
            guard let self else { return }
            self.resultsView(self.results, perform: action, on: entry)
        })
    }

    /// ⌘D: the preview on screen is kept in the stack, pinned.
    @objc func keepResult(_ sender: Any?) {
        guard let tab = model.selectedTab, let editor = queryArea.editor else { return }
        let statement = environment.engine.syntax.statement(at: editor.selectedRange.location, in: editor.text)
        // (As many pinned results as the tab keeps: said, not beeped.)
        guard tab.history.canPin else { note(tab.history.pinRefusal); return }
        if !tab.keepPreview(sql: statement?.text ?? editor.text) { NSSound.beep() }
    }

    func resultsView(_ results: ResultsViewController, allowRemotePreviews allow: Bool) {
        if allow { queryArea.remotePreviewsAllowed = true } else { model.selectedTab?.consentDeclined = true }
    }

    func resultsView(_ results: ResultsViewController, view entry: ResultEntry?) {
        model.selectedTab?.history.view(entry)
    }

    func resultsView(_ results: ResultsViewController, clearResults which: ResultStackClear) {
        model.selectedTab?.clearResults(includingPinned: which == .all)
    }

    /// Query > Clear Results (with ⌥: including the pinned ones).
    @objc func clearResults(_ sender: NSMenuItem) {
        model.selectedTab?.clearResults(includingPinned: sender.tag == 1)
    }

    func resultsView(_ results: ResultsViewController, perform action: ResultStackAction, on entry: ResultEntry) {
        // In the tab the result belongs to: the menu may have been opened for another tab than the one in front now.
        guard let tab = model.tab(owning: entry) else { return }
        switch action {
        case .rerun:
            guard model.phase == .open, !tab.isRunning else { return }
            tab.run([StatementSpan(index: 0, range: 0..<(entry.sql as NSString).length, text: entry.sql)])
        case .copySQL:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(entry.sql, forType: .string)
        case .insertSQL:
            // In place of the selection, or at the cursor on a line of its own; one step to undo.
            // (Into the editor on screen, which is that tab's only while it is in front.)
            guard tab === model.selectedTab else { return }
            queryArea.insert(entry.sql + (entry.sql.hasSuffix(";") ? "" : ";"), onOwnLine: true)
        case .togglePin:
            if model.setPinned(entry, !entry.isPinned) == false { note(tab.history.pinRefusal) }
        case .remove:
            model.remove(entry)
        }
    }

    // MARK: query tabs

    @objc func newQueryTab(_ sender: Any?) {
        guard machine.mode == .editor else { return }
        // (While the window asks, ⌘T is a new conversation.)
        if isAsking { surfaces.askArea?.newConversation(); return }
        model.newTab()
        queryArea.editor?.focus()
    }

    /// ⌘W: the selected query tab, or, when it is the last one (or the terminal is up), the window.
    func closeTabOrWindow() {
        if isAsking {
            // The conversation in front, or, when it is the only one, the window (as with the last query tab).
            if surfaces.askArea?.closeSelected() != true { window.performClose(nil) }
        } else if machine.mode == .editor, model.isSummarySelected {
            model.closeSummary()
            queryArea.editor?.focus()
        } else if machine.mode == .editor, model.tabs.count > 1 {
            queryArea.rememberSelection()
            model.closeTab(at: model.selectedIndex)
            queryArea.editor?.focus()
        } else {
            window.performClose(nil)
        }
    }

    /// Whether ⌘W closes a tab (and not the window): for the menu item's name.
    var closesTab: Bool {
        isAsking ? model.conversations.count > 1 : machine.mode == .editor && model.tabs.count > 1
    }

    @objc func reopenClosedQueryTab(_ sender: Any?) {
        if isAsking { surfaces.askArea?.reopenClosed(); return }
        if model.reopenClosedTab() != nil { queryArea.editor?.focus() }
    }

    /// ⌃⇥ and ⌃⇧⇥. False when there is nothing to cycle (one tab, or the terminal): the
    /// caller then cycles the window's own tabs.
    func selectNeighbouringQueryTab(_ step: Int) -> Bool {
        if isAsking { return surfaces.askArea?.selectNeighbour(step) ?? false }
        guard machine.mode == .editor, model.tabs.count + (model.summaryTab == nil ? 0 : 1) > 1 else { return false }
        queryArea.rememberSelection()
        model.selectNeighbour(step)
        queryArea.editor?.focus()
        return true
    }

    @objc func renameQueryTab(_ sender: Any?) {
        if isAsking { surfaces.askArea?.beginRenaming(); return }
        queryArea.strip.beginRenaming(model.selectedIndex)
    }

    // MARK: the sidebar

    @objc func refreshCatalog(_ sender: Any?) {
        model.refreshCatalog()
    }

    func sidebarRefresh(_ sidebar: SidebarViewController) { model.refreshCatalog() }

    func sidebar(_ sidebar: SidebarViewController, openQuery text: String, title: String?, showing: QueryTabModel.Showing?) {
        openQuery(text, title: title, showing: showing)
    }

    /// A name from the sidebar goes into the editor at the cursor (one step to undo).
    func sidebar(_ sidebar: SidebarViewController, insert text: String) {
        guard machine.mode == .editor, !machine.isSwitching else { NSSound.beep(); return }
        // (Into the query tab that was in front before the summary.)
        if model.isSummarySelected { model.select(model.selectedIndex) }
        queryArea.insert(text)
    }

    /// A click on a table or view (or the arrow keys, once they rest): its summary in the
    /// window's one transient tab. `section`: the part to bring into view (Preview Data, Show Definition).
    func sidebar(_ sidebar: SidebarViewController, summarize path: [String], section: TableSummaryViewController.Section?, debounced: Bool) {
        guard machine.mode == .editor, !machine.isSwitching else { return }
        if debounced {
            model.showSummary(of: path, after: 0.15)
        } else if model.showSummary(of: path), let section {
            queryArea.summary.reveal(section)
        }
    }

    /// A double click or Return on a table or view: a query tab on it (its transient tab, kept).
    func sidebar(_ sidebar: SidebarViewController, query path: [String]) {
        guard machine.mode == .editor, !machine.isSwitching else { NSSound.beep(); return }
        guard model.openQuery(onObject: path) != nil else { return }
        window.makeKeyAndOrderFront(nil)
        queryArea.editor?.focus()
    }

    // MARK: the summary's buttons

    func tableSummaryQuery(_ summary: TableSummaryViewController) {
        guard let object = model.summaryTab, model.openQuery(onObject: object.path, keeping: false) != nil else { return }
        queryArea.editor?.focus()
    }

    func tableSummaryKeep(_ summary: TableSummaryViewController) {
        guard model.keepSummary() != nil else { return }
        queryArea.editor?.focus()
    }

    func tableSummarySummarize(_ summary: TableSummaryViewController) {
        guard let object = model.summaryTab else { return }
        openQuery("SUMMARIZE \(object.sqlName(syntax: environment.engine.syntax));", title: "Summary of \(object.name)", showing: .run)
    }

    /// A new query tab with this text (from the sidebar, or a file the app was asked to open).
    /// - Parameter showing: its answer is to be on screen without a key pressed (Preview Data, Summarize).
    func openQuery(_ text: String, title: String?, showing: QueryTabModel.Showing? = nil) {
        guard machine.mode == .editor else { NSSound.beep(); return }
        if let showing { model.newTab(showing: text, title: title, showing) } else { model.newTab(text: text, title: title) }
        window.makeKeyAndOrderFront(nil)
        queryArea.editor?.focus()
    }

    @objc func attachDatabase(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.message = "Attach a database file to \(model.title)"
        panel.prompt = "Attach"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        let readOnly = NSButton(checkboxWithTitle: "Attach read-only", target: nil, action: nil)
        panel.accessoryView = readOnly
        panel.isAccessoryViewDisclosed = true
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            Task {
                do {
                    try await self.model.attach(url, readOnly: readOnly.state == .on)
                } catch {
                    self.alert("The database could not be attached", error)
                }
            }
        }
    }

    func sidebarAttachDatabase(_ sidebar: SidebarViewController) { attachDatabase(nil) }

    func sidebar(_ sidebar: SidebarViewController, allowRemoteRestore allow: Bool) {
        if allow { model.allowRemoteRestore() } else { model.declineRemoteRestore() }
    }

    func sidebar(_ sidebar: SidebarViewController, remove notice: AttachmentNotice) {
        model.removeNotice(notice)
    }

    /// The database of the last session is somewhere else now: it is attached from there under its old name.
    func sidebar(_ sidebar: SidebarViewController, locate notice: AttachmentNotice) {
        let panel = NSOpenPanel()
        panel.message = "Where is “\(notice.attachment.name)” (\((notice.attachment.path as NSString).lastPathComponent)) now?"
        panel.prompt = "Attach"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: notice.attachment.path).deletingLastPathComponent()
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            Task { await self.model.locate(notice, at: url) }
        }
    }

    func sidebar(_ sidebar: SidebarViewController, detach database: String) {
        Task {
            do { try await model.detach(database) } catch { alert("“\(database)” could not be detached", error) }
        }
    }

    /// A line of the app's own on this window, to be dismissed.
    func note(_ text: String) {
        guard !closed, window.attachedSheet == nil, gate.allows("note") else { return }
        let alert = NSAlert()
        alert.messageText = text
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window)
    }

    private func alert(_ title: String, _ error: Error) {
        guard !closed, gate.allows("alert") else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        if case EngineError.sql(let sql) = error { alert.informativeText = sql.description } else {
            alert.informativeText = (error as? EngineError)?.description ?? error.localizedDescription
        }
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window)
    }

    // MARK: Editor and Terminal

    var terminalIsRunning: Bool { terminal?.sessionIsRunning ?? false }

    @objc private func modeChosen(_ sender: Any?) {
        let control = (sender as? NSSegmentedControl) ?? modeControl
        let chosen = surfaces.choice(forSegment: control.selectedSegment)
        if let surface = chosen.surface { surfaces.show(surface) }
        setMode(chosen.mode)
        if chosen.mode == machine.mode { surfaces.focus() }
    }

    /// For checks: a click on a segment of the mode switch (0 Ask, 1 SQL, 2 Terminal with an assistant).
    func chooseSegmentForChecks(_ index: Int) {
        guard modeControl.isEnabled else { return }
        modeControl.selectedSegment = index
        // As `modeChosen`, with the question about a running client answered "End It".
        let chosen = surfaces.choice(forSegment: index)
        if let surface = chosen.surface { surfaces.show(surface) }
        setMode(chosen.mode, asking: false)
        if chosen.mode == machine.mode { surfaces.focus() }
    }

    @objc func showEditorMode(_ sender: Any?) { setMode(.editor) }
    @objc func showTerminalMode(_ sender: Any?) { setMode(.terminal) }

    /// Switches the window's mode, after asking when something would be ended by it.
    func setMode(_ target: WindowMode, asking: Bool = true) {
        guard !machine.isSwitching, target != machine.mode, gate.allows("mode") else { updateChrome(); return }
        let question = asking ? ModeSwitch.question(from: machine.mode, to: target, runningQueries: model.runningCount, terminalIsRunning: terminalIsRunning,
                                                    confirmClose: environment.appSettings.confirmClose, handsOver: model.handsOverToTerminal) : .none
        guard question != .none else {
            Task { await performSwitch(to: target) }
            return
        }
        let alert = NSAlert()
        alert.messageText = question.title
        alert.informativeText = question.text
        alert.addButton(withTitle: question.confirmButton)
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            if response == .alertFirstButtonReturn { Task { await self.performSwitch(to: target) } } else { self.updateChrome() }
        }
    }

    /// The switch itself. Returns when the window is in the new mode (or back in the old one).
    func performSwitch(to target: WindowMode) async {
        guard gate.allows("mode"), machine.begin(target) else { return }
        updateChrome()
        queryArea.rememberSelection()
        switch target {
        case .terminal:
            // The instance lets go of the file; the tabs keep their texts. (A database in
            // memory stays open behind the terminal: there is no file to let go of.)
            await model.suspend()
            guard !closed else { return }
            // The window becomes a terminal window: no toolbar, no sidebar (the catalog cannot be
            // read while the client has the file anyway).
            applyChrome(for: .terminal)
            startTerminal()
            machine.finish(success: true)
        case .editor:
            await endTerminal()
            guard !closed else { return }
            modeContainer.show(editor: surfaces)
            applyChrome(for: .editor)
            machine.finish(success: true)
            do {
                try await model.resume()
                showCatalog()
            } catch {
                // The pane says what went wrong; the mode switch offers the terminal again.
                results.reload()
            }
            queryArea.editor?.focus()
        }
        updateChrome()
        stateChanged(.now)
    }

    /// The existing terminal controller, with its view in this window instead of its own: it
    /// is created as for a terminal window, never shown, and lends its content view.
    private func startTerminal() {
        // (The app is quitting: a client started now would be started to be hung up, with the file in its hands meanwhile.)
        guard !gate.isQuitting else { return }
        let controller = TerminalWindowController(settings: environment.appSettings, names: WindowNames(), neighbour: nil)
        controller.hostWindow = window
        controller.isEmbedded = true
        controller.mayShow = { [gate] what in gate.allows(what) }
        guard let view = controller.window.contentView else { return }
        controller.window.contentView = NSView()
        terminal = controller
        terminalTitle = nil
        controller.onTitleChange = { [weak self, weak controller] title in
            guard let self, self.terminal === controller else { return }
            self.terminalTitle = title
            self.updateChrome()
        }
        // Nothing but the terminal in the window; what there is to say about it is a dimmed
        // first line in the terminal itself.
        modeContainer.show(terminal: view, banner: nil, appearance: window.effectiveAppearance)
        let attachedFiles = model.catalog.databases.filter { !$0.isMain && $0.path != nil }.map(\.name)
        let fileViews = AskFileViews.names(in: model.catalog).values.sorted()
        if let note = ModeSwitch.banner(for: model.location, attached: attachedFiles, fileViews: fileViews) { controller.showPreamble(note) }
        // A window that came back in Terminal mode: one grey line about what did not.
        if let restoredPreamble {
            controller.showPreamble(restoredPreamble)
            self.restoredPreamble = nil
        }
        // The client was quit (`.quit`, Ctrl-D): the window goes back to the editor.
        controller.onClose = { [weak self] ended in
            guard let self, self.terminal === ended, !self.closed else { return }
            self.terminal = nil
            if self.machine.mode == .terminal, !self.machine.isSwitching { Task { await self.performSwitch(to: .editor) } }
        }
        window.makeFirstResponder(view.subviews.first)
        let executable = environment.clientURL.path, directory = environment.homeDirectory
        let arguments = ModeSwitch.clientArguments(for: model.location, readOnly: model.options.readOnly)
        environment.whenEnvironmentReady { [weak self, weak controller] environment in
            // (The environment may arrive late: not for a window that has closed, a terminal that was left, or an app that quits.)
            guard let self, let controller, self.terminal === controller, !self.closed, !self.gate.isQuitting else { return }
            controller.start(executable: executable, arguments: arguments, environment: environment, directory: directory)
        }
    }

    /// Ends the client and waits until it has let go of the file (it gets a hang-up, and is
    /// killed after two seconds if it does not leave).
    private func endTerminal() async {
        guard let controller = terminal else { return }
        terminal = nil
        controller.onClose = nil
        controller.hangUp()
        let deadline = Date().addingTimeInterval(4)
        while controller.sessionIsRunning, Date() < deadline {
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        controller.window.close()
    }

    // The terminal's menu commands, for the window in either mode. The text size is one
    // setting for the terminal and the editor.
    @objc func makeTextBigger(_ sender: Any?) { environment.appSettings.fontSize += 1 }
    @objc func makeTextSmaller(_ sender: Any?) { environment.appSettings.fontSize -= 1 }
    @objc func makeTextDefaultSize(_ sender: Any?) { environment.appSettings.fontSize = AppSettings.defaultFontSize }
    @objc func clearTerminal(_ sender: Any?) { terminal?.clearTerminal(sender) }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let inEditor = machine.mode == .editor && !machine.isSwitching
        let isOpen = model.phase == .open
        switch menuItem.action {
        case #selector(makeTextBigger(_:)): return environment.appSettings.fontSize < AppSettings.fontSizes.upperBound
        case #selector(makeTextSmaller(_:)): return environment.appSettings.fontSize > AppSettings.fontSizes.lowerBound
        case #selector(clearTerminal(_:)): return machine.mode == .terminal && terminal != nil
        case #selector(runStatement(_:)), #selector(runAllStatements(_:)): return inEditor && isOpen && model.selectedTab?.isRunning == false
        case #selector(cancelRun(_:)): return inEditor && model.selectedTab?.isRunning == true
        case #selector(toggleLivePreview(_:)):
            menuItem.state = isLivePreviewEnabled ? .on : .off
            return inEditor
        case #selector(toggleColumnExplorer(_:)):
            menuItem.title = results.isExplorerWanted ? "Hide Column Explorer" : "Show Column Explorer"
            return inEditor && resultsAreaIsShown
        case #selector(stepResult(_:)):
            guard inEditor, let history = model.selectedTab?.history else { return false }
            return menuItem.tag > 0 ? !history.entries.isEmpty && history.viewed !== history.entries.last : history.viewed != nil
        case #selector(clearResults(_:)):
            // (Also with nothing kept: the live result goes, and the tab is its editor again.)
            return inEditor && model.selectedTab.map { tab in tab.resultsArea.isShown && !tab.isRunning && (tab.history.entries.isEmpty || tab.history.entries.contains { menuItem.tag == 1 || !$0.isPinned }) } == true
        case #selector(formatSQL(_:)), #selector(selectStatement(_:)), #selector(goToDefinition(_:)): return inEditor && queryArea.editor != nil
        case #selector(renameSymbol(_:)): return inEditor && queryArea.editor?.renamableName != nil
        case #selector(applyErrorFix(_:)):
            menuItem.title = queryArea.editor?.errorFixTitle.map { "Apply Fix: \($0)" } ?? "Apply Fix"
            return inEditor && queryArea.editor?.errorFixTitle != nil
        case #selector(keepResult(_:)):
            return inEditor && model.selectedTab.map { tab in tab.previewSlot.map { !tab.history.owns($0) } ?? false } == true
        case #selector(newQueryTab(_:)): return inEditor
        case #selector(renameQueryTab(_:)):
            menuItem.title = isAsking ? "Rename Conversation…" : "Rename Query Tab…"
            return inEditor && (!isAsking || surfaces.askArea?.showsStrip == true)
        case #selector(reopenClosedQueryTab(_:)):
            menuItem.title = isAsking ? "Reopen Closed Conversation" : "Reopen Closed Query Tab"
            return inEditor && !(isAsking ? model.closedConversations.isEmpty : model.closedTabs.isEmpty)
        case #selector(refreshCatalog(_:)), #selector(attachDatabase(_:)), #selector(showExtensions(_:)): return inEditor && isOpen
        case #selector(saveDatabaseAs(_:)):
            // (⌘S is for a scratch window only: a database file is saved as it goes.)
            return inEditor && isOpen && (menuItem.tag == 0 || reference.isScratch)
        case #selector(showEditorMode(_:)):
            menuItem.state = machine.mode == .editor ? .on : .off
            return !machine.isSwitching
        case #selector(showTerminalMode(_:)):
            menuItem.state = machine.mode == .terminal ? .on : .off
            return !machine.isSwitching
        default: return true
        }
    }

    // MARK: NSWindowDelegate

    /// ⌘W on the last tab, ⇧⌘W or the red button. Asked first, in a sheet: while the terminal's
    /// client runs (the terminal windows' rule and setting), and while statements run.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !closeConfirmed else { return true }
        guard window.attachedSheet == nil, gate.allows("sheet") else { return false }
        let alert = NSAlert()
        if machine.mode == .terminal, CloseQuestion.shouldAskBeforeClosing(sessionIsRunning: terminalIsRunning, confirmClose: environment.appSettings.confirmClose) {
            alert.messageText = CloseQuestion.closeTitle
            alert.informativeText = CloseQuestion.closeText
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = CloseQuestion.doNotAskAgain
        } else if machine.mode == .editor, model.runningCount > 0 {
            alert.messageText = model.runningCount == 1 ? "A query is still running" : "\(model.runningCount) queries are still running"
            alert.informativeText = "Closing the window cancels what is running. The text of your query tabs is kept."
        } else {
            // A scratch window with tables or text: kept for later, or discarded?
            return askAboutScratch()
        }
        alert.addButton(withTitle: "Close")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            let close = response == .alertFirstButtonReturn
            if alert.showsSuppressionButton {
                let wanted = CloseQuestion.confirmCloseSetting(after: (goAhead: close, doNotAskAgain: alert.suppressionButton?.state == .on),
                                                               current: self.environment.appSettings.confirmClose)
                if wanted != self.environment.appSettings.confirmClose { self.environment.appSettings.confirmClose = wanted }
            }
            guard close else { return }
            // (The other question, in a sheet of its own once this one has gone.)
            DispatchQueue.main.async {
                guard self.askAboutScratch() else { return }
                self.confirmClose()
            }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        guard !closed else { return }
        closed = true
        if !window.isMiniaturized, !window.styleMask.contains(.fullScreen), window.tabbedWindows == nil {
            window.saveFrame(usingName: Self.frameName)
        }
        if let settingsObserver { NotificationCenter.default.removeObserver(settingsObserver) }
        settingsObserver = nil
        catalogTimer?.invalidate()
        catalogTimer = nil
        queryArea.rememberSelection()
        rememberEditorState()
        // Discarded: its kept results go with it (their store has nothing else in it).
        // And when results are not kept between launches (switched off while this window was open): nothing of them stays.
        if KeptResults.goWithTheWindow(isScratch: reference.isScratch, discarded: closeChoice == .discard, keepsBetweenLaunches: environment.settings.keepResultsBetweenLaunches) {
            for tab in model.tabs { tab.history.discardAll() }
        }
        model.saveNow()
        NotificationCenter.default.removeObserver(self, name: NSSplitView.didResizeSubviewsNotification, object: nil)
        extensionWatcher.attach(nil)
        terminal?.onClose = nil
        terminal?.hangUp()
        terminal?.window.close()
        terminal = nil
        closing = Task { [model] in await model.close() }
        onClose?(self)
    }

    /// The instance being closed after the window has gone; the app waits for it before it quits.
    private(set) var closing: Task<Void, Never>?

    /// The app is quitting: the texts are written now; the instance is closed by `shutDown`.
    func prepareToQuit() {
        guard !closed else { return }
        // (What the window has to keep was read while it was on screen: `rememberForFlush`.)
        if !vanished {
            queryArea.rememberSelection()
            rememberEditorState()
        }
        model.saveNow()
        terminal?.onClose = nil
        terminal?.hangUp()
    }

    /// The caret, the scroll position and the texts as they are now, into the store's memory.
    func rememberForFlush() {
        guard !closed, !vanished else { return }
        queryArea.rememberSelection()
        rememberEditorState()
        model.saveNow()
    }

    func windowDidEnterFullScreen(_ notification: Notification) { stateChanged(.now) }
    func windowDidExitFullScreen(_ notification: Notification) { stateChanged(.now) }
    func windowDidMiniaturize(_ notification: Notification) { stateChanged(.now) }
    func windowDidDeminiaturize(_ notification: Notification) { stateChanged(.now) }

    /// Back in front: whatever changed underneath meanwhile (an attached file, the terminal of another window) shows.
    func windowDidBecomeKey(_ notification: Notification) {
        if machine.mode == .editor { model.refreshCatalogQuietly() }
    }

    func windowDidResize(_ notification: Notification) { rememberFrame(); stateChanged() }
    func windowDidMove(_ notification: Notification) { rememberFrame(); stateChanged() }

    private func rememberFrame() {
        guard !closed, !vanished, !gate.isQuitting, window.isVisible, !window.isMiniaturized, !window.styleMask.contains(.fullScreen), window.tabbedWindows == nil else { return }
        window.saveFrame(usingName: Self.frameName)
    }
}

/// The right-hand side of the window: the editor with its results, or the terminal.
final class ModeContainerViewController: NSViewController {
    private var current: NSView?
    private let terminalHost = TerminalHostView()

    /// Called once, when the view has its first real size.
    var onFirstLayout: (() -> Void)?

    override func loadView() {
        view = NSView()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        guard view.bounds.height > 100, view.window != nil, let first = onFirstLayout else { return }
        onFirstLayout = nil
        // Not inside this layout pass: moving a divider lays out again.
        DispatchQueue.main.async(execute: first)
    }

    func show(editor: NSViewController) {
        _ = view
        current?.removeFromSuperview()
        if editor.parent !== self { addChild(editor) }
        view.addSubview(editor.view)
        editor.view.pin(to: view)
        current = editor.view
    }

    /// The terminal's view under the toolbar, with a line over it when there is something to say.
    func show(terminal: NSView, banner text: String?, appearance: NSAppearance) {
        _ = view
        current?.removeFromSuperview()
        terminalHost.show(terminal, banner: text)
        view.addSubview(terminalHost)
        terminalHost.pin(to: view)
        current = terminalHost
    }
}

/// The terminal in a database window: DuckDB's background colour edge to edge (as in a
/// terminal window), the terminal's view below the toolbar.
final class TerminalHostView: NSView {
    private let bannerLabel = WorkbenchTheme.label("", size: 11, color: .secondaryLabelColor)
    private let bannerIcon = NSImageView()
    private var terminal: NSView?
    private var constraintsForTerminal: [NSLayoutConstraint] = []

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        bannerIcon.image = WorkbenchTheme.symbol("info.circle", "Note", size: 11)
        bannerIcon.contentTintColor = .secondaryLabelColor
        bannerIcon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bannerIcon)
        addSubview(bannerLabel)
        NSLayoutConstraint.activate([
            bannerIcon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            bannerIcon.centerYAnchor.constraint(equalTo: bannerLabel.centerYAnchor),
            bannerLabel.leadingAnchor.constraint(equalTo: bannerIcon.trailingAnchor, constant: 5),
            bannerLabel.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 6),
            bannerLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = WorkbenchTheme.color(DuckDBColors.scheme(dark: WorkbenchTheme.isDark(effectiveAppearance)).background).cgColor
    }

    func show(_ view: NSView, banner: String?) {
        terminal?.removeFromSuperview()
        NSLayoutConstraint.deactivate(constraintsForTerminal)
        terminal = view
        bannerLabel.stringValue = banner ?? ""
        bannerLabel.isHidden = banner == nil
        bannerIcon.isHidden = banner == nil
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        constraintsForTerminal = [
            view.topAnchor.constraint(equalTo: banner == nil ? safeAreaLayoutGuide.topAnchor : bannerLabel.bottomAnchor, constant: banner == nil ? 0 : 4),
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ]
        NSLayoutConstraint.activate(constraintsForTerminal)
        needsDisplay = true
    }
}

extension DatabaseWindowController {
    /// The "+" of the window's tab bar (and "New Tab" when windows are shown as tabs): a new
    /// in-memory database in this window's tab group.
    @objc func newWindowForTab(_ sender: Any?) {
        onNewWindowTab?(self)
    }
}

/// The window's split view. In Terminal mode there is no sidebar to show: its command does nothing.
final class WindowSplitViewController: NSSplitViewController {
    var allowsSidebar = true
    /// The person showed or hid the sidebar (the toolbar button, ⌃⌘S): true when it is hidden now.
    var onToggle: ((Bool) -> Void)?

    override func toggleSidebar(_ sender: Any?) {
        guard allowsSidebar, let sidebar = splitViewItems.first else { return }
        let collapsed = !sidebar.isCollapsed
        super.toggleSidebar(sender)
        onToggle?(collapsed)
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(toggleSidebar(_:)), !allowsSidebar { return false }
        return super.validateUserInterfaceItem(item)
    }
}
