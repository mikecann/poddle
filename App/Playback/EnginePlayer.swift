import Foundation
import Observation
import PoddleKit
import PoddlePlayback
#if os(iOS)
import AVFoundation
#endif

/// The real player: `PlaybackEngine` behind the same surface the screens use from `MockPlayer`.
///
/// - Loads an episode with its show's resolved settings (speed, Smart Speed, Voice Boost,
///   time-pitch, skip intro) and keeps them in step when they change, whatever the scope.
/// - Plays the downloaded file through the engine, or streams the enclosure until a download
///   lands (`fileReady`).
/// - Saves the position every few seconds while playing and on pause, marks the episode played at
///   the end (which also takes it out of Up Next) and plays the next one. Skip outro ends it early.
/// - Forwards the engine's listening segments to the store as sessions.
@MainActor
@Observable
final class EnginePlayer: PoddlePlayer {
    let store: PoddleStore
    let engine: PlaybackEngine

    private(set) var currentEpisodeId: String?
    private(set) var chapters: [PoddleKit.Chapter] = []
    private(set) var sleepTimer: PoddleKit.SleepTimer = .off
    private(set) var routeName = "iPhone"
    var skipBackOverride: Double?
    var skipForwardOverride: Double?
    /// The last playback error, for a banner.
    private(set) var lastError: String?

    @ObservationIgnored private let downloads: DownloadManager?
    @ObservationIgnored private let sessions: SessionForwarder?
    /// Where a load in progress will start, so the UI doesn't jump to 0 while chapters load.
    /// Observed, so a seek while it loads moves the scrubber straight away.
    private var pendingPosition: Double = 0
    @ObservationIgnored private var playWhenLoaded = false
    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private var smartSavedBefore: Double = 0
    @ObservationIgnored private var lastSaveAt = Date.distantPast
    @ObservationIgnored private var wasPlaying = false
    @ObservationIgnored private var lastSleepTimer: PoddleKit.SleepTimer = .off
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    /// Where the player and the store last agreed on the loaded episode's position (the store's
    /// value and stamp, and where the engine was): at load, at each save, and when it took another
    /// device's newer one. This device has moved it ("dirty") while it plays or once the engine has
    /// left that spot, whoever moved it (the app, the lock screen, AirPods, CarPlay). Only then is a
    /// save sent: otherwise an iPad holding an old copy would put it over the phone's newer one, with
    /// a newer stamp, and win. The playing device owns the position until it pauses (api.md).
    @ObservationIgnored private var synced: PositionSync?

    /// Saved to the store this often while playing (it's also saved on pause, seek and episode change).
    /// Each save is a server round trip, so every 5 s kept the phone's radio awake for whole listens;
    /// a crash mid-episode loses at most a minute.
    static let saveInterval: TimeInterval = 60

    init(store: PoddleStore, engine: PlaybackEngine = PlaybackEngine(), downloads: DownloadManager?, sessions: SessionForwarder?) {
        self.store = store
        self.engine = engine
        self.downloads = downloads
        self.sessions = sessions
        #if os(macOS)
        routeName = "This Mac"
        #endif
        let events = engine.events
        let segments = engine.segments
        tasks.append(Task { [weak self] in
            for await event in events { self?.handle(event) }
        })
        tasks.append(Task { [weak self] in
            for await segment in segments { self?.forward(segment) }
        })
        tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                self?.tick()
            }
        })
        syncSettings()
        // Undo takes the loaded episode's place from here: the store's copy can be a minute old.
        store.livePosition = { [weak self] id in
            guard let self, id == self.currentEpisodeId else { return nil }
            return self.position
        }
    }

    // MARK: - State

    var isPlaying: Bool { engine.isPlaying || (playWhenLoaded && engine.item == nil && currentEpisodeId != nil) }
    var isBuffering: Bool { engine.isBuffering || (playWhenLoaded && engine.item == nil) }
    var position: Double { engine.item == nil ? pendingPosition : engine.position }
    var duration: Double { engine.duration > 0 ? engine.duration : item?.duration ?? 0 }
    var rate: Double { engine.rate }
    var smartSaved: Double { smartSavedBefore + engine.smartSpeedRemovedEpisode }
    var sleepRemaining: Double? { sleepTimer == .off ? nil : engine.sleepTimerState?.remaining }
    /// Streaming (`.streaming`) or playing a downloaded file through the engine (`.engine`).
    var backend: PlaybackEngine.Backend { engine.backend }

    // MARK: - Loading

    func load(_ episodeId: String, position: Double?, smartSaved: Double) {
        guard let item = store.item(episodeId) else { return }
        if let current = currentEpisodeId, current != episodeId { savePosition() }
        engine.unload()
        currentEpisodeId = episodeId
        smartSavedBefore = smartSaved
        let resolved = store.resolved(item.podcast.id)
        let saved = item.state.played ? 0 : item.state.position
        let start = position ?? (saved > 1 ? saved : resolved.skipIntro.value)
        pendingPosition = start
        // A start asked for (a share link's time) is this device's own move; the usual one isn't.
        synced = .loaded(item.state, start: start, saved: saved, asked: position != nil)
        chapters = store.cachedChapters(episodeId)
        apply(resolved)

        loadGeneration += 1
        let generation = loadGeneration
        Task {
            // Chapters and artwork go in the item, so give them a moment before loading.
            async let fetchedChapters = withTimeout(seconds: 2) { await self.store.chapters(for: episodeId) }
            async let artwork = self.artworkData(for: item, generation: generation)
            let loadedChapters = await fetchedChapters ?? self.chapters
            let art = await artwork
            guard generation == self.loadGeneration else { return }
            self.chapters = loadedChapters
            // Another device (or the server, after a relaunch) may have moved it on meanwhile.
            self.adoptNewerPosition(episodeId)
            // A seek or skip while it loaded moved pendingPosition on from `start`.
            self.startEngine(item: item, start: self.pendingPosition, chapters: loadedChapters, artwork: art)
        }
    }

    private func startEngine(item: EpisodeItem, start: Double, chapters: [PoddleKit.Chapter], artwork: Data?) {
        let local = downloads?.localFile(for: item.id)
        guard let source = local.map(PlaybackSource.local) ?? URL(string: item.episode.enclosureURL).map(PlaybackSource.remote) else {
            lastError = "This episode has no audio file."
            playWhenLoaded = false
            return
        }
        let playbackItem = PlaybackItem(
            id: item.id, source: source, title: item.episode.title, showTitle: item.podcast.title, artwork: artwork,
            duration: item.episode.duration, chapters: chapters.map { .init(title: $0.title, start: $0.start, end: $0.end) },
            loudness: downloads?.loudness(for: item.id))
        do {
            try engine.load(playbackItem, startAt: start, autoplay: playWhenLoaded)
            lastError = nil
        } catch {
            // A local file the engine can't open: fall back to streaming it.
            if local != nil, let url = URL(string: item.episode.enclosureURL) {
                var streamed = playbackItem
                streamed.source = .remote(url)
                try? engine.load(streamed, startAt: start, autoplay: playWhenLoaded)
            } else {
                lastError = error.localizedDescription
            }
        }
        playWhenLoaded = false
        wasPlaying = engine.isPlaying
    }

    /// A download finished. If it's what's playing, switch from streaming to the engine in place.
    func fileReady(_ url: URL, for episodeId: String) {
        guard episodeId == engine.item?.id else { return }
        try? engine.localFileReady(url, forEpisode: episodeId, loudness: downloads?.loudness(for: episodeId))
    }

    // MARK: - Transport

    func play(_ episodeId: String) {
        store.moveToTop(episodeId)
        if episodeId != currentEpisodeId {
            playWhenLoaded = true
            load(episodeId, position: nil, smartSaved: 0)
        } else {
            resume()
        }
    }

    func resume() {
        guard let id = currentEpisodeId else {
            if let next = store.queue.first { play(next.id) }
            return
        }
        pinIfUnpinned(id)
        if engine.item == nil {
            playWhenLoaded = true
        } else {
            adoptNewerPosition(id)
            engine.play()
        }
        wasPlaying = true
    }

    /// Pins a queued episode when playback starts (including via Lock Screen / Control Centre /
    /// AirPods / shake-to-restart, which call `engine.play()` directly).
    private func pinIfUnpinned(_ id: String) {
        if store.snapshot.queue.first(where: { $0.episodeId == id })?.pinned == false {
            store.promotePlayingHead(id)
        }
    }

    func pause() {
        playWhenLoaded = false
        engine.pause()
        savePosition()
        wasPlaying = false
    }

    func unload() {
        loadGeneration += 1  // a load still fetching chapters and artwork mustn't start afterwards
        pause()
        engine.unload()
        setSleepTimer(.off)  // signing out: the next person doesn't inherit a timer
        currentEpisodeId = nil
        pendingPosition = 0
        chapters = []
    }

    func seek(to seconds: Double) {
        // While it loads there's no length to trust yet (the feed's is often short of the file's); the
        // engine clamps once it has the file.
        let target = max(0, duration > 0 && engine.item != nil ? min(seconds, duration) : seconds)
        guard engine.item == nil else {
            engine.seek(to: target)
            savePosition()
            return
        }
        // Still loading: it starts here, and it's saved now in case it never finishes loading
        // (savePosition() reads the engine, which has nothing yet).
        pendingPosition = target
        if let id = currentEpisodeId {
            lastSaveAt = Date()
            store.savePosition(id, target)
            markSynced(id, engine: target)
        }
    }

    func nextChapter() {
        guard let i = currentChapterIndex, i + 1 < chapters.count else { return playNextInQueue() }
        seek(to: chapters[i + 1].start)
    }

    func previousChapter() {
        guard let i = currentChapterIndex else { return seek(to: 0) }
        // Like a CD player: back to the start of this chapter unless you're right at it.
        if position - chapters[i].start > 3 || i == 0 { seek(to: chapters[i].start) } else { seek(to: chapters[i - 1].start) }
    }

    func playNextInQueue() {
        guard let next = store.upNext(excluding: currentEpisodeId).first else { return }
        play(next.id)
    }

    // MARK: - Sleep timer

    func setSleepTimer(_ timer: PoddleKit.SleepTimer) {
        sleepTimer = timer
        if timer != .off { lastSleepTimer = timer }
        switch timer {
        case .off: engine.setSleepTimer(nil)
        case let .minutes(m, _): engine.setSleepTimer(.minutes(Double(m)))
        case .endOfEpisode: engine.setSleepTimer(.endOfEpisode)
        case .endOfChapter: engine.setSleepTimer(.endOfChapter)
        }
    }

    func extendSleepTimer() {
        guard store.global.shakeToRestartSleep else { return }
        let wasOff = sleepTimer == .off
        engine.extendSleepTimer()
        guard engine.sleepTimerState != nil || !wasOff else { return }
        // Running: back to full length. Just fired: the same timer again (the engine resumed playback).
        if case let .minutes(m, _) = lastSleepTimer {
            sleepTimer = .minutes(m, endsAt: Date().addingTimeInterval(Double(m) * 60))
        } else if wasOff, engine.sleepTimerState != nil {
            sleepTimer = lastSleepTimer
        }
    }

    // MARK: - Engine events

    private func handle(_ event: PlaybackEvent) {
        switch event {
        case .reachedPlayedThreshold:
            break
        case let .finished(id, shouldAdvance):
            finish(id, advance: shouldAdvance)
        case .sleepTimerFired:
            sleepTimer = .off
            savePosition()
        case let .failed(_, message):
            lastError = message
        }
    }

    /// End of the episode: mark it played (the backend also takes it out of Up Next), then play
    /// the next one unless an end-of-episode sleep timer stopped it or "Play the next episode" is off.
    private func finish(_ id: String, advance: Bool) {
        guard id == currentEpisodeId else { return }
        if !advance { sleepTimer = .off }
        // Pick the next episode before removing `id`, so live queue ordering still treats `id` as
        // the playing head rather than pinning an arbitrary second `orderKey` item.
        let next = store.upNext(excluding: id).first
        store.markPlayed(id)
        // Played to the end: a happy moment for the rating prompt, which waits for the foreground.
        AppServices.current?.app.reviewPrompt.recordHappyMoment()
        // Played means back to the start, as marking played does locally. The server still has
        // the last save near the end (or the end itself, from the pause save in tick), so Mark
        // unplayed then Play started there and finished at once. And let the finished episode
        // go before loading the next, or load() saves its end position again.
        store.savePosition(id, 0)
        engine.unload()
        if let next {
            let willPlay = advance && store.global.autoAdvance
            if willPlay { store.promotePlayingHead(next.id) }
            playWhenLoaded = willPlay
            load(next.id, position: nil, smartSaved: 0)
        } else {
            loadGeneration += 1
            currentEpisodeId = nil
            pendingPosition = 0
            chapters = []
        }
    }

    private func forward(_ s: ListeningSegment) {
        sessions?.record(ListeningCheckpoint(
            id: s.id, episodeId: s.episodeID, wallStart: s.wallStart, wallEnd: s.wallEnd,
            contentStart: s.contentStart, contentEnd: s.contentEnd, rate: s.rate, smartSpeed: s.smartSpeed,
            smartRemovedContent: s.smartRemovedContent, voiceBoost: s.voiceBoost, route: s.route.rawValue, isFinal: s.isFinal))
    }

    // MARK: - Ticking

    private func tick() {
        syncSettings()
        updateRouteName()
        if let id = currentEpisodeId, engine.item == nil { adoptNewerPosition(id) }
        guard let id = currentEpisodeId, engine.item?.id == id else { return }

        // Started from the lock screen, Control Centre, AirPods or shake-to-restart: pin if unpinned.
        if !wasPlaying && engine.isPlaying { pinIfUnpinned(id) }
        // Paused from the lock screen, AirPods or an interruption: save where it stopped.
        if wasPlaying && !engine.isPlaying { savePosition() }
        wasPlaying = engine.isPlaying
        guard engine.isPlaying else { return adoptNewerPosition(id) }

        if let item {
            let outro = store.resolved(item.podcast.id).skipOutro.value
            if outro > 0, duration > outro, position >= duration - outro {
                engine.pause()
                // Skipping the outro ends the episode, so an End of episode timer, or an End of
                // chapter one (the outro is in the last chapter), stops here. Turn off the engine's
                // copy too, or it stays armed, unseen, for the next episode.
                let stopsHere = sleepTimer == .endOfEpisode || sleepTimer == .endOfChapter
                if stopsHere { engine.setSleepTimer(nil) }
                finish(id, advance: !stopsHere)
                return
            }
        }
        if Date().timeIntervalSince(lastSaveAt) >= Self.saveInterval { savePosition() }
        if let measured = engine.measuredLoudness, downloads?.loudness(for: id) == nil, engine.backend == .engine {
            downloads?.setLoudness(measured, for: id)
        }
    }

    private func savePosition() {
        guard let id = currentEpisodeId, engine.item?.id == id, isDirty else { return }
        lastSaveAt = Date()
        let position = engine.position
        store.savePosition(id, position)
        markSynced(id, engine: position)
    }

    private var isDirty: Bool {
        PositionSync.isDirty(synced, enginePosition: engine.position, isPlaying: engine.isPlaying)
    }

    private func markSynced(_ id: String, engine position: Double) {
        synced = .saved(store.item(id)?.state, engine: position)
    }

    /// Paused and not moved here: take a newer position another device saved (or one the server
    /// had that this device's cache didn't, after a relaunch), so pressing play or switching carries
    /// on from it rather than putting this device's old copy back.
    private func adoptNewerPosition(_ id: String) {
        guard id == currentEpisodeId, var synced, let state = store.item(id)?.state else { return }
        let newer = synced.newerPlace(in: state)
        self.synced = synced
        guard let newer else { return }
        guard let loaded = engine.item else {
            // Still loading: start there instead, unless a seek has already moved where it starts.
            guard abs(pendingPosition - synced.engine) <= 0.5 else { return }
            pendingPosition = newer.position
            self.synced = PositionSync(store: newer.position, stamp: newer.stamp, engine: newer.position)
            return
        }
        guard loaded.id == id, !playWhenLoaded, !engine.isPlaying, !isDirty else { return }
        if engine.duration > 0, state.position > engine.duration {
            // Past the length the engine has (often the feed's, short of the file's), where a seek
            // would clamp it: load it again there, as a launch at that position would.
            do {
                try engine.load(loaded, startAt: state.position)
            } catch {
                guard let url = store.item(id).flatMap({ URL(string: $0.episode.enclosureURL) }) else { return }
                var streamed = loaded
                streamed.source = .remote(url)
                try? engine.load(streamed, startAt: state.position)
            }
        } else {
            engine.seek(to: state.position)
        }
        self.synced = PositionSync(store: state.position, stamp: state.positionUpdatedAt, engine: engine.position)
    }

    /// Keeps the engine on the current show's resolved settings and the global skip settings.
    private func syncSettings() {
        let g = store.global
        let commands = RemoteCommandConfiguration(
            skipBackwardInterval: g.skipBack, skipForwardInterval: g.skipForward,
            nextPrevious: g.headphoneMapping == .chapters ? .chapter : .skip)
        if engine.remoteCommands != commands { engine.remoteCommands = commands }
        if engine.autoRewindEnabled != g.autoRewind { engine.autoRewindEnabled = g.autoRewind }
        if let item { apply(store.resolved(item.podcast.id)) }
    }

    private func apply(_ r: ResolvedSettings) {
        let s = engine.settings
        if s.rate != Speed.snap(r.speed.value) { engine.setRate(r.speed.value) }
        if s.smartSpeed != r.smartSpeed.value { engine.setSmartSpeed(r.smartSpeed.value) }
        if s.voiceBoost != r.voiceBoost.value { engine.setVoiceBoost(r.voiceBoost.value) }
        let algorithm: PoddlePlayback.TimePitchAlgorithm = r.timePitch.value == .timeDomain ? .timeDomain : .spectral
        if s.algorithm != algorithm { engine.setTimePitchAlgorithm(algorithm) }
    }

    private func updateRouteName() {
        #if os(iOS)
        let name = AVAudioSession.sharedInstance().currentRoute.outputs.first?.portName ?? "iPhone"
        if name != routeName { routeName = name }
        #endif
    }

    // MARK: - Helpers

    /// For the lock screen. The show's picture is kept with the account's other thumbnails, so it isn't
    /// fetched at every play. An episode's own isn't, or there'd be one for everything ever played. If
    /// neither comes in time (offline, say), it's the biggest size of the show's that's already here.
    private func artworkData(for item: EpisodeItem, generation: Int) async -> Data? {
        let pixels = 832 // Now Playing's size on most iPhones, so they share it.
        let show = item.podcast.artworkURL.flatMap(URL.init(string:)), own = item.episode.artworkURL.flatMap(URL.init(string:))
        let loaded = await withTimeout(seconds: 2) { () -> Data? in
            if let own, own != show, let data = await ArtworkThumbnails.shared.data(own, pixels: pixels, keep: false) { return data }
            // Someone else may have signed in meanwhile, and it would be kept with their pictures.
            guard let show, generation == self.loadGeneration else { return nil }
            return await ArtworkThumbnails.shared.data(show, pixels: pixels, keep: true)
        }
        if let data = loaded ?? nil { return data }
        guard let show, generation == loadGeneration else { return nil }
        return await ArtworkThumbnails.shared.kept(show, upTo: pixels)
    }
}

/// The value, or nil if it takes longer than `seconds`.
@MainActor
func withTimeout<T: Sendable>(seconds: Double, _ work: @escaping @MainActor () async -> T) async -> T? {
    await withTaskGroup(of: T?.self) { group in
        group.addTask { await work() }
        group.addTask {
            try? await Task.sleep(for: .seconds(seconds))
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first
    }
}
