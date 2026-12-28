import Foundation
import Testing
@testable import PoddleKit

/// Answers Convex Auth's functions like the server would.
final class FakeAuthServer: ConvexHTTPCalling, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []
    private var _refreshes = 0
    var calls: [String] { lock.withLock { _calls } }
    var refreshes: Int { lock.withLock { _refreshes } }
    var expiresIn: Double = 60_000
    var revoked = false
    var offline = false
    var refuseDelete = false
    var accountDeleted = false
    /// Which tokens the next sign-in hands out, so a second person's session differs from the first's.
    var signInTokens = 0
    private var _holdNext = false
    private var _held: CheckedContinuation<Void, Never>?
    /// The next refresh waits for `releaseRefresh()` instead of answering after 20 ms.
    var holdNextRefresh: Bool { get { lock.withLock { _holdNext } } set { lock.withLock { _holdNext = newValue } } }
    var refreshHeld: Bool { lock.withLock { _held != nil } }
    func releaseRefresh() { lock.withLock { () -> CheckedContinuation<Void, Never>? in defer { _held = nil }; return _held }?.resume() }
    private var _deleteToken: String?
    private var _appleArgs: [String: JSONValue]?
    var appleArgs: [String: JSONValue]? { lock.withLock { _appleArgs } }
    var deleteToken: String? { lock.withLock { _deleteToken } }

    func tokens(_ n: Int) -> JSONValue {
        ["accessToken": .string("access-\(n)"), "accessTokenExpiresAt": .number(Date().timeIntervalSince1970 * 1000 + expiresIn),
         "refreshToken": .string("refresh-\(n)"), "refreshTokenExpiresAt": 9e15, "userId": "user-1"]
    }

    func call(_ kind: String, _ path: String, _ args: [String: JSONValue], token: String?) async throws -> JSONValue {
        lock.withLock { _calls.append(path) }
        if offline { throw AccountError.network("offline") }
        switch path {
        case "auth:signInForTesting":
            if args["email"] == "stranger@example.com" { throw AccountError.inviteOnly("Poddle is invite-only for now.") }
            return ["status": "complete", "tokens": tokens(signInTokens)]
        case "users:me":
            return ["userId": "user-1", "name": "Mike", "email": "mike.cann@gmail.com", "picture": nil]
        case "users:isDeleted": return .bool(accountDeleted)
        case "auth:refreshSession":
            if lock.withLock({ () -> Bool in defer { _holdNext = false }; return _holdNext }) {
                await withCheckedContinuation { c in lock.withLock { _held = c } }
            } else {
                try await Task.sleep(for: .milliseconds(20))
            }
            if revoked { return ["kind": "noSession"] }
            let n = lock.withLock { _refreshes += 1; return _refreshes }
            return ["kind": "rotated", "tokens": tokens(n)]
        case "users:deleteAccount":
            if refuseDelete { throw AccountError.failed("Sign in first") }
            lock.withLock { _deleteToken = token }
            return ["deletionId": "d1"]
        case "auth:signInWithAppleNative":
            lock.withLock { _appleArgs = args }
            if args["identityToken"] == "stranger-token" { throw AccountError.inviteOnly("Poddle is invite-only for now.") }
            return ["status": "complete", "tokens": tokens(0)]
        case "auth:startSignInWithGoogle":
            return ["redirect": "https://accounts.google.com/o/oauth2/auth?x=1", "state": "st"]
        case "auth:completeSignInWithGoogle":
            #expect(args["code"] == "abc" && args["state"] == "st")
            return ["status": "complete", "tokens": tokens(0)]
        default:
            return .null
        }
    }
}

private let config = LiveConfig(deploymentURL: URL(string: "https://striped-turtle-260.ap-southeast-2.convex.cloud")!)

@MainActor
@Suite struct AccountTests {
    @Test func siteURLIsTheConvexSite() {
        #expect(config.siteURL.absoluteString == "https://striped-turtle-260.ap-southeast-2.convex.site")
        #expect(config.deploymentName == "striped-turtle-260")
    }

    @Test func testSignInSavesTheSessionAndWhoItIs() async throws {
        let server = FakeAuthServer()
        let store = MemorySessionStore()
        let account = Account(config: config, store: store, http: server)
        #expect(!account.isSignedIn)
        try await account.signInForTesting(email: "mike.cann@gmail.com")
        #expect(account.profile == .init(userId: "user-1", name: "Mike", email: "mike.cann@gmail.com", picture: nil))
        #expect(store.load()?.refreshToken == "refresh-0")
        // A relaunch picks it straight back up, offline or not.
        #expect(Account(config: config, store: store, http: server).userId == "user-1")
    }

    @Test func inviteOnlyComesThroughAsItsOwnError() async {
        let account = Account(config: config, store: MemorySessionStore(), http: FakeAuthServer())
        await #expect(throws: AccountError.inviteOnly("Poddle is invite-only for now.")) {
            try await account.signInForTesting(email: "stranger@example.com")
        }
        #expect(!account.isSignedIn)
    }

    @Test func webSignInRoundTrip() async throws {
        let server = FakeAuthServer()
        let account = Account(config: config, store: MemorySessionStore(), http: server)
        let (page, state) = try await account.startWebSignIn(.google)
        #expect(page.host() == "accounts.google.com")
        #expect(account.returnURL.absoluteString == "https://striped-turtle-260.ap-southeast-2.convex.site/app/signed-in")
        await #expect(throws: AccountError.cancelled) {
            try await account.completeWebSignIn(.google, landedOn: URL(string: "poddle://signed-in?convexAuthError=access_denied")!, state: state)
        }
        try await account.completeWebSignIn(.google, landedOn: URL(string: "poddle://signed-in?convexAuthCode=abc")!, state: state)
        #expect(account.userId == "user-1")
    }

    @Test func nativeAppleSignInSendsAppleTokenAndNonce() async throws {
        let server = FakeAuthServer()
        let account = Account(config: config, store: MemorySessionStore(), http: server)
        try await account.signInWithApple(identityToken: "apple-jwt", nonce: "raw-nonce", firstName: "Pat", lastName: nil)
        #expect(account.userId == "user-1")
        #expect(server.appleArgs == ["identityToken": "apple-jwt", "nonce": "raw-nonce", "firstName": "Pat"])
    }

    @Test func nativeAppleSignInPassesInviteOnlyThrough() async {
        let account = Account(config: config, store: MemorySessionStore(), http: FakeAuthServer())
        await #expect(throws: AccountError.inviteOnly("Poddle is invite-only for now.")) {
            try await account.signInWithApple(identityToken: "stranger-token", nonce: "n", firstName: nil, lastName: nil)
        }
        #expect(!account.isSignedIn)
    }

    @Test func refreshesOnceWhenTheTokenIsAboutToExpire() async throws {
        let server = FakeAuthServer()
        server.expiresIn = 1_000 // inside the 5 s window
        let account = Account(config: config, store: MemorySessionStore(), http: server)
        try await account.signInForTesting(email: nil)
        async let a = account.accessToken(forceRefresh: false)
        async let b = account.accessToken(forceRefresh: false)
        let tokens = await [a, b]
        #expect(server.refreshes == 1)
        #expect(tokens == ["access-1", "access-1"])
        server.expiresIn = 60_000
        #expect(await account.accessToken(forceRefresh: true) == "access-2")
        #expect(await account.accessToken(forceRefresh: false) == "access-2")
    }

    @Test func offlineKeepsTheSessionAndAnEndedOneSignsOut() async throws {
        let server = FakeAuthServer()
        let account = Account(config: config, store: MemorySessionStore(), http: server)
        try await account.signInForTesting(email: nil)
        server.offline = true
        #expect(await account.accessToken(forceRefresh: true) == "access-0")
        #expect(account.isSignedIn)
        server.offline = false
        server.revoked = true
        #expect(await account.accessToken(forceRefresh: true) == nil)
        #expect(!account.isSignedIn)
    }

    /// Signing out while a token refresh was on its way used to save the refreshed session,
    /// signing the person straight back in.
    @Test func signingOutDuringARefreshStaysSignedOut() async throws {
        let server = FakeAuthServer()
        let store = MemorySessionStore()
        let account = Account(config: config, store: store, http: server)
        try await account.signInForTesting(email: nil)
        server.holdNextRefresh = true
        let refresh = Task { await account.accessToken(forceRefresh: true) }
        while !server.refreshHeld { await Task.yield() }
        await account.signOut()
        server.releaseRefresh()
        #expect(await refresh.value == nil)
        #expect(!account.isSignedIn, "a refresh that landed after signing out signed the person back in")
        #expect(store.load() == nil)
    }

    /// Signed out and someone else signed in while the old session's refresh was still on its way:
    /// the new session used to wait on that refresh and get its own stale token back, and the old
    /// caller was handed the new person's token.
    @Test func aRefreshFromBeforeSigningOutIsntSharedWithTheNextSession() async throws {
        let server = FakeAuthServer()
        let account = Account(config: config, store: MemorySessionStore(), http: server)
        try await account.signInForTesting(email: nil)
        server.holdNextRefresh = true
        let old = Task { await account.accessToken(forceRefresh: true) }
        while !server.refreshHeld { await Task.yield() }
        await account.signOut()
        server.signInTokens = 100
        try await account.signInForTesting(email: nil)
        // Without the fix the new session waits on the held refresh: let it go after a second.
        let safety = Task { try? await Task.sleep(for: .seconds(1)); server.releaseRefresh() }
        #expect(await account.accessToken(forceRefresh: true) == "access-1", "the new session got the old refresh's answer")
        server.releaseRefresh()
        #expect(await old.value == nil, "the old session's caller was handed the next person's token")
        #expect(account.isSignedIn)
        safety.cancel()
    }

    @Test func signOutClearsLocallyAndTellsTheServer() async throws {
        let server = FakeAuthServer()
        let store = MemorySessionStore()
        let account = Account(config: config, store: store, http: server)
        try await account.signInForTesting(email: nil)
        await account.signOut()
        #expect(!account.isSignedIn)
        #expect(store.load() == nil)
        #expect(server.calls.last == "auth:signOut")
    }

    @Test func deleteAccountAsksTheServerThenSignsOut() async throws {
        let server = FakeAuthServer()
        let store = MemorySessionStore()
        let account = Account(config: config, store: store, http: server)
        try await account.signInForTesting(email: nil)
        try await account.deleteAccount()
        #expect(server.deleteToken == "access-0")
        #expect(!account.isSignedIn)
        #expect(store.load() == nil)
        #expect(Array(server.calls.suffix(2)) == ["users:deleteAccount", "auth:signOut"])
    }

    @Test func aFailedDeleteLeavesYouSignedIn() async throws {
        let server = FakeAuthServer()
        let account = Account(config: config, store: MemorySessionStore(), http: server)
        try await account.signInForTesting(email: nil)
        server.refuseDelete = true
        await #expect(throws: AccountError.self) { try await account.deleteAccount() }
        #expect(account.isSignedIn)
        server.refuseDelete = false
        server.offline = true
        await #expect(throws: AccountError.self) { try await account.deleteAccount() }
        #expect(account.isSignedIn)
        #expect(!server.calls.contains("auth:signOut"))
    }
}
