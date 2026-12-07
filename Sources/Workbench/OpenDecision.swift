// File > Open…, a file from the Finder, a drop on the Dock icon, Open Recent: one way in for
// everything, and what happens is decided per item by what it IS, not by what it is called.
// A database file opens as a database (a window of its own); a file of SQL is a query tab;
// every other file and every folder is handed to the conversation, as if it had been dropped
// on it. Foundation only: the windows act on the plan (WorkbenchCoordinator).
import Foundation

public enum OpenedItem: Equatable, Sendable {
    /// A database file DuckDB opens as one: a window of its own.
    case database
    /// A file of SQL: a query tab with its text.
    case sql
    /// Any other file: data, an archive, something unknown. The conversation looks into it.
    case data
    case folder
    /// Nothing is there (a recent item that was moved away).
    case missing

    /// DuckDB's main header: a checksum of eight bytes, then these four
    /// (`MainHeader::MAGIC_BYTES` at `MAGIC_BYTE_OFFSET` in DuckDB's storage_info.hpp).
    static let duckdbMagic = Array("DUCK".utf8)
    static let duckdbMagicOffset = 8
    /// A SQLite file begins with these sixteen. DuckDB is handed such a file as it was before
    /// there was a decision (it opens it with its sqlite extension, or says why it cannot).
    static let sqliteMagic = Array("SQLite format 3".utf8) + [0]

    /// The first bytes of a database file?
    public static func isDatabase(head: Data) -> Bool {
        let bytes = [UInt8](head.prefix(16))
        if bytes.count >= duckdbMagicOffset + duckdbMagic.count,
           Array(bytes[duckdbMagicOffset..<duckdbMagicOffset + duckdbMagic.count]) == duckdbMagic { return true }
        return bytes == sqliteMagic
    }

    /// What is at `url`: by its first bytes (sixteen are read), then by its name.
    public static func kind(of url: URL) -> OpenedItem {
        let path = url.standardizedFileURL.path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return .missing }
        if isDirectory.boolValue { return .folder }
        let named = OpenedFile.kind(of: url)
        guard let handle = FileHandle(forReadingAtPath: path) else {
            // It cannot be read (permissions): its name decides, and opening it says why it fails.
            return named == .database ? .database : named == .sql ? .sql : .data
        }
        let head = (try? handle.read(upToCount: 16)) ?? Data()
        try? handle.close()
        if isDatabase(head: head) { return .database }
        // An empty file with a database's name is one: DuckDB makes its database in it.
        if head.isEmpty, named == .database { return .database }
        return named == .sql ? .sql : .data
    }
}

/// What is done with a choice of files and folders: each of them once, in the order chosen.
public struct OpenPlan: Equatable, Sendable {
    /// Open as databases, each in its window (one that is open already comes forward).
    public var databases: [URL] = []
    /// Files of SQL: query tabs.
    public var queries: [URL] = []
    /// Everything else, together: for the conversation, as if dropped on it.
    public var forAsk: [URL] = []
    public var missing: [URL] = []

    public init(_ urls: [URL], kind: (URL) -> OpenedItem = OpenedItem.kind(of:)) {
        var seen = Set<String>()
        for url in urls.map(\.standardizedFileURL) where seen.insert(url.path).inserted {
            switch kind(url) {
            case .database: databases.append(url)
            case .sql: queries.append(url)
            case .data, .folder: forAsk.append(url)
            case .missing: missing.append(url)
            }
        }
    }

    public var isEmpty: Bool { databases.isEmpty && queries.isEmpty && forAsk.isEmpty && missing.isEmpty }

    /// Where what is for the conversation goes, by what the window in front shows.
    public enum AskRoute: Equatable, Sendable {
        /// The conversation of that window: as if dropped on it.
        case conversation
        /// The window shows its SQL editor: a query tab per item, as the editor always did for a file it was asked to open.
        case queryTabs
        /// No database window, or one in the terminal's hands: a new window takes it.
        case newWindow
    }

    /// - Parameters:
    ///   - hasWindow: there is a database window to take it.
    ///   - inTerminal: that window is in Terminal mode (or on its way between modes).
    ///   - showsAsk: it shows the conversation.
    ///   - canAsk: a conversation is possible there (an assistant, a model that is ready).
    public static func askRoute(hasWindow: Bool, inTerminal: Bool, showsAsk: Bool, canAsk: Bool) -> AskRoute {
        guard hasWindow, !inTerminal else { return .newWindow }
        return showsAsk && canAsk ? .conversation : .queryTabs
    }

    /// The statement of a query tab for an item the conversation does not get: a file is read
    /// (`FROM '<path>'`), a folder is listed. The path goes in as a string literal, quotes doubled.
    public static func query(for url: URL, isFolder: Bool) -> String {
        guard isFolder else { return OpenedFile.query(for: url) }
        // (No pattern characters of the path itself may count: the listing is of the folder as it is named.)
        let escaped = url.path.replacingOccurrences(of: "[", with: "[[]").replacingOccurrences(of: "*", with: "[*]").replacingOccurrences(of: "?", with: "[?]")
        return "FROM glob('" + (escaped + "/*").replacingOccurrences(of: "'", with: "''") + "');"
    }
}

/// One line of what was opened recently, as the start page of a conversation shows it.
public struct RecentItem: Equatable, Sendable {
    public var path: String
    public var name: String
    public var kind: OpenedItem
    /// "DuckDB database · ~/data", "Folder · ~/Downloads", "Parquet · ~/data".
    public var detail: String

    public init(path: String, name: String, kind: OpenedItem, detail: String) {
        self.path = path
        self.name = name
        self.kind = kind
        self.detail = detail
    }
}

public extension RecentList {
    /// What is still there of `paths`, newest first, each with what it is and where.
    static func items(for paths: [String], homeDirectory: String = NSHomeDirectory(), limit: Int = RecentList.limit) -> [RecentItem] {
        var items: [RecentItem] = []
        for path in paths where items.count < limit {
            let url = URL(fileURLWithPath: path)
            let kind = OpenedItem.kind(of: url)
            guard kind != .missing else { continue }
            var folder = (path as NSString).deletingLastPathComponent
            if folder == homeDirectory || folder.hasPrefix(homeDirectory + "/") { folder = "~" + folder.dropFirst(homeDirectory.count) }
            let word: String
            switch kind {
            case .database: word = "Database"
            case .folder: word = "Folder"
            case .sql: word = "SQL"
            case .data, .missing:
                let named = AskFileFacts.kind(ofName: url.lastPathComponent).kind
                word = named == .csv ? "CSV" : named == .parquet ? "Parquet" : named == .json ? "JSON" : named == .excel ? "Excel" : named == .archive ? "Archive" : "File"
            }
            items.append(RecentItem(path: path, name: url.lastPathComponent, kind: kind, detail: "\(word) · \(folder)"))
        }
        return items
    }
}
