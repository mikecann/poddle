import Foundation
import Testing
@testable import PoddleKit

/// Records every batch, and can be told to fail.
private actor RecordingSource: PoddleDataSource {
    var batches: [[SessionInput]] = []
    var failuresLeft = 0
    var token: (String, APNsEnvironment)?

    func failNext(_ n: Int) { failuresLeft = n }

    func recordSessions(_ sessions: [SessionInput]) async throws {
        if failuresLeft > 0 {
            failuresLeft -= 1
            throw URLError(.notConnectedToInternet)
        }
        batches.append(sessions)
    }

    func registerDevice(apnsToken: String, environment: APNsEnvironment) async throws { token = (apnsToken, environment) }

    func snapshots() async -> AsyncStream<LibrarySnapshot> { AsyncStream { $0.finish() } }
    func send(_ mutation: Mutation) async throws {}
    func stats(year: Int) async throws -> StatsSummary { throw URLError(.unsupportedURL) }
    func availableYears() async throws -> [Int] { [] }
    func yearInReview(year: Int) async throws -> YearInReview { throw URLError(.unsupportedURL) }
    func search(_ term: String) async throws -> SearchResponse { throw URLError(.unsupportedURL) }
    func resolve(url: String) async throws -> SearchResult? { nil }
    func importOvercast(fileName: String, data: Data, assumedSpeed: Double) async -> AsyncThrowingStream<ImportProgress, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func chapters(for episode: Episode) async -> [Chapter] { [] }
}

@MainActor
@Suite struct SessionForwarderTests {
    let start: Millis = 1_792_000_000_000
    let id = UUID()
    let sydney = TimeZone(identifier: "Australia/Sydney")!

    func checkpoint(after seconds: Double, final: Bool = false) -> ListeningCheckpoint {
        ListeningCheckpoint(
            id: id, episodeId: "ep1", wallStart: start, wallEnd: start + seconds * 1000,
            contentStart: 100, contentEnd: 100 + seconds * 1.8, rate: 1.8, smartSpeed: true,
            smartRemovedContent: seconds * 0.05, voiceBoost: true, route: "airPods", isFinal: final)
    }

    @Test func mapsToTheApiShape() {
        let f = SessionForwarder(dataSource: RecordingSource(), deviceId: "dev1", timeZone: sydney)
        let s = f.input(for: checkpoint(after: 30))
        #expect(s.sessionId == id.uuidString.lowercased())
        #expect(s.episodeId == "ep1" && s.deviceId == "dev1")
        #expect(s.startedAt == start && s.endedAt == start + 30_000)
        #expect(s.contentStart == 100 && s.contentEnd == 154)
        #expect(s.rate == 1.8 && s.smartSpeed && s.voiceBoost && s.route == "airPods")
        #expect(s.smartRemovedContent == 1.5)
        // October in Sydney is daylight time, +11 h.
        #expect(s.utcOffsetMinutes == 660)
    }

    @Test func resendsTheSameSessionWithALaterEnd() async {
        let source = RecordingSource()
        let f = SessionForwarder(dataSource: source, deviceId: "dev1", timeZone: sydney)
        f.record(checkpoint(after: 30))
        await f.flush()
        f.record(checkpoint(after: 60))
        await f.flush()
        f.record(checkpoint(after: 75, final: true))
        await f.flush()

        let batches = await source.batches
        #expect(batches.count == 3)
        #expect(Set(batches.flatMap { $0 }.map(\.sessionId)).count == 1)
        #expect(batches.map { $0[0].endedAt } == [start + 30_000, start + 60_000, start + 75_000])
        #expect(f.pending.isEmpty)

        // MockStore keeps one copy per session, the newest.
        let mock = MockStore(latency: 0)
        for b in batches.reversed() { try? await mock.recordSessions(b) }
        let kept = await mock.sessions
        #expect(kept.count == 1)
        #expect(kept.values.first?.endedAt == start + 75_000)
    }

    @Test func keepsFailedSessionsAndCoalescesThem() async {
        let source = RecordingSource()
        await source.failNext(1)
        let f = SessionForwarder(dataSource: source, deviceId: "dev1", timeZone: sydney, retryAfter: .seconds(3600))
        f.record(checkpoint(after: 30))
        await f.flush()
        #expect(f.pending.count == 1)
        #expect(f.lastError != nil)
        // A later checkpoint replaces the pending copy; an older one doesn't.
        f.record(checkpoint(after: 60))
        f.record(checkpoint(after: 45))
        await f.flush()
        let batches = await source.batches
        #expect(batches.last?.count == 1)
        #expect(batches.last?.first?.endedAt == start + 60_000)
        #expect(f.pending.isEmpty)
    }

    @Test func pendingSurvivesARelaunch() async {
        let file = FileManager.default.temporaryDirectory.appending(path: "poddle-sessions-\(UUID().uuidString).json")
        let source = RecordingSource()
        await source.failNext(5)
        let f = SessionForwarder(dataSource: source, deviceId: "dev1", persistURL: file, retryAfter: .seconds(3600))
        f.record(checkpoint(after: 30))
        await f.flush()
        #expect(f.pending.count == 1)

        let online = RecordingSource()
        let relaunched = SessionForwarder(dataSource: online, deviceId: "dev1", persistURL: file)
        #expect(relaunched.pending.count == 1)
        await relaunched.flush()
        #expect(await online.batches.count == 1)
        #expect(!FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
    }

    @Test func oneSessionThisBuildCantReadDoesntCostTheRest() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "poddle-sessions-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let source = RecordingSource()
        await source.failNext(5)
        let f = SessionForwarder(dataSource: source, deviceId: "dev1", persistURL: file, retryAfter: .seconds(3600))
        f.record(checkpoint(after: 30))
        await f.flush()

        // Another build wrote a second session this one can't read (a field it doesn't have).
        guard case var .object(saved) = try JSONValue.decode(Data(contentsOf: file)) else { Issue.record("no file"); return }
        saved["other"] = ["sessionId": "other", "episodeId": "ep2"]
        try Data(JSONValue.object(saved).jsonString.utf8).write(to: file)

        let relaunched = SessionForwarder(dataSource: RecordingSource(), deviceId: "dev1", persistURL: file)
        #expect(relaunched.pending.keys.sorted() == [id.uuidString.lowercased()])
        // Sending the one it can read keeps the other in the file for a build that can.
        await relaunched.flush()
        #expect(relaunched.pending.isEmpty)
        #expect(String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("other"))
    }

    @Test func aSessionsFileInAShapeThisBuildDoesntKnowIsMovedAside() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "poddle-sessions-\(UUID().uuidString).json")
        try Data(#"{"version":2,"sessions":[]}"#.utf8).write(to: file)
        let f = SessionForwarder(dataSource: RecordingSource(), deviceId: "dev1", persistURL: file)
        #expect(f.pending.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
    }

    @Test func dropsEmptySessions() async {
        let source = RecordingSource()
        let f = SessionForwarder(dataSource: source, deviceId: "dev1")
        f.record(checkpoint(after: 0.2))
        await f.flush()
        #expect(f.pending.isEmpty)
        #expect(await source.batches.isEmpty)
    }

    @Test func accountDeletionErasesPendingReportsAndStopsTheirRetry() async throws {
        let disk = tempDisk(); defer { disk.erase() }
        try FileManager.default.createDirectory(at: disk.directory, withIntermediateDirectories: true)
        let file = disk.directory.appending(path: "pending-sessions.json")
        let source = RecordingSource()
        await source.failNext(5)
        let forwarder = SessionForwarder(dataSource: source, deviceId: "dev1", persistURL: file, retryAfter: .milliseconds(30))
        forwarder.record(checkpoint(after: 30))
        await forwarder.flush()
        #expect(FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
        try forwarder.discardAll()
        // The player's closing segment may already be queued on another task.
        forwarder.record(checkpoint(after: 40, final: true))
        try await Task.sleep(for: .milliseconds(60))
        #expect(forwarder.pending.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
        #expect(await source.batches.isEmpty)
    }

    @Test func mockStoreRegistersTheDevice() async throws {
        let mock = MockStore(latency: 0)
        try await mock.registerDevice(apnsToken: "abc123", environment: .sandbox)
        let token = await mock.apnsToken
        #expect(token?.token == "abc123" && token?.environment == .sandbox)
    }
}

@MainActor @Suite struct OwnedSessionSpoolTests {
    @Test func aRetiredSpacePathSpoolCannotBeRecreatedByANewerCheckpoint() async throws {
        let root = tempDisk(); defer { root.erase() }
        let file = root.directory.appending(path: "A/pending-sessions.json")
        let retirement = root.directory.appending(path: ".retired/A")
        let ownedDisk = LiveDisk(directory: file.deletingLastPathComponent(), retirementURL: retirement)
        let source = RecordingSource(); await source.failNext(100)
        let forwarder = SessionForwarder(dataSource: source, deviceId: "device", persistURL: file, retryAfter: .seconds(3600),
            ownerUserId: "A", retirementURL: retirement)
        func checkpoint() -> ListeningCheckpoint {
            let start = Date().timeIntervalSince1970 * 1000 + 1_000
            return ListeningCheckpoint(id: UUID(), episodeId: "private-episode", wallStart: start, wallEnd: start + 5_000,
                contentStart: 0, contentEnd: 5, rate: 1, smartSpeed: false, smartRemovedContent: 0, voiceBoost: false, route: nil, isFinal: true)
        }
        forwarder.record(checkpoint()); await forwarder.flush()
        #expect(FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
        try forwarder.discardAll()
        try ownedDisk.eraseForAccountDeletion()
        #expect(FileManager.default.fileExists(atPath: retirement.path(percentEncoded: false)))
        // Its new start is after discardBefore: only the durable retirement fence can stop it.
        forwarder.record(checkpoint()); await forwarder.flush()
        #expect(forwarder.pending.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
        #expect(await source.batches.isEmpty)
    }

    @Test func lateCleanupErasesOnlyTheRetiredOwnersPendingReports() async throws {
        let disk = tempDisk(); defer { disk.erase() }
        let a = disk.directory.appending(path: "A/sessions.json")
        let b = disk.directory.appending(path: "B/sessions.json")
        let source = RecordingSource()
        await source.failNext(100)
        let forwarder = SessionForwarder(dataSource: source, deviceId: "device", persistURL: a, retryAfter: .seconds(3600), ownerUserId: "A")
        func checkpoint(_ episode: String) -> ListeningCheckpoint {
            let start = Date().timeIntervalSince1970 * 1000 + 100
            return ListeningCheckpoint(id: UUID(), episodeId: episode, wallStart: start, wallEnd: start + 5_000,
                contentStart: 0, contentEnd: 5, rate: 1, smartSpeed: false, smartRemovedContent: 0, voiceBoost: false, route: nil, isFinal: true)
        }
        forwarder.record(checkpoint("A-episode")); await forwarder.flush()
        #expect(FileManager.default.fileExists(atPath: a.path(percentEncoded: false)))
        forwarder.switchOwner(userId: "B", persistURL: b)
        forwarder.record(checkpoint("B-episode")); await forwarder.flush()
        #expect(forwarder.pending.values.first?.episodeId == "B-episode")
        try forwarder.eraseOwnerSpool(at: a)
        #expect(forwarder.pending.values.first?.episodeId == "B-episode")
        #expect(FileManager.default.fileExists(atPath: b.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: a.path(percentEncoded: false)))
        let restartedB = SessionForwarder(dataSource: source, deviceId: "device", persistURL: b, ownerUserId: "B")
        #expect(restartedB.pending.values.first?.episodeId == "B-episode")
        forwarder.switchOwner(userId: "A", persistURL: a)
        #expect(forwarder.pending.isEmpty)
    }

    /// A spool file with one report this build can read and one it can't.
    private func writeMixedSpool(_ episode: String, to file: URL) throws {
        let readable = SessionInput(sessionId: "\(episode)-session", episodeId: episode, deviceId: "device", startedAt: 1_000, endedAt: 6_000,
            contentStart: 0, contentEnd: 5, rate: 1, smartSpeed: false, smartRemovedContent: 0, voiceBoost: false, route: nil, utcOffsetMinutes: 0)
        let raw = try JSONValue.decode(JSONEncoder().encode(readable))
        let unreadable: JSONValue = ["sessionId": .string("\(episode)-later-build"), "episodeId": .string("\(episode)-secret")]
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(JSONValue.object(["\(episode)-session": raw, "\(episode)-later-build": unreadable]).jsonString.utf8).write(to: file)
    }

    @Test func reportsThisBuildCantReadStayWithTheirOwner() async throws {
        let disk = tempDisk(); defer { disk.erase() }
        let a = disk.directory.appending(path: "A/pending-sessions.json")
        let b = disk.directory.appending(path: "B/pending-sessions.json")
        try writeMixedSpool("a", to: a)
        try writeMixedSpool("b", to: b)
        let forwarder = SessionForwarder(dataSource: RecordingSource(), deviceId: "device", persistURL: a, ownerUserId: "A")

        // One bad entry in the next account's file doesn't cost the rest of theirs either.
        forwarder.switchOwner(userId: "B", persistURL: b)
        #expect(forwarder.pending.keys.sorted() == ["b-session"])
        await forwarder.flush()
        let kept = String(decoding: try Data(contentsOf: b), as: UTF8.self)
        #expect(kept.contains("b-later-build") && !kept.contains("a-later-build") && !kept.contains("b-session"))

        forwarder.switchOwner(userId: "A", persistURL: a)
        #expect(forwarder.pending.keys.sorted() == ["a-session"])
        await forwarder.flush()
        let returned = String(decoding: try Data(contentsOf: a), as: UTF8.self)
        #expect(returned.contains("a-later-build") && !returned.contains("b-later-build"))
    }

    @Test func deletionErasesReportsThisBuildCouldntRead() async throws {
        let disk = tempDisk(); defer { disk.erase() }
        let a = disk.directory.appending(path: "A/pending-sessions.json")
        let b = disk.directory.appending(path: "B/pending-sessions.json")
        // A whole file in another build's shape is moved aside, next to the one in use.
        try FileManager.default.createDirectory(at: a.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"version":2,"sessions":["a-secret"]}"#.utf8).write(to: a)
        let source = RecordingSource(); await source.failNext(100)
        let forwarder = SessionForwarder(dataSource: source, deviceId: "device", persistURL: a, retryAfter: .seconds(3600), ownerUserId: "A")
        #expect(try SessionForwarder.movedAside(from: a).count == 1)
        try writeMixedSpool("a", to: a)
        forwarder.switchOwner(userId: "B", persistURL: b)
        forwarder.switchOwner(userId: "A", persistURL: a)

        try forwarder.discardAll()
        #expect(try FileManager.default.contentsOfDirectory(atPath: a.deletingLastPathComponent().path(percentEncoded: false)).isEmpty)
        // Nothing is left in memory to write back when the next person signs in.
        forwarder.switchOwner(userId: "B", persistURL: b)
        forwarder.switchOwner(userId: "A", persistURL: a)
        #expect(forwarder.pending.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: a.path(percentEncoded: false)))
    }

    @Test func aLateReceiptErasesAMovedAsideFileOfTheRetiredOwnerOnly() async throws {
        let disk = tempDisk(); defer { disk.erase() }
        let a = disk.directory.appending(path: "A/pending-sessions.json")
        let b = disk.directory.appending(path: "B/pending-sessions.json")
        for file in [a, b] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(#"{"version":2,"sessions":["secret"]}"#.utf8).write(to: file)
        }
        let forwarder = SessionForwarder(dataSource: RecordingSource(), deviceId: "device", persistURL: a, ownerUserId: "A")
        forwarder.switchOwner(userId: "B", persistURL: b)
        try forwarder.eraseOwnerSpool(at: a)
        #expect(try SessionForwarder.movedAside(from: a).isEmpty)
        #expect(try SessionForwarder.movedAside(from: b).count == 1)
    }

    /// The old global reports can join a person's file while somebody else is signed in.
    @Test func reportsAddedToTheFileMeanwhileAreThereWhenTheyComeBack() async throws {
        let disk = tempDisk(); defer { disk.erase() }
        let a = disk.directory.appending(path: "A/pending-sessions.json")
        try writeMixedSpool("first", to: a)
        let forwarder = SessionForwarder(dataSource: RecordingSource(), deviceId: "device", persistURL: a, ownerUserId: "A")
        forwarder.switchOwner(userId: "B", persistURL: disk.directory.appending(path: "B/pending-sessions.json"))
        try writeMixedSpool("adopted", to: a)
        forwarder.switchOwner(userId: "A", persistURL: a)
        #expect(forwarder.pending.keys.sorted() == ["adopted-session"])
    }

    @Test func reportsThatCouldntBeSavedAreStillThereWhenTheyComeBack() async throws {
        let disk = tempDisk(); defer { disk.erase() }
        // A file where the folder should be, so nothing can be saved in it.
        let a = disk.directory.appending(path: "A/pending-sessions.json")
        try FileManager.default.createDirectory(at: disk.directory, withIntermediateDirectories: true)
        try Data().write(to: disk.directory.appending(path: "A"))
        let source = RecordingSource(); await source.failNext(100)
        let forwarder = SessionForwarder(dataSource: source, deviceId: "device", persistURL: a, retryAfter: .seconds(3600), ownerUserId: "A")
        forwarder.record(ListeningCheckpoint(id: UUID(), episodeId: "A-episode", wallStart: Date().timeIntervalSince1970 * 1000 + 100,
            wallEnd: Date().timeIntervalSince1970 * 1000 + 5_000, contentStart: 0, contentEnd: 5, rate: 1, smartSpeed: false,
            smartRemovedContent: 0, voiceBoost: false, route: nil, isFinal: true))
        await forwarder.flush()
        forwarder.switchOwner(userId: "B", persistURL: disk.directory.appending(path: "B/pending-sessions.json"))
        #expect(forwarder.pending.isEmpty)
        forwarder.switchOwner(userId: "A", persistURL: a)
        #expect(forwarder.pending.values.map(\.episodeId) == ["A-episode"])
    }

    @Test func aDelayedOldForwarderCannotQueueReportsForTheNextLiveOwner() async throws {
        let disk = tempDisk(); defer { disk.erase() }
        let transport = FakeTransport(); transport.online = false
        let live = LiveStore(deploymentURL: URL(string: "http://127.0.0.1:3450")!, deviceId: "device", userId: "B", auth: FixedToken("B"),
            transport: { _ in transport }, disk: { _, _ in disk }, timing: .fast)
        let old = SessionForwarder(dataSource: live, deviceId: "device", persistURL: disk.directory.appending(path: "old-sessions.json"), retryAfter: .seconds(3600), ownerUserId: "A")
        old.record(ListeningCheckpoint(id: UUID(), episodeId: "shared-episode", wallStart: 1_000, wallEnd: 5_000,
            contentStart: 0, contentEnd: 4, rate: 1, smartSpeed: false, smartRemovedContent: 0, voiceBoost: false, route: nil, isFinal: true))
        await old.flush()
        #expect(old.pending.count == 1)
        #expect(await live.pendingEntries.isEmpty)
        #expect(transport.mutations.isEmpty)
        await live.stop()
    }
}
