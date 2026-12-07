// What the window draws, without a window: SwiftTerm's view is drawn into a bitmap, and where
// things are is read off the pixels. (The app's own view is SwiftTerm's with the font at
// the size CellGrid gives; the font is chosen here as the app chooses it.)
import AppKit
import Foundation
import SwiftTerm
import Testing
@testable import LauncherCore

@MainActor
private struct Drawing {
    let view: TerminalView
    let scale: CGFloat
    let image: NSBitmapImageRep
    let cellWidth: CGFloat
    let cellHeight: CGFloat

    /// The pixels per point SwiftTerm draws its lines for: the main screen's, when there is no window.
    static var screenScale: CGFloat { NSScreen.main?.backingScaleFactor ?? 1 }

    /// The font as the app's windows use it: at the size at which a character is a whole
    /// number of pixels wide.
    static func onTheGrid(_ make: (CGFloat) -> NSFont?, size: CGFloat) -> NSFont? {
        let fitted = CellGrid.fontSize(wanted: Double(size), scale: Double(screenScale)) { size in
            make(CGFloat(size)).map { Double($0.advancement(forGlyph: $0.glyph(withName: "W")).width) } ?? 0
        }
        return make(CGFloat(fitted))
    }

    init(font: NSFont, columns: Int, rows: Int, dark: Bool = true, feed: (TerminalView) -> Void) throws {
        view = TerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 400), font: font)
        view.resize(cols: columns, rows: rows)
        let size = view.getOptimalFrameSize().size
        view.frame = NSRect(origin: .zero, size: NSSize(width: ceil(size.width) + 1, height: ceil(size.height) + 1))
        let scheme = DuckDBColors.scheme(dark: dark)
        func color(_ rgb: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat((rgb >> 16) & 0xff) / 255, green: CGFloat((rgb >> 8) & 0xff) / 255, blue: CGFloat(rgb & 0xff) / 255, alpha: 1)
        }
        view.nativeBackgroundColor = color(scheme.background)
        view.nativeForegroundColor = color(scheme.foreground)
        feed(view)
        // The scale SwiftTerm draws its own lines for: the main screen's when there is no window.
        scale = Self.screenScale
        let bounds = view.bounds
        image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * scale), pixelsHigh: Int(bounds.height * scale),
                                              bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                              colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        image.size = bounds.size
        view.cacheDisplay(in: bounds, to: image)
        cellWidth = font.advancement(forGlyph: font.glyph(withName: "W")).width
        cellHeight = bounds.height / CGFloat(view.getTerminal().rows)
    }

    func write(to path: String) throws {
        try #require(image.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
    }

    /// How far each pixel is from the background (0...3), in the middle band of that row of text.
    private func ink(row: Int) -> [Double] {
        guard let data = image.bitmapData else { return [] }
        let bytesPerRow = image.bytesPerRow
        func pixel(_ x: Int, _ y: Int) -> (Double, Double, Double) {
            let p = data + y * bytesPerRow + x * 4
            return (Double(p[0]) / 255, Double(p[1]) / 255, Double(p[2]) / 255)
        }
        let background = pixel(image.pixelsWide - 1, image.pixelsHigh - 1)
        let top = Int((CGFloat(row) + 0.3) * cellHeight * scale), bottom = Int((CGFloat(row) + 0.7) * cellHeight * scale)
        var columns = [Double](repeating: 0, count: image.pixelsWide)
        for x in 0..<image.pixelsWide {
            for y in top..<max(top + 1, bottom) {
                let c = pixel(x, y)
                columns[x] = max(columns[x], abs(c.0 - background.0) + abs(c.1 - background.1) + abs(c.2 - background.2))
            }
        }
        return columns
    }

    /// The middles (in pixels) of the vertical strokes in that row of text, left to right.
    func strokes(row: Int) -> [Double] {
        let ink = ink(row: row)
        var middles: [Double] = []
        var x = 0
        while x < ink.count {
            guard ink[x] > 0.25 else { x += 1; continue }
            var weight = 0.0, sum = 0.0
            while x < ink.count, ink[x] > 0.05 {
                weight += ink[x]
                sum += ink[x] * (Double(x) + 0.5)
                x += 1
            }
            middles.append(sum / weight)
        }
        return middles
    }
}

/// Build 2.0.1.5 at 14 points: the spacing between text and lines was off. CellGrid has
/// what it was; here it is measured.
@MainActor
@Suite struct TextAndLinesAreOnTheSameGrid {
    private static let fonts: [(String, (CGFloat) -> NSFont?)] = [
        ("the system's monospaced font", { NSFont.monospacedSystemFont(ofSize: $0, weight: .regular) }),
        ("Menlo", { NSFont(name: "Menlo", size: $0) }),
        ("Monaco", { NSFont(name: "Monaco", size: $0) }),
        ("Courier", { NSFont(name: "Courier", size: $0) }),
    ]
    private static let columns = 200

    /// A line with a vertical box line every ten columns, and one with a vertical bar of the
    /// text in the same columns: how far apart the two are at each of them, in pixels.
    private func distances(font: NSFont) throws -> [Double] {
        let drawing = try Drawing(font: font, columns: Self.columns, rows: 3) { view in
            var lines = "", bars = ""
            for column in 0..<Self.columns {
                lines += column % 10 == 0 ? "│" : " "
                bars += column % 10 == 0 ? "|" : " "
            }
            view.feed(text: lines + "\r\n" + bars)
        }
        let lines = drawing.strokes(row: 0), bars = drawing.strokes(row: 1)
        try #require(lines.count == Self.columns / 10 && bars.count == Self.columns / 10, "\(font.fontName) \(font.pointSize): \(lines.count) lines, \(bars.count) bars")
        return zip(lines, bars).map { $0 - $1 }
    }

    @Test func atEverySizeInEveryFont() throws {
        for (name, make) in Self.fonts {
            for size in Int(AppSettings.fontSizes.lowerBound)...Int(AppSettings.fontSizes.upperBound) {
                guard let font = Drawing.onTheGrid(make, size: CGFloat(size)) else { continue }
                // Near the size asked for, and a whole number of pixels wide.
                #expect(abs(font.pointSize - CGFloat(size)) < 1, "\(name) \(size): \(font.pointSize)")
                let width = font.advancement(forGlyph: font.glyph(withName: "W")).width * Drawing.screenScale
                #expect(abs(width - width.rounded()) < 0.01, "\(name) \(size): \(width) pixels")
                // A bar and a line need not be drawn in the very same place in a cell; they must
                // be as far apart at column 190 as at column 0.
                let distances = try distances(font: font)
                let drift = distances.map { abs($0 - distances[0]) }.max() ?? 0
                #expect(drift <= 0.5, "\(name) at \(size) points: text and lines part by \(drift) pixels over \(Self.columns) columns")
            }
        }
    }

    /// What it was like, so that the test above is known to see it: with the font at 14
    /// points as it is, lines and text part by more than a character.
    @Test func withTheFontAsItIsTheyPart() throws {
        let font = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        let width = font.advancement(forGlyph: font.glyph(withName: "W")).width * Drawing.screenScale
        try #require(abs(width - width.rounded()) > 0.2, "this font's character is a whole number of pixels wide here: nothing to see")
        let distances = try distances(font: font)
        let drift = abs((distances.last ?? 0) - distances[0])
        #expect(drift > Double(width), "\(drift) pixels at column 190; a character is \(width) wide")
    }

    @Test func theSizeNearestToTheOneWantedAtWhichACharacterIsWholePixelsWide() {
        // SF Mono: 0.6182 of its size.
        #expect(abs(CellGrid.fontSize(wanted: 14, scale: 2) { $0 * 0.6182 } - 13.749) < 0.001)       // 17 pixels
        #expect(abs(CellGrid.fontSize(wanted: 14, scale: 1) { $0 * 0.6182 } - 14.558) < 0.001)       // 9 pixels
        #expect(abs(CellGrid.fontSize(wanted: 13, scale: 2) { $0 * 0.6182 } - 12.941) < 0.001)       // 16 pixels
        #expect(CellGrid.fontSize(wanted: 10, scale: 2) { $0 * 0.6 } == 10)                          // already whole
        // A font whose width does not grow evenly with its size.
        let uneven = CellGrid.fontSize(wanted: 14, scale: 2) { $0 * 0.6 + 0.3 }
        #expect(abs(((uneven * 0.6 + 0.3) * 2).rounded() - (uneven * 0.6 + 0.3) * 2) < 0.002)
        // Nonsense in, the size asked for out.
        #expect(CellGrid.fontSize(wanted: 14, scale: 2) { _ in 0 } == 14)
        #expect(CellGrid.fontSize(wanted: 14, scale: 0) { $0 * 0.6 } == 14)
        #expect(CellGrid.fontSize(wanted: 1, scale: 1) { $0 * 0.1 } == 10)                           // never less than a pixel
    }

    /// On request (DUCKDB_APP_DRAW=<folder with table.raw, what DuckDB printed>): a table of
    /// DuckDB's as the window draws it and as it drew it before, light and dark, as PNG files.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["DUCKDB_APP_DRAW"] != nil)) func pictures() throws {
        let folder = ProcessInfo.processInfo.environment["DUCKDB_APP_DRAW"] ?? ""
        let output = try Data(contentsOf: URL(fileURLWithPath: folder + "/table.raw"))
        let make: (CGFloat) -> NSFont? = { NSFont.monospacedSystemFont(ofSize: $0, weight: .regular) }
        for size in [13, 14] {
            for (name, font) in [("fixed", Drawing.onTheGrid(make, size: CGFloat(size))), ("before", make(CGFloat(size)))] {
                for dark in [true, false] {
                    let drawing = try Drawing(font: try #require(font), columns: 132, rows: 22, dark: dark) { view in
                        view.installColors(DuckDBColors.scheme(dark: dark).ansi.map { rgb in
                            SwiftTerm.Color(red: UInt16((rgb >> 16) & 0xff) * 257, green: UInt16((rgb >> 8) & 0xff) * 257, blue: UInt16(rgb & 0xff) * 257)
                        })
                        view.feed(byteArray: [UInt8](output)[...])
                    }
                    try drawing.write(to: "\(folder)/table-\(size)pt-\(dark ? "dark" : "light")-\(name).png")
                }
            }
        }
    }
}
