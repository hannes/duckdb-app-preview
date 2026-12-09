// `DuckDB --engine-check`: the app's executable, without a window, says which DuckDB engine is
// linked into it and runs one query through it. scripts/build-app.sh uses it to see that the
// bundle's engine is the version of the bundled command line client, and the release checks
// use it to see that the signed app can load an extension under the hardened runtime:
//
//   DuckDB --engine-check                                   version, one query, the built-in extensions,
//                                                           a full-text search (fts is one of them)
//   DuckDB --engine-check --extension-directory <dir> --load <name>
//                                                           also INSTALL and LOAD a core extension,
//                                                           into <dir> (never ~/.duckdb when given)
//
// Prints one line per step; exits 0 when every step worked, 1 otherwise.
import DuckDBEngine
import Foundation

enum EngineCheck {
    static let argument = "--engine-check"

    /// `DuckDB --engine-check --write-results <store directory> <store name>`: for the tests of
    /// the persistent result store. Opens a database in memory with that named store and runs
    /// queries into it for as long as it lives, printing "kept <n>" after each; the test kills
    /// it in the middle of one and looks at what the store holds afterwards.
    static func writeResults(directory: String, name: String) -> Never {
        Task.detached {
            do {
                let engine = try LocalEngine(configuration: .init(resultStoreDirectory: URL(fileURLWithPath: directory)))
                var options = InstanceOptions(resultStoreKey: .named(name))
                options.autoinstallExtensions = false
                options.extensionDirectory = URL(fileURLWithPath: directory).appendingPathComponent("extensions")
                let instance = try await engine.open(.memory, options: options)
                print("store: \(instance.resultStoreState)")
                let session = try instance.newSession()
                var count = 0
                while true {
                    let outcome = await session.run("SELECT \(count) AS n, i, md5(i::VARCHAR) AS h FROM range(400000) t(i)", onProgress: nil)
                    guard case .result = outcome.status else { print("failed: \(outcome.status)"); exit(1) }
                    count += 1
                    print("kept \(count)")
                    fflush(stdout)
                }
            } catch {
                print("failed: \(error)")
                exit(1)
            }
        }
        dispatchMain()
    }

    /// `DuckDB --engine-check --exit-while-busy <directory> <milliseconds>`: for the test of
    /// leaving the process while the engine works. Sessions capture their state and run
    /// statements without pause; after the given time the main thread calls exit(), as a quit
    /// or a relaunch for an update does. The process must end with status 0; 70 means it crashed.
    ///
    /// With `halt` the main thread calls `LocalEngine.haltForExit()` before exit(), as the
    /// app does on its way out. The time may be anything from 0: the exit then comes while
    /// the engine is still starting up (the database is being opened, the sessions made).
    static func exitWhileBusy(directory: String, milliseconds: Int, halt: Bool = false) -> Never {
        // A crash is what this check is for: it ends the process with status 70, quietly,
        // instead of leaving a crash report among the user's. (The test also starts it under a
        // name of its own.)
        // (Where it crashed goes to the standard error, for whoever looks into one: the frames of the thread that did.)
        for number in [SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGTRAP, SIGFPE] {
            signal(number) { _ in
                withUnsafeTemporaryAllocation(of: UnsafeMutableRawPointer?.self, capacity: 48) { frames in
                    backtrace_symbols_fd(frames.baseAddress, backtrace(frames.baseAddress, 48), 2)
                }
                _exit(70)
            }
        }
        // The engine is made here, on the main thread, as the app makes its own (WorkbenchCoordinator, on the main
        // actor). That is part of what makes an exit safe: the first database DuckDB makes in a process starts
        // the cryptography library it carries, which registers its own clean-up for exit() and then goes on
        // starting for some milliseconds. An exit from another thread in those milliseconds runs that clean-up
        // under the thread that is starting it (measured: 14 of 120 processes that made the engine on another
        // thread and left 8 to 17 ms after launch). The thread that leaves cannot be the one that is making the engine.
        let root = URL(fileURLWithPath: directory)
        let engine: LocalEngine
        do {
            engine = try LocalEngine(configuration: .init(resultStoreDirectory: root.appendingPathComponent("results")))
        } catch {
            print("failed: \(error)")
            exit(1)
        }
        Task.detached {
            do {
                var options = InstanceOptions()
                options.autoinstallExtensions = false
                options.extensionDirectory = root.appendingPathComponent("extensions")
                let instance = try await engine.open(.file(root.appendingPathComponent("busy.duckdb")), options: options)
                let syntax = engine.syntax
                for number in 0..<3 {
                    let session = try instance.newSession()
                    _ = await session.run("SET VARIABLE v\(number) = \(number)", onProgress: nil)
                    Task.detached { while true { _ = try? await session.captureState() } }
                    Task.detached { while true { _ = await session.run("SELECT count(*) FROM range(200000) t(i) WHERE i % 3 = \(number)", onProgress: nil) } }
                    Task.detached { while true { _ = syntax.context(in: "select a from t where ", at: 22); _ = syntax.format("select a from t") } }
                }
                print("busy")
                fflush(stdout)
            } catch {
                print("failed: \(error)")
                exit(1)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(milliseconds)) {
            if halt { LocalEngine.haltForExit() }
            exit(0)
        }
        dispatchMain()
    }

    /// `DuckDB --engine-check --halt-time <directory>`: how long `LocalEngine.haltForExit()` takes
    /// in a process with two engines at rest (the app has two: its own, and the one the
    /// documentation is searched on), each with a database open. Prints "halted in <n> ms".
    static func haltTime(directory: String) -> Never {
        Task.detached {
            do {
                let root = URL(fileURLWithPath: directory)
                var options = InstanceOptions()
                options.autoinstallExtensions = false
                options.extensionDirectory = root.appendingPathComponent("extensions")
                var kept: [Any] = []
                for name in ["one", "two"] {
                    let engine = try LocalEngine(configuration: .init(resultStoreDirectory: root.appendingPathComponent("results-\(name)")))
                    let instance = try await engine.open(.file(root.appendingPathComponent("\(name).duckdb")), options: options)
                    let session = try instance.newSession()
                    _ = await session.run("CREATE OR REPLACE TABLE t AS SELECT 42 AS answer", onProgress: nil)
                    _ = engine.syntax.format("select 1")
                    kept += [engine, instance, session]
                }
                let began = DispatchTime.now().uptimeNanoseconds
                LocalEngine.haltForExit()
                print("halted in \((DispatchTime.now().uptimeNanoseconds - began) / 1_000_000) ms")
                withExtendedLifetime(kept) { exit(0) }
            } catch {
                print("failed: \(error)")
                exit(1)
            }
        }
        dispatchMain()
    }

    static func run(_ arguments: [String]) -> Never {
        if arguments.count == 2, arguments[0] == "--halt-time" { haltTime(directory: arguments[1]) }
        if arguments.count == 3, arguments[0] == "--write-results" { writeResults(directory: arguments[1], name: arguments[2]) }
        if arguments.count == 3, arguments[0] == "--exit-while-busy" { exitWhileBusy(directory: arguments[1], milliseconds: Int(arguments[2]) ?? 300) }
        if arguments.count == 4, arguments[0] == "--exit-while-busy", arguments[3] == "halt" { exitWhileBusy(directory: arguments[1], milliseconds: Int(arguments[2]) ?? 300, halt: true) }
        var extensionDirectory: URL?
        var load: String?
        var index = 0
        while index < arguments.count {
            switch arguments[index] {
            case "--extension-directory" where index + 1 < arguments.count:
                extensionDirectory = URL(fileURLWithPath: arguments[index + 1]); index += 1
            case "--load" where index + 1 < arguments.count:
                load = arguments[index + 1]; index += 1
            default: break
            }
            index += 1
        }
        let done = DispatchSemaphore(value: 0)
        var failed = false
        Task.detached {
            do {
                let store = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("duckdb-engine-check-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: store) }
                let engine = try LocalEngine(configuration: .init(resultStoreDirectory: store))
                print("engine: DuckDB \(engine.libraryVersion)")
                var options = InstanceOptions()
                if let extensionDirectory {
                    options.extensionDirectory = extensionDirectory
                    options.settings["home_directory"] = extensionDirectory.path
                }
                let instance = try await engine.open(.memory, options: options)
                let session = try instance.newSession()
                func step(_ label: String, _ sql: String) async -> Bool {
                    let outcome = await session.run(sql, onProgress: nil)
                    switch outcome.status {
                    case .result(let result):
                        let text = (try? await result.page(offset: 0, count: 1))?.text(row: 0, column: 0) ?? "NULL"
                        print("\(label): \(text)")
                        return true
                    case .failed(let error):
                        print("\(label): FAILED: \(error.description.replacingOccurrences(of: "\n", with: " "))")
                        return false
                    case .interrupted:
                        print("\(label): interrupted")
                        return false
                    default:
                        print("\(label): ok")
                        return true
                    }
                }
                failed = await !step("query", "SELECT 'the answer is ' || 42") || failed
                failed = await !step("built in", "SELECT string_agg(extension_name, ' ' ORDER BY extension_name) FROM duckdb_extensions() WHERE install_mode = 'STATICALLY_LINKED'") || failed
                // Full-text search is linked in (scripts/build-fts.sh): an index and a ranked search, in memory.
                failed = await !step("fts table", "CREATE TABLE engine_check_docs AS SELECT * FROM (VALUES (1, 'reading csv files'), (2, 'window functions')) t(id, body)") || failed
                failed = await !step("fts index", "PRAGMA create_fts_index('engine_check_docs', 'id', 'body')") || failed
                failed = await !step("fts", "SELECT 'document ' || id || ' for \"read\"' FROM (SELECT id, fts_main_engine_check_docs.match_bm25(id, 'read') AS score FROM engine_check_docs) WHERE score IS NOT NULL ORDER BY score DESC") || failed
                if let load {
                    guard load.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { print("load: not an extension name"); exit(1) }
                    failed = await !step("install \(load)", "INSTALL \(load) FROM core") || failed
                    failed = await !step("load \(load)", "LOAD \(load)") || failed
                    failed = await !step("loaded", "SELECT extension_name || ' ' || extension_version || ' from ' || installed_from FROM duckdb_extensions() WHERE loaded AND extension_name = '\(load)'") || failed
                }
                await instance.close()
            } catch {
                print("engine: FAILED: \(error)")
                failed = true
            }
            done.signal()
        }
        done.wait()
        exit(failed ? 1 : 0)
    }
}
