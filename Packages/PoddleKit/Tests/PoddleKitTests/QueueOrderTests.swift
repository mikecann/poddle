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

        // Reorder priority shortlist (move tech up to #1) and flip to oldestFirst.
        store.movePriorityShow("p_tech", by: -1)
        store.setQueueOrder(.oldestFirst)
        #expect(store.priorityShows.map(\.id) == ["p_tech", "p_news"])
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

    @Test func typoFuturePubDateFallsBackToFirstSeenAt() {
        let now: Millis = 1_760_000_000_000
        let podcasts = ["p": Podcast(id: "p", feedURL: "https://ex/p", title: "Daily", author: "Host", subscribed: true)]
        let episodes = [
            "e_typo": Episode(
                id: "e_typo", podcastId: "p", enclosureURL: "https://ex/1.mp3", title: "Typo 2099",
                pubDate: now + 365 * 86_400_000, duration: 600, firstSeenAt: now - 10 * 86_400_000
            ),
            "e_today": Episode(
                id: "e_today", podcastId: "p", enclosureURL: "https://ex/2.mp3", title: "Today",
                pubDate: now - 3_600_000, duration: 600, firstSeenAt: now - 3_600_000
            ),
        ]
        let queue = [
            QueueItem(id: "q0", episodeId: "e_typo", orderKey: "a0", addedAt: now),
            QueueItem(id: "q1", episodeId: "e_today", orderKey: "a1", addedAt: now),
        ]
        let seed = LibrarySnapshot(podcasts: podcasts, episodes: episodes, queue: queue)
        let store = MockStore.makeStore(seed: seed, downloads: [:], sync: false)
        store.now = { Date(timeIntervalSince1970: now / 1000) }
        store.setQueueOrder(.newestFirst)
        #expect(store.queue.map(\.id) == ["e_today", "e_typo"])
    }

    @Test func legacyGlobalSettingsAndQueueItemJSONDecodeWithDefaults() throws {
        // Older on-disk caches omit `queueOrder`, `priorityPodcastIds`, and `pinned`.
        let encoded = try JSONEncoder().encode(GlobalSettings.defaults)
        var dict = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        dict.removeValue(forKey: "queueOrder")
        dict.removeValue(forKey: "priorityPodcastIds")
        let legacy = try JSONSerialization.data(withJSONObject: dict)

        let decoded = try JSONDecoder().decode(GlobalSettings.self, from: legacy)
        #expect(decoded.queueOrder == .manual)
        #expect(decoded.priorityPodcastIds == [])

        let legacyQueueJSON = #"{"id":"q1","episodeId":"e1","orderKey":"a0","addedAt":1000,"addedBy":"manual"}"#.data(using: .utf8)!
        let decodedItem = try JSONDecoder().decode(QueueItem.self, from: legacyQueueJSON)
        #expect(decodedItem.pinned == false)
    }

    @Test func singleFieldQueueOrderMutationsNeverOverwriteOtherDeviceSettings() {
        // Simulate another device having already added `pod_ipad` into `base.global`.
        var base = LibrarySnapshot()
        base.global.priorityPodcastIds = ["pod_ipad"]

        // Changing queueOrder sends ONLY `queueOrder` — never touches `priorityPodcastIds`.
        let orderCalls = LiveStore.calls(for: .setQueueOrder(.oldestFirst), at: 1000, base: base, deviceId: "dev")
        #expect(orderCalls.count == 1)
        #expect(orderCalls[0].name == "settings:updateGlobal")
        #expect(orderCalls[0].args["patch"] == .object(["queueOrder": .string("oldestFirst")]))

        // Changing priorityPodcastIds sends ONLY `priorityPodcastIds` and filters `local-` IDs.
        let prioCalls = LiveStore.calls(for: .setPriorityPodcastIds(["pod_real_1", "local-temp", "pod_real_2"]), at: 1001, base: base, deviceId: "dev")
        #expect(prioCalls.count == 1)
        #expect(prioCalls[0].name == "settings:updateGlobal")
        #expect(prioCalls[0].args["patch"] == .object(["priorityPodcastIds": .array([.string("pod_real_1"), .string("pod_real_2")])]))

        // `promotePlayingHead` sends `queue:move` with `pin: true` (never `queue:add`).
        let pinCalls = LiveStore.calls(for: .promotePlayingHead(episodeId: "ep_1"), at: 1002, base: base, deviceId: "dev")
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
