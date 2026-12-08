// The Settings window (DuckDB > Settings…, Cmd-,): a standard tabbed settings window. The
// tabs are in the toolbar, the window is called what the tab in front is called and is as
// tall as that tab's pane, and the tab in front last time is in front again. Which pane
// shows which setting is Workbench.SettingsPane's to say; the controls of the database
// windows' settings are made in Window/WorkbenchSettingsRows.swift. Every control applies
// at once; nothing here decides anything.
import AppKit
import LauncherCore
import Sparkle
import Workbench

/// One line of a pane: a label at the right of the first column (or none) and what it is about.
struct SettingsRow {
    var label: String?
    var view: NSView
    /// A little more room above it: the first line of a group of lines that belong together.
    var startsGroup: Bool

    init(_ label: String, _ view: NSView, startsGroup: Bool = true) {
        self.label = label
        self.view = view
        self.startsGroup = startsGroup
    }

    /// A further line under a labelled one.
    init(_ view: NSView) {
        label = nil
        self.view = view
        startsGroup = false
    }

    /// A line of small grey words under a control.
    @MainActor static func note(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        field.textColor = .secondaryLabelColor
        return field
    }

    private static let prefix = "setting."

    /// Says which stored setting `view` changes (its key in the preferences).
    @MainActor static func mark(_ view: NSView, _ key: String) {
        view.identifier = NSUserInterfaceItemIdentifier(prefix + key)
    }

    /// The keys of the settings that have a control in `view`, one entry per control.
    @MainActor static func keys(in view: NSView) -> [String] {
        let own = view.identifier.map(\.rawValue).flatMap { $0.hasPrefix(prefix) ? [String($0.dropFirst(prefix.count))] : nil } ?? []
        return own + view.subviews.flatMap { keys(in: $0) }
    }

    /// The lines as a grid: labels right-aligned in the first column, controls on their baselines.
    @MainActor static func grid(_ rows: [SettingsRow]) -> NSGridView {
        let grid = NSGridView(views: rows.map { row -> [NSView] in
            guard let text = row.label else { return [NSGridCell.emptyContentView, row.view] }
            let label = NSTextField(labelWithString: text)
            label.alignment = .right
            return [label, row.view]
        })
        grid.rowSpacing = 10
        grid.columnSpacing = 10
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        for (index, row) in rows.enumerated() where index > 0 && row.startsGroup { grid.row(at: index).topPadding = 8 }
        grid.translatesAutoresizingMaskIntoConstraints = false
        return grid
    }
}

/// The view of a pane. It also hears the keys that change the tab while the window is in
/// front: Cmd-1, Cmd-2, … for a tab by its place, Cmd-Shift-] and Cmd-Shift-[ for the next
/// and the previous one (the keys that go through the tabs of a window elsewhere).
private final class SettingsPaneView: NSView {
    var onChoose: ((_ index: Int?, _ forward: Bool) -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers ?? ""
        if flags == [.command], let digit = Int(key), digit >= 1, digit <= SettingsPane.allCases.count {
            onChoose?(digit - 1, true)
            return true
        }
        if flags == [.command, .shift], key == "}" || key == "]" || key == "{" || key == "[" {
            onChoose?(nil, key == "}" || key == "]")
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// One pane: its content at the top, centred. The window asks it how tall it is.
@MainActor
final class SettingsPaneViewController: NSViewController {
    let pane: SettingsPane
    private let content: NSView
    private let insets: (top: CGFloat, bottom: CGFloat, sides: CGFloat)
    /// Called before the pane is measured: what must be up to date for that.
    var beforeMeasuring: (() -> Void)?
    fileprivate var onChoose: ((_ index: Int?, _ forward: Bool) -> Void)?

    init(_ pane: SettingsPane, content: NSView, top: CGFloat = 20, bottom: CGFloat = 20, sides: CGFloat = 24) {
        self.pane = pane
        self.content = content
        insets = (top, bottom, sides)
        super.init(nibName: nil, bundle: nil)
        title = pane.title
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = SettingsPaneView(frame: NSRect(x: 0, y: 0, width: SettingsWindowController.minimumWidth, height: 400))
        root.onChoose = { [weak self] index, forward in self?.onChoose?(index, forward) }
        content.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(content)
        // (Top and centre only: the pane's view is sized by the tab view, and the window by `measured`.)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: root.topAnchor, constant: insets.top),
            content.centerXAnchor.constraint(equalTo: root.centerXAnchor),
        ])
        // In the corner, as in the system's own settings: the help at this pane's part.
        let help = HelpButton(HelpPlace(pane))
        root.addSubview(help)
        NSLayoutConstraint.activate([help.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12), help.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10)])
        view = root
    }

    /// What the content takes, with the room around it.
    var measured: NSSize {
        _ = view
        beforeMeasuring?()
        let size = content.fittingSize
        return NSSize(width: ceil(size.width) + 2 * insets.sides, height: ceil(size.height) + insets.top + insets.bottom)
    }

    /// The keys of the settings that have a control here.
    var keys: [String] { SettingsRow.keys(in: view) }
}

/// A document view that begins at the top.
private final class TopDownView: NSView {
    override var isFlipped: Bool { true }
}

/// The tabs in the toolbar. It tells the window which tab came to the front.
private final class SettingsTabs: NSTabViewController {
    var onSelect: ((SettingsPane) -> Void)?

    override func tabView(_ tabView: NSTabView, didSelect item: NSTabViewItem?) {
        super.tabView(tabView, didSelect: item)
        if let pane = (item?.viewController as? SettingsPaneViewController)?.pane { onSelect?(pane) }
    }
}

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    /// How the window is found among the app's windows (its title changes with the tab).
    static let windowIdentifier = NSUserInterfaceItemIdentifier("SettingsWindow")
    /// No pane is narrower: the list of models is this wide.
    static let minimumWidth: CGFloat = 620
    /// The list of models is not taller in its pane; beyond that it scrolls.
    private static let tallestModelList: CGFloat = 460

    let window: NSWindow
    private let settings: AppSettings
    private let updater: () -> SPUUpdater?
    private let checkNow: () -> Void
    private let ask: AskServices
    private let store: UserDefaults
    private let tabs = SettingsTabs()
    private var panes: [SettingsPaneViewController] = []
    private var width = SettingsWindowController.minimumWidth
    /// Off while the window is put together: the tabs that come to the front then are not the person's choice.
    private var isBuilt = false

    private let appearance = NSPopUpButton()
    private let fontFamily = NSPopUpButton()
    private let fontSizeField = NSTextField(labelWithString: "")
    private let fontSizeStepper = NSStepper()
    private let confirmClose = NSButton(checkboxWithTitle: "Confirm before closing a running session", target: nil, action: nil)
    private let automaticChecks = NSButton(checkboxWithTitle: "Check for updates automatically", target: nil, action: nil)
    private let checkNowButton = NSButton(title: "Check Now", target: nil, action: nil)
    private let pathStatus = NSTextField(wrappingLabelWithString: "Looking…")
    private let pathButton = NSButton(title: "Add to PATH", target: nil, action: nil)
    private let pathNote = NSTextField(wrappingLabelWithString: "")
    private var pathState: PathSetup.State?
    private var pathNoteRow: NSGridRow?
    private var observer: NSObjectProtocol?
    /// Whether the updater takes a check changes while this window is open (a check runs, and ends): "Check Now" follows it.
    private var canCheckObservation: NSKeyValueObservation?
    /// UI-MODE HOOK: the settings of the database windows (Sources/DuckDB/Window/WorkbenchSettingsRows.swift).
    private let workbenchRows: WorkbenchSettingsRows
    /// The list of models in the Ask pane (nil in a build without an assistant).
    private var models: ModelsViewController?
    private var modelsHeight: NSLayoutConstraint?
    private var modelsDocument: NSView?
    private var modelsToken: UUID?

    private static let systemFontTitle = "System Monospaced (SF Mono)"

    /// - Parameters:
    ///   - ask: whose models the Ask pane lists.
    ///   - store: where the tab in front is remembered, and where the settings of the database windows are.
    init(settings: AppSettings, updater: @escaping () -> SPUUpdater?, checkNow: @escaping () -> Void, ask: AskServices = .forApp, store: UserDefaults = .standard) {
        workbenchRows = WorkbenchSettingsRows(settings: WorkbenchSettings(store: store), askSettings: ask.settings)
        self.settings = settings
        self.updater = updater
        self.checkNow = checkNow
        self.ask = ask
        self.store = store
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.minimumWidth, height: 420), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = "Settings"
        window.identifier = Self.windowIdentifier
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.delegate = self
        build()
        window.center()
        window.setFrameAutosaveName("SettingsWindow")
        // (The frame that was kept has the height of whichever tab was in front then.)
        fit(animated: false)
        observer = NotificationCenter.default.addObserver(forName: AppSettings.didChange, object: settings, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// Brings the window to the front, with `pane` in front when one is asked for.
    func show(_ pane: SettingsPane? = nil) {
        refresh()
        refreshPathStatus()
        workbenchRows.windowWillShow()
        if let pane { select(pane) }
        fit(animated: false)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: the tabs

    var selectedPane: SettingsPane {
        let index = tabs.selectedTabViewItemIndex
        return panes.indices.contains(index) ? panes[index].pane : .general
    }

    /// Puts the tab of `pane` in front, as a click on it does.
    func select(_ pane: SettingsPane) {
        guard let index = panes.firstIndex(where: { $0.pane == pane }), index != tabs.selectedTabViewItemIndex else { return }
        tabs.selectedTabViewItemIndex = index
    }

    /// The keys of the settings that have a control in the pane, as the views say.
    func keys(in pane: SettingsPane) -> [String] {
        panes.first { $0.pane == pane }?.keys ?? []
    }

    private func build() {
        panes = SettingsPane.allCases.map { pane in
            switch pane {
            case .general:
                let grid = SettingsRow.grid(generalRows())
                // The line under "Add to PATH" takes room only while it says something.
                pathNoteRow = grid.cell(for: pathNote)?.row
                pathNoteRow?.isHidden = true
                return SettingsPaneViewController(pane, content: grid)
            case .ask: return askPane()
            case .editor, .data: return SettingsPaneViewController(pane, content: SettingsRow.grid(workbenchRows.rows(for: pane)))
            }
        }
        tabs.tabStyle = .toolbar
        // (The window changes its height by itself; a pane fading into the next while it does only blurs.)
        tabs.transitionOptions = []
        for pane in panes {
            pane.onChoose = { [weak self] index, forward in
                guard let self else { return }
                self.select(index.map { SettingsPane.allCases[$0] } ?? self.selectedPane.neighbour(forward: forward))
            }
            let item = NSTabViewItem(viewController: pane)
            item.label = pane.pane.title
            // (No description of the picture: VoiceOver reads the tab's name once.)
            item.image = NSImage(systemSymbolName: pane.pane.symbol, accessibilityDescription: nil)
            item.identifier = pane.pane.rawValue
            tabs.addTabViewItem(item)
        }
        tabs.onSelect = { [weak self] pane in self?.selected(pane) }
        window.contentViewController = tabs
        window.toolbarStyle = .preference
        // One width for all tabs, the widest pane's: the tabs in the toolbar do not move under the pointer.
        width = max(Self.minimumWidth, panes.map(\.measured.width).max() ?? 0)
        select(SettingsPane.remembered(in: store))
        isBuilt = true
        window.title = selectedPane.title
        fit(animated: false)
    }

    /// A tab came to the front.
    private func selected(_ pane: SettingsPane) {
        guard isBuilt else { return }
        pane.remember(in: store)
        window.title = pane.title
        fit(animated: true)
    }

    /// Makes the window as tall as the pane in front, its title bar staying where it is. With
    /// the system's animation when a tab was chosen in a window that is on screen, unless the
    /// person asked for less motion.
    private func fit(animated: Bool) {
        guard panes.indices.contains(tabs.selectedTabViewItemIndex) else { return }
        let size = NSSize(width: width, height: panes[tabs.selectedTabViewItemIndex].measured.height)
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        guard frame != window.frame else { return }
        let moves = animated && window.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        window.setFrame(frame, display: true, animate: moves)
    }

    // MARK: the panes

    private func generalRows() -> [SettingsRow] {
        for choice in AppSettings.Appearance.allCases { appearance.addItem(withTitle: choice.title) }
        appearance.target = self
        appearance.action = #selector(appearanceChosen(_:))
        appearance.setAccessibilityLabel("Appearance")
        SettingsRow.mark(appearance, AppSettings.Key.appearance)

        fontFamily.addItem(withTitle: Self.systemFontTitle)
        fontFamily.menu?.addItem(.separator())
        for family in Self.monospacedFamilies() { fontFamily.addItem(withTitle: family) }
        fontFamily.target = self
        fontFamily.action = #selector(fontChosen(_:))
        fontFamily.setAccessibilityLabel("Font")
        SettingsRow.mark(fontFamily, AppSettings.Key.fontName)

        fontSizeStepper.minValue = AppSettings.fontSizes.lowerBound
        fontSizeStepper.maxValue = AppSettings.fontSizes.upperBound
        fontSizeStepper.increment = 1
        fontSizeStepper.valueWraps = false
        fontSizeStepper.target = self
        fontSizeStepper.action = #selector(fontSizeStepped(_:))
        fontSizeStepper.setAccessibilityLabel("Text size")
        SettingsRow.mark(fontSizeStepper, AppSettings.Key.fontSize)
        let size = NSStackView(views: [fontSizeField, fontSizeStepper])
        size.spacing = 6

        confirmClose.target = self
        confirmClose.action = #selector(confirmCloseToggled(_:))
        SettingsRow.mark(confirmClose, AppSettings.Key.confirmClose)
        automaticChecks.target = self
        automaticChecks.action = #selector(automaticChecksToggled(_:))
        SettingsRow.mark(automaticChecks, "SUEnableAutomaticChecks")
        checkNowButton.target = self
        checkNowButton.action = #selector(checkNowPressed(_:))
        pathButton.target = self
        pathButton.action = #selector(addToPath(_:))

        let info = Bundle.main.infoDictionary ?? [:]
        // The app's own version and build, and beside them the DuckDB inside: two independent things.
        let versions = SettingsRow.note(AppIdentity.versionLine(
            version: info["CFBundleShortVersionString"] as? String, build: info["CFBundleVersion"] as? String, duckdb: Self.bundledDuckDBVersion()))
        let updates = NSStackView(views: [automaticChecks, checkNowButton])
        updates.spacing = 12
        pathNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        pathNote.textColor = .secondaryLabelColor
        for field in [pathStatus, pathNote] {
            field.preferredMaxLayoutWidth = 340
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        pathStatus.widthAnchor.constraint(equalToConstant: 340).isActive = true

        return [SettingsRow("Appearance:", appearance), SettingsRow("Font:", fontFamily, startsGroup: false), SettingsRow("Text size:", size, startsGroup: false)]
            + workbenchRows.rows(for: .general)
            + [SettingsRow("Closing:", confirmClose),
               SettingsRow("Updates:", updates), SettingsRow(versions),
               SettingsRow("Command line:", pathStatus), SettingsRow(pathButton), SettingsRow(pathNote)]
    }

    /// Ask: the models (which one answers, getting and removing them) over the two settings of
    /// a conversation. The list is the one a database window shows as a sheet (DuckDB >
    /// Models…), here without its Done button.
    private func askPane() -> SettingsPaneViewController {
        let grid = SettingsRow.grid(workbenchRows.rows(for: .ask))
        guard let setup = ask.setup else {
            // A build without an assistant: the two settings, and why there is nothing above them.
            let none = SettingsRow.note("This copy of \(AppIdentity.name) has no model to ask: its windows are the SQL editor and the terminal.")
            SettingsRow.mark(none, AskSettings.Key.model)
            let stack = NSStackView(views: [none, grid])
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 16
            return SettingsPaneViewController(.ask, content: stack)
        }
        let models = ModelsViewController(setup: setup)
        self.models = models
        let document = TopDownView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(models.view)
        models.view.pin(to: document)
        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = document
        scroll.setAccessibilityLabel("Models")
        SettingsRow.mark(scroll, AskSettings.Key.model)
        let height = scroll.heightAnchor.constraint(equalToConstant: 300)
        modelsHeight = height
        modelsDocument = document
        let line = NSBox()
        line.boxType = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        for view in [scroll, line, grid] as [NSView] { content.addSubview(view) }
        // The line and the two settings begin where the words of the list begin, which stand in from its edges.
        let inset: CGFloat = 22
        NSLayoutConstraint.activate([
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            scroll.widthAnchor.constraint(equalTo: document.widthAnchor),
            height,
            scroll.topAnchor.constraint(equalTo: content.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            line.topAnchor.constraint(equalTo: scroll.bottomAnchor),
            line.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: inset),
            line.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -inset),
            grid.topAnchor.constraint(equalTo: line.bottomAnchor, constant: 18),
            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: inset),
            grid.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -inset),
            grid.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        // (The list brings its own room at the top and the sides.)
        let pane = SettingsPaneViewController(.ask, content: content, top: 0, sides: 0)
        pane.beforeMeasuring = { [weak self] in self?.measureModels() }
        // A download that begins, a model that arrives or goes: the list is taller or shorter, and so is the window.
        modelsToken = setup.observe { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.fit(animated: false) } }
        }
        return pane
    }

    /// The list of models is shown whole, up to a height beyond which it scrolls.
    private func measureModels() {
        guard let document = modelsDocument, let height = modelsHeight else { return }
        document.layoutSubtreeIfNeeded()
        let wanted = min(ceil(document.fittingSize.height), Self.tallestModelList)
        if height.constant != wanted { height.constant = wanted }
    }

    /// Families that have a fixed-pitch regular face, by name.
    private static func monospacedFamilies() -> [String] {
        let manager = NSFontManager.shared
        return manager.availableFontFamilies.filter { family in
            guard !family.hasPrefix("."), let font = NSFont(name: family, size: 12) ?? manager.font(withFamily: family, traits: [], weight: 5, size: 12) else { return false }
            return font.isFixedPitch
        }.sorted()
    }

    /// The version in Contents/Resources/duckdb-source.json: which DuckDB is in the bundle.
    static func bundledDuckDBVersion() -> String? {
        guard let url = Bundle.main.url(forResource: "duckdb-source", withExtension: "json"), let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object["duckdbVersion"] as? String
    }

    // MARK: the controls show the settings

    private func refresh() {
        appearance.selectItem(withTitle: settings.appearance.title)
        if let name = settings.fontName, fontFamily.itemTitles.contains(name) {
            fontFamily.selectItem(withTitle: name)
        } else {
            fontFamily.selectItem(withTitle: Self.systemFontTitle)
        }
        fontSizeStepper.doubleValue = settings.fontSize
        fontSizeField.stringValue = "\(Int(settings.fontSize)) pt"
        confirmClose.state = settings.confirmClose ? .on : .off
        if let updater = updater() {
            automaticChecks.isEnabled = true
            automaticChecks.state = updater.automaticallyChecksForUpdates ? .on : .off
            checkNowButton.isEnabled = updater.canCheckForUpdates
            if canCheckObservation == nil {
                canCheckObservation = updater.observe(\.canCheckForUpdates, options: [.new]) { [weak self] updater, _ in
                    // (Sparkle changes it on the main thread; anything else waits for it.)
                    let follow: @MainActor () -> Void = { self?.checkNowButton.isEnabled = updater.canCheckForUpdates }
                    if Thread.isMainThread { MainActor.assumeIsolated { follow() } } else { DispatchQueue.main.async { follow() } }
                }
            }
        } else {
            // A build without a feed (a development build) has no updater.
            automaticChecks.isEnabled = false
            automaticChecks.state = .off
            checkNowButton.isEnabled = false
        }
    }

    @objc private func appearanceChosen(_ sender: Any?) {
        settings.appearance = AppSettings.Appearance.allCases[max(0, appearance.indexOfSelectedItem)]
    }

    @objc private func fontChosen(_ sender: Any?) {
        let title = fontFamily.titleOfSelectedItem ?? Self.systemFontTitle
        settings.fontName = title == Self.systemFontTitle ? nil : title
    }

    @objc private func fontSizeStepped(_ sender: Any?) {
        settings.fontSize = fontSizeStepper.doubleValue
    }

    @objc private func confirmCloseToggled(_ sender: Any?) {
        settings.confirmClose = confirmClose.state == .on
    }

    /// Sparkle's own setting (SUEnableAutomaticChecks in the preferences), not one of the app's.
    @objc private func automaticChecksToggled(_ sender: Any?) {
        updater()?.automaticallyChecksForUpdates = automaticChecks.state == .on
    }

    @objc private func checkNowPressed(_ sender: Any?) {
        checkNow()
    }

    // MARK: duckdb on the shell PATH

    private func refreshPathStatus() {
        pathStatus.stringValue = "Looking…"
        pathButton.isEnabled = false
        pathNote.stringValue = ""
        pathNoteRow?.isHidden = true
        PathSetup.currentState { [weak self] state in
            guard let self else { return }
            self.pathState = state
            self.pathStatus.stringValue = state.summary
            self.pathNote.stringValue = state.note
            self.pathNoteRow?.isHidden = state.note.isEmpty
            self.pathButton.isEnabled = state.canAdd
            // (The words may take more lines than "Looking…" did.)
            self.fit(animated: false)
        }
    }

    /// The person asks for it here, so nothing more is asked, except when another duckdb
    /// would be pushed aside: then the usual explanation is shown first.
    @objc private func addToPath(_ sender: Any?) {
        guard let state = pathState, state.canAdd else { return }
        if case .another(let other, let target) = state {
            let alert = NSAlert()
            alert.messageText = ShellPath.alertTitle
            alert.informativeText = ShellPath.alertText(startupFile: target.file.path, directory: target.directory, otherDuckDB: other, homeDirectory: Surroundings.home)
            alert.addButton(withTitle: "Add to PATH")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        if let problem = PathSetup.add(state) {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "duckdb could not be added to your PATH"
            alert.informativeText = problem
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
        refreshPathStatus()
    }
}
