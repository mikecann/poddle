import Foundation
import Testing
@testable import PoddleKit

private final class ChapterSource: PoddleDataSource, @unchecked Sendable {
    func recordSessions(_ sessions: [SessionInput]) async throws {}
    func registerDevice(apnsToken: String, environment: APNsEnvironment) async throws {}
    private let lock = NSLock()
    private var continuation: CheckedContinuation<[Chapter], Never>?
    private var requested = false
    private var snapshotListeners: [UUID: AsyncStream<LibrarySnapshot>.Continuation] = [:]
    var hold = false
    var started: Bool { lock.withLock { requested } }
    var hasSnapshotListener: Bool { lock.withLock { !snapshotListeners.isEmpty } }
    func emit(_ snapshot: LibrarySnapshot) { for listener in lock.withLock({ Array(snapshotListeners.values) }) { listener.yield(snapshot) } }
    let privateChapters = [Chapter(start: 0, end: 30, title: "Private chapter")]
    func release() { lock.withLock { continuation?.resume(returning: privateChapters); continuation = nil } }
    func chapters(for episode: Episode) async -> [Chapter] {
        if !hold { return privateChapters }
        return await withCheckedContinuation { c in lock.withLock { continuation = c; requested = true } }
    }
    func snapshots() async -> AsyncStream<LibrarySnapshot> {
        let (stream, continuation) = AsyncStream.makeStream(of: LibrarySnapshot.self)
        let id = UUID()
        lock.withLock { snapshotListeners[id] = continuation }
        continuation.onTermination = { [weak self] _ in self?.lock.withLock { self?.snapshotListeners[id] = nil } }
        return stream
    }
    func send(_ mutation: Mutation) async throws {}
    func stats(year: Int) async throws -> StatsSummary { throw URLError(.unsupportedURL) }
    func availableYears() async throws -> [Int] { [] }
    func yearInReview(year: Int) async throws -> YearInReview { throw URLError(.unsupportedURL) }
    func search(_ term: String) async throws -> SearchResponse { throw URLError(.unsupportedURL) }
    func resolve(url: String) async throws -> SearchResult? { nil }
    func importOvercast(fileName: String, data: Data, assumedSpeed: Double) async -> AsyncThrowingStream<ImportProgress, Error> { AsyncThrowingStream { $0.finish() } }
}

private final class CacheableChapterProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Cache-Control": "public, max-age=86400", "Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .allowed)
        client?.urlProtocol(self, didLoad: Data(#"{"chapters":[{"startTime":0,"title":"Private chapter"}]}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor @Suite struct ChapterPrivacyTests {
    @Test func aBufferedLibrarySnapshotCannotRepopulateTheNextOwnersStore() async throws {
        let source = ChapterSource()
        let store = PoddleStore(dataSource: source, seed: MockData.snapshot())
        #expect(await eventually { source.hasSnapshotListener })
        source.emit(MockData.snapshot())
        // The MainActor consumer cannot drain A's buffer before this synchronous reset.
        store.resetForAccountChange(seed: LibrarySnapshot())
        try await Task.sleep(for: .milliseconds(30))
        #expect(store.snapshot == LibrarySnapshot())
    }

    @Test func sessionRetirementBlocksChaptersBeforeTheAppCanStopItsLiveActor() async throws {
        let disk = tempDisk(); defer { disk.erase() }
        let config = LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!)
        let account = Account(config: config, store: MemorySessionStore(), http: FakeAuthServer())
        try await account.signInForTesting(email: nil)
        let live = LiveStore(deploymentURL: config.deploymentURL, deviceId: "d", userId: "user-1", auth: account,
            transport: { _ in FakeTransport() }, disk: { _, _ in disk }, chapterRequests: {
                let config = URLSessionConfiguration.ephemeral
                config.protocolClasses = [CacheableChapterProtocol.self]
                return ChapterRequests(configuration: config, legacyCache: URLCache(memoryCapacity: 0, diskCapacity: 0, diskPath: nil))
            }, timing: .fast)
        var episode = try #require(MockData.snapshot().episodes["ep_hardfork_shop"])
        episode.chaptersURL = "https://chapters.invalid/private?token=synthetic"
        await account.signOut()
        #expect(await live.chapters(for: episode).isEmpty)
        await live.stop()
    }

    @Test func accountResetErasesAlreadyCachedChapterContent() async {
        let source = ChapterSource()
        let store = PoddleStore(dataSource: source, seed: MockData.snapshot(), sync: false)
        _ = await store.chapters(for: "ep_hardfork_shop")
        #expect(!store.chapterCache.isEmpty)
        store.resetForAccountChange()
        #expect(store.chapterCache.isEmpty)
    }

    @Test func aLateNonCooperativeChapterResultCannotRefillTheNextOwnersCache() async {
        let source = ChapterSource(); source.hold = true
        let store = PoddleStore(dataSource: source, seed: MockData.snapshot(), sync: false)
        let request = Task { await store.chapters(for: "ep_hardfork_shop") }
        #expect(await eventually { source.started })
        store.resetForAccountChange(seed: MockData.snapshot())
        source.release()
        #expect(await request.value.isEmpty)
        #expect(store.chapterCache.isEmpty)
    }

    /// Starting one on a session that's been invalidated would crash the app.
    @Test func signingOutAsChaptersStartLoadingIsSafe() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CacheableChapterProtocol.self]
        let url = URL(string: "https://chapters.invalid/private?token=synthetic")!
        for _ in 0..<300 {
            let requests = ChapterRequests(configuration: configuration, legacyCache: URLCache(memoryCapacity: 0, diskCapacity: 0, diskPath: nil))
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<4 { group.addTask { _ = try? await requests.data(from: url) } }
                group.addTask { requests.retire() }
            }
        }
    }

    @Test func cacheableChapterResponsesHaveNoHTTPCacheAndRetirementClearsLegacyCache() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CacheableChapterProtocol.self]
        let legacy = URLCache(memoryCapacity: 1_000_000, diskCapacity: 1_000_000, diskPath: nil)
        let old = URLRequest(url: URL(string: "https://legacy-chapters.invalid/private?token=synthetic")!)
        legacy.storeCachedResponse(CachedURLResponse(response: HTTPURLResponse(url: old.url!, statusCode: 200, httpVersion: nil, headerFields: ["Cache-Control":"public, max-age=86400"])!, data: Data("private old content".utf8)), for: old)
        #expect(legacy.cachedResponse(for: old) != nil)
        configuration.urlCache = legacy // The owned client must override caller caching too.
        let requests = ChapterRequests(configuration: configuration, legacyCache: legacy)
        let current = URL(string: "https://chapters.invalid/private?token=synthetic")!
        let data = try await requests.data(from: current)
        #expect(!data.isEmpty)
        #expect(legacy.cachedResponse(for: URLRequest(url: current)) == nil)
        requests.retire()
        #expect(legacy.cachedResponse(for: old) == nil)
        do { _ = try await requests.data(from: current); Issue.record("Retired requests must not start") }
        catch { #expect(error is CancellationError) }
    }
}
