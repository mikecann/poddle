import Foundation

/// One stretch of listening as the player reports it: PoddlePlayback's `ListeningSegment`, mapped
/// by the app so PoddleKit doesn't depend on the audio engine. The player re-reports an open
/// session every 30 s with the same `id` and a later end, then once more with `isFinal`.
public struct ListeningCheckpoint: Sendable, Hashable {
    public var id: UUID
    public var episodeId: String
    /// Milliseconds since the epoch.
    public var wallStart: Millis
    public var wallEnd: Millis
    /// Content seconds.
    public var contentStart: Double
    public var contentEnd: Double
    public var rate: Double
    public var smartSpeed: Bool
    public var smartRemovedContent: Double
    public var voiceBoost: Bool
    public var route: String?
    public var isFinal: Bool

    public init(
        id: UUID, episodeId: String, wallStart: Millis, wallEnd: Millis, contentStart: Double, contentEnd: Double,
        rate: Double, smartSpeed: Bool, smartRemovedContent: Double, voiceBoost: Bool, route: String?, isFinal: Bool
    ) {
        self.id = id; self.episodeId = episodeId; self.wallStart = wallStart; self.wallEnd = wallEnd
        self.contentStart = contentStart; self.contentEnd = contentEnd; self.rate = rate; self.smartSpeed = smartSpeed
        self.smartRemovedContent = smartRemovedContent; self.voiceBoost = voiceBoost; self.route = route
        self.isFinal = isFinal
    }
}

/// Sends listening sessions to the backend (`sessions:record`). Each checkpoint replaces the
/// pending copy of its session, so a backlog never sends stale ends, and anything that fails to
/// send stays pending (on disk, if `persistURL` is set) until a later flush gets through.
@MainActor
public final class SessionForwarder {
    public private(set) var pending: [String: SessionInput] = [:]
    public private(set) var lastError: String?
    /// Sessions in the file this build can't read (another build's format), written back as they
    /// were so a later build can still send them.
    private var unreadable: [String: JSONValue] = [:]

    private let dataSource: any PoddleDataSource
    private let deviceId: String
    private let timeZone: TimeZone
    private var persistURL: URL?
    private var ownerUserId: String?
    private var retirementURL: URL?
    private struct Spool {
        var pending: [String: SessionInput] = [:]
        var unreadable: [String: JSONValue] = [:]
        var isEmpty: Bool { pending.isEmpty && unreadable.isEmpty }
    }
    private var heldSpools: [URL: Spool] = [:]
    private let retryAfter: Duration
    private var sending: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var generation = 0
    private var discardBefore: Millis = -.infinity

    public init(
        dataSource: any PoddleDataSource, deviceId: String, timeZone: TimeZone = .current,
        persistURL: URL? = nil, retryAfter: Duration = .seconds(30), ownerUserId: String? = nil, retirementURL: URL? = nil
    ) {
        self.dataSource = dataSource
        self.deviceId = deviceId
        self.timeZone = timeZone
        self.persistURL = persistURL
        self.ownerUserId = ownerUserId
        self.retirementURL = retirementURL
        self.retryAfter = retryAfter
        if let persistURL {
            let spool = Self.readSpool(persistURL)
            pending = spool.pending
            unreadable = spool.unreadable
        }
    }

    /// One session at a time, so one this build can't read doesn't cost the rest of the listening.
    private static func readSpool(_ url: URL) -> Spool {
        var spool = Spool()
        guard let data = try? Data(contentsOf: url) else { return spool }
        // A map of sessions (not another build's wrapper), read one at a time.
        if let saved = try? JSONDecoder().decode([String: JSONValue].self, from: data),
           saved.isEmpty || saved.values.contains(where: { $0["sessionId"]?.string != nil }) {
            for (id, raw) in saved {
                if let s = try? JSONDecoder().decode(SessionInput.self, from: Data(raw.jsonString.utf8)) { spool.pending[id] = s } else { spool.unreadable[id] = raw }
            }
        } else {
            let aside = url.deletingLastPathComponent().appending(path: "\(asidePrefix(url))\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.moveItem(at: url, to: aside)
        }
        return spool
    }

    private nonisolated static func asidePrefix(_ url: URL) -> String { url.deletingPathExtension().lastPathComponent + ".unreadable-" }

    /// The files `readSpool` moved aside. They're still one person's listening, so they go
    /// wherever that person's spool goes.
    nonisolated static func movedAside(from url: URL) throws -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(at: url.deletingLastPathComponent(), includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(asidePrefix(url)) }
        } catch where isMissingFile(error) { return [] }
    }

    /// The `SessionInput` for a checkpoint. `utcOffsetMinutes` is taken at the session's start.
    public func input(for c: ListeningCheckpoint) -> SessionInput {
        let start = Date(timeIntervalSince1970: c.wallStart / 1000)
        return SessionInput(
            sessionId: c.id.uuidString.lowercased(), episodeId: c.episodeId, deviceId: deviceId,
            startedAt: c.wallStart, endedAt: max(c.wallStart, c.wallEnd),
            contentStart: c.contentStart, contentEnd: max(c.contentStart, c.contentEnd),
            rate: c.rate, smartSpeed: c.smartSpeed, smartRemovedContent: max(0, c.smartRemovedContent),
            voiceBoost: c.voiceBoost, route: c.route, utcOffsetMinutes: timeZone.secondsFromGMT(for: start) / 60
        )
    }

    /// Queues a checkpoint and sends it straight away.
    public func record(_ checkpoint: ListeningCheckpoint) {
        guard retirementURL.map({ FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }) != true else { return }
        guard checkpoint.wallStart >= discardBefore else { return }
        let s = input(for: checkpoint)
        // Nothing heard: a tap on play then pause.
        guard s.endedAt - s.startedAt >= 1000 || s.contentEnd - s.contentStart >= 1 else { return }
        if let old = pending[s.sessionId], old.endedAt > s.endedAt { return }
        pending[s.sessionId] = s
        save()
        Task { await flush() }
    }

    /// Sends everything pending. Returns once it's sent (or failed), waiting for any send in flight.
    public func flush() async {
        while let inFlight = sending { await inFlight.value }
        guard !pending.isEmpty else { return }
        let batch = pending
        let source = dataSource
        let gen = generation
        let owner = ownerUserId
        let task = Task { [weak self] in
            // Cleared before the task finishes, so waiters never see a finished send as in flight.
            defer { if self?.generation == gen { self?.sending = nil } }
            do {
                let reports = batch.values.sorted { $0.startedAt < $1.startedAt }
                if let live = source as? LiveStore, let owner {
                    try await live.recordSessions(reports, forAccount: owner)
                } else {
                    try await source.recordSessions(reports)
                }
                guard let self, self.generation == gen else { return }
                // Keep anything that got a newer copy while this was in flight.
                for (id, sent) in batch where self.pending[id] == sent { self.pending[id] = nil }
                self.lastError = nil
                self.save()
            } catch {
                guard self?.generation == gen else { return }
                self?.lastError = error.localizedDescription
                self?.scheduleRetry()
            }
        }
        sending = task
        await task.value
    }

    /// The server retired this account. No saved listening report may outlive its local wipe.
    public func discardAll() throws {
        generation += 1
        discardBefore = Date().timeIntervalSince1970 * 1000
        sending?.cancel()
        retry?.cancel()
        sending = nil
        retry = nil
        pending = [:]
        unreadable = [:]
        lastError = nil
        if let persistURL { try eraseSpool(at: persistURL) }
    }

    private func eraseSpool(at url: URL) throws {
        heldSpools[url] = nil
        for file in try [url] + Self.movedAside(from: url) where FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) {
            try FileManager.default.removeItem(at: file)
        }
    }

    /// Moves the forwarder to a separate spool before the next person's playback starts.
    public func switchOwner(userId: String?, persistURL: URL?, retirementURL: URL? = nil) {
        // Only what couldn't be saved is held: the file may gain adopted reports before this person's back.
        let saved = save()
        if let previous = self.persistURL { heldSpools[previous] = saved ? nil : Spool(pending: pending, unreadable: unreadable) }
        generation += 1
        discardBefore = Date().timeIntervalSince1970 * 1000
        sending?.cancel(); retry?.cancel()
        sending = nil; retry = nil
        self.persistURL = persistURL
        self.ownerUserId = userId
        self.retirementURL = retirementURL
        // The held copy first: the file is older, as the last save failed.
        var spool = persistURL.flatMap { heldSpools[$0] } ?? Spool()
        if spool.isEmpty, let persistURL { spool = Self.readSpool(persistURL) }
        pending = spool.pending
        unreadable = spool.unreadable
        lastError = nil
    }

    /// A late receipt for A must not discard B's pending reports or cancel B's in-flight send.
    public func eraseOwnerSpool(at url: URL) throws {
        if persistURL == url { try discardAll(); return }
        try eraseSpool(at: url)
    }

    private func scheduleRetry() {
        guard retry == nil else { return }
        let delay = retryAfter
        let gen = generation
        retry = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, self?.generation == gen else { return }
            self?.retry = nil
            await self?.flush()
        }
    }

    @discardableResult
    private func save() -> Bool {
        guard let persistURL else { return true }
        if pending.isEmpty && unreadable.isEmpty {
            try? FileManager.default.removeItem(at: persistURL)
            return true
        }
        var all = unreadable
        for (id, s) in pending { if let raw = try? JSONValue.decode(JSONEncoder().encode(s)) { all[id] = raw } }
        do { try LiveDisk.writeOwnedData(JSONEncoder().encode(all), to: persistURL, retirementURL: retirementURL); return true }
        catch { lastError = "Couldn't save listening reports: \(error.localizedDescription)"; return false }
    }
}
