import Foundation
import Testing
@testable import PoddleKit

@MainActor
@Suite struct QueueOrderTests {
    private func makeFixture() -> (PoddleStore, playing: String) {
        let hour: Millis = 3_600_000
        let now: Millis = 1_760_000_000_000
        let podcasts: [String: Podcast] = [
            "p_play": Podcast(id: "p_play", feedURL: "https://ex/play", title: "Playing Show", author: "Host", subscribed: true),
            "p_news": Podcast(id: "p_news", feedURL: "https://ex/news", title: "ABC News", author: "ABC", subscribed: true),
            "p_tech": Podcast(id: "p_tech", feedURL: "https://ex/tech", title: "Tech Talk", author: "Tech", subscribed: true),
            "p_fun": Podcast(id: "p_fun", feedURL: "https://ex/fun", title: "Comedy Hour", author: "Fun", subscribed: true),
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
            QueueItem(id: "q_\(idx)", episodeId: epId, orderKey: String(format: "a%02d", idx), addedAt: now)
        }
        let seed = LibrarySnapshot(podcasts: podcasts, episodes: episodes, queue: queue)
        let store = MockStore.makeStore(seed: seed, downloads: [:], sync: false)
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

    @Test func mockPlayerAdvancesToTopPriorityEpisodeAndPinsItAtHead() {
        let (store, playing) = makeFixture()
        store.setQueueOrder(.newestFirst)
        store.addPriorityShow("p_news")

        let player = MockPlayer(store: store)
        player.load(playing)
        player.resume()
        // Seek past the end and tick to finish `e_play`.
        player.seek(to: 120)
        player.tick(now: Date().addingTimeInterval(2))

        // `e_news_new` is next in priority+newestFirst order (not `e_fun_old` which was orderKey #1).
        #expect(player.currentEpisodeId == "e_news_new")
        #expect(store.snapshot.queue.first?.episodeId == "e_news_new")
        #expect(store.upNext(excluding: "e_news_new").first?.id == "e_news_old")
    }

    @Test func legacyGlobalSettingsJSONDecodesWithDefaults() throws {
        // Older on-disk caches omit `queueOrder` and `priorityPodcastIds`.
        let encoded = try JSONEncoder().encode(GlobalSettings.defaults)
        var dict = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        dict.removeValue(forKey: "queueOrder")
        dict.removeValue(forKey: "priorityPodcastIds")
        let legacy = try JSONSerialization.data(withJSONObject: dict)

        let decoded = try JSONDecoder().decode(GlobalSettings.self, from: legacy)
        #expect(decoded.queueOrder == .manual)
        #expect(decoded.priorityPodcastIds == [])
    }

    @Test func liveStoreMapsAndFiltersLocalPriorityIds() {
        let base = LibrarySnapshot()
        var next = GlobalSettings.defaults
        next.queueOrder = .newestFirst
        next.priorityPodcastIds = ["pod_real_1", "local-temp-id", "pod_real_2"]

        let calls = LiveStore.calls(for: .updateGlobalSettings(next), at: 1000, base: base, deviceId: "dev")
        #expect(calls.count == 1)
        #expect(calls[0].name == "settings:updateGlobal")
        let patch = calls[0].args["patch"]
        #expect(patch?["queueOrder"] == .string("newestFirst"))
        #expect(patch?["priorityPodcastIds"] == .array([.string("pod_real_1"), .string("pod_real_2")]))

        let roundTripped = SettingsMapping.global([
            "queueOrder": .string("oldestFirst"),
            "priorityPodcastIds": .array([.string("pod_a"), .string("pod_b")]),
        ])
        #expect(roundTripped.queueOrder == .oldestFirst)
        #expect(roundTripped.priorityPodcastIds == ["pod_a", "pod_b"])
    }
}
