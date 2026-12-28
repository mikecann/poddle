import Foundation

/// Artwork can name a private feed. Its original response never enters a persistent HTTP cache;
/// the app owns only its resized thumbnail, which account cleanup can erase.
public final class ArtworkRequests: @unchecked Sendable {
    public static let shared = ArtworkRequests()
    private static let legacyCacheLock = NSLock()

    private let lock = NSLock()
    private let configuration: URLSessionConfiguration
    private let legacyCache: URLCache?
    private var session: URLSession
    private var generation = 0

    public init(configuration: URLSessionConfiguration = .ephemeral, legacyCache: URLCache? = nil) {
        self.legacyCache = legacyCache
        let config = configuration.copy() as! URLSessionConfiguration
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        self.configuration = config
        session = URLSession(configuration: config)
    }

    deinit { session.invalidateAndCancel() }

    public func data(from url: URL) async throws -> Data? {
        try Task.checkCancellation()
        let (connection, started) = lock.withLock { (session, generation) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpShouldHandleCookies = false
        let (data, _) = try await connection.data(for: request)
        return lock.withLock { generation == started && !Task.isCancelled ? data : nil }
    }

    /// Cancels old fetches before the app drops its cleanup marker. Clear responses left by the
    /// previous shared-session implementation too; subsequent requests use a cacheless session.
    public func retire() {
        let previous = lock.withLock {
            generation += 1
            let previous = session
            session = URLSession(configuration: configuration)
            return previous
        }
        previous.cancelAll()
        Self.legacyCacheLock.withLock {
            // Removing entries alone can race the cache's pending stores. Retire the object
            // too: old shared-session handles must stop retaining responses, and future
            // clients must not open its disk-backed cache again in this process.
            let legacy = legacyCache ?? URLCache.shared
            legacy.memoryCapacity = 0
            legacy.diskCapacity = 0
            legacy.removeAllCachedResponses()
            if legacyCache == nil {
                URLCache.shared = URLCache(memoryCapacity: 0, diskCapacity: 0, directory: nil)
            }
        }
    }
}
