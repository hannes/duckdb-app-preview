// `DuckDB --render-shots <dir> --home <dir> --session-check behaviours`: things that went wrong in the app as a
// whole, looked at with its own windows (off every screen), its engine and the scripted assistant:
//
//   help      words are typed into the help's search field and Return is pressed, as key events: the page that
//             opens is the best place found, not the one that was open
//   pipe      a named pipe is opened with the app while the SQL editor shows (its statement is not previewed;
//             run by the person it waits for the pipe, and Cancel ends it), then dropped on the conversation (it gets no view, and the turn ends)
//   words     a question with "mean/var" in it reaches the assistant as it was typed, with no file of the system
//   ready     a file that is asked for before the windows may open is opened when they may, without a first window being asked for
//   mixed     a file of data and a file of SQL opened together: the conversation takes the one, the other is a query tab, and the window stays with the conversation
//   session   a session that cannot be read: the window that opens in its place says so
//   quit      a file and a new window that are asked for while the clean-up of a quit runs are not opened
//
// A watch on another thread ends the run when the main thread stands still: a pipe that is opened waits for ever.
import AppKit
import Assistant
import DuckDBEngine
import LauncherCore
import Workbench

extension Shots {
    static func behaviourCheck(_ options: Options) async throws {
        guard Surroundings.homeIsIsolated else { throw Failure(description: "behaviours: only with a home directory of its own (CFFIXED_USER_HOME, HOME)") }
        final class Beat: @unchecked Sendable { let lock = NSLock(); var at = Date(); var step = "starting" }
        let beat = Beat()
        let pulse = Timer(timeInterval: 0.25, repeats: true) { _ in beat.lock.withLock { beat.at = Date() } }
        RunLoop.main.add(pulse, forMode: .common)
        Thread.detachNewThread {
            while true {
                Thread.sleep(forTimeInterval: 1)
                let (at, step) = beat.lock.withLock { (beat.at, beat.step) }
                if Date().timeIntervalSince(at) > 8 {
                    print("shots: FAILED: behaviours: the main thread stood still for 8 s during: \(step)")
                    fflush(stdout)
                    exit(1)
                }
            }
        }
        func step(_ name: String) { beat.lock.withLock { beat.step = name }; print("behaviours: \(name)"); fflush(stdout) }
        var failures: [String] = []
        func fileViews(_ window: DatabaseWindowController) async -> [String: String] {
            guard let snapshot = try? await window.model.instance?.catalog.snapshot() else { return [:] }
            return AskFileViews.names(in: snapshot)
        }
        func expect(_ holds: Bool, _ what: String) { if !holds { failures.append(what); print("behaviours: WRONG: \(what)") } }

        // MARK: help
        step("help: Return in the search field")
        let browser = HelpBrowserView(values: HelpFigures.values(menu: HelpMenu()))
        let helpWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 680), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        helpWindow.contentView = browser
        place(helpWindow)
        browser.open(HelpLink(.settings))
        expect(browser.topic == .settings, "the help did not open at Settings")
        helpWindow.makeFirstResponder(browser.searchField)
        func key(_ characters: String, _ code: UInt16) -> NSEvent? {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: helpWindow.windowNumber,
                             context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
        }
        for character in "live preview" { if let event = key(String(character), 0) { helpWindow.sendEvent(event) } }
        await pause(0.2)
        let typedByKeys = browser.searchField.stringValue == "live preview"
        if !typedByKeys {
            // (A window that is not the key window may not get its text through the input system: the field is filled as typing fills it.)
            (helpWindow.firstResponder as? NSTextView)?.insertText("live preview", replacementRange: NSRange(location: 0, length: (browser.searchField.stringValue as NSString).length))
            await pause(0.2)
        }
        print("behaviours: help: the field holds \(browser.searchField.stringValue.debugDescription) (\(typedByKeys ? "typed as key events" : "put in as text")); the list: \(browser.listedTitles.prefix(3))")
        expect(browser.query == "live preview", "the help's search did not take the words: \(browser.query.debugDescription)")
        expect(browser.topic == .settings, "searching alone changed the page")
        if let event = key("\r", 36) { helpWindow.sendEvent(event) }
        await pause(0.2)
        print("behaviours: help: after Return the page is \(browser.topic)")
        expect(browser.listedTitles.first?.hasPrefix(browser.topic.title) == true, "Return opened \(browser.topic), not the first place found (\(browser.listedTitles.first ?? "none"))")
        expect(browser.topic != .settings, "Return stayed on the page that was open")
        helpWindow.orderOut(nil)

        // MARK: the window
        let assistant = MockAssistant(library: MockModelLibrary(physicalMemory: 64 << 30, ready: ["slide-rule-12b"]))
        assistant.setSQLFallback(.statements(["SELECT avg(id) AS mean, var_samp(id) AS var FROM ducks"]))
        let services = AskServices.mock(assistant)
        services.opensNewWindowsAsking = false
        for name in ["Session", "Tabs", "results", "scratch"] { try? FileManager.default.removeItem(at: options.home.appendingPathComponent(name)) }
        // (The session of the launch before is there and cannot be read, neither it nor the copy before it.)
        let sessionFolder = options.home.appendingPathComponent("Session")
        try FileManager.default.createDirectory(at: sessionFolder, withIntermediateDirectories: true)
        for name in ["session.json", "session.backup.json"] { try Data("{ this is no session".utf8).write(to: sessionFolder.appendingPathComponent(name)) }
        let coordinator = try coordinator(options, ask: services)
        // (A run that only looked for updates has no first window: what it is asked for then waits, and is
        // opened when the run becomes an ordinary one, which makes the windows ready and nothing else.)
        step("ready: a file asked for before the windows may open is opened when they may")
        let early = options.home.appendingPathComponent("asked-early.sql")
        try Data("SELECT 'asked early';\n".utf8).write(to: early)
        coordinator.open([early])
        expect(coordinator.windows.isEmpty, "a window opened before the windows were ready")
        coordinator.makeReady()
        let earlyTexts = coordinator.windows.flatMap { $0.model.tabs.map(\.text) }
        print("behaviours: ready: \(coordinator.windows.count) window(s), with the texts \(earlyTexts)")
        expect(coordinator.windows.count == 1 && earlyTexts.contains { $0.contains("asked early") }, "the file that was asked for early was not opened: \(earlyTexts)")
        guard coordinator.openFirstWindow(testInput: []) else { throw Failure(description: "no first window") }
        expect(coordinator.windows.count == 1, "the first window was opened a second time")
        try await settle(coordinator)
        let window = coordinator.windows[0]
        step("session: one that could not be read is said in the first window")
        print("behaviours: session: the first window says \((window.noticeBar.isHidden ? "nothing" : window.noticeBar.text).debugDescription)")
        expect(!window.noticeBar.isHidden && window.noticeBar.text.contains("session"), "the window that opens in place of a session that could not be read says nothing of it")
        if let setup = window.surfaces.services.setup { try await wait("the list of models") { setup.isLoaded } }
        setText(window, "CREATE TABLE ducks AS SELECT range AS id FROM range(42);\n")
        try await runAndWait(window, all: true)

        // MARK: a named pipe
        let folder = options.home.appendingPathComponent("pipes")
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pipe = folder.appendingPathComponent("feed.csv").standardizedFileURL
        guard mkfifo(pipe.path, 0o600) == 0 else { throw Failure(description: "no named pipe at \(pipe.path)") }
        step("pipe: opened with the app while the SQL editor shows")
        let tabsBefore = window.model.tabs.count
        coordinator.open([pipe])
        try await wait("the query tab of the pipe") { window.model.tabs.count == tabsBefore + 1 }
        await pause(2)      // (the live preview has had its time)
        if let tab = window.model.selectedTab {
            print("behaviours: pipe: the tab reads \(tab.text.debugDescription); preview: \(tab.previewNote); running: \(tab.isRunning)")
            expect(tab.text.contains(pipe.path), "the tab does not name the pipe")
            if case .notPreviewable = tab.previewNote {} else { expect(false, "the statement on the pipe was not refused by the preview: \(tab.previewNote)") }
            expect(!tab.isRunning && tab.previewSlot == nil, "something ran on the pipe")
        }
        step("pipe: the statement is run by the person, then cancelled")
        if let tab = window.model.selectedTab {
            window.runStatement(nil)
            await pause(0.7)
            expect(tab.isRunning, "the statement on the pipe does not run")
            let asked = Date()
            window.cancelRun(nil)
            try? await wait("the run on the pipe to end", timeout: 6) { !tab.isRunning }
            print("behaviours: pipe: Cancel ended the run after \(String(format: "%.2f", Date().timeIntervalSince(asked))) s; running: \(tab.isRunning)")
            expect(!tab.isRunning, "Cancel did not end the statement that waits for the pipe")
            if tab.isRunning { let writer = open(pipe.path, O_WRONLY | O_NONBLOCK); if writer >= 0 { close(writer) } }
        }
        step("pipe: dropped on the conversation")
        window.surfaces.show(.ask)
        await pause(0.3)
        guard let ask = window.surfaces.ask, let drop = ask.view as? AskDropView else { throw Failure(description: "no conversation to drop on") }
        let took = drop.onDrop([pipe])
        let conversation = window.model.ask
        let began = Date()
        try await wait("the turn about the pipe to end", timeout: 30) { !conversation.isRunning }
        await conversation.waitUntilIdle()
        let views = await fileViews(window)
        let dropTurn = conversation.turns.last
        print("behaviours: pipe: the drop was \(took ? "taken" : "refused"); the turn ended after \(String(format: "%.1f", Date().timeIntervalSince(began))) s as \(dropTurn.map { "\($0.state)" } ?? "none"); views: \(views); seen: \((dropTurn?.steps.first?.seen ?? "").debugDescription)")
        expect(views.isEmpty, "the pipe got a view: \(views)")
        expect(!(dropTurn?.steps.first?.seen ?? "").contains("column"), "columns were read from the pipe")

        // MARK: words with a slash
        step("words: a question with mean/var")
        conversation.clear()
        for subject in conversation.subjects { conversation.removeSubject(subject) }
        let question = "What is the mean/var of id per prod/dev in ducks?"
        guard conversation.ask(question) != nil else { throw Failure(description: "the question could not be asked") }
        try await wait("the answer", timeout: 30) { !conversation.isRunning }
        await conversation.waitUntilIdle()
        let request = assistant.draftRequests.last
        let asked = request?.question ?? ""
        let turn = conversation.turns.last
        let schema = request?.schema ?? ""
        let viewsAfter = await fileViews(window)
        print("behaviours: words: the assistant was asked \(asked.debugDescription), with \(schema.count) characters about what there is; the turn \(turn.map { "\($0.state)" } ?? "none"); subjects: \(conversation.subjects.map(\.path)); views: \(viewsAfter)")
        expect(asked == question, "the question did not reach the assistant as typed")
        expect(conversation.subjects.isEmpty && viewsAfter.isEmpty, "the question made files of the system its subject")
        expect(!schema.contains("/var") && !schema.contains("/dev") && !asked.contains("File "), "files of the system were told to the assistant")
        expect(schema.contains("ducks"), "the assistant was not told of the table")

        // MARK: a mixed selection
        step("mixed: a file of data and a file of SQL are opened together while the conversation shows")
        let mixedData = options.home.appendingPathComponent("mixed.csv"), mixedQuery = options.home.appendingPathComponent("mixed.sql")
        try Data("id,name\n1,mallard\n2,teal\n".utf8).write(to: mixedData)
        try Data("SELECT 'mixed in';\n".utf8).write(to: mixedQuery)
        if window.surfaces.surface != .ask { window.surfaces.show(.ask) }
        coordinator.open([mixedData, mixedQuery])
        await pause(0.3)
        try await wait("the conversation to be done with the file", timeout: 30) { !conversation.isRunning }
        await conversation.waitUntilIdle()
        let mixedTexts = coordinator.windows.flatMap { $0.model.tabs.map(\.text) }
        print("behaviours: mixed: the window shows \(window.surfaces.surface); subjects: \(conversation.subjects.map { ($0.path as NSString).lastPathComponent }); tabs: \(mixedTexts.count)")
        expect(conversation.subjects.contains { $0.path.hasSuffix("mixed.csv") }, "the conversation did not take the file of data")
        expect(mixedTexts.contains { $0.contains("mixed in") }, "the file of SQL did not become a query tab")
        expect(window.surfaces.surface == .ask, "the window left the conversation that had just taken the file, for \(window.surfaces.surface)")

        // MARK: opened while quitting
        step("quit: a file and a new window are asked for while the app quits")
        let late = options.home.appendingPathComponent("opened-late.duckdb")
        try? FileManager.default.removeItem(at: late)
        FileManager.default.createFile(atPath: late.path, contents: nil)
        let windowsBefore = coordinator.windows.count
        // (From the run loop, as a key press: the clean-up keeps the run loop going, and what arrives then, a file
        // from the Finder or a click on the Dock, is served inside it.)
        let quit = Timer(timeInterval: 0, repeats: false) { _ in MainActor.assumeIsolated {
            var served = false
            let arrives = Timer(timeInterval: 0, repeats: false) { _ in MainActor.assumeIsolated {
                served = coordinator.isQuitting
                coordinator.open([late])
                coordinator.newDatabaseWindow(nil)
            } }
            RunLoop.main.add(arrives, forMode: .default)
            coordinator.quit()
            let shown = visibleWindows()
            let saved = coordinator.sessionSnapshot?.windows.count ?? -1
            print("behaviours: quit: asked during the clean-up: \(served); windows \(windowsBefore) before and \(coordinator.windows.count) after; in the session: \(saved); on screen: \(shown)")
            expect(served, "nothing was asked for during the clean-up: the check does not check")
            expect(coordinator.windows.count == windowsBefore, "a window was opened while the app quit")
            expect(saved == windowsBefore, "the session has \(saved) windows after a quit with \(windowsBefore)")
            expect(shown.isEmpty, "something showed while the app quit: \(shown)")
            pulse.invalidate()
            if failures.isEmpty { print("behaviours: PASSED") } else { print("shots: FAILED: behaviours: " + failures.joined(separator: "; ")) }
            fflush(stdout)
            exit(failures.isEmpty ? 0 : 1)
        } }
        RunLoop.main.add(quit, forMode: .common)
        await pause(30)
        throw Failure(description: "behaviours: the app did not quit")
    }
}
