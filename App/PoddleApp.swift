import SwiftUI
import PoddleKit
#if canImport(ChefKit)
import ChefKit
#endif

@main
struct PoddleApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #else
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #endif
    @State private var store: PoddleStore
    @State private var app: AppModel
    @State private var push: PushCoordinator
    /// Who's signed in. Nil on sample data, which needs nobody.
    @State private var account: Account?
    @State private var services: AppServices
    @State private var appliedAccountUserId: String?
    @State private var changingAccount = false
    @State private var accountChangeQueued = false
    #if DEBUG
    @State private var cleanupAttempt = 0
    #endif
    @Environment(\.scenePhase) private var scenePhase
    private var player: any PoddlePlayer { services.player }

    /// Launch arguments are documented in the README ("Launch arguments").
    init() {
        // First, so a crash while starting up is caught too. App Store installs only (Diagnostics).
        Diagnostics.start()
        let defaults = UserDefaults.standard
        #if DEBUG
        let screen = defaults.string(forKey: "PoddleScreen")
        // Sample data only when asked for: `-PoddleMock YES`, `-PoddleRealAudio YES`, or a screenshot run
        // without `-PoddleLive YES`. Otherwise it's LiveStore.
        let realAudio = defaults.bool(forKey: "PoddleRealAudio")
        let mock = defaults.bool(forKey: "PoddleMock") || realAudio || (screen != nil && !defaults.bool(forKey: "PoddleLive"))
        // Fake playback and downloads on screenshot runs, unless `-PoddleMockPlayer NO`; `-PoddleMockPlayer YES`
        // forces it on any launch. Otherwise the real engine plays.
        let fakePlayback = defaults.object(forKey: "PoddleMockPlayer") != nil ? defaults.bool(forKey: "PoddleMockPlayer") : screen != nil
        let autoplay = fakePlayback ? mock && defaults.string(forKey: "PoddlePaused") == nil : defaults.bool(forKey: "PoddleAutoplay")
        #else
        // Release (the App Store build): no sample data, screenshot or test hooks, just the real thing.
        let screen: String? = nil
        let realAudio = false
        let mock = false
        let fakePlayback = false
        let autoplay = false
        #endif

        let store: PoddleStore
        var account: Account?
        if mock {
            var seed = MockData.snapshot()
            if realAudio { seed = MockData.withRealAudio(seed) }
            store = MockStore.makeStore(seed: seed, downloads: fakePlayback ? MockData.downloads() : [:])
        } else {
            let live = Self.liveStore()
            store = live.store
            account = live.account
        }
        let app = AppModel()
        app.isMock = mock
        if let live = store.dataSource as? LiveStore { app.whatsNew.fetchChefShipped = Self.chefShipped(live) }
        // Sample data and screenshot runs never get the tour by itself; Settings can still play it.
        app.whatsNew.isAutomaticOff = mock || screen != nil
        let deploymentURL = account?.config.deploymentURL ?? URL(string: "https://unconfigured.convex.cloud")!
        let ownerFiles = LocalAccountFiles(userId: account?.userId, deploymentURL: deploymentURL)
        // A signed-out relaunch can still know which old owner requested a durable wipe.
        if ownerFiles.userId == nil, let gone = account?.pendingCleanup.first(where: { $0.phase == .confirmed }) {
            try? LocalAccountFiles(userId: gone.userId, deploymentURL: deploymentURL).adoptLegacyFiles()
        }
        let services = AppServices(store: store, app: app, fakePlayback: fakePlayback, ownerFiles: ownerFiles, account: account)
        let player = services.player

        if mock, let fake = player as? MockPlayer {
            fake.routeName = "Kitchen"
            fake.load(MockData.playingEpisodeId, position: nil, smartSaved: 252)
        } else if let head = store.queue.first {
            // Restore what was playing, paused at its saved position.
            player.load(head.id)
        }
        if let screen { app.applyLaunchScreen(screen, player: player, store: store) }
        // `-PoddleScreen signIn`: the signed-out screen, with a throwaway session store so nothing
        // real is touched.
        if screen == "signIn" {
            account = Account(config: LiveConfig(deploymentURL: URL(string: "https://unconfigured.convex.cloud")!), store: MemorySessionStore())
        }
        if autoplay {
            player.resume()
        }
        #if DEBUG
        AudioCheck.run(services)
        // `-PoddleReviewCard YES`: the Up Next review card shows whatever the rules say (screenshots).
        if UserDefaults.standard.bool(forKey: "PoddleReviewCard") { app.reviewPrompt.forceCard() }
        // `-PoddleWhatsNew YES`: the newest What's new tour comes up on Up Next whatever's been seen
        // and whatever the version, on page `-PoddleWhatsNewPage <n>` (from 1), with a made-up
        // Chef page if `-PoddleFakeChefShipped YES`.
        app.whatsNew.isForced = defaults.bool(forKey: "PoddleWhatsNew")
        app.whatsNew.startPage = max(0, defaults.integer(forKey: "PoddleWhatsNewPage") - 1)
        app.whatsNew.hasFakeChefRequest = defaults.bool(forKey: "PoddleFakeChefShipped")
        #endif

        _store = State(initialValue: store)
        _app = State(initialValue: app)
        _push = State(initialValue: services.push)
        _account = State(initialValue: account)
        _services = State(initialValue: services)
        _appliedAccountUserId = State(initialValue: account?.userId)
    }

    /// The Convex-backed store for whoever's signed in, seeded from their on-disk cache so the
    /// first frame has data (offline too). Signed out, it's empty until someone signs in.
    private static func liveStore() -> (store: PoddleStore, account: Account) {
        var config = LiveConfigStore.bundled()
            ?? LiveConfig(deploymentURL: URL(string: "https://unconfigured.convex.cloud")!)
        #if DEBUG
        // `-PoddleConvexURL <url>` (with `-PoddleSiteURL <url>`): any backend, e.g. the e2e suite's local one.
        let defaults = UserDefaults.standard
        if let raw = defaults.string(forKey: "PoddleConvexURL"),
           let url = URL(string: raw), url.host() != nil {
            config = LiveConfig(deploymentURL: url, siteURL: defaults.string(forKey: "PoddleSiteURL").flatMap(URL.init(string:)))
        }
        // `-PoddleResetState YES`: start as a fresh install on this backend (the e2e suite, before every scenario).
        if defaults.bool(forKey: "PoddleResetState") { resetForTests(config) }
        #endif
        #if DEBUG
        DeletionChecks.seedLocalFiles()
        DeletionChecks.seedPendingOwner(config: config)
        let http: any ConvexHTTPCalling = DeletionCheckHTTP(config: config)
        let account = Account(config: config, http: http)
        #else
        let account = Account(config: config)
        #endif
        let disk = account.userId.map { LiveDisk.forUser($0, deployment: config.deploymentURL) }
        var migrationError: String?
        if let disk {
            do { try LiveDisk.adoptPreAccountFiles(deployment: config.deploymentURL, into: disk) }
            catch { migrationError = "Older library files are waiting for their original account." }
        }
        let live = LiveStore(
            deploymentURL: config.deploymentURL, deviceId: LiveConfigStore.deviceId(),
            userId: account.userId, auth: account.isSignedIn ? account : nil
        )
        let store = PoddleStore(dataSource: live, seed: LiveStore.cachedSnapshot(disk: disk), deviceId: live.deviceId, initialError: migrationError)
        return (store, account)
    }

    #if DEBUG
    /// Everything a fresh install wouldn't have: the session, every cache and outbox, downloads,
    /// pending listening sessions, artwork thumbnails and saved preferences. Launch arguments stay.
    private static func resetForTests(_ config: LiveConfig) {
        KeychainSessionStore(deployment: config).delete()
        try? KeychainAccountCleanupStore(deployment: config).save([])
        KeychainLegacyOwnerStore().deleteForTesting()
        let files = FileManager.default
        for dir in [URL.applicationSupportDirectory, URL.cachesDirectory] {
            for item in (try? files.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
                try? files.removeItem(at: item)
            }
        }
        if let bundle = Bundle.main.bundleIdentifier { UserDefaults.standard.removePersistentDomain(forName: bundle) }
    }
    #endif

    /// Someone signed in or out (or their session ran out). The player lets go, sessions still
    /// waiting go into the previous person's outbox, then everything switches to the new person.
    private func accountChanged(to userId: String?) async {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "PoddleDelayAccountTeardown"), appliedAccountUserId != account?.userId {
            try? await Task.sleep(for: .milliseconds(750))
        }
        #endif
        guard let account, let live = store.dataSource as? LiveStore else { return }
        if changingAccount {
            accountChangeQueued = true
            if appliedAccountUserId != account.userId { clearAccountPresentation() }
            return
        }
        changingAccount = true
        defer {
            changingAccount = false
            if accountChangeQueued {
                accountChangeQueued = false
                Task { await accountChanged(to: account.userId) }
            }
        }
        // This owner belongs to app services, independently of an actor that may already have
        // retired itself. Filesystem cleanup is a separate job and never gates a fresh sign-in.
        while true {
            let liveUserId = await live.userId
            guard appliedAccountUserId != account.userId || liveUserId != account.userId || (account.userId != nil && !live.hasActiveConnection) else { break }
            let previousId = services.ownerFiles.userId
            clearAccountPresentation()
            await live.stop()
            try? await Task.sleep(for: .milliseconds(300))
            let deletingPrevious = account.pendingCleanup.contains { $0.phase == .confirmed && $0.userId == previousId }
            if !deletingPrevious, await live.userId == previousId { await services.sessions?.flush() }
            await live.flush()
            await live.switchAccount(userId: nil, auth: nil)
            let target = account.userId
            let files = LocalAccountFiles(userId: target, deploymentURL: account.config.deploymentURL)
            #if DEBUG
            if target != nil, UserDefaults.standard.bool(forKey: "PoddleSeedDeletionFiles") { LegacyFileOwnership.shared.noteOriginalOwner(files.ownerKey) }
            #endif
            await services.switchOwner(to: files)
            guard account.userId == target else { continue }
            await live.switchAccount(userId: target, auth: target == nil ? nil : account)
            guard account.userId == target else { continue }
            let disk = target.map { LiveDisk.forUser($0, deployment: account.config.deploymentURL) }
            // services.switchOwner has adopted the same owner-bound cache/outbox before the
            // new live connection was allowed to start; do not migrate into a running writer.
            store.resetForAccountChange(seed: LiveStore.cachedSnapshot(disk: disk))
            appliedAccountUserId = target
            bindChef()
            if target != nil {
                push.registerAgain()
                await services.sessions?.flush()
                if let head = store.queue.first { player.load(head.id) }
            }
        }
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "PoddlePauseDeletionCleanup") { return }
        #endif
        // A late receipt for A erases only A. B's live connection, player, routes and media stay
        // where they are even if one of A's files cannot yet be removed.
        for gone in account.pendingCleanup where gone.phase == .confirmed {
            let files = LocalAccountFiles(userId: gone.userId, deploymentURL: account.config.deploymentURL)
            do {
                #if DEBUG
                if UserDefaults.standard.bool(forKey: "PoddleFailRetiredCleanup") { throw CocoaError(.fileWriteNoPermission) }
                #endif
                let downloads = services.downloads ?? DownloadManager(directory: services.ownerFiles.downloadsDirectory, ownerKey: services.ownerFiles.ownerKey)
                try await downloads.eraseOwner(directory: files.downloadsDirectory, ownerKey: files.ownerKey, retirementURL: files.retirementURL,
                                               otherFiles: [files.directory, files.artworkDirectory] + files.ownedLegacyFolders())
                try account.finishCleanup(userId: gone.userId) {
                    try services.sessions?.eraseOwnerSpool(at: files.sessionsURL)
                    try ArtworkThumbnails.shared.eraseOwner(directory: files.artworkDirectory)
                    // The account's own cache and outbox first: a legacy-file claim that can't be
                    // resolved yet keeps cleanup pending, but never holds these back.
                    try LiveDisk.forUser(gone.userId, deployment: account.config.deploymentURL).eraseForAccountDeletion()
                    // Kept per device, so once someone else has signed in it's their listening too.
                    if account.userId == nil { app.reviewPrompt.forgetListening() }
                    try files.eraseLegacyFilesIfOwned()
                    #if DEBUG
                    UserDefaults.standard.set(gone.userId, forKey: "PoddleLastErasedUser")
                    #endif
                }
            } catch {
                #if DEBUG
                UserDefaults.standard.set((error as NSError).code, forKey: "PoddleCleanupFailureCode")
                #endif
                // The journals keep this owner pending; another owner remains connected.
            }
            #if DEBUG
            cleanupAttempt += 1
            #endif
        }
    }

    private func clearAccountPresentation() {
        app.undo.discard()
        #if canImport(ChefKit)
        ChefKit.uninstall()
        #endif
        player.unload()
        store.resetForAccountChange(seed: LibrarySnapshot())
        app.whatsNew.noteAccountChange()
        app.clearForAccountChange()
    }

    /// Bind the retained SwiftUI graph, after local ownership has been established.
    private func bindChef() {
        guard !app.isMock, AppServices.current === services else { return }
        Self.installChef(store)
    }

    /// What shipped on Chef since a time (ms), for the What's new tour: the first answer of
    /// `chef:whatsNew` on Poddle's connection, as whoever's signed in. Nil if it fails.
    private static func chefShipped(_ live: LiveStore) -> @Sendable (Double) async -> [ChefShippedRequest]? {
        { sinceMs in
            let stream = await live.rawSubscribe("chef:whatsNew", ["since": .number(sinceMs)])
            guard let data = try? await stream.first(where: { _ in true }) else { return nil }
            return try? JSONDecoder().decode([ChefShippedRequest].self, from: data)
        }
    }

    /// Chef (Seth's feedback board) on Poddle's own connection, as whoever's signed in. Settings
    /// opens it ("Suggest a feature"); its floating button stays hidden. iOS only. Called again
    /// after an account change, so Chef asks again as the new person and sends what's waiting.
    private static func installChef(_ store: PoddleStore) {
        #if canImport(ChefKit)
        guard let live = store.dataSource as? LiveStore else { return }
        let client = ChefConnection(live: live)
        guard client.userId != nil else { return }
        ChefKit.isHidden = true
        // Poddle's own What's new tour shows what shipped on Chef, so there's one popup, not two.
        // Before `install`, which would otherwise check and pop its own sheet.
        ChefKit.showsWhatsNew = false
        ChefKit.install(client: client)
        ChefKit.retryPending()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if let account, !account.isSignedIn {
                    SignInView()
                } else {
                    RootView()
                }
            }
                #if DEBUG
                .overlay(alignment: .top) {
                    if UserDefaults.standard.bool(forKey: "PoddleReleaseOldReceiptWhilePlaying"), let account {
                        Text(DeletionChecks.scopeStatus(account: account, playing: player.isPlaying, episodeId: player.currentEpisodeId))
                            .accessibilityIdentifier("account.ownerCleanup")
                            .id(cleanupAttempt)
                    }
                }
                #endif
                .environment(store)
                .environment(\.player, player)
                .environment(app)
                .environment(push)
                .environment(account)
                .preferredColorScheme(Self.forcedScheme)
                .tint(Palette.tomato)
                .onChange(of: account?.sessionRevision) { _, _ in Task { await accountChanged(to: account?.userId) } }
                .onChange(of: account?.userId) { _, userId in Task { await accountChanged(to: userId) } }
                .onChange(of: account?.pendingCleanup) { _, _ in Task { await accountChanged(to: account?.userId) } }
                .task {
                    AppServices.current = services
                    bindChef()
                    await account?.reconcileDeletion()
                    await accountChanged(to: account?.userId)
                }
                // Share links from the website (universal links) and its poddle:// "Open in Poddle" button.
                .onOpenURL { url in
                    // Safari finishing a sign-in that iOS wouldn't open in the sheet.
                    #if os(iOS)
                    if SignInSheet.browserReturned(url) { return }
                    #endif
                    app.open(url, store: store)
                }
                .alert("Couldn't open that link", isPresented: $app.linkNotFound) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text("That episode or show isn't available. It may be from a private feed.")
                }
                #if DEBUG
                .task {
                    guard UserDefaults.standard.bool(forKey: "PoddleReleaseOldReceiptWhilePlaying"), let account else { return }
                    while !player.isPlaying {
                        guard !Task.isCancelled else { return }
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                    guard let episodeId = player.currentEpisodeId else { return }
                    try? DeletionChecks.seedMedia(files: services.ownerFiles, episodeId: episodeId, name: "current-owner")
                    UserDefaults.standard.set(true, forKey: "PoddleOldReceiptReleased")
                    await account.reconcileDeletion()
                    await accountChanged(to: account.userId)
                }
                .task {
                    guard UserDefaults.standard.bool(forKey: "PoddleExpireSessionWhilePlaying"), let live = store.dataSource as? LiveStore else { return }
                    while !player.isPlaying {
                        guard !Task.isCancelled else { return }
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                    UserDefaults.standard.set(true, forKey: "PoddleForceNoSessionNow")
                    await live.recheckSessionForTesting()
                    let actorEnded = await live.userId == nil
                    UserDefaults.standard.set(actorEnded && appliedAccountUserId != nil, forKey: "PoddleActorEndedFirst")
                }
                // `-PoddleSignOut YES`: signs out at launch, the same way Settings does (for unattended checks).
                .task { if UserDefaults.standard.bool(forKey: "PoddleSignOut") { await account?.signOut() } }
                // `-PoddleOpenURL <url>`: opens a share link at launch, as if tapped (for unattended checks).
                .task {
                    guard let raw = UserDefaults.standard.string(forKey: "PoddleOpenURL"), let url = URL(string: raw) else { return }
                    try? await Task.sleep(for: .seconds(3))
                    app.open(url, store: store)
                }
                #endif
                .onChange(of: scenePhase) { _, phase in
                    #if os(iOS)
                    SignInSheet.scenePhaseChanged(to: phase)
                    #endif
                    switch phase {
                    // Foreground: ask Convex to re-check feeds not checked in the last 2 minutes.
                    case .active:
                        Task {
                            await account?.reconcileDeletion()
                            await accountChanged(to: account?.userId)
                        }
                        if account?.isSignedIn != false { Task { await store.refresh() } }
                    case .background:
                        if let live = store.dataSource as? LiveStore { Task { await live.flush() } }
                        #if os(iOS)
                        BackgroundRefresh.schedule()
                        #endif
                    default: break
                    }
                }
        }
        #if os(iOS)
        // Syncs and downloads new episodes while Poddle's closed (BackgroundRefresh).
        .backgroundTask(.appRefresh(BackgroundRefresh.identifier)) { await BackgroundRefresh.run() }
        #endif
        #if os(macOS)
        .defaultSize(width: 1100, height: 780)
        .commands { PlaybackCommands(player: player, store: store) }
        #endif
    }

    /// `-PoddleAppearance dark|light` for screenshots.
    static var forcedScheme: ColorScheme? {
        #if DEBUG
        switch UserDefaults.standard.string(forKey: "PoddleAppearance") {
        case "dark": .dark
        case "light": .light
        default: nil
        }
        #else
        nil
        #endif
    }
}

#if os(macOS)
/// Space to play or pause, arrows to skip (spec §2.6, Mac and iPad).
struct PlaybackCommands: Commands {
    var player: any PoddlePlayer
    var store: PoddleStore
    var body: some Commands {
        CommandMenu("Playback") {
            Button(player.isPlaying ? "Pause" : "Play") { player.togglePlayPause() }
                .keyboardShortcut(.space, modifiers: [])
            Button("Skip Back") { player.skipBackTapped() }.keyboardShortcut(.leftArrow, modifiers: [])
            Button("Skip Forward") { player.skipForwardTapped() }.keyboardShortcut(.rightArrow, modifiers: [])
            Divider()
            Button("Next Chapter") { player.nextChapter() }.keyboardShortcut(.rightArrow, modifiers: [.command])
            Button("Previous Chapter") { player.previousChapter() }.keyboardShortcut(.leftArrow, modifiers: [.command])
        }
    }
}
#endif
