// `DuckDB --render-shots <dir> --ask --home <dir>`: the Ask surface drawn into PNG files, as
// Shots.swift does for the rest of the window (no window on any screen). The database is
// DuckDB itself, in memory, with a small shop in it; the model is the scripted stand-in.
//
// Scenes (each in light and dark): first-run (a new window without a model: the SQL editor
// with the quiet offer, and the Ask surface with the model for this Mac), download (in
// progress; and the list of models), empty (a model is ready: with tables, and with nothing
// but a dropped file), answer (a finished multi-step answer, trace closed, then open with
// the SQL of a result), repaired (a made-up column, DuckDB's error, the repair), proposal
// (a write that waits for "Run This"), running (a run in flight), failure (out of memory),
// docs (an answer from the documentation alone, with its sources), tabs (one conversation:
// no strip; then three as tabs, one at work, one waiting for it, one with an unseen answer).
// Only by name (`--only tiers`): the real catalogue as Macs with 16, 32, 48 and 64 GB are
// shown it, on the start page of Ask and in the list of models.
import AppKit
import Assistant
import AssistantLlama
import DuckDBEngine
import LauncherCore
import Workbench

@MainActor
enum AskShots {
    static let tables = [
        """
        CREATE TABLE customers AS
        SELECT i AS customer_id, 'Customer ' || i AS customer_name,
               ['Germany', 'Netherlands', 'France', 'United States', 'Japan', 'Brazil', 'Germany', 'United States'][1 + i % 8] AS country,
               DATE '2023-01-01' + CAST(i * 3 AS INTEGER) AS signup_date, i % 6 <> 0 AS is_active
        FROM range(1, 401) t(i)
        """,
        """
        CREATE TABLE orders AS
        SELECT i AS order_id, 1 + (i * 7) % 400 AS customer_id, (15 + (i * 37) % 480)::DECIMAL(12,2) AS order_total,
               TIMESTAMP '2026-01-01' + INTERVAL (i * 41) MINUTE AS ordered_at
        FROM range(1, 9001) t(i)
        """,
    ]

    /// A turn as the agent leaves it: five statements (one refused and repaired), then the answer.
    static let exploringTurn: AskTurn = {
        func step(_ id: String, _ sql: String, _ outcome: String, seen: String? = nil, error: Bool = false, repair: Bool = false) -> AskStep {
            var step = AskStep(id: id, kind: .query, title: "Ran a query", sql: sql)
            step.outcome = outcome
            step.seen = seen
            step.isError = error
            step.isRepair = repair
            return step
        }
        var turn = AskTurn(id: UUID(uuidString: "0A5C0FFE-0000-4000-8000-00000000A15A") ?? UUID(), question: "can you look at the files in ~/harbour-data and tell me how many ships are in the first one")
        turn.steps = [
            step("c1", "SELECT regexp_replace(parse_filename(file), '[0-9]+', '#', 'g') AS kind, count(*) AS files, min(file) AS first_file, max(file) AS last_file FROM glob('~/harbour-data/*') GROUP BY ALL ORDER BY files DESC", "4 rows",
                 seen: "Result r1: 4 rows.\nkind (VARCHAR) | files (BIGINT) | first_file (VARCHAR) | last_file (VARCHAR)\nais-#-#-#.csv.zst | 365 | /Users/me/harbour-data/ais-2025-06-30.csv.zst | /Users/me/harbour-data/ais-2026-06-29.csv.zst\nports.parquet | 1 | /Users/me/harbour-data/ports.parquet | /Users/me/harbour-data/ports.parquet\ntrips.duckdb | 1 | /Users/me/harbour-data/trips.duckdb | /Users/me/harbour-data/trips.duckdb\nnotes.sql | 1 | /Users/me/harbour-data/notes.sql | /Users/me/harbour-data/notes.sql"),
            step("c2", "DESCRIBE FROM '~/harbour-data/ais-2025-06-30.csv.zst'", "17 rows",
                 seen: "Result r2: 17 rows.\ncolumn_name (VARCHAR) | column_type (VARCHAR)\nmmsi | BIGINT\nbase_date_time | TIMESTAMP\nlongitude | DOUBLE\nlatitude | DOUBLE\nsog | DOUBLE\nvessel_name | VARCHAR"),
            step("c3", "FROM read_csv_gz('~/harbour-data/ais-2025-06-30.csv.zst') LIMIT 5", "Catalog Error: Table Function with name read_csv_gz does not exist!\nDid you mean \"read_csv\"?\n\nLINE 1: FROM read_csv_gz('~/harbour-data/ais-2025-06-30.csv.zst') LIMIT 5\n             ^", error: true),
            step("c4", "FROM '~/harbour-data/ais-2025-06-30.csv.zst' LIMIT 5", "5 rows",
                 seen: "Result r3: 5 rows.\nmmsi (BIGINT) | base_date_time (TIMESTAMP) | longitude (DOUBLE) | latitude (DOUBLE) | sog (DOUBLE) | vessel_name (VARCHAR)\n338471000 | 2025-06-30 00:00:00 | -76.49346 | 37.23817 | 3.2 | ALLIANCE II\n338325676 | 2025-06-30 00:00:00 | -122.68019 | 48.49181 | 0.0 | THISTLE DEW", repair: true),
            step("c5", "SELECT count(DISTINCT mmsi) AS ships FROM '~/harbour-data/ais-2025-06-30.csv.zst'", "1 row", seen: "Result r4: 1 row.\nships (BIGINT)\n24081"),
        ]
        turn.answer = "The folder holds 365 daily files of ship positions (`ais-<date>.csv.zst`, 30 June 2025 to 29 June 2026), a table of ports, a DuckDB database of trips and some SQL notes.\n\nThe first file, `ais-2025-06-30.csv.zst`, has **24,081 ships** (distinct `mmsi`)."
        turn.blocks = [.prose(turn.answer)]
        turn.model = "Qwen3.5 9B"
        turn.state = .finished
        turn.seconds = 21.4
        return turn
    }()

    /// Answers with a table typed into them, as the local model writes them (shortened from its answers in evaluation runs
    /// and from a report on build 0.1.1): a result's rows with the numbers rounded and the columns renamed; a
    /// comparison put together from several results with a column of the model's own; a result's rows under other names
    /// and with one row left out.
    static let typedTables: [(name: String, question: String, queries: [String], answer: String)] = [
        ("rounded", "How do bill length and bill depth relate, per species?",
         ["SELECT * FROM (VALUES ('Adelie', 38.79139072847684, 18.346357615894032, 0.39149169183587634), ('Chinstrap', 48.83382352941177, 18.420588235294115, 0.6535362081800422), ('Gentoo', 47.504878048780476, 14.982113821138206, 0.6433839465253381)) t(species, avg_bill_length, avg_bill_depth, correlation)",
          "SELECT * FROM (VALUES ('Adelie', 152, 38.79139072847684, 18.346357615894032, 0.39149169183587634), ('Chinstrap', 68, 48.83382352941177, 18.420588235294115, 0.6535362081800422), ('Gentoo', 124, 47.504878048780476, 14.982113821138206, 0.6433839465253381)) t(species, n, avg_bill_length, avg_bill_depth, correlation)"],
         "Here's how bill length and bill depth relate per species:\n\n| Species | Sample Size | Avg Bill Length (mm) | Avg Bill Depth (mm) | Correlation |\n|---|---|---|---|---|\n| Adelie | 152 | 38.79 | 18.35 | 0.39 |\n| Chinstrap | 68 | 48.83 | 18.42 | 0.65 |\n| Gentoo | 124 | 47.50 | 14.98 | 0.64 |\n\n**Key observations:**\n- **Adelie** has the weakest relation (0.39).\n- **Chinstrap** and **Gentoo** are close to each other (0.65 and 0.64).\n- Gentoo bills are long and shallow.\n\nWithin each species, longer bills are deeper bills."),
        ("own", "What is in this database?",
         ["SELECT count(*) AS customers FROM customers", "SELECT count(*) AS orders FROM orders", "SELECT country, count(*) AS customers FROM customers GROUP BY ALL ORDER BY customers DESC"],
         "This is a small shop with two tables:\n\n| Table | Rows | Description |\n|-------|------|-------------|\n| **customers** | 400 | Who buys: name, country, the date they signed up and whether they are active |\n| **orders** | 9,000 | What was bought: the customer (`customer_id`), the total and the time of the order |\n\nGermany and the United States have the most customers."),
        ("names", "Which customers signed up first?",
         ["SELECT customer_id, customer_name, country, signup_date FROM customers ORDER BY signup_date LIMIT 5"],
         "The first five customers to sign up:\n\n| Customer ID | Name | Country |\n|-------------|------|---------|\n| 1 | Customer 1 | Netherlands |\n| 2 | Customer 2 | France |\n| 3 | Customer 3 | United States |\n| 4 | Customer 4 | Japan |\n\nAll of them signed up in January 2023."),
    ]

    static func window(_ base: WorkbenchEnvironment, assistant: MockAssistant, tables: Bool = true, surface: WorkSurface? = .ask, location: DatabaseLocation = .memory,
                       size: NSSize = NSSize(width: 1180, height: 820)) async throws -> DatabaseWindowController {
        var environment = base
        let store: UserDefaults = ShotDefaults(file: nil)
        environment.ask = AskServices.mock(assistant, settings: AskSettings(store: store))
        if let setup = environment.ask.setup { try await Shots.wait("the list of models") { setup.isLoaded } }
        let controller = DatabaseWindowController(environment: environment, location: location, readOnly: false, mode: .editor, neighbour: nil)
        Shots.place(controller.window, size: size)
        try await controller.start()
        if tables, let session = controller.model.selectedTab?.session {
            for statement in Self.tables {
                if case .failed(let error) = await session.run(statement, onProgress: nil).status { throw Shots.Failure(description: "the shop's tables: \(error)") }
            }
            controller.model.refreshCatalog()
        }
        await controller.model.waitForCatalog()
        if let surface { controller.surfaces.show(surface) }
        await Shots.pause(0.3)
        return controller
    }

    /// The list of models says what is on the disk: when the chosen model's file is gone and a question finds that
    /// out, and when the list is opened. (It was read at launch only: a file taken away in the Finder stayed "In use".)
    private static func modelFileCheck(_ base: WorkbenchEnvironment, options: Shots.Options) async throws {
        let folder = options.home.appendingPathComponent("model-file-check/Models", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("Pond-Model-1B.gguf")
        var weights = Data("GGUF".utf8)
        weights.append(contentsOf: [3, 0, 0, 0])
        weights.append(Data(count: 4_096))
        try weights.write(to: file)
        let library = LlamaModelLibrary(directory: folder, physicalMemory: 16 << 30)
        // (A helper that is not there: with the file gone the question ends before any helper is started, and no
        // question is asked while the file is there.)
        let helper = LlamaHelper(configuration: LlamaHelperConfiguration(executable: folder.appendingPathComponent("no-helper")))
        var environment = base
        environment.ask = AskServices(assistant: LlamaAssistant(helper: helper, models: library, cheatSheet: nil), library: library,
                                      knowledge: InMemoryKnowledgeSource(), settings: AskSettings(store: ShotDefaults(file: nil)))
        guard let setup = environment.ask.setup else { throw Shots.Failure(description: "model-file: no list of models") }
        try await Shots.wait("the list of models") { setup.isLoaded }
        let controller = DatabaseWindowController(environment: environment, location: .memory, readOnly: false, mode: .editor, neighbour: nil)
        Shots.place(controller.window, size: NSSize(width: 1180, height: 820))
        try await controller.start()
        await controller.model.waitForCatalog()
        controller.surfaces.show(.ask)
        await Shots.pause(0.3)
        guard let chosen = setup.activeModel, chosen.name == "Pond-Model-1B", setup.rows.first(where: { $0.id == chosen.id })?.status == "In use" else {
            throw Shots.Failure(description: "model-file: the file in the folder is not the model in use: \(setup.rows.map { "\($0.entry.name): \($0.status)" })")
        }
        // Taken away, as in the Finder. The list does not know yet; the next question finds out, and then the list knows.
        try FileManager.default.removeItem(at: file)
        let conversation = controller.model.ask
        guard conversation.ask("How many orders are there?") != nil else { throw Shots.Failure(description: "model-file: the question could not be asked") }
        await conversation.waitUntilIdle()
        guard conversation.turns.last?.failureKind == "noModel" else {
            throw Shots.Failure(description: "model-file: the question without the model's file ended as \(conversation.turns.last?.failureKind ?? "no failure"): \(conversation.turns.last?.failure ?? "")")
        }
        var waited = 0
        while setup.activeModel != nil, waited < 30 { await Shots.pause(0.1); waited += 1 }
        guard setup.activeModel == nil, !setup.rows.contains(where: { $0.entry.name == "Pond-Model-1B" }) else {
            throw Shots.Failure(description: "model-file: after a question found the model's file gone, the list still says: \(setup.rows.map { "\($0.entry.name): \($0.status)" })")
        }
        // Put back, and the list opened: it is there again, and in use.
        try weights.write(to: file)
        controller.showModels()
        waited = 0
        while setup.activeModel == nil, waited < 30 { await Shots.pause(0.1); waited += 1 }
        guard controller.window.attachedSheet != nil, setup.activeModel?.name == "Pond-Model-1B" else {
            throw Shots.Failure(description: "model-file: the list was opened with the file back, and says: \(setup.rows.map { "\($0.entry.name): \($0.status)" }), sheet \(controller.window.attachedSheet != nil)")
        }
        if let sheet = controller.window.attachedSheet { controller.window.endSheet(sheet) }
        await Shots.pause(0.3)
        print("model-file: the list of models followed the file: gone at a question, back when the list was opened")
        await close(controller)
    }

    static func close(_ controller: DatabaseWindowController) async {
        controller.model.ask.cancel()
        await controller.model.ask.waitUntilIdle()
        controller.confirmClose()
        await Shots.pause(0.1)
    }

    /// Asks and waits for the answer with its rows on screen.
    static func ask(_ controller: DatabaseWindowController, _ question: String, wait: Bool = true) async throws -> AskTurn {
        let conversation = controller.model.ask
        guard let id = conversation.ask(question) else { throw Shots.Failure(description: "could not ask: \(question)") }
        if wait {
            await conversation.waitUntilIdle()
            try await rows(controller, id)
        }
        guard let turn = conversation.turns.first(where: { $0.id == id }) else { throw Shots.Failure(description: "no turn for: \(question)") }
        return turn
    }

    static func rows(_ controller: DatabaseWindowController, _ id: UUID) async throws {
        guard let view = controller.surfaces.ask?.turnView(id), let turn = controller.model.ask.turns.first(where: { $0.id == id }) else { return }
        for block in turn.dataBlocks where block.style == .table || (block.style == .chart && block.chart?.isShown == false) {
            try await Shots.wait("the rows of \(block.id)") { view.dataView(block.id)?.gridForShots?.cache.map { $0.rowCount == 0 || $0.isLoaded(row: 0) } ?? false }
        }
        controller.surfaces.ask?.scrollToLastTurn()
        await Shots.pause(0.25)
    }

    /// "Columns" under a result: its Column Explorer opens, the statistics of the result are computed, and every card
    /// carries its numbers (how many values are different, the smallest and the largest, a histogram for numbers); closed,
    /// it computes nothing any more. With a name, a picture of the open explorer.
    static func columns(of view: AskDataView, _ what: String, picture: String? = nil, in options: Shots.Options) async throws {
        view.showStatisticsForShots()
        await Shots.pause(0.3)
        guard let explorer = view.explorerForShots else { throw Shots.Failure(description: "Columns under \(what) opened no Column Explorer") }
        let model = explorer.model
        func state() -> String { "\(model.phase), \(model.cards.filter { $0.summary != nil }.count) of \(model.cards.count) cards with numbers" }
        do {
            try await Shots.wait("the statistics") { model.phase == .complete }
        } catch {
            throw Shots.Failure(description: "Columns under \(what): the statistics did not arrive (\(state()))")
        }
        guard !model.cards.isEmpty, !model.basis.isEmpty else { throw Shots.Failure(description: "Columns under \(what): \(model.cards.count) cards, computed from \"\(model.basis)\"") }
        for card in model.cards {
            guard let summary = card.summary, summary.rowCount > 0, summary.approximateDistinctCount > 0 || summary.nullCount == summary.rowCount else {
                throw Shots.Failure(description: "Columns under \(what): the card of \(card.column.name) has no counts (\(state()))")
            }
            let ordered = card.column.typeClass == .number || card.column.typeClass == .temporal || card.column.typeClass == .text
            if ordered, summary.nullCount < summary.rowCount, card.rangeText == nil {
                throw Shots.Failure(description: "Columns under \(what): the card of \(card.column.name) has no smallest and largest value")
            }
            if card.column.typeClass == .number, summary.nullCount < summary.rowCount, summary.mean == nil || card.histogram == nil {
                throw Shots.Failure(description: "Columns under \(what): the card of the number \(card.column.name) has no mean or no histogram")
            }
        }
        // What the cards on screen say: the numbers, not the grey line of a card that waits.
        func told(_ said: [String]) -> Bool { !said.isEmpty && said.allSatisfy { $0.contains("distinct values") } }
        try? await Shots.wait("the cards on screen", timeout: 5) { told(explorer.cardTextsForShots) }
        let said = explorer.cardTextsForShots
        guard told(said) else { throw Shots.Failure(description: "Columns under \(what): the cards on screen say \(said)") }
        print("columns shots: \(what): \(model.basis): " + said.joined(separator: " | "))
        if let picture { try Shots.capture(of: explorer, picture, in: options) }
        view.closeStatisticsForShots()
        try? await Shots.wait("the popover to close", timeout: 3) { view.explorerForShots == nil }
        guard view.explorerForShots == nil, !model.isActive else { throw Shots.Failure(description: "Columns under \(what): closed, the Column Explorer is still \(view.explorerForShots == nil ? "gone" : "there") and \(model.isActive ? "at work" : "at rest")") }
    }

    // MARK: the session check (SessionCheck.swift): a conversation that has to come back

    /// The stand-in of the session check: two models ready, an answer about the check's own table.
    static let sessionServices: AskServices = {
        let assistant = MockAssistant(library: MockModelLibrary(physicalMemory: 64 << 30, ready: ["slide-rule-12b", "difference-engine-32b"]))
        assistant.setSQLFallback(.statements(["SELECT id FROM duck ORDER BY id DESC LIMIT 5", "SELECT id FROM ducks ORDER BY id DESC LIMIT 5"]))
        assistant.add(.words("forever", script: .hang))
        let services = AskServices.mock(assistant)
        services.opensNewWindowsAsking = false
        return services
    }()

    /// In the building phases: the first window asks, gets an answer with two results, and
    /// is left on the Ask surface with its trace open, a draft typed and the smaller model chosen.
    static func buildSession(_ controller: DatabaseWindowController) async throws {
        guard let setup = controller.surfaces.services.setup else { throw Shots.Failure(description: "no assistant in the session check") }
        try await Shots.wait("the list of models") { setup.isLoaded }
        setup.choose("slide-rule-12b")
        controller.surfaces.show(.ask)
        let turn = try await ask(controller, "How many ducks are there?")
        guard turn.state == .finished, turn.dataBlocks.count == 1, turn.steps.count == 2 else { throw Shots.Failure(description: "the answer of the session check is \(turn)") }
        try await Shots.wait("the answer's rows to be kept") { controller.model.ask.turns[0].dataBlocks.allSatisfy { $0.keptID != nil } }
        controller.model.ask.setTraceExpanded(true, for: turn.id)
        controller.surfaces.ask?.input.string = "and the geese?"
        controller.surfaces.ask?.textDidChange(Notification(name: NSText.didChangeNotification))
        // A second conversation, as a tab: a turn with rows of its own, a draft, a name; then the first one in front again.
        controller.newQueryTab(nil)
        guard controller.model.conversations.count == 2, controller.model.selectedConversation == 1 else { throw Shots.Failure(description: "⌘T made no second conversation") }
        let second = controller.model.ask
        let other = try await ask(controller, "And which ducks came last?")
        guard other.state == .finished, other.dataBlocks.count == 1 else { throw Shots.Failure(description: "the answer in the second conversation is \(other)") }
        try await Shots.wait("the second answer's rows to be kept") { second.turns[0].dataBlocks.allSatisfy { $0.keptID != nil } }
        controller.model.rename(second, to: "Last ducks")
        controller.surfaces.ask?.setQuestion("typed in the second tab")
        controller.model.selectConversation(0)
        // (Back to the editor: the rest of the check looks at what the editor draws.)
        controller.surfaces.show(.sql)
        controller.stateChanged(.now)
    }

    /// Before the process is killed: a question whose answer never ends.
    static func askWithoutEnd(_ controller: DatabaseWindowController, other: DatabaseWindowController) async throws {
        // The other window is left on the Ask surface: it has to come back on it.
        other.surfaces.show(.ask)
        controller.model.ask.draft = ""
        guard controller.model.ask.ask("Count them forever") != nil else { throw Shots.Failure(description: "could not ask the endless question") }
        try await Shots.wait("the endless answer to begin") { controller.model.ask.progressText == "Writing a query…" }
        controller.model.saveNow()
    }

    /// After the relaunch: what differs from what was left, in sentences.
    static func verifySession(_ controller: DatabaseWindowController, other: DatabaseWindowController, killed: Bool) async -> [String] {
        var problems: [String] = []
        func check(_ condition: Bool, _ what: @autoclosure () -> String) { if !condition { problems.append(what()) } }
        let conversation = controller.model.ask
        check(controller.surfaces.surface == .sql && other.surfaces.surface == (killed ? .ask : .sql), "the windows came back on the surfaces \(controller.surfaces.surface) and \(other.surfaces.surface)")
        check(controller.surfaces.services.setup?.activeModel?.id == "slide-rule-12b", "the chosen model is \(String(describing: controller.surfaces.services.setup?.activeModel?.id))")
        check(conversation.turns.count == (killed ? 2 : 1), "the conversation has \(conversation.turns.count) turns")
        guard let turn = conversation.turns.first else { return problems + ["the conversation is gone"] }
        check(turn.question == "How many ducks are there?" && turn.state == .finished && turn.isTraceExpanded, "the first turn is \(turn.question), \(turn.state), trace \(turn.isTraceExpanded)")
        check(turn.steps.count == 2 && turn.traceSummary == "Ran 1 query" && turn.failedAttempts.count == 1 && turn.model == "Slide Rule 12B", "its trace is \(turn.traceSummary) by \(turn.model ?? "nobody")")
        check(turn.dataBlocks.map(\.id) == ["r1"] && turn.dataBlocks.first?.sql == "SELECT id FROM ducks ORDER BY id DESC LIMIT 5", "its result is \(turn.dataBlocks)")
        if let slot = conversation.slot(for: "r1"), let page = try? await slot.base.page(offset: 0, count: 5) {
            check(slot.base.rowCount == 5 && page.text(row: 0, column: 0) == "41", "the kept rows are \(slot.base.rowCount), beginning with \(page.text(row: 0, column: 0) ?? "NULL")")
        } else {
            check(false, "the rows of the answer did not come back")
        }
        if killed {
            let last = conversation.turns.last
            check(last?.state == .interrupted && last?.question == "Count them forever", "the turn that was running came back as \(String(describing: last))")
            check(conversation.draft.isEmpty, "the draft is \(conversation.draft)")
        } else {
            check(conversation.draft == "and the geese?" && controller.surfaces.ask?.input.string == "and the geese?", "the draft is \(conversation.draft)")
        }
        // The second conversation: its tab behind the first, which is in front; its turn, its rows, its draft, its name.
        let model = controller.model
        check(model.conversations.count == 2 && model.selectedConversation == 0, "there are \(model.conversations.count) conversations, number \(model.selectedConversation) in front")
        check(controller.surfaces.askArea?.showsStrip == true, "two conversations show no tabs")
        if model.conversations.count == 2 {
            let second = model.conversations[1]
            check(second.title == "Last ducks" && second.draft == "typed in the second tab", "the second conversation is called \(second.title), its draft is \(second.draft)")
            check(second.turns.map(\.question) == ["And which ducks came last?"] && second.turns.first?.state == .finished, "the second conversation's turns are \(second.turns.map(\.question))")
            if let slot = second.slot(for: "r1"), let page = try? await slot.base.page(offset: 0, count: 5) {
                check(slot.base.rowCount == 5 && page.text(row: 0, column: 0) == "41", "the second conversation's kept rows are \(slot.base.rowCount)")
            } else {
                check(false, "the rows of the second conversation's answer did not come back")
            }
            check(second.id != conversation.id && !second.isRunning, "the second conversation is not its own")
        }
        print("session check: the conversation came back with \(conversation.turns.count) turn(s), its rows and the chosen model" + (problems.isEmpty ? "" : " — with problems"))
        return problems
    }

    static func scenes(_ options: Shots.Options) async throws {
        guard !options.mock else { throw Shots.Failure(description: "the Ask scenes run on DuckDB itself: leave out --mock-engine") }
        let appSettings = AppSettings(store: .standard)
        let wants: (String) -> Bool = { options.only.isEmpty || options.only.contains($0) }
        // Not a picture, and only when asked for by name: the mode switch driven hard (SwitchStress.swift).
        if options.only.contains("switch") {
            let environment = try Shots.environment(options, appSettings: appSettings)
            try await SwitchStress.run(options) { assistant, location in try await window(environment, assistant: assistant, location: location) }
            if options.only.count == 1 { return }
        }
        // Not a picture: the model's file taken away and put back while the app runs (the real list of models over a
        // folder of this run's own, with a file that is a model as far as its first bytes go; no model is ever run).
        if wants("model-file") {
            try await modelFileCheck(try Shots.environment(options, appSettings: appSettings), options: options)
            if options.only == ["model-file"] { return }
        }
        for dark in [false, true] {
            let suffix = dark ? "-dark" : "-light"
            NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let environment = try Shots.environment(options, appSettings: appSettings)
            func ready() -> MockAssistant { MockAssistant.demo() }

            // Only when asked for by name: what a Mac of each memory size is offered of the real catalogue (no model is
            // downloaded: the library is the stand-in, with the catalogue's entries and a memory size of its own).
            if options.only.contains("tiers") {
                let catalogue = LlamaCatalogue.models.map(\.entry)
                for gigabytes: UInt64 in [16, 32, 48, 64] {
                    let memory = gigabytes << 30
                    let library = MockModelLibrary(physicalMemory: memory, entries: ModelChoice.listed(catalogue, physicalMemory: memory))
                    let controller = try await window(environment, assistant: MockAssistant.demo(library: library), surface: nil)
                    let offered = controller.surfaces.services.setup?.offer?.id
                    guard let offered, offered == ModelChoice.recommended(among: catalogue, physicalMemory: memory)?.id else {
                        throw Shots.Failure(description: "a Mac with \(gigabytes) GB is offered \(offered ?? "nothing")")
                    }
                    controller.surfaces.show(.ask)
                    await Shots.pause(0.2)
                    try Shots.capture(controller.window, "tiers-\(gigabytes)gb-start" + suffix, in: options)
                    controller.showModels()
                    await Shots.pause(0.6)
                    guard let sheet = controller.window.attachedSheet else { throw Shots.Failure(description: "the list of models did not open") }
                    try Shots.capture(sheet, "tiers-\(gigabytes)gb-models" + suffix, in: options)
                    print("tiers: \(gigabytes) GB is offered \(offered) and listed \(await library.entries().map(\.id).joined(separator: ", "))")
                    await close(controller)
                }
                if options.only.count == 1 { continue }
            }

            // Only when asked for by name: the start page (AskStartPage.swift) at two window sizes, and that nothing of it is cut off.
            if options.only.contains("start") {
                let controller = try await window(environment, assistant: ready(), tables: false)
                try await AskStartPageView.pictures(of: controller, suffix: suffix, options: options)
                await close(controller)
                if options.only.count == 1 { continue }
            }

            // Only when asked for by name: files given to the conversation, then the SQL editor, whose sidebar lists their views
            // by itself and whose query tab reads one (AskFileViews.swift). The files are the sample's when the build has it
            // (or DUCKDB_APP_DEMO_DATA names its folder); else a folder the scene writes into its own home.
            if options.only.contains("views") {
                let controller = try await window(environment, assistant: ready(), tables: false)
                let conversation = controller.model.ask
                // Nothing in the catalog yet: no sidebar. What has the keyboard now has it afterwards.
                guard controller.chromeState.sidebarCollapsed, !controller.model.fileViewsReveal.isDone else { throw Shots.Failure(description: "a window with nothing in it shows its sidebar: \(controller.sidebarRule)") }
                let focus = controller.window.firstResponder
                let name: String
                if let sample = AskSample.penguins(resources: Bundle.main.resourceURL) {
                    guard conversation.trySample(sample) != nil else { throw Shots.Failure(description: "the sample could not be tried") }
                    name = "penguins"
                } else {
                    let folder = options.home.appendingPathComponent("pond data")
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try "id,name,pond\n1,Dewey,3\n2,Louie,4\n3,Huey,3\n4,Webby,4\n".write(to: folder.appendingPathComponent("ducks.csv"), atomically: true, encoding: .utf8)
                    try "pond,name,hectares\n3,North,1.5\n4,South,2.25\n".write(to: folder.appendingPathComponent("ponds.csv"), atomically: true, encoding: .utf8)
                    for month in 1...3 { try "day,seen\n2026-0\(month)-01,\(month * 12)\n2026-0\(month)-15,\(month * 9)\n".write(to: folder.appendingPathComponent("counts-2026-0\(month).csv"), atomically: true, encoding: .utf8) }
                    guard conversation.investigate([folder]) != nil else { throw Shots.Failure(description: "the folder could not be dropped") }
                    name = "ducks"
                }
                await conversation.waitUntilIdle()
                await conversation.waitForFileViews()
                await controller.model.waitForCatalog()
                guard let files = controller.model.catalog.databases.first(where: AskFileViews.holdsViews), files.schemas.flatMap(\.tables).contains(where: { $0.name == name }) else {
                    throw Shots.Failure(description: "the files' views are not in the window's catalog: \(controller.model.catalog.databases.map(\.name))")
                }
                // The sidebar came by itself, with the database of the views open and its views listed: nothing was clicked,
                // nothing is selected, and the keyboard is where it was.
                try await Shots.wait("the sidebar to come") { !controller.chromeState.sidebarCollapsed }
                await Shots.pause(0.6)
                let sidebar = controller.sidebar
                guard !controller.sidebarRule.userDecided, controller.model.fileViewsReveal.isDone, sidebar.isOpenForShots(path: [files.name]), sidebar.rowsForShots.contains("1 \(name)") else {
                    throw Shots.Failure(description: "the first view did not open \(files.name) in the sidebar: \(sidebar.rowsForShots), \(controller.sidebarRule)")
                }
                guard !sidebar.hasSelectionForShots, controller.window.firstResponder === focus, controller.surfaces.surface == .ask else {
                    throw Shots.Failure(description: "opening \(files.name) in the sidebar took the selection or the keyboard")
                }
                controller.settleSidebarForShots()
                await Shots.pause(0.3)
                try Shots.capture(controller.window, "views-ask" + suffix, in: options)
                print("shots: views: the sidebar while asking: " + sidebar.rowsForShots.joined(separator: ", "))
                // Folded shut by the person: it stays shut when another file is given and its view is made, and is kept so.
                sidebar.collapseForShots(path: [files.name])
                let later = options.home.appendingPathComponent("later.csv")
                try "id,seen\n1,12\n2,9\n".write(to: later, atomically: true, encoding: .utf8)
                guard conversation.investigate([later]) != nil else { throw Shots.Failure(description: "the second file could not be dropped") }
                await conversation.waitUntilIdle()
                await conversation.waitForFileViews()
                await controller.model.waitForCatalog()
                await Shots.pause(0.4)
                guard controller.model.catalog.databases.first(where: AskFileViews.holdsViews)?.schemas.flatMap(\.tables).contains(where: { $0.name == "later" }) == true else { throw Shots.Failure(description: "the second file has no view") }
                guard !sidebar.isOpenForShots(path: [files.name]), !sidebar.rowsForShots.contains("1 later"), sidebar.stateToKeep?.expanded.contains([files.name]) == false else {
                    throw Shots.Failure(description: "\(files.name) was folded shut and a later view opened it again: \(sidebar.rowsForShots)")
                }
                controller.surfaces.show(.sql)
                await Shots.pause(0.3)
                controller.sidebar.expand(path: [files.name, "main", name])
                Shots.setText(controller, "FROM \(files.name).\(name);")
                try await Shots.runAndWait(controller)
                try await Shots.waitForRows(controller)
                await Shots.pause(0.4)
                try Shots.capture(controller.window, "views-sidebar" + suffix, in: options)
                print("shots: views: \(files.name): " + files.schemas.flatMap(\.tables).map { "\($0.name) (\($0.comment ?? "no comment"))" }.joined(separator: ", "))
                await close(controller)
                if options.only.count == 1 { continue }
            }

            // Only when asked for by name: the toolbar of a window that asks, of one with the SQL editor up beside it, and of Terminal mode.
            if options.only.contains("toolbar") {
                let editorItems = ToolbarItems.identifiers(for: .editor), askItems = ToolbarItems.identifiers(for: .editor, asking: true)
                func names(_ controller: DatabaseWindowController) -> [String] { controller.toolbarItemsForShots.filter { ToolbarItems.ofTheEditor.contains($0) || $0 == ToolbarItems.mode } }
                func holds(_ controller: DatabaseWindowController, _ wanted: [String], _ what: String) throws {
                    let wanted = wanted.filter { ToolbarItems.ofTheEditor.contains($0) || $0 == ToolbarItems.mode }
                    guard names(controller) == wanted else { throw Shots.Failure(description: "the toolbar \(what) holds \(controller.toolbarItemsForShots)") }
                }
                let controller = try await window(environment, assistant: ready())
                _ = try await ask(controller, "What is our revenue by country?")
                try holds(controller, askItems, "of a window that asks")
                let switchAt = controller.modeSwitchFrameForShots
                try Shots.capture(controller.window, "toolbar-ask" + suffix, in: options)
                // A second window with the SQL editor up: each has its own items, at the same time.
                let other = try await window(environment, assistant: ready(), surface: .sql)
                await Shots.pause(0.3)
                try holds(other, editorItems, "of a window with the SQL editor up")
                try holds(controller, askItems, "of the asking window, with an editor window beside it")
                try Shots.capture(other.window, "toolbar-sql" + suffix, in: options)
                // The same window, to the editor and back: the items come back with their state, and go again; the switch stays where it was.
                controller.surfaces.show(.sql)
                await Shots.pause(0.3)
                try holds(controller, editorItems, "after the change to the SQL editor")
                guard controller.modeSwitchFrameForShots == switchAt, Array(controller.editorItemsEnabledForShots.prefix(2)) == [true, true] else {       // (the Column Explorer needs a result)
                    throw Shots.Failure(description: "in the SQL editor the switch is at \(controller.modeSwitchFrameForShots) (asking: \(switchAt)), its items enabled: \(controller.editorItemsEnabledForShots)")
                }
                try Shots.capture(controller.window, "toolbar-sql-after-ask" + suffix, in: options)
                controller.surfaces.show(.ask)
                await Shots.pause(0.3)
                try holds(controller, askItems, "back on the Ask surface")
                try holds(other, editorItems, "of the editor window, after the other one changed twice")
                guard controller.modeSwitchFrameForShots == switchAt else { throw Shots.Failure(description: "back on the Ask surface the switch is at \(controller.modeSwitchFrameForShots), not \(switchAt)") }
                // Terminal mode has no toolbar; back from it the asking window has the asking window's items.
                await controller.performSwitch(to: .terminal)
                await Shots.pause(2)
                guard controller.toolbarItemsForShots.isEmpty else { throw Shots.Failure(description: "Terminal mode has a toolbar: \(controller.toolbarItemsForShots)") }
                try Shots.capture(controller.window, "toolbar-terminal" + suffix, in: options)
                await controller.performSwitch(to: .editor)
                await Shots.pause(0.5)
                try holds(controller, controller.surfaces.surface == .ask ? askItems : editorItems, "back from the terminal")
                await close(other)
                await close(controller)
                if options.only.count == 1 { continue }
            }

            // Only when asked for by name: tables the model typed into its answer (Workbench: TypedTable.swift).
            if options.only.contains("typed") {
                for scene in Self.typedTables {
                    let assistant = ready()
                    assistant.setFallback(MockScript(scene.queries.map { .call(ToolName.runQuery, ["sql": $0]) } + [.say(scene.answer)]))
                    let controller = try await window(environment, assistant: assistant)
                    controller.model.ask.usesToolSession = true
                    let turn = try await ask(controller, scene.question)
                    guard turn.state == .finished else { throw Shots.Failure(description: "the answer with a typed table (\(scene.name)) is \(turn)") }
                    controller.surfaces.ask?.scrollToLastTurn()
                    await Shots.pause(0.6)
                    try Shots.capture(controller.window, "ask-typed-\(scene.name)" + suffix, in: options)
                    await close(controller)
                }
                if options.only.count == 1 { continue }
            }

            // Only when asked for by name: "Columns" under the results of answers, on DuckDB itself. An answer that shows the
            // result of an earlier step as well as its last one, then a second answer: the Column Explorer of each of them,
            // the earlier turn's included, gets its numbers; one that is closed, or whose answer goes, computes nothing more.
            if options.only.contains("columns") {
                let customers = "SELECT customer_id, customer_name, country, signup_date, is_active FROM customers"
                let revenue = "FROM orders JOIN customers USING (customer_id)\nSELECT country, count(*) AS orders, sum(order_total) AS revenue\nGROUP BY ALL\nORDER BY revenue DESC"
                let assistant = ready()
                assistant.setFallback(MockScript([.call(ToolName.runQuery, ["sql": customers]), .call(ToolName.runQuery, ["sql": revenue]),
                                                  .say("The customers, to begin with:\n\n{{result:$1}}\n\nAnd what each country brings in:\n\n{{result:$2}}")]))
                let controller = try await window(environment, assistant: assistant)
                let conversation = controller.model.ask
                conversation.usesToolSession = true
                let first = try await ask(controller, "Who are our customers, and where does the money come from?")
                guard first.state == .finished, first.dataBlocks.count == 2 else { throw Shots.Failure(description: "the answer with the result of an earlier step is \(first)") }
                func view(_ turn: AskTurn, _ index: Int) throws -> AskDataView {
                    guard let view = controller.surfaces.ask?.turnView(turn.id)?.dataView(turn.dataBlocks[index].id) else { throw Shots.Failure(description: "no view of result \(index) of \(turn.question)") }
                    return view
                }
                try await columns(of: view(first, 0), "the result of an earlier step", picture: "columns-step" + suffix, in: options)
                try await columns(of: view(first, 1), "the last result of an answer", picture: "columns-last" + suffix, in: options)
                // A second answer; then the first one's results again: an earlier turn's.
                assistant.setFallback(MockScript([.call(ToolName.runQuery, ["sql": "SELECT order_id, order_total, ordered_at FROM orders ORDER BY order_total DESC LIMIT 200"]), .say("The largest orders:\n\n{{result:$last}}")]))
                let second = try await ask(controller, "Which orders were the largest?")
                guard second.state == .finished, second.dataBlocks.count == 1 else { throw Shots.Failure(description: "the second answer is \(second)") }
                try await columns(of: view(second, 0), "the result of a second answer", in: options)
                try await columns(of: view(first, 0), "the result of an earlier turn's step", in: options)
                try await columns(of: view(first, 1), "the result of an earlier turn", in: options)
                // Closed while it computes: nothing goes on for it; opened again, the numbers come.
                let again = try view(second, 0)
                again.showStatisticsForShots()
                guard let early = again.explorerForShots else { throw Shots.Failure(description: "Columns opened no Column Explorer the second time") }
                again.closeStatisticsForShots()
                try? await Shots.wait("the popover to close", timeout: 3) { again.explorerForShots == nil }
                guard again.explorerForShots == nil, !early.model.isActive, early.model.phase != .loading(stage: 1) else { throw Shots.Failure(description: "closed at once, the Column Explorer is \(early.model.phase)") }
                try await columns(of: again, "a result whose explorer was closed at once", in: options)
                // The answer goes while its explorer is open (the question is asked again): the explorer goes with it.
                again.showStatisticsForShots()
                guard let last = again.explorerForShots else { throw Shots.Failure(description: "Columns opened no Column Explorer the third time") }
                assistant.setFallback(MockScript([.say("Nothing to show.")]))
                _ = conversation.reask(second.id, "Never mind")
                await conversation.waitUntilIdle()
                await Shots.pause(0.5)
                guard again.explorerForShots == nil, !last.model.isActive, last.view.window?.isVisible != true else { throw Shots.Failure(description: "the answer went and its Column Explorer stayed (\(last.model.phase))") }
                await close(controller)
                if options.only.count == 1 { continue }
            }

            // Only when asked for by name: where the charts meet the tables the model types. A chart that was asked for whose rows
            // the model typed as well (the chart, once, where the result is cited); a result that stands where its rows were
            // typed, with its "Chart" switch on; a table of the model's own. Under a result both "Chart" and "Columns" are there.
            if options.only.contains("merged") {
                let revenue = "FROM orders JOIN customers USING (customer_id)\nSELECT country, count(*) AS orders, sum(order_total) AS revenue\nGROUP BY ALL\nORDER BY revenue DESC"
                let bars = #"{"mark": "bar", "encoding": {"x": {"field": "country", "type": "nominal", "sort": "-y", "title": "Country"}, "y": {"field": "revenue", "type": "quantitative", "title": "Revenue"}}}"#
                /// The rows as a model types them: under other names, the numbers written for a person.
                func typed(_ controller: DatabaseWindowController) async throws -> String {
                    guard let session = controller.model.selectedTab?.session, case .result(let handle) = await session.run(revenue, onProgress: nil).status else { throw Shots.Failure(description: "no rows to type") }
                    defer { handle.dispose() }
                    let page = try await handle.page(offset: 0, count: handle.rowCount)
                    let rows = (0..<page.rowCount).map { row in
                        "| " + [page.text(row: row, column: 0) ?? "", AskDataView.grouped(page.text(row: row, column: 1) ?? ""), "$" + AskDataView.grouped(page.text(row: row, column: 2) ?? "")].joined(separator: " | ") + " |"
                    }
                    return (["| Country | Orders | Revenue |", "|---|---|---|"] + rows).joined(separator: "\n")
                }
                func buttons(_ view: AskDataView, _ what: String) async throws {
                    guard view.buttonsForShots == ["Chart", "Columns"] else { throw Shots.Failure(description: "under \(what) the buttons are \(view.buttonsForShots)") }
                    // "Columns": the Column Explorer of the result, with the numbers of its columns.
                    try await columns(of: view, what, in: options)
                }

                // 1. Plotted, cited and typed.
                var assistant = ready()
                var controller = try await window(environment, assistant: assistant)
                var table = try await typed(controller)
                assistant.setFallback(MockScript([DemoScripts.plot(revenue, bars), .say("Germany and the United States bring in the most revenue:\n\n{{result:$last}}\n\nThe same numbers as a table:\n\n\(table)\n\nThe other four countries are close to each other.")]))
                controller.model.ask.usesToolSession = true
                // (A question the stand-in has no answer of its own for: the script above is what answers.)
                var turn = try await ask(controller, "Draw what each country brings in as bars.")
                guard turn.state == .finished, turn.dataBlocks.count == 1, let block = turn.dataBlocks.first, block.style == .chart, block.chart?.isShown == true,
                      turn.answer.contains("The same numbers as a table:"), !turn.answer.contains("|---"),
                      let view = controller.surfaces.ask?.turnView(turn.id)?.dataView(block.id) else { throw Shots.Failure(description: "the chart with its typed table is \(turn)") }
                try await Shots.wait("the chart of \(block.id)") { view.chartBoxForShots.chartViewForShots.scene != nil }
                guard !view.showsRowsForShots else { throw Shots.Failure(description: "a chart that was asked for shows its rows as well") }
                try await buttons(view, "a chart that was asked for")
                controller.surfaces.ask?.scrollToLastTurn()
                await Shots.pause(0.5)
                try Shots.capture(controller.window, "merged-plot-typed" + suffix, in: options)
                print("merged shots: \(AskCharts.line(id: block.id, scene: view.chartBoxForShots.chartViewForShots.scene!)), buttons \(view.buttonsForShots)")
                // Its switch off: the rows, in the chart's place.
                view.setChartShown(false)
                try await rows(controller, turn.id)
                guard view.showsRowsForShots, view.buttonsForShots == ["Chart", "Columns"] else { throw Shots.Failure(description: "the switch of the chart does not show its rows") }
                try Shots.capture(controller.window, "merged-plot-typed-rows" + suffix, in: options)
                await close(controller)

                // 2. Typed and not plotted: the result's table at the table's place; then its "Chart" switch.
                assistant = ready()
                controller = try await window(environment, assistant: assistant)
                table = try await typed(controller)
                assistant.setFallback(MockScript([.call(ToolName.runQuery, ["sql": revenue]), .say("Revenue by country, the largest first:\n\n\(table)\n\nGermany and the United States lead.")]))
                controller.model.ask.usesToolSession = true
                turn = try await ask(controller, "Which countries do we sell the most to?")
                guard turn.state == .finished, turn.dataBlocks.count == 1, let replaced = turn.dataBlocks.first, replaced.style == .table, replaced.chart == nil,
                      turn.answer.contains("Germany and the United States lead."), !turn.answer.contains("|---"),
                      let tableView = controller.surfaces.ask?.turnView(turn.id)?.dataView(replaced.id) else { throw Shots.Failure(description: "the result at its typed table's place is \(turn)") }
                try await buttons(tableView, "a result that took a typed table's place")
                tableView.setChartShown(true)
                try await Shots.wait("the chart of \(replaced.id)") { tableView.chartBoxForShots.chartViewForShots.scene != nil }
                guard tableView.showsRowsForShots, let kept = controller.model.ask.persisted.turns.flatMap(\.dataBlocks).first(where: { $0.id == replaced.id }), kept.style == .table, kept.chart?.isShown == true else {
                    throw Shots.Failure(description: "the Chart switch of a result that took a typed table's place did not show and keep a chart")
                }
                controller.surfaces.ask?.scrollToLastTurn()
                await Shots.pause(0.5)
                try Shots.capture(controller.window, "merged-typed-chart" + suffix, in: options)
                print("merged shots: \(AskCharts.line(id: replaced.id, scene: tableView.chartBoxForShots.chartViewForShots.scene!)), buttons \(tableView.buttonsForShots)")
                await close(controller)

                // 3. A table of the model's own: no result behind it, the lighter table.
                if let scene = Self.typedTables.first(where: { $0.name == "own" }) {
                    assistant = ready()
                    assistant.setFallback(MockScript(scene.queries.map { .call(ToolName.runQuery, ["sql": $0]) } + [.say(scene.answer)]))
                    controller = try await window(environment, assistant: assistant)
                    controller.model.ask.usesToolSession = true
                    turn = try await ask(controller, scene.question)
                    guard turn.state == .finished, turn.answer.contains("|---") else { throw Shots.Failure(description: "the answer with a table of the model's own is \(turn)") }
                    controller.surfaces.ask?.scrollToLastTurn()
                    await Shots.pause(0.6)
                    try Shots.capture(controller.window, "merged-typed-own" + suffix, in: options)
                    await close(controller)
                }
                if options.only.count == 1 { continue }
            }

            if wants("first-run") {
                // No model at all: a new window is the SQL editor, with one quiet line about asking.
                var controller = try await window(environment, assistant: MockAssistant.demo(library: MockModelLibrary()), surface: nil)
                guard controller.surfaces.surface == .sql, controller.surfaces.showsOfferForShots else { throw Shots.Failure(description: "a window without a model is not the SQL editor with the offer") }
                try Shots.capture(controller.window, "ask-first-run-sql" + suffix, in: options)
                controller.surfaces.show(.ask)
                await Shots.pause(0.2)
                try Shots.capture(controller.window, "ask-first-run" + suffix, in: options)
                await close(controller)
                // A Mac below the minimum is told so plainly, and offered nothing.
                controller = try await window(environment, assistant: MockAssistant.demo(library: MockModelLibrary(physicalMemory: 8 << 30)), surface: nil)
                guard controller.surfaces.surface == .sql, !controller.surfaces.showsOfferForShots else { throw Shots.Failure(description: "an 8 GB Mac was offered a model") }
                controller.surfaces.show(.ask)
                await Shots.pause(0.2)
                try Shots.capture(controller.window, "ask-first-run-8gb" + suffix, in: options)
                await close(controller)
                // And with a model ready, a new window asks.
                controller = try await window(environment, assistant: ready(), surface: nil)
                guard controller.surfaces.surface == .ask else { throw Shots.Failure(description: "a new window with a model ready does not ask") }
                await close(controller)
            }
            if wants("download") {
                let library = MockModelLibrary()
                library.set(.downloading(received: 3_100_000_000, total: 7_400_000_000, isPaused: false), for: "slide-rule-12b")
                let controller = try await window(environment, assistant: MockAssistant.demo(library: library))
                try Shots.capture(controller.window, "ask-download" + suffix, in: options)
                library.set(.ready, for: "abacus-4b")
                controller.showModels()
                await Shots.pause(0.6)
                if let sheet = controller.window.attachedSheet { try Shots.capture(sheet, "ask-models" + suffix, in: options) }
                await close(controller)
            }
            if wants("empty") {
                var controller = try await window(environment, assistant: ready())
                try Shots.capture(controller.window, "ask-empty" + suffix, in: options)
                await close(controller)
                controller = try await window(environment, assistant: ready(), tables: false)
                try Shots.capture(controller.window, "ask-empty-no-data" + suffix, in: options)
                let file = options.home.appendingPathComponent("readings.csv")
                try "station;day;celsius\nA;2026-01-01;3.5\nB;2026-01-01;-1.5\n".write(to: file, atomically: true, encoding: .utf8)
                controller.model.ask.addSubject(file)
                controller.surfaces.ask?.input.string = "What is in here?"
                controller.surfaces.ask?.textDidChange(Notification(name: NSText.didChangeNotification))
                await Shots.pause(0.2)
                try Shots.capture(controller.window, "ask-empty-file" + suffix, in: options)
                await close(controller)
            }
            if wants("answer") {
                let controller = try await window(environment, assistant: ready())
                let turn = try await ask(controller, "What is our revenue by country?")
                guard turn.state == .finished, turn.dataBlocks.count == 1, turn.steps.count == 1 else { throw Shots.Failure(description: "the answer is \(turn)") }
                try Shots.capture(controller.window, "ask-answer" + suffix, in: options)
                // A follow-up refines the statement before it.
                let second = try await ask(controller, "only for Germany")
                guard second.dataBlocks.first?.rowCount == 1 else { throw Shots.Failure(description: "the follow-up is \(second)") }
                try Shots.capture(controller.window, "ask-follow-up" + suffix, in: options)
                await close(controller)
            }
            if wants("chart") {
                // A result's "Chart" switch: the rows as a chart above their table, kept with the conversation.
                let controller = try await window(environment, assistant: ready())
                for (question, name) in [("What is our revenue by country?", "ask-chart"), ("Revenue by month?", "ask-chart-line")] {
                    let turn = try await ask(controller, question)
                    guard let block = turn.dataBlocks.first, let view = controller.surfaces.ask?.turnView(turn.id)?.dataView(block.id) else { throw Shots.Failure(description: "no result to chart in \(turn)") }
                    view.setChartShown(true)
                    try await Shots.wait("the chart of \(block.id)") { view.chartBoxForShots.chartViewForShots.scene != nil }
                    controller.surfaces.ask?.scrollToLastTurn()
                    await Shots.pause(0.4)
                    try Shots.capture(controller.window, name + suffix, in: options)
                    guard let kept = controller.model.ask.persisted.turns.flatMap(\.dataBlocks).first(where: { $0.id == block.id })?.chart, kept.isShown, !kept.spec.isEmpty else {
                        throw Shots.Failure(description: "the chart of \(block.id) is not kept with the conversation")
                    }
                    print("chart shots: \(AskCharts.line(id: block.id, scene: view.chartBoxForShots.chartViewForShots.scene!))")
                }
                await close(controller)
            }
            if wants("plot") {
                // A chart that was asked for: the model's plot tool on the Palmer penguins (scripts/build-demo-data.sh), a bar, lines and a scatter.
                // The chart stands where the answer names the result; its rows are behind the "Chart" switch.
                let sample = AskSample.penguins(resources: Bundle.main.resourceURL)?.files.first?.path ?? FileManager.default.currentDirectoryPath + "/build/demo/penguins/penguins.parquet"
                guard FileManager.default.fileExists(atPath: sample) else { throw Shots.Failure(description: "no penguins to plot at \(sample): run scripts/build-demo-data.sh") }
                let controller = try await window(environment, assistant: ready())
                guard let session = controller.model.selectedTab?.session else { throw Shots.Failure(description: "no session") }
                if case .failed(let error) = await session.run("CREATE TABLE penguins AS FROM \(AskSQL.literal(sample))", onProgress: nil).status { throw Shots.Failure(description: "the penguins: \(error)") }
                controller.model.refreshCatalog()
                await controller.model.waitForCatalog()
                // (The stand-in works as the agent here, as the real model does: plot is a tool of the tool session.)
                controller.model.ask.usesToolSession = true
                for (question, name) in [("How many penguins are there of each species? As a bar chart, please.", "ask-plot-bar"),
                                         ("Plot the average body mass of the penguins per year and species as a line chart.", "ask-plot-line"),
                                         ("Make a scatter plot of the penguins: bill length against bill depth, by species.", "ask-plot-scatter")] {
                    let turn = try await ask(controller, question)
                    guard let block = turn.dataBlocks.first, block.style == .chart, let view = controller.surfaces.ask?.turnView(turn.id)?.dataView(block.id) else { throw Shots.Failure(description: "no chart in \(turn)") }
                    try await Shots.wait("the chart of \(block.id)") { view.chartBoxForShots.chartViewForShots.scene != nil }
                    controller.surfaces.ask?.scrollToLastTurn()
                    await Shots.pause(0.4)
                    try Shots.capture(controller.window, name + suffix, in: options)
                    print("plot shots: \(AskCharts.line(id: block.id, scene: view.chartBoxForShots.chartViewForShots.scene!))")
                }
                // The switch of the last one: off shows the rows in the chart's place.
                if let turn = controller.model.ask.turns.last, let block = turn.dataBlocks.first, let view = controller.surfaces.ask?.turnView(turn.id)?.dataView(block.id) {
                    view.setChartShown(false)
                    try await rows(controller, turn.id)
                    try Shots.capture(controller.window, "ask-plot-rows" + suffix, in: options)
                }
                await close(controller)
            }
            if wants("tabs") {
                // One conversation: no strip, the surface as it was before there were tabs.
                let controller = try await window(environment, assistant: ready())
                guard let area = controller.surfaces.askArea else { throw Shots.Failure(description: "no Ask surface") }
                let model = controller.model
                _ = try await ask(controller, "What is our revenue by country?")
                guard model.conversations.count == 1, !area.showsStrip else { throw Shots.Failure(description: "one conversation shows a strip of tabs") }
                try Shots.capture(controller.window, "ask-tabs-one" + suffix, in: options)
                // ⌘T: a second conversation, empty, in front; the strip is there, each tab called by its first question.
                controller.newQueryTab(nil)
                await Shots.pause(0.3)
                guard model.conversations.count == 2, model.selectedConversation == 1, area.showsStrip, model.ask.turns.isEmpty else { throw Shots.Failure(description: "⌘T made no second conversation") }
                try Shots.capture(controller.window, "ask-tabs-new" + suffix, in: options)
                let second = model.ask
                _ = try await ask(controller, "Revenue by country once more, as a check")
                // A third: its question takes long. While it works, the second tab asks and waits for it.
                controller.newQueryTab(nil)
                let third = model.ask
                _ = try await ask(controller, "How many pairs of numbers share a remainder?", wait: false)
                try await Shots.wait("the run to begin") { third.progressText?.hasPrefix("Running") == true }
                model.selectConversation(1)
                controller.surfaces.ask?.setQuestion("only for Germany")
                controller.surfaces.ask?.send(nil)
                try await Shots.wait("the second tab to wait for its turn") { second.isWaitingInLine }
                await Shots.pause(1.0)
                guard second.isRunning, third.isRunning, second.turns.count == 2, second.turns[1].state == .running else { throw Shots.Failure(description: "the second tab does not wait: \(second.turns.map(\.state))") }
                try Shots.capture(controller.window, "ask-tabs-waiting" + suffix, in: options)
                // The first tab in front: two tabs at work beside it.
                model.selectConversation(0)
                controller.surfaces.ask?.scrollToLastTurn()
                await Shots.pause(1.0)
                try Shots.capture(controller.window, "ask-tabs-three" + suffix, in: options)
                // The working tab in front, with its progress line.
                model.selectConversation(2)
                await Shots.pause(1.0)
                try Shots.capture(controller.window, "ask-tabs-working" + suffix, in: options)
                // Stop there: the second tab's turn is let through and answered while the first is in front; its tab says so.
                model.selectConversation(0)
                third.cancel()
                await third.waitUntilIdle()
                await second.waitUntilIdle()
                await Shots.pause(0.5)
                guard second.turns.map(\.state) == [.finished, .finished], second.hasUnseenAnswer, third.turns[0].state == .cancelled, !third.hasUnseenAnswer else {
                    throw Shots.Failure(description: "after the stop: \(second.turns.map(\.state)) \(second.hasUnseenAnswer) \(third.turns.map(\.state))")
                }
                try Shots.capture(controller.window, "ask-tabs-unseen" + suffix, in: options)
                // ⌘W closes the tab in front (a working one too); ⌥⌘T brings it back; the last one closes the window.
                model.selectConversation(1)
                controller.closeTabOrWindow()
                guard model.conversations.count == 2, model.closedConversations.count == 1 else { throw Shots.Failure(description: "⌘W did not close the conversation") }
                controller.reopenClosedQueryTab(nil)
                guard model.conversations.count == 3, model.ask.turns.count == 2 else { throw Shots.Failure(description: "the closed conversation did not come back") }
                for conversation in model.conversations { conversation.cancel() }
                await close(controller)
            }
            if wants("log") {
                // The query log of a turn in which the model explored a folder: shown (the default), a result's rows opened, and hidden by the setting.
                let controller = try await window(environment, assistant: ready())
                let settings = controller.surfaces.services.settings
                settings.hidesQueryLog = false
                controller.model.ask.restore(PersistedConversation(turns: [Self.exploringTurn]))
                await Shots.pause(0.4)
                controller.surfaces.ask?.scrollToLastTurn()
                await Shots.pause(0.2)
                try Shots.capture(controller.window, "ask-log-shown" + suffix, in: options)
                controller.surfaces.ask?.turnView(Self.exploringTurn.id)?.openRowsForShots(of: "c1")
                await Shots.pause(0.3)
                try Shots.capture(controller.window, "ask-log-rows" + suffix, in: options)
                controller.surfaces.ask?.turnView(Self.exploringTurn.id)?.showFailedAttemptsForShots()
                await Shots.pause(0.3)
                try Shots.capture(controller.window, "ask-log-attempts" + suffix, in: options)
                settings.hidesQueryLog = true
                await Shots.pause(0.3)
                guard controller.model.ask.turns.first?.showsLog(hiddenBySetting: settings.hidesQueryLog) == false else { throw Shots.Failure(description: "the setting does not hide the log") }
                try Shots.capture(controller.window, "ask-log-hidden" + suffix, in: options)
                // Opened by the person, it stays open for that turn whatever the setting says.
                controller.model.ask.setTraceExpanded(true, for: Self.exploringTurn.id)
                guard controller.model.ask.persisted.turns.first?.logShown == true else { throw Shots.Failure(description: "the person's choice is not kept with the turn") }
                settings.hidesQueryLog = false
                await close(controller)
            }
            if wants("repaired") {
                let controller = try await window(environment, assistant: ready())
                let turn = try await ask(controller, "Revenue by month?")
                guard turn.steps.count == 2, turn.traceSummary == "Ran 1 query", turn.failedAttempts.count == 1 else { throw Shots.Failure(description: "not repaired: \(turn.steps)") }
                try Shots.capture(controller.window, "ask-repaired" + suffix, in: options)
                controller.model.ask.setTraceExpanded(true, for: turn.id)
                try await rows(controller, turn.id)
                try Shots.capture(controller.window, "ask-repaired-trace" + suffix, in: options)
                await close(controller)
            }
            if wants("proposal") {
                let controller = try await window(environment, assistant: ready())
                let turn = try await ask(controller, "Delete the customers that are not active")
                guard turn.proposals.first?.state == .pending else { throw Shots.Failure(description: "no proposal: \(turn)") }
                try Shots.capture(controller.window, "ask-proposal" + suffix, in: options)
                await controller.model.ask.runProposal(turn.proposals[0].id)
                await Shots.pause(0.2)
                try Shots.capture(controller.window, "ask-proposal-run" + suffix, in: options)
                await close(controller)
            }
            if wants("several") {
                // An answer about several results, none of them cited: one table under each item.
                let assistant = ready()
                let queries = ["FROM customers LIMIT 5", "FROM orders LIMIT 5", "SELECT country, count(*) AS customers FROM customers GROUP BY ALL ORDER BY customers DESC",
                               "SELECT customer_id, sum(order_total) AS total FROM orders GROUP BY ALL ORDER BY total DESC LIMIT 5",
                               "SELECT country, count(*) AS orders FROM orders JOIN customers USING (customer_id) GROUP BY ALL ORDER BY orders DESC"]
                assistant.setFallback(MockScript(queries.map { .call(ToolName.runQuery, ["sql": $0]) } + [.say("Here are all 5 views of the shop, each showing a few rows:\n1. Customers\n2. Orders\n3. Customers per country\n4. The customers who spent most\n5. Orders per country")]))
                let controller = try await window(environment, assistant: assistant)
                controller.model.ask.usesToolSession = true
                let turn = try await ask(controller, "Show me a few rows of each of the five views of the shop")
                guard turn.dataBlocks.map(\.sql) == queries, turn.dataBlocks.allSatisfy({ controller.model.ask.slot(for: $0.id) != nil }) else { throw Shots.Failure(description: "the answer about five results shows \(turn.dataBlocks.map(\.id))") }
                controller.surfaces.ask?.scrollToLastTurn()
                await Shots.pause(0.8)
                try Shots.capture(controller.window, "ask-several" + suffix, in: options)
                controller.surfaces.ask?.scrollToEndForShots()
                await Shots.pause(0.3)
                try Shots.capture(controller.window, "ask-several-end" + suffix, in: options)
                await close(controller)
            }
            if wants("drop") {
                // A file dropped on the conversation: the target while it is dragged, then the turn it begins.
                let assistant = MockAssistant(library: MockModelLibrary(ready: ["slide-rule-12b"]))
                let folder = options.home.appendingPathComponent("harbour-data")
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let file = folder.appendingPathComponent("ais-2025-06-30.csv")
                let controller = try await window(environment, assistant: assistant, tables: false)
                if let session = controller.model.selectedTab?.session {
                    _ = await session.run("COPY (SELECT 200000000 + (i * 7919) % 24081 AS mmsi, TIMESTAMP '2025-06-30' + INTERVAL (i * 3) SECOND AS ts, round(51.9 + (i % 400) / 1000.0, 4) AS lat, round(4.1 + (i % 700) / 1000.0, 4) AS lon, CASE WHEN i % 9 = 0 THEN NULL ELSE (i % 23) / 2.0 END AS speed, 'NL' AS flag FROM range(28800) t(i)) TO '\(file.path)'", onProgress: nil)
                }
                let path = file.path
                assistant.setFallback(MockScript([.call(ToolName.runQuery, ["sql": "DESCRIBE FROM '\(path)'"]), .call(ToolName.runQuery, ["sql": "SELECT count(*) AS rows, count(DISTINCT mmsi) AS ships, min(ts) AS first_seen, max(ts) AS last_seen, count(*) - count(speed) AS without_speed FROM '\(path)'"]),
                                                  .call(ToolName.runQuery, ["sql": "FROM '\(path)' LIMIT 10"]),
                                                  .say("A CSV file of ship positions: 28,800 rows, one every three seconds for **24 hours** of 30 June 2025, from 24,081 ships.\n\n{{result:r3}}\n\nTwo things stand out: `speed` is missing in one row of nine, and `flag` is `NL` in every row.\n\nNext questions:\n- How many ships were seen each hour?\n- Which ships moved fastest?\n- Where are the positions without a speed?")]))
                controller.model.ask.usesToolSession = true
                controller.surfaces.ask?.showDropTargetForShots(true)
                await Shots.pause(0.2)
                try Shots.capture(controller.window, "ask-drop-target" + suffix, in: options)
                controller.surfaces.ask?.showDropTargetForShots(false)
                guard controller.surfaces.ask?.dropped([file]) == true else { throw Shots.Failure(description: "the drop was not taken") }
                await controller.model.ask.waitUntilIdle()
                guard let turn = controller.model.ask.turns.last, turn.question == "ais-2025-06-30.csv", turn.state == .finished, turn.suggestions?.count == 3, turn.dataBlocks.count == 1,
                      controller.surfaces.ask?.turnView(turn.id)?.suggestionCountForShots == 3 else {
                    let turn = controller.model.ask.turns.last
                    throw Shots.Failure(description: "the turn of the drop: \(turn?.question ?? "-") \(String(describing: turn?.state)) suggestions \(turn?.suggestions ?? []) blocks \(turn?.dataBlocks.map(\.id) ?? []) shown \(turn.flatMap { controller.surfaces.ask?.turnView($0.id)?.suggestionCountForShots } ?? -1) answer \(turn?.answer ?? "") steps \(turn?.steps.map { $0.outcome ?? "" } ?? [])")
                }
                try await rows(controller, turn.id)
                try Shots.capture(controller.window, "ask-drop" + suffix, in: options)
                controller.surfaces.ask?.scrollToEndForShots()
                await Shots.pause(0.4)
                try Shots.capture(controller.window, "ask-drop-end" + suffix, in: options)
                await close(controller)
            }
            if wants("running") {
                let controller = try await window(environment, assistant: ready())
                _ = try await ask(controller, "How many pairs of numbers share a remainder?", wait: false)
                try await Shots.wait("the run to begin") { controller.model.ask.progressText?.hasPrefix("Running") == true }
                await Shots.pause(1.2)
                try Shots.capture(controller.window, "ask-running" + suffix, in: options)
                await close(controller)
            }
            if wants("queue") {
                // What is sent while a turn runs waits over the progress line; after a Stop it is still there, not sent, with "Send".
                let controller = try await window(environment, assistant: ready())
                _ = try await ask(controller, "How many pairs of numbers share a remainder?", wait: false)
                try await Shots.wait("the run to begin") { controller.model.ask.progressText?.hasPrefix("Running") == true }
                for text in ["Only for the remainders below three", "And show it per remainder, largest first"] {
                    controller.surfaces.ask?.setQuestion(text)
                    controller.surfaces.ask?.send(nil)
                }
                await Shots.pause(1.0)
                guard controller.model.ask.isRunning, controller.model.ask.queue.count == 2, controller.surfaces.ask?.queueRowCountForShots == 2, controller.surfaces.ask?.queueOffersSendForShots == false,
                      controller.surfaces.ask?.input.string.isEmpty == true else { throw Shots.Failure(description: "two messages sent while it works do not wait: \(controller.model.ask.queue)") }
                try Shots.capture(controller.window, "ask-queue" + suffix, in: options)
                controller.surfaces.ask?.cancel(nil)
                await controller.model.ask.waitUntilIdle()
                await Shots.pause(0.4)
                guard !controller.model.ask.isRunning, controller.model.ask.turns.count == 1, controller.surfaces.ask?.queueRowCountForShots == 2, controller.surfaces.ask?.queueOffersSendForShots == true else {
                    throw Shots.Failure(description: "after a Stop the queue is \(controller.model.ask.queue), turns \(controller.model.ask.turns.count)")
                }
                try Shots.capture(controller.window, "ask-queue-stopped" + suffix, in: options)
                await close(controller)
            }
            if wants("failure") {
                let controller = try await window(environment, assistant: ready())
                _ = try await ask(controller, "Does this fit into memory?")
                try Shots.capture(controller.window, "ask-failure" + suffix, in: options)
                let turn = try await ask(controller, "Which region made the most profit?")
                guard turn.failureKind == "unbound", turn.steps.count == 4 else { throw Shots.Failure(description: "the hopeless question: \(turn)") }
                try Shots.capture(controller.window, "ask-unbound" + suffix, in: options)
                await close(controller)
            }
            if wants("docs") {
                let controller = try await window(environment, assistant: ready(), tables: false)
                let turn = try await ask(controller, "How do I read a CSV file that uses semicolons?")
                guard turn.citations.count == 2 else { throw Shots.Failure(description: "the sources are \(turn.citations)") }
                try Shots.capture(controller.window, "ask-docs" + suffix, in: options)
                await close(controller)
            }
        }
    }
}
