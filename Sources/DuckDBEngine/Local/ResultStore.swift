// The result store on disk: where it is, what is kept in it across restarts, cleaning up.
//
// A store is one DuckDB database file. Every query result is a table of its own in it
// (r_<uuid>); sort orders (o_<uuid>) and statistics samples live there too. A PERSISTENT store
// (InstanceOptions.resultStoreKey) also has the table __results with one row per kept result,
// and a small JSON file beside it (<file>.json) that says whose store it is and when it was
// last opened, so that old stores can be found without opening them.
//
// A result is "kept" from the moment its row is in __results; a table without a row (a
// preview, a sort order, a run that the process did not survive) is dropped when the store is
// opened the next time. So a kept result is complete or absent.
#if canImport(CryptoKit)
import CryptoKit
#else
import SHA256Fallback
#endif
import Foundation

enum ResultStoreFiles {
    /// The file of the persistent store for a key: "file:<resolved path>" or "name:<name>".
    static func file(for identity: String, in directory: URL) -> URL {
        let digest = SHA256.hash(data: Data(identity.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("store-\(digest).duckdb")
    }
    /// A store that goes with its instance.
    static func ephemeralFile(in directory: URL) -> URL {
        directory.appendingPathComponent("results-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString).duckdb")
    }
    static func sidecar(of store: URL) -> URL { URL(fileURLWithPath: store.path + ".json") }

    static func remove(_ store: URL) {
        for suffix in ["", ".wal", ".json", ".tmp"] { try? FileManager.default.removeItem(atPath: store.path + suffix) }
    }

    static func writeSidecar(of store: URL, identity: String, databasePath: String?, engineVersion: String) {
        let document: [String: Any] = ["identity": identity, "databasePath": databasePath ?? NSNull(), "engineVersion": engineVersion,
                                       "lastOpened": ISO8601DateFormatter().string(from: Date())]
        if let data = try? JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: sidecar(of: store), options: .atomic)
        }
    }

    struct Sidecar { let databasePath: String?; let lastOpened: Date? }
    static func readSidecar(of store: URL) -> Sidecar? {
        guard let data = try? Data(contentsOf: sidecar(of: store)), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return Sidecar(databasePath: object["databasePath"] as? String, lastOpened: (object["lastOpened"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) })
    }

    /// The process id in the name of an ephemeral store.
    static func ephemeralOwner(_ name: String) -> Int32? {
        guard name.hasPrefix("results-"), name.hasSuffix(".duckdb") else { return nil }
        return name.dropFirst("results-".count).split(separator: "-").first.flatMap { Int32($0) }
    }
}

/// One row of __results.
struct KeptResult {
    var id: UUID
    var table: String
    var createdAt: Date
    var statement: String
    var elapsed: Double
    var rowCount: Int
    var isComplete: Bool
    var byteSize: Int
    var columns: [ResultColumn]
    var storeColumns: [String]
    var clientInfo: String?
    var fingerprint: String?
}

enum ResultStoreSchema {
    static let table = "\(LocalInstance.storeName).main.__results"

    static let create = """
        CREATE TABLE IF NOT EXISTS \(table) (id VARCHAR, table_name VARCHAR, created_at DOUBLE, statement VARCHAR, elapsed DOUBLE, row_count BIGINT,
            is_complete BOOLEAN, byte_size BIGINT, columns VARCHAR, client_info VARCHAR, fingerprint VARCHAR)
        """

    static func insert(_ kept: KeptResult) -> String {
        let columns = kept.columns.enumerated().map { index, column in
            ["name": column.name, "type": column.typeName, "stored": index < kept.storeColumns.count ? kept.storeColumns[index] : column.name]
        }
        let json = (try? JSONSerialization.data(withJSONObject: columns)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        func text(_ value: String?) -> String { value.map(sqlLiteral) ?? "NULL" }
        return "INSERT INTO \(table) VALUES (\(sqlLiteral(kept.id.uuidString)), \(sqlLiteral(kept.table)), \(kept.createdAt.timeIntervalSince1970), \(sqlLiteral(kept.statement)), "
            + "\(kept.elapsed), \(kept.rowCount), \(kept.isComplete), \(kept.byteSize), \(sqlLiteral(json)), \(text(kept.clientInfo)), \(text(kept.fingerprint)))"
    }

    static let select = "SELECT id, table_name, created_at::VARCHAR, statement, elapsed::VARCHAR, row_count::VARCHAR, is_complete::VARCHAR, byte_size::VARCHAR, columns, client_info, fingerprint "
        + "FROM \(table) ORDER BY created_at, id"

    static func read(_ rows: NativeRows) -> [KeptResult] {
        (0..<rows.rowCount).compactMap { row in
            guard let id = rows.cell(row, 0).flatMap({ UUID(uuidString: $0) }), let table = rows.cell(row, 1) else { return nil }
            var columns: [ResultColumn] = [], stored: [String] = []
            if let data = rows.cell(row, 8)?.data(using: .utf8), let list = try? JSONSerialization.jsonObject(with: data) as? [[String: String]] {
                for item in list {
                    let type = item["type"] ?? ""
                    columns.append(ResultColumn(name: item["name"] ?? "", typeName: type, typeClass: columnClass(ofTypeNamed: type)))
                    stored.append(item["stored"] ?? item["name"] ?? "")
                }
            }
            return KeptResult(id: id, table: table, createdAt: Date(timeIntervalSince1970: Double(rows.cell(row, 2) ?? "") ?? 0), statement: rows.cell(row, 3) ?? "",
                              elapsed: Double(rows.cell(row, 4) ?? "") ?? 0, rowCount: Int(rows.cell(row, 5) ?? "") ?? 0, isComplete: rows.cell(row, 6) == "true",
                              byteSize: Int(rows.cell(row, 7) ?? "") ?? 0, columns: columns, storeColumns: stored, clientInfo: rows.cell(row, 9), fingerprint: rows.cell(row, 10))
        }
    }

    /// After opening a persistent store: the table of kept results exists, tables that belong
    /// to no kept result are dropped, rows whose table is gone are deleted, and the space is given back.
    static func tidy(_ connection: NativeConnection) throws {
        _ = try connection.execute(create)
        let tables = try connection.execute("SELECT table_name FROM duckdb_tables() WHERE database_name = \(sqlLiteral(LocalInstance.storeName)) AND table_name <> '__results'")
        let kept = Set(try connection.execute("SELECT table_name FROM \(table)").cells.compactMap { $0 })
        var present: Set<String> = []
        for row in 0..<tables.rowCount {
            guard let name = tables.cell(row, 0) else { continue }
            if kept.contains(name) { present.insert(name) } else { _ = try connection.execute("DROP TABLE IF EXISTS \(LocalInstance.storeTable(name))") }
        }
        for name in kept.subtracting(present) { _ = try connection.execute("DELETE FROM \(table) WHERE table_name = \(sqlLiteral(name))") }
        _ = try? connection.execute("CHECKPOINT \(LocalInstance.storeName)")
    }
}

extension LocalEngine {
    public func resultStoresByteSize() async -> Int {
        let directory = configuration.resultStoreDirectory
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                var total = 0
                for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] {
                    total += ((try? FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(name).path))?[.size] as? Int) ?? 0
                }
                continuation.resume(returning: total)
            }
        }
    }

    @discardableResult public func removeResultStores(unusedForDays: Int?) async -> Int {
        let directory = configuration.resultStoreDirectory
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { [self] in
                var removed = 0
                let now = Date()
                // Nothing there: a directory listing and nothing else.
                for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasSuffix(".duckdb") {
                    let store = directory.appendingPathComponent(name)
                    var remove = false
                    if let owner = ResultStoreFiles.ephemeralOwner(name) {
                        // What a process left behind that did not close its instances: gone when the process is.
                        // (This process's own are in use, or about to be.)
                        remove = owner != ProcessInfo.processInfo.processIdentifier && kill(owner, 0) != 0 && errno == ESRCH
                    } else if name.hasPrefix("store-") {
                        if let days = unusedForDays {
                            let sidecar = ResultStoreFiles.readSidecar(of: store)
                            let last = sidecar?.lastOpened ?? ((try? FileManager.default.attributesOfItem(atPath: store.path))?[.modificationDate] as? Date) ?? now
                            if now.timeIntervalSince(last) > Double(days) * 86_400 { remove = true }
                            // Its database was deleted. (Not when the folder it was in is not there either: a volume
                            // that is not mounted now. Such a store goes when it has not been used for that long.)
                            if let path = sidecar?.databasePath, !FileManager.default.fileExists(atPath: path),
                               FileManager.default.fileExists(atPath: (path as NSString).deletingLastPathComponent) { remove = true }
                        } else {
                            remove = true
                        }
                    }
                    // A store that an instance holds, or is opening this moment, is never touched.
                    if remove, ifUnclaimed(store.path, { ResultStoreFiles.remove(store) }) { removed += 1 }
                }
                // The temporary directories of instances whose process is gone (not counted: they are not stores).
                let temporary = configuration.temporaryRoot
                for name in (try? FileManager.default.contentsOfDirectory(atPath: temporary.path)) ?? [] where name.hasPrefix("tmp-") {
                    guard let owner = name.dropFirst("tmp-".count).split(separator: "-").first.flatMap({ Int32($0) }) else { continue }
                    if owner != ProcessInfo.processInfo.processIdentifier, kill(owner, 0) != 0, errno == ESRCH {
                        try? FileManager.default.removeItem(at: temporary.appendingPathComponent(name))
                    }
                }
                continuation.resume(returning: removed)
            }
        }
    }
}
