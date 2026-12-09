// Everything the app puts back after a quit, an update, a crash or a restart, as one value
// (`SessionSnapshot`) in one file, written so that a crash at any moment leaves a file that
// reads: see ARCHITECTURE.md, "Session restoration". No views, no engine: what a window is
// and which tabs it has is all this file knows.
import DuckDBEngine
import Foundation

// MARK: - what is kept

/// A rectangle on the screens, as AppKit counts (origin at the bottom left of the main screen).
public struct StoredRect: Codable, Equatable, Sendable {
    public var x: Double, y: Double, width: Double, height: Double
    public init(x: Double, y: Double, width: Double, height: Double) { self.x = x; self.y = y; self.width = width; self.height = height }

    /// The rectangle moved (and, when it must be, shrunk) so that it lies on one of `screens`
    /// (their visible frames): a window that was on a display that is gone comes back where
    /// it can be seen. On the screen it overlaps most; on the first when it overlaps none.
    public func fitted(to screens: [StoredRect]) -> StoredRect {
        guard let first = screens.first else { return self }
        func overlap(_ screen: StoredRect) -> Double {
            max(0, min(x + width, screen.x + screen.width) - max(x, screen.x)) * max(0, min(y + height, screen.y + screen.height) - max(y, screen.y))
        }
        let best = screens.max { overlap($0) < overlap($1) } ?? first
        let screen = overlap(best) > 0 ? best : first
        // Enough of it on a screen already (the title bar can be reached): left where it is.
        if overlap(screen) >= min(width * height, 200 * 100) * 0.9, y + height <= screen.y + screen.height + 1 { return self }
        var out = self
        out.width = min(width, screen.width)
        out.height = min(height, screen.height)
        out.x = min(max(x, screen.x), screen.x + screen.width - out.width)
        out.y = min(max(y, screen.y), screen.y + screen.height - out.height)
        return out
    }
}

/// Which database a window is on.
public struct DatabaseReference: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// A database file of the user's.
        case file
        /// A scratch database in a file of the engine's (`Engine.newScratchDatabase`).
        case scratchFile
        /// A scratch database in memory: its tables do not outlive the app.
        case memory
    }
    /// As text, so that a kind a newer version adds does not make the file unreadable (`kind`).
    public var kindName: String
    /// The file (`file`, `scratchFile`).
    public var path: String?
    /// "Scratch N" (`scratchFile`, `memory`).
    public var scratchNumber: Int?
    public var readOnly: Bool?

    public var kind: Kind? { Kind(rawValue: kindName) }
    public var isScratch: Bool { kind == .scratchFile || kind == .memory }

    public init(kind: Kind, path: String? = nil, scratchNumber: Int? = nil, readOnly: Bool = false) {
        kindName = kind.rawValue
        self.path = path
        self.scratchNumber = scratchNumber
        self.readOnly = readOnly ? true : nil
    }

    public static func file(_ url: URL, readOnly: Bool = false) -> DatabaseReference { DatabaseReference(kind: .file, path: url.path, readOnly: readOnly) }
}

/// One database window.
public struct WindowState: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var database: DatabaseReference
    /// The key of its workspace in `SessionSnapshot.workspaces`.
    public var workspace: String
    /// "editor" or "terminal" (`WindowMode`).
    public var mode: String?
    /// "ask" or "sql" (`WorkSurface`): which side of the editor's mode was up; `nil` in a state from before there were two.
    public var surface: String?
    public var frame: StoredRect?
    /// The name of the screen it was on, for whoever reads the file.
    public var screen: String?
    public var isFullScreen: Bool?
    public var isMiniaturized: Bool?
    /// Windows with the same group are tabs of one window, in the order of `tabIndex`.
    public var tabGroup: UUID?
    public var tabIndex: Int?
    /// The tab of its group that was in front.
    public var isSelectedTab: Bool?
    public var sidebarWidth: Double?
    public var sidebarCollapsed: Bool?
    /// Who left the sidebar as it is: the person (true), or the rule that shows it when
    /// there is something to show (false; `SidebarVisibility`). `nil` in a state from before the rule.
    public var sidebarUserDecided: Bool?
    /// The height of the editor over the results.
    public var editorHeight: Double?
    public var showsColumnExplorer: Bool?
    /// The name of the result store its kept results are in, when that is not the database
    /// file's own (a scratch window; a window that was a scratch window before Save As).
    public var resultStore: String?
    /// When it was closed with "Keep for Later" (in `closedWindows`).
    public var closedAt: Date?
    /// The window's own database holds tables or views (as the catalog last showed it).
    public var hasTables: Bool?
    /// The scratch database had tables, in memory, when the app last ended: the window says so once.
    public var lostTables: Bool?

    public init(id: UUID = UUID(), database: DatabaseReference, workspace: String) {
        self.id = id
        self.database = database
        self.workspace = workspace
    }
}

/// A stand-alone terminal window (File > New Terminal Window): where it was. Its scrollback
/// is not kept; it comes back with a new command line client.
public struct TerminalWindowState: Codable, Equatable, Sendable {
    public var frame: StoredRect?
    public var tabGroup: UUID?
    public var tabIndex: Int?
    public var isSelectedTab: Bool?
    public var isFullScreen: Bool?
    public init(frame: StoredRect? = nil, tabGroup: UUID? = nil, tabIndex: Int? = nil) {
        self.frame = frame; self.tabGroup = tabGroup; self.tabIndex = tabIndex
    }
}

public struct SessionSnapshot: Codable, Equatable, Sendable {
    /// Goes up only when an older app would misread the file. New fields are optional and do
    /// not need a new version: unknown keys are ignored, missing ones are `nil`.
    public static let currentVersion = 1
    public static let closedWindowLimit = 10

    public var version: Int
    public var savedAt: Date?
    /// The app that wrote it ("2.0.1.9"), for whoever reads the file.
    public var writtenBy: String?
    /// The open database windows, back to front (the last one is in front).
    public var windows: [WindowState]
    /// Windows closed with "Keep for Later", newest last.
    public var closedWindows: [WindowState]?
    public var terminalWindows: [TerminalWindowState]?
    /// The windows of the last session that were not restored at launch (the setting "Start
    /// with a new window", ⇧ held): File > Reopen Windows from Last Session brings them back.
    public var lastSessionWindows: [WindowState]?
    /// The query tabs of every database that has any, by key (`TabStore.key(forFile:)`,
    /// `SessionSnapshot.scratchKey`).
    public var workspaces: [String: PersistedTabs]
    /// The last app was quit in order (not killed): what was running had been closed.
    public var endedCleanly: Bool?
    /// Scratch files that were there when a session could not be read, was of a newer version or was set aside
    /// after two crashes: no window of this session names them, and they are never removed as left behind
    /// (they may be all that is left of that session's tables).
    public var sparedScratchFiles: [String]?

    public init(version: Int = SessionSnapshot.currentVersion, windows: [WindowState] = [], workspaces: [String: PersistedTabs] = [:]) {
        self.version = version
        self.windows = windows
        self.workspaces = workspaces
    }

    public static func scratchKey(_ id: UUID = UUID()) -> String { "scratch-" + id.uuidString.lowercased() }

    // MARK: scratch databases

    /// Every window that is there or can come back.
    public var allWindows: [WindowState] { windows + (closedWindows ?? []) + (lastSessionWindows ?? []) }

    /// A launch that does not restore: the windows of last time are set aside, to be asked for.
    /// (Those that were set aside before and never asked for stay with them.)
    public mutating func setWindowsAside() {
        guard !windows.isEmpty else { return }
        lastSessionWindows = (lastSessionWindows ?? []).filter { old in !windows.contains { $0.workspace == old.workspace } } + windows
        windows = []
    }

    /// "Reopen Windows from Last Session": they are the caller's to open now.
    public mutating func takeLastSessionWindows() -> [WindowState] {
        defer { lastSessionWindows = nil }
        return lastSessionWindows ?? []
    }

    /// The number of the next scratch database: one more than the highest that is in use by
    /// a window that is open or kept, so that no number means two databases.
    public var nextScratchNumber: Int {
        (allWindows.compactMap { $0.database.isScratch ? $0.database.scratchNumber : nil }.max() ?? 0) + 1
    }

    /// The scratch files of the engine that no window state names: left behind by a window
    /// that was discarded, or by a crash before the window was ever written. Compared by
    /// resolved path. Never a file that a window (open or kept) refers to.
    public func orphanedScratchFiles(among files: [URL]) -> [URL] {
        func resolved(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path }
        let named = Set(allWindows.compactMap { $0.database.kind == .scratchFile ? $0.database.path.map(resolved) : nil } + (sparedScratchFiles ?? []).map(resolved))
        return files.filter { !named.contains(resolved($0.path)) }
    }

    /// These scratch files are kept from now on (`sparedScratchFiles`).
    public mutating func spareScratchFiles(_ files: [URL]) {
        let all = (sparedScratchFiles ?? []) + files.map(\.path).filter { !(sparedScratchFiles ?? []).contains($0) }
        sparedScratchFiles = all.isEmpty ? nil : all
    }

    // MARK: closing and reopening

    /// What closing a window did to the state, and what is left for the caller to remove.
    public struct Removal: Equatable, Sendable {
        /// A scratch file to delete (`Engine.removeScratchDatabase`).
        public var scratchFile: String?
        /// The key of a named result store that is no longer needed.
        public var resultStore: String?
    }

    public enum CloseChoice: String, Sendable { case keep, discard }

    /// The user closed a window. A database file's workspace stays for when the file is
    /// opened again, whatever the choice. A scratch window is kept among the closed windows,
    /// or discarded with its workspace; what a kept window that falls off the end of the list
    /// leaves behind is returned as well.
    @discardableResult
    public mutating func closeWindow(_ id: UUID, choice: CloseChoice, at date: Date = Date()) -> [Removal] {
        guard let index = windows.firstIndex(where: { $0.id == id }) else { return [] }
        var window = windows.remove(at: index)
        guard window.database.isScratch else { return [] }
        var removals: [Removal] = []
        func removal(of window: WindowState) -> Removal {
            Removal(scratchFile: window.database.kind == .scratchFile ? window.database.path : nil, resultStore: window.workspace)
        }
        switch choice {
        case .discard:
            workspaces[window.workspace] = nil
            removals.append(removal(of: window))
        case .keep:
            window.closedAt = date
            window.tabGroup = nil
            window.tabIndex = nil
            // What was in memory is gone once the window is: it comes back without its tables.
            if window.database.kind == .memory, window.hasTables == true { window.lostTables = true; window.hasTables = nil }
            var closed = closedWindows ?? []
            closed.append(window)
            while closed.count > Self.closedWindowLimit {
                let dropped = closed.removeFirst()
                workspaces[dropped.workspace] = nil
                removals.append(removal(of: dropped))
            }
            closedWindows = closed
        }
        return removals
    }

    /// "Reopen Closed Window": the window that was kept last (or the one with this id) is
    /// open again, in front.
    public mutating func reopenClosedWindow(_ id: UUID? = nil) -> WindowState? {
        guard var closed = closedWindows, let index = id.map({ id in closed.lastIndex { $0.id == id } }) ?? closed.indices.last else { return nil }
        var window = closed.remove(at: index)
        closedWindows = closed.isEmpty ? nil : closed
        window.closedAt = nil
        windows.append(window)
        return window
    }

    /// The app ended (or was killed) with these windows open: every scratch window whose
    /// database was in memory has lost its tables, and says so when it comes back.
    public mutating func markTablesInMemoryLost() {
        func mark(_ window: inout WindowState) {
            guard window.database.kind == .memory, window.hasTables == true else { return }
            window.lostTables = true
            window.hasTables = nil
        }
        for index in windows.indices { mark(&windows[index]) }
        if var aside = lastSessionWindows {
            for index in aside.indices { mark(&aside[index]) }
            lastSessionWindows = aside
        }
    }

    /// "Save Database As": the window is on a file of the user's from now on. Its tabs go
    /// with it, under the file's key (replacing what the file had kept before); the scratch
    /// number is free again.
    public mutating func rekey(window id: UUID, toFile file: URL, key: String) {
        guard let index = windows.firstIndex(where: { $0.id == id }) else { return }
        let old = windows[index].workspace
        if old != key {
            workspaces[key] = workspaces[old]
            workspaces[key]?.database = file.path
            workspaces[old] = nil
        }
        windows[index].workspace = key
        windows[index].database = .file(file)
        windows[index].lostTables = nil
    }
}

/// The question when a window is closed (not when the app quits: quitting keeps everything).
public enum CloseDecision {
    public enum Question: Equatable, Sendable {
        /// Nothing to lose, or nothing to decide: close.
        case none
        /// A stored answer: do this without asking.
        case decided(SessionSnapshot.CloseChoice)
        /// Ask: Keep for Later, Discard, Cancel. `tablesInMemory`: its tables are in memory and
        /// go either way (offer Save Database As).
        case ask(tablesInMemory: Bool)
    }

    /// - Parameters:
    ///   - isScratch: the window has no file of the user's.
    ///   - hasTables: the scratch database holds tables or views of the user's.
    ///   - hasText: a query tab holds text.
    ///   - inMemory: the scratch database is in memory.
    ///   - stored: the answer that "Don't ask again" stored.
    public static func question(isScratch: Bool, hasTables: Bool, hasText: Bool, inMemory: Bool, stored: SessionSnapshot.CloseChoice?) -> Question {
        guard isScratch, hasTables || hasText else { return .none }
        // Tables that are about to be lost are always asked about: a stored answer was given
        // for text and for files that stay.
        if inMemory, hasTables { return .ask(tablesInMemory: true) }
        if let stored { return .decided(stored) }
        return .ask(tablesInMemory: false)
    }

    /// Whether a window's database holds tables, for the question and for the stored state. A
    /// database that is not open shows an empty catalog, which says nothing about its file:
    /// what was known when it was last open stands.
    public static func holdsTables(catalogShows: Bool, isOpen: Bool, lastKnown: Bool) -> Bool {
        isOpen ? catalogShows : lastKnown
    }

    public static func title(name: String) -> String { "Keep “\(name)” for later?" }

    public static func text(hasTables: Bool, tablesInMemory: Bool) -> String {
        if tablesInMemory {
            return "Its tables are in memory and are gone when the window closes; Save Database As… keeps them in a file. "
                + "Its query tabs can be kept and reopened from File > Reopen Closed Window."
        }
        return (hasTables ? "Its tables and query tabs" : "Its query tabs") + " can be kept and reopened from File > Reopen Closed Window, or discarded for good."
    }
}

// MARK: - the file

/// Runs something later, and can be told not to (the store's coalescing; tests bring a clock
/// of their own).
public protocol SessionScheduling: Sendable {
    func schedule(after seconds: TimeInterval, _ work: @escaping @Sendable () -> Void) -> SessionScheduled
}
public protocol SessionScheduled: Sendable { func cancel() }

public struct DispatchSessionScheduler: SessionScheduling {
    public init() {}
    private final class Item: SessionScheduled, @unchecked Sendable {
        let work: DispatchWorkItem
        init(_ work: DispatchWorkItem) { self.work = work }
        func cancel() { work.cancel() }
    }
    public func schedule(after seconds: TimeInterval, _ work: @escaping @Sendable () -> Void) -> SessionScheduled {
        let item = DispatchWorkItem(block: work)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds, execute: item)
        return Item(item)
    }
}

public final class SessionStore: WorkspaceBacking, @unchecked Sendable {
    public enum Urgency: Sendable {
        /// Text, caret, scrolling: written `coalescingDelay` after the first change that is not
        /// on disk yet, together with whatever came after it. So typing without a pause is
        /// written every second, and a crash loses at most that second.
        case soon
        /// A window or tab opened, closed or moved; the session's state: written at once
        /// (off the caller's thread).
        case now
    }

    /// What `load` found.
    public struct Loaded: Equatable, Sendable {
        public enum Source: Equatable, Sendable { case none, primary, backup }
        public enum Notice: Equatable, Sendable {
            /// The file was damaged; the generation before it was used (or nothing, when that was damaged too).
            case damaged(recovered: Bool)
            /// The file is of a newer app (its version): left alone, not used.
            case newerVersion(Int)
            /// Restoring crashed the app twice: started clean, the state is in this file.
            case setAside(String)
            /// The file was read, but a conversation in it not whole (a part of it was of another kind than it
            /// should be): what could be read is used, and the file as it was is kept (`damagedFile`).
            case partlyRead
        }
        public var snapshot: SessionSnapshot?
        public var source: Source
        public var notice: Notice?
        /// Where the file that could not be read was put, so that the first write of this run does not replace it.
        public var damagedFile: String? = nil

        /// One sentence for the user, when there is something to say.
        public var message: String? {
            switch notice {
            case .none: return nil
            case .damaged(true): return "The saved session could not be read; the copy from just before it was used."
            case .damaged(false):
                return "The saved session could not be read. Windows and tabs from last time could not be restored." + (damagedFile.map { " The file is kept as \($0)." } ?? "")
            case .partlyRead:
                return "A conversation of the saved session could not be read whole; what could be read of it is back." + (damagedFile.map { " The file as it was is kept as \($0)." } ?? "")
            case .newerVersion: return "The saved session is from a newer version of DuckDB and was left untouched. This version starts with a new window."
            case .setAside(let file): return "Restoring the last session did not work twice in a row, so DuckDB started with a new window. The old session is kept in \(file)."
            }
        }
    }

    public static let fileName = "session.json", backupName = "session.backup.json", markerName = "restoring.marker"
    /// Where an app writes that found a newer app's file under the usual name.
    public static let olderAppName = "session.older-app.json"
    public static let coalescingDelay: TimeInterval = 1

    public let directory: URL
    private let scheduler: SessionScheduling
    private let writesInline: Bool
    private let lock = NSLock()
    private let writing = DispatchQueue(label: "org.duckdb.DuckDB.session-store", qos: .utility)
    private var snapshot = SessionSnapshot()
    private var writeName = SessionStore.fileName
    /// The file on disk under `writeName` is one this store read or wrote whole: it may become the backup.
    private var primaryIsGood = false
    private var dirty = false
    /// `load` has been called: until then nothing is written (it would replace the state of the last run).
    private var isLoaded = false
    private var pending: SessionScheduled?
    private var generation = 0
    private var writtenGeneration = 0
    /// How often the file was written (for tests of the coalescing).
    public private(set) var writeCount = 0
    public var writtenBy: String?
    public var now: @Sendable () -> Date = { Date() }

    /// - Parameters:
    ///   - directory: `~/Library/Application Support/DuckDB/Session` in the app.
    ///   - writesInline: write on the caller's thread (tests).
    public init(directory: URL, scheduler: SessionScheduling = DispatchSessionScheduler(), writesInline: Bool = false) {
        self.directory = directory
        self.scheduler = scheduler
        self.writesInline = writesInline
    }

    private func url(_ name: String) -> URL { directory.appendingPathComponent(name) }

    // MARK: reading

    /// `losses`: how many parts of conversations could not be read and were left out.
    private enum Read { case missing, damaged, newer(Int), good(SessionSnapshot, losses: Int) }

    private static func read(_ url: URL) -> Read {
        guard let data = try? Data(contentsOf: url) else { return .missing }
        // The version first, by itself: a newer file may not decode as this version's type at all.
        struct Header: Decodable { var version: Int }
        guard let header = try? JSONDecoder.session.decode(Header.self, from: data) else { return .damaged }
        if header.version > SessionSnapshot.currentVersion { return .newer(header.version) }
        let decoder = JSONDecoder.session
        let losses = ReadLosses()
        decoder.userInfo[ReadLosses.key] = losses
        guard let snapshot = try? decoder.decode(SessionSnapshot.self, from: data) else { return .damaged }
        return .good(snapshot, losses: losses.count)
    }

    /// Reads the state of the last run. Call once, before anything is written.
    /// - Parameter crashLimit: a marker left by this many launches in a row means that
    ///   restoring is what crashes: the state is set aside and nothing is restored.
    @discardableResult
    public func load(crashLimit: Int = 2) -> Loaded {
        lock.lock()
        defer { lock.unlock() }
        var loaded = Loaded(snapshot: nil, source: .none, notice: nil)
        writeName = Self.fileName
        if case .newer(let version) = Self.read(url(Self.fileName)) {
            // Left untouched; this run keeps its own state beside it.
            writeName = Self.olderAppName
            loaded.notice = .newerVersion(version)
        }
        if markerCount() >= crashLimit {
            let stamp = ISO8601DateFormatter().string(from: now()).replacingOccurrences(of: ":", with: "-")
            let aside = "session.set-aside-\(stamp).json"
            if FileManager.default.fileExists(atPath: url(writeName).path) {
                try? FileManager.default.moveItem(at: url(writeName), to: url(aside))
                if writeName == Self.fileName { try? FileManager.default.removeItem(at: url(Self.backupName)) }
                loaded.notice = .setAside(url(aside).path)
            }
            try? FileManager.default.removeItem(at: url(Self.markerName))
        } else {
            switch Self.read(url(writeName)) {
            case .good(let found, let losses):
                loaded.snapshot = found
                loaded.source = .primary
                primaryIsGood = true
                if losses > 0 {
                    // A copy out of the way of this run's writes: what was not read is still in it.
                    let stamp = ISO8601DateFormatter().string(from: now()).replacingOccurrences(of: ":", with: "-")
                    var aside = "session.damaged-\(stamp).json", number = 2
                    while FileManager.default.fileExists(atPath: url(aside).path) { aside = "session.damaged-\(stamp)-\(number).json"; number += 1 }
                    if (try? FileManager.default.copyItem(at: url(writeName), to: url(aside))) != nil { loaded.damagedFile = url(aside).path }
                    if loaded.notice == nil { loaded.notice = .partlyRead }
                }
            case .damaged, .missing, .newer:
                let wasDamaged: Bool
                if case .damaged = Self.read(url(writeName)) { wasDamaged = true } else { wasDamaged = false }
                if wasDamaged {
                    // Out of the way of this run's writes: what of it is still text (the queries of every tab) is the person's.
                    let stamp = ISO8601DateFormatter().string(from: now()).replacingOccurrences(of: ":", with: "-")
                    var aside = "session.damaged-\(stamp).json", number = 2
                    while FileManager.default.fileExists(atPath: url(aside).path) { aside = "session.damaged-\(stamp)-\(number).json"; number += 1 }
                    if (try? FileManager.default.moveItem(at: url(writeName), to: url(aside))) != nil { loaded.damagedFile = url(aside).path }
                }
                // (The backup belongs to the usual file only.)
                if writeName == Self.fileName, case .good(let found, _) = Self.read(url(Self.backupName)) {
                    loaded.snapshot = found
                    loaded.source = .backup
                    if wasDamaged { loaded.notice = .damaged(recovered: true) }
                } else if wasDamaged {
                    loaded.notice = .damaged(recovered: false)
                }
            }
        }
        snapshot = loaded.snapshot ?? SessionSnapshot()
        isLoaded = true
        return loaded
    }

    // MARK: the crash-loop guard

    private func markerCount() -> Int {
        guard let text = try? String(contentsOf: url(Self.markerName), encoding: .utf8) else { return 0 }
        return Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 1
    }

    /// Before windows are restored: a launch that dies from here on leaves the marker.
    public func beginRestoring() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? Self.writeDurably(Data(String(markerCount() + 1).utf8), to: url(Self.markerName), in: directory)
    }

    /// The app has been idle after restoring: the state is one that can be lived with.
    public func restoringSettled() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: url(Self.markerName))
    }

    // MARK: the state in memory

    public var current: SessionSnapshot { lock.withLock { snapshot } }

    /// Changes the state. Cheap: the change is in memory at once and on disk a moment later
    /// (`Urgency`). A change that changes nothing writes nothing.
    public func update(_ urgency: Urgency = .soon, _ change: (inout SessionSnapshot) -> Void) {
        lock.lock()
        let before = snapshot
        change(&snapshot)
        guard snapshot != before else { lock.unlock(); return }
        generation += 1
        dirty = true
        switch urgency {
        case .soon:
            if pending == nil {
                pending = scheduler.schedule(after: Self.coalescingDelay) { [weak self] in self?.writeIfDirty() }
            }
            lock.unlock()
        case .now:
            pending?.cancel()
            pending = nil
            lock.unlock()
            if writesInline { writeIfDirty() } else { writing.async { [weak self] in self?.writeIfDirty() } }
        }
    }

    public func workspace(_ key: String) -> PersistedTabs? { lock.withLock { snapshot.workspaces[key] } }

    public func setWorkspace(_ tabs: PersistedTabs?, for key: String) {
        // Tabs that were opened, closed or moved are structure; text and caret are not.
        let before = workspace(key)
        let structural = before?.tabs.map(\.id) != tabs?.tabs.map(\.id) || before?.closed?.count != tabs?.closed?.count
            || before?.instanceState != tabs?.instanceState || before?.tabs.map(\.sessionState) != tabs?.tabs.map(\.sessionState)
            // (A question asked or an answer ended is structure as well: written at once.)
            || before?.askStructure != tabs?.askStructure
        update(structural ? .now : .soon) { $0.workspaces[key] = tabs }
    }

    // MARK: writing

    /// Writes what is not written yet, on the caller's thread, and returns when it is on disk:
    /// for quitting, an update's relaunch, logout.
    public func flush() {
        lock.withLock { pending?.cancel(); pending = nil }
        writeIfDirty()
    }

    private func writeIfDirty() {
        // One writer at a time, whoever calls (the queue, the scheduler's thread, `flush`).
        writeLock.lock()
        defer { writeLock.unlock() }
        lock.lock()
        pending = nil
        guard dirty, isLoaded else { lock.unlock(); return }
        var state = snapshot
        let mine = generation
        dirty = false
        let name = writeName, backUp = primaryIsGood && writeName == Self.fileName
        lock.unlock()
        state.savedAt = now()
        state.writtenBy = writtenBy
        do {
            let data = try JSONEncoder.session.encode(state)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let temporary = url(name + ".writing")
            try Self.writeFile(data, to: temporary)
            // The generation before stays as the backup: a file that is cut off by a crash
            // between these renames, or damaged later, has a whole one beside it.
            if backUp { _ = rename(url(name).path, url(Self.backupName).path) }
            guard rename(temporary.path, url(name).path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            Self.syncDirectory(directory)
            lock.withLock {
                primaryIsGood = true
                writtenGeneration = mine
                writeCount += 1
            }
        } catch {
            NSLog("DuckDB: the session could not be saved to %@: %@", url(name).path, error.localizedDescription)
            lock.withLock { dirty = true }
        }
    }
    private let writeLock = NSLock()

    /// True when everything `update` was told is on disk.
    public var isWritten: Bool { lock.withLock { !dirty } }

    /// The bytes are on the disk when this returns, not in a cache of the system's: `fsync`,
    /// and `F_FULLFSYNC` where the volume takes it (it asks the drive itself).
    private static func writeFile(_ data: Data, to url: URL) throws {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(descriptor) }
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < bytes.count {
                let written = write(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw CocoaError(.fileWriteUnknown)
                }
                offset += written
            }
        }
        #if canImport(Darwin)
        if fcntl(descriptor, F_FULLFSYNC) != 0 { guard fsync(descriptor) == 0 else { throw CocoaError(.fileWriteUnknown) } }
        #else
        guard fsync(descriptor) == 0 else { throw CocoaError(.fileWriteUnknown) }
        #endif
    }

    private static func syncDirectory(_ directory: URL) {
        let descriptor = open(directory.path, O_RDONLY)
        guard descriptor >= 0 else { return }
        fsync(descriptor)
        close(descriptor)
    }

    private static func writeDurably(_ data: Data, to url: URL, in directory: URL) throws {
        let temporary = url.appendingPathExtension("writing")
        try writeFile(data, to: temporary)
        guard rename(temporary.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        syncDirectory(directory)
    }
}

extension JSONEncoder {
    static var session: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

/// What a reading of kept state left out because it could not be read: counted by the types that read
/// leniently (a conversation, its parts), for whoever started the reading to say so.
final class ReadLosses: @unchecked Sendable {
    static let key = CodingUserInfoKey(rawValue: "org.duckdb.DuckDB.readLosses")!
    private let lock = NSLock()
    private var losses = 0
    var count: Int { lock.withLock { losses } }
    func note() { lock.withLock { losses += 1 } }
    /// The value, or `nil` and a loss noted when it is there and cannot be read.
    static func lenient<T>(_ decoder: Decoder, _ read: () throws -> T?) -> T? {
        do { return try read() } catch {
            (decoder.userInfo[key] as? ReadLosses)?.note()
            return nil
        }
    }
}

extension JSONDecoder {
    static var session: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
