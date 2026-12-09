// File > Open…, a file from the Finder, a drop on the Dock icon, Open Recent: one way in for
// everything, and what happens is decided per item by what it IS, not by what it is called.
// A database file opens as a database (a window of its own); a file of SQL is a query tab;
// every other file and every folder is handed to the conversation, as if it had been dropped
// on it. Foundation only: the windows act on the plan (WorkbenchCoordinator).
import DuckDBEngine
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
        // (A named pipe, a device: never opened, which would wait for ever. It is no database and no script.)
        guard AskFileFacts.isRegularFile(path) else { return .data }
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

    /// Whether the window turns to its SQL editor for the files of SQL of a selection. Not
    /// when the conversation has just taken the other files of the same selection: the tabs
    /// are made, and the window goes on showing what it was given.
    public static func queriesShowTheEditor(conversationTookFiles: Bool) -> Bool { !conversationTookFiles }

    /// A database that is asked for and is open already comes forward as it is. Asked for
    /// read-only (the box in the Open panel) while its window may write, that is not what was
    /// asked for: the window says so. Nil when there is nothing to say (also when it is
    /// read-only and was asked for plainly: a double click in the Finder asks for nothing).
    public static func noteForOpenDatabase(name: String, askedReadOnly: Bool, isReadOnly: Bool) -> String? {
        guard askedReadOnly, !isReadOnly else { return nil }
        return "“\(name)” is already open in this window, and not read-only. To open it read-only, close the window and open the file again."
    }

    /// What the window that comes forward says when a file was asked for that it has already, but not as the
    /// database it is named after: attached to it, or its own database under another of the file's names.
    public static func noteForFileHeld(name: String, windowFile: URL?, asked: URL) -> String {
        func identity(_ url: URL?) -> [NSNumber]? {
            guard let url, let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let volume = attributes[.systemNumber] as? NSNumber, let file = attributes[.systemFileNumber] as? NSNumber else { return nil }
            return [volume, file]
        }
        if let mine = identity(windowFile), mine == identity(asked) { return "“\(name)” is another name of the file this window has open." }
        return "“\(name)” is attached to this window’s database."
    }

    /// What a window says when its results have no place on disk (the app's folders cannot be written to: a
    /// home folder that is read-only): once in a launch. Nil when there is nothing to say.
    public static func noteForResults(_ state: ResultStoreState, saidBefore: Bool) -> String? {
        guard case .inMemory = state, !saidBefore else { return nil }
        return "DuckDB cannot write to its folders in your Library. Statements run; results are held in memory and are not kept when a window closes, and tabs and settings may not be saved."
    }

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
        return "FROM glob('" + (OpenedFile.asItself(url.path) + "/*").replacingOccurrences(of: "'", with: "''", options: .literal) + "');"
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

/// A file of SQL that is opened into a query tab: read whole, so only when it is text and of a
/// size an editor is for. (A dump of gigabytes named .sql held the app for as long as it took
/// to read, and a file that is no text at all came through as a tab of Latin 1 characters.)
public enum QueryFile {
    /// The largest file that becomes a query tab, in bytes.
    public static let largest = 16 << 20

    public enum Refusal: Error, Equatable, Sendable {
        case unreadable
        case tooLarge(bytes: Int)
        case notText

        public var text: String {
            switch self {
            case .unreadable: return "The file could not be read."
            case .tooLarge(let bytes):
                let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
                let most = ByteCountFormatter.string(fromByteCount: Int64(QueryFile.largest), countStyle: .file)
                return "The file is \(size); a query tab takes up to \(most)."
            case .notText: return "The file is not text."
            }
        }
    }

    /// The five bytes that the one-byte encoding of Windows has no character for.
    static func hasNoPlaceInWindowsText(_ byte: UInt8) -> Bool { [0x81, 0x8D, 0x8F, 0x90, 0x9D].contains(byte) }

    /// Sixteen bits a character without the mark that says so, where it can be told: every second byte is a
    /// zero and the others are plain letters, tabs and line ends. (Text with other characters in it, written so,
    /// is not told apart from bytes that are no text, and stays what it was: not text.)
    static func wideWithoutMark(_ data: Data) -> String.Encoding? {
        guard data.count >= 4, data.count % 2 == 0 else { return nil }
        func holds(zeroAt place: Int) -> Bool {
            var index = 0
            for byte in data {
                if index % 2 == place {
                    if byte != 0 { return false }
                } else if !(byte >= 0x20 && byte < 0x7F || byte == 0x09 || byte == 0x0A || byte == 0x0D) {
                    return false
                }
                index += 1
            }
            return true
        }
        if holds(zeroAt: 1) { return .utf16LittleEndian }
        if holds(zeroAt: 0) { return .utf16BigEndian }
        return nil
    }

    /// UTF-16 without its mark where that can be told, UTF-8, then UTF-16 with its mark, then the one-byte encoding of Windows (Latin 1
    /// with quotes, dashes and the euro where Latin 1 has control codes), then Latin 1 itself
    /// (every byte is a character there). The last two only for a file without a zero byte,
    /// which no text in a one-byte encoding has.
    public static func read(_ file: URL, largest: Int = largest) -> Result<String, Refusal> {
        guard let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { return .failure(.unreadable) }
        guard size <= largest else { return .failure(.tooLarge(bytes: size)) }
        guard let data = try? Data(contentsOf: file) else { return .failure(.unreadable) }
        guard data.count <= largest else { return .failure(.tooLarge(bytes: data.count)) }
        if let wide = wideWithoutMark(data), let text = String(data: data, encoding: wide) { return .success(text) }
        if let text = String(data: data, encoding: .utf8) { return text.utf8.contains(0) ? .failure(.notText) : .success(text) }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]), let text = String(data: data, encoding: .utf16) { return .success(text) }
        guard !data.contains(0) else { return .failure(.notText) }
        if !data.contains(where: { QueryFile.hasNoPlaceInWindowsText($0) }), let text = String(data: data, encoding: .windowsCP1252) { return .success(text) }
        guard let text = String(data: data, encoding: .isoLatin1) else { return .failure(.notText) }
        return .success(text)
    }
}
