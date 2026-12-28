import Foundation
import Observation

/// One episode's download. Device-local, kept in `downloads.json` next to the files.
public struct DownloadRecord: Codable, Sendable, Hashable {
    /// `queued` waits for one of the `DownloadManager.maxConcurrent` slots.
    public enum State: String, Codable, Sendable { case queued, downloading, pausedForWifi, done, failed }

    public var episodeId: String
    public var remoteURL: String
    /// A background task must carry this persisted token before its callbacks may write files.
    public var transferId: String?
    public var state: State
    public var bytesWritten: Int64 = 0
    public var bytesExpected: Int64 = 0
    /// Relative to the downloads folder (the app container's path changes between installs).
    public var fileName: String?
    /// Whether the request (or the one inside its resume data) may use mobile data.
    public var taskAllowsMobile: Bool
    /// "Download now on mobile": this one may use mobile whatever the allowance says.
    public var oneOffMobile: Bool
    public var isAuto: Bool
    public var completedAt: Date?
    /// Integrated loudness in LUFS, measured once after download for Voice Boost.
    public var loudness: Double?
    public var error: String?
    /// Breaks ties when picking what to start next.
    public var requestedAt: Date?

    public var progress: Double {
        if state == .done { return 1 }
        return bytesExpected > 0 ? min(1, Double(bytesWritten) / Double(bytesExpected)) : 0
    }
}

extension DownloadRecord {
    /// Fields a build added later read as their defaults, so an older index still loads.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        episodeId = try c.decode(String.self, forKey: .episodeId)
        remoteURL = try c.decode(String.self, forKey: .remoteURL)
        transferId = try c.decodeIfPresent(String.self, forKey: .transferId)
        bytesWritten = try c.decodeIfPresent(Int64.self, forKey: .bytesWritten) ?? 0
        bytesExpected = try c.decodeIfPresent(Int64.self, forKey: .bytesExpected) ?? 0
        fileName = try c.decodeIfPresent(String.self, forKey: .fileName)
        // A state from another build: a file that's there counts as downloaded (a missing one is
        // dropped at load), anything else as failed, so it can be tried again.
        state = (try? c.decode(State.self, forKey: .state)) ?? (fileName != nil ? .done : .failed)
        taskAllowsMobile = try c.decodeIfPresent(Bool.self, forKey: .taskAllowsMobile) ?? false
        oneOffMobile = try c.decodeIfPresent(Bool.self, forKey: .oneOffMobile) ?? false
        isAuto = try c.decodeIfPresent(Bool.self, forKey: .isAuto) ?? false
        completedAt = try c.decodeIfPresent(Date.self, forKey: .completedAt)
        loudness = try c.decodeIfPresent(Double.self, forKey: .loudness)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        requestedAt = try c.decodeIfPresent(Date.self, forKey: .requestedAt)
    }
}

/// Bytes for one download, observed only by the small views that draw progress. Kept out of
/// `DownloadManager.records` so progress ticks don't rebuild every list that shows episodes.
@MainActor
@Observable
public final class DownloadProgress {
    public private(set) var bytesWritten: Int64
    public private(set) var bytesExpected: Int64
    /// Set directly for fake downloads (previews), which have no byte counts.
    public private(set) var fraction: Double

    public init(bytesWritten: Int64 = 0, bytesExpected: Int64 = 0, fraction: Double? = nil) {
        self.bytesWritten = bytesWritten
        self.bytesExpected = bytesExpected
        self.fraction = fraction ?? Self.fraction(bytesWritten, bytesExpected)
    }

    func update(written: Int64, expected: Int64) {
        if bytesWritten != written { bytesWritten = written }
        if expected > 0, bytesExpected != expected { bytesExpected = expected }
        let f = Self.fraction(bytesWritten, bytesExpected)
        if fraction != f { fraction = f }
    }

    public func setFraction(_ value: Double) { if fraction != value { fraction = value } }

    private static func fraction(_ written: Int64, _ expected: Int64) -> Double {
        expected > 0 ? min(1, Double(written) / Double(expected)) : 0
    }
}

/// Downloads episodes with a background `URLSession`, so they carry on while the app is suspended
/// and are picked up again after a relaunch. Interrupted downloads resume from resume data.
/// Mobile data follows `DownloadPolicy`: `allowsExpensiveNetworkAccess` is set per request, and the
/// manager pauses or restarts tasks when the network, the mode or the allowance changes.
@MainActor
@Observable
public final class DownloadManager {
    public typealias TaskEnumerator = @Sendable (@escaping @Sendable ([URLSessionTask]) -> Void) -> Void

    public static let sessionIdentifier = "com.mikecann.poddle.downloads"
    /// More at once just splits the bandwidth, so the top of Up Next lands later. Only while the
    /// app's in the foreground (`setInForeground`).
    public static let maxConcurrent = 2

    /// Changes only on state transitions (queued, downloading, done, failed, waiting for Wi-Fi), so
    /// lists can read it freely. Live byte counts are in `progress(for:)`.
    public private(set) var records: [String: DownloadRecord] = [:]
    public private(set) var settings: DownloadSettings
    public private(set) var network: NetworkPath = .wifi
    public private(set) var directory: URL
    public private(set) var ownerKey: String

    /// A file landed: `(episodeId, fileURL)`. The app hands it to the player and measures loudness.
    @ObservationIgnored public var onFileReady: ((String, URL) -> Void)?
    /// From `application(_:handleEventsForBackgroundURLSession:completionHandler:)`.
    @ObservationIgnored public var backgroundCompletion: (() -> Void)?
    @ObservationIgnored public var now: () -> Date

    @ObservationIgnored private var session: URLSession!
    @ObservationIgnored private let taskEnumerator: TaskEnumerator?
    @ObservationIgnored private let delegate: SessionDelegate
    @ObservationIgnored private var tasks: [String: URLSessionDownloadTask] = [:]
    /// Tasks cancelled on purpose (paused, removed), whose cancellation error should be ignored.
    @ObservationIgnored private var cancelled = Set<Int>()
    /// Records in `downloads.json` this build can't read (another build's format), written back as
    /// they were. While there are any (or the file was moved aside), a system task or a finished
    /// file with no record may be one of them, so it's kept rather than cancelled or deleted.
    @ObservationIgnored private var unreadableRecords: [String: JSONValue] = [:]
    @ObservationIgnored private var loadDegraded = false
    @ObservationIgnored private let monitor: (any NetworkMonitoring)?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var expiryTimer: Task<Void, Never>?
    @ObservationIgnored private var lastProgressUpdate: [String: Date] = [:]
    @ObservationIgnored private var progressById: [String: DownloadProgress] = [:]
    /// Up Next positions, so queued downloads start in the order they'll be played.
    @ObservationIgnored private var order: [String: Int] = [:]
    /// False once the app leaves the foreground (`setInForeground`), which lifts the two-at-a-time cap.
    @ObservationIgnored private var inForeground = true
    @ObservationIgnored private var cleanupGeneration = 0
    private enum OwnerPhase { case ready, switching, suspended }
    @ObservationIgnored private var ownerPhase = OwnerPhase.ready
    @ObservationIgnored private var ownerSwitchVersion = 0
    @ObservationIgnored private var ownerIsCurrent: @Sendable () -> Bool

    public var hasActiveOwner: Bool { ownerPhase == .ready && ownerIsCurrent() && delegate.permitsFiles(in: directory) }

    private static let settingsKey = "PoddleDownloadSettings"

    public init(
        directory: URL? = nil, ownerKey: String? = nil,
        ownerIsCurrent: @escaping @Sendable () -> Bool = { true }, retirementURL: URL? = nil,
        configuration: URLSessionConfiguration? = nil,
        monitor: (any NetworkMonitoring)? = SystemNetworkMonitor(), defaults: UserDefaults = .standard,
        taskEnumerator: TaskEnumerator? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        let dir = directory ?? Self.defaultDirectory
        self.directory = dir
        let ownerKey = ownerKey ?? dir.standardizedFileURL.path()
        self.ownerKey = ownerKey
        self.ownerIsCurrent = ownerIsCurrent
        delegate = SessionDelegate(directory: dir, ownerKey: ownerKey, ownerIsCurrent: ownerIsCurrent, retirementURL: retirementURL)
        self.monitor = monitor
        self.defaults = defaults
        self.taskEnumerator = taskEnumerator
        self.now = now
        if let data = defaults.data(forKey: Self.settingsKey), let saved = try? JSONDecoder().decode(DownloadSettings.self, from: data) {
            settings = saved
        } else {
            settings = DownloadSettings()
        }
        Self.prepareDirectory(dir)
        loadRecords()

        let config = configuration ?? {
            let c = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
            c.sessionSendsLaunchEvents = true
            c.isDiscretionary = false
            return c
        }()
        delegate.send = { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        reattach()
        monitor?.start { [weak self] path in
            Task { @MainActor in self?.networkChanged(path) }
        }
        scheduleExpiry()
    }

    private static func prepareDirectory(_ directory: URL) {
        try? FileManager.default.createDirectory(at: directory.appending(path: ".resume"), withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var directory = directory
        try? directory.setResourceValues(values)
    }

    public static var defaultDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "Downloads", directoryHint: .isDirectory)
    }

    /// Stop the previous owner's background work before exposing another owner's files.
    /// Completed files and requested downloads stay in the previous owner's directory.
    public func switchOwner(to directory: URL, ownerKey: String,
                            ownerIsCurrent: @escaping @Sendable () -> Bool = { true }, retirementURL: URL? = nil) async {
        guard self.directory != directory || self.ownerKey != ownerKey || !hasActiveOwner else { return }
        let persistPrevious = ownerPhase == .ready
        ownerSwitchVersion += 1
        let version = ownerSwitchVersion
        ownerPhase = .switching
        cleanupGeneration += 1
        delegate.retire(tasks.values.map(\.taskIdentifier))
        for id in records.keys where records[id]?.state != .done {
            records[id]?.state = .queued
            records[id]?.transferId = nil
        }
        if persistPrevious { saveRecords(retiring: true) }
        // The records this build can't read are the previous owner's too: saved in their folder just
        // now, and never written into the next person's.
        records = [:]; unreadableRecords = [:]; progressById = [:]; lastProgressUpdate = [:]
        self.ownerIsCurrent = ownerIsCurrent
        let all = await allSystemTasks()
        for task in all { task.task.cancel() }
        guard version == ownerSwitchVersion else { return }
        tasks = [:]; cancelled = []; progressById = [:]; lastProgressUpdate = [:]; order = [:]
        records = [:]
        self.directory = directory
        self.ownerKey = ownerKey
        delegate.bindOwner(directory: directory, ownerKey: ownerKey, ownerIsCurrent: ownerIsCurrent, retirementURL: retirementURL)
        Self.prepareDirectory(directory)
        loadRecords()
        ownerPhase = .ready
        reattach()
    }

    /// Runs synchronously when Account retires a session, including background wakes without a
    /// SwiftUI scene. Preserve ordinary signed-out downloads, but revoke every active transfer.
    public func suspendOwner() {
        guard ownerPhase != .suspended else { return }
        let persist = ownerPhase == .ready
        ownerPhase = .suspended
        ownerSwitchVersion += 1
        cleanupGeneration += 1
        delegate.retire(tasks.values.map(\.taskIdentifier))
        for task in tasks.values { task.cancel() }
        tasks = [:]
        if persist {
            for id in records.keys where records[id]?.state != .done {
                records[id]?.state = .queued
                records[id]?.transferId = nil
            }
            saveRecords(retiring: true)
        }
        progressById = [:]; lastProgressUpdate = [:]
    }

    /// A delayed confirmation for A must not erase or stop the services currently owned by B.
    /// `otherFiles` are the account's other folders, which make room for its markers on a full disk.
    public func eraseOwner(directory: URL, ownerKey: String, retirementURL: URL? = nil, otherFiles: [URL] = []) async throws {
        if directory == self.directory && ownerKey == self.ownerKey {
            try await cancelAllForAccountDeletion(retirementURL: retirementURL)
            try eraseForAccountDeletion(retirementURL: retirementURL)
            return
        }
        let retiredOwner = SessionDelegate(directory: directory, ownerKey: ownerKey, retirementURL: retirementURL)
        try retiredOwner.eraseStoredFiles(otherFiles: otherFiles)
        let all = await allSystemTasks()
        for task in all {
            let identity = DownloadTaskIdentity(task.task.taskDescription)
            if identity == nil || identity?.ownerKey == ownerKey { task.task.cancel() }
        }
        try retiredOwner.eraseStoredFiles()
    }

    private func allSystemTasks() async -> [UncheckedTask] {
        await withCheckedContinuation { continuation in
            enumerateTasks { tasks in continuation.resume(returning: tasks.map(UncheckedTask.init)) }
        }
    }

    // MARK: Reading

    public var policy: DownloadPolicy { DownloadPolicy(settings: settings) }

    /// Every download, as rows show them. Maps all records, so prefer `download(for:)`.
    public var downloads: [String: Download] { records.mapValues { download($0) } }

    /// What an episode row shows. Its `progress` is as of the last state change; draw live
    /// progress from `progress(for:)`.
    public func download(for episodeId: String) -> Download? { records[episodeId].map(download) }

    private func download(_ r: DownloadRecord) -> Download {
        let state: Download.State = switch r.state {
        case .done: .done
        case .failed: .failed
        case .pausedForWifi: .waitingForWifi
        case .queued: network == .mobile && !policy.mayUseMobile(now: now(), oneOff: r.oneOffMobile) ? .waitingForWifi : .queued
        case .downloading: !r.taskAllowsMobile && network == .mobile && !r.oneOffMobile ? .waitingForWifi
            : r.bytesWritten > 0 ? .downloading : .queued
        }
        return Download(episodeId: r.episodeId, state: state, progress: r.progress,
                        bytes: Double(r.state == .done ? r.bytesWritten : r.bytesExpected))
    }

    /// Live bytes for one download. Observe it from a leaf view (a ring or a percentage), not a row.
    public func progress(for episodeId: String) -> DownloadProgress? {
        guard let r = records[episodeId] else { return nil }
        if let p = progressById[episodeId] { return p }
        let p = DownloadProgress(bytesWritten: r.bytesWritten, bytesExpected: r.bytesExpected, fraction: r.progress)
        progressById[episodeId] = p
        return p
    }

    /// Up Next order (episode ids). Queued downloads start in this order, after manual taps.
    public func setOrder(_ episodeIds: [String]) {
        order = Dictionary(episodeIds.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        startQueued()
    }

    public func localFile(for episodeId: String) -> URL? {
        guard hasActiveOwner, let r = records[episodeId], r.state == .done, let name = r.fileName else { return nil }
        let url = directory.appending(path: name)
        return FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) ? url : nil
    }

    public func loudness(for episodeId: String) -> Double? { records[episodeId]?.loudness }

    func taskIdentifier(for episodeId: String) -> Int? { tasks[episodeId]?.taskIdentifier }

    public var storageUsed: Int64 {
        records.values.filter { $0.state == .done }.reduce(0) { $0 + $1.bytesWritten }
    }

    public var downloadedFiles: [(episodeId: String, bytes: Int64)] {
        records.values.filter { $0.state == .done }.map { ($0.episodeId, $0.bytesWritten) }
    }

    /// Seconds left on "allow mobile downloads", for the chip.
    public var mobileAllowanceRemaining: TimeInterval? { policy.allowanceRemaining(now: now()) }

    // MARK: Requests

    public enum RequestResult: Sendable, Hashable {
        case started, alreadyDownloaded, needsMobilePrompt
    }

    /// Download one episode. A tap over mobile data in Wi-Fi-only mode returns `.needsMobilePrompt`
    /// (then call `resolvePrompt`). Auto-downloads never prompt; they wait for Wi-Fi.
    @discardableResult
    public func request(_ episodeId: String, url: URL, auto: Bool = false) -> RequestResult {
        if let r = records[episodeId] {
            if r.state == .done { return .alreadyDownloaded }
            if r.state != .failed { return .started }
        }
        let p = policy
        if auto {
            start(episodeId, url: url, allowsMobile: p.allowsMobileForAutoDownload(now: now()), oneOff: false, auto: true)
            return .started
        }
        switch p.decisionForTap(on: network, now: now()) {
        case .ask:
            return .needsMobilePrompt
        case let .start(allowsMobile):
            start(episodeId, url: url, allowsMobile: allowsMobile, oneOff: false, auto: false)
            return .started
        }
    }

    public func resolvePrompt(_ choice: MobilePromptChoice, episodeId: String, url: URL) {
        let outcome = policy.resolve(choice, now: now())
        updateSettings(outcome.settings)
        // It finished while the prompt was up (Wi-Fi came back): starting again would hide the file.
        guard records[episodeId]?.state != .done else { return }
        start(episodeId, url: url, allowsMobile: outcome.allowsMobile, oneOff: outcome.oneOff, auto: false)
    }

    /// Cancels a download and deletes its file.
    public func remove(_ episodeId: String) {
        if let task = tasks.removeValue(forKey: episodeId) {
            cancelled.insert(task.taskIdentifier)
            task.cancel()
        }
        if let name = records[episodeId]?.fileName { try? FileManager.default.removeItem(at: directory.appending(path: name)) }
        try? FileManager.default.removeItem(at: resumeURL(episodeId))
        records[episodeId] = nil
        unreadableRecords[episodeId] = nil
        progressById[episodeId] = nil
        lastProgressUpdate[episodeId] = nil
        saveRecords()
        startQueued()
    }

    /// Cancels every download and deletes every downloaded file (deleting the account).
    public func removeAll() {
        cleanupGeneration += 1
        delegate.retire(tasks.values.map(\.taskIdentifier))
        for (_, task) in tasks {
            cancelled.insert(task.taskIdentifier)
            task.cancel()
        }
        tasks = [:]
        for record in records.values {
            if let name = record.fileName { try? FileManager.default.removeItem(at: directory.appending(path: name)) }
        }
        // Everything in the folder, so files only an unreadable or moved-aside index knew go too. Not
        // the deletion marker: it's what refuses a late callback while the rest is wiped.
        for item in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            where item.lastPathComponent != SessionDelegate.deletedMarker {
            try? FileManager.default.removeItem(at: item)
        }
        unreadableRecords = [:]
        loadDegraded = false
        delegate.setIndexDegraded(false)
        try? FileManager.default.removeItem(at: directory.appending(path: ".resume"))
        try? FileManager.default.createDirectory(at: directory.appending(path: ".resume"), withIntermediateDirectories: true)
        records = [:]
        progressById = [:]
        lastProgressUpdate = [:]
        saveRecords(retiring: true)
    }

    /// Revoke file authorization before waiting for tasks the system kept across a relaunch.
    /// Account cleanup keeps its journal until this enumeration and cancellation have finished.
    public func cancelAllForAccountDeletion(retirementURL: URL? = nil) async throws {
        try delegate.retireDirectory(in: directory, retirementURL: retirementURL)
        removeAll()
        let all = await allSystemTasks()
        delegate.retire(all.map { $0.task.taskIdentifier })
        for task in all { task.task.cancel() }
    }

    /// Unlike ordinary cache maintenance, an account wipe must report a failed filesystem erase.
    public func eraseForAccountDeletion(retirementURL: URL? = nil) throws {
        removeAll()
        try delegate.eraseStoredFiles(in: directory, retirementURL: retirementURL)
    }

    public func setLoudness(_ lufs: Double, for episodeId: String) {
        guard hasActiveOwner, records[episodeId] != nil else { return }
        records[episodeId]?.loudness = lufs
        saveRecords()
    }

    /// A detached measurement belongs to the exact file and owner that started it.
    public func setLoudness(_ lufs: Double, for episodeId: String, ownerKey: String, fileURL: URL) {
        guard self.ownerKey == ownerKey, localFile(for: episodeId) == fileURL else { return }
        setLoudness(lufs, for: episodeId)
    }

    // MARK: Settings

    public func setMode(_ mode: DownloadNetworkMode) {
        var s = settings
        s.mode = mode
        if mode == .wifiAndMobile { s.mobileAllowedUntil = nil }
        updateSettings(s)
    }

    public func allowMobile(_ allowance: MobileAllowance) {
        var s = settings
        s.mobileAllowedUntil = allowance.expiry(from: now())
        updateSettings(s)
    }

    /// The chip's Stop button.
    public func stopMobileAllowance() {
        var s = settings
        s.mobileAllowedUntil = nil
        updateSettings(s)
    }

    private func updateSettings(_ s: DownloadSettings) {
        guard s != settings else { return }
        settings = s
        if let data = try? JSONEncoder().encode(s) { defaults.set(data, forKey: Self.settingsKey) }
        scheduleExpiry()
        reconcile()
    }

    private func scheduleExpiry() {
        expiryTimer?.cancel()
        guard let until = settings.mobileAllowedUntil, until > now() else { return }
        let delay = until.timeIntervalSince(now())
        expiryTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay + 0.5))
            guard !Task.isCancelled, let self else { return }
            // Expired: anything on mobile under the allowance pauses until Wi-Fi.
            self.settings.mobileAllowedUntil = nil
            if let data = try? JSONEncoder().encode(self.settings) { self.defaults.set(data, forKey: Self.settingsKey) }
            self.reconcile()
        }
    }

    /// The app is coming to the foreground or leaving it. iOS only treats downloads handed to a
    /// background session from the foreground as wanted now. Ones created later (when a slot frees
    /// up while suspended, or after a sync push) wait for the system's go-ahead, often until the
    /// phone's charging on Wi-Fi. So on the way out everything waiting is handed over at once,
    /// and the system downloads the lot while the app is gone. Back in the foreground, new ones
    /// wait for a slot again; whatever's already running carries on.
    public func setInForeground(_ foreground: Bool) {
        guard foreground != inForeground else { return }
        inForeground = foreground
        if !foreground { startQueued() }
    }

    /// Two at a time while someone's looking, so the top of Up Next lands first and progress
    /// events don't crowd scrolling. No cap while the app's away.
    private var slotLimit: Int { inForeground ? Self.maxConcurrent : .max }

    // MARK: Tasks

    private func start(_ episodeId: String, url: URL, allowsMobile: Bool, oneOff: Bool, auto: Bool) {
        guard hasActiveOwner else { return }
        if let task = tasks.removeValue(forKey: episodeId) {
            cancelled.insert(task.taskIdentifier)
            task.cancel()
        }
        let wasRunning = records[episodeId]?.state == .downloading
        unreadableRecords[episodeId] = nil
        var record = records[episodeId] ?? DownloadRecord(
            episodeId: episodeId, remoteURL: url.absoluteString, state: .queued,
            taskAllowsMobile: allowsMobile, oneOffMobile: oneOff, isAuto: auto)
        record.remoteURL = url.absoluteString
        record.oneOffMobile = oneOff
        record.isAuto = record.isAuto && auto
        record.error = nil
        record.requestedAt = record.requestedAt ?? now()
        if wasRunning || activeCount < slotLimit {
            records[episodeId] = record
            launch(episodeId, allowsMobile: allowsMobile, useResumeData: true)
        } else {
            record.state = .queued
            records[episodeId] = record
            saveRecords()
        }
    }

    private var activeCount: Int { records.values.count { $0.state == .downloading } }

    /// Fills free slots from the queued downloads: manual taps first, then Up Next order, then
    /// oldest request. Each gets whatever mobile data the policy allows when it starts.
    private func startQueued() {
        guard hasActiveOwner else { return }
        var free = slotLimit - activeCount
        guard free > 0 else { return }
        let waiting = records.values.filter { $0.state == .queued }.sorted { a, b in
            if a.isAuto != b.isAuto { return !a.isAuto }
            let oa = order[a.episodeId] ?? .max, ob = order[b.episodeId] ?? .max
            if oa != ob { return oa < ob }
            return (a.requestedAt ?? .distantPast, a.episodeId) < (b.requestedAt ?? .distantPast, b.episodeId)
        }
        let p = policy
        for r in waiting where free > 0 {
            launch(r.episodeId, allowsMobile: p.mayUseMobile(now: now(), oneOff: r.oneOffMobile), useResumeData: true)
            free -= 1
        }
    }

    /// Creates and starts the task, from resume data when there is some.
    private func launch(_ episodeId: String, allowsMobile: Bool, useResumeData: Bool) {
        guard hasActiveOwner, var record = records[episodeId], let url = URL(string: record.remoteURL) else { return }
        let task: URLSessionDownloadTask
        if useResumeData, Self.canResume(taskAllowsMobile: record.taskAllowsMobile, allowsMobile: allowsMobile),
           let data = try? Data(contentsOf: resumeURL(episodeId)) {
            task = session.downloadTask(withResumeData: data)
        } else {
            var request = URLRequest(url: url)
            request.allowsExpensiveNetworkAccess = allowsMobile
            request.allowsConstrainedNetworkAccess = allowsMobile
            task = session.downloadTask(with: request)
            record.taskAllowsMobile = allowsMobile
            record.bytesWritten = 0
            progressById[episodeId]?.update(written: 0, expected: record.bytesExpected)
        }
        try? FileManager.default.removeItem(at: resumeURL(episodeId))
        let transferId = UUID().uuidString
        task.taskDescription = DownloadTaskIdentity(episodeId: episodeId, transferId: transferId, ownerKey: ownerKey).description
        record.transferId = transferId
        tasks[episodeId] = task
        delegate.register(task.taskIdentifier)
        record.state = .downloading
        records[episodeId] = record
        if !saveRecords(starting: task) {
            task.cancel()
            tasks[episodeId] = nil
            records[episodeId]?.state = .failed
            records[episodeId]?.transferId = nil
            records[episodeId]?.error = "Couldn't save the download."
        }
    }

    /// A resumed request keeps the original's `allowsExpensiveNetworkAccess`, which can't be changed.
    /// So resume data is only used when that's no looser than what's allowed now. Otherwise the
    /// download starts over Wi-Fi-only: mobile isn't allowed, so it's on Wi-Fi (or waiting for it),
    /// and the bytes fetched again are free. Without this a download resumed on Wi-Fi could carry
    /// on over mobile data while the app is suspended.
    static func canResume(taskAllowsMobile: Bool, allowsMobile: Bool) -> Bool {
        allowsMobile || !taskAllowsMobile
    }

    /// Re-attaches tasks the system kept running while the app was gone, and restarts any it lost.
    private func reattach() {
        let gen = cleanupGeneration
        enumerateTasks { [weak self] all in
            let pairs = all.compactMap { task -> (DownloadTaskIdentity, UncheckedTask)? in
                guard let identity = DownloadTaskIdentity(task.taskDescription), task is URLSessionDownloadTask else {
                    // A task from an older app has no persisted authorization. Restart its record.
                    task.cancel()
                    return nil
                }
                return (identity, UncheckedTask(task: task))
            }
            Task { @MainActor in
                guard let self else { return }
                guard self.cleanupGeneration == gen, self.hasActiveOwner else {
                    let active = self.hasActiveOwner
                    for (identity, task) in pairs {
                        let belongsToOwner = identity.ownerKey == self.ownerKey
                        let outdated = self.records[identity.episodeId]?.transferId != identity.transferId
                        if active ? (!belongsToOwner || outdated) : belongsToOwner { task.task.cancel() }
                    }
                    return
                }
                for (identity, boxed) in pairs {
                    let id = identity.episodeId
                    if let request = boxed.task.originalRequest, let url = request.url {
                        self.adoptUnknownTransfer(identity, remoteURL: url.absoluteString, allowsMobile: request.allowsExpensiveNetworkAccess)
                    }
                    // Whatever state it's in: one that ended while the app was gone is still listed,
                    // and its file (or how far it got) arrives just after this.
                    if let download = boxed.task as? URLSessionDownloadTask, identity.ownerKey == self.ownerKey,
                       self.records[id]?.state == .downloading, self.records[id]?.transferId == identity.transferId {
                        self.tasks[id] = download
                        self.delegate.register(boxed.task.taskIdentifier)
                    } else {
                        // Deliberate, so its cancellation isn't taken as a failure of the record.
                        self.cancelled.insert(boxed.task.taskIdentifier)
                        boxed.task.cancel()
                    }
                }
                // Lost ones go back in line, so they don't push past the cap.
                for (id, r) in self.records where r.state == .downloading && self.tasks[id] == nil {
                    self.records[id]?.state = .queued
                }
                self.reconcile()
            }
        }
    }

    private func enumerateTasks(_ completion: @escaping @Sendable ([URLSessionTask]) -> Void) {
        if let taskEnumerator { taskEnumerator(completion) }
        else { session.getAllTasks(completionHandler: completion) }
    }

    private func networkChanged(_ path: NetworkPath) {
        guard path != network else { return }
        network = path
        reconcile()
    }

    /// Applies the mobile-data rules to every unfinished download, then fills free slots. Queued
    /// ones get the rules when they start.
    public func reconcile() {
        guard hasActiveOwner else { return }
        let p = policy
        for (id, r) in records where r.state == .downloading || r.state == .pausedForWifi {
            switch p.adjustment(taskAllowsMobile: r.taskAllowsMobile, oneOff: r.oneOffMobile,
                                isPausedForWifi: r.state == .pausedForWifi, network: network, now: now()) {
            case .none: break
            case .pauseUntilWifi: pause(id)
            case .restartAllowingMobile:
                // A Wi-Fi-only request can't be changed, so start a fresh one (it had made no progress on mobile).
                try? FileManager.default.removeItem(at: resumeURL(id))
                if let task = tasks.removeValue(forKey: id) {
                    cancelled.insert(task.taskIdentifier)
                    task.cancel()
                }
                launch(id, allowsMobile: true, useResumeData: false)
            case .restartWifiOnly:
                if let task = tasks.removeValue(forKey: id) {
                    cancelled.insert(task.taskIdentifier)
                    task.cancel()
                }
                launch(id, allowsMobile: false, useResumeData: false)
            case .resume:
                // Back in line; `startQueued` resumes it from its resume data when a slot is free.
                records[id]?.state = .queued
                saveRecords()
            }
        }
        startQueued()
    }

    private func pause(_ episodeId: String) {
        records[episodeId]?.state = .pausedForWifi
        saveRecords()
        defer { startQueued() }
        guard let task = tasks.removeValue(forKey: episodeId) else { return }
        cancelled.insert(task.taskIdentifier)
        let resume = resumeURL(episodeId)
        let delegate = delegate
        let transferId = records[episodeId]?.transferId
        let ownerKey = ownerKey
        task.cancel(byProducingResumeData: { data in
            if let data, let transferId { delegate.saveResume(data, at: resume, episodeId: episodeId, transferId: transferId, ownerKey: ownerKey) }
        })
    }

    // MARK: Delegate events

    func handle(_ event: SessionDelegate.Event) {
        switch event {
        case let .progress(id, _, written, expected, transferId, ownerKey):
            // Checked against the records in memory: it comes many times a second, and nothing's saved.
            guard hasActiveOwner, ownerKey == self.ownerKey, let r = records[id],
                  r.state == .downloading, r.transferId == transferId else { return }
            // Only the first bytes (queued -> downloading) and a new size change what rows show.
            if (r.bytesWritten == 0 && written > 0) || (expected > 0 && expected != r.bytesExpected) {
                records[id]?.bytesWritten = written
                if expected > 0 { records[id]?.bytesExpected = expected }
            }
            // Progress views only need a few updates a second.
            let t = now()
            if let last = lastProgressUpdate[id], t.timeIntervalSince(last) < 0.25, written < expected { return }
            lastProgressUpdate[id] = t
            progress(for: id)?.update(written: written, expected: expected)

        case let .finished(id, taskId, fileName, bytes, transferId, ownerKey, remoteURL):
            guard ownerKey == self.ownerKey else { return }
            let transfer = DownloadTaskIdentity(episodeId: id, transferId: transferId, ownerKey: ownerKey)
            if cancelled.remove(taskId) == nil { adoptUnknownTransfer(transfer, remoteURL: "", allowsMobile: false) }
            // Each transfer has a separate filename, so removing one cannot erase its replacement.
            guard acceptsEvent(id, transferId: transferId, ownerKey: ownerKey) || takeBack(transfer, remoteURL: remoteURL) else {
                delegate.removeUnownedFile(fileName, episodeId: id, in: directory)
                return
            }
            if tasks[id]?.taskIdentifier == taskId { tasks[id] = nil }
            guard var r = records[id] else {
                delegate.removeUnownedFile(fileName, episodeId: id, in: directory)
                return
            }
            r.state = .done
            r.fileName = fileName
            r.bytesWritten = bytes
            r.bytesExpected = bytes
            r.completedAt = now()
            records[id] = r
            progressById[id]?.update(written: bytes, expected: bytes)
            lastProgressUpdate[id] = nil
            guard commit(transfer) else {
                delegate.removeUnownedFile(fileName, episodeId: id, in: directory)
                records[id] = nil
                return
            }
            startQueued()
            onFileReady?(id, directory.appending(path: fileName))

        case let .failed(id, taskId, message, resumeData, transferId, ownerKey):
            guard ownerKey == self.ownerKey else { return }
            if cancelled.remove(taskId) != nil { return }
            guard let id, acceptsEvent(id, transferId: transferId, ownerKey: ownerKey) else { return }
            if tasks[id]?.taskIdentifier == taskId { tasks[id] = nil }
            let transfer = DownloadTaskIdentity(episodeId: id, transferId: transferId, ownerKey: ownerKey)
            if let resumeData {
                // Unsaved, on a full disk say, it starts again from nothing.
                delegate.saveResume(resumeData, at: resumeURL(id), episodeId: id, transferId: transferId, ownerKey: ownerKey)
                // Dropped connection: carry on from where it got to in a moment, once the network allows.
                records[id]?.state = .pausedForWifi
                guard commit(transfer) else { return }
                startQueued()
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(5))
                    self?.reconcile()
                }
                return
            }
            records[id]?.state = .failed
            records[id]?.error = message
            guard commit(transfer) else { return }
            startQueued()

        case .backgroundEventsFinished:
            backgroundCompletion?()
            backgroundCompletion = nil
        }
    }

    /// Saves how a transfer ended. If the disk is full the record stays right in memory, for the next
    /// save to write. False only when the transfer isn't this owner's any more.
    private func commit(_ transfer: DownloadTaskIdentity) -> Bool {
        saveRecords(requiring: transfer) || (hasActiveOwner && delegate.authorizes(transfer))
    }

    /// Only the transfer its record names, while it's still downloading. So a second task for a
    /// download that has already finished (a relaunch race) can't hide the file it finished with.
    private func acceptsEvent(_ id: String, transferId: String, ownerKey: String) -> Bool {
        guard hasActiveOwner, ownerKey == self.ownerKey, let record = records[id], record.state == .downloading else { return false }
        return record.transferId == transferId && delegate.authorizes(DownloadTaskIdentity(episodeId: id, transferId: transferId, ownerKey: ownerKey))
    }

    /// It finished just as the rules on mobile data paused it or started it over (the allowance ran
    /// out while the app was away, say). Its file is as good as the one that would replace it, so
    /// the record goes back to this transfer.
    private func takeBack(_ transfer: DownloadTaskIdentity, remoteURL: String?) -> Bool {
        let id = transfer.episodeId
        guard hasActiveOwner, let wanted = records[id], wanted.state != .done, wanted.remoteURL == remoteURL else { return false }
        records[id]?.state = .downloading
        records[id]?.transferId = transfer.transferId
        // On a full disk, what's saved may still be from before it was stopped.
        guard saveRecords() || delegate.authorizes(transfer) else {
            records[id] = wanted
            return false
        }
        if let replacement = tasks.removeValue(forKey: id) {
            cancelled.insert(replacement.taskIdentifier)
            replacement.cancel()
        }
        try? FileManager.default.removeItem(at: resumeURL(id))
        return true
    }

    /// This owner's transfer with no record, while the index is degraded: it may be one this build
    /// couldn't read, so it's taken on rather than cancelled, or its finished file deleted.
    private func adoptUnknownTransfer(_ identity: DownloadTaskIdentity, remoteURL: String, allowsMobile: Bool) {
        let id = identity.episodeId
        guard loadDegraded, hasActiveOwner, identity.ownerKey == ownerKey, records[id] == nil else { return }
        // An unreadable record that names another transfer has replaced this one.
        if let current = unreadableRecords[id]?["transferId"]?.string, current != identity.transferId { return }
        records[id] = DownloadRecord(
            episodeId: id, remoteURL: remoteURL, transferId: identity.transferId, state: .downloading,
            taskAllowsMobile: allowsMobile, oneOffMobile: false, isAuto: true, requestedAt: now())
        unreadableRecords[id] = nil
        saveRecords()
    }

    // MARK: Persistence

    private var recordsURL: URL { directory.appending(path: "downloads.json") }
    func resumeURL(_ id: String) -> URL { directory.appending(path: ".resume/\(SessionDelegate.safeName(id)).resume") }

    private func loadRecords() {
        unreadableRecords = [:]
        loadDegraded = false
        defer { delegate.setIndexDegraded(loadDegraded) }
        guard delegate.permitsFiles(in: directory), let data = try? Data(contentsOf: recordsURL) else { return }
        // One record at a time, so one this build can't read doesn't forget every download. A file
        // that isn't JSON at all is moved aside rather than saved over.
        guard let raw = try? JSONDecoder().decode([String: JSONValue].self, from: data) else {
            try? FileManager.default.moveItem(at: recordsURL, to: directory.appending(path: "downloads-unreadable-\(Int(Date().timeIntervalSince1970)).json"))
            loadDegraded = true
            return
        }
        // Not a map of records at all (another build's wrapper): moved aside, not written into.
        guard raw.isEmpty || raw.values.contains(where: { $0["episodeId"]?.string != nil }) else {
            try? FileManager.default.moveItem(at: recordsURL, to: directory.appending(path: "downloads-unreadable-\(Int(Date().timeIntervalSince1970)).json"))
            loadDegraded = true
            return
        }
        var saved: [String: DownloadRecord] = [:]
        for (id, value) in raw {
            if let r = try? JSONDecoder().decode(DownloadRecord.self, from: Data(value.jsonString.utf8)) { saved[id] = r } else { unreadableRecords[id] = value }
        }
        loadDegraded = !unreadableRecords.isEmpty
        // Drop finished downloads whose file has gone (deleted by the system or by hand).
        records = saved.filter { _, r in
            guard r.state == .done else { return true }
            guard let name = r.fileName else { return false }
            return FileManager.default.fileExists(atPath: directory.appending(path: name).path(percentEncoded: false))
        }
    }

    /// Writes on state changes only, with the latest byte counts (progress ticks don't save).
    @discardableResult
    private func saveRecords(requiring transfer: DownloadTaskIdentity? = nil, starting task: URLSessionTask? = nil,
                             retiring: Bool = false) -> Bool {
        var latest = records
        for (id, p) in progressById where latest[id]?.state != .done {
            latest[id]?.bytesWritten = p.bytesWritten
            if p.bytesExpected > 0 { latest[id]?.bytesExpected = p.bytesExpected }
        }
        var all = unreadableRecords
        for (id, r) in latest { if let value = try? JSONValue.decode(JSONEncoder().encode(r)) { all[id] = value } }
        guard let data = try? JSONEncoder().encode(all) else { return false }
        return delegate.saveRecords(data, in: directory, requiring: transfer, starting: task, retiring: retiring)
    }
}

private struct UncheckedTask: @unchecked Sendable { let task: URLSessionTask }

/// Opaque task ownership survives daemon delivery and process launches. An episode id alone
/// cannot authorize a callback: a later account may download the same shared episode.
struct DownloadTaskIdentity: Codable, Sendable {
    let episodeId: String
    let transferId: String
    let ownerKey: String

    init(episodeId: String, transferId: String, ownerKey: String) {
        self.episodeId = episodeId; self.transferId = transferId; self.ownerKey = ownerKey
    }
    init?(_ description: String?) {
        guard let data = description?.data(using: .utf8),
              let value = try? JSONDecoder().decode(Self.self, from: data),
              !value.episodeId.isEmpty, !value.transferId.isEmpty, !value.ownerKey.isEmpty else { return nil }
        self = value
    }
    var description: String { (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "" }
}

/// `URLSession`'s delegate. Runs on the session's queue; moves finished files synchronously
/// (the temporary file is gone once the callback returns) and forwards everything else.
final class SessionDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    enum Event: Sendable {
        case progress(String, taskId: Int, written: Int64, expected: Int64, transferId: String, ownerKey: String)
        case finished(String, taskId: Int, fileName: String, bytes: Int64, transferId: String, ownerKey: String, remoteURL: String? = nil)
        case failed(String?, taskId: Int, message: String, resumeData: Data?, transferId: String, ownerKey: String)
        case backgroundEventsFinished
    }

    let directory: URL
    private struct OwnerBinding {
        let key: String
        let directory: URL
        let isCurrent: @Sendable () -> Bool
        let retirementURL: URL?
    }
    private var owner: OwnerBinding
    var send: @Sendable (Event) -> Void = { _ in }
    // Old and newly constructed delegates can briefly coexist in one process. Serialize their
    // durable authorization check, file move, record writes and wipe against each other.
    private static let filesLock = NSLock()
    private var filesLock: NSLock { Self.filesLock }
    private var retired = Set<Int>()
    /// `downloads.json` has records this build can't read, or was moved aside (`setIndexDegraded`).
    private var indexIsDegraded = false
    /// In a retired account's folder, refusing late writes for good.
    static let deletedMarker = ".account-deleted"
    private let moveFile: @Sendable (URL, URL) throws -> Void
    private let writeMarker: @Sendable (URL) throws -> Void

    init(directory: URL, ownerKey: String? = nil, ownerIsCurrent: @escaping @Sendable () -> Bool = { true }, retirementURL: URL? = nil,
         moveFile: @escaping @Sendable (URL, URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: $1) },
         writeMarker: @escaping @Sendable (URL) throws -> Void = { try Data().write(to: $0, options: .atomic) }) {
        self.directory = directory
        owner = OwnerBinding(key: ownerKey ?? directory.standardizedFileURL.path(), directory: directory,
                             isCurrent: ownerIsCurrent, retirementURL: retirementURL)
        self.moveFile = moveFile
        self.writeMarker = writeMarker
    }

    func bindOwner(directory: URL, ownerKey: String, ownerIsCurrent: @escaping @Sendable () -> Bool, retirementURL: URL? = nil) {
        filesLock.withLock { owner = OwnerBinding(key: ownerKey, directory: directory, isCurrent: ownerIsCurrent, retirementURL: retirementURL) }
    }

    func retire(_ ids: [Int]) { filesLock.withLock { retired.formUnion(ids) } }
    func register(_ id: Int) { filesLock.withLock { _ = retired.remove(id) } }
    /// While it is, this owner's transfer with no readable record may be one of those, so its
    /// file is kept for the manager to decide (`adoptUnknownTransfer`).
    func setIndexDegraded(_ degraded: Bool) { filesLock.withLock { indexIsDegraded = degraded } }
    func permitsFiles(in directory: URL) -> Bool {
        filesLock.withLock { owner.directory == directory && !directoryIsRetired(directory) }
    }

    @discardableResult
    func saveRecords(_ data: Data, in directory: URL, requiring transfer: DownloadTaskIdentity? = nil,
                     starting task: URLSessionTask? = nil, retiring: Bool = false) -> Bool {
        filesLock.withLock {
            guard owner.directory == directory, !directoryIsRetired(directory), retiring || owner.isCurrent() else { return false }
            if let transfer, !authorizesLocked(transfer) { return false }
            do { try data.write(to: directory.appending(path: "downloads.json"), options: .atomic) }
            catch { return false }
            // A separate instance cannot retire this directory between authorization and launch.
            task?.resume()
            return true
        }
    }

    private func directoryIsRetired(_ directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: directory.appending(path: Self.deletedMarker).path(percentEncoded: false)) ||
            (owner.directory == directory && owner.retirementURL.map { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) } == true)
    }

    func authorizes(_ identity: DownloadTaskIdentity, taskId: Int? = nil) -> Bool {
        filesLock.withLock { authorizesLocked(identity, taskId: taskId) }
    }

    /// Like `authorizes`, without reading the index: the manager checks the transfer itself, and
    /// decoding every record for each callback of each download would be a lot of work for a number.
    private func permitsProgress(_ identity: DownloadTaskIdentity, taskId: Int) -> Bool {
        filesLock.withLock {
            owner.key == identity.ownerKey && !retired.contains(taskId) && owner.isCurrent() && !directoryIsRetired(owner.directory)
        }
    }

    private func authorizesLocked(_ identity: DownloadTaskIdentity, taskId: Int? = nil) -> Bool {
        guard owner.isCurrent(), !directoryIsRetired(owner.directory), owner.key == identity.ownerKey,
              taskId.map({ !retired.contains($0) }) != false else { return false }
        guard let record = record(identity.episodeId, in: owner.directory) else { return indexIsDegraded }
        return record.state == .downloading && record.transferId == identity.transferId
    }

    /// Also a transfer that was paused or started over as it finished, if this owner still wants that
    /// address: the manager decides (`takeBack`), but the file has to be moved now or it's gone.
    private func keepsFileLocked(_ identity: DownloadTaskIdentity, taskId: Int, from url: String?) -> Bool {
        if authorizesLocked(identity, taskId: taskId) { return true }
        guard owner.isCurrent(), !directoryIsRetired(owner.directory), owner.key == identity.ownerKey, !retired.contains(taskId),
              let record = record(identity.episodeId, in: owner.directory) else { return false }
        return record.state != .done && record.remoteURL == url
    }

    private func record(_ id: String, in directory: URL) -> DownloadRecord? {
        guard let data = try? Data(contentsOf: directory.appending(path: "downloads.json")),
              let records = try? JSONDecoder().decode([String: LenientRecord].self, from: data) else { return nil }
        return records[id]?.record
    }

    /// One record at a time, so one this build can't read doesn't refuse every other download.
    private struct LenientRecord: Decodable {
        var record: DownloadRecord?
        init(from decoder: any Decoder) throws { record = try? DownloadRecord(from: decoder) }
    }

    func removeUnownedFile(_ fileName: String, episodeId: String, in directory: URL) {
        filesLock.withLock {
            guard owner.directory == directory else { return }
            // Another manager may have committed the same completion before this event arrived.
            if !directoryIsRetired(directory), let current = record(episodeId, in: directory),
               current.state == .done, current.fileName == fileName { return }
            try? FileManager.default.removeItem(at: directory.appending(path: fileName))
        }
    }

    @discardableResult
    func saveResume(_ data: Data, at url: URL, episodeId: String, transferId: String, ownerKey: String) -> Bool {
        filesLock.withLock {
            guard owner.isCurrent(), !directoryIsRetired(owner.directory), owner.key == ownerKey,
                  let record = record(episodeId, in: owner.directory), record.transferId == transferId,
                  record.state == .downloading || record.state == .pausedForWifi || record.state == .queued else { return false }
            do { try data.write(to: url, options: .atomic); return true }
            catch { return false }
        }
    }

    /// This fence remains even while payloads are removed. The external marker, when supplied,
    /// survives the later erase of the entire account directory too.
    private func retireDirectoryLocked(_ directory: URL, retirementURL: URL?) throws {
        let external = retirementURL ?? (owner.directory == directory ? owner.retirementURL : nil)
        if let external, !FileManager.default.fileExists(atPath: external.path(percentEncoded: false)) {
            try FileManager.default.createDirectory(at: external.deletingLastPathComponent(), withIntermediateDirectories: true)
            try writeMarker(external)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let marker = directory.appending(path: Self.deletedMarker)
        if !FileManager.default.fileExists(atPath: marker.path(percentEncoded: false)) { try writeMarker(marker) }
    }

    func retireDirectory(in directory: URL, retirementURL: URL? = nil) throws {
        try filesLock.withLock { try retireDirectoryLocked(directory, retirementURL: retirementURL) }
    }

    func eraseStoredFiles(in directory: URL? = nil, retirementURL: URL? = nil, otherFiles: [URL] = []) throws {
        let directory = directory ?? self.directory
        try filesLock.withLock {
            do { try retireDirectoryLocked(directory, retirementURL: retirementURL) } catch {
                // A full disk may have no room for the markers until the account's files are gone.
                // Whatever's left, or comes back meanwhile, goes once they're written.
                for folder in [directory] + otherFiles { try? removeFilesLocked(in: folder) }
                try retireDirectoryLocked(directory, retirementURL: retirementURL)
            }
            try removeFilesLocked(in: directory)
        }
    }

    private func removeFilesLocked(in directory: URL) throws {
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where file.lastPathComponent != Self.deletedMarker {
            try FileManager.default.removeItem(at: file)
        }
    }

    static func safeName(_ id: String) -> String {
        String(id.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
    }

    static let audioExtensions: Set<String> = ["mp3", "m4a", "mp4", "aac", "m4b", "wav", "aif", "aiff", "caf", "ogg", "opus", "flac"]

    static func fileExtension(url: URL?, mimeType: String?) -> String {
        if let ext = url?.pathExtension.lowercased(), audioExtensions.contains(ext) { return ext }
        switch mimeType {
        case "audio/mp4", "audio/x-m4a", "audio/m4a": return "m4a"
        case "audio/aac": return "aac"
        case "audio/wav", "audio/x-wav": return "wav"
        default: return "mp3"
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let identity = DownloadTaskIdentity(downloadTask.taskDescription), permitsProgress(identity, taskId: downloadTask.taskIdentifier) else { return }
        send(.progress(identity.episodeId, taskId: downloadTask.taskIdentifier, written: totalBytesWritten,
                       expected: max(0, totalBytesExpectedToWrite), transferId: identity.transferId, ownerKey: identity.ownerKey))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        filesLock.lock()
        defer { filesLock.unlock() }
        let remoteURL = downloadTask.originalRequest?.url?.absoluteString
        guard let identity = DownloadTaskIdentity(downloadTask.taskDescription),
              keepsFileLocked(identity, taskId: downloadTask.taskIdentifier, from: remoteURL) else { return }
        let id = identity.episodeId
        let directory = owner.directory
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            send(.failed(id, taskId: downloadTask.taskIdentifier, message: "HTTP \(http.statusCode)", resumeData: nil, transferId: identity.transferId, ownerKey: identity.ownerKey))
            return
        }
        let ext = Self.fileExtension(url: downloadTask.response?.url ?? downloadTask.originalRequest?.url,
                                     mimeType: downloadTask.response?.mimeType)
        let name = "\(Self.safeName(id))-\(Self.safeName(identity.transferId)).\(ext)"
        let destination = directory.appending(path: name)
        do {
            try? FileManager.default.removeItem(at: destination)
            try moveFile(location, destination)
            let bytes = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            send(.finished(id, taskId: downloadTask.taskIdentifier, fileName: name, bytes: bytes, transferId: identity.transferId,
                           ownerKey: identity.ownerKey, remoteURL: remoteURL))
        } catch {
            send(.failed(id, taskId: downloadTask.taskIdentifier, message: error.localizedDescription, resumeData: nil, transferId: identity.transferId, ownerKey: identity.ownerKey))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let error else { return }
        let resumeData = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        guard let identity = DownloadTaskIdentity(task.taskDescription), authorizes(identity, taskId: task.taskIdentifier) else { return }
        send(.failed(identity.episodeId, taskId: task.taskIdentifier, message: error.localizedDescription,
                     resumeData: resumeData, transferId: identity.transferId, ownerKey: identity.ownerKey))
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        send(.backgroundEventsFinished)
    }
}
