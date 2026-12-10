// The cards of a tab's earlier results (ResultStackView.swift): what a card says of its result.
import AppKit
import Testing
@testable import DuckDB
@testable import Workbench

@Suite @MainActor struct TheCardsOfEarlierResults {
    /// A result that was kept over a relaunch is of another day: its card says which, as its line in the list does.
    /// (It said the time alone: yesterday's result read as one of today.)
    @Test func aCardOfAnotherDaySaysTheDay() throws {
        let zone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_800_000_000)      // 2027-01-15 08:00 UTC
        let entries = [600.0, 86_400.0, 9 * 86_400.0].map { age in
            ResultEntry(sql: "SELECT 1", kind: .select, origin: .run, date: now.addingTimeInterval(-age), elapsed: 0.1, content: .message("done"), trace: nil, bytes: 0)
        }
        let rows = entries.map { ResultListRow(title: $0.title, summary: $0.summary, time: ResultHistory.dated($0.date, now: now, timeZone: zone), isPinned: false, isExpired: false, isViewed: false) }
        #expect(rows.map(\.time) == ["07:50", "yesterday 08:00", "6 Jan 08:00"])
        let stack = ResultStackView()
        stack.show(entries, rows: rows, viewed: nil, hasNewerPreview: false, pinsExceedBudget: false)
        #expect(stack.cardDetailsForChecks == ["done · 07:50", "done · yesterday 08:00", "done · 6 Jan 08:00"])
        #expect(stack.cardLabelsForChecks.map { $0.hasSuffix(", yesterday 08:00") } == [false, true, false], "\(stack.cardLabelsForChecks)")
    }

    /// Everything that can be done with an earlier result is in its line of the list (the "…" button and
    /// Query > Earlier Results), where the keyboard and VoiceOver reach it, and among a card's actions for VoiceOver.
    @Test func everyActionOnAnEarlierResultIsInTheListAndAmongACardsActions() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let entries = (0..<3).map { index in
            ResultEntry(sql: "SELECT \(index)", kind: .select, origin: .run, date: now, elapsed: 0.1, content: index == 2 ? .expired : .message("done"), trace: nil, bytes: 0)
        }
        entries[1].isPinned = true
        let rows = entries.map { ResultListRow(title: $0.title, summary: $0.summary, time: "08:00", isPinned: $0.isPinned, isExpired: $0.isExpired, isViewed: false) }
        var chosen: [String] = [], done: [String] = []
        let items = ResultStackView.listItems(for: entries, rows: rows, choose: { chosen.append($0.sql) }, perform: { done.append("\($0) \($1.sql)") })
        #expect(items.count == 3)
        for (index, item) in items.enumerated() {
            let menu = try #require(item.submenu, "the line of an entry has no menu of its own")
            let titles = menu.items.map { $0.isSeparatorItem ? "-" : $0.title }
            #expect(titles == ["Show", "-", "Run Again", "Copy SQL", "Insert SQL into Editor", "-", index == 1 ? "Unpin" : "Pin", "Remove"], "\(titles)")
            // (The rows of an expired one cannot be pinned: there are none.)
            #expect(menu.items[6].isEnabled == (index != 2))
            for sub in menu.items where !sub.isSeparatorItem && sub.isEnabled { _ = sub.target?.perform(sub.action, with: sub) }
            // A click on the line itself still shows the entry.
            _ = item.target?.perform(item.action, with: item)
        }
        #expect(chosen == ["SELECT 0", "SELECT 0", "SELECT 1", "SELECT 1", "SELECT 2", "SELECT 2"], "\(chosen)")
        #expect(done == ["rerun SELECT 0", "copySQL SELECT 0", "insertSQL SELECT 0", "togglePin SELECT 0", "remove SELECT 0",
                         "rerun SELECT 1", "copySQL SELECT 1", "insertSQL SELECT 1", "togglePin SELECT 1", "remove SELECT 1",
                         "rerun SELECT 2", "copySQL SELECT 2", "insertSQL SELECT 2", "remove SELECT 2"], "\(done)")

        let stack = ResultStackView()
        done = []
        stack.perform = { done.append("\($0) \($1.sql)") }
        stack.show(entries, rows: rows, viewed: nil, hasNewerPreview: false, pinsExceedBudget: false)
        let names = stack.cardActionNamesForChecks
        #expect(names == [["Run Again", "Copy SQL", "Insert SQL into Editor", "Pin", "Remove"], ["Run Again", "Copy SQL", "Insert SQL into Editor", "Unpin", "Remove"],
                          ["Run Again", "Copy SQL", "Insert SQL into Editor", "Remove"]], "\(names)")
        stack.performCardActionForChecks("Remove", card: 1)
        stack.performCardActionForChecks("Pin", card: 0)
        #expect(done == ["remove SELECT 1", "togglePin SELECT 0"], "\(done)")
        // The button's menu is that list, with the ways to clear after it.
        #expect(stack.listMenu().items.prefix(3).allSatisfy { $0.submenu != nil })
    }
}
