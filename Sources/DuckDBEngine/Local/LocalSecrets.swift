// Secrets: listed, made and dropped on the instance's own connection; their values as bound
// parameters only.
internal import CDuckDB
import Foundation

extension NativeConnection {
    /// Runs a statement whose `$1`, `$2`, ... are the given texts. The texts are handed to
    /// DuckDB beside the statement, not in it.
    func execute(_ sql: String, binding values: [String]) throws {
        try withHandle { handle in
            var statement: duckdb_prepared_statement?
            defer { duckdb_destroy_prepare(&statement) }
            guard try DeepStack.run({ duckdb_prepare(handle, sql, &statement) }) == DuckDBSuccess else {
                throw NativeError(text: duckdb_prepare_error(statement).map { String(cString: $0) } ?? "The statement could not be prepared.")
            }
            for (index, value) in values.enumerated() {
                guard duckdb_bind_varchar(statement, idx_t(index + 1), value) == DuckDBSuccess else { throw NativeError(text: "A value could not be bound.") }
            }
            var result = duckdb_result()
            defer { duckdb_destroy_result(&result) }
            guard duckdb_execute_prepared(statement, &result) == DuckDBSuccess else {
                throw NativeError(text: duckdb_result_error(&result).map { String(cString: $0) } ?? "The statement failed.")
            }
        }
    }
}

extension LocalInstance {
    func secrets() async throws -> [SecretInfo] {
        guard !isClosed else { throw EngineError.closed }
        return try await meta.perform { connection in
            // (Not secret_string: DuckDB redacts it, and the rest of it is nobody's business either.)
            let rows = try connection.rows("SELECT name, type, provider, persistent::VARCHAR, storage, array_to_string(scope, chr(31)) FROM duckdb_secrets() ORDER BY name, persistent")
            return rows.map { row in
                SecretInfo(name: row[0] ?? "", type: row[1] ?? "", provider: row[2] ?? "", isPersistent: row[3] == "true", storage: row[4] ?? "",
                           scope: (row[5] ?? "").components(separatedBy: "\u{1F}").filter { !$0.isEmpty })
            }
        }
    }

    func secretTypes() async throws -> [SecretTypeInfo] {
        guard !isClosed else { throw EngineError.closed }
        return try await meta.perform { connection in
            try connection.rows("SELECT type, default_provider, coalesce(extension, '') FROM duckdb_secret_types() ORDER BY type").map {
                SecretTypeInfo(type: $0[0] ?? "", defaultProvider: $0[1] ?? "", extensionName: $0[2] ?? "")
            }
        }
    }

    func createSecret(_ spec: SecretSpec) async throws {
        guard !isClosed else { throw EngineError.closed }
        guard StateSettings.isName(spec.type), spec.options.allSatisfy({ StateSettings.isName($0.name) }) else { throw EngineError.failed("That is not a kind of secret.") }
        guard !spec.name.isEmpty else { throw EngineError.failed("A secret needs a name.") }
        let values = spec.values
        /// Whatever DuckDB says, without anything the spec holds.
        func scrubbed(_ message: String) -> String {
            var text = message
            for value in values where value.count >= 3 { text = text.replacingOccurrences(of: value, with: "•••") }
            return text
        }
        try await meta.perform { connection in
            // Each value is put into a variable of this connection through a bound parameter;
            // the CREATE SECRET statement names the variables. So no statement has a value in
            // its text: not for DuckDB's query log, not for the line DuckDB quotes in an error.
            let prefix = "__duckdb_app_secret_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(12) + "_"
            var variables: [String] = []
            defer { for name in variables { _ = try? connection.execute("RESET VARIABLE \(name)") } }
            func variable(_ value: String) throws -> String {
                let name = prefix + "\(variables.count)"
                try connection.execute("SET VARIABLE \(name) = $1", binding: [value])
                variables.append(name)
                return "getvariable('\(name)')"
            }
            do {
                var parts = ["TYPE \(spec.type)"]
                for option in spec.options { parts.append("\(option.name) \(try variable(option.value))") }
                if !spec.headers.isEmpty {
                    parts.append("EXTRA_HTTP_HEADERS MAP {" + (try spec.headers.map { "\(try variable($0.name)): \(try variable($0.value))" }).joined(separator: ", ") + "}")
                }
                if let scope = spec.scope, !scope.isEmpty { parts.append("SCOPE \(try variable(scope))") }
                let sql = "CREATE \(spec.replaceExisting ? "OR REPLACE " : "")\(spec.persistent ? "PERSISTENT " : "")SECRET \(sqlIdentifier(spec.name)) (\(parts.joined(separator: ", ")))"
                _ = try connection.execute(sql)
            } catch let error as NativeError {
                var parsed = SQLErrorParser.parse(error.text, sql: "")
                parsed.message = scrubbed(parsed.message)
                parsed.range = nil
                throw EngineError.sql(parsed)
            }
        }
    }

    func dropSecret(named name: String, persistent: Bool?) async throws {
        guard !isClosed else { throw EngineError.closed }
        let which = persistent.map { $0 ? "PERSISTENT " : "TEMPORARY " } ?? ""
        let sql = "DROP \(which)SECRET \(sqlIdentifier(name))"
        try await meta.perform { connection in
            do { _ = try connection.execute(sql) } catch let error as NativeError { throw EngineError.sql(SQLErrorParser.parse(error.text, sql: sql)) }
        }
    }
}
