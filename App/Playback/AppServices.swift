import Foundation
import PoddleKit
import PoddlePlayback
#if os(iOS)
import UIKit
#endif

/// Everything long-lived behind the screens: the store, the player, downloads, session
/// forwarding and push. `current` lets the app delegate reach it.
@MainActor
final class AppServices {
    static var current: AppServices?

    let store: PoddleStore
    let app: AppModel
    let player: any PoddlePlayer
    let push: PushCoordinator
    let downloads: DownloadManager?
    let sessions: SessionForwarder?
    private(set) var ownerFiles: LocalAccountFiles
    private let account: Account?
    private var sessionObserver: UUID?
    private(set) var legacyAdoptionError: String?
    private var housekeeping: Task<Void, Never>?

    /// `fakePlayback` uses `MockPlayer` and sample downloads (previews and screenshots).
    init(store: PoddleStore, app: AppModel, fakePlayback: Bool, ownerFiles: LocalAccountFiles, account: Account? = nil) {
        self.store = store
        self.app = app
        self.ownerFiles = ownerFiles
        self.account = account
        do { try ownerFiles.adoptLegacyFiles() } catch { legacyAdoptionError = "Older files are waiting for their original account." }
        ArtworkThumbnails.shared.switchOwner(to: ownerFiles.artworkDirectory)
        push = PushCoordinator(store: store, app: app)
        if fakePlayback {
            downloads = nil
            sessions = nil
            player = MockPlayer(store: store)
        } else {
            let downloads = DownloadManager(directory: ownerFiles.downloadsDirectory, ownerKey: ownerFiles.ownerKey,
                                            ownerIsCurrent: Self.downloadPermit(account: account, files: ownerFiles),
                                            retirementURL: ownerFiles.retirementURL)
            store.downloader = downloads
            let sessions = SessionForwarder(
                dataSource: store.dataSource, deviceId: store.deviceId,
                persistURL: ownerFiles.sessionsURL, ownerUserId: ownerFiles.userId, retirementURL: ownerFiles.retirementURL)
            let player = EnginePlayer(store: store, downloads: downloads, sessions: sessions)
            downloads.onFileReady = { [weak player, weak downloads] id, url in
                if player?.currentEpisodeId == id {
                    // The engine measures it once it has the file; EnginePlayer stores the result.
                    player?.fileReady(url, for: id)
                } else {
                    let owner = downloads?.ownerKey
                    Self.measureLoudness(url) { lufs in
                        guard let owner else { return }
                        downloads?.setLoudness(lufs, for: id, ownerKey: owner, fileURL: url)
                    }
                }
                AppServices.current?.runHousekeeping()
            }
            self.downloads = downloads
            self.sessions = sessions
            self.player = player
            startHousekeeping()
            #if os(iOS)
            followForeground(downloads)
            #endif
        }
        sessionObserver = account?.observeSessionChanges { [weak self] _ in
            guard let self, self.downloads?.hasActiveOwner == false else { return }
            self.downloads?.suspendOwner()
            self.player.unload()
        }
        if Self.current == nil { Self.current = self }
    }

    deinit {
        let observer = sessionObserver
        let account = account
        Task { @MainActor in
            if let observer { account?.removeSessionObserver(observer) }
        }
    }

    private static func downloadPermit(account: Account?, files: LocalAccountFiles) -> @Sendable () -> Bool {
        guard let account else { return { true } } // Preview/sample services have no Account.
        guard let userId = files.userId else { return { false } }
        return account.sessionPermit(userId: userId)
    }

    /// Switches the exact objects held by the player before the new owner's playback starts.
    func switchOwner(to files: LocalAccountFiles) async {
        guard ownerFiles != files || downloads?.hasActiveOwner == false else { return }
        do { try files.adoptLegacyFiles(); legacyAdoptionError = nil } catch { legacyAdoptionError = "Older files are waiting for their original account." }
        sessions?.switchOwner(userId: files.userId, persistURL: files.sessionsURL, retirementURL: files.retirementURL)
        while true {
            let permit = Self.downloadPermit(account: account, files: files)
            await downloads?.switchOwner(to: files.downloadsDirectory, ownerKey: files.ownerKey, ownerIsCurrent: permit,
                                         retirementURL: files.retirementURL)
            if let account {
                guard account.userId == files.userId else { return }
                // Another sign-in of the same person can replace the epoch while enumeration waits.
                if files.userId != nil, !permit() { continue }
            }
            guard files.userId == nil || downloads?.hasActiveOwner != false else { return }
            break
        }
        ArtworkThumbnails.shared.switchOwner(to: files.artworkDirectory)
        ownerFiles = files
    }

    /// Auto-downloads and cleanup now, and every 15 minutes while the app runs. Up Next changes
    /// call it too (RootView).
    func runHousekeeping() {
        guard downloads?.hasActiveOwner != false else { return }
        store.runDownloadHousekeeping(playing: player.currentEpisodeId)
    }

    private func startHousekeeping() {
        housekeeping = Task { [weak self] in
            // Let the first snapshot land before deciding anything.
            try? await Task.sleep(for: .seconds(3))
            while !Task.isCancelled {
                self?.runHousekeeping()
                try? await Task.sleep(for: .seconds(15 * 60))
            }
        }
    }

    #if os(iOS)
    /// Tells downloads when the app leaves the foreground, so it can hand iOS everything waiting
    /// while that still counts as the foreground (`DownloadManager.setInForeground`). Resigning
    /// active comes first: locking the phone or swiping home, while it's still in front.
    private func followForeground(_ downloads: DownloadManager) {
        let center = NotificationCenter.default
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { downloads.setInForeground(false) }
            }
        }
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { downloads.setInForeground(true) }
        }
    }
    #endif

    /// Woken in the background by a sync push (`apns:sendSyncWake`) or background app refresh:
    /// pull what's changed and start the downloads it needs, so new episodes are in Up Next and on
    /// the phone before Poddle's opened. `recheckFeeds` also asks Convex to re-check every feed, as
    /// coming to the foreground does. True if Up Next changed.
    func syncInBackground(recheckFeeds: Bool) async -> Bool {
        guard downloads?.hasActiveOwner != false,
              let live = store.dataSource as? LiveStore, await live.userId != nil else { return false }
        #if os(iOS)
        // A sync push also lands while the app's open. In the background it may have been launched
        // straight there, with no resign-active first.
        if UIApplication.shared.applicationState == .background { downloads?.setInForeground(false) }
        #endif
        let before = store.queue.map(\.id)
        if recheckFeeds { await store.refresh() }
        await live.syncNow()
        // The new snapshot reaches the store through its stream a moment later (LiveStore's
        // emit delay, then a hop to the main actor).
        try? await Task.sleep(for: .milliseconds(500))
        guard downloads?.hasActiveOwner != false else { return false }
        runHousekeeping()
        // The next launch reads Up Next from the cache, so it's there before the connection is.
        await live.flush()
        return store.queue.map(\.id) != before
    }

    /// Integrated loudness for Voice Boost, measured once per download off the main thread.
    nonisolated static func measureLoudness(_ url: URL, then store: @escaping @MainActor (Double) -> Void) {
        Task.detached(priority: .utility) {
            guard let lufs = try? LoudnessMeter.integratedLoudness(of: url) else { return }
            await store(lufs)
        }
    }
}
