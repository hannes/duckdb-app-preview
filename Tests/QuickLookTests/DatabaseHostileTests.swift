// Database files made to be hostile, read the way the Quick Look preview reads them: what a schema can say that
// the reader's own statements then meet (a collation or a function that is not there, expressions in indexes, checks
// and generated columns, names of SQLite's own tables, statistics that lie, statements nested deep), and a schema made
// to take long. Each ends in rows or in a sentence, in time.
import CPreviewSQLite
import Foundation
import PreviewSupport
import Testing
@testable import DatabasePreview

@Suite(.serialized) struct HostileSQLiteFileTests {
    /// Expressions the schema holds are not computed by reading: a check, an index on an expression, an index on a
    /// part of the table, a generated column that is not stored. With functions outside the reader's short list
    /// (which a statement of the reader's own could not call), and with one that would take a gigabyte.
    @Test func expressionsInTheSchemaAreNotComputed() throws {
        let files = try Databases()
        let file = try files.sqlite("expressions.sqlite", """
            CREATE TABLE t(a TEXT, b INTEGER CHECK (length(printf('%s', b)) > 0 AND abs(b) >= 0),
                           huge TEXT GENERATED ALWAYS AS (hex(zeroblob(900000000))) VIRTUAL,
                           said TEXT GENERATED ALWAYS AS (printf('%s!', a)) VIRTUAL,
                           kept TEXT GENERATED ALWAYS AS (upper(a)) STORED);
            CREATE INDEX t_expression ON t(printf('%s', a), abs(b));
            CREATE INDEX t_part ON t(a) WHERE printf('%s', a) <> 'x' AND b IS NOT NULL;
            CREATE UNIQUE INDEX t_all ON t(a, b, kept);
            INSERT INTO t(a, b) VALUES ('duck', 1), ('teal', 2);
            """)
        let started = Date()
        let document = try files.read(file).get()
        let table = try #require(document.table)
        #expect(table.rows == [["duck", "1", "DUCK"], ["teal", "2", "TEAL"]] && table.rowsProblem == nil, "\(table.rowsProblem ?? "")")
        #expect(table.columns.map(\.name) == ["a", "b", "huge", "said", "kept"] && table.shown == [0, 1, 4])
        #expect(document.summary.entries[0].rows == 2 && Date().timeIntervalSince(started) < 2)
    }

    /// A function the schema names that this SQLite does not have: the table whose statement names it cannot be
    /// read (SQLite does not take its definition), the others can, and an index that names it is passed over.
    @Test func aFunctionThatIsNotThere() throws {
        let files = try Databases()
        let file = try files.sqlite("functions.sqlite", """
            CREATE TABLE plain(a TEXT, b INTEGER);
            CREATE INDEX plain_expression ON plain(upper(a));
            CREATE INDEX plain_part ON plain(b) WHERE upper(a) <> 'X';
            INSERT INTO plain VALUES ('duck', 1);
            CREATE TABLE checked(a TEXT CHECK (upper(a) <> ''), g TEXT GENERATED ALWAYS AS (upper(a)) VIRTUAL);
            INSERT INTO checked(a) VALUES ('teal');
            UPDATE sqlite_master SET sql = replace(sql, 'upper', 'soundslike');
            """)
        let document = try files.read(file).get()
        #expect(Set(document.summary.entries.map(\.name)) == ["plain", "checked"])
        let plain = try files.table("plain", in: document, of: file)
        #expect(plain.rows == [["duck", "1"]] && plain.rowsProblem == nil, "\(plain.rowsProblem ?? "")")
        let checked = try #require(document.summary.entries.first { $0.name == "checked" })
        switch DatabasePreview.table(checked, of: file, scratchRoot: files.scratch) {
        case .success(let table): #expect(table.rows == [["teal"]] || table.rowsProblem != nil)
        case .failure(let error): #expect(error.sentence.hasPrefix("This SQLite database cannot be read."))
        }
    }

    /// SQLite's statistics tables with content made to mislead, and the wrong shape altogether.
    @Test func statisticsThatLie() throws {
        let files = try Databases()
        let file = try files.sqlite("statistics.sqlite", """
            CREATE TABLE t(a INTEGER, b TEXT); CREATE INDEX t_a ON t(a); CREATE INDEX t_b ON t(b);
            WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 500) INSERT INTO t SELECT i, 'row ' || i FROM r;
            ANALYZE;
            UPDATE sqlite_stat1 SET stat = '99999999999999999999 -5 0 x' WHERE idx = 't_a';
            UPDATE sqlite_stat1 SET stat = '0' WHERE idx = 't_b';
            INSERT INTO sqlite_stat1 VALUES ('t', NULL, '-1'), ('no_such', 'no_such', '1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 unordered sz=0 noskipscan'), (NULL, NULL, NULL), ('t', 't_a', x'00ff');
            """)
        let document = try files.read(file).get()
        #expect(document.summary.entries.map(\.name) == ["t"] && document.summary.entries[0].rows == 500)
        #expect(document.table?.rows.count == 100 && document.table?.rows.first == ["1", "row 1"])
        // (The statistics table as something else: a table of other columns.)
        let other = try files.sqlite("statistics-shape.sqlite", """
            CREATE TABLE t(a INTEGER); INSERT INTO t VALUES (7);
            CREATE TABLE stat_seed(x);
            UPDATE sqlite_master SET name = 'sqlite_stat1', tbl_name = 'sqlite_stat1', sql = 'CREATE TABLE sqlite_stat1(x)' WHERE name = 'stat_seed';
            """)
        let shaped = try files.read(other).get()
        #expect(shaped.summary.entries.map(\.name) == ["t"] && shaped.table?.rows == [["7"]])
    }

    /// Statements nested as deep as they can be written, and one of a megabyte.
    @Test func deepAndLongStatementsInTheSchema() throws {
        let files = try Databases()
        let depth = 900
        let nested = String(repeating: "(", count: depth) + "a" + String(repeating: ")", count: depth)
        let long = (0..<1_900).map { "column_number_\($0)_with_a_long_name_to_fill_the_statement_\(String(repeating: "x", count: 480)) TEXT" }.joined(separator: ", ")
        let file = try files.sqlite("deep.sqlite", """
            CREATE TABLE t(a INTEGER); INSERT INTO t VALUES (1);
            CREATE TABLE seed_check(a INTEGER); CREATE TABLE seed_long(a INTEGER); CREATE VIEW seed_view AS SELECT 1;
            UPDATE sqlite_master SET sql = 'CREATE TABLE seed_check(a INTEGER CHECK (\(nested) > 0))' WHERE name = 'seed_check';
            UPDATE sqlite_master SET sql = 'CREATE TABLE seed_long(\(long))' WHERE name = 'seed_long';
            UPDATE sqlite_master SET sql = 'CREATE VIEW seed_view AS SELECT \(nested) FROM t' WHERE name = 'seed_view';
            INSERT INTO sqlite_master SELECT 'view', 'looped', 'looped', 0, 'CREATE VIEW looped AS SELECT * FROM looped';
            INSERT INTO sqlite_master SELECT 'view', 'deeper', 'deeper', 0, 'CREATE VIEW deeper AS SELECT ' || '\(String(repeating: "(", count: 20_000))' || '1';
            """)
        let started = Date()
        let document = try files.read(file).get()
        #expect(Date().timeIntervalSince(started) < 3)
        #expect(document.summary.entries.map(\.name).contains("t") && document.summary.entries.count == 6)
        #expect(try files.table("t", in: document, of: file).rows == [["1"]])
        let wide = try #require(document.summary.entries.first { $0.name == "seed_long" })
        if case .success(let table) = DatabasePreview.table(wide, of: file, scratchRoot: files.scratch) { #expect(table.columns.count == 1_900 && table.columns[0].name.count <= 300) }
        #expect((document.summary.entries.first { $0.name == "deeper" }?.definition?.count ?? 0) <= 20_001)
    }

    /// A header that lies about the size of its pages and how many there are, and tables whose first page is the
    /// schema's, another table's, or past the end of the file.
    @Test func pagesThatLie() throws {
        let files = try Databases()
        let script = """
            CREATE TABLE a(i INTEGER, s TEXT); INSERT INTO a VALUES (1, 'one');
            CREATE TABLE b(i INTEGER, s TEXT); INSERT INTO b VALUES (2, 'two');
            CREATE TABLE c(i INTEGER, s TEXT); CREATE TABLE d(i INTEGER, s TEXT); CREATE TABLE e(i INTEGER);
            UPDATE sqlite_master SET rootpage = 1 WHERE name = 'c';
            UPDATE sqlite_master SET rootpage = (SELECT rootpage FROM sqlite_master WHERE name = 'a') WHERE name = 'd';
            UPDATE sqlite_master SET rootpage = 1000000 WHERE name = 'e';
            """
        let file = try files.sqlite("pages.sqlite", script)
        let document = try files.read(file).get()
        #expect(document.summary.entries.count == 5)
        #expect(try files.table("b", in: document, of: file).rows == [["2", "two"]])
        for name in ["c", "d", "e"] {
            let entry = try #require(document.summary.entries.first { $0.name == name })
            // (Rows of whatever is on that page, or a sentence: no crash, no wait.)
            _ = DatabasePreview.table(entry, of: file, scratchRoot: files.scratch)
        }
        // The header's own numbers, changed in the file's bytes.
        for (name, offset, bytes) in [("size", 16, [UInt8]([0x00, 0x03])), ("small", 16, [0x02, 0x00]), ("large", 16, [0x00, 0x01]), ("count", 28, [0xff, 0xff, 0xff, 0xff]), ("none", 28, [0, 0, 0, 0]),
                                      ("reserved", 20, [0xff]), ("versions", 18, [9, 9]), ("schema", 44, [0, 0, 0, 9]), ("free", 32, [0, 0, 0, 2, 0xff, 0xff, 0xff, 0xff])] {
            var data = try Data(contentsOf: try files.sqlite("lie-\(name).sqlite", script))
            data.replaceSubrange(offset..<offset + bytes.count, with: bytes)
            let lying = files.folder.appendingPathComponent("lying-\(name).sqlite")
            try data.write(to: lying)
            let started = Date()
            switch files.read(lying) {
            case .success(let read): #expect(read.summary.entries.count <= 5)
            case .failure(let error): #expect(!error.sentence.isEmpty)
            }
            #expect(Date().timeIntervalSince(started) < 3, "\(name)")
        }
    }

    /// A collation of the program that made the file is not there when the file is previewed. An index in that order
    /// cannot be opened without it, and SQLite reads a narrow table through its index when it may.
    @Test func aCollationThatIsNotThereLeavesTheRowsReadable() throws {
        let files = try Databases()
        let file = try files.sqlite("collation.sqlite", """
            CREATE TABLE names(name TEXT COLLATE NOCASE);
            CREATE INDEX names_by_name ON names(name);
            INSERT INTO names VALUES ('b'), ('A'), ('c');
            CREATE TABLE keyed(word TEXT COLLATE NOCASE PRIMARY KEY, n INTEGER);
            INSERT INTO keyed VALUES ('x', 1), ('Y', 2);
            UPDATE sqlite_master SET sql = replace(sql, 'NOCASE', 'phonebook');
            ANALYZE;
            UPDATE sqlite_stat1 SET stat = '3 1 sz=1' WHERE idx IS NOT NULL;
            INSERT INTO sqlite_stat1 VALUES ('names', NULL, '3 sz=4000'), ('keyed', NULL, '2 sz=4000');
            """)
        let document = try files.read(file).get()
        let names = try files.table("names", in: document, of: file)
        #expect(names.rows == [["b"], ["A"], ["c"]] && names.rowsProblem == nil, "\(names.rowsProblem ?? "")")
        #expect(document.summary.entries.first { $0.name == "names" }?.rows == 3)
        let keyed = try files.table("keyed", in: document, of: file)
        #expect(keyed.rows == [["x", "1"], ["Y", "2"]] && keyed.rowsProblem == nil, "\(keyed.rowsProblem ?? "")")
        #expect(document.summary.entries.first { $0.name == "keyed" }?.rows == 2)
    }

    /// Tables called as the functions the reader asks SQLite's catalog with, and as SQLite's own tables: they are
    /// tables of the file like any other, and the other tables are read as ever.
    @Test func tablesNamedAsSQLitesOwn() throws {
        let files = try Databases()
        let file = try files.sqlite("names.sqlite", """
            CREATE TABLE real(i INTEGER, s TEXT); INSERT INTO real VALUES (1, 'one');
            CREATE TABLE pragma_table_xinfo(name, type, "notnull", dflt_value, pk, hidden, cid);
            INSERT INTO pragma_table_xinfo VALUES ('made_up', 'TEXT', 0, NULL, 0, 0, 0);
            CREATE TABLE pragma_index_list(name, "unique", origin); INSERT INTO pragma_index_list VALUES ('made_up', 1, 'c');
            CREATE TABLE pragma_index_xinfo(name, key); CREATE TABLE pragma_foreign_key_list(id, "table", "from", "to");
            CREATE TABLE dbstat(name, path); CREATE TABLE json_each(key, value);
            CREATE TABLE typeof(x); CREATE TABLE "count"(x); CREATE TABLE "main"(x); CREATE TABLE "temp"(x);
            """)
        let document = try files.read(file).get()
        #expect(document.summary.tableCount == 11)
        let real = try files.table("real", in: document, of: file)
        #expect(real.columns.map(\.name) == ["i", "s"] && real.rows == [["1", "one"]] && real.indexes.isEmpty, "\(real)")
        let shadow = try files.table("pragma_table_xinfo", in: document, of: file)
        #expect(shadow.columns.count == 7 && shadow.rows.first?.first == "made_up")
        #expect(try files.table("main", in: document, of: file).columns.map(\.name) == ["x"])
    }

    /// A schema made to take long: the time limit counts from the moment the file is opened, and the reading ends
    /// then (not when SQLite has read all of the schema, however long that takes).
    @Test func aSchemaThatTakesLongEndsAtTheTimeLimit() throws {
        let files = try Databases()
        let columns = (0..<400).map { "column_\($0) TEXT DEFAULT ''x''" }.joined(separator: ", ")
        let file = try files.sqlite("slow.sqlite", """
            CREATE TABLE seed(a INTEGER);
            WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 12000)
            INSERT INTO sqlite_master SELECT 'table', 'made_' || i, 'made_' || i, 2, 'CREATE TABLE made_' || i || '(\(columns))' FROM r;
            """)
        // How long SQLite takes for all of it, without a limit that could end it.
        var patient = DatabasePreviewLimits()
        patient.seconds = 60
        patient.schemaSeconds = 60
        var started = Date()
        let whole = try files.read(file, limits: patient).get()
        let needed = Date().timeIntervalSince(started)
        #expect(whole.summary.tableCount == 12_001)
        try #require(needed > 0.6, "the schema is read in \(needed) s: too fast to tell")
        var limits = DatabasePreviewLimits()
        limits.seconds = 0.1
        limits.schemaSeconds = 60
        limits.graceSeconds = 10
        started = Date()
        let result = files.read(file, limits: limits)
        let took = Date().timeIntervalSince(started)
        #expect(result == .failure(.timedOut(seconds: 0.1)), "\(result)")
        #expect(took < min(0.4, needed / 2), "ended after \(took) s; the whole schema takes \(needed) s")
    }

    /// A schema made to take memory: SQLite keeps all of a file's schema in memory and has no limit for it, so the
    /// reading of the schema has a time of its own, much shorter than the whole reading's, and ends in a sentence.
    @Test func aSchemaThatTakesMemoryEndsEarly() throws {
        let files = try Databases()
        let columns = (0..<400).map { "column_\($0) TEXT DEFAULT ''x''" }.joined(separator: ", ")
        let file = try files.sqlite("heavy.sqlite", """
            CREATE TABLE seed(a INTEGER);
            WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 12000)
            INSERT INTO sqlite_master SELECT 'table', 'made_' || i, 'made_' || i, 2, 'CREATE TABLE made_' || i || '(\(columns))' FROM r;
            """)
        var limits = DatabasePreviewLimits()
        limits.seconds = 60
        limits.schemaSeconds = 0.2
        let started = Date()
        let result = files.read(file, limits: limits)
        guard case .failure(let error) = result else {
            Issue.record("the whole schema was read")
            return
        }
        #expect(error.sentence == "This SQLite database cannot be read. Its schema is too large for a preview.", "\(error.sentence)")
        #expect(Date().timeIntervalSince(started) < 0.6)
        // (The next file is read as ever.)
        let small = try files.sqlite("small.sqlite", "CREATE TABLE t(i INTEGER); INSERT INTO t VALUES (1);")
        #expect(try files.read(small).get().table?.rows == [["1"]])
    }
}

@Suite(.serialized) struct HostileDuckDBFileTests {
    /// Every name the reader puts into a statement of its own is quoted: a database whose schemas, tables and
    /// columns are called as keywords, as the reader's own names, with quotes, dots and question marks.
    @Test func namesMadeToBreakTheReadersStatements() throws {
        let files = try Databases()
        let names = ["preview", "main", "select", "?", "$1", "a.b", "\"", "\"\"", "'", "a\"b\".\"c", "query_table", "#1", " ", "duckdb_tables()", "t; SELECT 1", "ü\u{0301}", "--", "/*", "\\", "%s", "\u{1F986}"]
        var statements = ["CREATE SCHEMA \"preview\"", "CREATE SCHEMA \"a.b\"", "CREATE SCHEMA \"\"\"\""]
        for (index, name) in names.enumerated() {
            let quoted = "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            for schema in ["main", "\"preview\"", "\"a.b\"", "\"\"\"\""] {
                statements.append("CREATE TABLE \(schema).\(quoted)(\(quoted) INTEGER, \"#1 \"\"of\"\" it\" VARCHAR, \"? or $1\" VARCHAR)")
                statements.append("INSERT INTO \(schema).\(quoted) VALUES (\(index), '\(schema.replacingOccurrences(of: "'", with: "''"))', 'x')")
            }
        }
        let file = try files.duckdb("names.duckdb", statements)
        let before = files.contents()
        let document = try files.read(file).get()
        #expect(document.summary.tableCount == names.count * 4 && document.summary.schemas.count == 4)
        for entry in document.summary.entries {
            let table = try DatabasePreview.table(entry, of: file, scratchRoot: files.scratch).get()
            let name = String(decoding: entry.key.name, as: UTF8.self), schema = String(decoding: entry.key.schema, as: UTF8.self)
            let index = try #require(names.firstIndex(of: name), "\(name)")
            let written = schema == "main" ? "main" : "\"" + schema.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            // (Each table holds its own number and its own schema: the rows are this table's and no other's.)
            #expect(table.rows == [[String(index), written, "x"]] && table.rowsProblem == nil, "\(schema).\(name): \(table.rows) \(table.rowsProblem ?? "")")
            #expect(table.columns.count == 3)
        }
        #expect(files.contents() == before && files.leftovers.isEmpty)
    }

    /// Defaults, checks, generated columns and the keys of indexes are expressions in the file; the reader lists them
    /// and computes none. Each would fail, or take a gigabyte, if it were.
    @Test func expressionsInTheCatalogAreNotComputed() throws {
        let files = try Databases()
        let file = try files.duckdb("expressions.duckdb", [
            "CREATE MACRO loud(x) AS error('a macro was run')",
            "CREATE MACRO rows_of() AS TABLE SELECT error('a table macro was run') AS x",
            "CREATE SEQUENCE numbers",
            """
            CREATE TABLE t(i INTEGER, d VARCHAR DEFAULT (repeat('x', 2000000000)), n BIGINT DEFAULT (nextval('numbers')),
                           g VARCHAR GENERATED ALWAYS AS (repeat(i::VARCHAR, 2000000000)), c INTEGER CHECK (c < 10 OR c > 0))
            """,
            "INSERT INTO t(i, d, c) VALUES (1, 'given', 3)",
            "CREATE INDEX by_expression ON t((i + 1))",
            "CREATE VIEW v AS SELECT loud(i) AS x FROM t",
            "CREATE VIEW w AS SELECT * FROM rows_of()",
            "CREATE VIEW deep AS SELECT \(String(repeating: "(", count: 400))1\(String(repeating: ")", count: 400)) AS x",
            "CREATE VIEW wide AS SELECT * FROM range(1000000000000) a, range(1000000000000) b",
        ])
        let before = files.contents()
        let started = Date()
        let document = try files.read(file).get()
        #expect(Date().timeIntervalSince(started) < 3)
        #expect(document.summary.viewCount == 4 && document.summary.tableCount == 1)
        let table = try #require(document.table)
        #expect(table.rows == [["1", "given", "1", "3"]] && table.rowsProblem == nil, "\(table.rows) \(table.rowsProblem ?? "")")
        #expect(table.columns.map(\.name) == ["i", "d", "n", "g", "c"] && table.columns[3].attributes == ["generated"])
        // Reading took no number from the sequence, and wrote nothing.
        #expect(try files.table("t", in: document, of: file).rows == [["1", "given", "1", "3"]])
        #expect(files.contents() == before && files.leftovers.isEmpty)
    }
}

/// The guard beside a preview's reading (PreviewGuard), through the check program: a child process that is watched as
/// the extension's process is, and is expected to end itself where a reading cannot be stopped.
@Suite(.serialized) struct PreviewGuardTests {
    /// Runs `quicklook-check --guard` on a file: how the process ended, what it printed, how long it took.
    func guarded(_ file: URL, megabytes: Int, seconds: Double, linger: Double, scratch: URL) throws -> (status: Int32, output: String, took: Double) {
        let program = try #require(checkProgram(), "the check program is not built beside the tests")
        let process = Process()
        process.executableURL = program
        process.arguments = ["--guard", String(megabytes), String(seconds), String(linger), file.path]
        var environment = ProcessInfo.processInfo.environment
        environment["QUICKLOOK_CHECK_SCRATCH"] = scratch.path
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let started = Date()
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, output, Date().timeIntervalSince(started))
    }

    /// A DuckDB file of 150,000 columns: DuckDB holds all of its catalog when it opens it, outside its memory limit,
    /// and an opening cannot be interrupted.
    func heavyCatalog(_ files: Databases) throws -> URL {
        let columns = (0..<60).map { "column_\($0) VARCHAR" }.joined(separator: ", ")
        return try files.duckdb("heavy.duckdb", ["BEGIN"] + (0..<2_500).map { "CREATE TABLE made_\($0)(\(columns))" } + ["COMMIT"])
    }

    @Test func aReadingThatIsWithinItsLimitsIsLeftAlone() throws {
        let files = try Databases()
        let duck = try files.duckdb("small.duckdb", ["CREATE TABLE t AS SELECT range AS i FROM range(5)"])
        let lite = try files.sqlite("small.sqlite", "CREATE TABLE t(i INTEGER); INSERT INTO t VALUES (1), (2);")
        for (file, said) in [(duck, "database: 1 tables, 5 rows read"), (lite, "database: 1 tables, 2 rows read")] {
            let run = try guarded(file, megabytes: 2_048, seconds: 5, linger: 2, scratch: files.scratch)
            #expect(run.status == 0 && run.output.contains(said) && run.output.contains("guard: the process was left alone") && run.took < 4, "\(run)")
        }
        #expect(files.leftovers.isEmpty)
    }

    /// The catalog takes more than the process may hold: the reading is interrupted, and where that does not end it
    /// (the opening), the process ends itself. Either way it does not go on to hold all of it.
    @Test func aCatalogThatTakesTooMuchMemoryEndsTheReadingOrTheProcess() throws {
        let files = try Databases()
        let file = try heavyCatalog(files)
        // (What it takes when nothing ends it.)
        let free = try guarded(file, megabytes: 8_192, seconds: 20, linger: 2, scratch: files.scratch)
        #expect(free.status == 0 && free.output.contains("database: 2500 tables"), "\(free)")
        let run = try guarded(file, megabytes: 48, seconds: 20, linger: 2, scratch: files.scratch)
        let ended = run.status == 75 && run.output.contains("guard: the process is ended for its memory")
        let said = run.status == 0 && run.output.contains("sentence: This database needs more memory than a preview may take, so the preview stopped.")
        #expect(ended || said, "\(run)")
        #expect(run.took < 3)
    }

    /// The opening takes longer than the reading's time, its caller's wait and the time it is left after that: the
    /// caller has its sentence, and the thread that is still opening does not go on in the background.
    @Test func aReadingThatGoesOnAfterItsCallerGaveUpEndsTheProcess() throws {
        let files = try Databases()
        let file = try heavyCatalog(files)
        let run = try guarded(file, megabytes: 8_192, seconds: 0.004, linger: 0.01, scratch: files.scratch)
        #expect(run.status == 76 && run.output.contains("sentence: Reading this database took longer than") && run.output.contains("guard: the process is ended for its time"), "\(run)")
        #expect(run.took < 2)
        // (What the process that was ended left in the scratch folder is swept by the next reading.)
        _ = try guarded(try files.duckdb("next.duckdb", ["CREATE TABLE t(i INTEGER)"]), megabytes: 2_048, seconds: 5, linger: 2, scratch: files.scratch)
        #expect(files.leftovers.isEmpty)
    }

    /// A SQLite schema made to be large, under a footprint smaller than it takes: the reading ends (SQLite can be
    /// interrupted while it reads a schema) or the process does.
    @Test func aSQLiteSchemaThatTakesTooMuchMemoryEndsTheReadingOrTheProcess() throws {
        let files = try Databases()
        let columns = (0..<400).map { "column_\($0) TEXT DEFAULT ''x''" }.joined(separator: ", ")
        let file = try files.sqlite("heavy.sqlite", """
            CREATE TABLE seed(a INTEGER);
            WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 12000)
            INSERT INTO sqlite_master SELECT 'table', 'made_' || i, 'made_' || i, 2, 'CREATE TABLE made_' || i || '(\(columns))' FROM r;
            """)
        let run = try guarded(file, megabytes: 64, seconds: 20, linger: 2, scratch: files.scratch)
        let ended = run.status == 75 && run.output.contains("guard: the process is ended for its memory")
        let said = run.status == 0 && run.output.contains("sentence: This database needs more memory than a preview may take, so the preview stopped.")
        #expect(ended || said, "\(run)")
        #expect(run.took < 3)
    }

    /// The Parquet and the SQL preview are watched by the same guard: a Parquet file of twelve thousand columns and a
    /// SQL file that takes the formatter seconds, each under a footprint smaller than it takes. The Parquet reading
    /// is interrupted and says so, or the process ends; the SQL file is shown as it is written, or the process ends.
    @Test func theParquetAndTheSQLPreviewAreWatchedToo() throws {
        let files = try Databases()
        let parquet = files.folder.appendingPathComponent("wide.parquet")
        _ = try files.duckdb("maker.duckdb", ["COPY (FROM (PIVOT (SELECT i AS k, i AS v, 1 AS g FROM range(12000) t(i)) ON k USING first(v) GROUP BY g)) TO '\(parquet.path)' (FORMAT parquet)"])
        let table = try guarded(parquet, megabytes: 8_192, seconds: 20, linger: 2, scratch: files.scratch)
        #expect(table.status == 0 && table.output.contains("table: 1 rows read"), "\(table)")
        let tight = try guarded(parquet, megabytes: 24, seconds: 20, linger: 2, scratch: files.scratch)
        #expect((tight.status == 75 && tight.output.contains("guard: the process is ended for its memory"))
            || (tight.status == 0 && tight.output.contains("sentence: This Parquet file cannot be read. It needs more memory than a preview may take.")), "\(tight)")
        #expect(tight.took < 3)

        let sql = files.folder.appendingPathComponent("long.sql")
        try (0..<40_000).map { "SELECT a\($0), b, (c + \($0)) * 2 AS x FROM t\($0) JOIN u USING (k) WHERE a IN (SELECT z FROM w WHERE q = \($0)) ORDER BY 1;\n" }.joined().write(to: sql, atomically: true, encoding: .utf8)
        let text = try guarded(sql, megabytes: 8_192, seconds: 20, linger: 2, scratch: files.scratch)
        #expect(text.status == 0 && text.output.contains("formatted"), "\(text)")
        let small = try guarded(sql, megabytes: 12, seconds: 20, linger: 2, scratch: files.scratch)
        #expect((small.status == 75 && small.output.contains("guard: the process is ended for its memory")) || (small.status == 0 && small.output.contains("tookTooLong")), "\(small)")
        #expect(small.took < 3)
    }
}
