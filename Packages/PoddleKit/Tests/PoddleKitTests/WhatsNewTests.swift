import Foundation
import Testing
@testable import PoddleKit

/// The What's new tour's rules: which release shows, when it's seen, carrying over
/// ChefKit's seen time, adding Chef's shipped requests, never an empty tour, and the rating
/// popup knowing the tour came up.
@MainActor
struct WhatsNewTests {
    private let defaults: UserDefaults
    private let nowMs = 1_790_000_000_000.0

    init() {
        let suite = "WhatsNewTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
    }

    private func release(_ version: String, _ texts: String...) -> WhatsNewRelease {
        WhatsNewRelease(version: version, pages: texts.map { WhatsNewPage(art: .episodeAges, title: $0, text: $0) })
    }

    private var releases: [WhatsNewRelease] { [release("1.0.4", "a", "b"), release("1.0.6", "c"), release("1.0.10", "d")] }

    private func request(_ id: String, at: Double, _ text: String = "Something") -> ChefShippedRequest {
        ChefShippedRequest(id: id, text: text, shippedAtMs: at)
    }

    /// A new launch of the app on the same saved settings, with Chef answering `chef`.
    private func launch(version: String = "1.0.6", chef: [ChefShippedRequest]? = []) -> WhatsNewPrompt {
        let ms = nowMs
        return WhatsNewPrompt(defaults: defaults, releases: releases, appVersion: version,
                              now: { Date(timeIntervalSince1970: ms / 1000) }, fetchChefShipped: { _ in chef })
    }

    // MARK: The bundled data

    @Test func bundledNotesHaveTheThreeUpNextPagesFor1015() throws {
        let latest = try #require(WhatsNewRules.findLatestRelease(in: WhatsNewPrompt.listBundledReleases(), appVersion: "1.0.15"))
        #expect(latest.version == "1.0.15")
        #expect(latest.pages.map(\.art) == [.episodeAges, .queueOrder, .twoPhones])
        #expect(latest.pages[0].title == "See how old each episode is")
        #expect(latest.pages.allSatisfy { !$0.title.isEmpty && !$0.text.isEmpty })
        // No release notes page exists yet, so no link.
        #expect(latest.detailsUrl == nil)
        // 1.0.14 and earlier have nothing to show.
        #expect(WhatsNewRules.findLatestRelease(in: WhatsNewPrompt.listBundledReleases(), appVersion: "1.0.14") == nil)
    }

    @Test func decodesUnknownArtAndEmptyUrl() {
        let json = #"{"releases":[{"version":"2.0","detailsUrl":"","pages":[{"art":"rocket","title":"t","text":"x"}]},{"version":"2.1","detailsUrl":"https://example.com/notes","pages":[]}]}"#
        let decoded = WhatsNewRules.listReleases(from: Data(json.utf8))
        #expect(decoded.count == 2)
        #expect(decoded[0].detailsUrl == nil)
        #expect(decoded[0].pages[0].art == .request)
        #expect(decoded[1].detailsUrl == URL(string: "https://example.com/notes"))
        #expect(WhatsNewRules.listReleases(from: Data("nonsense".utf8)).isEmpty)
    }

    // MARK: Which release

    @Test func comparesVersionsByNumber() {
        #expect(WhatsNewRules.compareVersions("1.0.10", "1.0.9") == 1)
        #expect(WhatsNewRules.compareVersions("1.1", "1.1.0") == 0)
        #expect(WhatsNewRules.compareVersions("1.0.4", "1.0.5") == -1)
    }

    @Test func showsTheNewestReleaseAtOrBelowTheAppVersion() {
        #expect(WhatsNewRules.findUnseenRelease(in: releases, appVersion: "1.0.5", seenVersion: nil)?.version == "1.0.4")
        #expect(WhatsNewRules.findUnseenRelease(in: releases, appVersion: "1.0.9", seenVersion: "1.0.4")?.version == "1.0.6")
        #expect(WhatsNewRules.findUnseenRelease(in: releases, appVersion: "1.0.10", seenVersion: "1.0.4")?.version == "1.0.10")
        #expect(WhatsNewRules.findUnseenRelease(in: releases, appVersion: "1.0.3", seenVersion: nil) == nil)
    }

    @Test func neverShowsAReleaseAlreadySeen() {
        #expect(WhatsNewRules.findUnseenRelease(in: releases, appVersion: "1.0.6", seenVersion: "1.0.6") == nil)
        #expect(WhatsNewRules.findUnseenRelease(in: releases, appVersion: "1.0.7", seenVersion: "1.0.7") == nil)
        #expect(WhatsNewRules.findUnseenRelease(in: [], appVersion: "1.0.7", seenVersion: nil) == nil)
    }

    // MARK: Chef

    @Test func chefPagesAreNewOnesOldestFirstOnceEach() {
        let pages = WhatsNewRules.listChefPages([
            request("b", at: 300, "Second"), request("old", at: 100, "Old"), request("a", at: 200, "First"),
            request("a", at: 200, "First"), request("blank", at: 400, "  "),
        ], after: 150)
        #expect(pages.map(\.text) == ["First", "Second"])
        #expect(pages.allSatisfy { $0.art == .request && $0.title == WhatsNewRules.chefTitle })
    }

    @Test func chefPagesGoAfterTheRelease() throws {
        let chef = WhatsNewRules.listChefPages([request("a", at: 200)], after: 0)
        let tour = try #require(WhatsNewRules.findTour(release: release("1.0.4", "x", "y"), chefPages: chef, chefSeenUpToMs: 500))
        #expect(tour.pages.map(\.text) == ["x", "y", "Something"])
        #expect(tour.chefSeenUpToMs == 500)
    }

    @Test func chefOnlyStillMakesATour() throws {
        let chef = WhatsNewRules.listChefPages([request("a", at: 200)], after: 0)
        let tour = try #require(WhatsNewRules.findTour(release: nil, chefPages: chef, chefSeenUpToMs: 500))
        #expect(tour.pages.count == 1)
    }

    @Test func nothingNewIsNoTour() {
        #expect(WhatsNewRules.findTour(release: nil, chefPages: [], chefSeenUpToMs: 500) == nil)
        #expect(WhatsNewRules.findTour(release: WhatsNewRelease(version: "1.0.4", pages: []), chefPages: [], chefSeenUpToMs: nil) == nil)
    }

    // MARK: Seen

    @Test func freshInstallHasSeenEverything() {
        let seen = WhatsNewRules.getSeenAtLaunch(stored: nil, chefKitSeenAtMs: nil, isFreshInstall: true, appVersion: "1.0.6", nowMs: nowMs)
        #expect(seen == WhatsNewSeen(version: "1.0.6", chefShippedAtMs: nowMs))
    }

    @Test func upgradeCarriesOverChefKitsSeenTime() {
        let seen = WhatsNewRules.getSeenAtLaunch(stored: nil, chefKitSeenAtMs: 42, isFreshInstall: false, appVersion: "1.0.6", nowMs: nowMs)
        #expect(seen == WhatsNewSeen(version: nil, chefShippedAtMs: 42))
        let noChefKit = WhatsNewRules.getSeenAtLaunch(stored: nil, chefKitSeenAtMs: nil, isFreshInstall: false, appVersion: "1.0.6", nowMs: nowMs)
        #expect(noChefKit.chefShippedAtMs == nowMs)
    }

    @Test func storedSeenWins() {
        let stored = WhatsNewSeen(version: "1.0.4", chefShippedAtMs: 7)
        #expect(WhatsNewRules.getSeenAtLaunch(stored: stored, chefKitSeenAtMs: 42, isFreshInstall: true, appVersion: "1.0.6", nowMs: nowMs) == stored)
    }

    @Test func dismissingNeverGoesBackwards() {
        let tour = WhatsNewTour(pages: [WhatsNewPage(art: .request, title: "t", text: "x")], chefSeenUpToMs: 50)
        let seen = WhatsNewRules.getSeenAfterDismissing(tour, seen: WhatsNewSeen(version: "1.0.9", chefShippedAtMs: 80), appVersion: "1.0.6")
        #expect(seen == WhatsNewSeen(version: "1.0.9", chefShippedAtMs: 80))
        let noChef = WhatsNewTour(pages: [WhatsNewPage(art: .request, title: "t", text: "x")], chefSeenUpToMs: nil)
        #expect(WhatsNewRules.getSeenAfterDismissing(noChef, seen: WhatsNewSeen(version: nil, chefShippedAtMs: 5), appVersion: "1.0.6")
            == WhatsNewSeen(version: "1.0.6", chefShippedAtMs: 5))
    }

    // MARK: The lifecycle

    @Test func phaseMovesOnlyTheAllowedWays() {
        let tour = WhatsNewTour(pages: [WhatsNewPage(art: .request, title: "t", text: "x")])
        typealias Phase = WhatsNewPrompt.Phase
        #expect(Phase.notChecked.after(.startCheck) == .checking)
        #expect(Phase.notChecked.after(.idle) == nil)
        #expect(Phase.checking.after(.found(nil)) == .finished)
        #expect(Phase.checking.after(.found(tour)) == .waitingForIdle(tour))
        #expect(Phase.checking.after(.idle) == nil)
        #expect(Phase.waitingForIdle(tour).after(.idle) == .showing(tour))
        #expect(Phase.waitingForIdle(tour).after(.dismiss) == nil)
        #expect(Phase.showing(tour).after(.dismiss) == .finished)
        #expect(Phase.showing(tour).after(.replay(tour)) == nil)
        #expect(Phase.finished.after(.replay(tour)) == .showing(tour))
        #expect(Phase.finished.after(.idle) == nil)
        #expect(Phase.waitingForIdle(tour).after(.accountChanged(nil)) == .finished)
        #expect(Phase.waitingForIdle(tour).after(.accountChanged(tour)) == .waitingForIdle(tour))
        for phase in [Phase.notChecked, .checking, .showing(tour), .finished] { #expect(phase.after(.accountChanged(tour)) == nil) }
    }

    // MARK: Someone else signs in

    @Test func aWaitingTourLosesTheLastPersonsRequests() async throws {
        defaults.set(100.0, forKey: WhatsNewRules.chefKitSeenKey)
        let prompt = launch(chef: [request("a", at: 200, "Something A asked for")])
        prompt.noteLaunch(isFreshInstall: false)
        await prompt.check()
        prompt.noteAccountChange()
        prompt.noteIdle()
        let tour = try #require(prompt.tourOnScreen)
        #expect(tour.pages.map(\.text) == ["c"])
        // Closing it doesn't count A's request as shown.
        prompt.dismiss()
        #expect(prompt.seen?.chefShippedAtMs == 100)
    }

    @Test func aTourOfOnlyTheLastPersonsRequestsNeverShows() async {
        defaults.set(100.0, forKey: WhatsNewRules.chefKitSeenKey)
        let prompt = launch(version: "1.0.3", chef: [request("a", at: 200)])
        prompt.noteLaunch(isFreshInstall: false)
        await prompt.check()
        #expect(prompt.isWaitingForIdle)
        prompt.noteAccountChange()
        #expect(prompt.phase == .finished)
        #expect(!prompt.holdsRatingPopup)
    }

    @Test func aTourThatsUpClosesAsSeen() async {
        defaults.set(100.0, forKey: WhatsNewRules.chefKitSeenKey)
        let prompt = launch(chef: [request("a", at: 200)])
        prompt.noteLaunch(isFreshInstall: false)
        await prompt.check()
        prompt.noteIdle()
        prompt.noteAccountChange()
        #expect(prompt.phase == .finished)
        #expect(prompt.seen == WhatsNewSeen(version: "1.0.6", chefShippedAtMs: 200))
    }

    @Test(.timeLimit(.minutes(1))) func chefsAnswerForTheLastPersonIsIgnored() async throws {
        let asked = Gate(), answer = Gate()
        defer { answer.open() }
        let ms = nowMs
        let prompt = WhatsNewPrompt(defaults: defaults, releases: releases, appVersion: "1.0.6",
                                    now: { Date(timeIntervalSince1970: ms / 1000) }) { _ in
            asked.open()
            await answer.wait()
            return [ChefShippedRequest(id: "a", text: "Something A asked for", shippedAtMs: ms + 1)]
        }
        prompt.noteLaunch(isFreshInstall: false)
        let check = Task { await prompt.check() }
        await asked.wait()
        prompt.noteAccountChange()
        // Still checking: the release's own pages come up for whoever's signed in now.
        #expect(prompt.phase == .checking)
        answer.open()
        await check.value
        prompt.noteIdle()
        let tour = try #require(prompt.tourOnScreen)
        #expect(tour.pages.map(\.text) == ["c"])
        #expect(tour.chefSeenUpToMs == nil)
    }

    @Test func freshInstallNeverShows() async {
        let prompt = launch(chef: [request("a", at: nowMs - 1000)])
        prompt.noteLaunch(isFreshInstall: true)
        await prompt.check()
        #expect(prompt.phase == .finished)
    }

    @Test func upgradeShowsWhenUpNextIsIdleThenNeverAgain() async throws {
        defaults.set(100.0, forKey: WhatsNewRules.chefKitSeenKey)
        let first = launch(chef: [request("old", at: 50), request("new", at: 200, "Dark mode")])
        first.noteLaunch(isFreshInstall: false)
        await first.check()
        #expect(first.isWaitingForIdle)
        #expect(first.tourOnScreen == nil)
        first.noteIdle()
        let tour = try #require(first.tourOnScreen)
        #expect(tour.pages.map(\.text) == ["c", "Dark mode"])
        first.dismiss()
        #expect(first.phase == .finished)

        let second = launch(chef: [request("new", at: 200)])
        second.noteLaunch(isFreshInstall: false)
        await second.check()
        #expect(second.phase == .finished)
    }

    @Test func notDismissedShowsAgainNextLaunch() async {
        let first = launch()
        first.noteLaunch(isFreshInstall: false)
        await first.check()
        #expect(first.isWaitingForIdle)
        // Up Next was never idle this launch.
        let second = launch()
        second.noteLaunch(isFreshInstall: false)
        await second.check()
        #expect(second.isWaitingForIdle)
    }

    @Test func chefFailingStillShowsTheReleaseAndAsksAgainLater() async throws {
        // Seen up to long ago, so a failed fetch that wrongly moved it on to now would hide the
        // request that shipped in between.
        defaults.set(100.0, forKey: WhatsNewRules.chefKitSeenKey)
        let first = launch(chef: nil)
        first.noteLaunch(isFreshInstall: false)
        await first.check()
        first.noteIdle()
        #expect(first.tourOnScreen?.pages.map(\.text) == ["c"])
        first.dismiss()

        let second = launch(chef: [request("a", at: 200)])
        second.noteLaunch(isFreshInstall: false)
        await second.check()
        second.noteIdle()
        #expect(second.tourOnScreen?.pages.map(\.text) == ["Something"])
    }

    @Test func aFreshInstallsFirstLaunchNeverShowsEvenARequestThatShipsAfterIt() async {
        // Opened at launch, signed in ten minutes later, after a request shipped.
        let prompt = launch(chef: [request("later", at: nowMs + 600_000)])
        prompt.noteLaunch(isFreshInstall: true)
        await prompt.check()
        #expect(prompt.phase == .finished)
    }

    @Test func closingMarksChefSeenUpToTheNewestRequestShown() async throws {
        // The server's clock (or a request shipping mid-fetch) is ahead of this device's.
        defaults.set(100.0, forKey: WhatsNewRules.chefKitSeenKey)
        let ahead = request("ahead", at: nowMs + 60_000, "Ahead")
        let first = launch(chef: [ahead])
        first.noteLaunch(isFreshInstall: false)
        await first.check()
        first.noteIdle()
        #expect(first.tourOnScreen?.pages.map(\.text) == ["c", "Ahead"])
        first.dismiss()
        #expect(first.seen?.chefShippedAtMs == nowMs + 60_000)

        let second = launch(chef: [ahead])
        second.noteLaunch(isFreshInstall: false)
        await second.check()
        #expect(second.phase == .finished)
    }

    @Test func nothingNewFromChefLeavesItsSeenTimeAlone() async throws {
        // Seen time comes from the server's own times, never this device's clock.
        defaults.set(100.0, forKey: WhatsNewRules.chefKitSeenKey)
        let first = launch(chef: [])
        first.noteLaunch(isFreshInstall: false)
        await first.check()
        first.noteIdle()
        first.dismiss()
        #expect(first.seen?.chefShippedAtMs == 100)
    }

    @Test(.timeLimit(.minutes(1))) func chefThatNeverAnswersStillShowsTheReleaseInTime() async throws {
        let gate = Gate()
        defer { gate.open() }
        let ms = nowMs
        let prompt = WhatsNewPrompt(defaults: defaults, releases: releases, appVersion: "1.0.6",
                                    now: { Date(timeIntervalSince1970: ms / 1000) }, chefTimeoutMs: 50) { _ in
            // Ignores cancellation, like a request that's hung.
            await gate.wait()
            return [ChefShippedRequest(id: "late", text: "Late", shippedAtMs: ms + 1)]
        }
        prompt.noteLaunch(isFreshInstall: false)
        let started = Date()
        await prompt.check()
        #expect(Date().timeIntervalSince(started) < 5)
        prompt.noteIdle()
        let tour = try #require(prompt.tourOnScreen)
        #expect(tour.pages.map(\.text) == ["c"])
        // Chef didn't answer, so its seen time doesn't move and it's asked again next launch.
        #expect(tour.chefSeenUpToMs == nil)
    }

    /// Something to wait on that only the test can let go of.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        nonisolated func wait() async {
            await withCheckedContinuation { continuation in
                let resumeNow = lock.withLock {
                    if isOpen { return true }
                    waiting.append(continuation)
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }

        nonisolated func open() {
            let all = lock.withLock {
                isOpen = true
                defer { waiting = [] }
                return waiting
            }
            all.forEach { $0.resume() }
        }
    }

    @Test func replayShowsTheLatestReleaseAnyTime() {
        let prompt = launch(version: "1.0.9")
        prompt.noteLaunch(isFreshInstall: true)
        #expect(prompt.hasLatestRelease)
        prompt.replayLatest()
        #expect(prompt.tourOnScreen?.pages.map(\.text) == ["c"])
        prompt.dismiss()
        prompt.replayLatest()
        #expect(prompt.tourOnScreen != nil)
    }

    @Test func noReleaseForThisVersionHasNoReplay() {
        let prompt = launch(version: "1.0.3")
        #expect(!prompt.hasLatestRelease)
        prompt.replayLatest()
        #expect(prompt.tourOnScreen == nil)
    }

    @Test func comingUpByItselfIsNotedForTheRatingPopup() async {
        let prompt = launch()
        prompt.noteLaunch(isFreshInstall: false)
        await prompt.check()
        #expect(!prompt.shownThisSession)
        prompt.noteIdle()
        #expect(prompt.shownThisSession)

        // A replay from Settings isn't an unasked-for popup.
        let replayed = launch(version: "1.0.9")
        replayed.noteLaunch(isFreshInstall: true)
        replayed.replayLatest()
        #expect(replayed.tourOnScreen != nil)
        #expect(!replayed.shownThisSession)
    }

    @Test func theRatingPopupWaitsWhileTheTourMightComeUp() async {
        let prompt = launch()
        #expect(!prompt.holdsRatingPopup)
        prompt.noteLaunch(isFreshInstall: false)
        await prompt.check()
        #expect(prompt.holdsRatingPopup)
        prompt.noteIdle()
        prompt.dismiss()
        // It came up this launch, so the rating popup waits for another.
        #expect(prompt.holdsRatingPopup)

        // Nothing new: the rating popup can go ahead.
        let nothing = launch()
        nothing.noteLaunch(isFreshInstall: false)
        await nothing.check()
        #expect(nothing.phase == .finished)
        #expect(!nothing.holdsRatingPopup)
    }

    @Test func noChefMeansReleasePagesOnlyAndChefIsAskedNextTime() async throws {
        let ms = nowMs
        let prompt = WhatsNewPrompt(defaults: defaults, releases: releases, appVersion: "1.0.6",
                                    now: { Date(timeIntervalSince1970: ms / 1000) })
        prompt.noteLaunch(isFreshInstall: false)
        await prompt.check()
        prompt.noteIdle()
        let tour = try #require(prompt.tourOnScreen)
        #expect(tour.pages.map(\.text) == ["c"])
        #expect(tour.chefSeenUpToMs == nil)
    }

    @Test func automaticOffNeverShowsButForcedDoes() async {
        let off = launch()
        off.isAutomaticOff = true
        off.noteLaunch(isFreshInstall: false)
        await off.check()
        #expect(off.phase == .notChecked)

        let forced = launch()
        forced.isAutomaticOff = true
        forced.isForced = true
        forced.noteLaunch(isFreshInstall: false)
        let before = forced.seen
        await forced.check()
        #expect(forced.isWaitingForIdle)
        forced.noteIdle()
        // The newest notes, even on an app version they're not out for yet.
        #expect(forced.tourOnScreen?.pages.first?.text == "d")
        forced.dismiss()
        // Forced tours (screenshots) don't count as seen.
        #expect(forced.seen == before)
        #expect(before?.version == nil)
    }
}
