// A database window's part in session restoration (ARCHITECTURE.md, "Session restoration"):
// what it is as a `WindowState`, coming back from one, the line it shows when something of
// the last session could not come back, the question when it is closed, and Save Database As.
import AppKit
import DuckDBEngine
import UniformTypeIdentifiers
import Workbench

/// One calm line under the editor (over the results, when there are any) with a few buttons: a database file that is gone or in use,
/// tables that were in memory, a session that could not be read.
final class WindowNoticeBar: NSView {
    struct Action {
        var title: String
        var run: () -> Void
    }
    private let label = WorkbenchTheme.label("", size: 12, color: .labelColor)
    private let icon = NSImageView()
    private let buttons = NSStackView()
    private let dismissButton = NSButton()
    private var actions: [Action] = []
    private var onDismiss: (() -> Void)?
    private var height: NSLayoutConstraint!

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        icon.translatesAutoresizingMaskIntoConstraints = false
        buttons.spacing = 6
        buttons.translatesAutoresizingMaskIntoConstraints = false
        buttons.setContentCompressionResistancePriority(.required, for: .horizontal)
        dismissButton.image = WorkbenchTheme.symbol("xmark", "Dismiss", size: 9, weight: .semibold)
        dismissButton.isBordered = false
        dismissButton.contentTintColor = .secondaryLabelColor
        dismissButton.target = self
        dismissButton.action = #selector(dismissPressed(_:))
        dismissButton.translatesAutoresizingMaskIntoConstraints = false
        dismissButton.setAccessibilityLabel("Dismiss")
        let line = WorkbenchTheme.separator()
        for sub in [icon, label, buttons, dismissButton, line] as [NSView] { addSubview(sub) }
        height = heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            height,
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            buttons.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 10),
            buttons.centerYAnchor.constraint(equalTo: centerYAnchor),
            dismissButton.leadingAnchor.constraint(equalTo: buttons.trailingAnchor, constant: 8),
            dismissButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            dismissButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            dismissButton.widthAnchor.constraint(equalToConstant: 16),
            line.leadingAnchor.constraint(equalTo: leadingAnchor),
            line.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        isHidden = true
        setAccessibilityRole(.group)
        setAccessibilityLabel("Notice")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = NSColor.systemYellow.withAlphaComponent(WorkbenchTheme.isDark(effectiveAppearance) ? 0.10 : 0.14).cgColor
    }

    private(set) var text = ""

    /// - Parameter onDismiss: `nil` for a line that stays until what it is about is settled.
    func show(_ text: String, symbol: String = "info.circle", actions: [Action] = [], onDismiss: (() -> Void)? = nil) {
        self.text = text
        self.actions = actions
        self.onDismiss = onDismiss
        label.stringValue = text
        label.toolTip = text
        icon.image = WorkbenchTheme.symbol(symbol, "Notice", size: 13)
        icon.contentTintColor = .secondaryLabelColor
        buttons.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (index, action) in actions.enumerated() {
            let button = NSButton(title: action.title, target: self, action: #selector(actionPressed(_:)))
            button.controlSize = .small
            button.bezelStyle = .rounded
            button.tag = index
            buttons.addArrangedSubview(button)
        }
        dismissButton.isHidden = onDismiss == nil
        height.constant = 34
        isHidden = false
    }

    func hide() {
        text = ""
        actions = []
        height.constant = 0
        isHidden = true
    }

    var actionTitles: [String] { actions.map(\.title) }

    @objc private func actionPressed(_ sender: NSButton) {
        guard actions.indices.contains(sender.tag) else { return }
        actions[sender.tag].run()
    }

    @objc private func dismissPressed(_ sender: Any?) {
        let dismissed = onDismiss
        hide()
        dismissed?()
    }
}

extension StoredRect {
    init(_ rect: NSRect) { self.init(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height) }
    var rect: NSRect { NSRect(x: x, y: y, width: width, height: height) }
}

extension DatabaseReference {
    var location: DatabaseLocation {
        if let path, kind == .file || kind == .scratchFile { return .file(URL(fileURLWithPath: path)) }
        return .memory
    }
}

extension DatabaseWindowController {
    // MARK: what the window is

    /// The window as the session store keeps it. (Which windows are tabs of one window is
    /// the coordinator's to add: it sees all of them.)
    var windowState: WindowState {
        var state = WindowState(id: stateID, database: reference, workspace: model.workspaceKey ?? workspaceKey)
        state.database.readOnly = model.options.readOnly ? true : nil
        state.mode = (machine.isSwitching ? targetModeForState : machine.mode).rawValue
        state.surface = surfaces.hasAsk ? surfaces.surface.rawValue : nil
        state.frame = normalFrame.map(StoredRect.init)
        state.screen = window.screen?.localizedName
        state.isFullScreen = window.styleMask.contains(.fullScreen) ? true : nil
        state.isMiniaturized = window.isMiniaturized ? true : nil
        state.sidebarWidth = sidebarWidth.map(Double.init)
        state.sidebarCollapsed = sidebarIsCollapsedForState ? true : nil
        state.sidebarUserDecided = sidebarRule.userDecided
        state.editorHeight = editorHeight.map(Double.init)
        state.showsColumnExplorer = results.isExplorerWanted
        state.resultStore = resultStoreName
        state.lostTables = showsLostTables ? true : nil
        state.hasTables = holdsTables ? true : nil
        return state
    }

    /// The frame, the dividers and the mode changed: told to whoever keeps the state.
    func stateChanged(_ urgency: SessionStore.Urgency = .soon) {
        guard !isClosedForState, !vanished, !gate.isQuitting else { return }
        if !window.styleMask.contains(.fullScreen), !window.isMiniaturized, window.isVisible { normalFrame = window.frame }
        onStateChange?(self, urgency)
    }

    /// The caret, the scroll position and what the pane shows go into the tab, to be kept
    /// with its text: called about once a second for the window in front, and before anything is written for good.
    func rememberEditorState() {
        if machine.mode == .editor, let kept = sidebar.stateToKeep {
            model.sidebarExpanded = kept.expanded
            model.sidebarSelection = kept.selection
        }
        guard machine.mode == .editor, let tab = model.selectedTab, let editor = queryArea.editor else { return }
        let range = editor.selectedRange
        let selection = range.location..<(range.location + range.length)
        let scrolled = queryArea.rememberScroll()
        let pane = results.showsExecution ? "execution" : nil
        guard scrolled || tab.selection != selection || tab.savedPaneMode != pane else { return }
        tab.selection = selection
        tab.savedPaneMode = pane
        model.scheduleSave()
    }

    /// The pane of the tab in front shows the side it showed (once per tab, when it is first
    /// in front). The editor's scroll position is the editor's to put back: it is given it
    /// with the tab's text (`QueryAreaViewController.editor(for:)`).
    func restoreEditorScroll() {
        guard let tab = model.selectedTab, !scrolledTabs.contains(tab.id), queryArea.editor != nil else { return }
        scrolledTabs.insert(tab.id)
        if tab.savedPaneMode == "execution" { results.showsExecution = true }
    }

    // MARK: coming back

    /// The frame and the dividers of the last session, before the window is shown.
    func apply(_ state: WindowState) {
        if let frame = state.frame {
            let screens = NSScreen.screens.map { StoredRect($0.visibleFrame) }
            window.setFrame(frame.fitted(to: screens).rect, display: false)
            normalFrame = window.frame
        }
        restoredSidebarWidth = state.sidebarWidth.map { CGFloat($0) }
        restoredEditorHeight = state.editorHeight.map { CGFloat($0) }
        if let explorer = state.showsColumnExplorer { results.isExplorerWanted = explorer }
        showsLostTables = state.lostTables == true
        windowHadTables = state.hasTables == true
    }

    /// Opens the database of a window that came back. A file that is gone is never made anew
    /// (DuckDB would create it): the window stays, with its tabs and texts, and says so.
    func startRestored() async {
        if let file = model.location.fileURL, reference.kind == .file, !FileManager.default.fileExists(atPath: file.path) {
            model.fail("The file is not at \(file.path) any more.")
            showMissingFile(inUse: false)
            results.reload()
            return
        }
        // The scratch file is the app's own, under Caches, which the system may clear: the
        // database then starts empty, and the window says so.
        if let file = model.location.fileURL, reference.kind == .scratchFile, !FileManager.default.fileExists(atPath: file.path), windowHadTables {
            scratchFileIsGone = true
        }
        if machine.mode == .terminal { restoredPreamble = "The terminal’s scrollback is not restored: this is a new session on \(model.title)." }
        do {
            try await start()
            showStandingNotice()
        } catch {
            if case EngineError.cannotOpen(_, let readOnlyWouldWork) = error { showMissingFile(inUse: true, offersReadOnly: readOnlyWouldWork) } else {
                showMissingFile(inUse: true, offersReadOnly: false, reason: (error as? EngineError)?.description ?? error.localizedDescription)
            }
            results.reload()
        }
    }

    /// The line for a database that could not be opened again: Locate…, Open Read-Only, Close.
    func showMissingFile(inUse: Bool, offersReadOnly: Bool = false, reason: String? = nil) {
        guard gate.allows("notice") else { return }
        let name = model.location.fileURL?.lastPathComponent ?? model.title
        var actions: [WindowNoticeBar.Action] = []
        if offersReadOnly { actions.append(.init(title: "Open Read-Only") { [weak self] in self?.retryOpen(readOnly: true) }) }
        if inUse { actions.append(.init(title: "Try Again") { [weak self] in self?.retryOpen(readOnly: nil) }) }
        if reference.kind == .file { actions.append(.init(title: "Locate…") { [weak self] in self?.locateDatabase() }) }
        actions.append(.init(title: "Close") { [weak self] in self?.window.performClose(nil) })
        let text: String
        if let reason { text = "“\(name)” could not be opened: \(reason.split(whereSeparator: \.isNewline).first.map(String.init) ?? reason) Your query tabs are kept." }
        else if inUse { text = "“\(name)” is in use by another program. Your query tabs are kept." }
        else { text = "“\(name)” is not where it was. Your query tabs are kept." }
        noticeBar.show(text, symbol: "questionmark.folder", actions: actions)
    }

    private func retryOpen(readOnly: Bool?) {
        Task {
            do {
                try await reopen(readOnly: readOnly)
                noticeBar.hide()
                showCatalogForState()
                showStandingNotice()
                stateChanged(.now)
            } catch {
                if case EngineError.cannotOpen(_, let readOnlyWouldWork) = error { showMissingFile(inUse: true, offersReadOnly: readOnlyWouldWork) }
                results.reload()
            }
        }
    }

    /// "Locate…": the same window, with its tabs, on the file where it is now.
    private func locateDatabase() {
        let panel = NSOpenPanel()
        panel.message = "Where is “\(model.location.fileURL?.lastPathComponent ?? model.title)” now?"
        panel.prompt = "Open"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = model.location.fileURL?.deletingLastPathComponent()
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            // (A file that another window has stays that window's.)
            if self.canRelocate?(self, url) == false { NSSound.beep(); return }
            self.model.relocate(to: url)
            self.reference = .file(url, readOnly: self.model.options.readOnly)
            self.retryOpen(readOnly: nil)
        }
    }

    /// What the window has to say once it is open: that the tables of its scratch database
    /// were in memory, with the way to the setting.
    func showStandingNotice() {
        guard gate.allows("notice") else { return }
        if scratchFileIsGone, noticeBar.isHidden {
            scratchFileIsGone = false
            noticeBar.show("\(model.title)’s database file was removed from the app’s caches; its tables are gone. Your query tabs are kept.", symbol: "exclamationmark.triangle", onDismiss: {})
            return
        }
        guard showsLostTables, noticeBar.isHidden else { return }
        noticeBar.show("\(model.title)’s tables were in memory and were not kept.", actions: [
            .init(title: "Keep Scratch Databases on Disk…") { NSApp.sendAction(Selector(("showDataSettings:")), to: nil, from: nil) },
        ], onDismiss: { [weak self] in
            self?.showsLostTables = false
            self?.stateChanged(.now)
        })
    }

    /// A line of the app's own about the session as a whole (a state that could not be read), to be dismissed.
    func showSessionNotice(_ text: String) {
        guard gate.allows("notice") else { return }
        noticeBar.show(text, symbol: "exclamationmark.triangle", onDismiss: { [weak self] in self?.showStandingNotice() })
    }

    // MARK: closing

    /// Whether the window's database holds tables: as the catalog shows while it is open, and
    /// as the stored state said while it could not be opened (its file is as it was).
    var holdsTables: Bool {
        let isOpen: Bool
        switch model.phase {
        case .open, .suspended: isOpen = true
        case .closed, .opening, .failed: isOpen = false
        }
        return CloseDecision.holdsTables(catalogShows: model.hasTables, isOpen: isOpen, lastKnown: windowHadTables)
    }

    /// The question when a scratch window is closed (never when the app quits): Keep for
    /// Later, Discard, Cancel. True when the window may close now, with `closeChoice` set.
    func askAboutScratch() -> Bool {
        guard reference.isScratch else { return true }
        let question = CloseDecision.question(isScratch: true, hasTables: holdsTables, hasText: model.hasText, inMemory: reference.kind == .memory,
                                              stored: environmentSettings.scratchCloseChoice)
        switch question {
        case .none:
            closeChoice = .discard
            return true
        case .decided(let choice):
            closeChoice = choice
            return true
        case .ask(let tablesInMemory):
            guard gate.allows("sheet") else { return false }
            let alert = scratchCloseAlert(tablesInMemory: tablesInMemory)
            closeSheet = alert
            alert.beginSheetModal(for: window) { [weak self] response in
                guard let self else { return }
                self.closeSheet = nil
                let choice: SessionSnapshot.CloseChoice
                switch response {
                case .alertFirstButtonReturn: choice = .keep
                case .alertSecondButtonReturn: choice = .discard
                case NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertThirdButtonReturn.rawValue + 1):
                    self.saveDatabaseAs(nil)
                    return
                default:
                    // Cancel, or the sheet was taken away (the app is quitting): nothing happens.
                    return
                }
                if alert.suppressionButton?.state == .on { self.environmentSettings.scratchCloseChoice = choice }
                self.closeChoice = choice
                self.confirmClose()
            }
            return false
        }
    }

    /// The question itself (also drawn for pictures, without being put up).
    func scratchCloseAlert(tablesInMemory: Bool) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = CloseDecision.title(name: model.title)
        alert.informativeText = CloseDecision.text(hasTables: model.hasTables, tablesInMemory: tablesInMemory)
        alert.addButton(withTitle: "Keep for Later")
        alert.addButton(withTitle: "Discard")
        alert.addButton(withTitle: "Cancel")
        if tablesInMemory, model.phase == .open { alert.addButton(withTitle: "Save Database As…") }
        alert.buttons[1].hasDestructiveAction = true
        // (The answer is stored for text and for scratch files; tables in memory are always asked about.)
        alert.showsSuppressionButton = !tablesInMemory
        alert.suppressionButton?.title = "Don’t ask again"
        return alert
    }

    // MARK: Save Database As

    /// File > Save Database As… (⇧⌘S; ⌘S in a scratch window): the window's own database
    /// becomes a file of the user's, and the window goes on on that file with its tabs,
    /// results and what its sessions had set up.
    @objc func saveDatabaseAs(_ sender: Any?) {
        guard machine.mode == .editor, !machine.isSwitching, model.phase == .open, model.instance != nil, window.attachedSheet == nil, gate.allows("sheet") else { NSSound.beep(); return }
        let panel = NSSavePanel()
        panel.message = "Save the database “\(model.title)” as a DuckDB file"
        panel.prompt = "Save"
        panel.nameFieldStringValue = (reference.isScratch ? model.title : model.databaseName + " copy") + ".duckdb"
        if let type = UTType(filenameExtension: "duckdb") { panel.allowedContentTypes = [type] }
        panel.allowsOtherFileTypes = true
        if reference.isScratch { panel.directoryURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            // ("Replace" was confirmed in the panel.)
            self.saveDatabase(onto: url)
        }
    }

    /// The save that the panel ends in. False when it is not begun: the file is another window's. (The engine
    /// refuses a file that it has open; a window in the Terminal has handed its file to the client there, and
    /// replaced under it the file would be gone for that window and what the client wrote with it.)
    @discardableResult
    func saveDatabase(onto url: URL) -> Bool {
        guard let instance = model.instance else { return false }
        if canRelocate?(self, url) == false {
            guard gate.allows("alert") else { return false }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "The database could not be saved"
            alert.informativeText = "“\(url.lastPathComponent)” is open in another window. Close that window first, or save under another name."
            alert.addButton(withTitle: "OK")
            alert.beginSheetModal(for: window, completionHandler: nil)
            return false
        }
        save(instance, to: url)
        return true
    }

    private func save(_ instance: Instance, to url: URL) {
        let progress = SaveProgressSheet(name: url.lastPathComponent)
        let task = Task { [weak self] in
            do {
                guard let model = self?.model, model.instance === instance else { throw EngineError.failed("The database is not open any more.") }
                let outcome = try await model.saveDatabase(to: url, replacing: true) { report in
                    Task { @MainActor in progress.show(report.fraction) }
                }
                guard let self else { return }
                self.window.endSheet(progress.window)
                await self.moveOnto(outcome)
            } catch {
                guard let self else { return }
                self.window.endSheet(progress.window)
                if error is CancellationError || !self.gate.allows("alert") { return }
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "The database could not be saved"
                alert.informativeText = (error as? EngineError)?.description ?? error.localizedDescription
                alert.addButton(withTitle: "OK")
                alert.beginSheetModal(for: self.window, completionHandler: nil)
            }
        }
        progress.onCancel = { task.cancel() }
        window.beginSheet(progress.window)
    }

    /// After a save: the instance is closed (its sessions' states are asked first), the
    /// window's model is moved onto the file and opened again; attachments, settings and
    /// variables come back as after a restart, kept results stay in their store.
    private func moveOnto(_ outcome: SaveOutcome) async {
        queryArea.rememberSelection()
        let wasScratch = reference.isScratch, oldFile = model.location.fileURL, engine = model.engine
        await model.suspendForRelocation()
        // A scratch window's kept results are in a store of its own name and stay there; a
        // file's are the file's own and go with the copy.
        if !wasScratch, resultStoreName == nil, let oldFile { _ = try? await engine.moveResultStore(fromDatabase: oldFile, toDatabase: outcome.file) }
        if wasScratch, reference.kind == .scratchFile, let oldFile { try? await engine.removeScratchDatabase(oldFile) }
        model.relocate(to: outcome.file, readOnly: false)
        reference = .file(outcome.file)
        showsLostTables = false
        noticeBar.hide()
        do {
            try await reopen()
            showCatalogForState()
        } catch {
            showMissingFile(inUse: true, offersReadOnly: false, reason: (error as? EngineError)?.description ?? error.localizedDescription)
            results.reload()
        }
        onSavedAs?(self, outcome.file)
        stateChanged(.now)
        if !outcome.notCarried.isEmpty { note("Saved, except: " + outcome.notCarried.joined(separator: " ")) }
    }
}

/// The sheet while a database is being saved: a bar and Cancel.
@MainActor
final class SaveProgressSheet: NSObject {
    let window: NSWindow
    private let bar = WorkbenchTheme.progress("Saving the database")
    var onCancel: (() -> Void)?

    init(name: String) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 96), styleMask: [.titled], backing: .buffered, defer: false)
        super.init()
        let label = WorkbenchTheme.label("Saving “\(name)”…", size: 13, weight: .semibold)
        bar.style = .bar
        bar.isIndeterminate = true
        bar.minValue = 0
        bar.maxValue = 1
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.startAnimation(nil)
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelPressed(_:)))
        cancel.keyEquivalent = "\u{1b}"
        cancel.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        for sub in [label, bar, cancel] as [NSView] { content.addSubview(sub) }
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            label.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            label.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -20),
            bar.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 10),
            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            bar.trailingAnchor.constraint(equalTo: cancel.leadingAnchor, constant: -12),
            cancel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            cancel.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            cancel.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -16),
        ])
        window.contentView = content
    }

    func show(_ fraction: Double?) {
        guard let fraction else { return }
        if bar.isIndeterminate { bar.stopAnimation(nil); bar.isIndeterminate = false }
        bar.doubleValue = fraction
    }

    @objc private func cancelPressed(_ sender: Any?) { onCancel?() }
}
