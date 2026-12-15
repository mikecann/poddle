import SwiftUI
import PoddleKit

/// Brings the What's new tour up (WhatsNewPrompt has what's in it and the rules). Once per launch,
/// with Poddle in front, it works out what's new; then it waits until Up Next is idle: not being
/// reordered in Edit, and no sheet, Now Playing, pushed screen, Year in Review, mobile-data
/// question, Overcast import, Chef's sheet or rating popup asked for this launch. Launched in the background to play from the
/// lock screen, nothing happens until Poddle's opened. It never touches playback.
struct WhatsNewDirector: ViewModifier {
    @Environment(AppModel.self) private var app
    @Environment(PoddleStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase

    private var idleOnUpNext: Bool {
        guard scenePhase == .active, app.tab == .upNext, (app.paths[.upNext] ?? []).isEmpty,
              !app.upNextEditing else { return false }
        guard app.sheet == nil, app.nowPlayingSheet == nil, !app.showNowPlaying, !app.showYearInReview,
              app.mobilePromptEpisodeId == nil, !app.reviewPrompt.requestedThisSession else { return false }
        if let phase = store.importProgress?.phase, phase == .reading || phase == .matching { return false }
        return true
    }

    func body(content: Content) -> some View {
        let whatsNew = app.whatsNew
        let ready = whatsNew.isWaitingForIdle && idleOnUpNext
        content
            .task(id: scenePhase == .active) {
                guard scenePhase == .active else { return }
                await whatsNew.check()
            }
            .task(id: ready) {
                guard ready else { return }
                do {
                    // Settled for a moment, then wait out anything SwiftUI can't see (Chef's
                    // sheet in its own window, an alert).
                    try await Task.sleep(for: WhatsNewPrompt.settleDelay)
                    while Self.isAnythingPresented() {
                        try await Task.sleep(for: WhatsNewPrompt.recheckDelay)
                    }
                } catch { return }
                guard idleOnUpNext else { return }
                whatsNew.noteIdle()
                app.sheet = .whatsNew
            }
    }

    /// Whether anything's presented over the app's windows: a sheet, a cover, an alert, or Chef's
    /// sheet in its own window.
    static func isAnythingPresented() -> Bool {
        #if os(iOS)
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .contains { !$0.isHidden && $0.rootViewController?.presentedViewController != nil }
        #else
        false
        #endif
    }
}

/// The sheet's host: the tour on screen, and closing it any way (Skip, Done, a swipe down, a tap
/// outside, or another sheet taking its place) marks it seen.
struct WhatsNewSheetHost: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let tour = app.whatsNew.tourOnScreen {
                WhatsNewSheet(tour: tour, startPage: app.whatsNew.startPage)
            } else {
                Color.clear.onAppear { dismiss() }
            }
        }
        .onDisappear { app.whatsNew.dismiss() }
    }
}
