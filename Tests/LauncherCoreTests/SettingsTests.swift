// The settings model, the question before closing, and the colours DuckDB's shell uses.
import Foundation
import Testing
@testable import LauncherCore

/// Preferences of their own, gone after the test.
private final class ScratchDefaults {
    let store: UserDefaults = MemoryDefaults()
}

@Suite struct TheSettings {
    @Test func whatTheyAreWhenNothingWasEverSet() {
        let scratch = ScratchDefaults()
        let settings = AppSettings(store: scratch.store)
        #expect(settings.appearance == .system)
        #expect(settings.fontSize == AppSettings.defaultFontSize)
        #expect(settings.fontName == nil)
        #expect(settings.confirmClose == true)
    }

    @Test func theyAreKept() {
        let scratch = ScratchDefaults()
        let settings = AppSettings(store: scratch.store)
        settings.appearance = .dark
        settings.fontSize = 16
        settings.fontName = "Menlo"
        settings.confirmClose = false
        let again = AppSettings(store: scratch.store)
        #expect(again.appearance == .dark)
        #expect(again.fontSize == 16)
        #expect(again.fontName == "Menlo")
        #expect(again.confirmClose == false)
        #expect(scratch.store.string(forKey: "Appearance") == "dark")
        #expect(scratch.store.double(forKey: "TerminalFontSize") == 16)
    }

    @Test func goingBackToTheDefaultsStoresNothing() {
        let scratch = ScratchDefaults()
        let settings = AppSettings(store: scratch.store)
        settings.appearance = .light
        settings.appearance = .system
        settings.fontName = "Menlo"
        settings.fontName = nil
        #expect(scratch.store.object(forKey: "Appearance") == nil)
        #expect(scratch.store.object(forKey: "TerminalFontName") == nil)
        settings.fontName = ""
        #expect(settings.fontName == nil)
    }

    @Test func theTextSizeStaysWithinBounds() {
        let scratch = ScratchDefaults()
        let settings = AppSettings(store: scratch.store)
        settings.fontSize = 500
        #expect(settings.fontSize == 32)
        settings.fontSize = 1
        #expect(settings.fontSize == 9)
        settings.fontSize = 14.4
        #expect(settings.fontSize == 14)
        settings.fontSize = .nan
        #expect(settings.fontSize == AppSettings.defaultFontSize)
        // Whatever was written into the preferences by hand is clamped on the way out too.
        scratch.store.set(1000.0, forKey: "TerminalFontSize")
        #expect(settings.fontSize == 32)
        scratch.store.set(-4.0, forKey: "TerminalFontSize")
        #expect(settings.fontSize == AppSettings.defaultFontSize)
        scratch.store.set("large", forKey: "TerminalFontSize")
        #expect(settings.fontSize == AppSettings.defaultFontSize)
    }

    @Test func theAppearanceAsStored() {
        #expect(AppSettings.Appearance(stored: nil) == .system)
        #expect(AppSettings.Appearance(stored: "") == .system)
        #expect(AppSettings.Appearance(stored: "dark") == .dark)
        #expect(AppSettings.Appearance(stored: "Dark") == .dark)
        #expect(AppSettings.Appearance(stored: "LIGHT") == .light)
        #expect(AppSettings.Appearance(stored: "sepia") == .system)
        #expect(AppSettings.Appearance.allCases.map(\.title) == ["System", "Light", "Dark"])
    }

    @Test func systemFollowsTheSystemLightAndDarkDoNot() {
        #expect(AppSettings.Appearance.system.isDark(systemIsDark: true))
        #expect(!AppSettings.Appearance.system.isDark(systemIsDark: false))
        #expect(!AppSettings.Appearance.light.isDark(systemIsDark: true))
        #expect(AppSettings.Appearance.dark.isDark(systemIsDark: false))
    }

    @Test func aChangeIsAnnounced() {
        let scratch = ScratchDefaults()
        let settings = AppSettings(store: scratch.store)
        var count = 0
        let observer = NotificationCenter.default.addObserver(forName: AppSettings.didChange, object: settings, queue: nil) { _ in count += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }
        settings.appearance = .dark
        settings.fontSize = 15
        settings.confirmClose = false
        settings.fontName = "Menlo"
        #expect(count == 4)
    }
}

@Suite struct TheQuestionBeforeClosing {
    @Test func onlyForARunningSessionAndOnlyWhenWanted() {
        #expect(CloseQuestion.shouldAskBeforeClosing(sessionIsRunning: true, confirmClose: true))
        #expect(!CloseQuestion.shouldAskBeforeClosing(sessionIsRunning: false, confirmClose: true))     // DuckDB has ended
        #expect(!CloseQuestion.shouldAskBeforeClosing(sessionIsRunning: true, confirmClose: false))     // switched off
    }

    @Test func quitIsQuestionedOnlyWhenThePersonQuits() {
        #expect(CloseQuestion.shouldAskBeforeQuitting(runningSessions: 2, confirmClose: true, cause: .user))
        #expect(!CloseQuestion.shouldAskBeforeQuitting(runningSessions: 0, confirmClose: true, cause: .user))
        #expect(!CloseQuestion.shouldAskBeforeQuitting(runningSessions: 2, confirmClose: false, cause: .user))
        #expect(!CloseQuestion.shouldAskBeforeQuitting(runningSessions: 2, confirmClose: true, cause: .update))     // Sparkle has asked
        #expect(!CloseQuestion.shouldAskBeforeQuitting(runningSessions: 2, confirmClose: true, cause: .system))     // logout is not held up
    }

    @Test func aQuitAskedForWhileItsQuestionIsUpIsNotAskedAboutTwice() {
        // Quit again (the Dock, the keyboard) while the question is on screen: that question answers, not a second one over it.
        #expect(CloseQuestion.refusesQuit(whileAsking: true, cause: .user))
        #expect(!CloseQuestion.refusesQuit(whileAsking: false, cause: .user))
        // A logout or an update's relaunch is never held up, by one question or by two.
        #expect(!CloseQuestion.refusesQuit(whileAsking: true, cause: .system))
        #expect(!CloseQuestion.refusesQuit(whileAsking: true, cause: .update))
    }

    @Test func doNotAskAgainCountsOnlyWhenGoingAhead() {
        #expect(CloseQuestion.confirmCloseSetting(after: (goAhead: true, doNotAskAgain: true), current: true) == false)
        #expect(CloseQuestion.confirmCloseSetting(after: (goAhead: true, doNotAskAgain: false), current: true) == true)
        #expect(CloseQuestion.confirmCloseSetting(after: (goAhead: false, doNotAskAgain: true), current: true) == true)      // ticked, then Cancel
        #expect(CloseQuestion.confirmCloseSetting(after: (goAhead: false, doNotAskAgain: false), current: true) == true)
    }

    @Test func itIsTheSettingOfTheSettingsWindowAndCanBeSwitchedOnAgainThere() {
        let scratch = ScratchDefaults()
        let settings = AppSettings(store: scratch.store)
        #expect(settings.confirmClose)
        // Cancel with the box ticked: still asked next time.
        settings.confirmClose = CloseQuestion.confirmCloseSetting(after: (goAhead: false, doNotAskAgain: true), current: settings.confirmClose)
        #expect(settings.confirmClose)
        #expect(CloseQuestion.shouldAskBeforeClosing(sessionIsRunning: true, confirmClose: settings.confirmClose))
        // Close with the box ticked: not asked again, for a window or for Quit.
        settings.confirmClose = CloseQuestion.confirmCloseSetting(after: (goAhead: true, doNotAskAgain: true), current: settings.confirmClose)
        #expect(!AppSettings(store: scratch.store).confirmClose)
        #expect(!CloseQuestion.shouldAskBeforeClosing(sessionIsRunning: true, confirmClose: settings.confirmClose))
        #expect(!CloseQuestion.shouldAskBeforeQuitting(runningSessions: 3, confirmClose: settings.confirmClose, cause: .user))
        // Settings switches it on again.
        settings.confirmClose = true
        #expect(CloseQuestion.shouldAskBeforeQuitting(runningSessions: 3, confirmClose: AppSettings(store: scratch.store).confirmClose, cause: .user))
    }

    @Test func theTexts() {
        #expect(CloseQuestion.doNotAskAgain == "Do not ask again")
        #expect(CloseQuestion.quitText(runningSessions: 1) == "1 session is still running. It will be ended.")
        #expect(CloseQuestion.quitText(runningSessions: 3) == "3 sessions are still running. They will be ended.")
        #expect(CloseQuestion.closeTitle == "Close this DuckDB session?")
    }
}

@Suite struct TheColoursOfTheWindow {
    @Test func theyAreTheOnesOfTheWebsitesCodeBlocks() {
        // duckdb-web, _sass/base/_syntax_highlighting.scss and _sass/abstracts/_variables.scss
        #expect(DuckDBColors.light.background == 0xF2F2F2 && DuckDBColors.light.foreground == 0x0D0D0D)
        #expect(DuckDBColors.light.keyword == 0x005FFF && DuckDBColors.light.string == 0x875F00 && DuckDBColors.light.number == 0xD700AF)
        #expect(DuckDBColors.light.comment == 0x626262 && DuckDBColors.light.prompt == 0xE15300 && DuckDBColors.light.function == 0x008700)
        #expect(DuckDBColors.dark.background == 0x1A1A1A && DuckDBColors.dark.foreground == 0xF2F2F2)
        #expect(DuckDBColors.dark.keyword == 0x5FAFFF && DuckDBColors.dark.string == 0xFFD700 && DuckDBColors.dark.number == 0xFF00FF)
        #expect(DuckDBColors.dark.comment == 0x888888 && DuckDBColors.dark.prompt == 0xE15300 && DuckDBColors.dark.function == 0x00AF00)
    }

    @Test func theAnsiSlotsTheShellUsesCarryThem() {
        for scheme in [DuckDBColors.light, DuckDBColors.dark] {
            #expect(scheme.ansi.count == 16)
            #expect(scheme.ansi[1] == scheme.error)         // red
            #expect(scheme.ansi[2] == scheme.function)      // green: keywords in the shell's "mixed" set
            #expect(scheme.ansi[3] == scheme.string)        // yellow: constants in "mixed"
            #expect(scheme.ansi[4] == scheme.keyword)       // blue
            #expect(scheme.ansi[5] == scheme.number)        // magenta
            #expect(scheme.ansi[8] == scheme.comment)       // bright black: the shell's gray
            #expect(!scheme.ansi.contains(scheme.background))       // nothing is invisible
        }
    }

    @Test func whicheverSetTheShellPickedItsTokensAreShownInTheWindowsColours() {
        let dark = DuckDBColors.indexedColors(dark: true)
        let light = DuckDBColors.indexedColors(dark: false)
        // A keyword: index 27 from the shell's light set, 33 from its dark set.
        #expect(dark[27] == 0x5FAFFF && dark[33] == 0x5FAFFF)
        #expect(light[27] == 0x005FFF && light[33] == 0x005FFF)
        // A string: 58 and 220.
        #expect(dark[58] == 0xFFD700 && dark[220] == 0xFFD700)
        #expect(light[58] == 0x875F00 && light[220] == 0x875F00)
        // A number, an error, the prompt.
        #expect(light[90] == 0xD700AF && light[212] == 0xD700AF && dark[90] == 0xFF00FF)
        #expect(light[124] == 0xD70000 && dark[203] == 0xFF6A6A)
        #expect(light[166] == 0xE15300 && dark[208] == 0xE15300)
        #expect(Set(dark.keys) == DuckDBColors.shellIndexes && Set(light.keys) == DuckDBColors.shellIndexes)
        #expect(DuckDBColors.shellIndexes.count == 13)
    }

    @Test func asEscapeSequences() {
        let sequences = DuckDBColors.indexedSequences(dark: true)
        #expect(sequences.contains("\u{1b}]4;58;rgb:ff/d7/00\u{07}"))
        #expect(sequences.contains("\u{1b}]4;27;rgb:5f/af/ff\u{07}"))
        #expect(sequences.components(separatedBy: "\u{07}").count - 1 == 13)
        #expect(DuckDBColors.indexedSequences(dark: false).contains("\u{1b}]4;220;rgb:87/5f/00\u{07}"))
    }

    @Test func theStandardColoursOfXterm() {
        #expect(DuckDBColors.xterm(16) == 0x000000)
        #expect(DuckDBColors.xterm(27) == 0x005FFF)
        #expect(DuckDBColors.xterm(58) == 0x5F5F00)
        #expect(DuckDBColors.xterm(208) == 0xFF8700)
        #expect(DuckDBColors.xterm(231) == 0xFFFFFF)
        #expect(DuckDBColors.xterm(232) == 0x080808)
        #expect(DuckDBColors.xterm(255) == 0xEEEEEE)
        #expect(DuckDBColors.xterm(3) == nil && DuckDBColors.xterm(256) == nil)
        // The names in `.tables` keep the shell's own colours.
        #expect(DuckDBColors.light.schemaName == DuckDBColors.xterm(25) && DuckDBColors.dark.schemaName == DuckDBColors.xterm(39))
        #expect(DuckDBColors.dark.databaseName == DuckDBColors.xterm(172))
    }
}

/// What the real DuckDB uses, so that it is noticed when a new DuckDB uses other colours
/// than the ones the window knows (DuckDBColors.Token).
@Suite(.enabled(if: FileManager.default.isExecutableFile(atPath: realDuckDB ?? ""), "build/duckdb/<version>/duckdb is not there"), .serialized)
struct TheColoursTheRealDuckDBPicks {
    private func colours(answeringBackground background: String) throws -> Set<Int> {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("colours-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        final class Output: @unchecked Sendable {
            let lock = NSLock(); var bytes: [UInt8] = []; var ended = false; var process: PtyProcess?
            var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: bytes, as: UTF8.self) }
        }
        let output = Output()
        let process = try PtyProcess(
            executable: realDuckDB!, environment: ["HOME": Paths.canonical(home.path), "TERM": "xterm-256color", "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"],
            currentDirectory: home.path, size: .init(columns: 120, rows: 36), callbackQueue: DispatchQueue(label: "test.colours"),
            onOutput: { more in
                output.lock.lock(); output.bytes.append(contentsOf: more); output.lock.unlock()
                // A terminal's answers: its background colour, then what it is.
                if String(decoding: more, as: UTF8.self).contains("\u{1b}[c") {
                    output.process?.write(Array("\u{1b}]11;rgb:\(background)\u{07}\u{1b}[?62;c".utf8))
                }
            },
            onEnd: { _ in output.lock.lock(); output.ended = true; output.lock.unlock() })
        output.process = process
        func wait(for text: String) { for _ in 0..<300 where !output.text.contains(text) { usleep(20_000) } }
        wait(for: " D ")
        process.write(Array("select 42 as n, 'text' as s, null as nothing; -- a comment\r".utf8))
        wait(for: "nothing")
        usleep(300_000)
        process.write(Array("select * from no_such_table;\r".utf8))
        wait(for: "Error")
        usleep(300_000)
        process.write(Array(".quit\r".utf8))
        for _ in 0..<300 { output.lock.lock(); let ended = output.ended; output.lock.unlock(); if ended { break }; usleep(20_000) }
        var found: Set<Int> = []
        let text = output.text
        var search = text.startIndex..<text.endIndex
        while let range = text.range(of: "\u{1b}[38;5;", range: search) {
            let digits = text[range.upperBound...].prefix { $0.isNumber }
            if let index = Int(digits) { found.insert(index) }
            search = range.upperBound..<text.endIndex
        }
        return found
    }

    @Test func onALightBackgroundOnlyColoursTheWindowKnowsAsLight() throws {
        let used = try colours(answeringBackground: "ffff/ffff/ffff")
        #expect(!used.isEmpty)
        #expect(used.isSubset(of: Set(DuckDBColors.Token.allCases.map(\.shellIndexes.light))), "\(used.sorted())")
        #expect(used.isSuperset(of: [27, 58, 90, 124, 166]), "\(used.sorted())")       // keyword, string, number, error, prompt
    }

    @Test func onADarkBackgroundOnlyColoursTheWindowKnowsAsDark() throws {
        let used = try colours(answeringBackground: "1c1c/1e1e/2121")
        #expect(!used.isEmpty)
        #expect(used.isSubset(of: Set(DuckDBColors.Token.allCases.map(\.shellIndexes.dark))), "\(used.sorted())")
        #expect(used.isSuperset(of: [33, 220, 212, 203, 208]), "\(used.sorted())")
    }
}

private let realDuckDB: String? = {
    let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let directory = repository.appendingPathComponent("build/duckdb")
    let versions = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
        .filter { $0.first?.isNumber == true }.sorted { $0.compare($1, options: .numeric) == .orderedAscending }
    return versions.last.map { directory.appendingPathComponent($0).appendingPathComponent("duckdb").path }
}()

// MARK: - tabs: several windows closed in one go, and their titles

@Suite struct ClosingSeveralTabsAtOnce {
    private final class Tab {
        let name: String
        init(_ name: String) { self.name = name }
    }

    /// The red button of a window with three tabs asks each of the three, one after the
    /// other, in one go: the first request starts a batch, the others join it, and the
    /// person is asked once.
    @Test func requestsThatArriveTogetherAreOneBatch() {
        var requests = CloseRequests<Tab>()
        let (a, b, c) = (Tab("a"), Tab("b"), Tab("c"))
        var began = 0
        for tab in [a, b, c] where requests.add(tab) { began += 1 }
        #expect(began == 1)                                     // one question to arrange for
        #expect(requests.take().map(\.name) == ["a", "b", "c"])
        #expect(requests.take().isEmpty)
    }

    @Test func theSameTabAskedTwiceIsThereOnce() {
        var requests = CloseRequests<Tab>()
        let a = Tab("a")
        let first = requests.add(a)
        let again = requests.add(a)
        #expect(first && !again)
        #expect(requests.take().count == 1)
    }

    @Test func afterABatchWasTakenTheNextRequestBeginsANewOne() {
        var requests = CloseRequests<Tab>()
        let (a, b) = (Tab("a"), Tab("b"))
        let first = requests.add(a)
        _ = requests.take()
        let second = requests.add(b)
        #expect(first && second)
        #expect(requests.take().map(\.name) == ["b"])
    }

    @Test func theQuestionSaysHowManySessionsItIsAbout() {
        #expect(CloseQuestion.closeTitle(runningSessions: 1) == "Close this DuckDB session?")
        #expect(CloseQuestion.closeText(runningSessions: 1) == "The running DuckDB will be ended.")
        #expect(CloseQuestion.closeTitle(runningSessions: 3) == "Close 3 DuckDB sessions?")
        #expect(CloseQuestion.closeText(runningSessions: 3) == "The 3 running DuckDB sessions will be ended.")
    }

    /// Quit counts the sessions of every tab of every window (each tab is a window of its own).
    @Test func quitCountsEverySession() {
        #expect(CloseQuestion.shouldAskBeforeQuitting(runningSessions: 5, confirmClose: true, cause: .user))
        #expect(CloseQuestion.quitText(runningSessions: 5) == "5 sessions are still running. They will be ended.")
    }
}

// MARK: - a quit for an update, and one after an update that did not happen

@Suite struct AQuitForAnUpdate {
    private func cause(_ updateQuit: CloseQuestion.UpdateQuit) -> CloseQuestion.QuitCause {
        updateQuit.isExpected ? .update : .user
    }

    @Test func theQuitThatFollowsInstallAndRelaunchIsNotQuestioned() {
        var updateQuit = CloseQuestion.UpdateQuit()
        #expect(CloseQuestion.shouldAskBeforeQuitting(runningSessions: 2, confirmClose: true, cause: cause(updateQuit)))
        updateQuit.updateWillBeInstalled()
        #expect(!CloseQuestion.shouldAskBeforeQuitting(runningSessions: 2, confirmClose: true, cause: cause(updateQuit)))
    }

    /// The last window is closed while the check the person asked for is still looking.
    @Test func theAppStaysWhileACheckThePersonAskedForRuns() {
        var session = CloseQuestion.UpdateSession()
        #expect(!session.keepsTheApp)
        session.checkAskedFor(canCheck: false)      // (a check was running already: its own end counts)
        #expect(!session.keepsTheApp)
        session.checkAskedFor(canCheck: true)
        #expect(session.keepsTheApp)
        session.isOver()
        #expect(!session.keepsTheApp)
        session.updateIsShown()
        #expect(session.keepsTheApp)
        session.isOver()
        #expect(!session.keepsTheApp)
    }

    /// The installer failed or was given up on after "Install and Relaunch", the app is
    /// still open: Sparkle reports the end of its session, and Quit asks again. (It did not:
    /// every Quit of that run went through unquestioned.)
    @Test func afterAnInstallationThatDidNotHappenQuitAsksAgain() {
        var updateQuit = CloseQuestion.UpdateQuit()
        updateQuit.updateWillBeInstalled()
        updateQuit.updateSessionIsOver()
        #expect(CloseQuestion.shouldAskBeforeQuitting(runningSessions: 1, confirmClose: true, cause: cause(updateQuit)))
        // And the next update is its own again.
        updateQuit.updateWillBeInstalled()
        #expect(!CloseQuestion.shouldAskBeforeQuitting(runningSessions: 1, confirmClose: true, cause: cause(updateQuit)))
    }
}

// MARK: - the close button of a window with tabs

/// AppKit as far as it matters here: `performClose` presses the window's close button, and
/// the button's action is the app's (TerminalWindowController.closeButtonClicked). The app's
/// first version of that action called `performClose` on every tab, which pressed the
/// button, which called the action, without end (a crash at the first red button, 26
/// November 2026). This is the rule it follows now, on stand-ins for the windows.
@Suite struct TheCloseButtonOfAWindowWithTabs {
    private final class Tab {
        var presses = 0
        var asked = 0
        var closedByAppKit = 0
        var tabs: [Tab] = []
        var running = true

        /// AppKit's performClose: it presses the button.
        func performClose(isClickOnTheButton: Bool = false) {
            pressCloseButton(isClickOnTheButton: isClickOnTheButton)
        }

        /// The button's action.
        func pressCloseButton(isClickOnTheButton: Bool) {
            presses += 1
            precondition(presses < 100, "the close button presses itself without end")
            switch CloseButton.meaning(tabs: tabs.count, isClickOnTheButton: isClickOnTheButton) {
            case .everyTab:
                for tab in tabs { tab.closeIfAllowed() }           // not performClose
            case .thisWindow:
                closeIfAllowed()                                    // what AppKit's own action does
            }
        }

        func closeIfAllowed() {
            if running { asked += 1 } else { closedByAppKit += 1 }
        }
    }

    private func window(tabs count: Int) -> [Tab] {
        let tabs = (0..<count).map { _ in Tab() }
        for tab in tabs { tab.tabs = tabs }
        return tabs
    }

    @Test func aClickOnTheRedButtonAsksEveryTabOnceAndDoesNotComeBackToItself() {
        let tabs = window(tabs: 3)
        tabs[1].running = false
        tabs[0].pressCloseButton(isClickOnTheButton: true)
        #expect(tabs.map(\.presses) == [1, 0, 0])
        #expect(tabs.map(\.asked) == [1, 0, 1])                 // the two that run: one question for both
        #expect(tabs.map(\.closedByAppKit) == [0, 1, 0])        // the one that has ended closes at once
    }

    @Test func commandWClosesTheTabInFrontOnly() {
        let tabs = window(tabs: 3)
        tabs[2].performClose()
        #expect(tabs.map(\.presses) == [0, 0, 1])
        #expect(tabs.map(\.asked) == [0, 0, 1])
    }

    @Test func withoutTabsTheRedButtonIsTheWindowsOwn() {
        let tabs = window(tabs: 1)
        tabs[0].pressCloseButton(isClickOnTheButton: true)
        #expect(tabs[0].presses == 1 && tabs[0].asked == 1)
    }

    @Test func whatAPressMeans() {
        #expect(CloseButton.meaning(tabs: 1, isClickOnTheButton: true) == .thisWindow)
        #expect(CloseButton.meaning(tabs: 1, isClickOnTheButton: false) == .thisWindow)
        #expect(CloseButton.meaning(tabs: 3, isClickOnTheButton: false) == .thisWindow)     // Cmd-W, File > Close
        #expect(CloseButton.meaning(tabs: 3, isClickOnTheButton: true) == .everyTab)
    }

    /// The requests of the tabs of one red button are one batch: one question.
    @Test func theTabsOfOneClickAreOneQuestion() {
        final class Window {}
        var requests = CloseRequests<Window>()
        let tabs = [Window(), Window(), Window()]
        var questions = 0
        for tab in tabs where requests.add(tab) { questions += 1 }
        #expect(questions == 1)
        #expect(requests.take().count == 3)
    }
}
