// The texts of a window's query tabs, kept across launches: one small JSON file per database
// under Application Support, named after the database file. The rule is that text is never
// lost: it is written shortly after every change, and when a tab, a window or the app closes.
import DuckDBEngine
import Foundation

public struct PersistedTab: Codable, Equatable, Sendable {
    public var id: UUID
    /// The name the person gave the tab; `nil` for "Query <number>".
    public var title: String?
    public var number: Int
    public var text: String
    /// The selection, in UTF-16 code units.
    public var selectionLocation: Int
    public var selectionLength: Int
    /// The database and schema the tab's session used, when not those the window opens with.
    public var database: String?
    public var schema: String?
    /// The first character that was on screen in the editor (UTF-16): how versions before
    /// `scroll` kept the scroll position. Read, not written any more.
    public var scrollLocation: Int?
    /// How far the editor was scrolled, in lines and characters (`QueryEditing.scrollPosition`); `nil` at the top.
    public var scroll: EditorScrollPosition?
    /// The part of a statement that was chosen for the live preview (`PersistedPreviewTarget`).
    public var previewTarget: PersistedPreviewTarget?
    /// The kept result the pane showed (`ResultEntry.persistentID`); `nil`: the live preview or the last run.
    public var shownResult: String?
    /// "execution" when the pane showed the Execution side; `nil` for Results.
    public var paneMode: String?
    /// The tab had a results area under its editor (`ResultsAreaVisibility`); `nil` in a file
    /// from before a tab could be without one.
    public var hasResultsArea: Bool?
    /// The order of the live preview's rows (`QueryTabModel.previewView`). That of a kept
    /// result is with the result, in the result store.
    public var previewView: PersistedResultView?
    /// What the tab's session had set up (settings, variables, the database in use, prepared
    /// statements; and the instance's attachments as of its capture), from `Session.captureState()`.
    public var sessionState: SessionState?
    /// The cards of runs that left no rows (an error, "42 rows changed"), newest first; `nil` when there are none.
    public var cards: [PersistedCard]?

    public init(id: UUID = UUID(), title: String? = nil, number: Int, text: String, selectionLocation: Int = 0, selectionLength: Int = 0) {
        self.id = id
        self.title = title
        self.number = number
        self.text = text
        self.selectionLocation = selectionLocation
        self.selectionLength = selectionLength
    }
}

/// The part of a statement the live preview was of: its kind and name, and where it was.
public struct PersistedPreviewTarget: Codable, Equatable, Sendable {
    public var kind: String
    public var name: String?
    public var location: Int
    public var length: Int
    /// `StatementSpan.index` of the statement it was (part of); `nil` in a file from before it was kept.
    public var statementIndex: Int?
    public init(kind: String, name: String? = nil, location: Int, length: Int, statementIndex: Int? = nil) {
        self.kind = kind; self.name = name; self.location = location; self.length = length; self.statementIndex = statementIndex
    }

    /// What the editor reported (`QueryEditorDelegate.previewTargetDidChange`), to be kept.
    public init(_ target: PreviewTargetInfo) {
        self.init(kind: target.kind.rawValue, name: target.name, location: target.range.location, length: target.range.length, statementIndex: target.statementIndex)
    }

    /// The same as what the editor takes back (`QueryEditing.selectPreviewTarget`); `nil` for
    /// a kind this version does not know.
    /// - Parameter statementAt: the index of the statement at an offset of the text, for a
    ///   state that was kept without one.
    public func info(statementAt: (Int) -> Int?) -> PreviewTargetInfo? {
        guard let kind = PreviewTargetInfo.Kind(rawValue: kind), location >= 0, length >= 0 else { return nil }
        guard let index = statementIndex ?? statementAt(location) else { return nil }
        return PreviewTargetInfo(kind: kind, name: name, range: NSRange(location: location, length: length), statementIndex: index)
    }
}

public struct PersistedTabs: Codable, Equatable, Sendable {
    public var version = 1
    public var tabs: [PersistedTab]
    public var selected: Int
    /// The number the next untitled tab gets.
    public var nextNumber: Int
    /// The file the tabs belong to, for whoever reads the JSON; `nil` for a scratch window.
    public var database: String?
    /// Tabs that were closed in the window, newest last: a closed tab's text can be brought back.
    public var closed: [PersistedTab]?
    /// The databases that were attached to the window's instance (`PersistedAttachment`).
    public var attachments: [PersistedAttachment]?
    /// The instance's part of the newest state any tab captured (attached databases, loaded
    /// extensions, settings of the whole instance): what `Instance.restore` gets.
    public var instanceState: SessionState?
    /// The sidebar: the rows that were open (as paths of names) and the selected one.
    public var sidebarExpanded: [[String]]?
    public var sidebarSelection: [String]?
    /// The sidebar has opened the database of the files' views by itself once (`FileViewsReveal`); `nil` when it has not.
    public var sidebarFilesOpened: Bool?
    /// The window's conversation with the assistant (Ask/AskTurn.swift); `nil` when there is none.
    /// With several conversations (below) it is the selected one: what a build that knows one shows.
    public var ask: PersistedConversation?
    /// The window's conversations in the order of their tabs, when there are several, and the
    /// selected one. A state without them (every build before the tabs, and one conversation
    /// today) is one conversation: `ask`.
    public var askTabs: [PersistedConversation]?
    public var askSelected: Int?
    /// Conversations whose tabs were closed, newest last (without their rows).
    public var askClosed: [PersistedConversation]?

    /// The conversations as tabs, whichever way they were written.
    public var conversations: [PersistedConversation] {
        if let askTabs, !askTabs.isEmpty { return askTabs }
        return ask.map { [$0] } ?? []
    }

    /// What of the conversations is structure (written at once): which there are, in which
    /// order, which is in front, and the state of every turn.
    var askStructure: [String] {
        conversations.map { $0.id.uuidString + ":" + $0.turns.map(\.state.rawValue).joined(separator: ",") } + ["\(askSelected ?? 0)", "\(askClosed?.count ?? 0)"]
    }

    public init(tabs: [PersistedTab], selected: Int, nextNumber: Int, database: String? = nil) {
        self.tabs = tabs
        self.selected = selected
        self.nextNumber = nextNumber
        self.database = database
    }

    /// The conversations are read for what of them can be read: one that was kept damaged is left out (or read
    /// without what is damaged in it) and does not take the query tabs beside it with it.
    public init(from decoder: Decoder) throws {
        struct Readable: Decodable {
            var conversation: PersistedConversation?
            init(from decoder: Decoder) throws { conversation = ReadLosses.lenient(decoder) { try PersistedConversation(from: decoder) } }
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decodeIfPresent(Int.self, forKey: .version) ?? 1
        tabs = try values.decode([PersistedTab].self, forKey: .tabs)
        selected = try values.decode(Int.self, forKey: .selected)
        nextNumber = try values.decode(Int.self, forKey: .nextNumber)
        database = try values.decodeIfPresent(String.self, forKey: .database)
        closed = try values.decodeIfPresent([PersistedTab].self, forKey: .closed)
        attachments = try values.decodeIfPresent([PersistedAttachment].self, forKey: .attachments)
        instanceState = try values.decodeIfPresent(SessionState.self, forKey: .instanceState)
        sidebarExpanded = try values.decodeIfPresent([[String]].self, forKey: .sidebarExpanded)
        sidebarSelection = try values.decodeIfPresent([String].self, forKey: .sidebarSelection)
        sidebarFilesOpened = try? values.decodeIfPresent(Bool.self, forKey: .sidebarFilesOpened)
        ask = ReadLosses.lenient(decoder) { try values.decodeIfPresent(Readable.self, forKey: .ask) }?.conversation
        askTabs = ReadLosses.lenient(decoder) { try values.decodeIfPresent([Readable].self, forKey: .askTabs) }?.compactMap(\.conversation)
        askSelected = ReadLosses.lenient(decoder) { try values.decodeIfPresent(Int.self, forKey: .askSelected) }
        askClosed = ReadLosses.lenient(decoder) { try values.decodeIfPresent([Readable].self, forKey: .askClosed) }?.compactMap(\.conversation)
        if let count = askTabs?.count, let chosen = askSelected, !(0..<max(count, 1)).contains(chosen) { askSelected = 0 }
    }
}

public final class TabStore: @unchecked Sendable {
    public let directory: URL
    private let lock = NSLock()
    /// Where the workspaces really are, when they are part of the session store
    /// (`SessionStore`): `load` asks it first and falls back to the files of earlier versions
    /// in `directory`; `save` goes there only.
    public var backing: WorkspaceBacking?
    /// The scratch slots that windows of this run have taken.
    private var claimedScratch: Set<Int> = []

    /// `~/Library/Application Support/DuckDB/Tabs` in the app.
    public init(directory: URL) {
        self.directory = directory
    }

    public static func standardDirectory(home: String) -> URL {
        URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent("Library/Application Support/DuckDB/Tabs", isDirectory: true)
    }

    /// The name of the file that holds a database's tabs: the database's own name, so that the
    /// folder can be read, and a hash of its whole path, so that two files of one name in
    /// different folders do not share their tabs. Symbolic links are resolved.
    public static func key(forFile file: URL) -> String {
        let path = file.resolvingSymlinksInPath().standardizedFileURL.path
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325          // FNV-1a: stable across runs, unlike Hasher
        for byte in path.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let name = file.deletingPathExtension().lastPathComponent.map { character -> Character in
            character.isLetter || character.isNumber || character == "-" || character == "_" ? character : "_"
        }
        return String(String(name).prefix(40)) + "-" + String(hash, radix: 16)
    }

    /// The first in-memory window's tabs are "scratch", the second's "scratch-2", and so on.
    public static func key(forScratch slot: Int) -> String {
        slot <= 1 ? "scratch" : "scratch-\(slot)"
    }

    /// A window on a database in memory takes the lowest scratch slot that no open window has:
    /// its tabs are those the last window in that slot left.
    public func claimScratchSlot() -> Int {
        lock.withLock {
            var slot = 1
            while claimedScratch.contains(slot) { slot += 1 }
            claimedScratch.insert(slot)
            return slot
        }
    }

    public func releaseScratchSlot(_ slot: Int) {
        lock.withLock { _ = claimedScratch.remove(slot) }
    }

    private func url(_ key: String) -> URL {
        directory.appendingPathComponent(key + ".json")
    }

    /// Where the files of earlier versions go once their tabs are the session's.
    static let takenFolder = "Taken"

    public func load(_ key: String) -> PersistedTabs? {
        guard let backing else { return legacy(key) }
        if let found = backing.workspace(key) { return found }
        // The first time since a version before the session store: its tabs are the session's
        // from here on. The file is not read a second time, or what it holds would come back
        // as it was then whenever the session lets go of this workspace.
        guard let old = legacy(key) else { return nil }
        backing.setWorkspace(old, for: key)
        setAside(key)
        return old
    }

    /// The file of an earlier version for this key is moved out of the way, into a folder
    /// beside it. Nothing is removed: it holds texts of the person's.
    public func setAside(_ key: String) {
        let file = url(key)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        let folder = directory.appendingPathComponent(Self.takenFolder, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var target = folder.appendingPathComponent(key + ".json")
        var number = 2
        while FileManager.default.fileExists(atPath: target.path) {
            target = folder.appendingPathComponent("\(key) \(number).json")
            number += 1
        }
        do { try FileManager.default.moveItem(at: file, to: target) } catch {
            NSLog("DuckDB: could not set aside %@: %@", file.path, error.localizedDescription)
        }
    }

    /// What a version before the session store wrote for this key (one file per database), if anything.
    public func legacy(_ key: String) -> PersistedTabs? {
        guard let data = try? Data(contentsOf: url(key)) else { return nil }
        return try? JSONDecoder().decode(PersistedTabs.self, from: data)
    }

    /// Writes the file in one step (a crash in the middle leaves the old one).
    @discardableResult
    public func save(_ tabs: PersistedTabs, as key: String) -> Bool {
        if let backing { backing.setWorkspace(tabs, for: key); return true }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(tabs).write(to: url(key), options: .atomic)
            return true
        } catch {
            NSLog("DuckDB: could not save the query tabs to %@: %@", url(key).path, error.localizedDescription)
            return false
        }
    }
}

/// Something that keeps workspaces by key (the session store).
public protocol WorkspaceBacking: AnyObject, Sendable {
    func workspace(_ key: String) -> PersistedTabs?
    func setWorkspace(_ tabs: PersistedTabs?, for key: String)
}
