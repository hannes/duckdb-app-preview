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
//   settings  the Column Explorer is switched in Settings: the window that is open follows
//   backspace Backspace at the beginning of a line, as a key in the SQL editor: in lines of the person's own the line break goes; in a statement
//             the formatter laid out the cursor goes to the end of the word before; and what forward Delete and Option-Backspace do there
//   keys      the results and the conversation with keys alone: in the results the arrows with Shift and Command, Page Up, Home and End,
//             Select All, Space for a cell's value; in the conversation Shift-Return, Return, and where the keyboard is after the answer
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
        print("behaviours: keys: a new window opens with the keyboard in \(window.window.firstResponder.map { String(describing: type(of: $0)) } ?? "nothing")")
        expect(window.window.firstResponder is NSTextView, "a new window opens with the keyboard in no text")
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

        // MARK: a setting that windows have a switch for
        step("settings: the Column Explorer is switched in Settings while a window is open")
        let explorerBefore = window.results.isExplorerWanted
        coordinator.settings.showColumnExplorer = !coordinator.settings.showColumnExplorer
        await pause(0.2)
        let explorerSet = coordinator.settings.showColumnExplorer
        print("behaviours: settings: the explorer was \(explorerBefore) in the window; the setting is \(explorerSet) now, the window \(window.results.isExplorerWanted)")
        expect(window.results.isExplorerWanted == explorerSet, "the open window did not follow the setting")
        coordinator.settings.showColumnExplorer = !explorerSet
        await pause(0.2)
        expect(window.results.isExplorerWanted == !explorerSet, "the open window did not follow the setting back")

        // MARK: Backspace at the beginning of a line
        step("backspace: at the beginning of a line, in the editor, as a key")
        if window.surfaces.surface != .sql { window.surfaces.show(.sql) }
        await pause(0.3)
        /// The key as an event to the window; when a window that is not the key window does not pass it on, to the
        /// text view itself. `nil` when there is no editor.
        func press(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) -> String? {
            guard let editor = window.queryArea.editor else { return nil }
            let before = (editor.text, editor.selectedRange)
            window.window.makeFirstResponder(editor.textView)
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                               isARepeat: false, keyCode: code) else { return nil }
            window.window.sendEvent(event)
            if editor.text == before.0, editor.selectedRange == before.1 {
                editor.textView.keyDown(with: event)
                return "to the text view"
            }
            return "to the window"
        }
        func breaks(_ text: String) -> Int { text.filter(\.isNewline).count }
        func marked() -> String {
            guard let editor = window.queryArea.editor else { return "" }
            return (editor.text as NSString).replacingCharacters(in: NSRange(location: min(editor.selectedRange.location, (editor.text as NSString).length), length: 0), with: "|").debugDescription
        }
        let backspace = "\u{7F}", delete = "\u{F728}"
        // Lines of the person's own, in a statement the formatter has not laid out: the break goes, like any character.
        setText(window, "SELECT 3\n\n2;", cursor: 10)
        await pause(0.4)
        var route = press(backspace, 51)
        await pause(0.3)
        var after = window.queryArea.editor?.text ?? ""
        print("behaviours: backspace: own lines: \(marked()) (the key went \(route ?? "nowhere"))")
        expect(breaks(after) == 1 && after.contains("3") && after.contains("2;"), "Backspace at the beginning of the third line left \(after.debugDescription)")
        // A statement as the formatter writes it: the break is the formatter's; the key goes to the end of the word before and deletes nothing.
        let laidOut = "SELECT id\nFROM ducks"
        setText(window, laidOut, cursor: 10)
        await pause(0.4)
        route = press(backspace, 51)
        await pause(0.3)
        after = window.queryArea.editor?.text ?? ""
        print("behaviours: backspace: laid out: \(marked()) (the key went \(route ?? "nowhere"))")
        expect(after == laidOut && window.queryArea.editor?.selectedRange.location == 9, "Backspace before FROM of a laid out statement gave \(marked())")
        // Its neighbours. Forward Delete at the end of a line, Option-Backspace across a break, Backspace behind indentation:
        // in lines of the person's own each deletes what it says.
        setText(window, "SELECT 3\n\n2;", cursor: 8)
        await pause(0.4)
        _ = press(delete, 117, [.function])
        await pause(0.3)
        after = window.queryArea.editor?.text ?? ""
        print("behaviours: backspace: forward Delete at the end of a line: \(marked())")
        expect(breaks(after) == 1, "forward Delete at the end of the first line left \(after.debugDescription)")
        setText(window, "SELECT 3\n\n2;", cursor: 10)
        await pause(0.4)
        _ = press(backspace, 51, [.option])
        await pause(0.3)
        after = window.queryArea.editor?.text ?? ""
        print("behaviours: backspace: Option-Backspace at the beginning of a line: \(marked())")
        expect(after != "SELECT 3\n\n2;" && after.hasSuffix("2;"), "Option-Backspace at the beginning of the third line did nothing, or took what is behind the cursor: \(after.debugDescription)")
        setText(window, "SELECT 3\n\n    2;", cursor: 14)
        await pause(0.4)
        _ = press(backspace, 51)
        await pause(0.3)
        after = window.queryArea.editor?.text ?? ""
        print("behaviours: backspace: behind indentation of the person's own: \(marked())")
        expect(after != "SELECT 3\n\n    2;" && after.hasSuffix("2;"), "Backspace behind indentation did nothing: \(after.debugDescription)")
        // And in a statement the formatter laid out: the same keys delete nothing they would get back, and take nothing else.
        setText(window, laidOut, cursor: 9)
        await pause(0.4)
        _ = press(delete, 117, [.function])
        await pause(0.4)
        after = window.queryArea.editor?.text ?? ""
        print("behaviours: backspace: forward Delete before the break of a laid out statement: \(marked())")
        expect(after.contains("id") && after.uppercased().contains("FROM DUCKS"), "forward Delete at the end of the line of a laid out statement took a letter: \(after.debugDescription)")
        setText(window, laidOut, cursor: 10)
        await pause(0.4)
        _ = press(backspace, 51, [.option])
        await pause(0.4)
        after = window.queryArea.editor?.text ?? ""
        print("behaviours: backspace: Option-Backspace before FROM of a laid out statement: \(marked())")
        expect(after.uppercased().contains("FROM DUCKS"), "Option-Backspace before FROM took what is behind the cursor: \(after.debugDescription)")

        // MARK: keys alone
        step("keys: the results and the conversation with keys alone")
        window.chooseSegmentForChecks(1)
        await pause(0.3)
        expect(window.window.firstResponder === window.queryArea.editor?.textView, "the SQL editor does not open with the keyboard in it")
        setText(window, "SELECT range AS id, range * 2 AS twice, 'duck ' || range AS name FROM range(200);\n")
        try await runAndWait(window, all: true)
        await pause(0.5)
        let host = window.window
        expect(host.firstResponder === window.queryArea.editor?.textView, "after a run the keyboard is not in the editor")
        /// A key to whatever has the keyboard, as the window gives it.
        func strike(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: host.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                               isARepeat: false, keyCode: code) else { return }
            host.firstResponder?.keyDown(with: event)
        }
        func named(_ responder: NSResponder?) -> String { responder.map { String(describing: type(of: $0)) } ?? "nothing" }
        let grid = window.results.grid
        /// The way of the keyboard from one part of the window to the next (Tab; Control-Tab out of a text), from a
        /// view until it is back there: the views' own chain, as the window lays it out when it is asked for the next one.
        func way(from start: NSView) -> (names: [String], views: [NSView], back: Bool) {
            if host.autorecalculatesKeyViewLoop { host.recalculateKeyViewLoop() }
            var names: [String] = [], views: [NSView] = []
            var at = start
            for _ in 0..<80 {
                guard let next = at.nextValidKeyView else { return (names, views, false) }
                if next === start { return (names, views, true) }
                if views.contains(where: { $0 === next }) { return (names, views, false) }
                names.append(String(describing: type(of: next)))
                views.append(next)
                at = next
            }
            return (names, views, false)
        }
        if let editor = window.queryArea.editor {
            let found = way(from: editor.textView)
            print("behaviours: keys: from the editor the keyboard goes to \(found.names)\(found.back ? " and back" : "")")
            expect(found.views.contains { grid.isTable($0) }, "the results are not reached from the editor with the keyboard: \(found.names)")
            expect(found.back, "the keyboard does not come back to the editor: \(found.names)")
        }
        if let editor = window.queryArea.editor {
            // Tab in the editor is the editor's: it changes the text and the keyboard stays.
            let before = editor.text
            host.makeFirstResponder(editor.textView)
            editor.textView.setSelectedRange(NSRange(location: (before as NSString).length, length: 0))
            strike("\t", 48)
            await pause(0.2)
            print("behaviours: keys: Tab in the editor gave \((editor.text as NSString).substring(from: min((before as NSString).length, (editor.text as NSString).length)).debugDescription); the keyboard is in \(named(host.firstResponder))")
            expect(editor.text != before && host.firstResponder === editor.textView, "Tab in the editor moved the keyboard to \(named(host.firstResponder)), or did nothing")
            // A sheet that comes and goes gives the keyboard back.
            let alert = NSAlert()
            alert.messageText = "A sheet"
            alert.beginSheetModal(for: host) { _ in }
            await pause(0.4)
            if let sheet = host.attachedSheet { host.endSheet(sheet) }
            await pause(0.4)
            expect(host.firstResponder === editor.textView, "after a sheet the keyboard is in \(named(host.firstResponder)), not in the editor")
            // To the Terminal and back.
            window.chooseSegmentForChecks(2)
            await pause(1.0)
            let inTerminal = named(host.firstResponder)
            window.chooseSegmentForChecks(1)
            await pause(1.0)
            print("behaviours: keys: in the Terminal the keyboard is in \(inTerminal); back in the editor in \(named(host.firstResponder))")
            expect(inTerminal.contains("Terminal"), "in the Terminal the keyboard is in \(inTerminal)")
            expect(host.firstResponder === window.queryArea.editor?.textView, "back from the Terminal the keyboard is in \(named(host.firstResponder)), not in the editor")
        }
        grid.focus()
        func cells() -> String { grid.selection.map { "\($0.rows.lowerBound)...\($0.rows.upperBound) x \($0.columns.lowerBound)...\($0.columns.upperBound), at \($0.focus.row),\($0.focus.column)" } ?? "none" }
        let arrowLeft: UInt16 = 123, arrowRight: UInt16 = 124, arrowDown: UInt16 = 125, arrowUp: UInt16 = 126
        strike("\u{F701}", arrowDown)
        expect(cells() == "0...0 x 0...0, at 0,0", "the first arrow key did not take the first cell: \(cells())")
        strike("\u{F701}", arrowDown)
        strike("\u{F703}", arrowRight)
        expect(cells() == "1...1 x 1...1, at 1,1", "Down and Right went to \(cells())")
        strike("\u{F701}", arrowDown, [.shift])
        strike("\u{F701}", arrowDown, [.shift])
        strike("\u{F703}", arrowRight, [.shift])
        expect(cells() == "1...3 x 1...2, at 3,2", "Shift with the arrows selected \(cells())")
        strike("\u{F700}", arrowUp)
        strike("\u{F702}", arrowLeft)
        expect(cells() == "2...2 x 1...1, at 2,1", "Up and Left from a selection went to \(cells())")
        strike("\u{F701}", arrowDown, [.command])
        await pause(0.2)
        expect(cells() == "199...199 x 1...1, at 199,1" && grid.shownRows.contains(199), "Command-Down went to \(cells()), shown rows \(grid.shownRows)")
        strike("\u{F702}", arrowLeft, [.command])
        strike("\u{F72C}", 116)
        expect(grid.selection?.focus.column == 0 && (grid.selection?.focus.row ?? 199) < 199, "Command-Left and Page Up went to \(cells())")
        strike("\u{F729}", 115)
        await pause(0.2)
        expect(cells() == "0...0 x 0...0, at 0,0" && grid.shownRows.contains(0), "Home went to \(cells()), shown rows \(grid.shownRows)")
        strike("\u{F72B}", 119, [.shift])
        expect(cells() == "0...199 x 0...0, at 199,0", "Shift-End selected \(cells())")
        host.firstResponder?.tryToPerform(#selector(NSResponder.selectAll(_:)), with: nil)
        expect(cells().hasPrefix("0...199 x 0...2"), "Select All selected \(cells())")
        strike("\u{F700}", arrowUp, [.command])
        await pause(0.2)
        strike(" ", 49)
        await pause(0.3)
        print("behaviours: keys: the grid has \(cells()); Space on a cell \(grid.isInspecting ? "shows its value" : "shows nothing")")
        expect(grid.isInspecting, "Space on a cell did not show its value")
        grid.closeInspector()
        expect(grid.hasTheKeyboard, "the results lost the keyboard to \(named(host.firstResponder))")

        // The conversation: the question is typed, Shift-Return is a line of it, Return asks, and the next one can be typed at once.
        window.chooseSegmentForChecks(0)
        await pause(0.4)
        if let asking = window.surfaces.askArea?.shown {
            conversation.clear()
            print("behaviours: keys: the conversation opens with the keyboard in \(named(host.firstResponder))")
            expect(host.firstResponder === asking.input, "the conversation does not open with the keyboard in its input, but in \(named(host.firstResponder))")
            host.makeFirstResponder(asking.input)
            asking.input.insertText("How many ducks", replacementRange: NSRange(location: NSNotFound, length: 0))
            strike("\r", 36, [.shift])
            asking.input.insertText("are there?", replacementRange: NSRange(location: NSNotFound, length: 0))
            expect(asking.input.string == "How many ducks\nare there?", "Shift-Return in the input gave \(asking.input.string.debugDescription)")
            let turnsBefore = conversation.turns.count
            strike("\r", 36)
            await pause(0.2)
            expect(conversation.turns.count == turnsBefore + 1 && asking.input.string.isEmpty, "Return did not ask: \(conversation.turns.count - turnsBefore) turns, the input holds \(asking.input.string.debugDescription)")
            try await wait("the answer to the question that was typed", timeout: 30) { !conversation.isRunning }
            await conversation.waitUntilIdle()
            await pause(0.3)
            print("behaviours: keys: after the answer the keyboard is in \(named(host.firstResponder)); the question was \((conversation.turns.last?.question ?? "").debugDescription)")
            expect(conversation.turns.last?.question == "How many ducks\nare there?", "the question was asked as \((conversation.turns.last?.question ?? "").debugDescription)")
            expect(host.firstResponder === asking.input, "after the answer the keyboard is not in the input, but in \(named(host.firstResponder))")
            let around = way(from: asking.input)
            print("behaviours: keys: from the input the keyboard goes to \(around.names)\(around.back ? " and back" : "")")
            expect(around.back, "the keyboard does not come back to the conversation's input: \(around.names)")
            // Return on nothing asks nothing.
            strike("\r", 36)
            await pause(0.2)
            expect(conversation.turns.count == turnsBefore + 1, "Return in an empty input asked something")
        } else {
            expect(false, "no conversation shows")
        }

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

        // MARK: Save Database As onto another window's file
        step("save: onto the file of a window that has handed it to the terminal")
        let held = options.home.appendingPathComponent("held.duckdb")
        for suffix in ["", ".wal"] { try? FileManager.default.removeItem(atPath: held.path + suffix) }
        coordinator.open(held)
        func onHeld() -> DatabaseWindowController? { coordinator.windows.first { $0 !== window && $0.model.location.fileURL?.lastPathComponent == "held.duckdb" } }
        try await wait("the window on the file") { onHeld() != nil }
        try await settle(coordinator)
        if let other = onHeld() {
            if other.surfaces.surface != .sql { other.surfaces.show(.sql) }
            await pause(0.3)
            setText(other, "CREATE TABLE held_here AS SELECT 42 AS answer;\n")
            try await runAndWait(other, all: true)
            // (As the switch to the Terminal does: the window keeps the file, the engine has let go of it.)
            await other.model.suspend()
            func inode() -> UInt64 { ((try? FileManager.default.attributesOfItem(atPath: held.path))?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0 }
            let before = inode()
            let began = window.saveDatabase(onto: held)
            if began { try await wait("the save to end", timeout: 30) { window.window.attachedSheet == nil } }
            if let sheet = window.window.attachedSheet { window.window.endSheet(sheet) }
            await pause(0.5)
            try? await settle(coordinator)
            print("behaviours: save: begun: \(began); the file is \(inode() == before ? "the same" : "another"); the first window is on \(window.model.location.fileURL?.lastPathComponent ?? "no file")")
            expect(!began && inode() == before, "the file of a window in the Terminal was replaced by another window's database")
            expect(window.model.location.fileURL == nil || window.model.location.fileURL?.lastPathComponent != "held.duckdb", "two windows are on one file")
            try? await other.model.resume()
            try? await settle(coordinator)
        } else {
            expect(false, "no second window on the file")
        }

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

    /// `--session-check locked-results`: the folder for results cannot be written to (as with a home folder on a
    /// volume that is read-only). A window opens and runs a statement; it says once that results are held in
    /// memory, and a second window does not say it again.
    /// `--session-check terminal`: a terminal window with the real command line client in
    /// it, driven the hard way: a flood of long lines while the window changes its size, a
    /// long statement, and the client killed while a program in it has the other screen.
    static func terminalCheck(_ options: Options) async throws {
        guard Surroundings.homeIsIsolated else { throw Failure(description: "terminal: only with a home directory of its own (CFFIXED_USER_HOME, HOME)") }
        var failures: [String] = []
        func expect(_ holds: Bool, _ what: String) { if !holds { failures.append(what); print("terminal: WRONG: \(what)") } }
        let alone = TerminalWindowController(settings: AppSettings(), names: WindowNames(), neighbour: nil)
        alone.isEmbedded = true                                         // (leaves no remembered frame behind in this home)
        place(alone.window)
        let base = try environment(options, appSettings: AppSettings())
        base.whenEnvironmentReady { alone.start(executable: base.clientURL.path, environment: $0, directory: base.homeDirectory) }
        try await wait("the terminal's client") { alone.sessionIsRunning }
        let terminal = alone.terminalForChecks
        func cursorLine() -> String { terminal.getLine(row: terminal.getCursorLocation().y)?.translateToString(trimRight: true) ?? "" }
        func screen() -> String { (0..<terminal.rows).map { terminal.getLine(row: $0)?.translateToString(trimRight: true) ?? "" }.joined(separator: "\n") }
        func atThePrompt() -> Bool { !terminal.isCurrentBufferAlternate && cursorLine().hasSuffix("D") || cursorLine().hasSuffix("D ") }
        try await wait("the prompt") { atThePrompt() }
        let clock = ContinuousClock()

        // A flood of lines longer than the window is wide, while the window changes its size.
        alone.writeForChecks(".pager off\n.mode csv\n")
        await pause(0.5)
        alone.writeForChecks("select range, repeat('x', 150) from range(60000);\n")
        var start = clock.now
        let sizes = [NSSize(width: 500, height: 300), NSSize(width: 1200, height: 700), NSSize(width: 260, height: 160), NSSize(width: 900, height: 500), NSSize(width: 640, height: 400)]
        var changes = 0
        while changes < 40 {
            alone.window.setContentSize(sizes[changes % sizes.count])
            changes += 1
            await pause(0.05)
        }
        try await wait("the prompt after the flood", timeout: 90) { atThePrompt() }
        await pause(0.5)
        try await wait("the prompt after the flood, still", timeout: 90) { atThePrompt() }
        print("terminal: nine megabytes of long lines and \(changes) changes of size took \(clock.now - start); the window is \(terminal.cols)x\(terminal.rows)")
        alone.writeForChecks(".mode duckbox\nselect 4242 as marker, repeat('w', 400) as wide;\n")
        try await wait("the answer after the flood") { screen().contains("4242") && atThePrompt() }
        // The table is as wide as the window is now: its right edge is in the last column.
        let edge = screen().split(separator: "\n").first { $0.hasPrefix("┌") }.map { $0.count } ?? 0
        expect(edge == terminal.cols || edge == terminal.cols - 1, "after the changes of size the client draws for \(edge) columns in a window of \(terminal.cols)")

        // A long statement, as a paste delivers it. (Not longer: the client itself does not
        // answer a line of 400,000 characters, in any terminal.)
        for count in [20_000, 200_000] {
            start = clock.now
            alone.writeForChecks("select length('" + String(repeating: "0123456789", count: count / 10) + "') as pasted;\n")
            do {
                try await wait("the answer to a long statement", timeout: 60) { screen().contains("\(count) │") && atThePrompt() }
                print("terminal: a statement of \(count) characters was answered after \(clock.now - start)")
            } catch {
                expect(false, "a statement of \(count) characters was not answered in a minute")
                break
            }
        }

        // The client is killed while a program has the other screen and the mouse, as a pager or an editor has.
        alone.writeForChecks(".shell printf '\\033[?1049h\\033[?1000h\\033[2J\\033[Hon the other screen'; sleep 1; kill -9 $PPID\n")
        do { try await wait("the other screen", timeout: 10) { terminal.isCurrentBufferAlternate } } catch { expect(false, "the other screen was not taken; the screen: \(screen().suffix(300).debugDescription)") }
        print("terminal: before the kill: other screen \(terminal.isCurrentBufferAlternate), mouse \(terminal.mouseMode), cursor line \(cursorLine().debugDescription)")
        try await wait("the client's end") { !alone.sessionIsRunning }
        await pause(1)
        let left = screen()
        print("terminal: after the kill: other screen \(terminal.isCurrentBufferAlternate), mouse \(terminal.mouseMode); the last lines: \(left.split(separator: "\n").suffix(4).joined(separator: " | ").debugDescription)")
        expect(left.contains("ended by signal 9"), "the window does not say that the client was killed: \(left.suffix(300).debugDescription)")
        expect(!terminal.isCurrentBufferAlternate, "the window is left on the other screen")
        expect(terminal.mouseMode == .off, "the mouse is still reported to a client that is gone")
        let all = alone.selectAllForChecks()
        expect(all.contains("4242") && all.contains("ended by signal 9"), "what was printed before cannot be selected: \(all.count) characters, the end \(all.suffix(200).debugDescription)")
        // A line that was wrapped is one line in what Copy gives.
        expect(all.contains(String(repeating: "x", count: 150)), "a line longer than the window is wide is not one line in what is copied")
        alone.closeForGood()
        guard failures.isEmpty else { throw Failure(description: "terminal: " + failures.joined(separator: "; ")) }
        print("terminal: all held")
    }

    /// The memory this process has in use, in megabytes.
    static func megabytesInUse() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
        return result == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : 0
    }

    /// `--session-check long-conversation[:<turns>]`: a conversation of several hundred turns with the scripted
    /// assistant, in a window: what a turn costs at the start and at the end, that the conversation stays
    /// where the person scrolled it to while an answer arrives, and what it costs to show all of it anew.
    static func longConversationCheck(_ count: Int, _ options: Options) async throws {
        guard Surroundings.homeIsIsolated else { throw Failure(description: "long-conversation: only with a home directory of its own (CFFIXED_USER_HOME, HOME)") }
        var failures: [String] = []
        func expect(_ holds: Bool, _ what: String) { if !holds { failures.append(what); print("long-conversation: WRONG: \(what)") } }
        for name in ["Session", "Tabs", "results", "scratch"] { try? FileManager.default.removeItem(at: options.home.appendingPathComponent(name)) }
        let answer = "There are {{result:$last|value}} ducks of **each** kind.\n\n{{result:$last}}\n\n- one remark\n- another\n\nAnd a paragraph that goes on for a while, so that the turn has the height an answer has."
        let script = MockScript([.call(ToolName.listTables, [:]), .call(ToolName.runQuery, ["sql": "SELECT range AS kind, 42 AS ducks FROM range(24)"]), .say(answer)])
        let assistant = MockAssistant(library: MockModelLibrary(physicalMemory: 64 << 30, ready: ["slide-rule-12b"]), fallback: script)
        let services = AskServices.mock(assistant)
        let coordinator = try coordinator(options, ask: services)
        coordinator.makeReady()
        guard coordinator.openFirstWindow(testInput: []) else { throw Failure(description: "no first window") }
        try await settle(coordinator)
        let window = coordinator.windows[0]
        if window.surfaces.surface != .ask { window.chooseSegmentForChecks(0) }
        await pause(0.5)
        guard let asking = window.surfaces.askArea?.shown else { throw Failure(description: "no conversation shows") }
        let conversation = window.model.ask
        conversation.usesToolSession = true
        let clock = ContinuousClock()
        var times: [Duration] = []
        for index in 0..<count {
            let start = clock.now
            guard conversation.ask("Question \(index + 1): how many ducks of each kind?") != nil else { throw Failure(description: "question \(index + 1) was not taken") }
            await conversation.waitUntilIdle()
            asking.view.layoutSubtreeIfNeeded()
            times.append(clock.now - start)
            if index % 25 == 24 { await pause(0.05) }       // (the window draws now and then, as it does between a person's questions)
        }
        func each(_ range: Range<Int>) -> Duration { times[range].reduce(.zero, +) / range.count }
        let first = each(0..<min(10, count)), last = each(max(0, count - 10)..<count)
        print("long-conversation: \(count) turns; a turn took \(first) at the start and \(last) at the end; \(megabytesInUse()) MB in use; \(asking.turnsInTheWindowForChecks) turns have their views in the window")
        expect(asking.turnsInTheWindowForChecks <= 40, "\(asking.turnsInTheWindowForChecks) turns have their views in the window at once")
        // (With a view kept for every turn, 300 turns took 500 MB.)
        if count >= 300 { expect(megabytesInUse() < 300, "\(count) turns take \(megabytesInUse()) MB") }
        expect(conversation.turns.count == count && conversation.turns.allSatisfy { $0.state == .finished }, "not every turn finished: \(conversation.turns.filter { $0.state == .finished }.count) of \(count)")
        expect(last < .milliseconds(1500), "a turn at the end of \(count) takes \(last)")
        expect(abs(asking.scrollOffsetForChecks - asking.furthestScrollOffsetForChecks) < 2, "after an answer the conversation is not at its end: \(asking.scrollOffsetForChecks) of \(asking.furthestScrollOffsetForChecks)")

        // The person scrolls up to read while the next answer arrives: the conversation stays where it was put.
        assistant.pace = 0.02
        assistant.setFallback(MockScript([.say((1...60).map { "Paragraph \($0) of a long answer, which arrives piece by piece while the person reads further up." }.joined(separator: "\n\n"))]))
        guard conversation.ask("And one more, slowly?") != nil else { throw Failure(description: "the slow question was not taken") }
        await pause(0.3)
        let place = max(0, asking.furthestScrollOffsetForChecks - 3_000)
        asking.scrollForChecks(to: place)
        var furthestSeen = asking.scrollOffsetForChecks
        while conversation.isRunning {
            await pause(0.05)
            furthestSeen = max(furthestSeen, asking.scrollOffsetForChecks)
        }
        await conversation.waitUntilIdle()
        await pause(0.5)
        furthestSeen = max(furthestSeen, asking.scrollOffsetForChecks)
        print("long-conversation: scrolled up to \(place) while an answer arrived; afterwards at \(asking.scrollOffsetForChecks), at most \(furthestSeen), the end is \(asking.furthestScrollOffsetForChecks)")
        expect(abs(furthestSeen - place) < 2, "the conversation did not stay where it was scrolled to (\(place)) while an answer arrived: it went to \(furthestSeen)")
        // Back at the end, the next answer is followed again.
        assistant.pace = 0
        assistant.setFallback(script)
        asking.scrollForChecks(to: asking.furthestScrollOffsetForChecks)
        guard conversation.ask("And the last one?") != nil else { throw Failure(description: "the last question was not taken") }
        await conversation.waitUntilIdle()
        await pause(0.5)
        expect(abs(asking.scrollOffsetForChecks - asking.furthestScrollOffsetForChecks) < 2, "back at the end the next answer was not followed: \(asking.scrollOffsetForChecks) of \(asking.furthestScrollOffsetForChecks)")

        // Scrolled to the first turn and through the middle: the turns there have their views, the others do not.
        for share in [0.0, 0.5, 1.0] {
            asking.scrollForChecks(to: asking.furthestScrollOffsetForChecks * share)
            await pause(0.3)
            let turn = conversation.turns[min(conversation.turns.count - 1, Int(Double(conversation.turns.count) * share))]
            let inWindow = asking.turnView(turn.id)?.window != nil
            print("long-conversation: scrolled \(Int(share * 100)) % down: turn \(turn.question.prefix(14)) \(inWindow ? "shows" : "does not show"); \(asking.turnsInTheWindowForChecks) turns have their views in the window")
            expect(asking.turnsInTheWindowForChecks >= 1 && asking.turnsInTheWindowForChecks <= 40, "scrolled \(Int(share * 100)) % down, \(asking.turnsInTheWindowForChecks) turns have their views in the window")
            if share == 0 { expect(inWindow, "scrolled to the top, the first turn has no view in the window") }
        }

        // The Columns of a result are open and the person scrolls far away: they stay open, with their explorer, until
        // they are closed; a turn that then leaves the window takes nothing along.
        let middle = conversation.turns[conversation.turns.count / 2]
        asking.scrollForChecks(to: asking.furthestScrollOffsetForChecks * 0.5)
        await pause(0.3)
        if let block = middle.dataBlocks.last, let data = asking.turnView(middle.id)?.dataViews(block.id).last {
            data.showStatisticsForShots()
            await pause(0.5)
            expect(data.explorerForShots != nil, "the Columns of a result in the middle did not open")
            let from = asking.scrollOffsetForChecks
            for step in 1...8 {
                asking.scrollForChecks(to: max(0, from - CGFloat(step) * 800))
                await pause(0.1)
            }
            await pause(0.3)
            print("long-conversation: Columns open, scrolled \(Int(from - asking.scrollOffsetForChecks)) points away: \(data.explorerForShots != nil ? "still open" : "closed"); its turn is \(data.window != nil ? "in the window" : "out of it")")
            expect(data.explorerForShots != nil, "the Columns of a result closed because the person scrolled away from it")
            data.closeStatisticsForShots()
            await pause(0.5)
            expect(data.explorerForShots == nil, "the Columns of a result did not close")
            asking.scrollForChecks(to: 0)
            await pause(0.3)
            expect(data.window == nil && asking.turnsInTheWindowForChecks <= 40, "with the Columns closed, the turn far away is still in the window (\(asking.turnsInTheWindowForChecks) are)")
        } else {
            expect(false, "the turn in the middle has no result to open the Columns of")
        }

        // A turn as the person left it: the rows of a step of its log open, the statement of its result folded, the
        // result's grid scrolled, with a cell selected and a column made wider. Scrolled far away its views are let
        // go; when it comes back it looks as it was left.
        // (A turn near the end: the rows of its result are still kept.)
        let leftAt = conversation.turns.count - 3, left = conversation.turns[leftAt]
        asking.scrollForChecks(toTurn: leftAt)
        await pause(0.4)
        asking.scrollForChecks(toTurn: leftAt)
        await pause(0.4)
        // (Its answer names its result twice, as a number and as its rows: both are shown.)
        let both = left.dataBlocks.last.flatMap { asking.turnView(left.id)?.dataViews($0.id) } ?? []
        expect(both.count == 2 && both.first?.showsValueForChecks == true && both.last?.gridForShots != nil,
               "an answer that names a result as a number and as its rows shows \(both.count) of the two, the number \(both.first?.showsValueForChecks == true), the rows \(both.last?.gridForShots != nil)")
        if let block = left.dataBlocks.last, let view = asking.turnView(left.id), let data = view.dataViews(block.id).last, let grid = data.gridForShots,
           let step = left.steps.first(where: { !$0.isError && $0.seen?.contains("\n") == true }) {
            view.toggleRowsForChecks(of: step.id)
            data.toggleSQLForChecks()
            let statement = data.showsSQLForChecks
            grid.setWidthForChecks(350, ofColumn: 0)
            grid.setWidthForChecks(420, ofColumn: 1)
            grid.selectForChecks(GridSelection(anchor: GridCell(row: 20, column: 1), focus: GridCell(row: 22, column: 0)))
            asking.view.layoutSubtreeIfNeeded()
            grid.scrollForChecks(to: NSPoint(x: 140, y: 210))
            await pause(0.3)
            let place = grid.scrollOriginForChecks, widths = Array(grid.columnWidths.dropFirst().prefix(2)), selection = grid.selection
            expect(place.x > 100 && place.y > 150 && widths == [350, 420] && view.openRowsForChecks == [step.id], "the turn could not be left scrolled and opened: \(place), \(widths), \(view.openRowsForChecks)")
            asking.scrollForChecks(to: 0)
            await pause(0.4)
            expect(view.window == nil, "the turn far away is still in the window")
            asking.scrollForChecks(toTurn: leftAt)
            await pause(0.4)
            asking.scrollForChecks(toTurn: leftAt)
            await pause(0.6)
            if let again = asking.turnView(left.id), let dataAgain = again.dataViews(block.id).last, let gridAgain = dataAgain.gridForShots {
                expect(again !== view, "the turn that came back has the views it had")
                let placeAgain = gridAgain.scrollOriginForChecks
                print("long-conversation: a turn left with rows open, its statement \(statement ? "open" : "folded"), its grid at \(Int(place.x)), \(Int(place.y)) with widths \(widths.map { Int($0) }) came back with "
                    + "\(again.openRowsForChecks.count) open, its statement \(dataAgain.showsSQLForChecks ? "open" : "folded"), its grid at \(Int(placeAgain.x)), \(Int(placeAgain.y)) with widths \(gridAgain.columnWidths.dropFirst().prefix(2).map { Int($0) })")
                expect(again.openRowsForChecks == [step.id], "the rows of a step that were open are shut in the turn that came back")
                expect(dataAgain.showsSQLForChecks == statement, "the statement of a result is \(dataAgain.showsSQLForChecks ? "open" : "folded") in the turn that came back; it was left \(statement ? "open" : "folded")")
                expect(Array(gridAgain.columnWidths.dropFirst().prefix(2)) == widths, "the widths the person gave the columns are \(gridAgain.columnWidths.dropFirst().prefix(2)) in the turn that came back")
                expect(gridAgain.selection == selection, "the selection in the grid is \(String(describing: gridAgain.selection)) in the turn that came back")
                expect(abs(placeAgain.x - place.x) < 1 && abs(placeAgain.y - place.y) < 1, "the grid is at \(placeAgain) in the turn that came back; it was left at \(place)")
            } else {
                expect(false, "the turn did not come back with its result")
            }
        } else {
            let view = asking.turnView(left.id), data = left.dataBlocks.last.flatMap { view?.dataViews($0.id).last }
            expect(false, "the turn near the end has no result and no step with rows to leave open: view \(view != nil), result \(data != nil), grid \(data?.gridForShots != nil), steps \(left.steps.map { $0.seen?.count ?? -1 }), blocks \(left.dataBlocks.map { "\($0.id) \($0.style) \(conversation.slot(for: $0.id) != nil)" })")
        }

        // All of it shown anew, as when the window comes back. (What is written has the grid of a turn whose views are
        // live as it is now, not as it was when its views were last let go.)
        let liveGrid = left.dataBlocks.last.flatMap { asking.turnView(left.id)?.dataViews($0.id).last?.gridForShots }
        liveGrid?.scrollForChecks(to: NSPoint(x: 140, y: 290))
        await pause(0.3)
        let kept = conversation.persisted
        let written = kept.turns[leftAt].viewState?.grids?.values.map(\.y) ?? []
        expect(liveGrid != nil && written.contains { abs($0 - (liveGrid?.scrollOriginForChecks.y ?? -1)) < 1 } && (liveGrid?.scrollOriginForChecks.y ?? 0) > 250,
               "the grid of a turn in the window is at \(liveGrid?.scrollOriginForChecks.y ?? -1); the conversation is written with it at \(written)")
        let size = (try? JSONEncoder().encode(kept).count) ?? 0
        window.surfaces.askArea?.newConversation()
        await pause(0.3)
        let fresh = window.model.ask
        expect(fresh !== conversation, "no new conversation")
        var start = clock.now
        fresh.restore(kept)
        window.surfaces.askArea?.shown?.view.layoutSubtreeIfNeeded()
        let shownAnew = clock.now - start
        start = clock.now
        window.model.saveNow()
        print("long-conversation: \(kept.turns.count) turns are \(size >> 10) kB when kept; shown anew in \(shownAnew); the window's state written in \(clock.now - start); \(megabytesInUse()) MB in use")
        expect(shownAnew < .seconds(10), "showing \(kept.turns.count) turns anew takes \(shownAnew)")
        try await turnColumnCheck(window, first: conversation, restored: fresh, expect: expect)
        guard failures.isEmpty else { throw Failure(description: "long-conversation: " + failures.joined(separator: "; ")) }
        print("long-conversation: all held")
    }

    /// The second half of `long-conversation`: what a person does with a long conversation, with most of its
    /// turns out of the window. `restored` is the conversation that was just shown anew, in front.
    static func turnColumnCheck(_ window: DatabaseWindowController, first: AskConversationModel, restored: AskConversationModel, expect: (Bool, String) -> Void) async throws {
        guard let asking = window.surfaces.askArea?.shown else { return expect(false, "the restored conversation does not show") }
        let count = restored.turns.count
        func gaps() -> Int {
            let frames = asking.turnFramesForChecks
            return zip(frames, frames.dropFirst()).filter { abs($1.minY - $0.maxY - 30) > 0.5 }.count
        }

        do {
            // A turn's log is closed and opened, and a chart is shown: what is under the turn moves by as much.
            let changing = first.turns.count - 6
            _ = window.surfaces.askArea?.selectNeighbour(-1)
            await pause(0.4)
            guard window.model.ask === first, let asking = window.surfaces.askArea?.shown else { return expect(false, "the first conversation did not come to the front") }
            asking.scrollForChecks(toTurn: changing)
            await pause(0.4)
            let id = first.turns[changing].id
            let heightBefore = asking.turnFramesForChecks[changing].height
            first.setTraceExpanded(!first.turns[changing].showsLog(hiddenBySetting: false), for: id)
            await pause(0.4)
            let heightFolded = asking.turnFramesForChecks[changing].height
            var heightCharted = heightFolded
            if let block = first.turns[changing].dataBlocks.last, let data = asking.turnView(id)?.dataView(block.id) {
                data.setChartShown(true)
                await pause(0.6)
                heightCharted = asking.turnFramesForChecks[changing].height
            }
            print("long-conversation: turn \(changing + 1) was \(Int(heightBefore)) points high, \(Int(heightFolded)) with its log switched, \(Int(heightCharted)) with a chart")
            expect(heightFolded != heightBefore && heightCharted != heightFolded, "a turn's height did not follow its log (\(heightBefore) to \(heightFolded)) or its chart (to \(heightCharted))")
            let standing = asking.turnFramesForChecks
            expect(zip(standing, standing.dropFirst()).allSatisfy { abs($1.minY - $0.maxY - 30) <= 0.5 }, "after a turn changed its height the turns do not stand one under the other")
            _ = window.surfaces.askArea?.selectNeighbour(1)
            await pause(0.4)
            guard window.model.ask === restored else { return expect(false, "the restored conversation did not come back to the front") }
        }

        // Restored and scrolled to the middle: the turn there shows, and stays at the top while the turns around it are laid out.
        let middle = count / 2
        asking.scrollForChecks(toTurn: middle)
        await pause(0.4)
        asking.scrollForChecks(toTurn: middle)       // (the turns above it have their heights now)
        await pause(0.4)
        var top = asking.topTurnForChecks
        print("long-conversation: restored and scrolled to turn \(middle + 1): turn \((top ?? -1) + 1) is at the top, \(asking.turnsInTheWindowForChecks) turns have their views in the window")
        expect(top == middle && asking.turnView(restored.turns[middle].id)?.window != nil, "restored and scrolled to turn \(middle + 1), turn \((top ?? -1) + 1) is at the top")
        // Up a little and down again, as a person reads: the turns that come near are laid out, and what shows does not jump.
        let before = asking.scrollOffsetForChecks
        for step in 1...6 { asking.scrollForChecks(to: before - CGFloat(step) * 150); await pause(0.05) }
        let movedBy = asking.scrollOffsetForChecks - (before - 900)
        top = asking.topTurnForChecks
        print("long-conversation: scrolled 900 points up from there in six steps: turn \((top ?? -1) + 1) is at the top; laying out the turns above moved what shows by \(Int(movedBy)) points to keep it in place")
        expect(top.map { $0 < middle && $0 >= middle - 6 } ?? false, "scrolled 900 points up from turn \(middle + 1), turn \((top ?? -1) + 1) is at the top")
        expect(gaps() == 0, "the turns do not stand one under the other: \(gaps()) gaps or overlaps")

        // The window is made narrower and wider: the turn at the top stays the turn at the top, and the turns stand one under the other.
        asking.scrollForChecks(toTurn: middle)
        await pause(0.3)
        let size = window.window.contentView?.frame.size ?? .zero
        var tops: [Int] = []
        for width in [size.width - 300, size.width - 520, size.width + 200, size.width] {
            window.window.setContentSize(NSSize(width: width, height: size.height))
            await pause(0.3)
            tops.append(asking.topTurnForChecks ?? -1)
        }
        print("long-conversation: the window made narrower and wider with turn \(middle + 1) at the top: at the top were turns \(tops.map { $0 + 1 }); \(gaps()) gaps or overlaps")
        expect(tops.allSatisfy { abs($0 - middle) <= 1 }, "after a change of the window's width the turn at the top is another: \(tops.map { $0 + 1 }) for \(middle + 1)")
        expect(gaps() == 0, "after a change of the window's width the turns do not stand one under the other")
        // To the end after that: the last turn shows, whatever the heights of the turns on the way were taken to be.
        asking.scrollToEndForShots()
        await pause(0.3)
        expect(asking.turnView(restored.turns[count - 1].id)?.window != nil && abs(asking.scrollOffsetForChecks - asking.furthestScrollOffsetForChecks) < 2,
               "after the changes of width the end of the conversation is not what shows at its end")

        // Dark while most turns are out of the window: a turn that comes back is as dark as one that was made in the dark.
        func picture() -> [UInt8]? {
            asking.view.layoutSubtreeIfNeeded()
            asking.view.displayIfNeeded()
            guard let bitmap = asking.view.bitmapImageRepForCachingDisplay(in: asking.view.bounds) else { return nil }
            asking.view.cacheDisplay(in: asking.view.bounds, to: bitmap)
            guard let data = bitmap.bitmapData else { return nil }
            return Array(UnsafeBufferPointer(start: data, count: bitmap.bytesPerRow * bitmap.pixelsHigh))
        }
        let far = 3
        asking.scrollToEndForShots()
        await pause(0.3)
        expect(asking.turnView(restored.turns[far].id)?.window == nil, "turn \(far + 1) is in the window while the end shows")
        NSApp.appearance = NSAppearance(named: .darkAqua)
        await pause(0.5)
        let stayed = picture()                      // the end, whose turns were in the window all the while
        asking.scrollForChecks(toTurn: far)
        await pause(0.4)
        asking.scrollForChecks(toTurn: far)
        await pause(0.4)
        let cameBack = picture()
        // The same conversation made anew in the dark, at the same place.
        let kept = restored.persisted
        window.surfaces.askArea?.newConversation()
        await pause(0.3)
        window.model.ask.restore(kept)
        await pause(0.3)
        if let anew = window.surfaces.askArea?.shown {
            anew.scrollToEndForShots()
            await pause(0.4)
            anew.view.layoutSubtreeIfNeeded()
            anew.view.displayIfNeeded()
            if let stayed, let bitmap = anew.view.bitmapImageRepForCachingDisplay(in: anew.view.bounds) {
                anew.view.cacheDisplay(in: anew.view.bounds, to: bitmap)
                let made = bitmap.bitmapData.map { Array(UnsafeBufferPointer(start: $0, count: bitmap.bytesPerRow * bitmap.pixelsHigh)) } ?? []
                let differing = made.count == stayed.count ? zip(stayed, made).filter { abs(Int($0) - Int($1)) > 24 }.count : -1
                print("long-conversation: the last turns, in the window when the appearance became dark, differ from the same turns made in the dark in \(differing) of \(stayed.count) bytes")
                expect(differing >= 0 && differing * 1000 < stayed.count, "turns that were in the window when the appearance changed are not drawn as ones made in the new appearance: \(differing) of \(stayed.count) bytes differ")
            }
            anew.scrollForChecks(toTurn: far)
            await pause(0.4)
            anew.scrollForChecks(toTurn: far)
            await pause(0.4)
            anew.view.layoutSubtreeIfNeeded()
            anew.view.displayIfNeeded()
            var madeInTheDark: [UInt8]?
            if let bitmap = anew.view.bitmapImageRepForCachingDisplay(in: anew.view.bounds) {
                anew.view.cacheDisplay(in: anew.view.bounds, to: bitmap)
                if let data = bitmap.bitmapData { madeInTheDark = Array(UnsafeBufferPointer(start: data, count: bitmap.bytesPerRow * bitmap.pixelsHigh)) }
            }
            if let cameBack, let madeInTheDark, cameBack.count == madeInTheDark.count {
                let differing = zip(cameBack, madeInTheDark).filter { abs(Int($0) - Int($1)) > 24 }.count
                if differing > 0, let bitmap = anew.view.bitmapImageRepForCachingDisplay(in: anew.view.bounds) {
                    let row = bitmap.bytesPerRow
                    let places = zip(cameBack, madeInTheDark).enumerated().filter { abs(Int($0.element.0) - Int($0.element.1)) > 24 }.map(\.offset)
                    let ys = places.map { $0 / row }, xs = places.map { $0 % row / 4 }
                    print("long-conversation: they differ in x \(xs.min() ?? 0)...\(xs.max() ?? 0), y \(ys.min() ?? 0)...\(ys.max() ?? 0) of \(bitmap.pixelsWide)x\(bitmap.pixelsHigh)")
                }
                print("long-conversation: turn \(far + 1), out of the window when the appearance became dark, differs from the same turn made in the dark in \(differing) of \(cameBack.count) bytes")
                expect(differing * 1000 < cameBack.count, "a turn that was out of the window when the appearance changed is not drawn as one made in the new appearance: \(differing) of \(cameBack.count) bytes differ")
            } else {
                expect(false, "no pictures to compare the appearances with")
            }
        }
        NSApp.appearance = nil

        // Every turn is there for someone who does not see the window: the column's accessibility children stand for all of them, in order.
        if let anew = window.surfaces.askArea?.shown {
            anew.scrollToEndForShots()
            await pause(0.3)
            let children = (anew.columnForChecks.accessibilityChildren() ?? []).compactMap { $0 as? NSObject }
            let labels = children.map { ($0 as? NSView)?.accessibilityLabel() ?? "" }
            print("long-conversation: the conversation has \(kept.turns.count) turns, \(anew.turnsInTheWindowForChecks) with their views in the window; its column has \(children.count) accessibility children, the first says \((labels.first ?? "").prefix(60).debugDescription)")
            expect(children.count == kept.turns.count, "the column has \(children.count) accessibility children for \(kept.turns.count) turns")
            expect(labels.first?.contains("Question 1:") == true, "the first turn, out of the window, does not say its question to accessibility: \((labels.first ?? "").debugDescription)")
            // Asked to come into sight, as VoiceOver asks: the turn is in the window.
            if let firstChild = children.first as? NSView {
                _ = firstChild.accessibilityPerformPress()
                await pause(0.4)
                expect(anew.turnView(kept.turns[0].id)?.window != nil, "a turn asked to come into sight for accessibility did not come into the window")
            }
        }

        // An earlier question is asked again: the turns after it go, the new answer is at the end and shows.
        if let anew = window.surfaces.askArea?.shown {
            let conversation = window.model.ask
            conversation.usesToolSession = true
            let again = 9
            guard conversation.reask(conversation.turns[again].id, "Question 10, asked again: how many ducks of each kind?") != nil else { return expect(false, "the question was not asked again") }
            await conversation.waitUntilIdle()
            await pause(0.5)
            let frames = anew.turnFramesForChecks
            print("long-conversation: question \(again + 1) asked again: \(conversation.turns.count) turns, \(frames.count) stand in the column, \(anew.turnsInTheWindowForChecks) in the window; at \(Int(anew.scrollOffsetForChecks)) of \(Int(anew.furthestScrollOffsetForChecks))")
            expect(conversation.turns.count == again + 1 && frames.count == again + 1, "after asking question \(again + 1) again there are \(conversation.turns.count) turns and \(frames.count) in the column")
            expect(anew.turnView(conversation.turns[again].id)?.window != nil && abs(anew.scrollOffsetForChecks - anew.furthestScrollOffsetForChecks) < 2, "the answer to the question asked again is not what shows")
            expect(conversation.turns.last?.state == .finished, "the question asked again was not answered: \(String(describing: conversation.turns.last?.state))")
        }
    }

    static func lockedResultsCheck(_ options: Options) async throws {
        guard Surroundings.homeIsIsolated else { throw Failure(description: "locked-results: only with a home directory of its own (CFFIXED_USER_HOME, HOME)") }
        var failures: [String] = []
        func expect(_ holds: Bool, _ what: String) { if !holds { failures.append(what); print("locked-results: WRONG: \(what)") } }
        for name in ["Session", "Tabs", "results", "scratch"] { try? FileManager.default.removeItem(at: options.home.appendingPathComponent(name)) }
        let results = options.home.appendingPathComponent("results")
        try FileManager.default.createDirectory(at: results, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: results.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: results.path) }
        let assistant = MockAssistant(library: MockModelLibrary(physicalMemory: 64 << 30, ready: ["slide-rule-12b"]))
        let services = AskServices.mock(assistant)
        services.opensNewWindowsAsking = false
        let coordinator = try coordinator(options, ask: services)
        coordinator.makeReady()
        guard coordinator.openFirstWindow(testInput: []) else { throw Failure(description: "no first window") }
        try await settle(coordinator)
        let first = coordinator.windows[0]
        print("locked-results: the first window says \((first.noticeBar.isHidden ? "nothing" : first.noticeBar.text).debugDescription)")
        expect(first.model.instance != nil, "the window has no database")
        expect(!first.noticeBar.isHidden && first.noticeBar.text.contains("held in memory"), "the first window does not say that results are held in memory")
        if first.surfaces.surface != .sql { first.chooseSegmentForChecks(1) }
        await pause(0.3)
        setText(first, "SELECT range AS id FROM range(1234);\n")
        try await runAndWait(first, all: true)
        await pause(0.3)
        print("locked-results: a statement gave \(first.results.grid.rowCount) rows")
        expect(first.results.grid.rowCount == 1_234, "a statement did not give its rows: \(first.results.grid.rowCount)")
        coordinator.newDatabaseWindow(nil)
        try await wait("the second window") { coordinator.windows.count == 2 }
        try await settle(coordinator)
        let second = coordinator.windows.first { $0 !== first }
        print("locked-results: the second window says \((second?.noticeBar.isHidden ?? true ? "nothing" : second?.noticeBar.text ?? "").debugDescription)")
        expect(second?.model.instance != nil, "the second window has no database")
        expect(second?.noticeBar.isHidden == true || second?.noticeBar.text.contains("held in memory") == false, "the second window says it again")
        expect((try? FileManager.default.contentsOfDirectory(atPath: results.path))?.isEmpty == true, "something was written into the locked folder")
        if failures.isEmpty { print("locked-results: PASSED") } else { print("shots: FAILED: locked-results: " + failures.joined(separator: "; ")) }
        fflush(stdout)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: results.path)
        exit(failures.isEmpty ? 0 : 1)
    }
}
