// Extensions: the list, install / load / update, and noticing when DuckDB installed or loaded
// one by itself.
import Foundation

enum ExtensionReader {
    static let columns = "extension_name, loaded::VARCHAR, installed::VARCHAR, description, array_to_string(aliases, ','), extension_version, install_mode, installed_from"

    static func read(_ connection: NativeConnection, where filter: String? = nil) throws -> [ExtensionInfo] {
        let rows = try connection.execute("SELECT \(columns) FROM duckdb_extensions()" + (filter.map { " WHERE \($0)" } ?? "") + " ORDER BY extension_name")
        return (0..<rows.rowCount).map { row in
            let loaded = rows.cell(row, 1) == "true", installed = rows.cell(row, 2) == "true"
            let mode = rows.cell(row, 6) ?? ""
            let state: ExtensionInfo.State = mode == "STATICALLY_LINKED" ? .builtIn : (loaded ? .loaded : (installed ? .installed : .available))
            let version = rows.cell(row, 5).flatMap { $0.isEmpty ? nil : $0 }
            let source = rows.cell(row, 7).flatMap { $0.isEmpty ? nil : $0 }
            return ExtensionInfo(name: rows.cell(row, 0) ?? "", description: rows.cell(row, 3) ?? "", state: state,
                                 version: state == .available ? nil : version, source: state == .builtIn ? nil : source,
                                 aliases: (rows.cell(row, 4) ?? "").split(separator: ",").map(String.init))
        }
    }
}

/// Compares what is installed and loaded with what was, after statements, on the metadata
/// connection (duckdb_extensions() takes about a millisecond: it looks at the extension directory).
final class ExtensionWatcher: @unchecked Sendable {
    private let meta: Worker
    private let lock = NSLock()
    private var known: [String: ExtensionInfo.State] = [:]
    private var continuations: [UUID: AsyncStream<ExtensionChange>.Continuation] = [:]
    private var checkPending = false
    private var pendingStatement: String?
    private var finished = false

    /// Called (on the watcher's queue) when an extension was installed or loaded.
    var onChange: (@Sendable () -> Void)?

    init(meta: Worker) { self.meta = meta }

    private static func states(_ connection: NativeConnection) -> [ExtensionInfo] {
        (try? ExtensionReader.read(connection, where: "installed OR loaded")) ?? []
    }

    /// What is there when the instance opens. On the caller's thread (the instance is not in use yet).
    func prime() {
        let now = ExtensionWatcher.states(meta.connection)
        lock.withLock { known = Dictionary(now.map { ($0.name, $0.state) }, uniquingKeysWith: { a, _ in a }) }
    }

    func stream() -> AsyncStream<ExtensionChange> {
        AsyncStream { continuation in
            let id = UUID()
            let done: Bool = lock.withLock {
                if finished { return true }
                continuations[id] = continuation
                return false
            }
            if done { continuation.finish(); return }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.withLock { self.continuations[id] = nil }
            }
        }
    }

    /// A statement ended on some session (or an extension function ran): look, some time soon.
    /// Several statements in quick succession share one look, attributed to the first.
    func statementFinished(_ statement: String?) {
        let schedule: Bool = lock.withLock {
            if finished { return false }
            if checkPending { return false }
            checkPending = true
            pendingStatement = statement
            return true
        }
        guard schedule else { return }
        meta.queue.async { [self] in
            let statement: String? = lock.withLock {
                checkPending = false
                return pendingStatement
            }
            guard meta.connection.isOpen else { return }
            let now = ExtensionWatcher.states(meta.connection)
            let (change, listeners): (ExtensionChange?, [AsyncStream<ExtensionChange>.Continuation]) = lock.withLock {
                var installed: [ExtensionInfo] = [], loaded: [ExtensionInfo] = []
                for item in now {
                    let before = known[item.name]
                    if before == nil, item.state != .builtIn { installed.append(item) }
                    if item.state == .loaded, before != .loaded { loaded.append(item) }
                    known[item.name] = item.state
                }
                if installed.isEmpty && loaded.isEmpty { return (nil, []) }
                return (ExtensionChange(installed: installed, loaded: loaded, statement: statement), Array(continuations.values))
            }
            if let change {
                onChange?()
                for listener in listeners { listener.yield(change) }
            }
        }
    }

    func finish() {
        let listeners: [AsyncStream<ExtensionChange>.Continuation] = lock.withLock {
            finished = true
            defer { continuations = [:] }
            return Array(continuations.values)
        }
        for listener in listeners { listener.finish() }
    }
}

final class LocalExtensions: Extensions, @unchecked Sendable {
    private weak var instance: LocalInstance?
    private let lock = NSLock()
    private var worker: Worker?
    private var cancelRequested = false
    private var running = false

    init(instance: LocalInstance) { self.instance = instance }

    /// The connection of the long-running statements (INSTALL downloads), made on first use.
    private func longWorker(_ instance: LocalInstance) throws -> Worker {
        if let worker = lock.withLock({ self.worker }) { return worker }
        let made = try instance.makeWorker(label: "extensions")
        return lock.withLock {
            if let worker { return worker }
            worker = made
            return made
        }
    }

    private static func checked(_ name: String) throws -> String {
        guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else {
            throw EngineError.failed("\"\(name)\" is not the name of an extension.")
        }
        return name
    }

    /// Runs one statement on the extensions connection; an interrupt by cancel() is a CancellationError.
    private func run(_ sql: String) async throws -> NativeRows {
        guard let instance, !instance.isClosed else { throw EngineError.closed }
        let worker = try longWorker(instance)
        defer { instance.extensionWatcher.statementFinished(nil) }
        return try await worker.perform { [self] connection in
            lock.withLock { running = true; cancelRequested = false }
            defer { lock.withLock { running = false } }
            do {
                return try connection.execute(sql, tick: { [self] in !lock.withLock { cancelRequested } })
            } catch let error as NativeError {
                if lock.withLock({ cancelRequested }) || SQLErrorParser.isInterrupt(error.text) { throw CancellationError() }
                throw EngineError.sql(SQLErrorParser.parse(error.text, sql: sql))
            }
        }
    }

    func list() async throws -> [ExtensionInfo] {
        guard let instance, !instance.isClosed else { throw EngineError.closed }
        return try await instance.meta.perform { connection in
            do { return try ExtensionReader.read(connection) } catch let error as NativeError {
                throw EngineError.sql(SQLErrorParser.parse(error.text, sql: ""))
            }
        }
    }

    func install(_ name: String) async throws {
        _ = try await run("INSTALL \(try LocalExtensions.checked(name)) FROM core")
    }

    func load(_ name: String) async throws {
        _ = try await run("LOAD \(try LocalExtensions.checked(name))")
    }

    private static func updates(_ rows: NativeRows) -> [ExtensionUpdate] {
        // extension_name, repository, update_result, previous_version, current_version
        (0..<rows.rowCount).map { row in
            let result = rows.cell(row, 2) ?? ""
            return ExtensionUpdate(name: rows.cell(row, 0) ?? "", updated: result == "UPDATED" || result == "REDOWNLOADED",
                                   previousVersion: rows.cell(row, 3).flatMap { $0.isEmpty ? nil : $0 },
                                   currentVersion: rows.cell(row, 4).flatMap { $0.isEmpty ? nil : $0 }, result: result)
        }
    }

    func update(_ name: String) async throws -> ExtensionUpdate {
        let checked = try LocalExtensions.checked(name)
        let rows = try await run("UPDATE EXTENSIONS (\(checked))")
        guard let update = LocalExtensions.updates(rows).first else {
            throw EngineError.failed("The extension \"\(name)\" is not installed.")
        }
        return update
    }

    func updateAll() async throws -> [ExtensionUpdate] {
        LocalExtensions.updates(try await run("UPDATE EXTENSIONS"))
    }

    func cancel() {
        let (active, worker): (Bool, Worker?) = lock.withLock {
            if running { cancelRequested = true }
            return (running, self.worker)
        }
        if active { worker?.connection.interrupt() }
    }
}
