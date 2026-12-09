// Where the UI mode meets the app that existed before it (App.swift): how the coordinator of
// the database windows is made for the app's delegate, and the files the Finder hands over.
// App.swift itself only has a few lines marked "UI-MODE HOOK".
import AppKit
import DuckDBEngine
import LauncherCore
import Workbench

extension WorkbenchCoordinator {
    /// The coordinator of the running app: the linked engine (or the mock, `--mock-engine`),
    /// DuckDB's own extension directory (shared with the command line client), the tabs' texts
    /// under Application Support, and the bundled client for Terminal mode.
    static func forApp(settings: AppSettings, environment: SessionEnvironment) -> WorkbenchCoordinator {
        let workbenchSettings = WorkbenchSettings()
        return WorkbenchCoordinator(appSettings: settings, settings: workbenchSettings) {
            // Everything the windows keep on disk is in folders named after the bundle
            // identifier, so that a copy of the app under another identifier (a preview build)
            // shares nothing with the installed one: Caches/<id>/results and /tmp, and the
            // tabs' texts under Application Support/<DuckDB or id>/Tabs.
            let identifier = Bundle.main.bundleIdentifier ?? AppPaths.standardIdentifier
            let caches = (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSTemporaryDirectory()))
                .appendingPathComponent(identifier, isDirectory: true)
            // Both folders are for their owner only, also those an earlier version made (PrivateFolder).
            PrivateFolder.keep(caches)
            PrivateFolder.keep(AppPaths.tabsDirectory(home: Surroundings.home, identifier: identifier).deletingLastPathComponent())
            AppPaths.removeLeftoverTemporaryFolders(in: caches)
            // Relative paths in SQL (FROM 'data.csv') are meant from the home folder, not from "/",
            // which is where an app started by the Finder is.
            FileManager.default.changeCurrentDirectoryPath(Surroundings.home)
            // One store for everything that comes back after a quit, an update or a crash; the
            // tabs' texts are part of it (the files of earlier versions under Tabs are still read).
            let tabsDirectory = AppPaths.tabsDirectory(home: Surroundings.home, identifier: identifier)
            let sessionStore = SessionStore(directory: tabsDirectory.deletingLastPathComponent().appendingPathComponent("Session", isDirectory: true))
            // "0.1.0 (18)": for whoever reads the file. Nothing is decided by it (what can be read
            // back is decided by the snapshot's own format version).
            sessionStore.writtenBy = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).map { version in
                AppIdentity.versionAndBuild(version: version, build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
            }
            let tabStore = TabStore(directory: tabsDirectory)
            tabStore.backing = sessionStore
            return WorkbenchEnvironment(
                engine: try EngineChoice.make(resultStoreDirectory: caches.appendingPathComponent("results", isDirectory: true),
                                              scratchDirectory: tabsDirectory.deletingLastPathComponent().appendingPathComponent("Scratch", isDirectory: true)),
                appSettings: settings,
                settings: workbenchSettings,
                tabStore: tabStore,
                sessionStore: sessionStore,
                instanceOptions: InstanceOptions(),
                clientURL: Surroundings.cliURL,
                homeDirectory: Surroundings.home,
                cachesDirectory: caches,
                whenEnvironmentReady: { [weak environment] use in environment?.whenReady(use) })
        }
    }
}

extension AppDelegate {
    /// Files or folders were opened with the app (a double click in the Finder, a drop on the
    /// Dock icon, `open -a`): each is taken for what it is, as with File > Open….
    func application(_ application: NSApplication, open urls: [URL]) {
        openFiles(urls.filter(\.isFileURL))
    }
}

enum AppPaths {
    static let standardIdentifier = "org.duckdb.DuckDB"

    /// `~/Library/Application Support/DuckDB/Tabs` for the app itself; for a copy under another
    /// bundle identifier a folder named after that identifier.
    static func tabsDirectory(home: String, identifier: String) -> URL {
        let folder = identifier == standardIdentifier ? "DuckDB" : identifier
        return URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent("Library/Application Support/\(folder)/Tabs", isDirectory: true)
    }

    /// Temporary folders of windows of an earlier run that did not get to remove theirs (a
    /// crash, a forced quit). Only when no other copy of this app is running.
    static func removeLeftoverTemporaryFolders(in caches: URL) {
        let identifier = Bundle.main.bundleIdentifier ?? ""
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: identifier).filter { $0.processIdentifier != getpid() }
        guard !identifier.isEmpty, others.isEmpty else { return }
        try? FileManager.default.removeItem(at: caches.appendingPathComponent("tmp", isDirectory: true))
    }
}
