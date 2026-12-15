import SwiftUI
import PoddleKit

/// The What's new tour (WhatsNewPrompt has when it shows): Poddle's cream sheet over Up Next, a
/// page per change. Each page has a little Poddle scene, a title and a line on what changed, and
/// Next (Done on the last). ‹ goes back, Skip closes it, and so do a swipe down or a tap outside;
/// swiping sideways turns the page. Playback carries on underneath. With Reduce Motion nothing moves.
struct WhatsNewSheet: View {
    let tour: WhatsNewTour

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var page: Int
    /// Which side the next page slides in from: 1 from the right, -1 from the left.
    @State private var direction: CGFloat = 1
    /// The sheet fits its parts, up to the whole screen: the top row, the middle (its natural
    /// height, even while it scrolls), Next, and the home indicator's room below.
    @State private var topHeight: CGFloat = 60
    @State private var middleHeight: CGFloat = 420
    @State private var footerHeight: CGFloat = 90
    @State private var bottomInset: CGFloat = 34

    init(tour: WhatsNewTour, startPage: Int = 0) {
        self.tour = tour
        _page = State(initialValue: min(max(0, startPage), max(0, tour.pages.count - 1)))
    }

    private var isLast: Bool { page == tour.pages.count - 1 }

    var body: some View {
        VStack(spacing: 0) {
            navigationRow
                .padding(.top, 14)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { topHeight = $0 }
            // With big text or a long page the middle scrolls; the top row and Next stay put.
            ViewThatFits(in: .vertical) {
                middle
                ScrollView { middle }.scrollBounceBehavior(.basedOnSize)
            }
            footer
                .padding(.top, 22)
                .padding(.bottom, 12)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { footerHeight = $0 }
        }
        .padding(.horizontal, 22)
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { bottomInset = $0 }
        .contentShape(.rect)
        .gesture(swipe)
        .sensoryFeedback(.selection, trigger: page)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("whatsNew")
        .poddleSheet(detents: [.height(topHeight + middleHeight + footerHeight + bottomInset)])
    }

    private var middle: some View {
        VStack(spacing: 0) {
            WhatsNewArtView(art: tour.pages[page].art, isAnimated: !reduceMotion)
                .id(page)
                .modifier(SlideIn(trigger: page, direction: direction, isOn: !reduceMotion))
            words
                .modifier(SlideIn(trigger: page, direction: direction, isOn: !reduceMotion))
                .padding(.top, 20)
        }
        .padding(.top, 4)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { middleHeight = $0 }
    }

    private var footer: some View {
        VStack(spacing: 4) {
            PoddleButton(title: isLast ? "Done" : "Next", kind: .primary, large: true) {
                isLast ? dismiss() : turn(to: page + 1)
            }
            .accessibilityIdentifier("whatsNew.next")
            if let url = tour.detailsUrl {
                Button { openURL(url) } label: {
                    Text("Full release notes \(Image(systemName: "arrow.up.right"))")
                        .font(.text(15, .semibold))
                        .foregroundStyle(Palette.tomatoText)
                        .frame(minHeight: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var navigationRow: some View {
        HStack(spacing: 0) {
            Button { turn(to: page - 1) } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 18, weight: .bold))
                    .frame(width: 44, height: 44, alignment: .leading)
                    .contentShape(.rect)
            }
            .accessibilityLabel("Previous")
            .accessibilityIdentifier("whatsNew.back")
            .opacity(page > 0 ? 1 : 0)
            .disabled(page == 0)
            .accessibilityHidden(page == 0)
            .frame(maxWidth: .infinity, alignment: .leading)

            Text("\(page + 1) of \(tour.pages.count)")
                .font(.text(14, .semibold))
                .monospacedDigit()
                .foregroundStyle(Palette.ink3)
                .accessibilityLabel("What's new, \(page + 1) of \(tour.pages.count)")
                .accessibilityIdentifier("whatsNew.count")

            Button { dismiss() } label: {
                Text("Skip")
                    .font(.text(15, .semibold))
                    .frame(minHeight: 44)
                    .contentShape(.rect)
            }
            .accessibilityIdentifier("whatsNew.skip")
            .opacity(isLast ? 0 : 1)
            .disabled(isLast)
            .accessibilityHidden(isLast)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Palette.ink2)
    }

    /// Every page's words laid out under the one showing, so the box is always as tall as the
    /// longest and Next stays put.
    private var words: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(tour.pages.enumerated()), id: \.offset) { _, other in
                pageWords(other).hidden().accessibilityHidden(true)
            }
            pageWords(tour.pages[page])
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func pageWords(_ page: WhatsNewPage) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: "sparkle")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(Palette.mustard)
                    .accessibilityHidden(true)
                Text(page.title)
                    .font(.rounded(23, .heavy))
                    .tracking(-0.3)
                    .foregroundStyle(Palette.ink)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("whatsNew.title")
            }
            Text(page.text)
                .font(.text(16))
                .lineSpacing(2.5)
                .foregroundStyle(Palette.body)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var swipe: some Gesture {
        DragGesture(minimumDistance: 20)
            .onEnded { drag in
                let dx = drag.translation.width, dy = drag.translation.height
                guard abs(dx) > abs(dy), abs(dx) > 40 else { return }
                turn(to: page + (dx < 0 ? 1 : -1))
            }
    }

    private func turn(to index: Int) {
        guard tour.pages.indices.contains(index) else { return }
        direction = index < page ? -1 : 1
        page = index
    }
}

/// The new page's scene and words slide in from the side they came from.
private struct SlideIn: ViewModifier {
    let trigger: Int
    let direction: CGFloat
    let isOn: Bool

    private struct Values {
        var x: CGFloat = 0
        var opacity: Double = 1
    }

    func body(content: Content) -> some View {
        if isOn {
            content.keyframeAnimator(initialValue: Values(), trigger: trigger) { content, values in
                content.offset(x: values.x).opacity(values.opacity)
            } keyframes: { _ in
                KeyframeTrack(\.x) {
                    MoveKeyframe(direction * 32)
                    CubicKeyframe(0, duration: 0.24)
                }
                KeyframeTrack(\.opacity) {
                    MoveKeyframe(0)
                    CubicKeyframe(1, duration: 0.24)
                }
            }
        } else {
            content
        }
    }
}
