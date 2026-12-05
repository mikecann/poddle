import Foundation
import Testing
@testable import PoddleKit

@MainActor
@Suite struct QueueOrderTests {
    private func makeFixture(pinPlaying: Bool = true) -> (PoddleStore, playing: String) {
        let hour: Millis = 3_600_000
        let now: Millis = 1_760_000_000_000
        let podcasts: [String: Podcast] = [
            "p_play": Podcast(id: "p_play", feedURL: "https://ex/play", title: "Playing Show", author: "Host", subscribed: true),
            "p_news": Podcast(id: "p_news", feedURL: "https://ex/news", title: "ABC News", author: "ABC", subscribed: true),
            "p_tech": Podcast(id: "p_tech", feedURL: "https://ex/tech", title: "Tech Talk", author: "Tech", subscribed: true),
            "p_fun": Podcast(id: "p_fun", feedURL: "https://ex/fun", title: "Comedy Hour", author: "Fun", subscribed: true),
            "p_unsub": Podcast(id: "p_unsub", feedURL: "https://ex/unsub", title: "Unfollowed", author: "Other", subscribed: false),
            "local-abc": Podcast(id: "local-abc", feedURL: "https://ex/local", title: "Offline Follow", author: "Offline", subscribed: true),
        ]
        let episodes: [String: Episode] = [
            "e_play": Episode(id: "e_play", podcastId: "p_play", enclosureURL: "https://ex/play.mp3", title: "Currently Playing", pubDate: now - 10 * hour, duration: 120),
            "e_news_old": Episode(id: "e_news_old", podcastId: "p_news", enclosureURL: "https://ex/n1.mp3", title: "Morning News", pubDate: now - 8 * hour, duration: 600),
            "e_news_new": Episode(id: "e_news_new", podcastId: "p_news", enclosureURL: "https://ex/n2.mp3", title: "Evening News", pubDate: now - 1 * hour, duration: 600),
            "e_tech_old": Episode(id: "e_tech_old", podcastId: "p_tech", enclosureURL: "https://ex/t1.mp3", title: "Old Tech", pubDate: now - 6 * hour, duration: 600),
            "e_tech_new": Episode(id: "e_tech_new", podcastId: "p_tech", enclosureURL: "https://ex/t2.mp3", title: "New Tech", pubDate: now - 2 * hour, duration: 600),
            "e_fun_old": Episode(id: "e_fun_old", podcastId: "p_fun", enclosureURL: "https://ex/f1.mp3", title: "Old Comedy", pubDate: now - 9 * hour, duration: 600),
            "e_fun_new": Episode(id: "e_fun_new", podcastId: "p_fun", enclosureURL: "https://ex/f2.mp3", title: "New Comedy", pubDate: now - 3 * hour, duration: 600),
        ]
        let order = ["e_play", "e_fun_old", "e_tech_old", "e_news_old", "e_fun_new", "e_tech_new", "e_news_new"]
        let queue = order.enumerated().map { idx, epId in
            QueueItem(id: "q_\(idx)", episodeId: epId, orderKey: String(format: "a%02d", idx), addedAt: now, pinned: pinPlaying && idx == 0)
        }
        let seed = LibrarySnapshot(podcasts: podcasts, episodes: episodes, queue: queue)
        let store = MockStore.makeStore(seed: seed, downloads: [:], sync: false)
        store.now = { Date(timeIntervalSince1970: now / 1000) }
        return (store, "e_play")
    }

    @Test func priorityShowsAndDateDirectionOrderUpNext() {
        let (store, playing) = makeFixture()
        // Default is manual: stored orderKey order.
        #expect(store.queueOrder == .manual)
        #expect(store.upNext(excluding: playing).map(\.id) == [
            "e_fun_old", "e_tech_old", "e_news_old", "e_fun_new", "e_tech_new", "e_news_new",
        ])

        // Newest first with priority shortlist: news #1, tech #2.
        store.setQueueOrder(.newestFirst)
        store.addPriorityShow("p_news")
        store.addPriorityShow("p_tech")
        #expect(store.priorityRank(for: "p_news") == 1)
        #expect(store.priorityRank(for: "p_tech") == 2)
        #expect(store.priorityRank(for: "p_fun") == nil)
        #expect(store.queue.first?.id == playing)
        #expect(store.upNext(excluding: playing).map(\.id) == [
            "e_news_new", "e_news_old", "e_tech_new", "e_tech_old", "e_fun_new", "e_fun_old",
        ])

        // Reorder priority shortlist (move tech up to #1) and flip Other shows to oldestFirst while
        // keeping Priority shows newestFirst (Mike's combo!).
        store.movePriorityShow("p_tech", by: -1)
        store.setQueueOrder(.oldestFirst)
        #expect(store.priorityShows.map(\.id) == ["p_tech", "p_news"])
        #expect(store.upNext(excluding: playing).map(\.id) == [
            "e_tech_new", "e_tech_old", "e_news_new", "e_news_old", "e_fun_old", "e_fun_new",
        ])

        // Flip Priority shows independently to oldestFirst too.
        store.setPriorityQueueOrder(.oldestFirst)
        #expect(store.upNext(excluding: playing).map(\.id) == [
            "e_tech_old", "e_tech_new", "e_news_old", "e_news_new", "e_fun_old", "e_fun_new",
        ])

        // Remove priority shows: pure oldest-first across all shows.
        store.removePriorityShow("p_tech")
        store.removePriorityShow("p_news")
        #expect(store.priorityShows.isEmpty)
        #expect(store.upNext(excluding: playing).map(\.id) == [
            "e_fun_old", "e_news_old", "e_tech_old", "e_fun_new", "e_tech_new", "e_news_new",
        ])
    }

    @Test func unpinnedQueuePutsPriorityShowFirstAndRemovingPlayingHeadUnpinsIt() {
        let (store, playing) = makeFixture(pinPlaying: false)
        store.setQueueOrder(.newestFirst)
        store.addPriorityShow("p_news")
        // Nobody is playing `e_play`, so `e_news_new` is index 0 of `store.queue` (not `e_play`).
        #expect(store.queue.first?.id == "e_news_new")

        // Playing `e_play` pins it at index 0; marking it played removes the pin so `e_news_new` leads again.
        store.moveToTop(playing)
        #expect(store.queue.first?.id == playing)
        store.markPlayed(playing)
        #expect(store.queue.first?.id == "e_news_new")
    }

    @Test func cannotPrioritizeUnsubscribedOrUnsyncedLocalShows() {
        let (store, _) = makeFixture()
        #expect(!store.canPrioritizeShow("p_unsub"))
        #expect(!store.canPrioritizeShow("local-abc"))
        #expect(store.canPrioritizeShow("p_news"))

        store.addPriorityShow("p_unsub")
        store.addPriorityShow("local-abc")
        #expect(store.global.priorityPodcastIds.isEmpty)
    }

    @Test func unsubscribingSkipsPriorityRankAndUndoRestoresIt() {
        let (store, _) = makeFixture()
        store.setQueueOrder(.newestFirst)
        store.addPriorityShow("p_news")
        store.addPriorityShow("p_tech")
        store.addPriorityShow("p_fun")
        #expect(store.priorityShows.map(\.id) == ["p_news", "p_tech", "p_fun"])

        let point = store.restorePoint(podcastId: "p_tech")
        store.unsubscribe("p_tech")
        // Rank numbers stay contiguous (1, 2) without a gap.
        #expect(store.priorityShows.map(\.id) == ["p_news", "p_fun"])
        #expect(store.priorityRank(for: "p_fun") == 2)

        store.resubscribe("p_tech")
        store.restore(point)
        #expect(store.priorityShows.map(\.id) == ["p_news", "p_tech", "p_fun"])
        #expect(store.priorityRank(for: "p_fun") == 3)
    }

    @Test func mockPlayerAdvancesToTopPriorityEpisodeAndPinsWithoutReaddingRemoved() {
        let (store, playing) = makeFixture()
        store.setQueueOrder(.newestFirst)
        store.addPriorityShow("p_news")

        let player = MockPlayer(store: store)
        player.load(playing)
        player.resume()
        // Seek past the end and tick to finish `e_play`.
        player.seek(to: 120)
        player.tick(now: Date().addingTimeInterval(2))

        // `e_news_new` is next in priority+newestFirst order and becomes the pinned head.
        #expect(player.currentEpisodeId == "e_news_new")
        #expect(store.snapshot.queue.first?.episodeId == "e_news_new")
        #expect(store.snapshot.queue.first?.pinned == true)
        #expect(store.upNext(excluding: "e_news_new").first?.id == "e_news_old")

        // `promotePlayingHead` on a removed episode is a no-op locally (never resurrects it).
        store.removeFromQueue("e_news_old")
        store.promotePlayingHead("e_news_old")
        #expect(!store.snapshot.isQueued("e_news_old"))
    }

    @Test func typoFuturePubDateFallsBackToFirstSeenAtOrQueueAddedAt() {
        let now: Millis = 1_760_000_000_000
        let day: Millis = 86_400_000
        let podcasts = ["p": Podcast(id: "p", feedURL: "https://ex/p", title: "Daily", author: "Host", subscribed: true)]
        let episodes = [
            "e_typo": Episode(
                id: "e_typo", podcastId: "p", enclosureURL: "https://ex/1.mp3", title: "Typo 2099",
                pubDate: now + 365 * day, duration: 600, firstSeenAt: now - 10 * day
            ),
            "e_typo_legacy": Episode(
                id: "e_typo_legacy", podcastId: "p", enclosureURL: "https://ex/3.mp3", title: "Legacy Typo 2099",
                pubDate: now + 365 * day, duration: 600, firstSeenAt: nil
            ),
            "e_yesterday": Episode(
                id: "e_yesterday", podcastId: "p", enclosureURL: "https://ex/2.mp3", title: "Yesterday",
                pubDate: now - day, duration: 600, firstSeenAt: now - day
            ),
        ]
        // Legacy cached 2099 episode has no firstSeenAt yet, but its queue row knows it was added 7d ago.
        let queue = [
            QueueItem(id: "q0", episodeId: "e_typo", orderKey: "a0", addedAt: now - 10 * day),
            QueueItem(id: "q1", episodeId: "e_typo_legacy", orderKey: "a1", addedAt: now - 7 * day),
            QueueItem(id: "q2", episodeId: "e_yesterday", orderKey: "a2", addedAt: now - day),
        ]
        let seed = LibrarySnapshot(podcasts: podcasts, episodes: episodes, queue: queue)
        let store = MockStore.makeStore(seed: seed, downloads: [:], sync: false)
        store.now = { Date(timeIntervalSince1970: now / 1000) }

        // Both Oldest first and Newest first place the legacy 2099 episode using its real addedAt (7d ago).
        store.setQueueOrder(.oldestFirst)
        #expect(store.queue.map(\.id) == ["e_typo", "e_typo_legacy", "e_yesterday"])

        store.setQueueOrder(.newestFirst)
        #expect(store.queue.map(\.id) == ["e_yesterday", "e_typo_legacy", "e_typo"])
    }

    @Test func resumingPreloadedEpisodePinsItAndUpNextMatchesQueueWhenCurrentIsNil() {
        let (store, playing) = makeFixture(pinPlaying: false)
        store.setQueueOrder(.newestFirst)
        store.addPriorityShow("p_news")
        // Nothing pinned yet: `e_news_new` leads both `queue` and `upNext(excluding: nil)`.
        #expect(store.queue.first?.id == "e_news_new")
        #expect(store.upNext(excluding: nil).first?.id == "e_news_new")

        // Preload `e_play` (unpinned) and resume via mini player: `resume()` pins it.
        let player = MockPlayer(store: store)
        player.load(playing)
        player.resume()
        #expect(store.snapshot.queue.first(where: { $0.episodeId == playing })?.pinned == true)
        // Even with `excluding: nil`, `upNext` respects the pinned playing head (matching `store.queue` and `/me`).
        #expect(store.queue.first?.id == playing)
        #expect(store.upNext(excluding: nil).first?.id == playing)
    }

    @Test func undoRestoresPinSafelyWithoutStealingFromNewerPlayingEpisode() {
        let (store, playing) = makeFixture(pinPlaying: true)
        store.setQueueOrder(.newestFirst)
        store.addPriorityShow("p_news")
        #expect(store.queue.first?.id == playing)

        // Case 1: Remove playing episode, re-queue it unpinned, then tap Undo -> restores pin.
        let point1 = store.restorePoint([playing])
        store.removeFromQueue(playing)
        store.queueLast(playing)
        #expect(store.snapshot.queue.first(where: { $0.episodeId == playing })?.pinned == false)
        store.restore(point1)
        #expect(store.snapshot.queue.first(where: { $0.episodeId == playing })?.pinned == true)
        #expect(store.queue.first?.id == playing)

        // Case 2: Remove playing episode, start a DIFFERENT episode B, then tap Undo -> B keeps its pin.
        let point2 = store.restorePoint([playing])
        store.removeFromQueue(playing)
        store.moveToTop("e_tech_new")
        #expect(store.queue.first?.id == "e_tech_new")
        store.restore(point2)
        #expect(store.queue.first?.id == "e_tech_new")
        #expect(store.snapshot.queue.first(where: { $0.episodeId == "e_tech_new" })?.pinned == true)
        #expect(store.snapshot.queue.first(where: { $0.episodeId == playing })?.pinned == false)
    }

    @Test func localOverlayOfUnrelatedGlobalSettingsPreservesQueueOrderAndShortlist() {
        var snapshot = LibrarySnapshot()
        snapshot.global.queueOrder = .oldestFirst
        snapshot.global.priorityQueueOrder = .newestFirst
        snapshot.global.priorityPodcastIds = ["p_news"]

        // Simulate a stale offline Settings edit overlaid on top of the newer server snapshot.
        var stale = GlobalSettings.defaults
        stale.voiceBoost = false
        snapshot.apply(.updateGlobalSettings(stale), now: 1000)

        #expect(snapshot.global.voiceBoost == false)
        #expect(snapshot.global.queueOrder == .oldestFirst)
        #expect(snapshot.global.priorityQueueOrder == .newestFirst)
        #expect(snapshot.global.priorityPodcastIds == ["p_news"])
    }

    @Test func legacyGlobalSettingsAndQueueItemJSONDecodeWithDefaults() throws {
        // Older on-disk caches omit `queueOrder`, `priorityQueueOrder`, `priorityPodcastIds`, and `pinned`.
        let encoded = try JSONEncoder().encode(GlobalSettings.defaults)
        var dict = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        dict.removeValue(forKey: "queueOrder")
        dict.removeValue(forKey: "priorityQueueOrder")
        dict.removeValue(forKey: "priorityPodcastIds")
        let legacy = try JSONSerialization.data(withJSONObject: dict)

        let decoded = try JSONDecoder().decode(GlobalSettings.self, from: legacy)
        #expect(decoded.queueOrder == .manual)
        #expect(decoded.priorityQueueOrder == .newestFirst)
        #expect(decoded.priorityPodcastIds == [])

        let legacyQueueJSON = #"{"id":"q1","episodeId":"e1","orderKey":"a0","addedAt":1000,"addedBy":"manual"}"#.data(using: .utf8)!
        let decodedItem = try JSONDecoder().decode(QueueItem.self, from: legacyQueueJSON)
        #expect(decodedItem.pinned == false)
    }

    @Test func singleFieldAndAtomicMutationsNeverOverwriteOtherDeviceSettings() {
        // Simulate another device having already updated queueOrder + priorityPodcastIds in `base.global`.
        var base = LibrarySnapshot()
        base.global.queueOrder = .newestFirst
        base.global.priorityPodcastIds = ["pod_ipad"]

        // Changing an unrelated setting (voiceBoost) on a stale UI copy must NOT touch queueOrder or priorityPodcastIds.
        var staleUI = GlobalSettings.defaults
        staleUI.voiceBoost = false
        let unrelatedCalls = LiveStore.calls(for: .updateGlobalSettings(staleUI), at: 999, base: base, deviceId: "dev")
        #expect(unrelatedCalls.count == 1)
        #expect(unrelatedCalls[0].args["patch"] == .object(["voiceBoost": .bool(false)]))

        // Changing queueOrder and priorityQueueOrder send single-field patches.
        let orderCalls = LiveStore.calls(for: .setQueueOrder(.oldestFirst), at: 1000, base: base, deviceId: "dev")
        #expect(orderCalls.count == 1)
        #expect(orderCalls[0].name == "settings:updateGlobal")
        #expect(orderCalls[0].args["patch"] == .object(["queueOrder": .string("oldestFirst")]))

        let prioOrderCalls = LiveStore.calls(for: .setPriorityQueueOrder(.oldestFirst), at: 1000, base: base, deviceId: "dev")
        #expect(prioOrderCalls.count == 1)
        #expect(prioOrderCalls[0].name == "settings:updateGlobal")
        #expect(prioOrderCalls[0].args["patch"] == .object(["priorityQueueOrder": .string("oldestFirst")]))

        // Adding / removing / reordering priority shows uses dedicated atomic mutations.
        let addCalls = LiveStore.calls(for: .addPriorityShow(podcastId: "pod_tech"), at: 1001, base: base, deviceId: "dev")
        #expect(addCalls.count == 1)
        #expect(addCalls[0].name == "settings:addPriorityShow")
        #expect(addCalls[0].args["podcastId"] == .string("pod_tech"))

        let remCalls = LiveStore.calls(for: .removePriorityShow(podcastId: "pod_ipad"), at: 1002, base: base, deviceId: "dev")
        #expect(remCalls.count == 1)
        #expect(remCalls[0].name == "settings:removePriorityShow")

        let reorderCalls = LiveStore.calls(for: .reorderPriorityShows(["pod_real_1", "local-temp", "pod_real_2"]), at: 1003, base: base, deviceId: "dev")
        #expect(reorderCalls.count == 1)
        #expect(reorderCalls[0].name == "settings:reorderPriorityShows")
        #expect(reorderCalls[0].args["podcastIds"] == .array([.string("pod_real_1"), .string("pod_real_2")]))

        // `promotePlayingHead` sends `queue:move` with `pin: true` (never `queue:add`).
        let pinCalls = LiveStore.calls(for: .promotePlayingHead(episodeId: "ep_1"), at: 1004, base: base, deviceId: "dev")
        #expect(pinCalls.count == 1)
        #expect(pinCalls[0].name == "queue:move")
        #expect(pinCalls[0].args["afterEpisodeId"] == .null)
        #expect(pinCalls[0].args["pin"] == .bool(true))

        let roundTripped = SettingsMapping.global([
            "queueOrder": .string("oldestFirst"),
            "priorityPodcastIds": .array([.string("pod_a"), .string("pod_b")]),
        ])
        #expect(roundTripped.queueOrder == .oldestFirst)
        #expect(roundTripped.priorityPodcastIds == ["pod_a", "pod_b"])
    }
}
