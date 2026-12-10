// The database windows of the app as a whole: which are open, opening a database (one window
// per file), the menus and shortcuts of the UI mode, and the Extensions window. The app's
// delegate (App.swift) owns one coordinator and calls it at a few marked places; everything
// else about the UI mode starts here.
import AppKit
import DuckDBEngine
import DuckDBEngineMock
import LauncherCore
import UniformTypeIdentifiers
import Workbench

/// Which engine the windows get: the one that is linked in, or, for developing the interface,
/// the mock with its canned data (`DuckDB --mock-engine`). The one place where that is decided.
enum EngineChoice {
    static let mockArgument = "--mock-engine"

    static var isMock: Bool { CommandLine.arguments.contains(mockArgument) }

    /// - Parameter scratchDirectory: where scratch databases are: under Application Support,
    ///   not under Caches (which the system may clear): they hold tables of the user's.
    static func make(resultStoreDirectory: URL, scratchDirectory: URL? = nil) throws -> Engine {
        isMock ? MockEngine() : try LocalEngine(configuration: .init(resultStoreDirectory: resultStoreDirectory,
                                                                     temporaryDirectory: resultStoreDirectory.deletingLastPathComponent().appendingPathComponent("tmp", isDirectory: true),
                                                                     scratchDirectory: scratchDirectory))
    }
}

@MainActor
final class WorkbenchCoordinator: NSObject, NSMenuItemValidation, NSMenuDelegate {
    let appSettings: AppSettings
    let settings: WorkbenchSettings
    private(set) var windows: [DatabaseWindowController] = []
    private var environment: WorkbenchEnvironment?
    private var engineFailure: String?
    private let makeEnvironment: () throws -> WorkbenchEnvironment
    private var extensionsWindow: ExtensionsWindowController?
    /// Instances of windows that have closed and are still being closed.
    private var closing: [Task<Void, Never>] = []
    /// The questions at launch are over: windows may open. Files that were asked for before wait.
    private var isReady = false
    private var waitingFiles: [URL] = []
    private let recentMenu = NSMenu(title: "Open Recent")
    /// Query > Earlier Results: the list of the front tab's earlier results, as the button at the end of their strip has it.
    private let earlierResultsMenu = NSMenu(title: ResultStackView.listTitle)

    /// How a window is put up, when not in the usual way: the off-screen harness places every
    /// window outside the screens and the app is never activated.
    var placeWindow: ((NSWindow) -> Void)?

    private func present(_ controller: DatabaseWindowController, inFront: Bool) {
        if let placeWindow {
            placeWindow(controller.window)
        } else if inFront {
            controller.show()
            NSApp.activate(ignoringOtherApps: true)
        } else {
            controller.window.orderFront(nil)
        }
    }

    /// A database window has closed (the app may have no window left).
    var onWindowClosed: (() -> Void)?
    /// File > New Terminal Window, and what replaces a database window when there is no engine.
    var openTerminalWindow: (() -> Void)?

    init(appSettings: AppSettings, settings: WorkbenchSettings = WorkbenchSettings(), makeEnvironment: @escaping () throws -> WorkbenchEnvironment) {
        self.appSettings = appSettings
        self.settings = settings
        self.makeEnvironment = makeEnvironment
        super.init()
        recentMenu.delegate = self
        earlierResultsMenu.delegate = self
        fillEarlierResults(with: [])
    }

    var isEmpty: Bool { windows.isEmpty }

    /// Terminal sessions that run inside database windows (for the question before quitting).
    var runningTerminalSessions: Int { windows.filter(\.terminalIsRunning).count }

    /// The engine and everything else the windows share, made when the first window is.
    private func sharedEnvironment() -> WorkbenchEnvironment? {
        if let environment { return environment }
        guard engineFailure == nil else { return nil }
        do {
            var made = try makeEnvironment()
            // (One gate for the whole app: the terminal windows ask the same one.)
            made.quitGate = quitGate
            environment = made
            // The state of the last run is read before anything can be written over it.
            loadedSession = made.sessionStore?.load()
            sessionLoaded = made.sessionStore != nil
            // Result stores of databases that were not opened for a month are removed, off the main thread; all
            // of them when results are not kept between launches.
            let engine = made.engine, days = KeptResults.sweepAtLaunch(keepsBetweenLaunches: settings.keepResultsBetweenLaunches)
            Task.detached(priority: .utility) { await engine.removeResultStores(unusedForDays: days) }
            return made
        } catch {
            engineFailure = (error as? EngineError)?.description ?? error.localizedDescription
            NSLog("DuckDB: the engine of the database windows did not start: %@", engineFailure ?? "")
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "The database windows are not available"
            alert.informativeText = "DuckDB could not be started inside the app (\(engineFailure ?? "")). Terminal windows work as before."
            alert.addButton(withTitle: "OK")
            alert.runModal()
            return nil
        }
    }

    // MARK: launch

    /// Called when the questions at launch are over. True when a database window was opened
    /// (the windows of the last session, or a new one in the editor); false when the app
    /// should open its terminal window as before: the setting says Terminal and nothing came
    /// back, or a test types into the first window.
    func openFirstWindow(testInput: [String]) -> Bool {
        // (What there is to say about the session is said in the first window there is: no window came back when it could not be read.)
        defer { showPendingNotice() }
        makeReady(restoring: testInput.isEmpty)
        if !windows.isEmpty { return true }
        guard testInput.isEmpty, settings.defaultMode == .editor else { return false }
        return openScratchWindow() != nil
    }

    /// The database windows may open from here on: the windows of the last session come
    /// back, and the files the app was asked for before this are opened. No window is made
    /// when there is neither (a run that only looked for updates and is then asked for a
    /// terminal window gets that window alone).
    func makeReady(restoring: Bool = true) {
        isReady = true
        // Archives that were unpacked and not used for a week go now (like the result stores), off the main thread.
        Task.detached(priority: .utility) { AskArchive.sweep() }
        let files = waitingFiles
        waitingFiles = []
        defer { showPendingNotice() }
        if restoring { restoreSession() }
        if !files.isEmpty { open(files) }
    }

    /// Files and folders the app is asked to open, wherever from: File > Open…, the Finder, a
    /// drop on the Dock icon, Open Recent. Each is taken for what it is (Workbench.OpenPlan):
    /// a database file is a database window, a file of SQL a query tab, and everything else
    /// goes, together, to the conversation of the window in front, as if dropped on it.
    func open(_ urls: [URL], readOnly: Bool = false) {
        // (The clean-up of a quit keeps the run loop going: what arrives then, from the Finder or the Dock, opens nothing.)
        guard !isQuitting else { return }
        guard isReady else { waitingFiles += urls; return }
        let plan = OpenPlan(urls)
        guard !plan.isEmpty else { return }
        let conversationTook = !plan.forAsk.isEmpty && handOver(plan.forAsk)
        for file in plan.queries { openInTab(file, text: nil, showingEditor: OpenPlan.queriesShowTheEditor(conversationTookFiles: conversationTook)) }
        for file in plan.databases { open(file, readOnly: readOnly) }
        if !plan.missing.isEmpty {
            settings.recentDatabases = settings.recentDatabases.filter { path in !plan.missing.contains { $0.path == (path as NSString).standardizingPath } }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = plan.missing.count == 1 ? "“\(plan.missing[0].lastPathComponent)” could not be found" : "\(plan.missing.count) items could not be found"
            alert.informativeText = plan.missing.count == 1 ? "There is nothing at \(plan.missing[0].path) any more." : plan.missing.map(\.path).joined(separator: "\n")
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }

    /// Files and folders that are not databases: to the conversation of the window in front
    /// (the window that was in front last, when another kind of window is), exactly as a
    /// drop on it. A window that shows its SQL editor gets a query tab per item instead, as
    /// it always did for a file opened with the app; with no database window, or with one in
    /// Terminal mode, a new window takes them.
    /// True when the conversation took them.
    @discardableResult
    private func handOver(_ urls: [URL]) -> Bool {
        let front = frontDatabaseWindow ?? windows.last
        func canAsk(_ window: DatabaseWindowController) -> Bool {
            window.surfaces.hasAsk && window.surfaces.services.setup?.activeModel != nil
        }
        var route = OpenPlan.askRoute(hasWindow: front != nil,
                                      inTerminal: front.map { $0.machine.mode != .editor || $0.machine.isSwitching } ?? false,
                                      showsAsk: front?.surfaces.surface == .ask,
                                      canAsk: front.map(canAsk) ?? false)
        var target = front
        if route == .newWindow {
            guard let made = openScratchWindow(mode: .editor) else { return false }
            target = made
            route = OpenPlan.askRoute(hasWindow: true, inTerminal: false, showsAsk: made.surfaces.surface == .ask, canAsk: canAsk(made))
        }
        guard let target else { return false }
        if route == .conversation, target.surfaces.ask?.dropped(urls) == true {
            if placeWindow == nil {
                target.window.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
            for url in urls { settings.noteOpened(url) }
            return true
        }
        for url in urls {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            openInTab(url, text: OpenPlan.query(for: url, isFolder: isDirectory.boolValue), in: target)
            settings.noteOpened(url)
        }
        return false
    }

    // MARK: windows

    private var frontDatabaseWindow: DatabaseWindowController? {
        let front = NSApp.keyWindow ?? NSApp.mainWindow
        return windows.first { $0.window === front }
    }

    /// The window in front is a database window (Cmd-T is a query tab there, App.swift).
    var databaseWindowIsInFront: Bool { frontDatabaseWindow != nil }
    /// The window in front shows its Ask surface (⌘T is a new conversation there).
    var frontWindowIsAsking: Bool { frontDatabaseWindow?.isAsking ?? false }
    var frontWindowIsInEditorMode: Bool { frontDatabaseWindow.map { $0.machine.mode == .editor && !$0.machine.isSwitching } ?? false }

    /// The window of a file that is open already. One instance per file: opening it again
    /// brings this window forward.
    private func window(for file: URL) -> DatabaseWindowController? {
        let key = TabStore.key(forFile: file)
        return windows.first { $0.model.location.fileURL.map(TabStore.key(forFile:)) == key }
    }

    /// A new window on a database without a file of the user's: "Scratch N", in memory, or
    /// with the setting in a scratch file of the engine's that is called `scratch_N`.
    @discardableResult
    private func openScratchWindow(asTabOf host: NSWindow? = nil, mode: WindowMode? = nil) -> DatabaseWindowController? {
        guard !isQuitting else { return nil }      // (before a scratch file is made for it)
        guard let environment = sharedEnvironment() else {
            openTerminalWindow?()
            return nil
        }
        let taken = windows.compactMap { $0.reference.isScratch ? $0.reference.scratchNumber : nil }.max() ?? 0
        var number = max(environment.sessionStore?.current.nextScratchNumber ?? 1, taken + 1)
        var reference = DatabaseReference(kind: .memory, scratchNumber: number)
        if settings.keepScratchOnDisk {
            // (A name that is taken, by a scratch file no window state knows of: the next number.)
            for _ in 0..<20 {
                if let file = try? environment.engine.newScratchDatabase(named: "scratch_\(number)") {
                    reference = DatabaseReference(kind: .scratchFile, path: file.path, scratchNumber: number)
                    break
                }
                number += 1
                reference.scratchNumber = number
            }
        }
        return openWindow(WindowState(database: reference, workspace: SessionSnapshot.scratchKey()), asTabOf: host, mode: mode)
    }

    /// A window for `state`: a new one, or (`restoring`) one of the last session, which comes
    /// up at once with its tabs and texts and opens its database behind them.
    @discardableResult
    private func openWindow(_ state: WindowState, asTabOf host: NSWindow? = nil, mode: WindowMode? = nil, restoring: Bool = false) -> DatabaseWindowController? {
        // No window is made while the app quits: the session is written, the windows are gone and the engine is closing.
        guard !isQuitting else { return nil }
        guard let environment = sharedEnvironment() else {
            openTerminalWindow?()
            return nil
        }
        let neighbour = host == nil ? (frontDatabaseWindow ?? windows.last)?.window : nil
        let controller = DatabaseWindowController(environment: environment, location: state.database.location, readOnly: state.database.readOnly ?? false,
                                                  mode: mode ?? state.mode.flatMap(WindowMode.init(rawValue:)) ?? settings.defaultMode, neighbour: neighbour, state: state, restoring: restoring)
        windows.append(controller)
        // (A launch that did not read the last session: kept results that no tab here claims are not removed.)
        if loadedSession?.notice != nil { controller.model.purgesUnclaimedResults = false }
        controller.onClose = { [weak self] closed in self?.windowClosed(closed) }
        controller.onNewWindowTab = { [weak self] controller in self?.newWindowForTab(of: controller.window) }
        controller.onShowExtensions = { [weak self] controller, name in self?.showExtensions(for: controller, install: name) }
        controller.onStateChange = { [weak self] _, urgency in self?.syncWindows(urgency) }
        controller.canRelocate = { [weak self] controller, file in self?.window(for: file).map { $0 === controller } ?? true }
        controller.onSavedAs = { [weak self] _, file in self?.settings.noteOpened(file) }
        controller.onInstanceChange = { [weak self] controller in
            if let extensions = self?.extensionsWindow, extensions.owner === controller { extensions.attach(controller) }
        }
        controller.onOpenFiles = { [weak self] in self?.openFiles(nil) }
        controller.surfaces.askArea?.recentPaths = { [weak self] in self?.settings.recentDatabases ?? [] }
        controller.surfaces.askArea?.onOpenRecent = { [weak self] path in self?.open([URL(fileURLWithPath: path)]) }
        if let host, host.tabbingIdentifier == controller.window.tabbingIdentifier {
            // (After the tabs that are there: a window with tabs comes back in their order.)
            if let group = host.tabGroup, group.windows.count > 1 { group.addWindow(controller.window) } else { host.addTabbedWindow(controller.window, ordered: .above) }
        }
        if restoring {
            present(controller, inFront: false)
            let task = Task { await controller.startRestored() }
            restoreTasks.append(task)
        } else {
            present(controller, inFront: true)
            Task { await self.start(controller) }
        }
        syncWindows(.now)
        return controller
    }

    private func start(_ controller: DatabaseWindowController) async {
        do {
            try await controller.start()
            if let file = controller.model.location.fileURL, !controller.reference.isScratch { settings.noteOpened(file) }
        } catch {
            openFailed(controller, error)
        }
    }

    /// The database could not be opened: say why on the window, offer what may help, and close
    /// the window when nothing does.
    private func openFailed(_ controller: DatabaseWindowController, _ error: Error) {
        guard !isQuitting else { return }
        if case EngineError.alreadyOpen(let file) = error {
            // Its own window, or the window that has it attached (`Engine.openInstance(at:)`), comes forward.
            let holder = sharedEnvironment()?.engine.openInstance(at: file)
            if let existing = window(for: file) ?? windows.first(where: { holder != nil && $0.model.instance === holder }), existing !== controller {
                controller.window.close()
                existing.window.makeKeyAndOrderFront(nil)
                if existing.model.location.fileURL.map(TabStore.key(forFile:)) != TabStore.key(forFile: file) {
                    existing.note(OpenPlan.noteForFileHeld(name: file.lastPathComponent, windowFile: existing.model.location.fileURL, asked: file))
                }
                return
            }
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "“\(controller.model.databaseName)” could not be opened"
        alert.informativeText = (error as? EngineError)?.description ?? error.localizedDescription
        var offersReadOnly = false
        if case EngineError.cannotOpen(_, readOnlyWouldWork: true) = error {
            offersReadOnly = true
            alert.addButton(withTitle: "Open Read-Only")
        }
        alert.addButton(withTitle: offersReadOnly ? "Cancel" : "OK")
        alert.beginSheetModal(for: controller.window) { [weak self, weak controller] response in
            guard let self, let controller else { return }
            guard offersReadOnly, response == .alertFirstButtonReturn else {
                controller.window.close()
                return
            }
            Task {
                do {
                    try await controller.reopen(readOnly: true)
                    if let file = controller.model.location.fileURL { self.settings.noteOpened(file) }
                } catch {
                    self.openFailed(controller, error)
                }
            }
        }
    }

    private func windowClosed(_ controller: DatabaseWindowController) {
        // (While quitting no window is closed by anybody: the state stays as it was written.)
        guard !isQuitting else { return }
        windows.removeAll { $0 === controller }
        if let task = controller.closing { closing.append(task) }
        // Closed by the user (quitting closes no window): a database file keeps its tabs for
        // when it is opened again; a scratch window is kept for later or discarded, as was chosen.
        if let store = environment?.sessionStore {
            var removals: [SessionSnapshot.Removal] = []
            let state = controller.windowState, choice = controller.closeChoice
            store.update(.now) { snapshot in
                if let index = snapshot.windows.firstIndex(where: { $0.id == state.id }) { snapshot.windows[index] = state }
                removals = snapshot.closeWindow(state.id, choice: choice)
            }
            let engine = environment?.engine, closing = controller.closing
            let files = removals.compactMap(\.scratchFile).map { URL(fileURLWithPath: $0) }
            if !files.isEmpty, let engine {
                Task {
                    await closing?.value
                    for file in files { try? await engine.removeScratchDatabase(file) }
                }
            }
            syncWindows(.now)
        }
        if extensionsWindow?.owner === controller { extensionsWindow?.attach(frontDatabaseWindow ?? windows.last) }
        onWindowClosed?()
    }

    /// A file that is not a database, in a new query tab of the window in front (a new
    /// in-memory window when there is none): `text` when given (the statement that reads a
    /// data file), else the file's own text (a file of SQL).
    private func openInTab(_ file: URL, text given: String?, in target: DatabaseWindowController? = nil, showingEditor: Bool = true) {
        guard !isQuitting else { return }
        let text: String
        if let given {
            text = given
        } else {
            // (Read whole, here: only what is text and of a size a query tab is for. QueryFile.)
            let contents: String
            switch QueryFile.read(file) {
            case .success(let read): contents = read
            case .failure(let refusal):
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "“\(file.lastPathComponent)” could not be opened"
                alert.informativeText = refusal.text
                alert.addButton(withTitle: "OK")
                alert.runModal()
                return
            }
            text = contents
            settings.noteOpened(file)
        }
        // (A window in Terminal mode has no query tabs: another window's, or a new window.)
        let inEditor: (DatabaseWindowController) -> Bool = { $0.machine.mode == .editor && !$0.machine.isSwitching }
        guard let window = [target, frontDatabaseWindow, windows.last(where: inEditor)].compactMap({ $0 }).first(where: inEditor) ?? openScratchWindow(mode: .editor) else { return }
        window.openQuery(text, title: file.deletingPathExtension().lastPathComponent)
        // The tab is in the SQL editor: that is what the window shows now.
        if showingEditor, window.surfaces.surface != .sql { window.surfaces.show(.sql) }
    }

    /// Opens a database file in a window of its own, or brings its window forward. The file
    /// is taken for a database without a look at it (a file that does not exist yet is made
    /// by DuckDB): what the app is asked to open goes through `open(_:readOnly:)` above.
    func open(_ file: URL, readOnly: Bool = false, asTabOf host: NSWindow? = nil) {
        guard !isQuitting else { return }
        if let existing = window(for: file) {
            existing.window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            // Opened once more: the first of the recent ones again. And asked for read-only, which it is not: said.
            if !existing.reference.isScratch { settings.noteOpened(file) }
            if let note = OpenPlan.noteForOpenDatabase(name: file.lastPathComponent, askedReadOnly: readOnly, isReadOnly: existing.model.options.readOnly) {
                existing.showSessionNotice(note)
            }
            return
        }
        // A window that was closed a moment ago may still be letting go of this very file
        // (its instance closes after the window has gone): opened now, the file would be
        // "already open". The closings are waited for first; they take moments.
        let pending = closing
        let state = WindowState(database: .file(file, readOnly: readOnly), workspace: TabStore.key(forFile: file))
        guard !pending.isEmpty else {
            openWindow(state, asTabOf: host)
            return
        }
        Task { [weak self] in
            for task in pending { await task.value }
            self?.closing.removeAll { pending.contains($0) }
            self?.openWindow(state, asTabOf: host)
        }
    }

    // MARK: quitting

    /// The whole of a quit, in its order (applicationWillTerminate; the check of the quit goes through
    /// it as well): every window leaves the screen at once, the terminals are hung up, then the
    /// clean-up nobody sees. How long each step took is in the quit log (`QuitClock`).
    func quit(with terminals: [TerminalWindowController] = []) {
        vanish(with: terminals.map(\.window))      // nothing shows or moves while the clean-up runs
        QuitClock.done("windows gone")
        for terminal in terminals { terminal.hangUp() }
        AskServices.stopDownloadsForExit()      // a model that is being downloaded stops where it is; nothing is waited for
        QuitClock.done("hang-ups")
        shutDown()      // texts written, instances closed
        haltEngineForExit()      // nothing of the engine is at work or starting when the process exits
        QuitClock.done("engine at rest")
        QuitClock.report()
    }

    /// The app is quitting: every text is written, every instance closed (so that no result
    /// store is left behind), within a few seconds at most.
    func shutDown() {
        // Everything is kept for the next launch: the windows as they are on screen now, then
        // what closing the instances has to add (the sessions' last states), then on disk for
        // good. The windows are gone from the screen before any of the closing begins, and
        // nothing shows or changes after that (`QuitGate`): quitting is silent to the eye.
        vanish()
        for window in windows { window.prepareToQuit() }
        QuitClock.done("texts")
        let models = windows.map(\.model)
        let pending = closing
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            for task in pending { await task.value }
            await withTaskGroup(of: Void.self) { group in
                for model in models { group.addTask { await model.close() } }
            }
            done.signal()
            DispatchQueue.main.async {}      // the run loop below looks again now, not at the end of its 20 ms
        }
        // The closing runs on the engine's queues and the main actor: the run loop is kept
        // going while it is waited for.
        let deadline = Date().addingTimeInterval(5)
        var closed = done.wait(timeout: .now()) == .success
        while !closed, Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
            closed = done.wait(timeout: .now()) == .success
        }
        QuitClock.done("databases closed")
        // (In order only when the databases did close: given up on after the five seconds, their last states are not in it.)
        environment?.sessionStore?.update(.now) { $0.endedCleanly = closed }
        environment?.sessionStore?.flush()
        // A quit in good order is not a launch that died while restoring: the marker of a
        // restore that had not yet been idle for its three seconds goes with it. (Left there,
        // two launches that were each quit at once made the third start with a new window
        // and the session set aside, as after two crashes.)
        environment?.sessionStore?.restoringSettled()
        QuitClock.done("session written")
        // The state is on disk; now the engine as a whole ends in good order (every instance
        // closed, nothing of it at work when the process exits), for at most two seconds.
        if let engine = environment?.engine {
            let ended = DispatchSemaphore(value: 0)
            Task.detached {
                await engine.shutdown()
                ended.signal()
                DispatchQueue.main.async {}
            }
            let limit = Date().addingTimeInterval(2)
            while ended.wait(timeout: .now()) == .timedOut, Date() < limit {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
            }
        }
        QuitClock.done("engine closed")
    }

    /// The last thing before the process exits, after `shutDown()` (a quit; an update's
    /// relaunch, which Sparkle makes by quitting the app, so it comes through here as well).
    /// Whatever of the engine is still at work, or only starting (a quit within the first
    /// moments of a launch: the engine is being made, a database is being opened), is brought
    /// to a halt while DuckDB is still whole: without this, exit() took DuckDB's globals away
    /// under a thread that was using them, and the quit ended in a crash report. Also without
    /// an environment: the engine may be on its way. After an orderly shutdown there is
    /// nothing left for it to do. `LocalEngine.haltForExit` is the local engine's alone (it
    /// is not in the contract); nothing of the engine may be asked afterwards, not even the
    /// syntax: the caller exits.
    /// (Not in Sparkle's will-relaunch hook itself: the app does not exit there, the orderly
    /// close still has to run, and an installation can still fail and leave the app running.)
    nonisolated func haltEngineForExit() {
        LocalEngine.haltForExit(within: 3)
    }

    /// Quit was chosen (by the person: not for an update's relaunch, not at logout). Scratch
    /// databases whose tables are in memory lose them: asked once for all of them, with the
    /// way to keep them. False when the app should not quit now.
    func mayQuit() -> Bool {
        let losing = windows.filter { $0.reference.kind == .memory && $0.model.hasTables }
        guard !losing.isEmpty, settings.confirmLosingTables else { return true }
        let names = losing.map(\.model.title)
        let alert = NSAlert()
        alert.messageText = names.count == 1 ? "\(names[0])’s tables are in memory" : "\(names.count) scratch databases have tables in memory"
        alert.informativeText = "They are gone when \(AppIdentity.name) quits; Save Database As… keeps them in a file. Windows, query tabs and their texts come back the next time either way."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Save Database As…")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don’t ask again"
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            if alert.suppressionButton?.state == .on { settings.confirmLosingTables = false }
            return true
        }
        if response == .alertThirdButtonReturn, let first = losing.first {
            first.window.makeKeyAndOrderFront(nil)
            first.saveDatabaseAs(nil)
        }
        return false
    }

    /// The quit is decided: what the windows are is written down from what is on screen,
    /// then every database window (and whatever else the app hands over: its terminal
    /// windows) leaves the screen at once, sheets included, and nothing visible happens after.
    func vanish(with others: [NSWindow] = []) {
        guard !quitGate.isQuitting else { return }
        flushSession()
        quitGate.beginQuitting()
        isQuitting = true
        editorTimer?.invalidate()
        editorTimer = nil
        for window in windows { window.vanishForQuit() }
        for window in others {
            if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .abort) }
            window.orderOut(nil)
        }
        extensionsWindow?.window.orderOut(nil)
    }
    private(set) var isQuitting = false
    /// For checks: the session as the store has it, and the gate every window asks.
    var sessionSnapshot: SessionSnapshot? { environment?.sessionStore?.current }
    /// The gate every window of the app asks before anything visible, database windows and
    /// terminal windows alike. It is there whether or not a database window was ever made:
    /// an app with terminal windows only quits as silently.
    let quitGate = QuitGate()

    // MARK: the session

    /// Windows of the last session that are being opened: the store is not told about the
    /// windows until all of them are there.
    private var isRestoring = false
    private var restoreTasks: [Task<Void, Never>] = []
    private var sessionLoaded = false
    private var sessionRestored = false
    private var loadedSession: SessionStore.Loaded?
    private var groupIDs: [ObjectIdentifier: UUID] = [:]
    private var editorTimer: Timer?
    private var observers: [NSObjectProtocol] = []

    /// Everything that is not on disk yet is, when this returns: the texts, carets and
    /// windows as they are now. Before the app is replaced by an update, at logout, at quit.
    func flushSession() {
        guard let store = environment?.sessionStore else { return }
        for window in windows { window.rememberForFlush() }
        syncWindows(.now)
        store.flush()
    }

    /// The windows as they are now, back to front, into the session store.
    func syncWindows(_ urgency: SessionStore.Urgency = .soon) {
        guard let store = environment?.sessionStore, !isRestoring, sessionLoaded, !isQuitting else { return }
        let order = NSApp.orderedWindows
        var ranked: [(rank: Int, index: Int, state: WindowState)] = []
        for (index, controller) in windows.enumerated() where !controller.isClosedForState {
            var state = controller.windowState
            var shown = controller.window
            if let group = controller.window.tabGroup, group.windows.count > 1 {
                let key = ObjectIdentifier(group)
                if groupIDs[key] == nil { groupIDs[key] = UUID() }
                state.tabGroup = groupIDs[key]
                state.tabIndex = group.windows.firstIndex(of: controller.window)
                state.isSelectedTab = group.selectedWindow === controller.window ? true : nil
                shown = group.selectedWindow ?? shown
            }
            // (Front to back in `order`; a tab that is not in front has its window's place.)
            ranked.append((order.firstIndex(of: shown) ?? order.count, index, state))
        }
        let states = ranked.sorted { $0.rank != $1.rank ? $0.rank > $1.rank : $0.index < $1.index }.map(\.state)
        store.update(urgency) { $0.windows = states }
    }

    /// Reads the last session and brings its windows back: at once, with tabs and texts;
    /// their databases open behind them. Not when the setting says to start with a new window
    /// or ⇧ is held: the windows are then set aside for "Reopen Windows from Last Session".
    private func restoreSession() {
        guard !sessionRestored, let environment = sharedEnvironment(), let store = environment.sessionStore, let loaded = loadedSession else { return }
        sessionRestored = true
        // The first run with the session store: the scratch window of the version before had
        // its tabs in a file of its own, and they are the first scratch window's now.
        if loaded.source == .none, loaded.notice == nil, let legacy = environment.tabStore?.legacy(TabStore.key(forScratch: 1)),
           legacy.tabs.contains(where: { !$0.text.isEmpty }) {
            var window = WindowState(database: DatabaseReference(kind: .memory, scratchNumber: 1), workspace: SessionSnapshot.scratchKey())
            window.resultStore = TabStore.key(forScratch: 1)
            store.update(.now) { snapshot in
                snapshot.workspaces[window.workspace] = legacy
                snapshot.windows = [window]
            }
            environment.tabStore?.setAside(TabStore.key(forScratch: 1))
        }
        let skip = !settings.restoreWindows || NSEvent.modifierFlags.contains(.shift)
        store.update(.now) { snapshot in
            // Whatever was in memory when the last run ended is gone.
            snapshot.markTablesInMemoryLost()
            snapshot.endedCleanly = false
            if skip { snapshot.setWindowsAside() }
        }
        watchTheSession()
        sweepScratchDatabases(loaded, engine: environment.engine, store: store)
        let states = store.current.windows
        if !states.isEmpty {
            // A launch that dies while restoring leaves this marker; two in a row start clean.
            store.beginRestoring()
            open(states)
            let tasks = restoreTasks
            restoreTasks = []
            Task {
                for task in tasks { await task.value }
                // Idle after it: the state is one the app can live with.
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                store.restoringSettled()
            }
        }
        if let message = loaded.message { pendingNotice = message }
        showPendingNotice()
    }

    /// A sentence about the session (it could not be read, it is from a newer version), on
    /// the first window there is.
    private var pendingNotice: String?
    private func showPendingNotice() {
        guard let message = pendingNotice, let window = windows.last else { return }
        pendingNotice = nil
        window.showSessionNotice(message)
    }

    /// Windows of a session, back to front, with their tab groups, full screen and focus.
    private func open(_ states: [WindowState]) {
        isRestoring = true
        var hosts: [UUID: NSWindow] = [:]
        var opened: [(WindowState, DatabaseWindowController)] = []
        // The tabs of one window in their order, at the place of the first of them.
        var ordered: [WindowState] = []
        for state in states where !ordered.contains(where: { $0.id == state.id }) {
            guard let group = state.tabGroup else { ordered.append(state); continue }
            ordered += states.filter { $0.tabGroup == group }.sorted { ($0.tabIndex ?? 0) < ($1.tabIndex ?? 0) }
        }
        for state in ordered {
            // (One window per file: a file that a window has already is not opened twice.)
            if let path = state.database.path, state.database.kind == .file, window(for: URL(fileURLWithPath: path)) != nil { continue }
            let host = state.tabGroup.flatMap { hosts[$0] }
            guard let controller = openWindow(state, asTabOf: host, restoring: true) else { continue }
            if let group = state.tabGroup, hosts[group] == nil { hosts[group] = controller.window }
            opened.append((state, controller))
        }
        for (state, controller) in opened where state.isSelectedTab == true { controller.window.tabGroup?.selectedWindow = controller.window }
        for (state, controller) in opened where placeWindow == nil {
            if state.isMiniaturized == true { controller.window.miniaturize(nil) }
            if state.isFullScreen == true, !controller.window.styleMask.contains(.fullScreen) { controller.window.toggleFullScreen(nil) }
        }
        // The one that was in front is in front, with the cursor in its editor.
        if let front = opened.last(where: { $0.0.tabGroup == nil || $0.0.isSelectedTab == true })?.1 ?? opened.last?.1 {
            present(front, inFront: true)
        }
        isRestoring = false
        syncWindows(.now)
    }

    /// From now on: the caret and scroll position of the window in front go into the store
    /// about once a second, the order of the windows when it changes, and everything is
    /// written at once when the Mac is about to shut down or log out.
    private func watchTheSession() {
        guard editorTimer == nil else { return }
        editorTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.frontDatabaseWindow?.rememberEditorState() }
        }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSWindow.didBecomeMainNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncWindows() }
        })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushSession() }
        })
    }

    /// Scratch files that no window state names are removed. Only when the state was read
    /// (or there never was one): when it could not be, the files may be all that is left
    /// of somebody's tables.
    private func sweepScratchDatabases(_ loaded: SessionStore.Loaded, engine: Engine, store: SessionStore) {
        switch loaded.notice {
        case .none, .damaged(recovered: true), .partlyRead: break
        case .damaged(recovered: false), .newerVersion, .setAside:
            // (Nor at any later launch: the session that is begun now does not name them, and would lose them at the next.)
            Task.detached(priority: .utility) {
                let files = await engine.scratchDatabases().map(\.file)
                store.update(.now) { $0.spareScratchFiles(files) }
            }
            return
        }
        Task.detached(priority: .utility) {
            let files = await engine.scratchDatabases().filter { !$0.isOpen }.map(\.file)
            for file in store.current.orphanedScratchFiles(among: files) where engine.openInstance(at: file) == nil { try? await engine.removeScratchDatabase(file) }
        }
    }

    /// File > Reopen Closed Window: the scratch window that was kept last.
    @objc func reopenClosedWindow(_ sender: Any?) {
        guard let store = environment?.sessionStore ?? sharedEnvironment()?.sessionStore else { return }
        var state: WindowState?
        store.update(.now) { state = $0.reopenClosedWindow() }
        guard let state else { return }
        open([state])
    }

    /// File > Reopen Windows from Last Session (after a launch that did not restore them).
    @objc func reopenLastSession(_ sender: Any?) {
        guard let store = environment?.sessionStore else { return }
        var states: [WindowState] = []
        store.update(.now) { states = $0.takeLastSessionWindows() }
        guard !states.isEmpty else { return }
        store.beginRestoring()
        open(states)
        let tasks = restoreTasks
        restoreTasks = []
        Task {
            for task in tasks { await task.value }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            store.restoringSettled()
        }
    }

    // MARK: menu actions

    @objc func newDatabaseWindow(_ sender: Any?) {
        openScratchWindow()
    }

    /// A new scratch database as a tab of the window in front.
    @objc func newDatabaseTab(_ sender: Any?) {
        openScratchWindow(asTabOf: frontDatabaseWindow?.window)
    }

    /// The "+" of a database window's tab bar.
    func newWindowForTab(of host: NSWindow) {
        openScratchWindow(asTabOf: host)
    }

    /// File > Open… (⌘O) and "Open…" on the start page of a conversation: the one way in for
    /// files, folders and databases. Nothing is greyed out: what a file is, is found out
    /// from the file, not from its name.
    @objc func openFiles(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.message = "Open files, folders or DuckDB databases"
        panel.prompt = "Open"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        let readOnly = NSButton(checkboxWithTitle: "Open databases read-only", target: nil, action: nil)
        readOnly.toolTip = "Several programs can have a database open read-only at the same time. Files and folders that are not databases are only ever read."
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 34))
        readOnly.frame = NSRect(x: 16, y: 7, width: 240, height: 20)
        accessory.addSubview(readOnly)
        panel.accessoryView = accessory
        panel.isAccessoryViewDisclosed = true
        guard panel.runModal() == .OK else { return }
        open(panel.urls, readOnly: readOnly.state == .on)
    }

    /// A database file that does not exist yet: DuckDB creates it when it is opened.
    @objc func newDatabaseFile(_ sender: Any?) {
        let panel = NSSavePanel()
        panel.message = "Create a DuckDB database file"
        panel.prompt = "Create"
        panel.nameFieldStringValue = "database.duckdb"
        if let type = UTType(filenameExtension: "duckdb") { panel.allowedContentTypes = [type] }
        panel.allowsOtherFileTypes = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // A file that a window has open (as its own database or attached) is not replaced under it.
        if let existing = window(for: url) ?? sharedEnvironment()?.engine.openInstance(at: url).flatMap({ instance in windows.first { $0.model.instance === instance } }) {
            existing.window.makeKeyAndOrderFront(nil)
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "“\(url.lastPathComponent)” is open"
            alert.informativeText = "A database that is open in a window cannot be replaced by a new one. Close its window first, or choose another name."
            alert.addButton(withTitle: "OK")
            alert.beginSheetModal(for: existing.window)
            return
        }
        // "Replace" was confirmed in the panel: an existing file gives way to the new database.
        if FileManager.default.fileExists(atPath: url.path) { try? FileManager.default.trashItem(at: url, resultingItemURL: nil) }
        open(url)
    }

    @objc private func openRecent(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        open([URL(fileURLWithPath: path)])
    }

    @objc private func clearRecent(_ sender: Any?) {
        settings.recentDatabases = []
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        // The DuckDB menu's first line: the version the engine itself reports, once there is one.
        if let line = menu.items.first, line.identifier == Self.duckdbVersionItem {
            line.title = Self.versionLine(engine: environment?.engine.libraryVersion, bundled: SettingsWindowController.bundledDuckDBVersion())
            return
        }
        if menu === earlierResultsMenu { fillEarlierResults(with: frontDatabaseWindow?.earlierResultItems() ?? []); return }
        guard menu === recentMenu else { return }
        menu.removeAllItems()
        let existing = settings.recentDatabases.filter { FileManager.default.fileExists(atPath: $0) }
        for (path, title) in RecentList.menuTitles(for: existing, homeDirectory: Surroundings.home) {
            let item = menu.addItem(withTitle: title, action: #selector(openRecent(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = path
            item.toolTip = path
            let icon = NSWorkspace.shared.icon(forFile: path)
            icon.size = NSSize(width: 16, height: 16)
            item.image = icon
        }
        if !existing.isEmpty { menu.addItem(.separator()) }
        let clear = menu.addItem(withTitle: "Clear Menu", action: #selector(clearRecent(_:)), keyEquivalent: "")
        clear.target = self
    }

    private func fillEarlierResults(with items: [NSMenuItem]) {
        earlierResultsMenu.removeAllItems()
        earlierResultsMenu.autoenablesItems = false
        for item in items { earlierResultsMenu.addItem(item) }
        guard items.isEmpty else { return }
        let none = NSMenuItem(title: "No Earlier Results", action: nil, keyEquivalent: "")
        none.isEnabled = false
        earlierResultsMenu.addItem(none)
    }

    /// ⌘W: in a database window the query tab (the window with the last one); elsewhere the window.
    @objc func closeTab(_ sender: Any?) {
        if let window = frontDatabaseWindow, NSApp.keyWindow === window.window {
            window.closeTabOrWindow()
        } else {
            NSApp.keyWindow?.performClose(sender)
        }
    }

    /// ⌃⇥ and ⌃⇧⇥ (the tag is the direction): the query tabs of a database window; where
    /// there are none to cycle, the window's own tabs as the system does it.
    @objc func cycleTab(_ sender: NSMenuItem) {
        let step = sender.tag < 0 ? -1 : 1
        if let window = frontDatabaseWindow, window.selectNeighbouringQueryTab(step) { return }
        if step > 0 { NSApp.keyWindow?.selectNextTab(sender) } else { NSApp.keyWindow?.selectPreviousTab(sender) }
    }

    static let duckdbMenuItem = NSUserInterfaceItemIdentifier("duckdb-menu")
    static let duckdbVersionItem = NSUserInterfaceItemIdentifier("duckdb-menu-version")

    /// "DuckDB 2.0.1": the linked library's version (it calls itself "v2.0.1"), or the bundled
    /// client's while no engine has been made, or the name alone.
    nonisolated static func versionLine(engine: String?, bundled: String?) -> String {
        let version = [engine, bundled].compactMap { $0 }.map { $0.hasPrefix("v") ? String($0.dropFirst()) : $0 }.first { !$0.isEmpty }
        return version.map { "DuckDB \($0)" } ?? "DuckDB"
    }

    /// DuckDB > Models…: the list of models as a sheet on the database window in front.
    @objc func showModelsSheet(_ sender: Any?) {
        frontDatabaseWindow?.showModels()
    }

    @objc func showExtensionsWindow(_ sender: Any?) {
        showExtensions(for: frontDatabaseWindow ?? windows.last, install: nil)
    }

    /// The Extensions window for a database window's instance; `name` is installed at once
    /// (the button of an error that names a missing extension).
    func showExtensions(for controller: DatabaseWindowController?, install name: String?) {
        if extensionsWindow == nil { extensionsWindow = ExtensionsWindowController() }
        extensionsWindow?.attach(controller)
        extensionsWindow?.show()
        if let name { extensionsWindow?.install(name) }
    }

    /// View > Hide Query Log in Ask: the same switch as in Settings (off: every answer shows its statements).
    @objc func toggleAskQueryLog(_ sender: Any?) {
        let settings = AskSettings()
        settings.hidesQueryLog.toggle()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(newDatabaseWindow(_:)), #selector(newDatabaseTab(_:)), #selector(openFiles(_:)), #selector(newDatabaseFile(_:)), #selector(openRecent(_:)):
            return isReady && engineFailure == nil
        case #selector(clearRecent(_:)):
            return !settings.recentDatabases.isEmpty
        case #selector(toggleAskQueryLog(_:)):
            menuItem.state = AskSettings().hidesQueryLog ? .on : .off
            return true
        case #selector(reopenClosedWindow(_:)):
            return isReady && engineFailure == nil && environment?.sessionStore?.current.closedWindows?.isEmpty == false
        case #selector(reopenLastSession(_:)):
            return isReady && engineFailure == nil && environment?.sessionStore?.current.lastSessionWindows?.isEmpty == false
        case #selector(closeTab(_:)):
            menuItem.title = frontDatabaseWindow?.closesTab == true ? "Close Tab" : "Close"
            return NSApp.keyWindow != nil
        case #selector(cycleTab(_:)):
            // (The conversations while the window asks, the query tabs otherwise.)
            let what = frontDatabaseWindow?.isAsking == true ? "Conversation" : "Query Tab"
            menuItem.title = "Show \(menuItem.tag < 0 ? "Previous" : "Next") \(what)"
            return NSApp.keyWindow != nil
        case #selector(showExtensionsWindow(_:)):
            return !windows.isEmpty
        case #selector(showModelsSheet(_:)):
            return frontDatabaseWindow?.canShowModels ?? false
        default:
            return true
        }
    }

    // MARK: the menu bar

    /// Adds the UI mode's commands to the menu bar the app has built for its terminal windows.
    /// The existing items stay and keep working; two are renamed ("New Window" is "New Terminal
    /// Window" now, with ⌥⌘N, and "Close" is "Close Window", ⇧⌘W) because ⌘N and ⌘W mean a
    /// database window and a tab.
    func installMenus(in main: NSMenu) {
        func item(_ title: String, _ action: Selector?, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = [.command], target: AnyObject? = nil, tag: Int = 0) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.target = target
            item.tag = tag
            return item
        }
        func menu(_ title: String) -> NSMenu? { main.items.first { $0.submenu?.title == title }?.submenu }

        if let file = menu("File") {
            let terminal = file.items.first { $0.action == #selector(AppDelegate.newWindow(_:)) }
            terminal?.title = "New Terminal Window"
            terminal?.keyEquivalent = "n"
            terminal?.keyEquivalentModifierMask = [.command, .option]
            let close = file.items.first { $0.action == #selector(NSWindow.performClose(_:)) }
            close?.title = "Close Window"
            close?.keyEquivalent = "W"
            close?.keyEquivalentModifierMask = [.command]
            var index = 0
            func insert(_ new: NSMenuItem) { file.insertItem(new, at: index); index += 1 }
            insert(item("New Database Window", #selector(newDatabaseWindow(_:)), "n", target: self))
            insert(item("New Database Tab", #selector(newDatabaseTab(_:)), "T", target: self))
            // ("New Query Tab", Cmd-T, is the app's "New Tab" item: AppDelegate.newTab decides by the window in front.)
            // (the existing item, "New Terminal Window", follows here)
            index = (terminal.map { file.index(of: $0) } ?? index - 1) + 1
            insert(.separator())
            insert(item("Open…", #selector(openFiles(_:)), "o", target: self))
            let recent = item("Open Recent", nil)
            recent.submenu = recentMenu
            insert(recent)
            insert(item("New Database File…", #selector(newDatabaseFile(_:)), target: self))
            insert(item("Save Database As…", #selector(DatabaseWindowController.saveDatabaseAs(_:)), "S"))
            // ⌘S saves a scratch database; a database file is saved as it goes, and ⌘S does nothing there.
            let save = item("Save Database…", #selector(DatabaseWindowController.saveDatabaseAs(_:)), "s", tag: 1)
            save.isHidden = true
            save.allowsKeyEquivalentWhenHidden = true
            insert(save)
            insert(.separator())
            insert(item("Attach Database…", #selector(DatabaseWindowController.attachDatabase(_:))))
            // (the existing separator and "Close Window" follow)
            if let close {
                let at = file.index(of: close)
                file.insertItem(item("Reopen Closed Query Tab", #selector(DatabaseWindowController.reopenClosedQueryTab(_:)), "t", [.command, .option]), at: at)
                file.insertItem(item("Reopen Closed Window", #selector(reopenClosedWindow(_:)), "t", [.command, .option, .shift], target: self), at: at + 1)
                file.insertItem(item("Reopen Windows from Last Session", #selector(reopenLastSession(_:)), target: self), at: at + 2)
                file.insertItem(item("Close Tab", #selector(closeTab(_:)), "w", target: self), at: at + 3)
            }
        }

        if let edit = menu("Edit"), !edit.items.contains(where: { $0.action == Selector(("undo:")) }) {
            edit.insertItem(item("Undo", Selector(("undo:")), "z"), at: 0)
            edit.insertItem(item("Redo", Selector(("redo:")), "Z"), at: 1)
            edit.insertItem(.separator(), at: 2)
            edit.insertItem(item("Cut", #selector(NSText.cut(_:)), "x"), at: 3)
            if let paste = edit.items.firstIndex(where: { $0.action == #selector(NSText.paste(_:)) }) {
                edit.insertItem(item("Delete", #selector(NSText.delete(_:))), at: paste + 1)
            }
        }

        let query = NSMenu(title: "Query")
        query.addItem(item("Run", #selector(DatabaseWindowController.runStatement(_:)), "\r"))
        query.addItem(item("Run All", #selector(DatabaseWindowController.runAllStatements(_:)), "\r", [.command, .shift]))
        query.addItem(item("Cancel", #selector(DatabaseWindowController.cancelRun(_:)), "."))
        query.addItem(.separator())
        query.addItem(item("Live Preview", #selector(DatabaseWindowController.toggleLivePreview(_:)), "l", [.command, .shift]))
        query.addItem(.separator())
        query.addItem(item("Keep Result", #selector(DatabaseWindowController.keepResult(_:)), "d"))
        query.addItem(item("Show Older Result", #selector(DatabaseWindowController.stepResult(_:)), String(UnicodeScalar(NSLeftArrowFunctionKey)!), [.command, .option], tag: 1))
        query.addItem(item("Show Newer Result", #selector(DatabaseWindowController.stepResult(_:)), String(UnicodeScalar(NSRightArrowFunctionKey)!), [.command, .option], tag: -1))
        query.addItem(item("Show Latest Result", #selector(DatabaseWindowController.stepResult(_:)), String(UnicodeScalar(NSUpArrowFunctionKey)!), [.command, .option], tag: 0))
        let earlier = item(ResultStackView.listTitle, nil)
        earlier.submenu = earlierResultsMenu
        query.addItem(earlier)
        query.addItem(item("Clear Results", #selector(DatabaseWindowController.clearResults(_:))))
        let clearAll = item("Clear All Including Pinned", #selector(DatabaseWindowController.clearResults(_:)), "", [.option], tag: 1)
        clearAll.isAlternate = true
        query.addItem(clearAll)
        query.addItem(.separator())
        query.addItem(item("Format SQL", #selector(DatabaseWindowController.formatSQL(_:)), "l", [.command, .option]))
        query.addItem(item("Format All SQL", #selector(DatabaseWindowController.formatSQL(_:)), "l", [.command, .option, .shift], tag: 1))
        query.addItem(item("Select Statement", #selector(DatabaseWindowController.selectStatement(_:))))
        query.addItem(item("Rename…", #selector(DatabaseWindowController.renameSymbol(_:))))
        query.addItem(item("Go to Definition", #selector(DatabaseWindowController.goToDefinition(_:)), "j", [.command, .control]))
        query.addItem(item("Apply Fix", #selector(DatabaseWindowController.applyErrorFix(_:)), "\r", [.option]))
        query.addItem(.separator())
        query.addItem(item("Rename Query Tab…", #selector(DatabaseWindowController.renameQueryTab(_:))))
        query.addItem(item("Show Next Query Tab", #selector(cycleTab(_:)), "\t", [.control], target: self, tag: 1))
        query.addItem(item("Show Previous Query Tab", #selector(cycleTab(_:)), "\t", [.control, .shift], target: self, tag: -1))
        let queryItem = NSMenuItem()
        queryItem.submenu = query
        let viewIndex = main.items.firstIndex { $0.submenu?.title == "View" } ?? main.items.count
        main.insertItem(queryItem, at: viewIndex)

        if let view = menu("View") {
            var index = 0
            func insert(_ new: NSMenuItem) { view.insertItem(new, at: index); index += 1 }
            insert(item("Editor", #selector(DatabaseWindowController.showEditorMode(_:)), "1"))
            insert(item("Terminal", #selector(DatabaseWindowController.showTerminalMode(_:)), "2"))
            insert(.separator())
            insert(item("Show Sidebar", #selector(NSSplitViewController.toggleSidebar(_:)), "s", [.command, .control]))
            insert(item("Show Column Explorer", #selector(DatabaseWindowController.toggleColumnExplorer(_:)), "i"))
            insert(item("Hide Query Log in Ask", #selector(toggleAskQueryLog(_:)), target: self))
            insert(.separator())
        }

        // The menu about DuckDB itself, directly after the application's: its title is DuckDB's
        // mark and no text (the item's and the submenu's titles are empty; the menu bar shows
        // the item's image, a template that follows light, dark and tinted menu bars). The
        // documentation came here from Help and Extensions from Window, each with its key.
        let duckdb = NSMenu(title: "")
        duckdb.delegate = self
        let version = item("DuckDB", nil)
        version.isEnabled = false
        version.identifier = Self.duckdbVersionItem
        duckdb.addItem(version)
        duckdb.addItem(.separator())
        if let help = menu("Help"), let documentation = help.items.first(where: { $0.action == #selector(AppDelegate.openDocumentation(_:)) }) {
            help.removeItem(documentation)
            duckdb.addItem(documentation)
        } else {
            duckdb.addItem(item("DuckDB Documentation", #selector(AppDelegate.openDocumentation(_:))))
        }
        duckdb.addItem(item("Extensions…", #selector(showExtensionsWindow(_:)), "e", [.command, .shift], target: self))
        duckdb.addItem(item("Models…", #selector(showModelsSheet(_:)), target: self))
        let duckdbItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        duckdbItem.submenu = duckdb
        duckdbItem.image = DuckDBLogo.menuGlyph()
        duckdbItem.identifier = Self.duckdbMenuItem
        duckdbItem.setAccessibilityLabel("DuckDB")
        duckdbItem.toolTip = "DuckDB"
        main.insertItem(duckdbItem, at: min(1, main.items.count))
    }
}
