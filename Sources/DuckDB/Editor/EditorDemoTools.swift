// The two headless modes of `DuckDB --editor-demo` (EditorDemo.swift): pictures of the editor
// drawn into PNG files without a window on the screen, and measurements. Developer's tools.
import AppKit
import DuckDBEngine
import LauncherCore
import Workbench

/// Collects what the editor reports, and lets a caller wait for a state.
@MainActor
final class EditorDemoRecorder: QueryEditorDelegate {
    private(set) var states: [(time: TimeInterval, state: PreviewState)] = []
    private(set) var runs: [[StatementSpan]] = []
    private(set) var targets: [PreviewTargetInfo?] = []
    func queryEditor(_ editor: QueryEditing, previewTargetDidChange target: PreviewTargetInfo?) { targets.append(target) }
    private var shown: ResultHandle?

    func queryEditor(_ editor: QueryEditing, previewDidChange state: PreviewState) {
        states.append((ProcessInfo.processInfo.systemUptime, state))
        if case .result(let handle, _, _) = state, handle !== shown {
            shown?.dispose()
            shown = handle
        }
    }
    func queryEditor(_ editor: QueryEditing, requestsRun statements: [StatementSpan], scope: RunScope) { runs.append(statements) }
    func queryEditorTextDidChange(_ editor: QueryEditing) {}

    /// Waits until a state after the first `count` is not `.waiting`; `nil` after `timeout` seconds.
    func settled(after count: Int, timeout: TimeInterval = 10) async -> (time: TimeInterval, state: PreviewState)? {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            for entry in states.dropFirst(count) {
                if case .waiting = entry.state { continue }
                return entry
            }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return nil
    }
}

/// An editor in a window that is never put on the screen.
@MainActor
final class EditorDemoStage {
    let backend: EditorDemo.Backend
    let editor: QueryEditorViewController
    let window: NSWindow
    let recorder = EditorDemoRecorder()

    init(backend: EditorDemo.Backend, size: NSSize, dark: Bool, fontSize: Double = 13) {
        self.backend = backend
        editor = QueryEditorViewController(syntax: backend.engine.syntax, settings: EditorDemo.settings(fontSize: fontSize))
        window = NSWindow(contentRect: NSRect(origin: NSPoint(x: 200, y: 200), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = editor.view
        editor.view.frame = NSRect(origin: .zero, size: size)
        editor.delegate = recorder
        editor.completion = backend.instance.completion
        editor.attach(session: backend.session, catalog: backend.instance.catalog)
        window.makeFirstResponder(editor.textView)
        editor.view.layoutSubtreeIfNeeded()
    }

    func type(_ text: String) {
        for character in text {
            beginEvent()
            editor.textView.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0))
            endEvent()
        }
    }

    /// What AppKit does when an event has been handled: the step of undo that the event
    /// opened is closed. (A window that is never on screen gets no events, and its undo
    /// manager would put everything into one step.)
    /// What the end of an event does to the undo history: the step that the event opened is
    /// closed. AppKit does that itself when it has handled an event from the screen; a
    /// window that is never on screen gets none, and public API has no way to say "the event
    /// is over" (an event sent by hand does not do it). So this developer's check, and only
    /// it, asks the undo manager the way AppKit does.
    func endEvent() {
        guard let undo = editor.textView.undoManager, undo.groupingLevel > 0 else { return }
        let end = NSSelectorFromString("_processEndOfEventNotification:")
        if undo.responds(to: end) { undo.perform(end, with: nil) }
        if undo.groupingLevel > 0 { EditorDemoStage.groupsStayOpen = true }
    }
    /// Set when sending an event did not close the step (then the undo checks mean nothing).
    static var groupsStayOpen = false

    func beginEvent() {}

    /// ⌘Z and ⇧⌘Z as events of their own.
    func undo(redo: Bool = false) {
        guard let undo = editor.textView.undoManager else { return }
        if redo { undo.redo() } else { undo.undo() }
        endEvent()
    }

    /// Lets live querying and completion come to rest.
    func rest(_ seconds: TimeInterval = 0.4) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
        await editor.liveQuery.settle()
        await editor.completionController.settle()
        try? await Task.sleep(nanoseconds: 50_000_000)
    }

    /// The window's content as it would be drawn, with the list of suggestions over it.
    func picture() -> NSBitmapImageRep? {
        guard let content = window.contentView else { return nil }
        content.layoutSubtreeIfNeeded()
        content.display()
        guard let drawn = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return nil }
        content.cacheDisplay(in: content.bounds, to: drawn)
        guard let popup = editor.completionPopupForSnapshot else { return drawn }
        popup.view.layoutSubtreeIfNeeded()
        popup.view.display()
        guard let list = popup.view.bitmapImageRepForCachingDisplay(in: popup.view.bounds),
              let composed = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: drawn.pixelsWide, pixelsHigh: drawn.pixelsHigh, bitsPerSample: 8,
                                              samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: composed) else { return drawn }
        popup.view.cacheDisplay(in: popup.view.bounds, to: list)
        composed.size = content.bounds.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        let scale = CGFloat(drawn.pixelsWide) / content.bounds.width
        context.cgContext.scaleBy(x: scale, y: scale)
        drawn.draw(in: content.bounds)
        // The list's own window has a material behind it and a shadow, which drawing its
        // views does not give: the menu colour of the appearance and a soft shadow instead.
        let frame = NSRect(x: popup.frame.minX - window.frame.minX, y: popup.frame.minY - window.frame.minY, width: popup.frame.width, height: popup.frame.height)
        let dark = editor.theme.isDark
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(dark ? 0.6 : 0.28)
        shadow.shadowBlurRadius = 14
        shadow.shadowOffset = NSSize(width: 0, height: -5)
        NSGraphicsContext.saveGraphicsState()
        shadow.set()
        (dark ? NSColor(white: 0.17, alpha: 1) : NSColor(white: 0.965, alpha: 1)).setFill()
        NSBezierPath(roundedRect: frame, xRadius: 8, yRadius: 8).fill()
        NSGraphicsContext.restoreGraphicsState()
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: frame, xRadius: 8, yRadius: 8).addClip()
        list.draw(in: frame)
        NSGraphicsContext.restoreGraphicsState()
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        return composed
    }

    func write(_ name: String, to directory: URL) {
        guard let data = picture()?.representation(using: .png, properties: [:]) else { return print("could not draw \(name)") }
        do {
            try data.write(to: directory.appendingPathComponent(name))
            print("wrote \(directory.appendingPathComponent(name).path)")
        } catch {
            print("could not write \(name): \(error.localizedDescription)")
        }
    }
}

@MainActor
enum EditorDemoSnapshots {
    static func longScript(lines: Int) -> String {
        let block = [
            "-- Orders of one day, with the customer's country.",
            "SELECT o.order_id, c.customer_name, c.country, o.order_total",
            "FROM sales.orders o",
            "JOIN customers c USING (customer_id)",
            "WHERE o.ordered_at::DATE = DATE '2024-03-%02d' AND o.order_total > %d.50",
            "ORDER BY o.order_total DESC",
            "LIMIT 100;",
            "",
        ]
        var out: [String] = []
        out.reserveCapacity(lines)
        var index = 0
        while out.count < lines {
            let line = block[index % block.count]
            out.append(line.contains("%") ? String(format: line, index / block.count % 28 + 1, index % 977) : line)
            index += 1
        }
        return out.joined(separator: "\n")
    }

    static func run(into directory: URL, real: Bool) async {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let backend = try await EditorDemo.Backend.make(real: real)
            let suffix = real ? "-real" : ""
            for dark in [false, true] {
                let look = (dark ? "dark" : "light") + suffix
                // The script, the cursor in the statement with the mistake.
                var stage = EditorDemoStage(backend: backend, size: NSSize(width: 900, height: 560), dark: dark)
                stage.editor.text = EditorDemo.script
                let mistake = (EditorDemo.script as NSString).range(of: "upper(country)")
                stage.editor.selectedRange = NSRange(location: mistake.location + 6, length: 0)
                await stage.rest()
                stage.write("editor-\(look).png", to: directory)

                // A statement that is not previewed: the line beside the crumbs says why.
                let create = (EditorDemo.script as NSString).range(of: "CREATE TABLE top_customers")
                stage.editor.selectedRange = NSRange(location: create.location + 13, length: 0)
                await stage.rest()
                stage.write("editor-not-previewed-\(look).png", to: directory)

                // The list of suggestions: mixed kinds, the typed letters bold, documentation.
                stage = EditorDemoStage(backend: backend, size: NSSize(width: 900, height: 400), dark: dark)
                stage.editor.text = "-- Suggestions: columns of the statement's tables first.\nSELECT c.customer_name, o.order_total\nFROM customers c JOIN sales.orders o USING (customer_id)\nWHERE "
                stage.editor.selectedRange = NSRange(location: (stage.editor.text as NSString).length, length: 0)
                await stage.rest(0.2)
                stage.type("co")
                await stage.rest(0.3)
                stage.write("completion-\(look).png", to: directory)
                stage.editor.completionController.moveSelection(by: 1)
                if let row = stage.editor.completionController.items.firstIndex(where: { $0.suggestion.documentation != nil }) {
                    stage.editor.completionController.select(row)
                }
                await stage.rest(0.1)
                stage.write("completion-documentation-\(look).png", to: directory)

                // Word beginnings: "cn" finds customer_name.
                stage = EditorDemoStage(backend: backend, size: NSSize(width: 900, height: 300), dark: dark)
                stage.editor.text = "SELECT \nFROM customers c JOIN sales.orders o USING (customer_id)"
                stage.editor.selectedRange = NSRange(location: 7, length: 0)
                await stage.rest(0.2)
                stage.type("cn")
                await stage.rest(0.3)
                stage.write("completion-fuzzy-\(look).png", to: directory)

                // Behind an alias.
                stage = EditorDemoStage(backend: backend, size: NSSize(width: 900, height: 300), dark: dark)
                stage.editor.text = "SELECT o\nFROM customers c JOIN sales.orders o USING (customer_id)"
                stage.editor.selectedRange = NSRange(location: 8, length: 0)
                await stage.rest(0.2)
                stage.type(".")
                await stage.rest(0.3)
                stage.write("completion-alias-\(look).png", to: directory)

                // Previewing a part: the pointer rests on the name of a CTE.
                let parts = """
                    SELECT 1;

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
                    WHERE r.orders > (SELECT avg(orders) FROM recent)
                      AND EXISTS (SELECT 1 FROM notes n WHERE n.id = \(real ? "b" : "outer_ref").customer_id);
                    """
                func partsStage() async -> (EditorDemoStage, StatementSpan, [PreviewNode]) {
                    let stage = EditorDemoStage(backend: backend, size: NSSize(width: 900, height: 420), dark: dark)
                    stage.editor.text = parts
                    stage.editor.selectedRange = NSRange(location: (parts as NSString).range(of: "SELECT b.customer_name").location + 9, length: 0)
                    await stage.rest()
                    let statement = stage.editor.snapshot.statements[1]
                    return (stage, statement, stage.editor.targeting.nodes(of: statement, in: stage.editor.snapshot))
                }
                var (partStage, statement, nodes) = await partsStage()
                if let cte = nodes.first(where: { $0.name == "recent" }) {
                    partStage.editor.offer(cte, of: statement, beside: cte.handles[0].lowerBound)
                    partStage.write("part-hover-\(look).png", to: directory)
                    // Chosen: the crumbs name it, the gutter marks it, the text is tinted.
                    partStage.editor.choose(cte, of: statement)
                    partStage.editor.selectedRange = NSRange(location: (parts as NSString).range(of: "count(*) AS orders").location + 5, length: 0)
                    await partStage.rest()
                    partStage.write("part-targeted-\(look).png", to: directory)
                    // The same while the pane below shows a run's result: the crumbs name the target, quietly.
                    partStage.editor.resultPaneShowsPreview = false
                    partStage.write("crumbs-pane-shows-run-\(look).png", to: directory)
                    partStage.editor.resultPaneShowsPreview = true
                    partStage.write("crumbs-pane-shows-preview-\(look).png", to: directory)
                }
                // A part that uses the query around it: the engine says so when it is tried
                // (the mock for a part that mentions outer_ref), and from then on the hint does.
                (partStage, statement, nodes) = await partsStage()
                if let dependent = nodes.last(where: { $0.kind == .subquery }) {
                    partStage.editor.choose(dependent, of: statement)
                    await partStage.rest()
                    let again = partStage.editor.targeting.nodes(of: statement, in: partStage.editor.snapshot)
                    if let known = again.first(where: { $0.range == dependent.range }) {
                        partStage.editor.offer(known, of: statement, beside: known.handles[0].lowerBound)
                    }
                    partStage.write("part-unavailable-\(look).png", to: directory)
                }

                // The markers: a query with five CTEs and two nested subqueries, one part chosen.
                let many = """
                    -- Every part that can be previewed alone has an eye in the gutter.
                    SELECT count(*) FROM customers;

                    WITH active AS (
                        SELECT * FROM customers WHERE is_active
                    ), spend AS (
                        SELECT customer_id, sum(order_total) AS total
                        FROM sales.orders
                        GROUP BY ALL
                    ), ranked AS (
                        SELECT a.customer_name, a.country, s.total,
                               row_number() OVER (PARTITION BY a.country ORDER BY s.total DESC) AS place
                        FROM active a JOIN spend s USING (customer_id)
                    ), best AS (
                        SELECT * FROM ranked WHERE place <= 3
                    ), countries AS (
                        SELECT country, count(*) AS customers FROM active GROUP BY ALL
                    )
                    SELECT b.country, b.customer_name, b.total, c.customers
                    FROM best b JOIN countries c USING (country)
                    WHERE b.total > (
                        SELECT avg(total) FROM (
                            SELECT total FROM spend WHERE total > 0
                        ) positive
                    )
                    ORDER BY b.country, b.place;
                    """
                stage = EditorDemoStage(backend: backend, size: NSSize(width: 900, height: 600), dark: dark)
                stage.editor.text = many
                stage.editor.selectedRange = NSRange(location: (many as NSString).range(of: "FROM best b").location + 4, length: 0)
                await stage.rest()
                let manyStatement = stage.editor.snapshot.statements[1]
                let manyNodes = stage.editor.targeting.nodes(of: manyStatement, in: stage.editor.snapshot)
                if let ranked = manyNodes.first(where: { $0.name == "ranked" }) {
                    stage.editor.choose(ranked, of: manyStatement)
                    await stage.rest()
                }
                stage.write("markers-\(look).png", to: directory)
                if let spend = manyNodes.first(where: { $0.name == "spend" }) {
                    stage.editor.hoverMarker(lineStart: LineIndex(many).starts[LineIndex(many).line(at: spend.range.lowerBound)])
                }
                stage.write("markers-hover-\(look).png", to: directory)

                // Every query has an eye of its own; what is not a query has none.
                let mixed = """
                    SELECT country, count(*) AS customers FROM customers GROUP BY ALL;

                    SELECT customer_name, lifetime_value
                    FROM customers
                    ORDER BY lifetime_value DESC
                    LIMIT 10;

                    WITH recent AS (
                        SELECT * FROM sales.orders WHERE ordered_at >= DATE '2024-06-01'
                    )
                    SELECT customer_id, sum(order_total) FROM recent GROUP BY ALL;

                    CREATE TABLE best AS SELECT * FROM customers WHERE lifetime_value > 10_000;
                    """
                stage = EditorDemoStage(backend: backend, size: NSSize(width: 900, height: 400), dark: dark)
                stage.editor.text = mixed
                stage.editor.selectedRange = NSRange(location: (mixed as NSString).range(of: "ORDER BY lifetime_value").location + 9, length: 0)
                await stage.rest()
                stage.write("statements-\(look).png", to: directory)
                stage.editor.hoverMarker(lineStart: 0)
                stage.write("statements-hover-\(look).png", to: directory)

                // Formatting as it is typed: a frame after every word (light only, the mock is enough).
                if !dark && real {
                    stage = EditorDemoStage(backend: backend, size: NSSize(width: 700, height: 200), dark: false)
                    stage.editor.isLivePreviewEnabled = false
                    let words = "select region, count(*) as orders, sum(amount) as revenue from sales where year = 2024 and status = 'paid' group by region having sum(amount) > 1000 order by revenue desc limit 10;"
                    var frame = 0
                    for character in words {
                        stage.type(String(character))
                        guard character == " " || character == ";" || character == "," else { continue }
                        frame += 1
                        await stage.rest(0.05)
                        stage.write(String(format: "format-film-%02d.png", frame), to: directory)
                    }
                }

                // Statements that have to be run first: a script as it is pasted.
                stage = EditorDemoStage(backend: backend, size: NSSize(width: 900, height: 220), dark: dark)
                stage.editor.text = "ATTACH 'https://example.org/data/harbour.duckdb';\nUSE harbour;\n"
                stage.editor.selectedRange = NSRange(location: (stage.editor.text as NSString).length - 2, length: 0)
                await stage.rest(1.2)
                stage.write("pending-pasted-\(look).png", to: directory)
                // A query that needs what a statement above would make: a calm line and a
                // button, not an error. (The mock fails for a table called nope.)
                stage = EditorDemoStage(backend: backend, size: NSSize(width: 900, height: 260), dark: dark)
                let waits = real
                    ? "CREATE SCHEMA fleet;\nCREATE TABLE fleet.ships AS SELECT 'Aurora' AS name;\n\nSELECT name FROM fleet.ships WHERE name LIKE 'A%';\n"
                    : "CREATE SCHEMA fleet;\nCREATE TABLE nope AS SELECT 'Aurora' AS name;\n\nSELECT name FROM nope WHERE name LIKE 'A%';\n"
                stage.editor.text = waits
                stage.editor.selectedRange = NSRange(location: (waits as NSString).range(of: "WHERE").location, length: 0)
                await stage.rest(1.2)
                stage.write("pending-depends-\(look).png", to: directory)

                // A long text, somewhere in the middle, a selection over a bracket pair.
                stage = EditorDemoStage(backend: backend, size: NSSize(width: 900, height: 400), dark: dark)
                let long = longScript(lines: 10_000)
                stage.editor.text = long
                let line = LineIndex(long).starts[6_211]
                stage.editor.selectedRange = NSRange(location: line + 30, length: 0)
                stage.editor.textView.scrollRangeToVisible(NSRange(location: LineIndex(long).starts[6_222], length: 0))
                await stage.rest(0.5)
                stage.write("long-\(look).png", to: directory)
            }
            await backend.close()
        } catch {
            print("editor demo: \(error)")
        }
    }
}

@MainActor
enum EditorDemoMeasurements {
    private static func milliseconds(_ seconds: TimeInterval) -> String { String(format: "%.2f ms", seconds * 1000) }
    private static func median(_ values: [TimeInterval]) -> TimeInterval { values.isEmpty ? 0 : values.sorted()[values.count / 2] }
    private static func timed(_ body: () -> Void) -> TimeInterval {
        let started = ProcessInfo.processInfo.systemUptime
        body()
        return ProcessInfo.processInfo.systemUptime - started
    }

    static func run(real: Bool) async {
        do {
            let backend = try await EditorDemo.Backend.make(real: real)
            print("editor measurements, \(real ? "DuckDB \(backend.engine.libraryVersion) in memory" : "mock engine"), \(ProcessInfo.processInfo.activeProcessorCount) cores")
            if CommandLine.arguments.contains("--long") {
                await longStatement(backend)
                await backend.close()
                return
            }
            if CommandLine.arguments.contains("--huge") {
                await huge(backend)
                await backend.close()
                return
            }
            await colouring(backend)
            await selfCheck(backend)
            await keys(backend)
            await completion(backend)
            await preview(backend, real: real)
            await backend.close()
        } catch {
            print("editor demo: \(error)")
        }
    }

    /// One statement of 200 lines and nothing else: what a keystroke at its end costs.
    static func longStatement(_ backend: EditorDemo.Backend) async {
        let stage = EditorDemoStage(backend: backend, size: NSSize(width: 900, height: 500), dark: false)
        let long = "SELECT\n" + (0..<198).map { "    CASE WHEN c\($0) > \($0) THEN upper(name\($0)) ELSE 'none' END AS col\($0)" }.joined(separator: ",\n") + "\nFROM t\nWHERE c1 > 1"
        stage.editor.text = long
        stage.editor.selectedRange = NSRange(location: (long as NSString).length, length: 0)
        stage.editor.textView.scrollRangeToVisible(stage.editor.selectedRange)
        try? await Task.sleep(nanoseconds: 300_000_000)
        let rounds = CommandLine.arguments.contains("--many") ? 40 : 1
        var inside: [TimeInterval] = [], finished: [TimeInterval] = [], tokenizer: [TimeInterval] = [], formatter: [TimeInterval] = []
        for _ in 0..<rounds {
            for character in " and c2 > 2 and name3 like 'a%' or c4 is null " {
                let cost = timed { stage.type(String(character)) }
                if character == " " { finished.append(cost) } else { inside.append(cost) }
                tokenizer.append(stage.editor.lastTokenizeTime)
                formatter.append(stage.editor.lastFormatTime)
                while !stage.editor.isSnapshotCurrent { try? await Task.sleep(nanoseconds: 500_000) }
            }
        }
        print("  a statement of 200 lines (\(long.count) characters) alone: a keystroke inside a word \(milliseconds(median(inside))) median, \(milliseconds(inside.max() ?? 0)) worst; one that finishes a word \(milliseconds(median(finished))) median, \(milliseconds(finished.max() ?? 0)) worst; of which the tokenizer \(milliseconds(median(tokenizer))), the formatter \(milliseconds(median(formatter)))")
    }

    private static func colouring(_ backend: EditorDemo.Backend) async {
        print("\ncolouring (tokenize = DuckDB's tokenizer + statements; recolour = temporary attributes)")
        for lines in [400, 4_000, 10_000] {
            let stage = EditorDemoStage(backend: backend, size: NSSize(width: 900, height: 500), dark: false)
            stage.editor.isLivePreviewEnabled = false
            let text = EditorDemoSnapshots.longScript(lines: lines)
            let length = (text as NSString).length
            let syntax = backend.engine.syntax
            let tokenize = median((0..<7).map { _ in timed { _ = SyntaxSnapshot(text: text, syntax: syntax) } })
            let set = timed { stage.editor.text = text }
            let setStarted = ProcessInfo.processInfo.systemUptime - set
            while !stage.editor.isColouringComplete { try? await Task.sleep(nanoseconds: 1_000_000) }
            let coloured = ProcessInfo.processInfo.systemUptime - setStarted
            let full = median((0..<5).map { _ in timed { stage.editor.recolourAll() } })
            let background = length > stage.editor.synchronousLimit
            print(String(format: "  %6d lines, %7d UTF-16 units, %6d tokens: tokenize %@, colour everything in one go %@; setting the text holds the main thread %@, all of it is coloured after %@%@", lines, length,
                         stage.editor.snapshot.tokens.count, milliseconds(tokenize), milliseconds(full), milliseconds(set), milliseconds(coloured), background ? " (tokenized in the background)" : ""))
            // Typing in the middle: what one keystroke costs on the main thread, and what of
            // it the editor's own work is.
            stage.editor.selectedRange = NSRange(location: LineIndex(text).starts[lines / 2 + 1] + 9, length: 0)       // in a SELECT line
            var keystrokes: [TimeInterval] = [], own: [TimeInterval] = [], dirty: [Int] = [], behind: [TimeInterval] = []
            for character in "x_total1, abc" {
                let started = ProcessInfo.processInfo.systemUptime
                keystrokes.append(timed { stage.type(String(character)) })
                while !stage.editor.isSnapshotCurrent { try? await Task.sleep(nanoseconds: 500_000) }
                behind.append(ProcessInfo.processInfo.systemUptime - started)
                own.append(stage.editor.lastTokenizeTime + stage.editor.lastRecolourTime)
                dirty.append(stage.editor.lastDirtyLength)
            }
            print("          a keystroke in the middle: main thread \(milliseconds(median(keystrokes))) median, \(milliseconds(keystrokes.max() ?? 0)) worst; "
                  + "tokenize + recolour \(milliseconds(median(own))); recoloured \(dirty.sorted()[dirty.count / 2]) units; colours right after \(milliseconds(median(behind)))")
            // Opening a string: everything behind it changes colour.
            let quote = timed { stage.type("'") }
            let started = ProcessInfo.processInfo.systemUptime
            while !stage.editor.isSnapshotCurrent { try? await Task.sleep(nanoseconds: 500_000) }
            let changed = stage.editor.lastDirtyLength
            while !stage.editor.isColouringComplete { try? await Task.sleep(nanoseconds: 500_000) }
            print("          typing a quote in the middle (\(changed) units change colour): main thread \(milliseconds(quote)), all coloured after \(milliseconds(ProcessInfo.processInfo.systemUptime - started + quote))")
        }
    }

    /// A very long script: 20,000 statements, about 5 MB.
    static func hugeScript(statements: Int = 20_000) -> String {
        var out: [String] = []
        out.reserveCapacity(statements)
        for index in 0..<statements {
            switch index % 10 {
            case 3: out.append("CREATE TABLE t\(index) AS SELECT \(index) AS id, 'name \(index)' AS name, [1, 2, 3] AS numbers; -- made for the statements below")
            case 7: out.append("WITH big AS (\n    SELECT customer_id, lifetime_value FROM customers WHERE lifetime_value > \(index)\n), named AS (\n    SELECT customer_id, customer_name FROM customers\n)\nSELECT n.customer_name, b.lifetime_value FROM big b JOIN named n USING (customer_id) ORDER BY b.lifetime_value DESC LIMIT 10;")
            default: out.append("SELECT o.order_id, c.customer_name, c.country, o.order_total, 'literal number \(index)' AS note\nFROM sales.orders o JOIN customers c USING (customer_id)\nWHERE o.order_total > \(index % 977).50 AND c.country IN ('NL', 'DE', 'US') -- statement \(index)\nORDER BY o.order_total DESC LIMIT 100;")
            }
        }
        return out.joined(separator: "\n\n")
    }

    static func huge(_ backend: EditorDemo.Backend) async {
        print("\na very long script")
        let stage = EditorDemoStage(backend: backend, size: NSSize(width: 900, height: 500), dark: false)
        let text = hugeScript()
        let length = (text as NSString).length
        let set = timed { stage.editor.text = text }
        let setStarted = ProcessInfo.processInfo.systemUptime - set
        while !stage.editor.isColouringComplete { try? await Task.sleep(nanoseconds: 1_000_000) }
        print(String(format: "  %d statements, %.1f MB, %d tokens: setting the text holds the main thread %@, all of it is coloured after %@",
                     stage.editor.snapshot.statements.count, Double(length) / 1_048_576, stage.editor.snapshot.tokens.count, milliseconds(set), milliseconds(ProcessInfo.processInfo.systemUptime - setStarted)))
        for (name, fraction) in [("near the start", 0.001), ("in the middle", 0.5), ("near the end", 0.999)] {
            let lines = LineIndex(stage.editor.text)
            stage.editor.selectedRange = NSRange(location: lines.starts[min(lines.count - 1, Int(Double(lines.count) * fraction))] + 9, length: 0)
            stage.editor.textView.scrollRangeToVisible(stage.editor.selectedRange)
            try? await Task.sleep(nanoseconds: 300_000_000)
            var keystrokes: [TimeInterval] = [], behind: [TimeInterval] = [], parts: [(TimeInterval, TimeInterval)] = []
            for character in "x_total1, abc" {
                let started = ProcessInfo.processInfo.systemUptime
                keystrokes.append(timed { stage.type(String(character)) })
                parts.append((stage.editor.lastTokenizeTime, stage.editor.lastFormatTime))
                while !stage.editor.isSnapshotCurrent { try? await Task.sleep(nanoseconds: 500_000) }
                behind.append(ProcessInfo.processInfo.systemUptime - started)
            }
            let moves = (0..<10).map { step in timed { stage.editor.selectedRange = NSRange(location: stage.editor.selectedRange.location + (step % 2 == 0 ? 3 : -3), length: 0) } }
            print("    (of the next line: tokenizer \(milliseconds(median(parts.map(\.0)))), formatter \(milliseconds(median(parts.map(\.1)))) median, \(milliseconds(parts.map(\.1).max() ?? 0)) worst)")
            print("  a keystroke \(name): main thread \(milliseconds(median(keystrokes))) median, \(milliseconds(keystrokes.max() ?? 0)) worst; colours right after \(milliseconds(median(behind))); moving the cursor \(milliseconds(median(moves)))")
        }
        // A statement of 200 lines in the middle of all that, typed at its end: what
        // formatting as you type costs there.
        do {
            let long = "\nSELECT\n" + (0..<198).map { "    CASE WHEN c\($0) > \($0) THEN upper(name\($0)) ELSE 'none' END AS col\($0)" }.joined(separator: ",\n") + "\nFROM t\nWHERE c1 > 1"
            let lines = LineIndex(stage.editor.text)
            stage.editor.insert(long + ";\n", replacing: NSRange(location: lines.starts[lines.count / 2], length: 0))
            let end = (stage.editor.text as NSString).range(of: "WHERE c1 > 1;").location + 12
            stage.editor.selectedRange = NSRange(location: end, length: 0)
            try? await Task.sleep(nanoseconds: 300_000_000)
            var inside: [TimeInterval] = [], finished: [TimeInterval] = [], formatter: [TimeInterval] = []
            for character in " and c2 > 2 and name3 like 'a%' or c4 is null " {
                let cost = timed { stage.type(String(character)) }
                if character == " " { finished.append(cost); formatter.append(stage.editor.lastFormatTime) } else { inside.append(cost) }
                while !stage.editor.isSnapshotCurrent { try? await Task.sleep(nanoseconds: 500_000) }
            }
            print("  in a statement of 200 lines (\(long.count) characters): a keystroke inside a word \(milliseconds(median(inside))) median, \(milliseconds(inside.max() ?? 0)) worst; one that finishes a word \(milliseconds(median(finished))) median, \(milliseconds(finished.max() ?? 0)) worst, of which the formatter \(milliseconds(median(formatter)))")
            print("  the text there now ends: \((stage.editor.text as NSString).substring(with: NSRange(location: stage.editor.selectedRange.location - 90, length: 90)).replacingOccurrences(of: "\n", with: "⏎"))")
        }
        let quote = timed { stage.type("'") }
        let started = ProcessInfo.processInfo.systemUptime
        while !stage.editor.isColouringComplete { try? await Task.sleep(nanoseconds: 500_000) }
        print("  typing a quote near the end: main thread \(milliseconds(quote)), all coloured after \(milliseconds(ProcessInfo.processInfo.systemUptime - started + quote))")
        // The worst there is: a quote in the middle pairs up with every quote behind it, half
        // the script changes colour. That is too much for the keystroke: the whole text is
        // tokenized in the background, and typing goes on meanwhile.
        let lines = LineIndex(stage.editor.text)
        stage.editor.selectedRange = NSRange(location: lines.starts[lines.count / 2] + 9, length: 0)
        let middle = timed { stage.type("'") }
        let middleStarted = ProcessInfo.processInfo.systemUptime
        let next = timed { stage.type("x") }
        while !stage.editor.isColouringComplete { try? await Task.sleep(nanoseconds: 500_000) }
        print("  typing a quote in the middle: main thread \(milliseconds(middle)), the keystroke after it \(milliseconds(next)), all coloured after \(milliseconds(ProcessInfo.processInfo.systemUptime - middleStarted + middle))")
        let ret = timed { stage.editor.textView.insertNewline(nil) }
        let comment = timed { stage.editor.textView.toggleComment(nil) }
        let insert = timed { stage.editor.insert("FROM t", replacing: nil) }
        print("  Return \(milliseconds(ret)), ⌘/ \(milliseconds(comment)), insert(_:replacing:) \(milliseconds(insert)) (each with the whole text being tokenized in the background meanwhile)")
    }

    /// Colouring only what changed must give exactly what colouring everything gives, in the
    /// real text view (its temporary attributes move with the text; this is the check of that).
    private static func selfCheck(_ backend: EditorDemo.Backend) async {
        let stage = EditorDemoStage(backend: backend, size: NSSize(width: 900, height: 500), dark: false)
        stage.editor.isLivePreviewEnabled = false
        stage.editor.text = EditorDemoSnapshots.longScript(lines: 200)
        var generator = SystemRandomNumberGenerator()
        let pieces = ["'", "--", "(", ")", "x", "\n", "/*", "*/", ";", " SELECT ", "\"", "1.5", " ", "count(", "🦆", "$$"]
        var wrong = 0, edits = 0
        for _ in 0..<600 {
            let length = (stage.editor.text as NSString).length
            let location = Int.random(in: 0...length, using: &generator)
            let remove = Bool.random(using: &generator) ? 0 : min(length - location, Int.random(in: 0...12, using: &generator))
            var range = NSRange(location: location, length: remove)
            // Not through the middle of a surrogate pair.
            range = (stage.editor.text as NSString).rangeOfComposedCharacterSequences(for: range)
            let insert = Bool.random(using: &generator) ? pieces.randomElement(using: &generator)! : ""
            if range.length == 0 && insert.isEmpty { continue }
            stage.editor.textView.apply(TextEdit(range: range, replacement: insert, selection: NSRange(location: range.location + (insert as NSString).length, length: 0)))
            edits += 1
            var expected = [SyntaxRole](repeating: .plain, count: stage.editor.snapshot.length)
            for run in SyntaxColoring.runs(in: stage.editor.snapshot) { for index in run.range.location..<(run.range.location + run.range.length) { expected[index] = run.role } }
            if stage.editor.paintedRoles() != expected { wrong += 1 }
        }
        // And undo all the way back.
        var undone = 0
        while stage.editor.textView.undoManager?.canUndo == true, undone < 2_000 {
            stage.editor.textView.undoManager?.undo()
            undone += 1
            var expected = [SyntaxRole](repeating: .plain, count: stage.editor.snapshot.length)
            for run in SyntaxColoring.runs(in: stage.editor.snapshot) { for index in run.range.location..<(run.range.location + run.range.length) { expected[index] = run.role } }
            if stage.editor.paintedRoles() != expected { wrong += 1 }
        }
        let back = stage.editor.text == EditorDemoSnapshots.longScript(lines: 200)
        print("\nself-check: \(edits) random edits and \(undone) undos, colours wrong after \(wrong) of them; text after undoing everything \(back ? "is the original" : "DIFFERS from the original")")
    }

    /// The keys of the editor, sent as key events to the text view of a window that is not on
    /// the screen: what they do to the text, the list and the delegate.
    private static func keys(_ backend: EditorDemo.Backend) async {
        print("\nkeys (events sent to the text view)")
        let stage = EditorDemoStage(backend: backend, size: NSSize(width: 900, height: 500), dark: false)
        stage.editor.isLivePreviewEnabled = false
        // (These are about the keys; formatting has its own checks below.)
        stage.editor.autoFormat = .never
        stage.editor.formatOnPaste = false
        let view = stage.editor.textView
        var failures = 0
        func check(_ what: String, _ ok: Bool, _ got: @autoclosure () -> String = "") {
            print("  \(ok ? "ok  " : "FAIL") \(what)\(ok ? "" : "   got: \(got())")")
            if !ok { failures += 1 }
        }
        func key(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = []) {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: stage.window.windowNumber, context: nil, characters: characters,
                                               charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else { return }
            stage.beginEvent()
            if flags.contains(.command) { _ = view.performKeyEquivalent(with: event) } else { view.keyDown(with: event) }
            stage.endEvent()
        }
        func set(_ source: String) {
            let at = (source as NSString).range(of: "|")
            stage.editor.text = source.replacingOccurrences(of: "|", with: "")
            stage.beginEvent()
            stage.editor.selectedRange = NSRange(location: at.location, length: 0)
        }
        func shown() -> String {
            let selection = view.selectedRange()
            return (view.string as NSString).replacingCharacters(in: NSRange(location: selection.location, length: 0), with: "|").replacingOccurrences(of: "\n", with: "⏎")
        }
        check("the text view is the first responder of its window", stage.window.firstResponder === view)

        set("  SELECT (|")
        key(36, "\r")
        check("Return keeps the indentation and adds a step after (", shown() == "  SELECT (⏎      |", shown())
        set("ab|")
        key(48, "\t")
        check("Tab inserts spaces to the next step", shown() == "ab  |", shown())
        set("    a|")
        key(48, "\u{19}", .shift)
        check("Shift-Tab takes a step away", shown() == "a|", shown())
        set("SELECT |1")
        key(44, "/", .command)
        check("⌘/ comments the line", shown() == "-- SELECT |1", shown())
        stage.undo()
        check("undo takes the comment away", view.string == "SELECT 1", view.string)
        stage.undo(redo: true)
        check("redo brings it back", view.string == "-- SELECT 1", view.string)
        key(44, "/", .command)
        check("⌘/ again takes the comment away", view.string == "SELECT 1", view.string)

        set("SELECT 1;\nSELECT |2;\nSELECT 3")
        key(36, "\r", .command)
        check("⌘↩ asks to run the statement under the cursor", stage.recorder.runs.last?.map(\.text) == ["SELECT 2"], "\(stage.recorder.runs.last?.map(\.text) ?? [])")
        key(36, "\r", [.command, .shift])
        check("⇧⌘↩ asks to run all statements", stage.recorder.runs.last?.map(\.text) == ["SELECT 1", "SELECT 2", "SELECT 3"], "\(stage.recorder.runs.last?.map(\.text) ?? [])")
        stage.editor.selectedRange = NSRange(location: 4, length: 10)
        key(36, "\r", .command)
        check("⌘↩ with a selection asks for the statements it touches", stage.recorder.runs.last?.map(\.text) == ["SELECT 1", "SELECT 2"], "\(stage.recorder.runs.last?.map(\.text) ?? [])")

        let list = stage.editor.completionController
        set("SELECT * FROM customers WHERE |")
        stage.type("co")
        await list.settle()
        check("typing a word opens the list", list.isVisible && stage.editor.completionPopupForSnapshot != nil)
        let second = list.items.count > 1 ? list.items[1].suggestion : nil
        key(125, "\u{F701}")
        check("↓ selects the next row", list.selectedIndex == 1, "\(list.selectedIndex) of \(list.items.map(\.suggestion.label).prefix(5)), visible \(list.isVisible)")
        key(36, "\r")
        let expected = second.map { $0.insertText + (($0.kind == .function || $0.kind == .tableFunction) && !$0.insertText.hasSuffix("(") ? "(" : "") } ?? "?"
        check("Return puts the selected row in place of the word and closes the list", view.string == "SELECT * FROM customers WHERE " + expected && !list.isVisible, shown())
        set("SELECT * FROM customers WHERE |")
        stage.type("cou")
        await list.settle()
        key(48, "\t")
        check("Tab accepts as well", view.string.hasPrefix("SELECT * FROM customers WHERE cou") && view.string != "SELECT * FROM customers WHERE cou" && !list.isVisible, shown())
        set("SELECT * FROM customers WHERE |")
        stage.type("co")
        await list.settle()
        key(53, "\u{1B}")
        check("Esc closes the list and leaves the text", !list.isVisible && view.string == "SELECT * FROM customers WHERE co", shown())
        key(53, "\u{1B}")
        await list.settle()
        check("Esc with no list opens it", list.isVisible)
        key(53, "\u{1B}")
        key(49, " ", .control)
        await list.settle()
        check("⌃Space opens it too", list.isVisible)
        key(123, "\u{F702}")
        check("moving the cursor closes it", !list.isVisible)
        set("SELECT 1 -- |")
        stage.type("co")
        await list.settle()
        check("nothing opens in a comment", !list.isVisible)
        set("SELECT |")
        view.apply(TextEdit(range: NSRange(location: 7, length: 0), replacement: "country", selection: NSRange(location: 14, length: 0)))
        check("text that arrives in one piece (a paste) does not open it", !list.isVisible)
        set("SELECT a.|x FROM t")
        stage.type("(")
        check("typing ( highlights nothing wrong and keeps the text", view.string == "SELECT a.(x FROM t", view.string)
        // Previewing a part of the statement.
        let parts = "SELECT 0;\nWITH a AS (SELECT 1 AS x), b AS (SELECT x FROM (SELECT x FROM a) s) SELECT * FROM b"
        set(parts.replacingOccurrences(of: "SELECT x FROM a", with: "SELECT x| FROM a"))
        func target() -> String { stage.editor.currentPreviewTarget?.title ?? "nothing" }
        check("the target is the whole statement to begin with", target() == "whole query", target())
        key(125, "\u{F701}", [.command, .control])
        check("⌃⌘↓ narrows to the CTE the cursor is in", target() == "b", target())
        key(125, "\u{F701}", [.command, .control])
        check("⌃⌘↓ again narrows to the subquery", target() == "subquery", target())
        key(126, "\u{F700}", [.command, .control])
        check("⌃⌘↑ widens to the CTE", target() == "b", target())
        stage.type("y")
        check("typing in the part keeps it the target", target() == "b" && view.string.contains("SELECT xy FROM a"), target())
        key(53, "\u{1B}")
        check("Esc goes back to the whole statement (and opens no list)", target() == "whole query" && !list.isActive, target())
        let inside = (view.string as NSString).range(of: "SELECT 1 AS x").location + 4
        check("⌘-click inside a part chooses it", stage.editor.editorCommandClick(at: inside) && target() == "a", target())
        check("... and leaves the cursor where it was", view.selectedRange().location != inside)
        stage.editor.selectedRange = NSRange(location: 3, length: 0)
        check("the cursor in another statement, nothing typed: the chosen part stays", target() == "a", target())
        stage.type("1")
        check("typing in another statement: the preview follows it", target() == "whole query" && stage.editor.currentPreviewTarget?.statementIndex == 0, target())

        // The pointer: events as the window would deliver them to the text view.
        set(parts.replacingOccurrences(of: "SELECT x FROM a", with: "SELECT x| FROM a"))
        func point(of character: Int) -> NSPoint {
            let screen = view.firstRect(forCharacterRange: NSRange(location: character, length: 1), actualRange: nil)
            let inWindow = stage.window.convertPoint(fromScreen: NSPoint(x: screen.midX, y: screen.midY))
            return inWindow
        }
        func mouse(_ type: NSEvent.EventType, at point: NSPoint, _ flags: NSEvent.ModifierFlags = []) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: stage.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
        }
        view.updateTrackingAreas()
        check("the text view has its tracking area for the pointer", view.hasPointerTracking)
        stage.type(" ")
        stage.window.setContentSize(NSSize(width: 880, height: 480))
        stage.editor.view.layoutSubtreeIfNeeded()
        view.updateTrackingAreas()
        check("... and still after typing and a resize", view.hasPointerTracking)
        let text = view.string as NSString
        let name = text.range(of: "b AS").location
        check("a character is found under a point", view.character(atWindowPoint: point(of: name)) == name, "\(String(describing: view.character(atWindowPoint: point(of: name))))")
        if let moved = mouse(.mouseMoved, at: point(of: name)) { view.mouseMoved(with: moved) }
        check("the pointer on a CTE's name offers nothing at once", stage.editor.isHintShown == false)
        try? await Task.sleep(nanoseconds: 600_000_000)
        check("... and the hint after a moment, with the part tinted", stage.editor.isHintShown && view.offeredPart != nil)
        if let hint = stage.editor.hintFrameInWindow {
            let centre = NSPoint(x: hint.midX, y: hint.midY)
            if let moved = mouse(.mouseMoved, at: centre) { view.mouseMoved(with: moved) }
            check("the pointer on the hint keeps it", stage.editor.isHintShown)
            check("a click there goes to the hint, not to the text", stage.window.contentView?.hitTest(centre) is PreviewHintPill, "\(String(describing: stage.window.contentView?.hitTest(centre)))")
            // A click as the window delivers it: down, and the up the button waits for.
            // (A window that was never on screen does not dispatch mouse events itself: the
            // view it would find gets them.)
            if let down = mouse(.leftMouseDown, at: centre), let up = mouse(.leftMouseUp, at: centre), let hit = stage.window.contentView?.hitTest(centre) {
                hit.mouseDown(with: down)
                hit.mouseUp(with: up)
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
            check("clicking the hint previews the part", target() == "b", target() + ", hint enabled \(stage.editor.isHintEnabled)")
        } else {
            check("the hint has a place", false)
        }
        key(53, "\u{1B}")
        let away = text.range(of: "SELECT * FROM b").location + 9
        if let moved = mouse(.mouseMoved, at: point(of: away)) { view.mouseMoved(with: moved) }
        check("the pointer elsewhere takes the hint away", !stage.editor.isHintShown && view.offeredPart == nil)
        let within = text.range(of: "SELECT 1 AS x").location + 9
        if let moved = mouse(.mouseMoved, at: point(of: within), .command) { view.mouseMoved(with: moved) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        check("with ⌘ held anywhere within a part offers it at once", stage.editor.isHintShown || view.offeredPart != nil)
        let before = view.selectedRange()
        if let down = mouse(.leftMouseDown, at: point(of: within), .command) { view.mouseDown(with: down) }
        check("⌘-click there previews the part and leaves the cursor", target() == "a" && view.selectedRange() == before, target())
        key(53, "\u{1B}")
        // The markers in the gutter.
        try? await Task.sleep(nanoseconds: 300_000_000)
        let markers = stage.editor.gutterMarkers
        check("every query and every part has a marker", markers.flatMap { $0.entries.map(\.title) } == ["whole query", "whole query", "a", "b", "subquery"], "\(markers.flatMap { $0.entries.map(\.title) })")
        check("parts that start in one line share a marker", markers.count == 2, "\(markers.count)")
        check("with nothing chosen the statement under the cursor has the current marker", markers.last?.entries.first?.isCurrent == true)
        if let token = markers.last?.entries.first(where: { $0.title == "b" })?.token { stage.editor.chooseMarker(token) }
        check("choosing a marker previews its part", target() == "b", target())
        try? await Task.sleep(nanoseconds: 50_000_000)
        check("... and its marker is the current one", stage.editor.gutterMarkers.last?.entries.first { $0.isCurrent }?.title == "b")
        if let token = stage.editor.gutterMarkers.first?.entries.first?.token { stage.editor.chooseMarker(token) }
        check("the marker of a plain query chooses that query, wherever the cursor is",
              stage.editor.currentPreviewTarget?.statementIndex == 0 && target() == "whole query" && stage.editor.targeting.isNarrowed, target())
        key(53, "\u{1B}")
        check("Esc lets the preview follow the cursor again", stage.editor.currentPreviewTarget?.statementIndex == 1)
        set("CREATE TABLE t AS SELECT 1;\nSELECT |2")
        try? await Task.sleep(nanoseconds: 300_000_000)
        check("a statement that is not a query has no marker", stage.editor.gutterMarkers.count == 1 && stage.editor.gutterMarkers.first?.lineStart == 28, "\(stage.editor.gutterMarkers.map(\.lineStart))")
        stage.editor.showsPreviewMarkers = false
        check("the markers can be switched off", stage.editor.gutterMarkers.isEmpty)
        stage.editor.showsPreviewMarkers = true
        // Statements that have to be run first.
        set("CREATE TABLE nope AS SELECT 1 AS x;\nSELECT x FROM nope WHERE x > 0|")
        try? await Task.sleep(nanoseconds: 1_300_000_000)
        await stage.editor.liveQuery.settle()
        try? await Task.sleep(nanoseconds: 100_000_000)
        check("a query that needs a statement above that was not run is not called wrong", view.errorMarks.isEmpty && stage.editor.previewNote?.hasPrefix("Depends on statements above") == true,
              "\(view.errorMarks.count) marks, note \(stage.editor.previewNote ?? "-")")
        check("... the statement above has its mark, and the button offers to run it", stage.editor.gutterRunMarks.first?.isNeeded == true && stage.editor.pendingRunTitle == "Run statements above",
              "\(stage.editor.gutterRunMarks), \(stage.editor.pendingRunTitle ?? "-")")
        let runsBefore = stage.recorder.runs.count
        stage.editor.runPending()
        check("the button asks the window to run the statements above", stage.recorder.runs.count == runsBefore + 1 && stage.recorder.runs.last?.map(\.text) == ["CREATE TABLE nope AS SELECT 1 AS x"])
        if let ran = stage.recorder.runs.last { stage.editor.noteExecuted(ran, succeeded: true) }
        try? await Task.sleep(nanoseconds: 300_000_000)
        check("once it was run its mark is a check mark", stage.editor.gutterRunMarks.first?.isDone == true)
        // insert(_:replacing:): one step of undo, the cursor behind it, the history kept.
        set("SELECT 1;\n|")
        stage.type("-- typed")
        try? await Task.sleep(nanoseconds: 30_000_000)
        stage.editor.insert("FROM customers", replacing: nil)
        check("insert puts text at the cursor and the cursor behind it", shown() == "SELECT 1;⏎-- typedFROM customers|", shown())
        stage.editor.insert("SELECT 2", replacing: NSRange(location: 0, length: 8))
        check("insert replaces a range", view.string.hasPrefix("SELECT 2;") && view.selectedRange().location == 8, shown())
        // (Steps of undo are closed by the run loop between events, which this check does not
        // have: that the history is kept and the insert can be undone is what can be seen here.)
        check("... and keeps the undo history", view.undoManager?.canUndo == true)
        stage.undo()
        check("... and can be undone", !view.string.contains("SELECT 2") && view.undoManager?.canRedo == true, view.string)
        // While the window restores what the session had: a missing name is not an error.
        stage.editor.isRestoringSession = true
        set("SELECT x FROM nope WHERE x > 0|")
        try? await Task.sleep(nanoseconds: 1_300_000_000)
        await stage.editor.liveQuery.settle()
        try? await Task.sleep(nanoseconds: 100_000_000)
        check("while the session is being restored a missing table is a calm note", view.errorMarks.isEmpty && stage.editor.previewNote == "Waiting for attached databases to be restored…",
              "\(view.errorMarks.count) marks, note \(stage.editor.previewNote ?? "-")")
        stage.editor.isRestoringSession = false
        try? await Task.sleep(nanoseconds: 1_300_000_000)
        await stage.editor.liveQuery.settle()
        try? await Task.sleep(nanoseconds: 100_000_000)
        check("when the restore is over the statement is looked at again by itself (here: the table is really missing)", view.errorMarks.count == 1, "\(view.errorMarks.count) marks, note \(stage.editor.previewNote ?? "-")")
        // The pane below shows a run's result: choosing the target that is the target already still tells the window.
        set(parts.replacingOccurrences(of: "SELECT x FROM a", with: "SELECT x| FROM a"))
        try? await Task.sleep(nanoseconds: 300_000_000)
        stage.editor.resultPaneShowsPreview = false
        let reportsBefore = stage.recorder.targets.count
        if let token = stage.editor.gutterMarkers.last?.entries.first?.token { stage.editor.chooseMarker(token) }
        check("with the pane on a run's result, choosing a marker is reported (so that the window shows the preview again)", stage.recorder.targets.count == reportsBefore + 1,
              "\(stage.recorder.targets.count - reportsBefore) reports")
        let reportsAfter = stage.recorder.targets.count
        if let token = stage.editor.gutterMarkers.last?.entries.first?.token { stage.editor.chooseMarker(token) }
        check("... also when it is the target already", stage.recorder.targets.count == reportsAfter + 1, "\(stage.recorder.targets.count - reportsAfter) reports")
        stage.editor.resultPaneShowsPreview = true
        let reportsShown = stage.recorder.targets.count
        if let token = stage.editor.gutterMarkers.last?.entries.first?.token { stage.editor.chooseMarker(token) }
        check("with the pane on the preview, choosing what is chosen already says nothing", stage.recorder.targets.count == reportsShown)
        key(53, "\u{1B}")
        // Restoring a tab: the target and the scroll position.
        set(parts.replacingOccurrences(of: "SELECT x FROM a", with: "SELECT x| FROM a"))
        key(125, "\u{F701}", [.command, .control])
        let reported = stage.editor.currentPreviewTarget
        key(53, "\u{1B}")
        if let reported {
            stage.editor.selectedRange = NSRange(location: 3, length: 0)
            check("a target that was reported can be chosen again", stage.editor.selectPreviewTarget(reported) && stage.editor.currentPreviewTarget == reported, target())
            var gone = reported
            gone.name = "no_such_cte"
            let before = stage.recorder.targets.count
            check("one that is not there any more falls back to the whole query, and says so",
                  !stage.editor.selectPreviewTarget(gone) && stage.editor.currentPreviewTarget?.kind == .wholeStatement && stage.recorder.targets.count > before, target())
            key(53, "\u{1B}")
        }
        stage.editor.text = EditorDemoSnapshots.longScript(lines: 400)
        stage.editor.scrollPosition = EditorScrollPosition(line: 120, column: 4)
        stage.editor.view.layoutSubtreeIfNeeded()
        // (No line of this text is wider than the view: there is nothing to scroll sideways.)
        check("the scroll position is set and read in lines", stage.editor.scrollPosition == EditorScrollPosition(line: 120, column: 0), "\(stage.editor.scrollPosition)")
        stage.editor.text = "SELECT " + (0..<200).map { "column_number_\($0)" }.joined(separator: ", ") + "\nFROM t"
        stage.editor.scrollPosition = EditorScrollPosition(line: 0, column: 40)
        check("... and sideways in characters", stage.editor.scrollPosition == EditorScrollPosition(line: 0, column: 40), "\(stage.editor.scrollPosition)")
        stage.editor.text = EditorDemoSnapshots.longScript(lines: 400)
        stage.editor.scrollPosition = EditorScrollPosition(line: 100_000, column: 0)
        check("... and stays inside the text", stage.editor.scrollPosition.line < 400 && stage.editor.scrollPosition.line > 300, "\(stage.editor.scrollPosition)")
        // Set before the view is in a window: kept, and applied when it is.
        let later = QueryEditorViewController(syntax: backend.engine.syntax, settings: EditorDemo.settings())
        later.text = EditorDemoSnapshots.longScript(lines: 400)
        later.scrollPosition = EditorScrollPosition(line: 50, column: 0)
        check("a position set before there is a window is kept", later.scrollPosition == EditorScrollPosition(line: 50, column: 0))
        let host = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 700, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        host.contentView = later.view
        later.view.frame = NSRect(x: 0, y: 0, width: 700, height: 400)
        later.view.layoutSubtreeIfNeeded()
        try? await Task.sleep(nanoseconds: 50_000_000)
        check("... and takes effect when the view is laid out in one", later.textView.visibleRect.minY > 100 && later.scrollPosition == EditorScrollPosition(line: 50, column: 0),
              "\(later.scrollPosition), top \(later.textView.visibleRect.minY)")
        // What the markers cost: looking for them in a script of 4,000 lines (500 statements).
        stage.editor.text = EditorDemoSnapshots.longScript(lines: 4_000)
        try? await Task.sleep(nanoseconds: 400_000_000)
        stage.type("x")
        let typing = stage.editor.lastMarkerTime
        try? await Task.sleep(nanoseconds: 400_000_000)
        print(String(format: "  markers: finding them for the visible statements takes %.2f ms, 150 ms after a keystroke (during the keystroke: nothing; last measured %.2f ms)",
                     stage.editor.lastMarkerTime * 1000, typing * 1000))
        set("SELECT *|")
        stage.editor.editorDropped(files: [URL(fileURLWithPath: "/tmp/it's here/trips.parquet")], at: 8)
        check("a file dropped on the text becomes FROM 'path'", view.string == "SELECT * FROM '/tmp/it''s here/trips.parquet'", view.string)
        await formatting(stage, check: { what, ok, got in check(what, ok, got) }, key: { code, characters, flags in key(code, characters, flags) },
                         set: { set($0) }, shown: { shown() })
        // The keys of every Mac text view, which the editor must not get in the way of.
        do {
            func command(_ name: String) { view.doCommand(by: NSSelectorFromString(name)) }
            func caret() -> Int { view.selectedRange().location }
            set("SELECT order_total, name FROM sales.orders\nWHERE a = 1|")
            let text = view.string as NSString
            let second = text.range(of: "WHERE").location
            command("moveToBeginningOfLine:")
            check("⌘← goes to the start of the line", caret() == second, "\(caret())")
            command("moveToEndOfLine:")
            check("⌘→ to its end", caret() == text.length, "\(caret())")
            command("moveToBeginningOfParagraph:")
            check("⌃A to the start of the line", caret() == second, "\(caret())")
            command("moveToEndOfParagraph:")
            check("⌃E to its end", caret() == text.length, "\(caret())")
            command("moveWordBackward:")
            check("⌥← goes back a word", caret() == text.length - 1, "\(caret())")
            command("moveToBeginningOfDocument:")
            command("moveWordForward:")
            command("moveWordForward:")
            check("⌥→ stops at the end of a name with an underscore, not inside it", caret() == text.range(of: "order_total").location + 11, "\(caret())")
            command("moveWordForwardAndModifySelection:")
            check("⇧⌥→ selects the next word", text.substring(with: view.selectedRange()) == ", name", text.substring(with: view.selectedRange()))
            view.setSelectedRange(NSRange(location: text.length, length: 0))
            command("deleteWordBackward:")
            check("⌥⌫ deletes the word before the cursor", view.string.hasSuffix("WHERE a = "), view.string)
            command("deleteToBeginningOfLine:")
            check("⌘⌫ deletes to the start of the line", view.string.hasSuffix("orders\n"), view.string)
            view.setSelectedRange(NSRange(location: 7, length: 0))
            command("deleteToEndOfParagraph:")
            check("⌃K deletes to the end of the line", view.string == "SELECT \n", view.string)
            set("SELECT a\nFROM t\nWHERE b|")
            check("a triple click takes the line", (view.string as NSString).substring(with: view.selectionRange(forProposedRange: NSRange(location: 11, length: 0), granularity: .selectByParagraph)) == "FROM t\n",
                  "\(view.selectionRange(forProposedRange: NSRange(location: 11, length: 0), granularity: .selectByParagraph))")
            // Undo, word by word, with nothing formatting in between.
            let mode = stage.editor.autoFormat
            stage.editor.autoFormat = .never
            set("|")
            for word in ["select", " ", "abc", " ", "from", " ", "t"] { stage.type(word) }
            var steps: [String] = []
            for _ in 0..<8 {
                stage.undo()
                steps.append(view.string)
                if view.string.isEmpty { break }
            }
            check("undo takes typing back a word at a time", steps == ["select abc from ", "select abc ", "select ", ""], "\(steps)")
            stage.editor.autoFormat = mode
        }
        // Moving by what the query says, renaming, and the fix of an error.
        do {
            let query = "WITH recent AS (SELECT * FROM notes n WHERE n.id > 1) SELECT r.id FROM recent r;\nSELECT 2;"
            set(query + "|")
            let text = query as NSString
            stage.editor.selectedRange = NSRange(location: text.range(of: "FROM recent").location + 7, length: 0)
            check("the CTE under the cursor can be renamed", stage.editor.renamableName == "recent", "\(String(describing: stage.editor.renamableName))")
            check("⌃⌘J goes to where it is defined", stage.editor.goToDefinition() && view.selectedRange() == NSRange(location: 5, length: 6), "\(view.selectedRange())")
            check("renaming changes every place, as one step", stage.editor.rename(to: "latest") && view.string.hasPrefix("WITH latest AS") && view.string.contains("FROM latest r;") && !view.string.contains("recent"), view.string)
            stage.endEvent()
            stage.undo()
            check("... which one undo takes back", view.string == query, view.string)
            stage.editor.selectedRange = NSRange(location: text.range(of: "n.id").location + 3, length: 0)
            key(124, "", [.control, .shift])
            key(124, "", [.control, .shift])
            check("⌃⇧→ grows the selection: the word, then what is inside the parentheses", text.substring(with: view.selectedRange()) == "SELECT * FROM notes n WHERE n.id > 1", text.substring(with: view.selectedRange()))
            key(123, "", [.control, .shift])
            check("⌃⇧← takes a step back", text.substring(with: view.selectedRange()) == "id", text.substring(with: view.selectedRange()))
            stage.editor.selectedRange = NSRange(location: 3, length: 0)
            stage.editor.editorNavigate(.nextStatement)
            check("⌥⌘↓ goes to the next statement", view.selectedRange().location == text.range(of: "SELECT 2").location, "\(view.selectedRange())")
            stage.editor.editorNavigate(.previousStatement)
            check("⌥⌘↑ back to the one before", view.selectedRange().location == 0, "\(view.selectedRange())")
            stage.editor.selectedRange = NSRange(location: text.range(of: "(SELECT").location + 1, length: 0)
            stage.editor.editorNavigate(.matchingBracket)
            check("⇧⌘\\ goes to the other bracket", view.selectedRange().location == text.range(of: "> 1)").location + 4, "\(view.selectedRange())")
        }
        // The signature of the call that is being typed.
        do {
            set("|")
            stage.type("SELECT strftime(")
            for _ in 0..<20 where stage.editor.shownSignature == nil { try? await Task.sleep(nanoseconds: 50_000_000) }
            check("inside a call its signature is shown, the first parameter in bold", stage.editor.shownSignature?.name == "strftime" && stage.editor.shownSignature?.parameter != nil, "\(String(describing: stage.editor.shownSignature))")
            let first = stage.editor.shownSignature?.parameter
            let card = stage.editor.documentationCardFrame
            let line = view.firstRect(forCharacterRange: NSRange(location: 7, length: 1), actualRange: nil)
            _ = line
            stage.type("name, ")
            check("behind a comma the next parameter", stage.editor.shownSignature?.parameter != nil && stage.editor.shownSignature?.parameter != first, "\(String(describing: stage.editor.shownSignature))")
            check("the tip does not cover the line being typed", card.maxY <= view.textContainerOrigin.y + 1 || card.minY >= view.textContainerOrigin.y + 14, "\(card)")
            stage.type("'%Y')")
            stage.type(" ")
            check("outside the call it is gone", stage.editor.shownSignature == nil, "\(String(describing: stage.editor.shownSignature))")
            if backend.scratch != nil {
                // DuckDB's own list of the ways to call a function.
                set("|")
                stage.type("SELECT substr(")
                for _ in 0..<20 where stage.editor.shownSignature == nil { try? await Task.sleep(nanoseconds: 50_000_000) }
                let ways = stage.editor.shownSignature?.ways ?? 0
                check("a function with several ways of calling shows which one of how many", ways > 1 && stage.editor.shownSignature?.way == 0, "\(String(describing: stage.editor.shownSignature))")
                key(125, "", [.control, .option])
                check("⌃⌥↓ shows the next way", stage.editor.shownSignature?.way == 1, "\(String(describing: stage.editor.shownSignature))")
                set("|")
                stage.type("FROM read_csv('a.csv', header = ")
                for _ in 0..<20 where stage.editor.shownSignature == nil { try? await Task.sleep(nanoseconds: 50_000_000) }
                check("an argument given by name is the one in bold", stage.editor.shownSignature?.parameter?.lowercased().hasPrefix("header") == true, "\(String(describing: stage.editor.shownSignature))")
                stage.editor.showDocumentation(at: 6, asked: true)
                try? await Task.sleep(nanoseconds: 300_000_000)
                check("the card of a function lists its ways of calling", stage.editor.shownDocumentation?.signature?.contains("read_csv(") == true, "\(String(describing: stage.editor.shownDocumentation?.signature?.prefix(120)))")
                key(53, "\u{1B}", [])
                set("SELECT 1|")
            }
            stage.editor.showsSignatureHelp = false
            stage.type(", length(")
            try? await Task.sleep(nanoseconds: 200_000_000)
            check("switched off, there is none", stage.editor.shownSignature == nil, "")
            stage.editor.showsSignatureHelp = true
        }
        // The fix an error carries (the mock's: no table nope, did you mean notes).
        if backend.scratch == nil {
            let live = stage.editor.isLivePreviewEnabled
            stage.editor.isLivePreviewEnabled = true
            set("SELECT * FROM nope|")
            for _ in 0..<40 where stage.editor.errorFixTitle == nil { try? await Task.sleep(nanoseconds: 100_000_000) }
            check("an error that proposes a name offers it as a fix", stage.editor.errorFixTitle == "Change to notes", "\(String(describing: stage.editor.errorFixTitle))")
            key(36, "\r", [.option])
            check("⌥↩ on its line applies it", view.string == "SELECT * FROM notes", view.string)
            stage.editor.isLivePreviewEnabled = live
        }
        // Pairs, through the keys.
        set("SELECT count|")
        stage.type("(")
        check("( brings its )", shown() == "SELECT count(|)", shown())
        stage.type("*")
        stage.type(")")
        check("typing ) where it is steps over it", shown() == "SELECT count(*)|", shown())
        stage.type(" ")
        stage.type("'")
        check("a quote brings its partner", shown().hasSuffix("'|'"), shown())
        key(51, "\u{7F}", [])
        check("Backspace in the empty pair deletes both", shown().hasSuffix("count(*) |") && !shown().contains("'"), shown())
        set("SELECT |amount + 1| FROM t".replacingOccurrences(of: "|", with: ""))
        stage.editor.selectedRange = (view.string as NSString).range(of: "amount + 1")
        stage.type("(")
        check("a selection is wrapped, and stays selected", view.string.hasPrefix("SELECT (amount + 1)") && (view.string as NSString).substring(with: view.selectedRange()) == "amount + 1", view.string)
        stage.editor.autoClosesPairs = false
        set("SELECT count|")
        stage.type("(")
        check("switched off, ( is just (", shown() == "SELECT count(|", shown())
        stage.editor.autoClosesPairs = true
        // A double click by tokens; the statement by command.
        set("SELECT order_total_2, 'paid in full' FROM t1;\nSELECT 2|")
        check("a double click takes a name with its digits and underscores",
              view.selectionRange(forProposedRange: NSRange(location: 10, length: 0), granularity: .selectByWord) == NSRange(location: 7, length: 13), "\(view.selectionRange(forProposedRange: NSRange(location: 10, length: 0), granularity: .selectByWord))")
        check("... on a quote, what is between the quotes",
              (view.string as NSString).substring(with: view.selectionRange(forProposedRange: NSRange(location: 22, length: 0), granularity: .selectByWord)) == "paid in full", "")
        stage.editor.selectedRange = NSRange(location: 3, length: 0)
        check("Select Statement takes the statement the cursor is in", stage.editor.selectStatement() && (view.string as NSString).substring(with: view.selectedRange()).hasPrefix("SELECT order_total_2") && !(view.string as NSString).substring(with: view.selectedRange()).contains("SELECT 2"), "\(view.selectedRange())")
        // Return and the list of suggestions.
        set("|")
        stage.type("select * from c")
        try? await Task.sleep(nanoseconds: 300_000_000)
        if stage.editor.isCompletionVisible {
            let before = view.string
            key(36, "\r", [])
            check("Return right after the letter that opened the list is a new line", view.string.hasPrefix(before) && view.string.contains("\n") && !stage.editor.isCompletionVisible, view.string)
        } else {
            check("the list opens for the first letter of a table", false, "")
        }
        set("|")
        stage.type("select * from c")
        try? await Task.sleep(nanoseconds: 300_000_000)
        stage.type("us")
        try? await Task.sleep(nanoseconds: 300_000_000)
        key(36, "\r", [])
        check("... and takes the row when more was typed", !view.string.hasSuffix("\n") && view.string.lowercased().contains("custom"), view.string)
        // An item of a select list, previewed alone.
        do {
            set("WITH s AS (SELECT region, amount * 2 AS doubled FROM sales) SELECT region, sum(doubled) AS revenue FROM s GROUP BY region|")
            let text = view.string as NSString
            let before = view.selectedRange()
            let item = text.range(of: "sum(doubled)").location + 5
            check("⌘-click on an item of a select list previews that item", stage.editor.editorCommandClick(at: item) && stage.editor.currentPreviewTarget?.kind == .expression
                  && stage.editor.currentPreviewTarget?.title == "expr: revenue" && view.selectedRange() == before, "\(String(describing: stage.editor.currentPreviewTarget))")
            check("... without a marker of its own in the gutter", !stage.editor.gutterMarkers.contains { $0.entries.contains { $0.title.hasPrefix("expr") } }, "")
            key(53, "\u{1B}", [])
            check("Esc goes back to the whole query", stage.editor.currentPreviewTarget?.kind == .wholeStatement, "\(String(describing: stage.editor.currentPreviewTarget))")
            stage.editor.selectedRange = text.range(of: "amount * 2")
            check("Preview Selection takes the expression that was selected", stage.editor.previewSelection() && stage.editor.currentPreviewTarget?.title == "expr: doubled", "\(String(describing: stage.editor.currentPreviewTarget))")
            key(53, "\u{1B}", [])
            stage.editor.selectedRange = NSRange(location: text.range(of: "FROM sales").location + 2, length: 0)
            check("... or the part the cursor is in", stage.editor.previewSelection() && stage.editor.currentPreviewTarget?.kind == .cte, "\(String(describing: stage.editor.currentPreviewTarget))")
            key(53, "\u{1B}", [])
        }
        // What a function is: the card under its name.
        do {
            func point(of character: Int) -> NSPoint {
                let screen = view.firstRect(forCharacterRange: NSRange(location: character, length: 1), actualRange: nil)
                return stage.window.convertPoint(fromScreen: NSPoint(x: screen.midX, y: screen.midY))
            }
            func mouse(_ type: NSEvent.EventType, at point: NSPoint, _ flags: NSEvent.ModifierFlags = []) -> NSEvent? {
                NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                   windowNumber: stage.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
            }
            set("SELECT region, sum(amount), count(*) FROM sales WHERE region IN ('a') GROUP BY region|")
            let text = view.string as NSString
            let sum = text.range(of: "sum").location + 1, count = text.range(of: "count").location + 2
            try? await Task.sleep(nanoseconds: 1_100_000_000)          // (not while typing: the text was just set)
            if let moved = mouse(.mouseMoved, at: point(of: sum)) { view.mouseMoved(with: moved) }
            check("the pointer on a function's name shows nothing at once", stage.editor.shownDocumentation == nil, "")
            try? await Task.sleep(nanoseconds: 900_000_000)
            check("... and after a moment what the function is", stage.editor.shownDocumentation?.signature?.hasPrefix("sum(") == true, "\(String(describing: stage.editor.shownDocumentation))")
            let card = stage.editor.documentationCardFrame
            let name = view.firstRect(forCharacterRange: NSRange(location: sum - 1, length: 3), actualRange: nil)
            check("... on a card under the name, inside the editor", card.minY > 0 && card.width > 60 && view.visibleRect.contains(card), "\(card) \(name)")
            if let moved = mouse(.mouseMoved, at: point(of: text.range(of: "region").location)) { view.mouseMoved(with: moved) }
            check("the pointer elsewhere takes the card away", stage.editor.shownDocumentation == nil, "")
            if let moved = mouse(.mouseMoved, at: point(of: text.range(of: "IN (").location)) { view.mouseMoved(with: moved) }
            try? await Task.sleep(nanoseconds: 800_000_000)
            check("IN ( is no function", stage.editor.shownDocumentation == nil, "\(String(describing: stage.editor.shownDocumentation))")
            let before = view.selectedRange()
            if let down = mouse(.leftMouseDown, at: point(of: count), .option) { view.mouseDown(with: down) }
            try? await Task.sleep(nanoseconds: 100_000_000)
            check("⌥-click on a function's name shows it at once, and the cursor stays", stage.editor.shownDocumentation?.name == "count" && view.selectedRange() == before, "\(String(describing: stage.editor.shownDocumentation))")
            key(53, "\u{1B}", [])
            check("Esc takes the card away", stage.editor.shownDocumentation == nil, "")
            // Tables and columns, from the catalog.
            set("SELECT c.lifetime_value FROM customers c|")
            try? await Task.sleep(nanoseconds: 300_000_000)            // (the catalog is read when the session is attached)
            let names = view.string as NSString
            stage.editor.showDocumentation(at: names.range(of: "customers").location + 2, asked: true)
            check("a table's card says what it is", stage.editor.shownDocumentation?.signature?.hasPrefix("main.customers") == true && stage.editor.shownDocumentation?.text?.contains("customer_id") == true, "\(String(describing: stage.editor.shownDocumentation))")
            stage.editor.showDocumentation(at: names.range(of: "lifetime_value").location + 2, asked: true)
            check("a column's card has its type", stage.editor.shownDocumentation?.signature == "customers.lifetime_value  DECIMAL(12,2)", "\(String(describing: stage.editor.shownDocumentation))")
            key(53, "\u{1B}", [])
            set("SELECT region, sum(amount), count(*) FROM sales WHERE region IN ('a') GROUP BY region|")
            stage.editor.showsHoverDocumentation = false
            if let moved = mouse(.mouseMoved, at: point(of: sum)) { view.mouseMoved(with: moved) }
            try? await Task.sleep(nanoseconds: 800_000_000)
            check("switched off, resting the pointer shows nothing", stage.editor.shownDocumentation == nil, "")
            stage.editor.selectedRange = NSRange(location: sum, length: 0)
            key(44, "?", [.command, .control, .shift])
            try? await Task.sleep(nanoseconds: 100_000_000)
            check("... and ⌃⌘? still does, for the function under the cursor", stage.editor.shownDocumentation?.name == "sum", "\(String(describing: stage.editor.shownDocumentation))")
            stage.type("x")
            check("typing takes the card away", stage.editor.shownDocumentation == nil, "")
            stage.editor.showsHoverDocumentation = true
            if let moved = mouse(.mouseMoved, at: point(of: count + 1)) { view.mouseMoved(with: moved) }
            try? await Task.sleep(nanoseconds: 700_000_000)
            check("right after typing the pointer's rest shows nothing", stage.editor.shownDocumentation == nil, "")
        }
        // What the window asked for: the line in an empty editor, the lines of the gutter, the cursor in view.
        set("|")
        check("an empty editor shows its one quiet line", view.showsPlaceholder && stage.editor.placeholder?.hasPrefix("Type a query") == true, "\(view.showsPlaceholder)")
        check("an empty text has one line in the gutter", stage.editor.gutterLineCount == 1, "\(stage.editor.gutterLineCount)")
        stage.type("s")
        check("... gone with the first character", !view.showsPlaceholder, "")
        key(51, "\u{7F}", [])
        check("... and back when the text is empty again", view.showsPlaceholder, view.string)
        stage.editor.placeholder = nil
        check("... and not at all when the window clears it", !view.showsPlaceholder, "")
        stage.editor.placeholder = "Type a query: results appear as you type. ⌘↩ runs it."
        set((1...300).map { "SELECT \($0);" }.joined(separator: "\n") + "|")
        check("the gutter has a number for every line", stage.editor.gutterLineCount == 300, "\(stage.editor.gutterLineCount)")
        view.scroll(.zero)
        stage.editor.revealCaret()
        if let layout = view.layoutManager {
            let caret = layout.lineFragmentRect(forGlyphAt: max(0, layout.numberOfGlyphs - 1), effectiveRange: nil).offsetBy(dx: 0, dy: view.textContainerOrigin.y)
            check("revealCaret() brings the cursor into view", view.visibleRect.minY <= caret.minY && caret.maxY <= view.visibleRect.maxY + 1, "\(view.visibleRect) \(caret)")
        }
        print("  \(failures == 0 ? "all keys do what they should" : "\(failures) FAILED")")
    }

    /// Formatting: the command, and the editor's own while typing, through the real text view.
    private static func formatting(_ stage: EditorDemoStage, check: @escaping (String, Bool, String) -> Void, key: @escaping (UInt16, String, NSEvent.ModifierFlags) -> Void,
                                   set: @escaping (String) -> Void, shown: @escaping () -> String) async {
        let view = stage.editor.textView
        let editor = stage.editor
        guard editor.hasFormatter else { return print("  (formatting is DuckDB's: checked with --real, not with the mock)") }
        // The command.
        set("select a, b from t where a > 1 and b;\nselect  2|")
        key(37, "l", [.command, .option])
        check("⌥⌘L formats the statement under the cursor", view.string == "select a, b from t where a > 1 and b;\nSELECT 2", view.string)
        key(37, "L", [.command, .option, .shift])
        check("⇧⌥⌘L formats the whole text", view.string == "SELECT a, b\nFROM t\nWHERE a > 1 AND b;\nSELECT 2", view.string)
        set("select a, b from t wh|ere a")
        editor.formatSQL(scope: .selectionOrStatement)
        check("the cursor stays in its word", shown() == "SELECT a, b⏎FROM t⏎WH|ERE a", shown())
        set("select from where (|")
        check("what does not parse is left alone, and that is said", !editor.formatSQL(scope: .all) && view.string == "select from where (" && editor.previewNote == "Not formatted: the statement does not parse",
              "\(view.string) / \(editor.previewNote ?? "-")")

        // While typing.
        editor.autoFormat = .asYouType
        editor.formatOnPaste = true
        set("|")
        stage.type("select a, b from t where a > 1 and b < 2 order by a desc;")
        check("a query takes its shape as it is typed", shown() == "SELECT a, b⏎FROM t⏎WHERE a > 1 AND b < 2⏎ORDER BY a DESC;|", shown())
        set("|")
        stage.type("select name, year from")
        check("the word under the cursor is as it was typed", shown() == "SELECT name, year from|", shown())
        stage.type(" ")
        check("... and takes its place and case when the space says it is done", shown() == "SELECT name, year⏎FROM |", shown())
        key(36, "\r", [])
        check("Return gives a new line that stays", shown() == "SELECT name, year⏎FROM ⏎|", shown())
        stage.type("t")
        // Backspace over what the formatter laid out.
        set("SELECT a⏎FROM t|".replacingOccurrences(of: "⏎", with: "\n"))
        view.setSelectedRange(NSRange(location: 9, length: 0))                    // before FROM
        key(51, "\u{7F}", [])
        check("Backspace before a clause goes to the end of the line above and deletes nothing", shown() == "SELECT a|⏎FROM t", shown())
        key(51, "\u{7F}", [])
        check("... and the next one deletes", shown() == "SELECT |⏎FROM t", shown())
        // A suggestion that is accepted is formatted like anything typed.
        set("|")
        stage.type("select customer_na")
        await editor.completionController.settle()
        key(48, "\t", [])
        stage.type(" from customers ")
        check("an accepted suggestion goes through the formatter", shown() == "SELECT customer_name⏎FROM customers |", shown())
        // Pasted text.
        set("|")
        editor.insert("select 1;select a,b from t where c", replacing: nil)
        check("pasted statements are formatted", view.string == "SELECT 1;\nSELECT a, b\nFROM t\nWHERE c", view.string)
        set("SELECT a⏎FROM t⏎WHERE |".replacingOccurrences(of: "⏎", with: "\n"))
        editor.insert("x in (select y from u)", replacing: nil)
        check("a pasted fragment is formatted with its statement", shown() == "SELECT a⏎FROM t⏎WHERE⏎    x IN (⏎        SELECT y⏎        FROM u⏎    )|", shown())
        // Composing a character (an input method) is not disturbed.
        set("select a from t |")
        view.setMarkedText("wher", selectedRange: NSRange(location: 4, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        check("nothing is formatted while a character is being composed", view.string == "select a from t wher", view.string)
        view.insertText("where", replacementRange: NSRange(location: NSNotFound, length: 0))
        stage.type(" x")
        check("... and afterwards it is", shown() == "SELECT a⏎FROM t⏎WHERE x|", shown())
        // Undo.
        set("|")
        stage.type("select a from t ")
        let formatted = view.string
        var steps: [String] = []
        while view.undoManager?.canUndo == true, steps.count < 40 {
            stage.undo()
            steps.append(view.string.replacingOccurrences(of: "\n", with: "⏎"))
        }
        print("  undo, step by step: \(steps)\(EditorDemoStage.groupsStayOpen ? "   (steps of undo could not be closed here)" : "")")
        check("undo takes back what was typed and what the formatter did as steps of their own, down to nothing",
              steps == ["SELECT a⏎FROM ", "SELECT a from ", "SELECT a ", "SELECT ", "select ", ""], "\(steps)")
        var redone = 0
        while view.undoManager?.canRedo == true, redone < 60 { stage.undo(redo: true); redone += 1 }
        check("redo brings the formatted text", view.string == formatted, view.string)
        // Overruling the formatter: its step is undone, and it keeps out of that statement.
        set("|")
        stage.type("select a from ")
        stage.undo()
        check("⌘Z right after the formatter's step takes back just that", view.string == "SELECT a from ", view.string)
        view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
        stage.type("t where x ")
        check("... and the statement is then left as it is typed", view.string == "SELECT a from t where x ", view.string)
        stage.type(";\nselect b from u ")
        check("... until the cursor is in another one", view.string == "SELECT a from t where x ;\nSELECT b\nFROM u ", view.string)
        // -- fmt: off
        set("-- fmt: off\n|")
        stage.type("select   a   from t ")
        check("a statement under -- fmt: off is left alone", view.string == "-- fmt: off\nselect   a   from t ", view.string)
        // Moving away finishes the word.
        set("|")
        stage.type("select a from t where")
        view.setSelectedRange(NSRange(location: 0, length: 0))
        check("a word the cursor leaves is finished", view.string == "SELECT a\nFROM t\nWHERE", view.string)

        // At the end of a statement only.
        editor.autoFormat = .onStatementEnd
        set("|")
        stage.type("select a from t")
        check("with formatting at the end of a statement, typing is left alone", view.string == "select a from t", view.string)
        stage.type(";")
        try? await Task.sleep(nanoseconds: 50_000_000)
        check("... until its semicolon is typed", shown() == "SELECT a⏎FROM t;|", shown())
        stage.endEvent()
        stage.undo()
        check("⌘Z then takes back the formatting only", view.string == "select a from t;", view.string)
        try? await Task.sleep(nanoseconds: 50_000_000)
        view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
        key(51, "\u{7F}", [])
        stage.type(";")
        try? await Task.sleep(nanoseconds: 50_000_000)
        stage.endEvent()
        check("a formatting that was undone is not done again for that statement", view.string == "select a from t;", view.string)
        // An edit: a condition is added before the semicolon, and the semicolon typed again.
        view.setSelectedRange(NSRange(location: (view.string as NSString).length - 1, length: 0))
        stage.type(" where a")
        view.deleteForward(nil)
        stage.type(";")
        try? await Task.sleep(nanoseconds: 50_000_000)
        stage.endEvent()
        check("... until it is edited", view.string == "SELECT a\nFROM t\nWHERE a;", view.string)
        // Before running.
        editor.autoFormat = .onRun
        set("select a from t|")
        key(36, "\r", .command)
        check("with formatting before a run, ⌘↩ formats and then asks for the run", view.string == "SELECT a\nFROM t" && stage.recorder.runs.last?.map(\.text) == ["SELECT a\nFROM t"], view.string)

        // Formatting is not an edit: no new preview, and what was run stays run.
        editor.autoFormat = .never
        editor.isLivePreviewEnabled = true
        set("create table t2 as select 1 as a;\nselect * from customers where true|")
        try? await Task.sleep(nanoseconds: 400_000_000)
        await editor.liveQuery.settle()
        editor.noteExecuted([editor.snapshot.statements[0]], succeeded: true)
        try? await Task.sleep(nanoseconds: 300_000_000)
        let calls = editor.liveQuery.engineCalls
        editor.formatSQL(scope: .all)
        try? await Task.sleep(nanoseconds: 500_000_000)
        await editor.liveQuery.settle()
        check("formatting asks the engine for nothing", editor.liveQuery.engineCalls == calls && view.string.contains("FROM customers"), "\(editor.liveQuery.engineCalls - calls) calls")
        check("... and a statement that was run is still marked as run", editor.gutterRunMarks.first?.isDone == true, "\(editor.gutterRunMarks)")
        editor.isLivePreviewEnabled = false
        editor.autoFormat = .never
        editor.formatOnPaste = false
    }

    private static func completion(_ backend: EditorDemo.Backend) async {
        print("\ncompletion")
        let stage = EditorDemoStage(backend: backend, size: NSSize(width: 900, height: 500), dark: false)
        stage.editor.isLivePreviewEnabled = false
        stage.editor.text = "SELECT * FROM customers c JOIN sales.orders o USING (customer_id) WHERE "
        stage.editor.selectedRange = NSRange(location: (stage.editor.text as NSString).length, length: 0)
        await stage.rest(0.2)
        var keystrokes: [TimeInterval] = [], answers: [TimeInterval] = [], counts: [Int] = []
        for word in ["customer_na", "ord", "cou", "lif"] {
            for character in word {
                let started = ProcessInfo.processInfo.systemUptime
                keystrokes.append(timed { stage.type(String(character)) })
                counts.append(stage.editor.completionController.items.count)
                await stage.editor.completionController.settle()
                answers.append(ProcessInfo.processInfo.systemUptime - started)
            }
            stage.type(" AND ")
            await stage.editor.completionController.settle()
        }
        print("  a keystroke with the list open (tokenize, colour, filter, lay out the list): \(milliseconds(median(keystrokes))) median, \(milliseconds(keystrokes.max() ?? 0)) worst, on the main thread")
        print("  until the engine's answer for that keystroke is merged in: \(milliseconds(median(answers))) median, \(milliseconds(answers.max() ?? 0)) worst")
        print("  rows in the list right after the keystroke, before any answer: \(counts)")
        print("  answers of the engine dropped as stale: \(stage.editor.completionController.droppedAnswers)")
    }

    private static func preview(_ backend: EditorDemo.Backend, real: Bool) async {
        print("\nlive preview (debounce 150 ms, budget 400 ms, 1,000 rows)")
        let stage = EditorDemoStage(backend: backend, size: NSSize(width: 900, height: 500), dark: false)
        let recorder = stage.recorder
        func measure(_ title: String, _ text: String, edits: [String]) async {
            stage.editor.text = text
            stage.editor.selectedRange = NSRange(location: (text as NSString).length, length: 0)
            _ = await recorder.settled(after: 0)
            await stage.rest(0.1)
            var totals: [TimeInterval] = [], engine: [TimeInterval] = []
            var last = ""
            for edit in edits {
                let count = recorder.states.count
                let started = ProcessInfo.processInfo.systemUptime
                stage.type(edit)
                guard let settled = await recorder.settled(after: count) else { last = "no answer"; break }
                totals.append(settled.time - started)
                if case .result(_, _, let elapsed) = settled.state { engine.append(elapsed) }
                last = EditorDemo.describe(settled.state)
            }
            print("  \(title): keystroke to state \(milliseconds(median(totals))) median (\(milliseconds(totals.max() ?? 0)) worst), of which the engine \(milliseconds(median(engine)));  last: \(last)")
        }
        await measure("a small query", "SELECT customer_name, country FROM customers WHERE customer_id < 1", edits: ["0", "0", "0", "1", "2", "3"])
        if real {
            await measure("a join of 1.2 million rows with a group", "SELECT c.country, count(*), sum(o.order_total) FROM sales.orders o JOIN customers c USING (customer_id) GROUP BY ALL HAVING count(*) > 1",
                          edits: ["0", "0", "1", "2", "3"])
            await measure("a query over the time budget", "SELECT count(*) FROM range(100000000) a, range(100) b WHERE a.range + b.range > 1", edits: ["0", "1"])
            // Typing over a preview that is running: how long until the next answer.
            stage.editor.text = "SELECT count(*) FROM range(100000000) a, range(100) b WHERE a.range + b.range > 1"
            try? await Task.sleep(nanoseconds: 300_000_000)           // the heavy preview is running now
            let count = recorder.states.count
            let started = ProcessInfo.processInfo.systemUptime
            stage.editor.text = "SELECT 42"
            if let settled = await recorder.settled(after: count) {
                print("  replacing a preview that is running with SELECT 42: its state after \(milliseconds(settled.time - started)) (150 ms of it the debounce);  \(EditorDemo.describe(settled.state))")
            }
        } else {
            await measure("a statement the mock makes slow", "SELECT * FROM slow WHERE x = 1", edits: ["0"])
            await measure("a mistake", "SELECT * FROM nope WHERE x = 1", edits: ["0", "1"])
        }
        print("  calls of the engine: \(stage.editor.liveQuery.engineCalls), answers dropped as stale: \(stage.editor.liveQuery.droppedAnswers)")
    }
}
