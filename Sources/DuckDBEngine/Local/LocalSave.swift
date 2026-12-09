// "Save As": the window's own database into a new file, and its kept results after it.
import Foundation

extension LocalInstance {
    func saveDatabase(to url: URL, replacing: Bool, onProgress: (@Sendable (QueryProgress) -> Void)?) async throws -> SaveOutcome {
        guard !isClosed else { throw EngineError.closed }
        if hasWorkInProgress { throw EngineError.failed("A statement is running or a transaction is open in this window. Let it finish first.") }
        let manager = FileManager.default
        if let own = location.fileURL, LocalEngine.key(own) == LocalEngine.key(url) { throw EngineError.failed("That is the file this window is on.") }
        if engine?.openInstance(at: url) != nil { throw EngineError.alreadyOpen(url) }
        if manager.fileExists(atPath: url.path), !replacing { throw EngineError.failed("\(url.lastPathComponent) is there already.") }
        // (Replaced under a program that has it open as a database, the file would be gone for that program and what it writes with it.)
        if SavedFile.holder(of: url) != nil { throw EngineError.failed("\(url.lastPathComponent) is open in another program. Close it there first, or save under another name.") }

        // Beside the destination under a name of its own; in its place only when it is whole.
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let staging = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(token).saving")
        let alias = "__duckdb_app_save_" + token.prefix(8)
        let worker = try makeWorker(label: "save")
        let cancelled = Flag()
        let started = monotonicSeconds()
        func run(_ sql: String) async throws -> NativeRows {
            try await withTaskCancellationHandler {
                try await worker.perform { connection in
                    do {
                        return try connection.execute(sql, tick: {
                            if let onProgress {
                                let (percentage, done, total) = connection.progress()
                                onProgress(QueryProgress(fraction: percentage < 0 ? nil : min(1, percentage / 100), rowsProcessed: done, totalRows: total, elapsed: monotonicSeconds() - started))
                            }
                            return !cancelled.isSet
                        })
                    } catch let error as NativeError {
                        if cancelled.isSet || SQLErrorParser.isInterrupt(error.text) { throw CancellationError() }
                        throw EngineError.sql(SQLErrorParser.parse(error.text, sql: sql))
                    }
                }
            } onCancel: {
                cancelled.set()
                worker.connection.interrupt()
            }
        }
        func cleanUp() async {
            _ = try? await worker.perform { connection in _ = try? connection.execute("DETACH \(alias)") }
            for suffix in ["", ".wal"] { try? manager.removeItem(atPath: staging.path + suffix) }
        }
        defer { worker.queue.async { worker.connection.close() } }
        do {
            let source = sqlIdentifier(databaseName)
            _ = try await run("SET enable_progress_bar = true")
            _ = try await run("SET enable_progress_bar_print = false")
            // (READ_WRITE said aloud: beside a read-only database an attached one would be read-only as well.)
            _ = try await run("ATTACH \(sqlLiteral(staging.path)) AS \(alias) (READ_WRITE)")
            _ = try await run("COPY FROM DATABASE \(source) TO \(alias)")
            // What is there, against what arrived.
            var missing: [String] = []
            let name = sqlLiteral(databaseName), copy = sqlLiteral(alias)
            let checks: [(String, String)] = [
                ("tables", "SELECT schema_name || '.' || table_name, estimated_size::VARCHAR FROM duckdb_tables() WHERE database_name = %@ AND NOT temporary"),
                ("views", "SELECT schema_name || '.' || view_name, '' FROM duckdb_views() WHERE database_name = %@ AND NOT internal AND NOT temporary"),
                ("indexes", "SELECT schema_name || '.' || index_name, '' FROM duckdb_indexes() WHERE database_name = %@"),
                ("sequences", "SELECT schema_name || '.' || sequence_name, coalesce(last_value::VARCHAR, '') FROM duckdb_sequences() WHERE database_name = %@"),
                ("macros", "SELECT DISTINCT schema_name || '.' || function_name, '' FROM duckdb_functions() WHERE database_name = %@ AND NOT internal"),
                ("types", "SELECT schema_name || '.' || type_name, '' FROM duckdb_types() WHERE database_name = %@ AND NOT internal"),
                ("schemas", "SELECT schema_name, '' FROM duckdb_schemas() WHERE database_name = %@ AND NOT internal"),
            ]
            for (what, sql) in checks {
                func read(_ database: String) async throws -> [String: String] {
                    let rows = try await run(sql.replacingOccurrences(of: "%@", with: database))
                    return Dictionary((0..<rows.rowCount).map { (rows.cell($0, 0) ?? "", rows.cell($0, 1) ?? "") }, uniquingKeysWith: { a, _ in a })
                }
                let before = try await read(name), after = try await read(copy)
                // (What DuckDB says of a table's size is an estimate that still counts rows which were deleted and
                // not cleaned away; the copy has none of those. Where the two differ the rows are counted.)
                var places: [String: String] = [:]
                if what == "tables", before.contains(where: { after[$0.key] != nil && after[$0.key] != $0.value }) {
                    let rows = try await run("SELECT schema_name || '.' || table_name, schema_name, table_name FROM duckdb_tables() WHERE database_name = \(name) AND NOT temporary")
                    for row in 0..<rows.rowCount { places[rows.cell(row, 0) ?? ""] = sqlIdentifier(rows.cell(row, 1) ?? "") + "." + sqlIdentifier(rows.cell(row, 2) ?? "") }
                }
                for (item, value) in before.sorted(by: { $0.key < $1.key }) {
                    if after[item] == nil { missing.append("\(item) (\(what)) is not in the saved file.") }
                    else if after[item] != value {
                        guard what == "tables" else { missing.append("\(item) (\(what)) differs in the saved file."); continue }
                        guard let place = places[item] else { missing.append("\(item) has \(after[item] ?? "?") rows in the saved file, \(value) here."); continue }
                        let here = try await run("SELECT count(*)::VARCHAR FROM \(source).\(place)").cell(0, 0) ?? "?"
                        let there = try await run("SELECT count(*)::VARCHAR FROM \(alias).\(place)").cell(0, 0) ?? "?"
                        if here != there { missing.append("\(item) has \(there) rows in the saved file, \(here) here.") }
                    }
                }
            }
            _ = try await run("CHECKPOINT \(alias)")
            _ = try await run("DETACH \(alias)")
            try Task.checkCancellation()
            try SavedFile.place(staging, onto: url)
            let bytes = ((try? manager.attributesOfItem(atPath: url.path))?[.size] as? Int) ?? 0
            return SaveOutcome(file: url, byteSize: bytes, notCarried: missing)
        } catch {
            await cleanUp()
            if error is CancellationError || cancelled.isSet { throw CancellationError() }
            if error is EngineError { throw error }
            throw EngineError.failed("The database could not be saved to \(url.path): \(error.localizedDescription)")
        }
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

extension LocalEngine {
    @discardableResult public func moveResultStore(fromDatabase old: URL, toDatabase new: URL) async throws -> Bool {
        if openInstance(at: old) != nil { throw EngineError.alreadyOpen(old) }
        if openInstance(at: new) != nil { throw EngineError.alreadyOpen(new) }
        let directory = configuration.resultStoreDirectory
        let newIdentity = "file:" + LocalEngine.key(new)
        let from = ResultStoreFiles.file(for: "file:" + LocalEngine.key(old), in: directory), to = ResultStoreFiles.file(for: newIdentity, in: directory)
        let manager = FileManager.default
        guard manager.fileExists(atPath: from.path) else { return false }
        // Nobody may open either while they are moved.
        guard claimStore(from.path) else { throw EngineError.alreadyOpen(old) }
        defer { releaseStore(from.path) }
        guard claimStore(to.path) else { throw EngineError.alreadyOpen(new) }
        defer { releaseStore(to.path) }
        ResultStoreFiles.remove(to)
        do {
            if manager.fileExists(atPath: from.path + ".wal") { try manager.moveItem(atPath: from.path + ".wal", toPath: to.path + ".wal") }
            try manager.moveItem(at: from, to: to)
        } catch {
            throw EngineError.failed("The kept results could not be moved: \(error.localizedDescription)")
        }
        ResultStoreFiles.remove(from)
        ResultStoreFiles.writeSidecar(of: to, identity: newIdentity, databasePath: LocalEngine.key(new), engineVersion: Native.libraryVersion)
        return true
    }
}
