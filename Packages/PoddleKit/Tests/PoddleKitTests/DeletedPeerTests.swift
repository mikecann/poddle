import Foundation
import Testing
@testable import PoddleKit

/// Online transport whose app queries reject a tombstoned user. Auth refresh
/// stays separate, just as the real backend demonstrated in the first audit.
private final class DeletedAccountTransport: ConvexTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let fallback = FakeTransport()
    private var accepting = false
    private var tries = 0
    private var accepted = 0
    var attempts: Int { lock.withLock { tries } }
    var successes: Int { lock.withLock { accepted } }
    func revive() { lock.withLock { accepting = true } }
    func setAuth(_ source: (any AuthTokenSource)?) async { await fallback.setAuth(source) }
    func query(_ name: String, _ args: [String: JSONValue]) async throws -> Data {
        if !lock.withLock({ accepting }) { throw TransportError.refused(code: "accountDeleted", message: "Account deleted") }
        return try await fallback.query(name, args)
    }
    func mutation(_ name: String, _ args: [String: JSONValue]) async throws -> Data {
        let allowed = lock.withLock { tries += 1; if accepting { accepted += 1 }; return accepting }
        if !allowed { throw TransportError.refused(code: "accountDeleted", message: "Account deleted") }
        return try await fallback.mutation(name, args)
    }
    func action(_ name: String, _ args: [String: JSONValue]) async throws -> Data { try await query(name, args) }
    func subscribe(_ name: String, _ args: [String: JSONValue]) -> AsyncThrowingStream<Data, Error> {
        if lock.withLock({ accepting }) { return fallback.subscribe(name, args) }
        return AsyncThrowingStream { $0.finish(throwing: TransportError.refused(code: "accountDeleted", message: "Account deleted")) }
    }
    func connectionStates() -> AsyncStream<Bool> { fallback.connectionStates() } // online throughout
    func upload(to url: URL, data: Data, contentType: String) async throws -> Data {
        throw TransportError.refused(code: "accountDeleted", message: "Account deleted")
    }
}

@MainActor @Suite struct DeletedPeerTests {
    @Test func onlinePeerStopsItsOutboxAndSubscriptionsWhenDeletionIsAuthoritative() async throws {
        let server = FakeAuthServer()
        let sessions = MemorySessionStore()
        let cleanup = MemoryAccountCleanupStore()
        let config = LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!)
        let account = Account(config: config, store: sessions, http: server, cleanupStore: cleanup)
        try await account.signInForTesting(email: nil)
        let disk = tempDisk(); defer { disk.erase() }
        var cache = LiveCache(); cache.snapshot = MockData.snapshot()
        try disk.save(cache)
        let episodeId = cache.snapshot.episodes.keys.sorted().first!
        try disk.save(OutboxFile(pending: [OutboxEntry(mutation: .setStarred(episodeId: episodeId, true), at: 1,
            calls: [OutboxCall("episodes:setStarredState", ["episodeId": .string(episodeId), "starred": true, "at": 1])])]))
        let transport = DeletedAccountTransport()
        let store = LiveStore(deploymentURL: config.deploymentURL, deviceId: "peer", userId: account.userId,
            auth: account, transport: { _ in transport }, disk: { _, _ in disk }, timing: .fast)
        _ = await store.snapshots()
        #expect(await eventually { await store.userId == nil })
        #expect(!account.isSignedIn)
        #expect(sessions.load() == nil)
        #expect(await store.pendingEntries.isEmpty)
        #expect(await store.cachedState.snapshot.podcasts.isEmpty)
        #expect(cleanup.load().first?.phase == .confirmed)
        let tries = transport.attempts
        transport.revive()
        try await Task.sleep(for: .milliseconds(80))
        #expect(transport.attempts == tries)
        #expect(transport.successes == 0)
        // The app drains this durable intent only after the old store and playback let go.
        try account.finishCleanup(userId: "user-1") { try disk.eraseForAccountDeletion() }
        #expect(disk.loadCache() == nil)
        #expect(disk.loadOutbox().pending.isEmpty)
        await store.stop()
    }
}

/// Queries still answer, but every action hits Convex hiccups first and then the deletion.
private final class HiccupThenDeletedTransport: ConvexTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let fallback = FakeTransport()
    private var hiccups: Int
    private var tried: [String] = []
    init(hiccups: Int) { self.hiccups = hiccups }
    var attempts: [String] { lock.withLock { tried } }
    func setAuth(_ source: (any AuthTokenSource)?) async { await fallback.setAuth(source) }
    func query(_ name: String, _ args: [String: JSONValue]) async throws -> Data { try await fallback.query(name, args) }
    func mutation(_ name: String, _ args: [String: JSONValue]) async throws -> Data {
        let hiccup = lock.withLock { tried.append(name); hiccups -= 1; return hiccups >= 0 }
        throw hiccup ? TransportError.server("[Request ID: 1] Server Error") : TransportError.refused(code: "accountDeleted", message: "Account deleted")
    }
    func action(_ name: String, _ args: [String: JSONValue]) async throws -> Data { try await fallback.action(name, args) }
    func subscribe(_ name: String, _ args: [String: JSONValue]) -> AsyncThrowingStream<Data, Error> { fallback.subscribe(name, args) }
    func connectionStates() -> AsyncStream<Bool> { fallback.connectionStates() }
    func upload(to url: URL, data: Data, contentType: String) async throws -> Data { try await fallback.upload(to: url, data: data, contentType: contentType) }
}

@MainActor @Suite struct RetryThenDeletedTests {
    /// A server error is retried, then parked. Neither the retries nor what they parked may
    /// outlive the account: 3 hiccups end mid-retry, one past the limit ends with an action parked.
    @Test(arguments: [3, LiveStore.serverRetries + 1])
    func serverErrorRetriesAndParkedActionsEndWithTheAccount(hiccups: Int) async throws {
        let config = LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!)
        let sessions = MemorySessionStore()
        let cleanup = MemoryAccountCleanupStore()
        let account = Account(config: config, store: sessions, http: FakeAuthServer(), cleanupStore: cleanup)
        try await account.signInForTesting(email: nil)
        let root = tempDisk(); defer { root.erase() }
        let disk = LiveDisk(directory: root.directory.appending(path: "A"), retirementURL: root.directory.appending(path: ".retired/A"))
        let transport = HiccupThenDeletedTransport(hiccups: hiccups)
        let store = LiveStore(deploymentURL: config.deploymentURL, deviceId: "peer", userId: account.userId, auth: account,
            transport: { _ in transport }, disk: { _, _ in disk }, timing: .fast)
        _ = await store.snapshots()
        try await store.send(.setStarred(episodeId: "ep1", true))
        try await store.send(.setPlayed(episodeId: "ep2", true))
        #expect(await eventually { await store.userId == nil })
        let parked = hiccups > LiveStore.serverRetries
        #expect(transport.attempts.count == hiccups + 1)
        #expect(transport.attempts.last == (parked ? "episodes:setPlayedState" : "episodes:setStarredState"))
        #expect(disk.loadOutbox().failed.count == (parked ? 1 : 0))
        #expect(!account.isSignedIn)
        #expect(cleanup.load().first?.phase == .confirmed)
        #expect(await store.pendingEntries.isEmpty)
        #expect(await store.failedEntries.isEmpty)
        // "Try again" on what was parked has nothing left to send, now or after the backoff.
        await store.retryFailed()
        try await Task.sleep(for: .milliseconds(80))
        #expect(transport.attempts.count == hiccups + 1)
        try account.finishCleanup(userId: "user-1") { try disk.eraseForAccountDeletion() }
        #expect(!FileManager.default.fileExists(atPath: disk.directory.path(percentEncoded: false)))
        await store.stop()
    }
}

@MainActor @Suite struct OneShotDeletionTests {
    @Test(arguments: ["refresh", "forYou", "setKey", "removeKey", "stats", "years", "yearInReview", "rawMutation", "rawSubscribe", "import"])
    func firstDeletionErrorRetiresTheAccountWithoutWaitingForAnotherSubscription(path: String) async throws {
        let config = LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!)
        let sessions = MemorySessionStore()
        let cleanup = MemoryAccountCleanupStore()
        let account = Account(config: config, store: sessions, http: FakeAuthServer(), cleanupStore: cleanup)
        try await account.signInForTesting(email: nil)
        let disk = tempDisk(); defer { disk.erase() }
        let transport = DeletedAccountTransport()
        let live = LiveStore(deploymentURL: config.deploymentURL, deviceId: "one-shot", userId: account.userId, auth: account,
            transport: { _ in transport }, disk: { _, _ in disk }, timing: .fast)
        do {
            switch path {
            case "refresh": try await live.refresh(podcastId: nil)
            case "forYou": _ = try await live.forYou()
            case "setKey": try await live.setExaKey("synthetic")
            case "removeKey": try await live.removeExaKey()
            case "stats": _ = try await live.stats(year: 2026)
            case "years": _ = try await live.availableYears()
            case "yearInReview": _ = try await live.yearInReview(year: 2026)
            case "rawMutation": _ = try await live.rawMutation("chef:submitRequest", [:])
            case "rawSubscribe":
                var stream = await live.rawSubscribe("chef:list", [:]).makeAsyncIterator()
                _ = try await stream.next()
            case "import":
                var stream = await live.importOvercast(fileName: "export.opml", data: Data(), assumedSpeed: 2).makeAsyncIterator()
                _ = try await stream.next()
                _ = try await stream.next()
            default: Issue.record("Unknown test path")
            }
            Issue.record("Deleted account call should fail")
        } catch {}
        #expect(!account.isSignedIn)
        #expect(sessions.load() == nil)
        #expect(cleanup.load().first?.phase == .confirmed)
        #expect(await live.userId == nil)
        await live.stop()
    }
}
