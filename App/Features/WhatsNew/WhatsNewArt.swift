import SwiftUI
import PoddleKit

/// A What's new page's picture: a little Poddle scene, drawn in code, with Poddle acting it out
/// (unless he's switched off in Profile). Things pop in a beat after the page appears; with
/// Reduce Motion they're simply there.
struct WhatsNewArtView: View {
    let art: WhatsNewPage.Art
    let isAnimated: Bool

    @AppStorage(CompanionSettings.showKey) private var showPoddle = true
    @State private var isIn: Bool

    init(art: WhatsNewPage.Art, isAnimated: Bool) {
        self.art = art
        self.isAnimated = isAnimated
        // With Reduce Motion everything's already in place.
        _isIn = State(initialValue: !isAnimated)
    }

    var body: some View {
        ZStack {
            switch art {
            case .episodeAges: EpisodeAgesScene(isIn: isIn)
            case .queueOrder: QueueOrderScene(isIn: isIn)
            case .twoPhones: TwoPhonesScene(isIn: isIn)
            case .request: RequestScene(isIn: isIn)
            }
        }
        .overlay(alignment: mascotAlignment) {
            if showPoddle {
                Image(mascot)
                    .resizable()
                    .scaledToFit()
                    .frame(width: art == .queueOrder ? 96 : 104)
                    .offset(y: 14)
                    .scaleEffect(isIn ? 1 : 0.6, anchor: .bottom)
                    .opacity(isIn ? 1 : 0)
                    .animation(isAnimated ? .spring(duration: 0.45, bounce: 0.45).delay(0.12) : nil, value: isIn)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 250)
        .background(Palette.paper2)
        .clipShape(.rect(cornerRadius: 26, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).stroke(Palette.line, lineWidth: 1))
        .accessibilityHidden(true)
        .task {
            guard !isIn else { return }
            try? await Task.sleep(for: .milliseconds(120))
            isIn = true
        }
    }

    private var mascot: String {
        switch art {
        case .episodeAges: "Mascot/peek"
        case .queueOrder: "Mascot/searching"
        case .twoPhones: "Mascot/trot"
        case .request: "Mascot/celebrate"
        }
    }

    private var mascotAlignment: Alignment {
        switch art {
        case .episodeAges: .bottomTrailing
        case .queueOrder: .bottomLeading
        case .twoPhones, .request: .bottom
        }
    }
}

// MARK: - Scenes

/// Up Next rows getting their "3 days ago".
private struct EpisodeAgesScene: View {
    let isIn: Bool

    var body: some View {
        VStack(spacing: 7) {
            MiniRow(show: "HARD FORK", title: "The week AI agents learned to shop", tint: Color(hex: 0xD9472B)) {
                AgePill(text: "Today", isIn: isIn, delay: 0.25)
            }
            MiniRow(show: "CONAN O'BRIEN NEEDS A FRIEND", title: "Sona and Matt answer your mail", tint: Color(hex: 0xE88A2D)) {
                AgePill(text: "3 days ago", isIn: isIn, delay: 0.4)
            }
            MiniRow(show: "LATENT SPACE", title: "Why every agent needs a sandbox", tint: Color(hex: 0x1F5A4F)) {
                AgePill(text: "2 weeks ago", isIn: isIn, delay: 0.55)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
    }
}

/// Up Next rows under the queue order choice, a priority show on top.
private struct QueueOrderScene: View {
    let isIn: Bool

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 0) {
                Segment(text: "Auto", isOn: true)
                Segment(text: "Manual", isOn: false)
            }
            .padding(3)
            .background(Capsule().fill(Palette.well))
            .frame(width: 190)
            HStack(spacing: 6) {
                Text("Priority").font(.text(11, .bold)).foregroundStyle(Palette.goldInk)
                Text("Newest first \(Image(systemName: "arrow.down"))")
                    .font(.text(11, .bold))
                    .foregroundStyle(Palette.tomatoText)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(Palette.blush))
                    .scaleEffect(isIn ? 1 : 0.4)
                    .opacity(isIn ? 1 : 0)
                    .animation(.spring(duration: 0.4, bounce: 0.5).delay(0.3), value: isIn)
                Spacer()
            }
            .padding(.leading, 6)
            MiniRow(show: "SYNTAX", title: "Svelte 5 runes, one year later", tint: Color(hex: 0xF2C230)) {
                Text("#1").font(.text(10, .heavy)).foregroundStyle(Palette.goldInk)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(Palette.goldBg))
            }
            .offset(y: isIn ? 0 : 54)
            .animation(.spring(duration: 0.5, bounce: 0.3).delay(0.45), value: isIn)
            MiniRow(show: "ACCIDENTAL TECH PODCAST", title: "649: Six months of Liquid Glass", tint: Color(hex: 0x1D3557)) {
                Text("Monday").font(.text(10, .semibold)).foregroundStyle(Palette.ink3)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .padding(.leading, 86)
    }

    private struct Segment: View {
        let text: String
        let isOn: Bool
        var body: some View {
            Text(text)
                .font(.text(12, .bold))
                .foregroundStyle(isOn ? Palette.chipOnText : Palette.ink2)
                .frame(maxWidth: .infinity).frame(height: 26)
                .background(Capsule().fill(isOn ? Palette.chipOn : .clear))
        }
    }
}

/// Two phones with the same Up Next; an episode goes from one and then the other.
private struct TwoPhonesScene: View {
    let isIn: Bool

    var body: some View {
        HStack(spacing: 70) {
            phone(delay: 0.5).rotationEffect(.degrees(-6))
            phone(delay: 0.85).rotationEffect(.degrees(6))
        }
        .overlay {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 28, weight: .bold))
                .foregroundStyle(Palette.tomato)
                .rotationEffect(.degrees(isIn ? 0 : -180))
                .animation(.easeOut(duration: 0.6).delay(0.5), value: isIn)
                .offset(y: -26)
        }
        .padding(.bottom, 50)
    }

    private func phone(delay: Double) -> some View {
        VStack(spacing: 6) {
            bar(Palette.apricot)
            bar(Palette.blushDeep)
                .opacity(isIn ? 0 : 1)
                .frame(height: isIn ? 0 : 14)
                .animation(.easeInOut(duration: 0.35).delay(delay), value: isIn)
            bar(Palette.apricot)
            bar(Palette.apricot)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 9).padding(.top, 18)
        .frame(width: 82, height: 140)
        .background(RoundedRectangle(cornerRadius: 17, style: .continuous).fill(Palette.card))
        .overlay(RoundedRectangle(cornerRadius: 17, style: .continuous).stroke(Palette.ink, lineWidth: 2.5))
    }

    private func bar(_ fill: Color) -> some View {
        RoundedRectangle(cornerRadius: 4, style: .continuous).fill(fill).frame(height: 14)
    }
}

/// The lightbulb: something someone asked for on Chef.
private struct RequestScene: View {
    let isIn: Bool

    var body: some View {
        ZStack {
            ForEach(0..<8, id: \.self) { i in
                Capsule()
                    .fill(Palette.mustard.opacity(0.7))
                    .frame(width: 4, height: 14)
                    .offset(y: isIn ? -58 : -38)
                    .rotationEffect(.degrees(Double(i) * 45))
                    .opacity(isIn ? 1 : 0)
                    .animation(.spring(duration: 0.45, bounce: 0.4).delay(0.35), value: isIn)
            }
            Image(systemName: "lightbulb.fill")
                .font(.system(size: 62, weight: .regular))
                .foregroundStyle(Palette.mustard)
                .scaleEffect(isIn ? 1 : 0.3)
                .animation(.spring(duration: 0.5, bounce: 0.5).delay(0.15), value: isIn)
        }
        .padding(.bottom, 70)
    }
}

// MARK: - Pieces

/// A small Up Next row: artwork colour, show, title, and whatever goes underneath.
private struct MiniRow<Detail: View>: View {
    let show: String
    let title: String
    let tint: Color
    @ViewBuilder var detail: Detail

    var body: some View {
        HStack(spacing: 9) {
            RoundedRectangle(cornerRadius: 7, style: .continuous).fill(tint).frame(width: 36, height: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(show).font(.text(8.5, .heavy)).tracking(0.5).foregroundStyle(Palette.ink3)
                Text(title).font(.text(12, .bold)).foregroundStyle(Palette.ink).lineLimit(1)
                detail
            }
            Spacer(minLength: 0)
            Image(systemName: "line.3.horizontal").font(.system(size: 11)).foregroundStyle(Palette.ink3)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(Palette.card))
    }
}

private struct AgePill: View {
    let text: String
    let isIn: Bool
    let delay: Double

    var body: some View {
        // As Up Next writes it, in the accent so it reads as the new bit.
        Text(text)
            .font(.text(10, .bold))
            .foregroundStyle(Palette.tomatoText)
            .scaleEffect(isIn ? 1 : 0.3, anchor: .leading)
            .opacity(isIn ? 1 : 0)
            .animation(.spring(duration: 0.4, bounce: 0.55).delay(delay), value: isIn)
    }
}
