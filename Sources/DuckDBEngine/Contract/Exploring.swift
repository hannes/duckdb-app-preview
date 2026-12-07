// Running statements that must not change anything, and looking at the file system without
// reading files: what a language model needs to explore before it writes a query.
import Foundation

/// How `Session.run(_:options:onProgress:)` runs a statement.
public struct RunOptions: Sendable, Equatable {
    /// Run the statement to its end like any run (progress, interrupt, a `ResultHandle` in the
    /// result store), but so that it cannot change anything: see `Session.run(_:options:onProgress:)`.
    public var readOnly: Bool
    /// In a read-only run, the most bytes one LOCAL file may have for `read_text` or
    /// `read_blob` to read it whole (they make one value of a file, however large it is).
    /// A larger file fails the statement before anything is read, with
    /// `SQLError.cause == .fileTooLargeToRead(path:size:limit:)` (it is not a refusal of a
    /// write: `isReadOnlyRefusal` is false). Only a statement that reads the `content`
    /// column is capped, by DuckDB's own plan of it: `SELECT count(*)`, `SELECT filename,
    /// size, last_modified FROM read_blob('dir/*')` and `SELECT * EXCLUDE (content)` read no
    /// content and pass, whatever the files' sizes. What a view or a macro of the user's reads
    /// counts like the statement's own. It fails closed: content read from a location whose
    /// files cannot be asked about beforehand (the parameter of a table macro, say) fails
    /// with `.fileSizeUnknown(location:)`, and a plan that does not say what is read is
    /// taken to read content. `nil`: no cap, and none of this is looked at.
    public var maxTextFileBytes: Int?

    public init(readOnly: Bool = false, maxTextFileBytes: Int? = RunOptions.defaultMaxTextFileBytes) {
        self.readOnly = readOnly
        self.maxTextFileBytes = maxTextFileBytes
    }

    /// 8 MiB.
    public static let defaultMaxTextFileBytes = 8 << 20
    /// An ordinary run: the statement does whatever it says.
    public static let standard = RunOptions()
    /// A run that cannot change anything.
    public static let readOnly = RunOptions(readOnly: true)
}

public extension SQLError {
    /// The `subtype` of the error a read-only run ends in when its statement would change
    /// something (and only then: a file too large to read whole is `cause`
    /// `.fileTooLargeToRead`): either the engine refused it before DuckDB saw it (`type` is "Read-only"),
    /// or DuckDB refused the write inside its read-only transaction (`type` is DuckDB's,
    /// "TransactionContext"). Nothing was changed in either case.
    static let readOnlyRefused = "READ_ONLY_REFUSED"
    /// Whether a read-only run was refused because the statement would change something.
    var isReadOnlyRefusal: Bool { subtype == SQLError.readOnlyRefused }
}

/// One entry of a directory, as `Instance.listDirectory` gives it.
public struct DirectoryEntry: Sendable, Equatable {
    /// The entry's own name, without the directory.
    public var name: String
    /// The whole path, with `~` expanded.
    public var path: String
    public var isDirectory: Bool
    /// Bytes of a file; 0 for a directory.
    public var size: Int
    /// When the entry was last changed, if the file system says.
    public var modified: Date?
    /// A name beginning with a dot.
    public var isHidden: Bool

    public init(name: String, path: String, isDirectory: Bool, size: Int, modified: Date?, isHidden: Bool = false) {
        self.name = name; self.path = path; self.isDirectory = isDirectory; self.size = size; self.modified = modified; self.isHidden = isHidden
    }
}

/// What `Instance.listDirectory` found.
public struct DirectoryListing: Sendable, Equatable {
    /// The directory that was listed, with `~` expanded.
    public var path: String
    /// Sorted by name, directories and files alike.
    public var entries: [DirectoryEntry]
    /// False when the directory has more entries than the limit, or the time ran out: the
    /// entries are then the ones the file system gave first, not the first by name.
    public var isComplete: Bool

    public init(path: String, entries: [DirectoryEntry], isComplete: Bool) {
        self.path = path; self.entries = entries; self.isComplete = isComplete
    }
}

/// The head of a file, as `Instance.peek` gives it.
public struct FilePeek: Sendable, Equatable {
    /// The file, with `~` expanded.
    public var path: String
    /// The beginning of the file as text: UTF-8 (cut at the last whole character), else
    /// Latin-1. Empty when the file is binary (`isText` is false).
    public var text: String
    /// The size of the whole file in bytes.
    public var byteSize: Int
    /// How many bytes of it `text` stands for.
    public var bytesRead: Int
    /// True when `text` is the whole file.
    public var isComplete: Bool
    /// False when the head has NUL bytes: not a text file (Parquet, a DuckDB file, an image).
    public var isText: Bool

    public init(path: String, text: String, byteSize: Int, bytesRead: Int, isComplete: Bool, isText: Bool) {
        self.path = path; self.text = text; self.byteSize = byteSize; self.bytesRead = bytesRead; self.isComplete = isComplete; self.isText = isText
    }
}
