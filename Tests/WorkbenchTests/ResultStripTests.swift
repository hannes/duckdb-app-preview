// The strip of earlier results where it has less room than cards: which cards it shows, and
// what the list beside it says of every entry. Without a screen: the widths are numbers.
import Foundation
import Testing
import DuckDBEngine
import DuckDBEngineMock
@testable import Workbench

@Suite @MainActor struct TheStripOfResults {
    /// A button that is 20 wide alone and 40 with a number beside it.
    private func button(_ hidden: Int) -> Double { hidden == 0 ? 20 : 40 }

    private func fit(_ width: Double, _ cards: [Double], viewed: Int? = nil) -> ResultStripFit {
        ResultStrip.fit(width: width, cards: cards, viewed: viewed, spacing: 5, button: button)
    }

    @Test func everyCardIsShownWhileAllOfThemFit() {
        // Three cards of 100 with 5 before each, 5 before the button and its 20: 340.
        #expect(fit(340, [100, 100, 100]) == ResultStripFit(shown: [0, 1, 2], hidden: 0, viewedIsHidden: false))
        #expect(fit(2_000, [100, 100, 100], viewed: 2) == ResultStripFit(shown: [0, 1, 2], hidden: 0, viewedIsHidden: false))
        #expect(fit(500, []) == ResultStripFit(shown: [], hidden: 0, viewedIsHidden: false))
    }

    @Test func aCardThatDoesNotFitWhollyIsNotShown() {
        // One point short: the third card goes, and the button says so, which makes it wider.
        #expect(fit(339, [100, 100, 100]) == ResultStripFit(shown: [0, 1], hidden: 1, viewedIsHidden: false))
        // Two cards and the wider button take 255.
        #expect(fit(255, [100, 100, 100]) == ResultStripFit(shown: [0, 1], hidden: 1, viewedIsHidden: false))
        #expect(fit(254, [100, 100, 100]) == ResultStripFit(shown: [0], hidden: 2, viewedIsHidden: false))
        // Cards are as wide as what they say: the newest ones come first, whatever their widths.
        #expect(fit(305, [60, 190, 60, 60]) == ResultStripFit(shown: [0, 1], hidden: 2, viewedIsHidden: false))
        // No room for any card: the button alone is left, beside "Latest".
        #expect(fit(100, [100, 100, 100]) == ResultStripFit(shown: [], hidden: 3, viewedIsHidden: false))
        #expect(fit(0, [100]) == ResultStripFit(shown: [], hidden: 1, viewedIsHidden: false))
    }

    @Test func theEntryOnScreenKeepsACardAfterTheNewestOnes() {
        let cards = Array(repeating: 100.0, count: 12)
        // Room for four: the three newest and the one on screen, the ninth.
        #expect(fit(465, cards, viewed: 8) == ResultStripFit(shown: [0, 1, 2, 8], hidden: 8, viewedIsHidden: false))
        // One that fits anyway stays where it is.
        #expect(fit(465, cards, viewed: 2) == ResultStripFit(shown: [0, 1, 2, 3], hidden: 8, viewedIsHidden: false))
        #expect(fit(465, cards, viewed: nil) == ResultStripFit(shown: [0, 1, 2, 3], hidden: 8, viewedIsHidden: false))
        // Room for one: it is the one on screen.
        #expect(fit(150, cards, viewed: 8) == ResultStripFit(shown: [8], hidden: 11, viewedIsHidden: false))
        // A wide card on screen takes the room of two narrow ones.
        #expect(fit(360, [100, 100, 100, 100, 190], viewed: 4) == ResultStripFit(shown: [0, 4], hidden: 3, viewedIsHidden: false))
        // Room for none: the button has to say that the entry on screen is in its list.
        #expect(fit(100, cards, viewed: 8) == ResultStripFit(shown: [], hidden: 12, viewedIsHidden: true))
        // An entry that is not in the list is no entry on screen.
        #expect(fit(465, cards, viewed: 12) == ResultStripFit(shown: [0, 1, 2, 3], hidden: 8, viewedIsHidden: false))
    }

    @Test func theListHasEveryEntryNewestFirstWithItsMarks() async throws {
        let (engine, model) = try await mockWindow()
        model.resultBudget.limit = nil
        let tab = try #require(model.selectedTab)
        for text in ["SELECT * FROM orders", "-- title: Every customer\nSELECT * FROM customers", "INSERT INTO notes VALUES (1)", "SELECT * FROM nope", "SELECT * FROM customers"] {
            tab.text = text
            tab.run(spans(engine, text))
            await tab.waitForRun()
        }
        let history = tab.history
        history.setPinned(history.entries[3], true)
        history.view(history.entries[2])
        // A budget that the pinned result fills: the oldest one, which nobody looks at, gives its rows back.
        model.resultBudget.limit = EstimatedResultSizing().approximateBytes(of: try #require(history.entries[3].slot?.base))
        let rows = history.listRows(timeZone: TimeZone(identifier: "UTC")!)
        #expect(rows.map(\.title) == ["SELECT customers", "SELECT nope", "INSERT notes", "Every customer", "SELECT orders"])
        #expect(rows.map(\.summary) == ["5K rows", "error", "42 rows inserted", "5K rows", "1M rows, expired"])
        #expect(rows.map(\.isPinned) == [false, false, false, true, false])
        #expect(rows.map(\.isExpired) == [false, false, false, false, true])
        #expect(rows.map(\.isViewed) == [false, false, true, false, false])
        // The time is the one the cards and the line over an older result use.
        #expect(rows.allSatisfy { $0.time.count == 5 && $0.time.contains(":") })
        #expect(rows[4].text == "SELECT orders — 1M rows, expired · \(rows[4].time)")
        #expect(rows[3].spoken == "Every customer, 5K rows, \(rows[3].time), pinned")
        #expect(rows[2].spoken == "INSERT notes, 42 rows inserted, \(rows[2].time), shown")

        history.view(nil)
        #expect(history.listRows().allSatisfy { !$0.isViewed })
        history.clear(includingPinned: true)
        #expect(history.listRows().isEmpty)
        await model.close()
    }

    @Test func anEntryOfAnEarlierDaySaysWhichDay() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var clock = now.addingTimeInterval(-86_400)
        let history = ResultHistory(now: { clock })
        history.add(sql: "CREATE TABLE trips (id INTEGER)", kind: .create, origin: .run, elapsed: 0.01, content: .message("Table created"), trace: nil)
        clock = now
        history.add(sql: "INSERT INTO trips VALUES (1)", kind: .insert, origin: .run, elapsed: 0.01, content: .message("1 row inserted"), trace: nil)
        let rows = history.listRows(timeZone: TimeZone(identifier: "UTC")!)
        #expect(rows.map(\.text) == ["INSERT trips — 1 row inserted · 08:00", "CREATE trips — Table created · yesterday 08:00"])
    }
}
