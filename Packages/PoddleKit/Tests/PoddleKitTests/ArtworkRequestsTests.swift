import Foundation
import Testing
@testable import PoddleKit

@Suite(.serialized) struct ArtworkRequestsTests {
    private func requests(legacyCache: URLCache? = nil) -> ArtworkRequests {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ArtworkTestProtocol.self]
        // Even a caller-supplied cache must not retain private artwork responses.
        config.urlCache = .shared
        return ArtworkRequests(configuration: config, legacyCache: legacyCache ?? URLCache(memoryCapacity: 0, diskCapacity: 0, directory: nil))
    }

    @Test func originalsNeverEnterTheSharedCacheAndANewTransportFetchesAgain() async throws {
        let url = URL(string: "https://private-artwork.invalid/\(UUID().uuidString)?feed-secret=synthetic")!
        ArtworkTestProtocol.control.reset(holding: false)
        let first = requests()
        defer { first.retire() }
        let data = try await first.data(from: url)
        #expect(data == Data("network artwork".utf8))
        #expect(ArtworkTestProtocol.control.count == 1)
        #expect(URLCache.shared.cachedResponse(for: URLRequest(url: url)) == nil)
        let relaunched = requests()
        defer { relaunched.retire() }
        #expect(try await relaunched.data(from: url) == data)
        #expect(ArtworkTestProtocol.control.count == 2)
        #expect(URLCache.shared.cachedResponse(for: URLRequest(url: url)) == nil)
    }

    @Test func retirementClearsLegacyResponsesAndAHeldFetchCannotRepopulateThem() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let legacy = URLCache(memoryCapacity: 1024 * 1024, diskCapacity: 4 * 1024 * 1024, directory: directory)
        let url = URL(string: "https://private-artwork.invalid/\(UUID().uuidString)?feed-secret=synthetic")!
        let request = URLRequest(url: url)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Cache-Control": "public, max-age=86400", "Content-Type": "image/png"])!
        let cached = CachedURLResponse(response: response, data: Data("legacy private artwork".utf8))
        legacy.storeCachedResponse(cached, for: request)
        #expect(legacy.cachedResponse(for: request) != nil)
        let config = URLSessionConfiguration.default
        config.urlCache = legacy
        let oldSession = URLSession(configuration: config)
        defer { oldSession.invalidateAndCancel() }
        #expect(oldSession.configuration.urlCache === legacy)
        ArtworkTestProtocol.control.reset(holding: true)
        let transport = requests(legacyCache: legacy)
        let running = Task { try? await transport.data(from: url) }
        for _ in 0..<1000 where ArtworkTestProtocol.control.count == 0 { await Task.yield() }
        #expect(ArtworkTestProtocol.control.count == 1)
        transport.retire()
        #expect(URLCache.shared.cachedResponse(for: request) == nil)
        #expect(legacy.cachedResponse(for: request) == nil)
        #expect(legacy.memoryCapacity == 0 && legacy.diskCapacity == 0)
        #expect(oldSession.configuration.urlCache?.cachedResponse(for: request) == nil)
        #expect(await running.value == nil)
        ArtworkTestProtocol.control.release()
        // A shared session can have captured the previous cache before retirement.
        legacy.storeCachedResponse(cached, for: request)
        #expect(legacy.cachedResponse(for: request) == nil)
        #expect(URLCache.shared.cachedResponse(for: request) == nil)
        let relaunched = requests(legacyCache: legacy)
        defer { relaunched.retire() }
        #expect(URLCache.shared.cachedResponse(for: request) == nil)
        let reopened = URLCache(memoryCapacity: 1024 * 1024, diskCapacity: 4 * 1024 * 1024, directory: directory)
        #expect(reopened.cachedResponse(for: request) == nil)
    }
}

private final class ArtworkTestProtocol: URLProtocol, @unchecked Sendable {
    static let control = ArtworkProtocolControl()
    private let lock = NSLock()
    private var stopped = false

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "private-artwork.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.control.started(self) }
    override func stopLoading() { lock.withLock { stopped = true } }
    func respond() {
        guard lock.withLock({ !stopped }), let url = request.url else { return }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Cache-Control": "public, max-age=86400", "Content-Type": "image/png"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .allowed)
        client?.urlProtocol(self, didLoad: Data("network artwork".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class ArtworkProtocolControl: @unchecked Sendable {
    private let lock = NSLock()
    private var holding = false
    private var pending: [ArtworkTestProtocol] = []
    private var requests = 0
    var count: Int { lock.withLock { requests } }
    func reset(holding: Bool) { lock.withLock { self.holding = holding; pending = []; requests = 0 } }
    func started(_ request: ArtworkTestProtocol) {
        let answer = lock.withLock { requests += 1; if holding { pending.append(request) }; return !holding }
        if answer { request.respond() }
    }
    func release() {
        let waiting = lock.withLock { let waiting = pending; pending = []; holding = false; return waiting }
        for request in waiting { request.respond() }
    }
}
