// The built-in help (Help > DuckDB Help) held against the app, so that it cannot drift from
// it: every command it names is in the menu bar the app builds, with the key it says; every
// button, line of Settings and sentence it quotes is in the app's code under that name;
// every figure comes from the constant the app uses; and the pages are drawn by the real
// views without a mark left standing.
//
// Pictures, the real views drawn into bitmaps (never a window on screen):
//   DUCKDB_APP_HELP_SHOTS=<folder> swift test --filter thePicturesOfTheHelp
// writes help-<what>-<light|dark>.png there. Without the variable nothing is written.
//
// Nothing here writes preferences: the settings the tests need are read from a suite of
// their own that stays empty, and the help itself keeps nothing but its window's frame,
// which no test makes.
import AppKit
import Assistant
import AssistantLlama
import Foundation
import LauncherCore
import Testing
import Workbench
@testable import DuckDB

private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// Web addresses the help's files may lead to. Everything else in them is a place in the help.
private let allowedWebAddresses: Set<String> = ["https://github.com/hannes/duckdb-app-preview/issues"]

/// The app's code as text, without the help's own: what a button is called is looked up here.
private let sources: String = {
    var text = ""
    guard let files = FileManager.default.enumerator(at: root.appendingPathComponent("Sources"), includingPropertiesForKeys: nil) else { return text }
    for case let url as URL in files where url.pathExtension == "swift" && !url.path.contains("/Help/") {
        text += (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }
    return text
}()

private func source(_ path: String) -> String { (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? "" }

private func captures(_ pattern: String, in text: String) -> [String] {
    guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
    return expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range(at: 1), in: text).map { String(text[$0]) } }
}

/// Preferences that are only read: the name of a suite nobody has written to.
private let untouchedSuite = "org.duckdb.DuckDB.tests.help.\(UUID().uuidString)"

@MainActor
private enum TheApp {
    /// The menu bar as the app builds it at launch: its own menus, and what the database windows add.
    static let menu: HelpMenu = {
        _ = NSApplication.shared
        let delegate = AppDelegate(checkOnly: false, sessionEnvironment: SessionEnvironment())
        let main = delegate.makeMenu()
        delegate.workbench.installMenus(in: main)
        return HelpMenuReader.read(main)
    }()

    static let values = HelpFigures.values(menu: menu)
    static let documents = HelpContent.documents(values: values)

    /// The names in each pane of the Settings window: the labels of its lines, its switches, buttons and words.
    static let settings: [SettingsPane: Set<String>] = {
        let store = UserDefaults(suiteName: untouchedSuite)!
        let rows = WorkbenchSettingsRows(settings: WorkbenchSettings(store: store), askSettings: AskSettings(store: store))
        func names(in view: NSView) -> [String] {
            var own: [String] = []
            if let button = view as? NSButton, !(view is NSPopUpButton), !button.title.isEmpty { own.append(button.title) }
            if let field = view as? NSTextField, !field.isEditable, !field.stringValue.isEmpty { own.append(field.stringValue) }
            return own + view.subviews.flatMap { names(in: $0) }
        }
        var all: [SettingsPane: Set<String>] = [:]
        for pane in SettingsPane.allCases {
            all[pane] = Set(rows.rows(for: pane).flatMap { ($0.label.map { [$0] } ?? []) + names(in: $0.view) })
        }
        // The lines of General that the window makes itself (it cannot be made here: a window keeps its frame in the preferences).
        for name in captures(#"(?:SettingsRow\(|checkboxWithTitle: |NSButton\(title: )"([^"]+)""#, in: source("Sources/DuckDB/Settings.swift")) {
            all[.general, default: []].insert(name)
        }
        return all
    }()

    static func browser(height: CGFloat = 680, width: CGFloat = 940) -> HelpBrowserView {
        HelpBrowserView.openInBrowser = { _ in }
        let view = HelpBrowserView(values: values)
        view.setFrameSize(NSSize(width: width, height: height))
        view.layoutSubtreeIfNeeded()
        return view
    }
}

@MainActor
@Suite(.serialized) struct TheHelpAndTheApp {
    @Test func everyTopicReadsCleanlyWithTheAppsMenusAndFigures() {
        #expect(TheApp.menu.items.count >= 60, "\(TheApp.menu.items.count) commands were read from the menu bar")
        for topic in HelpTopic.allCases {
            let document = TheApp.documents[topic] ?? HelpDocument()
            // A command that is not in the menu bar, a key it does not have, a figure nobody gives, a mark the page cannot draw.
            #expect(document.problems.isEmpty, "\(topic.rawValue): \(document.problems)")
            #expect(document.title == topic.title)
        }
        // The help is in the Help menu, with the key the system gives a help: ⌘?.
        #expect(TheApp.menu.item("Help > DuckDB Help")?.keys == "⌘?")
        #expect(TheApp.menu.items.first?.path == ["DuckDB", "About DuckDB"])
        // The menu about DuckDB itself goes by the name VoiceOver reads.
        #expect(TheApp.menu.item("DuckDB > Extensions…")?.keys == "⇧⌘E" && TheApp.menu.item("DuckDB > Settings…")?.keys == "⌘,")
        #expect(TheApp.menu.item("Query > Run")?.keys == "⌘↩" && TheApp.menu.item("Query > Show Older Result")?.keys == "⌥⌘←" && TheApp.menu.item("Query > Show Next Query Tab")?.keys == "⌃⇥")
        // A command that is there for a second key only is listed once; one that is only a key is listed with it.
        #expect(TheApp.menu.items.filter { $0.path == ["View", "Bigger"] }.count == 1 && TheApp.menu.item("File > Save Database…")?.keys == "⌘S")
        // No two commands of the menu bar share a key.
        let keyed = TheApp.menu.items.compactMap { item in item.keys.map { ($0, item.written) } }
        for (keys, commands) in Dictionary(grouping: keyed, by: \.0) where commands.count > 1 {
            Issue.record("\(keys) is the key of \(commands.map(\.1))")
        }
    }

    @Test func whatTheHelpNamesIsInTheApp() {
        var buttons = 0, settings = 0, commands = 0
        for topic in HelpTopic.allCases {
            for mention in TheApp.documents[topic]?.mentions ?? [] {
                switch mention {
                case .menu, .key:
                    commands += 1       // (held against the menu bar when the file was read: a problem otherwise)
                case .ui(let title):
                    buttons += 1
                    // (As a whole string of the code; where the app says its own name, the code has the name's constant in its place.)
                    let written = [title, title.replacingOccurrences(of: AppIdentity.name, with: "\\(AppName.display)"), title.replacingOccurrences(of: AppIdentity.name, with: "\\(AppIdentity.name)")]
                    #expect(written.contains { sources.contains("\"" + $0 + "\"") }, "\(topic.rawValue).md names \"\(title)\", which the app's code does not have under that name")
                case .setting(let pane, let name):
                    settings += 1
                    guard let pane = SettingsPane.allCases.first(where: { $0.title == pane }) else { Issue.record("\(topic.rawValue).md: Settings has no pane \(pane)"); continue }
                    #expect(TheApp.settings[pane]?.contains(name) == true, "\(topic.rawValue).md: the \(pane.title) pane of Settings has no \"\(name)\"")
                case .value: break
                }
            }
        }
        #expect(buttons >= 50 && settings >= 30 && commands >= 40, "\(buttons) buttons, \(settings) settings, \(commands) commands")
        // And the other way: every switch of the Settings window is in the help's topic about it, and every pane has its part.
        let topic = TheApp.documents[.settings] ?? HelpDocument()
        for pane in SettingsPane.allCases {
            #expect(topic.anchors[HelpPlace(pane).link.anchor ?? ""] != nil, "settings.md has no part for the \(pane.title) pane")
        }
        let switches = ["Sources/DuckDB/Settings.swift", "Sources/DuckDB/Window/WorkbenchSettingsRows.swift"].flatMap { captures(#"checkboxWithTitle: "([^"]+)""#, in: source($0)) }
        #expect(switches.count >= 14, "\(switches.count) switches were found in the Settings window's code")
        for title in switches {
            #expect(topic.mentions.contains { if case .setting(_, title) = $0 { return true } else { return false } }, "settings.md does not explain the switch \"\(title)\"")
        }
        // Every "?" opens a place that is there.
        for place in HelpPlace.allCases {
            let link = place.link
            #expect(TheApp.documents[link.topic] != nil && (link.anchor.map { TheApp.documents[link.topic]?.anchors[$0] != nil } ?? true), "\(place.rawValue) opens \(link.written)")
        }
        // The pane names the help uses are the window's.
        #expect(SettingsPane.allCases.map(\.title) == ["General", "Ask", "SQL Editor", "Data"])
        // Nothing was written to the preferences on the way.
        #expect(UserDefaults.standard.persistentDomain(forName: untouchedSuite) == nil)
    }

    @Test func theFiguresAreTheAppsOwn() throws {
        let values = TheApp.values.values
        // The model the help speaks of: the one a Mac with the least memory that is offered a model gets.
        let catalogue = LlamaCatalogue.models.map(\.entry)
        let model = try #require(ModelChoice.recommended(among: catalogue, physicalMemory: UInt64(ModelChoice.minimumTier.rawValue) << 30))
        // And the larger ones, each with the memory from which it is offered, its download and what it needs.
        let larger = try #require(values["model.larger"])
        for entry in catalogue where ModelChoice.isLarger(entry) {
            #expect(larger.contains("\(entry.name) from \(entry.recommendedTier.title) (a download of \(ByteText.size(entry.downloadBytes)), about \(ByteText.size(entry.memoryBytes)) of memory)"), "\(entry.name) in \(larger)")
        }
        #expect(values["model.name"] == model.name && values["model.download"] == ByteText.size(model.downloadBytes) && values["model.memory"] == ByteText.size(model.memoryBytes))
        #expect(values["model.minimum"] == ModelChoice.minimumTier.title && values["model.source"] == model.source)
        #expect(values["model.folder"] == "~/Library/Application Support/DuckDB/Models")
        #expect(values["ask.seconds"] == String(Int(LlamaAssistant.defaultAgentSeconds)) && values["ask.statement-seconds"] == String(Int(AskPolicy.timeBudget)))
        #expect(values["chart.rows"] == Words.count(AskCharts.maxRows) && values["archive.files"] == Words.count(AskArchive.Limits().files))
        #expect(values["preview.rows"] == Words.count(WorkbenchSettings.defaultPreviewRowLimit) && values["recent.count"] == String(RecentList.limit))
        #expect(values["log.quit"] == "~/Library/Application Support/DuckDB/Logs/quit.log")
        #expect(values["issues"].map(allowedWebAddresses.contains) == true)
        for (name, value) in values { #expect(!value.isEmpty, "\(name) is empty") }
        // The pages say them: the model's size and what it needs are where a person looks for them.
        let page = TheApp.documents[.model]?.plainText ?? ""
        #expect(page.contains(ByteText.size(model.downloadBytes)) && page.contains(ByteText.size(model.memoryBytes)) && page.contains(model.name))
        #expect(page.contains(larger))
        #expect(TheApp.documents[.asking]?.plainText.contains("Stopped after \(Int(LlamaAssistant.defaultAgentSeconds)) seconds.") == true)
        // No figure is typed into a file: a size, a time or a count there would stay when the code changes.
        let figure = try NSRegularExpression(pattern: #"\d[\d,.]*\s?(GB|MB|KB|ms\b|seconds?\b|minutes?\b|hours?\b|days?\b|rows\b|files\b|views\b|steps\b|statements\b|points\b|tokens\b)"#)
        for topic in HelpTopic.allCases {
            let file = HelpContent.file(topic) ?? ""
            for match in figure.matches(in: file, range: NSRange(file.startIndex..., in: file)) {
                Issue.record("\(topic.rawValue).md has the figure \"\((file as NSString).substring(with: match.range))\" typed into it; name the app's constant in braces")
            }
        }
    }

    @Test func theFilesLeadIntoTheHelpOrToTheFewAllowedAddresses() throws {
        let address = try NSRegularExpression(pattern: #"[a-zA-Z][a-zA-Z0-9+.-]*://[^\s)>\]|"'`]+"#)
        var places = 0
        for topic in HelpTopic.allCases {
            let file = HelpContent.file(topic) ?? ""
            #expect(file.range(of: "<img", options: .caseInsensitive) == nil && file.range(of: "<a ", options: .caseInsensitive) == nil && !file.contains("!["), "\(topic.rawValue).md has HTML or a picture")
            #expect(address.firstMatch(in: file, range: NSRange(file.startIndex..., in: file)) == nil, "\(topic.rawValue).md has a web address typed into it")
            for destination in TheApp.documents[topic]?.links ?? [] {
                if let link = HelpLink(destination) {
                    places += 1
                    #expect(link.anchor.map { TheApp.documents[link.topic]?.anchors[$0] != nil } ?? true, "\(topic.rawValue).md: \(destination) has no such anchor")
                } else {
                    #expect(allowedWebAddresses.contains(destination), "\(topic.rawValue).md links to \(destination), which is not on the list of allowed addresses")
                }
            }
        }
        #expect(places >= 30)
    }

    @Test func searchFindsWhereThingsAre() {
        func first(_ query: String) -> String? { HelpSearch.hits(for: query, in: TheApp.documents).first.map { $0.topic.rawValue + ($0.heading.map { " › " + $0 } ?? "") } }
        func topics(_ query: String) -> [HelpTopic] { HelpSearch.hits(for: query, in: TheApp.documents).map(\.topic) }
        #expect(first("penguins") == "getting-started › Try it with the sample")
        #expect(first("telemetry") == "privacy")
        #expect(first("privacy") == "privacy")
        #expect(first("live preview") == "editor › Live preview")
        #expect(first("archives") == "files › Archives")
        #expect(first("duckdbrc") == "terminal › Your .duckdbrc")
        #expect(first("chart") == "charts")
        #expect(first("PATH") == "terminal › duckdb in your own terminal")
        #expect(first("logs") == "troubleshooting › Where the logs are")
        #expect(topics("download").contains(.model) && topics("network").contains(.privacy) && topics("check for updates").first == .updates)
        // A key finds its command, and a setting its explanation.
        #expect(topics("⌘?").contains(.shortcuts) && topics("Keep results between launches").first == .settings)
        #expect(topics("xylophone").isEmpty)
    }

    /// The pages as the window draws them: every topic, with nothing of the markup left on it.
    @Test func thePagesAreDrawnAndWhatCanBeClickedLeadsSomewhere() {
        var opened: [URL] = []
        let view = TheApp.browser()
        HelpBrowserView.openInBrowser = { opened.append($0) }
        defer { HelpBrowserView.openInBrowser = { _ in } }
        #expect(view.listedTitles == HelpTopic.allCases.map(\.title))
        var links = 0
        for topic in HelpTopic.allCases {
            view.open(HelpLink(topic))
            #expect(view.topic == topic && view.page.pieceViews.count == TheApp.documents[topic]?.pieces.count)
            let text = view.page.plainText
            #expect(text.hasPrefix(topic.title))
            for mark in ["**", "](", "{{", "}}", "{#", "help:"] { #expect(!text.contains(mark), "\(topic.rawValue): \"\(mark)\" is on the page") }
            #expect(view.page.frame.height > 300, "\(topic.rawValue) is \(view.page.frame.height) points tall")
            for piece in view.page.textViews {
                guard let storage = piece.textStorage else { continue }
                storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { value, _, _ in
                    guard let destination = value as? String else { #expect(value == nil, "a link that is not written as text: \(String(describing: value))"); return }
                    links += 1
                    #expect(HelpLink(destination) != nil || allowedWebAddresses.contains(destination), "\(topic.rawValue) lets \(destination) be clicked")
                }
            }
        }
        #expect(links >= 30)
        // The shortcuts page lists every command of the menu bar that has a key, with it.
        view.open(HelpLink(.shortcuts))
        let shortcuts = view.page.plainText
        for item in TheApp.menu.items {
            guard let keys = item.keys else { continue }
            #expect(shortcuts.contains(item.path.dropFirst().joined(separator: " > ") + "  " + keys), "\(item.written) (\(keys)) is not on the shortcuts page")
        }
        #expect(shortcuts.contains("The Query menu") && shortcuts.contains("DuckDB Help  ⌘?"))
        // A place of the help opens at its heading; a web address goes to the browser and nowhere else.
        view.open(HelpLink(.privacy, "stored"))
        #expect(view.topic == .privacy && view.page.enclosingScrollView?.contentView.bounds.minY ?? 0 > 200)
        view.page.onLink("help:files#archives")
        #expect(view.topic == .files && opened.isEmpty)
        view.page.onLink("https://github.com/hannes/duckdb-app-preview/issues")
        #expect(opened.map(\.absoluteString) == ["https://github.com/hannes/duckdb-app-preview/issues"] && view.topic == .files)
        view.page.onLink("file:///etc/passwd")
        view.page.onLink("http://plain.example/")
        #expect(opened.count == 1 && view.topic == .files)
        // Only the addresses the help itself has reason to open: no other host, and none that only looks like one.
        view.page.onLink("https://elsewhere.example/x")
        view.page.onLink("https://github.com@elsewhere.example/")
        view.page.onLink("https://github.com.elsewhere.example/")
        #expect(opened.count == 1)
        // Return in the search field opens the best place found, not the one on the page that happens to be open.
        view.open(HelpLink(.settings))
        view.search("live preview")
        _ = view.control(view.searchField, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:)))
        #expect(view.topic == .editor)
        // Searching: the list becomes the places found, the words are marked on the page, and clearing brings the topics back.
        view.search("live preview")
        #expect(view.listedTitles.first == "The SQL editor › Live preview" && view.listedTitles.count >= 3)
        view.choose(row: 0)
        #expect(view.topic == .editor && view.page.mark(HelpSearch.words("live preview")) >= 4)
        view.search("xylophone")
        #expect(view.listedTitles == ["Nothing found for “xylophone”"])
        view.search("")
        #expect(view.listedTitles == HelpTopic.allCases.map(\.title) && view.page.mark([]) == 0)
        // A "?" is the system's help button, with the place it opens for a tooltip.
        let button = HelpButton(.settingsData)
        #expect(button.bezelStyle == .helpButton && button.toolTip == "Help: Settings" && button.place.link == HelpLink(.settings, "data"))
    }

    /// Light and dark, the real views drawn into bitmaps. Only when DUCKDB_APP_HELP_SHOTS names a folder.
    @Test func thePicturesOfTheHelp() throws {
        guard let folder = ProcessInfo.processInfo.environment["DUCKDB_APP_HELP_SHOTS"], !folder.isEmpty else { return }
        let directory = URL(fileURLWithPath: folder, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for dark in [false, true] {
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            func draw(_ view: NSView, _ name: String, prepare: () -> Void = {}) throws {
                // In a window that is never shown: the views have their layers and their appearance as on screen.
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.frame.size), styleMask: [.borderless], backing: .buffered, defer: false)
                window.appearance = appearance
                window.contentView = view
                view.layoutSubtreeIfNeeded()
                prepare()
                view.layoutSubtreeIfNeeded()
                view.displayIfNeeded()
                let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let data = try #require(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: directory.appendingPathComponent("help-\(name)-\(dark ? "dark" : "light").png"))
                window.contentView = nil
            }
            let places: [(String, HelpLink, CGFloat)] = [
                ("getting-started", HelpLink(.gettingStarted), 680), ("privacy", HelpLink(.privacy), 900), ("privacy-model", HelpLink(.privacy, "model"), 680),
                ("shortcuts", HelpLink(.shortcuts), 900), ("files-kinds", HelpLink(.files, "kinds"), 680), ("files-views", HelpLink(.files, "views"), 680),
                ("asking", HelpLink(.asking), 680), ("editor-results", HelpLink(.editor, "results"), 680), ("settings", HelpLink(.settings), 680),
                ("model", HelpLink(.model), 680), ("charts", HelpLink(.charts, "switch"), 680), ("troubleshooting", HelpLink(.troubleshooting, "logs"), 680),
            ]
            for (name, link, height) in places {
                let view = TheApp.browser(height: height)
                try draw(view, name) { view.open(link) }
            }
            let search = TheApp.browser()
            try draw(search, "search") {
                search.searchField.stringValue = "preview"
                search.search("preview")
                search.choose(row: 0)
            }
            let narrow = TheApp.browser(height: 520, width: 620)
            try draw(narrow, "narrow") { narrow.open(HelpLink(.shortcuts, "editor")) }
            // The "?" where the app has it: a pane of Settings, and the start page of Ask.
            let store = UserDefaults(suiteName: untouchedSuite)!
            let rows = WorkbenchSettingsRows(settings: WorkbenchSettings(store: store), askSettings: AskSettings(store: store))
            for pane in [SettingsPane.editor, .data] {
                let controller = SettingsPaneViewController(pane, content: SettingsRow.grid(rows.rows(for: pane)))
                let size = controller.measured
                controller.view.setFrameSize(NSSize(width: max(size.width, SettingsWindowController.minimumWidth), height: size.height))
                // (A pane has no ground of its own: the window's is under it.)
                let ground = FilledView(.windowBackgroundColor)
                ground.translatesAutoresizingMaskIntoConstraints = true
                ground.setFrameSize(controller.view.frame.size)
                ground.addSubview(controller.view)
                try draw(ground, "button-settings-\(pane.rawValue)")
            }
            let start = AskStartPageView(hasData: false, recents: [], sample: nil, suggestions: ["How do I read a CSV file that uses semicolons?"], appName: AppIdentity.name)
            let holder = FilledView(.textBackgroundColor)
            holder.translatesAutoresizingMaskIntoConstraints = true
            holder.setFrameSize(NSSize(width: 760, height: 380))
            holder.addSubview(start)
            NSLayoutConstraint.activate([start.centerXAnchor.constraint(equalTo: holder.centerXAnchor), start.topAnchor.constraint(equalTo: holder.topAnchor, constant: 40)])
            try draw(holder, "button-ask-start")
        }
        #expect(UserDefaults.standard.persistentDomain(forName: untouchedSuite) == nil)
    }
}
