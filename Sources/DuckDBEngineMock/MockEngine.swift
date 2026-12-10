// The contract of DuckDBEngine with canned data, delays and progress, for building and testing
// the user interface before (and without) a database.
//
// What it does, so that every state of the interface can be reached by typing:
//   - Tokens, statements and statement kinds are the real ones (DuckDB's tokenizer and parser).
//   - A query returns 1,000,000 rows of 30 columns of mixed types; one that mentions
//     `customers` returns 5,000 rows of 6 columns; one that mentions `empty` returns no rows.
//   - A statement that mentions `slow` (or the table `events`) takes `MockEngine.slowSeconds`
//     with steady progress and can be interrupted; one that mentions `stuck` reports no
//     percentage at all (indeterminate).
//   - A statement that mentions `nope` fails with a catalog error on that word; one that
//     mentions `spatial_fn` fails for a missing extension; text that does not parse fails with
//     the parser's own error.
//   - A statement that mentions `inet_fn` (run, preview or check) makes DuckDB "install and
//     load" the extension inet by itself: `Instance.extensionChanges()` reports it, once.
//     Installing or loading through `Extensions` is reported too, without a statement.
//   - Previewing a part of a statement (a CTE, a subquery) works like previewing the statement
//     that produces it; a part that mentions `outer_ref` "depends on the outer query".
//   - INSERT, UPDATE and DELETE report 42 rows; BEGIN, COMMIT and ROLLBACK are followed.
//   - The catalog has three schemas; CREATE TABLE <name> adds a table to `main`.
import DuckDBEngine
import Foundation

public final class MockEngine: Engine, @unchecked Sendable {
    /// How long a "slow" statement runs.
    public var slowSeconds: TimeInterval = 6
    /// A developer's switch, off by default: with it, `Session.pipelineProgress()` returns a
    /// small canned graph while a slow statement runs. The real engine never returns one
    /// (DuckDB has no public interface for it), so nothing that ships may rely on this.
    public var showsPipelineProgress = false
    /// Added to every page, statistics stage and catalog snapshot, to see loading states.
    /// (Read by whatever thread a page or a snapshot is made on while a test sets it: behind a lock of its own.)
    public var latency: TimeInterval {
        get { latencyLock.withLock { latencySeconds } }
        set { latencyLock.withLock { latencySeconds = newValue } }
    }
    private let latencyLock = NSLock()
    private var latencySeconds: TimeInterval = 0.02

    public let libraryVersion = "2.0.1"
    public let syntax: SQLSyntax
    private let lock = NSLock()
    private var instances: [String: MockInstance] = [:]

    public init() {
        // The real tokenizer and parser: they need no database.
        syntax = (try? DuckDBSyntax.make()) ?? NoSyntax()
    }

    public func open(_ location: DatabaseLocation, options: InstanceOptions) async throws -> Instance {
        try await Task.sleep(nanoseconds: UInt64(latency * 1e9))
        if let file = location.fileURL {
            let key = file.standardizedFileURL.path
            let taken = lock.withLock { instances[key] != nil }
            if taken { throw EngineError.alreadyOpen(file) }
            if file.lastPathComponent.contains("locked") {
                throw EngineError.cannotOpen(message: "IO Error: Could not set lock on file \"\(file.path)\": Conflicting lock is held in /usr/local/bin/duckdb (PID 4242) by user duck. However, you would be able to open this database in read-only mode, e.g. by using the -readonly parameter in the CLI. See also https://duckdb.org/docs/current/connect/concurrency", readOnlyWouldWork: !options.readOnly)
            }
            let instance = MockInstance(engine: self, location: location, readOnly: options.readOnly)
            if options.resultStoreKey == .database { instance.storeKey = "file:" + key }
            if case .named(let name)? = options.resultStoreKey { instance.storeKey = "name:" + name }
            lock.withLock { instances[key] = instance }
            return instance
        }
        let instance = MockInstance(engine: self, location: location, readOnly: false)
        if case .named(let name)? = options.resultStoreKey { instance.storeKey = "name:" + name }
        return instance
    }

    public func shutdown() async {
        for instance in lock.withLock({ Array(instances.values) }) { await instance.close() }
    }

    // Scratch databases: paths only, the mock has no files.
    public func newScratchDatabase() throws -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mock-scratch/\(UUID().uuidString)/memory.duckdb")
    }
    public func newScratchDatabase(named name: String) throws -> URL {
        let plain = !name.isEmpty && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") } && !(name.first?.isNumber ?? true)
        guard plain, !["memory", "system", "temp", "main"].contains(name.lowercased()) else { throw EngineError.failed("\(name) cannot be the name of a database.") }
        let taken: Bool = lock.withLock {
            if scratchNames.contains(name.lowercased()) { return true }
            scratchNames.insert(name.lowercased())
            return false
        }
        if taken { throw EngineError.failed("There is a database called \(name) already.") }
        return URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mock-scratch/\(UUID().uuidString)/\(name).duckdb")
    }
    private var scratchNames: Set<String> = []
    /// Closes the instance that has it, as the real engine does; no file is written.
    @discardableResult public func saveScratchDatabase(_ file: URL, to destination: URL, keepingScratch: Bool) async throws -> URL {
        if openInstance(at: destination) != nil { throw EngineError.alreadyOpen(destination) }
        if let instance = openInstance(at: file) { await instance.close() }
        if !keepingScratch { lock.withLock { _ = scratchNames.remove(file.deletingPathExtension().lastPathComponent.lowercased()) } }
        return destination
    }
    public func scratchDatabases() async -> [ScratchDatabase] { [] }
    public func removeScratchDatabase(_ file: URL) async throws {
        if openInstance(at: file) != nil { throw EngineError.alreadyOpen(file) }
    }

    public func resultStoresByteSize() async -> Int { MockStore.shared.bytes }
    @discardableResult public func removeResultStores(unusedForDays: Int?) async -> Int {
        unusedForDays == nil ? MockStore.shared.removeAll() : 0
    }

    public func openInstance(at file: URL) -> Instance? {
        lock.withLock { instances[file.standardizedFileURL.path] }
    }

    func forget(_ instance: MockInstance) {
        guard let file = instance.location.fileURL else { return }
        lock.withLock { instances[file.standardizedFileURL.path] = nil }
    }
}

/// Only if DuckDB's tokenizer could not be started: no tokens, one statement.
private final class NoSyntax: SQLSyntax, @unchecked Sendable {
    func tokens(in text: String) -> [Token] { [] }
    func statements(in text: String) -> [StatementSpan] {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : [StatementSpan(index: 0, range: 0..<(text as NSString).length, text: text)]
    }
    func statement(at offset: Int, in text: String) -> StatementSpan? { statements(in: text).first }
    func kind(of statement: String) -> StatementKind { .select }
    func syntaxError(in text: String) -> SQLError? { nil }
}

final class MockInstance: Instance, @unchecked Sendable {
    let engine: MockEngine
    let location: DatabaseLocation
    let isReadOnly: Bool
    var databaseName: String {
        location.fileURL.map { $0.deletingPathExtension().lastPathComponent } ?? "memory"
    }
    let mockCatalog: MockCatalog
    var catalog: Catalog { mockCatalog }
    private(set) lazy var mockCompletion = MockCompletion(instance: self)
    var completion: Completion { mockCompletion }
    let mockExtensions: MockExtensions
    var extensions: Extensions { mockExtensions }
    private let lock = NSLock()
    private var closed = false
    private var sessions: [MockSession] = []

    init(engine: MockEngine, location: DatabaseLocation, readOnly: Bool) {
        self.engine = engine
        self.location = location
        isReadOnly = readOnly
        mockCatalog = MockCatalog(engine: engine, main: location.fileURL.map { $0.deletingPathExtension().lastPathComponent } ?? "memory",
                                  path: location.fileURL?.path, readOnly: readOnly)
        mockExtensions = MockExtensions(engine: engine)
        mockExtensions.instance = self
    }

    var isClosed: Bool { lock.withLock { closed } }

    private var listeners: [UUID: AsyncStream<ExtensionChange>.Continuation] = [:]
    func extensionChanges() -> AsyncStream<ExtensionChange> {
        AsyncStream { continuation in
            let id = UUID()
            let done: Bool = lock.withLock {
                if closed { return true }
                listeners[id] = continuation
                return false
            }
            if done { continuation.finish(); return }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.withLock { self.listeners[id] = nil }
            }
        }
    }
    /// The "store": what the live results add up to.
    let ledger = MockLedger()
    var resultStoreByteSize: Int { ledger.bytes }

    func remoteCacheStatistics() async -> RemoteCacheStatistics { lock.withLock { remoteCache } }
    func clearRemoteCache() async { lock.withLock { remoteCache = RemoteCacheStatistics(bytes: 0, files: 0) } }
    private var remoteCache = RemoteCacheStatistics(bytes: 212_000_000, files: 14)

    /// The key of the persistent store, when the instance was opened with one.
    var storeKey: String?
    var resultStoreState: ResultStoreState { storeKey == nil ? .ephemeral : .persistent }
    var sourceFingerprint: String? { location.fileURL == nil ? nil : "mock-fingerprint-1" }
    func keep(_ result: MockResult, statement: String, words: Set<String>, elapsed: Double) {
        guard let storeKey else { return }
        let entry = MockStore.Entry(id: UUID(), createdAt: Date(), statement: statement, elapsed: elapsed, words: words, clientInfo: nil)
        MockStore.shared.add(entry, to: storeKey)
        result.kept(as: entry.id, in: storeKey)
    }
    func persistedResults() async throws -> [PersistedResult] {
        guard let storeKey else { return [] }
        return MockStore.shared.entries(storeKey).map { entry in
            let handle = MockResult.make(for: entry.words, engine: engine, limit: nil).counted(by: ledger, owner: self)
            handle.kept(as: entry.id, in: storeKey)
            return PersistedResult(id: entry.id, createdAt: entry.createdAt, statement: entry.statement, elapsed: entry.elapsed, rowCount: handle.rowCount, isComplete: true,
                                   approximateByteSize: handle.approximateByteSize, clientInfo: entry.clientInfo, sourceFingerprint: sourceFingerprint, handle: handle)
        }
    }
    func setClientInfo(_ info: String?, forResult id: UUID) async throws {
        guard let storeKey, MockStore.shared.setInfo(info, for: id, in: storeKey) else { throw EngineError.closed }
    }

    func announce(_ change: ExtensionChange) {
        for listener in lock.withLock({ Array(listeners.values) }) { listener.yield(change) }
    }
    /// A statement that mentions `inet_fn`: the first one "installs and loads" inet.
    func noteStatement(_ sql: String) {
        guard sql.lowercased().contains("inet_fn"), let info = mockExtensions.autoinstall("inet") else { return }
        announce(ExtensionChange(installed: [info], loaded: [info], statement: sql))
    }

    func newSession() throws -> Session {
        try lock.withLock {
            guard !closed else { throw EngineError.closed }
            let session = MockSession(instance: self)
            sessions.append(session)
            return session
        }
    }

    // Putting a state back: everything succeeds, except a path with "missing" in it; remote
    // ones as the caller says. Each attachment takes the engine's latency.
    private var restoring = 0
    private var restoreListeners: [UUID: AsyncStream<RestoreEvent>.Continuation] = [:]
    private(set) var attachments: [SessionState.Attachment] = []
    var isRestoring: Bool { lock.withLock { restoring > 0 } }
    func restoreEvents() -> AsyncStream<RestoreEvent> {
        AsyncStream { continuation in
            let id = UUID()
            let done: Bool = lock.withLock {
                if closed { return true }
                restoreListeners[id] = continuation
                return false
            }
            if done { continuation.finish(); return }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.withLock { self.restoreListeners[id] = nil }
            }
        }
    }
    func restore(_ state: SessionState, remote: RemoteRestore) async -> RestoreReport {
        func tell(_ event: RestoreEvent) { for listener in lock.withLock({ Array(restoreListeners.values) }) { listener.yield(event) } }
        lock.withLock { restoring += 1 }
        tell(.started(attachments: state.attachments.map(\.name)))
        var report = RestoreReport()
        func done(_ item: RestoreItem) { report.items.append(item); tell(.item(item)) }
        for name in state.extensions { done(RestoreItem(kind: .extension, name: name, outcome: .restored)) }
        for setting in state.globalSettings { done(RestoreItem(kind: .setting, name: setting.name, outcome: .restored)) }
        for attachment in state.attachments {
            var outcome: RestoreItem.Outcome = .restored
            if Task.isCancelled { outcome = .cancelled }
            else if attachment.isRemote, remote == .ask { outcome = .needsConsent }
            else if attachment.isRemote, remote == .localOnly { outcome = .skipped("It is not on this Mac.") }
            else if attachment.path.contains("missing") { outcome = .failed("The file \(attachment.path) is not there any more.") }
            else {
                try? await Task.sleep(nanoseconds: UInt64(engine.latency * 1_000_000_000))
                if Task.isCancelled { outcome = .cancelled } else {
                    lock.withLock { if !attachments.contains(where: { $0.name == attachment.name }) { attachments.append(attachment) } }
                }
            }
            done(RestoreItem(kind: .attachment, name: attachment.name, outcome: outcome))
        }
        lock.withLock { restoring -= 1 }
        tell(.finished(report))
        return report
    }

    // Secrets: names and kinds only; the mock keeps nothing of what a spec holds.
    private var mockSecrets: [SecretInfo] = []
    func secrets() async throws -> [SecretInfo] { lock.withLock { mockSecrets.sorted { $0.name < $1.name } } }
    func secretTypes() async throws -> [SecretTypeInfo] {
        ["aws", "gcs", "http", "huggingface", "r2", "s3"].map { SecretTypeInfo(type: $0, defaultProvider: "config", extensionName: $0 == "http" ? "" : "httpfs") }
    }
    func createSecret(_ spec: SecretSpec) async throws {
        if spec.type == "azure" { throw EngineError.sql(SQLError(kind: .other, type: "Invalid Input", message: "Secret type 'azure' does not exist, but it exists in the azure extension.", missingExtension: "azure")) }
        try lock.withLock {
            if mockSecrets.contains(where: { $0.name == spec.name && $0.isPersistent == spec.persistent }) {
                guard spec.replaceExisting else { throw EngineError.sql(SQLError(kind: .other, type: "Invalid Input", message: "A secret called \(spec.name) exists already.")) }
                mockSecrets.removeAll { $0.name == spec.name && $0.isPersistent == spec.persistent }
            }
            mockSecrets.append(SecretInfo(name: spec.name, type: spec.type, provider: "config", isPersistent: spec.persistent, storage: spec.persistent ? "local_file" : "memory",
                                          scope: spec.scope.map { [$0] } ?? ["\(spec.type)://"]))
        }
    }
    func dropSecret(named name: String, persistent: Bool?) async throws {
        try lock.withLock {
            guard mockSecrets.contains(where: { $0.name == name && (persistent == nil || $0.isPersistent == persistent) }) else {
                throw EngineError.sql(SQLError(kind: .other, type: "Invalid Input", message: "Failed to remove non-existent secret with name \"\(name)\""))
            }
            mockSecrets.removeAll { $0.name == name && (persistent == nil || $0.isPersistent == persistent) }
        }
    }

    /// Nothing is written: the outcome of a save that went well. Refused inside a transaction, as the real one is.
    /// A canned directory: three files and a folder, whatever the path; a path with "nope"
    /// in it does not exist.
    func expandingHome(_ path: String) -> String {
        path == "~" ? "/Users/mock" : path.hasPrefix("~/") ? "/Users/mock/" + path.dropFirst(2) : path
    }
    func listDirectory(_ path: String, limit: Int, timeBudget: TimeInterval) async throws -> DirectoryListing {
        let directory = expandingHome(path)
        if directory.contains("nope") { throw EngineError.sql(SQLError(kind: .io, type: "IO", message: "No directory found at \"\(directory)\".")) }
        let day = Date(timeIntervalSince1970: 1_780_000_000)
        let all = [("archive", true, 0), ("events.parquet", false, 48_211_004), ("notes.txt", false, 912), ("sales.csv", false, 1_204_551)].map { name, isDirectory, size in
            DirectoryEntry(name: name, path: directory + "/" + name, isDirectory: isDirectory, size: size, modified: day)
        }
        return DirectoryListing(path: directory, entries: Array(all.prefix(max(0, limit))), isComplete: limit >= all.count)
    }
    func peek(_ path: String, maxBytes: Int) async throws -> FilePeek {
        let file = expandingHome(path)
        if file.contains("nope") { throw EngineError.sql(SQLError(kind: .io, type: "IO", message: "No file found at \"\(file)\".")) }
        if file.hasSuffix(".parquet") { return FilePeek(path: file, text: "", byteSize: 48_211_004, bytesRead: min(maxBytes, 48_211_004), isComplete: false, isText: false) }
        let whole = "id,customer,amount,day\n" + (1...200).map { "\($0),customer \($0 % 17),\($0 * 3).50,2026-01-\(String(format: "%02d", $0 % 28 + 1))" }.joined(separator: "\n") + "\n"
        let head = String(decoding: whole.utf8.prefix(max(0, maxBytes)), as: UTF8.self)
        return FilePeek(path: file, text: head, byteSize: whole.utf8.count, bytesRead: head.utf8.count, isComplete: head.utf8.count == whole.utf8.count, isText: true)
    }

    func saveDatabase(to url: URL, replacing: Bool, onProgress: (@Sendable (QueryProgress) -> Void)?) async throws -> SaveOutcome {
        if isClosed { throw EngineError.closed }
        if lock.withLock({ sessions }).contains(where: { $0.isBusy || $0.isInTransaction }) {
            throw EngineError.failed("A statement is running or a transaction is open in this window. Let it finish first.")
        }
        if engine.openInstance(at: url) != nil { throw EngineError.alreadyOpen(url) }
        for step in 1...4 {
            try await Task.sleep(nanoseconds: UInt64(engine.latency * 250_000_000))
            onProgress?(QueryProgress(fraction: Double(step) / 4, elapsed: engine.latency * Double(step) / 4))
        }
        return SaveOutcome(file: url, byteSize: 12_288)
    }

    func close() async {
        for listener in lock.withLock({ defer { restoreListeners = [:] }; return Array(restoreListeners.values) }) { listener.finish() }
        let open: [MockSession] = lock.withLock {
            closed = true
            defer { sessions = [] }
            return sessions
        }
        for session in open { session.close() }
        for listener in lock.withLock({ defer { listeners = [:] }; return Array(listeners.values) }) { listener.finish() }
        engine.forget(self)
    }
}

// MARK: session

final class MockSession: Session, @unchecked Sendable {
    private let instance: MockInstance
    private let queue = DispatchQueue(label: "org.duckdb.DuckDB.mock.session")
    private let lock = NSLock()
    private var pending = 0
    private var running = false
    private var interruptRequested = false
    private var inTransaction = false
    private var closed = false
    private var profile: OperatorProfile?
    private var pipelines: [PipelineProgress]?

    init(instance: MockInstance) { self.instance = instance; database = instance.databaseName }

    // The session's state: USE is followed, variables and settings that were put back are kept.
    private var database: String
    private var schema = "main"
    private var revision = 0
    private var restored = SessionState()
    var currentDatabase: String { lock.withLock { database } }
    var currentSchema: String { lock.withLock { schema } }
    var stateRevision: Int { lock.withLock { revision } }
    func captureState() async throws -> SessionState {
        if lock.withLock({ closed }) { throw EngineError.closed }
        return lock.withLock {
            var state = restored
            state.attachments = instance.attachments
            state.currentDatabase = database == instance.databaseName && schema == "main" ? nil : database
            state.currentSchema = state.currentDatabase == nil ? nil : schema
            if inTransaction { state.notCarried = [.init(kind: .openTransaction, name: "", reason: "The open transaction stays in this window: commit it first, or its changes are not seen elsewhere.")] }
            return state
        }
    }
    func restore(_ state: SessionState) async -> RestoreReport {
        while instance.isRestoring { try? await Task.sleep(nanoseconds: 5_000_000) }
        var report = RestoreReport()
        lock.withLock {
            restored = SessionState(settings: state.settings, variables: state.variables, preparedStatements: state.preparedStatements)
            if let name = state.currentDatabase { database = name; schema = state.currentSchema ?? "main" }
            revision += 1
        }
        for setting in state.settings { report.items.append(RestoreItem(kind: .setting, name: setting.name, outcome: .restored)) }
        if let name = state.currentDatabase { report.items.append(RestoreItem(kind: .currentDatabase, name: name, outcome: .restored)) }
        for variable in state.variables { report.items.append(RestoreItem(kind: .variable, name: variable.name, outcome: .restored)) }
        for prepared in state.preparedStatements { report.items.append(RestoreItem(kind: .preparedStatement, name: prepared.name, outcome: .restored)) }
        return report
    }
    /// After a statement that ran: USE moves the session, and some kinds may change its state.
    private func noteState(_ text: String, kind: StatementKind) {
        let parts = text.split { $0 == " " || $0 == "\n" || $0 == ";" }.map(String.init)
        lock.withLock {
            if parts.first?.lowercased() == "use", parts.count > 1 {
                let names = parts[1].split(separator: ".").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
                database = names[0]; schema = names.count > 1 ? names[1] : "main"
            }
            switch kind {
            case .attach, .detach, .set, .load, .prepare, .execute, .pragma, .call, .transaction, .multi, .other: revision += 1
            default: break
            }
        }
    }

    var isBusy: Bool { lock.withLock { pending > 0 } }
    var isInTransaction: Bool { lock.withLock { inTransaction } }
    func interrupt() { lock.withLock { if running { interruptRequested = true }; cancelPreviewsBelow = nextJob } }
    private var nextJob = 0
    private var cancelPreviewsBelow = 0
    func close() { lock.withLock { closed = true; if running { interruptRequested = true } } }
    func lastProfile() async -> OperatorProfile? { lock.withLock { profile } }
    /// Only with `MockEngine.showsPipelineProgress`: the real engine has nothing of the kind.
    func pipelineProgress() -> [PipelineProgress]? { instance.engine.showsPipelineProgress ? lock.withLock { pipelines } : nil }
    func lastRunStatistics() async -> RunStatistics? {
        lock.withLock { profile == nil ? nil : RunStatistics(seconds: 0.71, cpuSeconds: 7.4, blockedSeconds: 0.02, rowsReturned: 40,
                                                            metrics: ["latency": "0.71", "cpu_time": "7.4", "blocked_thread_time": "0.02", "rows_returned": "40"]) }
    }

    private func enqueue<T>(ifCancelled: T? = nil, _ body: @escaping () -> T) async -> T {
        let job: Int = lock.withLock { pending += 1; nextJob += 1; return nextJob - 1 }
        return await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            queue.async { [self] in
                // A preview that was waiting when interrupt() was called does not run.
                let cancelled: Bool = lock.withLock {
                    if ifCancelled != nil, job < cancelPreviewsBelow { pending -= 1; return true }
                    return false
                }
                if cancelled, let ifCancelled { continuation.resume(returning: ifCancelled); return }
                lock.withLock { running = true; interruptRequested = false }
                let value = body()
                lock.withLock { running = false; pending -= 1 }
                continuation.resume(returning: value)
            }
        }
    }
    private var wasInterrupted: Bool { lock.withLock { interruptRequested } }
    private var isClosed: Bool { lock.withLock { closed } || instance.isClosed }

    private func words(_ sql: String) -> Set<String> {
        Set(sql.lowercased().split { !($0.isLetter || $0.isNumber || $0 == "_") }.map(String.init))
    }

    /// The canned failures. `nil` when the statement is fine.
    private func failure(_ statement: StatementSpan, kind: StatementKind) -> SQLError? {
        let syntax = instance.engine.syntax
        let shift = statement.range.lowerBound
        if kind == .invalid {
            var error = syntax.syntaxError(in: statement.text) ?? SQLError(kind: .syntax, type: "Parser", subtype: "SYNTAX_ERROR", message: "syntax error")
            error.range = error.range.map { ($0.lowerBound + shift)..<($0.upperBound + shift) } ?? statement.range
            return error
        }
        let text = statement.text as NSString
        let found = text.range(of: "nope", options: .caseInsensitive)
        if found.location != NSNotFound {
            return SQLError(kind: .catalog, type: "Catalog", subtype: "MISSING_ENTRY", message: "Table with name nope does not exist!\nDid you mean \"notes\"?",
                            range: (found.location + shift)..<(found.location + found.length + shift), name: "nope", candidates: ["notes"],
                            lineContext: SQLError.lineContext(of: found.location..<(found.location + found.length), in: statement.text))
        }
        // Files: a name with "missing_file" in it is not there, one with "locked_file" may not be read.
        for (word, denied) in [("missing_file", false), ("locked_file", true)] {
            guard text.range(of: word, options: .caseInsensitive).location != NSNotFound else { continue }
            let literal = syntax.tokens(in: statement.text).first { $0.kind == .string && (text.substring(with: NSRange($0.range)) as NSString).range(of: word, options: .caseInsensitive).location != NSNotFound }
            let path = literal.map { String(text.substring(with: NSRange($0.range)).dropFirst().dropLast()) } ?? word
            return SQLError(kind: .io, type: "IO", message: denied ? "Cannot open file \"\(path)\": Permission denied" : "No files found that match the pattern \"\(path)\"",
                            range: literal.map { ($0.range.lowerBound + shift)..<($0.range.upperBound + shift) }, cause: denied ? .permissionDenied(path) : .fileNotFound(path),
                            lineContext: literal.flatMap { SQLError.lineContext(of: $0.range, in: statement.text) })
        }
        let spatial = text.range(of: "spatial_fn", options: .caseInsensitive)
        if spatial.location != NSNotFound {
            return SQLError(kind: .missingExtension, type: "Extension Autoloading",
                            message: "An error occurred while trying to automatically install the required extension 'spatial':\nExtension autoinstall is disabled. Install it with INSTALL spatial;",
                            range: (spatial.location + shift)..<(spatial.location + spatial.length + shift), missingExtension: "spatial")
        }
        return nil
    }

    func check(_ sql: String, policy: PreviewPolicy) async -> StatementCheck {
        defer { instance.noteStatement(sql) }
        let syntax = instance.engine.syntax
        let statements = syntax.statements(in: sql)
        guard let statement = statements.first else { return .empty }
        let kind = statements.count == 1 ? syntax.kind(of: statement.text) : .multi
        if statements.count == 1, let error = failure(statement, kind: kind) { return .invalid(error) }
        let columns = kind == .select && !isInTransaction ? MockResult.make(for: words(statement.text), engine: instance.engine, limit: nil).columns : []
        return .valid(kind: kind, columns: columns)
    }

    /// Sleeps in steps, reporting progress; false when interrupted (or over `budget`).
    private func work(_ words: Set<String>, started: Double, budget: TimeInterval?, onProgress: (@Sendable (QueryProgress) -> Void)?) -> Bool {
        let slow = words.contains("slow") || words.contains("events") || words.contains("stuck")
        let total = slow ? instance.engine.slowSeconds : 0.03
        // The canned statement: events joined to customers and to countries, aggregated, sorted.
        // Pipelines 0 and 1 build the two joins' hash tables and run at the same time; 2 probes
        // both and aggregates; 3 sorts the groups; 4 hands out the result. The paths point into
        // `cannedProfile`.
        let stages: [(operators: [String], details: [String?], dependsOn: [Int], group: Int, paths: [[Int]?], share: Double)] = [
            (["SEQ_SCAN", "HASH_JOIN"], ["customers", "build side"], [], 1, [[0, 0, 1], [0, 0]], 0.1),
            (["SEQ_SCAN", "FILTER", "HASH_JOIN"], ["countries", "region = 'EU'", "build side"], [], 2, [[0, 0, 0, 1], nil, [0, 0, 0]], 0.05),
            (["SEQ_SCAN", "HASH_JOIN", "HASH_JOIN", "HASH_GROUP_BY"], ["events", "INNER, country_id = id", "INNER, customer_id = id", "by country"], [0, 1], 0, [[0, 0, 0, 0], [0, 0, 0], [0, 0], [0]], 0.6),
            (["HASH_GROUP_BY", "ORDER_BY"], [nil, "n DESC"], [2], 0, [[0], []], 0.2),
            (["ORDER_BY", "RESULT_COLLECTOR"], [nil, nil], [3], 0, [[], nil], 0.05),
        ]
        defer { lock.withLock { pipelines = nil } }
        while true {
            let elapsed = Date().timeIntervalSinceReferenceDate - started
            if elapsed >= total { return true }
            if wasInterrupted || isClosed { return false }
            if let budget, elapsed > budget { return false }
            let fraction = elapsed / total
            if slow {
                onProgress?(QueryProgress(fraction: words.contains("stuck") ? nil : fraction, rowsProcessed: UInt64(fraction * 60_000_000), totalRows: 60_000_000, elapsed: elapsed))
                // The two build pipelines run side by side at the start; the others one after the other.
                var starts: [Double] = [0, 0, 0.1, 0.7, 0.9]
                starts[2] = max(stages[0].share, stages[1].share)
                var all: [PipelineProgress] = []
                for (index, stage) in stages.enumerated() {
                    let local = min(1, max(0, (fraction - starts[index]) / stage.share))
                    let ready = stage.dependsOn.allSatisfy { all[$0].isFinished }
                    let state: PipelineProgress.State = local >= 1 ? .finished : (ready && fraction >= starts[index] ? .running : .waiting)
                    all.append(PipelineProgress(index: index, fraction: state == .waiting ? 0 : local, operators: stage.operators, isFinished: local >= 1,
                                                dependsOn: stage.dependsOn, state: state, group: stage.group, operatorDetails: stage.details,
                                                rows: state == .waiting ? nil : Int(local * [5_000, 40, 60_000_000, 40, 40][index]), profilePaths: stage.paths))
                }
                let snapshot = all
                lock.withLock { pipelines = snapshot }
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    /// A read-only run takes queries and EXPLAIN, outside a transaction; anything else is
    /// refused as the real engine refuses it, and nothing is noted as changed.
    func run(_ sql: String, options: RunOptions, onProgress: (@Sendable (QueryProgress) -> Void)?) async -> RunOutcome {
        guard options.readOnly else { return await run(sql, onProgress: onProgress) }
        let syntax = instance.engine.syntax
        let statements = syntax.statements(in: sql)
        let kind = statements.count == 1 ? syntax.kind(of: statements[0].text) : .multi
        func refused(_ message: String) -> RunOutcome {
            RunOutcome(status: .failed(SQLError(kind: .other, type: "Read-only", subtype: SQLError.readOnlyRefused, message: message, range: statements.first?.range)),
                       kind: kind, elapsed: 0, catalogMayHaveChanged: false)
        }
        if isInTransaction { return refused("This session is inside a transaction, and a read-only run needs one of its own. COMMIT or ROLLBACK first.") }
        let found = statements.count == 1 ? words(statements[0].text) : []
        if statements.count == 1, kind != .select, kind != .explain, kind != .invalid {
            return refused("A read-only run takes queries only; this is a statement that changes something.")
        }
        // A file with "huge_file" in its name is too large for read_text and read_blob to read whole.
        if found.contains("read_text") || found.contains("read_blob"), found.contains("content") || statements[0].text.contains("*"), statements[0].text.contains("huge_file") {
            let message = "read_text() would read huge_file.txt whole (52.4 MB); a read-only run reads files of up to \(String(format: "%.1f", Double(options.maxTextFileBytes ?? 0) / 1_000_000)) MB that way."
            if let limit = options.maxTextFileBytes, limit < 50 << 20 {
                return RunOutcome(status: .failed(SQLError(kind: .resources, type: "IO", message: message, range: statements[0].range,
                                                           cause: .fileTooLargeToRead(path: "huge_file.txt", size: 50 << 20, limit: limit))),
                                  kind: kind, elapsed: 0, catalogMayHaveChanged: false)
            }
        }
        // A location that is no string ("read_text(t.path)") cannot be checked beforehand.
        if options.maxTextFileBytes != nil, found.contains("read_text") || found.contains("read_blob"), found.contains("content"), !statements[0].text.contains("'") {
            return RunOutcome(status: .failed(SQLError(kind: .resources, type: "IO", message: "read_text() reads whole files into one value, and the sizes of the files at this location cannot be checked before the statement runs. Give the location as a string or a pattern.",
                                                       range: statements[0].range, cause: .fileSizeUnknown(location: "path"))),
                              kind: kind, elapsed: 0, catalogMayHaveChanged: false)
        }
        if let denied = ["nextval", "setval", "setseed"].first(where: { found.contains($0) }) {
            return refused("\(denied)() changes something or runs SQL of its own, so this query is not run read-only.")
        }
        var outcome = await run(sql, onProgress: onProgress)
        outcome.catalogMayHaveChanged = false
        return outcome
    }

    func run(_ sql: String, onProgress: (@Sendable (QueryProgress) -> Void)?) async -> RunOutcome {
        let started = Date().timeIntervalSinceReferenceDate
        let syntax = instance.engine.syntax
        let statements = syntax.statements(in: sql)
        func outcome(_ status: RunOutcome.Status, _ kind: StatementKind) -> RunOutcome {
            let failed: Bool
            switch status { case .failed, .interrupted: failed = true; default: failed = false }
            return RunOutcome(status: status, kind: kind, elapsed: Date().timeIntervalSinceReferenceDate - started, catalogMayHaveChanged: !failed && kind.mayChangeCatalog)
        }
        guard let statement = statements.first else {
            return outcome(.failed(SQLError(kind: .syntax, type: "", message: "There is no statement to run.")), .invalid)
        }
        guard statements.count == 1 else {
            return outcome(.failed(SQLError(kind: .other, type: "", message: "run() takes one statement; this text has \(statements.count).", range: statements[1].range)), .multi)
        }
        let kind = syntax.kind(of: statement.text)
        return await enqueue { [self] in
            if isClosed { return outcome(.failed(SQLError(kind: .other, type: "", message: "The database connection is closed.")), kind) }
            if let error = failure(statement, kind: kind) { return outcome(.failed(error), kind) }
            let words = words(statement.text)
            guard work(words, started: started, budget: nil, onProgress: onProgress) else { return outcome(.interrupted, kind) }
            instance.noteStatement(statement.text)
            defer { noteState(statement.text, kind: kind) }
            switch kind {
            case .select:
                lock.withLock { profile = MockSession.cannedProfile }
                let result = MockResult.make(for: words, engine: instance.engine, limit: nil).counted(by: instance.ledger, owner: instance)
                // (The canned plan is one plan for every statement: its figures are those of the plan, not of the canned rows.)
                result.profile = ResultProfile(operators: MockSession.cannedProfile, statistics: RunStatistics(seconds: 0.71, cpuSeconds: 7.4, blockedSeconds: 0.02, rowsReturned: MockSession.cannedProfile.rows),
                                               isPreview: false, rowLimit: nil)
                // Kept, when the instance has a persistent store and the query was not inside a transaction.
                if !isInTransaction { instance.keep(result, statement: statement.text, words: words, elapsed: Date().timeIntervalSinceReferenceDate - started) }
                return outcome(.result(result), kind)
            case .explain:
                let columns = [ResultColumn(name: "explain_key", typeName: "VARCHAR", typeClass: .text), ResultColumn(name: "explain_value", typeName: "VARCHAR", typeClass: .text)]
                return outcome(.result(MockResult(engine: instance.engine, columns: columns, rowCount: 1, isComplete: true) { _, column in
                    column == 0 ? "physical_plan" : "┌───────────────┐\n│   SEQ_SCAN    │\n└───────────────┘"
                }), kind)
            case .insert, .update, .delete, .merge:
                return outcome(.rowsChanged(42), kind)
            case .transaction:
                let first = statement.text.split(separator: " ").first.map { $0.uppercased() } ?? ""
                lock.withLock { inTransaction = first == "BEGIN" || first == "START" }
                return outcome(.done, kind)
            case .create:
                // CREATE [OR REPLACE] [TEMP] TABLE [IF NOT EXISTS] name ...
                let parts = statement.text.split { $0 == " " || $0 == "\n" || $0 == "(" }.map(String.init)
                if let at = parts.firstIndex(where: { $0.uppercased() == "TABLE" }),
                   let name = parts[(at + 1)...].first(where: { !["IF", "NOT", "EXISTS"].contains($0.uppercased()) }) {
                    instance.mockCatalog.addTable(name)
                }
                return outcome(.done, kind)
            default:
                return outcome(.done, kind)
            }
        }
    }

    func preview(_ sql: String, policy: PreviewPolicy) async -> PreviewOutcome {
        let syntax = instance.engine.syntax
        if let refusal = policy.refusal(of: sql, syntax: syntax) { return .notPreviewable(refusal) }
        guard let statement = syntax.statements(in: sql).first else { return .notPreviewable(.empty) }
        if isInTransaction { return .notPreviewable(.openTransaction) }
        if instance.isRestoring { return .notPreviewable(.restoringAttachments) }
        let kind = syntax.kind(of: statement.text)
        return await enqueue(ifCancelled: PreviewOutcome.interrupted) { [self] in
            let started = Date().timeIntervalSinceReferenceDate
            if isClosed { return .failed(SQLError(kind: .other, type: "", message: "The database connection is closed.")) }
            if let error = failure(statement, kind: kind) { return .failed(error) }
            let words = words(statement.text)
            guard work(words, started: started, budget: policy.timeBudget, onProgress: nil) else {
                return wasInterrupted ? .interrupted : .paused(elapsed: Date().timeIntervalSinceReferenceDate - started)
            }
            instance.noteStatement(statement.text)
            let result = MockResult.make(for: words, engine: instance.engine, limit: policy.rowLimit).counted(by: instance.ledger, owner: instance)
            // A preview's plan: the same operators, having stopped early.
            func limited(_ node: OperatorProfile) -> OperatorProfile {
                OperatorProfile(name: node.name, seconds: node.seconds / 400, rows: min(node.rows, policy.rowLimit), rowsScanned: node.rowsScanned.map { min($0, policy.rowLimit * 3) },
                                details: node.details, children: node.children.map(limited))
            }
            let plan = limited(MockSession.cannedProfile)
            result.profile = ResultProfile(operators: plan, statistics: RunStatistics(seconds: 0.004, cpuSeconds: 0.01, rowsReturned: plan.rows),
                                           isPreview: true, rowLimit: policy.rowLimit)
            return .result(result)
        }
    }

    func explain(_ statement: String, policy: PreviewPolicy) async -> OperatorProfile? {
        let syntax = instance.engine.syntax
        guard let span = syntax.statements(in: statement).first, policy.remoteOrDenied(in: span.text, syntax: syntax) == nil else { return nil }
        let kind = syntax.kind(of: span.text)
        guard [.select, .insert, .update, .delete, .merge].contains(kind), failure(span, kind: kind) == nil else { return nil }
        // The canned plan with what the planner expects and nothing measured.
        func planned(_ node: OperatorProfile) -> OperatorProfile {
            OperatorProfile(name: node.name, seconds: 0, rows: 0, details: node.details, children: node.children.map(planned), estimatedRows: node.rows + node.rows / 7)
        }
        return planned(MockSession.cannedProfile)
    }

    func preview(_ statement: String, target: PreviewTarget, policy: PreviewPolicy) async -> PreviewOutcome {
        let syntax = instance.engine.syntax
        if target.kind == .statement { return await preview(statement, policy: policy) }
        if let refusal = policy.refusal(of: statement, syntax: syntax) { return .notPreviewable(refusal) }
        guard let derived = syntax.previewSQL(for: target, in: statement) else { return .notPreviewable(.empty) }
        // A part that mentions `outer_ref` "uses columns of the query around it".
        if (statement as NSString).substring(with: NSRange(target.range)).lowercased().contains("outer_ref") {
            return .failed(SQLError(kind: .binding, type: "Binder", subtype: SQLError.dependsOnOuterQuery,
                                    message: "This part uses columns of the query around it and cannot be run on its own.", range: target.range))
        }
        let outcome = await preview(derived.sql, policy: policy)
        if case .failed(var error) = outcome {
            error.range = error.range.flatMap { derived.originalRange(of: $0) } ?? target.range
            return .failed(error)
        }
        return outcome
    }

    static let cannedProfile = OperatorProfile(name: "ORDER_BY", seconds: 0.012, rows: 40, details: ["Order By": "n DESC"], children: [
        OperatorProfile(name: "HASH_GROUP_BY", seconds: 0.43, rows: 40, details: ["Groups": "country"], children: [
            OperatorProfile(name: "HASH_JOIN", seconds: 0.065, rows: 59_400_423, details: ["Join Type": "INNER", "Conditions": "customer_id = id"], children: [
                OperatorProfile(name: "HASH_JOIN", seconds: 0.051, rows: 59_400_423, details: ["Join Type": "INNER", "Conditions": "country_id = id"], children: [
                    OperatorProfile(name: "SEQ_SCAN", seconds: 0.114, rows: 60_000_000, rowsScanned: 60_000_000, details: ["Table": "events"]),
                    OperatorProfile(name: "SEQ_SCAN", seconds: 0.001, rows: 40, rowsScanned: 195, details: ["Table": "countries", "Filters": "region='EU'"]),
                ]),
                OperatorProfile(name: "SEQ_SCAN", seconds: 0.003, rows: 5_000, rowsScanned: 5_000, details: ["Table": "customers"]),
            ]),
        ]),
    ])
}

// MARK: results

/// What the mock "keeps on disk": per store key, within the process, across MockEngine instances.
final class MockStore: @unchecked Sendable {
    struct Entry { var id: UUID; var createdAt: Date; var statement: String; var elapsed: Double; var words: Set<String>; var clientInfo: String? }
    static let shared = MockStore()
    private let lock = NSLock()
    private var stores: [String: [Entry]] = [:]
    func entries(_ key: String) -> [Entry] { lock.withLock { stores[key] ?? [] } }
    func add(_ entry: Entry, to key: String) { lock.withLock { stores[key, default: []].append(entry) } }
    func remove(_ id: UUID, from key: String) { lock.withLock { stores[key]?.removeAll { $0.id == id } } }
    func setInfo(_ info: String?, for id: UUID, in key: String) -> Bool {
        lock.withLock {
            guard let index = stores[key]?.firstIndex(where: { $0.id == id }) else { return false }
            stores[key]?[index].clientInfo = info
            return true
        }
    }
    func removeAll() -> Int { lock.withLock { defer { stores = [:] }; return stores.count } }
    var bytes: Int { lock.withLock { stores.values.reduce(0) { $0 + $1.count } } * 28_000_000 }
}

final class MockLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0
    var bytes: Int { lock.withLock { total } }
    func add(_ bytes: Int) { lock.withLock { total += bytes } }
}

final class MockResult: ResultHandle, @unchecked Sendable {
    let columns: [ResultColumn]
    let rowCount: Int
    let isComplete: Bool
    private let engine: MockEngine
    /// The text of a cell of the unsorted result; nil is NULL.
    private let cell: @Sendable (Int, Int) -> String?
    /// Maps a row of this handle to a row of the unsorted result.
    private let order: @Sendable (Int) -> Int
    private let lock = NSLock()
    private var disposed = false
    private(set) lazy var mockStatistics = MockStatistics(result: self, engine: engine)
    var statistics: ColumnStatistics { mockStatistics }

    init(engine: MockEngine, columns: [ResultColumn], rowCount: Int, isComplete: Bool, order: (@Sendable (Int) -> Int)? = nil, cell: @escaping @Sendable (Int, Int) -> String?) {
        self.engine = engine
        self.columns = columns
        self.rowCount = rowCount
        self.isComplete = isComplete
        self.cell = cell
        self.order = order ?? { $0 }
    }

    func text(row: Int, column: Int) -> String? { cell(order(row), column) }
    var isGone: Bool { lock.withLock { disposed } || owner?.isClosed == true }

    func page(offset: Int, count: Int) async throws -> ResultPage {
        if lock.withLock({ disposed }) || owner?.isClosed == true { throw EngineError.closed }
        try await Task.sleep(nanoseconds: UInt64(engine.latency * 1e9))
        let start = max(0, min(offset, rowCount)), end = max(start, min(rowCount, start + max(0, count)))
        var cells: [String?] = []
        cells.reserveCapacity((end - start) * columns.count)
        for row in start..<end {
            for column in 0..<columns.count { cells.append(text(row: row, column: column)) }
        }
        return ResultPage(offset: start, columnCount: columns.count, cells: cells)
    }

    /// The canned nested columns as structure: `tags VARCHAR[]` and `address STRUCT(city, zip)`.
    private func structure(row: Int, column: Int) -> NestedValue? {
        guard columns.indices.contains(column), let kind = columns[column].nestedKind else { return nil }
        let source = order(row)
        switch kind {
        case .list: return .list([.scalar(text: "tag_\(source % 5)", kind: .string), .scalar(text: "tag_\(source % 7)", kind: .string)], count: 2)
        case .structure: return .structure([NestedField(name: "city", value: .scalar(text: "Amsterdam", kind: .string)),
                                            NestedField(name: "zip", value: .scalar(text: String(1000 + source % 9000), kind: .string))])
        default: return nil
        }
    }

    func page(offset: Int, count: Int, structured: Bool) async throws -> ResultPage {
        let page = try await page(offset: offset, count: count)
        guard structured else { return page }
        var values: [Int: [NestedValue]] = [:]
        for column in columns.indices where columns[column].nestedKind != nil {
            values[column] = (0..<page.rowCount).map { structure(row: page.offset + $0, column: column) ?? .null }
        }
        return ResultPage(offset: page.offset, columnCount: page.columnCount, cells: (0..<page.rowCount).flatMap { Array(page.row($0)) }, structured: values)
    }

    func cell(row: Int, column: Int) async throws -> NestedValue {
        if lock.withLock({ disposed }) || owner?.isClosed == true { throw EngineError.closed }
        guard row >= 0, row < rowCount, columns.indices.contains(column) else { return .null }
        if let nested = structure(row: row, column: column) { return nested }
        guard let text = text(row: row, column: column) else { return .null }
        let kind: ScalarKind
        switch columns[column].typeClass {
        case .number: kind = .number
        case .text: kind = .string
        case .boolean: kind = .boolean
        case .temporal: kind = .temporal
        case .binary: kind = .blob
        default: kind = .other
        }
        return .scalar(text: text, kind: kind)
    }

    func sorted(by keys: [SortKey]) async throws -> ResultHandle {
        if lock.withLock({ disposed }) || owner?.isClosed == true { throw EngineError.closed }
        try await Task.sleep(nanoseconds: UInt64(engine.latency * 5e9))
        // Descending is the result backwards: right for `id`, good enough to see for the rest.
        let count = rowCount
        let backwards = keys.first.map { !$0.ascending } ?? false
        var order: (@Sendable (Int) -> Int)?
        if backwards { order = { row in count - 1 - row } }
        return MockResult(engine: engine, columns: columns, rowCount: rowCount, isComplete: isComplete, order: order, cell: cell).counted(by: ledger, sortedView: true, owner: owner)
    }

    /// Filtering in the mock: over the text of the cells, at most 200,000 rows of them.
    /// Conditions inside nested columns let every row pass.
    func filtered(by filter: ResultFilter, onProgress: (@Sendable (QueryProgress) -> Void)?) async throws -> ResultHandle {
        if lock.withLock({ disposed }) || owner?.isClosed == true { throw EngineError.closed }
        var patterns: [Int: NSRegularExpression] = [:]
        for (index, condition) in filter.conditions.enumerated() {
            guard columns.indices.contains(condition.column) else { throw ResultFilterError(condition: index, reason: .noSuchColumn, message: "The result has no column \(condition.column + 1).") }
            let kind = columns[condition.column].typeClass
            switch condition.test {
            case .matches(let pattern, let caseSensitive):
                guard let regex = try? NSRegularExpression(pattern: pattern, options: caseSensitive ? [] : [.caseInsensitive]) else {
                    throw ResultFilterError(condition: index, reason: .badPattern, message: "\(pattern) is not a regular expression.")
                }
                patterns[index] = regex
            case .isTrue, .isFalse:
                if kind != .boolean { throw ResultFilterError(condition: index, reason: .wrongType, message: "\(columns[condition.column].name) is not a boolean.") }
            case .equals(.value(let text)), .less(.value(let text)), .lessOrEqual(.value(let text)), .greater(.value(let text)), .greaterOrEqual(.value(let text)):
                if kind == .number, Double(text) == nil { throw ResultFilterError(condition: index, reason: .badValue, message: "Could not convert string '\(text)' to a number.") }
            default: break
            }
        }
        try await Task.sleep(nanoseconds: UInt64(engine.latency * 3e9))
        try Task.checkCancellation()
        let kinds = columns.map(\.typeClass)
        func compare(_ cell: String?, _ value: FilterValue, _ kind: ColumnClass) -> ComparisonResult? {
            guard let cell, case .value(let text) = value else { return nil }
            if kind == .number, let a = Double(cell), let b = Double(text) { return a < b ? .orderedAscending : (a > b ? .orderedDescending : .orderedSame) }
            return cell.compare(text)
        }
        func find(_ cell: String?, _ needle: String, _ caseSensitive: Bool, _ test: (String, String) -> Bool) -> Bool {
            guard let cell else { return false }
            return caseSensitive ? test(cell, needle) : test(cell.lowercased(), needle.lowercased())
        }
        func passes(_ row: Int) -> Bool {
            for (index, condition) in filter.conditions.enumerated() where condition.path.isEmpty {
                let cell = text(row: row, column: condition.column), kind = kinds[condition.column]
                let ok: Bool
                switch condition.test {
                case .equals(let value): ok = value == .null ? cell == nil : compare(cell, value, kind) == .orderedSame
                case .notEquals(let value): ok = value == .null ? cell != nil : compare(cell, value, kind) != .orderedSame
                case .isIn(let values): ok = values.contains { $0 == .null ? cell == nil : compare(cell, $0, kind) == .orderedSame }
                case .less(let value): ok = compare(cell, value, kind) == .orderedAscending
                case .lessOrEqual(let value): ok = compare(cell, value, kind).map { $0 != .orderedDescending } ?? false
                case .greater(let value): ok = compare(cell, value, kind) == .orderedDescending
                case .greaterOrEqual(let value): ok = compare(cell, value, kind).map { $0 != .orderedAscending } ?? false
                case .between(let low, let high):
                    ok = (compare(cell, low, kind).map { $0 != .orderedAscending } ?? false) && (compare(cell, high, kind).map { $0 != .orderedDescending } ?? false)
                case .contains(let needle, let caseSensitive): ok = find(cell, needle, caseSensitive) { $0.contains($1) }
                case .startsWith(let needle, let caseSensitive): ok = find(cell, needle, caseSensitive) { $0.hasPrefix($1) }
                case .endsWith(let needle, let caseSensitive): ok = find(cell, needle, caseSensitive) { $0.hasSuffix($1) }
                case .matches: ok = cell.map { patterns[index]?.firstMatch(in: $0, range: NSRange(location: 0, length: ($0 as NSString).length)) != nil } ?? false
                case .isNull: ok = cell == nil
                case .isNotNull: ok = cell != nil
                case .isTrue: ok = cell == "true"
                case .isFalse: ok = cell == "false"
                case .listContains: ok = true
                }
                if !ok { return false }
            }
            if let search = filter.search?.lowercased(), !search.isEmpty {
                return columns.indices.contains { text(row: row, column: $0)?.lowercased().contains(search) == true }
            }
            return true
        }
        let rows = (0..<min(rowCount, 200_000)).filter(passes)
        let mine = order
        return MockResult(engine: engine, columns: columns, rowCount: rows.count, isComplete: isComplete, order: { mine(rows[$0]) }, cell: cell).counted(by: ledger, sortedView: true, owner: owner)
    }

    func dispose() {
        let first: Bool = lock.withLock {
            defer { disposed = true }
            return !disposed
        }
        if first {
            ledger?.add(-approximateByteSize)
            if let persistentID, let keptIn { MockStore.shared.remove(persistentID, from: keptIn) }
        }
    }

    var profile: ResultProfile?
    private(set) var persistentID: UUID?
    private var keptIn: String?
    func kept(as id: UUID, in store: String) {
        persistentID = id
        keptIn = store
    }

    /// As the real engine would say: about 28 bytes a cell for rows, 4 a row for a sort order.
    private(set) lazy var approximateByteSize: Int = isSortedView ? rowCount * 4 : rowCount * columns.count * 28
    private var isSortedView = false
    private var ledger: MockLedger?
    /// The instance the result belongs to: after it closes, the result is gone as in the real engine.
    private weak var owner: MockInstance?
    func counted(by ledger: MockLedger?, sortedView: Bool = false, owner: MockInstance? = nil) -> MockResult {
        isSortedView = sortedView
        self.owner = owner
        self.ledger = ledger
        ledger?.add(approximateByteSize)
        return self
    }

    // The canned results.

    static let wide: [ResultColumn] = {
        let types: [(String, String, ColumnClass)] = [
            ("id", "BIGINT", .number), ("customer", "VARCHAR", .text), ("country", "VARCHAR", .text), ("amount", "DECIMAL(12,2)", .number),
            ("quantity", "INTEGER", .number), ("ordered_at", "TIMESTAMP", .temporal), ("day", "DATE", .temporal), ("shipped", "BOOLEAN", .boolean),
            ("score", "DOUBLE", .number), ("tags", "VARCHAR[]", .nested), ("address", "STRUCT(city VARCHAR, zip VARCHAR)", .nested), ("token", "UUID", .other),
            ("note", "VARCHAR", .text), ("payload", "BLOB", .binary), ("status", "ENUM('new', 'paid', 'shipped')", .other),
        ]
        var columns = types.map { ResultColumn(name: $0.0, typeName: $0.1, typeClass: $0.2) }
        // 30 columns: the same 15 once more.
        for (name, type, kind) in types { columns.append(ResultColumn(name: name + "_2", typeName: type, typeClass: kind)) }
        return columns
    }()
    static let countries = ["NL", "DE", "US", "FR", "JP", "BR"]
    static let statuses = ["new", "paid", "shipped"]

    static func wideCell(_ row: Int, _ column: Int) -> String? {
        let kind = column % 15
        if kind == 12, row % 7 != 0 { return nil }                 // note: mostly NULL
        if kind == 8, row % 13 == 0 { return nil }                 // score: some NULLs
        switch kind {
        case 0: return String(row + 1)
        case 1: return "customer_\(row % 50_000)"
        case 2: return countries[row % countries.count]
        case 3: return String(format: "%.2f", Double(row % 100_000) * 1.37 + 0.99)
        case 4: return String(row % 12 + 1)
        case 5:
            let seconds = row % 86_400
            return String(format: "2024-%02d-%02d %02d:%02d:%02d", row / 86_400 % 12 + 1, row / 3_600 % 28 + 1, seconds / 3_600, seconds / 60 % 60, seconds % 60)
        case 6: return String(format: "2024-%02d-%02d", row / 86_400 % 12 + 1, row / 3_600 % 28 + 1)
        case 7: return row % 3 == 0 ? "true" : "false"
        case 8: return String(Double(row % 1_000) / 10)
        case 9: return "[tag_\(row % 5), tag_\(row % 7)]"
        case 10: return "{'city': Amsterdam, 'zip': \(1000 + row % 9000)}"
        case 11: return String(format: "%08x-0000-4000-8000-%012x", row, (row &* 2_654_435_761) % 0xFFFF_FFFF_FFFF)
        case 12: return "A longer remark about order \(row + 1), the kind of text that does not fit into a cell of the grid and has to be cut."
        case 13: return String(format: "\\x%02X\\x%02X\\x00", row % 256, row / 256 % 256)
        default: return statuses[row % statuses.count]
        }
    }

    static func make(for words: Set<String>, engine: MockEngine, limit: Int?) -> MockResult {
        var columns = wide, total = 1_000_000
        var cell: @Sendable (Int, Int) -> String? = { wideCell($0, $1) }
        if words.contains("customers") {
            columns = [ResultColumn(name: "customer_id", typeName: "INTEGER", typeClass: .number), ResultColumn(name: "customer_name", typeName: "VARCHAR", typeClass: .text),
                       ResultColumn(name: "country", typeName: "VARCHAR", typeClass: .text), ResultColumn(name: "signup_date", typeName: "DATE", typeClass: .temporal),
                       ResultColumn(name: "lifetime_value", typeName: "DECIMAL(12,2)", typeClass: .number), ResultColumn(name: "is_active", typeName: "BOOLEAN", typeClass: .boolean)]
            total = 5_000
            cell = { row, column in
                switch column {
                case 0: return String(row + 1)
                case 1: return "Customer \(row + 1) 🦆"
                case 2: return countries[row % countries.count]
                case 3: return String(format: "20%02d-%02d-%02d", 15 + row % 10, row % 12 + 1, row % 28 + 1)
                case 4: return row % 11 == 0 ? nil : String(format: "%.2f", Double(row) * 12.5)
                default: return row % 4 == 0 ? "false" : "true"
                }
            }
        }
        if words.contains("empty") { total = 0 }
        let kept = limit.map { min($0, total) } ?? total
        return MockResult(engine: engine, columns: columns, rowCount: kept, isComplete: kept == total, cell: cell)
    }
}

final class MockStatistics: ColumnStatistics, @unchecked Sendable {
    /// Not kept alive by its statistics: asked after the result is gone, they say "closed".
    private weak var result: MockResult?
    private let engine: MockEngine
    private let wasComplete: Bool
    private let rows: Int
    private let lock = NSLock()
    private var cancelled = false
    init(result: MockResult, engine: MockEngine) {
        self.result = result
        self.engine = engine
        wasComplete = result.isComplete
        rows = result.rowCount
    }
    var basis: StatisticsBasis { wasComplete ? .allRows(rows) : .firstRows(rows) }
    func cancel() { lock.withLock { cancelled = true } }

    private func wait(_ factor: Double) async throws {
        lock.withLock { cancelled = false }
        try await Task.sleep(nanoseconds: UInt64((0.15 + engine.latency) * factor * 1e9))
        if lock.withLock({ cancelled }) { throw CancellationError() }
    }
    /// Up to 2,000 rows spread over the result stand for all of it.
    private func sample() -> [Int] {
        let count = rows
        guard count > 0 else { return [] }
        // A prime step that shares no factor with the periods of the canned values (3, 6, 7, 12, 13).
        let wanted = max(1, count / 2_000)
        let step = [1, 5, 11, 17, 23, 31, 101, 211, 503, 1009, 5003, 10007].first { $0 >= wanted } ?? wanted
        return Array(stride(from: 0, to: count, by: step))
    }

    func summary() async throws -> [ColumnSummary] {
        try await wait(1)
        guard let result, !result.isGone else { throw EngineError.closed }
        let rows = sample(), scale = rows.isEmpty ? 0 : Double(result.rowCount) / Double(rows.count)
        return result.columns.enumerated().map { (index, column) -> ColumnSummary in
            let values: [String?] = rows.map { result.text(row: $0, column: index) }
            let present = values.compactMap { $0 }
            let numbers = column.typeClass == .number ? present.compactMap(Double.init) : []
            var ordered: [String] = []
            if column.typeClass == .number { ordered = numbers.sorted().map { String($0) } } else if column.typeClass != .nested { ordered = present.sorted() }
            let distinct = Set(present).count
            return ColumnSummary(column: index, rowCount: result.rowCount, nullCount: Int(Double(values.count - present.count) * scale),
                                 approximateDistinctCount: min(result.rowCount, distinct == present.count ? Int(Double(distinct) * scale) : distinct),
                                 minimum: ordered.first, maximum: ordered.last, mean: numbers.isEmpty ? nil : numbers.reduce(0, +) / Double(numbers.count),
                                 isDistinctCountExact: scale == 1 && result.isComplete)
        }
    }

    func histograms(binCount: Int) async throws -> [ColumnHistogram] {
        try await wait(2)
        guard let result, !result.isGone else { throw EngineError.closed }
        let rows = sample(), scale = rows.isEmpty ? 0 : Double(result.rowCount) / Double(rows.count)
        return result.columns.enumerated().compactMap { (index, column) -> ColumnHistogram? in
            guard column.typeClass == .number else { return nil }
            let numbers = rows.compactMap { result.text(row: $0, column: index) }.compactMap(Double.init)
            guard let low = numbers.min(), let high = numbers.max(), binCount > 0 else { return nil }
            let width = max((high - low) / Double(binCount), .leastNonzeroMagnitude)
            var counts = [Int](repeating: 0, count: binCount)
            for number in numbers { counts[min(binCount - 1, Int((number - low) / width))] += 1 }
            return ColumnHistogram(column: index, bins: counts.enumerated().map { bin, count in
                let bound = low + width * Double(bin + 1)
                return ColumnHistogram.Bin(upperBound: bound, label: String(format: "%g", bound), count: Int(Double(count) * scale))
            })
        }
    }

    func topValues(limit: Int) async throws -> [ColumnTopValues] {
        try await wait(3)
        guard let result, !result.isGone else { throw EngineError.closed }
        let rows = sample(), scale = rows.isEmpty ? 0 : Double(result.rowCount) / Double(rows.count)
        return result.columns.enumerated().compactMap { (index, column) -> ColumnTopValues? in
            guard [ColumnClass.text, .boolean, .other].contains(column.typeClass) else { return nil }
            var counts: [String?: Int] = [:]
            for row in rows { counts[result.text(row: row, column: index), default: 0] += 1 }
            let top = counts.sorted { $0.value != $1.value ? $0.value > $1.value : ($0.key ?? "") < ($1.key ?? "") }.prefix(limit)
            let shown = top.reduce(0) { $0 + $1.value }
            return ColumnTopValues(column: index, entries: top.map { ColumnTopValues.Entry(value: $0.key, count: Int(Double($0.value) * scale)) },
                                   otherCount: Int(Double(rows.count - shown) * scale))
        }
    }
}

// MARK: catalog, suggestions, extensions

final class MockCatalog: Catalog, @unchecked Sendable {
    private let engine: MockEngine
    private let lock = NSLock()
    private var databases: [CatalogDatabase]

    init(engine: MockEngine, main: String, path: String?, readOnly: Bool) {
        self.engine = engine
        func column(_ name: String, _ type: String, _ kind: ColumnClass, nullable: Bool = true) -> CatalogColumn {
            CatalogColumn(name: name, typeName: type, typeClass: kind, isNullable: nullable)
        }
        var customers = CatalogTable(name: "customers", kind: .table, columns: [
            column("customer_id", "INTEGER", .number, nullable: false), column("customer_name", "VARCHAR", .text), column("country", "VARCHAR", .text),
            column("signup_date", "DATE", .temporal), column("lifetime_value", "DECIMAL(12,2)", .number), column("is_active", "BOOLEAN", .boolean)], estimatedRowCount: 5_000)
        customers.comment = "Everybody who ever ordered."
        customers.columns[4].comment = "All orders, in euros."
        let events = CatalogTable(name: "events", kind: .table, columns: MockResult.wide.prefix(15).map { column($0.name, $0.typeName, $0.typeClass) }, estimatedRowCount: 60_000_000)
        let notes = CatalogTable(name: "notes", kind: .table, columns: [column("id", "BIGINT", .number), column("body", "VARCHAR", .text), column("written", "TIMESTAMP WITH TIME ZONE", .temporal)], estimatedRowCount: 12)
        let active = CatalogTable(name: "active_customers", kind: .view, columns: Array(customers.columns.prefix(3)), comment: "Customers with an order this year.")
        let orders = CatalogTable(name: "orders", kind: .table, columns: [
            column("order_id", "BIGINT", .number, nullable: false), column("customer_id", "INTEGER", .number), column("order_total", "DECIMAL(12,2)", .number),
            column("ordered_at", "TIMESTAMP", .temporal), column("items", "STRUCT(sku VARCHAR, quantity INTEGER)[]", .nested)], estimatedRowCount: 1_200_000)
        let daily = CatalogTable(name: "daily_revenue", kind: .view, columns: [column("day", "DATE", .temporal), column("revenue", "DECIMAL(38,2)", .number)])
        databases = [CatalogDatabase(name: main, path: path, isReadOnly: readOnly, isMain: true, schemas: [
            CatalogSchema(name: "analytics", tables: [daily]),
            CatalogSchema(name: "main", tables: [active, customers, events, notes]),
            CatalogSchema(name: "sales", tables: [orders]),
        ])]
    }

    /// A few functions, as DuckDB describes them.
    func functions(named name: String) async throws -> [FunctionSignature] {
        switch name.lowercased() {
        case "substr", "substring":
            let text = "Extracts substring starting from character `start` up to the end of the string, or for `length` characters."
            return [FunctionSignature(name: name.lowercased(), kind: .scalar, parameters: [.init(name: "string", type: "VARCHAR"), .init(name: "start", type: "BIGINT")], returnType: "VARCHAR",
                                      description: text, examples: ["substring('Hello', 2)"]),
                    FunctionSignature(name: name.lowercased(), kind: .scalar, parameters: [.init(name: "string", type: "VARCHAR"), .init(name: "start", type: "BIGINT"), .init(name: "length", type: "BIGINT")],
                                      returnType: "VARCHAR", description: text, examples: ["substring('Hello', 2, 2)"])]
        case "count":
            return [FunctionSignature(name: "count", kind: .aggregate, returnType: "BIGINT", description: "Returns the number of rows in a group.", examples: ["count()"]),
                    FunctionSignature(name: "count", kind: .aggregate, parameters: [.init(name: "arg", type: "ANY")], returnType: "BIGINT", description: "Returns the number of non-NULL values in arg.", examples: ["count(A)"])]
        case "concat":
            return [FunctionSignature(name: "concat", kind: .scalar, parameters: [.init(name: "value", type: "ANY")], varargs: "ANY", returnType: "ANY",
                                      description: "Concatenates multiple strings or lists.", examples: ["concat('Hello', ' ', 'World')"])]
        case "read_csv":
            return [FunctionSignature(name: "read_csv", kind: .table, parameters: [.init(name: "path", type: "VARCHAR")],
                                      namedParameters: [.init(name: "header", type: "BOOLEAN"), .init(name: "delim", type: "VARCHAR"), .init(name: "columns", type: "ANY"), .init(name: "all_varchar", type: "BOOLEAN")],
                                      extensionName: nil)]
        case "range":
            return [FunctionSignature(name: "range", kind: .table, parameters: [.init(name: "stop", type: "BIGINT")]),
                    FunctionSignature(name: "range", kind: .table, parameters: [.init(name: "start", type: "BIGINT"), .init(name: "stop", type: "BIGINT")])]
        default: return []
        }
    }

    /// The statement that would make it, written from what the mock knows of it.
    func definition(database: String, schema: String, name: String) async throws -> String? {
        let all = lock.withLock { databases }
        guard let table = all.first(where: { $0.name == database })?.schemas.first(where: { $0.name == schema })?.tables.first(where: { $0.name == name }) else { return nil }
        if table.kind == .view { return "CREATE VIEW \(name) AS SELECT \(table.columns.map(\.name).joined(separator: ", ")) FROM customers WHERE is_active;" }
        return "CREATE TABLE \(name)(" + table.columns.map { $0.name + " " + $0.typeName + ($0.isNullable ? "" : " NOT NULL") }.joined(separator: ", ") + ");"
    }

    func snapshot() async throws -> CatalogSnapshot {
        try await Task.sleep(nanoseconds: UInt64(engine.latency * 1e9))
        return CatalogSnapshot(databases: lock.withLock { databases })
    }

    func attach(_ file: URL, as alias: String?, readOnly: Bool) async throws {
        let name = alias ?? file.deletingPathExtension().lastPathComponent
        try lock.withLock {
            if databases.contains(where: { $0.name == name }) {
                throw EngineError.sql(SQLError(kind: .catalog, type: "Binder", message: "Failed to attach database: database with name \"\(name)\" already exists"))
            }
            databases.append(CatalogDatabase(name: name, path: file.path, isReadOnly: readOnly, isMain: false, schemas: [CatalogSchema(name: "main", tables: [])]))
        }
    }

    func detach(_ name: String) async throws {
        try lock.withLock {
            guard let index = databases.firstIndex(where: { $0.name == name && !$0.isMain }) else {
                throw EngineError.sql(SQLError(kind: .catalog, type: "Binder", message: "Failed to detach database with name \"\(name)\": database not found"))
            }
            databases.remove(at: index)
        }
    }

    func addTable(_ name: String) {
        lock.withLock {
            guard let schema = databases[0].schemas.firstIndex(where: { $0.name == "main" }), !databases[0].schemas[schema].tables.contains(where: { $0.name == name }) else { return }
            databases[0].schemas[schema].tables.append(CatalogTable(name: name, kind: .table, columns: [CatalogColumn(name: "id", typeName: "INTEGER", typeClass: .number)], estimatedRowCount: 0))
            databases[0].schemas[schema].tables.sort { $0.name < $1.name }
        }
    }

    var current: [CatalogDatabase] { lock.withLock { databases } }
}

final class MockCompletion: Completion, @unchecked Sendable {
    private weak var instance: MockInstance?
    init(instance: MockInstance) { self.instance = instance }

    static let keywords = ["SELECT", "FROM", "WHERE", "GROUP BY", "ORDER BY", "HAVING", "LIMIT", "JOIN", "LEFT JOIN", "ON", "USING", "AS", "AND", "OR", "NOT", "DESCRIBE", "SUMMARIZE",
                           "CREATE TABLE", "INSERT INTO", "UPDATE", "DELETE FROM", "WITH", "UNION ALL", "DISTINCT", "CASE", "WHEN", "THEN", "ELSE", "END", "DESC", "ASC"]
    static let functions = [("count", "count(arg) → BIGINT", "Returns the number of non-NULL values in arg."), ("sum", "sum(arg) → DECIMAL", "Calculates the sum of all non-NULL values in arg."),
                            ("avg", "avg(arg) → DOUBLE", "Calculates the average of all non-NULL values in arg."), ("strftime", "strftime(data, format) → VARCHAR", "Converts a date to a string according to the format string."),
                            ("coalesce", "coalesce(expr, ...) → ANY", "Returns the first expression that evaluates to a non-NULL value."), ("read_csv", "read_csv(path) → TABLE", "Reads a CSV file."),
                            ("read_parquet", "read_parquet(path) → TABLE", "Reads a Parquet file.")]

    func suggestions(for text: String, cursor: Int, limit: Int) async -> [Suggestion] {
        guard let instance, !instance.isClosed else { return [] }
        let whole = text as NSString
        let end = max(0, min(cursor, whole.length))
        var start = end
        while start > 0, let scalar = UnicodeScalar(whole.character(at: start - 1)), CharacterSet.alphanumerics.contains(scalar) || scalar == "_" { start -= 1 }
        let word = whole.substring(with: NSRange(location: start, length: end - start)).lowercased()
        let replace = start..<end
        var out: [Suggestion] = []
        func add(_ kind: SuggestionKind, _ label: String, insert: String? = nil, detail: String? = nil, documentation: String? = nil) {
            if word.isEmpty || label.lowercased().hasPrefix(word) {
                out.append(Suggestion(kind: kind, label: label, insertText: insert ?? label, replace: replace, detail: detail, documentation: documentation))
            }
        }
        for database in instance.mockCatalog.current {
            for schema in database.schemas {
                for table in schema.tables {
                    add(table.kind == .view ? .view : .table, table.name, detail: schema.name == "main" ? nil : schema.name)
                    for column in table.columns { add(.column, column.name, detail: "\(column.typeName) · \(table.name)") }
                }
                add(.schema, schema.name)
            }
        }
        for (name, signature, documentation) in MockCompletion.functions {
            add(name.hasPrefix("read_") ? .tableFunction : .function, name, insert: name + "(", detail: signature, documentation: documentation)
        }
        for keyword in MockCompletion.keywords { add(.keyword, keyword, insert: keyword + " ") }
        return Array(out.prefix(limit))
    }
}

final class MockExtensions: Extensions, @unchecked Sendable {
    private let engine: MockEngine
    private let lock = NSLock()
    private var cancelled = false
    private var all: [ExtensionInfo] = [
        ExtensionInfo(name: "autocomplete", description: "Adds support for autocomplete in the shell", state: .builtIn, version: "v2.0.1"),
        ExtensionInfo(name: "core_functions", description: "Core function library", state: .builtIn, version: "v2.0.1"),
        ExtensionInfo(name: "delta", description: "Adds support for Delta Lake", state: .available),
        ExtensionInfo(name: "excel", description: "Adds support for Excel-like format strings", state: .available),
        ExtensionInfo(name: "fts", description: "Adds support for Full-Text Search Indexes", state: .installed, version: "623ee80", source: "core"),
        ExtensionInfo(name: "h3", description: "Hierarchical hexagonal indexing for geospatial data", state: .installed, version: "v1.2.0", source: "community"),
        ExtensionInfo(name: "httpfs", description: "Adds support for reading and writing files over a HTTP(S) connection", state: .builtIn, version: "f71cfdb4bf", aliases: ["http", "https", "s3"]),
        ExtensionInfo(name: "inet", description: "Adds support for IP-related data types and functions", state: .available),
        ExtensionInfo(name: "icu", description: "Adds support for time zones and collations using the ICU library", state: .builtIn, version: "v2.0.1"),
        ExtensionInfo(name: "json", description: "Adds support for JSON operations", state: .builtIn, version: "v2.0.1"),
        ExtensionInfo(name: "parquet", description: "Adds support for reading and writing parquet files", state: .builtIn, version: "v2.0.1"),
        ExtensionInfo(name: "spatial", description: "Geospatial extension that adds support for working with spatial data and functions", state: .loaded, version: "a6a607f", source: "core"),
        ExtensionInfo(name: "sqlite_scanner", description: "Adds support for reading and writing SQLite database files", state: .available, aliases: ["sqlite", "sqlite3"]),
        ExtensionInfo(name: "tpch", description: "Adds TPC-H data generation and query support", state: .available),
    ]
    init(engine: MockEngine) { self.engine = engine }
    weak var instance: MockInstance?

    /// DuckDB installing and loading an extension by itself. `nil` when it is loaded already.
    func autoinstall(_ name: String) -> ExtensionInfo? {
        lock.withLock {
            guard let index = all.firstIndex(where: { $0.name == name }), all[index].state != .loaded, all[index].state != .builtIn else { return nil }
            all[index].state = .loaded
            all[index].version = all[index].version ?? "v2.0.1"
            all[index].source = all[index].source ?? "core"
            return all[index]
        }
    }
    private func info(_ name: String) -> ExtensionInfo? { lock.withLock { all.first { $0.name == name || $0.aliases.contains(name) } } }

    private func wait(_ seconds: Double) async throws {
        lock.withLock { cancelled = false }
        for _ in 0..<Int(seconds / 0.05) {
            try await Task.sleep(nanoseconds: 50_000_000)
            if lock.withLock({ cancelled }) { throw CancellationError() }
        }
    }
    private func change(_ name: String, _ body: (inout ExtensionInfo) throws -> Void) throws {
        try lock.withLock {
            guard let index = all.firstIndex(where: { $0.name == name || $0.aliases.contains(name) }) else {
                throw EngineError.sql(SQLError(kind: .io, type: "HTTP", message: "Failed to download extension \"\(name)\" at URL \"http://extensions.duckdb.org/v2.0.1/osx_arm64/\(name).duckdb_extension.gz\" (HTTP 404)"))
            }
            try body(&all[index])
        }
    }

    func list() async throws -> [ExtensionInfo] {
        try await Task.sleep(nanoseconds: UInt64(engine.latency * 1e9))
        return lock.withLock { all }
    }
    func install(_ name: String) async throws {
        try await wait(1.5)
        var fresh = false
        try change(name) { if $0.state == .available { $0.state = .installed; $0.version = "v2.0.1"; $0.source = "core"; fresh = true } }
        if fresh, let info = info(name) { instance?.announce(ExtensionChange(installed: [info], loaded: [], statement: nil)) }
    }
    func load(_ name: String) async throws {
        try await wait(0.4)
        var fresh = false
        try change(name) {
            if $0.state == .available {
                throw EngineError.sql(SQLError(kind: .missingExtension, type: "IO", message: "Extension \"\($0.name)\" not found. Install it first.", missingExtension: $0.name))
            }
            if $0.state == .installed { $0.state = .loaded; fresh = true }
        }
        if fresh, let info = info(name) { instance?.announce(ExtensionChange(installed: [], loaded: [info], statement: nil)) }
    }
    func update(_ name: String) async throws -> ExtensionUpdate {
        try await wait(1)
        var update = ExtensionUpdate(name: name, updated: false, previousVersion: nil, currentVersion: nil, result: "NO_UPDATE_AVAILABLE")
        try change(name) {
            update.previousVersion = $0.version
            if $0.name == "fts" { $0.version = "951051f"; update.updated = true; update.result = "UPDATED" }
            update.currentVersion = $0.version
        }
        return update
    }
    func updateAll() async throws -> [ExtensionUpdate] {
        var updates: [ExtensionUpdate] = []
        for item in lock.withLock({ all }) where item.state == .installed || item.state == .loaded { updates.append(try await update(item.name)) }
        return updates
    }
    func cancel() { lock.withLock { cancelled = true } }
}
