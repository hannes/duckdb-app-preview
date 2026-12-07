// The topics of the built-in help (Help > DuckDB Help), the places in it, and what in the
// app has a "?" that opens one. One Markdown file per topic, in `Resources/Help/<id>.md`,
// in the bundle: the help describes the version it came with, works offline and before
// anything is set up, and fetches nothing. No views (Sources/DuckDB/Help has them).
import Foundation

public enum HelpTopic: String, CaseIterable, Sendable {
    case gettingStarted = "getting-started"
    case asking
    case files
    case editor
    case charts
    case terminal
    case model
    case privacy
    case settings
    case shortcuts
    case updates
    case troubleshooting

    /// The name in the window's list. (The file's first line, `# Title`, says the same: a test compares them.)
    public var title: String {
        switch self {
        case .gettingStarted: return "Getting started"
        case .asking: return "Asking questions"
        case .files: return "Your files"
        case .editor: return "The SQL editor"
        case .charts: return "Charts"
        case .terminal: return "The terminal"
        case .model: return "The local model"
        case .privacy: return "Privacy and security"
        case .settings: return "Settings"
        case .shortcuts: return "Keyboard shortcuts"
        case .updates: return "Updates"
        case .troubleshooting: return "When something is wrong"
        }
    }

    /// The SF Symbol beside the name in the list.
    public var symbol: String {
        switch self {
        case .gettingStarted: return "flag"
        case .asking: return "sparkles"
        case .files: return "doc.on.doc"
        case .editor: return "chevron.left.forwardslash.chevron.right"
        case .charts: return "chart.bar"
        case .terminal: return "terminal"
        case .model: return "cpu"
        case .privacy: return "lock"
        case .settings: return "gearshape"
        case .shortcuts: return "keyboard"
        case .updates: return "arrow.down.circle"
        case .troubleshooting: return "wrench.and.screwdriver"
        }
    }
}

/// A place in the help: a topic, or a heading of it that has an anchor. Written
/// `help:<topic>` or `help:<topic>#<anchor>` in the files; nothing outside the help's own
/// pages and the app's "?" buttons makes or follows one.
public struct HelpLink: Hashable, Sendable {
    public static let scheme = "help:"
    public var topic: HelpTopic
    public var anchor: String?

    public init(_ topic: HelpTopic, _ anchor: String? = nil) {
        self.topic = topic
        self.anchor = anchor
    }

    public var written: String { Self.scheme + topic.rawValue + (anchor.map { "#" + $0 } ?? "") }

    /// Anchors are short names: lower-case letters, digits and hyphens.
    public static func isAnchor(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 40 && text.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 122) || $0 == 45 }
    }

    /// `nil` for anything but `help:<topic>` and `help:<topic>#<anchor>` with a topic there is.
    public init?(_ written: String) {
        guard written.hasPrefix(Self.scheme) else { return nil }
        let parts = written.dropFirst(Self.scheme.count).split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let first = parts.first, let topic = HelpTopic(rawValue: first) else { return nil }
        if parts.count == 2 {
            guard Self.isAnchor(parts[1]) else { return nil }
            anchor = parts[1]
        }
        self.topic = topic
    }
}

/// Where the app has a "?" that opens the help at the place that explains what is beside it.
/// A test holds every place against the files: its anchor is there.
public enum HelpPlace: String, CaseIterable, Sendable {
    case settingsGeneral, settingsAsk, settingsEditor, settingsData, askStart, models

    public var link: HelpLink {
        switch self {
        case .settingsGeneral: return HelpLink(.settings, "general")
        case .settingsAsk: return HelpLink(.settings, "ask")
        case .settingsEditor: return HelpLink(.settings, "sql-editor")
        case .settingsData: return HelpLink(.settings, "data")
        case .askStart: return HelpLink(.asking)
        case .models: return HelpLink(.model)
        }
    }

    /// The place of a pane of the Settings window.
    public init(_ pane: SettingsPane) {
        switch pane {
        case .general: self = .settingsGeneral
        case .ask: self = .settingsAsk
        case .editor: self = .settingsEditor
        case .data: self = .settingsData
        }
    }

    /// The button's tooltip and its name for VoiceOver.
    public var label: String { "Help: " + link.topic.title }
}

/// The help's files. In the app they are in the bundle (`Contents/Resources/Help`); a build
/// that is run from a checkout, and the tests, read them from the repository.
public enum HelpContent {
    public static func directory(resources: URL? = Bundle.main.resourceURL, checkout: URL? = checkoutDirectory) -> URL? {
        let probe = HelpTopic.gettingStarted.rawValue + ".md"
        for folder in [resources?.appendingPathComponent("Help", isDirectory: true), checkout] {
            if let folder, FileManager.default.fileExists(atPath: folder.appendingPathComponent(probe).path) { return folder }
        }
        return nil
    }

    /// `Resources/Help` of the checkout this was built from (Sources/Workbench/Help/HelpTopics.swift, four levels down).
    public static var checkoutDirectory: URL? {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { root.deleteLastPathComponent() }
        return root.appendingPathComponent("Resources/Help", isDirectory: true)
    }

    /// The file of a topic as written; `nil` when this copy of the app has no help files.
    public static func file(_ topic: HelpTopic, in directory: URL? = directory()) -> String? {
        guard let url = directory?.appendingPathComponent(topic.rawValue + ".md") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    /// Every topic as it is shown, in the list's order.
    public static func documents(values: HelpValues, in directory: URL? = directory()) -> [HelpTopic: HelpDocument] {
        Dictionary(uniqueKeysWithValues: HelpTopic.allCases.map { topic in
            guard let file = file(topic, in: directory) else {
                var missing = HelpDocument()
                missing.title = topic.title
                missing.pieces = [.init(block: .paragraph([.text("This copy of the app has no help files. They are part of the app: install it again.")]))]
                missing.problems = ["no file for \(topic.rawValue)"]
                return (topic, missing)
            }
            return (topic, HelpDocument.parse(file, values: values))
        })
    }
}
