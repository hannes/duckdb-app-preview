// The settings of the app's own (non-terminal) windows, over the app's preferences, without
// user interface. The Settings window and the windows read and write through this type; the
// terminal's settings (font, appearance, the question before closing) stay in
// LauncherCore.AppSettings, and the editor shares the terminal's font.
import DuckDBEngine
import Foundation

/// What a database window shows: the editor with its results, or the command line client.
public enum WindowMode: String, CaseIterable, Sendable {
    case editor, terminal

    public var title: String {
        switch self {
        case .editor: return "Editor"
        case .terminal: return "Terminal"
        }
    }
}

public final class WorkbenchSettings {
    public enum Key {
        public static let defaultMode = "NewWindowMode"
        public static let livePreview = "LivePreview"
        public static let previewRowLimit = "PreviewRowLimit"
        public static let previewTimeBudget = "PreviewTimeBudgetMilliseconds"
        public static let showColumnExplorer = "ShowColumnExplorer"
        public static let recentDatabases = "RecentDatabases"
        public static let autoinstallExtensions = "AutoinstallExtensions"
        public static let resultCacheMegabytes = "KeptResultsMegabytes"
        public static let keepResultsBetweenLaunches = "KeepResultsBetweenLaunches"
        public static let remotePreviews = "RemotePreviews"
        public static let showPreviewMarkers = "ShowPreviewMarkers"
        public static let reattachDatabases = "ReattachDatabases"
        public static let restoreWindows = "RestoreWindowsAtLaunch"
        public static let keepScratchOnDisk = "KeepScratchDatabasesOnDisk"
        public static let scratchCloseChoice = "ClosingScratchWindow"
        public static let confirmLosingTables = "ConfirmQuitWithTablesInMemory"
        public static let autoFormat = "FormatSQLAutomatically"
        public static let formatOnPaste = "FormatPastedSQL"
        public static let keywordCase = "SQLKeywordCase"
        public static let hoverDocumentation = "ShowHoverDocumentation"
        public static let signatureHelp = "ShowSignatureHelp"
        public static let autoClosePairs = "AutoCloseBracketsAndQuotes"
    }

    public static let defaultPreviewRowLimit = 1_000
    public static let previewRowLimits: ClosedRange<Int> = 10...100_000
    public static let defaultPreviewTimeBudget: TimeInterval = 0.4
    public static let previewTimeBudgets: ClosedRange<TimeInterval> = 0.05...10
    /// Posted (on the thread of the change) whenever a setting was changed through this type.
    public static let didChange = Notification.Name("org.duckdb.DuckDB.workbenchSettingsDidChange")

    private let store: UserDefaults

    public init(store: UserDefaults = .standard) {
        self.store = store
    }

    /// What a new database window opens in. The editor unless chosen otherwise.
    public var defaultMode: WindowMode {
        get { WindowMode(rawValue: store.string(forKey: Key.defaultMode) ?? "") ?? .editor }
        set {
            if newValue == .editor { store.removeObject(forKey: Key.defaultMode) } else { store.set(newValue.rawValue, forKey: Key.defaultMode) }
            changed()
        }
    }

    /// Whether a query is run by itself while it is typed. On unless switched off.
    public var livePreview: Bool {
        get { store.object(forKey: Key.livePreview) == nil ? true : store.bool(forKey: Key.livePreview) }
        set { store.set(newValue, forKey: Key.livePreview); changed() }
    }

    /// The most rows a live preview computes.
    public var previewRowLimit: Int {
        get {
            let stored = store.integer(forKey: Key.previewRowLimit)
            return stored > 0 ? Self.clamped(rowLimit: stored) : Self.defaultPreviewRowLimit
        }
        set { store.set(Self.clamped(rowLimit: newValue), forKey: Key.previewRowLimit); changed() }
    }

    /// How long a live preview may run before the engine interrupts it, in seconds (stored in
    /// milliseconds, a whole number that reads well in `defaults read`).
    public var previewTimeBudget: TimeInterval {
        get {
            let stored = store.integer(forKey: Key.previewTimeBudget)
            return stored > 0 ? Self.clamped(timeBudget: Double(stored) / 1000) : Self.defaultPreviewTimeBudget
        }
        set { store.set(Int((Self.clamped(timeBudget: newValue) * 1000).rounded()), forKey: Key.previewTimeBudget); changed() }
    }

    /// Whether the statistics of the result's columns are shown beside the grid in new windows.
    public var showColumnExplorer: Bool {
        get { store.object(forKey: Key.showColumnExplorer) == nil ? true : store.bool(forKey: Key.showColumnExplorer) }
        set { store.set(newValue, forKey: Key.showColumnExplorer); changed() }
    }

    /// DuckDB installs a known core extension by itself when a statement needs it (the window
    /// says so when it happens). On unless switched off; off, a statement that needs an
    /// extension fails and the window offers to install it.
    public var autoinstallExtensions: Bool {
        get { store.object(forKey: Key.autoinstallExtensions) == nil ? true : store.bool(forKey: Key.autoinstallExtensions) }
        set { store.set(newValue, forKey: Key.autoinstallExtensions); changed() }
    }

    /// Whether the databases that were attached in the last session are attached again when a
    /// window opens. On unless switched off.
    public var reattachDatabases: Bool {
        get { store.object(forKey: Key.reattachDatabases) == nil ? true : store.bool(forKey: Key.reattachDatabases) }
        set { store.set(newValue, forKey: Key.reattachDatabases); changed() }
    }

    /// "When DuckDB opens": the windows and tabs of last time (unless switched off), or a new window.
    public var restoreWindows: Bool {
        get { store.object(forKey: Key.restoreWindows) == nil ? true : store.bool(forKey: Key.restoreWindows) }
        set { store.set(newValue, forKey: Key.restoreWindows); changed() }
    }

    /// "Keep scratch databases on disk between launches": a new unsaved database is a file of
    /// the engine's (its tables survive a restart, bulk loads are slower) instead of a
    /// database in memory. Off unless switched on.
    public var keepScratchOnDisk: Bool {
        get { store.bool(forKey: Key.keepScratchOnDisk) }
        set { store.set(newValue, forKey: Key.keepScratchOnDisk); changed() }
    }

    /// Whether quitting asks when scratch databases have tables in memory. On unless "Don't ask again" was ticked.
    public var confirmLosingTables: Bool {
        get { store.object(forKey: Key.confirmLosingTables) == nil ? true : store.bool(forKey: Key.confirmLosingTables) }
        set { store.set(newValue, forKey: Key.confirmLosingTables); changed() }
    }

    /// What "Don't ask again" stored for closing a scratch window; `nil` asks.
    public var scratchCloseChoice: SessionSnapshot.CloseChoice? {
        get { SessionSnapshot.CloseChoice(rawValue: store.string(forKey: Key.scratchCloseChoice) ?? "") }
        set {
            if let newValue { store.set(newValue.rawValue, forKey: Key.scratchCloseChoice) } else { store.removeObject(forKey: Key.scratchCloseChoice) }
            changed()
        }
    }

    /// Whether kept results are written to the result store under the Caches folder and come
    /// back after a relaunch. On unless switched off; off, nothing outlives the session.
    public var keepResultsBetweenLaunches: Bool {
        get { store.object(forKey: Key.keepResultsBetweenLaunches) == nil ? true : store.bool(forKey: Key.keepResultsBetweenLaunches) }
        set { store.set(newValue, forKey: Key.keepResultsBetweenLaunches); changed() }
    }

    /// The choices for "Keep previous results up to", in megabytes; 0 is unlimited.
    public static let resultCacheChoices = [256, 1024, 4096, 0]
    public static let defaultResultCacheMegabytes = 1024
    /// The most megabytes the setting is taken for (a million gigabytes): a larger number in the preferences, which
    /// as bytes is more than a number holds, became no bytes at all, or fewer than none.
    public static let mostResultCacheMegabytes = 1 << 30

    /// How much the previous results of a window may take together, in megabytes (0: no limit).
    public var resultCacheMegabytes: Int {
        get { store.object(forKey: Key.resultCacheMegabytes) == nil ? Self.defaultResultCacheMegabytes : min(max(0, store.integer(forKey: Key.resultCacheMegabytes)), Self.mostResultCacheMegabytes) }
        set { store.set(min(max(0, newValue), Self.mostResultCacheMegabytes), forKey: Key.resultCacheMegabytes); changed() }
    }

    /// The same in bytes, as `ResultBudget.limit` takes it (`nil`: no limit).
    public var resultCacheLimit: Int? {
        resultCacheMegabytes == 0 ? nil : resultCacheMegabytes << 20
    }

    /// The rules of live querying with the limits chosen here.
    public var previewPolicy: PreviewPolicy {
        PreviewPolicy(rowLimit: previewRowLimit, timeBudget: previewTimeBudget, remotePreviews: remotePreviews)
    }

    /// Whether the editor marks the parts of a statement that can be previewed on their own.
    public var showPreviewMarkers: Bool {
        get { store.object(forKey: Key.showPreviewMarkers) == nil ? true : store.bool(forKey: Key.showPreviewMarkers) }
        set { store.set(newValue, forKey: Key.showPreviewMarkers); changed() }
    }

    // MARK: the editor

    /// When the editor formats SQL by itself (`QueryEditing.autoFormat`): while typing unless
    /// chosen otherwise.
    public var autoFormat: AutoFormatMode {
        get { AutoFormatMode(rawValue: store.string(forKey: Key.autoFormat) ?? "") ?? .asYouType }
        set {
            if newValue == .asYouType { store.removeObject(forKey: Key.autoFormat) } else { store.set(newValue.rawValue, forKey: Key.autoFormat) }
            changed()
        }
    }

    /// Whether pasted text that is whole statements is formatted. On unless switched off.
    public var formatOnPaste: Bool {
        get { store.object(forKey: Key.formatOnPaste) == nil ? true : store.bool(forKey: Key.formatOnPaste) }
        set { store.set(newValue, forKey: Key.formatOnPaste); changed() }
    }

    /// The case formatting gives keywords: upper unless chosen otherwise.
    public var keywordCase: SQLFormatOptions.KeywordCase {
        get { SQLFormatOptions.KeywordCase(rawValue: store.string(forKey: Key.keywordCase) ?? "") ?? .upper }
        set {
            if newValue == .upper { store.removeObject(forKey: Key.keywordCase) } else { store.set(newValue.rawValue, forKey: Key.keywordCase) }
            changed()
        }
    }

    /// What the editor formats with: the standard layout with the case chosen here.
    public var formatOptions: SQLFormatOptions {
        var options = SQLFormatOptions.standard
        options.keywordCase = keywordCase
        return options
    }

    /// Whether a function's or a table's description appears when the pointer rests on its
    /// name in the editor. On unless switched off.
    public var showHoverDocumentation: Bool {
        get { store.object(forKey: Key.hoverDocumentation) == nil ? true : store.bool(forKey: Key.hoverDocumentation) }
        set { store.set(newValue, forKey: Key.hoverDocumentation); changed() }
    }

    /// Whether a function's signature is shown while the cursor is inside its call. On unless switched off.
    public var showSignatureHelp: Bool {
        get { store.object(forKey: Key.signatureHelp) == nil ? true : store.bool(forKey: Key.signatureHelp) }
        set { store.set(newValue, forKey: Key.signatureHelp); changed() }
    }

    /// Whether brackets and quotes bring their partner as they are typed. On unless switched off.
    public var autoClosePairs: Bool {
        get { store.object(forKey: Key.autoClosePairs) == nil ? true : store.bool(forKey: Key.autoClosePairs) }
        set { store.set(newValue, forKey: Key.autoClosePairs); changed() }
    }

    /// Whether queries on remote files (https, s3, ...) are previewed while typing: on (what
    /// was read is cached by the instance), after asking, or never.
    public var remotePreviews: RemotePreviewMode {
        get { RemotePreviewMode(rawValue: store.string(forKey: Key.remotePreviews) ?? "") ?? .on }
        set {
            if newValue == .on { store.removeObject(forKey: Key.remotePreviews) } else { store.set(newValue.rawValue, forKey: Key.remotePreviews) }
            changed()
        }
    }

    public static func clamped(rowLimit: Int) -> Int {
        min(max(rowLimit, previewRowLimits.lowerBound), previewRowLimits.upperBound)
    }

    public static func clamped(timeBudget: TimeInterval) -> TimeInterval {
        guard timeBudget.isFinite else { return defaultPreviewTimeBudget }
        return min(max(timeBudget, previewTimeBudgets.lowerBound), previewTimeBudgets.upperBound)
    }

    // MARK: recently opened (File > Open Recent)

    /// What was opened last, newest first, as paths: database files, and the files and
    /// folders that were handed to a conversation or opened in a query tab. (The name and
    /// the key are from when only databases were opened: the list people have stays theirs.)
    public var recentDatabases: [String] {
        get { store.stringArray(forKey: Key.recentDatabases) ?? [] }
        set { store.set(newValue, forKey: Key.recentDatabases); changed() }
    }

    public func noteOpened(_ file: URL) {
        recentDatabases = RecentList.adding(file.path, to: recentDatabases)
    }

    private func changed() {
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    /// Whether a change that was posted is a change of these settings: posted by this object, or by another one
    /// over the same store. (The Settings window has an object of its own: the windows heard nothing of what was
    /// set there until something else made them look.)
    public func isChanged(by notification: Notification) -> Bool {
        guard let other = notification.object as? WorkbenchSettings else { return false }
        return other === self || other.store === store
    }
}

/// A setting that every window also has a switch of its own for (Live Preview, the Column Explorer): a window
/// starts with the setting, its switch changes it for that window, and when the setting itself is changed, in
/// Settings, the open windows follow that change. (They did not: the setting was read when a window was made,
/// and switching it off in Settings changed nothing that could be seen.)
public struct FollowedSetting: Equatable, Sendable {
    public private(set) var seen: Bool
    public init(_ value: Bool) { seen = value }
    /// The setting as it is now: the value for the window when it has changed since it was last looked at, `nil`
    /// when it has not (another setting changed, and the window's own switch stands).
    public mutating func changed(to value: Bool) -> Bool? {
        guard value != seen else { return nil }
        seen = value
        return value
    }
}

/// What "Keep results between launches" means for what is on disk. A window takes the setting when it opens
/// (its results are in the store or they are not, for as long as its database is open); switched off afterwards,
/// what the open windows have written still must not outlive the session.
public enum KeptResults {
    /// Whether a window's kept results are removed from the store as the window closes: those of a scratch
    /// window that is discarded, and everybody's when results are not kept between launches.
    public static func goWithTheWindow(isScratch: Bool, discarded: Bool, keepsBetweenLaunches: Bool) -> Bool {
        (isScratch && discarded) || !keepsBetweenLaunches
    }

    /// At launch, the stores to remove: those not used for this many days; every one (nil) when results are not
    /// kept between launches (what a quit, or a window that was open when the setting was switched off, left).
    public static func sweepAtLaunch(keepsBetweenLaunches: Bool) -> Int? { keepsBetweenLaunches ? 30 : nil }
}

/// The list behind File > Open Recent: newest first, each file once, a fixed length.
public enum RecentList {
    public static let limit = 10

    public static func adding(_ path: String, to list: [String], limit: Int = RecentList.limit) -> [String] {
        let path = (path as NSString).standardizingPath
        return Array(([path] + list.filter { ($0 as NSString).standardizingPath != path }).prefix(max(0, limit)))
    }

    /// What the menu shows: the files that still exist, with the folder beside the name when
    /// two of them have the same name.
    public static func menuTitles(for paths: [String], homeDirectory: String = NSHomeDirectory()) -> [(path: String, title: String)] {
        let names = paths.map { ($0 as NSString).lastPathComponent }
        return paths.enumerated().map { index, path in
            let name = names[index]
            guard names.filter({ $0 == name }).count > 1 else { return (path, name) }
            var folder = (path as NSString).deletingLastPathComponent
            if folder == homeDirectory || folder.hasPrefix(homeDirectory + "/") { folder = "~" + folder.dropFirst(homeDirectory.count) }
            return (path, "\(name) — \(folder)")
        }
    }
}
