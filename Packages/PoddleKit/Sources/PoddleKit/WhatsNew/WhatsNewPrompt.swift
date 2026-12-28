import Foundation
import Observation

/// When the What's new tour comes up (WhatsNew.swift has what's in it).
///
/// - Once per launch it works out what's new: the newest release notes this version has, if you
///   haven't seen them, then any Chef requests that shipped since you last looked. Poddle owns
///   the one popup, so ChefKit's own sheet is switched off (PoddleApp.installChef).
/// - It waits until Poddle's in front and idle on Up Next (the app's WhatsNewDirector says
///   when). If that doesn't happen this launch, it's next launch. It never touches playback.
/// - Closing it any way marks it seen. A fresh install has seen everything already.
/// - Chef's pages are for whoever was signed in when it asked: they go when the account changes.
/// - Settings' "What's new" plays the latest release's pages again, any time.
///
/// One of these lives for the app's run; tests make a new one for a new launch.
@MainActor
@Observable
public final class WhatsNewPrompt {
    /// The tour's life this launch. Every move it can make is in `after(_:)`, and nothing else
    /// changes it.
    public enum Phase: Equatable, Sendable {
        /// Hasn't looked yet.
        case notChecked
        /// Asking Chef what's shipped.
        case checking
        /// Something's new, waiting for Up Next to be idle.
        case waitingForIdle(WhatsNewTour)
        case showing(WhatsNewTour)
        /// Seen, or nothing new: nothing more this launch, apart from a replay.
        case finished

        public enum Event: Equatable, Sendable {
            case startCheck
            /// What's new, or nil if nothing is.
            case found(WhatsNewTour?)
            case idle
            /// Settings' "What's new".
            case replay(WhatsNewTour)
            /// Skip, Done, a swipe down or a tap outside.
            case dismiss
            /// Someone signed in or out: what's left to show without Chef's pages, or nil.
            case accountChanged(WhatsNewTour?)
        }

        /// Where the tour goes on `event`, or nil if that isn't a move it can make from here.
        public func after(_ event: Event) -> Phase? {
            switch (self, event) {
            case (.notChecked, .startCheck): .checking
            case (.checking, .found(let tour?)): .waitingForIdle(tour)
            case (.checking, .found(nil)): .finished
            case (.waitingForIdle(let tour), .idle): .showing(tour)
            case (.showing, .dismiss): .finished
            case (.waitingForIdle, .accountChanged(let tour?)): .waitingForIdle(tour)
            case (.waitingForIdle, .accountChanged(nil)): .finished
            // One at a time: a replay never stacks on a tour that's showing.
            case (.showing, .replay): nil
            case (_, .replay(let tour)): .showing(tour)
            default: nil
            }
        }
    }

    /// How long Up Next has to be idle before the tour comes up, so it doesn't land mid-tap or
    /// while something else is about to open.
    public static let settleDelay = Duration.milliseconds(1_500)
    /// How often to look again while something else is in the way.
    public static let recheckDelay = Duration.milliseconds(500)
    /// Longest to wait for Chef before going on without it (it's asked again next launch).
    public static let chefTimeoutMs = 8_000

    static let seenKey = "whatsNew.seen"

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let releases: [WhatsNewRelease]
    @ObservationIgnored private let appVersion: String
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let chefTimeoutMs: Int
    /// Asks Chef what shipped after a time (ms), or nil when it can't. Set once the app knows
    /// who's signed in; without it the tour has no Chef pages.
    @ObservationIgnored public var fetchChefShipped: (@Sendable (_ sinceMs: Double) async -> [ChefShippedRequest]?)?

    public private(set) var phase: Phase = .notChecked
    /// Nil until `noteLaunch`, which has to know whether this is a fresh install.
    public private(set) var seen: WhatsNewSeen?
    /// It came up by itself this launch, so the rating popup waits for another day (one popup).
    public private(set) var shownThisSession = false
    /// This launch is a fresh install's first: nothing comes up by itself, even a Chef request
    /// that ships before they get past signing in.
    @ObservationIgnored private var isFirstLaunch = false
    /// Goes up on each account change, so Chef's answer for the last person is never shown.
    @ObservationIgnored private var accountChanges = 0

    /// Debug only: show the tour whatever's been seen (`-PoddleWhatsNew YES`), start on a page
    /// (`-PoddleWhatsNewPage 3`, from 1), and add a made-up Chef request (`-PoddleFakeChefShipped YES`).
    public var isForced = false
    public var startPage = 0
    public var hasFakeChefRequest = false
    /// Never comes up by itself (sample data, screenshot runs); Settings can still play it.
    public var isAutomaticOff = false

    public init(defaults: UserDefaults = .standard,
                releases: [WhatsNewRelease] = WhatsNewPrompt.listBundledReleases(),
                appVersion: String = WhatsNewPrompt.getAppVersion(),
                now: @escaping () -> Date = Date.init,
                chefTimeoutMs: Int = WhatsNewPrompt.chefTimeoutMs,
                fetchChefShipped: (@Sendable (_ sinceMs: Double) async -> [ChefShippedRequest]?)? = nil) {
        self.defaults = defaults
        self.releases = releases
        self.appVersion = appVersion
        self.now = now
        self.chefTimeoutMs = chefTimeoutMs
        self.fetchChefShipped = fetchChefShipped
    }

    /// The tour on screen, if it's up.
    public var tourOnScreen: WhatsNewTour? {
        if case .showing(let tour) = phase { tour } else { nil }
    }

    public var isWaitingForIdle: Bool {
        if case .waitingForIdle = phase { true } else { false }
    }

    /// The tour may still come up by itself this launch, or did: the rating popup waits for
    /// another launch, so there's only ever one popup.
    public var holdsRatingPopup: Bool {
        shownThisSession || phase == .checking || isWaitingForIdle
    }

    /// Settings' row: whether there are notes to play again.
    public var hasLatestRelease: Bool { WhatsNewRules.findLatestRelease(in: releases, appVersion: appVersion) != nil }

    /// The version whose notes Settings would play.
    public var latestReleaseVersion: String? { WhatsNewRules.findLatestRelease(in: releases, appVersion: appVersion)?.version }

    /// Once per launch, before anything else on this device's saved settings has run: on a
    /// fresh install everything so far counts as seen.
    public func noteLaunch(isFreshInstall: Bool) {
        guard seen == nil else { return }
        let stored = defaults.data(forKey: Self.seenKey).flatMap { try? JSONDecoder().decode(WhatsNewSeen.self, from: $0) }
        let chefKitSeenAtMs = defaults.object(forKey: WhatsNewRules.chefKitSeenKey) as? Double
        let start = WhatsNewRules.getSeenAtLaunch(
            stored: stored, chefKitSeenAtMs: chefKitSeenAtMs, isFreshInstall: isFreshInstall,
            appVersion: appVersion, nowMs: nowMs
        )
        seen = start
        isFirstLaunch = stored == nil && isFreshInstall
        if stored == nil { save(start) }
    }

    /// Works out what's new, once per launch. Does nothing until `noteLaunch`.
    public func check() async {
        guard let seen, phase == .notChecked, !isAutomaticOff || isForced else { return }
        send(.startCheck)
        guard !isFirstLaunch || isForced else {
            send(.found(nil))
            return
        }
        // Forced (screenshots) shows the newest notes, even before the version's been bumped.
        let release = isForced
            ? WhatsNewRules.findLatestRelease(in: releases, appVersion: "\(Int.max)")
            : WhatsNewRules.findUnseenRelease(in: releases, appVersion: appVersion, seenVersion: seen.version)
        let chefSinceMs = isForced ? 0 : seen.chefShippedAtMs ?? nowMs
        let asked = accountChanges
        var requests = await fetchChefShippedInTime(sinceMs: chefSinceMs)
        if asked != accountChanges { requests = nil }
        if hasFakeChefRequest {
            // Instead of what Chef said, so screenshots always show the same page.
            requests = [ChefShippedRequest(id: "fake", text: "Sleep can now stop at the end of a chapter.", shippedAtMs: nowMs)]
        }
        let chefPages = WhatsNewRules.listChefPages(requests ?? [], after: chefSinceMs)
        send(.found(WhatsNewRules.findTour(
            release: release, chefPages: chefPages,
            chefSeenUpToMs: WhatsNewRules.findChefSeenUpTo(requests ?? [], after: chefSinceMs)
        )))
    }

    /// Up Next has been idle long enough: up it comes, if it's waiting.
    public func noteIdle() {
        guard send(.idle) else { return }
        shownThisSession = true
    }

    /// Settings' "What's new": the latest release's pages, straight away.
    public func replayLatest() {
        guard let release = WhatsNewRules.findLatestRelease(in: releases, appVersion: appVersion),
              let tour = WhatsNewRules.findTour(release: release, chefPages: [], chefSeenUpToMs: nil) else { return }
        startPage = 0
        send(.replay(tour))
    }

    /// Gone, any way: everything it showed is seen.
    public func dismiss() {
        guard let tour = tourOnScreen else { return }
        send(.dismiss)
        guard !isForced, let seen else { return }
        let next = WhatsNewRules.getSeenAfterDismissing(tour, seen: seen, appVersion: appVersion)
        self.seen = next
        save(next)
    }

    /// Someone signed in or out, or their account was deleted. A tour that's up is closed and seen;
    /// one still waiting keeps its release notes and loses what Chef told the last person.
    public func noteAccountChange() {
        accountChanges += 1
        dismiss()
        guard case .waitingForIdle(let tour) = phase else { return }
        send(.accountChanged(tour.withoutChefPages))
    }

    @discardableResult
    private func send(_ event: Phase.Event) -> Bool {
        guard let next = phase.after(event) else { return false }
        phase = next
        return true
    }

    private func save(_ seen: WhatsNewSeen) {
        if let data = try? JSONEncoder().encode(seen) { defaults.set(data, forKey: Self.seenKey) }
    }

    private var nowMs: Double { now().timeIntervalSince1970 * 1000 }

    /// Chef's answer, or nil if there's no Chef, it failed or it took too long. The wait ends at
    /// the timeout even if the fetch never returns: it isn't waited for, just cancelled.
    private func fetchChefShippedInTime(sinceMs: Double) async -> [ChefShippedRequest]? {
        guard let fetch = fetchChefShipped else { return nil }
        let timeoutMs = chefTimeoutMs
        let answer = FirstAnswer()
        return await withCheckedContinuation { continuation in
            answer.start(continuation)
            let fetching = Task { answer.give(await fetch(sinceMs)) }
            Task {
                try? await Task.sleep(for: .milliseconds(timeoutMs))
                answer.give(nil)
                fetching.cancel()
            }
        }
    }

    /// Hands back whichever answer comes first, once.
    private nonisolated final class FirstAnswer: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<[ChefShippedRequest]?, Never>?

        func start(_ continuation: CheckedContinuation<[ChefShippedRequest]?, Never>) {
            lock.withLock { self.continuation = continuation }
        }

        func give(_ requests: [ChefShippedRequest]?) {
            let waiting = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume(returning: requests)
        }
    }

    // MARK: The bundled notes

    public nonisolated static func listBundledReleases() -> [WhatsNewRelease] {
        guard let url = Bundle.module.url(forResource: "whats-new", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [] }
        return WhatsNewRules.listReleases(from: data)
    }

    public nonisolated static func getAppVersion(bundle: Bundle = .main) -> String {
        bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }
}
