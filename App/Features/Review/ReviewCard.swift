import SwiftUI
import StoreKit
import PoddleKit
#if canImport(ChefKit)
import ChefKit
#endif

/// Mike asking for a review, sitting in Up Next like a row (designs: ratings-mockups F2). Both
/// buttons always show: no "Enjoying Poddle?" first, as Apple's 5.6.1 bans routing by mood.
/// ✕ or either button hides it for good.
struct ReviewCard: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openURL) private var openURL

    var body: some View {
        let prompt = app.reviewPrompt
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image("MikeFace")
                    .resizable()
                    .scaledToFill()
                    .frame(width: 46, height: 46)
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Palette.line, lineWidth: 1))
                    .accessibilityHidden(true)
                Text("Hi, I'm Mike. I make Poddle on my own. A quick review really helps.")
                    .font(.text(17, .bold)).tracking(-0.1)
                    .foregroundStyle(Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.trailing, 22)
            }
            HStack(spacing: 10) {
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { _ = prompt.send(.wroteReview) }
                    openURL(ReviewPrompt.writeReviewURL)
                } label: {
                    Text("Write a review")
                        .font(.text(15, .bold)).foregroundStyle(Palette.onTomato)
                        .frame(maxWidth: .infinity).frame(height: 42)
                        .background(Capsule().fill(Fills.tomato))
                }
                .buttonStyle(.pressable)
                .accessibilityIdentifier("upNext.review.write")

                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { _ = prompt.send(.sentFeedback) }
                    Self.presentFeedback(isMock: app.isMock)
                } label: {
                    Text("Send feedback")
                        .font(.text(15, .bold)).foregroundStyle(Palette.ink)
                        .frame(maxWidth: .infinity).frame(height: 42)
                        .background(Capsule().fill(Palette.apricot))
                }
                .buttonStyle(.pressable)
                .accessibilityIdentifier("upNext.review.feedback")
            }
        }
        .padding(14)
        .overlay(alignment: .topTrailing) {
            Button {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { _ = prompt.send(.closed) }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(Palette.ink2)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .padding(.top, 2).padding(.trailing, 2)
            .accessibilityLabel("Close")
            .accessibilityIdentifier("upNext.review.close")
        }
        .cloudCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("upNext.review")
    }

    /// Chef's "Suggest a feature" sheet, the same one Settings opens. Sample data has no Chef.
    static func presentFeedback(isMock: Bool) {
        #if canImport(ChefKit)
        if !isMock { ChefKit.present() }
        #endif
    }
}

/// Asks for the system rating popup when a happy moment is waiting and the app is in front and
/// idle on Up Next or Stats: no sheet, Now Playing, pushed screen, Overcast import or What's new
/// tour this launch. Episodes often finish in the background, so finishing only sets the flag
/// (ReviewPrompt) and this asks later. Also turns this year's stats into streak and time-saved milestones.
struct ReviewPromptDirector: ViewModifier {
    @Environment(AppModel.self) private var app
    @Environment(PoddleStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.requestReview) private var requestReview

    private var idleOnMainScreen: Bool {
        guard scenePhase == .active, app.tab == .upNext || app.tab == .stats else { return false }
        guard (app.paths[app.tab] ?? []).isEmpty else { return false }
        guard app.sheet == nil, app.nowPlayingSheet == nil, !app.showNowPlaying, !app.showYearInReview,
              app.mobilePromptEpisodeId == nil else { return false }
        if let phase = store.importProgress?.phase, phase == .reading || phase == .matching { return false }
        // What's new goes first; one popup a launch.
        return !app.whatsNew.holdsRatingPopup
    }

    func body(content: Content) -> some View {
        let ready = idleOnMainScreen && app.reviewPrompt.isPending
        content
            .task(id: ready) {
                guard ready else { return }
                // Settled for a moment, not mid-tap or mid-transition.
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, idleOnMainScreen, app.reviewPrompt.shouldRequestReview else { return }
                app.reviewPrompt.didRequestReview()
                requestReview()
            }
            .onChange(of: scenePhase) { _, phase in if phase == .active { app.reviewPrompt.refreshCard() } }
            .onChange(of: store.stats) { _, stats in
                guard let stats, stats.year == Calendar.current.component(.year, from: .now) else { return }
                app.reviewPrompt.noteStats(year: stats.year, currentStreakDays: stats.currentStreakDays, savedSeconds: stats.savedSeconds)
            }
    }
}
