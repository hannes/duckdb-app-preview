// Capturing what a session has set up (attached databases, settings, variables, ...) and
// putting it back; scratch databases. Everything here reads DuckDB's system functions.
internal import CDuckDB
import Foundation

/// Which settings are part of a state. The names are DuckDB's; `SettingsCanBeReplayed` in
/// the tests notices when a release adds one that cannot be set while the database runs.
enum StateSettings {
    /// Set by the engine for its own purposes, or handled elsewhere in the state.
    static let engineOwn: Set<String> = [
        "errors_as_json", "enable_progress_bar", "enable_progress_bar_print", "enable_profiling", "profiling_coverage", "profiling_mode",
        "profiling_output", "profile_output", "custom_profiling_settings", "default_transaction_invalidation_policy", "temp_directory",
        "max_temp_directory_size", "enable_external_file_cache", "external_file_cache_spill", "extension_directory", "search_path", "schema",
        // Follows from the number of threads and the memory limit (measured: it moves when threads is set).
        "write_buffer_row_group_memory_limit",
    ]
    /// Cannot be set while a database runs (measured with 2.0.1: each refuses even its own
    /// value), or must not be handed on (locking the configuration, unsigned extensions).
    static let neverReplayed: Set<String> = [
        "access_mode", "allow_community_extensions", "custom_user_agent", "disable_database_invalidation", "duckdb_api", "enable_external_access",
        "extension_repository_directory", "standard_vector_size", "allow_unsigned_extensions", "lock_configuration",
    ]
    static let extensionSwitches: Set<String> = ["autoinstall_known_extensions", "autoload_known_extensions"]
    /// A setting that holds a credential (`s3_secret_access_key`, `http_proxy_password`, `motherduck_token`): its value
    /// is never part of a state, which is written to a file and replayed.
    static func holdsCredential(_ name: String) -> Bool {
        let name = name.lowercased()
        // (Not everything with "secret" in its name is one: `secret_directory` is a place.)
        return name.hasSuffix("_secret") || ["password", "passwd", "token", "access_key", "secret_key", "account_key", "api_key", "encryption_key", "credential", "connection_string"].contains { name.contains($0) }
    }

    /// The location of an attached database on a server that has a credential written into it: a password after the
    /// name (`postgres://name:password@host`), or a word of a connection string or an address that holds one
    /// (`password=…`, `…token=…`, a signature). Such a location is never part of a state.
    static func locationHoldsCredential(_ location: String) -> Bool {
        guard !location.hasPrefix("/") else { return false }
        return location.range(of: "://[^/\\s:@]*:[^@/\\s]+@", options: .regularExpression) != nil
            || location.range(of: "(password|passwd|pwd|token|secret|access_?key|account_?key|api_?key|signature|credential)\\s*=", options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func isName(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { ($0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains(Character($0)))) || $0 == "_" || $0 == "." }
    }
    /// A type as DuckDB writes it, and nothing that could end the statement it is put into.
    static func isTypeName(_ text: String) -> Bool { !text.isEmpty && !text.contains(";") && !text.contains("--") && !text.contains("/*") && !text.contains("'") }
}

func isRemotePath(_ path: String, type: String) -> Bool {
    if !["duckdb", "sqlite"].contains(type.lowercased()) { return true }
    // "https://...", "s3://...", "md:...": a scheme before the first slash.
    guard let colon = path.firstIndex(of: ":") else { return false }
    let scheme = path[..<colon]
    return scheme.count > 1 && !scheme.contains("/") && scheme.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "+" || $0 == "-" }
}

extension NativeConnection {
    /// The rows of a statement as text; an error as the engine's.
    func rows(_ sql: String) throws -> [[String?]] {
        do {
            let result = try execute(sql)
            return (0..<result.rowCount).map { row in (0..<result.columnCount).map { result.cell(row, $0) } }
        } catch let error as NativeError {
            throw EngineError.sql(SQLErrorParser.parse(error.text, sql: sql))
        }
    }
    func message(of sql: String) -> String? {
        do { _ = try execute(sql); return nil } catch let error as NativeError { return SQLErrorParser.parse(error.text, sql: sql).message } catch { return "\(error)" }
    }
}

// MARK: capturing

extension LocalSession {
    func captureState() async throws -> SessionState {
        let task: Task<SessionState, Error> = lock.withLock {
            if let waitingCapture { return waitingCapture }
            let task = Task { try await self.capture() }
            waitingCapture = task
            return task
        }
        return try await task.value
    }

    private struct SessionPart {
        var settings: [String: String] = [:]
        var state = SessionState()
    }

    private func capture() async throws -> SessionState {
        let instance = self.instance
        let holdBefore = instance.insertionOrderHold
        let own: Result<SessionPart, Error> = await enqueue("") { [self] _ in
            // From here on a new call gets a capture of its own: this one may miss what comes after it.
            lock.withLock { waitingCapture = nil }
            guard !isClosed else { return .failure(EngineError.closed) }
            return Result { try self.readSessionPart() }
        }
        var part = try own.get()
        // The instance's part, on a connection that has no settings of its own.
        let (read, loaded): ([String: String], [String]) = try await instance.meta.perform { connection in
            let settings = try connection.rows("SELECT name, value FROM duckdb_settings() WHERE name NOT IN (SELECT unnest(aliases) FROM duckdb_settings())")
            let extensions = try connection.rows("SELECT extension_name FROM duckdb_extensions() WHERE loaded AND install_mode IS DISTINCT FROM 'STATICALLY_LINKED' ORDER BY extension_name")
            return (Dictionary(settings.compactMap { row in row[0].map { ($0, row[1] ?? "") } }, uniquingKeysWith: { a, _ in a }), extensions.compactMap { $0[0] })
        }
        // (On the instance's queue like everything the engine asks of DuckDB: nothing of it runs on a thread that exit does not wait for.)
        let defaults = try await instance.meta.perform { _ in instance.defaultSettings(withExtensions: loaded) }
        var globals = read
        // While a query runs anywhere in the instance the engine has insertion order on (LocalSession.run). It
        // does that only when the person has it off: that is what is captured, not the value of the moment.
        let holdAfter = instance.insertionOrderHold
        if holdBefore.isHeld || holdAfter.isHeld || holdBefore.begun != holdAfter.begun {
            globals["preserve_insertion_order"] = "false"
            part.settings["preserve_insertion_order"] = "false"
        }
        var state = part.state
        state.extensions = loaded
        state.extensionDirectory = instance.options.extensionDirectory?.path
        for name in globals.keys.sorted() {
            guard let global = globals[name], StateSettings.isName(name), !StateSettings.engineOwn.contains(name) else { continue }
            let session = part.settings[name] ?? global
            if StateSettings.extensionSwitches.contains(name) {
                // The app's own choice for the window is not the session's doing.
                let own = name.hasPrefix("autoinstall") ? instance.options.autoinstallExtensions : instance.options.autoloadExtensions
                if session != (own ? "true" : "false") { state.settings.append(.init(name: name, value: session)) }
                continue
            }
            // A setting of an extension whose default is not known counts as unchanged for the instance.
            let changedForAll = defaults[name].map { $0 != global } ?? false
            if StateSettings.neverReplayed.contains(name) {
                if changedForAll || session != global {
                    state.notCarried.append(.init(kind: .setting, name: name, reason: "The setting \(name) can only be chosen when a database is opened."))
                }
                continue
            }
            if StateSettings.holdsCredential(name) {
                if changedForAll || session != global {
                    state.notCarried.append(.init(kind: .setting, name: name, reason: "The setting \(name) holds a credential, which is not kept: set it again, or make a secret of it."))
                }
                continue
            }
            if changedForAll { state.globalSettings.append(.init(name: name, value: global)) }
            if session != global { state.settings.append(.init(name: name, value: session)) }
        }
        part.settings = [:]
        return state
    }

    /// On the session's queue: what only this connection knows.
    private func readSessionPart() throws -> SessionPart {
        let connection = worker.connection
        var part = SessionPart()
        var state = SessionState()
        for row in try connection.rows("SELECT name, value FROM duckdb_settings()") { if let name = row[0] { part.settings[name] = row[1] ?? "" } }

        let primary = instance.databaseName
        let options = try connection.rows("SELECT database_name, unnest(map_keys(options)), unnest(map_values(options)) FROM duckdb_databases() WHERE NOT internal")
        for row in try connection.rows("SELECT database_name, path, type, readonly::VARCHAR, encrypted::VARCHAR FROM duckdb_databases() WHERE NOT internal ORDER BY database_oid") {
            guard let name = row[0], name != primary, !name.hasPrefix("__duckdb_app_") else { continue }
            let type = row[2] ?? "duckdb"
            guard var path = row[1], !path.isEmpty else {
                state.notCarried.append(.init(kind: .memoryDatabase, name: name, reason: "The database \(name) is in memory: what is in it exists only in this window."))
                continue
            }
            if row[4] == "true" {
                state.notCarried.append(.init(kind: .encryptedDatabase, name: name, reason: "The database \(name) is encrypted, and its key is not kept: attach it again."))
                continue
            }
            let remote = isRemotePath(path, type: type)
            if remote, StateSettings.locationHoldsCredential(path) {
                state.notCarried.append(.init(kind: .encryptedDatabase, name: name, reason: "The database \(name) was attached with a password in its location, which is not kept: attach it again, or make a secret for it."))
                continue
            }
            // DuckDB keeps a path as it was written; one that is relative to the working directory would not be found from elsewhere.
            if !remote { path = URL(fileURLWithPath: path).standardizedFileURL.path }
            var attachment = SessionState.Attachment(name: name, path: path, type: type, readOnly: row[3] == "true", isRemote: remote)
            for option in options where option[0] == name { if let key = option[1] { attachment.options[key] = option[2] ?? "" } }
            state.attachments.append(attachment)
        }

        if let row = try connection.rows("SELECT current_database(), current_schema(), current_setting('search_path')").first {
            let database = row[0] ?? primary, schema = row[1] ?? "main", path = row[2] ?? ""
            lock.withLock { self.database = database; self.schema = schema }
            if database != primary || schema != "main" { state.currentDatabase = database; state.currentSchema = schema }
            if path.contains(",") { state.searchPath = path }
        }

        let limit = 1 << 20
        for row in try connection.rows("SELECT name, type FROM duckdb_variables() ORDER BY name") {
            guard let name = row[0], let type = row[1] else { continue }
            // The value itself, not the text duckdb_variables() has of it (there NULL is the word "NULL").
            let read = try connection.rows("SELECT CASE WHEN octet_length(v::VARCHAR::BLOB) <= \(limit) THEN v::VARCHAR END, (v IS NULL)::VARCHAR FROM (SELECT getvariable(\(sqlLiteral(name))) AS v)").first
            let isNull = read?[1] == "true"
            guard isNull || read?[0] != nil else {
                state.notCarried.append(.init(kind: .variable, name: name, reason: "The variable \(name) is too large to carry over."))
                continue
            }
            let variable = SessionState.Variable(name: name, type: type, text: isNull ? nil : read?[0])
            // Only what comes back as exactly the same value. (TRY_CAST: a failed conversion must not end a transaction of the user's.)
            let literal = "TRY_CAST(" + (variable.text.map(sqlLiteral) ?? "NULL") + " AS " + type + ")"
            let same = StateSettings.isTypeName(type) ? (try? connection.rows("SELECT (\(literal) IS NOT DISTINCT FROM getvariable(\(sqlLiteral(name))))::VARCHAR").first?.first) ?? nil : nil
            if same == "true" { state.variables.append(variable) } else {
                state.notCarried.append(.init(kind: .variable, name: name, reason: "The value of the variable \(name) cannot be written down exactly."))
            }
        }

        // (Statements that are prepared through DuckDB's C API, as the engine's own are, have a name DuckDB made up.)
        for row in try connection.rows("SELECT name, statement FROM duckdb_prepared_statements() WHERE name NOT LIKE 'duckdb_prepare_internal%' ORDER BY name") {
            if let name = row[0], let sql = row[1] { state.preparedStatements.append(.init(name: name, sql: sql)) }
        }

        for row in try connection.rows("SELECT table_name FROM duckdb_tables() WHERE temporary ORDER BY table_name") {
            state.notCarried.append(.init(kind: .temporaryTable, name: row[0] ?? "", reason: "Temporary tables exist only in this window's session."))
        }
        for row in try connection.rows("SELECT view_name FROM duckdb_views() WHERE temporary AND NOT internal ORDER BY view_name") {
            state.notCarried.append(.init(kind: .temporaryView, name: row[0] ?? "", reason: "Temporary views exist only in this window's session."))
        }
        for row in try connection.rows("SELECT DISTINCT function_name FROM duckdb_functions() WHERE database_name = 'temp' AND NOT internal ORDER BY function_name") {
            state.notCarried.append(.init(kind: .temporaryMacro, name: row[0] ?? "", reason: "Temporary macros exist only in this window's session."))
        }
        // Secrets are shown without their content, on purpose: they cannot and must not be read back.
        for row in try connection.rows("SELECT name FROM duckdb_secrets() WHERE NOT persistent ORDER BY name") {
            state.notCarried.append(.init(kind: .temporarySecret, name: row[0] ?? "", reason: "The secret \(row[0] ?? "") is not persistent: create it again, or with CREATE PERSISTENT SECRET."))
        }
        if isInTransaction {
            state.notCarried.append(.init(kind: .openTransaction, name: "", reason: "The open transaction stays in this window: commit it first, or its changes are not seen elsewhere."))
        }
        if instance.location == .memory {
            let count = try connection.rows("""
                SELECT ((SELECT count(*) FROM duckdb_tables() WHERE database_name = \(sqlLiteral(primary)))
                      + (SELECT count(*) FROM duckdb_views() WHERE database_name = \(sqlLiteral(primary)) AND NOT internal))::VARCHAR
                """).first?.first.flatMap { $0 }.flatMap { Int($0) } ?? 0
            if count > 0 {
                state.notCarried.append(.init(kind: .memoryDatabaseContents, name: primary,
                                              reason: "This window's database is in memory: its \(count == 1 ? "one table or view exists" : "\(count) tables and views exist") only here."))
            }
        }
        part.state = state
        return part
    }

    /// After a statement that may have changed it: where the session is now, and that its state may be another.
    func noteState() {
        // The engine's own settings of this connection, whatever the statement did to them.
        // (After lock_configuration they cannot be set any more, nor can they have been changed.)
        for setting in LocalSession.ownSettings { _ = try? worker.connection.execute(setting) }
        if let row = try? worker.connection.rows("SELECT current_database(), current_schema()").first, let database = row[0], let schema = row[1] {
            lock.withLock { self.database = database; self.schema = schema }
        }
        lock.withLock { revision += 1 }
    }

    // MARK: putting the session's part back

    func restore(_ state: SessionState) async -> RestoreReport {
        await instance.restoreIsOver()
        return await enqueue("") { [self] _ in
            var report = RestoreReport()
            func apply(_ kind: SessionStateStatement.Kind, _ name: String, _ sql: String?) {
                guard !isClosed else { report.items.append(.init(kind: kind, name: name, outcome: .failed(EngineError.closed.description))); return }
                guard state.version <= SessionState.currentVersion else { report.items.append(.init(kind: kind, name: name, outcome: .skipped("It was saved by a newer version of the app."))); return }
                guard let sql else { report.items.append(.init(kind: kind, name: name, outcome: .skipped("It is not something that can be set."))); return }
                report.items.append(.init(kind: kind, name: name, outcome: worker.connection.message(of: sql).map { .failed($0) } ?? .restored))
            }
            for setting in state.settings {
                let allowed = StateSettings.isName(setting.name) && !StateSettings.engineOwn.contains(setting.name) && !StateSettings.neverReplayed.contains(setting.name)
                apply(.setting, setting.name, allowed ? SessionState.settingSQL(setting, global: false) : nil)
            }
            if let sql = state.currentDatabaseSQL { apply(.currentDatabase, state.currentDatabase ?? "", sql) }
            for variable in state.variables { apply(.variable, variable.name, StateSettings.isTypeName(variable.type) ? SessionState.variableSQL(variable) : nil) }
            for prepared in state.preparedStatements {
                // One statement, and one that DuckDB wrote itself.
                let single = instance.syntax.statements(in: prepared.sql).count == 1
                apply(.preparedStatement, prepared.name, single ? "PREPARE " + sqlIdentifier(prepared.name) + " AS " + prepared.sql : nil)
            }
            noteState()
            return report
        }
    }
}

// MARK: putting the instance's part back

extension LocalInstance {
    var isRestoring: Bool { lock.withLock { restoresRunning > 0 } }

    func restoreEvents() -> AsyncStream<RestoreEvent> {
        AsyncStream { continuation in
            let id = UUID()
            if isClosed { continuation.finish(); return }
            lock.withLock { restoreListeners[id] = continuation }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.withLock { self.restoreListeners[id] = nil }
            }
        }
    }
    private func tell(_ event: RestoreEvent) {
        for listener in lock.withLock({ Array(restoreListeners.values) }) { listener.yield(event) }
    }
    /// Returns when no restore of the instance is running.
    func restoreIsOver() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let running: Bool = lock.withLock {
                if restoresRunning > 0 { restoreWaiters.append(continuation); return true }
                return false
            }
            if !running { continuation.resume() }
        }
    }

    func restore(_ state: SessionState, remote: RemoteRestore) async -> RestoreReport {
        lock.withLock { restoresRunning += 1 }
        tell(.started(attachments: state.attachments.map(\.name)))
        var report = RestoreReport()
        func done(_ item: RestoreItem) { report.items.append(item); tell(.item(item)) }
        defer {
            let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
                restoresRunning -= 1
                guard restoresRunning == 0 else { return [] }
                let all = restoreWaiters; restoreWaiters = []; return all
            }
            catalogMayHaveChanged()
            tell(.finished(report))
            for waiter in waiters { waiter.resume() }
        }
        guard state.version <= SessionState.currentVersion else {
            let newer = RestoreItem.Outcome.skipped("It was saved by a newer version of the app.")
            for name in state.extensions { done(.init(kind: .extension, name: name, outcome: newer)) }
            for setting in state.globalSettings { done(.init(kind: .setting, name: setting.name, outcome: newer)) }
            for attachment in state.attachments { done(.init(kind: .attachment, name: attachment.name, outcome: newer)) }
            return report
        }
        let worker: Worker
        do {
            worker = try lock.withLock { restoreWorker } ?? makeWorker(label: "restore")
            lock.withLock { restoreWorker = worker }
        } catch {
            for attachment in state.attachments { done(.init(kind: .attachment, name: attachment.name, outcome: .failed("\(error)"))) }
            return report
        }
        /// One statement, by itself; an interrupt (the task was cancelled) ends it.
        func run(_ sql: String) async -> String? {
            await withTaskCancellationHandler {
                do { return try await worker.perform { $0.message(of: sql) } } catch { return EngineError.closed.description }
            } onCancel: { worker.connection.interrupt() }
        }
        func outcome(_ sql: String?) async -> RestoreItem.Outcome {
            if Task.isCancelled { return .cancelled }
            if isClosed { return .failed(EngineError.closed.description) }
            guard let sql else { return .skipped("It is not something that can be set.") }
            let message = await run(sql)
            if message != nil, Task.isCancelled { return .cancelled }
            return message.map { .failed($0) } ?? .restored
        }

        for name in state.extensions { done(.init(kind: .extension, name: name, outcome: await outcome(StateSettings.isName(name) ? "LOAD " + sqlIdentifier(name) : nil))) }
        for setting in state.globalSettings {
            let allowed = StateSettings.isName(setting.name) && !StateSettings.engineOwn.contains(setting.name) && !StateSettings.neverReplayed.contains(setting.name)
                && !StateSettings.extensionSwitches.contains(setting.name)
            done(.init(kind: .setting, name: setting.name, outcome: await outcome(allowed ? SessionState.settingSQL(setting, global: true) : nil)))
        }
        let attached: Set<String> = (try? await worker.perform { connection in
            Set(try connection.rows("SELECT database_name FROM duckdb_databases()").compactMap { $0[0]?.lowercased() })
        }) ?? []
        for attachment in state.attachments {
            func item(_ outcome: RestoreItem.Outcome) { done(.init(kind: .attachment, name: attachment.name, outcome: outcome)) }
            // Not what the state says, but what the path is: a state is read from a file.
            let isRemote = attachment.isRemote || isRemotePath(attachment.path, type: attachment.type)
            if Task.isCancelled { item(.cancelled); continue }
            if attached.contains(attachment.name.lowercased()) { item(.restored); continue }
            guard StateSettings.isName(attachment.type) else { item(.skipped("\(attachment.type) is not a kind of database.")); continue }
            if isRemote {
                if remote == .localOnly { item(.skipped("It is not on this Mac.")); continue }
                if remote == .ask { item(.needsConsent); continue }
            } else {
                let file = URL(fileURLWithPath: attachment.path)
                // A missing file would be created by ATTACH: an empty database under the old name.
                guard FileManager.default.fileExists(atPath: file.path) else { item(.failed("The file \(attachment.path) is not there any more.")); continue }
                if otherHolder(of: file) != nil { item(.failed("\(file.lastPathComponent) is open in another window.")); continue }
            }
            item(await outcome(SessionState.attachSQL(attachment)))
        }
        _ = try? await worker.perform { [self] connection in refreshForeignDatabases(connection) }
        return report
    }

    /// DuckDB's own values of all settings, with the given extensions loaded (their settings
    /// exist only then): from a database of its own that is opened for the question.
    func defaultSettings(withExtensions extensions: [String]) -> [String: String] {
        if let cached = lock.withLock({ defaultSettingsCache }), cached.extensions == extensions { return cached.values }
        var settings: [(String, String)] = [("autoinstall_known_extensions", "false")]
        if let directory = options.extensionDirectory { settings.append(("extension_directory", directory.path)) }
        // (The engine's own number of threads is no setting a person made.)
        settings += configuration.threadSettings
        // (A database of its own, opened and closed here: the exit handler waits for it.)
        guard ExitGuard.shared.begin() else { return [:] }
        defer { ExitGuard.shared.end() }
        guard let database = try? NativeDatabase(path: nil, settings: settings), let connection = try? database.connect() else { return [:] }
        defer { connection.close(); database.close() }
        for name in extensions where StateSettings.isName(name) { _ = try? connection.execute("LOAD " + sqlIdentifier(name)) }
        let rows = (try? connection.rows("SELECT name, value FROM duckdb_settings()")) ?? []
        let values = Dictionary(rows.compactMap { row in row[0].map { ($0, row[1] ?? "") } }, uniquingKeysWith: { a, _ in a })
        lock.withLock { defaultSettingsCache = (extensions, values) }
        return values
    }
}

// MARK: scratch databases

extension LocalEngine {
    /// The name of the file makes the name of the database.
    static let reservedDatabaseNames: Set<String> = ["memory", "system", "temp", "main", LocalInstance.storeName]

    public func newScratchDatabase() throws -> URL { try makeScratch(named: "memory") }

    public func newScratchDatabase(named name: String) throws -> URL {
        let plain = !name.isEmpty && name.count <= 63 && name.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || $0 == "_" || ("0"..."9").contains(Character($0))) }
            && !("0"..."9").contains(name.first!)
        guard plain else { throw EngineError.failed("\(name) cannot be the name of a database: letters, digits and underscores only, not beginning with a digit.") }
        let lower = name.lowercased()
        guard !LocalEngine.reservedDatabaseNames.contains(lower), localSyntaxIsPlainName(name) else { throw EngineError.failed("\(name) is a name DuckDB keeps for itself.") }
        guard !scratchFiles().contains(where: { $0.deletingPathExtension().lastPathComponent.lowercased() == lower }), !openDatabaseNames().contains(lower) else {
            throw EngineError.failed("There is a database called \(name) already.")
        }
        return try makeScratch(named: name)
    }

    private func makeScratch(named name: String) throws -> URL {
        let directory = configuration.scratchRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // The name is taken from now on, before the file exists.
        try? name.write(to: directory.appendingPathComponent(".name"), atomically: true, encoding: .utf8)
        return directory.appendingPathComponent(name + ".duckdb")
    }

    /// The database file of every scratch directory, there yet or not.
    private func scratchFiles() -> [URL] {
        let manager = FileManager.default
        let directories = (try? manager.contentsOfDirectory(at: configuration.scratchRoot, includingPropertiesForKeys: nil)) ?? []
        return directories.compactMap { directory -> URL? in
            guard UUID(uuidString: directory.lastPathComponent) != nil else { return nil }
            if let name = try? String(contentsOf: directory.appendingPathComponent(".name"), encoding: .utf8), !name.isEmpty { return directory.appendingPathComponent(name + ".duckdb") }
            let files = ((try? manager.contentsOfDirectory(atPath: directory.path)) ?? []).filter { $0.hasSuffix(".duckdb") }
            return files.first.map { directory.appendingPathComponent($0) }
        }
    }

    public func scratchDatabases() async -> [ScratchDatabase] {
        let manager = FileManager.default
        var out: [ScratchDatabase] = []
        for file in scratchFiles() {
            guard let attributes = try? manager.attributesOfItem(atPath: file.path) else { continue }
            let directory = file.deletingLastPathComponent()
            let inside = (try? manager.subpathsOfDirectory(atPath: directory.path)) ?? []
            let bytes = inside.reduce(0) { $0 + (((try? manager.attributesOfItem(atPath: directory.appendingPathComponent($1).path))?[.size] as? Int) ?? 0) }
            out.append(ScratchDatabase(file: file, modified: (attributes[.modificationDate] as? Date) ?? .distantPast, byteSize: bytes, isOpen: openInstance(at: file) != nil))
        }
        return out.sorted { $0.modified > $1.modified }
    }

    private func checkIsScratch(_ file: URL) throws {
        let directory = file.deletingLastPathComponent()
        let root = configuration.scratchRoot.resolvingSymlinksInPath().standardizedFileURL.path
        guard file.pathExtension == "duckdb", UUID(uuidString: directory.lastPathComponent) != nil,
              directory.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path == root else {
            throw EngineError.failed("\(file.path) is not a scratch database.")
        }
    }

    public func removeScratchDatabase(_ file: URL) async throws {
        try checkIsScratch(file)
        if openInstance(at: file) != nil { throw EngineError.alreadyOpen(file) }
        try FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }

    @discardableResult public func saveScratchDatabase(_ file: URL, to destination: URL, keepingScratch: Bool) async throws -> URL {
        try checkIsScratch(file)
        let manager = FileManager.default
        if LocalEngine.key(destination) == LocalEngine.key(file) { throw EngineError.failed("That is the scratch database itself.") }
        if openInstance(at: destination) != nil { throw EngineError.alreadyOpen(destination) }
        if SavedFile.holder(of: destination) != nil { throw EngineError.failed("\(destination.lastPathComponent) is open in another program. Close it there first, or save under another name.") }
        if let instance = openInstance(at: file) as? LocalInstance {
            // Attached in another window: that window's to let go of.
            guard instance.location.fileURL.map(LocalEngine.key) == LocalEngine.key(file) else { throw EngineError.alreadyOpen(file) }
            if instance.hasWorkInProgress { throw EngineError.failed("A statement is running or a transaction is open in this window. Let it finish first.") }
            // Everything into the file itself, then the file is let go of.
            try await instance.meta.perform { connection in
                do { _ = try connection.execute("CHECKPOINT") } catch let error as NativeError { throw EngineError.sql(SQLErrorParser.parse(error.text, sql: "CHECKPOINT")) }
            }
            await instance.close()
        }
        guard manager.fileExists(atPath: file.path) else { throw EngineError.failed("The scratch database has nothing in it yet.") }
        // Beside the destination first, then into its place in one step: a failure half-way leaves what was there.
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).saving")
        let wal = URL(fileURLWithPath: file.path + ".wal"), stagingWAL = URL(fileURLWithPath: staging.path + ".wal")
        let hasWAL = manager.fileExists(atPath: wal.path)
        do {
            try manager.copyItem(at: file, to: staging)
            if hasWAL { try manager.copyItem(at: wal, to: stagingWAL) }
            try SavedFile.place(staging, onto: destination)
        } catch {
            try? manager.removeItem(at: staging)
            try? manager.removeItem(at: stagingWAL)
            throw EngineError.failed("The database could not be saved to \(destination.path): \(error.localizedDescription)")
        }
        if !keepingScratch { try? manager.removeItem(at: file.deletingLastPathComponent()) }
        return destination
    }
}
