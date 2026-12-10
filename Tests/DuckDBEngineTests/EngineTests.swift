// The engine against the linked DuckDB, without a screen. Every database of these tests is
// opened through `Scratch`, which keeps DuckDB away from the home directory: its own extension
// directory, its own home, its own result store, all in a temporary directory that is removed.
import Foundation
import Testing
@testable import DuckDBEngine

/// A temporary directory and an engine whose databases never touch `~/.duckdb`.
final class Scratch {
    let directory: URL
    let engine: LocalEngine

    /// - Parameter minimumFreeDiskSpace: what is to stay free on the disk (`nil`: the engine's own figure).
    init(inMemoryRowLimit: Int = 100_000, minimumFreeDiskSpace: Int? = nil) throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("duckdb-engine-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("home"), withIntermediateDirectories: true)
        var configuration = LocalEngine.Configuration(resultStoreDirectory: directory.appendingPathComponent("results"), inMemoryRowLimit: inMemoryRowLimit, threads: TestTiming.threads)
        if let minimumFreeDiskSpace { configuration.minimumFreeDiskSpace = minimumFreeDiskSpace }
        engine = try LocalEngine(configuration: configuration)
    }
    deinit { try? FileManager.default.removeItem(at: directory) }

    var extensionDirectory: URL { directory.appendingPathComponent("extensions") }

    /// The only options tests open a database with: extensions, home and secrets inside the
    /// scratch directory, and no automatic installs.
    func options(readOnly: Bool = false, autoinstall: Bool = false, keepTransactionOnSyntaxErrors: Bool = true) -> InstanceOptions {
        InstanceOptions(readOnly: readOnly, autoinstallExtensions: autoinstall, autoloadExtensions: true, extensionDirectory: extensionDirectory,
                        settings: ["home_directory": directory.appendingPathComponent("home").path,
                                   "secret_directory": directory.appendingPathComponent("home/secrets").path],
                        keepTransactionOnSyntaxErrors: keepTransactionOnSyntaxErrors)
    }
    func open(_ location: DatabaseLocation = .memory, readOnly: Bool = false, autoinstall: Bool = false, keepTransactionOnSyntaxErrors: Bool = true) async throws -> Instance {
        try await engine.open(location, options: options(readOnly: readOnly, autoinstall: autoinstall, keepTransactionOnSyntaxErrors: keepTransactionOnSyntaxErrors))
    }

    /// Tests that download from the network (an extension, a small public file) are skipped
    /// with DUCKDB_APP_TESTS_OFFLINE=1.
    static var online: Bool { ProcessInfo.processInfo.environment["DUCKDB_APP_TESTS_OFFLINE"] != "1" }
    func file(_ name: String) -> URL { directory.appendingPathComponent(name) }
}

/// Time in tests. This Mac is shared: other builds and test runs take its cores at any
/// moment, and a statement that needs 5 ms alone can need seconds then.
///
/// - A test whose subject is NOT time (what a preview returns, what an error says, that an
///   interrupt cancels) gives its statements room: previews run with `PreviewPolicy.patient`,
///   waits and bounds are `TestTiming.patience`. Such a bound only says "this did not run
///   for ever" about statements that would take minutes or never end.
/// - A test whose subject IS time (a preview over its budget is paused close to it; a call
///   is cheap enough for every keystroke) keeps its bound, through `TestTiming.bound`, and
///   where it can measures the best of several rounds, which is what the machine can do
///   rather than what it happened to be doing. `DUCKDB_APP_TESTS_LOADED=1` (for a release
///   run on a machine that is busy) widens those bounds twentyfold: still a bound against
///   a regression of an order of magnitude, no longer a measurement.
enum TestTiming {
    static let isLoaded = ProcessInfo.processInfo.environment["DUCKDB_APP_TESTS_LOADED"] == "1"
    /// The bound of a timing test: as written on a machine that is free, twenty times that with DUCKDB_APP_TESTS_LOADED=1.
    static func bound(_ seconds: Double) -> Double { isLoaded ? seconds * 20 : seconds }
    /// Seconds a test waits, at most, for something that takes milliseconds on a free machine.
    static let patience = 120.0
    /// Threads of each database of a test's engine. (Tests run side by side, hundreds of instances at a time: with a
    /// thread per core in each of their databases the process ran more than ten thousand threads, and every timing in it suffered.)
    static let threads = 2
    /// A statement that never ends in any test's lifetime (hours on every core): what stops it was the engine, not its end.
    static let endless = "SELECT max(md5(i::VARCHAR)) FROM range(2000000000000) t(i)"
}

extension PreviewPolicy {
    /// For previews in tests whose subject is not the time budget: the app's default policy
    /// with a budget no loaded machine runs into (the default is 0.4 s, and stays it).
    static let patient = PreviewPolicy(timeBudget: TestTiming.patience, remoteTimeBudget: TestTiming.patience)
}

extension RunOutcome {
    var result: ResultHandle? { if case .result(let handle) = status { return handle }; return nil }
    var error: SQLError? { if case .failed(let error) = status { return error }; return nil }
    var isInterrupted: Bool { if case .interrupted = status { return true }; return false }
    var isDone: Bool { if case .done = status { return true }; return false }
    var changed: Int? { if case .rowsChanged(let count) = status { return count }; return nil }
}

/// Tests that send HTTP requests take turns. Seen with DuckDB 2.0.1: while one request waits
/// for a host that does not answer, connections elsewhere in the process wait to be closed
/// (tests that touch no network took exactly the timeout of another test's request), and a
/// request to the server next door ran into its own timeout behind it.
actor NetworkTurn {
    static let shared = NetworkTurn()
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private func enter() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiting.append($0) }
    }
    private func leave() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }
    func oneAtATime<T: Sendable>(_ body: @Sendable () async throws -> T) async rethrows -> T {
        await enter()
        do {
            let value = try await body()
            leave()
            return value
        } catch {
            leave()
            throw error
        }
    }
}

/// How many tables of results the result store has. The store is a DuckDB instance of the
/// engine's own, which no session can see: asked through the engine.
func storeTables(_ instance: Instance) async throws -> Int {
    let local = try #require(instance as? LocalInstance)
    return try await local.storeMeta.perform { connection in
        Int(try connection.execute("SELECT count(*)::VARCHAR FROM duckdb_tables() WHERE database_name = '__duckdb_app_results' AND table_name <> '__results'").cells.first.flatMap { $0 } ?? "") ?? -1
    }
}

/// The first cell of the only row of a query, through the whole path.
func scalar(_ session: Session, _ sql: String) async throws -> String? {
    let outcome = await session.run(sql, onProgress: nil)
    guard let result = outcome.result else { throw EngineError.failed("\(sql): \(outcome.status)") }
    defer { result.dispose() }
    return try await result.page(offset: 0, count: 1).text(row: 0, column: 0)
}

func substring(_ text: String, _ range: UTF16Range?) -> String? {
    range.map { (text as NSString).substring(with: NSRange($0)) }
}

@Suite struct TheLinkedEngine {
    @Test func isTheVersionThatWasFetched() throws {
        // build/engine/source.json is written by scripts/fetch-duckdb.sh.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("build/engine/source.json"))) as? [String: Any]
        let scratch = try Scratch()
        #expect(scratch.engine.libraryVersion == manifest?["duckdbVersion"] as? String)
        #expect(manifest?["libraryVersion"] as? String == "v" + scratch.engine.libraryVersion)
    }

    @Test func hasTheExtensionsOfTheOfficialClientBuiltIn() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let builtIn = try await scalar(session, "SELECT string_agg(extension_name, ',' ORDER BY extension_name) FROM duckdb_extensions() WHERE install_mode = 'STATICALLY_LINKED'")
        #expect(builtIn == "autocomplete,core_functions,fts,httpfs,icu,json,parquet")
        await instance.close()
    }

    @Test func keepsExtensionsAndHomeInsideTheScratchDirectory() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        #expect(try await scalar(session, "SELECT current_setting('extension_directory')") == scratch.extensionDirectory.path)
        #expect(try await scalar(session, "SELECT current_setting('home_directory')")?.hasPrefix(scratch.directory.path) == true)
        #expect(try await scalar(session, "SELECT current_setting('autoinstall_known_extensions')") == "false")
        await instance.close()
    }
}

@Suite struct Syntax {
    let syntax: SQLSyntax
    init() throws { syntax = try DuckDBSyntax.make() }

    @Test func tokensHaveUTF16Ranges() {
        // "ü" is two bytes and one UTF-16 unit; the duck is four bytes and two units.
        let text = "SELECT 'ü🦆' AS s, 42 -- note\nFROM \"my table\";"
        let tokens = syntax.tokens(in: text)
        let seen = tokens.map { "\($0.kind.rawValue):\(substring(text, $0.range)!.trimmingCharacters(in: .newlines))" }
        #expect(seen == ["keyword:SELECT", "string:'ü🦆'", "keyword:AS", "identifier:s", "operator:,", "number:42", "comment:-- note",
                         "keyword:FROM", "identifier:\"my table\"", "terminator:;"])
        #expect(tokens[1].range == 7..<12)
    }

    @Test func brokenTextStillHasTokens() {
        let text = "SELECT 'never closed FROM t"
        let tokens = syntax.tokens(in: text)
        #expect(tokens.count == 2)
        #expect(tokens.last?.kind == .string)
        #expect(tokens.last?.range.upperBound == (text as NSString).length)
        #expect(syntax.tokens(in: "").isEmpty)
    }

    @Test func statementsAreSplitAtRealSemicolons() {
        let text = "  -- first\nSELECT ';' AS a; /* ; */ INSERT INTO t VALUES (1) ;\n\nSELECT 2"
        let statements = syntax.statements(in: text)
        #expect(statements.map(\.text) == ["SELECT ';' AS a", "INSERT INTO t VALUES (1)", "SELECT 2"])
        #expect(statements.map(\.index) == [0, 1, 2])
        #expect(substring(text, statements[1].range) == "INSERT INTO t VALUES (1)")
        #expect(syntax.statements(in: " \n -- nothing\n ;; ").isEmpty)
    }

    @Test func theStatementUnderTheCursor() {
        let text = "SELECT 1;\nSELECT 2;\n\nSELECT 3"
        func at(_ offset: Int) -> String? { syntax.statement(at: offset, in: text)?.text }
        #expect(at(0) == "SELECT 1")
        #expect(at(8) == "SELECT 1")          // right behind the 1
        #expect(at(9) == "SELECT 1")          // behind its semicolon, same line
        #expect(at(10) == "SELECT 2")         // start of the next line
        #expect(at(20) == "SELECT 3")         // the empty line before the third: on the way to it
        #expect(at((text as NSString).length) == "SELECT 3")
        #expect(syntax.statement(at: 0, in: "   ") == nil)
    }

    @Test func kindsComeFromTheParserAlone() {
        let kinds: [(String, StatementKind)] = [
            ("SELECT 1", .select), ("FROM t", .select), ("WITH x AS (SELECT 1) SELECT * FROM x", .select), ("VALUES (1)", .select),
            ("DESCRIBE t", .select), ("SHOW TABLES", .select), ("SUMMARIZE t", .select),
            ("INSERT INTO t VALUES (1)", .insert), ("UPDATE t SET a = 1", .update), ("DELETE FROM t", .delete),
            ("CREATE TABLE t (a INT)", .create), ("CREATE MACRO m(a) AS a + 1", .create), ("DROP TABLE t", .drop), ("ALTER TABLE t ADD COLUMN b INT", .alter),
            ("COPY t TO 'x.csv'", .copy), ("EXPORT DATABASE 'dir'", .export), ("ATTACH 'x.db'", .attach), ("DETACH x", .detach),
            ("SET threads = 2", .set), ("USE main", .set), ("PRAGMA database_size", .pragma), ("CALL pragma_table_info('t')", .call), ("CHECKPOINT", .call),
            ("EXPLAIN SELECT 1", .explain), ("BEGIN", .transaction), ("COMMIT", .transaction), ("INSTALL httpfs", .load), ("LOAD httpfs", .load),
            ("UPDATE EXTENSIONS", .updateExtensions), ("PIVOT t ON a USING count(*)", .multi), ("VACUUM", .vacuum),
            ("SELEC 1", .invalid), ("SELECT 1; SELECT 2", .invalid), ("", .invalid),
        ]
        for (sql, expected) in kinds { #expect(syntax.kind(of: sql) == expected, "\(sql)") }
    }

    @Test func aSyntaxErrorIsFoundWithoutADatabase() {
        #expect(syntax.syntaxError(in: "SELECT 1") == nil)
        let error = syntax.syntaxError(in: "SELECT * FRM t")
        #expect(error?.kind == .syntax)
        #expect(error?.message.contains("syntax error") == true)
    }
}

@Suite struct ThePreviewRules {
    let syntax: SQLSyntax
    let policy = PreviewPolicy.standard
    init() throws { syntax = try DuckDBSyntax.make() }

    @Test func onlyOneQueryPasses() {
        #expect(policy.refusal(of: "SELECT * FROM t WHERE a > 1", syntax: syntax) == nil)
        #expect(policy.refusal(of: "FROM t", syntax: syntax) == nil)
        #expect(policy.refusal(of: "DESCRIBE t;", syntax: syntax) == nil)
        #expect(policy.refusal(of: "  -- nothing yet", syntax: syntax) == .empty)
        #expect(policy.refusal(of: "SELECT 1; SELECT 2", syntax: syntax) == .severalStatements)
        #expect(policy.refusal(of: "SELECT 1; DROP TABLE t", syntax: syntax) == .severalStatements)
        for (sql, kind) in [("DROP TABLE t", StatementKind.drop), ("CREATE TABLE x AS SELECT 1", .create), ("COPY t TO 'x.csv'", .copy), ("INSERT INTO t VALUES (1)", .insert),
                            ("ATTACH 'x.db'", .attach), ("INSTALL httpfs", .load), ("SET threads = 1", .set), ("EXPLAIN ANALYZE SELECT 1", .explain),
                            ("PIVOT t ON a USING count(*)", .multi), ("CALL dbgen(sf = 1)", .call), ("BEGIN", .transaction)] {
            #expect(policy.refusal(of: sql, syntax: syntax) == .notAQuery(kind), "\(sql)")
        }
        // What does not parse goes on to the database, which says where it is wrong.
        #expect(policy.refusal(of: "SELECT * FROM t WHERE", syntax: syntax) == nil)
    }

    @Test func serversNeverFilesByTheSettingAndNoFunctionWithEffects() {
        // Remote files: previewed by default; not with the setting off; asked about; never a listing.
        let file = "SELECT * FROM read_csv('https://example.com/x.csv')"
        #expect(policy.refusal(of: file, syntax: syntax) == nil)
        #expect(PreviewPolicy(remotePreviews: .off).refusal(of: file, syntax: syntax) == .remotePreviewsOff("https://"))
        #expect(PreviewPolicy(remotePreviews: .ask).refusal(of: file, syntax: syntax) == .remoteNeedsConsent("https://"))
        #expect(policy.refusal(of: "SELECT * FROM 'S3://bucket/x.parquet'", syntax: syntax) == nil)
        #expect(policy.refusal(of: "FROM \"hf://datasets/x/y.parquet\"", syntax: syntax) == nil)
        #expect(policy.refusal(of: "SELECT * FROM 's3://bucket/year=*/*.parquet'", syntax: syntax) == .remoteListing("s3://bucket/year=*/*.parquet"))
        #expect(policy.refusal(of: "SELECT * FROM read_parquet('s3://bucket/dir/')", syntax: syntax) == .remoteListing("s3://bucket/dir/"))
        // Servers: never by typing, whatever the setting.
        #expect(policy.refusal(of: "SELECT * FROM postgres_scan('postgres://host/db', 'public', 't')", syntax: syntax) == .remoteSource("postgres:"))
        #expect(policy.refusal(of: "FROM 'md:my_db.t'", syntax: syntax) == .remoteSource("md:"))
        // The sources, with their places.
        let text = "SELECT 'ü🦆' FROM 'https://a.example/x.parquet' JOIN \"s3://b/*.csv\" USING (id) WHERE note = 'see https://c.example'"
        let sources = policy.remoteSources(in: text, syntax: syntax)
        #expect(sources.map(\.location) == ["https://a.example/x.parquet", "s3://b/*.csv"])
        #expect(sources.map(\.scheme) == ["https://", "s3://"])
        #expect(sources.map(\.isListing) == [false, true])
        #expect(sources.allSatisfy { !$0.isServer })
        #expect(substring(text, sources[0].range) == "'https://a.example/x.parquet'")
        // A check never binds what is remote, file or server.
        #expect(policy.remoteOrDenied(in: file, syntax: syntax) == .remoteSource("https://"))
        // Functions with effects.
        #expect(policy.refusal(of: "SELECT nextval('seq')", syntax: syntax) == .deniedFunction("nextval"))
        #expect(policy.refusal(of: "SELECT * FROM query('DROP TABLE t')", syntax: syntax) == .deniedFunction("query"))
        #expect(policy.refusal(of: "SELECT GETENV ('HOME')", syntax: syntax) == .deniedFunction("getenv"))
        // The same words where they are harmless.
        #expect(policy.refusal(of: "SELECT query, nextval FROM log WHERE url = 'see https://example.com'", syntax: syntax) == nil)
        #expect(policy.refusal(of: "SELECT * FROM 'local/file.parquet' -- not https://x", syntax: syntax) == nil)
    }
}

@Suite struct RunningStatements {
    @Test func aQueryEndsInAResultThatIsPaged() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let outcome = await session.run("SELECT i AS id, 'row ' || i AS label, i * 1.5 AS half FROM range(10000) t(i) ORDER BY i DESC;", onProgress: nil)
        let result = try #require(outcome.result)
        #expect(outcome.kind == .select)
        #expect(!outcome.catalogMayHaveChanged)
        #expect(result.columns.map(\.name) == ["id", "label", "half"])
        #expect(result.columns.map(\.typeName) == ["BIGINT", "VARCHAR", "DECIMAL(21,1)"])
        #expect(result.columns.map(\.alignment) == [.trailing, .leading, .trailing])
        #expect(result.rowCount == 10_000)
        #expect(result.isComplete)
        let first = try await result.page(offset: 0, count: 3)
        #expect(first.rowCount == 3)
        #expect(Array(first.row(0)) == ["9999", "row 9999", "14998.5"])      // the statement's own order
        let middle = try await result.page(offset: 5000, count: 2)
        #expect(middle.offset == 5000)
        #expect(middle.text(row: 1, column: 0) == "4998")
        let last = try await result.page(offset: 9998, count: 500)
        #expect(last.rowCount == 2)
        #expect(last.text(row: 1, column: 1) == "row 0")
        #expect(try await result.page(offset: 20_000, count: 10).rowCount == 0)
        await instance.close()
    }

    @Test func columnNamesAreTheStatementsOwn() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let result = try #require(await session.run("SELECT 1 AS a, 2 AS a, 3 AS \"A\", 4, NULL AS n -- trailing comment", onProgress: nil).result)
        #expect(result.columns.map(\.name) == ["a", "a", "A", "4", "n"])
        let page = try await result.page(offset: 0, count: 10)
        #expect(Array(page.row(0)) == ["1", "2", "3", "4", nil])
        #expect(page.isNull(row: 0, column: 4))
        await instance.close()
    }

    @Test func everyTypeBecomesText() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let result = try #require(await session.run("SELECT * FROM test_all_types()", onProgress: nil).result)
        #expect(result.rowCount == 3)
        #expect(result.columns.count >= 55)
        let page = try await result.page(offset: 0, count: 3)
        func column(_ name: String) throws -> Int { try #require(result.columns.firstIndex { $0.name == name }) }
        func value(_ name: String, row: Int) throws -> String? { page.text(row: row, column: try column(name)) }
        #expect(try value("bool", row: 1) == "true")
        #expect(try value("hugeint", row: 0) == "-170141183460469231731687303715884105728")
        #expect(try value("dec38_10", row: 1) == "9999999999999999999999999999.9999999999")
        #expect(try value("uuid", row: 1) == "ffffffff-ffff-ffff-ffff-ffffffffffff")
        #expect(try value("timestamp_ns", row: 0) == "1677-09-22 00:00:00")
        #expect(try value("varchar", row: 0) == "🦆🦆🦆🦆🦆🦆")
        #expect(try value("blob", row: 1) == "\\x00\\x00\\x00a")
        #expect(try value("int_array", row: 1) == "[42, 999, NULL, NULL, -42]")
        #expect(try value("struct", row: 1) == "{'a': 42, 'b': 🦆🦆🦆🦆🦆🦆}")
        #expect(try value("map", row: 1) == "{key1=🦆🦆🦆🦆🦆🦆, key2=goose}")
        #expect(try value("interval", row: 1) == "83 years 3 months 999 days 00:16:39.999999")
        #expect(try value("small_enum", row: 1) == "GOOSE")
        // The third row is NULL in every column, and no cell of the first two shows a placeholder.
        for index in 0..<result.columns.count {
            #expect(page.isNull(row: 2, column: index), "\(result.columns[index].name)")
            #expect(page.text(row: 0, column: index)?.hasPrefix("‹") != true, "\(result.columns[index].name)")
        }
        let classes = Dictionary(uniqueKeysWithValues: result.columns.map { ($0.name, $0.typeClass) })
        #expect(classes["bigint"] == .number)
        #expect(classes["dec_18_6"] == .number)
        #expect(classes["varchar"] == .text)
        #expect(classes["timestamp_tz"] == .temporal)
        #expect(classes["bool"] == .boolean)
        #expect(classes["struct"] == .nested)
        #expect(classes["int_array"] == .nested)
        #expect(classes["blob"] == .binary)
        #expect(classes["uuid"] == .other)
        await instance.close()
    }

    @Test func statementsThatAreNotQueries() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let created = await session.run("CREATE TABLE t (a INTEGER, b VARCHAR)", onProgress: nil)
        #expect(created.isDone)
        #expect(created.kind == .create)
        #expect(created.catalogMayHaveChanged)
        let inserted = await session.run("INSERT INTO t SELECT i, 'x' FROM range(7) r(i)", onProgress: nil)
        #expect(inserted.changed == 7)
        #expect(!inserted.catalogMayHaveChanged)
        #expect(await session.run("UPDATE t SET b = 'y' WHERE a < 3", onProgress: nil).changed == 3)
        let explained = try #require(await session.run("EXPLAIN SELECT * FROM t", onProgress: nil).result)
        #expect(explained.rowCount == 1)
        let plan = try await explained.page(offset: 0, count: 1).text(row: 0, column: 1) ?? ""
        #expect(plan.uppercased().contains("SCAN"), "\(plan)")
        let returned = try #require(await session.run("DELETE FROM t WHERE a = 6 RETURNING a, b", onProgress: nil).result)
        #expect(Array(try await returned.page(offset: 0, count: 5).row(0)) == ["6", "x"])
        #expect(await session.run("SET threads = 2", onProgress: nil).isDone)
        #expect(try await scalar(session, "SELECT count(*) FROM t") == "6")
        // Exactly one statement.
        #expect(await session.run("SELECT 1; SELECT 2", onProgress: nil).error != nil)
        #expect(await session.run("  ", onProgress: nil).error != nil)
        await instance.close()
    }

    @Test func errorsSayWhereInTheCallersText() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE customers (customer_name VARCHAR)", onProgress: nil)
        // Non-ASCII before the place, and a comment and a line before the statement.
        let text = "-- ünïcödé 🦆\n  SELECT 'ü🦆' AS s, customer_nam FROM customers"
        let error = try #require(await session.run(text, onProgress: nil).error)
        #expect(error.kind == .binding)
        #expect(error.type == "Binder")
        #expect(error.subtype == "COLUMN_NOT_FOUND")
        #expect(substring(text, error.range) == "customer_nam")
        #expect(error.message.contains("customer_name"))
        #expect(error.description.hasPrefix("Binder Error: "))

        let missing = "SELECT * FROM custmers"
        let catalog = try #require(await session.run(missing, onProgress: nil).error)
        #expect(catalog.kind == .catalog)
        #expect(substring(missing, catalog.range) == "custmers")
        #expect(catalog.message.contains("Did you mean"))

        let broken = "SELECT * FRM customers"
        let syntax = try #require(await session.run(broken, onProgress: nil).error)
        #expect(syntax.kind == .syntax)
        #expect(substring(broken, syntax.range) == "customers")

        // An error while running, in a statement that was sent wrapped.
        let runtime = try #require(await session.run("SELECT 'abc'::INTEGER", onProgress: nil).error)
        #expect(runtime.kind == .execution)
        #expect(runtime.type == "Conversion")
        // The session goes on.
        #expect(try await scalar(session, "SELECT 42") == "42")
        await instance.close()
    }

    @Test func aMissingExtensionIsNamedAndNotDownloaded() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let error = try #require(await session.run("SELECT ST_Point(1, 2)", onProgress: nil).error)
        #expect(error.kind == .missingExtension)
        #expect(error.missingExtension == "spatial")
        let downloaded = (try? FileManager.default.subpathsOfDirectory(atPath: scratch.extensionDirectory.path)) ?? []
        #expect(downloaded.filter { $0.hasSuffix(".duckdb_extension") }.isEmpty)
        await instance.close()
    }

    /// A named pipe nobody writes to: opening it waits for a writer, inside DuckDB, where its interrupt does not reach.
    @Test(.timeLimit(.minutes(2))) func anInterruptEndsAStatementThatWaitsForANamedPipe() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let folder = scratch.directory.appendingPathComponent("pipes")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pipe = folder.appendingPathComponent("feed.csv").path
        #expect(mkfifo(pipe, 0o600) == 0)
        try "a\n1\n".write(toFile: folder.appendingPathComponent("file.csv").path, atomically: true, encoding: .utf8)
        // Should the interrupt not end it, the test does after a while, as a writer would: nothing is left waiting.
        func poke() { let writer = Darwin.open(pipe, O_WRONLY | O_NONBLOCK); if writer >= 0 { Darwin.close(writer) } }
        // A pattern does not get to the pipe: DuckDB lists files only.
        #expect(try await scalar(session, "SELECT count(*) FROM '\(folder.path)/*.csv'") == "1")
        for statement in ["SELECT * FROM read_csv('\(pipe)')", "CREATE TABLE fed AS FROM '\(pipe)'"] {
            async let running = session.run(statement, onProgress: nil)
            try await Task.sleep(nanoseconds: 500_000_000)
            #expect(session.isBusy, "\(statement)")
            let asked = Date()
            session.interrupt()
            let rescue = Task { try await Task.sleep(nanoseconds: 8_000_000_000); while !Task.isCancelled { poke(); try await Task.sleep(nanoseconds: 50_000_000) } }
            let outcome = await running
            rescue.cancel()
            #expect(Date().timeIntervalSince(asked) < TestTiming.bound(3), "\(statement): ended \(Date().timeIntervalSince(asked)) s after the interrupt")
            #expect(outcome.isInterrupted, "\(statement): \(outcome.status)")
            #expect(!session.isBusy)
        }
        // The session is usable.
        #expect(try await scalar(session, "SELECT 7") == "7")
        // A window that is closed, or a quit, while a statement waits for the pipe: nothing waits behind it.
        async let last = session.run("SELECT * FROM read_csv('\(pipe)')", onProgress: nil)
        try await Task.sleep(nanoseconds: 500_000_000)
        let closing = Date()
        let rescue = Task { try await Task.sleep(nanoseconds: 8_000_000_000); while !Task.isCancelled { poke(); try await Task.sleep(nanoseconds: 50_000_000) } }
        await instance.close()
        rescue.cancel()
        _ = await last
        #expect(Date().timeIntervalSince(closing) < TestTiming.bound(3))
    }

    /// The interrupt comes at any moment of the statement's beginning: before DuckDB has it, while the pipe is
    /// being opened, after. A statement that was asked to stop does not come back with a result.
    @Test(.timeLimit(.minutes(2))) func anInterruptAtAnyMomentOfAStatementThatWaitsForANamedPipe() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let pipe = scratch.directory.appendingPathComponent("feed.csv").path
        #expect(mkfifo(pipe, 0o600) == 0)
        func poke() { let writer = Darwin.open(pipe, O_WRONLY | O_NONBLOCK); if writer >= 0 { Darwin.close(writer) } }
        for round in 0..<40 {
            async let running = session.run(round % 2 == 0 ? "SELECT * FROM read_csv('\(pipe)')" : "CREATE TABLE fed\(round) AS FROM '\(pipe)'", onProgress: nil)
            while (session as? LocalSession)?.isRunningForTests != true { await Task.yield() }
            try await Task.sleep(nanoseconds: UInt64(round) * 100_000)
            session.interrupt()
            let rescue = Task { try await Task.sleep(nanoseconds: 8_000_000_000); while !Task.isCancelled { poke(); try await Task.sleep(nanoseconds: 50_000_000) } }
            let outcome = await running
            rescue.cancel()
            #expect(outcome.isInterrupted, "round \(round): \(outcome.status)")
        }
        // No table was made of a pipe that was let go.
        #expect(try await scalar(session, "SELECT count(*) FROM duckdb_tables() WHERE table_name LIKE 'fed%'") == "0")
        await instance.close()
    }

    /// A statement that still waits its turn behind another when the stop comes is not begun: it ends as a stopped one.
    @Test(.timeLimit(.minutes(2))) func anInterruptTakesAStatementThatWaitsItsTurnOutOfTheQueue() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try #require(try instance.newSession() as? LocalSession)
        _ = await session.run("CREATE TABLE t (a INTEGER)", onProgress: nil)
        async let first = session.run(TestTiming.endless, onProgress: nil)
        while !session.isRunningForTests { await Task.yield() }
        async let second = session.run("INSERT INTO t VALUES (1)", onProgress: nil)
        while session.waitingForTests < 2 { await Task.yield() }
        session.interrupt()
        #expect(await first.isInterrupted)
        let outcome = await second
        #expect(outcome.isInterrupted, "\(outcome.status)")
        #expect(try await scalar(session, "SELECT count(*) FROM t") == "0")
        // What is asked after the stop runs.
        #expect(await session.run("INSERT INTO t VALUES (2)", onProgress: nil).error == nil)
        #expect(try await scalar(session, "SELECT count(*) FROM t") == "1")
        await instance.close()
    }

    @Test func progressIsReportedAndAnInterruptEndsTheStatement() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("SET threads = 2", onProgress: nil)
        final class Seen: @unchecked Sendable {
            private let lock = NSLock()
            private var reports: [QueryProgress] = []
            func add(_ progress: QueryProgress) { lock.withLock { reports.append(progress) } }
            var all: [QueryProgress] { lock.withLock { reports } }
        }
        let seen = Seen()
        // Long enough on any machine; interrupted after the first reports.
        let slow = "SELECT max(md5(i::VARCHAR)) FROM range(2000000000) t(i)"
        async let running = session.run(slow, onProgress: { seen.add($0) })
        var waited = 0.0
        while seen.all.count < 3, waited < 20 {
            try await Task.sleep(nanoseconds: 50_000_000)
            waited += 0.05
        }
        #expect(session.isBusy)
        let asked = Date()
        session.interrupt()
        let outcome = await running
        #expect(outcome.isInterrupted)
        #expect(Date().timeIntervalSince(asked) < TestTiming.bound(2))
        #expect(!session.isBusy)
        let reports = seen.all
        #expect(reports.count >= 3)
        #expect(reports.allSatisfy { $0.fraction == nil || (0...1).contains($0.fraction!) })
        #expect(reports.contains { $0.fraction != nil && $0.totalRows > 0 })
        #expect(zip(reports, reports.dropFirst()).allSatisfy { $0.elapsed <= $1.elapsed })
        // Nothing of it stays in the result store, and the session is usable at once.
        var left = -1
        for _ in 0..<Int(TestTiming.patience * 50) where left != 0 { try await Task.sleep(nanoseconds: 20_000_000); left = try await storeTables(instance) }
        #expect(left == 0)
        // An interrupt while idle is not remembered.
        session.interrupt()
        #expect(try await scalar(session, "SELECT 7") == "7")
        await instance.close()
    }

    @Test func statementsOfOneSessionRunOneAfterTheOther() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE log (n INTEGER)", onProgress: nil)
        // Called at the same time from three tasks: each must see what the one before it wrote.
        let next = "INSERT INTO log SELECT coalesce(max(n), 0) + 1 FROM log"
        async let a = session.run(next, onProgress: nil)
        async let b = session.run(next, onProgress: nil)
        async let c = session.run(next, onProgress: nil)
        let outcomes = await [a, b, c]
        #expect(outcomes.allSatisfy { $0.changed == 1 })
        #expect(try await scalar(session, "SELECT string_agg(n::VARCHAR, ',' ORDER BY n) FROM log") == "1,2,3")
        await instance.close()
    }

    @Test func aDisposedResultIsGoneFromTheStore() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        /// The tables of the store other than the one of the counting query itself; dropping
        /// happens behind the scenes, so the wanted number is waited for.
        func stored(_ wanted: Int) async throws -> Int {
            var count = -1
            for _ in 0..<100 where count != wanted {
                if count != -1 { try await Task.sleep(nanoseconds: 20_000_000) }
                count = try await storeTables(instance)
            }
            return count
        }
        #expect(try await stored(0) == 0)
        let result = try #require(await session.run("SELECT * FROM range(1000)", onProgress: nil).result)
        let sorted = try await result.sorted(by: [SortKey(column: 0, ascending: false)])
        #expect(try await stored(2) == 2)             // the rows and the order
        result.dispose()
        result.dispose()                              // again does no harm
        await #expect(throws: EngineError.self) { _ = try await result.page(offset: 0, count: 1) }
        await #expect(throws: EngineError.self) { _ = try await result.sorted(by: []) }
        // The sorted handle still shows the rows, so they stay; then both go.
        #expect(try await sorted.page(offset: 0, count: 1).text(row: 0, column: 0) == "999")
        #expect(try await stored(2) == 2)
        sorted.dispose()
        #expect(try await stored(0) == 0)
        await #expect(throws: EngineError.self) { _ = try await sorted.statistics.summary() }
        await instance.close()
    }
}

@Suite struct InsideTheUsersTransaction {
    @Test func queriesStayInMemoryAndTheTransactionSurvives() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE t AS SELECT * FROM range(5) r(i)", onProgress: nil)
        #expect(!session.isInTransaction)
        #expect(await session.run("BEGIN TRANSACTION", onProgress: nil).isDone)
        #expect(session.isInTransaction)
        #expect(await session.run("INSERT INTO t VALUES (100), (200)", onProgress: nil).changed == 2)

        // The query sees the uncommitted rows, and writes nothing anywhere (a write to the
        // result store would end the transaction: DuckDB allows one written database per transaction).
        let result = try #require(await session.run("SELECT i, i::VARCHAR || '🦆' AS s FROM t ORDER BY i DESC", onProgress: nil).result)
        #expect(result.rowCount == 7)
        #expect(result.isComplete)
        #expect(result.columns.map(\.name) == ["i", "s"])
        #expect(result.columns.map(\.typeName) == ["BIGINT", "VARCHAR"])
        #expect(Array(try await result.page(offset: 0, count: 2).row(0)) == ["200", "200🦆"])
        #expect(try await result.page(offset: 5, count: 10).rowCount == 2)

        // Still alive: more work, then commit, and everything is there.
        #expect(await session.run("INSERT INTO t VALUES (300)", onProgress: nil).changed == 1)
        #expect(await session.run("COMMIT", onProgress: nil).isDone)
        #expect(!session.isInTransaction)
        #expect(try await scalar(session, "SELECT count(*) FROM t") == "8")
        // And after the transaction results go to the store again.
        let after = try #require(await session.run("SELECT * FROM t", onProgress: nil).result)
        #expect(after is StoreResult)
        await instance.close()
    }

    @Test func resultsInsideATransactionAreWhole() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("BEGIN", onProgress: nil)
        let result = try #require(await session.run("SELECT * FROM range(5000)", onProgress: nil).result)
        #expect(result.rowCount == 5000 && result.isComplete)
        #expect(try await result.page(offset: 4999, count: 5).text(row: 0, column: 0) == "4999")
        _ = await session.run("ROLLBACK", onProgress: nil)
        #expect(!session.isInTransaction)
        await instance.close()
    }

    @Test func mistakesAreStillFoundAndDoNotEndIt() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE t AS SELECT 1 AS a", onProgress: nil)
        _ = await session.run("BEGIN", onProgress: nil)
        _ = await session.run("INSERT INTO t VALUES (2)", onProgress: nil)
        // A check binds: the unknown table is found, with its place.
        let text = "SELECT * FROM no_such_table"
        guard case .invalid(let unknown) = await session.check(text, policy: .standard) else { Issue.record("the unknown table was not found"); return }
        #expect(unknown.kind == .catalog)
        #expect(substring(text, unknown.range) == "no_such_table")
        guard case .invalid(let syntax) = await session.check("SELECT * FRM t", policy: .standard) else { Issue.record("no syntax error"); return }
        #expect(syntax.kind == .syntax)
        guard case .valid(.select, let columns) = await session.check("SELECT a FROM t", policy: .standard) else { Issue.record("not valid"); return }
        #expect(columns.map(\.name) == ["a"])
        // Statements that fail in the parser or the binder when RUN do not end it either.
        #expect(await session.run("SELEC 1", onProgress: nil).error?.kind == .syntax)
        #expect(await session.run("SELECT nope FROM t", onProgress: nil).error?.kind == .binding)
        #expect(await session.run("INSERT INTO missing VALUES (1)", onProgress: nil).error?.kind == .catalog)
        #expect(session.isInTransaction)
        #expect(try await scalar(session, "SELECT count(*) FROM t") == "2")
        // Previews stay off: an error while one runs would end the transaction (next test).
        guard case .notPreviewable(.openTransaction) = await session.preview("SELECT * FROM t", policy: .patient) else {
            Issue.record("a preview ran inside a transaction"); return
        }
        #expect(await session.run("COMMIT", onProgress: nil).isDone)
        #expect(try await scalar(session, "SELECT count(*) FROM t") == "2")
        await instance.close()
    }

    @Test func anErrorWhileRunningAndAnInterruptDoEndIt() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE t AS SELECT 1 AS a", onProgress: nil)

        // A failed cast while the statement runs.
        _ = await session.run("BEGIN", onProgress: nil)
        _ = await session.run("INSERT INTO t VALUES (2)", onProgress: nil)
        #expect(await session.run("SELECT 'abc'::INTEGER", onProgress: nil).error?.kind == .execution)
        #expect(await session.run("SELECT count(*) FROM t", onProgress: nil).error?.kind == .transactionAborted)
        #expect(await session.run("ROLLBACK", onProgress: nil).isDone)
        #expect(!session.isInTransaction)
        #expect(try await scalar(session, "SELECT count(*) FROM t") == "1")       // the insert is gone

        // An interrupt.
        _ = await session.run("BEGIN", onProgress: nil)
        _ = await session.run("INSERT INTO t VALUES (3)", onProgress: nil)
        // Once DuckDB is at it (it reports how far it is): a statement that is stopped before it began ends nothing.
        final class Begun: @unchecked Sendable {
            private let lock = NSLock()
            private var reports = 0
            func add() { lock.withLock { reports += 1 } }
            var count: Int { lock.withLock { reports } }
        }
        let begun = Begun()
        async let running = session.run("SELECT max(md5(i::VARCHAR)) FROM range(2000000000) r(i)", onProgress: { _ in begun.add() })
        var waited = 0.0
        while begun.count < 2, waited < 30 {
            try await Task.sleep(nanoseconds: 50_000_000)
            waited += 0.05
        }
        session.interrupt()
        #expect(await running.isInterrupted)
        #expect(await session.run("SELECT count(*) FROM t", onProgress: nil).error?.kind == .transactionAborted)
        _ = await session.run("ROLLBACK", onProgress: nil)
        #expect(try await scalar(session, "SELECT count(*) FROM t") == "1")
        await instance.close()
    }

    @Test func rollbackDiscardsAndCommitKeeps() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE t AS SELECT 1 AS a", onProgress: nil)
        _ = await session.run("BEGIN", onProgress: nil)
        _ = await session.run("INSERT INTO t VALUES (2), (3)", onProgress: nil)
        let seen = try #require(await session.run("SELECT count(*) FROM t", onProgress: nil).result)
        #expect(try await seen.page(offset: 0, count: 1).text(row: 0, column: 0) == "3")      // uncommitted rows are visible
        _ = await session.run("ROLLBACK", onProgress: nil)
        #expect(try await scalar(session, "SELECT count(*) FROM t") == "1")
        _ = await session.run("BEGIN", onProgress: nil)
        _ = await session.run("INSERT INTO t VALUES (4)", onProgress: nil)
        _ = await session.run("COMMIT", onProgress: nil)
        #expect(try await scalar(session, "SELECT count(*) FROM t") == "2")
        await instance.close()
    }

    @Test func withoutTheOptionEveryErrorEndsItAndChecksOnlyParse() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open(keepTransactionOnSyntaxErrors: false)
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE t AS SELECT 1 AS a", onProgress: nil)
        _ = await session.run("BEGIN", onProgress: nil)
        _ = await session.run("INSERT INTO t VALUES (2)", onProgress: nil)
        guard case .valid(.select, let columns) = await session.check("SELECT * FROM no_such_table", policy: .standard) else {
            Issue.record("the check bound a statement inside a transaction"); return
        }
        #expect(columns.isEmpty)
        #expect(try await scalar(session, "SELECT count(*) FROM t") == "2")
        #expect(await session.run("SELECT * FROM no_such_table", onProgress: nil).error?.kind == .catalog)
        #expect(await session.run("SELECT count(*) FROM t", onProgress: nil).error?.kind == .transactionAborted)
        _ = await session.run("ROLLBACK", onProgress: nil)
        await instance.close()
    }
}

@Suite struct Previews {
    @Test func theFirstRowsUnderTheLimit() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE big AS SELECT i AS id, i % 7 AS k FROM range(1000000) t(i)", onProgress: nil)
        guard case .result(let cut) = await session.preview("SELECT * FROM big ORDER BY id", policy: PreviewPolicy(rowLimit: 100, timeBudget: TestTiming.patience)) else {
            Issue.record("no preview"); return
        }
        #expect(cut.rowCount == 100)
        #expect(!cut.isComplete)
        #expect(try await cut.page(offset: 99, count: 10).rowCount == 1)
        #expect(try await cut.page(offset: 99, count: 10).text(row: 0, column: 0) == "99")
        guard case .result(let whole) = await session.preview("SELECT k, count(*) AS n FROM big GROUP BY k ORDER BY k;", policy: PreviewPolicy(rowLimit: 100, timeBudget: TestTiming.patience)) else {
            Issue.record("no preview"); return
        }
        #expect(whole.rowCount == 7)
        #expect(whole.isComplete)
        #expect(whole.columns.map(\.name) == ["k", "n"])
        // Exactly the limit is complete.
        guard case .result(let exact) = await session.preview("SELECT * FROM range(100)", policy: PreviewPolicy(rowLimit: 100, timeBudget: TestTiming.patience)) else { Issue.record("no preview"); return }
        #expect(exact.rowCount == 100)
        #expect(exact.isComplete)
        await instance.close()
    }

    @Test func overBudgetIsPausedAndTheSessionGoesOn() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let started = Date()
        // Paused, not finished: the statement has no end, so what ended it was the budget.
        guard case .paused(let elapsed) = await session.preview(TestTiming.endless, policy: PreviewPolicy(rowLimit: 100, timeBudget: 0.2)) else {
            Issue.record("the preview was not paused"); return
        }
        #expect(elapsed >= 0.2)
        // How far past the budget: within the minute on any machine, within 3 s on one that is free.
        #expect(Date().timeIntervalSince(started) < TestTiming.patience)
        #expect(Date().timeIntervalSince(started) < TestTiming.bound(3))
        #expect(try await scalar(session, "SELECT 1") == "1")
        await instance.close()
    }

    /// Interrupts that keep coming while the transaction of a read-only run or a preview is ended (every try to
    /// end it is interrupted then) do not leave the session inside that transaction: the next statement ends it first.
    @Test func aTransactionThatInterruptsKeptFromEndingIsEndedBeforeTheNextStatement() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try #require(try instance.newSession() as? LocalSession)
        final class Asking: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            var isDone: Bool { lock.withLock { done } }
            func finish() { lock.withLock { done = true } }
        }
        let connection = session.worker.connection
        // (Whether an interrupt reaches every one of the eight tries is a matter of the moment: on a machine that
        // is busy one ROLLBACK may get through. Then the case is set up again, until it is the case.)
        let left: Bool = try await session.worker.perform { connection in
            for _ in 0..<200 {
                #expect(session.beginGuard() == nil)
                let asking = Asking()
                let stopped = DispatchSemaphore(value: 0)
                for _ in 0..<2 {
                    Thread.detachNewThread {
                        while !asking.isDone { connection.interrupt() }
                        stopped.signal()
                    }
                }
                usleep(20_000)
                session.endGuard()
                asking.finish()
                stopped.wait()
                stopped.wait()
                if session.guardLeftOpen { return true }
            }
            return false
        }
        _ = connection
        #expect(left, "every ROLLBACK was interrupted: the case this test is about")
        // The transaction could not write, and is still open: what runs next is not inside it.
        let after = await session.run("CREATE TABLE made AS SELECT 1 AS one", onProgress: nil)
        #expect(after.error == nil, "\(String(describing: after.error))")
        #expect(try await scalar(session, "SELECT count(*) FROM made") == "1")
        // A transaction of the person's own is not ended by a read-only run that cannot open one.
        #expect(try await scalar(session, "SELECT 1") == "1")
        await instance.close()
    }

    /// An interrupt that arrives in the first moment of a run, while the read-only transaction is opened or the
    /// statement is prepared, is an interrupt like any other: it was told as a failure, "Interrupted!" (Ask's turn
    /// then ended as failed and not as cancelled).
    @Test func anInterruptInTheFirstMomentOfARunIsAnInterrupt() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        final class Asking: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            var isDone: Bool { lock.withLock { done } }
            func finish() { lock.withLock { done = true } }
        }
        var failures: [String] = []
        for round in 0..<150 {
            // Asked for without a pause from before the statement starts: the first interrupt that counts is the earliest there can be.
            let asking = Asking()
            let stopped = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                while !asking.isDone { session.interrupt() }
                stopped.signal()
            }
            // (Read-only every other time: a transaction of its own is opened first.)
            let endless = "SELECT count(*) AS pairs FROM range(4000000000000) a, range(1000) b WHERE a.range % 7 = b.range % 7"
            let outcome = await session.run(endless, options: round % 2 == 0 ? .readOnly : .standard, onProgress: nil)
            asking.finish()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in DispatchQueue.global().async { stopped.wait(); continuation.resume() } }
            if !outcome.isInterrupted { failures.append("\(outcome.status)") }
        }
        #expect(failures.isEmpty, "\(failures.count) of 150 runs did not end as interrupted: \(failures.first ?? "")")
        // And what the session knows of the database's functions is not what an interrupted question left of it.
        let after = await session.run("SELECT count(*) FROM range(10)", options: .readOnly, onProgress: nil)
        #expect(after.error == nil, "\(String(describing: after.error))")
        guard case .result = await session.preview("SELECT count(*) FROM range(10)", policy: .patient) else { Issue.record("no preview of a table function after the interrupts"); return }
        #expect(try await scalar(session, "SELECT 1") == "1")
        await instance.close()
    }

    @Test func aNewerKeystrokeInterruptsTheOlderPreview() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        async let old = session.preview(TestTiming.endless, policy: PreviewPolicy(rowLimit: 100, timeBudget: 2 * TestTiming.patience))
        for _ in 0..<Int(TestTiming.patience * 50) where !session.isBusy { try await Task.sleep(nanoseconds: 20_000_000) }
        try await Task.sleep(nanoseconds: 200_000_000)
        session.interrupt()
        let outcome = await old
        guard case .interrupted = outcome else { Issue.record("the old preview was not interrupted: \(outcome)"); return }
        guard case .result(let fresh) = await session.preview("SELECT 1 AS one", policy: .patient) else { Issue.record("no new preview"); return }
        #expect(fresh.rowCount == 1)
        await instance.close()
    }

    @Test func whatIsWrongIsReportedWithItsRangeAndNothingElseRuns() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE t AS SELECT 1 AS a", onProgress: nil)
        let text = "SELECT a, b FROM t"
        guard case .failed(let error) = await session.preview(text, policy: .patient) else { Issue.record("no error"); return }
        #expect(substring(text, error.range) == "b")
        guard case .notPreviewable(.notAQuery(.drop)) = await session.preview("DROP TABLE t", policy: .patient) else { Issue.record("DROP was not refused"); return }
        guard case .notPreviewable(.remotePreviewsOff) = await session.preview("SELECT * FROM 'https://example.com/x.csv'", policy: PreviewPolicy(remotePreviews: .off)) else { Issue.record("remote was not refused"); return }
        guard case .notPreviewable(.remoteListing) = await session.preview("SELECT * FROM 's3://bucket/*.parquet'", policy: .patient) else { Issue.record("a listing was previewed"); return }
        // A table of an attached database that is not DuckDB's own is not read by typing.
        (instance as! LocalInstance).foreignDatabases = ["pg"]
        guard case .notPreviewable(.foreignDatabase("pg")) = await session.preview("SELECT * FROM t JOIN PG.public.users u ON true", policy: .patient) else { Issue.record("a foreign table was previewed"); return }
        guard case .result = await session.preview("SELECT a AS pg FROM t", policy: .patient) else { Issue.record("a local query was refused"); return }
        (instance as! LocalInstance).foreignDatabases = []
        let out = scratch.file("should-not-exist.csv").path
        guard case .notPreviewable(.notAQuery(.copy)) = await session.preview("COPY t TO '\(out)'", policy: .patient) else { Issue.record("COPY was not refused"); return }
        #expect(!FileManager.default.fileExists(atPath: out))
        #expect(try await scalar(session, "SELECT count(*) FROM t") == "1")
        await instance.close()
    }
}

@Suite struct Checks {
    @Test func aCheckBindsWhereThatIsSafe() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE t (a INTEGER, name VARCHAR)", onProgress: nil)
        guard case .valid(.select, let columns) = await session.check("SELECT a, name, a * 2 AS twice FROM t", policy: .standard) else { Issue.record("not valid"); return }
        #expect(columns.map(\.name) == ["a", "name", "twice"])
        #expect(columns.map(\.typeClass) == [.number, .text, .number])
        let text = "SELECT a FROM t WHERE nam = 'x'"
        guard case .invalid(let error) = await session.check(text, policy: .standard) else { Issue.record("not invalid"); return }
        #expect(substring(text, error.range) == "nam")
        guard case .valid(.insert, _) = await session.check("INSERT INTO t VALUES (1, 'x')", policy: .standard) else { Issue.record("INSERT not valid"); return }
        guard case .invalid = await session.check("INSERT INTO nowhere VALUES (1)", policy: .standard) else { Issue.record("INSERT into nothing was valid"); return }
        guard case .empty = await session.check("  -- nothing", policy: .standard) else { Issue.record("not empty"); return }
        // Nothing was run.
        #expect(try await scalar(session, "SELECT count(*) FROM t") == "0")
        await instance.close()
    }

    @Test func whatCouldActOrReachOutIsOnlyParsed() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let started = Date()
        // A host that does not resolve: binding it would try the network (and the httpfs extension).
        guard case .valid(.select, let columns) = await session.check("SELECT * FROM read_csv('https://no-such-host.invalid/x.csv')", policy: .standard) else { Issue.record("not valid"); return }
        #expect(columns.isEmpty)
        #expect(Date().timeIntervalSince(started) < TestTiming.bound(1))
        let directory = scratch.file("export-dir").path
        guard case .valid(.export, _) = await session.check("EXPORT DATABASE '\(directory)'", policy: .standard) else { Issue.record("EXPORT not valid"); return }
        #expect(!FileManager.default.fileExists(atPath: directory))
        guard case .valid(.attach, _) = await session.check("ATTACH '\(scratch.file("never.duckdb").path)'", policy: .standard) else { Issue.record("ATTACH not valid"); return }
        #expect(!FileManager.default.fileExists(atPath: scratch.file("never.duckdb").path))
        guard case .invalid(let error) = await session.check("ATTACH 'x.db' AS", policy: .standard) else { Issue.record("broken ATTACH was valid"); return }
        #expect(error.kind == .syntax)
        await instance.close()
    }
}

@Suite struct TheCatalog {
    @Test func aSnapshotHasDatabasesSchemasTablesViewsAndColumns() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        for sql in ["CREATE SCHEMA sales", "CREATE TABLE sales.orders (order_id BIGINT NOT NULL, total DECIMAL(12,2), items STRUCT(sku VARCHAR, n INTEGER)[])",
                    "CREATE TABLE customers (id INTEGER, \"Näme 🦆\" VARCHAR)", "CREATE VIEW big_orders AS SELECT * FROM sales.orders WHERE total > 100",
                    "CREATE TEMP TABLE only_mine AS SELECT 1", "CREATE SCHEMA empty_one"] {
            #expect(await session.run(sql, onProgress: nil).isDone || sql.contains("TEMP"), "\(sql)")
        }
        // A result in the store must not show.
        let held = await session.run("SELECT 1", onProgress: nil).result
        let snapshot = try await instance.catalog.snapshot()
        #expect(snapshot.databases.map(\.name) == ["memory"])
        let main = snapshot.databases[0]
        #expect(main.isMain)
        #expect(main.path == nil)
        #expect(!main.isReadOnly)
        #expect(main.schemas.map(\.name) == ["empty_one", "main", "sales"])
        let tables = main.schemas[1].tables
        #expect(tables.map(\.name) == ["big_orders", "customers"])
        #expect(tables.map(\.kind) == [.view, .table])
        #expect(tables[1].columns.map(\.name) == ["id", "Näme 🦆"])
        #expect(tables[0].columns.map(\.name) == ["order_id", "total", "items"])
        let orders = main.schemas[2].tables[0]
        #expect(orders.columns.map(\.typeName) == ["BIGINT", "DECIMAL(12,2)", "STRUCT(sku VARCHAR, n INTEGER)[]"])
        #expect(orders.columns.map(\.typeClass) == [.number, .number, .nested])
        #expect(orders.columns.map(\.isNullable) == [false, true, true])
        #expect(orders.estimatedRowCount == 0)
        // Unchanged means equal; a new table means different.
        #expect(try await instance.catalog.snapshot() == snapshot)
        _ = await session.run("CREATE TABLE another (x INTEGER)", onProgress: nil)
        #expect(try await instance.catalog.snapshot() != snapshot)
        held?.dispose()
        await instance.close()
    }

    @Test func attachAndDetach() async throws {
        let scratch = try Scratch()
        let other = scratch.file("other.duckdb")
        do {
            let seed = try await scratch.open(.file(other))
            let session = try seed.newSession()
            _ = await session.run("CREATE TABLE things (id INTEGER)", onProgress: nil)
            await seed.close()
        }
        let instance = try await scratch.open()
        try await instance.catalog.attach(other, as: "second", readOnly: true)
        let snapshot = try await instance.catalog.snapshot()
        #expect(snapshot.databases.map(\.name) == ["memory", "second"])
        #expect(snapshot.databases[1].isReadOnly)
        #expect(snapshot.databases[1].path?.hasSuffix(other.path) == true)        // DuckDB reports /private/var/... for /var/...
        #expect(snapshot.databases[1].schemas.first { $0.name == "main" }?.tables.map(\.name) == ["things"])
        let session = try instance.newSession()
        #expect(try await scalar(session, "SELECT count(*) FROM second.things") == "0")
        try await instance.catalog.detach("second")
        #expect(try await instance.catalog.snapshot().databases.map(\.name) == ["memory"])
        await #expect(throws: EngineError.self) { try await instance.catalog.detach("second") }
        await instance.close()
    }

    @Test func suggestionsReplaceTheWordBeforeTheCursor() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE customers (customer_id INTEGER, customer_name VARCHAR)", onProgress: nil)
        let text = "SELECT 'ü🦆', cust FROM customers"
        let cursor = (text as NSString).range(of: "cust").upperBound
        let suggestions = await instance.completion.suggestions(for: text, cursor: cursor, limit: 10)
        let names = suggestions.map(\.label)
        #expect(names.contains("customer_id"))
        #expect(names.contains("customer_name"))
        let column = try #require(suggestions.first { $0.label == "customer_id" })
        #expect(column.kind == .column)
        #expect(substring(text, column.replace) == "cust")
        let keyword = await instance.completion.suggestions(for: "SEL", cursor: 3, limit: 5)
        #expect(keyword.first?.label == "SELECT")
        #expect(keyword.first?.kind == .keyword)
        #expect(keyword.first?.replace == 0..<3)
        await instance.close()
    }
}

@Suite struct DatabaseFiles {
    @Test func oneInstancePerFileAndClosingReleasesIt() async throws {
        let scratch = try Scratch()
        let file = scratch.file("data.duckdb")
        let instance = try await scratch.open(.file(file))
        #expect(instance.databaseName == "data")
        #expect(!instance.isReadOnly)
        #expect(scratch.engine.openInstance(at: file) === instance)
        // The same file through another spelling of its path.
        let alias = scratch.directory.appendingPathComponent("home/../data.duckdb")
        #expect(scratch.engine.openInstance(at: alias) === instance)
        await #expect(throws: EngineError.self) { _ = try await scratch.open(.file(alias)) }
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE kept AS SELECT 42 AS answer", onProgress: nil)
        let held = await session.run("SELECT * FROM kept", onProgress: nil).result
        #expect(held?.rowCount == 1)
        // The result store is a file of its own in the configured directory.
        let stores = try FileManager.default.contentsOfDirectory(atPath: scratch.engine.configuration.resultStoreDirectory.path)
        #expect(stores.contains { $0.hasSuffix(".duckdb") })

        await instance.close()
        #expect(scratch.engine.openInstance(at: file) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.engine.configuration.resultStoreDirectory.path).isEmpty)
        await #expect(throws: EngineError.self) { _ = try await held!.page(offset: 0, count: 1) }
        #expect(throws: EngineError.self) { _ = try instance.newSession() }
        #expect(await session.run("SELECT 1", onProgress: nil).error != nil)

        // Free again: read-only this time, and what was written is there.
        let again = try await scratch.open(.file(file), readOnly: true)
        #expect(again.isReadOnly)
        let reader = try again.newSession()
        #expect(try await scalar(reader, "SELECT answer FROM kept") == "42")      // results work beside a read-only database
        let refused = try #require(await reader.run("INSERT INTO kept VALUES (1)", onProgress: nil).error)
        #expect(refused.message.contains("read-only"))
        #expect(try await again.catalog.snapshot().databases.first?.isReadOnly == true)
        await again.close()
    }

    @Test func aFileThatIsNotADatabaseCannotBeOpened() async throws {
        let scratch = try Scratch()
        let file = scratch.file("not-a-database.duckdb")
        try Data("this is not a database, and it is long enough to have a header that DuckDB reads and rejects ........................".utf8).write(to: file)
        do {
            _ = try await scratch.open(.file(file))
            Issue.record("opened a text file as a database")
        } catch EngineError.cannotOpen(let message, let readOnlyWouldWork) {
            #expect(!message.isEmpty)
            #expect(!readOnlyWouldWork)
        }
        // The failed open left no claim on the path.
        #expect(scratch.engine.openInstance(at: file) == nil)
        try FileManager.default.removeItem(at: file)
        let fresh = try await scratch.open(.file(file))
        await fresh.close()
    }
}
