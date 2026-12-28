import Foundation
import Testing
@testable import PoddleKit

private let deployment = URL(string: "https://qualified-hedgehog-912.convex.cloud")!

/// Hands out a fixed access token, like a signed-in `Account`.
final class FixedToken: AuthTokenSource, @unchecked Sendable {
    let token: String
    init(_ token: String) { self.token = token }
    func accessToken(forceRefresh: Bool) async -> String? { token }
}

private func makeStore(_ fake: FakeTransport, _ disk: LiveDisk, clock: TickingClock = TickingClock()) -> LiveStore {
    LiveStore(
        deploymentURL: deployment, deviceId: "device-1", userId: "user-mike", auth: FixedToken("mike-token"),
        transport: { _ in fake }, disk: { _, _ in disk }, timing: .fast, now: { clock.now() }
    )
}

@Suite struct OutboxTests {
    @Test func survivesRelaunchAndReplaysInOrder() async throws {
        let fake = FakeTransport()
        fake.online = false
        let disk = tempDisk()
        defer { disk.erase() }

        let first = makeStore(fake, disk)
        _ = await first.snapshots()
        try await first.send(.setStarred(episodeId: "ep1", true))
        try await first.send(.enqueue(episodeId: "ep2", position: .last))
        try await first.send(.setPlayed(episodeId: "ep3", true))
        // Stopped first, so another try offline can't count itself in between.
        await first.stop()
        let queued = await first.pendingEntries
        #expect(queued.count == 3)
        #expect(fake.mutations.isEmpty)

        // Relaunch, still offline: the outbox is back, and the cached snapshot shows the actions.
        let seed = LiveStore.cachedSnapshot(disk: disk)
        #expect(seed.state("ep1").isStarred)
        #expect(seed.isQueued("ep2"))
        #expect(seed.state("ep3").played)
        let second = makeStore(fake, disk)
        #expect(await second.pendingEntries == queued)

        // Back online: replayed in order, unchanged, with the original times.
        _ = await second.snapshots()
        fake.online = true
        #expect(await eventually { await second.pendingEntries.isEmpty })
        #expect(fake.mutations.map(\.name) == ["episodes:setStarredState", "queue:add", "episodes:setPlayedState"])
        #expect(fake.mutations.map { $0.args["at"] } == queued.map { .number($0.at) })
        #expect(fake.mutations.allSatisfy { $0.args["token"] == nil })
        #expect(await fake.auth?.accessToken(forceRefresh: false) == "mike-token")
        #expect(fake.mutations[1].args["position"] == "bottom")
        #expect(disk.loadOutbox().pending.isEmpty)
        await second.stop()
    }

    @Test func networkErrorsRetryWithoutLosingAnything() async throws {
        let fake = FakeTransport()
        fake.failNext = 3
        let disk = tempDisk()
        defer { disk.erase() }
        let store = makeStore(fake, disk)
        _ = await store.snapshots()
        for i in 1...4 { try await store.send(.setArchived(episodeId: "ep\(i)", true)) }
        #expect(await eventually { await store.pendingEntries.isEmpty })
        // Each archive is its state and its Up Next removal.
        #expect(fake.mutations.map { $0.args["episodeId"] } == ["ep1", "ep1", "ep2", "ep2", "ep3", "ep3", "ep4", "ep4"])
        #expect(await store.failedEntries.isEmpty)
        await store.stop()
    }

    @Test func rejectedActionsAreKeptForRetry() async throws {
        let fake = FakeTransport()
        fake.rejects = ["queue:add"]
        let disk = tempDisk()
        defer { disk.erase() }
        let store = makeStore(fake, disk)
        _ = await store.snapshots()
        try await store.send(.enqueue(episodeId: "ep1", position: .next))
        try await store.send(.setStarred(episodeId: "ep2", true))
        #expect(await eventually { await store.pendingEntries.isEmpty })
        // The rejection didn't block the next action, and it's kept, on disk too.
        #expect(fake.mutations.map(\.name) == ["episodes:setStarredState"])
        #expect(await store.failedEntries.map(\.mutation) == [.enqueue(episodeId: "ep1", position: .next)])
        #expect(disk.loadOutbox().failed.count == 1)
        #expect(await store.status.failed == 1)

        fake.rejects = []
        await store.retryFailed()
        #expect(await eventually { await store.pendingEntries.isEmpty })
        #expect(fake.mutations.map(\.name) == ["episodes:setStarredState", "queue:add"])
        #expect(await store.failedEntries.isEmpty)
        await store.stop()
    }

    @Test func aServerHiccupIsRetriedNotParked() async throws {
        let fake = FakeTransport()
        fake.serverErrorsNext = 2
        let disk = tempDisk()
        defer { disk.erase() }
        let store = makeStore(fake, disk)
        _ = await store.snapshots()
        try await store.send(.setArchived(episodeId: "ep1", true))
        try await store.send(.setStarred(episodeId: "ep2", true))
        #expect(await eventually { await store.pendingEntries.isEmpty })
        // Both went through, in order, and nothing was parked (or silently reverted).
        #expect(fake.mutations.map(\.name) == ["episodes:setArchivedState", "queue:remove", "episodes:setStarredState"])
        #expect(await store.failedEntries.isEmpty)
        await store.stop()
    }

    @Test func anEntryThisBuildCantReadDoesntCostTheOthers() async throws {
        let fake = FakeTransport()
        fake.online = false
        let disk = tempDisk()
        defer { disk.erase() }
        let first = makeStore(fake, disk)
        _ = await first.snapshots()
        try await first.send(.setStarred(episodeId: "ep1", true))
        try await first.send(.setPlayed(episodeId: "ep2", true))
        await first.stop()

        // Another build's entry, with an action this one doesn't know, between the two.
        guard case var .object(file) = try JSONValue.decode(Data(contentsOf: disk.outboxURL)),
              case var .array(pending)? = file["pending"], case var .object(odd)? = pending.first else {
            Issue.record("no outbox"); return
        }
        odd["id"] = .string(UUID().uuidString)
        odd["mutation"] = ["shareEpisode": ["episodeId": "ep9"]]
        pending.insert(.object(odd), at: 1)
        file["pending"] = .array(pending)
        try Data(JSONValue.object(file).jsonString.utf8).write(to: disk.outboxURL)
        #expect(disk.loadOutbox().pending.count == 2)

        let second = makeStore(fake, disk)
        _ = await second.snapshots()
        try await second.send(.setStarred(episodeId: "ep3", true))
        fake.online = true
        #expect(await eventually { fake.mutations.count == 3 })
        #expect(fake.mutations.map { $0.args["episodeId"] } == ["ep1", "ep2", "ep3"])
        // The one it couldn't read is still in the file for a build that can.
        #expect(String(decoding: try Data(contentsOf: disk.outboxURL), as: UTF8.self).contains("shareEpisode"))
        await second.stop()
    }

    @Test func anOutboxFileThatWontParseIsMovedAsideNotOverwritten() async throws {
        let disk = tempDisk()
        defer { disk.erase() }
        try FileManager.default.createDirectory(at: disk.directory, withIntermediateDirectories: true)
        try Data("{\"pending\": [".utf8).write(to: disk.outboxURL)
        #expect(disk.loadOutbox().pending.isEmpty)
        let names = try FileManager.default.contentsOfDirectory(atPath: disk.directory.path(percentEncoded: false))
        #expect(names.contains { $0.hasPrefix("outbox-unreadable-") })
    }

    @Test func anOutboxInAShapeThisBuildDoesntKnowIsMovedAside() async throws {
        let disk = tempDisk()
        defer { disk.erase() }
        try FileManager.default.createDirectory(at: disk.directory, withIntermediateDirectories: true)
        try Data(#"{"version":2,"entries":[{"id":"x"}]}"#.utf8).write(to: disk.outboxURL)
        #expect(disk.loadOutbox().pending.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: disk.outboxURL.path(percentEncoded: false)))
    }

    @Test func anOlderSaveOfOursDoesntHideANewerPositionFromElsewhere() {
        var cache = LibrarySnapshot()
        cache.apply(.savePosition(episodeId: "e1", position: 1800, device: "ipad"), now: 2_000)
        // Our earlier save: sent, and painted on top until the next catch-up.
        let ours = OutboxEntry(mutation: .savePosition(episodeId: "e1", position: 600, device: "phone"), at: 1_000, calls: [])
        #expect(LiveStore.overlay(cache, [ours]).state("e1").position == 1800)
    }

    @Test func privateSubscribeUsesTheNewPodcastId() async throws {
        let fake = FakeTransport()
        let disk = tempDisk()
        defer { disk.erase() }
        let store = makeStore(fake, disk)
        _ = await store.snapshots()
        try await store.send(.subscribe(SubscribeRequest(feedURL: "https://example.com/feed?token=abc", title: "Secret", isPrivate: true)))
        #expect(await eventually { await store.pendingEntries.isEmpty })
        #expect(fake.mutations.map(\.name) == ["podcasts:subscribe", "podcasts:setPrivate"])
        #expect(fake.mutations[0].args["title"] == "Secret")
        #expect(fake.mutations[0].args["author"] == nil) // optional args are left out, never null
        #expect(fake.mutations[1].args["podcastId"] == "pod_new")
        await store.stop()
    }

    @Test func positionSavesCoalesce() async throws {
        let fake = FakeTransport()
        fake.online = false
        let disk = tempDisk()
        defer { disk.erase() }
        let store = makeStore(fake, disk)
        _ = await store.snapshots()
        try await store.send(.setStarred(episodeId: "ep0", true))
        for p in [10.0, 40, 70] { try await store.send(.savePosition(episodeId: "ep1", position: p, device: "x")) }
        let pending = await store.pendingEntries
        #expect(pending.count == 2)
        #expect(pending.last?.calls.first?.args["position"] == 70)
        #expect(pending.last?.calls.first?.args["deviceId"] == "device-1")
        await store.stop()
    }

    @Test func positionSavesDontStartACatchUp() async throws {
        let fake = FakeTransport()
        let disk = tempDisk()
        defer { disk.erase() }
        let store = makeStore(fake, disk)
        _ = await store.snapshots()
        @Sendable func syncs() -> Int { fake.queries.filter { $0.name == "sync:changes" }.count }
        // The first query starting does not mean all seven tables have finished.
        #expect(await eventually { await store.cachedState.syncedAt != nil })
        let before = syncs()

        try await store.send(.savePosition(episodeId: "ep1", position: 10, device: "x"))
        #expect(await eventually { await store.pendingEntries.isEmpty })
        try await Task.sleep(for: .milliseconds(100))
        #expect(syncs() == before)

        // Anything else still reads the server's view back.
        try await store.send(.setStarred(episodeId: "ep1", true))
        #expect(await eventually { syncs() > before })
        await store.stop()
    }
}

@Suite struct PlaybackRecordTests {
    private func session(_ id: String, end: Millis, route: String? = nil) -> SessionInput {
        SessionInput(
            sessionId: id, episodeId: "ep1", deviceId: "device-1", startedAt: 1_000, endedAt: end,
            contentStart: 0, contentEnd: end / 1000, rate: 1.8, smartSpeed: true, smartRemovedContent: 2,
            voiceBoost: true, route: route, utcOffsetMinutes: 660
        )
    }

    private func first(_ call: FakeTransport.Call?) -> JSONValue? {
        guard case let .array(a)? = call?.args["sessions"] else { return nil }
        return a.first
    }

    @Test func sessionsGoThroughTheOutboxAndNewerCopiesReplaceWaitingOnes() async throws {
        let fake = FakeTransport()
        fake.online = false
        let disk = tempDisk()
        defer { disk.erase() }
        let store = makeStore(fake, disk)
        _ = await store.snapshots()
        try await store.recordSessions([session("s1", end: 10_000)])
        try await store.send(.setStarred(episodeId: "ep0", true))
        try await store.recordSessions([session("s1", end: 20_000), session("s2", end: 5_000)])
        try await store.recordSessions([session("s1", end: 30_000)])
        // The head may already be on its way; everything behind it keeps only the newest copy.
        let pending = await store.pendingEntries.map(\.mutation)
        #expect(pending == [
            .recordSessions([session("s1", end: 10_000)]),
            .setStarred(episodeId: "ep0", true),
            .recordSessions([session("s2", end: 5_000)]),
            .recordSessions([session("s1", end: 30_000)]),
        ])

        fake.online = true
        #expect(await eventually { await store.pendingEntries.isEmpty })
        #expect(fake.mutations.map(\.name) == ["sessions:record", "episodes:setStarredState", "sessions:record", "sessions:record"])
        let sent = first(fake.mutations[0])
        #expect(sent?["sessionId"] == "s1")
        #expect(sent?["utcOffsetMinutes"] == 660)
        #expect(sent?["route"] == nil) // optional fields are left out, never null
        await store.stop()
    }

    @Test func forwarderHandsSessionsToTheOutboxOnce() async throws {
        let fake = FakeTransport()
        fake.online = false
        let disk = tempDisk()
        defer { disk.erase() }
        let store = makeStore(fake, disk)
        _ = await store.snapshots()
        let forwarder = await SessionForwarder(dataSource: store, deviceId: "device-1", retryAfter: .milliseconds(10))
        let id = UUID()
        for end in [31_000.0, 61_000] {
            await forwarder.record(ListeningCheckpoint(
                id: id, episodeId: "ep1", wallStart: 1_000, wallEnd: end, contentStart: 0, contentEnd: end / 500,
                rate: 2, smartSpeed: true, smartRemovedContent: 0, voiceBoost: false, route: "headphones", isFinal: false))
            await forwarder.flush()
        }
        // Offline, but the outbox has them on disk: the forwarder has nothing left to retry.
        #expect(await forwarder.pending.isEmpty)
        #expect(await store.pendingEntries.count == 2)

        fake.online = true
        #expect(await eventually { await store.pendingEntries.isEmpty })
        try await Task.sleep(for: .milliseconds(50))
        #expect(fake.mutations.map(\.name) == ["sessions:record", "sessions:record"])
        #expect(fake.mutations.map { first($0)?["sessionId"] } == [.string(id.uuidString.lowercased()), .string(id.uuidString.lowercased())])
        #expect(first(fake.mutations.last)?["endedAt"] == 61_000)
        await store.stop()
    }

    @Test func registerDeviceSendsTheNewestTokenWithThisDevice() async throws {
        let fake = FakeTransport()
        fake.online = false
        let disk = tempDisk()
        defer { disk.erase() }
        let store = makeStore(fake, disk)
        _ = await store.snapshots()
        try await store.send(.setStarred(episodeId: "ep0", true))
        try await store.registerDevice(apnsToken: "aa11", environment: .sandbox)
        try await store.registerDevice(apnsToken: "bb22", environment: .sandbox)
        fake.online = true
        #expect(await eventually { await store.pendingEntries.isEmpty })
        #expect(fake.mutations.map(\.name) == ["episodes:setStarredState", "devices:register"])
        let args = fake.mutations[1].args
        #expect(args["apnsToken"] == "bb22")
        #expect(args["apnsEnvironment"] == "sandbox")
        #expect(args["deviceId"] == "device-1")
        #expect(args["platform"] == "macOS")
        await store.stop()
    }
}

@Suite struct MutationMappingTests {
    let base = MockData.snapshot(now: Date(timeIntervalSince1970: 1_790_000_000))

    @Test func settingsPatchesOnlyCarryChangedFields() {
        var g = base.global
        g.skipBack = 10
        let calls = LiveStore.calls(for: .updateGlobalSettings(g), at: 5, base: base, deviceId: "d")
        #expect(calls.count == 1)
        #expect(calls[0].name == "settings:updateGlobal")
        #expect(calls[0].args["patch"] == ["skipBackSeconds": 10])

        var s = base.podcastSettings["pod_conan"] ?? PodcastSettings(podcastId: "pod_conan")
        s.speed = nil
        s.autoAdd = .dontAdd
        let show = LiveStore.calls(for: .updatePodcastSettings(s), at: 5, base: base, deviceId: "d")
        #expect(show.first?.args["patch"]?["newEpisodes"] == "none")
        #expect(show.first?.args["patch"]?["playbackSpeed"] == .null) // null = back to "use default"
        #expect(LiveStore.calls(for: .updateGlobalSettings(base.global), at: 5, base: base, deviceId: "d").isEmpty)
    }

    @Test func clearQueueKeepsThePlayingItem() {
        let playing = base.queue[0].episodeId
        let calls = LiveStore.calls(for: .clearQueue(keeping: playing), at: 5, base: base, deviceId: "d")
        #expect(calls.count == base.queue.count - 1)
        #expect(calls.allSatisfy { $0.name == "queue:remove" && $0.args["episodeId"] != .string(playing) })
    }

    @Test func archivingAQueuedEpisodeAlsoRemovesIt() {
        let queued = base.queue[1].episodeId
        let calls = LiveStore.calls(for: .setArchived(episodeId: queued, true), at: 5, base: base, deviceId: "d")
        #expect(calls.map(\.name) == ["episodes:setArchivedState", "queue:remove"])
    }

    /// Another device may have added it offline, where this one can't see yet: the removal still
    /// goes, so that add (stamped earlier) can't bring an archived episode back into Up Next.
    @Test func archivingAnEpisodeThisDeviceDoesntSeeQueuedStillRemovesIt() {
        let notQueued = base.episodes.keys.first { !base.isQueued($0) }!
        let calls = LiveStore.calls(for: .setArchived(episodeId: notQueued, true), at: 5, base: base, deviceId: "d")
        #expect(calls.map(\.name) == ["episodes:setArchivedState", "queue:remove"])
        let unarchive = LiveStore.calls(for: .setArchived(episodeId: notQueued, false), at: 6, base: base, deviceId: "d")
        #expect(unarchive.map(\.name) == ["episodes:setArchivedState"])
    }

    @Test func markOlderPlayedUsesBeforePubDate() {
        let ep = base.episodes.values.first!
        let calls = LiveStore.calls(for: .markOlderPlayed(episodeId: ep.id), at: 5, base: base, deviceId: "d")
        #expect(calls.first?.name == "podcasts:markAllPlayed")
        #expect(calls.first?.args["beforePubDate"] == .number(ep.pubDate))
    }
}

@Suite struct SnapshotCacheTests {
    @Test func cacheRoundTrips() throws {
        let disk = tempDisk()
        defer { disk.erase() }
        var cache = LiveCache()
        cache.snapshot = MockData.snapshot(now: Date(timeIntervalSince1970: 1_790_000_000))
        cache.since = ["episodes": 123, "podcasts": 456]
        cache.syncedAt = 789
        cache.stats["2026"] = MockData.stats(year: 2026, currentYear: 2026)
        cache.years = [2026, 2025]
        try disk.save(cache)
        #expect(disk.loadCache() == cache)
        #expect(LiveStore.cachedSnapshot(disk: disk) == cache.snapshot)
    }

    @Test func liveResultsAreCachedForTheNextLaunch() async throws {
        let fake = FakeTransport()
        let disk = tempDisk()
        defer { disk.erase() }
        let store = makeStore(fake, disk)
        let stream = await store.snapshots()
        fake.push("podcasts:list", """
        [{"_id":"p1","_creationTime":1,"feedUrl":"https://a.example/feed","title":"Alpha","isPrivate":false,"subscribed":true,
          "subscriptionUpdatedAt":1,"episodeCount":1,"createdAt":1,"updatedAt":1,"appleId":617416468}]
        """)
        fake.push("queue:upNext", """
        [{"item":{"_id":"q1","episodeId":"e1","podcastId":"p1","orderKey":"a0","addedAt":5,"addedBy":"manual","orderUpdatedAt":5,"updatedAt":5},
          "row":{"episode":{"_id":"e1","podcastId":"p1","title":"One","pubDate":1000,"duration":3600,"transcripts":[],"isGhost":false,"firstSeenAt":1,"updatedAt":1},
                 "state":{"_id":"s1","episodeId":"e1","podcastId":"p1","position":120,"positionUpdatedAt":9,"played":false,"playedUpdatedAt":0,
                          "starred":true,"starredAt":7,"starredUpdatedAt":7,"archived":false,"archivedUpdatedAt":0,"inInbox":false,"inboxUpdatedAt":0,"updatedAt":9},
                 "podcast":{"_id":"p1","title":"Alpha","isPrivate":false}}}]
        """)
        var latest = LibrarySnapshot()
        for await s in stream {
            latest = s
            // The queue's own copy of the show has less in it, and either can come first.
            if s.queue.count == 1 && s.podcasts["p1"]?.appleId != nil { break }
        }
        #expect(latest.podcasts["p1"]?.appleId == "617416468")
        #expect(latest.state("e1").position == 120)
        #expect(latest.state("e1").isStarred)
        await store.flush()
        let reloaded = LiveStore.cachedSnapshot(disk: disk)
        #expect(reloaded.queue.map(\.episodeId) == ["e1"])
        #expect(reloaded.episodes["e1"]?.duration == 3600)
        await store.stop()
    }
}

@Suite struct SnapshotEmissionTests {
    /// Every feed check bumps the show's `lastFetchedAt` and `updatedAt`, and Convex re-sends the
    /// whole list. The app keeps neither, so listeners (every screen) hear nothing until a real change.
    @Test func resentFeedsWithNothingNewWakeNobody() async throws {
        let fake = FakeTransport()
        let disk = tempDisk()
        defer { disk.erase() }
        let store = makeStore(fake, disk)
        let stream = await store.snapshots()
        let titles = Titles()
        let reader = Task { for await s in stream { if let t = s.podcasts["p1"]?.title { await titles.add(t) } } }
        func library(_ title: String, checked: Int) -> String {
            """
            [{"_id":"p1","_creationTime":1,"feedUrl":"https://a.example/feed","title":"\(title)","isPrivate":false,"subscribed":true,
              "subscriptionUpdatedAt":1,"episodeCount":1,"createdAt":1,"updatedAt":\(checked),"lastFetchedAt":\(checked)}]
            """
        }
        fake.push("podcasts:list", library("Alpha", checked: 1))
        #expect(await eventually { await titles.all.last == "Alpha" })
        // Let the first catch-up land too, then count from there.
        try await Task.sleep(for: .milliseconds(200))
        let before = await titles.all.count
        for checked in 2...4 { fake.push("podcasts:list", library("Alpha", checked: checked)) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await titles.all.count == before)
        fake.push("podcasts:list", library("Beta", checked: 5))
        #expect(await eventually { await titles.all.last == "Beta" })
        #expect(await titles.all.count == before + 1)
        reader.cancel()
        await store.stop()
    }
}

@Suite struct LiveQueryRecoveryTests {
    /// Convex's own hiccups end a live query with an error too. It has to ask again, or that
    /// screen stops updating until the app's next launch.
    @Test(arguments: [
        TransportError.server("[Request ID: 1] Server Error"), .refused(code: "busy", message: "Try again soon"),
        .network("dropped"), .unauthorized("expired"),
    ])
    func aLiveQueryCarriesOnAfterAnError(_ error: TransportError) async throws {
        let fake = FakeTransport()
        let disk = tempDisk()
        defer { disk.erase() }
        let store = makeStore(fake, disk)
        let stream = await store.snapshots()
        let titles = Titles()
        let reader = Task { for await s in stream { if let t = s.podcasts["p1"]?.title { await titles.add(t) } } }
        #expect(await eventually { fake.subscriberCount("podcasts:list") == 1 })
        for _ in 1...2 {
            fake.fail("podcasts:list", error)
            #expect(await eventually { fake.subscriberCount("podcasts:list") == 1 })
        }
        fake.push("podcasts:list", """
        [{"_id":"p1","_creationTime":1,"feedUrl":"https://a.example/feed","title":"Alpha","isPrivate":false,"subscribed":true,
          "subscriptionUpdatedAt":1,"episodeCount":1,"createdAt":1,"updatedAt":1}]
        """)
        #expect(await eventually { await titles.all.last == "Alpha" })
        reader.cancel()
        await store.stop()
    }
}

private actor Titles {
    private(set) var all: [String] = []
    func add(_ t: String) { all.append(t) }
}

@Suite struct CatchUpTests {
    @Test func pagesTablesAndAppliesDeletions() async throws {
        let fake = FakeTransport()
        fake.respond = { name, args in
            guard name == "sync:changes", let table = args["table"]?.string else { return Data("null".utf8) }
            let cursor = args["paginationOpts"]?["cursor"]?.string
            let json: String
            switch (table, cursor) {
            case ("episodes", nil):
                json = #"{"page":[{"_id":"e1","podcastId":"p1","title":"One","pubDate":10,"transcripts":[],"isGhost":false,"firstSeenAt":1,"updatedAt":100}],"isDone":false,"continueCursor":"c1","maxUpdatedAt":100}"#
            case ("episodes", "c1"):
                json = #"{"page":[{"_id":"e2","podcastId":"p1","title":"Two","pubDate":20,"transcripts":[],"isGhost":true,"firstSeenAt":1,"updatedAt":250}],"isDone":true,"continueCursor":"c2","maxUpdatedAt":250}"#
            case ("queueItems", _):
                json = #"{"page":[{"_id":"q1","episodeId":"e1","podcastId":"p1","orderKey":"a1","addedAt":1,"addedBy":"auto","orderUpdatedAt":1,"updatedAt":90},{"_id":"q2","episodeId":"e2","podcastId":"p1","orderKey":"a0","addedAt":1,"addedBy":"manual","orderUpdatedAt":1,"updatedAt":95}],"isDone":true,"continueCursor":"x","maxUpdatedAt":95}"#
            case ("deletions", _):
                json = #"{"page":[{"_id":"d1","table":"queueItems","docId":"q2","episodeId":"e2","deletedAt":96,"updatedAt":96}],"isDone":true,"continueCursor":"x","maxUpdatedAt":96}"#
            case ("globalSettings", _):
                json = #"{"page":[{"_id":"g","skipBackSeconds":10,"newEpisodes":"none","fieldTimes":{},"updatedAt":50}],"isDone":true,"continueCursor":"x","maxUpdatedAt":50}"#
            default:
                json = #"{"page":[],"isDone":true,"continueCursor":"","maxUpdatedAt":null}"#
            }
            return Data(json.utf8)
        }
        let disk = tempDisk()
        defer { disk.erase() }
        let store = makeStore(fake, disk)
        await store.catchUp()
        let cache = await store.cachedState
        #expect(cache.snapshot.episodes.keys.sorted() == ["e1", "e2"])
        #expect(cache.snapshot.episodes["e2"]?.isGhost == true)
        #expect(cache.snapshot.queue.map(\.id) == ["q1"]) // q2 was deleted
        #expect(cache.snapshot.global.skipBack == 10)
        #expect(cache.snapshot.global.autoAdd == .dontAdd)
        #expect(cache.since["episodes"] == 250)
        #expect(cache.syncedAt != nil)

        // The next pass asks from the stored cursor; the server applies its own overlap.
        await store.catchUp()
        let episodeQueries = fake.queries.filter { $0.args["table"] == "episodes" }
        #expect(episodeQueries.first?.args["since"] == 0)
        #expect(episodeQueries.last?.args["since"] == 250)
        #expect(episodeQueries.allSatisfy { $0.args["token"] == nil })
    }

    /// The server keeps one tombstone per episode, pointed at the row it last removed. An episode
    /// removed, added back as a new row and removed again between two catch-ups leaves a
    /// tombstone naming the row this device never saw; the old row it has must still go, and a
    /// row added after the tombstone must stay. (Found by SyncSimulationTests.)
    @Test func aTombstoneForAnotherRowStillRemovesTheEpisodesOlderRow() async throws {
        let fake = FakeTransport()
        let pass = Counter()
        fake.respond = { name, args in
            guard name == "sync:changes", let table = args["table"]?.string else { return Data("null".utf8) }
            let first = pass.value == 0
            let json: String
            switch (table, first) {
            case ("queueItems", true):
                json = #"{"page":[{"_id":"qA","episodeId":"e1","orderKey":"a1","addedAt":1,"addedBy":"manual","updatedAt":100},{"_id":"qC","episodeId":"e2","orderKey":"a2","addedAt":1,"addedBy":"manual","updatedAt":100}],"isDone":true,"continueCursor":"x","maxUpdatedAt":100}"#
            case ("deletions", false):
                // e1: qA removed, qB added and removed since. e2: an old tombstone the overlap sends again.
                json = #"{"page":[{"table":"queueItems","docId":"qB","episodeId":"e1","updatedAt":300},{"table":"queueItems","docId":"qOld","episodeId":"e2","updatedAt":50}],"isDone":true,"continueCursor":"x","maxUpdatedAt":300}"#
            default:
                json = #"{"page":[],"isDone":true,"continueCursor":"","maxUpdatedAt":null}"#
            }
            if table == "deletions" { pass.value += 1 }
            return Data(json.utf8)
        }
        let disk = tempDisk()
        defer { disk.erase() }
        let store = makeStore(fake, disk)
        await store.catchUp()
        #expect(await store.cachedState.snapshot.queue.map(\.id) == ["qA", "qC"])
        await store.catchUp()
        #expect(await store.cachedState.snapshot.queue.map(\.id) == ["qC"])
    }

    /// Rows cached by an older build carry no server time, so a tombstone naming another row
    /// can't clear them. The first catch-up after the upgrade reads the whole queue and drops
    /// whatever the server no longer has.
    @Test func rowsCachedWithoutTheirTimeAreCheckedAgainstTheWholeQueue() async throws {
        let fake = FakeTransport()
        let pass = Counter()
        fake.respond = { name, args in
            guard name == "sync:changes", let table = args["table"]?.string else { return Data("null".utf8) }
            let json: String
            switch (table, pass.value) {
            case ("queueItems", 0):
                json = #"{"page":[{"_id":"qA","episodeId":"e1","orderKey":"a1","addedAt":1,"addedBy":"manual"},{"_id":"qC","episodeId":"e2","orderKey":"a2","addedAt":1,"addedBy":"manual"}],"isDone":true,"continueCursor":"x","maxUpdatedAt":100}"#
            case ("queueItems", _):
                #expect(args["since"]?.number == 0, "the queue wasn't read from the start")
                json = #"{"page":[{"_id":"qC","episodeId":"e2","orderKey":"a2","addedAt":1,"addedBy":"manual","updatedAt":100}],"isDone":true,"continueCursor":"x","maxUpdatedAt":100}"#
            default:
                json = #"{"page":[],"isDone":true,"continueCursor":"","maxUpdatedAt":null}"#
            }
            if table == "deletions" { pass.value += 1 }
            return Data(json.utf8)
        }
        let disk = tempDisk()
        defer { disk.erase() }
        let store = makeStore(fake, disk)
        await store.catchUp()
        #expect(await store.cachedState.snapshot.queue.map(\.id) == ["qA", "qC"])
        await store.catchUp()
        #expect(await store.cachedState.snapshot.queue.map(\.id) == ["qC"])
    }

    /// A background wake lands while the connection's own catch-up is still running. `catchUp`
    /// would return straight away, before anything the wake was for is in the cache.
    @Test func syncNowWaitsForAPassInFlightThenRunsItsOwn() async throws {
        let fake = FakeTransport()
        fake.queryDelay = .milliseconds(20)
        let disk = tempDisk()
        defer { disk.erase() }
        let store = makeStore(fake, disk)
        let inFlight = Task { await store.catchUp() }
        try await Task.sleep(for: .milliseconds(5))
        await store.syncNow()
        let passes = fake.queries.filter { $0.name == "sync:changes" }.count
        #expect(passes == 2 * LiveStore.syncTables.count)
        await inFlight.value
    }

    /// The outbox confirms something while a catch-up is running and asks for another. That ask
    /// used to be dropped, so a rejected edit stayed on screen until the 5-minute loop.
    @Test func aCatchUpAskedForMidPassRunsAgain() async throws {
        let fake = FakeTransport()
        fake.queryDelay = .milliseconds(20)
        let disk = tempDisk()
        defer { disk.erase() }
        let store = makeStore(fake, disk)
        let passes = { fake.queries.filter { $0.name == "sync:changes" }.count }
        let inFlight = Task { await store.catchUp() }
        while passes() == 0 { await Task.yield() }
        await store.catchUp()
        await inFlight.value
        for _ in 0..<300 where passes() < 2 * LiveStore.syncTables.count { try await Task.sleep(for: .milliseconds(10)) }
        #expect(passes() == 2 * LiveStore.syncTables.count, "the catch-up asked for mid-pass never ran")
    }

    /// The same, when the running pass belonged to a pull to refresh that was then cancelled
    /// (you left the page): the pass asked for meanwhile still runs, in a task of its own.
    @Test func aCatchUpAskedForMidPassRunsEvenIfThatCallerIsCancelled() async throws {
        let fake = FakeTransport()
        fake.queryDelay = .milliseconds(20)
        let disk = tempDisk()
        defer { disk.erase() }
        let store = makeStore(fake, disk)
        let passes = { fake.queries.filter { $0.name == "sync:changes" }.count }
        let inFlight = Task { await store.catchUp() }
        while passes() == 0 { await Task.yield() }
        await store.catchUp()
        inFlight.cancel()
        await inFlight.value
        // The cancelled pass stopped at its first table; the one asked for reads them all.
        for _ in 0..<300 where passes() < 1 + LiveStore.syncTables.count { try await Task.sleep(for: .milliseconds(10)) }
        #expect(passes() == 1 + LiveStore.syncTables.count, "the follow-up pass ran in the cancelled caller's task")
    }

    /// A pull to refresh waits out a pass that's running, and is cancelled meanwhile (you left the
    /// page). Its sleep threw at once, so it spun until that pass ended and then ran its own pass
    /// in the cancelled task, which failed. Now the running pass goes again for it.
    @Test func aCancelledSyncNowHandsItsPassToTheOneRunning() async throws {
        let fake = FakeTransport()
        fake.queryDelay = .milliseconds(20)
        let disk = tempDisk()
        defer { disk.erase() }
        let store = makeStore(fake, disk)
        let passes = { fake.queries.filter { $0.name == "sync:changes" }.count }
        let inFlight = Task { await store.catchUp() }
        while passes() == 0 { await Task.yield() }
        let waiting = Task { await store.syncNow() }
        waiting.cancel()
        await waiting.value
        await inFlight.value
        for _ in 0..<300 where passes() < 2 * LiveStore.syncTables.count { try await Task.sleep(for: .milliseconds(10)) }
        #expect(passes() == 2 * LiveStore.syncTables.count, "the cancelled wait's pass never ran")
    }
}


@Suite struct AccountSwitchTests {
    /// One folder per person under a temp deployment folder, like `LiveDisk.forUser`.
    private func perUser(_ root: URL) -> @Sendable (URL, String) -> LiveDisk {
        { _, user in LiveDisk(directory: root.appending(path: user)) }
    }

    @Test func eachPersonHasTheirOwnCacheAndOutbox() async throws {
        let fake = FakeTransport()
        fake.online = false
        let root = FileManager.default.temporaryDirectory.appending(path: "poddle-switch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LiveStore(
            deploymentURL: deployment, deviceId: "device-1", userId: "mike", auth: FixedToken("m"),
            transport: { _ in fake }, disk: perUser(root), timing: .fast, now: { TickingClock().now() }
        )
        let stream = await store.snapshots()
        var it = stream.makeAsyncIterator()
        _ = await it.next()
        try await store.send(.setStarred(episodeId: "ep1", true))
        #expect(await store.pendingEntries.count == 1)

        // Mike signs out: nothing to see, and nothing can be queued.
        await store.switchAccount(userId: nil, auth: nil)
        #expect(await store.pendingEntries.isEmpty)
        try await store.send(.setStarred(episodeId: "ep2", true))
        #expect(await store.pendingEntries.isEmpty)

        // Ana signs in: she starts empty, never sees Mike's queued action.
        await store.switchAccount(userId: "ana", auth: FixedToken("a"))
        #expect(await store.pendingEntries.isEmpty)
        #expect(await store.cachedState.snapshot.state("ep1").isStarred == false)
        try await store.send(.enqueue(episodeId: "ep3", position: .last))

        // Mike again: his queued star is still waiting, and replays once online, as him.
        await store.switchAccount(userId: "mike", auth: FixedToken("m"))
        #expect(await store.pendingEntries.map(\.mutation) == [.setStarred(episodeId: "ep1", true)])
        fake.online = true
        #expect(await eventually { await store.pendingEntries.isEmpty })
        #expect(fake.mutations.map(\.name) == ["episodes:setStarredState"])
        #expect(await fake.auth?.accessToken(forceRefresh: false) == "m")
        #expect(LiveDisk(directory: root.appending(path: "ana")).loadOutbox().pending.count == 1)
        await store.stop()
    }

    @Test func signedOutStartsNothing() async {
        let fake = FakeTransport()
        let store = LiveStore(
            deploymentURL: deployment, deviceId: "device-1", userId: nil, auth: nil,
            transport: { _ in fake }, disk: { _, _ in tempDisk() }, timing: .fast
        )
        _ = await store.snapshots()
        await store.catchUp()
        #expect(fake.queries.isEmpty)
        #expect(LiveStore.cachedSnapshot(disk: nil) == LibrarySnapshot())
    }
}

@Suite struct SharedLinkTests {
    @Test func fetchesALinkedEpisodeAndShowThatArentInTheLibrary() async throws {
        let fake = FakeTransport()
        fake.respond = { name, args in
            switch (name, args["episodeId"]?.string ?? args["podcastId"]?.string) {
            case ("episodes:get", "e9"?):
                Data(#"{"row":{"episode":{"_id":"e9","podcastId":"p9","title":"Shared","duration":600,"transcripts":[],"isGhost":false,"firstSeenAt":1,"updatedAt":1},"state":null,"podcast":{"_id":"p9","title":"Elsewhere","isPrivate":false}},"inQueue":false}"#.utf8)
            case ("podcasts:get", "p9"?):
                Data(#"{"podcast":{"_id":"p9","_creationTime":1,"feedUrl":"https://b.example/feed","title":"Elsewhere","description":"About it","isPrivate":false,"subscribed":false,"subscriptionUpdatedAt":0,"episodeCount":1,"createdAt":1,"updatedAt":1},"overrides":{},"resolved":{},"feed":{}}"#.utf8)
            case ("sync:changes", _):
                Data(#"{"page":[],"isDone":true,"continueCursor":"","maxUpdatedAt":null}"#.utf8)
            default: Data("null".utf8)
            }
        }
        let disk = tempDisk()
        defer { disk.erase() }
        let live = makeStore(fake, disk)
        let store = await MainActor.run { PoddleStore(dataSource: live, deviceId: "device-1") }

        #expect(await store.loadShared(.episode(id: "e9", startAt: 30)) == true)
        await MainActor.run {
            #expect(store.item("e9")?.episode.title == "Shared")
            #expect(store.podcast("p9")?.subscribed == false)
        }
        #expect(await store.loadShared(.show(id: "p9")) == true)
        await MainActor.run { #expect(store.podcast("p9")?.feedURL == "https://b.example/feed") }
        // Private feeds and unknown ids come back null from the server.
        #expect(await store.loadShared(.episode(id: "nope", startAt: nil)) == false)
        await live.stop()
    }
}

/// Chef's calls (the app's ChefConnection) go out on the store's own connection, signed in.
@Suite struct RawCallTests {
    @Test func rawCallsUseTheSignedInConnection() async throws {
        let fake = FakeTransport()
        let disk = tempDisk()
        defer { disk.erase() }
        let store = makeStore(fake, disk)

        // Before anything else has started the store, a raw call still goes out as Mike.
        let reply = try await store.rawMutation("chef:submitRequest", ["title": "Footer text"])
        #expect(String(decoding: reply, as: UTF8.self) == "true")
        #expect(fake.mutations == [.init(name: "chef:submitRequest", args: ["title": "Footer text"])])
        #expect(await fake.auth?.accessToken(forceRefresh: false) == "mike-token")

        fake.push("chef:amAdmin", "true")
        var updates = await store.rawSubscribe("chef:amAdmin", [:]).makeAsyncIterator()
        #expect(try await updates.next().map { String(decoding: $0, as: UTF8.self) } == "true")
        fake.push("chef:amAdmin", "false")
        #expect(try await updates.next().map { String(decoding: $0, as: UTF8.self) } == "false")
        await store.stop()
    }

    /// The e2e suite found a fresh sign-in auto-downloading for someone who'd turned it off:
    /// Up Next arrived before their settings, and housekeeping ran on the defaults.
    @Test func settingsAreOnlyReadyOnceTheyveSynced() async throws {
        let fake = FakeTransport()
        let disk = tempDisk()
        defer { disk.erase() }
        let store = makeStore(fake, disk)
        let stream = await store.snapshots()
        fake.push("queue:upNext", "[]")
        fake.push("settings:getGlobal", #"{"autoDownload":"never","playbackSpeed":1.5}"#)
        var latest = LibrarySnapshot()
        for await s in stream {
            latest = s
            if s.settingsSynced == true { break }
        }
        #expect(latest.global.speed == 1.5)
        #expect(LibrarySnapshot().settingsSynced == nil)
        await store.stop()
    }


    /// The e2e suite found a share link opened as the app started (mid sign-in) reporting a real
    /// episode as "not available". Only the server saying null means that now.
    @Test func sharedLinksRetryUntilTheConnectionIsReady() async throws {
        let fake = FakeTransport()
        fake.respond = { name, args in
            guard name == "episodes:get", args["episodeId"] == "e1" else { return Data("null".utf8) }
            return Data(#"""
            {"row":{"episode":{"_id":"e1","podcastId":"p1","title":"One","pubDate":1000,"duration":60,"transcripts":[],"isGhost":false,"firstSeenAt":1,"updatedAt":1},
                    "state":null,"podcast":{"_id":"p1","title":"Alpha","isPrivate":false}},"inQueue":false}
            """#.utf8)
        }
        let disk = tempDisk()
        defer { disk.erase() }
        let store = makeStore(fake, disk)
        fake.online = false
        Task {
            try? await Task.sleep(for: .milliseconds(30))
            fake.online = true
        }
        #expect(await store.loadShared(.episode(id: "e1", startAt: 40)))
        #expect(await !store.loadShared(.episode(id: "gone", startAt: nil)))
        await store.stop()
    }

}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0
    var value: Int { get { lock.lock(); defer { lock.unlock() }; return _value } set { lock.lock(); _value = newValue; lock.unlock() } }
}
