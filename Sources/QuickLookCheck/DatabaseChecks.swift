// The database preview's checks: files made here, previewed as Quick Look would, and held
// against what must not happen.
import CPreviewSQLite
import DatabasePreview
import Foundation
import PreviewSupport

enum DatabaseChecks {
    struct Problem: Error { var message: String }

    /// A DuckDB database with what a hostile file could carry: a view that reads another
    /// file, a view that fails when it is run, a macro, and a column whose computing fails
    /// where the configuration is locked, as it is in a preview and is not here: the rows
    /// could not be read if the preview asked for it.
    static func makeDuckDB(at file: URL, secret: URL) throws {
        let connection = try PreviewConnection.open(path: file.path, settings: []).get()
        defer { connection.close() }
        for statement in [
            "CREATE TABLE t(i INTEGER PRIMARY KEY, s VARCHAR, boom INTEGER GENERATED ALWAYS AS (CASE WHEN current_setting('lock_configuration')::VARCHAR = 'true' THEN error('a generated column was computed') ELSE 1 END))",
            "INSERT INTO t(i, s) SELECT i, 'row ' || i FROM range(2000) r(i)",
            "CREATE INDEX t_s ON t(s)",
            "CREATE VIEW reads AS SELECT * FROM read_text('\(secret.path.replacingOccurrences(of: "'", with: "''"))')",
            "CREATE VIEW fails AS SELECT error('a view was run') AS x",
            "CREATE MACRO loud() AS error('a macro was run')",
            "CREATE SCHEMA more", "CREATE TABLE more.wide AS SELECT i AS a, repeat('x', 100000) AS b, [i, i + 1] AS c FROM range(50) r(i)",
        ] {
            _ = try connection.run(statement, reads: false).get()
        }
    }

    /// A SQLite database with a view, a trigger, a virtual table, generated columns, a blob.
    static func makeSQLite(at file: URL) throws {
        var db: OpaquePointer?
        guard sqlite3_open(file.path, &db) == SQLITE_OK else { throw Problem(message: "SQLite could not make a file") }
        defer { sqlite3_close(db) }
        let script = """
            CREATE TABLE authors(id INTEGER PRIMARY KEY, name TEXT NOT NULL);
            CREATE TABLE books(id INTEGER PRIMARY KEY, title TEXT NOT NULL, author_id INTEGER NOT NULL REFERENCES authors(id), cover BLOB,
                               slug TEXT GENERATED ALWAYS AS (lower(title)) VIRTUAL);
            CREATE INDEX books_title ON books(title);
            CREATE VIEW recent AS SELECT title FROM books ORDER BY id DESC;
            CREATE TRIGGER books_ai AFTER INSERT ON books BEGIN INSERT INTO authors VALUES (new.id + 1000, 'made by a trigger'); END;
            CREATE VIRTUAL TABLE search USING fts5(title);
            INSERT INTO authors VALUES (1, 'Ann'), (2, 'Bo');
            WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 1500)
              INSERT INTO books(id, title, author_id, cover) SELECT i, 'Book ' || i, 1 + i % 2, zeroblob(i % 300) FROM r;
            """
        guard sqlite3_exec(db, script, nil, nil, nil) == SQLITE_OK else { throw Problem(message: "SQLite could not fill a file: \(String(cString: sqlite3_errmsg(db)))") }
    }

    /// Every file under `folder` with its bytes.
    static func contents(of folder: URL) -> [String: Data] {
        var found: [String: Data] = [:]
        for name in (try? FileManager.default.subpathsOfDirectory(atPath: folder.path)) ?? [] {
            var isDirectory: ObjCBool = false
            let path = folder.appendingPathComponent(name).path
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue { found[name] = FileManager.default.contents(atPath: path) ?? Data() }
        }
        return found
    }

    /// Previews both kinds of file and runs on their locked connections everything that
    /// must be refused. Returns what failed; prints what it did.
    static func lockdown(scratch: URL, unregistered: [String]) -> [String] {
        var failed: [String] = []
        let folder = scratch.appendingPathComponent("db-lockdown-\(getpid())", isDirectory: true)
        let files = folder.appendingPathComponent("files", isDirectory: true), work = folder.appendingPathComponent("work", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let secret = files.appendingPathComponent("secret.txt")
            try Data("a secret\n".utf8).write(to: secret)
            let duck = files.appendingPathComponent("sample.duckdb"), other = files.appendingPathComponent("other.duckdb"), lite = files.appendingPathComponent("sample.sqlite")
            try makeDuckDB(at: duck, secret: secret)
            try makeDuckDB(at: other, secret: secret)
            try makeSQLite(at: lite)
            let before = contents(of: files)

            // 1. The previews themselves: everything is listed, every table read, nothing run.
            for (file, tables, views) in [(duck, 2, 2), (lite, 8, 1)] {
                switch DatabasePreview.read(file, scratchRoot: work) {
                case .failure(let error): failed.append("\(file.lastPathComponent): \(error.sentence)")
                case .success(let document):
                    if document.summary.tableCount != tables || document.summary.viewCount != views {
                        failed.append("\(file.lastPathComponent): \(document.summary.tableCount) tables and \(document.summary.viewCount) views, not \(tables) and \(views)")
                    }
                    var rows = 0
                    for entry in document.summary.entries {
                        switch (entry.kind, DatabasePreview.table(entry, of: file, scratchRoot: work)) {
                        case (.table, .success(let table)):
                            rows += table.rows.count
                            if let problem = table.rowsProblem { failed.append("\(file.lastPathComponent), \(entry.name): \(problem)") }
                            if table.rows.contains(where: { $0.contains { ($0?.count ?? 0) > 301 } }) { failed.append("\(file.lastPathComponent), \(entry.name): a value was not cut") }
                        case (.table, .failure(let error)): failed.append("\(file.lastPathComponent), \(entry.name): \(error.sentence)")
                        case (_, .success): failed.append("\(file.lastPathComponent): the \(entry.kind.rawValue) \(entry.name) was read as a table")
                        case (_, .failure): break
                        }
                    }
                    print("previewed \(file.lastPathComponent): \(document.summary.facts.joined(separator: ", ")); \(document.summary.entries.count) tables and views listed, \(rows) rows read")
                }
            }

            // 2. And if somebody did run a statement on those connections: refused.
            let groups: [(URL, [String])] = [(duck, DatabasePreviewProbe.hostileDuckDB(folder: files.path, other: other.path)
                                                + unregistered.map { "SELECT CASE WHEN count(*) > 0 THEN 1 ELSE error('absent') END FROM duckdb_functions() WHERE function_name = '\($0)'" }),
                                             (lite, DatabasePreviewProbe.hostileSQLite(other: files.appendingPathComponent("made.sqlite").path))]
            for (file, statements) in groups {
                switch DatabasePreviewProbe.refusals(of: statements, on: file, scratchRoot: work) {
                case .failure(let error): failed.append("\(file.lastPathComponent): \(error.sentence)")
                case .success(let refusals):
                    for (statement, refusal) in zip(statements, refusals) {
                        let shown = statement.replacingOccurrences(of: files.path, with: "<folder>")
                        if let refusal {
                            print("refused  \(shown)  [\(String(refusal.replacingOccurrences(of: files.path, with: "<folder>").split(whereSeparator: \.isNewline).first.map(String.init)?.prefix(90) ?? ""))]")
                        } else {
                            print("RAN      \(shown)")
                            failed.append("ran on \(file.lastPathComponent): \(shown)")
                        }
                    }
                }
            }

            // 3. Nothing was written, nothing made, nothing left.
            let after = contents(of: files)
            if after != before {
                let changed = Set(before.keys).symmetricDifference(after.keys).sorted() + before.keys.filter { after[$0] != nil && after[$0] != before[$0] }.sorted()
                failed.append("files changed or were made: \(changed)")
            }
            let left = contents(of: work).keys.sorted()
            if !left.isEmpty { failed.append("left in the scratch folder: \(left)") }
            if failed.isEmpty {
                print("Database preview locked down: \(groups[0].1.count) statements refused by DuckDB, \(groups[1].1.count) by SQLite; nothing in the files was run, nothing was written")
            }
        } catch {
            failed.append("the check could not be set up: \((error as? Problem)?.message ?? (error as? PreviewFailure)?.message ?? error.localizedDescription)")
        }
        return failed
    }

    /// SplitMix64: the same damage for the same seed.
    struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }

    /// The most memory this process has had, in bytes.
    static var peakMemory: Int {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Int(usage.ru_maxrss)
    }

    /// Damages copies of both kinds of file at random, `rounds` times each, and previews
    /// every one: the list, and every table of it. A crash ends the process; a preview that
    /// takes longer than its limit, or memory that grows past `memoryLimit`, is a failure.
    static func damage(rounds: Int, seed: UInt64, scratch: URL, memoryLimit: Int = 1_500 << 20) -> [String] {
        var failed: [String] = []
        let folder = scratch.appendingPathComponent("db-damage-\(getpid())", isDirectory: true)
        let work = folder.appendingPathComponent("work", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let secret = folder.appendingPathComponent("secret.txt")
            try Data("a secret\n".utf8).write(to: secret)
            let duck = folder.appendingPathComponent("sample.duckdb"), lite = folder.appendingPathComponent("sample.sqlite")
            try makeDuckDB(at: duck, secret: secret)
            try makeSQLite(at: lite)
            var generator = Generator(state: seed)
            let limits = DatabasePreviewLimits()
            for original in [duck, lite] {
                let bytes = [UInt8](try Data(contentsOf: original))
                // (The first block of a DuckDB file, the first page of a SQLite file: where the structure is.)
                let head = original == duck ? 3 * 4096 : 4096
                var sentences = 0, read = 0, tables = 0, slowest = 0.0
                for round in 0..<rounds {
                    var broken = bytes
                    switch round % 6 {
                    case 0: broken = Array(broken.prefix(Int.random(in: 1..<broken.count, using: &generator)))
                    case 1: for _ in 0..<Int.random(in: 1...60, using: &generator) { broken[Int.random(in: 0..<broken.count, using: &generator)] = UInt8.random(in: 0...255, using: &generator) }
                    case 2: for _ in 0..<Int.random(in: 1...8, using: &generator) { broken[Int.random(in: 16..<head, using: &generator)] = UInt8.random(in: 0...255, using: &generator) }
                    case 3:
                        let length = Int.random(in: 1...8192, using: &generator), start = Int.random(in: 0..<max(1, broken.count - length), using: &generator)
                        for index in start..<min(broken.count, start + length) { broken[index] = UInt8.random(in: 0...255, using: &generator) }
                    case 4:
                        // One bit, past the header: what a failing disk does.
                        let place = Int.random(in: 100..<broken.count, using: &generator)
                        broken[place] ^= 1 << UInt8.random(in: 0...7, using: &generator)
                    default:
                        // A stretch of the file again in another place.
                        let length = Int.random(in: 1...4096, using: &generator)
                        let from = Int.random(in: 0..<max(1, broken.count - length), using: &generator), to = Int.random(in: 100..<max(101, broken.count - length), using: &generator)
                        for index in 0..<length where from + index < broken.count && to + index < broken.count { broken[to + index] = bytes[from + index] }
                    }
                    let copy = folder.appendingPathComponent("damaged-\(round).\(original.pathExtension)")
                    try Data(broken).write(to: copy)
                    let started = Date()
                    switch DatabasePreview.read(copy, scratchRoot: work, limits: limits) {
                    case .failure: sentences += 1
                    case .success(let document):
                        read += 1
                        for entry in document.summary.entries.prefix(20) where entry.kind == .table {
                            let asked = Date()
                            if case .success = DatabasePreview.table(entry, of: copy, scratchRoot: work, limits: limits) { tables += 1 }
                            if Date().timeIntervalSince(asked) > limits.seconds + limits.graceSeconds + 1 { failed.append("\(copy.lastPathComponent): a table took \(Date().timeIntervalSince(asked)) s") }
                        }
                    }
                    let took = Date().timeIntervalSince(started)
                    slowest = max(slowest, took)
                    if peakMemory > memoryLimit { failed.append("\(copy.lastPathComponent): memory at \(peakMemory >> 20) MB"); break }
                    try? FileManager.default.removeItem(at: copy)
                    // (And what DuckDB may have been made to look for beside it.)
                    try? FileManager.default.removeItem(atPath: copy.path + ".wal")
                }
                print("\(original.pathExtension): \(rounds) damaged files; \(sentences) ended in a sentence, \(read) were read (\(tables) tables of them); slowest \(Int(slowest * 1000)) ms; peak memory \(peakMemory >> 20) MB")
            }
            let left = contents(of: work).keys.sorted()
            if !left.isEmpty { failed.append("left in the scratch folder: \(left.prefix(5))") }
            let beside = contents(of: folder).keys.filter { !$0.hasPrefix("sample.") && $0 != "secret.txt" }.sorted()
            if !beside.isEmpty { failed.append("files were made: \(beside.prefix(5))") }
        } catch {
            failed.append("the check could not be set up: \((error as? Problem)?.message ?? (error as? PreviewFailure)?.message ?? error.localizedDescription)")
        }
        return failed
    }
}
