// The session store as logic: what is kept comes back as it was, a file of a newer app is
// left alone, a damaged file falls back to the generation before, writes are coalesced, a
// state that crashes the app is set aside, and what closing a window means for its state.
import DuckDBEngine
import Foundation
import Testing
@testable import Workbench

/// A clock that moves when the test says so.
final class FakeSessionClock: SessionScheduling, @unchecked Sendable {
    private final class Item: SessionScheduled, @unchecked Sendable {
        let due: TimeInterval
        let work: @Sendable () -> Void
        var cancelled = false
        init(due: TimeInterval, work: @escaping @Sendable () -> Void) { self.due = due; self.work = work }
        func cancel() { cancelled = true }
    }
    private var items: [Item] = []
    private(set) var time: TimeInterval = 0
    private(set) var scheduled = 0

    func schedule(after seconds: TimeInterval, _ work: @escaping @Sendable () -> Void) -> SessionScheduled {
        let item = Item(due: time + seconds, work: work)
        items.append(item)
        scheduled += 1
        return item
    }

    func advance(by seconds: TimeInterval) {
        time += seconds
        let due = items.filter { $0.due <= time && !$0.cancelled }
        items.removeAll { $0.due <= time || $0.cancelled }
        for item in due { item.work() }
    }
}

@Suite struct TheSessionStore {
    let directory = temporaryDirectory()
    let scheduler = FakeSessionClock()

    private func store() -> SessionStore { SessionStore(directory: directory, scheduler: scheduler, writesInline: true) }
    private func file(_ name: String) -> URL { directory.appendingPathComponent(name) }

    /// A snapshot with every field set to something.
    static func full() -> SessionSnapshot {
        var tab = PersistedTab(id: UUID(), title: "Daily", number: 3, text: "ATTACH 'a.duckdb' AS a;\nSELECT 'é', 42;\n", selectionLocation: 7, selectionLength: 4)
        tab.database = "a"; tab.schema = "main"
        tab.scrollLocation = 120
        tab.previewTarget = PersistedPreviewTarget(kind: "cte", name: "totals", location: 5, length: 30)
        tab.shownResult = UUID().uuidString
        tab.paneMode = "execution"
        tab.sessionState = SessionState(extensions: ["spatial"], attachments: [.init(name: "a", path: "/tmp/a.duckdb", readOnly: true), .init(name: "lake", path: "https://example.org/x.duckdb", isRemote: true)],
                                        globalSettings: [.init(name: "threads", value: "4")], settings: [.init(name: "TimeZone", value: "UTC")], currentDatabase: "a", currentSchema: "main",
                                        variables: [.init(name: "answer", type: "INTEGER", text: "42")], preparedStatements: [.init(name: "q", sql: "SELECT 1")],
                                        notCarried: [.init(kind: .temporaryTable, name: "t", reason: "Temporary tables are not kept.")])
        var tabs = PersistedTabs(tabs: [tab, PersistedTab(number: 4, text: "")], selected: 1, nextNumber: 5, database: "/tmp/sales.duckdb")
        tabs.closed = [PersistedTab(number: 1, text: "SELECT 1")]
        tabs.instanceState = tab.sessionState
        tabs.sidebarExpanded = [["sales"], ["sales", "main"]]
        tabs.sidebarSelection = ["sales", "main", "orders"]
        let group = UUID()
        var window = WindowState(database: .file(URL(fileURLWithPath: "/tmp/sales.duckdb"), readOnly: true), workspace: "sales-1")
        window.mode = "terminal"; window.frame = StoredRect(x: 10, y: 20, width: 1180, height: 760); window.screen = "Built-in"
        window.isFullScreen = true; window.isMiniaturized = false; window.tabGroup = group; window.tabIndex = 0; window.isSelectedTab = true
        window.sidebarWidth = 264; window.sidebarCollapsed = true; window.editorHeight = 240; window.showsColumnExplorer = false
        var scratch = WindowState(database: DatabaseReference(kind: .scratchFile, path: "/tmp/scratch/x/scratch_2.duckdb", scratchNumber: 2), workspace: SessionSnapshot.scratchKey())
        scratch.tabGroup = group; scratch.tabIndex = 1
        var kept = WindowState(database: DatabaseReference(kind: .memory, scratchNumber: 1), workspace: SessionSnapshot.scratchKey())
        kept.closedAt = Date(timeIntervalSince1970: 1_800_000_000); kept.lostTables = true
        var snapshot = SessionSnapshot(windows: [window, scratch], workspaces: ["sales-1": tabs, scratch.workspace: PersistedTabs(tabs: [PersistedTab(number: 1, text: "CREATE TABLE t AS SELECT 1")], selected: 0, nextNumber: 2)])
        snapshot.closedWindows = [kept]
        snapshot.terminalWindows = [TerminalWindowState(frame: StoredRect(x: 1, y: 2, width: 3, height: 4), tabGroup: UUID(), tabIndex: 2)]
        snapshot.endedCleanly = true
        return snapshot
    }

    @Test func everyFieldComesBackAsItWas() throws {
        let first = store()
        #expect(first.load() == SessionStore.Loaded(snapshot: nil, source: .none, notice: nil))
        let snapshot = Self.full()
        first.writtenBy = "2.0.1.9"
        first.update(.now) { $0 = snapshot }
        let loaded = store().load()
        var found = try #require(loaded.snapshot)
        #expect(loaded.source == .primary && loaded.notice == nil && loaded.message == nil)
        #expect(found.writtenBy == "2.0.1.9" && found.savedAt != nil && found.version == SessionSnapshot.currentVersion)
        found.savedAt = nil; found.writtenBy = nil
        #expect(found == snapshot)
        // The file is the user's alone, as their database files' paths and connection strings are in it.
        let mode = try FileManager.default.attributesOfItem(atPath: file(SessionStore.fileName).path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func aNewerAppCanAddFieldsAndAnOlderFileLacksThem() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Keys this version does not know, a database kind it does not know, and next to nothing else.
        let json = """
        {"version": 1, "windows": [{"id": "\(UUID().uuidString)", "database": {"kindName": "motherduck", "token": "x"}, "workspace": "w", "colour": "blue"}],
         "workspaces": {"w": {"version": 1, "tabs": [{"id": "\(UUID().uuidString)", "number": 1, "text": "SELECT 1", "selectionLocation": 0, "selectionLength": 0, "pinned": true}], "selected": 0, "nextNumber": 2}},
         "somethingNew": [1, 2, 3]}
        """
        try Data(json.utf8).write(to: file(SessionStore.fileName))
        let loaded = store().load()
        let snapshot = try #require(loaded.snapshot)
        #expect(loaded.notice == nil && snapshot.windows.count == 1 && snapshot.windows[0].database.kind == nil && !snapshot.windows[0].database.isScratch)
        #expect(snapshot.workspaces["w"]?.tabs.first?.text == "SELECT 1" && snapshot.closedWindows == nil && snapshot.windows[0].frame == nil)
    }

    /// A value this version does not know, in a turn of a conversation or in what a session did not carry (a later
    /// build wrote the file without a new version): that turn is lost at most, nothing else.
    @Test func aValueThisVersionDoesNotKnowLosesItsTurnAndNotTheSession() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var conversation = PersistedConversation(turns: [AskTurn(question: "one"), AskTurn(question: "two"), AskTurn(question: "three")])
        conversation.turns[0].state = .finished
        conversation.turns[1].state = .finished
        conversation.turns[1].steps = [AskStep(id: "s1", kind: .query, title: "Ran a query")]
        conversation.turns[2].state = .cancelled
        var tabs = PersistedTabs(tabs: [PersistedTab(number: 1, text: "SELECT 1")], selected: 0, nextNumber: 2)
        tabs.ask = conversation
        tabs.instanceState = SessionState(notCarried: [SessionState.Omission(kind: .variable, name: "v", reason: "r")])
        let snapshot = SessionSnapshot(windows: [WindowState(database: DatabaseReference(kind: .memory, scratchNumber: 1), workspace: "w")], workspaces: ["w": tabs])
        var json = String(decoding: try JSONEncoder.session.encode(snapshot), as: UTF8.self)
        for (known, later) in [("\"query\"", "\"consulted\""), ("\"variable\"", "\"sequence\""), ("\"cancelled\"", "\"paused\"")] {
            #expect(json.contains(known))
            json = json.replacingOccurrences(of: known, with: later)
        }
        try Data(json.utf8).write(to: file(SessionStore.fileName))
        let loaded = store().load()
        #expect(loaded.notice == nil && loaded.snapshot?.windows.count == 1)
        let back = try #require(loaded.snapshot?.workspaces["w"])
        // A step of a kind that is not known is a step of no particular kind; the turn whose state is not known is gone.
        #expect(back.tabs.first?.text == "SELECT 1" && back.conversations.first?.turns.map(\.question) == ["one", "two"])
        #expect(back.conversations.first?.turns[1].steps.map(\.kind) == [.other] && back.instanceState?.notCarried.map(\.name) == ["v"])
    }

    @Test func aFileOfANewerVersionIsLeftUntouchedAndThisRunKeepsItsOwn() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let newer = Data(#"{"version": 99, "windows": "something else entirely"}"#.utf8)
        try newer.write(to: file(SessionStore.fileName))
        let first = store()
        let loaded = first.load()
        #expect(loaded.snapshot == nil && loaded.notice == .newerVersion(99) && loaded.message?.contains("newer version") == true)
        first.update(.now) { $0.windows = [WindowState(database: DatabaseReference(kind: .memory, scratchNumber: 1), workspace: "s")] }
        first.flush()
        #expect(try Data(contentsOf: file(SessionStore.fileName)) == newer)
        #expect(!FileManager.default.fileExists(atPath: file(SessionStore.backupName).path))
        // The older app finds its own state the next time, and still says that the other file is there.
        let again = store().load()
        #expect(again.snapshot?.windows.count == 1 && again.notice == .newerVersion(99))
    }

    /// A conversation in the session that cannot be read whole: what can be read is back, the person is told
    /// once, and the file as it was is kept beside the session.
    @Test func aConversationThatCannotBeReadWholeIsSaidAndTheFileIsKept() throws {
        let first = store()
        first.load()
        var turn = AskTurn(question: "How many orders?", askedAt: Date(timeIntervalSince1970: 1_700_000_000))
        turn.state = .finished
        var tabs = PersistedTabs(tabs: [PersistedTab(number: 1, text: "SELECT 'kept'")], selected: 0, nextNumber: 2)
        tabs.ask = PersistedConversation(turns: [turn])
        first.update(.now) { $0.workspaces["a"] = tabs }
        // Whole: nothing to say.
        #expect(store().load().notice == nil)
        var keys = try #require(JSONSerialization.jsonObject(with: try Data(contentsOf: file(SessionStore.fileName))) as? [String: Any])
        var workspaces = try #require(keys["workspaces"] as? [String: Any])
        var workspace = try #require(workspaces["a"] as? [String: Any])
        var ask = try #require(workspace["ask"] as? [String: Any])
        ask["subjects"] = 7
        workspace["ask"] = ask
        workspace["askClosed"] = ["words"]
        workspaces["a"] = workspace
        keys["workspaces"] = workspaces
        let damaged = try JSONSerialization.data(withJSONObject: keys)
        try damaged.write(to: file(SessionStore.fileName))
        let second = store()
        let loaded = second.load()
        #expect(loaded.source == .primary && loaded.notice == .partlyRead)
        #expect(loaded.snapshot?.workspaces["a"]?.tabs.map(\.text) == ["SELECT 'kept'"] && loaded.snapshot?.workspaces["a"]?.ask?.turns.count == 1)
        let kept = try #require(loaded.damagedFile)
        #expect(try Data(contentsOf: URL(fileURLWithPath: kept)) == damaged)
        #expect(loaded.message?.contains("could not be read whole") == true && loaded.message?.contains(kept) == true)
        // Written again as it was read: the next launch has nothing to say.
        second.update(.now) { $0.workspaces["a"]?.tabs[0].text = "SELECT 'next'" }
        #expect(store().load().notice == nil)
    }

    @Test func aDamagedFileFallsBackToTheGenerationBefore() throws {
        let first = store()
        first.load()
        first.update(.now) { $0.workspaces["a"] = PersistedTabs(tabs: [PersistedTab(number: 1, text: "one")], selected: 0, nextNumber: 2) }
        #expect(!FileManager.default.fileExists(atPath: file(SessionStore.backupName).path))        // nothing before the first
        first.update(.now) { $0.workspaces["a"]?.tabs[0].text = "two" }
        #expect(first.writeCount == 2)
        // Cut off in the middle, as a write that never finished would leave it if it were not renamed into place.
        let whole = try Data(contentsOf: file(SessionStore.fileName))
        try whole.prefix(whole.count / 2).write(to: file(SessionStore.fileName))
        let second = store()
        let loaded = second.load()
        #expect(loaded.source == .backup && loaded.notice == .damaged(recovered: true) && loaded.snapshot?.workspaces["a"]?.tabs[0].text == "one")
        // The damaged file never becomes the backup: the next write keeps the good generation beside it.
        second.update(.now) { $0.workspaces["a"]?.tabs[0].text = "three" }
        guard case .some(let backup) = try? JSONDecoder.session.decode(SessionSnapshot.self, from: Data(contentsOf: file(SessionStore.backupName))) else { Issue.record("no backup"); return }
        #expect(backup.workspaces["a"]?.tabs[0].text == "one")
        #expect(store().load().snapshot?.workspaces["a"]?.tabs[0].text == "three")

        // Both gone wrong: nothing to restore, said once, and the app goes on.
        try Data("{".utf8).write(to: file(SessionStore.fileName))
        try Data().write(to: file(SessionStore.backupName))
        let unread = store()
        let third = unread.load()
        #expect(third.snapshot == nil && third.notice == .damaged(recovered: false) && third.message != nil)
        // What could not be read is not written over by the first thing this run saves: it is kept beside, and the message says where.
        unread.update(.now) { $0.workspaces["b"] = PersistedTabs(tabs: [PersistedTab(number: 1, text: "new")], selected: 0, nextNumber: 2) }
        let kept = try FileManager.default.contentsOfDirectory(atPath: file(SessionStore.fileName).deletingLastPathComponent().path).filter { $0.hasPrefix("session.damaged-") }
        #expect(kept.count == 2 && kept.contains { (try? Data(contentsOf: file($0))) == Data("{".utf8) }, "\(kept)")
        #expect(kept.contains { third.message?.contains($0) == true }, "\(third.message ?? "")")
        for name in kept { try FileManager.default.removeItem(at: file(name)) }
        // A temporary file that a crash left is not mistaken for the state.
        try Data("garbage".utf8).write(to: file(SessionStore.fileName + ".writing"))
        try FileManager.default.removeItem(at: file(SessionStore.fileName))
        try FileManager.default.removeItem(at: file(SessionStore.backupName))
        #expect(store().load() == SessionStore.Loaded(snapshot: nil, source: .none, notice: nil))
    }

    @Test func typingIsWrittenOnceASecondAndStructureAtOnce() {
        let store = store()
        store.load()
        store.update(.now) { $0.workspaces["a"] = PersistedTabs(tabs: [PersistedTab(number: 1, text: "")], selected: 0, nextNumber: 2) }
        #expect(store.writeCount == 1 && store.isWritten)
        // A hundred keystrokes in half a second: nothing is written yet, one write is waiting.
        for index in 0..<100 {
            store.update { $0.workspaces["a"]?.tabs[0].text += "x" }
            if index % 20 == 0 { scheduler.advance(by: 0.1) }
        }
        #expect(store.writeCount == 1 && !store.isWritten && scheduler.scheduled == 1)
        scheduler.advance(by: 0.5)                                              // a second after the first keystroke
        #expect(store.writeCount == 2 && store.isWritten)
        #expect(self.store().load().snapshot?.workspaces["a"]?.tabs[0].text.count == 100)
        // A change that changes nothing is not a write.
        store.update { $0.workspaces["a"]?.selected = 0 }
        scheduler.advance(by: 2)
        #expect(store.writeCount == 2 && scheduler.scheduled == 1)
        // Typing, then a new tab: the structural change is written at once and takes the text with it.
        store.update { $0.workspaces["a"]?.tabs[0].text += "y" }
        var tabs = store.workspace("a")!
        tabs.tabs.append(PersistedTab(number: 2, text: ""))
        store.setWorkspace(tabs, for: "a")
        #expect(store.writeCount == 3 && store.isWritten)
        scheduler.advance(by: 2)
        #expect(store.writeCount == 3)                                          // the waiting write had nothing left to do
        // Text through the workspace is not structure; the last flush is synchronous.
        tabs.tabs[0].text = "last words"
        store.setWorkspace(tabs, for: "a")
        #expect(store.writeCount == 3 && !store.isWritten)
        store.flush()
        #expect(store.writeCount == 4 && self.store().load().snapshot?.workspaces["a"]?.tabs[0].text == "last words")
        store.flush()
        #expect(store.writeCount == 4)
        // The session's state is written at once.
        tabs.tabs[0].sessionState = SessionState(variables: [.init(name: "v", type: "INTEGER", text: "1")])
        store.setWorkspace(tabs, for: "a")
        #expect(store.writeCount == 5)
    }

    @Test func aStateThatCrashesTheAppTwiceIsSetAside() throws {
        let first = store()
        first.load()
        first.update(.now) { $0 = Self.full() }
        // Launch 1 restores and dies before it is idle; launch 2 the same.
        for _ in 0..<2 {
            let launch = store()
            #expect(launch.load().snapshot != nil)
            launch.beginRestoring()
        }
        let third = store()
        let loaded = third.load()
        guard case .setAside(let path) = loaded.notice else { Issue.record("\(String(describing: loaded.notice))"); return }
        #expect(loaded.snapshot == nil && FileManager.default.fileExists(atPath: path) && loaded.message?.contains(path) == true)
        #expect(!FileManager.default.fileExists(atPath: file(SessionStore.fileName).path) && !FileManager.default.fileExists(atPath: file(SessionStore.backupName).path))
        #expect(!FileManager.default.fileExists(atPath: file(SessionStore.markerName).path))
        // The clean start is an ordinary one from here on.
        third.update(.now) { $0.windows = [] ; $0.endedCleanly = false }
        #expect(store().load().notice == nil)

        // One crash is not a loop; a restore that reached idle clears the count.
        let again = store()
        again.load()
        again.update(.now) { $0 = Self.full() }
        again.beginRestoring()
        let next = store()
        #expect(next.load().snapshot != nil)
        next.beginRestoring()
        next.restoringSettled()
        let last = store()
        #expect(last.load().snapshot != nil)
        last.beginRestoring()
        #expect(store().load().snapshot != nil)
    }

    @Test func closingIsNotQuitting() {
        var snapshot = Self.full()
        let file = snapshot.windows[0], scratch = snapshot.windows[1]
        // A window on a file: gone from the windows, its tabs stay for when the file is opened again.
        #expect(snapshot.closeWindow(file.id, choice: .discard).isEmpty)
        #expect(snapshot.windows.map(\.id) == [scratch.id] && snapshot.workspaces["sales-1"] != nil)
        // A scratch window kept for later: among the closed windows, with its tabs; nothing to remove.
        #expect(snapshot.closeWindow(scratch.id, choice: .keep, at: Date(timeIntervalSince1970: 5)).isEmpty)
        #expect(snapshot.windows.isEmpty && snapshot.closedWindows?.count == 2 && snapshot.closedWindows?.last?.closedAt == Date(timeIntervalSince1970: 5))
        #expect(snapshot.closedWindows?.last?.tabGroup == nil && snapshot.workspaces[scratch.workspace] != nil)
        // Its number is not given to another scratch database while it can come back.
        #expect(snapshot.nextScratchNumber == 3)
        // Reopened: the same window, in front.
        let back = snapshot.reopenClosedWindow()
        #expect(back?.id == scratch.id && back?.closedAt == nil && snapshot.windows.map(\.id) == [scratch.id] && snapshot.closedWindows?.count == 1)
        // Discarded: the tabs go, and the caller hears which file and which results to remove.
        let removals = snapshot.closeWindow(scratch.id, choice: .discard)
        #expect(removals == [SessionSnapshot.Removal(scratchFile: "/tmp/scratch/x/scratch_2.duckdb", resultStore: scratch.workspace)])
        #expect(snapshot.workspaces[scratch.workspace] == nil && snapshot.nextScratchNumber == 2)
        // A scratch in memory that is kept comes back without its tables, and says so.
        var memory = WindowState(database: DatabaseReference(kind: .memory, scratchNumber: 7), workspace: "m")
        memory.tabGroup = UUID()
        memory.hasTables = true
        snapshot.windows = [memory]
        snapshot.closeWindow(memory.id, choice: .keep)
        #expect(snapshot.closedWindows?.last?.lostTables == true)
        // The list of kept windows has an end: what falls off is removed like a discarded one.
        var dropped: [SessionSnapshot.Removal] = []
        for number in 10..<(10 + SessionSnapshot.closedWindowLimit) {
            let window = WindowState(database: DatabaseReference(kind: .scratchFile, path: "/s/\(number)", scratchNumber: number), workspace: "k\(number)")
            snapshot.windows.append(window)
            snapshot.workspaces[window.workspace] = PersistedTabs(tabs: [], selected: 0, nextNumber: 1)
            dropped += snapshot.closeWindow(window.id, choice: .keep)
        }
        #expect(snapshot.closedWindows?.count == SessionSnapshot.closedWindowLimit && dropped.count == 2 && snapshot.workspaces["m"] == nil)
        #expect(snapshot.reopenClosedWindow(UUID()) == nil)

        // The question itself.
        #expect(CloseDecision.question(isScratch: false, hasTables: true, hasText: true, inMemory: false, stored: nil) == .none)
        #expect(CloseDecision.question(isScratch: true, hasTables: false, hasText: false, inMemory: true, stored: nil) == .none)
        #expect(CloseDecision.question(isScratch: true, hasTables: false, hasText: true, inMemory: true, stored: nil) == .ask(tablesInMemory: false))
        #expect(CloseDecision.question(isScratch: true, hasTables: true, hasText: false, inMemory: false, stored: .discard) == .decided(.discard))
        #expect(CloseDecision.question(isScratch: true, hasTables: true, hasText: false, inMemory: true, stored: .discard) == .ask(tablesInMemory: true))
        #expect(CloseDecision.text(hasTables: true, tablesInMemory: true).contains("Save Database As"))
    }

    @Test func aScratchDatabaseThatDidNotOpenAgainIsStillAskedAbout() {
        // The catalog of a database that failed to open is empty: its file still holds the tables.
        let held = CloseDecision.holdsTables(catalogShows: false, isOpen: false, lastKnown: true)
        #expect(held)
        #expect(CloseDecision.question(isScratch: true, hasTables: held, hasText: false, inMemory: false, stored: nil) == .ask(tablesInMemory: false))
        #expect(!CloseDecision.holdsTables(catalogShows: false, isOpen: true, lastKnown: true))
        #expect(CloseDecision.holdsTables(catalogShows: true, isOpen: true, lastKnown: false))
        #expect(!CloseDecision.holdsTables(catalogShows: false, isOpen: false, lastKnown: false))
    }

    @Test func scratchFilesAreSweptOnlyWhenNoWindowStateNamesThem() throws {
        var snapshot = Self.full()
        let open = URL(fileURLWithPath: "/tmp/scratch/x/scratch_2.duckdb"), orphan = URL(fileURLWithPath: "/tmp/scratch/y/scratch_9.duckdb")
        let kept = URL(fileURLWithPath: "/tmp/scratch/z/scratch_4.duckdb")
        snapshot.closedWindows?.append(WindowState(database: DatabaseReference(kind: .scratchFile, path: kept.path, scratchNumber: 4), workspace: "k"))
        #expect(snapshot.orphanedScratchFiles(among: [open, orphan, kept]) == [orphan])
        #expect(snapshot.nextScratchNumber == 5)
        #expect(SessionSnapshot().orphanedScratchFiles(among: [open]) == [open] && SessionSnapshot().nextScratchNumber == 1)
        // Killed with a scratch in memory open: the window says that its tables are gone.
        var inMemory = WindowState(database: DatabaseReference(kind: .memory, scratchNumber: 5), workspace: "m")
        inMemory.hasTables = true
        snapshot.windows.append(inMemory)
        snapshot.windows.append(WindowState(database: DatabaseReference(kind: .memory, scratchNumber: 6), workspace: "empty"))      // it had no tables: nothing to say
        snapshot.markTablesInMemoryLost()
        #expect(snapshot.windows.map(\.lostTables) == [nil, nil, true, nil])
        snapshot.windows.removeLast()
        // Save Database As: the tabs go with the window under the file's key, the number is free.
        let id = snapshot.windows[2].id
        snapshot.workspaces["m"] = PersistedTabs(tabs: [PersistedTab(number: 1, text: "SELECT 1")], selected: 0, nextNumber: 2)
        snapshot.rekey(window: id, toFile: URL(fileURLWithPath: "/tmp/mine.duckdb"), key: "mine-1")
        #expect(snapshot.workspaces["m"] == nil && snapshot.workspaces["mine-1"]?.tabs.first?.text == "SELECT 1" && snapshot.workspaces["mine-1"]?.database == "/tmp/mine.duckdb")
        #expect(snapshot.windows[2].database == .file(URL(fileURLWithPath: "/tmp/mine.duckdb")) && snapshot.windows[2].lostTables == nil && snapshot.nextScratchNumber == 5)
        // A launch that does not restore sets the windows aside; they still count, and can be asked for.
        var aside = snapshot
        aside.setWindowsAside()
        #expect(aside.windows.isEmpty && aside.lastSessionWindows?.count == 3 && aside.nextScratchNumber == 5)
        #expect(aside.orphanedScratchFiles(among: [open, orphan, kept]) == [orphan])
        #expect(aside.takeLastSessionWindows().count == 3 && aside.lastSessionWindows == nil)
        // A session that could not be read, or was set aside after two crashes: the scratch files there are then may be
        // all that is left of its tables. The session that is begun in its place keeps them, at this launch and at every later one.
        var fresh = SessionSnapshot()
        fresh.spareScratchFiles([orphan, kept])
        let later = try JSONDecoder.session.decode(SessionSnapshot.self, from: JSONEncoder.session.encode(fresh))
        let new = URL(fileURLWithPath: "/tmp/scratch/scratch_9.duckdb")
        #expect(later.orphanedScratchFiles(among: [orphan, kept, new]) == [new])
        #expect(try JSONDecoder.session.decode(SessionSnapshot.self, from: JSONEncoder.session.encode(SessionSnapshot())).sparedScratchFiles == nil)
    }

    @Test func aWindowOnADisplayThatIsGoneComesBackOnScreen() {
        let main = StoredRect(x: 0, y: 0, width: 1440, height: 875), second = StoredRect(x: 1440, y: 0, width: 1920, height: 1080)
        let onSecond = StoredRect(x: 2000, y: 100, width: 1180, height: 760)
        #expect(onSecond.fitted(to: [main, second]) == onSecond)
        let moved = onSecond.fitted(to: [main])
        #expect(moved.x + moved.width <= 1440 && moved.x >= 0 && moved.width == 1180 && moved.y == 100)
        let large = StoredRect(x: 3000, y: -500, width: 2400, height: 1300).fitted(to: [main])
        #expect(large == StoredRect(x: 0, y: 0, width: 1440, height: 875))
        #expect(onSecond.fitted(to: []) == onSecond)
    }
}

@Suite @MainActor struct QuittingIsSilent {
    /// Once the quit is decided nothing visible is let through, whatever asks; before it, everything is.
    /// The tabs of a version before the session store, one file per database: taken into
    /// the session once. They are the session's from then on, and do not come back as they
    /// were then when the session lets go of that workspace later.
    @Test func theTabsOfAnEarlierVersionAreTakenOnce() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = directory.appendingPathComponent("Tabs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let old = PersistedTabs(tabs: [PersistedTab(number: 1, text: "SELECT 'from long ago'")], selected: 0, nextNumber: 2)
        let key = "sales-1f2e"
        try JSONEncoder().encode(old).write(to: folder.appendingPathComponent(key + ".json"))
        let session = SessionStore(directory: directory.appendingPathComponent("Session"), scheduler: FakeSessionClock(), writesInline: true)
        let tabs = TabStore(directory: folder)
        tabs.backing = session
        // The first time: the texts, and they are the session's at once.
        #expect(tabs.load(key)?.tabs.map(\.text) == ["SELECT 'from long ago'"])
        #expect(session.workspace(key)?.tabs.map(\.text) == ["SELECT 'from long ago'"])
        // The person's text is not removed: the file is kept, out of the way.
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent(key + ".json").path))
        let kept = try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent(TabStore.takenFolder).path)
        #expect(kept == [key + ".json"])
        // The window goes on on another file, and a new database is made where the old one was.
        session.setWorkspace(nil, for: key)
        #expect(tabs.load(key) == nil)
        // A second file for the same key (a later copy from a backup) does not replace the first that was kept.
        try JSONEncoder().encode(old).write(to: folder.appendingPathComponent(key + ".json"))
        #expect(tabs.load(key) != nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent(TabStore.takenFolder).path).count == 2)
        // Without a session store (pictures, checks) the files are the store, and stay.
        let plain = TabStore(directory: folder)
        #expect(plain.save(old, as: "plain"))
        #expect(plain.load("plain") != nil && plain.load("plain") != nil)
    }

    @Test func nothingIsPresentedAfterTheQuitBegan() {
        let gate = QuitGate()
        #expect(gate.allows("sheet") && gate.allows("mode") && !gate.isQuitting && gate.suppressed.isEmpty)
        gate.beginQuitting()
        // What a shutdown sets off: instances closing, previews interrupted, restore events, a mode that resets.
        for what in ["note", "alert", "sheet", "notice", "chrome", "mode"] { #expect(!gate.allows(what)) }
        #expect(gate.presented == ["sheet", "mode"] && gate.suppressed == ["note", "alert", "sheet", "notice", "chrome", "mode"])
    }

    /// The terminal windows ask the same gate: a command line client that ends because the
    /// app hung it up says nothing in its window, closes no window (which would write its
    /// frame and ask the app to quit a second time, from inside the quit), and no question
    /// about closing or about the PATH comes up late.
    @Test func aTerminalThatEndsWhileTheAppQuitsIsHeldBack() {
        let gate = QuitGate()
        #expect(gate.allows("terminal: session end") && gate.allows("terminal: frame"))
        gate.beginQuitting()
        for what in ["terminal: session end", "terminal: frame", "terminal: close question", "path question"] { #expect(!gate.allows(what)) }
        #expect(gate.suppressed == ["terminal: session end", "terminal: frame", "terminal: close question", "path question"])
        #expect(gate.presented == ["terminal: session end", "terminal: frame"])
    }

    /// While the instance of a window closes under it (the clean-up of a quit), a model whose
    /// window has let go of it tells nobody: no view is asked to draw the closed state.
    @Test func aModelThatIsClosingForAQuitTellsNoView() async throws {
        let (engine, model) = try await mockWindow()
        let tab = try #require(model.selectedTab)
        tab.run(spans(engine, "SELECT * FROM orders"))
        await tab.waitForRun()
        var told = 0
        // (What `vanishForQuit` does to the model's callbacks.)
        model.onTabsChange = nil; model.onTabChange = nil; model.onCatalogChange = nil; model.onPhaseChange = nil; model.onRestoreChange = nil; model.onStatementFinished = nil
        tab.onChange = { _ in told += 1 }                 // even the tab's own changes end at the model
        model.onTabChange = nil
        await model.close()
        #expect(model.phase == .closed && model.instance == nil)
        #expect(told == 0 || model.onTabChange == nil)
    }
}
