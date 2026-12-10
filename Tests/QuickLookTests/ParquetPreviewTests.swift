// The Quick Look preview of a Parquet file without Quick Look and without a window: what the
// reader gives for a file, that it is locked down, what hostile names and broken files end in,
// that nothing is left behind, and that the controller fills its table.
//
// The files are written by the app's engine (DuckDBEngine) into a folder of the test's. In this
// test process DuckDBEngine has registered every extension with DuckDB; the reader must refuse
// all the same, by its configuration. (That its own process registers only what the previews
// need is checked where that is true: `quicklook-check --lockdown`, which scripts/build-app.sh
// runs.)
import AppKit
import DuckDBEngine
import Foundation
import Testing
@testable import ParquetPreview
@testable import QuickLookViews

/// A folder of the test's own with Parquet files in it, removed afterwards.
final class Files {
    let folder: URL
    let scratch: URL
    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("quicklook-tests-\(UUID().uuidString)", isDirectory: true)
        scratch = folder.appendingPathComponent("scratch", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: folder) }

    /// Writes `query` to a Parquet file called `name` (any name at all: it is moved there).
    func parquet(_ name: String, _ query: String) async throws -> URL {
        let plain = folder.appendingPathComponent("written-\(UUID().uuidString).parquet")
        let engine = try LocalEngine(configuration: .init(resultStoreDirectory: folder.appendingPathComponent("results")))
        var options = InstanceOptions(autoinstallExtensions: false, autoloadExtensions: false)
        options.extensionDirectory = folder.appendingPathComponent("extensions")
        let instance = try await engine.open(.memory, options: options)
        let session = try instance.newSession()
        let outcome = await session.run("COPY (\(query)) TO '\(plain.path)' (FORMAT parquet)", onProgress: nil)
        if case .failed(let error) = outcome.status { throw EngineError.sql(error) }
        await instance.close()
        let file = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: plain, to: file)
        return file
    }

    func read(_ file: URL, limits: ParquetPreviewLimits = .init()) -> Result<ParquetPreviewTable, ParquetPreviewError> {
        ParquetPreview.read(file, scratchRoot: scratch, limits: limits)
    }
    var leftovers: [String] { ParquetPreviewScratch.leftovers(in: scratch) }
}

@Suite(.serialized) struct ParquetPreviewTests {
    static let people = """
        SELECT i AS id, 'name ' || i AS name, CASE WHEN i % 3 = 0 THEN NULL ELSE i * 1.5 END AS score,
               {'a': i, 'b': [i, i + 1]} AS nested, TIMESTAMP '2026-01-01 00:00:00' + to_seconds(i) AS seen
        FROM range(2500) t(i)
        """

    @Test func theFirstRowsWithNamesTypesAndCounts() async throws {
        let files = try Files()
        let table = try files.read(try await files.parquet("people.parquet", Self.people)).get()
        #expect(table.columns.map(\.name) == ["id", "name", "score", "nested", "seen"])
        #expect(table.columns.map(\.typeName) == ["BIGINT", "VARCHAR", "DECIMAL(21,1)", "STRUCT(a BIGINT, b BIGINT[])", "TIMESTAMP"])
        #expect(table.columns.map(\.isNumber) == [true, false, true, false, false])
        #expect(table.rows.count == 1_000)
        #expect(table.rowCount == 2_500)
        #expect(table.columnCount == 5)
        #expect(table.rows[1] == ["1", "name 1", "1.5", "{'a': 1, 'b': [1, 2]}", "2026-01-01 00:00:01"])
        #expect(table.rows[0][2] == nil)                 // NULL stays NULL, not the text "NULL"
        #expect(table.fileSize > 0)
        #expect(files.leftovers.isEmpty)
    }

    @Test func aFileThatIsNotParquetEndsInASentence() throws {
        let files = try Files()
        let file = files.folder.appendingPathComponent("not.parquet")
        try Data("id,name\n1,a\n".utf8).write(to: file)
        guard case .failure(let error) = files.read(file) else { Issue.record("a table for a CSV file"); return }
        #expect(error.sentence.hasPrefix("This Parquet file cannot be read."))
        #expect(!error.sentence.contains(files.folder.path))          // no path of ours in what is shown
        #expect(files.leftovers.isEmpty)
        // Nothing there, a folder, an empty file: a sentence each.
        #expect(files.read(files.folder.appendingPathComponent("missing.parquet")) == .failure(.notAFile))
        #expect(files.read(files.folder) == .failure(.notAFile))
        let empty = files.folder.appendingPathComponent("empty.parquet")
        try Data().write(to: empty)
        guard case .failure(.unreadable) = files.read(empty) else { Issue.record("a table for an empty file"); return }
        #expect(files.leftovers.isEmpty)
    }

    /// The name never reaches DuckDB: whatever it is, the file is read, and only it.
    @Test func hostileNamesAreJustNames() async throws {
        let files = try Files()
        let names = ["it's.parquet", "a'; ATTACH '/tmp/x.duckdb' AS x; --.parquet", "semi;colon.parquet", "new\nline.parquet", "star*.parquet",
                     "question?.parquet", "[a-z].parquet", "{a,b}.parquet", "quote\"d.parquet", "back\\slash.parquet", "space and 日本語.parquet",
                     "ends.csv", "ends.json", "ends.duckdb", "noextension", "https:example.org.parquet", "$(touch x).parquet", "%s%n.parquet",
                     "sub dir [x]*/in'side.parquet"]
        for (index, name) in names.enumerated() {
            let file = try await files.parquet(name, "SELECT \(index) AS marker")
            let table = try files.read(file).get()
            #expect(table.rows == [[String(index)]], "\(name)")
        }
        // A glob in the name matches other files of the folder; only the file itself is read.
        _ = try await files.parquet("globbed-1.parquet", "SELECT 'one' AS which")
        _ = try await files.parquet("globbed-2.parquet", "SELECT 'two' AS which")
        let star = try await files.parquet("globbed-*.parquet", "SELECT 'the star' AS which")
        #expect(try files.read(star).get().rows == [["the star"]])
        #expect(files.leftovers.isEmpty)
    }

    @Test func aLinkIsFollowedToItsFileAndNoFurther() async throws {
        let files = try Files()
        let real = try await files.parquet("real.parquet", "SELECT 'real' AS which")
        let link = files.folder.appendingPathComponent("link.parquet")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(try files.read(link).get().rows == [["real"]])
        let dangling = files.folder.appendingPathComponent("dangling.parquet")
        try FileManager.default.createSymbolicLink(atPath: dangling.path, withDestinationPath: "/nonexistent/x.parquet")
        #expect(files.read(dangling) == .failure(.notAFile))
    }

    /// Names, types and values are text that is shown: cut, on one line, nothing executed.
    @Test func whatTheFileSaysIsOnlyShown() async throws {
        let files = try Files()
        let long = String(repeating: "x", count: 5_000)
        let file = try await files.parquet("content.parquet", """
            SELECT '\(long)' AS "\(String(repeating: "n", count: 1_000))", 'two\nlines\tand a tab' AS "a""; DROP TABLE x; --",
                   'left\u{202E}right' AS "bidi\u{202E}name", '<b>bold</b> <a href="file:///etc/passwd">x</a>' AS markup,
                   [[[[[[[[[[1]]]]]]]]]] AS deep, repeat('ab', 100000)::BLOB AS bytes
            """)
        let table = try files.read(file).get()
        #expect(table.columns[0].name.count == 301 && table.columns[0].name.hasSuffix("…"))
        #expect(table.rows[0][0]?.count == 301)
        #expect(table.rows[0][0]?.hasSuffix("…") == true)
        #expect(table.columns[1].name == "a\"; DROP TABLE x; --")
        #expect(table.rows[0][1] == "two⏎lines and a tab")
        #expect(table.columns[2].name == "bidi\u{FFFD}name")
        #expect(table.rows[0][2] == "left\u{FFFD}right")
        #expect(table.rows[0][3] == "<b>bold</b> <a href=\"file:///etc/passwd\">x</a>")
        #expect(table.rows[0][4] == "[[[[[[[[[[1]]]]]]]]]]")
        #expect(table.rows[0][5]?.count == 301)
    }

    @Test func aVeryWideFileShowsItsFirstColumns() async throws {
        let files = try Files()
        let columns = (1...1_500).map { "\($0) AS c\($0)" }.joined(separator: ", ")
        let table = try files.read(try await files.parquet("wide.parquet", "SELECT \(columns)")).get()
        #expect(table.columnCount == 1_500)
        #expect(table.columns.count == 200)
        #expect(table.rows == [(1...200).map { Optional(String($0)) }])
        #expect(ParquetPreviewViewController.footerText(table).hasSuffix("the first 200 columns"))
    }

    @Test func largeValuesAreCutBeforeTheyAreWrittenAsText() async throws {
        let files = try Files()
        // Four blobs of 6 MB and four long lists: read in a few megabytes, and
        // many times that when written out whole as text.
        let file = try await files.parquet("large.parquet", """
            SELECT i AS id, repeat('\\x00', 6000000)::BLOB AS bytes, range(200000) AS numbers FROM range(4) t(i)
            """)
        var limits = ParquetPreviewLimits()
        limits.memory = "96MB"
        let table = try files.read(file, limits: limits).get()
        #expect(table.tooLarge.isEmpty)
        #expect(table.rows.count == 4)
        #expect(table.rows.first?[0] == "0")
        #expect(table.rows.first?[1]?.hasPrefix("\\x00\\x00") == true)
        #expect(table.rows.first?[1]?.count == limits.cellCharacters + 1)
        #expect(table.rows.first?[2]?.hasPrefix("[0, 1, 2, 3,") == true)
        #expect(files.leftovers.isEmpty)
    }

    @Test func valuesThatAreTooLargeToReadLeaveTheOtherColumnsToBeShown() async throws {
        let files = try Files()
        let file = try await files.parquet("larger.parquet", """
            SELECT i AS id, repeat('x', 30000000) AS text, 'name ' || i AS name, repeat('y', 30000000) AS more FROM range(6) t(i)
            """)
        var limits = ParquetPreviewLimits()
        limits.memory = "96MB"
        let table = try files.read(file, limits: limits).get()
        #expect(table.tooLarge == [1, 3])
        #expect(table.columns.map(\.name) == ["id", "text", "name", "more"])
        #expect(table.rows.count == 6)
        #expect(table.rows.map { $0[0] } == (0..<6).map { Optional(String($0)) })
        #expect(table.rows.map { $0[2] } == (0..<6).map { Optional("name \($0)") })
        #expect(table.rows.allSatisfy { $0[1] == nil && $0[3] == nil })
        #expect(table.rowCount == 6)
        #expect(ParquetPreviewViewController.footerText(table).hasSuffix("2 columns too large to show"))
        #expect(files.leftovers.isEmpty)
        // Nothing of it can be read: a sentence, as before.
        let only = try await files.parquet("only.parquet", "SELECT repeat('x', 30000000) AS text FROM range(6)")
        guard case .failure(.unreadable(let words)) = files.read(only, limits: limits) else { Issue.record("a table"); return }
        #expect(words.hasPrefix("Out of Memory"))
    }

    @Test func theTimeLimitEndsInASentence() async throws {
        let files = try Files()
        let file = try await files.parquet("people.parquet", Self.people)
        var limits = ParquetPreviewLimits()
        limits.seconds = 0
        limits.graceSeconds = 2
        let started = Date()
        #expect(files.read(file, limits: limits) == .failure(.timedOut(seconds: 0)))
        #expect(Date().timeIntervalSince(started) < 2.5)
        // (The engine's thread ends by itself after the interrupt; then its folder is gone.)
        for _ in 0..<100 where !files.leftovers.isEmpty { try await Task.sleep(nanoseconds: 50_000_000) }
        #expect(files.leftovers.isEmpty)
    }

    @Test func theEngineIsLockedDown() async throws {
        let files = try Files()
        let file = try await files.parquet("one.parquet", "SELECT 1 AS one")
        let other = try await files.parquet("other.parquet", "SELECT 2 AS two")
        let engine = try ParquetPreviewEngine(file: file, scratchRoot: files.scratch)
        defer { engine.close() }
        let outside = files.folder.appendingPathComponent("written-by-duckdb")
        let forbidden = [
            "SET enable_external_access = true", "RESET enable_external_access", "SET allowed_paths = ['\(other.path)']", "SET allowed_directories = ['/']",
            "SET lock_configuration = false", "SET autoinstall_known_extensions = true", "SET autoload_known_extensions = true",
            "SET allow_unsigned_extensions = true", "SET allow_community_extensions = true", "SET allow_persistent_secrets = true",
            "SET extension_directory = '\(outside.path)'", "SET secret_directory = '\(outside.path)'", "SET temp_directory = '\(outside.path)'",
            "SET max_temp_directory_size = '100GB'", "SET memory_limit = '64GB'", "SET threads = 64", "SET disabled_filesystems = ''",
            // (Not "LOAD httpfs": in this process the app's engine has registered httpfs, so DuckDB has
            // it; reading through it is refused below all the same. In the extension's own process
            // it is not registered: `quicklook-check --lockdown`.)
            "INSTALL httpfs", "INSTALL spatial FROM community", "LOAD spatial", "LOAD '\(outside.path).duckdb_extension'",
            "SELECT count(*) FROM read_parquet('\(other.path)')", "SELECT count(*) FROM '\(other.path)'",
            "SELECT count(*) FROM read_parquet('\(files.folder.path)/*.parquet')",
            "SELECT count(*) FROM read_csv('/etc/hosts')", "SELECT count(*) FROM read_text('/etc/hosts')", "SELECT count(*) FROM glob('/etc/*')",
            "SELECT count(*) FROM read_parquet('https://example.org/x.parquet')", "SELECT count(*) FROM 's3://bucket/x.parquet'",
            "ATTACH '\(outside.path).duckdb' AS other", "COPY (SELECT 1) TO '\(outside.path).csv'", "COPY (SELECT 1) TO '\(outside.path).parquet' (FORMAT parquet)",
            "EXPORT DATABASE '\(outside.path)-export'", "CREATE PERSISTENT SECRET s (TYPE http, BEARER_TOKEN 'x')",
            "CALL enable_logging()", "PRAGMA enable_profiling", "SET log_query_path = '\(outside.path).log'",
        ]
        for statement in forbidden {
            #expect(engine.refusal(of: statement) != nil, "DuckDB ran: \(statement)")
        }
        // The file itself is still read afterwards, and DuckDB wrote nothing beside it.
        #expect(try engine.read().get().rows == [["1"]])
        let written = try FileManager.default.contentsOfDirectory(atPath: files.folder.path).filter { $0.hasPrefix("written-by-duckdb") }
        #expect(written.isEmpty)
    }

    /// Tests/QuickLookTests/Fixtures/sample.parquet, the file scripts/build-app.sh hands to
    /// `quicklook-check --lockdown`, is what this writes when asked to:
    ///   QUICKLOOK_WRITE_FIXTURE=$PWD/Tests/QuickLookTests/Fixtures/sample.parquet swift test --filter theFixture
    @Test func theFixtureIsAParquetFileThePreviewReads() async throws {
        let files = try Files()
        let query = "SELECT i AS id, 'row ' || i AS name, i % 2 = 0 AS even FROM range(3) t(i)"
        if let path = ProcessInfo.processInfo.environment["QUICKLOOK_WRITE_FIXTURE"] {
            let written = try await files.parquet("sample.parquet", query)
            try? FileManager.default.removeItem(atPath: path)
            try FileManager.default.copyItem(atPath: written.path, toPath: path)
        }
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/sample.parquet")
        let table = try files.read(fixture).get()
        #expect(table.columns.map(\.name) == ["id", "name", "even"])
        #expect(table.rows == [["0", "row 0", "true"], ["1", "row 1", "false"], ["2", "row 2", "true"]])
    }

    @Test func aScratchFolderWithAnOddNameIsRefused() async throws {
        let files = try Files()
        let file = try await files.parquet("one.parquet", "SELECT 1 AS one")
        let odd = files.folder.appendingPathComponent("it's a [scratch]*", isDirectory: true)
        guard case .failure(.engine) = ParquetPreview.read(file, scratchRoot: odd) else { Issue.record("read with a scratch folder DuckDB could misread"); return }
        #expect(ParquetPreviewScratch.leftovers(in: odd).isEmpty)
        #expect(!ParquetPreviewEngine.isPlain("/a/b'c") && !ParquetPreviewEngine.isPlain("/a/*") && !ParquetPreviewEngine.isPlain("/a\nb") && ParquetPreviewEngine.isPlain("/a b/c-d_e.f"))
    }

    @Test func whatAnEarlierProcessLeftIsSweptAndWhatIsOursIsNot() async throws {
        let files = try Files()
        // A process that is certainly gone: one that has just ended.
        let gone = Process()
        gone.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try gone.run()
        gone.waitUntilExit()
        let stale = files.scratch.appendingPathComponent("preview-\(gone.processIdentifier)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: stale.appendingPathComponent("tmp"), withIntermediateDirectories: true)
        try Data("left behind".utf8).write(to: stale.appendingPathComponent("tmp/spill"))
        let ours = files.scratch.appendingPathComponent("preview-\(getpid())-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: ours, withIntermediateDirectories: true)
        let unrelated = files.scratch.appendingPathComponent("something-else")
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: true)
        _ = try files.read(try await files.parquet("one.parquet", "SELECT 1 AS one")).get()
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(FileManager.default.fileExists(atPath: ours.path))
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
    }
}

@MainActor
@Suite(.serialized) struct ParquetPreviewViewTests {
    @Test func theControllerFillsItsTableFromAFile() async throws {
        let files = try Files()
        let file = try await files.parquet("people.parquet", ParquetPreviewTests.people)
        let controller = ParquetPreviewViewController()
        controller.show(files.read(file))
        #expect(controller.table.numberOfColumns == 5)
        #expect(controller.numberOfRows(in: controller.table) == 1_000)
        #expect(controller.table.tableColumns[0].headerCell.attributedStringValue.string == "id  BIGINT")
        #expect(controller.footer.stringValue.hasPrefix("2,500 rows · 5 columns · ") || controller.footer.stringValue.hasPrefix("2.500 rows · 5 columns · "))
        #expect(controller.footer.stringValue.hasSuffix("the first 1,000 rows") || controller.footer.stringValue.hasSuffix("the first 1.000 rows"))
        #expect(controller.message.isHidden)
        func cell(_ row: Int, _ column: Int) -> NSTextField? {
            controller.tableView(controller.table, viewFor: controller.table.tableColumns[column], row: row) as? NSTextField
        }
        #expect(cell(1, 0)?.stringValue == "1" && cell(1, 0)?.alignment == .right)
        #expect(cell(1, 1)?.stringValue == "name 1" && cell(1, 1)?.alignment == .left)
        #expect(cell(0, 2)?.stringValue == "NULL" && cell(0, 2)?.textColor == .tertiaryLabelColor)
        #expect(cell(1, 3)?.stringValue == "{'a': 1, 'b': [1, 2]}")
        #expect(cell(1, 1)?.isEditable == false && cell(1, 1)?.isSelectable == false)
        #expect(controller.tableView(controller.table, shouldEdit: controller.table.tableColumns[0], row: 0) == false)
    }

    @Test func aFileThatCannotBeReadShowsASentenceAndNoTable() throws {
        let files = try Files()
        let file = files.folder.appendingPathComponent("broken.parquet")
        try Data("PAR1 this is not a Parquet file PAR1".utf8).write(to: file)
        let controller = ParquetPreviewViewController()
        controller.show(files.read(file))
        #expect(!controller.message.isHidden)
        #expect(controller.message.stringValue.hasPrefix("This Parquet file cannot be read."))
        #expect(controller.table.numberOfColumns == 0 && controller.numberOfRows(in: controller.table) == 0)
        #expect(controller.footer.stringValue.isEmpty)
        // And back to a table when the next file is fine.
        controller.show(.success(ParquetPreviewTable(columns: [.init(name: "a", typeName: "INTEGER", isNumber: true)], columnCount: 1, rows: [["1"]], rowCount: 1, fileSize: 10, seconds: 0)))
        #expect(controller.message.isHidden && controller.table.numberOfColumns == 1)
        #expect(controller.footer.stringValue.hasPrefix("1 row · 1 column · "))
    }

    @Test func markupInNamesAndValuesIsDrawnAsItIsWritten() throws {
        let controller = ParquetPreviewViewController()
        let name = "<a href=\"https://example.org\">click</a>"
        controller.show(.success(ParquetPreviewTable(columns: [.init(name: name, typeName: "VARCHAR", isNumber: false)], columnCount: 1,
                                                      rows: [["<b>x</b> https://example.org file:///etc/passwd"]], rowCount: 1, fileSize: 1, seconds: 0)))
        let header = controller.table.tableColumns[0].headerCell.attributedStringValue
        #expect(header.string == name + "  VARCHAR")
        var hasLink = false
        header.enumerateAttribute(.link, in: NSRange(location: 0, length: header.length)) { value, _, _ in if value != nil { hasLink = true } }
        #expect(!hasLink)
        let cell = controller.tableView(controller.table, viewFor: controller.table.tableColumns[0], row: 0) as? NSTextField
        #expect(cell?.stringValue == "<b>x</b> https://example.org file:///etc/passwd")
        #expect(cell?.allowsEditingTextAttributes == false && cell?.isSelectable == false)
    }

    @Test func aPictureInLightAndInDark() async throws {
        let files = try Files()
        let file = try await files.parquet("people.parquet", ParquetPreviewTests.people)
        var pictures: [Data] = []
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let controller = ParquetPreviewViewController()
            controller.show(files.read(file))
            let png = try #require(controller.png(size: NSSize(width: 700, height: 300), appearance: appearance))
            #expect(NSBitmapImageRep(data: png)?.pixelsWide ?? 0 >= 700)
            pictures.append(png)
        }
        #expect(pictures[0] != pictures[1])
    }
}
