import Foundation

/// One backend call an outbox entry still has to make. It's sent as whoever the outbox belongs to
/// (each signed-in person has their own).
public struct OutboxCall: Codable, Sendable, Hashable {
    public var name: String
    public var args: [String: JSONValue]
    /// Fill this arg with the previous call's result (the new podcast ID for `setPrivate`).
    public var resultArg: String?

    public init(_ name: String, _ args: [String: JSONValue], resultArg: String? = nil) {
        self.name = name; self.args = args; self.resultArg = resultArg
    }
}

/// A user action waiting for the server. `at` is when the user did it and is never re-stamped,
/// so replays stay last-writer-wins correct.
public struct OutboxEntry: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var mutation: Mutation
    public var at: Millis
    public var calls: [OutboxCall]
    /// How many of `calls` the server has accepted.
    public var done: Int = 0
    public var lastResult: JSONValue?
    public var attempts: Int = 0
    public var error: String?

    public init(id: UUID = UUID(), mutation: Mutation, at: Millis, calls: [OutboxCall]) {
        self.id = id; self.mutation = mutation; self.at = at; self.calls = calls
    }
}

/// Everything LiveStore keeps on disk for one person on one deployment: the last synced state (so the app opens
/// instantly and works offline), the `sync:changes` cursors and the last stats it saw.
public struct LiveCache: Codable, Sendable, Hashable {
    public var snapshot = LibrarySnapshot()
    /// `since` per synced table.
    public var since: [String: Millis] = [:]
    /// Device time of the last finished catch-up.
    public var syncedAt: Millis?
    public var stats: [String: StatsSummary] = [:]
    public var years: [Int] = []
    public var yearInReview: [String: YearInReview] = [:]

    public init() {}
}

/// The outbox file: queued actions in order, plus ones the server rejected outright. Rejected
/// ones are kept (never silently dropped) until they're retried or discarded.
public struct OutboxFile: Codable, Sendable, Hashable {
    public var pending: [OutboxEntry] = []
    public var failed: [OutboxEntry] = []
    /// Entries this build can't read (written by another build, newer or older), kept as they were
    /// so no save drops them. A build that can read them puts them back in the queue.
    public var unreadable: [JSONValue]?
    public init(pending: [OutboxEntry] = [], failed: [OutboxEntry] = []) { self.pending = pending; self.failed = failed }

    /// One entry at a time, so one this build can't read doesn't cost every other queued action.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Every build writes `pending`: an object without it is a shape this build doesn't know, so
        // it's moved aside rather than read as empty and saved over.
        guard c.contains(.pending) else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Not an outbox this build can read"))
        }
        var unread: [JSONValue] = []
        func entries(_ key: CodingKeys) throws -> [OutboxEntry] {
            try (c.decodeIfPresent([Lenient].self, forKey: key) ?? []).compactMap { slot in
                if let raw = slot.raw { unread.append(raw) }
                return slot.entry
            }
        }
        pending = try entries(.pending)
        failed = try entries(.failed)
        var back: [OutboxEntry] = []
        for slot in try c.decodeIfPresent([Lenient].self, forKey: .unreadable) ?? [] {
            if let raw = slot.raw { unread.append(raw) } else if let e = slot.entry { back.append(e) }
        }
        pending += back
        unreadable = unread.isEmpty ? nil : unread
    }

    private struct Lenient: Decodable {
        var entry: OutboxEntry?
        var raw: JSONValue?
        init(from decoder: any Decoder) throws {
            if let e = try? OutboxEntry(from: decoder) { entry = e } else { raw = try JSONValue(from: decoder) }
        }
    }
}

/// JSON files under Application Support/Poddle/<deployment>/<user id>/, so nobody signed in on
/// the same device ever sees another person's cache or queued actions.
public struct LiveDisk: Sendable {
    public let directory: URL
    private let retirementURL: URL?
    private static let deletionLock = NSLock()

    public init(directory: URL, retirementURL: URL? = nil) { self.directory = directory; self.retirementURL = retirementURL }

    /// The folder for one person on a deployment, e.g. `…/Poddle/striped-turtle-260/<user id>`.
    public static func forUser(_ userId: String, deployment url: URL) -> LiveDisk {
        LiveDisk(directory: deploymentFolder(url).appending(path: userId, directoryHint: .isDirectory),
                 retirementURL: deploymentFolder(url).appending(path: ".retired/\(userId)"))
    }

    static func deploymentFolder(_ url: URL) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let name = url.host()?.split(separator: ".").first.map(String.init) ?? "default"
        return base.appending(path: "Poddle", directoryHint: .isDirectory).appending(path: name, directoryHint: .isDirectory)
    }

    /// Before accounts these files sat at the deployment root. Bind them to their original
    /// saved session before any move, including a move that fails and resumes after sign-out.
    public static func adoptPreAccountFiles(deployment url: URL, into disk: LiveDisk,
        ownership: LegacyFileOwnership = .shared, legacyDirectory: URL? = nil) throws {
        let old = legacyDirectory ?? deploymentFolder(url)
        var hasFiles = false
        for name in ["cache.json", "outbox.json"] {
            do { _ = try old.appending(path: name).resourceValues(forKeys: [.isRegularFileKey]); hasFiles = true }
            catch where isMissingFile(error) { continue }
        }
        guard hasFiles else { return }
        let owner = LocalAccountFiles(userId: disk.directory.lastPathComponent, deploymentURL: url).ownerKey
        guard try ownership.claim(owner) else { return }
        try disk.adoptPreAccountFiles(from: old)
    }

    /// The caller has already obtained durable original-owner proof for this source directory.
    /// Hold the same lock as deletion/writers so a migration cannot restore a retired account.
    func adoptPreAccountFiles(from old: URL) throws {
        try Self.deletionLock.withLock {
            guard !isRetired else { throw CocoaError(.fileWriteNoPermission) }
            let files = FileManager.default
            for name in ["cache.json", "outbox.json"] {
                let from = old.appending(path: name), to = directory.appending(path: name)
                let data: Data
                do { data = try Data(contentsOf: from) }
                catch where isMissingFile(error) { continue }
                let migrated: Data
                // One that can't be read at all doesn't hold up the rest. The cache is only a copy
                // of what the server has; queued actions are kept, as in `loadOutbox`.
                if name == "cache.json" {
                    guard let legacy = try? JSONDecoder().decode(LiveCache.self, from: data) else {
                        try files.removeItem(at: from)
                        continue
                    }
                    var selected = legacy
                    if files.fileExists(atPath: to.path(percentEncoded: false)) {
                        let current = try JSONDecoder().decode(LiveCache.self, from: Data(contentsOf: to))
                        // A fresh empty writer may have run after an earlier failed move. A
                        // later server snapshot remains authoritative when it already exists.
                        if current.syncedAt != nil || current.snapshot != LibrarySnapshot() { selected = current }
                    }
                    migrated = try JSONEncoder().encode(selected)
                } else {
                    guard let legacy = try? JSONDecoder().decode(OutboxFile.self, from: data) else {
                        try files.createDirectory(at: directory, withIntermediateDirectories: true)
                        try files.moveItem(at: from, to: directory.appending(path: "outbox-unreadable-\(UUID().uuidString).json"))
                        continue
                    }
                    let current = files.fileExists(atPath: to.path(percentEncoded: false)) ? try JSONDecoder().decode(OutboxFile.self, from: Data(contentsOf: to)) : OutboxFile()
                    migrated = try JSONEncoder().encode(Self.mergingLegacyOutbox(legacy, current: current))
                }
                try files.createDirectory(at: directory, withIntermediateDirectories: true)
                try migrated.write(to: to, options: .atomic)
                try files.removeItem(at: from)
            }
        }
    }

    private static func mergingLegacyOutbox(_ legacy: OutboxFile, current: OutboxFile) -> OutboxFile {
        var entries: [UUID: (entry: OutboxEntry, failed: Bool)] = [:]
        var order: [UUID] = []
        for (group, failed) in [(legacy.pending, false), (legacy.failed, true), (current.pending, false), (current.failed, true)] {
            for entry in group {
                if let previous = entries[entry.id], previous.entry.done > entry.done { continue }
                if entries[entry.id] == nil { order.append(entry.id) }
                entries[entry.id] = (entry, failed)
            }
        }
        func selected(failed: Bool) -> [OutboxEntry] {
            order.compactMap { entries[$0] }.filter { $0.failed == failed }.map(\.entry).enumerated()
                .sorted { $0.element.at == $1.element.at ? $0.offset < $1.offset : $0.element.at < $1.element.at }.map(\.element)
        }
        var merged = OutboxFile(pending: selected(failed: false), failed: selected(failed: true))
        var unreadable = legacy.unreadable ?? []
        for entry in current.unreadable ?? [] where !unreadable.contains(entry) { unreadable.append(entry) }
        merged.unreadable = unreadable.isEmpty ? nil : unreadable
        return merged
    }

    var cacheURL: URL { directory.appending(path: "cache.json") }
    var outboxURL: URL { directory.appending(path: "outbox.json") }

    public func loadCache() -> LiveCache? { load(LiveCache.self, from: cacheURL) }

    /// The queued actions. A file that's there but can't be read at all is moved aside first, so
    /// the next save doesn't write an empty outbox over someone's unsent changes.
    public func loadOutbox() -> OutboxFile {
        Self.deletionLock.withLock {
            guard !isRetired, let data = try? Data(contentsOf: outboxURL) else { return OutboxFile() }
            if let file = try? JSONDecoder().decode(OutboxFile.self, from: data) { return file }
            let aside = directory.appending(path: "outbox-unreadable-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.moveItem(at: outboxURL, to: aside)
            return OutboxFile()
        }
    }

    public func save(_ cache: LiveCache) throws { try write(cache, to: cacheURL) }
    public func save(_ outbox: OutboxFile) throws { try write(outbox, to: outboxURL) }

    private func load<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard !isRetired else { return nil }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        try Self.writeOwnedData(JSONEncoder().encode(value), to: url, retirementURL: retirementURL)
    }

    /// Other owned spools use the same lock as deletion, so a suspended writer cannot recreate
    /// a file after the durable retirement fence and directory erase commit.
    public static func writeOwnedData(_ data: Data, to url: URL, retirementURL: URL?) throws {
        try Self.deletionLock.withLock {
            guard retirementURL.map({ FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }) != true else { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic])
        }
    }

    private var isRetired: Bool { retirementURL.map { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) } ?? false }

    public func erase() { try? FileManager.default.removeItem(at: directory) }

    /// Deletion receipts must remain pending if a filesystem error leaves personal files behind.
    public func eraseForAccountDeletion() throws {
        try Self.deletionLock.withLock {
            // Once is enough, and a full disk may not have room for it again.
            if let retirementURL, !isRetired {
                try FileManager.default.createDirectory(at: retirementURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: retirementURL, options: .atomic)
            }
            if FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)) { try FileManager.default.removeItem(at: directory) }
        }
    }
}
