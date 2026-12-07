// The tabs of the Settings window, without user interface: which panes there are, in which
// order, what each is called, and which stored settings each one shows. The window
// (Sources/DuckDB/Settings.swift) builds its tabs from this list and marks every control
// with the key it changes, so that "every setting is in exactly one pane" can be checked
// without a screen (Tests/WorkbenchTests/SettingsPanesTests.swift) and against the views
// themselves (`--render-shots`, scene g).
import Foundation

public enum SettingsPane: String, CaseIterable, Sendable {
    case general, ask, editor, data

    /// The name on the tab, which is also the window's title while the tab is in front.
    public var title: String {
        switch self {
        case .general: return "General"
        case .ask: return "Ask"
        case .editor: return "SQL Editor"
        case .data: return "Data"
        }
    }

    /// The SF Symbol on the tab.
    public var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .ask: return "sparkles"
        case .editor: return "chevron.left.forwardslash.chevron.right"
        case .data: return "cylinder.split.1x2"
        }
    }

    /// The preference keys whose controls are in this pane. The first five of General are
    /// not this module's: the four of LauncherCore.AppSettings (the look of the windows and
    /// the question before closing) and Sparkle's own key for its automatic checks.
    public var keys: [String] {
        switch self {
        case .general:
            return ["Appearance", "TerminalFontName", "TerminalFontSize", "ConfirmBeforeClosing", "SUEnableAutomaticChecks",
                    WorkbenchSettings.Key.restoreWindows, WorkbenchSettings.Key.defaultMode]
        case .ask:
            return [AskSettings.Key.model, AskSettings.Key.hidesQueryLog]
        case .editor:
            return [WorkbenchSettings.Key.livePreview, WorkbenchSettings.Key.previewRowLimit, WorkbenchSettings.Key.previewTimeBudget,
                    WorkbenchSettings.Key.remotePreviews, WorkbenchSettings.Key.showPreviewMarkers,
                    WorkbenchSettings.Key.autoFormat, WorkbenchSettings.Key.keywordCase, WorkbenchSettings.Key.formatOnPaste,
                    WorkbenchSettings.Key.hoverDocumentation, WorkbenchSettings.Key.signatureHelp, WorkbenchSettings.Key.autoClosePairs]
        case .data:
            return [WorkbenchSettings.Key.reattachDatabases, WorkbenchSettings.Key.keepScratchOnDisk,
                    WorkbenchSettings.Key.showColumnExplorer, WorkbenchSettings.Key.resultCacheMegabytes, WorkbenchSettings.Key.keepResultsBetweenLaunches,
                    WorkbenchSettings.Key.autoinstallExtensions]
        }
    }

    /// The pane that shows the setting stored under `key`, if any does.
    public static func pane(showing key: String) -> SettingsPane? {
        allCases.first { $0.keys.contains(key) }
    }

    // MARK: the tab that was in front last

    /// Where the window keeps the tab that was in front last (the pane's raw value).
    public static let rememberedKey = "SettingsPane"

    /// The tab the window opens with: the one in front last time; General the first time,
    /// and when what is stored names no pane (one that a later version has and this one not).
    public static func remembered(in store: UserDefaults = .standard) -> SettingsPane {
        SettingsPane(rawValue: store.string(forKey: rememberedKey) ?? "") ?? .general
    }

    public func remember(in store: UserDefaults = .standard) {
        store.set(rawValue, forKey: Self.rememberedKey)
    }

    /// The tab beside this one, for "next tab" and "previous tab" on the keyboard; past the
    /// last comes the first.
    public func neighbour(forward: Bool) -> SettingsPane {
        let all = Self.allCases
        let index = all.firstIndex(of: self) ?? 0
        return all[(index + (forward ? 1 : all.count - 1)) % all.count]
    }
}
