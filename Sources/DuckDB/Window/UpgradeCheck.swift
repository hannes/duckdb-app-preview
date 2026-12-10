// `DuckDB --render-shots <dir> --home <dir> --session-check upgrade-build` (or `upgrade-build-kill`), then
// `upgrade-verify` (or `upgrade-verify-touch`), each a launch of its own in one isolated home: what one build
// leaves behind and what another build makes of it.
//
// The first makes the state of somebody who has used the app for a while: windows on a scratch database and on a
// file, tabs with text, results that are kept and one that is pinned, a conversation with a dropped file and a
// chart, a larger model downloaded and chosen and another one's download paused half way (against a web server of
// the check's own that serves a small file under each catalogue entry's name), settings that are not the
// defaults, a sidebar put away by hand and a filter in another. It writes what there is as a list of facts
// (`upgrade.json`) and quits as ⌘Q does, or is killed.
//
// The second launches on that home, reads the same facts off what came back and says every one that differs.
// With `-touch` it then leaves something of its own behind (a failed statement, a statement without rows: the
// cards a tab keeps) and quits, so that the state on disk is the one this build writes.
//
// The file is written to compile in the build before as well: the same check, built into both, drives both.
import AppKit
import Assistant
import AssistantLlama
import CryptoKit
import DuckDBEngine
import LauncherCore
import Network
import Workbench

/// One file for every request, with ranges, at a pace that leaves time to pause.
private final class UpgradeFileServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "upgrade check server")
    private let body: Data
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private(set) var port: UInt16 = 0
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
        guard ready, let port = listener.port?.rawValue else { throw Shots.Failure(description: "upgrade: no web server on this Mac") }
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
    /// A file that is a model as far as its first bytes go (no model is ever run).
    private static let upgradeModel: Data = {
        var weights = Data("GGUF".utf8)
        weights.append(contentsOf: [3, 0, 0, 0])
        weights.append(Data((0..<6_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 9) }))
        return weights
    }()

    private static let upgradeScripts: [MockAssistant.Rule] = [
        .words("penguin", "bar chart", script: MockScript([
            DemoScripts.plot("FROM files.penguins\nSELECT species, count(*) AS penguins\nGROUP BY ALL\nORDER BY penguins DESC",
                             #"{"mark": "bar", "encoding": {"x": {"field": "species", "type": "nominal", "sort": null, "axis": {"labelAngle": 0}}, "y": {"field": "penguins", "type": "quantitative"}}}"#),
            .say("Adelie penguins are the most numerous of the three species:\n\n{{result:$last}}"),
        ])),
        .words("species", script: MockScript([
            .call(ToolName.listTables, [:]),
            .call(ToolName.runQuery, ["sql": "SELECT species, count(*) AS penguins\nFROM files.penguins\nGROUP BY ALL\nORDER BY penguins DESC"]),
            .say("There are three species:\n\n{{result:$last}}"),
        ])),
    ]
    private static let upgradeLook = MockScript([
        .call(ToolName.listTables, [:]),
        .call(ToolName.runQuery, ["sql": "SELECT count(*) AS penguins, count(DISTINCT species) AS species FROM files.penguins"]),
        .say("The file has one row for each penguin that was measured.\n\n{{result:$last}}"),
    ])

    private static func searchField(in view: NSView) -> NSSearchField? {
        if let field = view as? NSSearchField { return field }
        return view.subviews.lazy.compactMap(searchField).first
    }

    /// What there is, as a person would list it: the windows with their tabs, texts, kept results, conversations;
    /// the settings; the models. Keys that begin with "info." are said and not compared (they are not kept by
    /// every build, or are not the same twice).
    private static func upgradeFacts(_ coordinator: WorkbenchCoordinator, setup: ModelSetupModel, appSettings: AppSettings, settings: WorkbenchSettings, ask: AskSettings, models: URL) async -> [String: String] {
        var facts: [String: String] = [:]
        let windows = coordinator.windows.sorted { $0.model.title < $1.model.title }
        facts["windows"] = windows.map(\.model.title).joined(separator: " | ")
        for window in windows {
            await window.model.waitForCatalog()
            let key = "window " + window.model.title + ": "
            // (The caret goes into the tab about once a second for the window in front, and before anything is written.)
            window.rememberEditorState()
            facts[key + "database"] = "\(window.reference.kind) \(window.model.location.fileURL?.lastPathComponent ?? "")"
            facts[key + "mode"] = "\(window.machine.mode), \(window.surfaces.surface)"
            facts[key + "frame"] = "\(Int(window.window.frame.width)) x \(Int(window.window.frame.height))"
            facts[key + "sidebar put away"] = "\(window.sidebarIsCollapsedForState)"
            // (A filter is of the moment: no build keeps it.)
            facts["info." + key + "sidebar filter"] = searchField(in: window.sidebar.view)?.stringValue ?? "no field"
            facts["info." + key + "sidebar rows"] = window.sidebar.rowsForShots.joined(separator: " ¦ ")
            facts[key + "tabs"] = window.model.tabs.map(\.title).joined(separator: " | ")
            facts[key + "tab in front"] = "\(window.model.selectedIndex)"
            for (index, tab) in window.model.tabs.enumerated() {
                let name = key + "tab \(index + 1) "
                facts[name + "text"] = tab.text
                facts[name + "selection"] = "\(tab.selection.lowerBound)..<\(tab.selection.upperBound)"
                // (What has rows is kept in the result store by every build; cards without rows by this one only.)
                let kept = tab.history.entries.filter { $0.slot != nil || $0.isExpired }
                facts[name + "kept results"] = kept.map { "\($0.title): \($0.summary)\($0.isPinned ? ", pinned" : "")" }.joined(separator: " | ")
                facts["info." + name + "cards without rows"] = tab.history.entries.filter { $0.slot == nil && !$0.isExpired }.map { "\($0.title): \($0.summary)" }.joined(separator: " | ")
            }
            let conversation = window.model.ask
            facts[key + "questions"] = conversation.turns.map(\.question).joined(separator: " | ")
            facts[key + "answers"] = conversation.turns.map { "\($0.state): \($0.answer.prefix(60))" }.joined(separator: " | ")
            facts[key + "rows of the answers"] = conversation.turns.map { turn in turn.dataBlocks.map { "\(conversation.slot(for: $0.id)?.base.rowCount ?? -1)" }.joined(separator: ",") }.joined(separator: " | ")
            facts[key + "charts of the answers"] = conversation.turns.map { turn in turn.dataBlocks.map { $0.chart.map { "chart \($0.isShown ? "shown" : "hidden")" } ?? "no chart" }.joined(separator: ",") }.joined(separator: " | ")
            if let snapshot = try? await window.model.instance?.catalog.snapshot() {
                facts[key + "views of files"] = AskFileViews.names(in: snapshot).values.sorted().joined(separator: ", ")
                // (The tables of a scratch database in memory end with the app.)
                facts[(window.model.location.fileURL == nil ? "info." : "") + key + "tables"] = snapshot.databases.filter(\.isMain).flatMap { $0.schemas.flatMap(\.tables).map(\.name) }.sorted().joined(separator: ", ")
            }
        }
        facts["setting: font size"] = "\(appSettings.fontSize)"
        facts["setting: confirm before closing a session"] = "\(appSettings.confirmClose)"
        facts["setting: rows of a preview"] = "\(settings.previewRowLimit)"
        facts["setting: column explorer"] = "\(settings.showColumnExplorer)"
        facts["setting: live preview"] = "\(settings.livePreview)"
        facts["setting: query log hidden"] = "\(ask.hidesQueryLog)"
        facts["model chosen"] = ask.chosenModel ?? "none"
        facts["model in use"] = setup.activeModel?.name ?? "none"
        for row in setup.rows {
            let state: String
            switch row.state {
            case .notDownloaded: state = "not downloaded"
            case .downloading(let received, let total, let paused): state = "\(paused ? "paused" : "downloading") at \(received) of \(total)"
            case .verifying: state = "being checked"
            case .ready: state = "ready"
            case .failed(_, let received): state = "failed, \(received) kept"
            }
            facts["model " + row.entry.name] = state
        }
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: models.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
        facts["info.files of models"] = files.map { name in "\(name) (\(((try? FileManager.default.attributesOfItem(atPath: models.appendingPathComponent(name).path))?[.size] as? Int) ?? -1))" }.joined(separator: ", ")
        return facts
    }

    static func upgradeCheck(_ phase: String, _ options: Options) async throws {
        guard Surroundings.homeIsIsolated else { throw Failure(description: "upgrade: only with a home directory of its own (CFFIXED_USER_HOME, HOME)") }
        let building = phase.hasPrefix("upgrade-build"), killed = phase == "upgrade-build-kill", touching = phase == "upgrade-verify-touch"
        let factsFile = options.home.appendingPathComponent("upgrade.json")
        let modelsFolder = options.home.appendingPathComponent("Models", isDirectory: true)
        let shop = options.home.appendingPathComponent("shop.duckdb")
        if building {
            for name in ["Session", "Tabs", "results", "scratch", "Models", "shop.duckdb", "shop.duckdb.wal", "upgrade.json"] { try? FileManager.default.removeItem(at: options.home.appendingPathComponent(name)) }
        }

        let appSettings = AppSettings()
        let settings = WorkbenchSettings()
        let askSettings = AskSettings()
        if building {
            // Not the defaults.
            appSettings.fontSize = 15
            appSettings.confirmClose = !appSettings.confirmClose
            settings.previewRowLimit = 250
            settings.showColumnExplorer = !settings.showColumnExplorer
            askSettings.hidesQueryLog = !askSettings.hidesQueryLog
        }

        let server = try await UpgradeFileServer(upgradeModel, pace: 0.05)
        var download = LlamaDownloadSettings()
        let port = server.port
        download.address = { URL(string: "http://127.0.0.1:\(port)/\($0.repository)/resolve/\($0.commit)/\($0.file)")! }
        let sum = SHA256.hash(data: upgradeModel).map { String(format: "%02x", $0) }.joined()
        let catalogue: [LlamaCatalogueModel] = LlamaCatalogue.models.map { model in
            var model = model
            model.sha256 = sum
            model.entry.downloadBytes = Int64(upgradeModel.count)
            return model
        }
        let library = LlamaModelLibrary(directory: modelsFolder, catalogue: catalogue, downloadSettings: download)
        let scripted = MockAssistant(library: MockModelLibrary(physicalMemory: ProcessInfo.processInfo.physicalMemory, ready: Set(catalogue.map(\.entry.id)), entries: catalogue.map(\.entry)),
                                     rules: upgradeScripts, fallback: upgradeLook)
        let services = AskServices(assistant: scripted, library: library, knowledge: InMemoryKnowledgeSource(), settings: askSettings)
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
        // (A window that comes back has its own size; only where it is must be off the screens.)
        coordinator.placeWindow = { place($0, size: building ? NSSize(width: 1180, height: 760) : nil) }
        guard let setup = services.setup else { throw Failure(description: "upgrade: no list of models") }
        guard coordinator.openFirstWindow(testInput: []) else { throw Failure(description: "upgrade: a launch opened no window") }
        try await settle(coordinator)
        try await wait("the list of models") { setup.isLoaded }
        await pause(0.8)
        for window in coordinator.windows { window.model.forEveryConversation { $0.usesToolSession = true } }

        func quit(_ said: String, failed: Bool) async throws {
            final class Hook: @unchecked Sendable { var quit: () -> Void = {} }
            let hook = Hook()
            NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in hook.quit() }
            hook.quit = { MainActor.assumeIsolated {
                coordinator.quit()
                server.stop()
                print(said)
                fflush(stdout)
                if failed { exit(1) }
            } }
            let timer = Timer(timeInterval: 0, repeats: false) { _ in MainActor.assumeIsolated { NSApp.terminate(nil) } }
            RunLoop.main.add(timer, forMode: .common)
            await pause(30)
            throw Failure(description: "upgrade: the app did not quit")
        }

        if !building {
            // The launch on what another launch left: the same facts, read off what came back.
            try await wait("the windows to come back", timeout: 30) { coordinator.windows.allSatisfy { $0.model.phase == .open } }
            await pause(2.5)
            for window in coordinator.windows { await window.model.ask.waitUntilIdle() }
            let left = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: factsFile))
            let now = await upgradeFacts(coordinator, setup: setup, appSettings: appSettings, settings: settings, ask: askSettings, models: modelsFolder)
            var wrong = 0
            for key in Set(left.keys).union(now.keys).sorted() {
                let was = left[key] ?? "(not there)", is_ = now[key] ?? "(not there)"
                if key.hasPrefix("info.") {
                    print("upgrade: \(key.dropFirst(5)): was \"\(was.prefix(400))\"" + (was == is_ ? ", the same now" : ", is \"\(is_.prefix(400))\""))
                } else if was != is_ {
                    wrong += 1
                    print("upgrade: DIFFERENT: \(key): was \"\(was.prefix(600))\", is \"\(is_.prefix(600))\"")
                }
            }
            print("upgrade: \(left.keys.filter { !$0.hasPrefix("info.") }.count) facts compared, \(wrong) differ")
            for (index, window) in coordinator.windows.enumerated() { try capture(window.window, "upgrade-\(phase)-\(index + 1)", in: options) }
            // A window is as narrow as the person makes it, down to its least size; and as wide as before after that.
            for window in coordinator.windows where !touching {
                let frame = window.window.frame, least = window.window.minSize.width
                let away = window.sidebarIsCollapsedForState
                window.window.setFrame(NSRect(x: frame.minX, y: frame.minY, width: least, height: frame.height), display: true)
                window.window.layoutIfNeeded()
                await pause(0.3)
                if window.window.frame.width != least {
                    wrong += 1
                    print("upgrade: DIFFERENT: \(window.model.title) made \(Int(least)) points wide is \(Int(window.window.frame.width)) wide")
                }
                window.window.setFrame(frame, display: true)
                await pause(0.6)
                if window.sidebarIsCollapsedForState != away || window.window.frame.size != frame.size {
                    wrong += 1
                    print("upgrade: DIFFERENT: \(window.model.title) made narrow and wide again: the sidebar was \(away ? "away" : "there") and is \(window.sidebarIsCollapsedForState ? "away" : "there"), \(Int(window.window.frame.width)) wide for \(Int(frame.width))")
                }
            }
            if touching, let first = coordinator.windows.sorted(by: { $0.model.title < $1.model.title }).first {
                // Something of this build's own, in the tab in front: a statement that fails and one without rows.
                let text = first.model.selectedTab?.text ?? ""
                let caret = first.model.selectedTab?.selection.lowerBound
                setText(first, "SELECT * FROM no_such_table_of_the_upgrade;")
                try await runAndWait(first)
                setText(first, "CREATE OR REPLACE TABLE touched AS SELECT 1 AS a;")
                try await runAndWait(first)
                setText(first, text, cursor: caret)
                // And a statement of an answer opened by hand: kept with the turn.
                if let turn = first.model.ask.turns.last { first.model.ask.setStatementShown(true, of: "0", in: turn.id) } // (this build only)
                await pause(1.5)
                print("upgrade: touched: the tab in front has \(first.model.selectedTab?.history.entries.map { "\($0.title): \($0.summary)" } ?? [])")
            }
            try await quit(wrong == 0 ? "upgrade: PASSED (\(phase))" : "shots: FAILED: upgrade: \(wrong) facts differ", failed: wrong > 0)
            return
        }

        // 1. The models: a larger one downloaded and chosen, the download of another paused half way.
        func row(_ part: String) throws -> ModelSetupModel.Row {
            guard let row = setup.rows.first(where: { $0.entry.name.contains(part) }) else { throw Failure(description: "upgrade: no model \(part) in \(setup.rows.map(\.entry.name))") }
            return row
        }
        func state(_ id: String) -> ModelState { setup.rows.first { $0.id == id }?.state ?? .notDownloaded }
        let larger = try row("27B"), other = try row("35B")
        setup.download(larger.id)
        try await wait("the larger model", timeout: 60) { state(larger.id).isReady }
        setup.choose(larger.id)
        try await wait("the larger model to be in use") { setup.activeModel?.id == larger.id }
        setup.download(other.id)
        try await wait("the other download to be under way") { (state(other.id).fraction ?? 0) > 0.25 }
        setup.pause(other.id)
        try await wait("the other download to pause") { if case .downloading(_, _, true) = state(other.id) { return true } else { return false } }

        // 2. The first window, on a scratch database: tabs with text, results, one pinned, a conversation.
        let scratch = coordinator.windows[0]
        setText(scratch, "CREATE OR REPLACE TABLE ducks AS SELECT range AS id, 'duck ' || range AS name FROM range(42);\n\nSELECT * FROM ducks WHERE id < 10;\n\nSELECT count(*) AS n FROM ducks;\n", cursor: 20)
        try await runAndWait(scratch, all: true)
        try await waitForRows(scratch)
        if let tab = scratch.model.selectedTab, let oldest = tab.history.entries.last(where: { $0.slot != nil }) { tab.history.setPinned(oldest, true) }
        scratch.model.newTab(text: "SELECT 'text that was never run';\n-- a remark", title: "Notes")
        scratch.model.newTab(text: "SELECT name FROM ducks ORDER BY id DESC LIMIT 5;", title: nil)
        try await runAndWait(scratch)
        try await waitForRows(scratch)
        scratch.model.select(0)
        await pause(0.5)
        let sample = AskSample.penguins(resources: Bundle.main.resourceURL)?.files.first ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath + "/build/demo/penguins/penguins.parquet")
        let file = options.home.appendingPathComponent("penguins.parquet")
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.copyItem(at: sample, to: file)
        scratch.chooseSegmentForChecks(0)
        await pause(0.6)
        let conversation = scratch.model.ask
        guard scratch.surfaces.ask?.dropped([file]) == true else { throw Failure(description: "upgrade: the conversation did not take a dropped file") }
        await pause(0.2)
        await conversation.waitUntilIdle()
        for question in ["How many penguins are there of each species?", "Show the penguins of each species as a bar chart"] {
            scratch.surfaces.ask?.setQuestion(question)
            scratch.surfaces.ask?.send(nil)
            await pause(0.2)
            await conversation.waitUntilIdle()
        }
        guard conversation.turns.count == 3, conversation.turns.allSatisfy({ $0.state == .finished }) else {
            throw Failure(description: "upgrade: the conversation ended as \(conversation.turns.map(\.state)): \(conversation.turns.last?.failure ?? "")")
        }
        scratch.chooseSegmentForChecks(1)
        await pause(0.8)
        await scratch.model.waitForCatalog()
        // A filter in its sidebar.
        if let field = searchField(in: scratch.sidebar.view) {
            field.stringValue = "duck"
            if let action = field.action { NSApp.sendAction(action, to: field.target, from: field) }
        }

        // 3. A window on a database file: a table, a result, a long text scrolled, the sidebar put away by hand.
        coordinator.open(shop)
        try await wait("the window of the file") { coordinator.windows.count == 2 }
        try await settle(coordinator)
        let second = coordinator.windows[1]
        second.model.forEveryConversation { $0.usesToolSession = true }
        second.chooseSegmentForChecks(1)
        await pause(0.8)
        setText(second, "CREATE OR REPLACE TABLE orders AS SELECT range AS id, range * 3 AS total FROM range(1000);\n\nSELECT * FROM orders WHERE total > 2000;\n", cursor: 5)
        try await runAndWait(second, all: true)
        try await waitForRows(second)
        await second.model.waitForCatalog()
        await pause(0.8)
        second.settleSidebarForShots()
        if !second.sidebarIsCollapsedForState { (second.window.contentViewController as? NSSplitViewController)?.toggleSidebar(nil) }
        await pause(0.8)
        second.settleSidebarForShots()
        second.window.setFrame(NSRect(x: second.window.frame.minX, y: second.window.frame.minY, width: 1004, height: 702), display: true)

        // 4. A second scratch window with a text and nothing run.
        coordinator.newDatabaseWindow(nil)
        try await wait("the second scratch window") { coordinator.windows.count == 3 }
        try await settle(coordinator)
        coordinator.windows[2].chooseSegmentForChecks(1)
        await pause(0.8)
        setText(coordinator.windows[2], "-- thoughts for later\nSELECT 1;", cursor: 3)
        await pause(1.5)

        let facts = await upgradeFacts(coordinator, setup: setup, appSettings: appSettings, settings: settings, ask: askSettings, models: modelsFolder)
        try JSONEncoder().encode(facts).write(to: factsFile)
        for key in facts.keys.sorted() { print("upgrade: built: \(key): \(facts[key]!.prefix(300))") }
        for (index, window) in coordinator.windows.enumerated() { try capture(window.window, "upgrade-built-\(index + 1)", in: options) }
        if killed {
            // What was typed and done is on disk within its second; then a statement runs, and the process is killed.
            await pause(2.5)
            scratch.model.selectedTab?.run([StatementSpan(index: 0, range: 0..<10, text: "SELECT count(*) FROM range(100000000000) t(i) WHERE i % 7 = 3")])
            await pause(0.6)
            print("upgrade: built, and killed while a statement runs")
            fflush(stdout)
            kill(getpid(), SIGKILL)
        }
        try await quit("upgrade: built and quit", failed: false)
    }
}
