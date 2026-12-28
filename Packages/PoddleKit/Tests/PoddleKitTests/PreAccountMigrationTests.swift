import Foundation
import Testing
@testable import PoddleKit

@MainActor @Suite struct PreAccountMigrationTests {
    let deployment = URL(string: "https://pre-account-test.convex.cloud")!

    private func files(_ root: URL, userId: String) -> LocalAccountFiles {
        LocalAccountFiles(userId: userId, deploymentURL: deployment,
            applicationSupportDirectory: root.appending(path: "support"), cachesDirectory: root.appending(path: "cache"))
    }

    private func ownership(_ root: URL) -> LegacyFileOwnership {
        LegacyFileOwnership(primary: FileLegacyOwnerStore(url: root.appending(path: "primary-owner.json")),
            fallback: FileLegacyOwnerStore(url: root.appending(path: "fallback-owner.json")))
    }

    private func pending(_ title: String, at: Double) -> OutboxEntry {
        OutboxEntry(mutation: .setStarred(episodeId: title, true), at: at,
            calls: [OutboxCall("episodes:setStarredState", ["episodeId": .string(title), "isStarred": true, "at": .number(at)])])
    }

    @Test func failedMigrationThenDeletionCannotSeedOrReplayTheOldOutboxAfterBsRelaunch() async throws {
        let fixture = tempDisk(); defer { fixture.erase() }
        let a = files(fixture.directory, userId: "A"), b = files(fixture.directory, userId: "B")
        let aDisk = LiveDisk(directory: a.directory, retirementURL: a.retirementURL)
        let bDisk = LiveDisk(directory: b.directory, retirementURL: b.retirementURL)
        let legacyRoot = a.directory.deletingLastPathComponent()
        let legacyDisk = LiveDisk(directory: legacyRoot)
        var cache = LiveCache(); cache.snapshot = MockData.snapshot()
        try legacyDisk.save(cache)
        try legacyDisk.save(OutboxFile(pending: [pending("A-private-star", at: 1)]))
        let originalOwnership = ownership(fixture.directory)
        let oldSession = AuthSession(accessToken: "A", accessTokenExpiresAt: 9e15, refreshToken: "refresh-A", refreshTokenExpiresAt: 9e15, userId: "A")
        let account = Account(config: LiveConfig(deploymentURL: deployment), store: MemorySessionStore(oldSession), http: FakeAuthServer(),
            legacyOwnership: originalOwnership)
        // The owner claim is writable, but the destination cannot be a directory yet.
        try Data("temporarily blocked".utf8).write(to: a.directory)
        #expect(throws: CocoaError.self) {
            try LiveDisk.adoptPreAccountFiles(deployment: deployment, into: aDisk, ownership: originalOwnership, legacyDirectory: legacyRoot)
        }
        #expect(try originalOwnership.owner() == a.ownerKey)
        #expect(FileManager.default.fileExists(atPath: legacyRoot.appending(path: "outbox.json").path(percentEncoded: false)))
        try FileManager.default.removeItem(at: a.directory)
        #expect(await account.sessionRejected(.refused(code: "accountDeleted", message: "Deleted"), userId: "A"))
        try account.finishCleanup(userId: "A") {
            try a.eraseLegacyFilesIfOwned(ownership: originalOwnership)
            try aDisk.eraseForAccountDeletion()
        }
        #expect(account.pendingCleanup.isEmpty)
        for name in ["cache.json", "outbox.json"] { #expect(!FileManager.default.fileExists(atPath: legacyRoot.appending(path: name).path(percentEncoded: false))) }
        // Sign in as B, then reconstruct both the registry and B's store on the next launch.
        let firstB = LiveStore(deploymentURL: deployment, deviceId: "device-B", userId: "B", auth: FixedToken("B"),
            transport: { _ in FakeTransport() }, disk: { _, _ in bDisk }, timing: .fast)
        _ = await firstB.snapshots()
        await firstB.stop()
        let afterRelaunch = ownership(fixture.directory)
        try LiveDisk.adoptPreAccountFiles(deployment: deployment, into: bDisk, ownership: afterRelaunch, legacyDirectory: legacyRoot)
        let backend = FakeTransport()
        let live = LiveStore(deploymentURL: deployment, deviceId: "device-B", userId: "B", auth: FixedToken("B"),
            transport: { _ in backend }, disk: { _, _ in bDisk }, timing: .fast)
        _ = await live.snapshots()
        try await Task.sleep(for: .milliseconds(30))
        let nextLibrary = await live.cachedState.snapshot
        #expect(nextLibrary.podcasts.isEmpty && nextLibrary.episodes.isEmpty && nextLibrary.states.isEmpty && nextLibrary.queue.isEmpty)
        #expect(await live.pendingEntries.isEmpty)
        #expect(backend.mutations.isEmpty)
        await live.stop()
    }

    @Test func unclaimedDeploymentRootFilesSurviveAnotherAccountsCleanupAndCannotBeClaimedByB() throws {
        let fixture = tempDisk(); defer { fixture.erase() }
        let a = files(fixture.directory, userId: "A"), b = files(fixture.directory, userId: "B")
        let legacyRoot = a.directory.deletingLastPathComponent()
        try LiveDisk(directory: legacyRoot).save(OutboxFile(pending: [pending("A-private-star", at: 1)]))
        let unknownOwnership = ownership(fixture.directory)
        let marker = AccountCleanup(userId: "A", requestId: nil, phase: .confirmed)
        let account = Account(config: LiveConfig(deploymentURL: deployment), store: MemorySessionStore(), http: FakeAuthServer(),
            cleanupStore: MemoryAccountCleanupStore([marker]))
        // A isn't the original owner, so A's cleanup finishes and leaves the unclaimed files alone.
        try account.finishCleanup(userId: "A") { try a.eraseLegacyFilesIfOwned(ownership: unknownOwnership) }
        #expect(account.pendingCleanup.isEmpty)
        #expect(throws: CocoaError.self) { try b.adoptLegacyFiles(ownership: unknownOwnership) }
        #expect(LiveDisk(directory: b.directory).loadOutbox().pending.isEmpty)
        #expect(FileManager.default.fileExists(atPath: legacyRoot.appending(path: "outbox.json").path(percentEncoded: false)))
    }

    @Test func actionsThisBuildCantReadMoveWithTheirOwner() throws {
        let fixture = tempDisk(); defer { fixture.erase() }
        let a = files(fixture.directory, userId: "A")
        let legacyRoot = a.directory.deletingLastPathComponent()
        let current = LiveDisk(directory: a.directory, retirementURL: a.retirementURL)
        // The same unreadable action is in both files (an adoption that was interrupted), plus one more in each.
        func odd(_ name: String) -> JSONValue { ["id": .string(name), "mutation": ["shareEpisode": ["episodeId": .string(name)]]] }
        var old = OutboxFile(pending: [pending("A-original", at: 1)]); old.unreadable = [odd("both"), odd("old")]
        var new = OutboxFile(pending: [pending("A-current", at: 2)]); new.unreadable = [odd("both"), odd("new")]
        try LiveDisk(directory: legacyRoot).save(old)
        try current.save(new)
        let proof = ownership(fixture.directory); proof.noteOriginalOwner(a.ownerKey)
        try a.adoptLegacyFiles(ownership: proof)
        let merged = current.loadOutbox()
        #expect(merged.pending.map(\.at) == [1, 2])
        #expect(merged.unreadable == [odd("both"), odd("old"), odd("new")])
    }

    @Test func filesThatCantBeReadAtAllDontHoldUpTheRest() throws {
        let fixture = tempDisk(); defer { fixture.erase() }
        let a = files(fixture.directory, userId: "A")
        let legacyRoot = a.directory.deletingLastPathComponent()
        let media = fixture.directory.appending(path: "support/Downloads/a.mp3")
        for folder in [legacyRoot, media.deletingLastPathComponent()] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try Data("private".utf8).write(to: media)
        try Data("broken cache".utf8).write(to: legacyRoot.appending(path: "cache.json"))
        try Data("broken outbox".utf8).write(to: legacyRoot.appending(path: "outbox.json"))
        let proof = ownership(fixture.directory); proof.noteOriginalOwner(a.ownerKey)
        try a.adoptLegacyFiles(ownership: proof)
        #expect(FileManager.default.fileExists(atPath: a.downloadsDirectory.appending(path: "a.mp3").path(percentEncoded: false)))
        for name in ["cache.json", "outbox.json"] { #expect(!FileManager.default.fileExists(atPath: legacyRoot.appending(path: name).path(percentEncoded: false))) }
        // The queued actions are kept for a build that can read them, in A's folder, so they go when A does.
        let kept = try FileManager.default.contentsOfDirectory(at: a.directory, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("outbox-unreadable-") }
        #expect(kept.count == 1)
        #expect(try kept.map { String(decoding: try Data(contentsOf: $0), as: UTF8.self) } == ["broken outbox"])
        try LiveDisk(directory: a.directory, retirementURL: a.retirementURL).eraseForAccountDeletion()
        #expect(!FileManager.default.fileExists(atPath: a.directory.path(percentEncoded: false)))
    }

    @Test func retryingMigrationPreservesOriginalAndNewerWorkForTheSameOwner() throws {
        let fixture = tempDisk(); defer { fixture.erase() }
        let a = files(fixture.directory, userId: "A")
        let legacyRoot = a.directory.deletingLastPathComponent()
        let legacyDisk = LiveDisk(directory: legacyRoot), current = LiveDisk(directory: a.directory, retirementURL: a.retirementURL)
        var oldCache = LiveCache(); oldCache.snapshot = MockData.snapshot()
        try legacyDisk.save(oldCache)
        let original = pending("A-original", at: 1), newer = pending("A-current", at: 2)
        try legacyDisk.save(OutboxFile(pending: [original]))
        try current.save(LiveCache())
        try current.save(OutboxFile(pending: [newer]))
        let proof = ownership(fixture.directory); proof.noteOriginalOwner(a.ownerKey)
        try LiveDisk.adoptPreAccountFiles(deployment: deployment, into: current, ownership: proof, legacyDirectory: legacyRoot)
        #expect(current.loadOutbox().pending.map(\.id) == [original.id, newer.id])
        #expect(current.loadCache()?.snapshot == oldCache.snapshot)
        #expect(!FileManager.default.fileExists(atPath: legacyRoot.appending(path: "cache.json").path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: legacyRoot.appending(path: "outbox.json").path(percentEncoded: false)))
    }

    /// A phone that's had Poddle since before accounts still has that version's library beside the account's own.
    @Test func aLibrarySyncedSinceAccountsWinsOverTheOneFromBeforeThem() throws {
        let fixture = tempDisk(); defer { fixture.erase() }
        let a = files(fixture.directory, userId: "A")
        let legacyRoot = a.directory.deletingLastPathComponent()
        let legacyDisk = LiveDisk(directory: legacyRoot), current = LiveDisk(directory: a.directory, retirementURL: a.retirementURL)
        var before = LiveCache(); before.snapshot = MockData.snapshot(); before.syncedAt = 1
        var now = before; now.syncedAt = 2; now.snapshot.queue.removeFirst()
        try legacyDisk.save(before); try legacyDisk.save(OutboxFile())
        let newer = pending("A-current", at: 2)
        try current.save(now); try current.save(OutboxFile(pending: [newer]))
        let proof = ownership(fixture.directory); proof.noteOriginalOwner(a.ownerKey)
        try LiveDisk.adoptPreAccountFiles(deployment: deployment, into: current, ownership: proof, legacyDirectory: legacyRoot)
        #expect(current.loadCache() == now)
        #expect(current.loadOutbox().pending.map(\.id) == [newer.id])
        #expect(!FileManager.default.fileExists(atPath: legacyRoot.appending(path: "cache.json").path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: legacyRoot.appending(path: "outbox.json").path(percentEncoded: false)))
    }
}
