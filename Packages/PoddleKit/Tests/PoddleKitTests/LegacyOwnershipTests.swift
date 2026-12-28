import Foundation
import Testing
@testable import PoddleKit

private final class OwnerMemoryStore: LegacyOwnerStore, @unchecked Sendable {
    var value: String?
    var writable = true
    var unreadable = false
    func load() throws -> String? { if unreadable { throw CocoaError(.fileReadNoPermission) }; return value }
    func save(_ owner: String) throws { guard writable else { throw CocoaError(.fileWriteOutOfSpace) }; value = owner }
}

@MainActor @Suite struct LegacyOwnershipTests {
    func fixture(_ directory: URL, user: String) -> LocalAccountFiles {
        LocalAccountFiles(userId: user, deploymentURL: URL(string: "https://legacy-test.convex.cloud")!,
            applicationSupportDirectory: directory.appending(path: "support"), cachesDirectory: directory.appending(path: "cache"))
    }
    func seed(_ directory: URL) throws {
        for path in ["support/Downloads/private.mp3", "support/pending-sessions.json", "cache/Artwork/private.png"] {
            let file = directory.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("private".utf8).write(to: file)
        }
    }

    @Test func fileClaimFailureUsesIndependentDurableOwnerAndCannotBecomeBsFiles() throws {
        let disk = tempDisk(); defer { disk.erase() }; try seed(disk.directory)
        let a = fixture(disk.directory, user: "A"), b = fixture(disk.directory, user: "B")
        let blocked = disk.directory.appending(path: "read-only-claims", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: blocked.path(percentEncoded: false))
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path(percentEncoded: false)) }
        let primary = FileLegacyOwnerStore(url: blocked.appending(path: "claim.json"))
        let fallback = OwnerMemoryStore()
        let first = LegacyFileOwnership(primary: primary, fallback: fallback); first.noteOriginalOwner(a.ownerKey)
        #expect(try first.claim(a.ownerKey))
        let restarted = LegacyFileOwnership(primary: primary, fallback: fallback)
        try b.adoptLegacyFiles(ownership: restarted)
        #expect(!FileManager.default.fileExists(atPath: b.directory.path(percentEncoded: false)))
        try a.eraseLegacyFilesIfOwned(ownership: restarted)
        #expect(!FileManager.default.fileExists(atPath: disk.directory.appending(path: "support/Downloads").path(percentEncoded: false)))
    }

    @Test func unclaimedLegacyDataIsLeftAloneByOtherAccountsAndUnreadableClaimsStayPending() throws {
        let disk = tempDisk(); defer { disk.erase() }; try seed(disk.directory)
        let a = fixture(disk.directory, user: "A"), b = fixture(disk.directory, user: "B")
        let primary = OwnerMemoryStore(), fallback = OwnerMemoryStore()
        let unknown = LegacyFileOwnership(primary: primary, fallback: fallback)
        // A was never the original owner, so A's cleanup neither erases nor adopts the files.
        try a.eraseLegacyFilesIfOwned(ownership: unknown)
        #expect(primary.value == nil && fallback.value == nil)
        #expect(throws: CocoaError.self) { try b.adoptLegacyFiles(ownership: unknown) }
        primary.unreadable = true
        // An unreadable claim doesn't block someone who was never the original owner…
        try a.eraseLegacyFilesIfOwned(ownership: unknown)
        // …but keeps the original owner's cleanup pending until the claim can be read.
        let original = LegacyFileOwnership(primary: primary, fallback: fallback); original.noteOriginalOwner(a.ownerKey)
        #expect(throws: CocoaError.self) { try a.eraseLegacyFilesIfOwned(ownership: original) }
        #expect(FileManager.default.fileExists(atPath: disk.directory.appending(path: "support/Downloads/private.mp3").path(percentEncoded: false)))
    }

    /// Before accounts, a listening spool the build couldn't read was moved aside next to the
    /// global one. It's somebody's listening history even when nothing else of theirs is left.
    @Test(arguments: [true, false]) func aMovedAsideSpoolBelongsToTheOriginalOwnerOnly(adopting: Bool) throws {
        let disk = tempDisk(); defer { disk.erase() }
        let a = fixture(disk.directory, user: "A"), b = fixture(disk.directory, user: "B")
        let aside = disk.directory.appending(path: "support/pending-sessions.unreadable-123.json")
        try FileManager.default.createDirectory(at: aside.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("private".utf8).write(to: aside)
        let primary = OwnerMemoryStore(), fallback = OwnerMemoryStore()
        let forB = LegacyFileOwnership(primary: primary, fallback: fallback)
        #expect(throws: CocoaError.self) { try b.adoptLegacyFiles(ownership: forB) }
        try b.eraseLegacyFilesIfOwned(ownership: forB)
        #expect(FileManager.default.fileExists(atPath: aside.path(percentEncoded: false)))
        let forA = LegacyFileOwnership(primary: primary, fallback: fallback); forA.noteOriginalOwner(a.ownerKey)
        if adopting { try a.adoptLegacyFiles(ownership: forA) } else { try a.eraseLegacyFilesIfOwned(ownership: forA) }
        #expect(!FileManager.default.fileExists(atPath: aside.path(percentEncoded: false)))
        // Adopted, it sits in A's folder, beside the spool it came from.
        #expect(try SessionForwarder.movedAside(from: a.sessionsURL).count == (adopting ? 1 : 0))
        #expect(try SessionForwarder.movedAside(from: b.sessionsURL).isEmpty)
    }

    @Test func unclaimedLegacyFilesDoNotBlockALaterAccountsOwnErasure() throws {
        let disk = tempDisk(); defer { disk.erase() }; try seed(disk.directory)
        let b = fixture(disk.directory, user: "B")
        let bDisk = LiveDisk(directory: b.directory, retirementURL: b.retirementURL)
        try bDisk.save(OutboxFile(pending: []))
        let unknown = LegacyFileOwnership(primary: OwnerMemoryStore(), fallback: OwnerMemoryStore())
        let account = Account(config: LiveConfig(deploymentURL: b.deploymentURL), store: MemorySessionStore(), http: FakeAuthServer(),
            cleanupStore: MemoryAccountCleanupStore([AccountCleanup(userId: "B", requestId: nil, phase: .confirmed)]), legacyOwnership: unknown)
        try account.finishCleanup(userId: "B") {
            try b.eraseLegacyFilesIfOwned(ownership: unknown)
            try bDisk.eraseForAccountDeletion()
        }
        #expect(account.pendingCleanup.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: b.directory.appending(path: "outbox.json").path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: disk.directory.appending(path: "support/Downloads/private.mp3").path(percentEncoded: false)))
    }

    @Test func aBrokenClaimStoreDoesNotBlockCleanupOnceNoLegacyFilesRemain() throws {
        let disk = tempDisk(); defer { disk.erase() }
        let a = fixture(disk.directory, user: "A")
        let primary = OwnerMemoryStore(); primary.unreadable = true
        let ownership = LegacyFileOwnership(primary: primary, fallback: OwnerMemoryStore()); ownership.noteOriginalOwner(a.ownerKey)
        try a.eraseLegacyFilesIfOwned(ownership: ownership)
    }

    @Test func cleanupJournalPreservesOriginalOwnerWhenBothClaimStoresFailedBeforeDeletion() async throws {
        let disk = tempDisk(); defer { disk.erase() }; try seed(disk.directory)
        let files = fixture(disk.directory, user: "user-1")
        let primary = OwnerMemoryStore(), fallback = OwnerMemoryStore()
        primary.writable = false; fallback.writable = false
        let ownership = LegacyFileOwnership(primary: primary, fallback: fallback)
        let sessions = MemorySessionStore(AuthSession(accessToken: "A", accessTokenExpiresAt: 9e15, refreshToken: "R", refreshTokenExpiresAt: 9e15, userId: "user-1"))
        let journal = MemoryAccountCleanupStore()
        let config = LiveConfig(deploymentURL: files.deploymentURL)
        let account = Account(config: config, store: sessions, http: FakeAuthServer(), cleanupStore: journal, legacyOwnership: ownership)
        #expect(throws: CocoaError.self) { try files.adoptLegacyFiles(ownership: ownership) }
        try await account.deleteAccount()
        #expect(journal.load().first?.legacyOwner == true)
        let restartedOwnership = LegacyFileOwnership(primary: primary, fallback: fallback)
        let restarted = Account(config: config, store: sessions, http: FakeAuthServer(), cleanupStore: journal, legacyOwnership: restartedOwnership)
        #expect(throws: CocoaError.self) { try restarted.finishCleanup(userId: "user-1") { try files.eraseLegacyFilesIfOwned(ownership: restartedOwnership) } }
        #expect(!restarted.pendingCleanup.isEmpty)
        primary.writable = true
        try restarted.finishCleanup(userId: "user-1") { try files.eraseLegacyFilesIfOwned(ownership: restartedOwnership) }
        #expect(restarted.pendingCleanup.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: disk.directory.appending(path: "support/Downloads").path(percentEncoded: false)))
    }
}
