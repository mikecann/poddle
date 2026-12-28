import Foundation
import Observation

/// The Up Next review card's lifecycle. Every allowed move is in `after(_:)`; anything else is
/// refused, so a dismissed card can never come back.
public enum ReviewCardState: String, Sendable, CaseIterable {
    /// Not enough happy moments yet, or Poddle's under a week old on this device.
    case notYetEligible
    /// In Up Next, after the third row.
    case showing
    /// They tapped ✕.
    case dismissed
    /// They tapped "Write a review" (on the card, or "Rate Poddle" in Settings).
    case reviewed
    /// They tapped "Send feedback".
    case sentFeedback

    public enum Event: Sendable {
        /// The rules are met: enough happy moments on enough days, and a week since first launch.
        case becameEligible
        case closed
        case wroteReview
        case sentFeedback
        /// The account whose listening earned the card was deleted.
        case accountDeleted
    }

    /// Where `event` takes the card from here, or nil when that move isn't allowed.
    public func after(_ event: Event) -> ReviewCardState? {
        switch (self, event) {
        case (.notYetEligible, .becameEligible): .showing
        case (.showing, .closed): .dismissed
        case (.showing, .sentFeedback): .sentFeedback
        // Rating from Settings counts too: no card asking for what they've already done.
        case (.notYetEligible, .wroteReview), (.showing, .wroteReview): .reviewed
        // Never answered, and the next person hasn't earned it yet.
        case (.showing, .accountDeleted): .notYetEligible
        default: nil
        }
    }

    public var isFinished: Bool { self == .dismissed || self == .reviewed || self == .sentFeedback }
}

/// When to ask for an App Store rating, and when the Up Next card shows.
///
/// A "happy moment" is an episode played to the end, or a new listening-streak or time-saved
/// milestone. The system popup (`requestReview`) needs 3 of them on 2 different days and 90 days
/// since it last asked; each new moment sets a pending flag, and the app asks the next time it's
/// in front and idle on a main screen. The card needs the same moments plus a week since first
/// launch, and never shows in the session the popup was asked for. Everything but the session
/// lives in UserDefaults.
@MainActor
@Observable
public final class ReviewPrompt {
    public static let writeReviewURL = URL(string: "https://apps.apple.com/app/id6825613455?action=write-review")!
    public static let minimumMoments = 3
    public static let minimumDays = 2
    public static let cooldown: TimeInterval = 90 * 86_400
    public static let cardDelay: TimeInterval = 7 * 86_400
    /// Streak lengths (days) and hours saved this year that count as a happy moment when reached.
    public static let streakMilestones = [3, 7, 14, 30, 60, 100, 200, 365]
    public static let savedHourMilestones = [1, 5, 10, 25, 50, 100, 250, 500]

    public private(set) var cardState: ReviewCardState
    /// The system popup was asked for since launch.
    public private(set) var requestedThisSession = false
    /// DEBUG screenshots: the card shows whatever the rules say (`-PoddleReviewCard YES`).
    public private(set) var cardForced = false
    /// A new happy moment waits for the next good time to ask.
    public private(set) var isPending: Bool

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let calendar: Calendar
    @ObservationIgnored private let now: () -> Date

    private enum Key {
        static let moments = "reviewPrompt.moments"
        static let pending = "reviewPrompt.pending"
        static let lastRequest = "reviewPrompt.lastRequest"
        static let firstLaunch = "reviewPrompt.firstLaunch"
        static let card = "reviewPrompt.card"
        static let streak = "reviewPrompt.streakMilestone"
        static let savedPrefix = "reviewPrompt.savedMilestone."
        static func saved(_ year: Int) -> String { "\(savedPrefix)\(year)" }
    }

    /// Poddle has run on this device before (this was added in 1.0.12). Read it before the first
    /// `ReviewPrompt` of a launch, which records the first launch.
    public static func hasLaunchedBefore(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: Key.firstLaunch) != nil
    }

    public init(defaults: UserDefaults = .standard, calendar: Calendar = .current, now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.calendar = calendar
        self.now = now
        isPending = defaults.bool(forKey: Key.pending)
        cardState = defaults.string(forKey: Key.card).flatMap(ReviewCardState.init(rawValue:)) ?? .notYetEligible
        if defaults.object(forKey: Key.firstLaunch) == nil {
            defaults.set(now().timeIntervalSince1970, forKey: Key.firstLaunch)
        }
        refreshCard()
    }

    // MARK: Happy moments

    /// When each happy moment happened (newest last, the last 50).
    public var moments: [Date] {
        (defaults.array(forKey: Key.moments) as? [Double] ?? []).map(Date.init(timeIntervalSince1970:))
    }


    public func recordHappyMoment() {
        let times = (defaults.array(forKey: Key.moments) as? [Double] ?? []) + [now().timeIntervalSince1970]
        defaults.set(Array(times.suffix(50)), forKey: Key.moments)
        defaults.set(true, forKey: Key.pending)
        isPending = true
        refreshCard()
    }

    /// This year's stats arrived: a streak or time-saved milestone reached since the last look is
    /// one happy moment (however many it passed at once).
    public func noteStats(year: Int, currentStreakDays: Int, savedSeconds: Double) {
        let streak = Self.streakMilestones.last { $0 <= currentStreakDays } ?? 0
        let hours = Self.savedHourMilestones.last { Double($0) * 3600 <= savedSeconds } ?? 0
        var reached = false
        if streak > defaults.integer(forKey: Key.streak) {
            defaults.set(streak, forKey: Key.streak)
            reached = true
        }
        if hours > defaults.integer(forKey: Key.saved(year)) {
            defaults.set(hours, forKey: Key.saved(year))
            reached = true
        }
        if reached { recordHappyMoment() }
    }

    /// An account was deleted: when its episodes ended and the milestones it reached go with it.
    /// What this device has asked, and when, stays, so nobody's asked again too soon.
    public func forgetListening() {
        let saved = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(Key.savedPrefix) }
        for key in [Key.moments, Key.pending, Key.streak] + saved { defaults.removeObject(forKey: key) }
        isPending = false
        send(.accountDeleted)
    }

    /// Enough happy moments, on enough different days.
    public var rulesMet: Bool {
        let moments = moments
        let days = Set(moments.map { calendar.startOfDay(for: $0) })
        return moments.count >= Self.minimumMoments && days.count >= Self.minimumDays
    }

    // MARK: The system popup

    public var lastRequest: Date? {
        defaults.object(forKey: Key.lastRequest) == nil ? nil : Date(timeIntervalSince1970: defaults.double(forKey: Key.lastRequest))
    }

    /// Ask now, if the app's somewhere it can (the caller decides that).
    public var shouldRequestReview: Bool {
        guard isPending, rulesMet, !requestedThisSession else { return false }
        guard let lastRequest else { return true }
        return now().timeIntervalSince(lastRequest) >= Self.cooldown
    }

    public func didRequestReview() {
        defaults.set(now().timeIntervalSince1970, forKey: Key.lastRequest)
        defaults.set(false, forKey: Key.pending)
        isPending = false
        requestedThisSession = true
    }

    // MARK: The card

    public var showsCard: Bool {
        cardState == .showing && (cardForced || !requestedThisSession)
    }

    /// Moves the card on when the rules are met and Poddle's been on this device a week.
    public func refreshCard() {
        guard cardState == .notYetEligible, rulesMet else { return }
        let first = Date(timeIntervalSince1970: defaults.double(forKey: Key.firstLaunch))
        guard now().timeIntervalSince(first) >= Self.cardDelay else { return }
        send(.becameEligible)
    }

    /// Moves the card if `event` is allowed from where it is. False when it isn't.
    @discardableResult
    public func send(_ event: ReviewCardState.Event) -> Bool {
        guard let next = cardState.after(event) else { return false }
        cardState = next
        defaults.set(next.rawValue, forKey: Key.card)
        return true
    }

    /// DEBUG screenshots: show the card now, whatever the rules say. Not saved, so the next
    /// launch without the flag is back to the real state.
    public func forceCard() {
        cardForced = true
        cardState = .showing
    }
}
