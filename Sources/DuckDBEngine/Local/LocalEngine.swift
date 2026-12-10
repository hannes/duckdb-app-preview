// The engine on DuckDB, linked into the app: instances, their helper connections, the result store.
import Foundation

/// A connection with the serial queue everything on it runs on.
final class Worker: @unchecked Sendable {
    let connection: NativeConnection
    let queue: DispatchQueue

    init(_ connection: NativeConnection, label: String) {
        self.connection = connection
        queue = DispatchQueue(label: "org.duckdb.DuckDB.engine." + label, qos: .userInitiated)
    }

    /// Runs `body` on the queue; the caller's thread is not blocked.
    func perform<T>(_ body: @escaping (NativeConnection) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            queue.async { [connection] in
                continuation.resume(with: Result { try body(connection) })
            }
        }
    }
}

/// The engine that is linked into the app. Create one per process and keep it.
public final class LocalEngine: Engine, @unchecked Sendable {
    public struct Configuration: Sendable {
        /// Where the rows of query results are kept while their windows are open: one small
        /// database file per instance, deleted when the instance closes. A caches directory.
        public var resultStoreDirectory: URL
        /// Not used any more: every result goes to the result store, which is a DuckDB instance
        /// of its own and so can take rows whatever the user's transaction is doing. Kept so
        /// that callers that set it still compile.
        public var inMemoryRowLimit: Int
        /// Where instances on a database in memory keep their temporary files (DuckDB's
        /// `temp_directory`; each instance a directory of its own in it, removed when it
        /// closes). DuckDB's own default for them is `.tmp` in the working directory, which
        /// for an app is nowhere sensible. A database file keeps DuckDB's default, `<file>.tmp`
        /// beside it. `nil`: `tmp` beside `resultStoreDirectory`.
        public var temporaryDirectory: URL?
        /// A query whose result would leave less than this many bytes free on the volume of
        /// the result store is stopped (`SQLError.Kind.resources`), rather than fill the disk.
        public var minimumFreeDiskSpace: Int

        /// Where scratch databases are made (`Engine.newScratchDatabase()`), each in a
        /// directory of its own. `nil`: `scratch` beside `resultStoreDirectory`.
        public var scratchDirectory: URL?
        var scratchRoot: URL { scratchDirectory ?? resultStoreDirectory.deletingLastPathComponent().appendingPathComponent("scratch", isDirectory: true) }

        /// How many threads each database of an instance works with. `nil`: DuckDB's own number, one per core.
        /// (An instance is two databases; a process that opens hundreds of instances at once, as a test run
        /// does, would otherwise start thousands of threads.)
        public var threads: Int?
        /// (Both kinds: the ones that run queries, and the ones that read files, of which DuckDB starts four per core.)
        var threadSettings: [(String, String)] { threads.map { [("threads", "\(max(1, $0))"), ("async_threads", "\(max(1, $0))")] } ?? [] }

        public init(resultStoreDirectory: URL, inMemoryRowLimit: Int = 100_000, temporaryDirectory: URL? = nil, minimumFreeDiskSpace: Int = 2 << 30,
                    scratchDirectory: URL? = nil, threads: Int? = nil) {
            self.threads = threads
            self.scratchDirectory = scratchDirectory
            self.resultStoreDirectory = resultStoreDirectory
            self.inMemoryRowLimit = inMemoryRowLimit
            self.temporaryDirectory = temporaryDirectory
            self.minimumFreeDiskSpace = minimumFreeDiskSpace
        }
        var temporaryRoot: URL { temporaryDirectory ?? resultStoreDirectory.deletingLastPathComponent().appendingPathComponent("tmp", isDirectory: true) }

        /// `~/Library/Caches/org.duckdb.DuckDB/results`.
        public static var standard: Configuration {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSTemporaryDirectory())
            return Configuration(resultStoreDirectory: caches.appendingPathComponent("org.duckdb.DuckDB/results", isDirectory: true))
        }
    }

    public let configuration: Configuration
    private let localSyntax: LocalSyntax
    public var syntax: SQLSyntax { localSyntax }

    private let lock = NSLock()
    /// The open instances by the resolved path of their main database file.
    private var instances: [String: WeakInstance] = [:]
    private struct WeakInstance { weak var instance: LocalInstance? }

    /// To be made on the thread that may call exit(), which for an app is the main thread: the first database
    /// that DuckDB makes in a process (the syntax object's, here) starts the cryptography library it carries,
    /// and that registers its clean-up for exit() before it has finished starting. No handler of the engine's
    /// can be registered in between, so an exit from another thread in those milliseconds takes the library
    /// apart under this one. A thread that is in here cannot be leaving.
    public init(configuration: Configuration = .standard) throws {
        self.configuration = configuration
        localSyntax = try ExitGuard.shared.during { try LocalSyntax() }
    }

    /// Every instance that is open, with or without a file.
    private var everyInstance: [WeakInstance] = []
    func openInstances() -> [LocalInstance] {
        lock.withLock {
            everyInstance.removeAll { $0.instance == nil }
            return everyInstance.compactMap { $0.instance }
        }
    }

    public func shutdown() async {
        // An instance that is being opened this moment is closed as well: it is waited for
        // (measured: an opening takes about 100 ms), so that nothing of the engine is at
        // work when this returns, whatever was started just before.
        while true {
            for instance in openInstances() { await instance.close() }
            if ExitGuard.shared.isExiting { return }            // the exit handler has taken over
            if lock.withLock({ opening == 0 }), openInstances().allSatisfy({ $0.isClosed }) { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    /// When the process exits (a quit, a relaunch for an update) while the engine works, the
    /// C++ runtime takes DuckDB's global state apart under the threads that are using it:
    /// measured, 27 of 30 processes that called exit() while sessions captured state and ran
    /// statements ended with a segmentation fault. So before that happens (`atexit`) every
    /// instance is brought to a halt: what runs is interrupted, and each queue is held once
    /// its statement has ended. Bounded: a statement that will not end within three seconds
    /// is left alone.
    /// (The instances and the syntax objects are known to `ExitGuard` themselves: an
    /// instance can outlive the engine that opened it.)

    /// For the app's own way out (a quit, a relaunch for an update), to be called BEFORE
    /// exit(), on any thread: brings everything of the engine in this process to a halt,
    /// as the handler at exit does, but while all of DuckDB is still whole. Start-up work
    /// that is under way is waited for (at most `seconds`), what runs is interrupted, every
    /// queue is held; nothing begins afterwards. Nothing is closed: the files are as after a
    /// crash, which the next launch reads (a write-ahead log) or sweeps (an ephemeral result
    /// store). After `shutdown()` has been awaited there is nothing left for it to do; it is
    /// for the quit that cannot wait for that. The process must exit afterwards.
    public static func haltForExit(within seconds: Double = 3) {
        ExitGuard.shared.run(within: seconds)
    }

    public var libraryVersion: String {
        let version = Native.libraryVersion
        return version.hasPrefix("v") ? String(version.dropFirst()) : version
    }

    /// One spelling per file: symbolic links resolved, also for a file that does not exist yet.
    static func key(_ file: URL) -> String {
        let directory = file.deletingLastPathComponent().resolvingSymlinksInPath()
        return directory.appendingPathComponent(file.lastPathComponent).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// The names of the databases of the instances that are open, lower case.
    func openDatabaseNames() -> Set<String> {
        let open = lock.withLock { instances.values.compactMap { $0.instance } }
        return Set(open.map { $0.databaseName.lowercased() })
    }
    /// Not a word of SQL that would have to be quoted to be a name.
    func localSyntaxIsPlainName(_ name: String) -> Bool {
        let tokens = syntax.tokens(in: "ATTACH 'x' AS \(name)")
        return tokens.count == 4 && syntax.syntaxError(in: "ATTACH 'x' AS \(name)") == nil
    }

    public func openInstance(at file: URL) -> Instance? {
        lock.lock(); defer { lock.unlock() }
        return holders(of: LocalEngine.key(file)).first
    }

    /// Which file a path is on its volume, whatever it is called: a file has one of these and may have several
    /// names (hard links). `nil` for a file that is not there.
    static func identity(of path: String) -> String? {
        var status = stat()
        guard stat(path, &status) == 0 else { return nil }
        return "\(status.st_dev):\(status.st_ino)"
    }

    /// The instances that have the file, as their own database or attached: under this path, or under another
    /// name of the same file. (With the lock held.)
    private func holders(of path: String) -> [LocalInstance] {
        var found = [instances[path]?.instance, attached[path]?.instance].compactMap { $0 }
        guard found.isEmpty, let identity = LocalEngine.identity(of: path) else { return found }
        for (other, holder) in instances where other != path { if let instance = holder.instance, LocalEngine.identity(of: other) == identity { found.append(instance) } }
        for (other, holder) in attached where other != path { if let instance = holder.instance, LocalEngine.identity(of: other) == identity { found.append(instance) } }
        return found
    }

    /// The files that instances have attached (ATTACH), by resolved path: a file is in one
    /// instance of the engine only, as its own database or attached (DuckDB does not stop two
    /// instances of one process from writing the same file).
    private var attached: [String: WeakInstance] = [:]
    /// The instance other than `asker` that has the file, as its own database or attached.
    func holder(of path: String, otherThan asker: LocalInstance?) -> LocalInstance? {
        lock.withLock {
            holders(of: path).first { $0 !== asker }
        }
    }
    func setAttached(_ paths: Set<String>, of instance: LocalInstance) {
        lock.withLock {
            attached = attached.filter { $0.value.instance != nil && $0.value.instance !== instance }
            for path in paths where attached[path] == nil { attached[path] = WeakInstance(instance: instance) }
        }
    }

    public func open(_ location: DatabaseLocation, options: InstanceOptions) async throws -> Instance {
        var key: String?
        if let file = location.fileURL {
            let path = LocalEngine.key(file)
            key = path
            // The place is taken before the file is opened, so that two opens at once cannot both win.
            let taken: Bool = lock.withLock {
                if !holders(of: path).isEmpty || reserved.contains(path) { return true }
                // (One that is being opened this moment under another name of the file.)
                if let identity = LocalEngine.identity(of: path), reserved.contains(where: { LocalEngine.identity(of: $0) == identity }) { return true }
                reserved.insert(path)
                return false
            }
            if taken { throw EngineError.alreadyOpen(file) }
        }
        lock.withLock { opening += 1 }
        defer { lock.withLock { opening -= 1; if let key { _ = reserved.remove(key) } } }
        let configuration = self.configuration
        let syntax = localSyntax
        let instance: LocalInstance = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                // Known to the exit handler from the moment it exists: the handler waits for an
                // opening that is under way, and then finds the instance among the ones to halt.
                continuation.resume(with: Result { try ExitGuard.shared.during {
                    let instance = try LocalInstance(engine: self, location: location, path: key, options: options, configuration: configuration, syntax: syntax)
                    ExitGuard.shared.watch(instance)
                    return instance
                } })
            }
        }
        lock.withLock {
            if let key { instances[key] = WeakInstance(instance: instance) }
            everyInstance.append(WeakInstance(instance: instance))
        }
        return instance
    }
    private var reserved: Set<String> = []
    /// Calls of `open` that have not returned yet: `shutdown` waits for them.
    private var opening = 0
    var isOpening: Bool { lock.withLock { opening > 0 } }

    /// The files of the result stores that open instances of this engine are using.
    private var stores: Set<String> = []
    func storesInUse() -> Set<String> { lock.withLock { stores } }
    /// Claims a store file for an instance; false when another instance of this engine has it.
    func claimStore(_ path: String) -> Bool { lock.withLock { stores.insert(path).inserted } }
    func releaseStore(_ path: String) { lock.withLock { _ = stores.remove(path) } }
    /// Runs `body` (which deletes the store's files) unless an instance has claimed the store,
    /// and keeps instances from claiming it meanwhile: an open and a clean-up cannot cross.
    func ifUnclaimed(_ path: String, _ body: () -> Void) -> Bool {
        lock.withLock {
            if stores.contains(path) { return false }
            body()
            return true
        }
    }

    func forget(path: String, instance: LocalInstance) {
        lock.lock(); defer { lock.unlock() }
        if instances[path]?.instance === instance || instances[path]?.instance == nil { instances[path] = nil }
    }
}

/// One open database with its helper connections and its result store.
final class LocalInstance: Instance, @unchecked Sendable {
    let location: DatabaseLocation
    let isReadOnly: Bool
    private(set) var databaseName: String = "memory"
    let syntax: LocalSyntax
    let configuration: LocalEngine.Configuration
    private(set) weak var engine: LocalEngine?
    let path: String?

    let database: NativeDatabase
    /// Catalog, suggestions, extensions: the engine's own questions to the user's database.
    let meta: Worker

    /// The result store is a DuckDB instance of its own, with the store's file attached: the
    /// user's statements cannot see it, detach it, change its settings or be held up by it,
    /// and a result can be kept whatever the user's transaction is doing. Rows get there
    /// through the C API (NativeStream.swift). The workers below are connections of it.
    let storeDatabase: NativeDatabase
    private let storeTemporaryDirectory: URL
    /// The store's bookkeeping (the list of kept results).
    let storeMeta: Worker
    /// Pages of results.
    let reader: Worker

    /// The attached database that holds the rows of results. Not shown in the catalog.
    static let storeName = "__duckdb_app_results"
    private var storeFile: URL
    private(set) var resultStoreState: ResultStoreState = .ephemeral
    /// Whether results that are run are kept in the store beyond this instance.
    var keepsResults: Bool { resultStoreState == .persistent }
    private var storeIdentity: String?
    /// The tables of kept results that have a handle right now, so that every handle of one
    /// result shares one StoreTable (and the table is dropped once, when it is disposed of).
    private var keptTables: [String: WeakTable] = [:]
    private struct WeakTable { weak var table: StoreTable? }
    let lock = NSLock()
    // Insertion order, on for as long as a query runs (LocalSession.run): a setting of the whole instance, so
    // counted here. The first query that finds it off switches it on, the last one to end switches it off again;
    // each for itself, one that ended put it back under another that was still being read.
    private let orderLock = NSLock()
    private var orderHolds = 0
    private var orderHoldsBegun = 0

    /// True when the person has insertion order off and it is now on for this query: to be released.
    func holdInsertionOrder(on connection: NativeConnection) -> Bool {
        orderLock.withLock {
            if orderHolds == 0 {
                guard (try? connection.execute("SELECT current_setting('preserve_insertion_order')::VARCHAR"))?.cells.first == "false",
                      (try? connection.execute("SET preserve_insertion_order = true")) != nil else { return false }
                orderHoldsBegun += 1
            }
            orderHolds += 1
            return true
        }
    }

    func releaseInsertionOrder(on connection: NativeConnection) {
        orderLock.withLock {
            orderHolds -= 1
            if orderHolds == 0 { _ = try? connection.execute("SET preserve_insertion_order = false") }
        }
    }

    /// Whether it is on for a query right now, and how often that began: what is read of the setting between
    /// two looks that differ, or while it is held, is the engine's value for the moment and not the person's.
    var insertionOrderHold: (isHeld: Bool, begun: Int) { orderLock.withLock { (orderHolds > 0, orderHoldsBegun) } }

    // Putting a state back (LocalSessionState.swift).
    var restoresRunning = 0
    var restoreListeners: [UUID: AsyncStream<RestoreEvent>.Continuation] = [:]
    var restoreWaiters: [CheckedContinuation<Void, Never>] = []
    var restoreWorker: Worker?
    var defaultSettingsCache: (extensions: [String], values: [String: String])?
    private var sessions: [WeakSession] = []
    /// The sessions that are closing their connections, each behind whatever it was doing: `close` waits for them.
    let sessionsClosing = DispatchGroup()
    private struct WeakSession { weak var session: LocalSession? }
    private var closed = false

    private lazy var localCatalog = LocalCatalog(instance: self)
    private lazy var localCompletion = LocalCompletion(instance: self)
    private lazy var localExtensions = LocalExtensions(instance: self)
    var catalog: Catalog { localCatalog }
    var completion: Completion { localCompletion }
    var extensions: Extensions { localExtensions }

    let options: InstanceOptions
    /// The directory of temporary files of a database in memory; nil for a database file.
    private let temporaryDirectory: URL?
    /// Sorting and statistics of results: long passes that must not hold up paging.
    let analysis: Worker
    /// Dropping the tables of results that were let go of, and the checkpoints after it.
    let janitor: Worker
    /// Sorting results: on its own, so that a sort does not wait for statistics.
    let sorter: Worker
    /// Sees which extensions were installed or loaded.
    let extensionWatcher: ExtensionWatcher
    func extensionChanges() -> AsyncStream<ExtensionChange> { extensionWatcher.stream() }

    /// A further connection with its own queue (for INSTALL and UPDATE, which can take long).
    func makeWorker(label: String) throws -> Worker {
        try ExitGuard.shared.during {
            let worker = Worker(try database.connect(), label: label)
            do { _ = try worker.connection.execute("SET errors_as_json = true") } catch let error as NativeError {
                throw EngineError.failed(SQLErrorParser.parse(error.text, sql: "").description)
            }
            // (Not for an instance that is closed or closing: `close` closes the connections it knows, and one made
            // behind its back kept the database, and its file, open after the close had returned.)
            let late: Bool = lock.withLock {
                if closed { return true }
                extraWorkers.append(worker)
                return false
            }
            if late {
                worker.connection.close()
                throw EngineError.closed
            }
            return worker
        }
    }
    private var extraWorkers: [Worker] = []

    init(engine: LocalEngine, location: DatabaseLocation, path: String?, options: InstanceOptions, configuration: LocalEngine.Configuration, syntax: LocalSyntax) throws {
        self.engine = engine
        self.location = location
        self.path = path
        self.isReadOnly = options.readOnly && path != nil
        self.syntax = syntax
        self.configuration = configuration
        self.options = options

        var settings: [(String, String)] = []
        if isReadOnly { settings.append(("access_mode", "READ_ONLY")) }
        settings.append(("autoinstall_known_extensions", options.autoinstallExtensions ? "true" : "false"))
        settings.append(("autoload_known_extensions", options.autoloadExtensions ? "true" : "false"))
        if let directory = options.extensionDirectory { settings.append(("extension_directory", directory.path)) }
        settings.append(("enable_external_file_cache", options.remoteFileCache ? "true" : "false"))
        settings.append(("external_file_cache_spill", options.remoteFileCache && options.spillRemoteFileCache ? "true" : "false"))
        // Temporary files: never ".tmp" in the working directory. A database in memory gets a
        // directory of its own (made by DuckDB when it first needs it, removed with the
        // instance); a database file keeps DuckDB's "<file>.tmp" beside it.
        if path == nil {
            let directory = configuration.temporaryRoot.appendingPathComponent("tmp-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: configuration.temporaryRoot, withIntermediateDirectories: true)
            settings.append(("temp_directory", directory.path))
            temporaryDirectory = directory
        } else {
            temporaryDirectory = nil
        }
        // A cap, so that spilling cannot fill the disk (DuckDB's own default is 90% of what is free).
        var limit = options.temporaryStorageLimit
        if limit == nil {
            let volume = path.map { URL(fileURLWithPath: $0).deletingLastPathComponent() } ?? configuration.temporaryRoot
            let free = DiskSpace.available(at: volume) ?? 0
            limit = max(1 << 30, Int(free / 10))
        }
        settings.append(("max_temp_directory_size", "\(max(1, limit! >> 20))MiB"))
        if options.keepTransactionOnSyntaxErrors {
            settings.append(("default_transaction_invalidation_policy", "SYNTACTIC_ERRORS_DO_NOT_INVALIDATE"))
        }
        settings += configuration.threadSettings
        for (name, value) in options.settings.sorted(by: { $0.key < $1.key }) { settings.append((name, value)) }
        do {
            database = try NativeDatabase(path: path, settings: settings)
        } catch let error as NativeOpenError {
            throw EngineError.cannotOpen(message: error.message, readOnlyWouldWork: error.message.contains("read-only mode"))
        }
        meta = Worker(try database.connect(), label: "meta")
        // The store's instance: nothing of the user's reaches it, so DuckDB's own settings hold
        // there (results are paged in the order they were written, whatever a session has set).
        // Its temporary files (sorting a large result) beside the others, under the same cap;
        // a quarter of the memory, so that the two instances do not both plan with all of it.
        storeTemporaryDirectory = configuration.temporaryRoot.appendingPathComponent("tmp-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)-store", isDirectory: true)
        try? FileManager.default.createDirectory(at: configuration.temporaryRoot, withIntermediateDirectories: true)
        let storeMemory = max(1 << 30, Int(ProcessInfo.processInfo.physicalMemory / 4))
        do {
            storeDatabase = try NativeDatabase(path: nil, settings: [
                ("temp_directory", storeTemporaryDirectory.path), ("max_temp_directory_size", "\(max(1, limit! >> 20))MiB"), ("memory_limit", "\(storeMemory >> 20)MiB"),
                ("autoinstall_known_extensions", "false"), ("autoload_known_extensions", "false"),
            ] + configuration.threadSettings)
        } catch let error as NativeOpenError {
            database.close()
            throw EngineError.failed(error.message)
        }
        storeMeta = Worker(try storeDatabase.connect(), label: "storeMeta")
        reader = Worker(try storeDatabase.connect(), label: "reader")
        analysis = Worker(try storeDatabase.connect(), label: "analysis")
        janitor = Worker(try storeDatabase.connect(), label: "janitor")
        sorter = Worker(try storeDatabase.connect(), label: "sorter")
        extensionWatcher = ExtensionWatcher(meta: meta)

        // (A folder that cannot be made is found out below, where the store is attached.)
        try? FileManager.default.createDirectory(at: configuration.resultStoreDirectory, withIntermediateDirectories: true)
        storeFile = ResultStoreFiles.ephemeralFile(in: configuration.resultStoreDirectory)
        do {
            for connection in [meta.connection, storeMeta.connection, reader.connection, analysis.connection, janitor.connection, sorter.connection] { _ = try connection.execute("SET errors_as_json = true") }
            try attachStore(engine: engine, key: options.resultStoreKey)
            databaseName = try meta.connection.execute("SELECT current_database()").cells.first.flatMap { $0 } ?? "memory"
            extensionWatcher.prime()
            // An extension brings functions: what sessions know about functions is read again.
            extensionWatcher.onChange = { [weak self] in self?.catalogMayHaveChanged() }
        } catch let error as NativeError {
            database.close()
            storeDatabase.close()
            throw EngineError.failed(SQLErrorParser.parse(error.text, sql: "").description)
        }
    }

    /// A connection of the store's instance, for a session to write its results with.
    func storeConnection() throws -> NativeConnection {
        try ExitGuard.shared.during {
            let connection = try storeDatabase.connect()
            do { _ = try connection.execute("SET errors_as_json = true") } catch let error as NativeError {
                throw EngineError.failed(SQLErrorParser.parse(error.text, sql: "").description)
            }
            return connection
        }
    }

    /// Attaches the result store: the persistent one of the key if there is a key and the
    /// store can be had, else one that goes with this instance. A persistent store that
    /// cannot be used never fails the open.
    private func attachStore(engine: LocalEngine, key: ResultStoreKey?) throws {
        // (READ_WRITE said aloud: beside a read-only main database an attached one would be read-only as well.)
        func attach(_ file: URL) throws {
            _ = try storeMeta.connection.execute("ATTACH \(sqlLiteral(file.path)) AS \(LocalInstance.storeName) (READ_WRITE)")
        }
        var identity: String?
        switch key {
        case .database?: identity = path.map { "file:" + $0 }
        case .named(let name)?: identity = "name:" + name
        case nil: identity = nil
        }
        if let identity {
            let file = ResultStoreFiles.file(for: identity, in: configuration.resultStoreDirectory)
            if !engine.claimStore(file.path) {
                resultStoreState = .fallback(reason: "The result store of this database is in use by another window.")
            } else {
                var failure: String?
                // Twice: a store that does not open (damaged, or written by a newer DuckDB) is
                // deleted and started empty. One that somebody else holds is left alone.
                for attempt in 0..<2 {
                    do {
                        try attach(file)
                        do {
                            try ResultStoreSchema.tidy(storeMeta.connection)
                        } catch {
                            _ = try? storeMeta.connection.execute("DETACH \(LocalInstance.storeName)")
                            throw error
                        }
                        failure = nil
                        break
                    } catch let error as NativeError {
                        failure = SQLErrorParser.parse(error.text, sql: "").description
                        if failure?.contains("Could not set lock") == true || failure?.contains("Conflicting lock") == true || attempt == 1 { break }
                        ResultStoreFiles.remove(file)
                    }
                }
                if let failure {
                    engine.releaseStore(file.path)
                    resultStoreState = .fallback(reason: failure)
                } else {
                    storeFile = file
                    storeIdentity = identity
                    resultStoreState = .persistent
                    ResultStoreFiles.writeSidecar(of: file, identity: identity, databasePath: path, engineVersion: Native.libraryVersion)
                    return
                }
            }
        }
        do {
            try attach(storeFile)
        } catch let error as NativeError {
            // No place on disk for results: they are held in memory, as the rows of a database in memory are.
            // (Only where the folder is the trouble: any other failure is the open's.)
            let directory = configuration.resultStoreDirectory.path
            var isDirectory: ObjCBool = false
            let usable = FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory) && isDirectory.boolValue && FileManager.default.isWritableFile(atPath: directory)
            guard !usable else { throw error }
            _ = try storeMeta.connection.execute("ATTACH ':memory:' AS \(LocalInstance.storeName)")
            resultStoreState = .inMemory(reason: SQLErrorParser.parse(error.text, sql: "").description)
        }
    }

    func remoteCacheStatistics() async -> RemoteCacheStatistics {
        guard !isClosed else { return RemoteCacheStatistics(bytes: 0, files: 0) }
        let rows = try? await meta.perform { try $0.execute("SELECT coalesce(sum(nr_bytes), 0)::VARCHAR, count(DISTINCT path)::VARCHAR FROM duckdb_external_file_cache() WHERE loaded AND path LIKE '%://%'") }
        return RemoteCacheStatistics(bytes: Int(rows?.cell(0, 0) ?? "") ?? 0, files: Int(rows?.cell(0, 1) ?? "") ?? 0)
    }

    func clearRemoteCache() async {
        guard !isClosed, options.remoteFileCache else { return }
        // Switching the cache off drops what it holds; on again, it starts empty.
        _ = try? await meta.perform { connection in
            _ = try connection.execute("SET GLOBAL enable_external_file_cache = false")
            _ = try connection.execute("SET GLOBAL enable_external_file_cache = true")
        }
    }

    /// The catalog as the suggestions last saw it; read again after a statement that may have changed it.
    private var catalogCache: CatalogSnapshot?
    func catalogMayHaveChanged() { lock.withLock { catalogCache = nil; generation += 1 } }
    /// Goes up whenever the catalog may have changed: what sessions keep about it is read again.
    var catalogGeneration: Int { lock.withLock { generation } }
    private var generation = 0
    func catalogForSuggestions() async -> CatalogSnapshot {
        if let cached = lock.withLock({ catalogCache }) { return cached }
        let fresh = (try? await localCatalog.snapshot()) ?? .empty
        lock.withLock { catalogCache = fresh }
        return fresh
    }

    /// The attached databases that are not DuckDB's own (Postgres, MySQL, SQLite, MotherDuck,
    /// ...), lower case: a preview of their tables would be a query on a server. Kept up to
    /// date by the sessions after statements that can attach or detach.
    private var foreign: Set<String> = []
    var foreignDatabases: Set<String> {
        get { lock.withLock { foreign } }
        set { lock.withLock { foreign = newValue } }
    }
    func refreshForeignDatabases(_ connection: NativeConnection) {
        guard let rows = try? connection.execute("SELECT lower(database_name), type, coalesce(path, '') FROM duckdb_databases() WHERE NOT internal AND database_name <> \(sqlLiteral(LocalInstance.storeName))") else { return }
        var foreign: Set<String> = [], files: Set<String> = []
        for row in 0..<rows.rowCount {
            if rows.cell(row, 1) != "duckdb" { foreign.insert(rows.cell(row, 0) ?? "") }
            // The files that are attached beside the instance's own database: no other instance may have them.
            if let file = rows.cell(row, 2), !file.isEmpty, !file.contains("://") {
                let key = LocalEngine.key(URL(fileURLWithPath: file))
                if key != path { files.insert(key) }
            }
        }
        foreignDatabases = foreign
        engine?.setAttached(files, of: self)
    }
    /// The instance of this engine, other than this one, that has the file.
    func otherHolder(of file: URL) -> LocalInstance? { engine?.holder(of: LocalEngine.key(file), otherThan: self) }

    var sourceFingerprint: String? {
        guard let path else { return nil }
        return [path, path + ".wal"].map { file -> String in
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: file) else { return "-" }
            let size = (attributes[.size] as? Int) ?? 0
            let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            return "\(size)@\(String(format: "%.3f", modified))"
        }.joined(separator: "/")
    }

    /// The one StoreTable of a kept result's table (made if no handle has it right now).
    func keptTable(_ name: String, byteSize: Int) -> StoreTable {
        lock.withLock {
            if let existing = keptTables[name]?.table { return existing }
            let table = StoreTable(instance: self, name: name, byteSize: byteSize, kept: true)
            keptTables = keptTables.filter { $0.value.table != nil }
            keptTables[name] = WeakTable(table: table)
            return table
        }
    }

    func persistedResults() async throws -> [PersistedResult] {
        guard !isClosed else { throw EngineError.closed }
        guard keepsResults else { return [] }
        let kept: [KeptResult] = try await storeMeta.perform { connection in
            do { return ResultStoreSchema.read(try connection.execute(ResultStoreSchema.select)) } catch let error as NativeError {
                throw EngineError.sql(SQLErrorParser.parse(error.text, sql: ""))
            }
        }
        return kept.map { item in
            let table = keptTable(item.table, byteSize: item.byteSize)
            let handle = StoreResult(instance: self, data: table, columns: item.columns, storeColumns: item.storeColumns, rowCount: item.rowCount,
                                     isComplete: item.isComplete, persistentID: item.id)
            return PersistedResult(id: item.id, createdAt: item.createdAt, statement: item.statement, elapsed: item.elapsed, rowCount: item.rowCount, isComplete: item.isComplete,
                                   approximateByteSize: item.byteSize, clientInfo: item.clientInfo, sourceFingerprint: item.fingerprint, handle: handle)
        }
    }

    func setClientInfo(_ info: String?, forResult id: UUID) async throws {
        guard !isClosed, keepsResults else { throw EngineError.closed }
        let sql = "UPDATE \(ResultStoreSchema.table) SET client_info = \(info.map(sqlLiteral) ?? "NULL") WHERE id = \(sqlLiteral(id.uuidString)) RETURNING id"
        let found: Bool = try await storeMeta.perform { connection in
            do { return try connection.execute(sql).rowCount > 0 } catch let error as NativeError {
                throw EngineError.sql(SQLErrorParser.parse(error.text, sql: ""))
            }
        }
        if !found { throw EngineError.closed }
    }

    /// A kept result was disposed of: its row goes now, its table when the last handle lets go.
    func forgetKept(_ id: UUID) {
        storeMeta.queue.async { [storeMeta] in
            _ = try? storeMeta.connection.execute("DELETE FROM \(ResultStoreSchema.table) WHERE id = \(sqlLiteral(id.uuidString))")
        }
    }

    func newSession() throws -> Session {
        // (A connection is made and set up on the caller's thread: the exit handler waits for that.)
        try ExitGuard.shared.during {
            lock.lock(); defer { lock.unlock() }
            guard !closed else { throw EngineError.closed }
            ExitGuard.shared.used()
            let session = try LocalSession(instance: self, connection: database.connect(), number: sessions.count + 1)
            sessions.removeAll { $0.session == nil }
            sessions.append(WeakSession(session: session))
            return session
        }
    }

    /// A name for a new table in the result store.
    func newStoreTable(_ prefix: String = "r") -> String {
        prefix + "_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }
    static func storeTable(_ name: String) -> String { "\(storeName).main.\(name)" }

    /// Drops a table of the store, some time soon. Never fails.
    ///
    /// The checkpoint after it is what gives the table's blocks back: DuckDB reuses the blocks
    /// of a dropped table only after a checkpoint (measured: without it, creating and dropping
    /// a 138 MiB result twice left a 276 MiB file; with it the file stayed at 138 MiB and was
    /// cut back). It takes milliseconds; when another connection is in the middle of writing
    /// a result it is refused, and the next drop's checkpoint does the work.
    func dropStoreTable(_ name: String) {
        lock.withLock { spaceToGiveBack = true }
        janitor.queue.async { [self] in
            _ = try? janitor.connection.execute("DROP TABLE IF EXISTS \(LocalInstance.storeTable(name))")
            giveSpaceBack()
        }
    }
    /// On the janitor's queue: the checkpoint that frees dropped tables' blocks, if one is due.
    private func giveSpaceBack() {
        guard lock.withLock({ spaceToGiveBack }) else { return }
        if (try? janitor.connection.execute("CHECKPOINT \(LocalInstance.storeName)")) != nil {
            lock.withLock { spaceToGiveBack = false }
        }
    }
    /// A statement that wrote to the store has ended: a checkpoint that was refused while it ran can be made now.
    func storeIsQuiet() {
        guard lock.withLock({ spaceToGiveBack && !closed }) else { return }
        janitor.queue.async { [self] in giveSpaceBack() }
    }
    private var spaceToGiveBack = false

    /// About the bytes a table of the store takes in the store's file: the blocks it has, or
    /// while it is too small to have blocks of its own an estimate from rows and columns.
    static func storeTableBytes(_ connection: NativeConnection, table: String, rows: Int, columns: Int) -> Int {
        let estimate = max(1, rows) * max(1, columns) * 12
        // Looking at the blocks costs about a millisecond per hundred row groups: not worth it for small results.
        guard rows > 50_000 else { return estimate }
        let sql = "SELECT (count(DISTINCT block_id) FILTER (persistent))::VARCHAR FROM pragma_storage_info(\(sqlLiteral(storeTable(table))))"
        guard let blocks = (try? connection.execute(sql))?.cells.first.flatMap({ $0 }).flatMap({ Int($0) }), blocks > 0 else { return estimate }
        return blocks * 262_144
    }

    /// The size of the store's file and its write-ahead log right now.
    var storeFileBytes: Int {
        ["", ".wal"].reduce(0) { $0 + (((try? FileManager.default.attributesOfItem(atPath: storeFile.path + $1))?[.size] as? Int) ?? 0) }
    }
    /// Free bytes on the volume of the result store.
    var freeDiskSpace: Int {
        DiskSpace.available(at: configuration.resultStoreDirectory).map { Int($0) } ?? .max
    }

    var resultStoreByteSize: Int {
        var total = 0
        for suffix in ["", ".wal"] {
            if let size = (try? FileManager.default.attributesOfItem(atPath: storeFile.path + suffix))?[.size] as? Int { total += size }
        }
        return total
    }

    var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed }
    /// A session of this instance is running something, or has a transaction open.
    var hasWorkInProgress: Bool {
        let open = lock.withLock { sessions.compactMap { $0.session } }
        return open.contains { $0.isBusy || $0.isInTransaction }
    }

    func close() async {
        // Taking an instance down is work inside DuckDB on this caller's threads and on the
        // instance's queues: the exit handler waits for it. Once the process is leaving, an
        // instance is not closed any more but halted by the handler, as one that is open
        // (it must not count as closed before that is decided, or the handler would pass it by).
        guard ExitGuard.shared.begin() else { return }
        defer { ExitGuard.shared.end() }
        let open: [LocalSession]? = lock.withLock {
            if closed { return nil }
            closed = true
            let open = sessions.compactMap { $0.session }
            sessions = []
            return open
        }
        guard let open else { return }
        for session in open { session.close() }
        extensionWatcher.finish()
        restoreWorker?.connection.interrupt()
        for listener in lock.withLock({ let all = restoreListeners; restoreListeners = [:]; return all }).values { listener.finish() }
        // What was asked of the store before the close is done first (the row of a result that
        // was disposed of a moment ago must be gone before the store is put away; an
        // interrupt would end such a statement).
        _ = try? await storeMeta.perform { _ in }
        _ = try? await janitor.perform { _ in }
        let workers = [meta, storeMeta, reader, analysis, janitor, sorter] + lock.withLock { extraWorkers }
        for worker in [reader, analysis, sorter] + lock.withLock({ extraWorkers }) { worker.connection.interrupt() }
        // After whatever the queues were doing; the sessions' too (a statement that is slow to take the interrupt): the
        // database is closed, its file whole and free, when its last connection is, and not before.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            sessionsClosing.notify(queue: .global(qos: .userInitiated)) { continuation.resume() }
        }
        for worker in workers { _ = try? await worker.perform { $0.close() } }
        database.close()
        storeDatabase.close()
        removeStoreFiles()
        if let path { engine?.forget(path: path, instance: self) }
    }

    /// At exit (see `ExitGuard`): what runs is interrupted, every queue of the instance is
    /// waited for until it has nothing in hand, and then held, so that no thread of the
    /// engine is inside DuckDB, or goes into it, while the process is taken apart. Nothing
    /// is closed or freed: taking DuckDB's objects down at this point runs into the globals
    /// that are already gone (measured: `duckdb_close` in an exit handler crashed in 2 of 30
    /// runs). The files are as after a crash, which DuckDB is built for: a write-ahead log
    /// that the next opening replays; an ephemeral result store that the next launch sweeps.
    func closeForExit(deadline: DispatchTime) {
        let open: [LocalSession]? = lock.withLock {
            if closed { return nil }
            closed = true
            return sessions.compactMap { $0.session }
        }
        guard let open else { return }
        let workers = [meta, storeMeta, reader, analysis, janitor, sorter] + lock.withLock { extraWorkers }
        for session in open { session.haltForExit() }
        for worker in workers { worker.connection.interrupt() }
        for queue in open.map(\.worker.queue) + workers.map(\.queue) {
            let done = DispatchSemaphore(value: 0)
            // The queue stops itself behind what it was doing: nothing after this starts.
            queue.async { queue.suspend(); done.signal() }
            _ = done.wait(timeout: deadline)
        }
    }

    /// An ephemeral store goes with the instance; a persistent one stays and is free for the next.
    private func removeStoreFiles() {
        if let temporaryDirectory { try? FileManager.default.removeItem(at: temporaryDirectory) }
        try? FileManager.default.removeItem(at: storeTemporaryDirectory)
        engine?.setAttached([], of: self)
        if let storeIdentity {
            ResultStoreFiles.writeSidecar(of: storeFile, identity: storeIdentity, databasePath: path, engineVersion: Native.libraryVersion)
            engine?.releaseStore(storeFile.path)
        } else {
            ResultStoreFiles.remove(storeFile)
        }
    }

    deinit {
        // Not closed by its owner: release what can be released without waiting. (Not while
        // the process is leaving: the handler has halted the instance, and nothing is freed then.)
        if !closed, ExitGuard.shared.begin() {
            defer { ExitGuard.shared.end() }
            extensionWatcher.finish()
            for worker in [meta, storeMeta, reader, analysis, janitor, sorter] + extraWorkers { worker.connection.close() }
            database.close()
            storeDatabase.close()
            removeStoreFiles()
        }
    }
}

// MARK: catalog

final class LocalCatalog: Catalog, @unchecked Sendable {
    /// Not kept alive by its catalog: asked after the instance is gone, the catalog says "closed".
    private weak var instance: LocalInstance?
    init(instance: LocalInstance) { self.instance = instance }

    func snapshot() async throws -> CatalogSnapshot {
        guard let instance, !instance.isClosed else { throw EngineError.closed }
        let main = instance.databaseName
        let store = LocalInstance.storeName
        return try await instance.meta.perform { connection in
            func rows(_ sql: String) throws -> NativeRows {
                do { return try connection.execute(sql) } catch let error as NativeError { throw EngineError.sql(SQLErrorParser.parse(error.text, sql: sql)) }
            }
            let hidden = "database_name NOT IN ('system', 'temp', \(sqlLiteral(store))) AND NOT starts_with(database_name, '__duckdb_app_')"
            let databases = try rows("SELECT database_name, path, readonly::VARCHAR FROM duckdb_databases() WHERE NOT internal AND \(hidden)")
            // ("main" counts as internal in every database: the databases are what is filtered.)
            let schemas = try rows("SELECT database_name, schema_name FROM duckdb_schemas() WHERE \(hidden)")
            let tables = try rows("SELECT database_name, schema_name, table_name, estimated_size::VARCHAR, comment FROM duckdb_tables() WHERE NOT internal AND NOT temporary AND \(hidden)")
            let views = try rows("SELECT database_name, schema_name, view_name, comment FROM duckdb_views() WHERE NOT internal AND NOT temporary AND \(hidden)")
            let columns = try rows("SELECT database_name, schema_name, table_name, column_name, data_type, is_nullable::VARCHAR, comment FROM duckdb_columns() WHERE NOT internal AND \(hidden) ORDER BY database_name, schema_name, table_name, column_index")

            struct Key: Hashable { let database: String, schema: String, table: String }
            var columnsOf: [Key: [CatalogColumn]] = [:]
            for row in 0..<columns.rowCount {
                let key = Key(database: columns.cell(row, 0) ?? "", schema: columns.cell(row, 1) ?? "", table: columns.cell(row, 2) ?? "")
                let type = columns.cell(row, 4) ?? ""
                columnsOf[key, default: []].append(CatalogColumn(name: columns.cell(row, 3) ?? "", typeName: type, typeClass: columnClass(ofTypeNamed: type),
                                                                 isNullable: columns.cell(row, 5) != "false", comment: columns.cell(row, 6)))
            }
            struct SchemaKey: Hashable { let database: String, schema: String }
            var tablesOf: [SchemaKey: [CatalogTable]] = [:]
            for row in 0..<tables.rowCount {
                let key = Key(database: tables.cell(row, 0) ?? "", schema: tables.cell(row, 1) ?? "", table: tables.cell(row, 2) ?? "")
                tablesOf[SchemaKey(database: key.database, schema: key.schema), default: []].append(
                    CatalogTable(name: key.table, kind: .table, columns: columnsOf[key] ?? [], estimatedRowCount: tables.cell(row, 3).flatMap { Int($0) }, comment: tables.cell(row, 4)))
            }
            for row in 0..<views.rowCount {
                let key = Key(database: views.cell(row, 0) ?? "", schema: views.cell(row, 1) ?? "", table: views.cell(row, 2) ?? "")
                tablesOf[SchemaKey(database: key.database, schema: key.schema), default: []].append(
                    CatalogTable(name: key.table, kind: .view, columns: columnsOf[key] ?? [], estimatedRowCount: nil, comment: views.cell(row, 3)))
            }
            func byName(_ a: String, _ b: String) -> Bool { a.localizedCaseInsensitiveCompare(b) == .orderedAscending }
            var schemasOf: [String: [CatalogSchema]] = [:]
            for row in 0..<schemas.rowCount {
                let database = schemas.cell(row, 0) ?? "", schema = schemas.cell(row, 1) ?? ""
                let content = (tablesOf[SchemaKey(database: database, schema: schema)] ?? []).sorted { byName($0.name, $1.name) }
                schemasOf[database, default: []].append(CatalogSchema(name: schema, tables: content))
            }
            var result: [CatalogDatabase] = []
            for row in 0..<databases.rowCount {
                let name = databases.cell(row, 0) ?? ""
                let path = databases.cell(row, 1).flatMap { $0.isEmpty ? nil : $0 }
                result.append(CatalogDatabase(name: name, path: path, isReadOnly: databases.cell(row, 2) == "true", isMain: name == main,
                                              schemas: (schemasOf[name] ?? []).sorted { byName($0.name, $1.name) }))
            }
            result.sort { $0.isMain != $1.isMain ? $0.isMain : byName($0.name, $1.name) }
            return CatalogSnapshot(databases: result)
        }
    }

    func fingerprint() async throws -> String {
        guard let instance, !instance.isClosed else { throw EngineError.closed }
        // (And not the file a save is being written to.)
        let hidden = "database_name NOT IN ('system', 'temp', \(sqlLiteral(LocalInstance.storeName))) AND NOT starts_with(database_name, '__duckdb_app_')"
        // Order does not matter and nothing is built: a sum of hashes per kind of entry.
        let sql = """
            SELECT (SELECT count(*)::VARCHAR || ':' || coalesce(sum(hash(database_name, coalesce(path, ''), readonly))::VARCHAR, '') FROM duckdb_databases() WHERE NOT internal AND \(hidden)) || '/' ||
                   (SELECT count(*)::VARCHAR || ':' || coalesce(sum(hash(database_name, schema_name))::VARCHAR, '') FROM duckdb_schemas() WHERE \(hidden)) || '/' ||
                   (SELECT count(*)::VARCHAR || ':' || coalesce(sum(hash(database_name, schema_name, view_name, coalesce(comment, '')))::VARCHAR, '') FROM duckdb_views() WHERE NOT internal AND NOT temporary AND \(hidden)) || '/' ||
                   (SELECT coalesce(sum(hash(database_name, schema_name, table_name, comment))::VARCHAR, '') FROM duckdb_tables() WHERE NOT internal AND NOT temporary AND comment IS NOT NULL AND \(hidden)) || '/' ||
                   (SELECT count(*)::VARCHAR || ':' || coalesce(sum(hash(database_name, schema_name, table_name, column_name, column_index, data_type, is_nullable, coalesce(comment, '')))::VARCHAR, '') FROM duckdb_columns() WHERE NOT internal AND \(hidden))
            """
        return try await instance.meta.perform { connection in
            do { return try connection.execute(sql).cells.first.flatMap { $0 } ?? "" } catch let error as NativeError { throw EngineError.sql(SQLErrorParser.parse(error.text, sql: sql)) }
        }
    }

    func definition(database: String, schema: String, name: String) async throws -> String? {
        guard let instance, !instance.isClosed else { throw EngineError.closed }
        let place = "database_name = \(sqlLiteral(database)) AND schema_name = \(sqlLiteral(schema))"
        let sql = "SELECT sql FROM duckdb_tables() WHERE \(place) AND table_name = \(sqlLiteral(name)) UNION ALL SELECT sql FROM duckdb_views() WHERE \(place) AND view_name = \(sqlLiteral(name)) LIMIT 1"
        return try await instance.meta.perform { connection in
            do { return try connection.execute(sql).cells.first.flatMap { $0 } } catch let error as NativeError { throw EngineError.sql(SQLErrorParser.parse(error.text, sql: sql)) }
        }
    }

    func functions(named name: String) async throws -> [FunctionSignature] {
        guard let instance, !instance.isClosed else { throw EngineError.closed }
        // (Lists as text with a separator that no name has; a missing type as an empty text, so that names and types stay side by side.)
        let sql = """
            SELECT function_name, function_type, schema_name,
                   array_to_string(list_transform(parameters, lambda p: coalesce(p, '')), chr(31)),
                   array_to_string(list_transform(parameter_types, lambda t: coalesce(t, '')), chr(31)),
                   varargs, return_type, description, array_to_string(examples, chr(30)), extension_name
            FROM duckdb_functions() WHERE lower(function_name) = lower(\(sqlLiteral(name)))
            ORDER BY function_type, len(parameters), function_oid
            """
        let rows: [[String?]] = try await instance.meta.perform { connection in try connection.rows(sql) }
        var found: [FunctionSignature] = []
        for row in rows {
            let kind: FunctionSignature.Kind
            switch row[1] ?? "" {
            case "scalar": kind = .scalar
            case "aggregate": kind = .aggregate
            case "table": kind = .table
            case "macro": kind = .macro
            case "table_macro": kind = .tableMacro
            case "pragma": kind = .pragma
            default: continue
            }
            let names = (row[3] ?? "").isEmpty ? [] : (row[3] ?? "").components(separatedBy: "\u{1F}")
            let types = (row[4] ?? "").components(separatedBy: "\u{1F}")
            let parameters = names.enumerated().map { index, name in
                FunctionParameter(name: name.hasPrefix("'") && name.hasSuffix("'") && name.count > 1 ? String(name.dropFirst().dropLast()) : name,
                                  type: types.indices.contains(index) && !types[index].isEmpty ? types[index] : nil)
            }
            found.append(FunctionSignature(name: row[0] ?? name, kind: kind, parameters: parameters, varargs: row[5], returnType: row[6], description: row[7],
                                           examples: (row[8] ?? "").isEmpty ? [] : (row[8] ?? "").components(separatedBy: "\u{1E}"), schema: row[2] ?? "main",
                                           extensionName: row[9].flatMap { $0.isEmpty ? nil : $0 }))
        }
        // The named arguments of table functions: what all ways of calling one have in common
        // at the end, when they differ before it; for a single way, a function that reads files.
        let tables = found.indices.filter { found[$0].kind == .table }
        if tables.count > 1 {
            let lists = tables.map { found[$0].parameters }
            var shared = 0
            while let first = lists.first, shared < (lists.map(\.count).min() ?? 0),
                  lists.allSatisfy({ $0[$0.count - 1 - shared] == first[first.count - 1 - shared] }) { shared += 1 }
            // (Functions whose ways differ only in length, like range(stop) and range(start, stop), share an end by chance: nothing is named there.)
            if shared > 0, lists.allSatisfy({ $0.count > shared }) {
                for index in tables {
                    found[index].namedParameters = Array(found[index].parameters.suffix(shared))
                    found[index].parameters.removeLast(shared)
                }
            }
        } else if let only = tables.first, found[only].parameters.count > 1, PreviewPolicy.defaultFileFunctions.contains(found[only].name.lowercased()) {
            found[only].namedParameters = Array(found[only].parameters.dropFirst())
            found[only].parameters = Array(found[only].parameters.prefix(1))
        }
        return found
    }

    func attach(_ file: URL, as alias: String?, readOnly: Bool) async throws {
        guard let instance, !instance.isClosed else { throw EngineError.closed }
        if instance.otherHolder(of: file) != nil { throw EngineError.alreadyOpen(file) }
        var sql = "ATTACH \(sqlLiteral(file.path))"
        if let alias, !alias.isEmpty { sql += " AS \(sqlIdentifier(alias))" }
        if readOnly { sql += " (READ_ONLY)" }
        try await run(sql)
    }

    func detach(_ name: String) async throws {
        guard let instance, !instance.isClosed else { throw EngineError.closed }
        try await run("DETACH \(sqlIdentifier(name))")
    }

    private func run(_ sql: String) async throws {
        guard let instance else { throw EngineError.closed }
        try await instance.meta.perform { connection in
            do { _ = try connection.execute(sql) } catch let error as NativeError { throw EngineError.sql(SQLErrorParser.parse(error.text, sql: sql)) }
            instance.refreshForeignDatabases(connection)
        }
        instance.catalogMayHaveChanged()
    }
}

/// Closes what the engine has open when the process exits; see `LocalEngine.shutdown`.
final class ExitGuard: @unchecked Sendable {
    static let shared = ExitGuard()
    private let lock = NSLock()
    private var instances: [() -> LocalInstance?] = []
    private var syntaxes: [() -> LocalSyntax?] = []
    private var uses = 0

    /// What exit() runs, it runs in the reverse of the order it was registered in, and
    /// DuckDB registers the destructor of a global the first time that global is used (a
    /// map of the grammar's literals when the first statement is parsed, and so on). The
    /// engine's handler has to run before all of them, so it is registered again and again
    /// as the engine is used: when an instance or a session is opened, and every so many
    /// statements. Running it twice does nothing the second time.
    private func install() {
        atexit { ExitGuard.shared.run(within: 3) }
    }
    /// Called as the engine works; registers the handler again now and then.
    func used() {
        let due: Bool = lock.withLock {
            uses += 1
            return uses <= 64 || uses % 64 == 0
        }
        if due { install() }
    }
    func watch(_ instance: LocalInstance) {
        lock.withLock {
            instances.removeAll { $0() == nil }
            instances.append { [weak instance] in instance }
            install()
        }
        // Opened while the process was already leaving (the handler gave up waiting for it):
        // brought to a halt on the spot, since nobody will come by again.
        if isExiting { instance.closeForExit(deadline: .now() + 1) }
    }

    // MARK: work that is on no queue of an instance
    //
    // The handler knows the queues of every instance and holds them. What it could not
    // know of is the work that MAKES those things, and the work that takes them down, on
    // whatever thread: opening an instance (DuckDB opens the database, the result store and
    // nine connections, about 100 ms, on a global queue), making a session, the first
    // syntax object, a throw-away database, closing an instance. Measured before this:
    // with exits spread over the first half second of a process that opens a database,
    // 6 of 62 processes crashed, all between 10 and 80 ms.
    //
    // So such work says so (`during`, or `begin` and `end` around what is asynchronous):
    // the handler waits until none is under way, and none begins once the process is
    // leaving. A thread that asks then is not let in. It sleeps (`during`) or goes without
    // (`begin` is false): nothing it would have made is needed any more.
    private let gate = NSCondition()
    private var working = 0
    private var exiting = false
    var isExiting: Bool { gate.lock(); defer { gate.unlock() }; return exiting }
    private static let depthKey = "org.duckdb.DuckDB.engine.exit-guard.depth"

    /// False when the process is leaving: the caller must not touch DuckDB. True: `end()` must follow.
    func begin() -> Bool {
        gate.lock()
        if exiting { gate.unlock(); return false }
        working += 1
        let first = working == 1
        gate.unlock()
        // The handler has to be registered before this work goes into DuckDB (the very first
        // work of a process is the first syntax object: an exit during it found no handler
        // at all), and again while it is there: see `ticker`.
        if first { install(); ticker.resume() }
        return true
    }
    func end() {
        gate.lock()
        working -= 1
        let last = working == 0
        gate.broadcast()
        gate.unlock()
        if last { ticker.suspend(); install() }
    }
    /// While such work is under way the handler is registered anew every two milliseconds.
    /// exit() runs handlers in the reverse of their registration, and DuckDB registers the
    /// destructor of a global when the global is first used, which is mostly during
    /// start-up: a handler that was registered before the work began would run after those
    /// destructors, with the work's thread still inside DuckDB. (What is left is an exit
    /// within two milliseconds of a global's first use by a thread that then uses it
    /// again; `LocalEngine.haltForExit()`, called before exit(), leaves nothing.)
    private lazy var ticker: Ticker = Ticker { [unowned self] in self.install() }
    private final class Ticker: @unchecked Sendable {
        private let timer: DispatchSourceTimer
        private let lock = NSLock()
        private var running = 0
        init(_ body: @escaping () -> Void) {
            timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "org.duckdb.DuckDB.engine.exit-guard", qos: .userInitiated))
            timer.schedule(deadline: .now(), repeating: .milliseconds(2), leeway: .milliseconds(1))
            timer.setEventHandler(handler: body)
        }
        // (Counted: a begin and an end on two threads can arrive in either order.)
        func resume() { lock.withLock { running += 1; if running == 1 { timer.resume() } } }
        func suspend() { lock.withLock { running -= 1; if running == 0 { timer.suspend() } } }
    }
    /// Runs `body`, which goes into DuckDB on this thread; never while the process is leaving.
    func during<T>(_ body: () throws -> T) rethrows -> T {
        // (Inside another `during` of this thread there is nothing to ask: the handler is waiting for that one.)
        let thread = Thread.current
        let depth = thread.threadDictionary[ExitGuard.depthKey] as? Int ?? 0
        if depth == 0, !begin() {
            // The process is on its way out; this thread has nothing left to do in it.
            while true { sleep(1_000) }
        }
        thread.threadDictionary[ExitGuard.depthKey] = depth + 1
        defer {
            thread.threadDictionary[ExitGuard.depthKey] = depth
            if depth == 0 { end() }
        }
        return try body()
    }
    func watch(_ syntax: LocalSyntax) {
        lock.withLock {
            syntaxes.removeAll { $0() == nil }
            syntaxes.append { [weak syntax] in syntax }
            install()
        }
    }
    private var ran = false
    func run(within seconds: Double) {
        // (Registered many times; done once.)
        let first: Bool = lock.withLock { defer { ran = true }; return !ran }
        guard first else { return }
        let deadline = DispatchTime.now() + seconds
        // From here on nothing new is made or taken down; what is being made is waited for
        // (an instance that was being opened is known to this handler when its opening is over).
        gate.lock()
        exiting = true
        let until = Date(timeIntervalSinceNow: seconds)
        while working > 0, gate.wait(until: until) {}
        gate.unlock()
        let (open, parsers) = lock.withLock { (instances.compactMap { $0() }, syntaxes.compactMap { $0() }) }
        for instance in open { instance.closeForExit(deadline: deadline) }
        for syntax in parsers { syntax.holdForExit(deadline: deadline) }
    }
}
