import Foundation
import Testing
@testable import PoddleKit

/// The rating rules: 3 happy moments on 2 days, a 90-day cooldown, the card a week after first
/// launch, never both in one session, and a closed card stays closed.
@MainActor
@Suite struct ReviewPromptTests {
    final class Clock {
        var now = Date(timeIntervalSince1970: 1_780_000_000)
        func advance(days: Double) { now += days * 86_400 }
    }

    let clock = Clock()
    let defaults: UserDefaults
    var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    init() {
        let name = "ReviewPromptTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
    }

    func makePrompt() -> ReviewPrompt {
        let clock = clock
        return ReviewPrompt(defaults: defaults, calendar: calendar, now: { clock.now })
    }

    /// Three moments: two today, one tomorrow.
    func threeMomentsOnTwoDays(_ prompt: ReviewPrompt) {
        prompt.recordHappyMoment()
        prompt.recordHappyMoment()
        clock.advance(days: 1)
        prompt.recordHappyMoment()
    }

    @Test func threeMomentsOnOneDayIsNotEnough() {
        let prompt = makePrompt()
        for _ in 0..<5 { prompt.recordHappyMoment() }
        #expect(!prompt.rulesMet)
        #expect(!prompt.shouldRequestReview)
    }

    @Test func twoMomentsOnTwoDaysIsNotEnough() {
        let prompt = makePrompt()
        prompt.recordHappyMoment()
        clock.advance(days: 1)
        prompt.recordHappyMoment()
        #expect(!prompt.shouldRequestReview)
    }

    @Test func threeMomentsOnTwoDaysAsks() {
        let prompt = makePrompt()
        threeMomentsOnTwoDays(prompt)
        #expect(prompt.shouldRequestReview)
    }

    @Test func asksOnlyAfterANewMoment() {
        let prompt = makePrompt()
        threeMomentsOnTwoDays(prompt)
        prompt.didRequestReview()
        clock.advance(days: 200)
        // Next launch, long past the cooldown, but nothing new has happened.
        #expect(!makePrompt().shouldRequestReview)
    }

    @Test func waitsNinetyDaysBetweenRequests() {
        let prompt = makePrompt()
        threeMomentsOnTwoDays(prompt)
        prompt.didRequestReview()

        clock.advance(days: 89)
        var later = makePrompt()
        later.recordHappyMoment()
        #expect(!later.shouldRequestReview)

        clock.advance(days: 1)
        later = makePrompt()
        #expect(later.isPending)
        #expect(later.shouldRequestReview)
    }

    @Test func neverAsksTwiceInASession() {
        let prompt = makePrompt()
        threeMomentsOnTwoDays(prompt)
        prompt.didRequestReview()
        // Even if the cooldown were somehow over (the clock jumps), not again this launch.
        clock.advance(days: 100)
        prompt.recordHappyMoment()
        #expect(!prompt.shouldRequestReview)
    }

    @Test func cardWaitsAWeekFromFirstLaunch() {
        let prompt = makePrompt()
        threeMomentsOnTwoDays(prompt)
        #expect(prompt.cardState == .notYetEligible)
        #expect(!prompt.showsCard)

        clock.advance(days: 6)
        let week = makePrompt()
        #expect(week.cardState == .showing)
        #expect(week.showsCard)
    }

    @Test func cardNeedsTheSameMomentsAsThePopup() {
        let prompt = makePrompt()
        clock.advance(days: 30)
        prompt.recordHappyMoment()
        prompt.recordHappyMoment()
        #expect(prompt.cardState == .notYetEligible)
        clock.advance(days: 1)
        prompt.recordHappyMoment()
        #expect(prompt.showsCard)
    }

    @Test func cardHidesInTheSessionThePopupWasAskedFor() {
        _ = makePrompt()
        clock.advance(days: 10)
        let prompt = makePrompt()
        threeMomentsOnTwoDays(prompt)
        #expect(prompt.cardState == .showing)
        prompt.didRequestReview()
        #expect(!prompt.showsCard)
        // The next launch shows it again.
        #expect(makePrompt().showsCard)
    }

    @Test func dismissedStaysDismissed() {
        _ = makePrompt()
        clock.advance(days: 10)
        let prompt = makePrompt()
        threeMomentsOnTwoDays(prompt)
        #expect(prompt.send(.closed))
        #expect(prompt.cardState == .dismissed)
        #expect(!prompt.showsCard)

        clock.advance(days: 400)
        let later = makePrompt()
        for _ in 0..<5 { later.recordHappyMoment(); clock.advance(days: 1) }
        #expect(later.cardState == .dismissed)
        #expect(!later.send(.becameEligible))
        #expect(!later.send(.wroteReview))
        #expect(!later.showsCard)
    }

    @Test func eitherButtonEndsTheCard() {
        #expect(ReviewCardState.showing.after(.wroteReview) == .reviewed)
        #expect(ReviewCardState.showing.after(.sentFeedback) == .sentFeedback)
        for end in [ReviewCardState.dismissed, .reviewed, .sentFeedback] {
            for event in [ReviewCardState.Event.becameEligible, .closed, .wroteReview, .sentFeedback, .accountDeleted] {
                #expect(end.after(event) == nil)
            }
        }
    }

    @Test func ratingFromSettingsMeansNoCard() {
        let prompt = makePrompt()
        #expect(prompt.send(.wroteReview))
        clock.advance(days: 10)
        let later = makePrompt()
        threeMomentsOnTwoDays(later)
        #expect(!later.showsCard)
    }

    @Test func milestonesCountOnceEach() {
        let prompt = makePrompt()
        prompt.noteStats(year: 2026, currentStreakDays: 2, savedSeconds: 1_000)
        #expect(prompt.moments.isEmpty)
        // A 7-day streak and 5 hours saved arrive together: one moment.
        prompt.noteStats(year: 2026, currentStreakDays: 7, savedSeconds: 5 * 3600)
        #expect(prompt.moments.count == 1)
        prompt.noteStats(year: 2026, currentStreakDays: 8, savedSeconds: 6 * 3600)
        #expect(prompt.moments.count == 1)
        // A broken streak climbing back to 7 isn't new.
        prompt.noteStats(year: 2026, currentStreakDays: 7, savedSeconds: 6 * 3600)
        #expect(prompt.moments.count == 1)
        prompt.noteStats(year: 2026, currentStreakDays: 14, savedSeconds: 6 * 3600)
        #expect(prompt.moments.count == 2)
        // A new year's saved hours start again.
        prompt.noteStats(year: 2027, currentStreakDays: 14, savedSeconds: 3600)
        #expect(prompt.moments.count == 3)
    }

    @Test func deletingTheAccountForgetsItsListeningButNotThatWeAsked() {
        let prompt = makePrompt()
        prompt.noteStats(year: 2025, currentStreakDays: 0, savedSeconds: 5 * 3600)
        prompt.noteStats(year: 2026, currentStreakDays: 7, savedSeconds: 3600)
        clock.advance(days: 8)
        prompt.recordHappyMoment()
        #expect(prompt.showsCard)
        prompt.didRequestReview()
        let asked = prompt.lastRequest
        prompt.recordHappyMoment()
        #expect(prompt.isPending)

        prompt.forgetListening()
        for prompt in [prompt, makePrompt()] {
            #expect(prompt.moments.isEmpty)
            #expect(!prompt.isPending)
            #expect(prompt.lastRequest == asked)
            // Their listening earned the card, so it goes too.
            #expect(prompt.cardState == .notYetEligible)
        }
        let left = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("reviewPrompt.") }
        #expect(left.sorted() == ["reviewPrompt.card", "reviewPrompt.firstLaunch", "reviewPrompt.lastRequest"])
        // The next person's own milestones count from the start.
        prompt.noteStats(year: 2026, currentStreakDays: 3, savedSeconds: 0)
        #expect(prompt.moments.count == 1)
    }

    @Test func forcedCardShowsAndCloses() {
        let prompt = makePrompt()
        prompt.forceCard()
        #expect(prompt.showsCard)
        prompt.didRequestReview()
        #expect(prompt.showsCard)
        #expect(prompt.send(.closed))
        #expect(!prompt.showsCard)
    }
}
