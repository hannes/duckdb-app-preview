// A conversation on screen (Sources/AppViews/ConversationScrolling.swift): what stays of it when its turns
// change, and when it follows the end of an answer that arrives.
import Testing
@testable import AppViews

@Suite struct ConversationScrollingTests {
    @Test func aNewQuestionLeavesTheTurnsBeforeItWhereTheyAre() {
        #expect(AskTurnOrder.kept(shown: [1, 2, 3], now: [1, 2, 3, 4]) == 3)
        #expect(AskTurnOrder.kept(shown: [Int](), now: [1, 2]) == 0)
        #expect(AskTurnOrder.kept(shown: [1, 2, 3], now: [1, 2, 3]) == 3)
        // A question that was edited is asked again from there: what came after it goes.
        #expect(AskTurnOrder.kept(shown: [1, 2, 3, 4], now: [1, 2, 5]) == 2)
        // Another conversation, or a new one: nothing stays.
        #expect(AskTurnOrder.kept(shown: [1, 2, 3], now: [7, 2, 3]) == 0)
        #expect(AskTurnOrder.kept(shown: [1, 2, 3], now: [Int]()) == 0)
    }

    @Test func anAnswerIsFollowedUntilThePersonScrollsAwayFromItsEnd() {
        var following = EndFollowing()
        #expect(following.follows)
        // The conversation follows its end by itself: that is no scroll of the person's.
        following.scrolled(to: 1_000, furthest: 1_000, byItself: true)
        #expect(following.follows)
        // The answer grows under a view that stands still: still followed.
        following.scrolled(to: 1_000, furthest: 1_400, byItself: false)
        #expect(following.follows)
        // The person scrolls up to read: it stays there, however much arrives.
        following.scrolled(to: 300, furthest: 1_400, byItself: false)
        #expect(!following.follows)
        following.scrolled(to: 300, furthest: 2_000, byItself: false)
        #expect(!following.follows)
        // Back at the end (or nearly): followed again.
        following.scrolled(to: 1_990, furthest: 2_000, byItself: false)
        #expect(following.follows)
        // Away again, and a new question: the end shows.
        following.scrolled(to: 0, furthest: 2_000, byItself: false)
        #expect(!following.follows)
        following.followAgain()
        #expect(following.follows)
    }
}
