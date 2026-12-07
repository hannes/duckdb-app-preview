// A developer's tool, not part of the app as people use it: `DuckDB --editor-demo` opens one
// window with only the SQL editor and, below it, the stream of preview states it reports.
//
//   DuckDB --editor-demo                 against the mock engine (canned tables and results)
//   DuckDB --editor-demo --real          against DuckDB in memory, with a few tables
//   DuckDB --editor-demo --snapshots DIR draws the editor into PNG files in DIR without
//                                        showing a window (light and dark), then exits
//   DuckDB --editor-demo --measure       prints how long colouring, completion and the
//                                        preview loop take, checks the colouring, then exits
//   (--real combines with both.)
//
// The real engine of the demo keeps everything (extensions, home, results) in a temporary
// directory that is removed at the end: `~/.duckdb` is not touched.
import AppKit
import DuckDBEngine
import DuckDBEngineMock
import LauncherCore
import Workbench

@MainActor
enum EditorDemo {
    nonisolated static let argument = "--editor-demo"

    static let script = """
        -- Revenue per country: the statement under the cursor is previewed as you type.
        SELECT c.country, count(*) AS orders, sum(o.order_total) AS revenue
        FROM customers c
        JOIN sales.orders o USING (customer_id)
        WHERE o.ordered_at >= DATE '2024-01-01' AND c.is_active
        GROUP BY ALL
        ORDER BY revenue DESC
        LIMIT 25;

        /* A mistake: there is no such table. */
        SELECT customer_name, upper(country) FROM nope WHERE lifetime_value > 1000.50;

        CREATE TABLE top_customers AS
            SELECT * FROM customers WHERE lifetime_value > 10_000;

        SELECT 'it''s a string', 42, 3.14e2, [1, 2, 3], {'a': NULL};

        -- Parts of a query can be previewed alone: rest the pointer on a CTE's name.
        WITH big_spenders AS (
            SELECT customer_id, customer_name, lifetime_value
            FROM customers
            WHERE lifetime_value > 5000
        ), recent AS (
            SELECT customer_id, count(*) AS orders
            FROM sales.orders
            WHERE ordered_at >= DATE '2024-06-01'
            GROUP BY ALL
        )
        SELECT b.customer_name, r.orders
        FROM big_spenders b JOIN recent r USING (customer_id)
        WHERE r.orders > (SELECT avg(orders) FROM recent);
        """

    static func run(_ arguments: [String]) -> Never {
        let real = arguments.contains("--real")
        // (Line by line also into a file or a pipe: what was printed before a crash is there.)
        setvbuf(stdout, nil, _IOLBF, 0)
        let application = NSApplication.shared
        var headless: (() async -> Void)?
        if let index = arguments.firstIndex(of: "--snapshots"), index + 1 < arguments.count {
            let directory = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
            headless = { await EditorDemoSnapshots.run(into: directory, real: real) }
        } else if arguments.contains("--measure") {
            headless = { await EditorDemoMeasurements.run(real: real) }
        }
        if let headless {
            // No window is shown, no Dock icon, no menu bar. And a mistake in a check ends
            // the run with a line on stderr and status 70: no crash report, and so no
            // "quit unexpectedly" in front of whoever sits at this Mac.
            EditorDemoCrashGuard.install()
            if arguments.contains("--trap") { let none: Int? = Int("x"); print(none!) }      // (the guard's own check)
            application.setActivationPolicy(.prohibited)
            Task { @MainActor in
                await headless()
                exit(0)
            }
            application.run()
            exit(0)
        }
        let delegate = EditorDemoApp(real: real)
        application.delegate = delegate
        application.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { application.run() }
        exit(0)
    }

    /// An engine for the demo: the mock, or DuckDB in memory inside a scratch directory.
    /// (See `EditorDemoCrashGuard` below for what happens when a headless run goes wrong.)
    struct Backend {
        let engine: Engine
        let instance: Instance
        let session: Session
        let scratch: URL?

        static func make(real: Bool) async throws -> Backend {
            guard real else {
                let engine = MockEngine()
                let instance = try await engine.open(.memory, options: InstanceOptions())
                return Backend(engine: engine, instance: instance, session: try instance.newSession(), scratch: nil)
            }
            let scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("duckdb-editor-demo-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: scratch.appendingPathComponent("home"), withIntermediateDirectories: true)
            let engine = try LocalEngine(configuration: .init(resultStoreDirectory: scratch.appendingPathComponent("results")))
            let options = InstanceOptions(autoinstallExtensions: false, autoloadExtensions: true, extensionDirectory: scratch.appendingPathComponent("extensions"),
                                          settings: ["home_directory": scratch.appendingPathComponent("home").path,
                                                     "secret_directory": scratch.appendingPathComponent("home/secrets").path])
            let instance = try await engine.open(.memory, options: options)
            let session = try instance.newSession()
            for sql in [
                "CREATE TABLE customers AS SELECT range AS customer_id, 'Customer ' || range AS customer_name, ['NL', 'DE', 'US', 'FR', 'JP', 'BR'][range % 6 + 1] AS country, DATE '2015-01-01' + CAST(range % 3000 AS INTEGER) AS signup_date, CAST(range * 12.5 AS DECIMAL(12,2)) AS lifetime_value, range % 4 <> 0 AS is_active FROM range(5000)",
                "CREATE SCHEMA sales",
                "CREATE TABLE sales.orders AS SELECT range AS order_id, range % 5000 AS customer_id, CAST(random() * 500 AS DECIMAL(12,2)) AS order_total, TIMESTAMP '2023-06-01' + INTERVAL (range % 800) DAY AS ordered_at FROM range(1200000)",
                "CREATE TABLE notes (id BIGINT, body VARCHAR, written TIMESTAMPTZ)",
            ] { _ = await session.run(sql, onProgress: nil) }
            return Backend(engine: engine, instance: instance, session: session, scratch: scratch)
        }

        func close() async {
            await instance.close()
            if let scratch { try? FileManager.default.removeItem(at: scratch) }
        }
    }

    /// Settings that are not the person's own: the demo and its pictures always look the same.
    static func settings(fontSize: Double = 13) -> AppSettings {
        let name = "org.duckdb.DuckDB.editor-demo"
        let store = UserDefaults(suiteName: name) ?? .standard
        store.removePersistentDomain(forName: name)
        let settings = AppSettings(store: store)
        settings.fontSize = fontSize
        return settings
    }

    static func describe(_ state: PreviewState) -> String {
        switch state {
        case .idle: return "idle"
        case .waiting: return "waiting"
        case .result(let handle, let statement, let elapsed):
            return String(format: "result   %d row%@%@ × %d columns in %.1f ms   ← statement %d", handle.rowCount, handle.rowCount == 1 ? "" : "s",
                          handle.isComplete ? "" : "+", handle.columns.count, elapsed * 1000, statement.index + 1)
        case .paused(let statement): return "paused   over the time budget: ⌘↩ runs it   ← statement \(statement.index + 1)"
        case .notPreviewable(let refusal, let statement): return "not previewable   \(refusal)   ← statement \(statement.index + 1)"
        case .error(let error, let statement):
            let place = error.range.map { " at \($0.lowerBound)..<\($0.upperBound)" } ?? ""
            return "error\(place)   \(error.description.replacingOccurrences(of: "\n", with: " "))   ← statement \(statement.index + 1)"
        }
    }
}

/// The demo as a window: the editor above, what it reports below.
@MainActor
private final class EditorDemoApp: NSObject, NSApplicationDelegate, NSWindowDelegate, QueryEditorDelegate, NSTableViewDataSource, NSTableViewDelegate {
    // The rows of the preview, as a plain table: enough to see what the editor makes the
    // engine return. (The real grid is the window's.)
    private let table = NSTableView()
    private let status = NSTextField(labelWithString: "")
    private var rows: ResultPage?
    private var rowsRequest = 0

    func numberOfRows(in tableView: NSTableView) -> Int { rows?.rowCount ?? 0 }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let column = Int(tableColumn.identifier.rawValue), let rows, row < rows.rowCount, column < rows.columnCount else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("cell")
        let field = tableView.makeView(withIdentifier: identifier, owner: nil) as? NSTextField ?? {
            let field = NSTextField(labelWithString: "")
            field.identifier = identifier
            field.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            field.lineBreakMode = .byTruncatingTail
            return field
        }()
        let text = rows.text(row: row, column: column)
        field.stringValue = text ?? "NULL"
        field.textColor = text == nil ? .tertiaryLabelColor : .labelColor
        return field
    }

    /// Shows the first rows of a preview.
    private func show(_ handle: ResultHandle) {
        rowsRequest += 1
        let request = rowsRequest
        for column in table.tableColumns { table.removeTableColumn(column) }
        for (index, column) in handle.columns.enumerated() {
            let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(String(index)))
            tableColumn.title = column.name
            tableColumn.headerToolTip = column.typeName
            tableColumn.width = 130
            table.addTableColumn(tableColumn)
        }
        rows = nil
        table.reloadData()
        Task {
            let page = try? await handle.page(offset: 0, count: 200)
            guard request == self.rowsRequest else { return }
            self.rows = page
            self.table.reloadData()
        }
    }

    /// The demo is its window: closing it ends the process.
    func windowWillClose(_ notification: Notification) {
        NSApp.terminate(nil)
    }

    private let real: Bool
    private var window: NSWindow?
    private var editor: QueryEditorViewController?
    private var backend: EditorDemo.Backend?
    private let log = NSTextView()
    private var shown: ResultHandle?

    init(real: Bool) { self.real = real }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        Task { await start() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        if let scratch = backend?.scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    private func start() async {
        do {
            let backend = try await EditorDemo.Backend.make(real: real)
            self.backend = backend
            let editor = QueryEditorViewController(syntax: backend.engine.syntax, settings: EditorDemo.settings())
            self.editor = editor
            editor.delegate = self

            let logScroll = NSScrollView()
            logScroll.documentView = table
            logScroll.hasVerticalScroller = true
            logScroll.hasHorizontalScroller = true
            table.dataSource = self
            table.delegate = self
            table.usesAlternatingRowBackgroundColors = true
            table.rowHeight = 18
            table.allowsColumnReordering = false
            status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            status.textColor = .secondaryLabelColor
            status.lineBreakMode = .byTruncatingTail
            let lower = NSStackView(views: [status, logScroll])
            lower.orientation = .vertical
            lower.alignment = .leading
            lower.spacing = 4
            lower.edgeInsets = NSEdgeInsets(top: 5, left: 8, bottom: 0, right: 0)
            logScroll.setContentHuggingPriority(.defaultLow, for: .vertical)
            log.isEditable = false
            log.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            log.autoresizingMask = [.width]
            log.textContainerInset = NSSize(width: 6, height: 6)

            let split = NSSplitView()
            split.isVertical = false
            split.dividerStyle = .thin
            split.addArrangedSubview(editor.view)
            split.addArrangedSubview(lower)

            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 680), styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                  backing: .buffered, defer: false)
            window.title = "Editor demo: \(real ? "DuckDB \(backend.engine.libraryVersion) in memory" : "mock engine")"
            window.contentView = split
            window.delegate = self
            window.isReleasedWhenClosed = false
            window.center()
            window.makeKeyAndOrderFront(nil)
            split.setPosition(430, ofDividerAt: 0)
            NSApp.activate(ignoringOtherApps: true)
            self.window = window

            editor.completion = backend.instance.completion
            editor.attach(session: backend.session, catalog: backend.instance.catalog)
            editor.text = EditorDemo.script
            editor.selectedRange = NSRange(location: 90, length: 0)
            editor.focus()
            append("⌘↩ runs the statement under the cursor (or those the selection touches), ⇧⌘↩ all. ⌃Space or Esc opens suggestions. ⌃⌘↓ / ⌃⌘↑ / ⌘-click preview a part.")
        } catch {
            append("Could not start: \(error)")
        }
    }

    /// One line above the rows: the last thing the editor reported.
    private func append(_ line: String) {
        status.stringValue = line
        status.toolTip = line
    }

    private func buildMenu() {
        let main = NSMenu()
        func menu(_ title: String) -> NSMenu {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            item.submenu = menu
            main.addItem(item)
            return menu
        }
        let app = menu("DuckDB")
        app.addItem(withTitle: "Quit Editor Demo", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = menu("Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        for (title, key, action) in [("Find…", "f", NSFindPanelAction.showFindPanel), ("Find Next", "g", .next), ("Find Previous", "G", .previous)] {
            let item = edit.addItem(withTitle: title, action: #selector(NSTextView.performFindPanelAction(_:)), keyEquivalent: key)
            item.tag = Int(action.rawValue)
        }
        let view = menu("View")
        view.addItem(withTitle: "Live Preview", action: #selector(toggleLive(_:)), keyEquivalent: "l").target = self
        view.addItem(withTitle: "Light", action: #selector(light(_:)), keyEquivalent: "").target = self
        view.addItem(withTitle: "Dark", action: #selector(dark(_:)), keyEquivalent: "").target = self
        view.addItem(withTitle: "System", action: #selector(system(_:)), keyEquivalent: "").target = self
        NSApp.mainMenu = main
    }

    @objc private func toggleLive(_ sender: Any?) {
        guard let editor else { return }
        editor.isLivePreviewEnabled.toggle()
        append("live preview \(editor.isLivePreviewEnabled ? "on" : "off")")
    }
    @objc private func light(_ sender: Any?) { NSApp.appearance = NSAppearance(named: .aqua) }
    @objc private func dark(_ sender: Any?) { NSApp.appearance = NSAppearance(named: .darkAqua) }
    @objc private func system(_ sender: Any?) { NSApp.appearance = nil }

    // MARK: QueryEditorDelegate

    func queryEditor(_ editor: QueryEditing, previewDidChange state: PreviewState) {
        append(EditorDemo.describe(state))
        if case .result(let handle, _, _) = state, handle !== shown {
            shown?.dispose()
            shown = handle
            show(handle)
        }
    }

    func queryEditorTextDidChange(_ editor: QueryEditing) {}

    func queryEditor(_ editor: QueryEditing, previewNoteDidChange note: String?) {
        if let note { append("note     " + note) }
    }

    func queryEditor(_ editor: QueryEditing, previewTargetDidChange target: PreviewTargetInfo?) {
        append("target   " + (target.map { $0.isWholeStatement ? "whole query (statement \($0.statementIndex + 1))" : "\($0.kind.rawValue) \($0.name ?? "") at \($0.range.location)..<\($0.range.location + $0.range.length)" } ?? "nothing"))
    }

    /// What a window would do: run the statements in order on the tab's session, with the
    /// editor told that a run is in flight, and show the first error where it is.
    func queryEditor(_ editor: QueryEditing, requestsRun statements: [StatementSpan], scope: RunScope) {
        guard let session = backend?.session, !editor.isRunInFlight else { return }
        append("run (\(scope == .all ? "all" : "statement or selection")): \(statements.count) statement\(statements.count == 1 ? "" : "s")")
        editor.showRunError(nil, in: nil)
        editor.isRunInFlight = true
        Task {
            for statement in statements {
                let outcome = await session.run(statement.text, onProgress: nil)
                let line = statement.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
                switch outcome.status {
                case .result(let handle):
                    append(String(format: "  ✓ %d rows in %.1f ms   %@", handle.rowCount, outcome.elapsed * 1000, line))
                    handle.dispose()
                case .rowsChanged(let count): append("  ✓ \(count) rows changed   \(line)")
                case .done: append("  ✓ done   \(line)")
                case .interrupted: append("  interrupted   \(line)")
                case .failed(let error):
                    editor.noteExecuted([statement], succeeded: false)
                    append("  ✗ \(error.description.replacingOccurrences(of: "\n", with: " "))")
                    editor.showRunError(error.shifted(by: statement.range.lowerBound), in: statement)
                    editor.isRunInFlight = false
                    return
                }
                if case .interrupted = outcome.status {} else { editor.noteExecuted([statement], succeeded: true) }
            }
            editor.isRunInFlight = false
        }
    }
}


/// For the headless runs only: traps, aborts and uncaught exceptions end the process with
/// status 70 and the stack on stderr, instead of going to the system's crash reporter.
enum EditorDemoCrashGuard {
    static func install() {
        NSSetUncaughtExceptionHandler { exception in
            FileHandle.standardError.write(Data("editor demo: uncaught \(exception.name.rawValue): \(exception.reason ?? "")\n\(exception.callStackSymbols.prefix(30).joined(separator: "\n"))\n".utf8))
            _exit(70)
        }
        for number in [SIGTRAP, SIGILL, SIGABRT, SIGSEGV, SIGBUS, SIGFPE] {
            signal(number) { number in
                // (Only what may be called from a signal handler.)
                let message: StaticString = "editor demo: ended by a signal; the stack:\n"
                write(2, message.utf8Start, message.utf8CodeUnitCount)
                var frames = [UnsafeMutableRawPointer?](repeating: nil, count: 48)
                let count = backtrace(&frames, 48)
                backtrace_symbols_fd(&frames, count, 2)
                _exit(70)
            }
        }
    }
}
