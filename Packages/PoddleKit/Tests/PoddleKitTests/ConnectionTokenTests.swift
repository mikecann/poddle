import Foundation
import Testing
@testable import PoddleKit

private actor TwoAccounts: ConvexHTTPCalling {
    func call(_ kind: String, _ path: String, _ args: [String: JSONValue], token: String?) async throws -> JSONValue {
        if path == "auth:signInForTesting" {
            let id = args["email"]?.string ?? "A"
            return ["status": "complete", "tokens": ["accessToken": .string(id), "accessTokenExpiresAt": 9e15,
                "refreshToken": .string("refresh-" + id), "refreshTokenExpiresAt": 9e15, "userId": .string(id)]]
        }
        return .null
    }
}

/// Pauses a queued mutation before the SDK asks its captured auth callback for a token. It
/// deliberately ignores Task cancellation, as pending SDK/FFI work can outlive its Swift task.
private final class HeldAuthenticationTransport: ConvexTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let fallback = FakeTransport()
    private var source: (any AuthTokenSource)?
    private var release: CheckedContinuation<Void, Never>?
    private var waiting = false
    private var used: [String] = []
    var isWaiting: Bool { lock.withLock { waiting } }
    var committedAs: [String] { lock.withLock { used } }
    func resume() { lock.withLock { release?.resume(); release = nil } }
    func setAuth(_ source: (any AuthTokenSource)?) async { lock.withLock { self.source = source } }
    func query(_ name: String, _ args: [String: JSONValue]) async throws -> Data { try await fallback.query(name, args) }
    func mutation(_ name: String, _ args: [String: JSONValue]) async throws -> Data {
        let callback = lock.withLock { source }
        await withCheckedContinuation { continuation in lock.withLock { release = continuation; waiting = true } }
        guard let token = await callback?.accessToken(forceRefresh: false) else { throw TransportError.unauthorized("Connection retired") }
        lock.withLock { used.append(token) }
        return Data("true".utf8)
    }
    func action(_ name: String, _ args: [String: JSONValue]) async throws -> Data { try await query(name, args) }
    func subscribe(_ name: String, _ args: [String: JSONValue]) -> AsyncThrowingStream<Data, Error> { fallback.subscribe(name, args) }
    func connectionStates() -> AsyncStream<Bool> { fallback.connectionStates() }
    func upload(to url: URL, data: Data, contentType: String) async throws -> Data { try await fallback.upload(to: url, data: data, contentType: contentType) }
}

@MainActor @Suite struct ConnectionTokenTests {
    @Test func callbackStartingAfterTheNextSignInCannotBorrowItsToken() async throws {
        let config = LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!)
        let account = Account(config: config, store: MemorySessionStore(), http: TwoAccounts())
        try await account.signInForTesting(email: "A")
        let oldSource = account.connectionTokenSource(userId: "A")
        #expect(await oldSource.accessToken(forceRefresh: false) == "A")
        await account.signOut()
        try await account.signInForTesting(email: "B")
        #expect(await oldSource.accessToken(forceRefresh: false) == nil)
        #expect(await account.connectionTokenSource(userId: "B").accessToken(forceRefresh: false) == "B")
        // Reauthenticating the same user is also a different session lifetime.
        let firstB = account.connectionTokenSource(userId: "B")
        await account.signOut()
        try await account.signInForTesting(email: "B")
        #expect(await firstB.accessToken(forceRefresh: false) == nil)
    }

    @Test func pendingOldMutationCannotWriteAsTheNextAccount() async throws {
        let config = LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!)
        let account = Account(config: config, store: MemorySessionStore(), http: TwoAccounts())
        try await account.signInForTesting(email: "A")
        let disk = tempDisk(); defer { disk.erase() }
        let transport = HeldAuthenticationTransport()
        let live = LiveStore(deploymentURL: config.deploymentURL, deviceId: "device", userId: "A", auth: account,
            transport: { _ in transport }, disk: { _, _ in disk }, timing: .fast)
        _ = await live.snapshots()
        try await live.send(.setStarred(episodeId: "shared-episode", true))
        #expect(await eventually { transport.isWaiting })
        await account.signOut()
        try await account.signInForTesting(email: "B")
        await live.stop()
        transport.resume()
        try await Task.sleep(for: .milliseconds(30))
        #expect(transport.committedAs.isEmpty)
        #expect(account.userId == "B")
        #expect(disk.loadOutbox().pending.count == 1)
    }
}

@MainActor @Suite struct DeferredMutationPermitTests {
    @Test func aCapturedRawOrStorePermitCannotStartWorkAfterASwitch() async throws {
        let disk = tempDisk(); defer { disk.erase() }
        let fake = FakeTransport()
        let live = LiveStore(deploymentURL: URL(string: "http://127.0.0.1:3450")!, deviceId: "d", userId: "A", auth: FixedToken("A"),
            transport: { _ in fake }, disk: { _, _ in disk }, timing: .fast)
        let old = live.captureConnectionPermit()
        await live.switchAccount(userId: "B", auth: FixedToken("B"))
        await #expect(throws: TransportError.self) { try await live.send(.setStarred(episodeId: "shared", true), permit: old) }
        await #expect(throws: TransportError.self) { _ = try await live.rawMutation("chef:submitRequest", ["title": "A"], permit: old) }
        var stream = await live.rawSubscribe("chef:list", [:], permit: old).makeAsyncIterator()
        do { _ = try await stream.next(); Issue.record("A retired stream should fail") }
        catch { #expect(error is TransportError) }
        #expect(await live.pendingEntries.isEmpty)
        #expect(fake.mutations.isEmpty)
        await live.stop()
    }

    @Test func aMutationAlreadyYieldedByTheUIIsDiscardedOnAccountReset() async throws {
        let disk = tempDisk(); defer { disk.erase() }
        let fake = FakeTransport()
        let live = LiveStore(deploymentURL: URL(string: "http://127.0.0.1:3450")!, deviceId: "d", userId: "A", auth: FixedToken("A"),
            transport: { _ in fake }, disk: { _, _ in disk }, timing: .fast)
        let ui = PoddleStore(dataSource: live, seed: MockData.snapshot())
        ui.perform(.setStarred(episodeId: "ep_hardfork_shop", true))
        // No actor hop: the MainActor stream consumer cannot have drained A's action yet.
        ui.resetForAccountChange(seed: MockData.snapshot())
        await live.switchAccount(userId: "B", auth: FixedToken("B"))
        try await Task.sleep(for: .milliseconds(40))
        #expect(await live.pendingEntries.isEmpty)
        #expect(fake.mutations.isEmpty)
        await live.stop()
    }
}
