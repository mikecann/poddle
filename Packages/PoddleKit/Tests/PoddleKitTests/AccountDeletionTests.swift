import Foundation
import Testing
@testable import PoddleKit

// Synthetic transport reproducing a delete that committed but lost its response.
// No network, Keychain, phone or live app is used.
private final class DeletionReceiptServer: ConvexHTTPCalling, @unchecked Sendable {
    private let lock = NSLock()
    private var deleted = false
    private var requestId: String?
    var receiptOffline = false
    var reject = false
    func call(_ kind: String, _ path: String, _ args: [String: JSONValue], token: String?) async throws -> JSONValue {
        switch path {
        case "auth:signInForTesting":
            return ["status": "complete", "tokens": [
                "accessToken": "synthetic-access", "accessTokenExpiresAt": 9e15,
                "refreshToken": "synthetic-refresh", "refreshTokenExpiresAt": 9e15,
                "userId": "synthetic-audit-user"
            ]]
        case "users:me":
            return lock.withLock { deleted ? .null : ["userId": "synthetic-audit-user", "name": "Synthetic", "email": "synthetic@audit.invalid"] }
        case "users:deleteAccount":
            if reject { throw AccountError.refused(code: "refused", message: "Not accepted") }
            let first = lock.withLock { let first = !deleted; deleted = true; requestId = args["requestId"]?.string; return first }
            if first { throw AccountError.network("response lost after server committed") }
            throw AccountError.refused(code: "unauthenticated", message: "Sign in first")
        case "users:deletionReceipt":
            if receiptOffline { throw AccountError.network("receipt offline") }
            return lock.withLock { deleted && requestId == args["requestId"]?.string ? ["status": "deleted", "deletionId": "d1", "userId": "synthetic-audit-user"] : .null }
        case "auth:refreshSession": return ["kind": "noSession"]
        case "users:isDeleted":
            return lock.withLock { .bool(deleted && args["userId"] == "synthetic-audit-user") }
        default: return .null
        }
    }
}

@MainActor @Suite struct AccountDeletionTests {
    @Test func aLostCommittedResponseReconcilesAndSignsOut() async throws {
        let disk = MemorySessionStore()
        let server = DeletionReceiptServer()
        let config = LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!)
        let cleanup = MemoryAccountCleanupStore()
        let account = Account(config: config, store: disk, http: server, cleanupStore: cleanup)
        try await account.signInForTesting(email: "synthetic@audit.invalid")
        try await account.deleteAccount()
        #expect(!account.isSignedIn)
        #expect(disk.load() == nil)
        #expect(cleanup.load().count == 1)
        #expect(cleanup.load().first?.phase == .confirmed)
    }

    @Test func expiredSessionCanReconcileALostReplyAfterRelaunch() async throws {
        let config = LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!)
        let sessions = MemorySessionStore()
        let folder = tempDisk(); defer { folder.erase() }
        let cleanup = FileAccountCleanupStore(url: folder.directory.appending(path: "cleanup.json"))
        let server = DeletionReceiptServer()
        let first = Account(config: config, store: sessions, http: server, cleanupStore: cleanup)
        try await first.signInForTesting(email: "synthetic@audit.invalid")
        server.receiptOffline = true
        await #expect(throws: AccountError.self) { try await first.deleteAccount() }
        #expect(first.isSignedIn)
        #expect(cleanup.load().first?.phase == .requested)
        let savedCapability = cleanup.load().first?.requestId
        #expect(savedCapability?.count == 64)
        // A refused retry does not tell us whether the earlier uncertain call committed.
        await #expect(throws: AccountError.self) { try await first.deleteAccount() }
        #expect(cleanup.load().first?.requestId == savedCapability)
        #expect(cleanup.load().first?.phase == .requested)

        let restarted = Account(config: config, store: sessions, http: server, cleanupStore: cleanup)
        // Even without a usable JWT, receipt lookup needs only the saved random capability.
        await restarted.signOut()
        server.receiptOffline = false
        await restarted.reconcileDeletion()
        #expect(!restarted.isSignedIn)
        #expect(cleanup.load().first?.phase == .confirmed)
        #expect(cleanup.load().first?.requestId == savedCapability)
    }

    @Test func confirmedWipeSurvivesSignOutRelaunchAndAnInterruptedErase() async throws {
        let server = FakeAuthServer()
        let sessions = MemorySessionStore()
        let config = LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!)
        let folder = tempDisk(); defer { folder.erase() }
        let cleanup = FileAccountCleanupStore(url: folder.directory.appending(path: "cleanup.json"))
        let personal = LiveDisk(directory: folder.directory.appending(path: "user-1"))
        let other = LiveDisk(directory: folder.directory.appending(path: "other-user"))
        try personal.save(LiveCache()); try personal.save(OutboxFile(pending: [OutboxEntry(mutation: .setPlayed(episodeId: "old", true), at: 1, calls: [OutboxCall("episodes:setPlayedState", [:])])]))
        try other.save(LiveCache())
        let account = Account(config: config, store: sessions, http: server, cleanupStore: cleanup)
        try await account.signInForTesting(email: nil)
        try await account.deleteAccount()
        #expect(sessions.load() == nil)
        #expect(personal.loadCache() != nil)
        #expect(cleanup.load().first?.phase == .confirmed)
        let restarted = Account(config: config, store: sessions, http: server, cleanupStore: cleanup)
        #expect(restarted.userId == nil)
        #expect(throws: AccountError.self) {
            try restarted.finishCleanup(userId: "user-1") { throw AccountError.failed("interrupted erase") }
        }
        #expect(cleanup.load().first?.phase == .confirmed)
        try restarted.finishCleanup(userId: "user-1") { try personal.eraseForAccountDeletion() }
        #expect(cleanup.load().isEmpty)
        #expect(personal.loadCache() == nil)
        #expect(personal.loadOutbox().pending.isEmpty)
        #expect(other.loadCache() != nil)
    }

    @Test func aDefiniteRefusalPreservesTheAccountAndItsFiles() async throws {
        let config = LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!)
        let sessions = MemorySessionStore()
        let cleanup = MemoryAccountCleanupStore()
        let server = DeletionReceiptServer(); server.reject = true
        let account = Account(config: config, store: sessions, http: server, cleanupStore: cleanup)
        try await account.signInForTesting(email: nil)
        await #expect(throws: AccountError.self) { try await account.deleteAccount() }
        #expect(account.isSignedIn)
        #expect(sessions.load() != nil)
        #expect(cleanup.load().isEmpty)
    }

    @Test func aRefreshInFlightCannotSignBackInAfterSignOut() async throws {
        let server = FakeAuthServer()
        let account = Account(config: LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!), store: MemorySessionStore(), http: server)
        try await account.signInForTesting(email: nil)
        let refresh = Task { await account.token(forceRefresh: true) }
        try await Task.sleep(for: .milliseconds(5))
        await account.signOut()
        _ = await refresh.value
        #expect(!account.isSignedIn)
    }

    @Test func cleanupForARetiredAccountDoesNotSignOutTheNextPerson() throws {
        let config = LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!)
        let session = AuthSession(accessToken: "new-access", accessTokenExpiresAt: 9e15, refreshToken: "new-refresh", refreshTokenExpiresAt: 9e15, userId: "new-user")
        let sessions = MemorySessionStore(session)
        let cleanup = MemoryAccountCleanupStore([AccountCleanup(userId: "old-user", requestId: nil, phase: .confirmed)])
        let account = Account(config: config, store: sessions, http: FakeAuthServer(), cleanupStore: cleanup)
        try account.finishCleanup(userId: "old-user") {}
        #expect(account.userId == "new-user")
        #expect(sessions.load()?.userId == session.userId)
        #expect(sessions.load()?.accessToken == session.accessToken)
        #expect(sessions.load()?.refreshToken == session.refreshToken)
        #expect(sessions.load()?.signedOutForRecovery != true)
        #expect(cleanup.load().isEmpty)
    }
}

private actor AccountSwitchServer: ConvexHTTPCalling {
    private var statusReply: CheckedContinuation<JSONValue, Never>?
    private var sessionOver = true
    var checkingStatus = false
    func releaseStatus() { statusReply?.resume(returning: true); statusReply = nil }
    func keepSession() { sessionOver = false }
    func call(_ kind: String, _ path: String, _ args: [String: JSONValue], token: String?) async throws -> JSONValue {
        switch path {
        case "auth:signInForTesting":
            let user = args["email"]?.string ?? "old"
            return ["status": "complete", "tokens": ["accessToken": .string(user), "accessTokenExpiresAt": 9e15,
                "refreshToken": .string("refresh-" + user), "refreshTokenExpiresAt": 9e15, "userId": .string(user)]]
        case "users:me": return ["userId": JSONValue(token)]
        case "auth:refreshSession":
            if sessionOver { return ["kind": "noSession"] }
            return ["kind": "rotated", "tokens": ["accessToken": "rotated", "accessTokenExpiresAt": 9e15,
                "refreshToken": "refresh-rotated", "refreshTokenExpiresAt": 9e15, "userId": "old"]]
        case "users:isDeleted":
            checkingStatus = true
            return await withCheckedContinuation { statusReply = $0 }
        default: return .null
        }
    }
}

@MainActor @Suite struct AccountSwitchDeletionTests {
    @Test func anOldStatusReplyCannotSignOutTheNextPerson() async throws {
        let server = AccountSwitchServer()
        let sessions = MemorySessionStore()
        let account = Account(config: LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!), store: sessions, http: server)
        try await account.signInForTesting(email: "old")
        let rejection = Task { await account.sessionRejected(.unauthorized("Sign in first"), userId: "old") }
        #expect(await eventually { await server.checkingStatus })
        await account.signOut()
        try await account.signInForTesting(email: "new")
        await server.releaseStatus()
        _ = await rejection.value
        #expect(account.userId == "new")
        #expect(sessions.load()?.userId == "new")
        #expect(account.pendingCleanup.first?.userId == "old")
    }

    @Test func anExpiredOldSessionCannotBorrowTheNextPersonsToken() async throws {
        let server = AccountSwitchServer()
        let sessions = MemorySessionStore()
        let account = Account(config: LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!), store: sessions, http: server)
        try await account.signInForTesting(email: "old")
        let refresh = Task { await account.token(forceRefresh: true) }
        #expect(await eventually { await server.checkingStatus })
        await account.signOut()
        try await account.signInForTesting(email: "new")
        await server.releaseStatus()
        #expect(await refresh.value == nil)
        #expect(account.userId == "new")
        #expect(sessions.load()?.userId == "new")
    }

    /// The live connection refreshed the session while the server was being asked about the account.
    @Test func aDeletionStillSignsThemOutWhenTheirTokensRotateMeanwhile() async throws {
        let server = AccountSwitchServer()
        let account = Account(config: LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!), store: MemorySessionStore(), http: server)
        try await account.signInForTesting(email: "old")
        let rejection = Task { await account.sessionRejected(.unauthorized("Sign in first"), userId: "old") }
        #expect(await eventually { await server.checkingStatus })
        await server.keepSession()
        #expect(await account.token(forceRefresh: true) == "rotated")
        await server.releaseStatus()
        #expect(await rejection.value)
        #expect(!account.isSignedIn)
        #expect(account.pendingCleanup.map(\.phase) == [.confirmed])
    }
}

/// Some of its accounts were deleted from another device.
final class PeerDeletionServer: ConvexHTTPCalling, @unchecked Sendable {
    enum Answer { case normal, offline, fromBeforeTheQuery }
    private let lock = NSLock()
    private var _asked: [String] = []
    /// Everyone it's been asked about.
    var asked: [String] { lock.withLock { _asked } }
    var deleted: Set<String> = []
    var answer = Answer.normal
    func call(_ kind: String, _ path: String, _ args: [String: JSONValue], token: String?) async throws -> JSONValue {
        switch path {
        case "auth:refreshSession": return ["kind": "noSession"]
        case "users:isDeleted":
            if answer == .offline { throw AccountError.network("offline") }
            if answer == .fromBeforeTheQuery { throw AccountError.refused(code: nil, message: "Could not find public function for 'users:isDeleted'") }
            // The device's token ran out a minute after it was closed, so it mustn't matter.
            #expect(token == nil)
            let id = args["userId"]?.string ?? ""
            lock.withLock { _asked.append(id) }
            return .bool(deleted.contains(id))
        default: return .null
        }
    }
}

/// A device that was closed, offline or signed out while an account was deleted somewhere else.
@MainActor @Suite struct ClosedDeviceDeletionTests {
    private let config = LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!)

    private func closedSession(_ userId: String) -> AuthSession {
        AuthSession(accessToken: "ran-out", accessTokenExpiresAt: 1, refreshToken: "refresh-\(userId)", refreshTokenExpiresAt: 9e15, userId: userId)
    }

    @Test func theirSessionHasEndedByTheTimeItOpensAndTheirFilesGoToo() async throws {
        let server = PeerDeletionServer(); server.deleted = ["A"]
        let journal = MemoryAccountCleanupStore()
        let account = Account(config: config, store: MemorySessionStore(closedSession("A")), http: server, cleanupStore: journal)
        #expect(await account.accessToken(forceRefresh: false) == nil)
        #expect(!account.isSignedIn)
        #expect(journal.load().map(\.userId) == ["A"] && journal.load().map(\.phase) == [.confirmed])
    }

    @Test(arguments: [PeerDeletionServer.Answer.normal, .offline, .fromBeforeTheQuery])
    func anEndedSessionIsNoReasonToErase(answer: PeerDeletionServer.Answer) async throws {
        let server = PeerDeletionServer(); server.answer = answer
        if answer != .normal { server.deleted = ["A"] }
        let account = Account(config: config, store: MemorySessionStore(closedSession("A")), http: server)
        #expect(await account.accessToken(forceRefresh: false) == nil)
        #expect(!account.isSignedIn)
        #expect(account.pendingCleanup.isEmpty)
    }

    private func device(_ root: URL, holding ids: [String]) throws -> LocalAccountFiles {
        for id in ids { try LiveDisk(directory: files(root, id).directory).save(LiveCache()) }
        return files(root, nil)
    }
    private func files(_ root: URL, _ userId: String?) -> LocalAccountFiles {
        LocalAccountFiles(userId: userId, deploymentURL: config.deploymentURL,
            applicationSupportDirectory: root.appending(path: "support"), cachesDirectory: root.appending(path: "cache"))
    }

    @Test(arguments: [true, false]) func someoneWhoSignedOutLongAgoIsStillErased(someoneIsSignedIn: Bool) async throws {
        let root = tempDisk(); defer { root.erase() }
        let local = try device(root.directory, holding: ["A", "B", "C", "D"])
        let server = PeerDeletionServer(); server.deleted = ["B", "D"]
        let journal = MemoryAccountCleanupStore([AccountCleanup(userId: "D", requestId: nil, phase: .confirmed)])
        let sessions = MemorySessionStore(someoneIsSignedIn ? closedSession("A") : nil)
        let account = Account(config: config, store: sessions, http: server, cleanupStore: journal, localFiles: local)

        // No answer, or a server that can't say: everything stays, and it asks again next time.
        for answer in [PeerDeletionServer.Answer.offline, .fromBeforeTheQuery] {
            server.answer = answer
            await account.reconcileDeletion()
            #expect(account.pendingCleanup.map(\.userId) == ["D"])
        }
        server.answer = .normal
        await account.reconcileDeletion()
        #expect(Set(account.pendingCleanup.filter { $0.phase == .confirmed }.map(\.userId)) == ["B", "D"])
        // Not about whoever's signed in, or anyone it already knows about.
        #expect(server.asked.sorted() == (someoneIsSignedIn ? ["B", "C"] : ["A", "B", "C"]))
        #expect(account.userId == (someoneIsSignedIn ? "A" : nil))
        await account.reconcileDeletion()
        #expect(server.asked.filter { $0 == "B" }.count == 1)
    }

    /// They asked to delete it here, that never arrived, and then they deleted it somewhere else.
    @Test func aRequestThatNeverArrivedDoesntHideALaterDeletion() async throws {
        let root = tempDisk(); defer { root.erase() }
        let local = try device(root.directory, holding: ["A"])
        let server = PeerDeletionServer()
        let journal = MemoryAccountCleanupStore([AccountCleanup(userId: "A", requestId: "lost", phase: .requested)])
        let account = Account(config: config, store: MemorySessionStore(), http: server, cleanupStore: journal, localFiles: local)
        await account.reconcileDeletion()
        #expect(account.pendingCleanup.map(\.phase) == [.requested])
        server.deleted = ["A"]
        await account.reconcileDeletion()
        #expect(account.pendingCleanup.map(\.phase) == [.confirmed])
    }
}

/// A Keychain that can't be read or written yet, as before the first unlock after a restart.
private final class LockedSessionStore: SessionStore, @unchecked Sendable {
    private let base: MemorySessionStore
    var locked = true
    init(_ session: AuthSession) { base = MemorySessionStore(session) }
    func load() -> AuthSession? { locked ? nil : base.load() }
    func save(_ session: AuthSession) { if !locked { base.save(session) } }
    func delete() { if !locked { base.delete() } }
}

private final class LockedCleanupStore: AccountCleanupStore, @unchecked Sendable {
    private let base: MemoryAccountCleanupStore
    var locked = true
    init(_ entries: [AccountCleanup]) { base = MemoryAccountCleanupStore(entries) }
    func load() -> [AccountCleanup] { locked ? [] : base.load() }
    func save(_ entries: [AccountCleanup]) throws {
        guard !locked else { throw CocoaError(.fileWriteNoPermission) }
        base.save(entries)
    }
}

@MainActor @Suite struct LockedKeychainTests {
    private let config = LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!)
    private let session = AuthSession(accessToken: "A", accessTokenExpiresAt: 9e15, refreshToken: "R", refreshTokenExpiresAt: 9e15, userId: "user-1")

    @Test func finishingSomeoneElsesCleanupLeavesASessionThisLaunchCouldntRead() throws {
        let sessions = LockedSessionStore(session)
        let journal = MemoryAccountCleanupStore([AccountCleanup(userId: "old-user", requestId: nil, phase: .confirmed)])
        let account = Account(config: config, store: sessions, http: FakeAuthServer(), cleanupStore: journal)
        #expect(!account.isSignedIn)
        sessions.locked = false
        try account.finishCleanup(userId: "old-user") {}
        #expect(sessions.load()?.refreshToken == "R")
        #expect(Account(config: config, store: sessions, http: FakeAuthServer(), cleanupStore: journal).userId == "user-1")
    }

    /// The saved session says whose the files from before accounts had folders are.
    @Test func signingInAgainAfterThatStillFindsTheirOldFiles() async throws {
        let root = tempDisk(); defer { root.erase() }
        let sessions = LockedSessionStore(session)
        let ownership = LegacyFileOwnership(primary: FileLegacyOwnerStore(url: root.directory.appending(path: "a.json")),
            fallback: FileLegacyOwnerStore(url: root.directory.appending(path: "b.json")))
        let account = Account(config: config, store: sessions, http: FakeAuthServer(), legacyOwnership: ownership)
        sessions.locked = false
        try await account.signInForTesting(email: nil)
        #expect(try ownership.claim(LocalAccountFiles(userId: "user-1", deploymentURL: config.deploymentURL).ownerKey))
    }

    /// The new session replaces the one that said so, and the app may not get as far as anyone's files.
    @Test func someoneElseSigningInFirstDoesntForgetWhoseTheyAre() async throws {
        let root = tempDisk(); defer { root.erase() }
        var previous = session; previous.userId = "user-0"
        let sessions = LockedSessionStore(previous)
        let claims = (FileLegacyOwnerStore(url: root.directory.appending(path: "a.json")), FileLegacyOwnerStore(url: root.directory.appending(path: "b.json")))
        let local = LocalAccountFiles(userId: nil, deploymentURL: config.deploymentURL,
            applicationSupportDirectory: root.directory.appending(path: "support"), cachesDirectory: root.directory.appending(path: "cache"))
        let audio = root.directory.appending(path: "support/Downloads/old.mp3")
        try FileManager.default.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: audio)
        let account = Account(config: config, store: sessions, http: FakeAuthServer(),
            legacyOwnership: LegacyFileOwnership(primary: claims.0, fallback: claims.1), localFiles: local)
        sessions.locked = false
        try await account.signInForTesting(email: nil)
        #expect(account.userId == "user-1")
        let relaunched = LegacyFileOwnership(primary: claims.0, fallback: claims.1)
        #expect(try relaunched.owner() == LocalAccountFiles(userId: "user-0", deploymentURL: config.deploymentURL).ownerKey)
    }

    /// Someone who deleted their account on another device takes their old files with them too.
    @Test func anAccountDeletedElsewhereStillTakesItsOldFiles() async throws {
        let root = tempDisk(); defer { root.erase() }
        func files(_ userId: String?) -> LocalAccountFiles {
            LocalAccountFiles(userId: userId, deploymentURL: config.deploymentURL,
                applicationSupportDirectory: root.directory.appending(path: "support"), cachesDirectory: root.directory.appending(path: "cache"))
        }
        for id in ["user-1", "other-user"] { try LiveDisk(directory: files(id).directory).save(LiveCache()) }
        let audio = root.directory.appending(path: "support/Downloads/old.mp3")
        try FileManager.default.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: audio)
        let ownership = LegacyFileOwnership(primary: FileLegacyOwnerStore(url: root.directory.appending(path: "a.json")),
            fallback: FileLegacyOwnerStore(url: root.directory.appending(path: "b.json")))
        let sessions = LockedSessionStore(session)
        let server = FakeAuthServer(); server.accountDeleted = true
        let account = Account(config: config, store: sessions, http: server, legacyOwnership: ownership, localFiles: files(nil))
        sessions.locked = false
        await account.reconcileDeletion() // the app comes to the front
        for gone in account.pendingCleanup {
            try account.finishCleanup(userId: gone.userId) { try files(gone.userId).eraseLegacyFilesIfOwned(ownership: ownership) }
        }
        #expect(!FileManager.default.fileExists(atPath: audio.path(percentEncoded: false)))
    }

    /// Nor can the list of accounts still to be wiped, which the next one to go would replace. That
    /// may be one this launch finds by its folder.
    @Test(arguments: [false, true]) func aWipeThatLaunchCouldntReadAboutIsStillDone(foundAnother: Bool) async throws {
        let root = tempDisk(); defer { root.erase() }
        func files(_ userId: String?) -> LocalAccountFiles {
            LocalAccountFiles(userId: userId, deploymentURL: config.deploymentURL,
                applicationSupportDirectory: root.directory.appending(path: "support"), cachesDirectory: root.directory.appending(path: "cache"))
        }
        let journal = LockedCleanupStore([AccountCleanup(userId: "old-user", requestId: nil, phase: .confirmed)])
        let server = FakeAuthServer()
        let account = Account(config: config, store: MemorySessionStore(), http: server, cleanupStore: journal, localFiles: files(nil))
        #expect(account.pendingCleanup.isEmpty)
        if foundAnother {
            try FileManager.default.createDirectory(at: files("other-user").directory, withIntermediateDirectories: true)
            server.accountDeleted = true
            await account.reconcileDeletion()
            #expect(account.pendingCleanup.map(\.userId) == ["other-user"])
            server.accountDeleted = false
        }
        journal.locked = false
        await account.reconcileDeletion() // the app comes to the front
        #expect(account.pendingCleanup.map(\.userId) == ["old-user"] + (foundAnother ? ["other-user"] : []))
        try await account.signInForTesting(email: nil)
        server.accountDeleted = true
        #expect(await account.sessionRejected(.refused(code: "accountDeleted", message: "Deleted"), userId: "user-1"))
        #expect(journal.load().map(\.userId) == ["old-user"] + (foundAnother ? ["other-user"] : []) + ["user-1"])
    }

    /// With nowhere else to write it down, the only note of a wipe is in that person's old session.
    @Test func theOnlyNoteOfAWipeOutlivesTheNextPersonHere() async throws {
        var old = session; old.userId = "old-user"; old.signedOutForRecovery = true
        old.cleanupRecovery = [AccountCleanup(userId: "old-user", requestId: nil, phase: .confirmed)]
        let sessions = LockedSessionStore(old)
        func launch() -> Account {
            Account(config: config, store: sessions, http: FakeAuthServer(), cleanupStore: UnwritableCleanupStore(), fallbackCleanupStore: UnwritableCleanupStore())
        }
        let account = launch()
        sessions.locked = false
        await account.reconcileDeletion() // the app comes to the front
        #expect(throws: CocoaError.self) { try account.finishCleanup(userId: "old-user") { throw CocoaError(.fileWriteOutOfSpace) } }
        try await account.signInForTesting(email: nil)
        await account.signOut()
        #expect(launch().pendingCleanup.map(\.userId) == ["old-user"])
    }

    /// A sign-in the Keychain couldn't save is saved when the app next comes to the front. Until then
    /// it may still hold the last person's session, kept only for their wipe.
    @Test func droppingAnOldSessionLeavesTheOneOfWhoeverIsHere() async throws {
        var old = session; old.userId = "old-user"; old.signedOutForRecovery = true
        old.cleanupRecovery = [AccountCleanup(userId: "old-user", requestId: nil, phase: .confirmed)]
        let sessions = LockedSessionStore(old)
        let account = Account(config: config, store: sessions, http: FakeAuthServer(), cleanupStore: MemoryAccountCleanupStore())
        try await account.signInForTesting(email: nil)
        sessions.locked = false
        await account.reconcileDeletion()
        #expect(account.pendingCleanup.map(\.userId) == ["old-user"] && sessions.load()?.userId == "user-1")
    }

    @Test func someoneThatLaunchDidntKnowWasDeletedIsSignedOut() async {
        let journal = LockedCleanupStore([AccountCleanup(userId: "user-1", requestId: nil, phase: .confirmed)])
        let account = Account(config: config, store: MemorySessionStore(session), http: FakeAuthServer(), cleanupStore: journal)
        #expect(account.isSignedIn)
        journal.locked = false
        await account.reconcileDeletion()
        #expect(!account.isSignedIn && account.pendingCleanup.map(\.userId) == ["user-1"])
    }
}

private final class UnwritableCleanupStore: AccountCleanupStore, @unchecked Sendable {
    var writable = false
    var entries: [AccountCleanup] = []
    func load() -> [AccountCleanup] { entries }
    func save(_ entries: [AccountCleanup]) throws {
        guard writable else { throw CocoaError(.fileWriteOutOfSpace) }
        self.entries = entries
    }
}

private final class UnwritableRecoverySessionStore: SessionStore, @unchecked Sendable {
    private let base = MemorySessionStore()
    func load() -> AuthSession? { base.load() }
    func save(_ session: AuthSession) {
        guard session.cleanupRecovery?.isEmpty != false, session.signedOutForRecovery != true else { return }
        base.save(session)
    }
    func delete() { base.delete() }
}

@MainActor @Suite struct AccountDeletionTestsDiskFailure {
    @Test(arguments: [false, true]) func authoritativeDeletionSignsOutEvenWhenTheJournalDiskIsFull(viaStatus: Bool) async throws {
        let sessions = UnwritableRecoverySessionStore()
        let cleanup = UnwritableCleanupStore()
        let server = FakeAuthServer(); server.accountDeleted = true
        let account = Account(config: LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!), store: sessions,
            http: server, cleanupStore: cleanup, fallbackCleanupStore: UnwritableCleanupStore())
        try await account.signInForTesting(email: nil)
        let error: TransportError = viaStatus ? .unauthorized("Sign in first") : .refused(code: "accountDeleted", message: "Deleted")
        #expect(await account.sessionRejected(error, userId: "user-1"))
        #expect(!account.isSignedIn)
        #expect(sessions.load() != nil) // Last durable identity is retained when both journals fail.
        #expect(account.pendingCleanup.first?.phase == .confirmed)
        #expect(throws: CocoaError.self) { try account.finishCleanup(userId: "user-1") {} }
        #expect(account.pendingCleanup.first?.phase == .confirmed)
        cleanup.writable = true
        try account.finishCleanup(userId: "user-1") {}
        #expect(account.pendingCleanup.isEmpty)
    }

    @Test func aPeerObservedDeletionKeepsLegacyOwnershipWhenTheJournalWriteFails() async throws {
        let config = LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!)
        let claims = FileManager.default.temporaryDirectory.appending(path: "legacy-claims-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: claims) }
        let ownership = LegacyFileOwnership(primary: FileLegacyOwnerStore(url: claims.appending(path: "a.json")),
            fallback: FileLegacyOwnerStore(url: claims.appending(path: "b.json")))
        ownership.noteOriginalOwner(LocalAccountFiles(userId: "user-1", deploymentURL: config.deploymentURL).ownerKey)
        let server = FakeAuthServer(); server.accountDeleted = true
        let account = Account(config: config, store: UnwritableRecoverySessionStore(), http: server,
            cleanupStore: UnwritableCleanupStore(), fallbackCleanupStore: UnwritableCleanupStore(), legacyOwnership: ownership)
        try await account.signInForTesting(email: nil)
        #expect(await account.sessionRejected(.refused(code: "accountDeleted", message: "Deleted"), userId: "user-1"))
        // Kept in memory for the next save, so it must still say whose legacy files these are.
        #expect(account.pendingCleanup.first?.legacyOwner == true)
    }

    /// A refresh that lands after signing out is dropped. Here the saved session is also the only
    /// record of an unfinished cleanup, so what lands mustn't be written over it either.
    @Test(arguments: [AccountCleanup.Phase.confirmed, .requested])
    func aLateRefreshCannotReviveTheSessionOrReplaceItsCleanupRecord(phase: AccountCleanup.Phase) async throws {
        let config = LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!)
        let sessions = MemorySessionStore()
        let server = FakeAuthServer()
        let account = Account(config: config, store: sessions, http: server, cleanupStore: UnwritableCleanupStore(), fallbackCleanupStore: UnwritableCleanupStore())
        try await account.signInForTesting(email: nil)
        if phase == .requested {
            // Asked to delete and never heard back.
            server.refuseDelete = true
            await #expect(throws: AccountError.self) { try await account.deleteAccount() }
            #expect(account.isSignedIn)
        }
        server.holdNextRefresh = true
        let refresh = Task { await account.accessToken(forceRefresh: true) }
        while !server.refreshHeld { await Task.yield() }
        if phase == .confirmed {
            #expect(await account.sessionRejected(.refused(code: "accountDeleted", message: "Deleted"), userId: "user-1"))
        } else {
            await account.signOut()
        }
        let recovery = try #require(sessions.load())
        #expect(recovery.signedOutForRecovery == true && recovery.accessToken.isEmpty && recovery.refreshToken.isEmpty)
        #expect(recovery.cleanupRecovery?.map(\.phase) == [phase])
        server.releaseRefresh()
        #expect(await refresh.value == nil)
        #expect(!account.isSignedIn)
        #expect(sessions.load() == recovery)
        let restarted = Account(config: config, store: sessions, http: server, cleanupStore: UnwritableCleanupStore(), fallbackCleanupStore: UnwritableCleanupStore())
        #expect(!restarted.isSignedIn)
        #expect(restarted.pendingCleanup.map(\.phase) == [phase])
    }

    @Test func anUnwritableRequestJournalDoesNotSendDeletionOrSignOut() async throws {
        let server = FakeAuthServer()
        let account = Account(config: LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!), store: UnwritableRecoverySessionStore(),
            http: server, cleanupStore: UnwritableCleanupStore(), fallbackCleanupStore: UnwritableCleanupStore())
        try await account.signInForTesting(email: nil)
        await #expect(throws: CocoaError.self) { try await account.deleteAccount() }
        #expect(account.isSignedIn)
        #expect(!server.calls.contains("users:deleteAccount"))
        #expect(!server.calls.contains("auth:signOut"))
    }
}

@MainActor @Suite struct CleanupFallbackTests {
    @Test func peerDeletionSurvivesRelaunchWhenTheFileJournalIsUnwritable() async throws {
        let config = LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!)
        let sessions = MemorySessionStore()
        let primary = UnwritableCleanupStore()
        let fallback = MemoryAccountCleanupStore()
        let server = FakeAuthServer()
        let first = Account(config: config, store: sessions, http: server, cleanupStore: primary, fallbackCleanupStore: fallback)
        try await first.signInForTesting(email: nil)
        #expect(await first.sessionRejected(.refused(code: "accountDeleted", message: "Deleted"), userId: "user-1"))
        #expect(!first.isSignedIn)
        #expect(sessions.load() == nil)
        #expect(fallback.load().first?.phase == .confirmed)
        // Termination discards the first Account; only the independent store carries the intent.
        let restarted = Account(config: config, store: sessions, http: server, cleanupStore: primary, fallbackCleanupStore: fallback)
        #expect(!restarted.isSignedIn)
        #expect(restarted.pendingCleanup.first?.userId == "user-1")
        let disk = tempDisk(); defer { disk.erase() }
        try disk.save(LiveCache())
        primary.writable = true
        try restarted.finishCleanup(userId: "user-1") { try disk.eraseForAccountDeletion() }
        #expect(restarted.pendingCleanup.isEmpty)
        #expect(disk.loadCache() == nil)
        #expect(primary.load().isEmpty)
        #expect(fallback.load().isEmpty)
    }

    @Test func anErasedFallbackOverridesAStaleConfirmedPrimaryAfterRelaunch() async throws {
        let config = LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!)
        let primary = UnwritableCleanupStore()
        primary.entries = [AccountCleanup(userId: "old", requestId: nil, phase: .confirmed)]
        let fallback = MemoryAccountCleanupStore()
        let first = Account(config: config, store: MemorySessionStore(), http: FakeAuthServer(), cleanupStore: primary, fallbackCleanupStore: fallback)
        try first.finishCleanup(userId: "old") {}
        #expect(primary.load().first?.phase == .confirmed)
        #expect(fallback.load().first?.phase == .erased)
        let restarted = Account(config: config, store: MemorySessionStore(), http: FakeAuthServer(), cleanupStore: primary, fallbackCleanupStore: fallback)
        #expect(restarted.pendingCleanup.isEmpty)
    }

    @Test func failureOfEveryJournalRetiresTokensButKeepsTheLastDurableIdentity() async throws {
        let config = LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!)
        let sessions = UnwritableRecoverySessionStore()
        let primary = UnwritableCleanupStore()
        let fallback = UnwritableCleanupStore()
        let account = Account(config: config, store: sessions, http: FakeAuthServer(), cleanupStore: primary, fallbackCleanupStore: fallback)
        try await account.signInForTesting(email: nil)
        let oldSource = account.connectionTokenSource(userId: "user-1")
        #expect(await account.sessionRejected(.refused(code: "accountDeleted", message: "Deleted"), userId: "user-1"))
        #expect(!account.isSignedIn)
        #expect(await oldSource.accessToken(forceRefresh: false) == nil)
        #expect(sessions.load()?.userId == "user-1")
        #expect(account.cleanupPersistenceError != nil)
        await #expect(throws: AccountError.self) { try await account.signInForTesting(email: nil) }
        #expect(sessions.load()?.userId == "user-1")
        #expect(account.pendingCleanup.first?.phase == .confirmed)
    }
}

@Suite struct RetiredDiskTests {
    @Test func anOldCacheWriterCannotRestoreFilesAfterDeletionOrRelaunch() throws {
        let root = tempDisk(); defer { root.erase() }
        let files = root.directory.appending(path: "A")
        let receipt = root.directory.appending(path: "retired/A")
        let oldWriter = LiveDisk(directory: files, retirementURL: receipt)
        try oldWriter.save(LiveCache())
        try oldWriter.eraseForAccountDeletion()
        #expect(throws: CocoaError.self) { try oldWriter.save(LiveCache()) }
        let relaunchedWriter = LiveDisk(directory: files, retirementURL: receipt)
        #expect(throws: CocoaError.self) { try relaunchedWriter.save(OutboxFile()) }
        #expect(!FileManager.default.fileExists(atPath: files.path(percentEncoded: false)))
    }

    @Test func deletionErasesAnOutboxThatWasMovedAside() throws {
        let root = tempDisk(); defer { root.erase() }
        let disk = LiveDisk(directory: root.directory.appending(path: "A"), retirementURL: root.directory.appending(path: "retired/A"))
        try FileManager.default.createDirectory(at: disk.directory, withIntermediateDirectories: true)
        try Data(#"{"version":9,"actions":["A-private"]}"#.utf8).write(to: disk.outboxURL)
        #expect(disk.loadOutbox() == OutboxFile())
        let names = try FileManager.default.contentsOfDirectory(atPath: disk.directory.path(percentEncoded: false))
        #expect(names.count == 1 && names.allSatisfy { $0.hasPrefix("outbox-unreadable-") })
        try disk.eraseForAccountDeletion()
        #expect(!FileManager.default.fileExists(atPath: disk.directory.path(percentEncoded: false)))
    }

    @Test func aRetiredAccountsOutboxIsNeitherReadNorMovedAside() throws {
        let root = tempDisk(); defer { root.erase() }
        let disk = LiveDisk(directory: root.directory.appending(path: "A"), retirementURL: root.directory.appending(path: "retired/A"))
        try disk.eraseForAccountDeletion()
        // Something put its file back (a restored backup, say).
        try FileManager.default.createDirectory(at: disk.directory, withIntermediateDirectories: true)
        let entry = OutboxEntry(mutation: .setPlayed(episodeId: "A-private", true), at: 1, calls: [OutboxCall("episodes:setPlayedState", [:])])
        try JSONEncoder().encode(OutboxFile(pending: [entry])).write(to: disk.outboxURL)
        #expect(disk.loadOutbox() == OutboxFile())
        try Data("not json".utf8).write(to: disk.outboxURL)
        #expect(disk.loadOutbox() == OutboxFile())
        #expect(try FileManager.default.contentsOfDirectory(atPath: disk.directory.path(percentEncoded: false)) == ["outbox.json"])
    }
}

@MainActor @Suite struct SessionRecordRecoveryTests {
    @Test func terminalSessionRecoveryRetainsNoDeletedProfileOrCredentialsAcrossRelaunch() async throws {
        let config = LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!)
        let privateValues = ["deleted-access-unique", "deleted-refresh-unique", "Deleted Listener Unique", "deleted-unique@example.com", "https://picture.invalid/deleted-unique"]
        let initial = AuthSession(accessToken: privateValues[0], accessTokenExpiresAt: 9e15, refreshToken: privateValues[1], refreshTokenExpiresAt: 9e15,
            userId: "deleted-A", name: privateValues[2], email: privateValues[3], picture: privateValues[4])
        let sessions = MemorySessionStore(initial)
        let primary = UnwritableCleanupStore(), fallback = UnwritableCleanupStore()
        let first = Account(config: config, store: sessions, http: FakeAuthServer(), cleanupStore: primary, fallbackCleanupStore: fallback)
        #expect(await first.sessionRejected(.refused(code: "accountDeleted", message: "Deleted"), userId: "deleted-A"))
        try first.finishCleanup(userId: "deleted-A") {}
        let saved = try #require(sessions.load())
        #expect(saved.cleanupRecovery?.first?.phase == .erased)
        #expect(saved.signedOutForRecovery == true)
        #expect(saved.accessToken.isEmpty && saved.refreshToken.isEmpty)
        #expect(saved.accessTokenExpiresAt == 0 && saved.refreshTokenExpiresAt == 0)
        #expect(saved.name == nil && saved.email == nil && saved.picture == nil)
        let restarted = Account(config: config, store: sessions, http: FakeAuthServer(), cleanupStore: primary, fallbackCleanupStore: fallback)
        #expect(!restarted.isSignedIn && restarted.pendingCleanup.isEmpty)
        #expect(await restarted.accessToken(forceRefresh: true) == nil)
        let encoded = String(decoding: try JSONEncoder().encode(try #require(sessions.load())), as: UTF8.self)
        for value in privateValues { #expect(!encoded.contains(value)) }
        // An active B session may carry A's terminal proof, without losing B's credentials.
        try await restarted.signInForTesting(email: "current@example.com")
        #expect(restarted.userId == "user-1")
        #expect(await restarted.accessToken(forceRefresh: false) == "access-0")
        #expect(sessions.load()?.cleanupRecovery?.first?.userId == "deleted-A")
        let nextLaunch = Account(config: config, store: sessions, http: FakeAuthServer(), cleanupStore: primary, fallbackCleanupStore: fallback)
        #expect(nextLaunch.userId == "user-1")
        #expect(await nextLaunch.accessToken(forceRefresh: false) == "access-0")
    }

    @Test func retiredSessionMetadataRestoresCleanupAfterBothJournalsFailAndJWTExpires() async throws {
        let config = LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!)
        let sessions = MemorySessionStore()
        let primary = UnwritableCleanupStore()
        let fallback = UnwritableCleanupStore()
        let server = FakeAuthServer()
        let first = Account(config: config, store: sessions, http: server, cleanupStore: primary, fallbackCleanupStore: fallback)
        try await first.signInForTesting(email: nil)
        #expect(await first.sessionRejected(.refused(code: "accountDeleted", message: "Deleted"), userId: "user-1"))
        #expect(!first.isSignedIn)
        #expect(sessions.load()?.signedOutForRecovery == true)
        #expect(sessions.load()?.cleanupRecovery?.first?.phase == .confirmed)
        let restarted = Account(config: config, store: sessions, http: server, cleanupStore: primary, fallbackCleanupStore: fallback,
            now: { Date().addingTimeInterval(3_600) })
        #expect(!restarted.isSignedIn)
        #expect(await restarted.accessToken(forceRefresh: true) == nil)
        #expect(server.refreshes == 0)
        #expect(restarted.pendingCleanup.first?.userId == "user-1")
        primary.writable = true
        try restarted.finishCleanup(userId: "user-1") {}
        #expect(restarted.pendingCleanup.isEmpty)
    }

    @Test func theFirstDurableReceiptAlreadyMarksItsSessionAsRetired() async throws {
        let config = LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!)
        let sessions = OneRecoveryWriteStore()
        let server = FakeAuthServer()
        let first = Account(config: config, store: sessions, http: server,
            cleanupStore: UnwritableCleanupStore(), fallbackCleanupStore: UnwritableCleanupStore())
        try await first.signInForTesting(email: nil)
        #expect(await first.sessionRejected(.refused(code: "accountDeleted", message: "Deleted"), userId: "user-1"))
        #expect(sessions.load()?.signedOutForRecovery == true)
        let restarted = Account(config: config, store: sessions, http: server,
            cleanupStore: UnwritableCleanupStore(), fallbackCleanupStore: UnwritableCleanupStore(),
            now: { Date().addingTimeInterval(3_600) })
        #expect(!restarted.isSignedIn)
        #expect(await restarted.accessToken(forceRefresh: true) == nil)
        #expect(restarted.pendingCleanup.first?.phase == .confirmed)
        #expect(server.refreshes == 0)
    }
}

/// The first receipt is saved; the later sign-out write fails, as if storage filled in between.
private final class OneRecoveryWriteStore: SessionStore, @unchecked Sendable {
    private let base = MemorySessionStore()
    private var receiptSaved = false
    func load() -> AuthSession? { base.load() }
    func save(_ session: AuthSession) {
        if session.cleanupRecovery?.isEmpty == false {
            guard !receiptSaved else { return }
            receiptSaved = true
        }
        base.save(session)
    }
    func delete() { base.delete() }
}
