// DuckDB.app: the DuckDB command line client in a window of the app's own. Each window is a
// terminal (SwiftTerm) in which the app runs the bundled client, Contents/Helpers/duckdb, on a
// pseudo-terminal; the app does not go through Terminal or any other terminal application.
//
// A small regular Mac app: a Dock icon, a menu bar, one window at launch, more with Cmd-N,
// and it quits when the last window is closed. Sparkle keeps it up to date.
//
// Before the first window, when there is reason to, it offers to move itself to the
// Applications folder; after it, it sees to it that `duckdb` is on the shell PATH (Startup.swift).
//
// See docs/DEVELOPING.md ("How it works") for the reasoning behind each step.
import AppKit
import AskCommandLine
import LauncherCore
import Sparkle
import Workbench

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    /// Started by `duckdb` on the shell PATH with --check-for-updates: no window, no Dock
    /// icon; look for an update, show Sparkle's window if there is one, and leave. It ends
    /// when the app is opened in the ordinary way meanwhile: then this is an ordinary run.
    private var checkOnly: Bool
    private var updaterController: SPUStandardUpdaterController?
    /// The question at launch (the move) is being asked; nothing else happens meanwhile.
    private var startingUp = true
    private var windows: [TerminalWindowController] = []
    private let windowNames = WindowNames()
    private let sessionEnvironment: SessionEnvironment
    /// In a check-only run: the check is over (or there is no updater).
    private var updateCheckDone = false
    /// Sparkle shows an update (or its progress), or looks for one because the person asked: the app stays until that is over.
    private var updateSession = CloseQuestion.UpdateSession()
    private var watchdog: Timer?
    private var firstWindowOpened = false
    let settings = AppSettings()
    private var settingsWindow: SettingsWindowController?
    private var settingsObserver: NSObjectProtocol?
    /// Sparkle is about to quit the app to install an update the person has just agreed to.
    private var updateQuit = CloseQuestion.UpdateQuit()
    /// UI-MODE HOOK: the database windows (Sources/DuckDB/Window/WorkbenchCoordinator.swift).
    private(set) lazy var workbench = WorkbenchCoordinator.forApp(settings: settings, environment: sessionEnvironment)

    init(checkOnly: Bool, sessionEnvironment: SessionEnvironment) {
        self.checkOnly = checkOnly
        self.sessionEnvironment = sessionEnvironment
    }

    // MARK: launch, reopen, quit

    func applicationDidFinishLaunching(_ notification: Notification) {
        Timeline.note("applicationDidFinishLaunching")
        NSApp.mainMenu = makeMenu()
        // UI-MODE HOOK: the menus of the database windows, and what they ask of the app.
        if let menu = NSApp.mainMenu { workbench.installMenus(in: menu) }
        // The help names the commands and their keys as the menu bar has them now, before any is renamed for a window.
        HelpWindowController.menu = HelpMenuReader.read(NSApp.mainMenu)
        workbench.onWindowClosed = { [weak self] in self?.quitIfIdle() }
        workbench.openTerminalWindow = { [weak self] in self?.newWindow(nil) }
        applyAppearance()
        settingsObserver = NotificationCenter.default.addObserver(forName: AppSettings.didChange, object: settings, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyAppearance() }
        }
        if checkOnly {
            startingUp = false
            let bundle = Bundle.main.bundleURL
            let readOnly = (try? bundle.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) ?? false
            if Translocation.isTranslocated(bundle) || readOnly {
                NSLog("DuckDB: not looking for an update: the app runs from where it was downloaded to")
                QuitLog.terminating("a run that only looks for updates, from where the app was downloaded to")
                NSApp.terminate(nil)
                return
            }
            startUpdater()
            checkForUpdatesNowAndLeave()
            return
        }
        Timeline.note("menu and appearance done")
        Self.removeLeftoversOfEarlierBuilds()
        Timeline.note("leftovers looked for")
        sessionEnvironment.prepare()
        if MoveOffer.runIfNeeded() {
            return      // the copy in Applications has been started; this one is quitting
        }
        Timeline.note("move offer done")
        // (The first window first; the PATH is looked into when it has been up for a moment.)
        PathSetup.runIfNeeded { [weak self] in
            guard let self else { return }
            self.startingUp = false
            if !self.workbench.openFirstWindow(testInput: Surroundings.testInput) { self.openWindow() }      // UI-MODE HOOK: a database window first, unless the terminal is wanted
            Timeline.note("first window opened")
            self.startUpdater()
            Timeline.note("updater started")
            Timeline.watchTheMainThread()
            if Surroundings.testCheckNow { self.updaterController?.updater.checkForUpdatesInBackground() }
            if let seconds = Surroundings.testQuitAfter {
                // (A timer of the run loop, as a key press comes from the run loop: not a block of the main queue.)
                let timer = Timer(timeInterval: max(0, seconds), repeats: false) { _ in MainActor.assumeIsolated { NSApp.terminate(nil) } }
                RunLoop.main.add(timer, forMode: .common)
            }
        }
    }

    /// The Dock icon is clicked (or the app is opened again) while it is running. With no
    /// window left, which only happens while Sparkle shows something or in a check-only run,
    /// that opens one.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !startingUp, !workbench.isQuitting else { return false }      // UI-MODE HOOK: nothing opens while the clean-up of a quit runs
        if windows.isEmpty && workbench.isEmpty {      // UI-MODE HOOK: workbench.isEmpty
            becomeAnOrdinaryRun()
            if !workbench.openFirstWindow(testInput: []) { openWindow() }      // UI-MODE HOOK
            return false
        }
        return true         // AppKit brings a minimized window back
    }

    /// Decided in `quitIfIdle`, not by AppKit: Sparkle's windows and the alerts at launch are
    /// windows too, and the app must neither quit under them nor stay for them alone.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    /// The appearance of the whole app (title bars, the Settings window, Sparkle's windows and
    /// the terminal's colours, which follow their window): the system's, unless Light or Dark
    /// is chosen. With System, windows change when the system changes, while they are open.
    private func applyAppearance() {
        let wanted: NSAppearance?
        switch settings.appearance {
        case .system: wanted = nil
        case .light: wanted = NSAppearance(named: .aqua)
        case .dark: wanted = NSAppearance(named: .darkAqua)
        }
        if NSApp.appearance?.name != wanted?.name { NSApp.appearance = wanted }
    }

    @objc func chooseAppearance(_ sender: NSMenuItem) {
        settings.appearance = AppSettings.Appearance.allCases[min(max(sender.tag, 0), AppSettings.Appearance.allCases.count - 1)]
    }

    @objc func showSettings(_ sender: Any?) {
        settingsController().show()
    }

    /// The Settings window with its Data tab in front: from a notice about tables that were not kept.
    @objc func showDataSettings(_ sender: Any?) {
        settingsController().show(.data)
    }

    private func settingsController() -> SettingsWindowController {
        if let settingsWindow { return settingsWindow }
        let made = SettingsWindowController(
            settings: settings,
            updater: { [weak self] in self?.updaterController?.updater },
            checkNow: { [weak self] in self?.checkForUpdates(nil) })
        settingsWindow = made
        return made
    }

    /// Why the app is asked to quit: by the person, by Sparkle for an update, or by the system
    /// (log out, restart, shut down), which says so in the quit event.
    private var quitCause: CloseQuestion.QuitCause {
        if updateQuit.isExpected { return .update }
        if let event = NSAppleEventManager.shared().currentAppleEvent,
           event.attributeDescriptor(forKeyword: kAEQuitReason) != nil {
            return .system
        }
        return .user
    }

    /// A question about quitting is on screen (`CloseQuestion.refusesQuit`).
    private var askingToQuit = false

    /// Quit while DuckDB is running in one or more windows: the person is asked once, for
    /// all of them, unless that is switched off. Not for Sparkle's "Install and Relaunch"
    /// (Sparkle has just asked) and not at logout, restart or shutdown (the system must not
    /// hang on a question).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Who asks, before anything else: the person (⌘Q, the menu, the Dock), the system (log out, restart), an update,
        // or the app itself (then the line before this one says why).
        QuitClock.asked()
        let sender = NSAppleEventManager.shared().currentAppleEvent?.attributeDescriptor(forKeyword: keySenderPIDAttr)?.int32Value
        QuitLog.note("asked to quit: cause \(quitCause)\(sender.map { ", by pid \($0)" } ?? ""), event \(NSApp.currentEvent.map { "\($0.type.rawValue)" } ?? "none"); from: " + QuitLog.caller(skipping: 0))
        if workbench.isQuitting { return .terminateNow }      // UI-MODE HOOK: asked again while the clean-up of a quit runs: no second question
        // (A second Quit while the question of the first is up: no second question over it.)
        if CloseQuestion.refusesQuit(whileAsking: askingToQuit, cause: quitCause) { return .terminateCancel }
        askingToQuit = true
        defer { askingToQuit = false }
        if quitCause == .user, !workbench.mayQuit() { return .terminateCancel }      // UI-MODE HOOK: scratch databases whose tables are in memory
        let running = windows.filter(\.sessionIsRunning).count + workbench.runningTerminalSessions      // UI-MODE HOOK: terminals inside database windows
        guard CloseQuestion.shouldAskBeforeQuitting(runningSessions: running, confirmClose: settings.confirmClose, cause: quitCause) else {
            return .terminateNow
        }
        let alert = NSAlert()
        alert.messageText = CloseQuestion.quitTitle
        alert.informativeText = CloseQuestion.quitText(runningSessions: running)
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = CloseQuestion.doNotAskAgain
        NSApp.activate(ignoringOtherApps: true)
        Timeline.note("quit question: \(running) running of \(windows.count) windows")
        let quit = alert.runModal() == .alertFirstButtonReturn
        let wanted = CloseQuestion.confirmCloseSetting(after: (goAhead: quit, doNotAskAgain: alert.suppressionButton?.state == .on),
                                                       current: settings.confirmClose)
        if wanted != settings.confirmClose { settings.confirmClose = wanted }
        return quit ? .terminateNow : .terminateCancel
    }

    /// What runs in the windows ends as it does when a terminal window is closed.
    func applicationWillTerminate(_ notification: Notification) {
        QuitClock.begin()
        QuitLog.quitting("applicationWillTerminate, \(windows.count) terminal and \(workbench.windows.count) database windows")
        Timeline.write()
        QuitClock.done("log")
        workbench.quit(with: windows)      // UI-MODE HOOK: every window leaves the screen at once, then the clean-up behind them (texts written, instances closed, the engine at rest)
    }

    private var isIdle: Bool {
        guard !startingUp, windows.isEmpty, workbench.isEmpty, !updateSession.keepsTheApp, !workbench.isQuitting else { return false }      // UI-MODE HOOK: workbench.isEmpty; not a second quit from inside one
        // The Settings window alone does not keep the app: it goes with the last DuckDB window.
        return !(checkOnly && !updateCheckDone)
    }
    private let idleQuit = IdleQuit()

    private func quitIfIdle() {
        guard isIdle else { return }
        // (From the run loop: this is called from blocks of the main queue, where a quit cannot close the databases. IdleQuit.swift.)
        idleQuit.schedule(stillIdle: { [weak self] in self?.isIdle ?? false }) { [weak self] in
            guard let self else { return }
            QuitLog.terminating("no window is left\(self.checkOnly ? " (a run that only looked for updates)" : "")")
            NSApp.terminate(nil)
        }
    }

    private func becomeAnOrdinaryRun() {
        guard checkOnly else { return }
        checkOnly = false
        watchdog?.invalidate()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        sessionEnvironment.prepare()
        // What an ordinary launch does before its first window: the last session's windows, and the database commands.
        workbench.makeReady()      // UI-MODE HOOK
    }

    /// Files the app is asked to open. In a run that only looked for updates they are the
    /// person's word that the app is wanted: it is an ordinary run from then on.
    func openFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        if !startingUp, !workbench.isQuitting { becomeAnOrdinaryRun() }
        workbench.open(urls)      // UI-MODE HOOK
    }

    /// Earlier builds handed a terminal application a script: build 1 wrote it to
    /// ~/Library/Caches/org.duckdb.DuckDB/launch, later ones to
    /// ~/Library/Application Support/DuckDB/duckdb, and remembered a refused direct open in the
    /// preferences. Nothing of that exists any more; what an earlier build left is removed.
    private static func removeLeftoversOfEarlierBuilds() {
        let files = FileManager.default
        if let caches = files.urls(for: .cachesDirectory, in: .userDomainMask).first {
            try? files.removeItem(at: caches.appendingPathComponent("org.duckdb.DuckDB/launch"))
        }
        if let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let script = support.appendingPathComponent("DuckDB/duckdb")
            var isDirectory: ObjCBool = false
            // Only the file the app wrote itself: a script that says so in its second line.
            if files.fileExists(atPath: script.path, isDirectory: &isDirectory), !isDirectory.boolValue,
               let text = try? String(contentsOf: script, encoding: .utf8),
               text.hasPrefix("#!/bin/sh\n# Written by DuckDB.app") {
                try? files.removeItem(at: script)
            }
        }
        UserDefaults.standard.removeObject(forKey: "DirectOpenRefusedBundlePath")
    }

    // MARK: windows

    /// A new window with its own DuckDB. DuckDB is started before the window is shown (it
    /// takes some 25 ms to print its prompt, about as long as the window takes to appear),
    /// with the login shell's environment if that is there by now, else without it: a
    /// window never waits for the shell.
    ///
    /// - Parameter tabOf: the window the new one becomes a tab of (File > New Tab, the "+"
    ///   of the tab bar); nil for a window of its own (which the system may still show as
    ///   a tab, when "Prefer tabs" is set to always).
    private func openWindow(tabOf host: NSWindow? = nil) {
        let front = (NSApp.keyWindow ?? NSApp.mainWindow).flatMap { key in
            windows.contains { $0.window === key } ? key : nil
        } ?? windows.last?.window
        let controller = TerminalWindowController(settings: settings, names: windowNames, neighbour: host ?? front, asTab: host != nil)
        windows.append(controller)
        controller.onClose = { [weak self] closed in
            guard let self else { return }
            self.windows.removeAll { $0 === closed }
            self.quitIfIdle()
        }
        controller.onCloseRequest = { [weak self] window in self?.closeRequested(window) }
        controller.onSessionEnd = { [weak self] window in self?.sessionEnded(in: window) }
        controller.mayShow = { [weak self] what in self?.workbench.quitGate.allows(what) ?? true }      // UI-MODE HOOK: silent while the app quits
        // A tab of its window before it is shown: it never appears as a window of its own,
        // and its window stays where and as large as it is.
        host?.addTabbedWindow(controller.window, ordered: .above)
        if !firstWindowOpened {
            firstWindowOpened = true
            controller.testInput = Surroundings.testInput
        }
        let cli = Surroundings.cliURL.path
        let home = Surroundings.home
        let start = sessionEnvironment.forAWindowNow()
        controller.start(executable: cli, environment: start.environment, directory: home)
        if let note = start.note { controller.showNote(note) }
        controller.show()
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func newWindow(_ sender: Any?) {
        guard !startingUp, !workbench.isQuitting else { return }
        becomeAnOrdinaryRun()
        openWindow()
    }

    /// File > New Tab (Cmd-T) and the "+" of the tab bar: a new DuckDB in a tab of the window
    /// in front (of the window whose "+" it was). Without a window, a window.
    @objc func newWindowForTab(_ sender: Any?) {
        guard !startingUp, !workbench.isQuitting else { return }
        becomeAnOrdinaryRun()
        let ours: (NSWindow?) -> NSWindow? = { [windows] candidate in
            windows.contains { $0.window === candidate } ? candidate : nil
        }
        // (The window opened last when the app is not in front and so has no window in front:
        // seen in a test run on a busy Mac, where "New Tab" then opened a window of its own.)
        let host = ours((sender as? NSView)?.window) ?? ours(NSApp.keyWindow) ?? ours(NSApp.mainWindow) ?? windows.last?.window
        openWindow(tabOf: host)
    }

    @objc func newTab(_ sender: Any?) {
        // UI-MODE HOOK: Cmd-T in a database window is a new query tab there.
        if workbench.databaseWindowIsInFront {
            NSApp.sendAction(#selector(DatabaseWindowController.newQueryTab(_:)), to: nil, from: sender)
            return
        }
        newWindowForTab(sender)
    }

    // MARK: the question before closing

    /// The windows whose closing is being asked for in this turn of the run loop.
    private var closeRequests = CloseRequests<TerminalWindowController>()
    /// The question that is up, and the windows it is about.
    private var closeQuestion: (sheet: NSWindow, host: NSWindow, windows: [TerminalWindowController])?

    /// A window in which DuckDB runs is to be closed, and the question before that is wanted.
    /// Tabs are windows: the red button of a window with tabs, "Close Other Tabs" and
    /// "Close All" ask every one of them, one after the other, in one go. They are
    /// collected until the end of this turn of the run loop and the person is asked once.
    private func closeRequested(_ window: TerminalWindowController) {
        guard closeRequests.add(window) else { return }
        DispatchQueue.main.async { [weak self] in self?.askAboutCloseRequests() }
    }

    private func askAboutCloseRequests() {
        let wanted = closeRequests.take().filter { !$0.isClosed }
        let running = wanted.filter(\.sessionIsRunning)
        // Meanwhile ended, or the setting was switched off: nothing to ask.
        guard !running.isEmpty, settings.confirmClose else {
            wanted.forEach { $0.closeForGood() }
            return
        }
        // One question at a time: while one is up, another Cmd-W changes nothing.
        guard closeQuestion == nil, workbench.quitGate.allows("terminal: close question") else { return }      // UI-MODE HOOK: no question once the app quits
        // On the tab that is in front in that window (the one the person is looking at).
        let host = running.first { $0.window.isKeyWindow }?.window
            ?? running[0].window.tabGroup?.selectedWindow ?? running[0].window
        guard host.attachedSheet == nil else { return }
        Timeline.note("close question: \(running.count) running of \(wanted.count) asked for")
        let alert = NSAlert()
        alert.messageText = CloseQuestion.closeTitle(runningSessions: running.count)
        alert.informativeText = CloseQuestion.closeText(runningSessions: running.count)
        alert.addButton(withTitle: "Close")
        alert.addButton(withTitle: "Cancel")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = CloseQuestion.doNotAskAgain
        alert.beginSheetModal(for: host) { [weak self] response in
            guard let self else { return }
            self.closeQuestion = nil
            let close = response == .alertFirstButtonReturn
            let setting = CloseQuestion.confirmCloseSetting(after: (goAhead: close, doNotAskAgain: alert.suppressionButton?.state == .on),
                                                            current: self.settings.confirmClose)
            if setting != self.settings.confirmClose { self.settings.confirmClose = setting }
            if close { wanted.forEach { $0.closeForGood() } }
        }
        closeQuestion = (alert.window, host, wanted)
    }

    /// DuckDB has ended in a window. If the question about closing is up and was only
    /// about sessions that have ended by now, it is moot and goes away.
    private func sessionEnded(in window: TerminalWindowController) {
        guard let question = closeQuestion, question.windows.contains(where: { $0 === window }) else { return }
        let stillRunning = question.windows.contains { $0 !== window && !$0.isClosed && $0.sessionIsRunning }
        if !stillRunning { question.host.endSheet(question.sheet, returnCode: .cancel) }
    }

    @objc func openDocumentation(_ sender: Any?) {
        NSWorkspace.shared.open(URL(string: "https://duckdb.org/docs/stable/")!)
    }

    @objc func openClientDocumentation(_ sender: Any?) {
        NSWorkspace.shared.open(URL(string: "https://duckdb.org/docs/stable/clients/cli/overview")!)
    }

    @objc func showHelp(_ sender: Any?) {
        HelpWindowController.show()
    }

    @objc func showAbout(_ sender: Any?) {
        // The panel itself says "Version 0.1.0 (18)": the app's own version and build. Which
        // DuckDB is inside is said beside it, here.
        let inside = SettingsWindowController.bundledDuckDBVersion().map { "With DuckDB \($0) inside. " } ?? ""
        let credits = NSAttributedString(
            string: "DuckDB in windows of its own: an editor with live results, and the command line client.\n\(inside)Terminal emulation: SwiftTerm. Updates: Sparkle.",
            attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.secondaryLabelColor])
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits, .applicationName: AppIdentity.name])
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: updates

    /// Sparkle needs a feed and a real EdDSA public key (32 bytes, base64) in Info.plist. A bundle
    /// built without them (a development build) has no updater.
    private static var updaterIsConfigured: Bool {
        guard Bundle.main.bundleURL.pathExtension == "app",
              let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String, URL(string: feed)?.host != nil,
              let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              let data = Data(base64Encoded: key), data.count == 32 else { return false }
        return true
    }

    /// The time of this file is when an update was last looked for, by the app or by `duckdb`
    /// in a shell (Sources/duckdb-path), which asks at most once in 24 hours.
    private static func touchUpdateCheckStamp() {
        let directory = URL(fileURLWithPath: Surroundings.home, isDirectory: true).appendingPathComponent("Library/Application Support/DuckDB", isDirectory: true)
        let stamp = directory.appendingPathComponent("last-update-check")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if !FileManager.default.createFile(atPath: stamp.path, contents: Data()) {
            NSLog("DuckDB: could not write %@", stamp.path)
        }
    }

    /// The standard Sparkle set-up of an app that stays open: it looks for an update on its
    /// own schedule (once a day; at launch if the last look is longer ago), and "Check for
    /// Updates…" in the menu looks at once. An update is always offered in Sparkle's window
    /// and installed only when the person there says so: it ends what runs in the windows.
    /// (Info.plist: SUEnableAutomaticChecks on, SUAllowsAutomaticUpdates off.)
    private func startUpdater() {
        guard updaterController == nil else { return }
        guard Self.updaterIsConfigured else {
            NSLog("DuckDB: no update feed or key in this build; not checking for updates")
            return
        }
        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
        do {
            try controller.updater.start()
            updaterController = controller
        } catch {
            NSLog("DuckDB: the updater did not start: %@", error.localizedDescription)
        }
    }

    @objc func checkForUpdates(_ sender: Any?) {
        // (Its window is up from now on: closing the last DuckDB window meanwhile does not end the app.)
        updateSession.checkAskedFor(canCheck: updaterController?.updater.canCheckForUpdates ?? false)
        updaterController?.checkForUpdates(sender)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(checkForUpdates(_:)) {
            return updaterController?.updater.canCheckForUpdates ?? false
        }
        if menuItem.action == #selector(newTab(_:)) {
            // UI-MODE HOOK: one Cmd-T, for the kind of window that is in front.
            let database = workbench.databaseWindowIsInFront
            menuItem.title = database ? (workbench.frontWindowIsAsking ? "New Conversation" : "New Query Tab") : "New Tab"
            return !startingUp && (!database || workbench.frontWindowIsInEditorMode)
        }
        if menuItem.action == #selector(newWindow(_:)) { return !startingUp }
        if menuItem.action == #selector(chooseAppearance(_:)) {
            menuItem.state = AppSettings.Appearance.allCases.firstIndex(of: settings.appearance) == menuItem.tag ? .on : .off
        }
        return true
    }

    /// The check-only run: one quiet look now (nothing is shown unless there is an update;
    /// versions the user skipped stay skipped), then the app leaves.
    private func checkForUpdatesNowAndLeave() {
        guard let updater = updaterController?.updater, updater.automaticallyChecksForUpdates else {
            if updaterController != nil { NSLog("DuckDB: automatic update checks are switched off; not looking") }
            updateCheckDone = true
            quitIfIdle()
            return
        }
        Self.touchUpdateCheckStamp()
        updater.checkForUpdatesInBackground()
        // Should Sparkle never report the end of the check, the app still leaves.
        watchdog = Timer.scheduledTimer(withTimeInterval: 120, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.checkOnly, !self.updateSession.keepsTheApp else { return }
                NSLog("DuckDB: the update check did not finish in time; quitting")
                self.updateCheckDone = true
                self.quitIfIdle()
            }
        }
    }

    // MARK: SPUUpdaterDelegate (called on the main thread)

    /// The end of a check, whatever came of it: no update, an error (no network), an update the
    /// user skipped or postponed.
    nonisolated func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        MainActor.assumeIsolated {
            if let error = error as NSError? {
                NSLog("DuckDB: update check finished: %@ (%@ %ld)", error.localizedDescription, error.domain, error.code)
            } else {
                NSLog("DuckDB: update check finished")
            }
            Self.touchUpdateCheckStamp()
            // Still here after "Install and Relaunch": the installation did not happen, and
            // the next Quit is the person's own again.
            updateQuit.updateSessionIsOver()
            updateCheckDone = true
            updateSession.isOver()
            quitIfIdle()
        }
    }

    /// "Install and Relaunch" was chosen in Sparkle's window: the quit that follows is not
    /// questioned a second time.
    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        MainActor.assumeIsolated {
            updateQuit.updateWillBeInstalled()
            workbench.flushSession()      // UI-MODE HOOK: windows, tabs and texts are on disk before the app is replaced
        }
    }

    nonisolated func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        MainActor.assumeIsolated {
            updateQuit.updateWillBeInstalled()
            workbench.flushSession()      // UI-MODE HOOK
        }
    }

    nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        NSLog("DuckDB: update found: %@ (%@)", item.displayVersionString, item.versionString)
    }

    // MARK: SPUStandardUserDriverDelegate

    /// In a check-only run the app has no Dock icon, and Sparkle would treat its update alert
    /// as something to show unobtrusively, possibly behind other windows. Declaring support
    /// for "gentle reminders" hands that decision to the two methods below.
    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    /// Sparkle shows its standard alert itself, in every case.
    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        true
    }

    /// Just before the alert appears. A check-only run becomes a regular app (Dock icon, menu
    /// bar, Cmd-Tab), so that the alert cannot get lost, and comes to the front.
    nonisolated func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        MainActor.assumeIsolated {
            updateSession.updateIsShown()
            if checkOnly {
                NSApp.setActivationPolicy(.regular)
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    /// The alert and whatever followed it are gone. If the session ended in "Install and
    /// Relaunch", Sparkle quits the app next; otherwise the app goes on, or, without a
    /// window, leaves.
    nonisolated func standardUserDriverWillFinishUpdateSession() {
        MainActor.assumeIsolated {
            updateSession.isOver()
            if checkOnly && windows.isEmpty { NSApp.setActivationPolicy(.accessory) }
            // Not at once: Sparkle is still in the middle of ending its session.
            DispatchQueue.main.async { [weak self] in self?.quitIfIdle() }
        }
    }

    // MARK: menu

    /// (Not private: the tests of the help read the menu bar this builds.)
    func makeMenu() -> NSMenu {
        let main = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let item = NSMenuItem()
            main.addItem(item)
            let menu = NSMenu(title: title)
            item.submenu = menu
            return menu
        }
        @discardableResult
        func add(_ menu: NSMenu, _ title: String, _ action: Selector?, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = [.command], tag: Int = 0) -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.tag = tag
            return item
        }

        let app = submenu(AppIdentity.name)
        add(app, "About \(AppIdentity.name)", #selector(showAbout(_:)))
        add(app, "Check for Updates…", #selector(checkForUpdates(_:)))
        app.addItem(.separator())
        add(app, "Settings…", #selector(showSettings(_:)), ",")
        app.addItem(.separator())
        let services = add(app, "Services", nil)
        services.submenu = NSMenu(title: "Services")
        NSApp.servicesMenu = services.submenu
        app.addItem(.separator())
        add(app, "Hide \(AppIdentity.name)", #selector(NSApplication.hide(_:)), "h")
        add(app, "Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option])
        add(app, "Show All", #selector(NSApplication.unhideAllApplications(_:)))
        app.addItem(.separator())
        add(app, "Quit \(AppIdentity.name)", #selector(NSApplication.terminate(_:)), "q")

        let file = submenu("File")
        add(file, "New Window", #selector(newWindow(_:)), "n")
        add(file, "New Tab", #selector(newTab(_:)), "t")
        file.addItem(.separator())
        add(file, "Close", #selector(NSWindow.performClose(_:)), "w")

        let edit = submenu("Edit")
        add(edit, "Copy", #selector(NSText.copy(_:)), "c")
        add(edit, "Paste", #selector(NSText.paste(_:)), "v")
        add(edit, "Select All", #selector(NSText.selectAll(_:)), "a")
        edit.addItem(.separator())
        // SwiftTerm's find bar; the tags are those of NSFindPanelAction.
        let find = NSMenu(title: "Find")
        add(edit, "Find", nil).submenu = find
        add(find, "Find…", #selector(NSTextView.performFindPanelAction(_:)), "f", tag: Int(NSFindPanelAction.showFindPanel.rawValue))
        add(find, "Find Next", #selector(NSTextView.performFindPanelAction(_:)), "g", tag: Int(NSFindPanelAction.next.rawValue))
        add(find, "Find Previous", #selector(NSTextView.performFindPanelAction(_:)), "g", [.command, .shift], tag: Int(NSFindPanelAction.previous.rawValue))
        add(find, "Use Selection for Find", #selector(NSTextView.performFindPanelAction(_:)), "e", tag: Int(NSFindPanelAction.setFindString.rawValue))

        let view = submenu("View")
        add(view, "Bigger", #selector(TerminalWindowController.makeTextBigger(_:)), "+")
        // Cmd-= without Shift, as people press it.
        let unshifted = add(view, "Bigger", #selector(TerminalWindowController.makeTextBigger(_:)), "=")
        unshifted.isHidden = true
        unshifted.allowsKeyEquivalentWhenHidden = true
        add(view, "Smaller", #selector(TerminalWindowController.makeTextSmaller(_:)), "-")
        add(view, "Default Size", #selector(TerminalWindowController.makeTextDefaultSize(_:)), "0")
        view.addItem(.separator())
        add(view, "Clear", #selector(TerminalWindowController.clearTerminal(_:)), "k")
        view.addItem(.separator())
        // The same setting as in the Settings window; the tag is the index of the choice.
        let appearance = NSMenu(title: "Appearance")
        add(view, "Appearance", nil).submenu = appearance
        for (index, choice) in AppSettings.Appearance.allCases.enumerated() {
            add(appearance, choice.title, #selector(chooseAppearance(_:)), tag: index)
        }
        view.addItem(.separator())      // AppKit adds the tab bar and full screen items here

        let window = submenu("Window")
        add(window, "Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")
        add(window, "Zoom", #selector(NSWindow.performZoom(_:)))
        window.addItem(.separator())
        add(window, "Bring All to Front", #selector(NSApplication.arrangeInFront(_:)))
        NSApp.windowsMenu = window

        let help = submenu("Help")
        // The built-in help (Sources/DuckDB/Help): in the app, nothing is fetched. The system puts its search field for menu commands above it.
        add(help, "\(AppIdentity.name) Help", #selector(showHelp(_:)), "?")
        help.addItem(.separator())
        add(help, "DuckDB Documentation", #selector(openDocumentation(_:)))
        add(help, "The Command Line Client", #selector(openClientDocumentation(_:)))
        NSApp.helpMenu = help
        return main
    }
}

// MARK: - the environment of the windows

/// The environment `duckdb` gets: asked of the login shell once per run of the app, off the
/// main thread, and kept. Nothing waits for the shell: a window that opens before the
/// answer is there, and every window when the shell fails or takes longer than `timeout`,
/// starts its DuckDB with a plain environment instead (LauncherCore.LoginEnvironment and
/// SessionStart), and the first such window says so in its title bar for a while.
///
/// The shell is asked as early as `prepare` is called: at the very start of an ordinary run,
/// before the application object exists (Main.main). Measured, a warm start on an idle Mac:
/// the shell answers after 20 to 30 ms, the first window is made 110 ms later.
@MainActor
final class SessionEnvironment {
    /// How long the shell may run in the background before it is killed.
    static let timeout: TimeInterval = 4
    /// The one of this run of the app (the look at the PATH reads the shell's PATH from it).
    private(set) static weak var current: SessionEnvironment?
    private var request: EnvironmentRequest<SessionStart.Answer>?
    private var plain: [String: String]?
    private var noteWasShown = false

    init() {
        Self.current = self
    }

    private var account: LoginEnvironment.Account {
        LoginEnvironment.Account(homeDirectory: Surroundings.home, userName: NSUserName(), shellPath: Surroundings.loginShell)
    }
    private var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }
    private var locale: String? {
        LoginEnvironment.localeIdentifier(languageCode: Locale.current.language.languageCode?.identifier, regionCode: Locale.current.region?.identifier)
    }

    func prepare() {
        guard request == nil else { return }
        let inherited = Surroundings.environment
        let account = account
        let version = version
        let locale = locale
        // What the shell is started with: the app's own environment, already saying which
        // terminal application this is, as a terminal application does for its shells.
        let forShell = LoginEnvironment.session(captured: inherited, inherited: inherited, account: account, localeIdentifier: locale, appVersion: version)
        let dumper = [Bundle.main.executablePath ?? CommandLine.arguments[0], Main.printEnvironmentArgument]
        let timeout = Self.timeout
        Timeline.note("environment: asking the login shell")
        request = EnvironmentRequest {
            let began = Date()
            let result = LoginEnvironment.capture(shellPath: account.shellPath, command: dumper, environment: forShell,
                                                  homeDirectory: account.homeDirectory, timeout: timeout)
            switch result {
            case .success(let captured):
                NSLog("DuckDB: environment from %@ in %.2f s", account.shellPath, Date().timeIntervalSince(began))
                Timeline.note(String(format: "environment: the login shell answered after %.0f ms", Date().timeIntervalSince(began) * 1000))
                return SessionStart.Answer(environment: LoginEnvironment.session(captured: captured, inherited: inherited, account: account, localeIdentifier: locale, appVersion: version),
                                           zdotdir: captured[LoginEnvironment.zdotdirVariable] ?? captured["ZDOTDIR"])
            case .failure(let failure):
                NSLog("DuckDB: the login shell %@ did not give its environment (%@); using a plain one", account.shellPath, String(describing: failure))
                Timeline.note(String(format: "environment: the login shell was given up on after %.0f ms (\(failure))", Date().timeIntervalSince(began) * 1000))
                return SessionStart.Answer(environment: nil)
            }
        }
    }

    /// The environment for a window that opens now: the shell's if it is there, else the
    /// plain one, at once. `note`: what the window is to say about that (once per run).
    func forAWindowNow() -> (environment: [String: String], note: String?) {
        prepare()
        let inherited = Surroundings.environment
        let (environment, source) = SessionStart.environment(
            answer: request?.ifReady,
            plain: plain ?? LoginEnvironment.session(captured: nil, inherited: inherited, account: account, localeIdentifier: locale, appVersion: version))
        guard source != .shell else { return (environment, nil) }
        plain = environment
        Timeline.note("environment: this window starts without the shell's (\(source))")
        guard !noteWasShown else { return (environment, nil) }
        noteWasShown = true
        if source == .shellNotYet { NSLog("DuckDB: the login shell had not answered when the window opened; its DuckDB starts with a plain environment") }
        return (environment, SessionStart.note(for: source))
    }

    /// The login shell's environment; nil when it is not there (yet), or was given up on.
    var ofTheShell: [String: String]? { request?.ifReady?.environment }
    /// zsh's ZDOTDIR as the login shell has it, exported or not.
    var zdotdirOfTheShell: String? { request?.ifReady?.zdotdir }

    /// UI-MODE HOOK: the environment for the terminal of a database window, when the shell has
    /// answered or was given up on (the shell's, else the plain one).
    func whenReady(_ use: @escaping ([String: String]) -> Void) {
        whenTheShellHasAnswered { [weak self] in
            guard let self else { return }
            use(self.forAWindowNow().environment)
        }
    }

    /// When the shell has answered or was given up on: at once if that is now.
    func whenTheShellHasAnswered(_ then: @escaping @MainActor () -> Void) {
        prepare()
        request?.whenReady { _ in
            MainActor.assumeIsolated { then() }
        }
    }
}

@main
enum Main {
    static let printEnvironmentArgument = "--print-environment"
    static let checkForUpdatesArgument = "--check-for-updates"

    static func main() {
        Timeline.note("main")
        let arguments = CommandLine.arguments.dropFirst()
        if arguments.first == printEnvironmentArgument {
            // Run by the login shell on behalf of the app (LoginEnvironment): say what the
            // environment is, and nothing else. No application is started.
            FileHandle.standardOutput.write(LoginEnvironment.dump(ProcessInfo.processInfo.environment))
            exit(0)
        }
        if arguments.first == Shots.argument {
            // UI-MODE HOOK: draws the database windows into PNG files without showing them (Sources/DuckDB/Window/Shots.swift).
            Shots.run(Array(arguments.dropFirst()))
        }
        if arguments.first == EngineCheck.argument {
            // Asked by the build and release scripts: which engine is linked, and does it work. No application is started.
            EngineCheck.run(Array(arguments.dropFirst()))
        }
        // One question, answered by the local model and DuckDB, printed. No application is started (Sources/AskCommandLine/AskCommand.swift).
        if arguments.first == AskCommand.argument { AskCommand.run(Array(arguments.dropFirst()), home: Surroundings.home) }
        // Developer flag (Sources/DuckDB/Editor/EditorDemo.swift): the SQL editor alone in a window. Never returns.
        if arguments.first == EditorDemo.argument { MainActor.assumeIsolated { EditorDemo.run(Array(arguments.dropFirst())) } }
        let checkOnly = arguments.contains(checkForUpdatesArgument)
        if checkOnly {
            // `duckdb` in a shell asked for a look for updates. An app that is open looks on
            // its own schedule: it is left alone, and this one leaves without a trace.
            let identifier = Bundle.main.bundleIdentifier ?? "org.duckdb.DuckDB"
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: identifier).filter { $0.processIdentifier != getpid() }
            if !others.isEmpty { exit(0) }
        }
        // An ordinary run from here on: a broken pipe never ends it, and whatever does end it says so first (QuitLog.swift).
        QuitLog.begin()
        MainActor.assumeIsolated {
            // First of all, before the application object: the login shell is asked for the
            // environment of the windows, and has answered by the time the first one opens.
            let sessionEnvironment = SessionEnvironment()
            if !checkOnly { sessionEnvironment.prepare() }
            let application = NSApplication.shared
            let delegate = AppDelegate(checkOnly: checkOnly, sessionEnvironment: sessionEnvironment)
            application.delegate = delegate
            if checkOnly { application.setActivationPolicy(.accessory) }
            Timeline.note("NSApplication is there")
            withExtendedLifetime(delegate) { application.run() }
        }
    }
}
