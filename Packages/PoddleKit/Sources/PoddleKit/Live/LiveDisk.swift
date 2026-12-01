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

    public init(directory: URL) { self.directory = directory }

    /// The folder for one person on a deployment, e.g. `…/Poddle/striped-turtle-260/<user id>`.
    public static func forUser(_ userId: String, deployment url: URL) -> LiveDisk {
        LiveDisk(directory: deploymentFolder(url).appending(path: userId, directoryHint: .isDirectory))
    }

    static func deploymentFolder(_ url: URL) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let name = url.host()?.split(separator: ".").first.map(String.init) ?? "default"
        return base.appending(path: "Poddle", directoryHint: .isDirectory).appending(path: name, directoryHint: .isDirectory)
    }

    /// Before accounts, the one cache and outbox sat straight in the deployment's folder. They're
    /// Mike's (the only person who used the app then), so the first person to sign in on this
    /// device after the update gets them, queued actions and all. Anyone later starts empty.
    public static func adoptPreAccountFiles(deployment url: URL, into disk: LiveDisk) {
        let old = deploymentFolder(url)
        let fm = FileManager.default
        for name in ["cache.json", "outbox.json"] {
            let from = old.appending(path: name)
            guard fm.fileExists(atPath: from.path()) else { continue }
            let to = disk.directory.appending(path: name)
            try? fm.createDirectory(at: disk.directory, withIntermediateDirectories: true)
            if fm.fileExists(atPath: to.path()) { try? fm.removeItem(at: from) } else { try? fm.moveItem(at: from, to: to) }
        }
    }

    var cacheURL: URL { directory.appending(path: "cache.json") }
    var outboxURL: URL { directory.appending(path: "outbox.json") }

    public func loadCache() -> LiveCache? { load(LiveCache.self, from: cacheURL) }

    /// The queued actions. A file that's there but can't be read at all is moved aside first, so
    /// the next save doesn't write an empty outbox over someone's unsent changes.
    public func loadOutbox() -> OutboxFile {
        guard let data = try? Data(contentsOf: outboxURL) else { return OutboxFile() }
        if let file = try? JSONDecoder().decode(OutboxFile.self, from: data) { return file }
        let aside = directory.appending(path: "outbox-unreadable-\(Int(Date().timeIntervalSince1970)).json")
        try? FileManager.default.moveItem(at: outboxURL, to: aside)
        return OutboxFile()
    }

    public func save(_ cache: LiveCache) throws { try write(cache, to: cacheURL) }
    public func save(_ outbox: OutboxFile) throws { try write(outbox, to: outboxURL) }

    private func load<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(value)
        try data.write(to: url, options: [.atomic])
    }

    public func erase() { try? FileManager.default.removeItem(at: directory) }
}
