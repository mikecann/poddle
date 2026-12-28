import Foundation

/// The local half of account deletion. Written before asking the server, then confirmed before
/// removing the session. It stays outside the account's folder until every local file is gone.
public struct AccountCleanup: Codable, Sendable, Hashable {
    public enum Phase: String, Codable, Sendable { case requested, confirmed, erased }
    public var userId: String
    public var requestId: String?
    public var phase: Phase
    public var legacyOwner: Bool? = nil

    public init(userId: String, requestId: String?, phase: Phase) {
        self.userId = userId; self.requestId = requestId; self.phase = phase
    }
}

/// Independent of Application Support: a full/read-only cache volume must not lose a deletion
/// observed by a peer when its active session is removed from the Keychain.
public struct KeychainAccountCleanupStore: AccountCleanupStore {
    private let account: String
    private static let service = "com.mikecann.poddle.account-cleanup"
    public init(deployment: LiveConfig) { account = deployment.deploymentName }
    public func load() -> [AccountCleanup] {
        guard let data = Keychain.readData(service: Self.service, account: account) else { return [] }
        return (try? JSONDecoder().decode([AccountCleanup].self, from: data)) ?? []
    }
    public func save(_ entries: [AccountCleanup]) throws {
        try Keychain.writeDataChecked(service: Self.service, account: account, JSONEncoder().encode(entries))
    }
}

extension AccountCleanup {
    static func reconcile(_ primary: [AccountCleanup], _ fallback: [AccountCleanup]) -> [AccountCleanup] {
        var merged: [String: AccountCleanup] = [:]
        let order: [Phase: Int] = [.requested: 0, .confirmed: 1, .erased: 2]
        for entry in primary + fallback {
            guard let previous = merged[entry.userId] else { merged[entry.userId] = entry; continue }
            var next = order[entry.phase, default: 0] > order[previous.phase, default: 0] ? entry : previous
            if next.phase != .erased { next.requestId = next.requestId ?? previous.requestId ?? entry.requestId }
            if next.phase != .erased, previous.legacyOwner == true || entry.legacyOwner == true { next.legacyOwner = true }
            merged[entry.userId] = next
        }
        return merged.values.sorted { $0.userId < $1.userId }
    }
}

public protocol AccountCleanupStore: Sendable {
    func load() -> [AccountCleanup]
    func save(_ entries: [AccountCleanup]) throws
}

public struct FileAccountCleanupStore: AccountCleanupStore {
    public let url: URL
    public init(deployment: LiveConfig) {
        url = LiveDisk.deploymentFolder(deployment.deploymentURL).appending(path: "account-cleanup.json")
    }
    public init(url: URL) { self.url = url }
    public func load() -> [AccountCleanup] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([AccountCleanup].self, from: data)) ?? []
    }
    public func save(_ entries: [AccountCleanup]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(entries).write(to: url, options: .atomic)
    }
}

public final class MemoryAccountCleanupStore: AccountCleanupStore, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [AccountCleanup]
    public init(_ entries: [AccountCleanup] = []) { self.entries = entries }
    public func load() -> [AccountCleanup] { lock.withLock { entries } }
    public func save(_ entries: [AccountCleanup]) { lock.withLock { self.entries = entries } }
}
