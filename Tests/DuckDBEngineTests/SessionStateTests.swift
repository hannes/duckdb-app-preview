// What a session has set up, as a value: captured, kept, put back into a new instance, and
// replayed into the command line client. Scratch databases.
import Foundation
import Testing
@testable import DuckDBEngine
import DuckDBEngineMock

/// DuckDB's command line client as the app bundles it (the fetched one, before the app is built).
func commandLineClient() -> URL? {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let bundled = root.appendingPathComponent("build/DuckDB.app/Contents/Helpers/duckdb")
    if FileManager.default.isExecutableFile(atPath: bundled.path) { return bundled }
    let versions = (try? FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("build/duckdb"), includingPropertiesForKeys: nil)) ?? []
    return versions.map { $0.appendingPathComponent("duckdb") }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
}

/// Runs the client in `directory` with a home of its own there; what it wrote to standard output.
func runClient(_ client: URL, in directory: URL, arguments: [String]) throws -> (output: String, errors: String) {
    let home = directory.appendingPathComponent("cli-home")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let process = Process()
    process.executableURL = client
    process.arguments = arguments
    process.currentDirectoryURL = home
    process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
    let out = Pipe(), err = Pipe()
    process.standardOutput = out; process.standardError = err; process.standardInput = FileHandle.nullDevice
    try process.run()
    let output = out.fileHandleForReading.readDataToEndOfFile(), errors = err.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (String(decoding: output, as: UTF8.self), String(decoding: errors, as: UTF8.self))
}

@Suite struct TheStateOfASession {
    /// Two files with a table each, a third to delete, and a session that uses them.
    static func setUp(_ scratch: Scratch, _ session: Session) async throws {
        for (name, option) in [("a", ""), ("b", ""), ("c", "")] {
            #expect(await session.run("ATTACH '\(scratch.file(name + ".duckdb").path)' AS \(name)\(option)", onProgress: nil).error == nil)
            #expect(await session.run("CREATE TABLE \(name).t AS SELECT 42 AS answer, '\(name)' AS origin", onProgress: nil).error == nil)
        }
        // b again, read-only this time.
        #expect(await session.run("DETACH b", onProgress: nil).error == nil)
        #expect(await session.run("ATTACH '\(scratch.file("b.duckdb").path)' AS b (READ_ONLY)", onProgress: nil).error == nil)
        for statement in ["ATTACH ':memory:' AS m2", "USE a", "SET threads = 3", "SET preserve_insertion_order = false", "SET SESSION ordered_aggregate_threshold = 1234",
                          "SET VARIABLE v = [1, 2, NULL]", "SET VARIABLE s = 'it''s; -- text'", "SET VARIABLE d = DATE '2026-11-26'", "SET VARIABLE n = NULL::INTEGER",
                          "SET VARIABLE st = {'a': 1.5, 'b': ['x', 'y,z']}", "CREATE TEMP TABLE scratchpad AS SELECT 1 AS i", "CREATE TEMP VIEW tv AS SELECT 1 AS i",
                          "CREATE TEMP MACRO twice(x) AS x * 2", "PREPARE answer AS SELECT answer + $1 FROM a.t"] {
            let outcome = await session.run(statement, onProgress: nil)
            #expect(outcome.error == nil, "\(statement): \(String(describing: outcome.error))")
        }
    }

    @Test func aNewSessionHasNothingToCarry() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        #expect(session.currentDatabase == "memory" && session.currentSchema == "main" && session.stateRevision == 0)
        let state = try await session.captureState()
        // Only what the tests themselves open a database with.
        #expect(Set(state.globalSettings.map(\.name)).isSubset(of: ["home_directory", "secret_directory"]), "\(state.globalSettings)")
        #expect(state.settings.isEmpty, "\(state.settings)")
        #expect(state.attachments.isEmpty && state.variables.isEmpty && state.extensions.isEmpty && state.preparedStatements.isEmpty && state.notCarried.isEmpty, "\(state)")
        #expect(state.currentDatabase == nil && state.searchPath == nil)
        // A query and a preview leave it at that.
        _ = try await scalar(session, "SELECT 1")
        #expect(session.stateRevision == 0)
        #expect(try await session.captureState() == state)
        await instance.close()
    }

    /// While a query runs, the engine has insertion order on for the whole instance (its rows are read as they are
    /// produced), also when the person has switched it off. A state that is captured in another tab meanwhile says
    /// what the person chose, not what the engine has for the moment: otherwise the next launch has forgotten it.
    @Test func aStateCapturedWhileAnotherTabRunsSaysWhatWasChosenForTheInstance() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let running = try instance.newSession(), other = try instance.newSession()
        #expect(await running.run("SET preserve_insertion_order = false", onProgress: nil).error == nil)
        let quiet = try await other.captureState()
        #expect(quiet.globalSettings.contains(.init(name: "preserve_insertion_order", value: "false")) && quiet.settings.isEmpty, "\(quiet.globalSettings)")
        async let slow = running.run("SELECT count(*) FROM range(100000000000) t(i) WHERE i % 7 = 3", onProgress: nil)
        try await Task.sleep(nanoseconds: 400_000_000)
        let during = try await other.captureState()
        #expect(during.globalSettings.contains(.init(name: "preserve_insertion_order", value: "false")), "\(during.globalSettings)")
        #expect(during.settings.isEmpty, "\(during.settings)")
        // A query in the other tab that begins and ends meanwhile does not put the setting back under the one that still runs.
        #expect(await other.run("SELECT 1", onProgress: nil).error == nil)
        #expect((instance as? LocalInstance)?.insertionOrderHold.isHeld == true)
        running.interrupt()
        _ = await slow
        #expect(try await other.captureState() == quiet)
        #expect((instance as? LocalInstance)?.insertionOrderHold.isHeld == false)
        await instance.close()
    }

    @Test func itIsCapturedAndSaysWhatItLeavesOut() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        try await TheStateOfASession.setUp(scratch, session)
        #expect(session.currentDatabase == "a" && session.currentSchema == "main")
        let revision = session.stateRevision
        #expect(revision > 10)
        #expect(await session.run("BEGIN", onProgress: nil).error == nil)
        let made = await session.run("CREATE TABLE memory.main.mine AS SELECT 1 AS i", onProgress: nil)
        #expect(made.error == nil, "\(String(describing: made.error))")

        // Several at once, behind a statement that is running: one answer for all, and nobody is disturbed.
        async let slow = session.run("SELECT count(*) FROM range(30000000) t(i) WHERE i % 7 = 3", onProgress: nil)
        async let first = session.captureState()
        async let second = session.captureState()
        let state = try await first
        #expect(try await second == state)
        let slowOutcome = await slow
        #expect(slowOutcome.error == nil, "\(String(describing: slowOutcome.error))")

        #expect(state.attachments.map(\.name) == ["a", "c", "b"], "\(state.attachments)")
        #expect(state.attachments.map(\.readOnly) == [false, false, true])
        #expect(state.attachments.allSatisfy { !$0.isRemote && $0.type == "duckdb" && $0.path.hasPrefix("/") })
        #expect(state.currentDatabase == "a" && state.currentSchema == "main" && state.searchPath == nil)
        #expect(state.globalSettings.contains(.init(name: "threads", value: "3")), "\(state.globalSettings)")
        #expect(state.globalSettings.contains(.init(name: "preserve_insertion_order", value: "false")))
        #expect(state.settings == [.init(name: "ordered_aggregate_threshold", value: "1234")], "\(state.settings)")
        #expect(state.variables.map(\.name) == ["d", "n", "s", "st", "v"], "\(state.variables)")
        #expect(state.variables.first { $0.name == "n" }?.text == nil)
        #expect(state.preparedStatements.map(\.name) == ["answer"])
        let left = Dictionary(grouping: state.notCarried, by: \.kind).mapValues { $0.map(\.name) }
        #expect(left[.memoryDatabase] == ["m2"] && left[.temporaryTable] == ["scratchpad"] && left[.temporaryView] == ["tv"] && left[.temporaryMacro] == ["twice"], "\(left)")
        #expect(left[.openTransaction] != nil && left[.memoryDatabaseContents] == ["memory"], "\(left)")
        #expect(state.notCarried.allSatisfy { !$0.reason.isEmpty })

        // It is a value that can be kept.
        let kept = try JSONDecoder().decode(SessionState.self, from: JSONEncoder().encode(state))
        #expect(kept == state && kept.version == SessionState.currentVersion)
        _ = await session.run("ROLLBACK", onProgress: nil)
        #expect(session.stateRevision > revision)
        await instance.close()
    }

    @Test func aLocationWithAPasswordInItIsNotPartOfIt() {
        for location in ["postgres://anna:hunter2@db.example.org/sales", "postgresql://anna:hunter2@db.example.org:5432/sales?sslmode=require",
                         "host=db.example.org user=anna password=hunter2 dbname=sales", "mysql://root:pw@localhost/shop", "md:sales?motherduck_token=abc123",
                         "https://example.org/data.duckdb?X-Amz-Signature=abc&X-Amz-Credential=def", "dbname=sales PASSWORD = hunter2"] {
            #expect(StateSettings.locationHoldsCredential(location), "\(location)")
        }
        for location in ["/data/sales.duckdb", "postgres://anna@db.example.org/sales", "host=db.example.org user=anna dbname=sales", "md:sales",
                         "https://example.org/data.duckdb", "s3://bucket/key/file.duckdb", "/data/password=no/file.duckdb"] {
            #expect(!StateSettings.locationHoldsCredential(location), "\(location)")
        }
    }

    @Test func credentialsThatWereSetAreNotPartOfIt() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let secret = "hunter2-not-to-be-kept"
        var names: [String] = []
        for name in ["s3_secret_access_key", "s3_session_token", "s3_access_key_id", "http_proxy_password"] {
            // (For all sessions one value, for this one another: either is a credential.)
            for scope in ["GLOBAL", "SESSION"] where await session.run("SET \(scope) \(name) = '\(secret)-\(scope)'", onProgress: nil).error == nil { names.append(name) }
        }
        #expect(await session.run("SET threads = 3", onProgress: nil).error == nil)
        try #require(!names.isEmpty, "this DuckDB has none of these settings")
        let state = try await session.captureState()
        let kept = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
        #expect(!kept.contains(secret), "\(names): \(kept)")
        #expect((state.settings + state.globalSettings).contains { $0.name == "threads" && $0.value == "3" })
        // What DuckDB lists among its settings is named among what is not carried, without its value.
        #expect(state.notCarried.contains { $0.kind == .setting && names.contains($0.name) } && state.notCarried.allSatisfy { !$0.reason.contains(secret) }, "\(state.notCarried)")
        #expect(!(state.settings + state.globalSettings).contains { names.contains($0.name) })
        await instance.close()
    }

    @Test func theCommandLineClientTakesItOver() async throws {
        let client = try #require(commandLineClient(), "the command line client is fetched by scripts/fetch-duckdb.sh")
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        try await TheStateOfASession.setUp(scratch, session)
        let state = try await session.captureState()
        // The files are the window's until it lets go of them.
        await instance.close()
        // One of them is gone by the time the terminal starts: that must not cost the rest.
        try FileManager.default.removeItem(at: scratch.file("b.duckdb"))

        let script = state.script
        #expect(script.statements.map(\.kind).contains(.attachment) && script.notCarried == state.notCarried)
        let file = scratch.file("state.sql")
        try script.initFileText.write(to: file, atomically: true, encoding: .utf8)
        let question = """
            SELECT 'now=' || current_database() || '.' || current_schema();
            SELECT 'db=' || database_name || ':' || readonly FROM duckdb_databases() WHERE NOT internal ORDER BY database_name;
            SELECT 'threads=' || current_setting('threads') || ' order=' || current_setting('preserve_insertion_order') || ' threshold=' || current_setting('ordered_aggregate_threshold');
            SELECT 'v=' || getvariable('v')::VARCHAR || ' s=' || getvariable('s') || ' d=' || getvariable('d')::VARCHAR || ' n=' || coalesce(getvariable('n')::VARCHAR, 'null') || ' st=' || getvariable('st')::VARCHAR || ' ' || typeof(getvariable('st'));
            SELECT 'c=' || origin FROM c.t;
            EXECUTE answer(1);
            SELECT 'temp=' || count(*) FROM duckdb_tables() WHERE temporary;
            """
        let ran = try runClient(client, in: scratch.directory, arguments: ["-no-agent", "-init", file.path, "-list", "-noheader", "-c", question])
        // (The client colours the warning about the extension directory, which only tests set.)
        let plain = ran.output.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
        let lines = Set(plain.split(separator: "\n").map(String.init))
        for expected in ["now=a.main", "db=a:false", "db=c:false", "db=memory:false", "threads=3 order=false threshold=1234",
                         "v=[1, 2, NULL] s=it's; -- text d=2026-11-26 n=null st={'a': 1.5, 'b': [x, 'y,z']} STRUCT(a DECIMAL(2,1), b VARCHAR[])", "c=c", "43", "temp=0"] {
            #expect(lines.contains(expected), "\(expected) is not in:\n\(ran.output)\n\(ran.errors)")
        }
        #expect(ran.errors.contains("b.duckdb") && !plain.contains("db=b:"), "\(ran.errors)")
        #expect(!lines.contains("db=m2:false"))
    }

    @Test func aNewInstanceGetsItBack() async throws {
        let scratch = try Scratch()
        var state: SessionState
        do {
            let instance = try await scratch.open()
            let session = try instance.newSession()
            try await TheStateOfASession.setUp(scratch, session)
            state = try await session.captureState()
            await instance.close()
        }
        try FileManager.default.removeItem(at: scratch.file("c.duckdb"))
        state = try JSONDecoder().decode(SessionState.self, from: JSONEncoder().encode(state))

        let instance = try await scratch.open()
        let session = try instance.newSession()
        let events = instance.restoreEvents()
        let listening = Task { () -> [RestoreEvent] in
            var seen: [RestoreEvent] = []
            for await event in events { seen.append(event); if case .finished = event { break } }
            return seen
        }
        let report = await instance.restore(state, remote: .all)
        #expect(!instance.isRestoring)
        let attachments = Dictionary(report.items.filter { $0.kind == .attachment }.map { ($0.name, $0.outcome) }, uniquingKeysWith: { a, _ in a })
        #expect(attachments["a"] == .restored && attachments["b"] == .restored, "\(report)")
        guard case .failed(let reason)? = attachments["c"] else { Issue.record("\(report)"); return }
        #expect(reason.contains("c.duckdb"))
        #expect(report.failed.map(\.name) == ["c"])
        // The file that is gone was not made anew.
        #expect(!FileManager.default.fileExists(atPath: scratch.file("c.duckdb").path))
        let seen = await listening.value
        #expect(seen.first == .started(attachments: ["a", "c", "b"]) && seen.last == .finished(report), "\(seen)")
        #expect(seen.count == report.items.count + 2)

        let own = await session.restore(state)
        #expect(own.failed.isEmpty, "\(own)")
        #expect(own.items.contains(RestoreItem(kind: .currentDatabase, name: "a", outcome: .restored)))
        #expect(session.currentDatabase == "a")
        #expect(try await scalar(session, "SELECT answer FROM t") == "42")
        #expect(try await scalar(session, "SELECT origin FROM b.t") == "b")
        #expect(await session.run("INSERT INTO b.t VALUES (1, 'x')", onProgress: nil).error != nil)       // read-only as before
        #expect(try await scalar(session, "SELECT getvariable('v')::VARCHAR || getvariable('s') || typeof(getvariable('st'))") == "[1, 2, NULL]it's; -- textSTRUCT(a DECIMAL(2,1), b VARCHAR[])")
        #expect(try await scalar(session, "SELECT current_setting('threads') || ' ' || current_setting('ordered_aggregate_threshold')") == "3 1234")
        #expect(await session.run("EXECUTE answer(8)", onProgress: nil).result != nil)
        // The same state again does no harm, and what it gives now is what was put back.
        #expect(await instance.restore(state, remote: .all).failed.map(\.name) == ["c"])
        var again = try await session.captureState()
        var expected = state
        expected.attachments.removeAll { $0.name == "c" }
        expected.notCarried = []
        again.notCarried = []
        #expect(again == expected)
        await instance.close()
    }

    @Test func remoteDatabasesOnlyWhenAllowedAndItCanBeCancelled() async throws {
        let scratch = try Scratch()
        do {
            let instance = try await scratch.open()
            let session = try instance.newSession()
            _ = await session.run("ATTACH '\(scratch.file("a.duckdb").path)' AS a", onProgress: nil)
            await instance.close()
        }
        let state = SessionState(attachments: [
            .init(name: "a", path: scratch.file("a.duckdb").path),
            .init(name: "far", path: "https://duckdb.invalid/nothing.duckdb", readOnly: true, isRemote: true),
            // What the path is counts, not what the state says about it.
            .init(name: "cloud", path: "md:somewhere", isRemote: false),
            .init(name: "pg", path: "dbname=x host=duckdb.invalid", type: "postgres", isRemote: false),
        ], globalSettings: [.init(name: "threads", value: "2"), .init(name: "lock_configuration", value: "true"), .init(name: "x; DROP", value: "1")])
        let instance = try await scratch.open()
        let local = await instance.restore(state, remote: .localOnly)
        func outcomes(_ report: RestoreReport) -> [String: RestoreItem.Outcome] { Dictionary(report.items.map { ($0.name, $0.outcome) }, uniquingKeysWith: { a, _ in a }) }
        #expect(outcomes(local)["a"] == .restored && outcomes(local)["threads"] == .restored)
        for name in ["far", "cloud", "pg", "lock_configuration", "x; DROP"] {
            guard case .skipped? = outcomes(local)[name] else { Issue.record("\(name): \(String(describing: outcomes(local)[name]))"); continue }
        }
        let asked = await instance.restore(state, remote: .ask)
        #expect(asked.needingConsent.map(\.name) == ["far", "cloud", "pg"] && outcomes(asked)["a"] == .restored)

        // A state from a newer version of the app is left alone.
        var newer = state; newer.version = SessionState.currentVersion + 1; newer.attachments[0].name = "a2"
        guard case .skipped? = outcomes(await instance.restore(newer, remote: .localOnly))["a2"] else { Issue.record("a newer state was applied"); return }
        await instance.close()

        // Cancelled before its turn: nothing is attached, everything is accounted for, and it is over.
        let other = try await scratch.open()
        let task = Task { () -> RestoreReport in
            try? await Task.sleep(nanoseconds: 50_000_000)
            return await other.restore(state, remote: .all)
        }
        task.cancel()
        let cancelled = await task.value
        #expect(cancelled.items.count == 7 && cancelled.items.allSatisfy { $0.outcome == .cancelled || $0.outcome != .restored }, "\(cancelled)")
        #expect(cancelled.items.filter { $0.kind == .attachment }.allSatisfy { $0.outcome == .cancelled })
        #expect(!other.isRestoring)
        let session = try other.newSession()
        #expect(try await scalar(session, "SELECT count(*) FROM duckdb_databases() WHERE database_name = 'a'") == "0")

        // While a restore runs, previews wait politely and checks only parse.
        let local2 = other as! LocalInstance
        local2.lock.withLock { local2.restoresRunning += 1 }
        guard case .notPreviewable(.restoringAttachments) = await session.preview("SELECT * FROM a.t", policy: .patient) else { Issue.record("a preview ran during a restore"); return }
        guard case .valid = await session.check("SELECT * FROM a.t", policy: .standard) else { Issue.record("a check complained during a restore"); return }
        let waiting = Task { await session.restore(SessionState(currentDatabase: "a", currentSchema: "main")) }
        try await Task.sleep(nanoseconds: 100_000_000)
        local2.lock.withLock { local2.restoresRunning -= 1 }
        #expect(await other.restore(state, remote: .localOnly).failed.isEmpty)       // ends the wait, as a real one does
        #expect(await waiting.value.items.first?.kind == .currentDatabase)
        guard case .invalid = await session.check("SELECT * FROM nowhere.t", policy: .standard) else { Issue.record("checks stayed off"); return }
        await other.close()
    }

    /// The lists in `StateSettings` follow DuckDB: a setting that refuses its own value while
    /// the database runs must be in one of them, or a state would carry what cannot be set.
    @Test func settingsCanBeReplayed() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let listed = try #require(await session.run("SELECT name, value FROM duckdb_settings() WHERE value IS NOT NULL ORDER BY name", onProgress: nil).result)
        let page = try await listed.page(offset: 0, count: listed.rowCount)
        #expect(listed.rowCount > 100)
        var refused: [String] = []
        for row in 0..<listed.rowCount {
            guard let name = page.text(row: row, column: 0), let value = page.text(row: row, column: 1) else { continue }
            if StateSettings.engineOwn.contains(name) || StateSettings.neverReplayed.contains(name) { continue }
            #expect(StateSettings.isName(name), "\(name)")
            let outcome = await session.run(SessionState.settingSQL(.init(name: name, value: value), global: false), onProgress: nil)
            if outcome.error != nil { refused.append("\(name): \(outcome.error!.message)") }
        }
        #expect(refused.isEmpty, "\(refused)")
        await instance.close()
    }

    @Test func aScratchDatabaseIsAFileCalledMemory() async throws {
        let scratch = try Scratch()
        let file = try scratch.engine.newScratchDatabase()
        #expect(file.path.hasPrefix(scratch.directory.path) && !FileManager.default.fileExists(atPath: file.path))
        do {
            let instance = try await scratch.open(.file(file))
            #expect(instance.databaseName == "memory")
            let session = try instance.newSession()
            #expect(session.currentDatabase == "memory")
            _ = await session.run("CREATE TABLE mine AS SELECT i FROM range(1000) t(i)", onProgress: nil)
            #expect(try await scalar(session, "SELECT count(*) FROM memory.main.mine") == "1000")
            // Nothing of it is "not carried": the table is in a file the terminal can open.
            #expect(try await session.captureState().notCarried.isEmpty)
            let listed = await scratch.engine.scratchDatabases()
            #expect(listed.count == 1 && listed[0].file.resolvingSymlinksInPath().path == file.resolvingSymlinksInPath().path && listed[0].isOpen, "\(listed) \(file.path)")
            await #expect(throws: EngineError.self) { try await scratch.engine.removeScratchDatabase(file) }
            await instance.close()
        }
        // It is still there after the window (or the app) went away.
        let instance = try await scratch.open(.file(file))
        let session = try instance.newSession()
        #expect(try await scalar(session, "SELECT count(*) FROM mine") == "1000")
        await instance.close()
        if let client = commandLineClient() {
            let ran = try runClient(client, in: scratch.directory, arguments: ["-no-agent", "-list", "-noheader", file.path, "-c", "SELECT current_database() || count(*) FROM mine"])
            #expect(ran.output.contains("memory1000"), "\(ran)")
        }
        let listed = await scratch.engine.scratchDatabases()
        #expect(listed.count == 1 && !listed[0].isOpen && listed[0].byteSize > 0)
        await #expect(throws: EngineError.self) { try await scratch.engine.removeScratchDatabase(scratch.file("a.duckdb")) }
        try await scratch.engine.removeScratchDatabase(file)
        #expect(await scratch.engine.scratchDatabases().isEmpty && !FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path))
    }

    @Test func theMockFollows() async throws {
        let engine = MockEngine()
        engine.latency = 0.15
        let instance = try await engine.open(.memory, options: InstanceOptions())
        let session = try instance.newSession()
        #expect(session.currentDatabase == "memory")
        let state = SessionState(attachments: [.init(name: "sales", path: "/data/sales.duckdb"), .init(name: "gone", path: "/data/missing.duckdb"),
                                               .init(name: "far", path: "https://example.com/x.duckdb", isRemote: true)],
                                 currentDatabase: "sales", currentSchema: "main", variables: [.init(name: "v", type: "INTEGER", text: "1")])
        let task = Task { await instance.restore(state, remote: .ask) }
        while !instance.isRestoring { try await Task.sleep(nanoseconds: 2_000_000) }
        guard case .notPreviewable(.restoringAttachments) = await session.preview("SELECT * FROM customers", policy: .patient) else { Issue.record("the mock previewed during a restore"); return }
        let report = await task.value
        #expect(report.items.map(\.outcome) == [.restored, .failed("The file /data/missing.duckdb is not there any more."), .needsConsent])
        #expect(await session.restore(state).failed.isEmpty)
        #expect(session.currentDatabase == "sales")
        let captured = try await session.captureState()
        #expect(captured.attachments.map(\.name) == ["sales"] && captured.currentDatabase == "sales" && captured.variables == state.variables)
        let revision = session.stateRevision
        _ = await session.run("USE memory", onProgress: nil)
        #expect(session.currentDatabase == "memory" && session.stateRevision == revision + 1)
        #expect(try engine.newScratchDatabase().lastPathComponent == "memory.duckdb")
    }
}

@Suite struct NamedScratchDatabases {
    @Test func theNameIsTheDatabasesEverywhere() async throws {
        let scratch = try Scratch()
        let engine = scratch.engine
        let file = try engine.newScratchDatabase(named: "scratch_1")
        #expect(file.lastPathComponent == "scratch_1.duckdb")
        // Names that cannot be, and names that are taken (before the file exists, and whatever the case).
        for bad in ["", "1st", "has space", "semi;colon", "memory", "System", "temp", "select", "scratch_1", "SCRATCH_1", "ünï"] {
            #expect(throws: EngineError.self, "\(bad)") { _ = try engine.newScratchDatabase(named: bad) }
        }
        let other = try engine.newScratchDatabase(named: "scratch_2")
        let plain = try await scratch.open(.file(scratch.file("mine.duckdb")))
        #expect(throws: EngineError.self) { _ = try engine.newScratchDatabase(named: "mine") }

        let instance = try await scratch.open(.file(file), store: .database)
        #expect(instance.databaseName == "scratch_1")
        let session = try instance.newSession()
        #expect(session.currentDatabase == "scratch_1")
        _ = await session.run("CREATE TABLE t AS SELECT 42 AS answer", onProgress: nil)
        #expect(try await scalar(session, "SELECT answer FROM scratch_1.main.t") == "42")
        #expect(try await instance.catalog.snapshot().databases.contains { $0.name == "scratch_1" })
        // Like any file: one instance, results kept under its own key, another scratch database attached by name.
        await #expect(throws: EngineError.self) { _ = try await scratch.open(.file(file)) }
        #expect(try #require(await session.run("SELECT * FROM t", onProgress: nil).result).persistentID != nil)
        #expect(await session.run("ATTACH '\(other.path)' AS scratch_2", onProgress: nil).error == nil)
        _ = await session.run("CREATE TABLE scratch_2.u AS SELECT 7 AS seven", onProgress: nil)
        _ = await session.run("USE scratch_2", onProgress: nil)
        _ = await session.run("SET VARIABLE v = 5", onProgress: nil)
        let state = try await session.captureState()
        #expect(state.attachments.map(\.name) == ["scratch_2"] && state.currentDatabase == "scratch_2" && state.notCarried.isEmpty)
        let listed = await engine.scratchDatabases()
        #expect(Set(listed.map(\.name)) == ["scratch_1", "scratch_2"] && listed.allSatisfy { $0.isOpen })
        await instance.close()
        await plain.close()

        // The terminal on the same file, with the session's state: the same names.
        if let client = commandLineClient() {
            let script = scratch.file("state.sql")
            try state.script.initFileText.write(to: script, atomically: true, encoding: .utf8)
            let ran = try runClient(client, in: scratch.directory, arguments: ["-no-agent", "-init", script.path, "-list", "-noheader", file.path, "-c",
                "SELECT current_database() || ':' || (SELECT answer FROM scratch_1.t) || ':' || (SELECT seven FROM u) || ':' || getvariable('v')"])
            #expect(ran.output.contains("scratch_2:42:7:5"), "\(ran)")
            // And a second process may read it while nobody writes.
            let reading = try runClient(client, in: scratch.directory, arguments: ["-no-agent", "-readonly", "-list", "-noheader", file.path, "-c", "SELECT current_database()"])
            #expect(reading.output.contains("scratch_1"), "\(reading)")
        }
        // After a restart: the same file, the same name, the kept result.
        let again = try await scratch.open(.file(file), store: .database)
        #expect(again.databaseName == "scratch_1")
        #expect(try await again.persistedResults().count == 1)
        await again.close()
        try await engine.removeScratchDatabase(file)
        #expect(try engine.newScratchDatabase(named: "scratch_1").lastPathComponent == "scratch_1.duckdb")       // free again
    }

    @Test func saveAsMakesItAFileOfTheUsers() async throws {
        let scratch = try Scratch()
        let engine = scratch.engine
        let file = try engine.newScratchDatabase(named: "scratch_1")
        let destination = scratch.file("My Work.duckdb")
        // Nothing in it yet: nothing to save.
        await #expect(throws: EngineError.self) { try await engine.saveScratchDatabase(file, to: destination, keepingScratch: false) }
        let instance = try await scratch.open(.file(file))
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE t AS SELECT i FROM range(100000) r(i)", onProgress: nil)
        _ = await session.run("INSERT INTO t VALUES (-1)", onProgress: nil)

        // Not while a transaction is open or a statement runs; not what is no scratch database.
        _ = await session.run("BEGIN", onProgress: nil)
        await #expect(throws: EngineError.self) { try await engine.saveScratchDatabase(file, to: destination, keepingScratch: false) }
        _ = await session.run("COMMIT", onProgress: nil)
        async let slow = session.run("SELECT count(*) FROM range(300000000) x(i) WHERE i % 7 = 1", onProgress: nil)
        while !session.isBusy { try await Task.sleep(nanoseconds: 2_000_000) }
        await #expect(throws: EngineError.self) { try await engine.saveScratchDatabase(file, to: destination, keepingScratch: false) }
        session.interrupt()
        _ = await slow
        await #expect(throws: EngineError.self) { try await engine.saveScratchDatabase(scratch.file("other.duckdb"), to: destination, keepingScratch: false) }
        #expect(!FileManager.default.fileExists(atPath: destination.path) && !instance.isClosed(orNot: ()))

        // A copy first (the scratch database stays), over a file that was there.
        try Data("old".utf8).write(to: destination)
        // (A save that fails at its last step leaves the file that was there, and the scratch database.)
        SavedFile.failRename(onto: destination, true)
        await #expect(throws: EngineError.self) { try await engine.saveScratchDatabase(file, to: destination, keepingScratch: false) }
        SavedFile.failRename(onto: destination, false)
        let old = try Data(contentsOf: destination)
        #expect(old == Data("old".utf8) && FileManager.default.fileExists(atPath: file.path))
        #expect(try await engine.saveScratchDatabase(file, to: destination, keepingScratch: true) == destination)
        #expect(engine.openInstance(at: file) == nil)                       // the instance was closed for it
        #expect(await session.run("SELECT 1", onProgress: nil).error != nil)
        #expect(FileManager.default.fileExists(atPath: file.path) && !FileManager.default.fileExists(atPath: destination.path + ".wal"))
        var saved = try await scratch.open(.file(destination))
        #expect(saved.databaseName == "My Work")
        #expect(try await scalar(try saved.newSession(), "SELECT count(*) || ' ' || min(i) FROM t") == "100001 -1")
        // Not onto a file that is open.
        await #expect(throws: EngineError.self) { try await engine.saveScratchDatabase(file, to: destination, keepingScratch: false) }
        await saved.close()

        // Then for good: moved, the scratch database is gone and its name is free.
        let moved = scratch.file("moved.duckdb")
        try await engine.saveScratchDatabase(file, to: moved, keepingScratch: false)
        #expect(!FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path))
        #expect(await engine.scratchDatabases().isEmpty)
        saved = try await scratch.open(.file(moved))
        #expect(try await scalar(try saved.newSession(), "SELECT count(*) FROM moved.main.t") == "100001")
        await saved.close()
        _ = try engine.newScratchDatabase(named: "scratch_1")
    }

    @Test func theMockHasNamesToo() async throws {
        let engine = MockEngine()
        let file = try engine.newScratchDatabase(named: "scratch_1")
        #expect(throws: EngineError.self) { _ = try engine.newScratchDatabase(named: "scratch_1") }
        #expect(throws: EngineError.self) { _ = try engine.newScratchDatabase(named: "memory") }
        let instance = try await engine.open(.file(file), options: InstanceOptions())
        #expect(instance.databaseName == "scratch_1")
        let destination = URL(fileURLWithPath: "/tmp/saved.duckdb")
        #expect(try await engine.saveScratchDatabase(file, to: destination, keepingScratch: false) == destination)
        #expect(engine.openInstance(at: file) == nil)
        _ = try engine.newScratchDatabase(named: "scratch_1")
    }
}

private extension Instance {
    /// Whether the instance is closed, asked through what every instance has.
    func isClosed(orNot: Void) -> Bool { (try? newSession()) == nil }
}
