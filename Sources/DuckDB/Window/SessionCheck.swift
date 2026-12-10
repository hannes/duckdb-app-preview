// `DuckDB --render-shots <dir> --home <dir> --session-check <phase>`: session restoration from
// end to end, without a window on any screen, through the same coordinator the app uses.
//
//   build-quit   builds a session (two windows, tabs, texts, a caret, a run with its result,
//                an attached database, a variable, a table in a scratch database) and quits
//                in order, as ⌘Q does
//   build-kill   the same, then types, waits for the second that typing may cost, starts a
//                statement that runs for long, and kills its own process with SIGKILL
//   quit-at-once:<ms>  starts again as a launch does and quits <ms> milliseconds later, while
//                the engine and the databases are still on their way (50 to 300 is the time a
//                person needs for ⌘Q after a launch); the process must end without a crash,
//                and a `verify` after it must find everything
//   quit-log     the app's own account of why it went: SIGPIPE does not end it, and a signal that
//                does (SIGTERM, sent by itself) is in the log with its sender before the process is gone
//   quit-timing[:model|answering|statement|last-window]  how long a quit takes, through NSApp.terminate as ⌘Q goes: a scratch
//                window with a table and a window on a database file with changes in it; `model` with the
//                real model loaded and idle (DUCKDB_APP_MODEL_PATH names its file), `answering` while it
//                writes an answer, `statement` while a statement runs in the editor, `last-window` when the
//                app quits by itself because its last window closed while a statement ran (the session on
//                disk must have the window's last text and say that it ended in order). The steps and
//                their times are in the quit log of the home in effect, which must not be the account's
//   behaviours   BehaviourCheck.swift
//   first-minutes, first-minutes-again   FirstMinutesCheck.swift
//   verify       starts again as a launch does, and compares what came back with what was
//                written down; prints "session check: PASSED" or what differs
import AppKit
import AssistantLlama
import DuckDBEngine
import LauncherCore
import Workbench

extension Shots {
    private struct Expectation: Codable {
        var scratchText: String
        var scratchCaret: Int
        var notesText: String
        var fileText: String
        var filePath: String
        var sidePath: String
        var killed: Bool
        /// The windows' frames as they were on screen when the app quit.
        var frames: [StoredRect]?
        /// The line at the top of the second window's editor when the app quit.
        var scrollLine: Int?
    }

    /// The line starts the editor's gutter numbers its lines by (the gutter is found among
    /// the editor's views: the editor has no word for it).
    private static func gutterLines(_ editor: QueryEditorViewController) -> LineIndex? {
        func find(_ view: NSView) -> EditorGutterView? { (view as? EditorGutterView) ?? view.subviews.lazy.compactMap(find).first }
        return find(editor.view)?.lineIndex
    }

    /// Every window of the app that is on screen (or would be), with what it says: for the
    /// watch during the clean-up of a quit, when there must be none.
    static func visibleWindows() -> [String] {
        func texts(in view: NSView) -> [String] { view.subviews.flatMap { ($0 as? NSTextField).map { [$0.stringValue] } ?? texts(in: $0) } }
        return NSApp.windows.filter { $0.isVisible || $0.attachedSheet != nil || $0 === NSApp.modalWindow }.map { window in
            let said = (window.contentView.map(texts) ?? []).filter { !$0.isEmpty }.prefix(3).joined(separator: " | ")
            return "\(type(of: window)) \(window.title.debugDescription)\(window.isSheet ? " (sheet)" : "")\(window.attachedSheet != nil ? " with a sheet" : "")\(said.isEmpty ? "" : ": " + said)"
        }
    }

    static func coordinator(_ options: Options, keepingFrames: Bool = false, ask: AskServices? = nil) throws -> WorkbenchCoordinator {
        let appSettings = AppSettings()
        let settings = WorkbenchSettings()
        // Scratch databases in files: the table has to be there after a kill.
        settings.keepScratchOnDisk = true
        settings.defaultMode = .editor
        settings.restoreWindows = true
        let base = try environment(options, appSettings: appSettings)
        let coordinator = WorkbenchCoordinator(appSettings: appSettings, settings: settings) {
            var made = base
            made.settings = settings
            made.ask = ask ?? AskShots.sessionServices
            let store = SessionStore(directory: options.home.appendingPathComponent("Session"))
            let tabs = TabStore(directory: options.home.appendingPathComponent("Tabs"))
            tabs.backing = store
            made.tabStore = tabs
            made.sessionStore = store
            return made
        }
        // (A window that comes back has its own size; only where it is must be off the screens.)
        coordinator.placeWindow = { place($0, size: keepingFrames ? nil : NSSize(width: 1180, height: 760)) }
        return coordinator
    }

    static func settle(_ coordinator: WorkbenchCoordinator) async throws {
        try await wait("the databases to open", timeout: 30) { coordinator.windows.allSatisfy { $0.model.phase == .open } }
        for window in coordinator.windows {
            await window.model.waitForRestore()
            await window.model.waitForCatalog()
        }
    }

    static func sessionCheck(_ phase: String, _ options: Options) async throws {
        if phase == "behaviours" { return try await behaviourCheck(options) }
        if phase == "locked-results" { return try await lockedResultsCheck(options) }
        if phase == "terminal" { return try await terminalCheck(options) }
        if phase == "many-views" { return try await manyViewsCheck(options) }
        if phase.hasPrefix("first-minutes") { return try await firstMinutesCheck(phase, options) }
        if phase.hasPrefix("upgrade-") { return try await upgradeCheck(phase, options) }
        if phase.hasPrefix("long-conversation") { return try await longConversationCheck(Int(phase.split(separator: ":").dropFirst().first ?? "") ?? 300, options) }
        if phase.hasPrefix("quit-timing") { return try await quitTiming(String(phase.split(separator: ":").dropFirst().first ?? ""), options) }
        let expectationFile = options.home.appendingPathComponent("session-check.json")
        let coordinator = try coordinator(options, keepingFrames: phase == "verify" || phase.hasPrefix("quit-at-once"))
        switch phase {
        case "build-quit", "build-kill":
            for name in ["Session", "Tabs", "results", "scratch"] { try? FileManager.default.removeItem(at: options.home.appendingPathComponent(name)) }
            let file = options.home.appendingPathComponent("session-check.duckdb"), side = options.home.appendingPathComponent("session-side.duckdb")
            for url in [file, side] { try? FileManager.default.removeItem(at: url) }
            guard coordinator.openFirstWindow(testInput: []) else { throw Failure(description: "no first window") }
            try await settle(coordinator)
            let scratch = coordinator.windows[0]
            guard scratch.model.title == "Scratch 1", scratch.reference.kind == .scratchFile else { throw Failure(description: "the first window is \(scratch.model.title), \(scratch.reference)") }
            // Several statements on several lines, the last one over five lines with a part of its own.
            let scratchText = "CREATE TABLE ducks AS SELECT range AS id FROM range(42);\nATTACH '\(side.path)' AS side;\nSET VARIABLE answer = 42;\n"
                + "WITH big AS (\n    SELECT id FROM ducks WHERE id > 20\n)\nSELECT count(*) AS n\nFROM big;\n"
            setText(scratch, scratchText, cursor: 17)
            try await runAndWait(scratch, all: true)
            guard scratch.model.selectedTab?.text == scratchText else { throw Failure(description: "the editor's text did not reach its tab") }
            try await AskShots.buildSession(scratch)
            scratch.queryArea.editor?.selectedRange = NSRange(location: 17, length: 0)
            // The live preview is of the CTE, chosen by its marker in the gutter, with the cursor elsewhere.
            if let editor = scratch.queryArea.editor {
                try await wait("the markers of the parts") { editor.gutterMarkers.contains { $0.entries.contains { $0.title.contains("big") } } }
                if let token = editor.gutterMarkers.flatMap(\.entries).first(where: { $0.title.contains("big") && $0.unavailable == nil })?.token { editor.chooseMarker(token) }
                await pause(0.3)
                guard editor.currentPreviewTarget?.kind == .cte, scratch.model.selectedTab?.savedPreviewTarget?.name == "big" else {
                    throw Failure(description: "the CTE was not chosen: \(String(describing: editor.currentPreviewTarget)), kept \(String(describing: scratch.model.selectedTab?.savedPreviewTarget))")
                }
            }
            let notes = "SELECT 'text that was never run';"
            scratch.model.newTab(text: notes, title: "Notes")
            scratch.model.select(0)
            coordinator.open(file)
            try await wait("the second window") { coordinator.windows.count == 2 }
            try await settle(coordinator)
            let second = coordinator.windows[1]
            var fileText = "SELECT 42 AS answer;\n" + (1...150).map { "-- line \($0) of a long script" }.joined(separator: "\n")
            setText(second, fileText, cursor: 0)
            try await runAndWait(second)
            try await waitForRows(second)
            var expectation = Expectation(scratchText: scratchText, scratchCaret: 17, notesText: notes, fileText: fileText, filePath: file.path, sidePath: side.path, killed: false)
            if phase == "build-quit" {
                // Quitting is silent to the eye: the windows are gone at once, a sheet that is
                // up goes with them without any of its actions, and whatever the clean-up
                // sets off afterwards shows nothing, changes no chrome and writes no frame.
                second.window.setFrame(NSRect(x: second.window.frame.minX, y: second.window.frame.minY, width: 1004, height: 702), display: true)
                await pause(0.3)
                // Scrolled down in the long script.
                second.queryArea.editor?.scrollPosition = EditorScrollPosition(line: 60)
                await pause(0.3)
                guard second.queryArea.editor?.scrollPosition.line == 60 else { throw Failure(description: "the editor did not scroll: \(String(describing: second.queryArea.editor?.scrollPosition))") }
                expectation.scrollLine = 60
                let gate = coordinator.quitGate
                let frames = coordinator.windows.map { StoredRect($0.window.frame) }
                let chrome = coordinator.windows.map { "\($0.chromeState)" }
                expectation.frames = frames
                try JSONEncoder().encode(expectation).write(to: expectationFile)
                // A stand-alone terminal window with its command line client running, as the
                // app has them: it leaves the screen with the others, is hung up, and what
                // its client's end sets off (a line in the window, the window closing, its
                // frame written, the app asked to quit once more) does not happen.
                let alone = TerminalWindowController(settings: AppSettings(), names: WindowNames(), neighbour: nil)
                alone.isEmbedded = true                                         // (leaves no remembered frame behind in this home)
                alone.mayShow = { gate.allows($0) }
                var terminalClosed = false
                alone.onClose = { _ in terminalClosed = true }
                place(alone.window)
                let base = try environment(options, appSettings: AppSettings())
                base.whenEnvironmentReady { alone.start(executable: base.clientURL.path, environment: $0, directory: base.homeDirectory) }
                try await wait("the terminal's client") { alone.sessionIsRunning }
                await pause(1)
                coordinator.vanish(with: [alone.window])
                let shown = gate.presented.count
                var problems: [String] = []
                // From here to the end: whatever window is on screen at any moment is written down.
                var seen: Set<String> = []
                let watch = Timer(timeInterval: 0.01, repeats: true) { _ in MainActor.assumeIsolated { seen.formUnion(visibleWindows()) } }
                RunLoop.main.add(watch, forMode: .common)
                seen.formUnion(visibleWindows())
                alone.hangUp()
                if coordinator.windows.contains(where: { $0.window.isVisible || $0.window.attachedSheet != nil }) { problems.append("a window or a sheet is still up after the quit began") }
                // What happens during the clean-up, and more: notes, alerts, mode switches, a
                // window asked to close, instances closing under the views, state changes.
                scratch.note("a note")
                scratch.setMode(.terminal)
                await scratch.performSwitch(to: .terminal)
                // A window of the session that comes back in Terminal mode only now (the quit came while
                // the windows were still opening): its client is not started.
                var lateEnvironment = base
                lateEnvironment.quitGate = gate
                let late = DatabaseWindowController(environment: lateEnvironment, location: .memory, readOnly: false, mode: .terminal, neighbour: nil)
                await late.startRestored()
                second.showMissingFile(inUse: true, offersReadOnly: true)
                second.showSessionNotice("a notice")
                second.saveDatabaseAs(nil)
                second.window.performClose(nil)
                scratch.stateChanged(.now)
                coordinator.syncWindows(.now)
                coordinator.shutDown()
                await pause(0.5)
                try await wait("the terminal's client to end") { !alone.sessionIsRunning }
                await pause(0.5)
                watch.invalidate()
                if late.terminal != nil {
                    problems.append("a window in Terminal mode started its terminal during the quit (client running: \(late.terminalIsRunning))")
                    late.terminal?.hangUp()
                }
                if !seen.isEmpty { problems.append("windows were on screen during the clean-up: \(seen.sorted())") }
                if terminalClosed || alone.isClosed || alone.window.isVisible { problems.append("the terminal window reacted to its client's end during the quit (closed: \(alone.isClosed), visible: \(alone.window.isVisible))") }
                if !gate.suppressed.contains("terminal: session end") { problems.append("the end of the terminal's client was not held back: \(gate.suppressed)") }
                if gate.presented.count != shown { problems.append("something was presented after the quit began: \(gate.presented.suffix(gate.presented.count - shown))") }
                if gate.suppressed.count < 6 { problems.append("only \(gate.suppressed) was held back") }
                if coordinator.windows.contains(where: { $0.window.isVisible || $0.window.attachedSheet != nil }) { problems.append("a window or sheet came up during the clean-up") }
                if coordinator.windows.map({ "\($0.chromeState)" }) != chrome { problems.append("the chrome changed during the clean-up") }
                if coordinator.windows.map({ StoredRect($0.window.frame) }) != frames { problems.append("a window moved during the clean-up: \(coordinator.windows.map { $0.window.frame }) instead of \(frames.map(\.rect))") }
                if coordinator.sessionSnapshot?.windows.compactMap(\.frame) != frames { problems.append("the frames that were kept are not the ones on screen at the quit: \(String(describing: coordinator.sessionSnapshot?.windows.compactMap(\.frame)))") }
                if !second.noticeBar.isHidden { problems.append("a notice was shown") }
                guard problems.isEmpty else { throw Failure(description: "quiet quit: " + problems.joined(separator: "; ")) }
                print("session check: built and quit; nothing showed or moved after the quit began (held back: \(Set(gate.suppressed).sorted().joined(separator: ", ")))")
                return
            }
            // Typing, then more than the second it may take to be on disk, then a statement
            // that is still running when the process is killed.
            await pause(1.5)
            second.queryArea.editor?.selectedRange = NSRange(location: (fileText as NSString).length, length: 0)
            second.queryArea.insert("\n-- typed before the crash")
            fileText += "\n-- typed before the crash"
            expectation.fileText = fileText
            expectation.killed = true
            try JSONEncoder().encode(expectation).write(to: expectationFile)
            await pause(1.6)
            second.model.selectedTab?.run([StatementSpan(index: 0, range: 0..<10, text: "SELECT count(*) FROM range(100000000000) t(i) WHERE i % 7 = 3")])
            try await AskShots.askWithoutEnd(scratch, other: second)
            await pause(0.4)
            print("session check: built; killing the process while a statement runs")
            fflush(stdout)
            kill(getpid(), SIGKILL)
        case "quit-log":
            // The app's own account of why it went (QuitLog.swift), in the scratch home: a broken pipe does not
            // end the process, a write to a pipe nobody reads is an error, and a signal that ends the app without
            // a crash report is written down, with who sent it, before it does.
            QuitLog.begin()
            raise(SIGPIPE)
            var ends: [Int32] = [0, 0]
            pipe(&ends)
            close(ends[0])
            let written = write(ends[1], "x", 1), code = errno
            close(ends[1])
            guard written == -1, code == EPIPE else { throw Failure(description: "quit log: a write to a pipe without a reader gave \(written), errno \(code)") }
            QuitLog.terminating("a check")
            let text = (try? String(contentsOf: QuitLog.file, encoding: .utf8)) ?? ""
            guard text.contains("launched: version"), text.contains("terminate: called by the app: a check; from: ") else { throw Failure(description: "quit log: the log is \(text)") }
            print("session check: a broken pipe did not end the process (EPIPE); the log is at \(QuitLog.file.path); ending by SIGTERM now")
            fflush(stdout)
            kill(getpid(), SIGTERM)
            await pause(5)
            throw Failure(description: "quit log: SIGTERM did not end the process")
        case _ where phase.hasPrefix("quit-at-once"):
            let milliseconds = Double(phase.split(separator: ":").last ?? "") ?? 150
            guard coordinator.openFirstWindow(testInput: []) else { throw Failure(description: "nothing was opened") }
            let windows = coordinator.windows.count
            await pause(milliseconds / 1000)
            let open = coordinator.windows.filter { $0.model.phase == .open }.count
            // As applicationWillTerminate does; the process then exits (Shots.run), with whatever was under way.
            coordinator.vanish()
            coordinator.shutDown()
            coordinator.haltEngineForExit()
            print("session check: quit \(Int(milliseconds)) ms after the launch (\(windows) windows, \(open) of their databases open by then)")
            fflush(stdout)
            return
        case "verify":
            let expectation = try JSONDecoder().decode(Expectation.self, from: Data(contentsOf: expectationFile))
            var problems: [String] = []
            func check(_ condition: Bool, _ what: @autoclosure () -> String) { if !condition { problems.append(what()) } }
            guard coordinator.openFirstWindow(testInput: []) else { throw Failure(description: "nothing was opened") }
            // The frames that come back are the ones that were on screen at the quit.
            if let frames = expectation.frames {
                check(coordinator.sessionSnapshot?.windows.compactMap(\.frame).map { [$0.width, $0.height] } == frames.map { [$0.width, $0.height] },
                      "the frames that came back are \(String(describing: coordinator.sessionSnapshot?.windows.compactMap(\.frame))) instead of \(frames)")
                check(coordinator.windows.map { $0.window.frame.size } == frames.map { NSSize(width: $0.width, height: $0.height) }, "the windows are \(coordinator.windows.map { $0.window.frame.size })")
            }
            // Windows first: tabs and texts are there before any database is open.
            check(coordinator.windows.count == 2, "\(coordinator.windows.count) windows instead of 2")
            guard coordinator.windows.count == 2 else { throw Failure(description: problems.joined(separator: "; ")) }
            let scratch = coordinator.windows[0], second = coordinator.windows[1]
            check(scratch.model.title == "Scratch 1" && scratch.reference.kind == .scratchFile, "the first window is \(scratch.model.title)")
            check(scratch.model.tabs.map(\.text) == [expectation.scratchText, expectation.notesText], "the scratch window's texts are \(scratch.model.tabs.map(\.text))")
            check(scratch.model.tabs.map(\.title) == ["Query 1", "Notes"], "the scratch window's tabs are \(scratch.model.tabs.map(\.title))")
            check(scratch.model.selectedIndex == 0 && scratch.queryArea.editor?.selectedRange == NSRange(location: expectation.scratchCaret, length: 0),
                  "the caret is at \(String(describing: scratch.queryArea.editor?.selectedRange))")
            check(second.model.location.fileURL?.path == expectation.filePath, "the second window is on \(String(describing: second.model.location.fileURL?.path))")
            check(second.queryArea.editor?.text == expectation.fileText, "the second window's text is \(second.queryArea.editor?.text ?? "nil")")
            // A text that was put into its editor before the editor's view was there, and
            // never edited since: the gutter numbers its lines, and what stands in the gutter
            // (the markers of the parts, the dots of the statements) stands on its lines.
            if let editor = scratch.queryArea.editor {
                let lines = LineIndex(expectation.scratchText)
                check(gutterLines(editor) == lines, "the gutter of the restored text has \(gutterLines(editor)?.count ?? 0) lines instead of \(lines.count): \(String(describing: gutterLines(editor)?.starts))")
                try await wait("the markers of the restored text") { !editor.gutterMarkers.isEmpty }
                let markers = editor.gutterMarkers.map(\.lineStart), dots = editor.gutterRunMarks.map(\.lineStart)
                let cte = (expectation.scratchText as NSString).range(of: "WITH big").location
                check(markers.allSatisfy(lines.starts.contains) && dots.allSatisfy(lines.starts.contains), "marks of the gutter are not on lines: \(markers), \(dots); lines start at \(lines.starts)")
                check(markers.contains { $0 >= cte } && !markers.contains(0), "the markers of the restored text are at \(markers) (the statement with parts begins at \(cte))")
                print("session check: the restored text has \(gutterLines(editor)?.count ?? 0) lines in the gutter, markers on lines \(markers.map(lines.line(at:))), dots on lines \(dots.map(lines.line(at:)))")
                // The part of the statement the preview was of is chosen again.
                check(editor.currentPreviewTarget?.kind == .cte && editor.currentPreviewTarget?.name == "big", "the preview's target is \(String(describing: editor.currentPreviewTarget))")
                check(scratch.model.selectedTab?.savedPreviewTarget?.name == "big", "the target that is kept is \(String(describing: scratch.model.selectedTab?.savedPreviewTarget))")
            }
            if let line = expectation.scrollLine, let editor = second.queryArea.editor {
                check(editor.scrollPosition.line == line, "the editor is scrolled to \(editor.scrollPosition) instead of line \(line)")
            }
            // The sidebar is there where there is something to show (the scratch database's
            // table and its attached database), and not where there is not, before any database is open.
            check(!scratch.chromeState.sidebarCollapsed && second.chromeState.sidebarCollapsed,
                  "the sidebars came back \(scratch.chromeState.sidebarCollapsed ? "hidden" : "shown") and \(second.chromeState.sidebarCollapsed ? "hidden" : "shown")")
            let beforeOpen = coordinator.windows.map { $0.model.phase == .open }
            try await settle(coordinator)
            print("session check: windows and texts were up \(beforeOpen.contains(true) ? "after" : "before") their databases were open")
            problems += await AskShots.verifySession(scratch, other: second, killed: expectation.killed)
            // The scratch database's table, the attached database and the variable.
            guard let tab = scratch.model.selectedTab else { throw Failure(description: "no tab") }
            check(scratch.model.catalog.databases.contains { $0.name == "side" }, "side is not attached: \(scratch.model.catalog.databases.map(\.name))")
            check(scratch.model.catalog.databases.first(where: \.isMain)?.name == "scratch_1", "the scratch database is called \(scratch.model.databaseName)")
            tab.run([StatementSpan(index: 0, range: 0..<10, text: "SELECT count(*) + getvariable('answer') AS n FROM ducks")])
            await tab.waitForRun()
            if case .grid(let slot) = tab.paneState().body, let page = try? await slot.current.page(offset: 0, count: 1) {
                check(page.text(row: 0, column: 0) == "84", "ducks and the variable give \(page.text(row: 0, column: 0) ?? "NULL")")
            } else {
                check(false, "the table of the scratch database or the variable is not back: \(tab.paneState().status)")
            }
            // The result that was on screen is on screen, as a kept one.
            if let other = second.model.selectedTab {
                check(other.history.entries.contains { $0.isFromPreviousSession && $0.sql.hasPrefix("SELECT 42") }, "the kept result is not back: \(other.history.entries.map(\.sql))")
                if !expectation.killed { check(other.history.viewed != nil && other.paneState().isHistorical, "the kept result is not the one on screen") }
            }
            if let line = expectation.scrollLine, let editor = second.queryArea.editor {
                // (Once the window is laid out: the place itself, read from the text view.)
                await pause(0.3)
                check(editor.scrollPosition.line == line, "after the window was laid out the editor is at \(editor.scrollPosition) instead of line \(line)")
            }
            if let editor = scratch.queryArea.editor {
                check(scratch.model.tabs.first?.text == expectation.scratchText && editor.text == expectation.scratchText, "the restored text changed while it was looked at")
            }
            check(!scratch.chromeState.sidebarCollapsed && second.chromeState.sidebarCollapsed, "the sidebars changed once the databases were open")
            coordinator.shutDown()
            if problems.isEmpty { print("session check: PASSED (\(expectation.killed ? "after a kill" : "after a quit"))") } else {
                throw Failure(description: "session check: " + problems.joined(separator: "; "))
            }
        case "open-build", "open-verify":
            try await openCheck(coordinator, verify: phase == "open-verify", options)
        default:
            throw Failure(description: "unknown phase \(phase)")
        }
    }

    /// `--session-check quit-timing[:<what>]`: see the head of this file. The quit is NSApp.terminate's:
    /// the notification every part of the app hears, then exit() with its handlers.
    private static func quitTiming(_ given: String, _ options: Options) async throws {
        let what = given == "plain" ? "" : given
        guard Surroundings.homeIsIsolated else { throw Failure(description: "quit timing: only with a home directory of its own (CFFIXED_USER_HOME, HOME)") }
        QuitLog.begin()
        // (Heard before the model's helper hears it, as the app's delegate is: it is there first.)
        final class Hook: @unchecked Sendable { var quit: () -> Void = {} }
        let hook = Hook()
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in hook.quit() }
        var services = AskShots.sessionServices
        var runtime: LlamaRuntime?
        if what == "model" || what == "answering" {
            guard let made = LlamaRuntime.make(home: Surroundings.home), made.library.hasReadyModel else { throw Failure(description: "quit timing: no helper or no model (DUCKDB_APP_MODEL_PATH)") }
            runtime = made
            services = AskServices(assistant: made.assistant, library: made.library, knowledge: AskServices.documentation())
            services.opensNewWindowsAsking = false
        }
        let coordinator = try coordinator(options, ask: services)
        hook.quit = { MainActor.assumeIsolated {
            QuitClock.begin()
            QuitLog.quitting("a check of the quit (\(what.isEmpty ? "plain" : what)), \(coordinator.windows.count) database windows")
            QuitClock.done("log")
            coordinator.quit()
            // Nothing here takes long: two small databases, a statement or an answer that is interrupted. (Before the
            // engine's halt stopped waiting for a lock of its own, and the helper was waited for: more than three seconds.)
            let took = QuitClock.elapsed
            print("quit timing: the quit took \(took) ms")
            if took > 1500 {
                print("shots: FAILED: quit timing: the quit took \(took) ms; the quit log has the steps")
                fflush(stdout)
                exit(1)
            }
            fflush(stdout)
        } }
        for name in ["Session", "Tabs", "results", "scratch"] { try? FileManager.default.removeItem(at: options.home.appendingPathComponent(name)) }
        let file = options.home.appendingPathComponent("quit-timing.duckdb")
        guard coordinator.openFirstWindow(testInput: []) else { throw Failure(description: "no first window") }
        try await settle(coordinator)
        let scratch = coordinator.windows[0]
        setText(scratch, "CREATE TABLE ducks AS SELECT range AS id FROM range(42);\nSELECT count(*) FROM ducks;\n")
        try await runAndWait(scratch, all: true)
        coordinator.open(file)
        try await wait("the second window") { coordinator.windows.count == 2 }
        try await settle(coordinator)
        let second = coordinator.windows[1]
        // Changes that are in the file's write-ahead log when the app quits: closing the database has them to put away.
        setText(second, "CREATE TABLE IF NOT EXISTS visits AS SELECT range AS id, 'duck ' || range AS name FROM range(2000000);\nINSERT INTO visits SELECT range, 'goose ' || range FROM range(200000);\nSELECT count(*) AS n FROM visits;\n")
        try await runAndWait(second, all: true)
        try await waitForRows(second)
        if let runtime {
            guard scratch.model.ask.ask("How many ducks are there?") != nil else { throw Failure(description: "quit timing: the question could not be asked") }
            let began = Date()
            while !(await runtime.assistant.helper.isRunning) {
                if Date().timeIntervalSince(began) > 180 { throw Failure(description: "quit timing: the model did not load: \(scratch.model.ask.turns.last?.answer ?? "")") }
                await pause(0.05)
            }
            print("quit timing: the model is loaded (\(String(format: "%.1f", Date().timeIntervalSince(began))) s), helper \(runtime.assistant.helper.processIdentifier ?? 0)")
            await pause(1.5)
            if what == "model" {
                scratch.model.ask.cancel()
                await scratch.model.ask.waitUntilIdle()
                await pause(0.5)
                guard await runtime.assistant.helper.isRunning else { throw Failure(description: "quit timing: the helper ended with the turn") }
            } else {
                guard scratch.model.ask.isRunning else { throw Failure(description: "quit timing: the answer was over before the quit: \(scratch.model.ask.turns.last?.answer ?? "")") }
            }
        }
        if what == "statement" {
            second.model.selectedTab?.run([StatementSpan(index: 0, range: 0..<10, text: "SELECT count(*) FROM range(100000000000) t(i) WHERE i % 7 = 3")])
            await pause(1)
            guard second.model.selectedTab?.isRunning == true else { throw Failure(description: "quit timing: the statement does not run") }
        }
        if what == "last-window" {
            // The app's own quit, when its last window has closed behind the question about a running statement:
            // the window is closed from a block of the main queue (the sheet's answer), and the quit begins as the
            // app begins it, with IdleQuit. (Begun in that block instead, the databases were given up on after five
            // seconds: "databases closed 5003" in the quit log.)
            let idle = IdleQuit()
            coordinator.onWindowClosed = {
                guard coordinator.isEmpty, !coordinator.isQuitting else { return }
                idle.schedule(stillIdle: { coordinator.isEmpty && !coordinator.isQuitting }) { NSApp.terminate(nil) }
            }
            scratch.closeChoice = .keep
            scratch.confirmClose()
            try await wait("the first window to close") { coordinator.windows.count == 1 }
            setText(second, "SELECT count(*) FROM visits; -- the last text")
            second.model.selectedTab?.run([StatementSpan(index: 0, range: 0..<10, text: "SELECT count(*) FROM range(100000000000) t(i) WHERE i % 7 = 3")])
            await pause(1)
            guard second.model.selectedTab?.isRunning == true else { throw Failure(description: "quit timing: the statement does not run") }
            let earlier = hook.quit
            hook.quit = {
                earlier()
                // The session on disk, as the next launch reads it: ended in order, the closed window's last text in it.
                let directory = options.home.appendingPathComponent("Session")
                let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
                let written = files.compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined()
                let clean = written.range(of: #""endedCleanly"\s*:\s*true"#, options: .regularExpression) != nil
                let text = written.contains("the last text")
                print("quit timing: the session on disk: ended cleanly \(clean), the closed window's last text \(text ? "is there" : "is missing")")
                if !clean || !text { print("shots: FAILED: quit timing: the session was not saved as it was") }
                fflush(stdout)
                if !clean || !text { exit(1) }
            }
            print("quit timing: closing the last window")
            fflush(stdout)
            DispatchQueue.main.async { second.confirmClose() }
            await pause(30)
            throw Failure(description: "quit timing: the app did not quit after its last window")
        }
        await pause(0.5)
        print("quit timing: quitting (\(what.isEmpty ? "plain" : what))")
        fflush(stdout)
        // As a key press or a menu item gets there: from the run loop, not from a block of the main queue (which
        // this code is in: the main queue runs nothing else while one of its blocks is waiting).
        let timer = Timer(timeInterval: 0, repeats: false) { _ in MainActor.assumeIsolated { NSApp.terminate(nil) } }
        RunLoop.main.add(timer, forMode: .common)
        await pause(30)
        throw Failure(description: "quit timing: the app did not quit")
    }

    /// `--session-check open-build`, then `open-verify`: the one Open for files, folders and
    /// databases, through the coordinator as File > Open… and the Finder go through it. A
    /// file opened while the window shows its SQL editor is a query tab; a choice of a file,
    /// a folder and a database (under a name that does not say so) while it shows the
    /// conversation is one turn there about the two and a window for the third; opened
    /// again, the database's window comes forward. Then the app quits in order, and
    /// `open-verify` finds the tab, the turn and both windows again.
    private static func openCheck(_ coordinator: WorkbenchCoordinator, verify: Bool, _ options: Options) async throws {
        let folder = options.home.appendingPathComponent("it's opened", isDirectory: true)
        let csv = folder.appendingPathComponent("names.csv"), days = folder.appendingPathComponent("days", isDirectory: true), database = folder.appendingPathComponent("ducks.csv.backup")
        var problems: [String] = []
        func check(_ condition: Bool, _ what: @autoclosure () -> String) { if !condition { problems.append(what()) } }
        if !verify {
            for name in ["Session", "Tabs", "results", "scratch"] { try? FileManager.default.removeItem(at: options.home.appendingPathComponent(name)) }
            try? FileManager.default.removeItem(at: folder)
            try FileManager.default.createDirectory(at: days, withIntermediateDirectories: true)
            try "id;name\n1;Daisy\n2;Donald\n".write(to: csv, atomically: true, encoding: .utf8)
            try "day;ducks\n2026-01-01;3\n".write(to: days.appendingPathComponent("2026-01-01.csv"), atomically: true, encoding: .utf8)
            coordinator.settings.recentDatabases = []
        }
        guard coordinator.openFirstWindow(testInput: []) else { throw Failure(description: "no first window") }
        try await settle(coordinator)
        if !verify {
            let scratch = coordinator.windows[0]
            // (`ducks` is the table the check's stand-in for a model asks about.)
            setText(scratch, "CREATE TABLE ducks AS SELECT range AS id FROM range(42);\nATTACH '\(database.path.replacingOccurrences(of: "'", with: "''", options: .literal))' AS made;\nCREATE TABLE made.ducks AS SELECT range AS id FROM range(7);\nDETACH made;\n")
            try await runAndWait(scratch, all: true)
            check(OpenedItem.kind(of: database) == .database, "the database under another name is taken for \(OpenedItem.kind(of: database))")
            // The SQL editor is what the window shows: a query tab that reads the file.
            check(scratch.surfaces.surface == .sql, "the window does not begin in its SQL editor")
            coordinator.open([csv])
            await pause(0.3)
            check(scratch.model.tabs.count == 2 && scratch.model.selectedTab?.text == OpenedFile.query(for: csv), "the tab of a file opened in the SQL editor is \(scratch.model.tabs.map(\.text))")
            // The conversation is what it shows: the file and the folder are one turn there, the database a window.
            scratch.surfaces.show(.ask)
            coordinator.open([csv, days, database])
            try await wait("the database's window") { coordinator.windows.count == 2 }
            try await settle(coordinator)
            await scratch.model.ask.waitUntilIdle()
            let turn = scratch.model.ask.turns.last
            check(turn?.question == "2 items" && turn?.dropped == [csv.path, days.path], "the turn is \(String(describing: turn?.question)) about \(String(describing: turn?.dropped))")
            check(turn?.state == .finished, "the turn is \(String(describing: turn?.state)): \(turn?.answer ?? "")")
            let second = coordinator.windows[1]
            check(second.model.location.fileURL?.path == database.path && second.model.phase == .open, "the second window is \(second.model.title)")
            check(scratch.model.tabs.count == 2, "the conversation's files became query tabs as well")
            // Opened again (alone, and from Open Recent): its window, not another one.
            coordinator.open([database])
            await pause(0.5)
            check(coordinator.windows.count == 2, "\(coordinator.windows.count) windows after the database was opened twice")
            check(coordinator.settings.recentDatabases == [database.path, days.path, csv.path], "Open Recent has \(coordinator.settings.recentDatabases)")
            // What is not there any more is no window and no turn. (The words about it are an alert: not put up here.)
            check(OpenPlan([folder.appendingPathComponent("gone.duckdb")]).missing.count == 1, "a file that is gone is not known to be gone")
        } else {
            check(coordinator.windows.count == 2, "\(coordinator.windows.count) windows came back instead of 2")
            guard coordinator.windows.count == 2 else { throw Failure(description: "open check: " + problems.joined(separator: "; ")) }
            let scratch = coordinator.windows[0], second = coordinator.windows[1]
            check(scratch.model.tabs.count == 2 && scratch.model.tabs.last?.text == OpenedFile.query(for: csv), "the tabs that came back are \(scratch.model.tabs.map(\.text))")
            check(scratch.surfaces.surface == .ask, "the window came back in \(scratch.surfaces.surface)")
            let turn = scratch.model.ask.turns.last
            check(turn?.question == "2 items" && turn?.dropped == [csv.path, days.path] && turn?.state == .finished, "the turn that came back is \(String(describing: turn?.question)), \(String(describing: turn?.state)), about \(String(describing: turn?.dropped))")
            check(scratch.model.ask.subjects.map(\.path) == [csv.path, days.path], "the conversation is about \(scratch.model.ask.subjects.map(\.path))")
            check(second.model.location.fileURL?.path == database.path && second.model.phase == .open, "the second window is \(second.model.title)")
            check(coordinator.settings.recentDatabases == [database.path, days.path, csv.path], "Open Recent has \(coordinator.settings.recentDatabases)")
        }
        coordinator.shutDown()
        guard problems.isEmpty else { throw Failure(description: "open check: " + problems.joined(separator: "; ")) }
        print("open check: PASSED (\(verify ? "after a quit" : "opened"))")
    }

    /// Scene r: what session restoration looks like. A window that came back with the result
    /// that was on screen (kept, dated), a window whose database file is gone, the question
    /// when a scratch window with text is closed, the line about tables that were in memory.
    static func restorationScene(_ options: Options, _ base: WorkbenchEnvironment, suffix: String) async throws {
        let home = options.home.appendingPathComponent("restoration" + suffix)
        try? FileManager.default.removeItem(at: home)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        var environment = base
        let store = SessionStore(directory: home.appendingPathComponent("Session"))
        store.load()
        let tabs = TabStore(directory: home.appendingPathComponent("Tabs"))
        tabs.backing = store
        environment.tabStore = tabs
        environment.sessionStore = store
        let file = home.appendingPathComponent("voyages.duckdb")
        let state = WindowState(database: .file(file), workspace: TabStore.key(forFile: file))

        // The last session: a table, a query with its result on screen; then the window is gone.
        var controller = DatabaseWindowController(environment: environment, location: .file(file), readOnly: false, mode: .editor, neighbour: nil, state: state)
        place(controller.window, size: NSSize(width: 1180, height: 760))
        try await controller.start()
        setText(controller, "CREATE TABLE voyages AS SELECT i AS id, 'NCC-' || (1700 + i) AS registry, (i * 37) % 900 AS light_years, DATE '2364-01-01' + INTERVAL (i * 11) DAY AS departed FROM range(400) t(i);")
        try await runAndWait(controller)
        setText(controller, "-- title: Longest voyages\nSELECT registry, light_years, departed\nFROM voyages\nORDER BY light_years DESC;")
        try await runAndWait(controller)
        try await waitForRows(controller)
        await pause(0.4)
        var kept = controller.windowState
        controller.window.close()
        await controller.closing?.value

        // It comes back: the text, the caret, and the result as a kept one with its date.
        controller = DatabaseWindowController(environment: environment, location: .file(file), readOnly: false, mode: .editor, neighbour: nil, state: kept)
        place(controller.window, size: NSSize(width: 1180, height: 760))
        await controller.startRestored()
        await controller.model.waitForRestore()
        try await waitForRows(controller)
        await pause(0.5)
        guard controller.model.selectedTab?.paneState().isHistorical == true else { throw Failure(description: "the kept result is not on screen after the window came back") }
        try capture(controller.window, "r-restored" + suffix, in: options)
        kept = controller.windowState
        controller.window.close()
        await controller.closing?.value

        // The file is gone meanwhile: the window is there with its tabs, and says so.
        try FileManager.default.removeItem(at: file)
        controller = DatabaseWindowController(environment: environment, location: .file(file), readOnly: false, mode: .editor, neighbour: nil, state: kept)
        place(controller.window, size: NSSize(width: 1180, height: 760))
        await controller.startRestored()
        await pause(0.5)
        guard controller.noticeBar.actionTitles == ["Locate…", "Close"], controller.model.tabs.first?.text.contains("Longest voyages") == true,
              !FileManager.default.fileExists(atPath: file.path) else {
            throw Failure(description: "the window of a file that is gone shows \(controller.noticeBar.actionTitles) \(controller.noticeBar.text)")
        }
        try capture(controller.window, "r-missing-file" + suffix, in: options)
        controller.window.close()
        await controller.closing?.value

        // A scratch window whose tables were in memory, and the question when it is closed.
        var scratch = WindowState(database: DatabaseReference(kind: .memory, scratchNumber: 2), workspace: SessionSnapshot.scratchKey())
        scratch.lostTables = true
        store.setWorkspace(PersistedTabs(tabs: [PersistedTab(number: 1, text: "CREATE TABLE crew AS SELECT * FROM 'crew.csv';\n\nSELECT rank, count(*)\nFROM crew\nGROUP BY ALL;", selectionLocation: 12)], selected: 0, nextNumber: 2), for: scratch.workspace)
        controller = DatabaseWindowController(environment: environment, location: .memory, readOnly: false, mode: .editor, neighbour: nil, state: scratch)
        place(controller.window, size: NSSize(width: 1180, height: 760))
        await controller.startRestored()
        await pause(0.5)
        guard controller.model.title == "Scratch 2", controller.noticeBar.text.contains("were in memory") else { throw Failure(description: "the scratch window says \(controller.noticeBar.text)") }
        try capture(controller.window, "r-scratch-lost-tables" + suffix, in: options)
        // The question when it is closed, drawn without being put up (a sheet on a window
        // outside the screens makes AppKit move the window onto one).
        let alert = controller.scratchCloseAlert(tablesInMemory: false)
        alert.layout()
        if let content = alert.window.contentView, let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
            content.cacheDisplay(in: content.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: options.directory.appendingPathComponent("r-close-sheet" + suffix + ".png"))
        }
        controller.closeChoice = .discard
        controller.confirmClose()
        await controller.closing?.value
    }
}
