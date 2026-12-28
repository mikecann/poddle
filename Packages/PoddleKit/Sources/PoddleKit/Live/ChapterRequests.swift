import Foundation

/// Chapter URLs may contain private-feed credentials. They share neither cookies nor a
/// persistent HTTP cache, and every request belongs to one retiring LiveStore connection.
public final class ChapterRequests: @unchecked Sendable {
    private let lock = NSLock()
    private let session: URLSession
    private let legacyCache: URLCache?
    private static let cacheLock = NSLock()
    private var retired = false
    private var tasks: [UUID: Task<Data, Error>] = [:]

    public init(configuration: URLSessionConfiguration = .ephemeral, legacyCache: URLCache? = nil) {
        self.legacyCache = legacyCache
        let config = configuration.copy() as! URLSessionConfiguration
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        session = URLSession(configuration: config)
    }

    public func data(from url: URL) async throws -> Data {
        let id = UUID()
        let task: Task<Data, Error> = try lock.withLock {
            guard !retired else { throw CancellationError() }
            let session = session
            let task = Task {
                try Task.checkCancellation()
                var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
                request.httpShouldHandleCookies = false
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw URLError(.badServerResponse) }
                return data
            }
            tasks[id] = task
            return task
        }
        defer { lock.withLock { tasks[id] = nil } }
        return try await withTaskCancellationHandler {
            let data = try await task.value
            try Task.checkCancellation()
            guard !lock.withLock({ retired }) else { throw CancellationError() }
            return data
        } onCancel: { task.cancel() }
    }

    public func retire() {
        let active = lock.withLock { retired = true; let active = Array(tasks.values); tasks = [:]; return active }
        for task in active { task.cancel() }
        session.cancelAll()
        // Before this lifecycle existed, chapter responses used URLSession.shared.
        Self.cacheLock.withLock {
            let cache = legacyCache ?? URLCache.shared
            cache.memoryCapacity = 0
            cache.diskCapacity = 0
            cache.removeAllCachedResponses()
            if legacyCache == nil { URLCache.shared = URLCache(memoryCapacity: 0, diskCapacity: 0, diskPath: nil) }
        }
    }
}

extension URLSession {
    /// Stops whatever's running. Not `invalidateAndCancel()`: that would crash the app if a request
    /// was only just starting.
    func cancelAll() { getAllTasks { for task in $0 { task.cancel() } } }
}
