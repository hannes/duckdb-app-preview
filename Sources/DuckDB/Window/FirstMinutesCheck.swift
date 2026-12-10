// `DuckDB --render-shots <dir> --home <dir> --session-check first-minutes`, then `first-minutes-again`: what a
// person who has never had the app does in the first minutes, from end to end, in a home with nothing in it and
// with the settings nobody has touched: the first window, the conversation without a model, the download of the
// model that is offered for this Mac (paused, gone on with, checked), a first file, a first question, a first
// chart, the SQL editor, the terminal, a quit while a statement runs; and after the next launch, everything back.
//
// The list of models is the real one over a folder of the check's home, with the catalogue's own entries; only
// where the files come from and how large they are is the check's (a web server on 127.0.0.1 inside this process
// that hands out a small file under each entry's name: nothing is fetched from the network, no model is run).
// Who answers is the scripted stand-in. A picture is taken at every step (first-NN-<step>.png), and what each
// window says is printed beside it, for whoever reads the run as a new person would.
import AppKit
import Assistant
import AssistantLlama
import CryptoKit
import DuckDBEngine
import LauncherCore
import Network
import Workbench

/// One file for every request, with ranges, at a pace that leaves time to look.
private final class SmallFileServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "first minutes server")
    private let body: Data
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private(set) var port: UInt16 = 0
    /// Seconds between two pieces of 64 KB.
    private let pace: Double

    init(_ body: Data, pace: Double) async throws {
        self.body = body
        self.pace = pace
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        let started = AsyncStream<Bool>.makeStream()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: started.continuation.yield(true)
            case .failed, .cancelled: started.continuation.yield(false)
            default: break
            }
        }
        listener.start(queue: queue)
        var ready = false
        for await answer in started.stream { ready = answer; break }
        guard ready, let port = listener.port?.rawValue else { throw Shots.Failure(description: "first minutes: no web server on this Mac") }
        self.port = port
    }

    func stop() {
        listener.cancel()
        for connection in lock.withLock({ connections }) { connection.forceCancel() }
    }

    private func accept(_ connection: NWConnection) {
        lock.withLock { connections.append(connection) }
        connection.start(queue: queue)
        read(connection, Data())
    }

    private func read(_ connection: NWConnection, _ soFar: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var all = soFar
            if let data { all.append(data) }
            if let end = all.range(of: Data("\r\n\r\n".utf8)) {
                self.answer(connection, String(decoding: all[..<end.lowerBound], as: UTF8.self))
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                self.read(connection, all)
            }
        }
    }

    private func answer(_ connection: NWConnection, _ head: String) {
        var from = 0
        for line in head.components(separatedBy: "\r\n").dropFirst() where line.lowercased().hasPrefix("range:") {
            from = Int(line.dropFirst("range:".count).trimmingCharacters(in: .whitespaces).dropFirst("bytes=".count).dropLast()) ?? 0
        }
        from = min(max(0, from), body.count)
        var text = from > 0 ? "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(from)-\(body.count - 1)/\(body.count)\r\n" : "HTTP/1.1 200 OK\r\n"
        text += "Content-Type: application/octet-stream\r\nContent-Length: \(body.count - from)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(text.utf8), completion: .contentProcessed { [weak self] _ in self?.send(connection, from: from) })
    }

    private func send(_ connection: NWConnection, from: Int) {
        guard from < body.count else {
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        let end = min(body.count, from + 65_536)
        connection.send(content: body.subdata(in: from..<end), completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { return }
            self.queue.asyncAfter(deadline: .now() + self.pace) { self.send(connection, from: end) }
        })
    }
}

extension Shots {
    /// What the person was left with when the app quit, for the launch after it.
    private struct FirstMinutes: Codable {
        var model: String
        var questions: [String]
        var editorText: String
        var views: [String]
    }

    /// A file that is a model as far as its first bytes go (no model is ever run).
    private static let smallModel: Data = {
        var weights = Data("GGUF".utf8)
        weights.append(contentsOf: [3, 0, 0, 0])
        weights.append(Data((0..<6_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 9) }))
        return weights
    }()

    /// The catalogue as the app has it, every entry as large as the small file and with that file's checksum.
    private static var smallCatalogue: [LlamaCatalogueModel] {
        let sum = SHA256.hash(data: smallModel).map { String(format: "%02x", $0) }.joined()
        return LlamaCatalogue.models.map { model in
            var model = model
            model.sha256 = sum
            model.entry.downloadBytes = Int64(smallModel.count)
            return model
        }
    }

    private static let firstScripts: [MockAssistant.Rule] = [
        .words("penguin", "bar chart", script: MockScript([
            DemoScripts.plot("FROM files.penguins\nSELECT species, count(*) AS penguins\nGROUP BY ALL\nORDER BY penguins DESC",
                             #"{"mark": "bar", "encoding": {"x": {"field": "species", "type": "nominal", "sort": null, "axis": {"labelAngle": 0}}, "y": {"field": "penguins", "type": "quantitative"}}}"#),
            .say("Adelie penguins are the most numerous of the three species, Chinstrap the fewest:\n\n{{result:$last}}"),
        ])),
        .words("species", script: MockScript([
            .think("The species is a column of the penguins. A count for each will do."),
            .call(ToolName.listTables, [:]),
            .call(ToolName.runQuery, ["sql": "SELECT species, count(*) AS penguins\nFROM files.penguins\nGROUP BY ALL\nORDER BY penguins DESC"]),
            .say("There are three species. Adelie penguins are the most numerous:\n\n{{result:$last}}"),
        ])),
    ]
    private static let firstLook = MockScript([
        .think("I should look at what is in the file before saying anything."),
        .call(ToolName.listTables, [:]),
        .call(ToolName.describeTable, ["name": "penguins"]),
        .call(ToolName.runQuery, ["sql": "SELECT count(*) AS penguins, count(DISTINCT species) AS species, count(DISTINCT island) AS islands FROM files.penguins"]),
        .say("The file has one row for each penguin that was measured: its species, the island, the bill, the flipper, the body mass, the sex and the year.\n\n{{result:$last}}"),
    ])

    /// Everything a window says, as a person reads it: the labels, the buttons with their titles, the fields.
    private static func words(in window: NSWindow) -> [String] {
        func shown(_ view: NSView) -> Bool { !view.isHiddenOrHasHiddenAncestor && view.alphaValue > 0 }
        func read(_ view: NSView) -> [String] {
            guard shown(view) else { return [] }
            var said: [String] = []
            if let button = view as? NSButton {
                let title = button.title.isEmpty ? (button.accessibilityLabel() ?? "") : button.title
                if !title.isEmpty { said.append("[\(title)\(button.isEnabled ? "" : ", dimmed")]") }
            } else if let field = view as? NSTextField {
                if !field.stringValue.isEmpty { said.append(field.stringValue) } else if let hint = field.placeholderString, !hint.isEmpty, field.isEditable { said.append("(\(hint))") }
            } else if let text = view as? NSTextView {
                if !text.string.isEmpty { said.append("«\(text.string.prefix(300))»") }
            } else if let segments = view as? NSSegmentedControl {
                said.append("[" + (0..<segments.segmentCount).map { (segments.label(forSegment: $0) ?? "").isEmpty ? (segments.toolTip(forSegment: $0) ?? "?") : segments.label(forSegment: $0)! }.joined(separator: " | ") + "]")
            }
            return said + view.subviews.flatMap(read)
        }
        return (window.contentView?.superview ?? window.contentView).map(read) ?? []
    }

    private static func button(_ title: String, in window: NSWindow) -> NSButton? {
        func find(_ view: NSView) -> NSButton? {
            if view.isHiddenOrHasHiddenAncestor { return nil }
            if let button = view as? NSButton, button.title == title { return button }
            return view.subviews.lazy.compactMap(find).first
        }
        return window.contentView.flatMap(find)
    }

    static func firstMinutesCheck(_ phase: String, _ options: Options) async throws {
        guard Surroundings.homeIsIsolated else { throw Failure(description: "first minutes: only with a home directory of its own (CFFIXED_USER_HOME, HOME)") }
        let again = phase == "first-minutes-again"
        var failures: [String] = []
        func expect(_ holds: Bool, _ what: @autoclosure () -> String) { if !holds { failures.append(what()); print("first minutes: WRONG: \(what())") } }
        let expectationFile = options.home.appendingPathComponent("first-minutes.json")
        if !again {
            for name in ["Session", "Tabs", "results", "scratch", "Models"] { try? FileManager.default.removeItem(at: options.home.appendingPathComponent(name)) }
        }

        // The app's own parts, with nothing set: the settings of a new person, the real list of models.
        let server = try await SmallFileServer(smallModel, pace: 0.05)
        var download = LlamaDownloadSettings()
        let port = server.port
        download.address = { URL(string: "http://127.0.0.1:\(port)/\($0.repository)/resolve/\($0.commit)/\($0.file)")! }
        let catalogue = smallCatalogue
        let library = LlamaModelLibrary(directory: options.home.appendingPathComponent("Models", isDirectory: true), catalogue: catalogue, downloadSettings: download)
        let scripted = MockAssistant(library: MockModelLibrary(physicalMemory: ProcessInfo.processInfo.physicalMemory, ready: Set(catalogue.map(\.entry.id)), entries: catalogue.map(\.entry)),
                                     rules: firstScripts, fallback: firstLook)
        let services = AskServices(assistant: scripted, library: library, knowledge: InMemoryKnowledgeSource(), settings: AskSettings())
        let appSettings = AppSettings()
        let settings = WorkbenchSettings()
        let base = try environment(options, appSettings: appSettings)
        let coordinator = WorkbenchCoordinator(appSettings: appSettings, settings: settings) {
            var made = base
            made.settings = settings
            made.ask = services
            let store = SessionStore(directory: options.home.appendingPathComponent("Session"))
            let tabs = TabStore(directory: options.home.appendingPathComponent("Tabs"))
            tabs.backing = store
            made.tabStore = tabs
            made.sessionStore = store
            return made
        }
        coordinator.placeWindow = { place($0, size: NSSize(width: 1180, height: 760)) }
        guard let setup = services.setup else { throw Failure(description: "first minutes: no list of models") }
        var number = again ? 50 : 0
        func picture(_ window: NSWindow, _ step: String) throws {
            number += 1
            let name = String(format: "first-%02d-%@", number, step)
            // (On a display that sleeps no animation runs: the sidebar stands where its rule has it.)
            // The same for the pane of results, whose slide lays the editor out as it goes: placed for the size it has.
            if let controller = coordinator.windows.first(where: { $0.window === window }) {
                controller.settleSidebarForShots()
                controller.queryArea.editor?.view.needsLayout = true
                window.contentView?.layoutSubtreeIfNeeded()
            }
            if window.isSheet, let view = window.contentView, let drawn = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                // (A sheet that has not slid out yet has no picture as a window: its view, as it draws itself.)
                view.layoutSubtreeIfNeeded()
                view.cacheDisplay(in: view.bounds, to: drawn)
                guard let data = drawn.representation(using: .png, properties: [:]) else { throw Failure(description: "no picture of \(name)") }
                try data.write(to: options.directory.appendingPathComponent(name + ".png"))
            } else {
                try capture(window, name, in: options)
            }
            print("first minutes: \(name) says: " + words(in: window).joined(separator: " ¦ "))
            fflush(stdout)
        }

        guard coordinator.openFirstWindow(testInput: []) else { throw Failure(description: "first minutes: a launch opened no window") }
        try await settle(coordinator)
        let window = coordinator.windows[0]
        try await wait("the list of models") { setup.isLoaded }
        await pause(0.6)
        // (As with the app's own model: it looks around with tools before it answers.)
        window.model.forEveryConversation { $0.usesToolSession = true }

        if again {
            // The launch after the quit: everything is back.
            let left = try JSONDecoder().decode(FirstMinutes.self, from: Data(contentsOf: expectationFile))
            await window.model.waitForCatalog()
            await pause(0.5)
            try picture(window.window, "launched-again")
            expect(coordinator.windows.count == 1, "\(coordinator.windows.count) windows came back")
            expect(setup.activeModel?.name == left.model, "the model in use is \(setup.activeModel?.name ?? "none"), it was \(left.model)")
            expect(window.machine.mode == .editor && window.surfaces.surface == .sql, "the window came back in \(window.machine.mode) on \(window.surfaces.surface); it was left in the SQL editor")
            expect(window.model.selectedTab?.text == left.editorText && window.queryArea.editor?.text == left.editorText, "the editor's text is \(window.model.selectedTab?.text ?? "nothing")")
            expect(window.model.selectedTab?.isRunning == false, "the statement that ran at the quit runs again by itself")
            let conversation = window.model.ask
            expect(conversation.turns.map(\.question) == left.questions, "the conversation's turns are \(conversation.turns.map(\.question)), they were \(left.questions)")
            expect(conversation.turns.allSatisfy { $0.state == .finished }, "the turns came back as \(conversation.turns.map(\.state))")
            for turn in conversation.turns {
                for block in turn.dataBlocks {
                    let rows = conversation.slot(for: block.id)?.base.rowCount ?? -1
                    expect(rows > 0, "the rows of \(block.id) under \"\(turn.question)\" did not come back (\(rows))")
                }
            }
            await window.model.waitForCatalog()
            let views = Set(await fileViewNames(window))
            expect(Set(left.views).isSubset(of: views), "the views of the files are \(views.sorted()), they were \(left.views)")
            // The sidebar as it was left: the row of the files open, the file's view in it.
            await pause(0.5)
            expect(window.sidebar.rowsForShots.contains { $0.hasSuffix(" penguins") }, "the sidebar came back without the file's view in sight (it was open at the quit): \(window.sidebar.rowsForShots)")
            window.chooseSegmentForChecks(0)
            await pause(0.6)
            window.surfaces.ask?.scrollToEndForShots()
            await pause(0.3)
            try picture(window.window, "conversation-again")
            expect(chartShows(window, conversation.turns.last { $0.question.contains("bar chart") }), "the chart of the last answer is not shown after the launch")
            // And it answers: the model is there, the file is known.
            window.surfaces.ask?.setQuestion("How many penguins are there of each species?")
            window.surfaces.ask?.send(nil)
            await conversation.waitUntilIdle()
            expect(conversation.turns.last?.state == .finished && conversation.turns.last?.dataBlocks.count == 1, "a question after the launch ended as \(String(describing: conversation.turns.last?.state)): \(conversation.turns.last?.failure ?? "")")
            await pause(0.5)
            try picture(window.window, "asked-again")
            server.stop()
            print(failures.isEmpty ? "first minutes: PASSED (the launch after)" : "shots: FAILED: first minutes: \(failures.count) wrong")
            if !failures.isEmpty { throw Failure(description: "first minutes: " + failures.joined(separator: "; ")) }
            return
        }

        // 1. The first window of a first launch.
        try picture(window.window, "first-window")
        print("first minutes: the first window is \"\(window.window.title)\", \(window.reference.kind), mode \(window.machine.mode), surface \(window.surfaces.surface), offer \(window.surfaces.showsOfferForShots), sidebar collapsed \(window.sidebarIsCollapsedForState)")
        expect(setup.activeModel == nil && setup.offer != nil, "a new person is offered no model: \(setup.rows.map { "\($0.entry.name): \($0.status)" })")
        guard let offered = setup.recommended else { throw Failure(description: "first minutes: no model is recommended for this Mac (\(setup.memoryLine))") }
        print("first minutes: offered for this Mac: \(offered.entry.name) (\(setup.memoryLine))")

        // 2. The conversation without a model.
        window.chooseSegmentForChecks(0)
        await pause(0.5)
        try picture(window.window, "ask-without-a-model")
        expect(window.surfaces.surface == .ask, "the switch's first segment did not show the conversation")
        expect(window.surfaces.ask?.input.isEditable == false, "a question can be typed without a model")

        // 3. The download that is offered, by its button; paused and gone on with; the list of models meanwhile.
        guard let get = button("Download", in: window.window) else { throw Failure(description: "first minutes: the conversation without a model has no Download button") }
        get.performClick(nil)
        func state() -> ModelState { setup.rows.first { $0.id == offered.id }?.state ?? .notDownloaded }
        try await wait("the download to begin") { (state().fraction ?? 0) > 0.15 }
        try picture(window.window, "download-under-way")
        guard let hold = button("Pause", in: window.window) else { throw Failure(description: "first minutes: a download under way has no Pause button") }
        hold.performClick(nil)
        try await wait("the download to pause") { if case .downloading(_, _, true) = state() { return true } else { return false } }
        await pause(0.4)
        try picture(window.window, "download-paused")
        let kept = state().fraction ?? 0
        window.showModels()
        try await wait("the list of models") { window.window.attachedSheet != nil }
        await pause(0.5)
        if let sheet = window.window.attachedSheet {
            try picture(sheet, "models-while-paused")
            // The line of sizes is whole on one line in every row, beside the buttons of a download too, and with
            // the sizes of the real files (the check's are small).
            func rowViews(_ view: NSView) -> [ModelRowView] { ((view as? ModelRowView).map { [$0] } ?? []) + view.subviews.flatMap(rowViews) }
            let views = sheet.contentView.map(rowViews) ?? []
            guard views.count >= 2 else { throw Failure(description: "first minutes: the list of models has \(views.count) rows") }
            for view in views {
                let real = view.factsForChecks.replacingOccurrences(of: ByteText.size(Int64(smallModel.count)) + " download", with: "22.0 GB download")
                guard view.factsFitOneLineForChecks(), view.factsFitOneLineForChecks(real) else {
                    throw Failure(description: "first minutes: the sizes of \(view.row.entry.name) do not fit on one line: \(real)")
                }
            }
            if let done = button("Done", in: sheet) { done.performClick(nil) } else { window.window.endSheet(sheet) }
        }
        try await wait("the list to close") { window.window.attachedSheet == nil }
        guard let resume = button("Resume", in: window.window) else { throw Failure(description: "first minutes: a paused download has no Resume button") }
        resume.performClick(nil)
        try await wait("the download to go on") { if case .downloading(_, _, false) = state() { return (state().fraction ?? 0) > kept } else { return state().isReady } }
        expect((state().fraction ?? 1) >= kept, "the download began again from the start after a pause")
        try await wait("the model to be ready", timeout: 60) { state().isReady }
        try await wait("the model to be in use") { setup.activeModel?.id == offered.id }
        await pause(0.6)
        try picture(window.window, "model-ready")
        expect(window.surfaces.ask?.startPage != nil && window.surfaces.ask?.input.isEditable == true, "with the model ready the conversation shows no start page")
        expect(FileManager.default.fileExists(atPath: options.home.appendingPathComponent("Models").appendingPathComponent(catalogue.first { $0.entry.id == offered.id }?.file ?? "none").path), "the model's file is not in the folder of models")

        // 4. A first file, dropped on the conversation.
        let sample = AskSample.penguins(resources: Bundle.main.resourceURL)?.files.first ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath + "/build/demo/penguins/penguins.parquet")
        let file = options.home.appendingPathComponent("penguins.parquet")
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.copyItem(at: sample, to: file)
        let conversation = window.model.ask
        guard window.surfaces.ask?.dropped([file]) == true else { throw Failure(description: "first minutes: the conversation did not take a dropped file") }
        await pause(0.15)
        try picture(window.window, "file-being-looked-at")
        await conversation.waitUntilIdle()
        await pause(0.6)
        try picture(window.window, "first-file")
        expect(conversation.turns.count == 1 && conversation.turns[0].state == .finished, "the dropped file's turn ended as \(conversation.turns.map(\.state)): \(conversation.turns.last?.failure ?? "")")

        // 5. A first question, typed and sent with the field's own action.
        window.surfaces.ask?.setQuestion("How many penguins are there of each species?")
        window.surfaces.ask?.send(nil)
        await conversation.waitUntilIdle()
        await pause(0.6)
        window.surfaces.ask?.scrollToLastTurn()
        await pause(0.3)
        try picture(window.window, "first-question")
        expect(conversation.turns.count == 2 && conversation.turns[1].state == .finished && conversation.turns[1].dataBlocks.count == 1, "the first question ended as \(conversation.turns.map(\.state)): \(conversation.turns.last?.failure ?? "")")

        // 6. A first chart.
        window.surfaces.ask?.setQuestion("Show the penguins of each species as a bar chart")
        window.surfaces.ask?.send(nil)
        await conversation.waitUntilIdle()
        await pause(0.8)
        window.surfaces.ask?.scrollToLastTurn()
        await pause(0.4)
        try picture(window.window, "first-chart")
        expect(conversation.turns.count == 3 && conversation.turns[2].state == .finished, "the chart's turn ended as \(conversation.turns.map(\.state)): \(conversation.turns.last?.failure ?? "")")
        expect(chartShows(window, conversation.turns.last { $0.question.contains("bar chart") }), "the answer with a chart shows no chart")

        // 7. The SQL editor: what is there for somebody who has only asked so far; a statement of their own.
        window.chooseSegmentForChecks(1)
        await pause(0.8)
        await window.model.waitForCatalog()
        try picture(window.window, "sql-first-look")
        let views = await fileViewNames(window)
        expect(views.contains("files.penguins"), "the dropped file is no view in the SQL editor: \(views)")
        // (By the file's name alone, as somebody would who has only seen "penguins.parquet": what the app says to that.)
        setText(window, "SELECT island, count(*) AS penguins FROM penguins GROUP BY ALL ORDER BY penguins DESC;")
        try await runAndWait(window)
        await pause(0.6)
        try picture(window.window, "sql-by-the-file-name")
        let places = window.queryArea.editor?.errorWordsPlacesForChecks ?? []
        expect(!places.isEmpty && places.allSatisfy { $0 == "beside" || $0 == "below" }, "the statement failed and the editor has the words of the error \(places): a red line under a name and nothing said")
        expect(window.queryArea.editor?.runErrorBesideForChecks?.contains("files.penguins") == true,
               "a statement that names the file's view without its database is not told the name: \(window.queryArea.editor?.runErrorBesideForChecks ?? "no error beside the line")")
        setText(window, "SELECT island, count(*) AS penguins FROM files.penguins GROUP BY ALL ORDER BY penguins DESC;")
        try await runAndWait(window)
        try await waitForRows(window)
        try picture(window.window, "sql-first-result")
        // 8. The terminal, and back (the question about the client that runs is answered "End Session and Switch").
        window.chooseSegmentForChecks(2)
        try await wait("the terminal's client", timeout: 30) { window.terminalIsRunning }
        await pause(1.5)
        try picture(window.window, "terminal")
        let question = ModeSwitch.question(from: .terminal, to: .editor, runningQueries: 0, terminalIsRunning: true, confirmClose: appSettings.confirmClose)
        print("first minutes: going back from the terminal asks: \(question.title) — \(question.text) [\(question.confirmButton)] [Cancel]")
        window.chooseSegmentForChecks(1)
        try await wait("the editor to be back") { window.machine.mode == .editor && !window.machine.isSwitching }
        await window.model.waitForCatalog()
        await pause(0.6)
        try picture(window.window, "back-in-sql")
        expect(Set(await fileViewNames(window)).contains("files.penguins"), "after the terminal the file's view is gone from the editor")

        // 9. A statement that runs for long, and the quit while it does: as ⌘Q goes.
        let long = "SELECT count(*) FROM range(100000000000) t(i) WHERE i % 7 = 3;"
        setText(window, long)
        window.runStatement(nil)
        await pause(1.2)
        expect(window.model.selectedTab?.isRunning == true, "the long statement does not run")
        try picture(window.window, "statement-running")
        expect(window.sidebar.rowsForShots.contains { $0.hasSuffix(" penguins") }, "the sidebar does not show the file's view before the quit: \(window.sidebar.rowsForShots)")
        let inMemory = coordinator.windows.filter { $0.reference.kind == .memory && $0.model.hasTables }.map(\.model.title)
        print("first minutes: at the quit: \(coordinator.runningTerminalSessions) terminal sessions run, scratch databases with tables in memory: \(inMemory); "
              + (inMemory.isEmpty && coordinator.runningTerminalSessions == 0 ? "the app asks nothing" : "the app asks first"))
        let left = FirstMinutes(model: offered.entry.name, questions: conversation.turns.map(\.question), editorText: long, views: views)
        try JSONEncoder().encode(left).write(to: expectationFile)
        final class Hook: @unchecked Sendable { var quit: () -> Void = {} }
        let hook = Hook()
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in hook.quit() }
        let wrong = failures
        hook.quit = { MainActor.assumeIsolated {
            QuitClock.begin()
            coordinator.quit()
            let took = QuitClock.elapsed
            server.stop()
            print("first minutes: the quit with a statement running took \(took) ms")
            let bad = wrong + (took > 1500 ? ["the quit took \(took) ms"] : [])
            print(bad.isEmpty ? "first minutes: PASSED (the first launch)" : "shots: FAILED: first minutes: " + bad.joined(separator: "; "))
            fflush(stdout)
            if !bad.isEmpty { exit(1) }
        } }
        let timer = Timer(timeInterval: 0, repeats: false) { _ in MainActor.assumeIsolated { NSApp.terminate(nil) } }
        RunLoop.main.add(timer, forMode: .common)
        await pause(30)
        throw Failure(description: "first minutes: the app did not quit")
    }

    /// The answer's last result is on screen as a chart.
    private static func chartShows(_ window: DatabaseWindowController, _ turn: AskTurn?) -> Bool {
        guard let turn, let block = turn.dataBlocks.last, let view = window.surfaces.ask?.turnView(turn.id)?.dataView(block.id) else { return false }
        return !view.chartBoxForShots.isHiddenOrHasHiddenAncestor && view.chartBoxForShots.frame.height > 100
    }

    /// The views of files the window's database has, by name.
    private static func fileViewNames(_ window: DatabaseWindowController) async -> [String] {
        guard let snapshot = try? await window.model.instance?.catalog.snapshot() else { return [] }
        return AskFileViews.names(in: snapshot).values.sorted()
    }
}
