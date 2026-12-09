// What fills the braces of the help's files (Workbench: Help/HelpDocument.swift): the menu
// bar as the app built it, and every figure from the constant the app itself uses. A limit
// that changes in the code changes in the help; no number in the help is typed twice.
import AppKit
import Assistant
import AssistantLlama
import LauncherCore
import Workbench

/// The menu bar read for the help: every command with where it is and its key.
@MainActor
enum HelpMenuReader {
    static func read(_ main: NSMenu?) -> HelpMenu {
        var items: [HelpMenu.Item] = []
        func walk(_ menu: NSMenu, _ path: [String]) {
            for item in menu.items where !item.isSeparatorItem {
                // (A command that is there only for a second key, such as ⌘= beside ⌘+, is listed once.)
                if item.isHidden, menu.items.contains(where: { !$0.isHidden && $0.title == item.title }) { continue }
                if let submenu = item.submenu {
                    // (The system fills Services, and Open Recent changes with what was opened.)
                    if submenu === NSApp.servicesMenu || item.title == "Open Recent" { continue }
                    walk(submenu, path + [item.title])
                } else if !item.title.isEmpty {
                    items.append(HelpMenu.Item(path: path + [item.title], keys: keys(item)))
                }
            }
        }
        for top in main?.items ?? [] {
            guard let submenu = top.submenu else { continue }
            // (The menu about DuckDB itself has its mark for a title; it is called what VoiceOver calls it.)
            let name = !submenu.title.isEmpty ? submenu.title : (top.accessibilityLabel() ?? top.title)
            walk(submenu, [name])
        }
        return HelpMenu(items: items)
    }

    /// The key of a command as the menu shows it: "⇧⌘T"; `nil` without one.
    static func keys(_ item: NSMenuItem) -> String? {
        let key = item.keyEquivalent
        guard let scalar = key.unicodeScalars.first else { return nil }
        var flags = item.keyEquivalentModifierMask
        let shown: String
        switch Int(scalar.value) {
        case 0x0d, 0x03: shown = "↩"
        case 0x09: shown = "⇥"
        case 0x20: shown = "Space"
        case 0x1b: shown = "⎋"
        case 0x08, 0x7f: shown = "⌫"
        case NSLeftArrowFunctionKey: shown = "←"
        case NSRightArrowFunctionKey: shown = "→"
        case NSUpArrowFunctionKey: shown = "↑"
        case NSDownArrowFunctionKey: shown = "↓"
        default:
            // (A capital letter is the letter with Shift.)
            if key != key.lowercased() { flags.insert(.shift) }
            shown = key.uppercased()
        }
        return (flags.contains(.control) ? "⌃" : "") + (flags.contains(.option) ? "⌥" : "") + (flags.contains(.shift) ? "⇧" : "") + (flags.contains(.command) ? "⌘" : "") + shown
    }
}

@MainActor
enum HelpFigures {
    /// Where problems with the app are reported. (The help's one address besides DuckDB's documentation.)
    static let issues = "https://github.com/hannes/duckdb-app-preview/issues"

    static func values(menu: HelpMenu, bundle: Bundle = .main) -> HelpValues {
        HelpValues(menu: menu, values: figures(bundle: bundle))
    }

    /// A path under the home folder as a person writes it: "~/Library/…".
    private static func underHome(_ url: URL, home: String) -> String {
        url.path.hasPrefix(home + "/") ? "~" + url.path.dropFirst(home.count) : url.path
    }

    static func figures(bundle: Bundle = .main) -> [String: String] {
        let home = Surroundings.home
        let entries = LlamaCatalogue.models.map(\.entry)
        // The model a Mac of the smallest tier that is offered one gets, and the one below it.
        let memory = UInt64(ModelChoice.minimumTier.rawValue) << 30
        let model = ModelChoice.recommended(among: entries, physicalMemory: memory)
        let small = entries.first { ModelChoice.isBelowMinimum($0) }
        let archive = AskArchive.Limits()
        let support = LlamaRuntime.supportDirectory(home: home)
        let budget = WorkbenchSettings.defaultPreviewTimeBudget
        let kept = WorkbenchSettings.defaultResultCacheMegabytes
        let info = bundle.infoDictionary ?? [:]
        var values: [String: String] = [
            "app": AppIdentity.name,
            "version": (info["CFBundleShortVersionString"] as? String).map { "version " + $0 } ?? "this build",
            "issues": issues,
            // The local model.
            "model.name": model?.name ?? "",
            "model.download": model.map { ByteText.size($0.downloadBytes) } ?? "",
            "model.memory": model.map { ByteText.size($0.memoryBytes) } ?? "",
            "model.source": model?.source ?? "",
            "model.licence": model?.licence ?? "",
            "model.minimum": ModelChoice.minimumTier.title,
            "model.folder": underHome(support.appendingPathComponent("Models", isDirectory: true), home: home),
            // Asking.
            "ask.seconds": String(Int(LlamaAssistant.defaultAgentSeconds)),
            "ask.statement-seconds": String(Int(AskPolicy.timeBudget)),
            "chart.rows": Words.count(AskCharts.maxRows),
            "archive.files": Words.count(archive.files),
            "archive.size": ByteText.size(archive.bytes),
            "recent.count": String(RecentList.limit),
            // The SQL editor.
            "preview.rows": Words.count(WorkbenchSettings.defaultPreviewRowLimit),
            "preview.time": budget < 1 ? "\(Int(budget * 1000)) ms" : "\(Int(budget)) s",
            "results.kept": kept >= 1024 ? "\(kept / 1024) GB" : "\(kept) MB",
            "text.default": String(Int(AppSettings.defaultFontSize)),
            "text.smallest": String(Int(AppSettings.fontSizes.lowerBound)),
            "text.largest": String(Int(AppSettings.fontSizes.upperBound)),
            // Where things are.
            "folder.support": underHome(support, home: home),
            "folder.caches": "~/Library/Caches/" + (bundle.bundleIdentifier ?? AppPaths.standardIdentifier),
            "log.quit": underHome(QuitLog.file, home: home),
            // Updates: where the feed is, as this copy of the app was built.
            "update.where": (info["SUFeedURL"] as? String).flatMap { URL(string: $0)?.host }.map { "The app's update feed, on \($0)" }
                ?? "The app's update feed (this copy was built without one and does not look)",
        ]
        // The larger models, each with the memory from which a Mac is offered it instead:
        // "Qwen3.5 27B from 32 GB (a download of 16.7 GB, about 21.0 GB of memory)".
        var larger: [String] = []
        var offeredBefore = model?.id
        for tier in MemoryTier.allCases where tier > ModelChoice.minimumTier {
            guard let offered = ModelChoice.recommended(among: entries, physicalMemory: UInt64(tier.rawValue) << 30), offered.id != offeredBefore else { continue }
            offeredBefore = offered.id
            larger.append("\(offered.name) from \(tier.title) (a download of \(ByteText.size(offered.downloadBytes)), about \(ByteText.size(offered.memoryBytes)) of memory)")
        }
        if !larger.isEmpty { values["model.larger"] = larger.count > 2 ? larger.dropLast().joined(separator: ", ") + " and " + larger[larger.count - 1] : larger.joined(separator: " and ") }
        if let small {
            values["model.small.name"] = small.name
            values["model.small.download"] = ByteText.size(small.downloadBytes)
        }
        return values
    }
}
