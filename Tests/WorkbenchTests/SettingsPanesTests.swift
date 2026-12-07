// The tabs of the Settings window: every setting that had a control in the single pane of
// before has one in exactly one tab, under the key and with the default it always had, and
// the tab in front is remembered.
import DuckDBEngine
import Foundation
import Testing
@testable import Workbench

/// Preferences of their own, gone after the test.
private final class ScratchPreferences {
    let name = "org.duckdb.DuckDB.tests.settings-panes.\(UUID().uuidString)"
    let store: UserDefaults
    init() { store = UserDefaults(suiteName: name)! }
    deinit { store.removePersistentDomain(forName: name) }
}

@Suite struct TheTabsOfTheSettingsWindow {
    /// The keys of the settings the one pane of before had a control for, as they are
    /// written in the preferences of everyone who has the app. Spelled out here, not taken
    /// from the code: a key that is renamed there fails here.
    private static let keysOfBefore = [
        "Appearance", "TerminalFontName", "TerminalFontSize", "ConfirmBeforeClosing", "SUEnableAutomaticChecks",
        "RestoreWindowsAtLaunch", "ReattachDatabases", "NewWindowMode", "KeepScratchDatabasesOnDisk",
        "LivePreview", "PreviewRowLimit", "PreviewTimeBudgetMilliseconds", "RemotePreviews", "ShowPreviewMarkers",
        "FormatSQLAutomatically", "SQLKeywordCase", "FormatPastedSQL",
        "ShowHoverDocumentation", "ShowSignatureHelp", "AutoCloseBracketsAndQuotes",
        "ShowColumnExplorer", "KeptResultsMegabytes", "KeepResultsBetweenLaunches",
        "AutoinstallExtensions", "AskHideQueryLog",
    ]

    @Test func everySettingOfBeforeIsInExactlyOneTab() {
        for key in Self.keysOfBefore {
            let panes = SettingsPane.allCases.filter { $0.keys.contains(key) }
            #expect(panes.count == 1, "\(key) is in \(panes.map(\.title))")
            #expect(SettingsPane.pane(showing: key) == panes.first)
        }
    }

    @Test func noSettingIsInATabTwice() {
        let all = SettingsPane.allCases.flatMap(\.keys)
        #expect(Set(all).count == all.count)
    }

    @Test func theTabsShowNothingButTheSettingsOfBeforeAndTheChosenModel() {
        // The model that answers was chosen in a sheet of a database window; now also in the Ask tab.
        #expect(Set(SettingsPane.allCases.flatMap(\.keys)) == Set(Self.keysOfBefore + ["AskModel"]))
        #expect(SettingsPane.pane(showing: "AskModel") == .ask)
    }

    @Test func noTabIsEmptyOrHasOneLonelySetting() {
        for pane in SettingsPane.allCases { #expect(pane.keys.count >= 2, "\(pane.title) has \(pane.keys.count)") }
    }

    @Test func theKeysInTheCodeAreTheKeysInThePreferences() {
        #expect(WorkbenchSettings.Key.restoreWindows == "RestoreWindowsAtLaunch" && WorkbenchSettings.Key.reattachDatabases == "ReattachDatabases")
        #expect(WorkbenchSettings.Key.defaultMode == "NewWindowMode" && WorkbenchSettings.Key.keepScratchOnDisk == "KeepScratchDatabasesOnDisk")
        #expect(WorkbenchSettings.Key.livePreview == "LivePreview" && WorkbenchSettings.Key.previewRowLimit == "PreviewRowLimit")
        #expect(WorkbenchSettings.Key.previewTimeBudget == "PreviewTimeBudgetMilliseconds" && WorkbenchSettings.Key.remotePreviews == "RemotePreviews")
        #expect(WorkbenchSettings.Key.showPreviewMarkers == "ShowPreviewMarkers" && WorkbenchSettings.Key.autoFormat == "FormatSQLAutomatically")
        #expect(WorkbenchSettings.Key.keywordCase == "SQLKeywordCase" && WorkbenchSettings.Key.formatOnPaste == "FormatPastedSQL")
        #expect(WorkbenchSettings.Key.hoverDocumentation == "ShowHoverDocumentation" && WorkbenchSettings.Key.signatureHelp == "ShowSignatureHelp")
        #expect(WorkbenchSettings.Key.autoClosePairs == "AutoCloseBracketsAndQuotes" && WorkbenchSettings.Key.showColumnExplorer == "ShowColumnExplorer")
        #expect(WorkbenchSettings.Key.resultCacheMegabytes == "KeptResultsMegabytes" && WorkbenchSettings.Key.keepResultsBetweenLaunches == "KeepResultsBetweenLaunches")
        #expect(WorkbenchSettings.Key.autoinstallExtensions == "AutoinstallExtensions")
        #expect(AskSettings.Key.hidesQueryLog == "AskHideQueryLog" && AskSettings.Key.model == "AskModel")
    }

    @Test func whereNothingWasEverSetEverySettingIsWhatItAlwaysWas() {
        let scratch = ScratchPreferences()
        let settings = WorkbenchSettings(store: scratch.store)
        #expect(settings.restoreWindows && settings.reattachDatabases && settings.defaultMode == .editor && !settings.keepScratchOnDisk)
        #expect(settings.livePreview && settings.previewRowLimit == 1_000 && settings.previewTimeBudget == 0.4 && settings.remotePreviews == .on && settings.showPreviewMarkers)
        #expect(settings.autoFormat == .asYouType && settings.keywordCase == .upper && settings.formatOnPaste)
        #expect(settings.showHoverDocumentation && settings.showSignatureHelp && settings.autoClosePairs)
        #expect(settings.showColumnExplorer && settings.resultCacheMegabytes == 1024 && settings.keepResultsBetweenLaunches && settings.autoinstallExtensions)
        let ask = AskSettings(store: scratch.store)
        #expect(!ask.hidesQueryLog && ask.chosenModel == nil)
        // Reading stores nothing.
        for key in Self.keysOfBefore { #expect(scratch.store.object(forKey: key) == nil, "\(key)") }
    }

    @Test func theTabsAreGeneralAskSQLEditorAndDataEachWithAPictureOfItsOwn() {
        #expect(SettingsPane.allCases.map(\.title) == ["General", "Ask", "SQL Editor", "Data"])
        #expect(Set(SettingsPane.allCases.map(\.symbol)).count == SettingsPane.allCases.count)
        #expect(SettingsPane.allCases.allSatisfy { !$0.symbol.isEmpty })
    }

    @Test func theFirstTimeTheWindowOpensWithGeneral() {
        let scratch = ScratchPreferences()
        #expect(SettingsPane.remembered(in: scratch.store) == .general)
    }

    @Test func theTabInFrontIsRememberedWhicheverItIs() {
        let scratch = ScratchPreferences()
        for pane in SettingsPane.allCases {
            pane.remember(in: scratch.store)
            #expect(SettingsPane.remembered(in: scratch.store) == pane)
            #expect(scratch.store.string(forKey: "SettingsPane") == pane.rawValue)
        }
    }

    @Test func aRememberedTabThisVersionDoesNotHaveIsGeneral() {
        let scratch = ScratchPreferences()
        scratch.store.set("terminal", forKey: SettingsPane.rememberedKey)
        #expect(SettingsPane.remembered(in: scratch.store) == .general)
        scratch.store.set(["data"], forKey: SettingsPane.rememberedKey)
        #expect(SettingsPane.remembered(in: scratch.store) == .general)
    }

    @Test func rememberingTheTabTouchesNoSetting() {
        let scratch = ScratchPreferences()
        SettingsPane.data.remember(in: scratch.store)
        #expect(scratch.store.persistentDomain(forName: scratch.name)?.keys.sorted() == ["SettingsPane"])
        #expect(!SettingsPane.allCases.flatMap(\.keys).contains(SettingsPane.rememberedKey))
    }

    @Test func nextAndPreviousGoRoundTheTabs() {
        #expect(SettingsPane.general.neighbour(forward: true) == .ask && SettingsPane.data.neighbour(forward: true) == .general)
        #expect(SettingsPane.general.neighbour(forward: false) == .data && SettingsPane.ask.neighbour(forward: false) == .general)
        var pane = SettingsPane.general
        for _ in SettingsPane.allCases { pane = pane.neighbour(forward: true) }
        #expect(pane == .general)
    }
}
