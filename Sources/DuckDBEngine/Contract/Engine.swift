// The public contract of the engine: what the windows of the app know of DuckDB.
//
// Everything outside this module (and its mock, DuckDBEngineMock) works against the protocols
// and value types in Sources/DuckDBEngine/Contract. Nothing outside imports CDuckDB.
//
// THREADING, for the whole contract:
//   - Every protocol object may be used from any thread, the main thread included.
//   - A function marked `async` may take as long as the database needs. It never blocks the
//     caller's thread: the work happens on a queue of the engine. Await it from a Task.
//   - A function that is not `async` returns at once (microseconds to about a millisecond for a
//     screenful of SQL) and may be called on the main thread for every keystroke.
//   - Progress closures are called on a queue of the engine, never on the main thread. Hop.
//
// TEXT OFFSETS, for the whole contract: every offset and range into SQL text is in UTF-16 code
// units of the string that was passed in, which is what NSString, NSRange and NSTextView count.
// (DuckDB itself reports bytes of UTF-8; the engine converts.) `NSRange(range)` is the same range.
import Foundation

/// A range of UTF-16 code units in a text that was passed to the engine.
public typealias UTF16Range = Range<Int>

/// Where a database is.
public enum DatabaseLocation: Hashable, Sendable {
    /// A database that lives in memory and is gone when its instance is closed.
    case memory
    /// A database file. Created by opening it if it does not exist (unless read-only).
    case file(URL)

    public var fileURL: URL? {
        if case .file(let url) = self { return url }
        return nil
    }
}

/// Which result store an instance uses, when its results are to outlive it.
public enum ResultStoreKey: Sendable, Hashable {
    /// The store that belongs to the database file the instance opens (found again by the
    /// file's resolved path). A database in memory has no file: its results are not kept.
    case database
    /// A store under a name the caller chooses and remembers: for a window on a database in
    /// memory whose tabs are restored. Any string; it is hashed into the store's file name.
    case named(String)
}

/// What became of the result store of an instance.
public enum ResultStoreState: Sendable, Equatable {
    /// Results are gone when the instance closes (no `InstanceOptions.resultStoreKey`).
    case ephemeral
    /// Results that were RUN are kept across closing and reopening, until disposed of.
    case persistent
    /// A persistent store was asked for but could not be had (another running copy of the app,
    /// or another window, holds it): this instance works with an ephemeral one. Not an error;
    /// the reason is for a log.
    case fallback(reason: String)
    /// There is no place on disk where results can be written (the folder for them cannot be made or written
    /// to): the rows of results are held in memory, and are gone when the instance closes. Not an error; the
    /// reason is DuckDB's or the system's words for what went wrong.
    case inMemory(reason: String)
}

/// How an instance is opened. These cannot be changed afterwards.
public struct InstanceOptions: Sendable, Equatable {
    /// Open the file without the right to change it. Several programs may hold one file
    /// read-only at the same time; a read-write holder excludes everybody else.
    public var readOnly: Bool
    /// DuckDB's `autoinstall_known_extensions`: a statement that needs a known extension of
    /// DuckDB's core repository which is not installed downloads and installs it (DuckDB's own
    /// default, and the app's). This can happen while a statement is only prepared, so a
    /// preview or a check can cause it; `Instance.extensionChanges()` tells when it happened.
    /// Statements that name a remote source are never prepared by typing alone
    /// (`PreviewPolicy`). Off, such a statement fails with `SQLError.missingExtension` set.
    public var autoinstallExtensions: Bool
    /// DuckDB's `autoload_known_extensions`: load an installed extension on first use.
    public var autoloadExtensions: Bool
    /// Where extensions are installed and loaded from. `nil` is DuckDB's own default,
    /// `~/.duckdb/extensions`, shared with the command line client of the same version.
    public var extensionDirectory: URL?
    /// Further settings, as `SET` would take them, applied when the database is opened.
    public var settings: [String: String]
    /// Errors of the parser and the binder (a typing mistake, an unknown table or column) do
    /// not end a transaction the user has opened (DuckDB's
    /// `default_transaction_invalidation_policy = SYNTACTIC_ERRORS_DO_NOT_INVALIDATE`). This
    /// differs from the command line client, where every error does. Errors while a statement
    /// RUNS (a failed cast, a constraint, an interrupt) end the transaction either way.
    public var keepTransactionOnSyntaxErrors: Bool
    /// Keep the results of statements that are RUN in a store that outlives the instance, so
    /// that they can be shown again after the window, or the app, was closed and reopened
    /// (`Instance.persistedResults()`). `nil` (the default): results live as long as the
    /// instance, in a store that is deleted when it closes.
    ///
    /// Privacy: with a key, the rows of query results are written to a DuckDB file under
    /// `LocalEngine.Configuration.resultStoreDirectory` (the user's Caches directory) and stay
    /// there until they are disposed of, the store is removed (`Engine.removeResultStores`),
    /// or the system purges the directory. `nil` is the switch that turns that off.
    public var resultStoreKey: ResultStoreKey?
    /// Keep what is read of remote files (https, s3, ...) in memory, within DuckDB's memory
    /// limit, for every session of the instance (DuckDB's `enable_external_file_cache`, its
    /// own default). A file is asked for again only when the server says it has changed
    /// (one HEAD request per statement and file; ETag and Last-Modified are honoured). This is
    /// what makes previews of remote files cheap. Off, every statement downloads again.
    public var remoteFileCache: Bool
    /// Blocks of remote files that have to leave memory go to the instance's temporary
    /// directory instead of being dropped (DuckDB's `external_file_cache_spill`), so that they
    /// are read from disk rather than fetched again. Measured with a 120 MB memory limit: a
    /// column of 161 MB that had been evicted cost 80 requests again without this, none with it.
    public var spillRemoteFileCache: Bool
    /// The most bytes the instance may use in its temporary directory (spilled cache blocks,
    /// sorts and joins that do not fit in memory): DuckDB's `max_temp_directory_size`, whose own
    /// default is 90% of the free disk space. `nil`: a tenth of the space that is free on the
    /// volume when the instance opens, at least 1 GiB.
    public var temporaryStorageLimit: Int?

    public init(readOnly: Bool = false, autoinstallExtensions: Bool = true, autoloadExtensions: Bool = true,
                extensionDirectory: URL? = nil, settings: [String: String] = [:],
                keepTransactionOnSyntaxErrors: Bool = true, resultStoreKey: ResultStoreKey? = nil, remoteFileCache: Bool = true,
                spillRemoteFileCache: Bool = true, temporaryStorageLimit: Int? = nil) {
        self.readOnly = readOnly
        self.autoinstallExtensions = autoinstallExtensions
        self.autoloadExtensions = autoloadExtensions
        self.extensionDirectory = extensionDirectory
        self.settings = settings
        self.keepTransactionOnSyntaxErrors = keepTransactionOnSyntaxErrors
        self.resultStoreKey = resultStoreKey
        self.remoteFileCache = remoteFileCache
        self.spillRemoteFileCache = spillRemoteFileCache
        self.temporaryStorageLimit = temporaryStorageLimit
    }
}

/// What can go wrong outside of SQL.
public enum EngineError: Error, Sendable, CustomStringConvertible {
    /// The file is open in an instance of this app already. There is one instance per file:
    /// bring its window to the front instead (`Engine.openInstance(at:)`).
    case alreadyOpen(URL)
    /// The database could not be opened. `readOnlyWouldWork` is true when DuckDB says that
    /// another program holds the file but a read-only open would succeed.
    case cannotOpen(message: String, readOnlyWouldWork: Bool)
    /// The instance, session or result has been closed or disposed of.
    case closed
    /// A statement failed.
    case sql(SQLError)
    /// This part of the contract has no implementation yet in this engine.
    case unavailable(String)
    /// Anything else, with DuckDB's or the system's own words.
    case failed(String)

    public var description: String {
        switch self {
        case .alreadyOpen(let url): return "\(url.path) is already open."
        case .cannotOpen(let message, _): return message
        case .closed: return "The database connection is closed."
        case .sql(let error): return error.description
        case .unavailable(let what): return "\(what) is not available."
        case .failed(let message): return message
        }
    }
}

/// The engine: opens databases. One per process (`LocalEngine`, or `MockEngine`).
public protocol Engine: AnyObject, Sendable {
    /// The version of DuckDB that is linked, without a leading "v": "2.0.1".
    var libraryVersion: String { get }

    /// Tokens, statements and statement kinds of SQL text. Needs no database; never blocks.
    var syntax: SQLSyntax { get }

    /// Opens a database. For a file this can take a while (a large write-ahead log is replayed).
    ///
    /// One instance per file: a second `open` of a file that an instance of this engine holds
    /// throws `EngineError.alreadyOpen`. (DuckDB itself does not stop two instances in one
    /// process from writing to the same file.) A file that another program holds throws
    /// `EngineError.cannotOpen` with DuckDB's message, which names the program and its process id.
    func open(_ location: DatabaseLocation, options: InstanceOptions) async throws -> Instance

    /// The open instance whose main database is this file, if any. Symbolic links are resolved.
    func openInstance(at file: URL) -> Instance?

    /// The bytes on disk of all result stores of this engine (every database's and every named
    /// one, in use or not), for a "cached results take ..." line and a cap across windows.
    func resultStoresByteSize() async -> Int

    /// Deletes result stores that no open instance is using, and returns how many were deleted.
    ///   - `unusedForDays` nil: every one of them ("Clear all cached results").
    ///   - `unusedForDays` n: those that were last opened more than n days ago, those of
    ///     database files that no longer exist, and what a crashed process left behind.
    /// Call it once at launch with 30 (it works off the caller's thread).
    @discardableResult func removeResultStores(unusedForDays: Int?) async -> Int

    /// A place for the database of a window that has no file of the user's: a new directory
    /// in the engine's caches with the path of a database file in it, named so that the
    /// database is called `memory`, as a database in memory is (`newScratchDatabase(named:)`
    /// for a name of the caller's). Nothing is created yet: open
    /// it as `.file(url)`. Unlike a database in memory, what is in it survives a crash and a
    /// restart of the app (keep the URL), can be handed to the command line client when the
    /// window switches to the terminal, and does not have to fit in memory. It is the
    /// caller's to remove when its window is closed for good (`removeScratchDatabase`).
    /// Closes every instance of this engine, each as `Instance.close()` does (what is running
    /// is interrupted, what was asked of the result store is finished first). For quitting:
    /// afterwards nothing of the engine is at work. An app that just exits is safe as well:
    /// the engine does the same, more abruptly, when the process exits (see `LocalEngine`).
    func shutdown() async

    func newScratchDatabase() throws -> URL
    /// The same with a name of the caller's: the file is `<name>.duckdb`, so the database is
    /// called `name` in SQL, in the catalog and in the command line client alike ("Scratch 1"
    /// on screen, `scratch_1` here). Throws when the name is not a plain identifier (letters,
    /// digits and underscores, not beginning with a digit), is one DuckDB keeps for itself
    /// (`memory`, `system`, `temp`), or is taken: by another scratch database, or by the
    /// database of an instance that is open. (A name that some session has ATTACHed
    /// something under is not known here; attaching the scratch database there would fail.)
    func newScratchDatabase(named name: String) throws -> URL
    /// "Save As": turns a scratch database into a file of the user's. The instance that has
    /// it, if any, is checkpointed and CLOSED (its sessions and result handles end; refused
    /// with an error while one of its sessions runs a statement or is inside a transaction);
    /// then the file is moved to `destination`, or copied when `keepingScratch`, replacing a
    /// file that is there (not one that is open in this engine). Returns `destination`: open
    /// it as `.file`. The database is then called after the new file's name, as any file is.
    @discardableResult func saveScratchDatabase(_ file: URL, to destination: URL, keepingScratch: Bool) async throws -> URL
    /// Makes the results that were kept for one database file (`ResultStoreKey.database`)
    /// those of another: after "Save As", so that what was on screen is still there when the
    /// saved file is opened. Both databases must be closed in this engine (`alreadyOpen`
    /// otherwise). What was kept for `new` before is replaced. False when nothing was kept
    /// for `old`. (The kept results say which state of which file they came from,
    /// `PersistedResult.sourceFingerprint`: after a move that is the old file's.)
    @discardableResult func moveResultStore(fromDatabase old: URL, toDatabase new: URL) async throws -> Bool
    /// The scratch databases there are, newest first: to offer what a crash left behind, or
    /// to clear it away.
    func scratchDatabases() async -> [ScratchDatabase]
    /// Deletes a scratch database with everything beside it. Throws `alreadyOpen` while an
    /// instance of this engine has it; refuses what is not a scratch database.
    func removeScratchDatabase(_ file: URL) async throws
}

public extension Engine {
    func resultStoresByteSize() async -> Int { 0 }
    @discardableResult func removeResultStores(unusedForDays: Int?) async -> Int { 0 }
    func shutdown() async {}
    func newScratchDatabase() throws -> URL { throw EngineError.unavailable("A scratch database") }
    func newScratchDatabase(named name: String) throws -> URL { throw EngineError.unavailable("A scratch database") }
    @discardableResult func moveResultStore(fromDatabase old: URL, toDatabase new: URL) async throws -> Bool { false }
    @discardableResult func saveScratchDatabase(_ file: URL, to destination: URL, keepingScratch: Bool) async throws -> URL { throw EngineError.unavailable("A scratch database") }
    func scratchDatabases() async -> [ScratchDatabase] { [] }
    func removeScratchDatabase(_ file: URL) async throws { throw EngineError.unavailable("A scratch database") }
}

/// One open database (DuckDB: a database instance) with everything attached to it. A window.
public protocol Instance: AnyObject, Sendable {
    var location: DatabaseLocation { get }
    var isReadOnly: Bool { get }
    /// The name DuckDB gave the main database: "memory", or the file's name without extension.
    var databaseName: String { get }

    /// A new session (DuckDB: a connection): its own current schema, settings, variables,
    /// temporary tables and transaction. One per query tab.
    func newSession() throws -> Session

    /// The databases, schemas, tables and columns of this instance.
    var catalog: Catalog { get }
    /// Suggestions while typing. Works on a connection of its own, so it answers while a
    /// session is running a statement; it does not see a session's temporary tables.
    var completion: Completion { get }
    /// Installed and available extensions.
    var extensions: Extensions { get }

    /// Tells when extensions were installed or loaded in this instance, by whatever cause: a
    /// statement that needed one (DuckDB installs and loads known extensions by itself, also
    /// while a statement is only prepared for a preview), an INSTALL or LOAD statement, or the
    /// `Extensions` functions. Every call returns a stream of its own, which starts with the
    /// next change and ends when the instance is closed; iterate it in a Task
    /// (`for await change in instance.extensionChanges()`), values arrive off the main thread.
    /// The engine looks after every statement, on a connection of its own (about a millisecond).
    func extensionChanges() -> AsyncStream<ExtensionChange>

    /// The bytes all live results of this instance take right now: the size of the result
    /// store's file on disk. Cheap (a file size);
    /// never blocks. After `ResultHandle.dispose()` the file's space is reused by the next
    /// results and the file is cut back when its end is free, so over a session it stays near
    /// the sum of the live results (measured: 138 MiB results created and disposed of in turn
    /// keep the file at 138 MiB).
    var resultStoreByteSize: Int { get }

    /// Whether the results of this instance outlive it; see `InstanceOptions.resultStoreKey`.
    /// A store that cannot be used never keeps an instance from opening: one that is damaged,
    /// or was written by a newer DuckDB than this engine reads, is deleted and started empty
    /// (`.persistent`); one that is held by somebody else gives `.fallback`.
    var resultStoreState: ResultStoreState { get }

    /// The results that were kept in this instance's store, oldest first: those of earlier
    /// sessions and those of this one that have not been disposed of. Each comes with a handle
    /// that pages, sorts and gives statistics like any other; asking twice gives handles that
    /// share their rows. Empty for an ephemeral store.
    ///
    /// What is kept: the result of every query that `Session.run` completed into the store.
    /// Not kept: previews, queries inside a transaction the user opened, rows of statements
    /// that are not queries (RETURNING, EXPLAIN, CALL, PRAGMA), sorted views, statistics.
    /// A result is in the store completely or not at all, also after a crash.
    func persistedResults() async throws -> [PersistedResult]

    /// Stores a text of the caller's own with a kept result (the tab it belongs to, a title,
    /// a pin, its place in a stack: JSON, say). `nil` clears it. Throws `EngineError.closed`
    /// when the result has been disposed of or the store is not persistent.
    func setClientInfo(_ info: String?, forResult id: UUID) async throws

    /// A cheap mark of the state of the database file right now (sizes and modification times
    /// of the file and its write-ahead log); `nil` for a database in memory. A kept result
    /// remembers the mark of the moment it was run (`PersistedResult.sourceFingerprint`): when
    /// the two differ, the database has been written to since. Never blocks.
    var sourceFingerprint: String? { get }

    /// What the instance holds of remote files right now, for a line in the settings
    /// ("Remote cache: 212 MB of 14 files"). DuckDB does not count hits and misses.
    func remoteCacheStatistics() async -> RemoteCacheStatistics

    /// Forgets everything that was read of remote files; the next statement downloads again.
    func clearRemoteCache() async

    /// Puts back the instance's part of a state that `Session.captureState()` gave before:
    /// loaded extensions, settings of the whole instance, attached databases. Each part by
    /// itself: a file that is gone, a server that does not answer or a file that another
    /// window has does not stop the others; the report says what became of each. What is
    /// attached already under its name is left alone, so a second call (after the user
    /// allowed the remote ones) is fine. Remote databases only as `remote` says. Never blocks
    /// the caller's thread; cancel the task to stop (what is under way is interrupted, the
    /// rest is reported as `.cancelled`). Meant to run after the window is up; while it runs,
    /// `isRestoring` is true, previews answer `.notPreviewable(.restoringAttachments)` and
    /// `check` only parses, so that statements on databases that are not back yet do not
    /// show as wrong. Then `Session.restore` for each session.
    func restore(_ state: SessionState, remote: RemoteRestore) async -> RestoreReport
    /// "Save As" for the window's own database, whatever it is (in memory, a scratch file, a
    /// file): everything in it is copied into a new DuckDB file at `url` (DuckDB's
    /// `COPY FROM DATABASE`, as one consistent picture). Carried: schemas, tables with their
    /// rows, constraints, indexes and comments, views, macros, types, sequences with where
    /// they stand. Not carried, because they are not of the database: temporary tables, views
    /// and macros of sessions, what is attached, settings and variables (`Session.captureState`
    /// has those). `SaveOutcome.notCarried` says what else did not arrive, if anything.
    ///
    /// The instance stays open and unchanged. Refused while a session of it runs a statement
    /// or has a transaction open (its changes would be missing). An existing file is only
    /// replaced when `replacing`, never one that is open in this engine. Written beside the
    /// destination under another name and moved into place at the end: a save that fails or
    /// is cancelled (cancel the task; `CancellationError`) leaves nothing. Costs about what
    /// writing the data costs (measured: 0.7 s for 0.9 GB).
    ///
    /// Afterwards, to make the window a window on the saved file: `captureState()` of each
    /// session, `close()`, `Engine.open(.file(url))`, `restore`. Kept results follow by
    /// themselves when the window's `resultStoreKey` is `.named`; with `.database`, call
    /// `Engine.moveResultStore(fromDatabase:toDatabase:)` between closing and opening.
    func saveDatabase(to url: URL, replacing: Bool, onProgress: (@Sendable (QueryProgress) -> Void)?) async throws -> SaveOutcome

    /// The secrets DuckDB has, persistent and temporary, without their content.
    func secrets() async throws -> [SecretInfo]
    /// The kinds of secret that can be made now; see `SecretTypeInfo`.
    func secretTypes() async throws -> [SecretTypeInfo]
    /// Makes a secret. Its values go to DuckDB as bound parameters on a connection of the
    /// engine's own, never as part of a statement's text: so they are in no statement that
    /// DuckDB logs or reports back in an error, in no session's state, history or results.
    /// Where they are afterwards: in DuckDB's memory, and for a persistent secret in DuckDB's
    /// own secret storage on disk (`secret_directory`, by default `~/.duckdb/stored_secrets`),
    /// which DuckDB writes unencrypted. Throws `EngineError.sql` with DuckDB's reason (a type
    /// that needs an extension, an option the type does not have, a name that is taken).
    func createSecret(_ spec: SecretSpec) async throws
    /// Drops a secret by name; `persistent` says which when there is one of each kind
    /// (`nil`: whichever there is). Throws when there is none.
    func dropSecret(named name: String, persistent: Bool?) async throws

    /// A path as DuckDB reads it in this instance's SQL: a leading `~` is the user's home
    /// directory as the app sees it (DuckDB's `home_directory` when the instance was opened
    /// with one, else the home of the user the app runs as). Never blocks.
    func expandingHome(_ path: String) -> String
    /// Lists one directory without opening any file: names, sizes, modification times and
    /// which entries are directories, sorted by name. Not recursive. At most `limit` entries
    /// and `timeBudget` seconds (a directory of a million files, a slow network volume);
    /// `DirectoryListing.isComplete` says whether that was all. Hidden entries are included
    /// (`DirectoryEntry.isHidden`). Throws `EngineError.sql` with an IO error when the
    /// directory does not exist, is not a directory or may not be read. Never blocks the caller.
    ///
    /// In SQL, files (not directories) can be listed with their sizes without being read:
    /// `SELECT filename, size, last_modified FROM read_blob('~/data/*.csv')`; `glob(pattern)`
    /// gives names only, `**` matches through subdirectories. This function is for looking
    /// into a directory whose content is not known, subdirectories included.
    /// (macOS asks the user before an app first reads Desktop, Documents or Downloads.)
    func listDirectory(_ path: String, limit: Int, timeBudget: TimeInterval) async throws -> DirectoryListing
    /// The first `maxBytes` bytes of a file as text, without reading the rest: to see what a
    /// file is (a header line, a delimiter, JSON or not) before a query reads it. Throws
    /// `EngineError.sql` with an IO error when the file does not exist, is a directory or may
    /// not be read. For a file that DuckDB reads by its format, `DESCRIBE SELECT * FROM
    /// 'file'` and `FROM sniff_csv('file')` say more.
    func peek(_ path: String, maxBytes: Int) async throws -> FilePeek

    /// True from the start of a `restore` to its end. Never blocks.
    var isRestoring: Bool { get }
    /// What every `restore` of this instance is doing, as it happens: `.started` with the
    /// names of the databases to attach, `.item` for each part, `.finished` with the report.
    /// Ends when the instance is closed.
    func restoreEvents() -> AsyncStream<RestoreEvent>

    /// Interrupts whatever runs, disposes of every result, closes every session and releases
    /// the file (another program, such as the command line client, can open it afterwards).
    /// Calling anything on the instance or its sessions afterwards fails with `EngineError.closed`.
    func close() async
}

public extension Instance {
    func extensionChanges() -> AsyncStream<ExtensionChange> { AsyncStream { $0.finish() } }
    var resultStoreByteSize: Int { 0 }
    var resultStoreState: ResultStoreState { .ephemeral }
    func persistedResults() async throws -> [PersistedResult] { [] }
    func setClientInfo(_ info: String?, forResult id: UUID) async throws { throw EngineError.closed }
    var sourceFingerprint: String? { nil }
    func remoteCacheStatistics() async -> RemoteCacheStatistics { RemoteCacheStatistics(bytes: 0, files: 0) }
    func clearRemoteCache() async {}
    func restore(_ state: SessionState, remote: RemoteRestore) async -> RestoreReport { RestoreReport() }
    func secrets() async throws -> [SecretInfo] { [] }
    func secretTypes() async throws -> [SecretTypeInfo] { [] }
    func createSecret(_ spec: SecretSpec) async throws { throw EngineError.unavailable("Making secrets") }
    func dropSecret(named name: String, persistent: Bool?) async throws { throw EngineError.unavailable("Dropping secrets") }
    func saveDatabase(to url: URL, replacing: Bool, onProgress: (@Sendable (QueryProgress) -> Void)?) async throws -> SaveOutcome {
        throw EngineError.unavailable("Saving the database")
    }
    var isRestoring: Bool { false }
    func expandingHome(_ path: String) -> String { (path as NSString).expandingTildeInPath }
    func listDirectory(_ path: String, limit: Int, timeBudget: TimeInterval) async throws -> DirectoryListing { throw EngineError.unavailable("Listing a directory") }
    func peek(_ path: String, maxBytes: Int) async throws -> FilePeek { throw EngineError.unavailable("Looking into a file") }
    /// At most 1,000 entries, within a second.
    func listDirectory(_ path: String) async throws -> DirectoryListing { try await listDirectory(path, limit: 1000, timeBudget: 1) }
    /// The first 64 KiB.
    func peek(_ path: String) async throws -> FilePeek { try await peek(path, maxBytes: 64 << 10) }
    func restoreEvents() -> AsyncStream<RestoreEvent> { AsyncStream { $0.finish() } }
}

public struct RemoteCacheStatistics: Sendable, Equatable {
    /// Bytes of remote files held in memory.
    public var bytes: Int
    /// Remote files of which something is held.
    public var files: Int
    public init(bytes: Int, files: Int) {
        self.bytes = bytes
        self.files = files
    }
}

/// One connection to an instance. Runs ONE statement at a time: `run`, `preview` and `check`
/// wait for each other in the order they were called. To replace what is running, call
/// `interrupt()` first; it returns at once and the interrupted call returns `.interrupted`
/// within milliseconds (measured: 0.1 to 15 ms).
public protocol Session: AnyObject, Sendable {
    /// Checks one statement without running it: its kind, the columns it would return, or the
    /// error with its range. Where it is safe the statement is BOUND (names and types are
    /// resolved against the catalog, as PREPARE does); otherwise it is only parsed, and then an
    /// unknown table or column is not found. Only parsed are: statements that name a remote
    /// source or a function `policy` denies; statement kinds that act or open files when
    /// prepared (COPY, EXPORT, ATTACH, INSTALL, LOAD, SET, PRAGMA, CALL, ...); and a text with
    /// more than one statement. Inside a transaction the user opened it binds as well, as long
    /// as the instance was opened with `keepTransactionOnSyntaxErrors` (the default); without
    /// that option a failed PREPARE would end the transaction, and it only parses.
    func check(_ sql: String, policy: PreviewPolicy) async -> StatementCheck

    /// Runs one statement in full. A statement that returns rows (SELECT, FROM, VALUES, DESCRIBE,
    /// SHOW, SUMMARIZE, and the rows of EXPLAIN, CALL, PRAGMA or RETURNING) ends in a
    /// `ResultHandle`; the rows of a query are kept in the instance's result store on disk and
    /// are paged from there.
    ///
    /// `onProgress` is called about ten times a second while the statement runs, on a queue of
    /// the engine.
    ///
    /// `sql` must hold exactly one statement; split a text with `SQLSyntax.statements(in:)`.
    func run(_ sql: String, onProgress: (@Sendable (QueryProgress) -> Void)?) async -> RunOutcome

    /// The same with options. With `options.readOnly` the statement runs to its end like any
    /// run (progress, `interrupt()`, a `ResultHandle` in the result store that is kept like
    /// any other), on this session's own connection (its attached databases, temporary
    /// tables, variables and settings are there), but it cannot change anything:
    ///
    ///   - It runs inside a transaction that DuckDB opened READ ONLY, which is rolled back
    ///     afterwards. DuckDB itself refuses there: INSERT, UPDATE, DELETE, MERGE, CREATE,
    ///     DROP and ALTER in the database and in attached ones, a sequence that would move
    ///     (`nextval`), also inside a CTE, a view or a macro. What such a transaction lets
    ///     through to temporary tables is undone by the rollback.
    ///   - What DuckDB does NOT refuse in a read-only transaction (measured with 2.0.1: COPY
    ///     ... TO and EXPORT write files, ATTACH, DETACH, USE, SET, SET VARIABLE, INSTALL,
    ///     LOAD, PREPARE, CHECKPOINT, CALL, the PRAGMAs that switch something, CREATE SECRET,
    ///     EXPLAIN ANALYZE of any of these, table functions such as `enable_logging()`,
    ///     `setseed`) the engine refuses before DuckDB sees it: only statements the parser
    ///     calls a query are run (SELECT, FROM, WITH, VALUES, TABLE, DESCRIBE, SHOW,
    ///     SUMMARIZE, PIVOT with its values listed), EXPLAIN [ANALYZE] of one, and the PRAGMAs known to only read
    ///     (`table_info`, `database_size`, `show_tables`, `storage_info`, `version`, ...); in
    ///     them no CTE that writes, no function with side effects, no table function that is
    ///     not known to only read, no view or macro of the user's that reaches one.
    ///   - `read_text` and `read_blob` do not read a local file larger than
    ///     `options.maxTextFileBytes` whole.
    ///
    /// A refusal is `.failed` with `SQLError.isReadOnlyRefusal`; the message says what to do
    /// instead. Refused as well: a session inside a transaction the user opened (there is no
    /// transaction within a transaction). Afterwards the session is as it was, whether the
    /// statement succeeded, failed or was interrupted: no open transaction, no changed
    /// setting, `stateRevision` unmoved. Reading remote files is reading: it is allowed, and
    /// DuckDB may install a known extension the statement needs, as in any run
    /// (`InstanceOptions.autoinstallExtensions`).
    func run(_ sql: String, options: RunOptions, onProgress: (@Sendable (QueryProgress) -> Void)?) async -> RunOutcome

    /// Runs a statement for the live preview, if `policy` allows it: only the first
    /// `policy.rowLimit` rows, and only for `policy.timeBudget` seconds, after which the engine
    /// interrupts it itself and returns `.paused`. Nothing that could change anything, reach the
    /// network or download code is ever run by this function; see `PreviewPolicy`.
    func preview(_ sql: String, policy: PreviewPolicy) async -> PreviewOutcome

    /// Previews one part of a statement: a CTE, a subquery, a branch of a UNION
    /// (`SQLSyntax.previewTargets(in:)`). `statement` is the one statement the targets were
    /// found in; the rules and outcomes are those of `preview(_:policy:)`, applied to the
    /// statement that produces the part's rows (`SQLSyntax.previewSQL(for:in:)`).
    ///
    /// Error ranges are ranges in `statement`, as if the whole had been previewed. A part that
    /// cannot run alone because it uses columns of the query around it (a correlated subquery,
    /// a lateral join) ends in `.failed` with `SQLError.subtype == SQLError.dependsOnOuterQuery`
    /// and the part as its range: say so, it is not a mistake. A target that does not belong
    /// to `statement` (the text has changed since) ends in `.notPreviewable(.empty)`.
    func preview(_ statement: String, target: PreviewTarget, policy: PreviewPolicy) async -> PreviewOutcome

    /// Interrupts the statement that is running on this session, if any, and cancels every
    /// PREVIEW of this session that is still waiting its turn (it returns `.interrupted`
    /// without running, so that only the newest of several quick previews does any work).
    /// Returns at once; safe from any thread; does nothing when the session is idle. Calls of
    /// `run` and `check` that are waiting are not affected.
    func interrupt()

    /// Whether a statement is running or waiting on this session right now.
    var isBusy: Bool { get }

    /// Whether the session is inside a transaction the user opened (BEGIN without COMMIT or
    /// ROLLBACK yet). It changes only when a `run` on this session returns: read it after
    /// every `RunOutcome` to show a marker, and before a Cancel to warn. While it is:
    ///   - previews are not run (`.notPreviewable(.openTransaction)`): an error while a
    ///     statement runs (a failed cast in a half-typed expression) and the interrupt that ends
    ///     a preview both end the transaction in DuckDB and lose its changes;
    ///   - `check` still binds (see there), so mistakes are still underlined;
    ///   - a query that is RUN gives its result as always, but the result is not kept beyond
    ///     this instance (`ResultHandle.persistentID` is `nil`): its rows may never come to exist;
    ///   - interrupting a running statement ends the transaction (DuckDB reports "Current
    ///     transaction is aborted" from then on, and ROLLBACK is the way out).
    var isInTransaction: Bool { get }

    /// The operators of the last statement that `run` completed on this session, with their
    /// times and row counts. `nil` when there is none.
    func lastProfile() async -> OperatorProfile?

    /// The figures of that statement as a whole (time, processor time, time blocked, rows).
    func lastRunStatistics() async -> RunStatistics?

    /// The plan of one statement WITHOUT running it (DuckDB's EXPLAIN): its operators with
    /// what they would do and the rows the planner expects (`OperatorProfile.estimatedRows`);
    /// times and row counts are 0. For what is not previewed (a statement that changes
    /// something, a preview that was paused), so that there is always a plan to show. `nil`
    /// when there is none to be had safely: the statement is wrong, it is of a kind that acts
    /// when planned (COPY, ATTACH, INSTALL, ...), or it names something remote or a function
    /// `policy` denies (planning it would reach the network): the same limits as `check`.
    func explain(_ statement: String, policy: PreviewPolicy) async -> OperatorProfile?

    /// The current database and schema of this session (what USE set), as of the last call of
    /// `run` or `restore` that returned. Never block.
    var currentDatabase: String { get }
    var currentSchema: String { get }
    /// Goes up whenever a `run` returned that may have changed what `captureState()` gives
    /// (ATTACH, DETACH, USE, SET, SET VARIABLE, LOAD, PREPARE, ...): capture again when it
    /// has moved. Never blocks.
    var stateRevision: Int { get }

    /// What this session has set up beside the window's own database, as a value to keep
    /// (`SessionState` is Codable) and to put back with `Instance.restore` and
    /// `Session.restore`, or to hand to the command line client (`SessionState.script`).
    /// Only reads. Takes its turn on the session like a statement, so it never disturbs one
    /// that is running, and calls that are waiting at the same time share one answer: call
    /// it freely. Throws when the session is closed or its transaction has been aborted.
    func captureState() async throws -> SessionState
    /// Puts back the session's part of a state: settings, the current database (or search
    /// path), variables, prepared statements. Waits for a `restore` of the instance that is
    /// running (the current database may be one that is being attached).
    func restore(_ state: SessionState) async -> RestoreReport

    /// Progress of every pipeline of the statement that is running, with the operators of each.
    /// Reserved: the real engine returns `nil` (DuckDB has no public interface for it; see
    /// `PipelineProgress`). What there is while a statement runs is `QueryProgress`; what there
    /// is afterwards is `lastProfile()`. Never blocks.
    func pipelineProgress() -> [PipelineProgress]?

    /// Interrupts, then closes the connection. Temporary tables of the session are gone.
    func close()
}

public extension Session {
    func run(_ sql: String, options: RunOptions, onProgress: (@Sendable (QueryProgress) -> Void)?) async -> RunOutcome {
        if !options.readOnly { return await run(sql, onProgress: onProgress) }
        return RunOutcome(status: .failed(SQLError(kind: .other, type: "", message: "A read-only run is not available.")), kind: .invalid, elapsed: 0, catalogMayHaveChanged: false)
    }
    /// `run(sql, options: .readOnly, onProgress:)`: a run that cannot change anything.
    func runReadOnly(_ sql: String, onProgress: (@Sendable (QueryProgress) -> Void)? = nil) async -> RunOutcome {
        await run(sql, options: .readOnly, onProgress: onProgress)
    }
    func lastRunStatistics() async -> RunStatistics? { nil }
    func explain(_ statement: String, policy: PreviewPolicy) async -> OperatorProfile? { nil }
    var currentDatabase: String { "" }
    var currentSchema: String { "" }
    var stateRevision: Int { 0 }
    func captureState() async throws -> SessionState { SessionState() }
    func restore(_ state: SessionState) async -> RestoreReport { RestoreReport() }
    func preview(_ statement: String, target: PreviewTarget, policy: PreviewPolicy) async -> PreviewOutcome {
        target.kind == .statement ? await preview(statement, policy: policy) : .notPreviewable(.empty)
    }
}

/// Progress of a running statement.
public struct QueryProgress: Sendable, Equatable {
    /// 0...1, or `nil` when DuckDB has no estimate (yet): show an indeterminate bar.
    /// DuckDB's estimate never goes backwards, but it can be far off for joins (a query that
    /// was measured never left 0.2%); when `fraction` does not move, fall back to `elapsed`.
    public var fraction: Double?
    public var rowsProcessed: UInt64
    public var totalRows: UInt64
    /// Seconds since the statement was started.
    public var elapsed: TimeInterval
    /// For a query: the bytes its result has added to the result store so far (0 for other
    /// statements). For a line such as "result: 3.2 GB so far" beside the Cancel button; a
    /// result that would leave less than `LocalEngine.Configuration.minimumFreeDiskSpace` on
    /// the store's volume is stopped by the engine itself (`SQLError.Kind.resources`).
    public var resultBytes: Int

    public init(fraction: Double?, rowsProcessed: UInt64 = 0, totalRows: UInt64 = 0, elapsed: TimeInterval, resultBytes: Int = 0) {
        self.fraction = fraction
        self.rowsProcessed = rowsProcessed
        self.totalRows = totalRows
        self.elapsed = elapsed
        self.resultBytes = resultBytes
    }
}

/// How `Session.run` ended.
public struct RunOutcome: Sendable {
    public enum Status: Sendable {
        /// The statement returned rows.
        case result(ResultHandle)
        /// INSERT, UPDATE or DELETE without RETURNING: the number of rows changed.
        case rowsChanged(Int)
        /// A statement without rows and without a count (CREATE, SET, ATTACH, ...).
        case done
        case failed(SQLError)
        /// `interrupt()` was called. In autocommit mode nothing of the statement remains.
        case interrupted
    }
    public var status: Status
    /// What the parser says the statement is. `.invalid` when it did not parse.
    public var kind: StatementKind
    /// Wall-clock seconds from the call to the outcome.
    public var elapsed: TimeInterval
    /// True when the statement may have changed what `Catalog.snapshot()` returns
    /// (CREATE, DROP, ALTER, ATTACH, DETACH, USE, COPY ... FROM DATABASE, ...): take a new snapshot.
    public var catalogMayHaveChanged: Bool

    public init(status: Status, kind: StatementKind, elapsed: TimeInterval, catalogMayHaveChanged: Bool) {
        self.status = status
        self.kind = kind
        self.elapsed = elapsed
        self.catalogMayHaveChanged = catalogMayHaveChanged
    }
}

/// How `Session.check` ended.
public enum StatementCheck: Sendable {
    /// The statement is fine as far as it was looked at. `columns` is empty when it was only
    /// parsed (see `Session.check`) or returns no rows.
    case valid(kind: StatementKind, columns: [ResultColumn])
    case invalid(SQLError)
    /// The text holds no statement (empty, white space, comments only).
    case empty
}
