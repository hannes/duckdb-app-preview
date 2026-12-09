// One window of the app: a terminal (SwiftTerm's view) with the bundled DuckDB command line
// client running in it on a pseudo-terminal of its own (LauncherCore.PtyProcess). The app
// starts the client itself; no Terminal, no shell in between, nothing typed.
import AppKit
import LauncherCore
import SwiftTerm

// MARK: - colours

/// The colours of a window for its appearance. The values are DuckDB's own and are defined,
/// with where they come from, in LauncherCore/DuckDBColors.swift; this only hands them to
/// AppKit and to SwiftTerm.
enum TerminalTheme {
    static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    static func color(_ rgb: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((rgb >> 16) & 0xff) / 255, green: CGFloat((rgb >> 8) & 0xff) / 255, blue: CGFloat(rgb & 0xff) / 255, alpha: 1)
    }
    static func terminalColor(_ rgb: UInt32) -> SwiftTerm.Color {
        SwiftTerm.Color(red: UInt16((rgb >> 16) & 0xff) * 257, green: UInt16((rgb >> 8) & 0xff) * 257, blue: UInt16(rgb & 0xff) * 257)
    }
}

// MARK: - the view

/// SwiftTerm's terminal view; the only addition is that it says when the appearance changes
/// (light to dark), so that the window can change its colours.
final class DuckTerminalView: TerminalView {
    var appearanceChanged: (() -> Void)?
    /// Paste was chosen, from whichever menu or with Cmd-V.
    var pasted: (() -> Void)?

    /// SwiftTerm is sending what was pasted (it sends it in this very call): the window
    /// gives it plain line ends on the way (Paste).
    private(set) var isPasting = false

    override func paste(_ sender: Any) {
        pasted?()
        isPasting = true
        super.paste(sender)
        isPasting = false
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        appearanceChanged?()
    }

    /// The bytes of a key that are not the ones the view would send (TerminalKeys says which and why); `nil`
    /// for every other key, and while an input method is composing. (The view's own handling of keys cannot
    /// be overridden: the window's key monitor asks here first.)
    func ownBytes(for event: NSEvent) -> [UInt8]? {
        guard event.type == .keyDown, !hasMarkedText() else { return nil }
        let flags = event.modifierFlags, terminal = getTerminal()
        return TerminalKeys.bytes(characters: event.characters, charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                                  option: flags.contains(.option), control: flags.contains(.control), command: flags.contains(.command), shift: flags.contains(.shift),
                                  applicationCursor: terminal.applicationCursor, alternateScreen: terminal.isCurrentBufferAlternate)
    }

    private var pacing = DisplayPacing()

    /// To be called when output has been fed to the view: output that follows a pause is
    /// shown a moment later instead of a sixtieth of a second later (LauncherCore's
    /// DisplayPacing has the reasons and the numbers).
    func outputWasFed() {
        guard pacing.outputArrived(at: DispatchTime.now().uptimeNanoseconds) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(Int(DisplayPacing.delay))) { [weak self] in
            guard let self else { return }
            self.pacing.shown()
            self.showWhatHasChanged()
        }
    }

    /// Marks for drawing the rows SwiftTerm says have changed, and puts the caret where the
    /// cursor now is. SwiftTerm's own update still follows and does the rest (the scroll
    /// bar, accessibility), and draws those rows once more.
    private func showWhatHasChanged() {
        let terminal = getTerminal()
        guard let changed = terminal.getUpdateRange() else { return }
        // SwiftTerm places the caret whenever the view is given its size (the same size here:
        // nothing else happens). There is no public way to ask for just that.
        setFrameSize(frame.size)
        // The rows that changed, as SwiftTerm's own update works them out. Should the row
        // height ever be off, its update, a moment later, draws what this missed.
        let rowHeight = caretFrame.height
        guard rowHeight > 0 else { return }
        var region = NSRect(x: 0, y: frame.height - (rowHeight + CGFloat(changed.endY) * rowHeight),
                            width: frame.width, height: CGFloat(changed.endY - changed.startY + 1) * rowHeight)
        if changed.endY >= terminal.rows - 1 {
            region = NSRect(x: 0, y: 0, width: frame.width, height: region.maxY)
        }
        setNeedsDisplay(region)
    }

    // For measuring only (Timeline): when the view was told to draw, and when it drew.
    override func setNeedsDisplay(_ invalidRect: NSRect) {
        if Timeline.isOn { Timeline.note("invalidate \(Int(invalidRect.height))") }
        super.setNeedsDisplay(invalidRect)
    }

    override func viewWillDraw() {
        if Timeline.isOn {
            Timeline.note("will-draw")
            DispatchQueue.main.async { Timeline.note("drawn") }
        }
        super.viewWillDraw()
    }
}

// MARK: - the window

/// The numbers of the app's windows of the same name ("memory", "memory 2"): one set for all.
@MainActor
final class WindowNames {
    var numbers = TabNumbers<ObjectIdentifier>()
}

@MainActor
final class TerminalWindowController: NSObject, NSWindowDelegate, NSMenuItemValidation {
    static let defaultColumns = 120
    static let defaultRows = 36
    /// Lines kept above the visible ones. Not more: SwiftTerm 1.11.2 creates every one of
    /// them, whether printed or not, the first time a window is made wider (its
    /// `Buffer.resize` goes through the whole capacity), and goes through them again at
    /// each further change of width. Measured with 100,000 lines, as it was until build
    /// 2.0.1.4: 575 MB for a new window that is remembered wider than 120 columns, and 60
    /// to 75 ms of standstill for each column while its edge is dragged; with 10,000 lines
    /// a tenth of both. (DuckDB shows long results through a pager by itself.)
    static let scrollback = 10_000
    private static let frameName = "TerminalWindow"
    /// Space between the text and the window's edge.
    private static let inset = NSSize(width: 6, height: 4)

    let window: NSWindow
    private let settings: AppSettings
    private var settingsObserver: NSObjectProtocol?
    /// The question before closing was answered with Close (or is not wanted).
    private var closeConfirmed = false
    private let terminalView: DuckTerminalView
    private let container: NSView
    private var process: PtyProcess?
    private var closed = false
    private var sawOutput = false
    /// Takes requests to change the window's colours out of what the program prints.
    private var output = ProgramOutput()
    /// The numbers that tell windows of the same name apart (one set for the app).
    private let names: WindowNames
    /// The database DuckDB's prompt shows, once one has been read off it.
    private var databaseName: String?
    private var sessionHasEnded = false
    private var titleCheckIsPending = false
    /// Something was typed or pasted into this window (SessionEnd has what that decides):
    /// a key was pressed with this window in front, or Paste was chosen.
    private var hadInput = false
    private var keyMonitor: Any?
    /// Called once, when the window has closed.
    var onClose: ((TerminalWindowController) -> Void)?
    /// Called when the person wants this window closed while DuckDB runs in it and the
    /// question before closing is wanted: whoever is called asks, and closes it on a yes.
    var onCloseRequest: ((TerminalWindowController) -> Void)?
    /// Called when DuckDB has ended in this window, before the window closes or says so.
    var onSessionEnd: ((TerminalWindowController) -> Void)?
    /// What AppKit's close button did before this window took its action (closeButtonClicked).
    private weak var closeButtonTarget: AnyObject?
    private var closeButtonAction: Selector?
    /// Lines to type once the program has shown its prompt (tests only, see Surroundings).
    var testInput: [String] = []
    /// UI-MODE HOOK: the database window that shows this controller's view in Terminal mode
    /// (DatabaseWindowController); keys pressed there count as input to this session.
    weak var hostWindow: NSWindow?
    /// UI-MODE HOOK: this controller's window is never shown; its view is inside a database
    /// window. It then leaves the terminal windows' remembered frame alone.
    var isEmbedded = false
    /// UI-MODE HOOK: the title this controller gives its window, for the database window that shows its view.
    var onTitleChange: ((String) -> Void)?
    /// UI-MODE HOOK: asked before this window does anything that shows or writes a frame once
    /// the program has ended (Workbench.QuitGate: nothing of the kind while the app quits).
    var mayShow: (String) -> Bool = { _ in true }

    /// The font of the settings: the chosen family if it is there, else the system's
    /// monospaced font (SF Mono); at the size nearest to the one in the settings at which
    /// a character is a whole number of pixels wide on a screen of that scale (CellGrid
    /// has why: text and the lines of a table are then on one grid).
    private static func font(_ settings: AppSettings, scale: CGFloat) -> NSFont {
        func make(_ size: CGFloat) -> NSFont {
            if let name = settings.fontName,
               let font = NSFont(name: name, size: size) ?? NSFontManager.shared.font(withFamily: name, traits: [], weight: 5, size: size) {
                return font
            }
            return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        }
        return make(CGFloat(CellGrid.fontSize(wanted: settings.fontSize, scale: Double(scale)) { size in
            let font = make(CGFloat(size))
            return Double(font.advancement(forGlyph: font.glyph(withName: "W")).width)
        }))
    }

    /// - Parameter neighbour: a window that is already open; the new one takes its size and
    ///   is placed a step down and to the right of it. Without one, the window is where the
    ///   last one was left, or 120 x 36 characters in the middle of the screen.
    ///   `asTab`: the new one will be a tab of `neighbour`'s window: it takes its frame as it is.
    init(settings: AppSettings, names: WindowNames, neighbour: NSWindow?, asTab: Bool = false) {
        self.names = names
        Timeline.note("window: making it")
        self.settings = settings
        // The view works out its columns and rows from its frame. To get the frame for 120 x 36
        // characters in this font, it is asked what that takes (it knows its cell size and
        // the width of its scroll bar); the extra point keeps a rounding error from costing
        // the last column.
        terminalView = DuckTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 400), font: Self.font(settings, scale: (neighbour?.screen ?? NSScreen.main)?.backingScaleFactor ?? 2))
        terminalView.resize(cols: Self.defaultColumns, rows: Self.defaultRows)
        terminalView.getTerminal().changeHistorySize(Self.scrollback)
        // Colours 16 to 255 are the standard ones of xterm, not ones derived from this
        // window's colours (SwiftTerm's default; derived from a light theme, dark colours came
        // out pale). The few indexes DuckDB's shell uses are then set in applyTheme.
        terminalView.getTerminal().ansi256PaletteStrategy = .xterm
        let textSize = terminalView.getOptimalFrameSize().size
        let contentSize = NSSize(width: ceil(textSize.width) + 1 + 2 * Self.inset.width, height: ceil(textSize.height) + 1 + 2 * Self.inset.height)
        container = NSView(frame: NSRect(origin: .zero, size: contentSize))
        container.wantsLayer = true
        terminalView.frame = container.bounds.insetBy(dx: Self.inset.width, dy: Self.inset.height)
        terminalView.autoresizingMask = [.width, .height]
        container.addSubview(terminalView)

        window = NSWindow(contentRect: container.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        super.init()
        updateTitle()
        window.contentView = container
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.minSize = NSSize(width: 320, height: 160)
        window.tabbingIdentifier = "DuckDB"
        window.delegate = self
        // (Only when AppKit's button has an action of its own to go on to.)
        if let closeButton = window.standardWindowButton(.closeButton), let action = closeButton.action {
            closeButtonTarget = closeButton.target
            closeButtonAction = action
            closeButton.target = self
            closeButton.action = #selector(closeButtonClicked(_:))
        }
        if let neighbour {
            window.setFrame(neighbour.frame, display: false)
            // A tab is where its window is; a window of its own is a step down and to the right.
            if !asTab {
                window.setFrameTopLeftPoint(window.cascadeTopLeft(from: NSPoint(x: neighbour.frame.minX, y: neighbour.frame.maxY)))
            }
        } else if !window.setFrameUsingName(Self.frameName) {
            window.center()
        }

        terminalView.terminalDelegate = self
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            // UI-MODE HOOK: hostWindow
            if let self, event.window === self.window || (self.hostWindow != nil && event.window === self.hostWindow),
               SessionEnd.keyCountsAsInput(withCommand: event.modifierFlags.contains(.command)) {
                self.hadInput = true
            }
            if let self, let window = event.window, window.firstResponder === self.terminalView, let bytes = self.terminalView.ownBytes(for: event) {
                self.terminalView.send(bytes)
                return nil
            }
            return event
        }
        terminalView.appearanceChanged = { [weak self] in self?.applyTheme() }
        // Edit > Paste chosen with the mouse is input without a key (SessionEnd: a session
        // that was only ever pasted into, and ends with status 1, closes like a typed one).
        terminalView.pasted = { [weak self] in self?.hadInput = true }
        terminalView.menu = Self.contextMenu()
        applyTheme()
        settingsObserver = NotificationCenter.default.addObserver(forName: AppSettings.didChange, object: settings, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyFont() }
        }
        Timeline.note("window: made")
    }

    /// DuckDB is running in this window.
    var sessionIsRunning: Bool { process?.isRunning ?? false }
    /// For checks: the client's process, and typing to it.
    var childForChecks: pid_t? { process.flatMap { $0.isRunning ? $0.pid : nil } }
    func writeForChecks(_ text: String) { process?.write(Array(text.utf8)) }
    var terminalForChecks: Terminal { terminalView.getTerminal() }
    /// Everything, selected and as Copy would give it.
    func selectAllForChecks() -> String {
        terminalView.selectAll(nil)
        defer { terminalView.selectNone() }
        return terminalView.getSelection() ?? ""
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(terminalView)
        Timeline.note("window: ordered front")
    }

    /// A line beside the window's title, for a while: how its DuckDB was started, when
    /// that is not as usual (SessionStart.note).
    func showNote(_ text: String, for seconds: TimeInterval = 30) {
        window.subtitle = text
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, !self.closed, self.window.subtitle == text else { return }
            self.window.subtitle = ""
        }
    }

    /// The colours of the window for the appearance it has now: called at the start and
    /// whenever the appearance changes (the system switches, or the setting is changed).
    /// What is on the screen and in the scrollback is redrawn in the new colours.
    private func applyTheme() {
        let dark = TerminalTheme.isDark(window.effectiveAppearance)
        let scheme = DuckDBColors.scheme(dark: dark)
        terminalView.installColors(scheme.ansi.map(TerminalTheme.terminalColor))
        // The colour indexes DuckDB's shell uses for keywords, strings, numbers, errors and
        // its prompt are shown in DuckDB's colours for this appearance (DuckDBColors).
        terminalView.feed(text: DuckDBColors.indexedSequences(dark: dark))
        terminalView.nativeBackgroundColor = TerminalTheme.color(scheme.background)
        terminalView.nativeForegroundColor = TerminalTheme.color(scheme.foreground)
        terminalView.caretColor = TerminalTheme.color(scheme.foreground)
        terminalView.selectedTextBackgroundColor = NSColor.selectedTextBackgroundColor
        container.layer?.backgroundColor = TerminalTheme.color(scheme.background).cgColor
        window.backgroundColor = TerminalTheme.color(scheme.background)
        terminalView.needsDisplay = true
    }

    private var terminalSize: PtyProcess.Size {
        let terminal = terminalView.getTerminal()
        let scale = window.backingScaleFactor
        return PtyProcess.Size(columns: terminal.cols, rows: terminal.rows,
                               pixelWidth: Int(terminalView.bounds.width * scale), pixelHeight: Int(terminalView.bounds.height * scale))
    }

    // MARK: the program

    /// Starts `executable` in the window. If it cannot be started, the window says why.
    func start(executable: String, arguments: [String] = [], environment: [String: String], directory: String) {      // UI-MODE HOOK: arguments (the database file)
        guard !closed, process == nil else { return }
        Timeline.note("program: starting")
        do {
            process = try PtyProcess(
                executable: executable, arguments: arguments, environment: environment, currentDirectory: directory, size: terminalSize,
                onOutput: { [weak self] bytes in
                    MainActor.assumeIsolated { self?.received(bytes) }
                },
                onEnd: { [weak self] ending in
                    MainActor.assumeIsolated { self?.ended(ending) }
                })
            Timeline.note("program: started")
        } catch {
            NSLog("DuckDB: %@", error.localizedDescription)
            show(message: SessionEnd.startFailureMessage(executable: executable, reason: error.localizedDescription))
        }
    }

    private func received(_ bytes: [UInt8]) {
        guard !closed else { return }
        if Timeline.isOn {
            // Short pieces without escape sequences are noted as they are (the prompt, an echo).
            let text = bytes.count <= 48 && !bytes.contains(0x1b) ? " " + String(decoding: bytes, as: UTF8.self).debugDescription : ""
            Timeline.note("chunk \(bytes.count)\(text)")
        }
        let bytes = output.filter(bytes)
        terminalView.feed(byteArray: bytes[...])
        if Timeline.isOn { Timeline.note("fed") }
        terminalView.outputWasFed()
        lookAtThePromptSoon()
        if !sawOutput {
            sawOutput = true
            typeTestInput()
        }
    }

    private func ended(_ ending: PtyProcess.Ending) {
        guard !closed else { return }
        guard mayShow("terminal: session end") else { return }      // UI-MODE HOOK: the app is quitting; the window is gone from the screen and stays as it is
        // (DuckDB may have ended while the question about closing it was up: the app sees to that.)
        onSessionEnd?(self)
        switch SessionEnd.action(for: ending, afterInput: hadInput) {
        case .closeWindow:
            window.close()
        case .keepWindow(let message):
            NSLog("DuckDB: %@", message)
            show(message: message)
        }
    }

    // MARK: the title of the window and of its tab

    /// The database DuckDB's prompt shows, and a number when another window is called the
    /// same: "memory", "memory 2"; "DuckDB" until a prompt has been read (LauncherCore's
    /// TabTitle has where the name comes from, and when nothing is read).
    private func updateTitle() {
        let base = TabTitle.base(database: databaseName)
        let number = names.numbers.number(for: ObjectIdentifier(self), base: base)
        let title = TabTitle.title(base: base, number: number, ended: sessionHasEnded)
        if window.title != title { window.title = title }
        onTitleChange?(title)      // UI-MODE HOOK
    }

    /// UI-MODE HOOK: the terminal's size in characters, for comparing a database window's terminal with a terminal window.
    var gridSize: PtyProcess.Size { terminalSize }

    /// UI-MODE HOOK: a dimmed line of the app's own before the program's first output.
    func showPreamble(_ text: String) {
        terminalView.feed(text: "\u{1b}[90m" + text + "\u{1b}[0m\r\n")
    }

    /// A fifth of a second after output has arrived (once, however much arrives meanwhile):
    /// the line the cursor is on is looked at, and if it is DuckDB's prompt, the database
    /// in it becomes the window's name.
    private func lookAtThePromptSoon() {
        guard !titleCheckIsPending else { return }
        titleCheckIsPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            self.titleCheckIsPending = false
            guard !self.closed, !self.sessionHasEnded else { return }
            let terminal = self.terminalView.getTerminal()
            guard !terminal.isCurrentBufferAlternate else { return }        // a pager, an editor
            let row = terminal.getCursorLocation().y
            var cells: [TabTitle.Cell] = []
            for column in 0..<min(terminal.cols, TabTitle.longestName + 4) {
                guard let data = terminal.getCharData(col: column, row: row) else { break }
                if data.width == 0 { continue }                             // the second half of a wide character
                let character = terminal.getCharacter(for: data)
                cells.append(TabTitle.Cell(character == "\u{0}" ? " " : character, isColoured: data.attribute.fg != .defaultColor))
            }
            if let name = TabTitle.databaseName(inPromptLine: cells), name != self.databaseName {
                self.databaseName = name
                self.updateTitle()
            }
        }
    }

    /// Lines of the app's own, under whatever the program printed last; the cursor is hidden,
    /// the window stays until it is closed.
    private func show(message: String) {
        terminalView.feed(text: SessionEnd.shown(message: message, alternateScreen: terminalView.getTerminal().isCurrentBufferAlternate))
        sessionHasEnded = true
        updateTitle()
    }

    /// Tests only (DUCKDB_APP_TEST_INPUT): each line is typed, a line later than the one
    /// before. Some lines are not typed: "!snapshot <file>" draws the window into that PNG
    /// file, "!snapshot-sheet <file>" the sheet on it (the question before closing),
    /// "!snapshot-settings <file>" the Settings window if it is open, and "!menu
    /// <title>" chooses the menu item of that title (New Window, Close, Bigger, Clear,
    /// Settings…, Dark, ...), as a click on it would.
    private func typeTestInput() {
        let delay = Surroundings.testInputDelay
        for (index, line) in testInput.enumerated() {
            // (Not weak: the lines that are commands go on when this window has been closed;
            // the tests of tabs close it on the way. And timers, not blocks on the main queue:
            // a line that puts up an alert, "!menu Quit DuckDB", does not return until the
            // alert is answered, and the main queue runs nothing else until it has.)
            let timer = Timer(timeInterval: delay * Double(index + 1), repeats: false) { [self] _ in MainActor.assumeIsolated {
                guard !self.closed || line.hasPrefix("!") else { return }
                if line.hasPrefix("!snapshot ") {
                    Self.snapshot(self.window, to: String(line.dropFirst("!snapshot ".count)))
                } else if line.hasPrefix("!snapshot-sheet ") {
                    // (On whichever window it is: the question about several tabs is on the one in front.)
                    if let sheet = self.window.attachedSheet ?? NSApp.windows.compactMap(\.attachedSheet).first {
                        Self.snapshot(sheet, to: String(line.dropFirst("!snapshot-sheet ".count)))
                    }
                } else if line.hasPrefix("!sheet ") {
                    // "!sheet <button title>": presses that button of the sheet that is up.
                    let title = String(line.dropFirst("!sheet ".count))
                    func buttons(in view: NSView) -> [NSButton] {
                        view.subviews.flatMap { ($0 as? NSButton).map { [$0] } ?? buttons(in: $0) }
                    }
                    // (Or of the alert that is up: the question before quitting is not a sheet.)
                    if let sheet = NSApp.windows.compactMap(\.attachedSheet).first ?? NSApp.modalWindow, let content = sheet.contentView {
                        buttons(in: content).first { $0.title == title }?.performClick(nil)
                    }
                } else if line == "!close-others" {
                    // What "Close Other Tabs" does: every terminal window but the one in front is
                    // asked to close, one after the other, in one go.
                    let front = NSApp.keyWindow ?? self.window
                    for other in NSApp.windows where other !== front && other.delegate is TerminalWindowController {
                        other.performClose(nil)
                    }
                } else if line == "!click-close" {
                    // The red button of the window in front (of all its tabs).
                    let target = (NSApp.keyWindow?.delegate is TerminalWindowController ? NSApp.keyWindow : nil) ?? self.window
                    Self.testNextCloseIsAClick = true
                    target.standardWindowButton(.closeButton)?.performClick(nil)
                    Self.testNextCloseIsAClick = false
                } else if line == "!mouse-close" {
                    // The same, with the mouse: a press and a release on the button, as events.
                    let target = (NSApp.keyWindow?.delegate is TerminalWindowController ? NSApp.keyWindow : nil) ?? self.window
                    if let button = target.standardWindowButton(.closeButton) {
                        let place = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
                        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                            if let event = NSEvent.mouseEvent(with: type, location: place, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                              windowNumber: target.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                                NSApp.postEvent(event, atStart: false)
                            }
                        }
                    }
                } else if line == "!close-newest" {
                    // Cmd-W in the terminal window opened last, other than this one.
                    NSApp.windows.compactMap { $0.delegate as? TerminalWindowController }.last { $0 !== self }?.window.performClose(nil)
                } else if line == "!windows" {
                    Self.noteWindows()
                } else if line.hasPrefix("!snapshot-settings ") {
                    if let settingsWindow = NSApp.windows.first(where: { $0.identifier == SettingsWindowController.windowIdentifier && $0.isVisible }) {
                        Self.snapshot(settingsWindow, to: String(line.dropFirst("!snapshot-settings ".count)))
                    }
                } else if line.hasPrefix("!menu ") {
                    self.chooseMenuItem(titled: String(line.dropFirst("!menu ".count)), in: NSApp.mainMenu)
                } else if line.hasPrefix("!keys ") {
                    self.typeForMeasuring(count: Int(line.dropFirst("!keys ".count)) ?? 0)
                } else if line == "!ctrl-c" {
                    Timeline.note("key ctrl-c")
                    self.terminalView.send(data: [0x03][...])
                } else if line.hasPrefix("!resize ") {
                    // "!resize <width> <height>": the window's content gets that size, in points.
                    let size = line.dropFirst("!resize ".count).split(separator: " ").compactMap { Double($0) }
                    if size.count == 2 {
                        Timeline.note("line \(line)")
                        // (The window in front: with tabs, this one may be a tab that is not showing.)
                        let target = (NSApp.keyWindow?.delegate is TerminalWindowController ? NSApp.keyWindow : nil) ?? self.window
                        target.setContentSize(NSSize(width: size[0], height: size[1]))
                    }
                } else if line == "!timeline" {
                    Timeline.write()
                } else if line == "!wait" {
                    // nothing: time for the line before
                } else {
                    Timeline.note("line \(line)")
                    Timeline.noteMemory()
                    self.hadInput = true
                    self.process?.write(Array((line + "\r").utf8))
                }
            } }
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    /// Tests only ("!windows"): notes in the Timeline, for each of the app's terminal
    /// windows, where it is, how many tabs its window has, its size in characters, whether
    /// DuckDB runs in it, and the question on it if one is up.
    private static func noteWindows() {
        let controllers = NSApp.windows.compactMap { $0.delegate as? TerminalWindowController }
        Timeline.note("windows \(controllers.count)")
        for controller in controllers {
            let window = controller.window
            let terminal = controller.terminalView.getTerminal()
            func texts(in view: NSView) -> [String] {
                view.subviews.flatMap { ($0 as? NSTextField).map { [$0.stringValue] } ?? texts(in: $0) }
            }
            let sheet = window.attachedSheet.flatMap { $0.contentView }.map { " sheet " + texts(in: $0).filter { !$0.isEmpty }.joined(separator: " | ").replacingOccurrences(of: "\n", with: " ") } ?? ""
            Timeline.note("window \(window.title.debugDescription)\(window.subtitle.isEmpty ? "" : " subtitle " + window.subtitle.debugDescription) frame \(Int(window.frame.minX)),\(Int(window.frame.minY)) \(Int(window.frame.width))x\(Int(window.frame.height))"
                          + " tabs \(window.tabbedWindows?.count ?? 1) \(window.isVisible ? "showing" : "not showing")\(window.isKeyWindow ? " key" : "")"
                          + " \(terminal.cols)x\(terminal.rows) \(controller.sessionIsRunning ? "running" : "not running")\(sheet)")
        }
    }

    /// Tests only ("!keys <count>"): types that many characters of a statement, one every
    /// 50 ms, through the view as a key press goes, and notes each in the Timeline; then
    /// Ctrl-U (the line is dropped).
    private func typeForMeasuring(count: Int) {
        let text = Array("select 42 as answer, 'text' as s, count(*) as n from range(1000) t(i) where i % 7 = 3 group by all order by 1 desc limit 10 ")
        for index in 0...max(0, count) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05 * Double(index)) { [weak self] in
                guard let self, !self.closed else { return }
                if index == count {
                    self.terminalView.send(data: [0x15][...])
                } else {
                    Timeline.note("key \(index)")
                    self.terminalView.send(txt: String(text[index % text.count]))
                }
            }
        }
    }

    /// The action of the menu item of that title, sent as a click on the item sends it. When
    /// the app is not in front (a test run started from a script often is not), the menu
    /// finds no window to send to; then the action goes to this window's own chain.
    @discardableResult
    private func chooseMenuItem(titled title: String, in menu: NSMenu?) -> Bool {
        guard let menu else { return false }
        for item in menu.items {
            if item.title == title, let action = item.action, !item.isHidden {
                if NSApp.sendAction(action, to: item.target, from: item) { return true }
                let candidates: [AnyObject?] = [terminalView, self, window, NSApp.delegate, NSApp]
                for case let candidate? in candidates where candidate.responds(to: action) {
                    _ = candidate.perform(action, with: item)
                    return true
                }
                return false
            }
            if chooseMenuItem(titled: title, in: item.submenu) { return true }
        }
        return false
    }

    /// The window as it is drawn, title bar included, without its shadow. The app draws
    /// itself, so no permission to record the screen is involved. A sheet (the system's
    /// alert) sits on a glass material that drawing the views does not reach: its content is
    /// drawn over the plain window background colour of its appearance instead, so the
    /// picture has the sheet's texts and controls but not its exact backdrop.
    private static func snapshot(_ window: NSWindow, to path: String) {
        guard let content = window.contentView, let frame = content.superview else { return }
        window.displayIfNeeded()
        var image: NSBitmapImageRep?
        if window.isSheet {
            if let drawn = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
                content.cacheDisplay(in: content.bounds, to: drawn)
                let size = content.bounds.size
                var background = NSColor.windowBackgroundColor.cgColor
                (window.sheetParent ?? window).effectiveAppearance.performAsCurrentDrawingAppearance {
                    background = NSColor.windowBackgroundColor.cgColor
                }
                if let composed = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: drawn.pixelsWide, pixelsHigh: drawn.pixelsHigh,
                                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                   let context = NSGraphicsContext(bitmapImageRep: composed), let picture = drawn.cgImage {
                    composed.size = size
                    let all = CGRect(x: 0, y: 0, width: drawn.pixelsWide, height: drawn.pixelsHigh)
                    let radius = 14 * CGFloat(drawn.pixelsWide) / max(size.width, 1)
                    context.cgContext.setFillColor(background)
                    context.cgContext.addPath(CGPath(roundedRect: all, cornerWidth: radius, cornerHeight: radius, transform: nil))
                    context.cgContext.fillPath()
                    context.cgContext.draw(picture, in: all)
                    context.flushGraphics()
                    image = composed
                }
            }
        } else if let drawn = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) {
            frame.cacheDisplay(in: frame.bounds, to: drawn)
            image = drawn
        }
        do {
            try image?.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        } catch {
            NSLog("DuckDB: could not write %@: %@", path, error.localizedDescription)
        }
    }

    /// The app is quitting: the program is told as a closing terminal tells it.
    func hangUp() {
        process?.hangUp()
    }

    // MARK: NSWindowDelegate

    /// Cmd-W or the red button (not a window that closes because DuckDB was quit). While
    /// DuckDB is running the person is asked first, in a sheet on the window, unless that is
    /// switched off (Settings, or "Do not ask again" in the sheet).
    ///
    /// The question is the app's to ask, not this window's: a window with tabs is several
    /// windows, its red button closes them all, and the person is asked once for all of
    /// them (AppDelegate.closeRequested). Whoever asked calls `closeForGood` on a yes.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !closeConfirmed, CloseQuestion.shouldAskBeforeClosing(sessionIsRunning: sessionIsRunning, confirmClose: settings.confirmClose),
              let onCloseRequest else { return true }
        onCloseRequest(self)
        return false
    }

    /// The red button closes the window, and with tabs that is every tab of it (Cmd-W closes
    /// the one in front). Each tab is asked in the same go, so that the person is asked once
    /// for all the sessions that are running in them. (Left to AppKit, only the tab in
    /// front was asked while the question was wanted: seen in a run with three tabs.)
    ///
    /// The button's action is also what Cmd-W and File > Close end in: AppKit's performClose
    /// presses the button. So performClose is never called from here (that came straight
    /// back, without end), and "the red button" is a mouse click on the button itself;
    /// everything else goes on to what AppKit had as the button's action, for this one tab.
    @objc private func closeButtonClicked(_ sender: Any?) {
        let tabs = window.tabbedWindows ?? [window]
        switch CloseButton.meaning(tabs: tabs.count, isClickOnTheButton: tabs.count > 1 && isClickOnCloseButton()) {
        case .everyTab:
            for tab in tabs {
                if let controller = tab.delegate as? TerminalWindowController {
                    controller.closeIfAllowed()
                } else if tab.delegate?.windowShouldClose?(tab) ?? true {
                    tab.close()
                }
            }
        case .thisWindow:
            if let closeButtonAction {
                NSApp.sendAction(closeButtonAction, to: closeButtonTarget, from: sender)
            }
        }
    }

    /// What the close button does for one window: it closes unless the question is wanted
    /// first (then whoever asks closes it).
    private func closeIfAllowed() {
        guard !closed else { return }
        if windowShouldClose(window) { window.close() }
    }

    /// Tests only ("!click-close"): the next press of a close button counts as a click on it.
    static var testNextCloseIsAClick = false

    private func isClickOnCloseButton() -> Bool {
        if Self.testNextCloseIsAClick {
            Self.testNextCloseIsAClick = false
            return true
        }
        guard let event = NSApp.currentEvent, event.type == .leftMouseUp || event.type == .leftMouseDown, event.window === window,
              let button = window.standardWindowButton(.closeButton) else { return false }
        return button.convert(button.bounds, to: nil).insetBy(dx: -2, dy: -2).contains(event.locationInWindow)
    }

    /// The question before closing was answered with Close.
    func closeForGood() {
        guard !closed else { return }
        closeConfirmed = true
        window.close()
    }

    var isClosed: Bool { closed }

    /// A tab that comes to the front has the colours and the font of the settings as they
    /// are now (it was told of every change, but a window that is not on the screen is not
    /// always told that the appearance has changed).
    func windowDidBecomeKey(_ notification: Notification) {
        guard !closed else { return }
        applyTheme()
        applyFont()
    }

    func windowWillClose(_ notification: Notification) {
        guard !closed else { return }
        closed = true
        // Not in full screen (the frame then is the screen's; rememberFrame leaves it out too):
        // the place the window had before stays the one the next window gets.
        if !isEmbedded, !window.isMiniaturized, !window.styleMask.contains(.fullScreen), window.tabbedWindows == nil, mayShow("terminal: frame") {      // UI-MODE HOOK: isEmbedded, mayShow
            window.saveFrame(usingName: Self.frameName)
        }
        if let settingsObserver { NotificationCenter.default.removeObserver(settingsObserver) }
        settingsObserver = nil
        // Closing the window ends its DuckDB, as closing a terminal window does.
        process?.hangUp()
        terminalView.terminalDelegate = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        names.numbers.forget(ObjectIdentifier(self))
        onClose?(self)
    }

    /// The window is now on a screen with other pixels: the font is fitted to them.
    func windowDidChangeBackingProperties(_ notification: Notification) { applyFont() }

    func windowDidResize(_ notification: Notification) { rememberFrame() }
    func windowDidMove(_ notification: Notification) { rememberFrame() }

    private func rememberFrame() {
        guard !closed, !isEmbedded, window.isVisible, !window.isMiniaturized, !window.styleMask.contains(.fullScreen),
              window.tabbedWindows == nil else { return }
        window.saveFrame(usingName: Self.frameName)
    }

    // MARK: menu actions (reached through the responder chain: the window's delegate)

    // The text size is one setting for all windows; the Settings window changes the same value.
    @objc func makeTextBigger(_ sender: Any?) { settings.fontSize += 1 }
    @objc func makeTextSmaller(_ sender: Any?) { settings.fontSize -= 1 }
    @objc func makeTextDefaultSize(_ sender: Any?) { settings.fontSize = AppSettings.defaultFontSize }

    /// The font of the settings, if this window does not have it yet. The window keeps its
    /// size; the number of columns and rows changes.
    private func applyFont() {
        guard !closed else { return }
        let font = Self.font(settings, scale: window.backingScaleFactor)
        guard font.fontName != terminalView.font.fontName || font.pointSize != terminalView.font.pointSize else { return }
        terminalView.font = font
        // The view has now counted its columns without leaving room for its scroll bar
        // (SwiftTerm 1.11.2); being given its size again makes it count properly.
        terminalView.setFrameSize(terminalView.frame.size)
        process?.resize(to: terminalSize)
    }

    /// Forgets everything above and on the screen (PtyProcess.clear: at the prompt DuckDB is asked to draw it again).
    @objc func clearTerminal(_ sender: Any?) {
        let clear = PtyProcess.clear(isRunning: process?.isRunning ?? false, readsKeysItself: process?.readsKeysItself ?? false)
        terminalView.feed(text: clear.fed)
        process?.write(clear.typed)
    }

    /// Paste chosen with the mouse (the context menu): input without a key.
    @objc func pasteFromMenu(_ sender: Any?) {
        hadInput = true
        terminalView.paste(sender as Any)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(makeTextBigger(_:)): return settings.fontSize < AppSettings.fontSizes.upperBound
        case #selector(makeTextSmaller(_:)): return settings.fontSize > AppSettings.fontSizes.lowerBound
        default: return true
        }
    }

    private static func contextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Paste", action: #selector(pasteFromMenu(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Clear", action: #selector(clearTerminal(_:)), keyEquivalent: "")
        return menu
    }
}

// MARK: - what the terminal view asks for

extension TerminalWindowController: TerminalViewDelegate {
    /// The window was resized (or the text size changed): the pseudo-terminal gets the new
    /// size, and DuckDB a SIGWINCH, so that its tables use the new width.
    nonisolated func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        MainActor.assumeIsolated { process?.resize(to: terminalSize) }
    }

    /// Keys and pasted text, as the bytes a terminal sends; also the terminal's own answers
    /// to what a program asks it (DuckDB asks for the background colour at start), which is
    /// why this is not where "something was typed" is noted.
    nonisolated func send(source: TerminalView, data: ArraySlice<UInt8>) {
        let bytes = Array(data)
        MainActor.assumeIsolated { process?.write(terminalView.isPasting ? Paste.forTheProgram(bytes) : bytes) }
    }

    /// A program asks for a window title (OSC 0/2). The window stays "DuckDB".
    nonisolated func setTerminalTitle(source: TerminalView, title: String) {}
    nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    nonisolated func scrolled(source: TerminalView, position: Double) {}
    nonisolated func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

    /// A link in the output was clicked with Command held: web links only.
    nonisolated func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard let url = URL(string: link), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return }
        MainActor.assumeIsolated { _ = NSWorkspace.shared.open(url) }
    }

    /// A program asks to put text on the clipboard (OSC 52). Not done (TerminalPolicy has
    /// why: what a program prints is also what a query result or a file contains).
    nonisolated func clipboardCopy(source: TerminalView, content: Data) {
        guard TerminalPolicy.programsMayWriteTheClipboard, let text = String(data: content, encoding: .utf8) else { return }
        MainActor.assumeIsolated {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }
}
