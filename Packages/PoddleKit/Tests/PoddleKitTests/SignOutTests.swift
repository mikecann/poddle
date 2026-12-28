import Foundation
import Testing
@testable import PoddleKit

private let deployment = URL(string: "http://127.0.0.1:3450")!

/// Each person's own folder, as the app keeps them.
private func accountDisk(_ root: LiveDisk, _ userId: String) -> LiveDisk {
    LiveDisk(directory: root.directory.appending(path: userId), retirementURL: root.directory.appending(path: ".retired/\(userId)"))
}

/// Where the queued actions say they got to.
private func positions(_ outbox: [OutboxEntry]) -> [Double] {
    outbox.compactMap { if case let .savePosition(_, position, _) = $0.mutation { position } else { nil } }
}

/// The player saves where it got to as it stops, which is just after the session has ended.
@MainActor @Suite struct SignOutPositionTests {
    private let root = tempDisk()
    private let position = Mutation.savePosition(episodeId: "ep_hardfork_shop", position: 321, device: "d")

    private func live(_ transport: FakeTransport, userId: String = "A", auth: any AuthTokenSource = FixedToken("A")) -> LiveStore {
        let root = root
        return LiveStore(deploymentURL: deployment, deviceId: "d", userId: userId, auth: auth, transport: { _ in transport },
            disk: { _, id in accountDisk(root, id) }, timing: .fast)
    }

    @Test func signingOutWhilePlayingKeepsWhereTheyGotTo() async throws {
        defer { root.erase() }
        let account = Account(config: LiveConfig(deploymentURL: deployment), store: MemorySessionStore(), http: FakeAuthServer())
        try await account.signInForTesting(email: nil)
        let transport = FakeTransport(); transport.online = false
        let live = live(transport, userId: "user-1", auth: account)
        let store = PoddleStore(dataSource: live, seed: MockData.snapshot())
        let player = account.observeSessionChanges { userId in if userId == nil { store.savePosition("ep_hardfork_shop", 321) } }
        defer { account.removeSessionObserver(player) }
        await account.signOut()
        let theirs = accountDisk(root, "user-1")
        #expect(await eventually { positions(theirs.loadOutbox().pending) == [321] })
        await live.stop()
    }

    /// The store has already been cleared for the next person when it comes to be sent, and the
    /// connection may have let go of the session before the player stopped.
    @Test(arguments: [true, false]) func itSurvivesTheStoreBeingCleared(connectionWentFirst: Bool) async throws {
        defer { root.erase() }
        let transport = FakeTransport(); transport.online = false
        let live = live(transport)
        let store = PoddleStore(dataSource: live, seed: MockData.snapshot())
        if connectionWentFirst { await live.switchAccount(userId: nil, auth: nil) }
        store.savePosition("ep_hardfork_shop", 321)
        store.resetForAccountChange()
        await live.switchAccount(userId: "B", auth: FixedToken("B"))
        store.resetForAccountChange()
        let a = accountDisk(root, "A"), b = accountDisk(root, "B")
        #expect(await eventually { positions(a.loadOutbox().pending) == [321] })
        transport.online = true
        try await Task.sleep(for: .milliseconds(40))
        #expect(b.loadOutbox().pending.isEmpty)
        #expect(await live.pendingEntries.isEmpty)
        #expect(transport.mutations.isEmpty)
        #expect(store.lastError == nil)
        await live.stop()
    }

    @Test func aLateOneJoinsTheirUnsentActionsNotTheNextPersons() async throws {
        defer { root.erase() }
        let transport = FakeTransport(); transport.online = false
        let live = live(transport)
        let permit = live.captureConnectionPermit()
        try await live.send(.setStarred(episodeId: "ep_hardfork_shop", true))
        await live.switchAccount(userId: "B", auth: FixedToken("B"))
        try await live.send(.setStarred(episodeId: "ep_syntax_912", true))
        try await live.send(position, permit: permit)
        #expect(accountDisk(root, "A").loadOutbox().pending.map(\.mutation) == [.setStarred(episodeId: "ep_hardfork_shop", true), position])
        #expect(await live.pendingEntries.map(\.mutation) == [.setStarred(episodeId: "ep_syntax_912", true)])
        // Back as A, it goes to the server.
        await live.switchAccount(userId: "A", auth: FixedToken("A"))
        _ = await live.snapshots()
        transport.online = true
        #expect(await eventually { transport.mutations.map(\.name) == ["episodes:setStarredState", "episodes:updatePosition"] })
        await live.stop()
    }

    @Test func aDeletedAccountGetsNothingBack() async throws {
        defer { root.erase() }
        let live = live(FakeTransport())
        let permit = live.captureConnectionPermit()
        await live.switchAccount(userId: nil, auth: nil)
        try accountDisk(root, "A").eraseForAccountDeletion()
        await #expect(throws: CocoaError.self) { try await live.send(position, permit: permit) }
        #expect(!FileManager.default.fileExists(atPath: accountDisk(root, "A").directory.path(percentEncoded: false)))
        await live.stop()
    }
}

/// Hands out one connection per sign-in.
private final class Connections: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [FakeTransport]
    init(_ transports: [FakeTransport]) { waiting = transports }
    func next() -> FakeTransport { lock.withLock { waiting.count > 1 ? waiting.removeFirst() : waiting[0] } }
}

@MainActor @Suite struct SharedLinkOwnerTests {
    private let link = ShareLinks.Target.episode(id: "e1", startAt: 40)
    /// Asks again after 0.3, 0.6, 0.9 s and so on, eight times in all.
    private let timing = LiveStore.Timing(retry: .milliseconds(300), maxRetry: .milliseconds(300), saveDelay: .zero, emitDelay: .zero, resyncEvery: .seconds(3600))

    /// A connection that has the shared episode.
    private func connection() -> FakeTransport {
        let fake = FakeTransport()
        let empty = fake.respond
        fake.respond = { name, args in
            guard name == "episodes:get" else { return empty(name, args) }
            return Data(#"""
            {"row":{"episode":{"_id":"e1","podcastId":"p1","title":"One","pubDate":1000,"duration":60,"transcripts":[],"isGhost":false,"firstSeenAt":1,"updatedAt":1},
                    "state":null,"podcast":{"_id":"p1","title":"Alpha","isPrivate":false}},"inQueue":false}
            """#.utf8)
        }
        return fake
    }

    @Test func aLinkOneOpensIsNeverShownToTheNext() async throws {
        let root = tempDisk(); defer { root.erase() }
        let first = connection(), second = connection()
        first.queriesHeld = true
        let connections = Connections([first, second])
        let live = LiveStore(deploymentURL: deployment, deviceId: "d", userId: "A", auth: FixedToken("A"), transport: { _ in connections.next() },
            disk: { _, id in accountDisk(root, id) }, timing: timing)
        let store = PoddleStore(dataSource: live)
        let opened = Task { await store.loadShared(link) }
        #expect(await eventually { first.queries.contains { $0.name == "episodes:get" } })
        await live.switchAccount(userId: "B", auth: FixedToken("B"))
        store.resetForAccountChange()
        first.queriesHeld = false
        #expect(await opened.value == nil)
        #expect(!second.queries.contains { $0.name == "episodes:get" })
        #expect(store.episode("e1") == nil)
        // Opened by B, it's B's.
        #expect(await store.loadShared(link) == true)
        await live.stop()
    }

    /// They tapped it signed out, or their session ended while it loaded: it waits for them to sign in.
    @Test(arguments: [nil, "A"]) func aLinkWaitsForSigningIn(openedBy: String?) async throws {
        let root = tempDisk(); defer { root.erase() }
        let offline = connection(); offline.online = false
        let connections = Connections([offline, offline, connection()])
        let live = LiveStore(deploymentURL: deployment, deviceId: "d", userId: openedBy, auth: openedBy.map(FixedToken.init), transport: { _ in connections.next() },
            disk: { _, id in accountDisk(root, id) }, timing: timing)
        let store = PoddleStore(dataSource: live)
        let opened = Task { await store.loadShared(link) }
        try await Task.sleep(for: .milliseconds(20))
        await live.switchAccount(userId: nil, auth: nil)
        store.resetForAccountChange()
        // Long enough for it to have asked with nobody signed in.
        try await Task.sleep(for: .milliseconds(400))
        await live.switchAccount(userId: "A", auth: FixedToken("A"))
        store.resetForAccountChange()
        #expect(await opened.value == true)
        await live.stop()
    }
}

/// Takes a moment to sign in, and refuses whatever's asked before it has, as the server does.
private final class SlowSignInTransport: ConvexTransport, @unchecked Sendable {
    let base = FakeTransport()
    private let lock = NSLock()
    private var signedIn = false
    private var _tooEarly: [String] = []
    var tooEarly: [String] { lock.withLock { _tooEarly } }
    func setAuth(_ source: (any AuthTokenSource)?) async {
        try? await Task.sleep(for: .milliseconds(60))
        lock.withLock { signedIn = source != nil }
    }
    private func check(_ name: String) throws {
        guard lock.withLock({ if !signedIn { _tooEarly.append(name) }; return signedIn }) else { throw TransportError.unauthorized("Sign in first") }
    }
    func query(_ name: String, _ args: [String: JSONValue]) async throws -> Data { try check(name); return try await base.query(name, args) }
    func mutation(_ name: String, _ args: [String: JSONValue]) async throws -> Data { try check(name); return try await base.mutation(name, args) }
    func action(_ name: String, _ args: [String: JSONValue]) async throws -> Data { try check(name); return try await base.action(name, args) }
    func subscribe(_ name: String, _ args: [String: JSONValue]) -> AsyncThrowingStream<Data, Error> {
        do { try check(name) } catch { return AsyncThrowingStream { $0.finish(throwing: error) } }
        return base.subscribe(name, args)
    }
    func connectionStates() -> AsyncStream<Bool> { base.connectionStates() }
    func upload(to url: URL, data: Data, contentType: String) async throws -> Data { try await base.upload(to: url, data: data, contentType: contentType) }
}

@Suite struct StoppedConnectionTests {
    /// Signing out clears the screens as the connection stops, and they ask for the library again
    /// straight away. Whatever it asked then would be refused, with nobody's sign-in on the connection.
    @Test func itDoesntStartAgainForWhoeverJustLeft() async throws {
        let disk = tempDisk(); defer { disk.erase() }
        try disk.save(OutboxFile(pending: [OutboxEntry(mutation: .setStarred(episodeId: "ep1", true), at: 1,
            calls: [OutboxCall("episodes:setStarredState", ["episodeId": "ep1", "starred": true, "at": 1])])]))
        let transport = FakeTransport()
        let live = LiveStore(deploymentURL: deployment, deviceId: "d", userId: "A", auth: FixedToken("A"), transport: { _ in transport },
            disk: { _, _ in disk }, timing: .fast)
        await live.stop()
        let screens = Task { for await _ in await live.snapshots() {} }
        defer { screens.cancel() }
        try await Task.sleep(for: .milliseconds(60))
        #expect(transport.subscriberCount("podcasts:list") == 0)
        #expect(transport.mutations.isEmpty)
        // The next sign-in starts it, theirs or anyone's.
        await live.switchAccount(userId: "A", auth: FixedToken("A"))
        #expect(await eventually { transport.subscriberCount("podcasts:list") == 1 && transport.mutations.count == 1 })
        await live.stop()
    }

    /// A sync that was waiting its turn, or a show's page just opening, can still ask. Being refused
    /// mustn't end things early: their last listening report is about to go in their outbox.
    @Test func whateverStillAsksLeavesTheRestToTheSignOut() async throws {
        let disk = tempDisk(); defer { disk.erase() }
        let transport = SlowSignInTransport()
        let live = LiveStore(deploymentURL: deployment, deviceId: "d", userId: "A", auth: FixedToken("A"), transport: { _ in transport },
            disk: { _, _ in disk }, timing: .fast)
        let screens = Task { for await _ in await live.snapshots() {} }
        defer { screens.cancel() }
        #expect(await eventually { transport.base.queries.contains { $0.name == "sync:changes" } })
        await live.stop()
        await live.catchUp()
        await live.syncNow()
        #expect(transport.tooEarly.isEmpty)
        #expect(await live.userId == "A")
        let page = Task { await live.observePodcast("pod1") }
        defer { page.cancel() }
        #expect(await eventually { !transport.tooEarly.isEmpty })
        try await Task.sleep(for: .milliseconds(60))
        #expect(await live.userId == "A")
    }
}

@Suite struct SignInOrderTests {
    /// Each one refused would force a token refresh for nothing.
    @Test func nothingIsAskedBeforeTheConnectionHasSignedIn() async throws {
        let disk = tempDisk(); defer { disk.erase() }
        try disk.save(OutboxFile(pending: [OutboxEntry(mutation: .setStarred(episodeId: "ep1", true), at: 1,
            calls: [OutboxCall("episodes:setStarredState", ["episodeId": "ep1", "starred": true, "at": 1])])]))
        let transport = SlowSignInTransport()
        let live = LiveStore(deploymentURL: deployment, deviceId: "d", userId: "A", auth: FixedToken("A"), transport: { _ in transport },
            disk: { _, _ in disk }, timing: .fast)
        _ = await live.snapshots()
        let base = transport.base
        #expect(await eventually { base.subscriberCount("podcasts:list") == 1 && base.mutations.count == 1 && base.queries.contains { $0.name == "sync:changes" } })
        #expect(transport.tooEarly.isEmpty)
        await live.stop()
    }
}
