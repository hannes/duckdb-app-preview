// `DuckDB --render-shots <dir> --readme --home <dir>`: the pictures of the README (docs/images), drawn as
// Shots.swift draws every other picture: no window on any screen. scripts/readme-pictures.sh runs this and puts
// the files where the README looks for them.
//
// The data is the sample of the start page, the Palmer penguins (scripts/build-demo-data.sh), on DuckDB itself.
// The answers in Ask are played by the scripted stand-in for the model (Assistant/Mock), with the app's real
// catalogue of models as a Mac with 32 GB is shown it: the statements are run and the tables and charts are
// their results, the sentences around them are written here (and say what the results say).
//
// Scenes (`--only`): ask (overview.png: a chart that was asked for; ask.png: an answer with its result and the
// steps that led to it; models.png: the list of models), sql (sql.png: the editor on a database file, a result
// and the Column Explorer; terminal.png: the same window in Terminal mode; the database file stays in the home of
// the run as penguins.duckdb, for the Quick Look picture), settings (settings.png: the SQL Editor pane).
//
// The files are written for a web page: in sRGB whatever the display of the Mac that drew them, and with 64 levels
// for each colour instead of 256, which the eye does not tell apart and which makes the files a good third smaller.
import AppKit
import ImageIO
import UniformTypeIdentifiers
import Assistant
import AssistantLlama
import DuckDBEngine
import LauncherCore
import Workbench

@MainActor
enum ReadmeShots {
    static let size = NSSize(width: 1200, height: 760)
    static let databaseName = "penguins.duckdb"

    // MARK: what the stand-in says

    private static let firstLook = MockScript([
        .call(ToolName.runQuery, ["sql": "SELECT column_name, column_type, min, max, approx_unique, null_percentage, count FROM (SUMMARIZE FROM files.penguins)"]),
        .call(ToolName.runQuery, ["sql": "FROM files.penguins LIMIT 10"]),
        .say("""
            These are the Palmer penguins: 344 penguins of three species, measured on three islands near Palmer Station, Antarctica, from 2007 to 2009.

            - `penguins`: one row per penguin, with its species, island and sex, the length and depth of its bill, the length of its flippers, its body mass and the year.
            - `penguins_raw`: the same 344 penguins as they were recorded in the field, with more columns (the study, the date of the egg, isotope measurements, comments).

            {{result:$last}}

            Two penguins have no measurements at all, and the sex of eleven is not known.
            """),
    ])

    static let heaviestQuestion = "Which species is the heaviest?"
    private static let heaviest = MockScript([
        .call(ToolName.describeTable, ["name": "files.penguins"]),
        .call(ToolName.runQuery, ["sql": "SELECT species, count(*) AS penguins, round(avg(body_mass_g)) AS avg_body_mass_g, min(body_mass_g) AS lightest_g, max(body_mass_g) AS heaviest_g\nFROM files.penguins\nGROUP BY ALL\nORDER BY avg_body_mass_g DESC"]),
        .say("""
            Gentoo penguins are the heaviest by a wide margin: 5,076 g on average, about 1.3 kg more than the other two species. Chinstrap and Adelie penguins are close to each other, at 3,733 g and 3,701 g.

            {{result:$last}}

            The heaviest single penguin is a Gentoo of 6,300 g.
            """),
    ])

    static let plotQuestion = "Plot body mass against flipper length, by species."
    private static let plot = MockScript([
        DemoScripts.plot("FROM files.penguins\nSELECT flipper_length_mm, body_mass_g, species\nWHERE flipper_length_mm IS NOT NULL",
                         #"{"mark": "point", "encoding": {"x": {"field": "flipper_length_mm", "type": "quantitative", "scale": {"zero": false}}, "y": {"field": "body_mass_g", "type": "quantitative", "scale": {"zero": false}}, "color": {"field": "species", "type": "nominal"}}}"#),
        .say("Body mass against flipper length, one point for each penguin. Penguins with longer flippers are heavier, in all three species; the Gentoo penguins stand apart, with the longest flippers and the highest body mass.\n\n{{result:$last}}\n\nAdelie and Chinstrap penguins overlap: flipper length and body mass alone do not tell them apart, while only a few Gentoo penguins fall into their range."),
    ])

    private static let editorQuery = """
        -- Body mass and flipper length, per species, island and sex
        SELECT species, island, sex,
               count(*) AS penguins,
               round(avg(body_mass_g)) AS avg_body_mass_g,
               round(avg(flipper_length_mm), 1) AS avg_flipper_length_mm
        FROM penguins
        WHERE sex IS NOT NULL
        GROUP BY ALL
        ORDER BY avg_body_mass_g DESC;
        """

    private static let terminalLines = [
        "SELECT species, count(*) AS penguins, round(avg(body_mass_g)) AS avg_body_mass_g FROM penguins GROUP BY ALL ORDER BY 3 DESC;",
        "SUMMARIZE heaviest_penguins;",
        "FROM heaviest_penguins ORDER BY body_mass_g DESC LIMIT 5;",
    ]

    /// The app's catalogue as a Mac with 32 GB is shown it, with the model it is recommended in place.
    private static func assistant() throws -> MockAssistant {
        let memory: UInt64 = 32 << 30
        let catalogue = LlamaCatalogue.models.map(\.entry)
        guard let recommended = ModelChoice.recommended(among: catalogue, physicalMemory: memory) else { throw Shots.Failure(description: "readme: no model is recommended") }
        let library = MockModelLibrary(physicalMemory: memory, ready: [recommended.id], entries: ModelChoice.listed(catalogue, physicalMemory: memory))
        return MockAssistant(library: library, rules: [.words("heaviest", script: heaviest), .words("plot", "flipper", script: plot)], fallback: firstLook)
    }

    // MARK: the files

    private static func picture(_ window: NSWindow, _ name: String, in options: Shots.Options) throws {
        try Shots.capture(window, name, in: options)
        try forTheWeb(options.directory.appendingPathComponent(name + ".png"))
    }

    private static func forTheWeb(_ url: URL) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else { throw Shots.Failure(description: "readme: \(url.lastPathComponent) could not be read again") }
        let count = image.width * image.height
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = data.bindMemory(to: UInt8.self, capacity: count * 4)
        // (Where the window is not opaque, at its round corners, the colours are left as they are.)
        for pixel in 0..<count where bytes[pixel * 4 + 3] == 255 {
            for channel in 0..<3 { bytes[pixel * 4 + channel] = UInt8((Int(bytes[pixel * 4 + channel]) * 63 + 127) / 255 * 255 / 63) }
        }
        guard let slim = context.makeImage(), let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw Shots.Failure(description: "readme: \(url.lastPathComponent) could not be written again")
        }
        CGImageDestinationAddImage(destination, slim, nil)
        guard CGImageDestinationFinalize(destination) else { throw Shots.Failure(description: "readme: \(url.lastPathComponent) could not be written again") }
    }

    // MARK: the scenes

    static func scenes(_ options: Shots.Options) async throws {
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix("NSSplitView Subview Frames") || key.hasPrefix("NSWindow Frame") {
            UserDefaults.standard.removeObject(forKey: key)
        }
        NSApp.appearance = NSAppearance(named: .aqua)
        let environment = try Shots.environment(options, appSettings: AppSettings(store: .standard))
        guard let sample = AskSample.penguins(resources: Bundle.main.resourceURL) else {
            throw Shots.Failure(description: "readme: no sample data: run scripts/build-demo-data.sh and name its folder in DUCKDB_APP_DEMO_DATA")
        }
        let wants: (String) -> Bool = { options.only.isEmpty || options.only.contains($0) }
        if wants("ask") { try await ask(options, environment, sample) }
        if wants("sql") { try await sql(options, environment, sample) }
        if wants("settings") { try await settings(options) }
    }

    private static func ask(_ options: Shots.Options, _ environment: WorkbenchEnvironment, _ sample: AskSample) async throws {
        let controller = try await AskShots.window(environment, assistant: try assistant(), tables: false, size: size)
        let conversation = controller.model.ask
        conversation.usesToolSession = true
        guard let first = conversation.trySample(sample) else { throw Shots.Failure(description: "readme: the sample could not be tried") }
        await conversation.waitUntilIdle()
        await conversation.waitForFileViews()
        await controller.model.waitForCatalog()
        try finished(conversation.turns.first { $0.id == first })
        try await Shots.wait("the sidebar to come") { !controller.chromeState.sidebarCollapsed }
        controller.settleSidebarForShots()

        let answer = try await AskShots.ask(controller, heaviestQuestion)
        try finished(answer)
        await Shots.pause(0.5)
        try picture(controller.window, "ask", in: options)

        let chart = try await AskShots.ask(controller, plotQuestion)
        try finished(chart)
        guard let block = chart.dataBlocks.first, block.style == .chart, let view = controller.surfaces.ask?.turnView(chart.id)?.dataView(block.id) else {
            throw Shots.Failure(description: "readme: no chart in \(chart)")
        }
        try await Shots.wait("the chart") { view.chartBoxForShots.chartViewForShots.scene != nil }
        controller.surfaces.ask?.scrollToLastTurn()
        await Shots.pause(0.5)
        try picture(controller.window, "overview", in: options)

        controller.showModels()
        await Shots.pause(0.8)
        guard let sheet = controller.window.attachedSheet else { throw Shots.Failure(description: "readme: the list of models did not open") }
        try picture(sheet, "models", in: options)
        await AskShots.close(controller)
    }

    private static func finished(_ turn: AskTurn?) throws {
        guard let turn, turn.state == .finished, turn.failure == nil, !turn.dataBlocks.isEmpty, !turn.steps.contains(where: \.isError) else {
            throw Shots.Failure(description: "readme: the answer is \(String(describing: turn))")
        }
    }

    private static func sql(_ options: Shots.Options, _ environment: WorkbenchEnvironment, _ sample: AskSample) async throws {
        let file = options.home.appendingPathComponent(databaseName)
        for suffix in ["", ".wal"] { try? FileManager.default.removeItem(atPath: file.path + suffix) }
        let controller = try await AskShots.window(environment, assistant: try assistant(), tables: false, surface: .sql, location: .file(file), size: size)
        let model = controller.model
        guard let session = model.selectedTab?.session else { throw Shots.Failure(description: "readme: no session") }
        var setUp = sample.files.map { "CREATE TABLE \($0.deletingPathExtension().lastPathComponent) AS FROM \(AskSQL.literal($0.path))" }
        setUp.append("CREATE VIEW heaviest_penguins AS SELECT species, island, sex, body_mass_g, flipper_length_mm, year FROM penguins WHERE body_mass_g >= 5000")
        for statement in setUp {
            if case .failed(let error) = await session.run(statement, onProgress: nil).status { throw Shots.Failure(description: "readme: the database: \(error)") }
        }
        model.refreshCatalog()
        await model.waitForCatalog()
        if let tab = model.selectedTab { model.rename(tab, to: "Body mass") }
        Shots.setText(controller, editorQuery)
        model.newTab(text: "FROM heaviest_penguins;", title: "Heaviest")
        model.select(0)
        await Shots.pause(0.3)
        controller.sidebar.expand(path: [model.databaseName, "main", "penguins"])
        try await Shots.runAndWait(controller)
        if let run = model.selectedTab?.runs.last, case .failed(let error) = run.outcome { throw Shots.Failure(description: "readme: the query: \(error)") }
        try await Shots.waitForRows(controller)
        let statistics = controller.results.explorer.model
        try await Shots.wait("the statistics") { statistics.phase == .complete }
        await Shots.pause(0.6)
        try picture(controller.window, "sql", in: options)

        // The same window as a terminal: the client has the file, and is typed to.
        await controller.performSwitch(to: .terminal)
        await Shots.pause(3)
        for line in terminalLines {
            controller.terminal?.writeForChecks(line + "\n")
            await Shots.pause(1.5)
        }
        try picture(controller.window, "terminal", in: options)
        await controller.performSwitch(to: .editor)
        await Shots.pause(0.5)
        await AskShots.close(controller)
        await controller.closing?.value
    }

    private static func settings(_ options: Shots.Options) async throws {
        let store: UserDefaults = ShotDefaults(file: nil)
        UserDefaults.standard.removeObject(forKey: "NSWindow Frame SettingsWindow")
        let appSettings = AppSettings(store: store)
        let ask = AskServices.mock(try assistant(), settings: AskSettings(store: store))
        if let setup = ask.setup { try await Shots.wait("the list of models") { setup.isLoaded } }
        let settings = SettingsWindowController(settings: appSettings, updater: { nil }, checkNow: {}, ask: ask, store: store)
        Shots.place(settings.window)
        NotificationCenter.default.post(name: AppSettings.didChange, object: appSettings)
        settings.select(.editor)
        await Shots.pause(0.8)
        try picture(settings.window, "settings", in: options)
        settings.window.close()
    }
}
