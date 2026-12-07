// The width of a character in a window is a whole number of pixels.
//
// SwiftTerm 1.11.2 places text by the font's own character width, and draws the lines of a
// table (the box-drawing characters, which it draws itself, crisp and joined) stepping from
// cell to cell by that width rounded to whole pixels. A font's width is rarely a whole
// number of pixels: SF Mono at 14 points is 8.654 points wide, 17.31 pixels on a Retina
// screen, and the lines came every 17. Lines and text parted by a third of a pixel per
// column, two characters at column 120 ("spacing between text and lines is off", the
// owner, of build 2.0.1.5; at 13 points, the default until build 2.0.1.3, it was 0.07
// pixels per column, half a character at column 120).
//
// So the window uses the font at the size nearest to the one in the settings at which a
// character is a whole number of pixels wide: 13.75 points for 14 on a Retina screen. Text
// and lines are then on one grid, and every character sits on whole pixels.
// Tests/LauncherCoreTests/DrawingTests.swift draws both and measures.
import Foundation

public enum CellGrid {
    /// - Parameters:
    ///   - wanted: the size in the settings, in points.
    ///   - scale: pixels per point of the screen the window is on.
    ///   - advance: the width of a character of the font at a size, in points.
    public static func fontSize(wanted: Double, scale: Double, advance: (Double) -> Double) -> Double {
        let natural = advance(wanted) * scale
        guard wanted > 0, scale > 0, natural > 0 else { return wanted }
        let pixels = max(1, natural.rounded())
        var size = wanted * pixels / natural
        // (A font's width need not grow evenly with its size: looked at again, a few times.)
        for _ in 0..<4 {
            let got = advance(size) * scale
            if got <= 0 || abs(got - pixels) < 0.001 { break }
            size *= pixels / got
        }
        return size
    }
}
