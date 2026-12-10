// `DuckDB --render-shots <directory>`: the app's executable draws its database windows into
// PNG files without showing them, for looking at the interface while it is built and in
// reviews. No window appears on any screen and the app is not activated: every window is
// placed far outside the screens' area before it is put up, and the picture is taken of the
// window itself (its own pixels as the window server composes them, so toolbar glass,
// vibrancy and sheets are as they are on screen; no permission to record the screen is
// involved, because the window is the app's own).
//
//   DuckDB --render-shots <dir> --mock-engine                 every scene against the mock engine
//   DuckDB --render-shots <dir> --database <file> --home <dir>   the main window against the real
//                                                             engine, with a database it generates
//   --cli <path>      the command line client for the Terminal scene (default: the bundle's)
//   --only a,b,...    some scenes only (the letters below)
//   --readme          the pictures of the README instead (ReadmeShots.swift; scripts/readme-pictures.sh)
//   --measure         prints timings of the grid and the statistics instead of drawing
//
// Scenes (each in light and dark): a main window, b a run in progress, c an error with the
// install button, d the execution of a statement (the operators as a tree of boxes), e the Extensions window, f Terminal mode, g Settings
// (one picture per tab: General, Ask, SQL Editor, Data),
// h the real engine, p the execution of a statement as a picture (real engine: a small plan, a
// join with an aggregate, a wide and deep plan), i the notice about an automatic install, j a preview that was refused,
// k the stack of previous results, m more earlier results than the strip has room for (two widths of the
// window; the list behind the button at the strip's end is checked item by item), r session restoration (a window that came back with a kept
// result, a database file that is gone, the question when a scratch window is closed), w the
// sidebar that is not there while the catalog is empty (a new Scratch window, and the same
// after CREATE TABLE), x the results area that is not there until something has produced a
// result (typing with an error, the first preview, a run in flight, a run's error), t the
// summary of a table or view in the transient tab (a table with a comment and a struct
// column, a view, an attached database's table, a part that is still being read, one that
// was not previewed).
//
// Run it with HOME and CFFIXED_USER_HOME pointing at a scratch directory: the tabs' texts
// then go there, and the terminal's client reads no startup file of the user's. Preferences
// do not follow those variables (macOS keeps them per account), so the run has its own: for
// its length `UserDefaults.standard` is a store in the file `<home>/Preferences/shots.plist`
// of `--home` (ShotDefaults.swift), which is also where AppKit remembers the frames of
// windows and split views; the scenes' own settings are stores in memory. Nothing under the
// account's ~/Library/Preferences is read or written by the app's code or by those frames.
import AppKit
import Assistant
import DuckDBEngine
import DuckDBEngineMock
import LauncherCore
import Workbench

@MainActor
enum Shots {
    nonisolated static let argument = "--render-shots"

    struct Options {
        var directory = URL(fileURLWithPath: NSTemporaryDirectory())
        var mock = false
        var database: URL?
        var home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("duckdb-shots-home")
        var cli: URL?
        var only: Set<String> = []
        var measure = false
        /// `--session-check <phase>`: the end-to-end check of session restoration (SessionCheck.swift).
        var sessionCheck: String?
        /// `--ask`: the scenes of the Ask surface (Ask/AskShots.swift), on DuckDB itself.
        var ask = false
        /// `--readme`: the pictures of the README (ReadmeShots.swift), on DuckDB itself.
        var readme = false
    }

    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    nonisolated static func run(_ arguments: [String]) -> Never {
        var options = Options()
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            let next = index + 1 < arguments.count ? arguments[index + 1] : nil
            switch argument {
            case EngineChoice.mockArgument: options.mock = true
            case "--measure": options.measure = true
            case "--ask": options.ask = true
            case "--readme": options.readme = true
            case "--database": if let next { options.database = URL(fileURLWithPath: next); index += 1 }
            case "--home": if let next { options.home = URL(fileURLWithPath: next); index += 1 }
            case "--cli": if let next { options.cli = URL(fileURLWithPath: next); index += 1 }
            case "--session-check": if let next { options.sessionCheck = next; index += 1 }
            case "--only": if let next { options.only = Set(next.split(separator: ",").map(String.init)); index += 1 }
            default: if !argument.hasPrefix("--") { options.directory = URL(fileURLWithPath: argument) }
            }
            index += 1
        }
        let chosen = options
        // Before anything asks for a preference: the run's own, in its scratch home.
        ShotDefaults.install(ShotDefaults(file: chosen.home.appendingPathComponent("Preferences/shots.plist")))
        MainActor.assumeIsolated {
            let application = NSApplication.shared
            // No Dock icon, never in front.
            application.setActivationPolicy(.accessory)
            Task { @MainActor in
                do {
                    try FileManager.default.createDirectory(at: chosen.directory, withIntermediateDirectories: true)
                    try FileManager.default.createDirectory(at: chosen.home, withIntermediateDirectories: true)
                    if let phase = chosen.sessionCheck { try await sessionCheck(phase, chosen) } else if chosen.measure { try await measure(chosen) } else if chosen.readme { try await ReadmeShots.scenes(chosen) } else if chosen.ask { try await AskShots.scenes(chosen) } else { try await scenes(chosen) }
                    exit(0)
                } catch {
                    print("shots: FAILED: \(error)")
                    exit(1)
                }
            }
            application.run()
        }
        exit(0)
    }

    // MARK: windows that nobody sees

    /// Far outside every screen.
    private static let nowhere = NSPoint(x: -30_000, y: -30_000)

    /// AppKit moves a titled window back towards a screen when it is put up
    /// (`constrainFrameRect(_:to:)`). In this run, which exists only to draw windows nobody
    /// sees, every NSWindow answers that question with the frame it was given.
    private static let windowsStayWherePut: Bool = {
        guard let method = class_getInstanceMethod(NSWindow.self, #selector(NSWindow.constrainFrameRect(_:to:))) else { return false }
        let stay: @convention(block) (NSWindow, NSRect, NSScreen?) -> NSRect = { _, frame, _ in frame }
        method_setImplementation(method, imp_implementationWithBlock(stay))
        return true
    }()

    static func place(_ window: NSWindow, size: NSSize? = nil) {
        guard windowsStayWherePut, type(of: window) == NSWindow.self else {
            print("shots: a window of the class \(type(of: window)) cannot be kept off the screens; not drawn")
            exit(1)
        }
        window.collectionBehavior = [.stationary, .ignoresCycle, .transient]
        if let size { window.setContentSize(size) }
        window.setFrameOrigin(nowhere)
        window.orderFrontRegardless()
        // Should anything have moved it towards a screen, it goes away again before it is drawn.
        if window.frame.origin != nowhere { window.setFrameOrigin(nowhere) }
        if window.screen != nil || window.frame.maxX > -1000 {
            window.orderOut(nil)
            print("shots: the window would be on a screen; not drawn")
            exit(1)
        }
    }

    private typealias WindowImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
    /// CGWindowListCreateImage, looked up by name: the SDK marks it unavailable in favour of
    /// ScreenCaptureKit, which is for recording the screen and asks for that permission; for
    /// one of the process's own windows the old function needs none.
    private static let windowImage: WindowImage? = {
        guard let symbol = dlsym(dlopen(nil, RTLD_NOW), "CGWindowListCreateImage") else { return nil }
        return unsafeBitCast(symbol, to: WindowImage.self)
    }()

    /// The controls of a window that say nothing of themselves to somebody who cannot see them: a button, a
    /// switch, a menu, a field to type in, a progress indicator or a picture that is in the accessibility tree and
    /// has no label, title, value or help. Each as the classes on the way to it; empty when every one has a name.
    static func unnamedControls(in window: NSWindow) -> [String] {
        var found: [String] = []
        func said(_ texts: String?...) -> Bool { texts.contains { !($0 ?? "").trimmingCharacters(in: .whitespaces).isEmpty } }
        func visit(_ view: NSView, _ path: String) {
            guard !view.isHidden else { return }
            let here = path + "/" + String(describing: type(of: view))
            let common = said(view.accessibilityLabel(), view.accessibilityTitle(), view.accessibilityValue() as? String, view.toolTip, view.accessibilityHelp())
            if view.isAccessibilityElement() {
                switch view {
                case let segments as NSSegmentedControl:
                    for segment in 0..<segments.segmentCount where !common {
                        let cell = segments.cell as? NSSegmentedCell
                        if !said(segments.label(forSegment: segment), segments.image(forSegment: segment)?.accessibilityDescription, cell?.toolTip(forSegment: segment)) {
                            found.append(here + " segment \(segment)")
                        }
                    }
                case let button as NSButton:
                    if !common, !said(button.title, button.image?.accessibilityDescription) { found.append(here) }
                case let field as NSTextField:
                    if field.isEditable, !common, !said(field.placeholderString) { found.append(here) }
                case let picture as NSImageView:
                    if !common, !said(picture.image?.accessibilityDescription) { found.append(here) }
                case is NSProgressIndicator, is NSSlider, is NSPopUpButton, is NSComboBox:
                    if !common { found.append(here) }
                case let card as ColumnCardView:
                    // (A click on it shows its column: it is a button to somebody who has no mouse as well.)
                    if !common { found.append(here) }
                    if card.accessibilityRole() != .button { found.append(here + " is pressed and is no button") }
                case let cell as GridCellView:
                    if cell.content == .filler { found.append(here + " is the room behind the last column and is in the tree") }
                    if cell.isSelected != cell.isAccessibilitySelected() { found.append(here + " does not say that it is selected") }
                default:
                    break
                }
            }
            for child in view.subviews { visit(child, here) }
        }
        if let root = window.contentView?.superview ?? window.contentView { visit(root, "") }
        return found
    }

    static func capture(_ window: NSWindow, _ name: String, in options: Options) throws {
        window.displayIfNeeded()
        CATransaction.flush()
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        let unnamed = unnamedControls(in: window)
        if !unnamed.isEmpty {
            let kinds = Dictionary(grouping: unnamed) { $0 }.map { "\($0.value.count) × \($0.key)" }.sorted()
            throw Failure(description: "in \(name), controls that say nothing of themselves to VoiceOver: " + kinds.joined(separator: "; "))
        }
        // .optionIncludingWindow (1 << 3) of this one window, .boundsIgnoreFraming (1 << 0): without its shadow.
        guard let image = windowImage?(.null, 1 << 3, UInt32(window.windowNumber), 1 << 0)?.takeRetainedValue() else {
            throw Failure(description: "no picture of the window for \(name)")
        }
        let url = options.directory.appendingPathComponent(name + ".png")
        guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { throw Failure(description: "no PNG for \(name)") }
        try data.write(to: url)
        print("shots: \(url.path)")
    }

    /// A picture of what a view controller shows in a window of its own that is no window of a document (a popover): of
    /// that window where the system gives one, else of the view as it draws itself.
    static func capture(of controller: NSViewController, _ name: String, in options: Options) throws {
        let view = controller.view
        view.window?.displayIfNeeded()
        CATransaction.flush()
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        let url = options.directory.appendingPathComponent(name + ".png")
        var rep: NSBitmapImageRep?
        if let window = view.window, let image = windowImage?(.null, 1 << 3, UInt32(window.windowNumber), 1 << 0)?.takeRetainedValue(), CGFloat(image.width) >= view.bounds.width {
            rep = NSBitmapImageRep(cgImage: image)
        } else if let drawn = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: drawn)
            rep = drawn
        }
        guard let data = rep?.representation(using: .png, properties: [:]) else { throw Failure(description: "no picture of \(name)") }
        try data.write(to: url)
        print("shots: \(url.path)")
    }

    static func pause(_ seconds: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
    }

    static func wait(_ what: String, timeout: TimeInterval = 20, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { throw Failure(description: "timed out waiting for \(what)") }
            await pause(0.03)
        }
    }

    // MARK: the surroundings

    static func environment(_ options: Options, appSettings: AppSettings) throws -> WorkbenchEnvironment {
        let engine: Engine
        var instanceOptions = InstanceOptions()
        if options.mock {
            engine = MockEngine()
        } else {
            engine = try LocalEngine(configuration: .init(resultStoreDirectory: options.home.appendingPathComponent("results")))
            // Never the user's ~/.duckdb: extensions, home and secrets are inside the scratch home.
            instanceOptions.extensionDirectory = options.home.appendingPathComponent("extensions")
            instanceOptions.settings = ["home_directory": options.home.path, "secret_directory": options.home.appendingPathComponent("secrets").path,
                                        "temp_directory": options.home.appendingPathComponent("tmp").path]
        }
        var clientEnvironment = ["HOME": options.home.path, "TERM": "xterm-256color", "LANG": "en_US.UTF-8", "PATH": "/usr/bin:/bin", "TERM_PROGRAM": AppIdentity.name]
        clientEnvironment["USER"] = NSUserName()
        return WorkbenchEnvironment(
            engine: engine, appSettings: appSettings, settings: WorkbenchSettings(),
            tabStore: nil, instanceOptions: instanceOptions,
            clientURL: options.cli ?? Surroundings.cliURL, homeDirectory: options.home.path, cachesDirectory: nil,
            whenEnvironmentReady: { use in use(clientEnvironment) })
    }

    static func setText(_ controller: DatabaseWindowController, _ text: String, cursor: Int? = nil) {
        // (The editor tells the window of its new text; nothing else puts it into the tab.)
        guard controller.model.selectedTab != nil, let editor = controller.queryArea.editor else { return }
        editor.text = text
        editor.selectedRange = NSRange(location: cursor ?? (text as NSString).length, length: 0)
    }

    static func runAndWait(_ controller: DatabaseWindowController, all: Bool = false) async throws {
        if all { controller.runAllStatements(nil) } else { controller.runStatement(nil) }
        guard let tab = controller.model.selectedTab else { return }
        await tab.waitForRun()
        try await wait("the run to end") { !tab.isRunning }
    }

    static func waitForRows(_ controller: DatabaseWindowController) async throws {
        let grid = controller.results.grid
        try await wait("the grid's rows") { grid.cache.map { $0.rowCount == 0 || $0.isLoaded(row: 0) } ?? false }
        await pause(0.15)
    }

    // MARK: the scenes

    private static let revenueQuery = """
        -- Revenue per country since October
        SELECT country,
               count(*) AS orders,
               sum(amount) AS revenue,
               avg(quantity) AS avg_quantity
        FROM orders
        WHERE ordered_at >= DATE '2024-10-01'
        GROUP BY ALL
        ORDER BY revenue DESC;
        """

    private static func scenes(_ options: Options) async throws {
        // Every run draws the windows as they are the first time: no remembered frames or dividers.
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix("NSSplitView Subview Frames") || key.hasPrefix("NSWindow Frame") {
            UserDefaults.standard.removeObject(forKey: key)
        }
        let appSettings = AppSettings(store: .standard)
        let wants: (String) -> Bool = { options.only.isEmpty || options.only.contains($0) }
        try checkLaunchPath(appSettings, options)
        for dark in [false, true] {
            let suffix = dark ? "-dark" : "-light"
            NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let environment = try environment(options, appSettings: appSettings)
            if options.mock {
                try await mockScenes(options, environment, suffix: suffix, wants: wants)
            } else {
                try await realScene(options, environment, suffix: suffix)
            }
        }
    }

    /// The part of the app's start that the scenes do not pass through: the coordinator as the
    /// app makes it, and its surgery on a menu bar of the shape App.swift builds. Nothing is
    /// shown; a mistake here would be a crash at launch.
    private static func checkLaunchPath(_ appSettings: AppSettings, _ options: Options) throws {
        let main = NSMenu()
        func submenu(_ title: String, _ items: [(String, Selector?)]) {
            let item = NSMenuItem()
            let menu = NSMenu(title: title)
            for (title, action) in items {
                if title == "-" { menu.addItem(.separator()) } else { menu.addItem(withTitle: title, action: action, keyEquivalent: "") }
            }
            item.submenu = menu
            main.addItem(item)
        }
        submenu(AppIdentity.name, [("About \(AppIdentity.name)", nil)])
        submenu("File", [("New Window", #selector(AppDelegate.newWindow(_:))), ("-", nil), ("Close", #selector(NSWindow.performClose(_:)))])
        submenu("Edit", [("Copy", #selector(NSText.copy(_:))), ("Paste", #selector(NSText.paste(_:))), ("Select All", #selector(NSText.selectAll(_:)))])
        submenu("View", [("Bigger", nil), ("-", nil)])
        submenu("Window", [("Minimize", nil), ("-", nil), ("Bring All to Front", #selector(NSApplication.arrangeInFront(_:)))])
        submenu("Help", [("DuckDB Documentation", #selector(AppDelegate.openDocumentation(_:))), ("The Command Line Client", nil)])
        let coordinator = WorkbenchCoordinator.forApp(settings: appSettings, environment: SessionEnvironment())
        coordinator.installMenus(in: main)
        let titles = main.items.compactMap { $0.submenu?.title }
        guard titles == [AppIdentity.name, "", "File", "Edit", "Query", "View", "Window", "Help"] else { throw Failure(description: "the menu bar is \(titles)") }
        // The DuckDB menu: second, after the application's; its title is the mark alone (a
        // template image of a menu glyph's size, no text), and its entries are these.
        let duckdb = main.items[1]
        coordinator.menuNeedsUpdate(duckdb.submenu!)
        let entries = duckdb.submenu?.items.map { $0.isSeparatorItem ? "-" : $0.title } ?? []
        guard duckdb.identifier == WorkbenchCoordinator.duckdbMenuItem, duckdb.title.isEmpty, let glyph = duckdb.image, glyph.isTemplate, glyph.size == NSSize(width: 16, height: 16),
              duckdb.accessibilityLabel() == "DuckDB" else { throw Failure(description: "the DuckDB menu's title is not its mark alone: \(String(describing: duckdb.identifier)) \(duckdb.title) \(String(describing: duckdb.image)) \(String(describing: duckdb.accessibilityLabel()))") }
        guard entries.first?.hasPrefix("DuckDB") == true, Array(entries.dropFirst()) == ["-", "DuckDB Documentation", "Extensions…", "Models…"],
              duckdb.submenu?.items.first?.isEnabled == false, duckdb.submenu?.items.first?.action == nil else { throw Failure(description: "the DuckDB menu is \(entries)") }
        // What moved is in one place only; without a database window Extensions and Models are off.
        let elsewhere = main.items.dropFirst(2).flatMap { $0.submenu?.items ?? [] }.map(\.title)
        guard !elsewhere.contains("DuckDB Documentation"), !elsewhere.contains("Extensions"), !elsewhere.contains("Extensions…"), elsewhere.contains("The Command Line Client") else {
            throw Failure(description: "an entry of the DuckDB menu is in another menu as well") }
        for entry in duckdb.submenu?.items.suffix(2) ?? [] where coordinator.validateMenuItem(entry) { throw Failure(description: "\(entry.title) is enabled without a database window") }
        guard WorkbenchCoordinator.versionLine(engine: "v2.0.1", bundled: "1.9.9") == "DuckDB 2.0.1", WorkbenchCoordinator.versionLine(engine: nil, bundled: "2.0.1") == "DuckDB 2.0.1",
              WorkbenchCoordinator.versionLine(engine: nil, bundled: nil) == "DuckDB" else { throw Failure(description: "the DuckDB menu's version line") }
        // The mark is a disc with two holes: opaque on the rim, clear in the circle and the bill.
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 144, pixelsHigh: 144, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        glyph.draw(in: NSRect(x: 0, y: 0, width: 144, height: 144))
        NSGraphicsContext.restoreGraphicsState()
        try? bitmap.representation(using: .png, properties: [:])?.write(to: options.directory.appendingPathComponent("duckdb-menu-glyph.png"))
        func alpha(_ x: Int, _ y: Int) -> CGFloat { bitmap.colorAt(x: x, y: y)?.alphaComponent ?? -1 }
        guard alpha(72, 12) > 0.9, alpha(55, 72) < 0.1, alpha(106, 72) < 0.1, alpha(88, 72) > 0.9, alpha(3, 3) < 0.1 else {
            throw Failure(description: "the DuckDB mark for the menu bar is not a disc with its two holes: \(alpha(72, 12)) \(alpha(55, 72)) \(alpha(106, 72)) \(alpha(88, 72)) \(alpha(3, 3))") }
        print("shots: the DuckDB menu: " + entries.joined(separator: " | "))
        let file = main.items[2].submenu?.items.map(\.title) ?? []
        guard file.first == "New Database Window", file.contains("New Terminal Window"), file.contains("Close Tab"), file.last == "Close Window" else {
            throw Failure(description: "the File menu is \(file)")
        }
        func walk(_ menu: NSMenu) {
            menu.delegate?.menuNeedsUpdate?(menu)
            for item in menu.items {
                if item.target === coordinator { _ = coordinator.validateMenuItem(item) }
                if let sub = item.submenu { walk(sub) }
            }
        }
        walk(main)
        print("shots: launch path: menus " + titles.joined(separator: ", ") + "; File: " + file.filter { !$0.isEmpty }.joined(separator: " | "))
    }

    private static func mockScenes(_ options: Options, _ environment: WorkbenchEnvironment, suffix: String, wants: (String) -> Bool) async throws {
        let controller = DatabaseWindowController(environment: environment, location: .memory, readOnly: false, mode: .editor, neighbour: nil)
        place(controller.window, size: NSSize(width: 1280, height: 800))
        try await controller.start()
        await controller.model.waitForCatalog()
        let model = controller.model

        // Two query tabs; the first has a query of several lines and its full result.
        if let first = model.selectedTab { model.rename(first, to: "Revenue") }
        setText(controller, revenueQuery)
        model.newTab(text: "FROM customers;", title: "Customers")
        model.select(0)
        controller.sidebar.expand(path: [model.databaseName, "main", "events"])
        try await runAndWait(controller)
        try await waitForRows(controller)
        let grid = controller.results.grid
        if wants("a") {
            grid.scroll(toRow: 4_217)
            try await wait("the rows after scrolling") { grid.cache?.isLoaded(row: 4_230) ?? false }
            grid.reveal(column: 3)
            let statistics = controller.results.explorer.model
            try await wait("the statistics") { statistics.phase == .complete }
            await pause(0.3)
            guard controller.results.explorer.view.frame.width >= ColumnExplorerViewController.minimumWidth else { throw Failure(description: "the Column Explorer is \(controller.results.explorer.view.frame.width) pt wide") }
            try capture(controller.window, "a-main" + suffix, in: options)
        }
        if wants("d") {
            controller.results.showExecution(true)
            await pause(0.2)
            try capture(controller.window, "d-operators" + suffix, in: options)
            // The same side for a live preview (the plan of the capped preview) and for a
            // statement that is not previewed (its estimated plan).
            setText(controller, "SELECT country, count(*) AS n FROM customers GROUP BY ALL ORDER BY n DESC;")
            await pause(0.9)
            controller.results.openExecutionDetails(ofRows: [2, 4])
            await pause(0.1)
            try capture(controller.window, "d-operators-preview" + suffix, in: options)
            setText(controller, "INSERT INTO notes SELECT * FROM notes;")
            await pause(0.9)
            await controller.model.selectedTab?.waitForEstimate()
            await pause(0.2)
            try capture(controller.window, "d-operators-estimated" + suffix, in: options)
            setText(controller, revenueQuery)
            controller.results.showExecution(false)
            try await runAndWait(controller)
            try await waitForRows(controller)
        }
        if wants("b") {
            setText(controller, "SELECT c.country, count(*) AS events, sum(e.amount) AS amount\nFROM events e\nJOIN customers c ON e.customer = c.customer_name\nGROUP BY ALL\nORDER BY amount DESC;")
            controller.runStatement(nil)
            await pause(2.7)
            try capture(controller.window, "b-running" + suffix, in: options)
            controller.cancelRun(nil)
            await model.selectedTab?.waitForRun()
        }
        if wants("c") {
            setText(controller, "SELECT customer_name,\n       spatial_fn(location) AS distance\nFROM customers\nWHERE is_active;")
            try await runAndWait(controller)
            await pause(0.2)
            try capture(controller.window, "c-error" + suffix, in: options)
        }
        if wants("j") {
            // A statement that changes data is not previewed: the last result stays, with a hint.
            setText(controller, revenueQuery)
            try await runAndWait(controller)
            try await waitForRows(controller)
            setText(controller, "INSERT INTO notes VALUES (13, 'written by hand', now());")
            await pause(0.6)
            try capture(controller.window, "j-not-previewed" + suffix, in: options)
        }
        if wants("i") {
            setText(controller, "FROM customers;")
            await pause(0.8)
            try await waitForRows(controller)
            let statistics = controller.results.explorer.model
            try await wait("the statistics") { statistics.phase == .complete }
            controller.results.announce(ExtensionNotice(installed: ["httpfs"], loaded: ["httpfs"], sources: ["httpfs": "core"]), duration: 60)
            await pause(0.2)
            try capture(controller.window, "i-autoinstall-notice" + suffix, in: options)
        }
        if wants("k") {
            // A tab with five kept results: one pinned, one error, one expired; an older one is shown.
            model.newTab(title: "History")
            guard let tab = model.selectedTab else { return }
            environment.settings.resultCacheMegabytes = 0
            for text in ["-- title: Orders by country\nSELECT country, count(*) FROM orders GROUP BY ALL;", "FROM customers;", "SELECT * FROM nope;",
                         "INSERT INTO notes VALUES (14, 'kept', now());", "SELECT * FROM orders WHERE amount > 100;"] {
                setText(controller, text)
                try await runAndWait(controller, all: true)
            }
            tab.history.setPinned(tab.history.entries[3], true)
            tab.history.view(tab.history.entries[3])
            // Back to a budget (of the whole window): the unpinned results that were looked at longest ago expire.
            environment.settings.resultCacheMegabytes = 1024
            try await waitForRows(controller)
            let statistics = controller.results.explorer.model
            try await wait("the statistics") { statistics.phase == .complete }
            await pause(0.3)
            try capture(controller.window, "k-result-stack" + suffix, in: options)
            UserDefaults.standard.removeObject(forKey: WorkbenchSettings.Key.resultCacheMegabytes)
            model.closeTab(at: model.selectedIndex)
            model.select(0)
        }
        if wants("m") { try await resultListScene(controller, options, environment, suffix: suffix) }
        if wants("l") {
            // A copy of everything, a moment after it began: the strip with its progress and Cancel.
            setText(controller, "FROM orders;")
            try await runAndWait(controller)
            try await waitForRows(controller)
            grid.selectAllCells()
            grid.showCopyProgressForShots(done: 412_000, total: grid.rowCount)
            await pause(0.3)
            try capture(controller.window, "l-copy-progress" + suffix, in: options)
            grid.cancelCopy()
        }
        if wants("e") {
            let extensions = ExtensionsWindowController()
            extensions.attach(controller)
            place(extensions.window)
            try await wait("the extensions") { extensions.model.phase == .ready }
            await pause(0.2)
            try capture(extensions.window, "e-extensions" + suffix, in: options)
            extensions.install("httpfs")
            await pause(0.5)
            try capture(extensions.window, "e-extensions-installing" + suffix, in: options)
            await extensions.model.wait()
            extensions.window.close()
        }
        if wants("f") {
            // Terminal mode beside a terminal window of its own, at the same size: the same
            // title bar, the same place for the text, the same rows and columns.
            let frame = controller.window.frame
            let editorChrome = controller.chromeState
            let instanceBefore = controller.model.instance, sessionBefore = controller.model.selectedTab?.session
            await controller.performSwitch(to: .terminal)
            await pause(3)
            let chrome = controller.chromeState
            try capture(controller.window, "f-terminal" + suffix, in: options)
            let alone = TerminalWindowController(settings: environment.appSettings, names: WindowNames(), neighbour: nil)
            alone.isEmbedded = true                                             // (leaves no remembered frame behind)
            place(alone.window)
            alone.window.setFrame(frame, display: true)
            environment.whenEnvironmentReady { alone.start(executable: environment.clientURL.path, environment: $0, directory: environment.homeDirectory) }
            await pause(3)
            try capture(alone.window, "f-terminal-standalone" + suffix, in: options)
            let aloneBar = alone.window.frame.height - alone.window.contentLayoutRect.height
            let embedded = controller.terminal?.gridSize, standalone = alone.gridSize
            print("shots: terminal mode\(suffix): title bar \(chrome.titleBarHeight) pt (stand-alone terminal \(aloneBar) pt, editor mode \(editorChrome.titleBarHeight) pt); "
                + "toolbar \(chrome.toolbar), switch in the title bar \(chrome.titleBarSwitch), sidebar collapsed \(chrome.sidebarCollapsed); "
                + "\(embedded.map { "\($0.columns) x \($0.rows)" } ?? "?") characters (stand-alone \(standalone.columns) x \(standalone.rows)); title \(controller.window.title.debugDescription) (stand-alone \(alone.window.title.debugDescription))")
            guard chrome.titleBarHeight == aloneBar, !chrome.toolbar, chrome.titleBarSwitch, chrome.sidebarCollapsed, controller.window.frame == frame,
                  embedded.map({ $0 == standalone }) == true, controller.window.subtitle.isEmpty else {
                throw Failure(description: "Terminal mode is not the terminal window: frame \(controller.window.frame) against \(frame)")
            }
            alone.window.close()
            await controller.performSwitch(to: .editor)
            // QA-25: a database in memory is the same instance afterwards, with its sessions.
            guard controller.model.phase == .open, instanceBefore != nil, controller.model.instance === instanceBefore, controller.model.selectedTab?.session === sessionBefore else {
                throw Failure(description: "the in-memory database did not survive the visit to the terminal")
            }
            let back = controller.chromeState
            guard back.toolbar, !back.titleBarSwitch, !back.sidebarCollapsed, back.titleBarHeight == editorChrome.titleBarHeight, controller.window.frame == frame else {
                throw Failure(description: "back in Editor mode the window is not as it was: \(back), frame \(controller.window.frame) against \(frame)")
            }
        }
        if wants("g") { try await settingsScene(options, environment, suffix: suffix) }
        controller.window.close()
        await controller.closing?.value
    }

    /// Scene m: a tab with twelve earlier results, which is more than its strip has room for. The strip draws the
    /// cards that fit wholly and no other, at two widths of the window; the button at its end says how many have
    /// no card, and its menu lists all twelve (a menu on screen cannot be drawn into a file: its items are held
    /// against what they should say, and printed). The older result that is shown has a card whatever the width.
    private static func resultListScene(_ controller: DatabaseWindowController, _ options: Options, _ environment: WorkbenchEnvironment, suffix: String) async throws {
        let model = controller.model, strip = controller.results.stack
        model.newTab(title: "History")
        guard let tab = model.selectedTab else { return }
        let history = tab.history
        environment.settings.resultCacheMegabytes = 0
        let statements = [
            "SELECT * FROM orders;", "FROM customers;", "-- title: Orders by country\nSELECT country, count(*) FROM orders GROUP BY ALL;", "SELECT * FROM nope;",
            "INSERT INTO notes VALUES (14, 'kept', now());", "-- title: Active customers\nSELECT * FROM customers WHERE is_active;", "FROM notes;",
            "SELECT customer_name, country FROM customers;", "-- title: Revenue per month\nSELECT month(ordered_at) AS month, sum(amount) FROM orders GROUP BY ALL;",
            "SELECT * FROM customers ORDER BY country;", "CREATE TABLE trips (id INTEGER, distance DOUBLE);", "SELECT * FROM orders WHERE amount > 100;",
        ]
        for text in statements {
            setText(controller, text)
            try await runAndWait(controller, all: true)
        }
        guard history.entries.count == statements.count else { throw Failure(description: "the tab has \(history.entries.count) earlier results after \(statements.count) statements") }
        // Two kept on purpose; then a budget again that the window is one big result over: the one that was looked at longest ago gives its rows back.
        history.setPinned(history.entries[2], true)
        history.setPinned(history.entries[9], true)
        environment.settings.resultCacheMegabytes = 4096
        try await waitForRows(controller)
        await pause(0.3)
        let rows = history.listRows()
        guard rows.filter(\.isExpired).count == 1, rows.filter({ $0.summary == "error" }).count == 1, rows.filter(\.isPinned).count == 2 else {
            throw Failure(description: "the earlier results are not twelve with one expired, one failed and two pinned: \(rows.map(\.text))")
        }

        func look(_ what: String, width: CGFloat, viewed: Int?) async throws {
            controller.window.setContentSize(NSSize(width: width, height: 800))
            history.view(viewed.map { history.entries[$0] })
            await pause(0.4)
            let fit = strip.fit, button = strip.listButtonForShots
            let said = "\(what): \(strip.shownTitlesForShots.joined(separator: " | ")) and the button \(button.title.isEmpty ? "without a number" : button.title)"
            print("shots: the strip, \(said)")
            guard strip.cardsAreWhollyShownForShots else { throw Failure(description: "a card of the strip is cut off, \(said)") }
            guard fit.shown.count + fit.hidden == statements.count, fit.hidden > 0, button.title == "+\(fit.hidden)", !button.isHidden,
                  button.frame.maxX <= strip.bounds.maxX, button.accessibilityLabel() == ResultStackView.listTitle else {
                throw Failure(description: "the button at the end of the strip, \(said): \(fit), \(button.frame) in \(strip.bounds)")
            }
            if let viewed, !fit.shown.contains(viewed) { throw Failure(description: "the result on screen has no card, \(said)") }
            // The menu of the button: all entries, newest first, then the two ways to clear.
            let items = strip.listMenu().items
            let expected = history.listRows()
            guard items.count == expected.count + 3, items[expected.count].isSeparatorItem, items.suffix(2).map(\.title) == ["Clear Results", "Clear All Including Pinned"],
                  items.last?.isAlternate == true else { throw Failure(description: "the list of earlier results, \(what): \(items.map(\.title))") }
            for (item, row) in zip(items, expected) {
                let pinned = item.image?.accessibilityDescription == "pinned", dimmed = item.attributedTitle?.length ?? 0 > 0
                guard item.title == row.text, (item.state == .on) == row.isViewed, pinned == row.isPinned, dimmed == row.isExpired, item.isEnabled, item.action != nil,
                      !row.isExpired || row.summary.hasSuffix("expired") else {
                    throw Failure(description: "the list of earlier results, \(what): the item \(item.title) for \(row)")
                }
            }
            guard items.prefix(expected.count).filter({ $0.state == .on }).count == (viewed == nil ? 0 : 1) else { throw Failure(description: "the check marks of the list, \(what)") }
            try capture(controller.window, "m-result-list-\(what)" + suffix, in: options)
        }
        try await look("wide", width: 1280, viewed: nil)
        let wide = strip.fit
        try await look("narrow", width: 900, viewed: nil)
        guard strip.fit.shown.count < wide.shown.count else { throw Failure(description: "a narrower window shows as many cards: \(strip.fit) after \(wide)") }
        // An older result whose card had no room: it has one now, after the newest ones.
        guard !strip.fit.shown.contains(9) else { throw Failure(description: "the tenth result has a card in the narrow window") }
        try await look("narrow-older-shown", width: 900, viewed: 9)
        guard strip.fit.shown.last == 9 else { throw Failure(description: "the card of the result on screen is not the last one: \(strip.fit)") }
        // Choosing a line of the list is a click on the card: the expired one shows what its card shows.
        let items = strip.listMenu().items
        print("shots: the list of earlier results:\n" + zip(items, history.listRows()).map { item, row in
            "    \(row.isViewed ? "✓" : " ") \(row.isPinned ? "pin" : "   ") \(item.title)\(row.isExpired ? "   (grey)" : "")"
        }.joined(separator: "\n") + "\n    -\n" + items.suffix(2).map { "      " + $0.title }.joined(separator: "\n"))
        guard let expired = history.entries.firstIndex(where: \.isExpired) else { return }
        _ = items[expired].target?.perform(items[expired].action, with: items[expired])
        await pause(0.3)
        guard history.viewed === history.entries[expired], case .message("This result has expired") = tab.paneState().body else {
            throw Failure(description: "choosing the expired result in the list did not show it as its card does")
        }
        // The same list is in the Query menu.
        guard controller.earlierResultItems().map(\.title) == history.listRows().map(\.text) else { throw Failure(description: "Query > Earlier Results is not the list of the strip") }
        try await look("wide-expired-shown", width: 1280, viewed: expired)
        // Back in the wide window the strip has laid itself out again.
        guard strip.fit.shown.count >= wide.shown.count - 1 else { throw Failure(description: "the strip did not follow the window back to its width: \(strip.fit)") }
        // With few results there is nothing without a card, and the button has no number.
        history.view(nil)
        for entry in history.entries.dropFirst(2) { history.remove(entry) }
        await pause(0.3)
        guard strip.fit.hidden == 0, strip.listButtonForShots.title.isEmpty, !strip.listButtonForShots.isHidden, strip.cardsAreWhollyShownForShots else {
            throw Failure(description: "two earlier results: \(strip.fit), the button \(strip.listButtonForShots.title)")
        }
        try capture(controller.window, "m-result-list-few" + suffix, in: options)
        UserDefaults.standard.removeObject(forKey: WorkbenchSettings.Key.resultCacheMegabytes)
        model.closeTab(at: model.selectedIndex)
        model.select(0)
        controller.window.setContentSize(NSSize(width: 1280, height: 800))
    }

    /// Scene g: the Settings window, one picture per tab. Along the way: every pane shows the
    /// settings Workbench.SettingsPane gives it and no other, each setting once; the window is
    /// called what the tab in front is called and is as tall as its pane; the tab in front
    /// is in front again in a window made later.
    private static func settingsScene(_ options: Options, _ environment: WorkbenchEnvironment, suffix: String) async throws {
        let store: UserDefaults = ShotDefaults(file: nil)
        UserDefaults.standard.removeObject(forKey: "NSWindow Frame SettingsWindow")
        // Settings of the scene's own: the pictures show what a new copy of the app shows.
        let appSettings = AppSettings(store: store)
        // The models: one in use, one on its way.
        let library = MockModelLibrary()
        library.set(.ready, for: "abacus-4b")
        library.set(.downloading(received: 3_100_000_000, total: 7_400_000_000, isPaused: false), for: "slide-rule-12b")
        let ask = AskServices.mock(MockAssistant.demo(library: library), settings: AskSettings(store: store))
        if let setup = ask.setup { try await wait("the list of models") { setup.isLoaded } }
        func make() -> SettingsWindowController {
            SettingsWindowController(settings: appSettings, updater: { nil }, checkNow: {}, ask: ask, store: store)
        }
        let settings = make()
        guard settings.selectedPane == .general else { throw Failure(description: "the first time the Settings window does not open with General") }
        place(settings.window)
        // (Not `show()`, which brings the app to the front; the notification fills the controls in.)
        NotificationCenter.default.post(name: AppSettings.didChange, object: appSettings)
        guard let toolbar = settings.window.toolbar, toolbar.items.map(\.label) == SettingsPane.allCases.map(\.title),
              toolbar.items.allSatisfy({ $0.image != nil }) else {
            throw Failure(description: "the tabs of the Settings window are \(settings.window.toolbar?.items.map(\.label) ?? [])")
        }
        var heights: [SettingsPane: CGFloat] = [:]
        for pane in SettingsPane.allCases {
            settings.select(pane)
            await pause(0.6)
            guard settings.selectedPane == pane, settings.window.title == pane.title, toolbar.selectedItemIdentifier != nil else {
                throw Failure(description: "the tab \(pane.title) is not in front: the window is called \(settings.window.title)")
            }
            guard settings.keys(in: pane).sorted() == pane.keys.sorted() else {
                throw Failure(description: "the pane \(pane.title) has controls for \(settings.keys(in: pane).sorted()), not for \(pane.keys.sorted())")
            }
            guard SettingsPane.remembered(in: store) == pane else { throw Failure(description: "the tab \(pane.title) was not remembered") }
            heights[pane] = settings.window.frame.height
            // Nothing of a pane is cut off or left over: the window ends where the pane's last line does.
            guard let content = settings.window.contentView, content.frame.width >= SettingsWindowController.minimumWidth, settings.window.frame.height < 900 else {
                throw Failure(description: "the Settings window is \(settings.window.frame.size) with \(pane.title) in front")
            }
            try capture(settings.window, "g-settings-\(pane.rawValue)" + suffix, in: options)
        }
        guard Set(heights.values).count > 1, Set(SettingsPane.allCases.map { _ in settings.window.frame.width }).count == 1 else {
            throw Failure(description: "the Settings window does not follow its panes: \(heights)")
        }
        // The keyboard: Cmd-2 is the second tab, Cmd-Shift-] the next one, Cmd-Shift-[ the one before, round the end.
        func press(_ characters: String, shift: Bool = false) -> Bool {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shift ? [.command, .shift] : [.command], timestamp: 0,
                                               windowNumber: settings.window.windowNumber, context: nil, characters: characters,
                                               charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 0) else { return false }
            return settings.window.performKeyEquivalent(with: event)
        }
        guard press("2"), settings.selectedPane == .ask, press("}", shift: true), settings.selectedPane == .editor,
              press("{", shift: true), press("{", shift: true), press("{", shift: true), settings.selectedPane == .data,
              settings.window.title == SettingsPane.data.title, !press("9") else {
            throw Failure(description: "the keys do not go through the tabs of the Settings window: \(settings.selectedPane.title) is in front")
        }
        await pause(0.3)
        // A window made later opens with the tab that was in front, at that tab's height.
        let again = make()
        guard again.selectedPane == SettingsPane.allCases.last, again.window.title == again.selectedPane.title,
              again.window.frame.height == heights[again.selectedPane] else {
            throw Failure(description: "a later Settings window opens with \(again.selectedPane.title), \(again.window.frame.height) points tall")
        }
        again.window.close()
        settings.window.close()
    }

    /// The main window on a database file that this run generates, with the linked engine.
    private static func realScene(_ options: Options, _ environment: WorkbenchEnvironment, suffix: String) async throws {
        let wants: (String) -> Bool = { options.only.isEmpty || options.only.contains($0) }
        if wants("s") { try await sidebarScene(options, environment, suffix: suffix) }
        if wants("n") { try await nestedScene(options, environment, suffix: suffix) }
        if wants("r") { try await restorationScene(options, environment, suffix: suffix) }
        if wants("w") { try await emptySidebarScene(options, environment, suffix: suffix) }
        if wants("x") { try await resultsAreaScene(options, environment, suffix: suffix) }
        if wants("t") { try await summaryScene(options, environment, suffix: suffix) }
        if wants("p") { try await profileScene(options, environment, suffix: suffix) }
        guard wants("h") else { return }
        let file = options.database ?? options.home.appendingPathComponent("trips.duckdb")
        let controller = DatabaseWindowController(environment: environment, location: .file(file), readOnly: false, mode: .editor, neighbour: nil)
        place(controller.window, size: NSSize(width: 1280, height: 800))
        try await controller.start()
        let model = controller.model
        if let first = model.selectedTab { model.rename(first, to: "Set-up") }
        setText(controller, """
            CREATE TABLE IF NOT EXISTS trips AS
                SELECT i AS trip_id, 'rider_' || (i % 5000) AS rider,
                       ['Amsterdam', 'Utrecht', 'Rotterdam', 'Leiden'][1 + i % 4] AS city,
                       (random() * 40)::DECIMAL(8,2) AS fare,
                       TIMESTAMP '2024-01-01' + INTERVAL (i) MINUTE AS started_at,
                       i % 7 = 0 AS shared,
                       CASE WHEN i % 9 = 0 THEN NULL ELSE (i % 50) / 10.0 END AS rating,
                       {'lat': 52.37 + (i % 100) / 1000.0, 'lon': 4.89 + (i % 80) / 1000.0} AS start_point
                FROM range(200000) t(i);
            CREATE OR REPLACE VIEW busy_cities AS SELECT city, count(*) AS trips FROM trips GROUP BY ALL;
            CREATE SCHEMA IF NOT EXISTS staging;
            CREATE TABLE IF NOT EXISTS staging.riders AS SELECT DISTINCT rider, city FROM trips;
            """)
        try await runAndWait(controller, all: true)
        if let run = model.selectedTab?.runs.last, case .failed(let error) = run.outcome { throw Failure(description: "the set-up failed: \(error)") }
        await model.waitForCatalog()
        model.newTab(text: "SELECT trip_id, rider, city, fare, started_at, shared, rating, start_point\nFROM trips\nWHERE fare > 12.50\nORDER BY started_at;", title: "Trips")
        await pause(0.3)
        controller.sidebar.expand(path: [model.databaseName, "main", "trips"])
        try await runAndWait(controller)
        try await waitForRows(controller)
        controller.results.grid.scroll(toRow: 1_204)
        await pause(0.6)
        try capture(controller.window, "h-real-engine" + suffix, in: options)
        controller.results.showExecution(true)
        await pause(0.2)
        try capture(controller.window, "h-real-engine-execution" + suffix, in: options)
        // A live preview with a join, an aggregate and a filter: its own trace, estimates beside what came.
        setText(controller, "SELECT t.city, r.rider, count(*) AS trips, avg(t.fare) AS fare\nFROM trips t JOIN staging.riders r ON t.rider = r.rider AND t.city = r.city\nWHERE t.rating > 3 AND t.shared\nGROUP BY ALL\nORDER BY trips DESC;")
        await pause(1.5)
        controller.results.openExecutionDetails(ofRows: [1, 3])
        await pause(0.1)
        try capture(controller.window, "h-real-engine-execution-preview" + suffix, in: options)
        setText(controller, "INSERT INTO staging.riders\nSELECT rider, city FROM trips WHERE shared AND fare > 30\nEXCEPT SELECT rider, city FROM staging.riders;")
        await pause(1.2)
        await controller.model.selectedTab?.waitForEstimate()
        await pause(0.2)
        try capture(controller.window, "h-real-engine-execution-estimated" + suffix, in: options)
        controller.window.close()
        await controller.closing?.value
    }

    /// The execution of a statement as a picture, on DuckDB itself: a plan of two operators, a
    /// join with an aggregate over three tables, and a wide and deep plan (at its own size with
    /// an operator chosen in the list and details open, and fitted into the area).
    private static func profileScene(_ options: Options, _ environment: WorkbenchEnvironment, suffix: String) async throws {
        let controller = DatabaseWindowController(environment: environment, location: .file(options.home.appendingPathComponent("profile\(suffix).duckdb")), readOnly: false, mode: .editor, neighbour: nil)
        place(controller.window, size: NSSize(width: 1280, height: 860))
        try await controller.start()
        let model = controller.model
        if let first = model.selectedTab { model.rename(first, to: "Set-up") }
        setText(controller, """
            CREATE TABLE IF NOT EXISTS trips AS
                SELECT i AS trip_id, i % 40000 AS rider_id, i % 12 AS city_id, i % 5 AS vehicle_id,
                       (random() * 40)::DECIMAL(8,2) AS fare,
                       TIMESTAMP '2024-01-01' + INTERVAL (i) SECOND AS started_at,
                       CASE WHEN i % 9 = 0 THEN NULL ELSE (i % 50) / 10.0 END AS rating
                FROM range(3000000) t(i);
            CREATE TABLE IF NOT EXISTS riders AS SELECT i AS rider_id, 'rider_' || i AS name, i % 3 = 0 AS member FROM range(40000) t(i);
            CREATE TABLE IF NOT EXISTS cities AS SELECT i AS city_id, ['Amsterdam', 'Utrecht', 'Rotterdam', 'Leiden', 'Delft', 'Haarlem', 'Gouda', 'Breda', 'Zwolle', 'Arnhem', 'Assen', 'Venlo'][i + 1] AS city, i % 3 AS region_id FROM range(12) t(i);
            CREATE TABLE IF NOT EXISTS vehicles AS SELECT i AS vehicle_id, ['bike', 'e-bike', 'scooter', 'car', 'van'][i + 1] AS vehicle FROM range(5) t(i);
            CREATE TABLE IF NOT EXISTS refunds AS SELECT i * 37 AS trip_id, (random() * 10)::DECIMAL(8,2) AS amount FROM range(60000) t(i);
            """)
        try await runAndWait(controller, all: true)
        if let run = model.selectedTab?.runs.last, case .failed(let error) = run.outcome { throw Failure(description: "the set-up failed: \(error)") }
        await model.waitForCatalog()

        func run(_ title: String, _ text: String) async throws {
            model.newTab(text: text, title: title)
            await pause(0.3)
            try await runAndWait(controller)
            if let run = model.selectedTab?.runs.last, case .failed(let error) = run.outcome { throw Failure(description: "\(title) failed: \(error)") }
            try await waitForRows(controller)
            controller.results.showExecution(true)
            await pause(0.3)
        }

        try await run("Small", "SELECT count(*) AS trips, avg(fare) AS fare\nFROM trips;")
        try capture(controller.window, "p-profile-small" + suffix, in: options)

        try await run("Join", """
            SELECT c.city, r.member, count(*) AS trips, avg(t.fare) AS fare
            FROM trips t
            JOIN riders r ON t.rider_id = r.rider_id
            JOIN cities c ON t.city_id = c.city_id
            WHERE t.rating > 3 AND t.started_at >= TIMESTAMP '2024-01-10'
            GROUP BY ALL
            ORDER BY trips DESC;
            """)
        try capture(controller.window, "p-profile-join" + suffix, in: options)
        // The run of cheap operators under the root opened into its boxes, as a click on it does.
        controller.results.setExecutionRun(0, open: true)
        await pause(0.2)
        try capture(controller.window, "p-profile-join-run-open" + suffix, in: options)
        controller.results.setExecutionRun(0, open: false)
        // Two boxes opened, as a click on each does: the aggregate and the join under it.
        controller.results.openExecutionDetails(ofRows: [5, 7])
        await pause(0.2)
        try capture(controller.window, "p-profile-join-details" + suffix, in: options)

        try await run("Wide", """
            WITH paid AS (
                SELECT t.trip_id, t.rider_id, t.city_id, t.vehicle_id, t.fare - coalesce(f.amount, 0) AS paid
                FROM trips t LEFT JOIN refunds f ON t.trip_id = f.trip_id
                WHERE t.rating IS NOT NULL
            ), by_city AS (
                SELECT c.city AS name, 'city' AS level, sum(p.paid) AS paid, count(*) AS trips
                FROM paid p JOIN cities c ON p.city_id = c.city_id GROUP BY ALL
            ), by_vehicle AS (
                SELECT v.vehicle AS name, 'vehicle' AS level, sum(p.paid) AS paid, count(*) AS trips
                FROM paid p JOIN vehicles v ON p.vehicle_id = v.vehicle_id GROUP BY ALL
            ), by_member AS (
                SELECT CASE WHEN r.member THEN 'member' ELSE 'guest' END AS name, 'rider' AS level, sum(p.paid) AS paid, count(*) AS trips
                FROM paid p JOIN riders r ON p.rider_id = r.rider_id GROUP BY ALL
            ), everything AS (
                SELECT * FROM by_city UNION ALL SELECT * FROM by_vehicle UNION ALL SELECT * FROM by_member
            )
            SELECT level, name, paid, trips, rank() OVER (PARTITION BY level ORDER BY paid DESC) AS place
            FROM everything
            ORDER BY level, place;
            """)
        // As it opens: made smaller until its width fits, from the top, the root in the middle.
        try capture(controller.window, "p-profile-wide" + suffix, in: options)
        controller.results.zoomExecution(toFit: false)
        await pause(0.3)
        try capture(controller.window, "p-profile-wide-100" + suffix, in: options)
        // The slowest operator chosen in the list: its box is brought into view and marked.
        controller.results.selectRankedOperator(0)
        await pause(0.3)
        try capture(controller.window, "p-profile-wide-selected" + suffix, in: options)
        // One that is inside a closed run, chosen in the list: the run opens and the box is marked.
        controller.results.zoomExecution(toFit: true)
        if !controller.results.selectRankedOperatorInsideRun() { throw Failure(description: "the wide plan has no run of cheap operators") }
        await pause(0.3)
        try capture(controller.window, "p-profile-wide-run-member" + suffix, in: options)

        controller.window.close()
        await controller.closing?.value
    }

    /// Nested values in the grid, and the inspector on a struct, a list of structs and JSON.
    private static func nestedScene(_ options: Options, _ environment: WorkbenchEnvironment, suffix: String) async throws {
        let controller = DatabaseWindowController(environment: environment, location: .memory, readOnly: false, mode: .editor, neighbour: nil)
        place(controller.window, size: NSSize(width: 1480, height: 800))
        try await controller.start()
        if let first = controller.model.selectedTab { controller.model.rename(first, to: "Nested") }
        setText(controller, """
            SELECT i AS id, [i, i + 1, i + 2] AS short, range(i * 40) AS long,
                   {'name': 'Mallard ' || i, 'kg': 1.2 + i, 'tags': ['a', 'hello, world', ''], 'seen': TIMESTAMP '2026-11-16 10:00:00', 'note': NULL} AS duck,
                   [{'a': i, 'b': 'x'}, {'a': i + 1, 'b': NULL}] AS ls,
                   MAP {'k1': [1, 2, 3], 'k2': []} AS ml,
                   {'outer': {'inner': {'x': i, 'y': [1, 2]}}, 's': 'it''s "q" [b] {c}, d'} AS nested,
                   union_value(num := i) AS u,
                   CASE WHEN i % 3 = 0 THEN NULL ELSE [NULL, 'NULL', '12', 'plain'] END AS strs,
                   '{"a": [1, 2, {"b": null}], "c": "text"}'::JSON AS j
            FROM range(1, 60) t(i);
            """)
        try await runAndWait(controller)
        try await waitForRows(controller)
        controller.results.isExplorerWanted = false
        await pause(0.4)
        try capture(controller.window, "n-nested" + suffix, in: options)
        controller.results.grid.scroll(toRow: 0, column: 5)
        await pause(0.3)
        try capture(controller.window, "n-nested-right" + suffix, in: options)
        guard case .grid(let slot)? = controller.model.selectedTab?.paneState().body else { throw Failure(description: "no rows of nested values") }
        let handle = slot.current
        let structured = try await handle.page(offset: 0, count: 1, structured: true).structuredColumns
        guard structured.count == 8 else { throw Failure(description: "the page has structure for the columns \(structured)") }
        for (name, row) in [("duck", 2), ("nested", 0), ("long", 11), ("ml", 0), ("j", 0), ("ls", 4)] {
            guard let index = handle.columns.firstIndex(where: { $0.name == name }) else { continue }
            let inspector = CellInspectorViewController(column: handle.columns[index], columnIndex: index, row: row, value: try await handle.cell(row: row, column: index), isPartial: false, handle: handle)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = "Inspect Value"
            window.contentViewController = inspector
            place(window, size: inspector.preferredContentSize)
            await pause(0.3)
            try capture(window, "n-inspector-\(name)" + suffix, in: options)
            window.close()
        }
        controller.window.close()
        await controller.closing?.value
    }

    /// The sidebar with a database of one schema (no row for the schema) beside an attached one with two.
    private static func sidebarScene(_ options: Options, _ environment: WorkbenchEnvironment, suffix: String) async throws {
        let file = options.home.appendingPathComponent("harbour.duckdb")
        let controller = DatabaseWindowController(environment: environment, location: .file(file), readOnly: false, mode: .editor, neighbour: nil)
        place(controller.window, size: NSSize(width: 1100, height: 700))
        try await controller.start()
        let model = controller.model
        setText(controller, """
            CREATE TABLE IF NOT EXISTS crew AS SELECT i AS id, 'officer_' || i AS name, ['Command', 'Science', 'Operations'][1 + i % 3] AS division FROM range(900) t(i);
            CREATE TABLE IF NOT EXISTS missions AS SELECT i AS id, DATE '2364-01-01' + i::INTEGER AS stardate, i % 7 AS sector FROM range(4000) t(i);
            CREATE OR REPLACE VIEW senior_staff AS FROM crew WHERE id < 10;
            ATTACH ':memory:' AS holodeck;
            CREATE SCHEMA holodeck.programs;
            CREATE TABLE holodeck.programs.scenarios AS SELECT i AS id, 'program_' || i AS title FROM range(40) t(i);
            CREATE TABLE holodeck.main.sessions AS SELECT i AS id, i % 40 AS scenario FROM range(700) t(i);
            """)
        try await runAndWait(controller, all: true)
        if let run = model.selectedTab?.runs.last, case .failed(let error) = run.outcome { throw Failure(description: "the set-up failed: \(error)") }
        await model.waitForCatalog()
        setText(controller, "FROM crew;")
        await pause(0.8)
        controller.sidebar.expand(path: ["holodeck", "programs"])
        controller.sidebar.expand(path: ["holodeck", "main"])
        controller.sidebar.expand(path: [model.databaseName, "main", "crew"])
        await pause(0.4)
        try capture(controller.window, "s-sidebar-fold" + suffix, in: options)
        // What the sidebar says while the last session's attachments come back, and about one that did not.
        controller.sidebar.showRestore(.restoring, notices: [AttachmentNotice(attachment: PersistedAttachment(name: "sales", path: "/Users/someone/data/sales.duckdb", readOnly: false), reason: .fileNotFound)])
        await pause(0.3)
        try capture(controller.window, "s-sidebar-restore" + suffix, in: options)
        controller.window.close()
        await controller.closing?.value
        try? FileManager.default.removeItem(at: file)
    }

    /// Scene t: one click on a table or view shows its summary in the one transient tab.
    private static func summaryScene(_ options: Options, _ environment: WorkbenchEnvironment, suffix: String) async throws {
        let file = options.home.appendingPathComponent("harbour_summary.duckdb")
        try? FileManager.default.removeItem(at: file)
        let controller = DatabaseWindowController(environment: environment, location: .file(file), readOnly: false, mode: .editor, neighbour: nil)
        place(controller.window, size: NSSize(width: 1240, height: 860))
        try await controller.start()
        let model = controller.model, summary = model.summary, name = model.databaseName
        setText(controller, """
            CREATE TABLE crew AS SELECT i AS id, 'officer_' || i AS name, ['Command', 'Science', 'Operations', 'Medical'][1 + (i * 7 + i // 5) % 4] AS division,
                   {'deck': 1 + i % 42, 'room': 'R' || (100 + i % 60), 'shared': i % 3 = 0} AS quarters,
                   DATE '2340-01-01' + (i * 37 % 9000)::INTEGER AS born, CASE WHEN i % 5 = 0 THEN NULL ELSE round(2 + (i % 31) / 10.0, 1) END AS rating,
                   i % 11 <> 0 AS on_duty FROM range(900) t(i);
            COMMENT ON TABLE crew IS 'Everybody aboard, one row each. Kept by the first officer; quarters change with every refit.';
            COMMENT ON COLUMN crew.division IS 'Where they serve';
            COMMENT ON COLUMN crew.rating IS 'Last review, 2.0 to 5.0; NULL before the first one';
            CREATE TABLE missions AS SELECT i AS id, DATE '2364-01-01' + i::INTEGER AS stardate, i % 7 AS sector, (i * 7919 % 1000) / 10.0 AS risk FROM range(400000) t(i);
            CREATE VIEW senior_staff AS SELECT id, name, division, rating FROM crew WHERE rating >= 4.5 ORDER BY rating DESC, id;
            CREATE VIEW long_range_scan AS SELECT sector, count(*) AS echoes FROM missions, range(2000000) GROUP BY ALL;
            ATTACH ':memory:' AS holodeck;
            CREATE SCHEMA holodeck.programs;
            CREATE TABLE holodeck.programs.scenarios AS SELECT i AS id, 'program_' || i AS title, ['Adventure', 'Training', 'History'][1 + i % 3] AS genre, 10 + i * 13 % 170 AS minutes FROM range(40) t(i);
            """)
        try await runAndWait(controller, all: true)
        if let run = model.selectedTab?.runs.last, case .failed(let error) = run.outcome { throw Failure(description: "the set-up failed: \(error)") }
        await model.waitForCatalog()
        let mine = "-- my own query, which the summary leaves alone\nFROM crew WHERE division = 'Science';"
        setText(controller, mine)
        await pause(0.8)
        let entriesBefore = model.tabs[0].history.entries.count
        controller.sidebar.expand(path: ["holodeck", "programs"])
        func click(_ path: [String]) {
            controller.sidebar.select(path: path)
            controller.sidebar(controller.sidebar, summarize: path, section: nil, debounced: false)
        }
        func loaded(_ what: String) async throws {
            await summary.waitUntilLoaded()
            if summary.profileState == .ready { try await wait("the profile of \(what)") { summary.statistics.phase == .complete } }
            await pause(0.4)
        }

        // A table with a comment and a struct column.
        click([name, "main", "crew"])
        try await loaded("crew")
        guard model.isSummarySelected, model.tabs.count == 1, summary.rowsState == .ready, summary.rowCount == .exact(900), summary.comment != nil, summary.definitionIsDuckDBs,
              !controller.resultsAreaIsShown, model.selectedTab?.text == mine else {
            throw Failure(description: "the summary of crew: rows \(summary.rowsState), count \(summary.rowCount), comment \(String(describing: summary.comment)), area \(controller.resultsAreaIsShown)")
        }
        print("shots: crew is profiled on \(summary.profileBasis); the statistics took \(summary.statistics.stageSeconds.map { String(format: "%.3f", $0) }) s")
        try capture(controller.window, "t-summary-table" + suffix, in: options)
        controller.queryArea.summary.reveal(.definition)
        await pause(0.2)
        try capture(controller.window, "t-summary-table-definition" + suffix, in: options)

        // A large table: its profile is of a sample, and says so.
        click([name, "main", "missions"])
        try await loaded("missions")
        guard summary.rowCount == .exact(400_000), summary.profileBasis.hasPrefix("sample of 100,000") else { throw Failure(description: "the summary of missions: \(summary.rowCount), \(summary.profileBasis)") }
        try capture(controller.window, "t-summary-sample" + suffix, in: options)

        // A view: the definition is open.
        click([name, "main", "senior_staff"])
        try await loaded("senior_staff")
        guard summary.definition?.hasPrefix("CREATE VIEW") == true, summary.target?.kind == .view, model.tabs.count == 1 else { throw Failure(description: "the summary of the view: \(String(describing: summary.definition))") }
        try capture(controller.window, "t-summary-view" + suffix, in: options)

        // A table of an attached database.
        click(["holodeck", "programs", "scenarios"])
        try await loaded("scenarios")
        guard summary.rowCount == .exact(40), summary.profileBasis == "all 40 rows" else { throw Failure(description: "the summary of the attached table: \(summary.rowCount), \(summary.profileBasis)") }
        try capture(controller.window, "t-summary-attached" + suffix, in: options)

        // A view that takes long: its parts while they are read, and what is said when the time is up.
        click([name, "main", "long_range_scan"])
        try await wait("the definition of the slow view") { summary.definitionState == .ready }
        guard summary.rowsState == .loading else { throw Failure(description: "the slow view was not being read: \(summary.rowsState)") }
        try capture(controller.window, "t-summary-loading" + suffix, in: options)
        await summary.waitUntilLoaded()
        guard case .notPreviewed = summary.rowsState else { throw Failure(description: "the slow view: \(summary.rowsState)") }
        await pause(0.2)
        try capture(controller.window, "t-summary-not-previewed" + suffix, in: options)

        // Back to the query tab: the editor is as it was. Then the summary again, kept as a query tab.
        model.select(0)
        await pause(0.3)
        guard controller.queryArea.editor?.text == mine, !model.isSummarySelected, model.summaryTab != nil else { throw Failure(description: "the editor did not come back as it was") }
        click([name, "main", "crew"])
        try await loaded("crew")
        controller.tableSummaryKeep(controller.queryArea.summary)
        guard let kept = model.selectedTab, model.summaryTab == nil, model.tabs.count == 2, kept.text == "FROM crew;" else { throw Failure(description: "Keep did not make a query tab") }
        await kept.waitForShowing()
        try await wait("the rows of the kept tab") { kept.previewSlot != nil || !kept.runs.isEmpty }
        try await waitForRows(controller)
        guard controller.resultsAreaIsShown, model.tabs[0].text == mine, model.tabs[0].history.entries.count == entriesBefore else { throw Failure(description: "the kept tab did not show its rows") }
        try capture(controller.window, "t-summary-kept" + suffix, in: options)
        controller.window.close()
        await controller.closing?.value
        try? FileManager.default.removeItem(at: file)
    }

    /// Scene w: a new Scratch window has no sidebar; the first table
    /// brings it; shown or hidden by hand it stays; and a window that comes back is laid out
    /// (sidebar, dividers) before it is shown.
    private static func emptySidebarScene(_ options: Options, _ environment: WorkbenchEnvironment, suffix: String) async throws {
        func sidebarToggle(_ controller: DatabaseWindowController) { (controller.window.contentViewController as? NSSplitViewController)?.toggleSidebar(nil) }
        let state = WindowState(database: DatabaseReference(kind: .memory, scratchNumber: 1), workspace: SessionSnapshot.scratchKey())
        var controller = DatabaseWindowController(environment: environment, location: .memory, readOnly: false, mode: .editor, neighbour: nil, state: state)
        // Before the window is put up and before the run loop has turned once: its final layout.
        guard controller.chromeState.sidebarCollapsed, controller.sidebarRule == SidebarVisibility() else { throw Failure(description: "a new Scratch window has a sidebar before it is shown") }
        place(controller.window, size: NSSize(width: 1280, height: 780))
        try await controller.start()
        await controller.model.waitForCatalog()
        setText(controller, "SELECT 42 AS answer;")
        await pause(0.8)
        guard controller.chromeState.sidebarCollapsed, controller.model.catalogIsKnown else { throw Failure(description: "an empty Scratch window shows its sidebar") }
        try capture(controller.window, "w-sidebar-empty" + suffix, in: options)
        setText(controller, "CREATE TABLE ducks AS SELECT range AS id, 'duck_' || range AS name FROM range(42);")
        try await runAndWait(controller)
        await controller.model.waitForCatalog()
        try await wait("the sidebar to come") { !controller.chromeState.sidebarCollapsed }
        await pause(0.6)
        guard controller.sidebar.view.frame.width >= 190, !controller.sidebarRule.userDecided, controller.windowState.sidebarUserDecided == false else {
            throw Failure(description: "the sidebar after the first table: \(controller.sidebar.view.frame.width) pt, \(controller.sidebarRule)")
        }
        try capture(controller.window, "w-sidebar-first-table" + suffix, in: options)
        try await emptyResultScene(controller, options, suffix: suffix)
        try await sidebarActionsScene(controller, options, suffix: suffix)
        // Empty again: it goes by itself, because it came by itself.
        setText(controller, "DROP TABLE ducks;")
        try await runAndWait(controller)
        await controller.model.waitForCatalog()
        try await wait("the sidebar to go") { controller.chromeState.sidebarCollapsed }
        await pause(0.5)
        // Shown by hand: it stays over an empty catalog, through a table that comes and goes.
        sidebarToggle(controller)
        try await wait("the sidebar to be shown by hand", timeout: 5) { !controller.chromeState.sidebarCollapsed }
        await pause(0.5)
        guard !controller.chromeState.sidebarCollapsed, controller.sidebarRule.userDecided else { throw Failure(description: "the toggle did not show the sidebar: \(controller.sidebarRule)") }
        try capture(controller.window, "w-sidebar-shown-by-hand" + suffix, in: options)
        setText(controller, "CREATE TABLE geese (id INTEGER);")
        try await runAndWait(controller)
        setText(controller, "DROP TABLE geese;")
        try await runAndWait(controller)
        await controller.model.waitForCatalog()
        await pause(0.5)
        guard !controller.chromeState.sidebarCollapsed else { throw Failure(description: "a sidebar that was shown by hand went by itself") }
        // Hidden by hand: a table does not bring it.
        sidebarToggle(controller)
        try await wait("the sidebar to be hidden by hand", timeout: 5) { controller.chromeState.sidebarCollapsed }
        await pause(0.5)
        setText(controller, "CREATE TABLE swans (id INTEGER);")
        try await runAndWait(controller)
        await controller.model.waitForCatalog()
        await pause(0.5)
        var kept = controller.windowState
        guard controller.chromeState.sidebarCollapsed, kept.sidebarCollapsed == true, kept.sidebarUserDecided == true else { throw Failure(description: "a sidebar that was hidden by hand came by itself") }
        controller.closeChoice = .discard
        controller.confirmClose()
        await controller.closing?.value

        // A window that comes back: as it was left, and laid out before it is shown.
        kept.sidebarCollapsed = nil
        kept.sidebarWidth = 312
        kept.editorHeight = 188
        kept.frame = nil
        controller = DatabaseWindowController(environment: environment, location: .memory, readOnly: false, mode: .editor, neighbour: nil, state: kept, restoring: true)
        // (Its tab has produced no result, so the window is its editor alone, at full height: the
        // editor's height of the last session is kept beside it, for the state that is written
        // and for the moment a result brings the results area.)
        func layout() -> (collapsed: Bool, sidebar: CGFloat, results: Bool, editor: CGFloat, kept: Double?) {
            (controller.chromeState.sidebarCollapsed, controller.sidebar.view.frame.width, controller.resultsAreaIsShown, controller.queryArea.view.frame.height, controller.windowState.editorHeight)
        }
        func isAsLeft(_ now: (collapsed: Bool, sidebar: CGFloat, results: Bool, editor: CGFloat, kept: Double?)) -> Bool {
            !now.collapsed && abs(now.sidebar - 312) <= 1 && !now.results && abs((now.kept ?? 0) - 188) <= 1
        }
        let before = layout()
        print("shots: a window that comes back, before it is shown: sidebar \(before.collapsed ? "hidden" : "\(before.sidebar) pt"), results area \(before.results ? "shown" : "not there"), editor \(before.editor) pt (kept: \(before.kept ?? -1) pt)")
        guard isAsLeft(before) else { throw Failure(description: "a window that comes back is not laid out before it is shown: \(before)") }
        place(controller.window)
        await controller.startRestored()
        await controller.model.waitForCatalog()
        await pause(0.6)
        let after = layout()
        guard isAsLeft(after), abs(after.editor - before.editor) <= 1 else { throw Failure(description: "a window that came back moved its dividers after it was shown: \(after) instead of \(before)") }
        // The first result brings the results area, and the editor is as high as it was left.
        setText(controller, "SELECT 42 AS answer;")
        try await runAndWait(controller)
        try await waitForRows(controller)
        try await wait("the results area of the window that came back", timeout: 5) { controller.resultsAreaIsShown }
        await pause(0.4)
        let withResult = layout()
        print("shots: the same window with its first result: editor \(withResult.editor) pt")
        guard withResult.results, abs(withResult.editor - 188) <= 1, abs(withResult.sidebar - 312) <= 1, abs((withResult.kept ?? 0) - 188) <= 1 else {
            throw Failure(description: "the editor of a window that came back is not as high as it was left once a result is there: \(withResult)") }
        try capture(controller.window, "w-restored-first-result" + suffix, in: options)
        controller.closeChoice = .discard
        controller.confirmClose()
        await controller.closing?.value
    }

    /// Scene x: a query tab is its editor alone until something has produced a result.
    private static func resultsAreaScene(_ options: Options, _ environment: WorkbenchEnvironment, suffix: String) async throws {
        let home = options.home.appendingPathComponent("area" + suffix)
        try? FileManager.default.removeItem(at: home)
        var environment = environment
        let store = SessionStore(directory: home.appendingPathComponent("Session"))
        store.load()
        let tabs = TabStore(directory: home.appendingPathComponent("Tabs"))
        tabs.backing = store
        environment.tabStore = tabs
        environment.sessionStore = store
        let state = WindowState(database: DatabaseReference(kind: .memory, scratchNumber: 1), workspace: SessionSnapshot.scratchKey())
        var controller = DatabaseWindowController(environment: environment, location: .memory, readOnly: false, mode: .editor, neighbour: nil, state: state)
        guard !controller.resultsAreaIsShown else { throw Failure(description: "a new window has a results area before it is shown") }
        place(controller.window, size: NSSize(width: 1180, height: 760))
        try await controller.start()
        await controller.model.waitForCatalog()
        let model = controller.model
        func editorHeight() -> CGFloat { controller.editorPane.view.frame.height }
        let whole = editorHeight()
        try capture(controller.window, "x-new-window" + suffix, in: options)

        // Typing a query that is wrong so far: the editor says so by the statement; nothing below.
        setText(controller, "SELECT range AS id, range * 2 AS twice\nFROM range(10)\nWHERE idd > 3;")
        await pause(1.6)
        guard !controller.resultsAreaIsShown, editorHeight() == whole, model.selectedTab?.resultsArea.isShown == false else { throw Failure(description: "an error while typing opened the results area") }
        try capture(controller.window, "x-typing-error" + suffix, in: options)

        // A statement that is not previewed: the editor's note line; nothing below.
        setText(controller, "CREATE TABLE ducks AS SELECT range AS id, 'duck_' || range AS name FROM range(42);")
        await pause(0.8)
        guard !controller.resultsAreaIsShown else { throw Failure(description: "a statement that is not previewed opened the results area") }

        // A run that fails before there ever was a result: marked in the editor, nothing below.
        setText(controller, "SELECT *\nFROM no_such_table;")
        try await runAndWait(controller)
        await pause(0.4)
        guard !controller.resultsAreaIsShown, editorHeight() == whole else { throw Failure(description: "the error of a run opened the results area") }
        try capture(controller.window, "x-run-error-no-area" + suffix, in: options)

        // A run in flight before any result: the slim strip with Cancel, at the editor's bottom edge.
        setText(controller, "SELECT count(*) AS n FROM range(40000000000) t(i) WHERE i % 7 = 3;")
        await pause(0.1)
        controller.runStatement(nil)
        await pause(1.6)
        let strip = controller.editorPane.progressStrip
        guard strip.isShown, !controller.resultsAreaIsShown, model.selectedTab?.isRunning == true else { throw Failure(description: "a run in flight: strip \(strip.isShown), area \(controller.resultsAreaIsShown)") }
        try capture(controller.window, "x-run-in-flight" + suffix, in: options)
        controller.cancelRun(nil)
        await model.selectedTab?.waitForRun()
        await pause(0.3)
        guard !strip.isShown, !controller.resultsAreaIsShown else { throw Failure(description: "a cancelled run left the strip \(strip.isShown) or opened the area \(controller.resultsAreaIsShown)") }

        // The first preview that has rows: the area opens, the editor keeps its top and the cursor's line is on screen.
        setText(controller, "SELECT range AS id, range * 2 AS twice\nFROM range(10)\nWHERE id > 3;")
        try await wait("the results area to open") { controller.resultsAreaIsShown && model.selectedTab?.previewSlot != nil }
        await pause(0.7)
        try await waitForRows(controller)
        guard abs(editorHeight() - (whole * 0.36).rounded()) <= 2 || editorHeight() == 150 else {
            throw Failure(description: "the results area after the first preview: editor \(editorHeight()) of \(whole) pt")
        }
        let open = editorHeight()
        try capture(controller.window, "x-first-preview" + suffix, in: options)

        // A preview that fails now: the rows stay, dimmed; the error is in the editor only.
        setText(controller, "SELECT range AS id, range * 2 AS twice\nFROM range(10)\nWHERE idd > 3;")
        await pause(1.6)
        guard controller.resultsAreaIsShown, model.selectedTab?.paneState().banner == nil else { throw Failure(description: "a failing preview under an open area") }
        try capture(controller.window, "x-preview-error-with-area" + suffix, in: options)
        // A run that fails with the area open: the panel, with the message once.
        setText(controller, "SELECT *\nFROM no_such_table;")
        try await runAndWait(controller)
        await pause(0.4)
        try capture(controller.window, "x-run-error-with-area" + suffix, in: options)

        // Another tab has none; back at the first one it is there again, as high as it was.
        model.newTab()
        await pause(0.3)
        guard !controller.resultsAreaIsShown else { throw Failure(description: "a new tab has a results area") }
        model.select(0)
        await pause(0.3)
        guard controller.resultsAreaIsShown, abs(editorHeight() - open) <= 1 else { throw Failure(description: "back at the first tab the editor is \(editorHeight()) pt instead of \(open)") }
        // Clear Results with nothing kept: the editor alone again; ⌘I does nothing meanwhile.
        model.selectedTab?.clearResults(includingPinned: true)
        await pause(0.5)
        let wanted = controller.results.isExplorerWanted
        controller.toggleColumnExplorer(nil)
        guard !controller.resultsAreaIsShown, controller.results.isExplorerWanted == wanted else { throw Failure(description: "after Clear Results: area \(controller.resultsAreaIsShown)") }
        // With a result again, the window is closed and comes back: the first tab with its area
        // at its height, the second without, before the window is shown.
        setText(controller, "SELECT 42 AS answer;")
        try await wait("the results area to open again") { controller.resultsAreaIsShown }
        await pause(0.6)
        controller.rememberForFlush()
        let kept = controller.windowState
        controller.closeChoice = .keep
        controller.confirmClose()
        await controller.closing?.value
        controller = DatabaseWindowController(environment: environment, location: .memory, readOnly: false, mode: .editor, neighbour: nil, state: kept, restoring: true)
        guard controller.resultsAreaIsShown, abs(controller.editorPane.view.frame.height - open) <= 1 else {
            throw Failure(description: "a window that comes back: results area \(controller.resultsAreaIsShown), editor \(controller.editorPane.view.frame.height) pt instead of \(open)")
        }
        place(controller.window)
        controller.model.select(1)
        guard !controller.resultsAreaIsShown else { throw Failure(description: "the tab without results came back with an area") }
        controller.closeChoice = .discard
        controller.confirmClose()
        await controller.closing?.value
    }

    /// The sidebar's Summarize and Preview Data show what they open, without a key pressed.
    private static func sidebarActionsScene(_ controller: DatabaseWindowController, _ options: Options, suffix: String) async throws {
        let model = controller.model
        // What a tab with SUMMARIZE in it did by itself, as the sidebar left it before: the live preview's word.
        model.newTab(text: "SUMMARIZE ducks;", title: "Summary of ducks")
        await pause(1.5)
        if let tab = model.selectedTab {
            print("shots: SUMMARIZE left to the live preview: \(tab.previewSlot.map { "\($0.base.rowCount) rows" } ?? "no rows"), note \(tab.previewNote), results area \(controller.resultsAreaIsShown)")
        }
        model.closeTab(at: model.selectedIndex)
        // Summarize: run at once.
        controller.sidebar(controller.sidebar, openQuery: "SUMMARIZE ducks;", title: "Summary of ducks", showing: .run)
        guard let summary = model.selectedTab else { return }
        await summary.waitForShowing()
        try await waitForRows(controller)
        await pause(0.4)
        guard case .grid(let slot) = summary.paneState().body, slot.base.rowCount == 2, summary.paneState().source == .run, controller.resultsAreaIsShown,
              summary.history.entries.count == 1, controller.queryArea.editor?.gutterRunMarks.allSatisfy(\.isDone) == true else {
            throw Failure(description: "Summarize did not show its summary: \(summary.paneState().status), area \(controller.resultsAreaIsShown), marks \(String(describing: controller.queryArea.editor?.gutterRunMarks))")
        }
        try capture(controller.window, "w-summarize" + suffix, in: options)
        model.closeTab(at: model.selectedIndex)
        // Preview Data: the rows by the live preview, at once.
        controller.sidebar(controller.sidebar, openQuery: "FROM ducks;", title: "ducks", showing: .preview(orRunAfter: 1.2))
        guard let preview = model.selectedTab else { return }
        await preview.waitForShowing()
        try await wait("the rows of Preview Data") { preview.previewSlot != nil || !preview.runs.isEmpty }
        await pause(0.3)
        guard case .grid(let rows) = preview.paneState().body, rows.base.rowCount == 42, controller.resultsAreaIsShown else { throw Failure(description: "Preview Data did not show rows: \(preview.paneState().status)") }
        print("shots: Preview Data showed its rows by \(preview.paneState().source == .preview ? "the live preview" : "a run")")
        model.closeTab(at: model.selectedIndex)
        model.select(0)
        await pause(0.3)
    }

    /// A result without rows: its column names and one calm line, no Column Explorer and no
    /// statistics; the explorer is back, as it was wanted, with the next result that has rows.
    private static func emptyResultScene(_ controller: DatabaseWindowController, _ options: Options, suffix: String) async throws {
        let results = controller.results, statistics = results.explorer.model
        guard let tab = controller.model.selectedTab else { return }
        setText(controller, "SELECT id, name, id % 7 AS flock FROM ducks WHERE id > 20;")
        try await runAndWait(controller)
        try await waitForRows(controller)
        try await wait("the statistics of a result with rows") { statistics.phase == .complete }
        guard results.isExplorerVisible else { throw Failure(description: "no Column Explorer beside a result with rows") }
        // (Without the last column, which takes what is left of the width.)
        func columnWidths() -> [CGFloat] { Array(results.grid.columnWidths.dropLast()) }
        // Shown and hidden many times in one turn of the run loop, and while the window's width
        // changes (the sidebar sliding): the split view beside the grid takes it.
        for _ in 0..<25 { controller.toggleColumnExplorer(nil) }
        controller.window.setContentSize(NSSize(width: 1100, height: 780))
        for _ in 0..<26 { controller.toggleColumnExplorer(nil) }
        await pause(0.05)
        controller.window.setContentSize(NSSize(width: 1280, height: 780))
        controller.toggleColumnExplorer(nil)
        await pause(0.4)
        guard results.isExplorerVisible, results.isExplorerWanted else { throw Failure(description: "the Column Explorer after being toggled many times: \(results.isExplorerVisible), wanted \(results.isExplorerWanted)") }
        let widths = columnWidths()
        setText(controller, "SELECT id, name, id % 7 AS flock FROM ducks WHERE id < 0;")
        try await runAndWait(controller)
        await pause(0.6)
        guard !results.isExplorerVisible, results.isExplorerWanted, statistics.cards.isEmpty, statistics.phase == .idle, statistics.stageSeconds.isEmpty else {
            throw Failure(description: "a result without rows: explorer \(results.isExplorerVisible), wanted \(results.isExplorerWanted), \(statistics.cards.count) cards, \(statistics.phase)")
        }
        try capture(controller.window, "w-empty-result" + suffix, in: options)
        // ⌘I beside it changes what is wanted, and nothing on screen.
        controller.toggleColumnExplorer(nil)
        guard !results.isExplorerWanted, !results.isExplorerVisible else { throw Failure(description: "the toggle beside an empty result") }
        controller.toggleColumnExplorer(nil)
        guard results.isExplorerWanted, !results.isExplorerVisible else { throw Failure(description: "the toggle beside an empty result, back") }
        // Back to the result with rows (the strip of results), and to the empty one again: the
        // explorer comes and goes, and the grid's columns stay as wide as they were.
        guard let withRows = tab.history.entries.first(where: { $0.sql.contains("id > 20") }) else { throw Failure(description: "the result with rows is not in the strip: \(tab.history.entries.map(\.sql))") }
        let emptyWidths = columnWidths()
        tab.history.view(withRows)
        try await waitForRows(controller)
        await pause(0.4)
        guard results.isExplorerVisible, columnWidths() == widths else {
            throw Failure(description: "back at the result with rows: explorer \(results.isExplorerVisible), columns \(columnWidths()) instead of \(widths)")
        }
        tab.history.view(nil)
        await pause(0.4)
        guard !results.isExplorerVisible, columnWidths() == emptyWidths else { throw Failure(description: "at the empty result again: explorer \(results.isExplorerVisible), columns \(columnWidths()) instead of \(emptyWidths)") }
        // A statement that only says something has no explorer beside it either.
        setText(controller, "CREATE OR REPLACE VIEW flocks AS SELECT id % 7 AS flock, count(*) AS ducks FROM ducks GROUP BY ALL;")
        try await runAndWait(controller)
        await pause(0.3)
        guard !results.isExplorerVisible else { throw Failure(description: "an explorer beside a message") }
        setText(controller, "DROP VIEW flocks;")
        try await runAndWait(controller)
    }

    // MARK: measurements

    /// Timings of the grid (a page read, a jump to rows that are not cached until they are
    /// drawn) and of the statistics, printed as text.
    private static func measure(_ options: Options) async throws {
        let appSettings = AppSettings(store: .standard)
        let environment = try environment(options, appSettings: appSettings)
        (environment.engine as? MockEngine)?.latency = 0
        let controller = DatabaseWindowController(environment: environment, location: .memory, readOnly: false, mode: .editor, neighbour: nil)
        place(controller.window, size: NSSize(width: 1280, height: 800))
        try await controller.start()
        let grid = controller.results.grid

        func scrollTimings(_ label: String, rows: Int) async throws {
            try await waitForRows(controller)
            guard let cache = grid.cache else { return }
            var total: [Double] = [], draw: [Double] = []
            var position = 0
            for step in 1...40 {
                position = (position + 24_571 * step) % max(1, rows - 100)
                let began = Date()
                grid.scroll(toRow: position)
                let target = position
                try await wait("rows at \(position)") { cache.isLoaded(row: target) && cache.isLoaded(row: min(rows - 1, target + 40)) }
                let drawBegan = Date()
                controller.window.displayIfNeeded()
                CATransaction.flush()
                draw.append(Date().timeIntervalSince(drawBegan) * 1000)
                total.append(Date().timeIntervalSince(began) * 1000)
            }
            func summary(_ values: [Double]) -> String {
                let sorted = values.sorted()
                guard !sorted.isEmpty else { return "nothing measured" }
                return String(format: "median %.1f ms, p95 %.1f ms, max %.1f ms", sorted[sorted.count / 2], sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))], sorted.last ?? 0)
            }
            let fetch = cache.fetchSeconds.map { $0 * 1000 }
            print("measure: \(label): \(Words.count(cache.rowCount)) rows x \(cache.columnCount) columns, pages of \(cache.pageSize) rows")
            print("measure:   page read: \(summary(fetch)) (\(fetch.count) pages)")
            print("measure:   jump to uncached rows until loaded and drawn: \(summary(total))")
            print("measure:   drawing the visible cells: \(summary(draw))")
        }

        if options.mock {
            setText(controller, "SELECT * FROM orders;")
            try await runAndWait(controller)
            try await scrollTimings("mock, latency 0", rows: 1_000_000)
            let statistics = controller.results.explorer.model
            try await wait("the statistics") { statistics.phase == .complete }
            print("measure: statistics on the mock (1,000,000 x 30): stages after " + statistics.stageSeconds.map { String(format: "%.0f ms", $0 * 1000) }.joined(separator: ", "))
        } else {
            let wide = (1..<300).map { "i * \($0) AS c\($0)" }.joined(separator: ", ")
            setText(controller, "SELECT i, \(wide) FROM range(1000000) t(i);")
            var began = Date()
            try await runAndWait(controller)
            print(String(format: "measure: real engine, 1,000,000 x 300 run into the result store in %.1f s", Date().timeIntervalSince(began)))
            try await scrollTimings("real engine, 300 columns", rows: 1_000_000)
            setText(controller, "SELECT i AS id, 'customer_' || (i % 50000) AS customer, i % 97 AS a, i * 1.5 AS b, DATE '2024-01-01' + (i % 365)::INTEGER AS day, "
                + (1...25).map { "(i * \($0)) % 1000 AS n\($0)" }.joined(separator: ", ") + " FROM range(1000000) t(i);")
            began = Date()
            try await runAndWait(controller)
            print(String(format: "measure: real engine, 1,000,000 x 30 run into the result store in %.1f s", Date().timeIntervalSince(began)))
            try await scrollTimings("real engine, 30 columns", rows: 1_000_000)
        }
        controller.window.close()
        await controller.closing?.value
    }
}
