// The Quick Look preview of a SQL file without Quick Look and without a window: that the text
// is laid out as the app's Format SQL lays it out and coloured as the app's editor colours
// it, that nothing of it is ever run, what it does with files that are large, broken or not
// text, and that the controller shows it.
//
// "As the app" is held against the app's own syntax object (DuckDBSyntax.make(), LocalSyntax)
// and formatter. In this test process DuckDBEngine has registered every extension with
// DuckDB; the preview's database must refuse all the same, by its configuration. (That its
// own process registers only what the previews need is checked where that is true:
// `quicklook-check --sql-lockdown`, which scripts/build-app.sh runs.)
import AppKit
import DuckDBEngine
import Foundation
import LauncherCore
import Testing
import Workbench
@testable import PreviewSupport
@testable import QuickLookViews
@testable import SQLPreview

/// A folder of the test's own with files in it, removed afterwards.
final class SQLFiles {
    let folder: URL
    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("quicklook-sql-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: folder) }

    func file(_ name: String, _ text: String) throws -> URL { try file(name, Data(text.utf8)) }
    func file(_ name: String, _ data: Data) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }
    var names: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }
}

private let appSyntax = try! DuckDBSyntax.make()

/// Statements of every kind the formatter meets, good and broken.
private let corpus = [
    "select a,b from t where x=1 and y='two' order by a desc limit 10",
    "with recent as (select o.customer_id, sum(o.amount) as revenue from orders o group by all) select * from recent r join customers c on c.id = r.customer_id",
    "create table t (key integer primary key, value varchar, year int)",
    "insert into t values (1, 'it''s'), (2, 'b')",
    "select year, first, key from t",
    "select year(d), count(*) filter (where ok), replace(s, 'a', 'b') from t group by 1",
    "from t select a",
    "select {'a': 1, 'b': [1, 2]} as s, 0x1F, 1e10, $$dollar$$",
    "select a /* why */, b -- because\nfrom t",
    "select x, sum(y) over w from t window w as (partition by x order by y)",
    "copy t to 'out.parquet' (format parquet)",
    "install httpfs",
    "attach 'other.duckdb' as other",
    "pragma database_list",
    "set threads = 4",
    "update t set value = 'x' where key in (select key from u)",
    "select 'Ünïcödé 日本語 🦆' as \"näme\", '🦆' || 'x'",
    "select a, from t",
    "selec broken from",
    "select 'never closed",
    "select (((1",
]

@Suite(.serialized) struct SQLPreviewTests {
    private func document(_ text: String, limits: SQLPreviewLimits = .init()) throws -> SQLPreviewDocument {
        let files = try SQLFiles()
        return try SQLPreview.read(try files.file("query.sql", text), limits: limits).get()
    }

    // MARK: as the app

    /// The preview's syntax object gives the answers the app's gives.
    @Test func theSealedSyntaxAnswersAsTheAppsDoes() throws {
        let sealed = try SQLPreview.syntax.get()
        let whole = corpus.joined(separator: ";\n")
        for text in corpus + [whole] {
            #expect(sealed.tokens(in: text) == appSyntax.tokens(in: text), "tokens of \(text)")
            #expect(sealed.statements(in: text) == appSyntax.statements(in: text), "statements of \(text)")
            #expect(sealed.semanticTokens(in: text) == appSyntax.semanticTokens(in: text), "roles in \(text)")
            #expect((sealed.syntaxError(in: text) == nil) == (appSyntax.syntaxError(in: text) == nil), "whether it parses: \(text)")
            for allowUnparsed in [false, true] {
                let ours = sealed.format(text, options: .standard, allowUnparsed: allowUnparsed), theirs = appSyntax.format(text, options: .standard, allowUnparsed: allowUnparsed)
                #expect(ours.text == theirs.text, "the layout of \(text)")
                #expect(ours.skipped == theirs.skipped && ours.errors.count == theirs.errors.count, "what was left of \(text)")
            }
        }
        let lower = FormatOptions(keywordCase: .lower, indentSize: 2, inlineThreshold: 20)
        #expect(sealed.format(corpus[0], options: lower).text == appSyntax.format(corpus[0], options: lower).text)
    }

    /// What is shown is what Format SQL makes of the text in the app, with the app's
    /// standard options.
    @Test func theTextIsLaidOutAsFormatSQLDoesIt() throws {
        let command = EngineFormatter(syntax: appSyntax)
        // (Without the statement the formatter is known to lay out badly: see below.)
        let statements = corpus.filter { command.guards(for: $0).isEmpty }
        for text in statements + [statements.joined(separator: ";\n") + ";\n", statements.prefix(4).joined(separator: "; ")] {
            let expected: SQLFormatResult = command.format(text, options: SQLFormatOptions.standard)
            let shown = try document(text)
            #expect(shown.text == expected.text, "\(text)")
            #expect(shown.layout == (expected.text == text ? .asWritten : .formatted))
            if shown.layout == .formatted { #expect(shown.leftAsWritten == expected.untouched, "\(text)") }
            #expect(shown.statements == expected.statements)
        }
        let one = try document("select a,b from t where x=1")
        #expect(one.text == "SELECT a, b\nFROM t\nWHERE x = 1")
        #expect(one.layout == .formatted && one.leftAsWritten == 0 && one.statements == 1 && one.lines == 1)
    }

    /// A statement that does not parse, one the formatter would lay out badly and a very
    /// long one are shown as they are written, and are coloured all the same.
    @Test func whatCannotBeLaidOutIsShownAsWrittenAndColoured() throws {
        let long = "select " + (1...4_000).map { "c\($0)" }.joined(separator: ", ") + " from t"
        let text = "select a,b from t;\nselec  broken   from;\nselect a,   from t;\n\(long);\nselect 'never closed"
        let shown = try document(text)
        #expect(shown.layout == .formatted)
        #expect(shown.text.hasPrefix("SELECT a, b\nFROM t;\nselec  broken   from;\nselect a,   from t;\n\(long);\nselect 'never closed"))
        #expect(shown.statements == 5 && shown.leftAsWritten == 4)
        let source = shown.text as NSString
        func role(of word: String) -> SyntaxRole? {
            let place = source.range(of: word)
            return shown.runs.first { $0.range.location == place.location }?.role
        }
        #expect(role(of: "from;") == .keyword)                    // in the statement that does not parse
        #expect(role(of: "select a,   from") == .keyword)
        #expect(role(of: "'never closed") == .string)
        // Nothing to format at all: the text, as it is.
        let broken = try document("selec  broken   from")
        #expect(broken.text == "selec  broken   from" && broken.layout == .asWritten && broken.leftAsWritten == 0 && !broken.runs.isEmpty)
        // Formatted already: the same text.
        let again = try document("SELECT a, b\nFROM t\nWHERE x = 1;\n")
        #expect(again.text == "SELECT a, b\nFROM t\nWHERE x = 1;\n" && again.layout == .asWritten)
    }

    /// The colours are the editor's: its rule for tokens, its second look at keywords that
    /// are names, and DuckDB's own values in light and in dark.
    @Test func theTextIsColouredAsTheEditorColoursIt() throws {
        let shown = try document("select year, upper(s) as y, 'text', 42 -- note\nfrom t where x = 1")
        let source = shown.text as NSString
        /// The role of the stretch that begins where `word` does (a comment's may reach over its line break).
        func role(_ word: String) -> SyntaxRole? {
            let place = source.range(of: word)
            return shown.runs.first { $0.range.location == place.location }?.role
        }
        #expect(role("SELECT") == .keyword && role("FROM") == .keyword && role("WHERE") == .keyword && role("AS") == .keyword)
        #expect(role("year") == nil)                              // a column here: plain, though the tokenizer calls it a keyword
        #expect(role("upper") == .function)
        #expect(role("'text'") == .string && role("42") == .number && role("-- note") == .comment)
        #expect(role("t where") == nil && role("x =") == nil)
        // The same runs the editor paints for this text: tokens by its rule, names taken out.
        let snapshot = SyntaxSnapshot(text: shown.text, syntax: appSyntax)
        var expected = SyntaxColoring.runs(in: snapshot)
        let names = SemanticColoring.doubtfulKeywords(in: shown.text, tokens: snapshot.tokens, syntax: appSyntax).filter(\.isName).map(\.range.lowerBound)
        expected.removeAll { $0.role == .keyword && names.contains($0.range.location) }
        #expect(shown.runs == expected)

        for dark in [false, true] {
            let theme = PreviewTheme(dark: dark), scheme = DuckDBColors.scheme(dark: dark)
            func rgb(_ color: NSColor) -> UInt32 {
                let c = color.usingColorSpace(.sRGB)!
                return UInt32((c.redComponent * 255).rounded()) << 16 | UInt32((c.greenComponent * 255).rounded()) << 8 | UInt32((c.blueComponent * 255).rounded())
            }
            #expect(rgb(theme.color(.keyword)) == scheme.keyword && rgb(theme.color(.string)) == scheme.string && rgb(theme.color(.number)) == scheme.number)
            #expect(rgb(theme.color(.comment)) == scheme.comment && rgb(theme.color(.function)) == scheme.function)
            #expect(rgb(theme.color(.plain)) == scheme.foreground && rgb(theme.background) == scheme.background)
            let text = SQLPreviewViewController.attributed(shown, theme: theme)
            #expect(text.string == shown.text)
            #expect(text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == theme.color(.keyword))
            #expect((text.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.isFixedPitch == true)
        }
    }

    // MARK: never run

    /// A file full of statements that write, read, attach, install, load and change
    /// settings is shown, and nothing has happened: no file was made, and the locked
    /// database is what it was.
    @Test func theTextIsNeverRun() throws {
        let files = try SQLFiles()
        _ = try files.file("secret.txt", "a secret\n")
        let statements = SQLPreviewProbe.hostileStatements(in: files.folder.path)
        let file = try files.file("hostile.sql", statements.joined(separator: ";\n") + ";\n")
        let before = try #require(SQLPreviewProbe.state())
        let shown = try SQLPreview.read(file).get()
        // All of it went through the tokenizer, the parser and the formatter ...
        #expect(shown.statements == statements.count)
        #expect(shown.layout == .formatted && !shown.runs.isEmpty)
        for word in ["COPY", "EXPORT DATABASE", "ATTACH", "INSTALL httpfs", "LOAD spatial", "read_text", "PRAGMA enable_profiling", "SET enable_external_access", "CREATE TABLE made"] {
            #expect(shown.text.contains(word), "\(word) is not shown")
        }
        // ... and none of it ran.
        #expect(files.names == ["hostile.sql", "secret.txt"])
        #expect(SQLPreviewProbe.state() == before)
        #expect(!FileManager.default.fileExists(atPath: "/var/empty/no-extensions") && !FileManager.default.fileExists(atPath: "/var/empty/no-secrets"))
        // The same again, each statement a file of its own, with and without its semicolon.
        for (index, statement) in statements.enumerated() {
            _ = try SQLPreview.read(try files.file("one-\(index).sql", index % 2 == 0 ? statement : statement + ";")).get()
        }
        #expect(SQLPreviewProbe.state() == before)
        #expect(files.names.filter { !$0.hasPrefix("one-") } == ["hostile.sql", "secret.txt"])

        // That the state would show it: a statement that somebody does run changes it.
        #expect(SQLPreviewProbe.refusal(of: "CREATE TABLE made (i INTEGER)") == nil)
        #expect(SQLPreviewProbe.state() != before)
        #expect(SQLPreviewProbe.refusal(of: "DROP TABLE made") == nil)
        #expect(SQLPreviewProbe.state() == before)
    }

    /// And if a statement of the file were run on the preview's database after all: DuckDB
    /// refuses whatever reaches outside of it.
    @Test func theDatabaseBehindItIsLockedDown() throws {
        let files = try SQLFiles()
        _ = try files.file("secret.txt", "a secret\n")
        let before = try #require(SQLPreviewProbe.state())
        for statement in SQLPreviewProbe.hostileStatements(in: files.folder.path) where SQLPreviewProbe.mustBeRefused(statement) {
            #expect(SQLPreviewProbe.refusal(of: statement) != nil, "DuckDB ran: \(statement)")
        }
        #expect(files.names == ["secret.txt"])
        #expect(SQLPreviewProbe.state() == before)
        let settings = try #require(SQLPreviewProbe.state()).split(separator: "\n").filter { $0.hasPrefix("setting ") }
        for wanted in ["setting enable_external_access = false", "setting lock_configuration = true", "setting autoinstall_known_extensions = false",
                       "setting autoload_known_extensions = false", "setting allow_unsigned_extensions = false", "setting temp_directory = "] {
            #expect(settings.contains(Substring(wanted)), "\(wanted)")
        }
    }

    /// The file's name is for the header. The reading has no name to give to DuckDB, and
    /// whatever a file is called, it is shown the same.
    @Test func hostileNamesAreJustNames() throws {
        let files = try SQLFiles()
        let names = ["it's.sql", "a'; ATTACH 'x.duckdb' AS x; --.sql", "semi;colon.sql", "new\nline.sql", "star*.sql", "[a-z].sql", "{a,b}.sql", "quote\"d.sql",
                     "back\\slash.sql", "space and 日本語.sql", "noextension", "ends.parquet.sql", "$(touch x).sql", "%s%n.sql", "bidi\u{202E}lqs.exe.sql"]
        let before = try #require(SQLPreviewProbe.state())
        for name in names {
            let shown = try SQLPreview.read(try files.file(name, "select 1 as one")).get()
            #expect(shown.text == "SELECT 1 AS one", "\(name)")
        }
        #expect(SQLPreviewProbe.state() == before)
        #expect(files.names.count == names.count)
    }

    // MARK: limits

    @Test func aHugeFileShowsItsFirstPartAndSaysSo() throws {
        let files = try SQLFiles()
        let line = "select 'ü', \(String(repeating: "1 + ", count: 20))1;\n"
        let huge = try files.file("huge.sql", String(repeating: line, count: 40_000))            // about 4 MB
        var limits = SQLPreviewLimits()
        limits.bytes = 64 * 1024
        let started = Date()
        let shown = try SQLPreview.read(huge, limits: limits).get()
        #expect(Date().timeIntervalSince(started) < limits.seconds + limits.graceSeconds + 1)
        #expect(shown.isCut && shown.fileSize == line.utf8.count * 40_000)
        #expect(shown.lines == 64 * 1024 / line.utf8.count)                                   // whole lines only
        #expect(shown.statements == shown.lines)
        #expect(SQLPreviewViewController.headerText(shown).contains("the first \(shown.lines) lines") || SQLPreviewViewController.headerText(shown).contains("the first"))
        // The first lines of a file with many short ones.
        limits = SQLPreviewLimits()
        limits.lines = 100
        let many = try SQLPreview.read(try files.file("many.sql", String(repeating: "select 1;\n", count: 1_000)), limits: limits).get()
        #expect(many.isCut && many.lines == 100 && many.statements == 100)
        // Exactly as many lines as the limit: all of it.
        let exact = try SQLPreview.read(try files.file("exact.sql", String(repeating: "select 1;\n", count: 100)), limits: limits).get()
        #expect(!exact.isCut && exact.lines == 100)
        // A cut that falls into a character of several bytes, in a file without a line break.
        limits = SQLPreviewLimits()
        limits.bytes = 1_001
        let wide = try SQLPreview.read(try files.file("wide.sql", "select '" + String(repeating: "日", count: 2_000) + "'"), limits: limits).get()
        #expect(wide.isCut && wide.text.hasPrefix("select '日日") && !wide.text.contains("\u{FFFD}"))
        #expect(wide.text.utf8.count <= 1_001 && wide.text.utf8.count >= 998)
    }

    @Test func aFileOfManyStatements() throws {
        let text = (1...1_500).map { "select \($0) as n, 'row \($0)' from t where x = \($0);" }.joined(separator: "\n")
        var limits = SQLPreviewLimits()
        limits.seconds = 60                                       // (the count is what is held here, not the clock)
        let shown = try document(text, limits: limits)
        #expect(shown.statements == 1_500 && shown.lines == 1_500 && !shown.isCut)
        #expect(shown.layout == .formatted && shown.leftAsWritten == 0)
        #expect(shown.text.hasPrefix("SELECT 1 AS n, 'row 1'\nFROM t\nWHERE x = 1;\nSELECT 2 AS n"))
    }

    @Test func aVeryLongLine() throws {
        // One statement on one line of 200,000 characters, and a second line.
        let long = "select " + String(repeating: "'abcdefgh', ", count: 16_600) + "1 from t;\nselect 2"
        let started = Date()
        let shown = try document(long)
        #expect(Date().timeIntervalSince(started) < 5)
        #expect(shown.statements == 2 && shown.lines == 2)
        #expect(shown.text.hasPrefix("select 'abcdefgh', 'abcdefgh'"))            // too long to lay out: as written
        #expect(shown.text.hasSuffix("SELECT 2") && shown.layout == .formatted && shown.leftAsWritten == 1)
        #expect(shown.runs.count > 16_600)
    }

    @Test func textThatIsNestedVeryDeeply() throws {
        let deep = "select " + String(repeating: "(", count: 50_000) + "1" + String(repeating: ")", count: 50_000)
        let shown = try document(deep)
        #expect(shown.text.hasPrefix("select (((") || shown.text.hasPrefix("SELECT ((("))
        let open = try document("select " + String(repeating: "(", count: 100_000))
        #expect(open.layout == .asWritten)
    }

    /// Calls and lists inside one another, a few kilobytes of them: the grammar's view of such a text takes twice as
    /// long with every level and cannot be ended. It is not asked for: the text is shown, coloured by its tokens,
    /// and the next preview finds DuckDB free. (Nine lambdas in one another kept it busy for ten seconds, thirty for
    /// longer than anybody waits, and every preview after it was shown without colours.)
    @Test func aTextNestedDeeperThanTheGrammarAnswersInTimeIsShownAllTheSame() throws {
        for depth in [9, 30, 150] {
            let lambdas = "select " + String(repeating: "list_transform([1], x -> ", count: depth) + "x" + String(repeating: ")", count: depth) + " as year"
            let started = Date()
            let shown = try document(lambdas + ";\nselect a,b from t")
            #expect(Date().timeIntervalSince(started) < 2, "\(Date().timeIntervalSince(started)) s at \(depth)")
            #expect(shown.statements == 2 && !shown.runs.isEmpty && shown.layout != .tookTooLong, "\(shown.layout) at \(depth)")
            #expect(shown.text.hasSuffix("SELECT a, b\nFROM t"))
            // (Free, or held for a moment by a preview of another suite that runs beside this one: not kept.)
            #expect(SQLPreview.turn.lock(before: Date().addingTimeInterval(2)))
            SQLPreview.turn.unlock()
        }
    }

    @Test func whenTheTimeIsUpTheTextIsShownAsWritten() throws {
        var limits = SQLPreviewLimits()
        limits.seconds = 0
        limits.graceSeconds = 2
        let started = Date()
        let shown = try document("select a,b from t;\nselect 2", limits: limits)
        #expect(Date().timeIntervalSince(started) < 2.5)
        #expect(shown.layout == .tookTooLong && shown.text == "select a,b from t;\nselect 2" && shown.leftAsWritten == 0)
        #expect(SQLPreviewViewController.headerText(shown).hasSuffix("shown as written"))
        // The next preview has its own time.
        #expect(try document("select a,b from t").text == "SELECT a, b\nFROM t")
    }

    /// DuckDB does not answer in time (here: another preview has it): the text, without colours.
    @Test func whenDuckDBDoesNotComeBackTheTextIsShownWithoutColours() throws {
        var limits = SQLPreviewLimits()
        limits.seconds = 0.1
        limits.graceSeconds = 0.2
        SQLPreview.turn.lock()
        let started = Date()
        let outcome = Result { try document("select a,b from t", limits: limits) }
        SQLPreview.turn.unlock()
        let shown = try outcome.get()
        #expect(Date().timeIntervalSince(started) < 2)
        #expect(shown.text == "select a,b from t" && shown.runs.isEmpty && shown.statements == nil && shown.layout == .tookTooLong)
        #expect(SQLPreviewViewController.headerText(shown).hasPrefix("1 line · "))
        // (The one that waited ends by itself; the next preview is whole again.)
        for _ in 0..<100 where (try? document("select a,b from t"))?.layout != .formatted { Thread.sleep(forTimeInterval: 0.05) }
        #expect(try document("select a,b from t").text == "SELECT a, b\nFROM t")
    }

    // MARK: not text

    @Test func whatIsNotTextEndsInASentence() throws {
        let files = try SQLFiles()
        func read(_ name: String, _ bytes: [UInt8]) throws -> Result<SQLPreviewDocument, SQLPreviewError> { SQLPreview.read(try files.file(name, Data(bytes))) }
        #expect(try read("binary.sql", [0x53, 0x51, 0x4C, 0x00, 0x01, 0x02, 0xFF]) == .failure(.notText))
        #expect(try read("sqlite.sql", Array("SQLite format 3".utf8) + [0] + [UInt8](repeating: 7, count: 4_000)) == .failure(.notText))
        #expect(try read("random.sql", (0..<5_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 129) | 0x80 }) == .failure(.notText))
        #expect(try read("empty.sql", []) == .failure(.empty))
        #expect(try read("mark-only.sql", [0xEF, 0xBB, 0xBF]) == .failure(.empty))
        #expect(SQLPreview.read(files.folder.appendingPathComponent("missing.sql")) == .failure(.notAFile))
        #expect(SQLPreview.read(files.folder) == .failure(.notAFile))
        let dangling = files.folder.appendingPathComponent("dangling.sql")
        try FileManager.default.createSymbolicLink(atPath: dangling.path, withDestinationPath: "/nonexistent/x.sql")
        #expect(SQLPreview.read(dangling) == .failure(.notAFile))
        for error in [SQLPreviewError.notText, .empty, .notAFile, .engine("x")] { #expect(error.sentence.hasSuffix(".") || error.sentence.hasSuffix("x")) }
    }

    @Test func wideTextWithoutItsMarkIsReadWhereItCanBeTold() throws {
        let files = try SQLFiles()
        // Every second byte a zero, the others plain letters: sixteen bits a character, in either order.
        for encoding in [String.Encoding.utf16LittleEndian, .utf16BigEndian] {
            let wide = try SQLPreview.read(try files.file("bare-\(encoding.rawValue).sql", "select 1 as x;\r\nselect 2;\r\n".data(using: encoding)!)).get()
            #expect(wide.text == "SELECT 1 AS x;\nSELECT 2;\n" && wide.statements == 2)
        }
        // Longer than is read: cut at a whole character, and said to be cut.
        let long = String(repeating: "select 1;\n", count: 400).data(using: .utf16LittleEndian)!
        var limits = SQLPreviewLimits()
        limits.bytes = 1_001
        let cut = try SQLPreview.read(try files.file("long.sql", long), limits: limits).get()
        #expect(cut.isCut && cut.text.hasPrefix("SELECT 1;\nSELECT 1;") && !cut.text.unicodeScalars.contains("\u{0}"))
        // Zeros elsewhere, or other things than plain letters between them: not told, and not text.
        #expect(SQLPreview.read(try files.file("zeros.sql", Data([0x53, 0x00, 0x45, 0x00, 0x00, 0x00]))) == .failure(.notText))
        #expect(SQLPreview.read(try files.file("codes.sql", Data([0x01, 0x00, 0x02, 0x00, 0x03, 0x00]))) == .failure(.notText))
        #expect(SQLPreview.read(try files.file("odd.sql", Data([0x53, 0x00, 0x45, 0x00, 0x4C]))) == .failure(.notText))
    }

    @Test func textInOtherShapesIsRead() throws {
        let files = try SQLFiles()
        // UTF-8 with its mark, UTF-16 with its mark (both byte orders), Windows line ends.
        let marked = try SQLPreview.read(try files.file("marked.sql", Data([0xEF, 0xBB, 0xBF]) + Data("select 1".utf8))).get()
        #expect(marked.text == "SELECT 1")
        for encoding in [String.Encoding.utf16LittleEndian, .utf16BigEndian] {
            let mark: [UInt8] = encoding == .utf16LittleEndian ? [0xFF, 0xFE] : [0xFE, 0xFF]
            let wide = try SQLPreview.read(try files.file("wide-\(encoding.rawValue).sql", Data(mark) + "select 'ü🦆' as x".data(using: encoding)!)).get()
            #expect(wide.text == "SELECT 'ü🦆' AS x")
        }
        // A one-byte encoding: Latin 1, and the one of Windows with its quotes and its euro.
        let latin = try SQLPreview.read(try files.file("latin1.sql", Data(Array("select 'caf".utf8) + [0xE9] + Array("'".utf8)))).get()
        #expect(latin.text == "SELECT 'café'")
        let older = try SQLPreview.read(try files.file("cp1252.sql", Data(Array("select 1 -- ".utf8) + [0x93, 0x80, 0x94, 0x20, 0x96]))).get()
        #expect(older.text == "SELECT 1 -- “€” –")
        let windows = try SQLPreview.read(try files.file("windows.sql", "select 1;\r\nselect 2;\r\n")).get()
        #expect(windows.text == "SELECT 1;\nSELECT 2;\n" && windows.lines == 2 && windows.statements == 2)
        // Only comments, only white space: the text.
        let comments = try SQLPreview.read(try files.file("comments.sql", "-- nothing here\n/* at all */\n")).get()
        #expect(comments.text == "-- nothing here\n/* at all */\n" && comments.statements == 0 && comments.runs.count == 2 && comments.layout == .asWritten)
        #expect(try SQLPreview.read(try files.file("blank.sql", "\n\n  \n")).get().statements == 0)
        // What would make a line read in another order than it is written is made visible.
        let bidi = try SQLPreview.read(try files.file("bidi.sql", "select 'a\u{202E}b' -- \u{2066}x\u{2069}")).get()
        #expect(bidi.text == "SELECT 'a\u{FFFD}b' -- \u{FFFD}x\u{FFFD}")
        // A link is followed to its file.
        let link = files.folder.appendingPathComponent("link.sql")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: files.folder.appendingPathComponent("marked.sql"))
        #expect(try SQLPreview.read(link).get().text == "SELECT 1")
    }
}

@MainActor
@Suite(.serialized) struct SQLPreviewViewTests {
    private func read(_ text: String) throws -> Result<SQLPreviewDocument, SQLPreviewError> {
        let files = try SQLFiles()
        return SQLPreview.read(try files.file("query.sql", text))
    }

    @Test func theControllerShowsTheTextAndALineAboutTheFile() throws {
        let controller = SQLPreviewViewController()
        controller.show(try read("select a,b from t where x=1;\nselect 'two';\n"), name: "query.sql")
        #expect(controller.textView.string == "SELECT a, b\nFROM t\nWHERE x = 1;\nSELECT 'two';\n")
        #expect(controller.header.stringValue.hasPrefix("query.sql   2 statements · 2 lines · "))
        #expect(controller.header.stringValue.hasSuffix(" · formatted"))
        #expect(controller.message.isHidden)
        #expect(!controller.textView.isEditable && controller.textView.isSelectable && !controller.textView.isRichText)
        #expect(controller.textView.font?.isFixedPitch == true || (controller.textView.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.isFixedPitch == true)
        // Lines are not wrapped, and the view scrolls both ways.
        #expect(controller.textView.textContainer?.widthTracksTextView == false && controller.textView.isHorizontallyResizable)
        #expect(controller.textView.enclosingScrollView?.hasHorizontalScroller == true && controller.textView.enclosingScrollView?.hasVerticalScroller == true)
        // Selecting works; typing does not change the text.
        controller.textView.setSelectedRange(NSRange(location: 0, length: 6))
        #expect((controller.textView.string as NSString).substring(with: controller.textView.selectedRange()) == "SELECT")
        controller.textView.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        #expect(controller.textView.string.hasPrefix("SELECT a, b"))
    }

    @Test func aFileThatIsNotTextShowsASentenceAndNoText() throws {
        let controller = SQLPreviewViewController()
        controller.show(.failure(.notText), name: "binary.sql")
        #expect(!controller.message.isHidden && controller.message.stringValue == "This file is not text, so it cannot be shown as SQL.")
        #expect(controller.textView.string.isEmpty && controller.header.stringValue.isEmpty)
        // And back to text when the next file is fine.
        controller.show(try read("select 1"), name: "fine.sql")
        #expect(controller.message.isHidden && controller.textView.string == "SELECT 1")
        #expect(controller.header.stringValue.hasPrefix("fine.sql   1 statement · 1 line · "))
    }

    @Test func markupAndAddressesInTheTextAreDrawnAsTheyAreWritten() throws {
        let controller = SQLPreviewViewController()
        let text = "SELECT '<b>bold</b> <a href=\"file:///etc/passwd\">x</a> https://example.org' AS markup"
        controller.show(try read(text), name: "<i>name</i>.sql")
        #expect(controller.textView.string == text)
        let storage = try #require(controller.textView.textStorage)
        var other = false
        storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length)) { attributes, _, _ in
            if !Set(attributes.keys).isSubset(of: [.font, .foregroundColor]) { other = true }
        }
        #expect(!other)                                           // a font and a colour, no link, no attachment
        #expect(controller.header.stringValue.hasPrefix("<i>name</i>.sql   "))
    }

    /// In the header the file's name is one line of plain text, cut, with nothing that changes direction.
    @Test func theNameInTheHeaderIsOneLine() throws {
        let controller = SQLPreviewViewController()
        controller.show(try read("select 1"), name: "bidi\u{202E}lqs.exe\nsecond line " + String(repeating: "x", count: 500) + ".sql")
        #expect(controller.header.stringValue.hasPrefix("bidi\u{FFFD}lqs.exe⏎second line xxx"))
        #expect(controller.header.stringValue.count < 160)
    }

    @Test func aPictureInLightAndInDark() throws {
        var pictures: [Data] = []
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let controller = SQLPreviewViewController()
            controller.show(try read("select a, 'text', 42 from t -- note"), name: "query.sql")
            let png = try #require(controller.png(size: NSSize(width: 700, height: 300), appearance: appearance))
            #expect(NSBitmapImageRep(data: png)?.pixelsWide ?? 0 >= 700)
            pictures.append(png)
        }
        #expect(pictures[0] != pictures[1])
    }

    @Test func whichPreviewAFileGets() throws {
        let files = try SQLFiles()
        #expect(PreviewKind.of(try files.file("query.sql", "select 1")) == .sql)
        #expect(PreviewKind.of(try files.file("noextension", "select 1")) == .sql)
        #expect(PreviewKind.of(try files.file("really-parquet.sql", "PAR1 and so on")) == .parquet)
        #expect(PreviewKind.of(try files.file("called.parquet", "id,name\n")) == .parquet)
        #expect(PreviewKind.of(files.folder.appendingPathComponent("missing.sql")) == .sql)
        #expect(PreviewKind.of(files.folder.appendingPathComponent("missing.PARQUET")) == .parquet)
    }
}
