// QA: exploratory probes. They only print what the engine does and never fail; they run only with
// QA_PROBE=<name> in the environment, so the suite is not slowed down. Findings that came out
// of them are pinned as real tests in the other QA*.swift files.
import Foundation
import Testing
@testable import DuckDBEngine

func qaProbe(_ name: String) -> Bool {
    let wanted = ProcessInfo.processInfo.environment["QA_PROBE"] ?? ""
    return wanted == "all" || wanted.split(separator: ",").contains(Substring(name))
}

func qaDescribe(_ outcome: RunOutcome) -> String {
    switch outcome.status {
    case .result(let handle): return "result rows=\(handle.rowCount) cols=\(handle.columns.map { "\($0.name):\($0.typeName)" }) complete=\(handle.isComplete)"
    case .rowsChanged(let n): return "rowsChanged \(n)"
    case .done: return "done"
    case .failed(let error): return "FAILED \(error.kind) \(error.message.prefix(300)) range=\(String(describing: error.range))"
    case .interrupted: return "interrupted"
    }
}
func qaDescribe(_ outcome: PreviewOutcome) -> String {
    switch outcome {
    case .result(let handle): return "result rows=\(handle.rowCount) complete=\(handle.isComplete)"
    case .paused(let elapsed): return "paused \(elapsed)"
    case .failed(let error): return "FAILED \(error.kind) \(error.message.prefix(200))"
    case .notPreviewable(let refusal): return "notPreviewable \(refusal)"
    case .interrupted: return "interrupted"
    }
}
func qaFirstRows(_ handle: ResultHandle, _ count: Int = 3) async -> String {
    do {
        let page = try await handle.page(offset: 0, count: count)
        return (0..<page.rowCount).map { row in page.row(row).map { ($0 ?? "NULL").prefix(60) }.joined(separator: " | ") }.joined(separator: " // ")
    } catch { return "PAGE ERROR \(error)" }
}

@Suite(.serialized) struct QAProbes {
    @Test(.enabled(if: qaProbe("engine1"))) func engine1() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        func run(_ sql: String) async {
            let outcome = await session.run(sql, onProgress: nil)
            var line = "RUN \(sql.prefix(120).replacingOccurrences(of: "\n", with: "\\n")) => \(qaDescribe(outcome))"
            if let handle = outcome.result { line += " :: " + (await qaFirstRows(handle)) }
            print(line)
        }
        func preview(_ sql: String) async {
            let outcome = await session.preview(sql, policy: .standard)
            var line = "PREVIEW \(sql.prefix(120)) => \(qaDescribe(outcome))"
            if case .result(let handle) = outcome { line += " :: " + (await qaFirstRows(handle)) }
            print(line)
        }
        await run("CREATE TABLE t(d DATE, x DECIMAL(10,2), l INT[], ts TIMESTAMP, h HUGEINT, u UUID)")
        await run("INSERT INTO t VALUES ('2024-01-01', 1.5, [1,2], '2024-01-01 10:00:00', 170141183460469231731687303715884105727, uuid()) RETURNING *")
        await run("UPDATE t SET x = 2 RETURNING d, x")
        await run("DELETE FROM t RETURNING *")
        await run("SELECT 42 AS rowid, range AS v FROM range(5)")
        await preview("SELECT 42 AS rowid, range AS v FROM range(5000)")
        await run("SELECT 1 AS a, 2 AS a, 3 AS A")
        await run("SELECT 1 AS \"\"")
        await run("SELECT 1 AS \"a\nb\", 2 AS \"q\"\"q\", 3 AS \"\(String(repeating: "x", count: 500))\"")
        await run("SELECT NULL")
        await run("SELECT NULL AS a, NULL AS b FROM range(3)")
        await run("SELECT * FROM range(0)")
        await run("SELECT 'a\0b' AS nul")
        await run("SELECT chr(0) AS nul, 'x' || chr(0) || 'y' AS mid")
        await run("SELECT '\\xFF\\xFE'::BLOB AS b, '\\xFF\\xFE'::BLOB::VARCHAR AS t")
        await run("SELECT decode('\\xC3\\x28'::BLOB)")
        await run("SELECT repeat('x', 10*1024*1024) AS big")
        await run("PIVOT (SELECT 1 AS a, 'x' AS b) ON b USING sum(a)")
        await run("SELECT * FROM (PIVOT (SELECT 1 AS a, 'x' AS b) ON b USING sum(a))")
        await run("WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM r WHERE i < 5) SELECT * FROM r")
        await run("SELECT $$dollar ; quoted$$ AS s; ")
        await run("SELECT 'semi ; colon' AS s")
        await run("\u{FEFF}SELECT 'bom' AS s")
        await run("SELECT\r\n\t1 AS crlf\r\n")
        await run("SELECT 'שלום' AS rtl, '🦆' AS duck")
        await run("SELECT 'unterminated")
        await run("SELECT 1 /* unterminated")
        await run("SELECT 1 -- trailing comment")
        await run("SELECT ?")
        await run("SELECT $1")
        await run("SELECT * FROM test_all_types()")
        await run("DESCRIBE SELECT 1")
        await run("SHOW DATABASES")
        await run("SHOW ALL TABLES")
        await run("SUMMARIZE SELECT * FROM range(10)")
        await run("VALUES (1, 'a'), (2, 'b')")
        await run("EXPLAIN SELECT 1")
        await run("EXPLAIN ANALYZE SELECT 1")
        await run("PRAGMA database_list")
        await run("CALL pragma_version()")
        await run("SET errors_as_json = false")
        await run("SELECT nope FROM t")
        await run("SELECT 1 +")
        await preview("SELECT nope FROM t")
        await run("RESET errors_as_json")
        await run("SELECT nope FROM t")
        await run("SET errors_as_json = true")
        await run("SET preserve_insertion_order = false")
        await run("SET threads = 8")
        let big = await session.run("SELECT range AS i FROM range(3000000) ORDER BY i DESC", onProgress: nil)
        if let handle = big.result {
            var bad = 0
            for offset in stride(from: 0, to: 3_000_000, by: 371_113) {
                let page = try await handle.page(offset: offset, count: 5)
                let expected = (0..<5).map { String(2_999_999 - offset - $0) }
                let got = (0..<page.rowCount).map { page.text(row: $0, column: 0) ?? "NULL" }
                if got != expected { bad += 1; print("ORDER MISMATCH at \(offset): got \(got) expected \(expected)") }
            }
            print("preserve_insertion_order=false: \(bad) bad pages")
        } else { print("big: \(qaDescribe(big))") }
        await run("SET preserve_insertion_order = true")
        await run("USE __duckdb_app_results")
        await run("SELECT current_database()")
        await run("USE memory")
        await run("SELECT count(*) FROM duckdb_tables() WHERE database_name = '__duckdb_app_results'")
        await run("DETACH __duckdb_app_results")
        await run("SELECT 1 AS after_detach")
        await instance.close()
    }

    @Test(.enabled(if: qaProbe("preview1"))) func preview1() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        func run(_ sql: String) async {
            let outcome = await session.run(sql, onProgress: nil)
            var line = "RUN \(sql.prefix(120)) => \(qaDescribe(outcome))"
            if let handle = outcome.result { line += " :: " + (await qaFirstRows(handle)) }
            print(line)
        }
        func preview(_ sql: String, policy: PreviewPolicy = .standard) async {
            let started = Date()
            let outcome = await session.preview(sql, policy: policy)
            var line = "PREVIEW \(sql.prefix(140)) => \(qaDescribe(outcome)) [\(String(format: "%.3f", Date().timeIntervalSince(started)))s]"
            if case .result(let handle) = outcome { line += " :: " + (await qaFirstRows(handle)) }
            print(line)
        }
        let out = scratch.file("out.csv").path
        await run("CREATE SEQUENCE s")
        await run("CREATE TABLE t AS SELECT range AS i FROM range(10)")
        await preview("SELECT nextval('s')")
        await preview("SELECT nextval /* c */ ('s')")
        await preview("SELECT nextval\n('s')")
        await preview("SELECT \"nextval\"('s')")
        await preview("SELECT main.nextval('s')")
        await preview("SELECT 's'.nextval()")
        await run("CREATE MACRO bump() AS nextval('s')")
        await preview("SELECT bump()")
        await run("CREATE VIEW v AS SELECT nextval('s') AS n")
        await preview("FROM v")
        await run("SELECT currval('s')")
        await preview("COPY (SELECT 1) TO '\(out)'")
        await preview("SELECT * FROM query('DROP TABLE t')")
        await preview("FROM query_table('t')")
        await preview("SELECT getenv('HOME')")
        await preview("SELECT * FROM duckdb_secrets()")
        await preview("SELECT setseed(0.5)")
        await preview("SELECT current_setting('home_directory')")
        await preview("FROM read_text('/etc/hosts')")
        await preview("SELECT * FROM pragma_database_size()")
        await preview("FROM checkpoint()")
        await preview("FROM force_checkpoint()")
        await preview("SELECT * FROM enable_logging()")
        await preview("FROM duckdb_logs")
        await preview("SELECT * FROM truncate_duckdb_logs()")
        await preview("FROM disable_logging()")
        await preview("SELECT * FROM pragma_enable_profiling()")
        await preview("FROM enable_profiling()")
        await preview("SELECT * FROM set_variable('x', 1)")
        await preview("SELECT set_config('threads', '1', false)")
        await preview("FROM load_extension('httpfs')")
        await preview("FROM install_extension('spatial')")
        await preview("SELECT * FROM 'ht' || 'tps://example.invalid/x.csv'")
        await preview("FROM read_csv('ht' || 'tps://example.invalid/x.csv')")
        await preview("FROM read_csv($$https://example.invalid/x.csv$$)")
        await preview("FROM read_csv(E'https://example.invalid/x.csv')")
        await preview("FROM read_csv(concat('https', '://example.invalid/x.csv'))")
        await preview("FROM read_csv(['https://example.invalid/x.csv'])")
        await preview("FROM read_csv('HTTPS://example.invalid/x.csv')")
        await preview("FROM read_csv(' https://example.invalid/x.csv')")
        await preview("FROM read_csv('file:///etc/hosts')")
        await run("SET VARIABLE u = 'https://example.invalid/x.csv'")
        await preview("FROM read_csv(getvariable('u'))")
        await run("CREATE VIEW remote AS FROM read_csv('https://example.invalid/x.csv')")
        await preview("FROM remote")
        await run("CREATE MACRO rm() AS TABLE FROM read_csv('https://example.invalid/y.csv')")
        await preview("FROM rm()")
        await preview("FROM range(1000000000000) SELECT sum(range)")
        await preview("SELECT count(*) FROM range(100000) a, range(100000) b")
        await preview("WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM r) SELECT count(*) FROM r")
        await preview("SELECT sleep_ms(3000)")
        await preview("SELECT * FROM generate_series(1, 1000000000000) ORDER BY 1 DESC")
        await preview("SELECT repeat('x', 100000000) FROM range(1000)")
        await preview("SELECT list(range) FROM range(100000000)")
        await run("SELECT currval('s')")
        print("out.csv exists: \(FileManager.default.fileExists(atPath: out))")
        await run("SELECT count(*) FROM t")
        await instance.close()
    }
}

// MARK: - what a process holds

#if canImport(Darwin)
import Darwin
#endif

struct QAResources: CustomStringConvertible {
    var descriptors = 0, threads = 0, footprintMB = 0.0
    static func now() -> QAResources {
        var out = QAResources()
        out.descriptors = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1
        #if canImport(Darwin)
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        if task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list {
            out.threads = Int(count)
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)), vm_size_t(Int(count) * MemoryLayout<thread_act_t>.stride))
        }
        var info = task_vm_info_data_t()
        var size = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &size) } }
        if result == KERN_SUCCESS { out.footprintMB = Double(info.phys_footprint) / 1_048_576 }
        #else
        // Linux: the threads are the entries of /proc/self/task, the memory is what is resident.
        out.threads = (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/task").count) ?? 0
        if let status = try? String(contentsOfFile: "/proc/self/status", encoding: .utf8),
           let line = status.split(separator: "\n").first(where: { $0.hasPrefix("VmRSS:") }),
           let kilobytes = Double(line.split(separator: " ").dropFirst().first ?? "") {
            out.footprintMB = kilobytes / 1024
        }
        #endif
        return out
    }
    var description: String { "fds=\(descriptors) threads=\(threads) footprint=\(String(format: "%.0f", footprintMB))MB" }
}

func qaDirectorySize(_ url: URL) -> (files: Int, bytes: Int) {
    var files = 0, bytes = 0
    if let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) {
        for case let file as URL in walker {
            if let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize { files += 1; bytes += size }
        }
    }
    return (files, bytes)
}

extension QAProbes {
    @Test(.enabled(if: qaProbe("engine2"))) func engine2() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.open()
        let session = try instance.newSession()
        func run(_ sql: String, show: Bool = true) async -> ResultHandle? {
            let started = Date()
            let outcome = await session.run(sql, onProgress: nil)
            var line = "RUN \(sql.prefix(100)) => \(qaDescribe(outcome).prefix(300)) [\(String(format: "%.3f", Date().timeIntervalSince(started)))s]"
            if show, let handle = outcome.result { line += " :: " + (await qaFirstRows(handle)).prefix(300) }
            print(line)
            return outcome.result
        }
        func timed<T>(_ what: String, _ body: () async throws -> T) async -> T? {
            let started = Date()
            do {
                let value = try await body()
                print("  \(what): ok [\(String(format: "%.3f", Date().timeIntervalSince(started)))s]")
                return value
            } catch {
                print("  \(what): THREW \(String(describing: error).prefix(300)) [\(String(format: "%.3f", Date().timeIntervalSince(started)))s]")
                return nil
            }
        }
        // Sequences in a query that is RUN.
        _ = await run("CREATE SEQUENCE s")
        _ = await run("SELECT nextval('s') AS n")
        _ = await run("SELECT nextval('s') AS n FROM range(3)")
        _ = await run("CREATE MACRO bump() AS nextval('s')")
        _ = await run("SELECT bump()")
        _ = await run("CREATE TABLE seq_t(id BIGINT DEFAULT nextval('s'), v INT)")
        _ = await run("INSERT INTO seq_t(v) VALUES (1) RETURNING *")
        // A column named rowid.
        if let handle = await run("SELECT 100 - range AS rowid, range AS v FROM range(10)") {
            if let sorted = await timed("sort by v desc", { try await handle.sorted(by: [SortKey(column: 1, ascending: false)]) }) {
                print("  sorted first rows: \(await qaFirstRows(sorted))")
            }
            if let sorted = await timed("sort by rowid asc", { try await handle.sorted(by: [SortKey(column: 0, ascending: true)]) }) {
                print("  sorted first rows: \(await qaFirstRows(sorted))")
            }
            _ = await timed("summary", { print("   ", try await handle.statistics.summary().map { "\($0.minimum ?? "-")..\($0.maximum ?? "-")" }) })
        }
        // Every type: paging, sorting by each column, statistics.
        if let handle = await run("SELECT * FROM test_all_types()", show: false) {
            for column in handle.columns.indices {
                do {
                    let sorted = try await handle.sorted(by: [SortKey(column: column, ascending: true)])
                    _ = try await sorted.page(offset: 0, count: 3)
                    sorted.dispose()
                } catch { print("  SORT FAILED on \(handle.columns[column].name) (\(handle.columns[column].typeName.prefix(40))): \(String(describing: error).prefix(200))") }
            }
            _ = await timed("all types summary", { try await handle.statistics.summary() })
            _ = await timed("all types histograms", { try await handle.statistics.histograms(binCount: 20) })
            _ = await timed("all types top values", { try await handle.statistics.topValues(limit: 5) })
        }
        for sql in ["SELECT 1.7976931348623157e308 AS d UNION ALL SELECT -1.7976931348623157e308", "SELECT 'infinity'::DATE AS d UNION ALL SELECT '2020-01-01'", "SELECT 'infinity'::TIMESTAMP AS d UNION ALL SELECT '2020-01-01'",
                    "SELECT 'nan'::DOUBLE AS d UNION ALL SELECT 1", "SELECT 170141183460469231731687303715884105727::HUGEINT AS h UNION ALL SELECT -5", "SELECT INTERVAL 1 DAY AS i UNION ALL SELECT INTERVAL 2 MONTH",
                    "SELECT TIME '10:00' AS t UNION ALL SELECT TIME '11:00'", "SELECT 1e-320::DOUBLE AS tiny UNION ALL SELECT 2e-320", "SELECT 1 AS \"a\"\"b\", 2 AS \"A\"\"B\""] {
            if let handle = await run(sql, show: false) {
                _ = await timed("summary", { try await handle.statistics.summary() })
                if let histograms = await timed("histograms", { try await handle.statistics.histograms(binCount: 10) }) { print("    bins: \(histograms.map { $0.bins.map(\.count) })") }
                _ = await timed("top", { try await handle.statistics.topValues(limit: 5) })
            }
        }
        // Wide and long.
        let wide = "SELECT " + (0..<2000).map { "range + \($0) AS c\($0)" }.joined(separator: ", ") + " FROM range(1000)"
        if let handle = await run(wide, show: false) {
            _ = await timed("2000 columns page 500", { try await handle.page(offset: 0, count: 500) })
            _ = await timed("2000 columns summary", { try await handle.statistics.summary() })
            _ = await timed("2000 columns histograms", { try await handle.statistics.histograms(binCount: 20) })
            _ = await timed("2000 columns top", { try await handle.statistics.topValues(limit: 5) })
            handle.dispose()
        }
        if let handle = await run("SELECT range AS i FROM range(100000000)", show: false) {
            print("  100M rows: bytes=\(handle.approximateByteSize) store=\(instance.resultStoreByteSize)")
            _ = await timed("page at 0", { try await handle.page(offset: 0, count: 500) })
            _ = await timed("page at 50M", { try await handle.page(offset: 50_000_000, count: 500) })
            _ = await timed("page at end", { try await handle.page(offset: 99_999_500, count: 500) })
            _ = await timed("page past end", { try await handle.page(offset: 100_000_000, count: 500) })
            _ = await timed("page negative", { try await handle.page(offset: -5, count: 10) })
            if let sorted = await timed("sort 100M desc", { try await handle.sorted(by: [SortKey(column: 0, ascending: false)]) }) {
                _ = await timed("sorted page at 50M", { print("   ", try await sorted.page(offset: 50_000_000, count: 2).text(row: 0, column: 0) ?? "") })
                sorted.dispose()
            }
            _ = await timed("summary 100M (sampled)", { try await handle.statistics.summary() })
            handle.dispose()
        }
        if let handle = await run("SELECT repeat('x', 10*1024*1024) AS big, range FROM range(3)", show: false) {
            _ = await timed("10MB cells page", { try await handle.page(offset: 0, count: 500) })
            _ = await timed("10MB cells summary", { try await handle.statistics.summary() })
            _ = await timed("10MB cells top", { try await handle.statistics.topValues(limit: 5) })
            handle.dispose()
        }
        // 5,000 tables.
        _ = await run("CREATE SCHEMA many")
        let started = Date()
        for chunk in stride(from: 0, to: 5000, by: 500) {
            for index in chunk..<(chunk + 500) { _ = await session.run("CREATE TABLE many.t\(index)(a INT, b VARCHAR, c DOUBLE)", onProgress: nil) }
        }
        print("  5000 tables created in \(String(format: "%.2f", Date().timeIntervalSince(started)))s")
        _ = await timed("catalog snapshot with 5000 tables", { try await instance.catalog.snapshot() })
        _ = await timed("completion 'FROM many.t4'", { await instance.completion.suggestions(for: "SELECT * FROM many.t4", cursor: 21, limit: 50) })
        await instance.close()
    }
}

extension QAProbes {
    /// QA-19. Each of these ends the process when the finding is open, so they run only by name:
    /// QA_PROBE=unowned-catalog (or -completion, -extensions) swift test --filter QAProbes/usingAPartOfAnInstanceThatIsGone
    @Test(.enabled(if: qaProbe("unowned-catalog") || qaProbe("unowned-completion") || qaProbe("unowned-extensions")))
    func usingAPartOfAnInstanceThatIsGone() async throws {
        let scratch = try Scratch()
        var instance: Instance? = try await scratch.open()
        let catalog = instance!.catalog, completion = instance!.completion, extensions = instance!.extensions
        weak var gone = instance
        await instance!.close()
        instance = nil
        print("instance released: \(gone == nil)")
        if qaProbe("unowned-catalog") { print("catalog: \(String(describing: try? await catalog.snapshot()))") }
        if qaProbe("unowned-completion") { print("completion: \(await completion.suggestions(for: "SELECT ", cursor: 7, limit: 5).count)") }
        if qaProbe("unowned-extensions") { print("extensions: \(String(describing: try? await extensions.list()))") }
        print("SURVIVED")
    }
}
