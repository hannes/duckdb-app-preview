// The short overview that a preview shows where it has little room (the Finder's preview
// pane, some 200 points each way), without Quick Look and without a window on screen: that a
// hosted preview has the size it is given and no other, which of its two faces shows at which
// size and that it changes when the size does, what the overview says for a database, a
// Parquet file and a SQL file, that only whole lines are in it, and what VoiceOver is told.
//
// The previews are hosted by PreviewHostViewController, the controller the extension's own
// class is, so what is tested is what the system is given.
import AppKit
import Foundation
import Testing
@testable import DatabasePreview
@testable import ParquetPreview
@testable import QuickLookViews
@testable import SQLPreview

@MainActor
@Suite(.serialized) struct CompactPreviewTests {
    /// The three sizes of a pane, in points.
    static let panes = [NSSize(width: 200, height: 190), NSSize(width: 260, height: 240), NSSize(width: 320, height: 400)]

    static let shop = [
        "CREATE TABLE customers(id INTEGER PRIMARY KEY, name VARCHAR)",
        "INSERT INTO customers SELECT i, 'customer ' || i FROM range(1200) t(i)",
        "CREATE TABLE orders(id BIGINT PRIMARY KEY, customer_id INTEGER, total DECIMAL(10,2))",
        "INSERT INTO orders SELECT i, i % 1200, i / 7 FROM range(48000) t(i)",
        "CREATE SCHEMA analytics",
        "CREATE TABLE analytics.daily(day DATE, orders INTEGER)",
        "INSERT INTO analytics.daily SELECT DATE '2024-01-01' + i::INTEGER, i FROM range(366) t(i)",
        "CREATE VIEW big_spenders AS SELECT * FROM customers WHERE id < 10",
    ]

    private func host(_ file: URL, scratch: URL, size: NSSize) -> (PreviewHostViewController, NSWindow) {
        let host = PreviewHostViewController()
        host.scratchRoot = scratch
        host.readsInline = true
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentViewController = host
        window.setContentSize(size)
        host.prepare(file) { _ in }
        host.view.layoutSubtreeIfNeeded()
        return (host, window)
    }

    private func sqlFile(in files: Databases, lines: Int = 40) throws -> URL {
        let file = files.folder.appendingPathComponent("report.sql")
        let text = (1...lines).map { "select \($0) as n, 'row \($0)' as name from orders where id = \($0);" }.joined(separator: "\n")
        try text.write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    private var parquet: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/sample.parquet") }

    @Test func theThresholdIsWhereTheFullLayoutStillReads() {
        #expect(PreviewSizing.isCompact(NSSize(width: 200, height: 190)) && PreviewSizing.isCompact(NSSize(width: 320, height: 400)))
        #expect(PreviewSizing.isCompact(NSSize(width: 900, height: 200)) && PreviewSizing.isCompact(NSSize(width: 300, height: 900)))
        #expect(!PreviewSizing.isCompact(NSSize(width: PreviewSizing.width, height: PreviewSizing.height)))
        #expect(!PreviewSizing.isCompact(NSSize(width: 900, height: 560)))
    }

    /// The fault that left the Finder's pane empty: a preview asked for a size of its own,
    /// and AppKit held its view to that inside a pane a quarter as large.
    @Test func aHostedPreviewHasTheSizeItIsGivenAndNoOther() throws {
        let files = try Databases()
        let database = try files.duckdb("shop.duckdb", Self.shop)
        let sqlite = try files.sqlite("library.sqlite", "CREATE TABLE books(id INTEGER PRIMARY KEY, title TEXT); INSERT INTO books VALUES (1, 'one'), (2, 'two');")
        let sql = try sqlFile(in: files)
        for file in [database, sqlite, parquet, sql] {
            for size in Self.panes + [NSSize(width: 900, height: 560), NSSize(width: 1_300, height: 900)] {
                let (host, window) = host(file, scratch: files.scratch, size: size)
                let content = try #require(host.content)
                #expect(host.view.frame.size == size && content.view.frame.size == size, "\(file.lastPathComponent) at \(size)")
                #expect(window.frame.size == size)
                #expect(host.preferredContentSize == .zero && content.preferredContentSize == .zero)
                #expect(host.isCompact == PreviewSizing.isCompact(size))
                // A picture has the size too, in whole pixels of it.
                let png = try #require(host.png(size: size, appearance: .aqua))
                let picture = try #require(NSBitmapImageRep(data: png))
                #expect(picture.size == size)
            }
        }
    }

    @Test func theFaceChangesWhenTheSizeDoes() throws {
        let files = try Databases()
        let file = try files.duckdb("shop.duckdb", Self.shop)
        let (host, window) = host(file, scratch: files.scratch, size: NSSize(width: 900, height: 560))
        let controller = try #require(host.content as? DatabasePreviewViewController)
        #expect(!host.isCompact && controller.faces.compact.isHidden && !controller.faces.full.isHidden)
        // (The table of rows and the statement are parts of the preview: small as they may be, they stay.)
        #expect(!controller.rowsController.isCompact && !controller.definitionController.isCompact)
        for (size, compact) in [(NSSize(width: 200, height: 190), true), (NSSize(width: 700, height: 500), false), (NSSize(width: 700, height: 250), true),
                                (NSSize(width: 479, height: 500), true), (NSSize(width: 480, height: 320), false)] {
            window.setContentSize(size)
            host.view.layoutSubtreeIfNeeded()
            #expect(host.view.frame.size == size)
            #expect(host.isCompact == compact && controller.faces.compact.isHidden == !compact && controller.faces.full.isHidden == compact, "at \(size)")
            #expect(!controller.rowsController.isCompact)
        }
    }

    @Test func aDatabaseIsItsKindAndItsTablesWithTheirRows() throws {
        let files = try Databases()
        let file = try files.duckdb("shop.duckdb", Self.shop)
        let (host, _) = host(file, scratch: files.scratch, size: Self.panes[0])
        let content = try #require(host.compact)
        #expect(content.headline == "DuckDB database · 3 tables · 1 view" && content.sentence == nil && content.code == nil)
        let thousands = NumberFormatter.localizedString(from: 48_000, number: .decimal), hundreds = NumberFormatter.localizedString(from: 1_200, number: .decimal)
        // The largest first, the main schema without its name, the views last.
        #expect(content.items == [.init(name: "orders", value: "\(thousands) rows"), .init(name: "customers", value: "\(hundreds) rows"),
                                  .init(name: "analytics.daily", value: "366 rows"), .init(name: "big_spenders", value: "view")])
        #expect(content.lines(in: Self.panes[1]) == ["DuckDB database · 3 tables · 1 view", "orders  \(thousands) rows", "customers  \(hundreds) rows", "analytics.daily  366 rows", "big_spenders  view"])

        let sqlite = try files.sqlite("library.sqlite", """
            CREATE TABLE authors(id INTEGER PRIMARY KEY, name TEXT);
            CREATE TABLE books(id INTEGER PRIMARY KEY, title TEXT);
            INSERT INTO books VALUES (1, 'one'), (2, 'two'), (3, 'three');
            INSERT INTO authors VALUES (1, 'a');
            CREATE VIEW recent AS SELECT * FROM books;
            """)
        let (second, _) = self.host(sqlite, scratch: files.scratch, size: Self.panes[0])
        let other = try #require(second.compact)
        #expect(other.headline == "SQLite database · 2 tables · 1 view")
        #expect(other.items == [.init(name: "books", value: "3 rows"), .init(name: "authors", value: "1 row"), .init(name: "recent", value: "view")])

        let empty = try files.duckdb("empty.duckdb", ["CREATE TABLE t(i INTEGER)", "DROP TABLE t"])
        let (third, _) = self.host(empty, scratch: files.scratch, size: Self.panes[0])
        #expect(third.compact?.lines(in: Self.panes[0]) == ["DuckDB database · 0 tables", "No tables and no views"])
    }

    @Test func whatDoesNotFitIsCountedAndNoLineIsCutThrough() throws {
        let files = try Databases()
        let file = try files.duckdb("many.duckdb", (0..<60).map { "CREATE TABLE t\(String(format: "%02d", $0))(i INTEGER)" })
        let (host, _) = host(file, scratch: files.scratch, size: Self.panes[0])
        let content = try #require(host.compact)
        #expect(content.items.count == 60)
        for size in Self.panes + [NSSize(width: 200, height: 60), NSSize(width: 470, height: 1_200)] {
            let lines = CompactOverviewView.layout(content, in: size, dark: false)
            // Every line is inside the view, whole, and none is on another.
            for (index, line) in lines.enumerated() {
                #expect(line.frame.minY >= 0 && line.frame.maxY <= size.height && line.frame.minX >= 0 && line.frame.maxX <= size.width, "line \(index) at \(size)")
                if index > 0 { #expect(line.frame.minY >= lines[index - 1].frame.maxY) }
            }
            let listed = lines.filter { $0.right != nil || $0.plain.hasPrefix("t") }.count
            if listed < 60 {
                #expect(lines.last?.plain == (listed == 0 ? "60 in all" : "and \(60 - listed) more"), "at \(size)")
            } else {
                #expect(lines.count == 61)
            }
            #expect(lines.first?.plain == "DuckDB database · 60 tables")
        }
        // A view too small for a line shows none, and does not fail.
        #expect(CompactOverviewView.layout(content, in: NSSize(width: 30, height: 20), dark: false).isEmpty)
        // Tables that the reader did not list count too.
        var cut = content
        cut.items = Array(cut.items.prefix(3))
        cut.unlisted = 57
        #expect(cut.lines(in: NSSize(width: 300, height: 900)).last == "and 57 more")
    }

    @Test func aParquetFileIsItsSizeAndItsColumns() throws {
        let files = try Databases()
        for size in Self.panes {
            let (host, _) = host(parquet, scratch: files.scratch, size: size)
            #expect(host.isCompact)
            #expect(host.compact?.lines(in: size) == ["3 rows × 3 columns", "id  BIGINT", "name  VARCHAR", "even  BOOLEAN"])
        }
        // Columns that were not read are counted.
        let wide = ParquetPreviewTable(columns: (0..<200).map { ParquetPreviewColumn(name: "c\($0)", typeName: "INTEGER", isNumber: true) }, columnCount: 2_000, rows: [], rowCount: 1_500_000, fileSize: 1, seconds: 0)
        let content = ParquetPreviewViewController.compact(.success(wide))
        let lines = content.lines(in: Self.panes[0])
        let million = NumberFormatter.localizedString(from: 1_500_000, number: .decimal), thousands = NumberFormatter.localizedString(from: 2_000, number: .decimal)
        #expect(lines.first == "\(million) rows × \(thousands) columns" && lines[1] == "c0  INTEGER")
        let listed = lines.count - 2
        #expect(lines.last == "and \(NumberFormatter.localizedString(from: NSNumber(value: 2_000 - listed), number: .decimal)) more")
        // A file that cannot be read says so, in the middle.
        let broken = files.folder.appendingPathComponent("broken.parquet")
        try Data("PAR1 and nothing of a Parquet file after it".utf8).write(to: broken)
        let (host, _) = host(broken, scratch: files.scratch, size: Self.panes[0])
        let sentence = try #require(host.compact?.sentence)
        #expect(!sentence.isEmpty && host.compact?.lines(in: Self.panes[0]) == [sentence])
    }

    @Test func aSQLFileIsItsFirstLinesInTheEditorsColours() throws {
        let files = try Databases()
        let file = try sqlFile(in: files)
        let (host, _) = host(file, scratch: files.scratch, size: Self.panes[0])
        let controller = try #require(host.content as? SQLPreviewViewController)
        let document = try #require(controller.shown)
        let content = try #require(host.compact)
        #expect(content.code == document && content.headline.isEmpty)
        let all = document.text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        for size in Self.panes {
            let lines = CompactOverviewView.layout(content, in: size, dark: false)
            #expect(lines.count >= 8 && lines.count < all.count, "at \(size)")
            #expect(lines.map(\.plain) == Array(all.prefix(lines.count)))
            for line in lines { #expect(line.frame.maxY <= size.height) }
            // Small and monospaced, with the colours of the full preview.
            let first = try #require(lines.first?.left)
            let font = try #require(first.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
            #expect(font.isFixedPitch && font.pointSize == 10)
            let keyword = try #require(first.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
            #expect(keyword == PreviewTheme(dark: false).color(.keyword))
        }
        #expect(CompactOverviewView.layout(content, in: Self.panes[0], dark: true).first?.left.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == PreviewTheme(dark: true).color(.keyword))
        // The statements are shown, not run: there is no table called orders anywhere.
        #expect(document.statements == 40)
    }

    @Test func voiceOverIsToldAllOfItAndOnlyTheFaceThatShows() throws {
        let files = try Databases()
        let file = try files.duckdb("many.duckdb", (0..<30).map { "CREATE TABLE t\(String(format: "%02d", $0))(i INTEGER)" })
        let (host, window) = host(file, scratch: files.scratch, size: Self.panes[0])
        let controller = try #require(host.content as? DatabasePreviewViewController)
        let overview = controller.faces.compact
        #expect(overview.isAccessibilityElement() && overview.accessibilityRole() == .staticText)
        let spoken = try #require(overview.accessibilityValue() as? String)
        // More than is drawn: the lines that had no room are read too.
        #expect(spoken.hasPrefix("DuckDB database · 30 tables\nt00, 0 rows\n") && spoken.contains("t29, 0 rows"))
        #expect(controller.faces.full.isHidden)
        window.setContentSize(NSSize(width: 900, height: 560))
        host.view.layoutSubtreeIfNeeded()
        #expect(overview.isHidden && !controller.faces.full.isHidden)
        // A sentence is the whole of it.
        let other = files.folder.appendingPathComponent("not.duckdb")
        try Data("nothing of a database".utf8).write(to: other)
        let (second, _) = self.host(other, scratch: files.scratch, size: Self.panes[0])
        let sentence = try #require(second.compact?.sentence)
        #expect(((second.content as? DatabasePreviewViewController)?.faces.compact.accessibilityValue() as? String) == sentence)
    }

    /// DUCKDB_APP_QUICKLOOK_SHOTS=<folder> swift test --filter thePicturesOfTheOverview
    /// writes pane-<what>-<width>x<height>-<light|dark>.png there. Without it nothing is written.
    @Test func thePicturesOfTheOverview() throws {
        let files = try Databases()
        let target = ProcessInfo.processInfo.environment["DUCKDB_APP_QUICKLOOK_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let subjects: [(String, URL)] = [("duckdb", try files.duckdb("shop.duckdb", Self.shop)), ("parquet", parquet), ("sql", try sqlFile(in: files))]
        for (name, file) in subjects {
            for size in Self.panes {
                for (appearance, word) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
                    let (host, _) = host(file, scratch: files.scratch, size: size)
                    let png = try #require(host.png(size: size, appearance: appearance))
                    let picture = try #require(NSBitmapImageRep(data: png))
                    #expect(picture.size == size)
                    // Not an empty box: the picture has more than its ground in it.
                    var colours = Set<UInt32>()
                    for x in stride(from: 0, to: picture.pixelsWide, by: 3) {
                        for y in stride(from: 0, to: picture.pixelsHigh, by: 3) {
                            guard let colour = picture.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                            colours.insert(UInt32(colour.redComponent * 15) << 8 | UInt32(colour.greenComponent * 15) << 4 | UInt32(colour.blueComponent * 15))
                        }
                    }
                    #expect(colours.count >= 3, "\(name) at \(size), \(word)")
                    if let target {
                        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                        try png.write(to: target.appendingPathComponent("pane-\(name)-\(Int(size.width))x\(Int(size.height))-\(word).png"))
                    }
                }
            }
        }
    }
}
