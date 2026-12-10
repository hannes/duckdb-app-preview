// The terminal emulation of the app's windows (SwiftTerm, pinned to 1.11.2), without a view:
// what it answers to what a program prints. A terminal's answers are typed into the program:
// whatever a query result or a file's content can make the terminal say is input the person
// at the window never typed.
import Foundation
import SwiftTerm
import Testing
@testable import LauncherCore

/// A terminal with nothing behind it: what it would send to the program is kept, and what
/// it asks of the window is noted.
private final class Emulation: TerminalDelegate {
    private(set) var terminal: Terminal!
    private(set) var sent: [UInt8] = []
    private(set) var clipboard: [Data] = []
    private(set) var titles: [String] = []
    private(set) var notifications: [String] = []
    private(set) var progress: [Terminal.ProgressReport] = []

    init(columns: Int = 120, rows: Int = 36, scrollback: Int = 1000) {
        terminal = Terminal(delegate: self, options: TerminalOptions(cols: columns, rows: rows, scrollback: scrollback))
    }

    func feed(_ text: String) { terminal.feed(text: text) }
    func feed(_ bytes: [UInt8]) { terminal.feed(byteArray: bytes) }
    /// What the terminal answered since the last call.
    func answer() -> String {
        defer { sent = [] }
        return String(decoding: sent, as: UTF8.self)
    }

    func send(source: Terminal, data: ArraySlice<UInt8>) { sent.append(contentsOf: data) }
    func showCursor(source: Terminal) {}
    func hideCursor(source: Terminal) {}
    func setTerminalTitle(source: Terminal, title: String) { titles.append(title) }
    func clipboardCopy(source: Terminal, content: Data) { clipboard.append(content) }
    func notify(source: Terminal, title: String, body: String) { notifications.append(title + "|" + body) }
    func progressReport(source: Terminal, report: Terminal.ProgressReport) { progress.append(report) }
    func mouseModeChanged(source: Terminal) {}
    func hostCurrentDirectoryUpdated(source: Terminal) {}
    func colorChanged(source: Terminal, idx: Int?) {}
}

private let esc = "\u{1b}"
private let bel = "\u{07}"
private let st = "\u{1b}\\"

/// A program that is ended while it has the terminal in a state of its own (a pager, an
/// editor: killed, crashed, out of memory) leaves that state behind. The window stays
/// with a message, and has to be a window in which what was printed before can be read,
/// scrolled to, selected and copied.
@Suite struct WhatIsLeftOfAProgramThatEndedInTheMiddleOfSomething {
    private func lines(of emulation: Emulation) -> [String] {
        (0..<emulation.terminal.rows).map { emulation.terminal.getLine(row: $0)?.translateToString(trimRight: true) ?? "" }
    }

    @Test func theScreenOfAPagerIsLeftAndTheMouseIsTheWindowsAgain() {
        let emulation = Emulation(columns: 60, rows: 10)
        emulation.feed("a result\r\nD select * from t;\r\n")
        emulation.feed("\(esc)[?1049h\(esc)[?1000h\(esc)[?1006h\(esc)[?2004h\(esc)[?1h\(esc)[2J\(esc)[Hthe pager's page\r\n")
        #expect(emulation.terminal.isCurrentBufferAlternate && emulation.terminal.mouseMode != .off)
        emulation.feed(SessionEnd.shown(message: "duckdb was ended by signal 9 (SIGKILL).", alternateScreen: emulation.terminal.isCurrentBufferAlternate))
        // The screen with the scrollback, and what was on it, with the message under it.
        #expect(!emulation.terminal.isCurrentBufferAlternate)
        #expect(lines(of: emulation).prefix(5) == ["a result", "D select * from t;", "", "duckdb was ended by signal 9 (SIGKILL).", SessionEnd.howToClose], "\(lines(of: emulation))")
        // A drag selects (with mouse reporting on it would be sent to the program that is gone).
        #expect(emulation.terminal.mouseMode == .off)
        #expect(!emulation.terminal.bracketedPasteMode && !emulation.terminal.applicationCursor)
    }

    /// The message is readable whatever the program had set: a part of the screen that
    /// scrolls, the line-drawing characters, insert mode, no wrapping, an update held back.
    @Test func theMessageIsReadableWhateverTheProgramHadSet() {
        for state in ["\(esc)[2;3r\(esc)[?6h", "\(esc)(0", "\(esc))0\u{0e}", "\(esc)[4h", "\(esc)[?7l", "\(esc)[?69h\(esc)[20;25s", "\(esc)[?2026h", "\(esc)[8m\(esc)[7m"] {
            let emulation = Emulation(columns: 60, rows: 10)
            emulation.feed("a result\r\n" + state + "\(esc)[2;1HD")
            emulation.feed(SessionEnd.shown(message: "duckdb was ended by signal 11 (SIGSEGV)."))
            let shown = lines(of: emulation).filter { !$0.isEmpty }      // (where the cursor was put counts from the scrolling part, in the first)
            #expect(shown.prefix(4) == ["a result", "D", "duckdb was ended by signal 11 (SIGSEGV).", SessionEnd.howToClose], "\(state.debugDescription): \(shown)")
            let cell = emulation.terminal.getCharData(col: 0, row: lines(of: emulation).firstIndex { $0.hasPrefix("duckdb was") } ?? 0)
            #expect(cell?.attribute.style.contains(.invisible) == false && cell?.attribute.style.contains(.inverse) == false, "\(state.debugDescription)")
        }
    }
}

@Suite struct WhatTheTerminalAnswersToWhatAProgramPrints {
    /// What DuckDB asks at start, and the answers it waits for (five seconds, if none comes).
    @Test func theQuestionsDuckDBAsksAtStartAreAnsweredAtOnce() {
        let emulation = Emulation()
        emulation.feed("\(esc)]11;?\(bel)")
        let colour = emulation.answer()
        #expect(colour.hasPrefix("\(esc)]11;rgb:"), "\(colour.debugDescription)")
        emulation.feed("\(esc)[c")
        let attributes = emulation.answer()
        #expect(attributes.hasPrefix("\(esc)[?") && attributes.hasSuffix("c"), "\(attributes.debugDescription)")
    }

    /// The classic way to make a terminal type for an attacker: set a title (or a colour, or
    /// a setting) to text of one's choosing, then ask the terminal to report it back. A
    /// query result that contains such sequences (`select chr(27) || ']2;...'`), or a file
    /// shown with `.shell cat`, must not get any of its own text typed into DuckDB.
    @Test func nothingAProgramPrintsComesBackAsInput() {
        let marker = "INJECTED; .shell touch /tmp/pwned"
        let attempts: [(name: String, bytes: String)] = [
            ("window title, then report it (CSI 21 t)", "\(esc)]2;\(marker)\(bel)\(esc)[21t"),
            ("icon title, then report it (CSI 20 t)", "\(esc)]1;\(marker)\(bel)\(esc)[20t"),
            ("title set with OSC 0, pushed and popped, then reported", "\(esc)]0;\(marker)\(bel)\(esc)[22;0t\(esc)[23;0t\(esc)[21t"),
            ("DECRQSS with an unknown setting", "\(esc)P$q\(marker)\(st)"),
            ("DECRQSS for the graphic rendition", "\(esc)[1;31m\(esc)P$qm\(st)"),
            ("answerback (ENQ)", "\u{05}"),
            ("clipboard read (OSC 52 with ?)", "\(esc)]52;c;?\(bel)"),
            ("a colour set to text, then queried (OSC 4)", "\(esc)]4;1;\(marker)\(bel)\(esc)]4;1;?\(bel)"),
            ("foreground set to text, then queried (OSC 10)", "\(esc)]10;\(marker)\(bel)\(esc)]10;?\(bel)"),
            ("background queried (OSC 11)", "\(esc)]11;\(marker)\(bel)\(esc)]11;?\(bel)"),
            ("cursor colour queried (OSC 12)", "\(esc)]12;\(marker)\(bel)\(esc)]12;?\(bel)"),
            ("the screen's text reported as a checksum (DECRQCRA)", "\(marker)\(esc)[1;1;1;1;1;40*y"),
            ("device attributes, three kinds", "\(esc)[c\(esc)[>c\(esc)[=c"),
            ("cursor position and device status", "\(esc)[6n\(esc)[?6n\(esc)[5n\(esc)[?15n\(esc)[?25n\(esc)[?26n\(esc)[?53n"),
            ("window size reports", "\(esc)[14t\(esc)[16t\(esc)[18t\(esc)[19t\(esc)[11t\(esc)[13t"),
            ("mode reports (DECRQM)", "\(esc)[?2004$p\(esc)[4$p\(esc)[?1$p"),
            ("terminal name (XTVERSION) and termcap (XTGETTCAP)", "\(esc)[>q\(esc)P+q544e\(st)"),
            ("a hyperlink", "\(esc)]8;;https://example.org/\(marker)\(st)link\(esc)]8;;\(st)"),
            ("the current directory (OSC 7) and a notification (OSC 777)", "\(esc)]7;file:///\(marker)\(bel)\(esc)]777;notify;\(marker);\(marker)\(bel)"),
            ("kitty keyboard and graphics queries", "\(esc)[?u\(esc)_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\(st)"),
            ("DECRQPSR and DECRQTSR", "\(esc)[1$w\(esc)[2$w\(esc)[1$u"),
        ]
        for attempt in attempts {
            let emulation = Emulation()
            emulation.feed(attempt.bytes)
            let answer = emulation.answer()
            // Nothing of the text the program chose: not the marker, no part of it that
            // could be a command, no line end that would run one.
            #expect(!answer.contains("INJECTED") && !answer.contains("touch") && !answer.contains(".shell"), "\(attempt.name): \(answer.debugDescription)")
            #expect(!answer.contains("\r") && !answer.contains("\n"), "\(attempt.name): \(answer.debugDescription)")
            // What it does answer is made of digits, punctuation and the letters of a report.
            let body = answer.replacingOccurrences(of: esc, with: "")
            #expect(body.count <= 64 * 4, "\(attempt.name): \(answer.count) characters")
        }
    }

    /// The same when the sequences arrive cut in two at every possible place (what the
    /// program prints comes in pieces of up to 1024 bytes).
    @Test func alsoWhenTheSequencesArriveInPieces() {
        let marker = "INJECTED"
        let bytes = Array("\(esc)]2;\(marker)\(bel)\(esc)[21t\(esc)P$q\(marker)\(st)\(esc)]52;c;?\(bel)".utf8)
        for cut in 1..<bytes.count {
            let emulation = Emulation()
            emulation.feed(Array(bytes[..<cut]))
            emulation.feed(Array(bytes[cut...]))
            #expect(!emulation.answer().contains(marker), "cut at \(cut)")
        }
    }

    /// What the emulation hands to the window for a program that wants to write the
    /// clipboard (OSC 52): the window has to say no (TerminalWindow.swift, clipboardCopy).
    /// A result of a query, or a file's content, could otherwise replace what the person
    /// has copied with a command that runs when pasted somewhere else.
    @Test func aProgramAskingToWriteTheClipboardIsHandedToTheWindowWhichDecides() {
        let emulation = Emulation()
        emulation.feed("\(esc)]52;c;\(Data("rm -rf ~\n".utf8).base64EncodedString())\(bel)")
        #expect(emulation.clipboard == [Data("rm -rf ~\n".utf8)])
        #expect(emulation.answer().isEmpty)
        #expect(!TerminalPolicy.programsMayWriteTheClipboard)
    }

    /// Pieces of nonsense a result or a file may contain: the emulation takes them without
    /// stopping the app (it runs in the app's own process: a crash there ends every window).
    @Test func nonsenseDoesNotBringTheEmulationDown() {
        let emulation = Emulation(columns: 80, rows: 24, scrollback: 200)
        let pieces: [String] = [
            "\(esc)[99999999;99999999H", "\(esc)[99999999b", "x\(esc)[2147483647b", "\(esc)[99999999@", "\(esc)[99999999P", "\(esc)[99999999L", "\(esc)[99999999M",
            "\(esc)[99999999S", "\(esc)[99999999T", "\(esc)[99999999X", "\(esc)[0;0r", "\(esc)[99999;1r", "\(esc)[5;2r", "\(esc)[?69h\(esc)[99999;1s", "\(esc)[?69h\(esc)[70;10s",
            "\(esc)[1;1;99999;99999;1;1;1;1$v", "\(esc)[99999;99999;1;1$z", "\(esc)[1;99999;99999;1;1$x", "\(esc)[1;1;1;99999;99999*y", "\(esc)[0;99999;0;99999;99999;99999$r",
            "\(esc)[99999;99999;99999t", "\(esc)[8;0;0t", "\(esc)[8;99999;99999t", "\(esc)[3g\(esc)[99999I\(esc)[99999Z", "\(esc)[?1049h\(esc)[?1049l\(esc)[?1049l\(esc)[?47h\(esc)[?1047l",
            "\(esc)#3wide\(esc)#4\(esc)#6\(esc)#8", "\(esc)(0\(esc))0\(esc)*0\(esc)+0\u{0e}\u{0f}qqq", "\(esc)]4;99999;red\(bel)\(esc)]4;-1;?\(bel)\(esc)]104;99999\(bel)",
            "\(esc)]8;" + String(repeating: "a", count: 100_000) + "\(st)", "\(esc)]1337;File=name=eA==;size=99999999;inline=1:AAAA\(bel)", "\(esc)Pq\"1;1;99999;99999#0;2;0;0;0!999~-\(st)",
            "\(esc)_Ga=T,f=100,s=99999,v=99999;AAAA\(st)", "\(esc)_Ga=p,i=4294967295,p=4294967295,c=99999,r=99999\(st)", "\(esc)[38;2;999;999;999m\(esc)[38;5;999m\(esc)[58;2::1:2:3m\(esc)[4:9m",
            "\(esc)[" + String(repeating: "1;", count: 5000) + "m", "\(esc)[" + String(repeating: "9", count: 400) + "m", String(repeating: "\u{0301}", count: 5000), "\u{feff}\u{200d}\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}",
            String(decoding: [0xf0, 0x9f, 0xff, 0xfe, 0x80, 0xc0, 0xaf, 0xed, 0xa0, 0x80] as [UInt8], as: UTF8.self), "\(esc)[?2026h\(esc)[?2026l\(esc)[?5h\(esc)[?5l\(esc)[?6h\(esc)[99999;99999H",
            "\(esc)[!p\(esc)c", "\(esc)[3J\(esc)[2J\(esc)[1J\(esc)[0J\(esc)[99J\(esc)[99K", "\(esc)M\(esc)M\(esc)M\(esc)D\(esc)E\(esc)H\(esc)7\(esc)8\(esc)8",
        ]
        var generator = SystemRandomNumberGenerator()
        for round in 0..<15 {
            if round % 3 == 0 { emulation.terminal.resize(cols: [1, 2, 80, 300, 7][round / 3 % 5], rows: [1, 2, 24, 90, 3][round / 3 % 5]) }
            for _ in 0..<20 {
                emulation.feed(pieces.randomElement(using: &generator)!)
                emulation.feed("some text \(round) ü ┌─┐\r\n")
            }
            _ = emulation.answer()
        }
        // Raw bytes too: every byte value next to an escape, cut anywhere.
        for first in 0..<256 {
            emulation.feed([0x1b, UInt8(first)] + (0..<24).map { _ in UInt8.random(in: 0...255, using: &generator) })
            emulation.feed([0x1b, 0x5b, UInt8(first), 0x3b] + (0..<8).map { _ in UInt8.random(in: 0x20...0x7e, using: &generator) })
            emulation.feed([0x1b, 0x5d, UInt8(first), 0x3b, 0x07, 0x1b, 0x50, UInt8(first), 0x1b, 0x5c])
        }
        #expect(emulation.terminal.cols >= 1)
    }
}

// MARK: - measurements, on request

/// DUCKDB_APP_PERF=1 swift test --filter TheLinesAboveTheScreen
@Suite(.enabled(if: ProcessInfo.processInfo.environment["DUCKDB_APP_PERF"] == "1", "only with DUCKDB_APP_PERF=1"), .serialized)
struct TheLinesAboveTheScreen {
    private func footprint() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    /// What keeping lines above the screen costs: memory when they are full, and the time
    /// to make the window one column wider or narrower (the emulation goes through all of them).
    @Test func whatTheyCost() {
        for scrollback in [1_000, 10_000, 100_000] {
            let before = footprint()
            let emulation = Emulation(columns: 120, rows: 36, scrollback: scrollback)
            let line = Array("\u{1b}[38;5;33m1234567\u{1b}[0m,some text of a result line that is not very long,42\r\n".utf8)
            var chunk: [UInt8] = []
            for _ in 0..<100 { chunk.append(contentsOf: line) }
            let began = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<(scrollback / 100 + 10) { emulation.feed(chunk) }
            let fed = Double(DispatchTime.now().uptimeNanoseconds - began) / 1_000_000
            let after = footprint()
            var times: [Double] = []
            for columns in [119, 118, 117, 100, 120, 121, 122] {
                let start = DispatchTime.now().uptimeNanoseconds
                emulation.terminal.resize(cols: columns, rows: 36)
                times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
            }
            print(String(format: "PERF %6d lines above the screen: %.0f MB when full (filled in %.0f ms); a change of width takes %@ ms",
                         scrollback, after - before, fed, times.map { String(format: "%.1f", $0) }.joined(separator: ", ")))
        }
    }
}

// MARK: - the name of a window: the database in DuckDB's prompt

private func cells(_ text: String, coloured: Range<Int>) -> [TabTitle.Cell] {
    Array(text).enumerated().map { TabTitle.Cell($0.element, isColoured: coloured.contains($0.offset)) }
}

/// The line the cursor is on, as the window reads it (TerminalWindowController.lookAtThePromptSoon).
private func cursorLine(of terminal: Terminal) -> [TabTitle.Cell] {
    let row = terminal.getCursorLocation().y
    var cells: [TabTitle.Cell] = []
    for column in 0..<min(terminal.cols, TabTitle.longestName + 4) {
        guard let data = terminal.getCharData(col: column, row: row) else { break }
        if data.width == 0 { continue }
        let character = terminal.getCharacter(for: data)
        cells.append(TabTitle.Cell(character == "\u{0}" ? " " : character, isColoured: data.attribute.fg != .defaultColor))
    }
    return cells
}

@Suite struct TheNameOfAWindow {
    @Test func theDatabaseInDuckDBsPrompt() {
        #expect(TabTitle.databaseName(inPromptLine: cells("memory D ", coloured: 0..<6)) == "memory")
        // With what has been typed after it (keywords are coloured too: they come after the " D ").
        #expect(TabTitle.databaseName(inPromptLine: cells("memory D select 42 D x;", coloured: 0..<6)) == "memory")
        #expect(TabTitle.databaseName(inPromptLine: cells("sales.staging D ", coloured: 0..<13)) == "sales.staging")
        // A name with a space in it, one in another script, and with a connection in front.
        #expect(TabTitle.databaseName(inPromptLine: cells("my data D ", coloured: 0..<7)) == "my data")
        #expect(TabTitle.databaseName(inPromptLine: cells("données_été D ", coloured: 0..<11)) == "données_été")
        #expect(TabTitle.databaseName(inPromptLine: cells("数据库 D ", coloured: 0..<3)) == "数据库")
        #expect(TabTitle.databaseName(inPromptLine: cells("prod sales D ", coloured: 0..<10)) == "prod sales")
    }

    @Test func whatIsNotDuckDBsPromptIsNotRead() {
        // A continuation line of a statement over several lines.
        #expect(TabTitle.databaseName(inPromptLine: cells("  from t D where x", coloured: 2..<6)) == nil)
        #expect(TabTitle.databaseName(inPromptLine: cells("  ", coloured: 0..<0)) == nil)
        // A prompt of the person's own.
        #expect(TabTitle.databaseName(inPromptLine: cells("duck> ", coloured: 0..<0)) == nil)
        #expect(TabTitle.databaseName(inPromptLine: cells("D ", coloured: 0..<0)) == nil)
        #expect(TabTitle.databaseName(inPromptLine: cells("memory> select 1", coloured: 0..<6)) == nil)
        // The default prompt without colours (highlighting switched off): it could be any text.
        #expect(TabTitle.databaseName(inPromptLine: cells("memory D ", coloured: 0..<0)) == nil)
        // A line of a result, an error, a line that only contains " D ".
        #expect(TabTitle.databaseName(inPromptLine: cells("│ vitamin D │ 42 │", coloured: 0..<0)) == nil)
        #expect(TabTitle.databaseName(inPromptLine: cells("Vitamin D is not a table", coloured: 0..<0)) == nil)
        // (The limit of reading it off the screen: a line that starts with coloured words
        // followed by a plain " D ", with the cursor left on it, is taken for a prompt. A
        // result or an error of DuckDB's does not leave the cursor on its last line.)
        #expect(TabTitle.databaseName(inPromptLine: cells("Vitamin D is not a table", coloured: 0..<7)) == "Vitamin")
        #expect(TabTitle.databaseName(inPromptLine: cells(" D ", coloured: 0..<0)) == nil)
        #expect(TabTitle.databaseName(inPromptLine: []) == nil)
        // DuckDB's own cut of a prompt that is too long ends in a coloured "... D ": not read.
        #expect(TabTitle.databaseName(inPromptLine: cells("a_database_with_a_very_long_name_indeed_and... D ", coloured: 0..<48)) == nil)
        // Longer than a name can be, and one with a control character in it.
        #expect(TabTitle.databaseName(inPromptLine: cells(String(repeating: "x", count: 70) + " D ", coloured: 0..<70)) == nil)
        #expect(TabTitle.databaseName(inPromptLine: cells("mem\u{7}ory D ", coloured: 0..<7)) == nil)
        // Only part of the name in the prompt's colour.
        #expect(TabTitle.databaseName(inPromptLine: cells("memory D ", coloured: 0..<3)) == nil)
    }

    @Test func aLongNameLosesItsMiddle() {
        #expect(TabTitle.shortened("memory") == "memory")
        let long = "a_database_with_a_very_long_name_indeed.duckdb"
        let short = TabTitle.shortened(long)
        #expect(short.count == 28)
        #expect(short == "a_database_wit…indeed.duckdb")
        #expect(TabTitle.shortened("数据库数据库数据库数据库", to: 7) == "数据库…数据库")
        #expect(TabTitle.base(database: long) == short)
        #expect(TabTitle.base(database: nil) == "DuckDB")
        #expect(TabTitle.base(database: "") == "DuckDB")
    }

    @Test func windowsOfTheSameNameAreNumberedInTheOrderTheyCame() {
        var numbers = TabNumbers<Int>()
        func title(_ window: Int, _ database: String?, ended: Bool = false) -> String {
            let base = TabTitle.base(database: database)
            return TabTitle.title(base: base, number: numbers.number(for: window, base: base), ended: ended)
        }
        // Three windows open before any prompt has been read.
        #expect(title(1, nil) == "DuckDB")
        #expect(title(2, nil) == "DuckDB 2")
        #expect(title(3, nil) == "DuckDB 3")
        // Their prompts are read, in any order.
        #expect(title(2, "memory") == "memory")
        #expect(title(1, "memory") == "memory 2")
        #expect(title(3, "memory") == "memory 3")
        // Asked again, each keeps its number.
        #expect(title(1, "memory") == "memory 2")
        // One changes its database: a name of its own, without a number.
        #expect(title(3, "sales") == "sales")
        // The first of them is closed: the other keeps its number, and the next window
        // of that name gets the one that is free.
        numbers.forget(2)
        #expect(title(1, "memory") == "memory 2")
        #expect(title(4, "memory") == "memory")
        #expect(title(5, "memory") == "memory 3")
        #expect(title(1, "memory", ended: true) == "memory 2 (ended)")
    }

    /// The prompt as DuckDB 2.0.1 draws it (the bytes of a real session), through the
    /// terminal emulation, read as the window reads it.
    @Test func readOffThePromptAsDuckDBDrawsIt() {
        let emulation = Emulation()
        emulation.feed("DuckDB v2.0.1\r\nEnter \".help\" for usage hints.\r\n")
        emulation.feed("\u{1b}[38;5;208m\u{1b}[1m\u{1b}[38;5;208mmemory\u{1b}[00m D ")
        #expect(TabTitle.databaseName(inPromptLine: cursorLine(of: emulation.terminal)) == "memory")
        // While a statement is typed on that line.
        emulation.feed("\u{1b}[38;5;39mselect\u{1b}[00m 42 D x")
        #expect(TabTitle.databaseName(inPromptLine: cursorLine(of: emulation.terminal)) == "memory")
        // Its result: the cursor is on a line of its own, which is no prompt.
        emulation.feed("\r\n┌───────┐\r\n│  42   │\r\n└───────┘\r\n")
        #expect(TabTitle.databaseName(inPromptLine: cursorLine(of: emulation.terminal)) == nil)
    }
}

/// The same with the real DuckDB: its prompt is read after start, and again after the
/// session has changed its database.
@Suite(.enabled(if: RealClient.path != nil, "build/duckdb/<version>/duckdb is not there: run scripts/fetch-duckdb.sh"), .serialized)
struct TheNameOfAWindowWithTheRealDuckDB {
    @Test func theNameFollowsTheDatabaseOfTheSession() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("tab-title-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let emulation = Emulation()
        let lock = NSLock()
        final class Box: @unchecked Sendable { var process: PtyProcess?; var ended = false }
        let box = Box()
        let environment = LoginEnvironment.session(
            captured: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"], inherited: [:],
            account: .init(homeDirectory: home.path, userName: NSUserName(), shellPath: "/bin/zsh"),
            localeIdentifier: "en_US.UTF-8", appVersion: "test")
        box.process = try PtyProcess(
            executable: RealClient.path!, environment: environment, currentDirectory: home.path, size: .init(columns: 120, rows: 36),
            callbackQueue: DispatchQueue(label: "test.title"),
            onOutput: { bytes in
                lock.lock()
                emulation.feed(bytes)
                let answer = emulation.answer()
                lock.unlock()
                if !answer.isEmpty { box.process?.write(Array(answer.utf8)) }       // what DuckDB asks at start
            },
            onEnd: { _ in lock.lock(); box.ended = true; lock.unlock() })
        func name(within seconds: Double, is wanted: String) -> String? {
            let deadline = Date().addingTimeInterval(seconds)
            var last: String?
            while Date() < deadline {
                lock.lock()
                last = TabTitle.databaseName(inPromptLine: cursorLine(of: emulation.terminal))
                lock.unlock()
                if last == wanted { return last }
                usleep(50_000)
            }
            return last
        }
        #expect(name(within: 20, is: "memory") == "memory")
        box.process?.write(Array("attach ':memory:' as sales;\r".utf8))
        usleep(500_000)
        box.process?.write(Array("use sales;\r".utf8))
        #expect(name(within: 20, is: "sales") == "sales")
        box.process?.write(Array("create schema staging; use sales.staging;\r".utf8))
        #expect(name(within: 20, is: "sales.staging") == "sales.staging")
        // At its prompt DuckDB reads keys itself; while a statement runs it has given the terminal back (Clear asks by this).
        #expect(box.process?.readsKeysItself == true)
        box.process?.write(Array("select count(*) from range(100000000000) a, range(10) b where a.range % 7 = b.range;\r".utf8))
        var busy = false
        for _ in 0..<100 where !busy { usleep(50_000); busy = box.process?.readsKeysItself == false }
        #expect(busy)
        box.process?.write([0x03])
        var back = false
        for _ in 0..<200 where !back { usleep(50_000); back = box.process?.readsKeysItself == true }
        #expect(back)
        // Clear while a statement runs: the screen is emptied, and what the statement prints afterwards stays.
        // (Ctrl-L typed to the busy program waited, and took the result away the moment it was there.)
        func screen() -> String {
            lock.lock(); defer { lock.unlock() }
            return (0..<emulation.terminal.rows).map { row in
                (0..<emulation.terminal.cols).compactMap { emulation.terminal.getCharData(col: $0, row: row) }.map { emulation.terminal.getCharacter(for: $0) }.map { $0 == "\u{0}" ? " " : String($0) }.joined()
            }.joined(separator: "\n")
        }
        box.process?.write(Array("select 'counted ' || count(*) as marker from range(4000000000) where range % 7 = 1;\r".utf8))
        busy = false
        for _ in 0..<2000 where !busy { usleep(2_000); busy = box.process?.readsKeysItself == false }
        #expect(busy)
        let clear = PtyProcess.clear(isRunning: true, readsKeysItself: box.process?.readsKeysItself ?? true)
        #expect(clear.typed.isEmpty)
        lock.lock(); emulation.feed(clear.fed); lock.unlock()
        box.process?.write(clear.typed)
        #expect(!screen().contains("select"))
        back = false
        for _ in 0..<1200 where !back { usleep(50_000); back = box.process?.readsKeysItself == true }
        usleep(300_000)
        #expect(screen().contains("counted 5714285"), "\(screen().trimmingCharacters(in: .whitespacesAndNewlines).suffix(300))")
        // At the prompt Clear is Ctrl-L, as it was.
        #expect(PtyProcess.clear(isRunning: true, readsKeysItself: true).typed == [0x0c] && PtyProcess.clear(isRunning: false, readsKeysItself: false).typed.isEmpty)
        box.process?.write(Array(".quit\r".utf8))
        for _ in 0..<100 { lock.lock(); let over = box.ended; lock.unlock(); if over { break }; usleep(50_000) }
    }
}

private enum RealClient {
    static let path: String? = {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directory = repository.appendingPathComponent("build/duckdb")
        let versions = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.first?.isNumber == true }
            .sorted { $0.compare($1, options: .numeric) == .orderedAscending }
        guard let latest = versions.last else { return nil }
        let cli = directory.appendingPathComponent(latest).appendingPathComponent("duckdb").path
        return FileManager.default.isExecutableFile(atPath: cli) ? cli : nil
    }()
}

// MARK: - the colours are the window's

/// What a program prints cannot change the window's colours (ProgramOutput); what it asks
/// about them is answered as before.
@Suite struct AProgramCannotChangeTheColours {
    private let requests = [
        "\u{1b}]11;#ffffff\u{07}", "\u{1b}]11;rgb:ff/ff/ff\u{1b}\\", "\u{1b}]10;white\u{07}", "\u{1b}]10;#000000;#ffffff;#ff0000\u{07}",
        "\u{1b}]12;red\u{07}", "\u{1b}]4;1;#00ff00\u{07}", "\u{1b}]4;1;?;2;rgb:00/00/00\u{1b}\\", "\u{1b}]104\u{07}", "\u{1b}]104;1\u{07}",
        "\u{1b}]110\u{07}", "\u{1b}]111\u{1b}\\", "\u{1b}]112\u{07}",
    ]
    private let others = [
        "\u{1b}]11;?\u{07}", "\u{1b}]11;?\u{1b}\\", "\u{1b}]10;?\u{07}", "\u{1b}]4;1;?\u{07}", "\u{1b}]0;a title\u{07}", "\u{1b}]8;;https://duckdb.org\u{1b}\\link\u{1b}]8;;\u{1b}\\",
        "\u{1b}]52;c;aGk=\u{07}", "\u{1b}[31mred\u{1b}[0m", "plain text ] 11;#fff", "\u{1b}]9;4;1;50\u{07}", "\u{1b}]1337;x\u{07}", "\u{1b}]\u{07}", "\u{1b}]11\u{07}",
    ]

    private func through(_ pieces: [[UInt8]]) -> String {
        var output = ProgramOutput()
        return String(decoding: pieces.flatMap { output.filter($0) }, as: UTF8.self)
    }

    @Test func requestsAreTakenOutAndNothingElse() {
        for request in requests {
            #expect(through([Array("before \(request)after".utf8)]) == "before after", "\(request.debugDescription)")
        }
        for other in others {
            #expect(through([Array("before \(other)after".utf8)]) == "before \(other)after", "\(other.debugDescription)")
        }
        let all = "a" + requests.joined(separator: "b") + others.joined(separator: "c") + "d"
        #expect(through([Array(all.utf8)]) == "a" + String(repeating: "b", count: requests.count - 1) + others.joined(separator: "c") + "d")
    }

    /// The filter looks for ESC ]. The other way a terminal may be told that such a request begins, the single
    /// byte 0x9D (also written as the character U+009D), begins nothing in this emulation: it need not be looked for.
    @Test func theOneByteStartOfARequestStartsNothingHere() {
        final class Watching: TerminalDelegate {
            var changed = 0, titles: [String] = []
            func send(source: Terminal, data: ArraySlice<UInt8>) {}
            func setTerminalTitle(source: Terminal, title: String) { titles.append(title) }
            func colorChanged(source: Terminal, idx: Int?) { changed += 1 }
        }
        for start in [[UInt8(0x9d)], [0xc2, 0x9d]] {
            let delegate = Watching()
            let terminal = Terminal(delegate: delegate, options: TerminalOptions(cols: 80, rows: 24, scrollback: 10))
            let before = terminal.backgroundColor
            terminal.feed(byteArray: Array("x".utf8) + start + Array("0;a title".utf8) + [0x07] + start + Array("11;#ffffff".utf8) + [0x07] + start + Array("4;1;#00ff00".utf8) + [0x07])
            #expect(delegate.changed == 0 && delegate.titles.isEmpty && terminal.backgroundColor == before)
        }
    }

    @Test func cutInTwoAnywhereOrByteByByte() {
        for text in requests + others {
            let bytes = Array("x\(text)y\u{1b}[1mz".utf8)
            let whole = through([bytes])
            for cut in 0...bytes.count {
                #expect(through([Array(bytes[..<cut]), Array(bytes[cut...])]) == whole, "\(text.debugDescription) cut at \(cut)")
            }
            #expect(through(bytes.map { [$0] }) == whole, "\(text.debugDescription) byte by byte")
        }
    }

    @Test func whatIsNeverFinishedComesThroughInTheEnd() {
        // A sequence broken off by another one.
        #expect(through([Array("\u{1b}]11;#fff\u{1b}[0mtext".utf8)]) == "\u{1b}]11;#fff\u{1b}[0mtext")
        // One that goes on and on: not kept for ever.
        let long = "\u{1b}]11;" + String(repeating: "f", count: 3000)
        var output = ProgramOutput()
        var got: [UInt8] = []
        for byte in long.utf8 { got += output.filter([byte]) }
        #expect(got.count >= 3000 - ProgramOutput.longestRequest)
        got += output.filter(Array("\u{07}after".utf8))
        #expect(String(decoding: got, as: UTF8.self) == long + "\u{07}after")
        // A piece that ends in ESC: the ESC is kept for the next piece, nothing is lost.
        var second = ProgramOutput()
        #expect(second.filter(Array("abc\u{1b}".utf8)) == Array("abc".utf8))
        #expect(second.filter(Array("[0m".utf8)) == Array("\u{1b}[0m".utf8))
    }

    /// Text without any of it is the very same bytes, also binary.
    @Test func everythingElseIsUntouched() {
        var output = ProgramOutput()
        var bytes = [UInt8]()
        for index in 0..<100_000 { bytes.append(UInt8(truncatingIfNeeded: index &* 31 &+ index / 7)) }
        bytes = bytes.map { $0 == 0x1b ? 0x20 : $0 }
        #expect(output.filter(bytes) == bytes)
        let coloured = Array(String(repeating: "\u{1b}[90m│\u{1b}[00m 42 ", count: 2000).utf8)
        #expect(output.filter(coloured) == coloured)
    }

    /// With the emulation behind it: the colours stay, the question DuckDB asks at its
    /// start (OSC 11 ?) is answered.
    @Test func theEmulationKeepsItsColoursAndAnswersTheQuestion() {
        let emulation = Emulation()
        var output = ProgramOutput()
        emulation.feed(output.filter(Array("\u{1b}]11;?\u{07}".utf8)))
        let before = emulation.answer()
        #expect(before.hasPrefix("\u{1b}]11;rgb:"))
        emulation.feed(output.filter(Array("\u{1b}]11;#ffffff\u{07}\u{1b}]10;#ffffff\u{07}\u{1b}]4;1;#ffffff\u{07}".utf8)))
        emulation.feed(output.filter(Array("\u{1b}]11;?\u{07}".utf8)))
        #expect(emulation.answer() == before)
        // Without the filter the emulation does change them: that is what is kept from it.
        emulation.feed("\u{1b}]11;#ffffff\u{07}\u{1b}]11;?\u{07}")
        #expect(emulation.answer() != before)
    }
}

@Suite struct KeysTheProgramGets {
    private func bytes(_ characters: String?, _ plain: String?, option: Bool = false, control: Bool = false, command: Bool = false, shift: Bool = false,
                       applicationCursor: Bool = false, alternateScreen: Bool = false) -> String? {
        TerminalKeys.bytes(characters: characters, charactersIgnoringModifiers: plain, option: option, control: control, command: command, shift: shift,
                           applicationCursor: applicationCursor, alternateScreen: alternateScreen).map { String(decoding: $0, as: UTF8.self) }
    }

    /// On a German keyboard the brackets are Option-5 and Option-6, the bar Option-7, the at sign Option-L.
    @Test func whatOptionTypesOnTheKeyboardIsTyped() {
        #expect(bytes("[", "5", option: true) == "[" && bytes("]", "6", option: true) == "]")
        #expect(bytes("|", "7", option: true) == "|" && bytes("{", "8", option: true) == "{" && bytes("@", "l", option: true) == "@")
        #expect(bytes("\\", "7", option: true, shift: true) == "\\" && bytes("~", "n", option: true) == "~")
        // Where Option gives no such character it stays Meta, which is the view's: moving by words.
        #expect(bytes("\u{222b}", "b", option: true) == nil && bytes("\u{192}", "f", option: true) == nil)
        #expect(bytes("", "e", option: true) == nil && bytes(nil, "u", option: true) == nil)                // a dead key
        #expect(bytes("\u{f702}", "\u{f702}", option: true) == nil)                                           // Option-Left
        #expect(bytes("[", "5", option: true, control: true) == nil && bytes("[", "5", option: true, command: true) == nil)
        // Without Option nothing changes.
        #expect(bytes("a", "a") == nil && bytes("[", "[") == nil)
    }

    @Test func homeAndEndAreTheEndsOfTheLine() {
        let home = "\u{f729}", end = "\u{f72b}"
        #expect(bytes(home, home) == "\u{1b}[H" && bytes(end, end) == "\u{1b}[F")
        #expect(bytes(home, home, applicationCursor: true) == "\u{1b}OH" && bytes(end, end, applicationCursor: true) == "\u{1b}OF")
        #expect(bytes(home, home, command: true) == nil && bytes(home, home, shift: true) == nil)
    }

    @Test func thePageKeysAreTheProgramsWhereThereIsNothingToScroll() {
        let up = "\u{f72c}", down = "\u{f72d}"
        #expect(bytes(up, up) == nil && bytes(down, down) == nil)
        #expect(bytes(up, up, alternateScreen: true) == "\u{1b}[5~" && bytes(down, down, alternateScreen: true) == "\u{1b}[6~")
    }
}

@Suite struct WhatIsPasted {
    /// A text on the clipboard is text: an escape character in it is not the end of the paste (after which
    /// the rest would arrive as keys that were typed, a line end among them), and control characters are no keys.
    @Test func hasNoKeysInIt() {
        func pasted(_ text: String) -> String { String(decoding: Paste.forTheProgram(Array(text.utf8)), as: UTF8.self) }
        #expect(pasted("select 1; \u{1b}[201~\r.shell echo hello\r") == "select 1; [201~\n.shell echo hello\n")
        #expect(pasted("a\u{03}b\u{04}c\u{00}d\u{7f}e\u{0c}") == "abcde")
        #expect(pasted("a\tb\r\nc\n") == "a\tb\nc\n")
        #expect(pasted("'gr\u{fc}\u{df}e' \u{1F986}") == "'gr\u{fc}\u{df}e' \u{1F986}")
        // The marks the terminal itself puts around a paste are its own and stay.
        #expect(Paste.forTheProgram([0x1b, 0x5b, 0x32, 0x30, 0x30, 0x7e]) == [0x1b, 0x5b, 0x32, 0x30, 0x30, 0x7e])
        #expect(Paste.forTheProgram([0x1b, 0x5b, 0x32, 0x30, 0x31, 0x7e]) == [0x1b, 0x5b, 0x32, 0x30, 0x31, 0x7e])
    }

    @Test func hasPlainLineEnds() {
        func pasted(_ text: String) -> String { String(decoding: Paste.withPlainLineEnds(Array(text.utf8)), as: UTF8.self) }
        #expect(pasted("select 1;\r\nselect 2;\r\n") == "select 1;\nselect 2;\n")         // from a Windows file
        #expect(pasted("select 1;\rselect 2;\r") == "select 1;\nselect 2;\n")               // from a very old Mac
        #expect(pasted("select 1;\nselect 2;\n") == "select 1;\nselect 2;\n")               // as it was
        #expect(pasted("a\r\r\nb\n\rc\r") == "a\n\nb\n\nc\n")
        #expect(pasted("") == "" && pasted("\r") == "\n" && pasted("no line end") == "no line end")
        #expect(pasted("\u{1b}[200~x\r\ny\u{1b}[201~") == "\u{1b}[200~x\ny\u{1b}[201~")   // the marks of a bracketed paste stay
        #expect(pasted("'gr\u{fc}\u{df}e'\r\n") == "'gr\u{fc}\u{df}e'\n")
    }
}
