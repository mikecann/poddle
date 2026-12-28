import Foundation
import Observation

/// The app's model. Holds the local copy of everything synced plus device-local state, answers
/// every query the screens make, and turns user actions into mutations: applied locally straight
/// away, then sent to the data source in order.
@MainActor
@Observable
public final class PoddleStore {
    public private(set) var snapshot: LibrarySnapshot {
        didSet { derived = Derived() }
    }
    /// Sample downloads for previews and screenshots. Real ones come from `downloader`.
    private var fakeDownloads: [String: Download]
    /// The background downloader. Nil in previews and tests, which fake downloads instead.
    public var downloader: DownloadManager?
    /// Every download. Maps all of them, so rows should use `download(for:)`.
    public var downloads: [String: Download] {
        let all = downloader?.downloads ?? fakeDownloads
        return pendingDownloadRemovals.isEmpty ? all : all.filter { !pendingDownloadRemovals.contains($0.key) }
    }
    /// Downloads the user removed while the Undo toast is up. They look gone, but the file is only
    /// deleted once the toast expires (`commitDownloadRemoval`).
    public internal(set) var pendingDownloadRemovals: Set<String> = []
    @ObservationIgnored var deferredDownloadRemovals: [String: DeferredDownloadRemoval] = [:]
    /// Live progress for fake downloads, like `DownloadManager.progress(for:)`.
    @ObservationIgnored private var fakeProgress: [String: DownloadProgress] = [:]
    public private(set) var chapterCache: [String: [Chapter]] = [:]

    public private(set) var stats: StatsSummary?
    /// Goes up whenever someone signs in or out (`resetForAccountChange`). Screens that load
    /// per-person data in a `.task` key it on this, so they load again for the new person
    /// instead of keeping the cleared value (Stats used to sit on "Counting up…" after signing in).
    public private(set) var accountGeneration = 0
    public private(set) var years: [Int] = []
    public private(set) var yearInReview: YearInReview?
    public private(set) var importProgress: ImportProgress?
    public private(set) var lastError: String?
    /// Mutations sent but not yet acknowledged.
    public private(set) var pending: [Mutation] = []
    /// Live backend health. Nil for the mock.
    public private(set) var connection: ConnectionStatus?
    /// Full show notes fetched on demand (the synced episodes only carry a summary).
    public private(set) var showNotes: [String: String] = [:]

    public let deviceId: String

    @ObservationIgnored public let dataSource: any PoddleDataSource
    @ObservationIgnored public var now: () -> Date = Date.init
    /// The player's own position for the episode it has loaded (nil for any other), set by the
    /// player. Undo's restore points read it, since the store's copy is only as new as the last save.
    @ObservationIgnored public var livePosition: (@MainActor (String) -> Double?)?
    private struct PendingMutation: Sendable {
        let mutation: Mutation; let generation: Int; let permit: LiveConnectionPermit?
        /// Signing out stops the player, which saves where it got to: still theirs once they've gone.
        var outlivesSignOut: Bool { if case .savePosition = mutation { permit?.userId != nil } else { false } }
    }
    /// The sign-in the snapshot belongs to. Nil for the mock.
    @ObservationIgnored private var permit: LiveConnectionPermit?
    @ObservationIgnored private var outbox: AsyncStream<PendingMutation>.Continuation?
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var importTask: Task<Void, Never>?
    @ObservationIgnored private var snapshotTask: Task<Void, Never>?
    @ObservationIgnored private var derived = Derived()

    /// Answers worked out from the snapshot, kept until it changes. Every tab stays alive, so each
    /// new snapshot makes all of them ask again; the Library tab used to sort every show and count
    /// every episode several times per change, even while hidden behind Up Next.
    private struct Derived {
        var byPodcast: [String: [Episode]]?
        var library: [Podcast]?
        var pastShows: [Podcast]?
        var latestPubDate: [String: Millis?] = [:]
        var unplayed: [String: Int] = [:]
    }

    public init(
        dataSource: any PoddleDataSource, seed: LibrarySnapshot = .init(), downloads: [String: Download] = [:],
        deviceId: String = "this-device", sync: Bool = true, initialError: String? = nil
    ) {
        self.dataSource = dataSource
        self.snapshot = seed
        self.fakeDownloads = downloads
        self.deviceId = deviceId
        self.lastError = initialError
        if sync { startSync() }
    }

    private func startSync() {
        let (stream, continuation) = AsyncStream.makeStream(of: PendingMutation.self)
        outbox = continuation
        let source = dataSource
        tasks.append(Task { [weak self] in
            for await entry in stream {
                guard let self, self.accountGeneration == entry.generation || entry.outlivesSignOut else { continue }
                do {
                    if let live = source as? LiveStore, let permit = entry.permit { try await live.send(entry.mutation, permit: permit) }
                    else { try await source.send(entry.mutation) }
                } catch { if self.accountGeneration == entry.generation { self.lastError = error.localizedDescription } }
                if self.accountGeneration == entry.generation, !self.pending.isEmpty { self.pending.removeFirst() }
            }
        })
        startSnapshots()
        tasks.append(Task { [weak self] in
            for await status in await source.connectionStatus() {
                guard let self else { return }
                if self.connection != status { self.connection = status }
            }
        })
    }

    private func startSnapshots() {
        snapshotTask?.cancel()
        let gen = accountGeneration
        let source = dataSource
        let permit = (source as? LiveStore)?.captureConnectionPermit()
        self.permit = permit
        snapshotTask = Task { [weak self] in
            for await remote in await source.snapshots() {
                guard !Task.isCancelled, let self, self.accountGeneration == gen else { return }
                if let live = source as? LiveStore, let permit, !live.connectionIsCurrent(permit) { continue }
                var next = remote
                for mutation in self.pending { next.apply(mutation, now: self.nowMillis) }
                if next != self.snapshot { self.snapshot = next }
            }
        }
    }

    /// Episodes grouped by show, rebuilt only when the snapshot changes (the live library has
    /// thousands of episodes, and the library grid asks per show).
    private var byPodcast: [String: [Episode]] {
        memo(\.byPodcast) { Dictionary(grouping: snapshot.episodes.values, by: \.podcastId) }
    }

    /// A cached answer. Reads `snapshot` either way, so a view that asks is still redrawn when it changes.
    private func memo<T>(_ key: WritableKeyPath<Derived, T?>, _ make: () -> T) -> T {
        _ = snapshot
        if let hit = derived[keyPath: key] { return hit }
        let value = make()
        derived[keyPath: key] = value
        return value
    }

    var nowMillis: Millis { now().timeIntervalSince1970 * 1000 }

    /// Applies a mutation locally and queues it for the backend.
    public func perform(_ m: Mutation) {
        snapshot.apply(m, now: nowMillis)
        guard let outbox else { return }
        pending.append(m)
        outbox.yield(PendingMutation(mutation: m, generation: accountGeneration, permit: permit))
    }

    // MARK: - Lookups

    public var global: GlobalSettings { snapshot.global }
    public func podcast(_ id: String) -> Podcast? { snapshot.podcasts[id] }
    public func episode(_ id: String) -> Episode? { snapshot.episodes[id] }
    public func resolved(_ podcastId: String) -> ResolvedSettings { snapshot.resolved(podcastId) }
    public func settings(for podcastId: String) -> PodcastSettings {
        snapshot.podcastSettings[podcastId] ?? PodcastSettings(podcastId: podcastId)
    }

    /// One episode's download, as rows show it.
    public func download(for episodeId: String) -> Download? {
        if pendingDownloadRemovals.contains(episodeId) { return nil }
        if let downloader { return downloader.download(for: episodeId) }
        return fakeDownloads[episodeId]
    }

    /// Live download progress. Only small leaf views should read it, so progress ticks don't
    /// rebuild rows and lists.
    public func downloadProgress(_ episodeId: String) -> DownloadProgress? {
        if let downloader { return downloader.progress(for: episodeId) }
        guard let d = fakeDownloads[episodeId] else { return nil }
        if let p = fakeProgress[episodeId] { return p }
        let p = DownloadProgress(fraction: d.progress)
        fakeProgress[episodeId] = p
        return p
    }

    public func item(_ episodeId: String) -> EpisodeItem? {
        item(episodeId, isQueued: snapshot.isQueued(episodeId))
    }

    /// `isQueued` passed in, because `snapshot.isQueued` scans the whole queue.
    private func item(_ episodeId: String, isQueued: Bool) -> EpisodeItem? {
        guard let ep = snapshot.episodes[episodeId], let pod = snapshot.podcasts[ep.podcastId] else { return nil }
        return EpisodeItem(
            episode: ep, podcast: pod, state: snapshot.state(episodeId), isQueued: isQueued,
            speed: snapshot.resolved(pod.id).speed, download: download(for: episodeId)
        )
    }

    private var queuedIds: Set<String> { Set(snapshot.queue.map(\.episodeId)) }

    /// Subscribed shows on the priority shortlist, in rank order (deduplicated).
    public var priorityShows: [Podcast] {
        var seen = Set<String>()
        return snapshot.global.priorityPodcastIds.compactMap { id in
            guard seen.insert(id).inserted, let pod = snapshot.podcasts[id], pod.subscribed else { return nil }
            return pod
        }
    }

    /// 1-based rank among subscribed priority shows, or nil if this show isn't prioritized.
    public func priorityRank(for podcastId: String) -> Int? {
        priorityShows.firstIndex { $0.id == podcastId }.map { $0 + 1 }
    }

    public var queueOrder: QueueOrder { snapshot.global.queueOrder }
    public var priorityQueueOrder: EpisodeOrder { snapshot.global.priorityQueueOrder }

    private var priorityRankIndex: [String: Int] {
        Dictionary(uniqueKeysWithValues: priorityShows.enumerated().map { ($0.element.id, $0.offset) })
    }

    private func sortQueueItems(_ raw: [QueueItem]) -> [EpisodeItem] {
        let mode = snapshot.global.queueOrder
        let pairs: [(QueueItem, EpisodeItem)] = raw.compactMap { q in
            item(q.episodeId, isQueued: true).map { (q, $0) }
        }
        guard mode != .manual, pairs.count > 1 else { return pairs.map(\.1) }
        let ranks = priorityRankIndex
        let priorityDir = snapshot.global.priorityQueueOrder
        let now = nowMillis
        return pairs.sorted { a, b in
            let ra = ranks[a.1.podcast.id] ?? .max
            let rb = ranks[b.1.podcast.id] ?? .max
            if ra != rb { return ra < rb }
            let da = a.1.episode.effectivePubDate(now: now, fallback: a.0.addedAt)
            let db = b.1.episode.effectivePubDate(now: now, fallback: b.0.addedAt)
            if da != db {
                let newestFirst = ra != .max ? (priorityDir == .newestFirst) : (mode == .newestFirst)
                return newestFirst ? da > db : da < db
            }
            return a.0.orderKey < b.0.orderKey
        }.map(\.1)
    }

    /// The whole queue in play order. In `newestFirst` / `oldestFirst` mode, only an episode
    /// explicitly pinned as playing (`pinned == true`) stays at index 0; everything else sorts
    /// by priority show rank and publication date.
    public var queue: [EpisodeItem] {
        guard snapshot.global.queueOrder != .manual else {
            return snapshot.queue.compactMap { item($0.episodeId, isQueued: true) }
        }
        if let pinnedIndex = snapshot.queue.firstIndex(where: \.pinned) {
            let head = item(snapshot.queue[pinnedIndex].episodeId, isQueued: true).map { [$0] } ?? []
            var rest = snapshot.queue
            rest.remove(at: pinnedIndex)
            return head + sortQueueItems(rest)
        }
        return sortQueueItems(snapshot.queue)
    }

    /// The Up Next list: the queue in play order minus whatever's loaded in the player.
    public func upNext(excluding current: String?) -> [EpisodeItem] {
        queue.filter { $0.id != current }
    }

    /// Wall-clock time to get through these at each show's own speed.
    public func wallTime(_ items: [EpisodeItem]) -> Double { items.reduce(0) { $0 + $1.wallRemaining } }

    /// New episodes waiting for a decision, newest first.
    public var inbox: [EpisodeItem] {
        let queued = queuedIds
        return snapshot.states.values
            .filter { $0.inboxAt != nil && !$0.archived && !$0.played && !queued.contains($0.episodeId) }
            .compactMap { item($0.episodeId, isQueued: false) }
            .filter { $0.podcast.subscribed }
            .sorted { $0.episode.pubDate > $1.episode.pubDate }
    }

    /// Subscribed shows, most recently updated first.
    public var library: [Podcast] {
        memo(\.library) {
            snapshot.podcasts.values.filter(\.subscribed)
                .sorted { (latestPubDate($0.id) ?? 0) > (latestPubDate($1.id) ?? 0) }
        }
    }

    /// Unsubscribed shows that still have history, so imported history isn't orphaned. The server
    /// says which (their episodes aren't synced, so an imported show's history isn't here), plus
    /// any just unsubscribed here with history on this device.
    public var pastShows: [Podcast] {
        memo(\.pastShows) {
            let byPodcast = byPodcast
            let fromServer = snapshot.pastShowIds ?? []
            return snapshot.podcasts.values.filter { p in
                !p.subscribed && (fromServer.contains(p.id)
                    || (byPodcast[p.id] ?? []).contains { snapshot.states[$0.id].map { $0.played || $0.position > 1 || $0.isStarred } ?? false })
            }.sorted { $0.title < $1.title }
        }
    }

    public func episodes(of podcastId: String, order: EpisodeOrder? = nil) -> [EpisodeItem] {
        let order = order ?? resolved(podcastId).episodeOrder.value
        let queued = queuedIds
        return (byPodcast[podcastId] ?? [])
            .sorted { order == .newestFirst ? $0.pubDate > $1.pubDate : $0.pubDate < $1.pubDate }
            .compactMap { item($0.id, isQueued: queued.contains($0.id)) }
    }

    public func latestPubDate(_ podcastId: String) -> Millis? {
        _ = snapshot
        if let hit = derived.latestPubDate[podcastId] { return hit }
        let latest = byPodcast[podcastId]?.map(\.pubDate).max()
        derived.latestPubDate[podcastId] = .some(latest)
        return latest
    }

    public func latestEpisode(of podcastId: String) -> EpisodeItem? {
        episodes(of: podcastId, order: .newestFirst).first
    }

    public func unplayedCount(_ podcastId: String) -> Int {
        _ = snapshot
        if let hit = derived.unplayed[podcastId] { return hit }
        let n = (byPodcast[podcastId] ?? []).count { !snapshot.state($0.id).played && !snapshot.state($0.id).archived }
        derived.unplayed[podcastId] = n
        return n
    }

    /// "3 a week", "Weekly", "Daily"… from the last 30 days of episodes.
    public func cadence(_ podcastId: String) -> String? {
        let month = nowMillis - 30 * 86_400_000
        let recent = (byPodcast[podcastId] ?? []).count { $0.pubDate >= month }
        switch recent {
        case 0: return nil
        case 1: return "Monthly"
        case 2...3: return "Every 2 weeks"
        case 4...6: return "Weekly"
        case 7...25: return "\(Int((Double(recent) / 30 * 7).rounded())) a week"
        default: return "Daily"
        }
    }

    public func isFollowing(feedURL: String) -> Bool {
        snapshot.podcasts.values.contains { $0.feedURL == feedURL && $0.subscribed }
    }

    public func podcastId(feedURL: String) -> String? {
        snapshot.podcasts.values.first { $0.feedURL == feedURL }?.id
    }

    // MARK: - Queue actions

    public func playNext(_ episodeId: String) { perform(.enqueue(episodeId: episodeId, position: .next)) }
    public func queueLast(_ episodeId: String) { perform(.enqueue(episodeId: episodeId, position: .last)) }
    public func moveToTop(_ episodeId: String) { perform(.enqueue(episodeId: episodeId, position: .top)) }
    public func promotePlayingHead(_ episodeId: String) { perform(.promotePlayingHead(episodeId: episodeId)) }
    public func moveToBottom(_ episodeId: String) { perform(.enqueue(episodeId: episodeId, position: .last)) }
    public func removeFromQueue(_ episodeId: String) { perform(.removeFromQueue(episodeId: episodeId)) }
    public func clearQueue(keeping: String?) { perform(.clearQueue(keeping: keeping)) }

    /// Moves within a displayed slice of the queue (Up Next hides the playing item, so `ids`
    /// may not start at the head).
    public func moveQueue(ids: [String], from source: IndexSet, to destination: Int) {
        var moved = ids
        moved.moveElements(fromOffsets: source, toOffset: destination)
        let full = snapshot.queue.map(\.episodeId)
        let firstShown = ids.first.flatMap { full.firstIndex(of: $0) } ?? 0
        let leadIn = firstShown > 0 ? full[firstShown - 1] : nil
        for id in source.map({ ids[$0] }) {
            guard let i = moved.firstIndex(of: id) else { continue }
            let after = i > 0 ? moved[i - 1] : leadIn
            let before = i + 1 < moved.count ? moved[i + 1] : nil
            perform(.moveQueueItem(episodeId: id, after: after, before: before))
        }
    }

    // MARK: - Episode actions

    public func archive(_ episodeId: String) { perform(.setArchived(episodeId: episodeId, true)) }
    public func unarchive(_ episodeId: String) { perform(.setArchived(episodeId: episodeId, false)) }
    public func markPlayed(_ episodeId: String) { perform(.setPlayed(episodeId: episodeId, true)) }
    public func markUnplayed(_ episodeId: String) { perform(.setPlayed(episodeId: episodeId, false)) }
    public func setStarred(_ episodeId: String, _ starred: Bool) { perform(.setStarred(episodeId: episodeId, starred)) }
    public func toggleStar(_ episodeId: String) { setStarred(episodeId, !snapshot.state(episodeId).isStarred) }
    public func markOlderPlayed(_ episodeId: String) { perform(.markOlderPlayed(episodeId: episodeId)) }
    public func archiveOlder(_ episodeId: String) { perform(.archiveOlder(episodeId: episodeId)) }
    public func markAllPlayed(_ podcastId: String) { perform(.markAllPlayed(podcastId: podcastId)) }

    public func savePosition(_ episodeId: String, _ position: Double) {
        perform(.savePosition(episodeId: episodeId, position: position, device: deviceId))
    }

    // MARK: - Library actions

    public func subscribe(_ result: SearchResult, isPrivate: Bool = false) {
        var request = SubscribeRequest(result)
        request.isPrivate = isPrivate
        perform(.subscribe(request))
    }
    public func subscribe(feedURL: String, isPrivate: Bool = false) {
        perform(.subscribe(SubscribeRequest(feedURL: feedURL, isPrivate: isPrivate)))
    }
    public func unsubscribe(_ podcastId: String) { perform(.unsubscribe(podcastId: podcastId)) }

    // MARK: - Settings actions

    public func defaultSpeedScope(for podcastId: String) -> SpeedScope {
        SpeedScope.defaultScope(podcastId: podcastId, override: snapshot.podcastSettings[podcastId])
    }

    public func setSpeed(_ value: Double, scope: SpeedScope) { perform(.setSpeed(value, scope: scope)) }

    /// Clears the show's own speed, or puts the global default back to 1.0×.
    public func resetSpeed(scope: SpeedScope) {
        switch scope {
        case .allPodcasts: perform(.setSpeed(GlobalSettings.defaults.speed, scope: .allPodcasts))
        case let .show(id): updateSettings(id) { $0.speed = nil }
        }
    }

    public func updateSettings(_ podcastId: String, _ change: (inout PodcastSettings) -> Void) {
        var s = settings(for: podcastId)
        change(&s)
        perform(.updatePodcastSettings(s))
    }

    public func updateGlobal(_ change: (inout GlobalSettings) -> Void) {
        var g = snapshot.global
        change(&g)
        perform(.updateGlobalSettings(g))
    }

    public func setQueueOrder(_ order: QueueOrder) {
        guard snapshot.global.queueOrder != order else { return }
        perform(.setQueueOrder(order))
    }

    public func setPriorityQueueOrder(_ order: EpisodeOrder) {
        guard snapshot.global.priorityQueueOrder != order else { return }
        perform(.setPriorityQueueOrder(order))
    }

    public func canPrioritizeShow(_ podcastId: String) -> Bool {
        snapshot.podcasts[podcastId]?.subscribed == true && !podcastId.hasPrefix("local-")
    }

    public func addPriorityShow(_ podcastId: String) {
        guard canPrioritizeShow(podcastId) else { return }
        guard !snapshot.global.priorityPodcastIds.contains(podcastId) else { return }
        perform(.addPriorityShow(podcastId: podcastId))
    }

    public func removePriorityShow(_ podcastId: String) {
        guard snapshot.global.priorityPodcastIds.contains(podcastId) else { return }
        perform(.removePriorityShow(podcastId: podcastId))
    }

    public func togglePriorityShow(_ podcastId: String) {
        if priorityRank(for: podcastId) != nil { removePriorityShow(podcastId) } else { addPriorityShow(podcastId) }
    }

    public func movePriorityShows(from source: IndexSet, to destination: Int) {
        var active = priorityShows.map(\.id)
        active.moveElements(fromOffsets: source, toOffset: destination)
        let activeSet = Set(active)
        let preserved = snapshot.global.priorityPodcastIds.filter { !activeSet.contains($0) }
        perform(.reorderPriorityShows(active + preserved))
    }

    public func movePriorityShow(_ podcastId: String, by delta: Int) {
        var active = priorityShows.map(\.id)
        guard let i = active.firstIndex(of: podcastId) else { return }
        let target = min(max(i + delta, 0), active.count - 1)
        guard target != i else { return }
        active.swapAt(i, target)
        let activeSet = Set(active)
        let preserved = snapshot.global.priorityPodcastIds.filter { !activeSet.contains($0) }
        perform(.reorderPriorityShows(active + preserved))
    }

    // MARK: - Downloads (device only)

    /// Download one episode. Over mobile data in Wi-Fi-only mode this returns `.needsMobilePrompt`
    /// and the UI asks (see `resolveMobilePrompt`).
    @discardableResult
    public func download(_ episodeId: String) -> DownloadManager.RequestResult {
        guard download(for: episodeId)?.state != .done else { return .alreadyDownloaded }
        // There's no list of downloads, so an episode from a show you don't follow would have
        // nowhere to be found again. It goes to the bottom of Up Next too (decisions.md, 27 Oct 2026).
        if let episode = episode(episodeId), snapshot.podcasts[episode.podcastId]?.subscribed != true, !queuedIds.contains(episodeId) {
            queueLast(episodeId)
        }
        if let downloader {
            guard let url = episode(episodeId).flatMap({ URL(string: $0.enclosureURL) }) else { return .started }
            return downloader.request(episodeId, url: url)
        }
        fakeDownloads[episodeId] = Download(episodeId: episodeId, state: .downloading, progress: 0)
        fakeProgress[episodeId] = DownloadProgress(fraction: 0)
        tasks.append(Task { [weak self] in
            for step in 1...10 {
                try? await Task.sleep(for: .milliseconds(120))
                guard let self, self.fakeDownloads[episodeId] != nil else { return }
                self.fakeProgress[episodeId]?.setFraction(Double(step) / 10)
            }
            self?.fakeDownloads[episodeId]?.progress = 1
            self?.fakeDownloads[episodeId]?.state = .done
        })
        return .started
    }

    public func resolveMobilePrompt(_ choice: MobilePromptChoice, episodeId: String) {
        guard let downloader, let url = episode(episodeId).flatMap({ URL(string: $0.enclosureURL) }) else { return }
        downloader.resolvePrompt(choice, episodeId: episodeId, url: url)
    }

    public func removeDownload(_ episodeId: String) {
        if let downloader { downloader.remove(episodeId) } else {
            fakeDownloads[episodeId] = nil
            fakeProgress[episodeId] = nil
        }
    }

    /// Auto-downloads and cleanup: the first Up Next items plus new episodes from priority shows,
    /// then deletes played files, extras beyond each show's "keep latest" and anything over the cap.
    /// Whether the person's settings are here yet (always, on sample data). Until they are,
    /// the defaults would auto-download for someone who's turned it off.
    public var settingsReady: Bool { dataSource is MockStore || snapshot.settingsSynced == true }

    public func runDownloadHousekeeping(playing: String?) {
        guard let downloader, settingsReady else { return }
        let g = global
        func candidate(_ id: String) -> DownloadPlanner.Candidate? {
            guard let ep = episode(id) else { return nil }
            let st = snapshot.state(id)
            return .init(episodeId: id, podcastId: ep.podcastId, pubDate: ep.pubDate, played: st.played,
                         archived: st.archived, hasEnclosure: !ep.enclosureURL.isEmpty && !ep.isGhost)
        }
        let headId = playing.flatMap { snapshot.isQueued($0) ? [$0] : nil } ?? []
        let queueIds = headId + upNext(excluding: playing).map(\.id)
        let subscribed = snapshot.episodes.values.filter { snapshot.podcasts[$0.podcastId]?.subscribed == true }
        let capBytes = Int64(g.storageCapGB * 1_073_741_824)

        let wanted = DownloadPlanner.autoDownloads(
            queue: queueIds.compactMap(candidate), episodes: subscribed.compactMap { candidate($0.id) },
            autoDownload: { self.resolved($0).autoDownload.value }, isPriority: { self.resolved($0).isPriority },
            keepLatest: { self.resolved($0).keepLatest.value.count }, now: nowMillis)
        downloader.setOrder(queueIds)
        let used = downloader.storageUsed
        for id in wanted where downloader.download(for: id) == nil && used < capBytes {
            guard let url = episode(id).flatMap({ URL(string: $0.enclosureURL) }) else { continue }
            downloader.request(id, url: url, auto: true)
        }

        let files = downloader.downloadedFiles.compactMap { f -> DownloadedFile? in
            guard let ep = episode(f.episodeId) else { return nil }
            let st = snapshot.state(f.episodeId)
            return DownloadedFile(episodeId: f.episodeId, podcastId: ep.podcastId, bytes: f.bytes, pubDate: ep.pubDate,
                                  playedAt: st.played ? (st.playedAt ?? st.updatedAt) : nil)
        }
        let doomed = DownloadPlanner.filesToDelete(
            files: files, queue: queueIds, playing: playing, keepLatest: { self.resolved($0).keepLatest.value.count },
            deletePlayedAfter: g.deletePlayed.interval, capBytes: capBytes, wanted: Set(wanted), now: nowMillis)
        for id in doomed { downloader.remove(id) }
    }

    // MARK: - Backend reads

    /// Keeps `stats` live for a year until the calling task (the Stats screen) is cancelled.
    public func loadStats(year: Int) async {
        let source = dataSource
        let gen = accountGeneration
        let permit = (source as? LiveStore)?.captureConnectionPermit()
        guard acceptsStats(generation: gen, permit: permit) else { return }
        if stats?.year != year { stats = nil }
        let yearsTask = Task { [weak self] in
            guard let years = try? await source.availableYears(), let self,
                  self.acceptsStats(generation: gen, permit: permit) else { return }
            if self.years != years { self.years = years }
        }
        defer { yearsTask.cancel() }
        await withTaskCancellationHandler {
            do {
                for try await s in await source.watchStats(year: year) {
                    guard acceptsStats(generation: gen, permit: permit) else { return }
                    if stats != s { stats = s }
                }
            } catch {
                guard acceptsStats(generation: gen, permit: permit) else { return }
                lastError = error.localizedDescription
            }
        } onCancel: { yearsTask.cancel() }
    }

    public func loadYearInReview(year: Int) async {
        let gen = accountGeneration
        let permit = (dataSource as? LiveStore)?.captureConnectionPermit()
        guard acceptsStats(generation: gen, permit: permit) else { return }
        do {
            for try await r in await dataSource.watchYearInReview(year: year) {
                guard acceptsStats(generation: gen, permit: permit) else { return }
                if yearInReview != r { yearInReview = r }
            }
        } catch {
            guard acceptsStats(generation: gen, permit: permit) else { return }
            lastError = error.localizedDescription
        }
    }

    private func acceptsStats(generation: Int, permit: LiveConnectionPermit?) -> Bool {
        guard !Task.isCancelled, generation == accountGeneration else { return false }
        if let live = dataSource as? LiveStore, let permit { return live.connectionIsCurrent(permit) }
        return true
    }

    /// Pull-to-refresh and app foreground: re-check feeds (one show or all) and catch up.
    public func refresh(podcastId: String? = nil) async {
        let gen = accountGeneration
        do { try await dataSource.refresh(podcastId: podcastId) } catch { if gen == accountGeneration { lastError = error.localizedDescription } }
    }

    /// Keeps a podcast page live while it's on screen.
    public func observePodcast(_ podcastId: String) async { await dataSource.observePodcast(podcastId) }

    /// A shared link's episode or show, fetched if it isn't in the store yet (it may not be in the
    /// library at all). False if it can't be found, e.g. a private feed's or a deleted one. Nil if
    /// whoever opened it has signed out since: it isn't the next person's to see.
    public func loadShared(_ target: ShareLinks.Target) async -> Bool? {
        let opener = permit?.userId
        let loaded = {
            switch target {
            case let .episode(id, _): self.item(id) != nil
            case let .show(id): self.podcast(id).map { !$0.feedURL.isEmpty } ?? false
            }
        }
        if loaded() { return true }
        let found = await dataSource.loadShared(target)
        // The snapshot arrives through the data source's stream a moment later.
        for _ in 0..<30 where found && !loaded() { try? await Task.sleep(for: .milliseconds(100)) }
        guard opener == nil || opener == permit?.userId else { return nil }
        return found && loaded()
    }

    public func loadShowNotes(_ episodeId: String) async {
        let gen = accountGeneration
        guard showNotes[episodeId] == nil, let html = await dataSource.showNotes(episodeId: episodeId), !html.isEmpty else { return }
        guard gen == accountGeneration else { return }
        showNotes[episodeId] = html
    }

    /// Shows, and episodes by name. The episode search failing never costs the show results.
    public func search(_ term: String) async throws -> SearchResponse {
        async let episodes = try? dataSource.searchEpisodes(term)
        var response = try await dataSource.search(term)
        response.episodes = await episodes ?? []
        return response
    }

    /// Discover's way to a show you don't follow, or one episode of it (decisions.md, 27 Oct 2026):
    /// the server fetches it without subscribing, then it's loaded like a shared link. Nil if it
    /// couldn't be loaded. An episode the feed doesn't have (Apple's index can be ahead or behind)
    /// falls back to its show.
    public func open(_ target: DiscoverTarget) async -> OpenedFeed? {
        if case let .show(result) = target, let id = podcastId(feedURL: result.feedURL) { return OpenedFeed(podcastId: id) }
        guard let opened = try? await dataSource.open(target) else { return nil }
        if let episodeId = opened.episodeId {
            guard let found = await loadShared(.episode(id: episodeId, startAt: nil)) else { return nil }
            if found { return opened }
        }
        return await loadShared(.show(id: opened.podcastId)) == true ? OpenedFeed(podcastId: opened.podcastId) : nil
    }
    public func resolve(url: String) async throws -> SearchResult? { try await dataSource.resolve(url: url) }

    public func forYou() async throws -> ForYou { try await dataSource.forYou() }
    public func setExaKey(_ key: String) async throws { try await dataSource.setExaKey(key) }
    public func removeExaKey() async throws { try await dataSource.removeExaKey() }

    public func chapters(for episodeId: String) async -> [Chapter] {
        let gen = accountGeneration
        if let cached = chapterCache[episodeId] { return cached }
        guard let ep = episode(episodeId) else { return [] }
        let chapters = await dataSource.chapters(for: ep)
        guard gen == accountGeneration, !Task.isCancelled else { return [] }
        // Only a real list is kept. Empty can mean the fetch failed (offline) or was cut off by
        // Now Playing's 2 s wait, so it's asked for again next time rather than kept all session.
        if !chapters.isEmpty { chapterCache[episodeId] = chapters }
        return chapters
    }

    public func cachedChapters(_ episodeId: String) -> [Chapter] { chapterCache[episodeId] ?? [] }

    // MARK: - Overcast import

    public func startImport(fileName: String, data: Data, assumedSpeed: Double) {
        importTask?.cancel()
        let gen = accountGeneration
        importProgress = ImportProgress(phase: .reading, fileName: fileName, importedAt: nowMillis)
        let source = dataSource
        let permit = (source as? LiveStore)?.captureConnectionPermit()
        importTask = Task { [weak self] in
            guard !Task.isCancelled, self?.accountGeneration == gen else { return }
            do {
                let stream: AsyncThrowingStream<ImportProgress, Error>
                if let live = source as? LiveStore, let permit { stream = await live.importOvercast(fileName: fileName, data: data, assumedSpeed: assumedSpeed, permit: permit) }
                else { stream = await source.importOvercast(fileName: fileName, data: data, assumedSpeed: assumedSpeed) }
                for try await progress in stream {
                    guard !Task.isCancelled, self?.accountGeneration == gen else { return }
                    self?.importProgress = progress
                }
            } catch {
                guard !Task.isCancelled, self?.accountGeneration == gen else { return }
                self?.importProgress?.phase = .failed
                self?.importProgress?.message = error.localizedDescription
            }
        }
    }

    public func resetImport() { importProgress = nil }

    /// Someone else signed in (or out): drop everything that was the last person's. The data
    /// source pushes the new person's snapshot straight after.
    public func resetForAccountChange(seed: LibrarySnapshot = .init()) {
        accountGeneration += 1
        pendingDownloadRemovals = []
        deferredDownloadRemovals = [:]
        chapterCache = [:]
        importTask?.cancel()
        importTask = nil
        pending = []
        snapshot = seed
        if outbox != nil { startSnapshots() }
        stats = nil
        years = []
        yearInReview = nil
        importProgress = nil
        lastError = nil
        showNotes = [:]
    }
}

extension Array {
    /// Same as SwiftUI's `move(fromOffsets:toOffset:)`, without needing SwiftUI.
    mutating func moveElements(fromOffsets source: IndexSet, toOffset destination: Int) {
        let items = source.map { self[$0] }
        let target = destination - source.count { $0 < destination }
        for i in source.sorted(by: >) { remove(at: i) }
        insert(contentsOf: items, at: target)
    }
}
