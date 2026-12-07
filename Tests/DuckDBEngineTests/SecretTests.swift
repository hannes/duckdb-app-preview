// Secrets: listed without their content, made, dropped; and what a secret holds is nowhere but in DuckDB.
import Foundation
import Testing
@testable import DuckDBEngine
import DuckDBEngineMock

@Suite struct Secrets {
    /// Every file under a directory that has the text in it.
    static func files(under directory: URL, containing text: String) -> [String] {
        let needle = Data(text.utf8)
        var found: [String] = []
        for path in (try? FileManager.default.subpathsOfDirectory(atPath: directory.path)) ?? [] {
            let file = directory.appendingPathComponent(path)
            guard let data = try? Data(contentsOf: file), data.range(of: needle) != nil else { continue }
            found.append(path)
        }
        return found.sorted()
    }

    @Test func theyAreMadeListedAndDropped() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        // What can be made without installing anything: httpfs is built in.
        let types = try await instance.secretTypes()
        #expect(Set(types.map(\.type)).isSuperset(of: ["s3", "r2", "gcs", "http", "huggingface"]) && !types.contains { $0.type == "azure" })
        #expect(types.first { $0.type == "s3" }?.extensionName == "httpfs" && types.first { $0.type == "http" }?.extensionName == "")
        #expect(try await instance.secrets().isEmpty)

        try await instance.createSecret(SecretSpec(name: "bucket", kind: .s3(keyID: "AKIAKEY", secret: "s3-secret-value", region: "eu-west-1", endpoint: "s3.example.com", urlStyle: "path", useSSL: true),
                                                   scope: "s3://bucket/prefix"))
        try await instance.createSecret(SecretSpec(name: "My \"R2\"", kind: .r2(accountID: "account", keyID: "k", secret: "r2-secret")))
        try await instance.createSecret(SecretSpec(name: "g", kind: .gcs(keyID: "k", secret: "gcs-secret")))
        try await instance.createSecret(SecretSpec(name: "web", kind: .http(bearerToken: "it's a 'token'; --", extraHeaders: ["X-Key": "header value", "X-Other": "o"])))
        try await instance.createSecret(SecretSpec(name: "hub", kind: .huggingFace(token: "hf_token"), persistent: true))
        try await instance.createSecret(SecretSpec(name: "plain", kind: .other(type: "s3", options: ["KEY_ID": "a", "SECRET": "b", "REGION": "us-east-1"])))
        let listed = try await instance.secrets()
        #expect(listed.map(\.name) == ["My \"R2\"", "bucket", "g", "hub", "plain", "web"])
        let bucket = try #require(listed.first { $0.name == "bucket" })
        #expect(bucket.type == "s3" && bucket.provider == "config" && !bucket.isPersistent && bucket.storage == "memory" && bucket.scope == ["s3://bucket/prefix"])
        #expect(listed.first { $0.name == "hub" }?.isPersistent == true && listed.first { $0.name == "g" }?.scope.isEmpty == false)
        // DuckDB uses them: the secret that applies to a path is the one made for it.
        let session = try instance.newSession()
        #expect(try await scalar(session, "SELECT name FROM which_secret('s3://bucket/prefix/file.parquet', 's3')") == "bucket")

        // A name that is taken; replacing it; what the type does not have; a type that needs an extension.
        await #expect(throws: EngineError.self) { try await instance.createSecret(SecretSpec(name: "g", kind: .gcs(keyID: "k", secret: "x"))) }
        try await instance.createSecret(SecretSpec(name: "g", kind: .gcs(keyID: "k2", secret: "x"), replaceExisting: true))
        await #expect(throws: EngineError.self) { try await instance.createSecret(SecretSpec(name: "odd", kind: .other(type: "s3", options: ["NOT_AN_OPTION": "v"]))) }
        await #expect(throws: EngineError.self) { try await instance.createSecret(SecretSpec(name: "odd", kind: .other(type: "s3; DROP", options: [:]))) }
        do {
            try await instance.createSecret(SecretSpec(name: "az", kind: .azure(connectionString: "AccountName=a;AccountKey=azure-key-value")))
            Issue.record("azure without its extension")
        } catch let EngineError.sql(error) {
            #expect(error.message.lowercased().contains("azure") && !error.message.contains("azure-key-value"), "\(error.message)")
        }
        #expect(try await instance.secrets().count == 6)

        // Dropping: by name; the kind when it matters; what is not there.
        try await instance.dropSecret(named: "My \"R2\"", persistent: nil)
        try await instance.dropSecret(named: "hub", persistent: true)
        await #expect(throws: EngineError.self) { try await instance.dropSecret(named: "hub", persistent: nil) }
        await #expect(throws: EngineError.self) { try await instance.dropSecret(named: "bucket", persistent: true) }
        #expect(try await instance.secrets().map(\.name) == ["bucket", "g", "plain", "web"])
        await instance.close()
    }

    /// The values of a secret: in DuckDB's memory, in DuckDB's own secret file when it is
    /// persistent, and nowhere else that the engine or DuckDB writes or shows.
    @Test func whatASecretHoldsIsNowhereElse() async throws {
        let scratch = try Scratch()
        let file = scratch.file("data.duckdb")
        let instance = try await scratch.open(.file(file), store: .database)
        let session = try instance.newSession()
        let temporary = "TEMPORARY-SECRET-VALUE-7731", persistent = "PERSISTENT-SECRET-VALUE-9942", header = "HEADER-SECRET-VALUE-5518", wrong = "REJECTED-SECRET-VALUE-0007"
        // With DuckDB's query log on, as somebody might have it.
        #expect(await session.run("CALL enable_logging(storage := 'memory')", onProgress: nil).error == nil)
        _ = await session.run("CREATE TABLE t AS SELECT 1 AS i", onProgress: nil)

        let spec = SecretSpec(name: "temp", kind: .s3(keyID: "AKIA-VISIBLE-ID", secret: temporary, region: "eu-west-1"), scope: "s3://b")
        try await instance.createSecret(spec)
        try await instance.createSecret(SecretSpec(name: "kept", kind: .http(bearerToken: persistent, extraHeaders: ["X-Api-Key": header]), persistent: true))
        // One that DuckDB refuses: its reason does not quote the value.
        do {
            try await instance.createSecret(SecretSpec(name: "no", kind: .other(type: "s3", options: ["SECRET": wrong, "NO_SUCH_OPTION": wrong + "-2"])))
            Issue.record("a wrong option was accepted")
        } catch let EngineError.sql(error) {
            #expect(!error.message.contains(wrong) && !error.description.contains(wrong), "\(error)")
        }
        let values = [temporary, persistent, header, wrong]

        // A spec says nothing of what it holds.
        var dumped = ""
        dump(spec, to: &dumped)
        for text in ["\(spec)", String(describing: spec), String(reflecting: spec), dumped] { #expect(!text.contains(temporary) && !text.contains("AKIA-VISIBLE-ID"), "\(text)") }

        // Not in what DuckDB lists, not in its log, not in a session's state, not in results that are kept.
        let seen = try #require(await session.run("SELECT * FROM duckdb_secrets()", onProgress: nil).result)
        let page = try await seen.page(offset: 0, count: 10, structured: false, textLimit: nil)
        var shown = ""
        for row in 0..<page.rowCount { shown += page.row(row).compactMap { $0 }.joined(separator: "|") }
        #expect(shown.contains("redacted"))
        let logged = try await scalar(session, "SELECT count(*) FROM duckdb_logs()")
        #expect((Int(logged ?? "") ?? 0) > 3)
        let state = try await session.captureState()
        let stateText = String(decoding: try JSONEncoder().encode(state), as: UTF8.self) + state.script.sql
        #expect(state.variables.isEmpty && state.notCarried.contains { $0.kind == .temporarySecret && $0.name == "temp" })
        for value in values {
            #expect(!shown.contains(value) && !stateText.contains(value))
            // (Asked for in two halves: the question itself is logged, and kept with its result.)
            let pattern = "'%' || '\(value.prefix(9))' || '\(value.dropFirst(9))' || '%'"
            #expect(try await scalar(session, "SELECT count(*) FROM duckdb_logs() WHERE message LIKE \(pattern)") == "0", "\(value) is in DuckDB's log")
            #expect(try await scalar(session, "SELECT count(*) FROM duckdb_variables() WHERE value LIKE \(pattern)") == "0")
        }
        // The statements that made them are in the log, with names of variables where the values would be.
        #expect(try await scalar(session, "SELECT count(*) FROM duckdb_logs() WHERE message LIKE 'CREATE%SECRET%getvariable%'") != "0")
        #expect(try await instance.persistedResults().count >= 1)          // what duckdb_secrets() showed is kept, redacted as it was
        _ = await session.run("CHECKPOINT", onProgress: nil)
        await instance.close()

        // On disk: the persistent secret's values in DuckDB's own secret storage and nowhere
        // else; the temporary one's and the rejected one's nowhere at all.
        #expect(Secrets.files(under: scratch.directory, containing: temporary).isEmpty)
        #expect(Secrets.files(under: scratch.directory, containing: wrong).isEmpty)
        for value in [persistent, header] {
            let places = Secrets.files(under: scratch.directory, containing: value)
            #expect(!places.isEmpty && places.allSatisfy { $0.hasPrefix("home/secrets/") }, "\(value): \(places)")
        }
        // After a restart the persistent secret is there, and the temporary one is not.
        let again = try await scratch.open(.file(file), store: .database)
        #expect(try await again.secrets().map(\.name) == ["kept"])
        try await again.dropSecret(named: "kept", persistent: true)
        await again.close()
        #expect(Secrets.files(under: scratch.directory, containing: persistent).isEmpty)
    }

    @Test func theMockHasNamesAndKinds() async throws {
        let instance = try await MockEngine().open(.memory, options: InstanceOptions())
        #expect(try await instance.secretTypes().contains { $0.type == "s3" })
        try await instance.createSecret(SecretSpec(name: "a", kind: .huggingFace(token: "t"), persistent: true))
        await #expect(throws: EngineError.self) { try await instance.createSecret(SecretSpec(name: "a", kind: .huggingFace(token: "t"), persistent: true)) }
        await #expect(throws: EngineError.self) { try await instance.createSecret(SecretSpec(name: "z", kind: .azure(connectionString: "c"))) }
        #expect(try await instance.secrets() == [SecretInfo(name: "a", type: "huggingface", provider: "config", isPersistent: true, storage: "local_file", scope: ["huggingface://"])])
        try await instance.dropSecret(named: "a", persistent: nil)
        await #expect(throws: EngineError.self) { try await instance.dropSecret(named: "a", persistent: nil) }
    }
}
