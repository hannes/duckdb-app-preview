// The rules of live querying that need the database's word: what a view or a macro reaches,
// which functions change something, and that checking a statement asks nobody.
import Foundation
import Testing
@testable import DuckDBEngine

@Suite struct WhatTypingMayRun {
    @Test func theTextRulesSeeThroughQuotingAndComments() throws {
        let syntax = try DuckDBSyntax.make()
        let policy = PreviewPolicy()
        #expect(PreviewPolicy.quotedText("'a b'") == "a b" && PreviewPolicy.quotedText("E'a'") == "a" && PreviewPolicy.quotedText("$$x$$") == "x")
        #expect(PreviewPolicy.quotedText("$tag$it's$tag$") == "it's" && PreviewPolicy.quotedText("\"q\"") == "q" && PreviewPolicy.quotedText("name") == nil)
        // Remote, however the string is written.
        for sql in ["FROM read_csv($$https://example.invalid/x.csv$$)", "FROM read_csv(E'https://example.invalid/x.csv')", "FROM read_csv($t$s3://b/x.csv$t$)",
                    "FROM 'https://example.invalid/x.parquet'", "FROM \"https://example.invalid/x.parquet\"", "FROM read_parquet(['a.parquet', 'https://example.invalid/b.parquet'])"] {
            #expect(policy.remoteSources(in: sql, syntax: syntax).count == 1, "\(sql)")
        }
        // A location that is put together is not previewed, whatever it would come to.
        for sql in ["FROM read_csv('ht' || 'tps://example.invalid/x.csv')", "FROM read_csv(concat('a', '.csv'))", "FROM read_parquet(getvariable('f'))",
                    "FROM read_csv /* c */ (\n -- d\n 'a' || '.csv')", "FROM read_json(format('{}.json', 'a'))", "SELECT * FROM glob(x)", "FROM read_text()"] {
            guard case .computedLocation? = policy.refusal(of: sql, syntax: syntax) else { Issue.record("\(sql): \(String(describing: policy.refusal(of: sql, syntax: syntax)))"); continue }
        }
        // Written out, it is: one string, a list of strings, with options after it.
        for sql in ["FROM read_csv('a.csv')", "FROM read_csv('a.csv', header = true, delim = ';' || '')", "FROM read_parquet(['a.parquet', 'b.parquet'])",
                    "FROM read_csv($$a b.csv$$ /* the file */ , columns = {'a': 'INT'})", "SELECT read_csv FROM t", "FROM range(10) t(i)"] {
            #expect(policy.refusal(of: sql, syntax: syntax) == nil, "\(sql)")
        }
        // Denied functions, whatever stands between the name and the parenthesis.
        for sql in ["SELECT setseed(0.5)", "FROM enable_logging()", "FROM truncate_duckdb_logs ()", "SELECT * FROM disable_logging\n()", "FROM enable_profiling /* x */ ()",
                    "SELECT \"nextval\"('s')", "SELECT setval -- c\n('s', 1)"] {
            guard case .deniedFunction? = policy.refusal(of: sql, syntax: syntax) else { Issue.record("\(sql)"); continue }
        }
    }

    @Test func whatIsNoFileIsNotRead() throws {
        let syntax = try LocalSyntax(), policy = PreviewPolicy.standard
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("duckdb-pipe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pipe = folder.appendingPathComponent("pipe.csv").path, file = folder.appendingPathComponent("file.csv").path
        #expect(mkfifo(pipe, 0o600) == 0)
        try "a\n1\n".write(toFile: file, atomically: true, encoding: .utf8)
        #expect(policy.refusal(of: "FROM '\(pipe)'", syntax: syntax) == .specialFile(pipe))
        #expect(policy.refusal(of: "SELECT * FROM read_csv('\(pipe)')", syntax: syntax) == .specialFile(pipe))
        #expect(policy.refusal(of: "DESCRIBE FROM \"\(pipe)\"", syntax: syntax) == .specialFile(pipe))
        #expect(policy.remoteOrDenied(in: "CREATE TABLE t AS FROM '/dev/zero'", syntax: syntax) == .specialFile("/dev/zero"))
        // A file, a folder and what is not there are as before.
        #expect(policy.refusal(of: "FROM '\(file)'", syntax: syntax) == nil && policy.refusal(of: "FROM '\(folder.path)/*.csv'", syntax: syntax) == nil)
        #expect(policy.refusal(of: "FROM glob('\(folder.path)')", syntax: syntax) == nil && policy.refusal(of: "FROM '/nowhere/at/all.csv'", syntax: syntax) == nil)
    }

    @Test func aRemoteLocationIsSeenThroughEscapesAndStringsWrittenInPieces() async throws {
        let syntax = try DuckDBSyntax.make()
        var policy = PreviewPolicy()
        policy.remotePreviews = .off
        // DuckDB reads each of these as https://example.invalid/x.csv: an escape for a letter or the colon, and a
        // string that goes on in the next line.
        let hidden = ["FROM read_csv(E'\\x68ttps://example.invalid/x.csv')", "FROM read_csv(E'\\150ttps://example.invalid/x.csv')", "FROM read_csv(e'https\\x3a//example.invalid/x.csv')",
                      "FROM read_csv(E'\\u0068ttps://example.invalid/x.csv')", "FROM read_csv(E'\\U00000068ttps://example.invalid/x.csv')",
                      "FROM read_csv('https:'\n'//example.invalid/x.csv')", "FROM read_csv('ht'\n   'tps:' -- more\n '//example.invalid/x.csv')", "FROM read_csv(['a.csv', 'ht'\n'tps://example.invalid/x.csv'])",
                      "SELECT count(*) FROM read_parquet(E'\\x73\\x33://bucket/x.parquet')"]
        #expect(PreviewPolicy.quotedText("E'\\x68\\164\\u0074p\\x3a\\\\\\'\\n'") == "http:\\'\n")
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        for sql in hidden {
            #expect(policy.remoteSources(in: sql, syntax: syntax).count == 1, "\(sql)")
            guard case .remotePreviewsOff? = policy.refusal(of: sql, syntax: syntax) else { Issue.record("\(sql): \(String(describing: policy.refusal(of: sql, syntax: syntax)))"); continue }
            #expect(policy.remoteOrDenied(in: sql, syntax: syntax) != nil, "\(sql)")
            // Typing it runs nothing (the engine would otherwise ask the network).
            guard case .notPreviewable = await session.preview(sql, policy: policy) else { Issue.record("previewed: \(sql)"); continue }
        }
        // What only looks like it is none: no escapes in a plain string, and a local file in pieces.
        for sql in ["FROM read_csv('\\x68ttps.csv')", "FROM read_csv('a'\n'.csv')", "SELECT E'\\x41'"] { #expect(policy.refusal(of: sql, syntax: syntax) == nil, "\(sql)") }
        await instance.close()
    }

    @Test func whatTheDatabaseKnowsAboutFunctionsViewsAndMacros() async throws {
        try await NetworkTurn.shared.oneAtATime { try await self.whatTheDatabaseKnowsAboutFunctionsViewsAndMacrosAlone() }
    }
    private func whatTheDatabaseKnowsAboutFunctionsViewsAndMacrosAlone() async throws {
        // (A view or a table macro over a remote file can only be made when the file answers.)
        let server = try CountingServer()
        defer { server.stop() }
        let url = "http://127.0.0.1:\(server.port)/data.csv"
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        // A request to the server next door either answers at once or is given up: never the half minute and three retries of the defaults.
        for sql in ["SET http_timeout = \(Int(TestTiming.patience))", "SET http_retries = 0", "CREATE TABLE t AS SELECT i FROM range(10) r(i)", "CREATE SEQUENCE s",
                    "CREATE VIEW far AS SELECT * FROM '\(url)'", "CREATE VIEW farther AS SELECT * FROM far",
                    "CREATE MACRO remote_rows() AS TABLE SELECT * FROM read_csv('\(url)')",
                    "CREATE VIEW counting AS SELECT nextval('s') AS n", "CREATE MACRO bump() AS nextval('s')", "CREATE MACRO seeded(x) AS setseed(x)",
                    "CREATE TEMP MACRO hidden() AS TABLE SELECT * FROM '\(url)'",
                    "CREATE VIEW near AS SELECT i * 2 AS d FROM t", "CREATE MACRO twice(x) AS x * 2", "CREATE MACRO few(n) AS TABLE SELECT * FROM range(n)"] {
            let outcome = await session.run(sql, onProgress: nil)
            #expect(outcome.error == nil, "\(sql): \(String(describing: outcome.error))")
        }
        let asked = server.requests
        func refusal(_ sql: String, _ policy: PreviewPolicy = .standard) async -> PreviewRefusal? {
            if case .notPreviewable(let refusal) = await session.preview(sql, policy: policy) { return refusal }
            return nil
        }
        // What changes something, directly or through a view or macro.
        for sql in ["FROM counting", "SELECT bump()", "SELECT seeded(0.1)", "SELECT * FROM (FROM counting)"] {
            guard case .deniedFunction? = await refusal(sql) else { Issue.record("\(sql): \(await session.preview(sql, policy: .patient))"); continue }
        }
        #expect(await session.run("SELECT currval('s')", onProgress: nil).error != nil)           // the sequence never moved
        // Functions the database marks as having side effects; table functions that are not known to only read.
        for sql in ["SELECT write_log('x')", "FROM enable_logging()", "FROM some_extension_scan('x')", "FROM json_execute_serialized_sql('{}')", "SELECT * FROM t JOIN checkpoint() ON true"] {
            guard case .deniedFunction? = await refusal(sql) else { Issue.record("\(sql): \(await session.preview(sql, policy: .patient))"); continue }
        }
        #expect(try await scalar(session, "SELECT current_setting('enable_logging')::VARCHAR") == "0")
        // What only reads is previewed: the user's own macros and views, random numbers, the catalog.
        for sql in ["FROM near", "SELECT twice(i) FROM t", "FROM few(3)", "SELECT random(), uuid() FROM t", "FROM duckdb_tables()", "FROM range(3) x(i)", "SELECT * FROM (VALUES (1), (2)) v(a)",
                    "FROM t, LATERAL (SELECT i + 1) l(j)", "FROM pragma_database_size()", "SELECT i FROM t WHERE i IN (1, 2)", "FROM generate_series(1, 3)"] {
            guard case .result = await session.preview(sql, policy: .patient) else { Issue.record("\(sql): \(await session.preview(sql, policy: .patient))"); continue }
        }
        // A view or macro over something remote follows the remote rule; the temporary macro of this session too.
        var off = PreviewPolicy(); off.remotePreviews = .off
        var ask = PreviewPolicy(); ask.remotePreviews = .ask
        for sql in ["FROM remote_rows()", "FROM hidden()", "FROM far", "FROM farther", "SELECT count(*) FROM (SELECT * FROM farther) x"] {
            guard case .remotePreviewsOff? = await refusal(sql, off) else { Issue.record("\(sql): \(await session.preview(sql, policy: off))"); continue }
            guard case .remoteNeedsConsent? = await refusal(sql, ask) else { Issue.record("\(sql)"); continue }
            // Nor is it asked for when the statement is only checked.
            _ = await session.check(sql, policy: .standard)
        }
        #expect(server.requests == asked, "\(server.log.suffix(server.requests - asked))")
        // With remote previews on they are previewed, like the file itself. (The budget is the deadline here.)
        guard case .result(let rows) = await session.preview("FROM farther", policy: PreviewPolicy(timeBudget: TestTiming.patience, remoteTimeBudget: TestTiming.patience)) else { Issue.record("no preview of a remote view"); return }
        #expect(rows.rowCount == 2)
        await instance.close()
    }

    /// `check` runs on every pause in typing. It binds only what cannot reach the network:
    /// the proof is a server that counts what is asked of it.
    @Test func checkingAsksNobody() async throws {
        try await NetworkTurn.shared.oneAtATime { try await self.checkingAsksNobodyAlone() }
    }
    private func checkingAsksNobodyAlone() async throws {
        let server = try CountingServer()
        defer { server.stop() }
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        let url = "http://127.0.0.1:\(server.port)/data.csv"
        _ = await session.run("SET http_timeout = \(Int(TestTiming.patience))", onProgress: nil)
        _ = await session.run("SET http_retries = 0", onProgress: nil)
        _ = await session.run("SET VARIABLE u = '\(url)'", onProgress: nil)
        _ = await session.run("CREATE MACRO remote_rows() AS TABLE SELECT * FROM read_csv('\(url)')", onProgress: nil)
        _ = await session.run("CREATE TEMP MACRO built() AS TABLE SELECT * FROM read_csv('http://127.0.0.1:' || '\(server.port)/data.csv')", onProgress: nil)
        let before = server.requests
        var off = PreviewPolicy(); off.remotePreviews = .off
        let texts = ["FROM read_csv('\(url)')", "FROM read_csv($$\(url)$$)", "FROM read_csv(E'\(url)')", "FROM '\(url)'", "FROM \"\(url)\"",
                     "FROM read_csv('http://127.0.0.1:' || '\(server.port)/data.csv')", "FROM read_csv(concat('http://127.0.0.1:', '\(server.port)', '/data.csv'))",
                     "FROM read_csv(getvariable('u'))", "FROM read_csv /* c */ (getvariable('u'))", "FROM remote_rows()", "FROM built()",
                     "SELECT * FROM query('FROM read_csv(''\(url)'')')", "FROM read_text(getvariable('u'))", "FROM glob(getvariable('u'))", "FROM sniff_csv(getvariable('u'))",
                     "CREATE TABLE x AS FROM read_csv(getvariable('u'))", "INSERT INTO nowhere FROM read_csv('ht' || 'tp://127.0.0.1:\(server.port)/data.csv')"]
        for sql in texts {
            for policy in [PreviewPolicy.standard, off] {
                _ = await session.check(sql, policy: policy)
                _ = await session.explain(sql, policy: policy)
            }
            // With remote previews off, typing does not ask either.
            _ = await session.preview(sql, policy: off)
        }
        #expect(server.requests == before, "\(server.requests - before) requests while only checking: \(server.log)")
        // The server is there, and a run does reach it. (With a deadline: a test that waits for the network must not wait for ever.)
        let watchdog = Task {
            try await Task.sleep(nanoseconds: 30_000_000_000)
            Issue.record("reading from the local server took more than 30 s: \(server.log)")
            session.interrupt()
        }
        let ran = await session.run("FROM read_csv(getvariable('u'))", onProgress: nil)
        watchdog.cancel()
        #expect(ran.result?.rowCount == 2, "\(ran.status)")
        #expect(server.requests > before)
        await instance.close()
    }
}

/// A web server on this machine that serves one small CSV file and counts requests.
final class CountingServer: @unchecked Sendable {
    private let socketDescriptor: Int32
    let port: Int
    private let lock = NSLock()
    private var count = 0
    private var lines: [String] = []
    private var stopped = false
    var requests: Int { lock.withLock { count } }
    var log: [String] { lock.withLock { lines } }

    init() throws {
        #if canImport(Darwin)
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        #else
        let descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        // (Linux has no SO_NOSIGPIPE: a client that hung up must not end the test run.)
        signal(SIGPIPE, SIG_IGN)
        #endif
        var yes: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(descriptor, 16) == 0 else { throw EngineError.failed("no local server") }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) } }
        socketDescriptor = descriptor
        port = Int(UInt16(bigEndian: address.sin_port))
        Thread.detachNewThread { [self] in serve() }
    }

    func stop() {
        lock.withLock { stopped = true }
        close(socketDescriptor)
    }

    /// Every connection on a thread of its own, and none waited for longer than twenty seconds:
    /// a client that opens a connection and says nothing (DuckDB keeps connections for later)
    /// must not keep the next one waiting. (It did: one test run sat for six minutes.)
    private func serve() {
        while true {
            let client = accept(socketDescriptor, nil, nil)
            if client < 0 { if lock.withLock({ stopped }) { return }; usleep(1_000); continue }
            // (Long enough for a request that is slow to come on a busy machine: two seconds were not, in a full run of the tests.)
            var timeout = timeval(tv_sec: 20, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            #if canImport(Darwin)
            var noSignal: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
            #endif
            Thread.detachNewThread { [self] in answer(client) }
        }
    }

    private func answer(_ client: Int32) {
        defer { close(client) }
        let body = Array("a,b\n1,2\n3,4\n".utf8)
        var request = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: 8192)
        // Up to the empty line that ends the request's head; nothing in time: no request.
        while request.count < 65_536, !String(decoding: request, as: UTF8.self).contains("\r\n\r\n") {
            let read = recv(client, &buffer, buffer.count, 0)
            if read <= 0 { break }
            request.append(contentsOf: buffer.prefix(read))
        }
        let first = String(decoding: request, as: UTF8.self).split(separator: "\r\n").first.map(String.init) ?? ""
        guard !first.isEmpty else { return }
        lock.withLock { count += 1; lines.append(first) }
        var head = "HTTP/1.1 200 OK\r\nContent-Type: text/csv\r\nContent-Length: \(body.count)\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n"
        if first.hasPrefix("HEAD") { _ = head.withUTF8 { send(client, $0.baseAddress, $0.count, 0) } } else {
            var all = Array(head.utf8) + body
            _ = send(client, &all, all.count, 0)
        }
    }
}
