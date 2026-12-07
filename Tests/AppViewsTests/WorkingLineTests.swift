// The line that says the app is working (Sources/AppViews/WorkingLineView.swift), without a
// window: what moves is read off the layers' animations, what is said off the view.
import AppKit
import Testing
@testable import AppViews

@MainActor
@Suite struct WorkingLineTests {
    /// A line whose surroundings are the test's: Reduce Motion and whether its window can be seen.
    final class Surroundings { var reduceMotion = false; var seen = true }
    private func line(_ surroundings: Surroundings) -> WorkingLineView {
        WorkingLineView(reduceMotion: { surroundings.reduceMotion }, canBeSeen: { _ in surroundings.seen })
    }
    private func animations(_ line: WorkingLineView) -> [String] { line.movingLayers.flatMap { $0.animationKeys() ?? [] } }

    @Test func whileItWorksTheMarkPulsesAndTheTextIsSwept() {
        let line = line(Surroundings())
        #expect(animations(line).isEmpty)
        line.show("Thinking…")
        #expect(animations(line).sorted() == ["pulse", "pulse", "pulse", "sweep"])
        #expect(line.isMoving)
        // Another step of the same turn changes the words and starts nothing twice.
        line.show("Running the query… 40%")
        #expect(animations(line).count == 4)
        #expect(line.shownText == "Running the query… 40%")
    }

    @Test func withReduceMotionTheLineStandsStill() {
        let surroundings = Surroundings()
        surroundings.reduceMotion = true
        let line = line(surroundings)
        line.show("Thinking…")
        #expect(animations(line).isEmpty)
        #expect(!line.isMoving)
        #expect(line.shownText == "Thinking…")
        // The mark is there, still: three bars of different heights.
        let heights = line.movingLayers.prefix(3).map { $0.transform.m22 }
        #expect(heights == WorkingLineView.stillHeights)
        // Switched off while it works, it moves; switched on again, it stops.
        surroundings.reduceMotion = false
        line.surroundingsChanged()
        #expect(line.isMoving)
        surroundings.reduceMotion = true
        line.surroundingsChanged()
        #expect(animations(line).isEmpty)
    }

    @Test func nothingMovesOnceTheTurnHasEndedOrTheRowIsHidden() {
        let line = line(Surroundings())
        let row = NSStackView(views: [line])
        line.show("Looking at orders…")
        #expect(line.isMoving)
        // The turn ends.
        line.show(nil)
        #expect(animations(line).isEmpty)
        #expect(line.shownText.isEmpty)
        // The row is hidden while the line still says something.
        line.show("Thinking…")
        #expect(line.isMoving)
        row.isHidden = true
        #expect(animations(line).isEmpty)
        row.isHidden = false
        #expect(line.isMoving)
    }

    @Test func nothingMovesWhileTheWindowCannotBeSeen() {
        let surroundings = Surroundings()
        let line = line(surroundings)
        line.show("Thinking…")
        surroundings.seen = false
        line.surroundingsChanged()
        #expect(animations(line).isEmpty)
        surroundings.seen = true
        line.surroundingsChanged()
        #expect(line.isMoving)
        // As the app makes it: a line that is in no window is not seen, and does not move.
        let plain = WorkingLineView(reduceMotion: { false })
        plain.show("Thinking…")
        #expect(!plain.isMoving)
    }

    @Test func theTextIsWhatVoiceOverReads() {
        let line = line(Surroundings())
        line.show("Looking at orders…")
        #expect(line.isAccessibilityElement())
        #expect(line.accessibilityRole() == .staticText)
        #expect(line.accessibilityLabel() == "Looking at orders…")
        // The mark and the two copies of the text are not read by themselves.
        #expect(line.subviews.allSatisfy { !$0.isAccessibilityElement() })
        line.show("Running the query… 40%")
        #expect(line.accessibilityLabel() == "Running the query… 40%")
    }

    @Test func theSweepIsNeverHarderToReadThanTheTextAtRest() {
        typealias C = WorkingLineColours
        func rgb(_ r: Double, _ g: Double, _ b: Double) -> C { C(r / 255, g / 255, b / 255) }
        // The accent colours of macOS, in light and in dark mode.
        let accents: [(String, C, C)] = [
            ("blue", rgb(0, 122, 255), rgb(10, 132, 255)), ("purple", rgb(149, 61, 150), rgb(165, 80, 167)),
            ("pink", rgb(247, 79, 158), rgb(247, 79, 158)), ("red", rgb(224, 56, 62), rgb(255, 82, 87)),
            ("orange", rgb(247, 130, 27), rgb(247, 130, 27)), ("yellow", rgb(255, 199, 38), rgb(255, 199, 38)),
            ("green", rgb(98, 186, 70), rgb(98, 186, 70)), ("graphite", rgb(152, 152, 152), rgb(140, 140, 140)),
        ]
        // Backgrounds: white and the window's grey; in dark mode the window's and a raised one.
        // The label colour is black at 85% (white at 85%), the secondary one at 50% (55%).
        let modes: [(dark: Bool, backgrounds: [C], ink: C, secondary: Double, least: Double)] = [
            (false, [rgb(255, 255, 255), rgb(236, 236, 236)], rgb(0, 0, 0), 0.5, 4.7),
            (true, [rgb(30, 30, 30), rgb(50, 50, 50)], rgb(255, 255, 255), 0.55, 5.9),
        ]
        for mode in modes {
            for background in mode.backgrounds {
                let label = background.mixed(with: mode.ink, share: 0.85)
                let resting = background.mixed(with: mode.ink, share: mode.secondary).contrast(with: background)
                #expect(resting > 3.8)
                for (name, light, dark) in accents {
                    let sweep = C.sweep(accent: mode.dark ? dark : light, label: label)
                    // Every mix of the two on the way is between them, so the weaker of the two is the worst.
                    for step in 0...10 {
                        let between = background.mixed(with: mode.ink, share: mode.secondary).mixed(with: sweep, share: Double(step) / 10)
                        #expect(between.contrast(with: background) >= resting - 0.001, "\(name), \(mode.dark ? "dark" : "light"), step \(step)")
                    }
                    #expect(sweep.contrast(with: background) >= mode.least, "\(name), \(mode.dark ? "dark" : "light")")
                }
            }
        }
    }
}
