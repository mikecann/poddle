import SwiftUI
import PoddleKit

/// Everything that can differ per show. Rows still following your defaults say "Default" in grey,
/// anything overridden turns gold.
struct ShowSettingsSheet: View {
    var podcastId: String
    @Environment(PoddleStore.self) private var store
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    private var s: PodcastSettings { store.settings(for: podcastId) }
    private var r: ResolvedSettings { store.resolved(podcastId) }
    private var g: GlobalSettings { store.global }

    var body: some View {
        // Rows of steppers, pickers and the speed dial: stops at the biggest standard text size.
        capped.dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    @ViewBuilder private var capped: some View {
        ScrollView {
            VStack(spacing: 0) {
                head
                GroupLabel(text: "Playback")
                GroupCard {
                    VStack(spacing: 0) {
                        PoddleSegmented(
                            options: [(false, "Use default · \(Format.speed(g.speed))"), (true, "Custom")],
                            selection: Binding(get: { s.speed != nil }, set: { custom in
                                update { $0.speed = custom ? ($0.speed ?? g.speed) : nil }
                            }),
                            pinned: true
                        )
                        .padding(.horizontal, 16).padding(.top, 12)
                        .accessibilityIdentifier("showSettings.speedMode")
                        SpeedSliderRow(value: r.speed.value, isCustom: s.speed != nil, defaultSpeed: g.speed) { v in
                            update { $0.speed = v }
                        }
                    }
                    boolMenu("Poodle Trim", key: \.smartSpeed, global: g.smartSpeed)
                    boolMenu("Even Volume", key: \.voiceBoost, global: g.voiceBoost)
                    enumMenu("Speed-up method", key: \.timePitch, all: TimePitchAlgorithm.allCases, global: g.timePitch, label: \.label)
                }

                GroupLabel(text: "Skip")
                GroupCard {
                    Cell(title: "Skip first", subtitle: s.skipIntro.map { $0 > 0 ? "Jumps the cold-open ads" : nil } ?? nil) {
                        WellStepper(text: secondsText(r.skipIntro.value), muted: r.skipIntro.value == 0, gold: s.skipIntro != nil,
                                    onDecrement: { stepSeconds(\.skipIntro, -5) }, onIncrement: { stepSeconds(\.skipIntro, 5) })
                    }
                    Cell(title: "Skip last", subtitle: (s.skipOutro ?? 0) > 0 ? "Stops before the outro" : nil) {
                        WellStepper(text: secondsText(r.skipOutro.value), muted: r.skipOutro.value == 0, gold: s.skipOutro != nil,
                                    onDecrement: { stepSeconds(\.skipOutro, -5) }, onIncrement: { stepSeconds(\.skipOutro, 5) })
                    }
                }

                GroupLabel(text: "New episodes")
                if store.queueOrder == .manual {
                    PoddleSegmented(
                        options: AutoAdd.choices.map { ($0, $0.choiceLabel) },
                        selection: Binding(get: { r.autoAdd.value.shown }, set: { v in update { $0.autoAdd = v == g.autoAdd.shown ? nil : v } }),
                        height: 40, fontSize: 13
                    )
                    .padding(.horizontal, 16)
                    .accessibilityIdentifier("showSettings.newEpisodes")
                } else {
                    PoddleSegmented(
                        options: [(true, "Add to Up Next"), (false, "Don't add")],
                        selection: Binding(
                            get: { r.autoAdd.value.shown != .dontAdd },
                            set: { add in
                                update { s in
                                    let globalAdds = g.autoAdd.shown != .dontAdd
                                    if add {
                                        s.autoAdd = globalAdds ? nil : .upNextBottom
                                    } else {
                                        s.autoAdd = globalAdds ? .dontAdd : nil
                                    }
                                }
                            }
                        ),
                        height: 40, fontSize: 13
                    )
                    .padding(.horizontal, 16)
                    .accessibilityIdentifier("showSettings.newEpisodes")
                }
                Text(newEpisodesExplanation)
                    .textFont(12.5).foregroundStyle(Palette.ink2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 32).padding(.top, 8)

                GroupLabel(text: "Library")
                GroupCard {
                    Toggle(isOn: Binding(get: { r.autoDownload.value }, set: { v in update { $0.autoDownload = v == g.autoDownload ? nil : v } })) {
                        label("Auto-download", isOverride: s.autoDownload != nil)
                    }
                    .toggleStyle(.poddle).padding(.horizontal, 16).frame(minHeight: 50)
                    Cell(title: "Keep latest", subtitle: "How many stay in Up Next and downloaded") {
                        WellStepper(text: r.keepLatest.value.label, gold: s.keepLatest != nil,
                                    onDecrement: { stepKeep(-1) }, onIncrement: { stepKeep(1) }, id: "showSettings.keepLatest")
                    }
                    enumMenu("Episode order", key: \.episodeOrder, all: EpisodeOrder.allCases, global: g.episodeOrder, label: \.label)
                    Toggle(isOn: Binding(get: { r.notifications.value }, set: { v in update { $0.notifications = v == g.notifications ? nil : v } })) {
                        label("Notifications", isOverride: s.notifications != nil)
                    }
                    .toggleStyle(.poddle).padding(.horizontal, 16).frame(minHeight: 50)
                    enumMenu("Auto-archive unplayed", key: \.autoArchive, all: AutoArchive.allCases, global: g.autoArchive, label: \.label)
                }

                if s.hasOverrides {
                    Button {
                        let previous = s
                        withAnimation { store.updateSettings(podcastId) { $0 = PodcastSettings(podcastId: $0.podcastId) } }
                        app.undo.show("Reset", store.podcast(podcastId)?.title ?? "show settings") {
                            store.updateSettings(podcastId) { $0 = previous }
                        }
                    } label: {
                        Text("Reset everything to my defaults").textFont(15, .bold).foregroundStyle(Palette.tomato)
                            .padding(.horizontal, 20).frame(height: 44)
                            .background(Palette.blush, in: Capsule())
                    }
                    .buttonStyle(.pressable)
                    .padding(.top, 18)
                    .accessibilityIdentifier("showSettings.reset")
                }
                Spacer(minLength: 30)
            }
        }
        .scrollContentBackground(.hidden)
        .poddleSheet(detents: [.large])
        .animation(.snappy, value: s)
    }

    private var head: some View {
        HStack(spacing: 12) {
            if let p = store.podcast(podcastId) { ArtworkView(podcast: p, size: 54, cornerRadius: 14) }
            VStack(alignment: .leading, spacing: 1) {
                Text(store.podcast(podcastId)?.title ?? "").roundedFont(19, .heavy).foregroundStyle(Palette.ink).lineLimit(1)
                Text("Settings for this show only").textFont(13.5, .semibold).foregroundStyle(Palette.ink2)
            }
            Spacer(minLength: 4)
            TextButton(title: "Done", bold: true, pill: true) { dismiss() }
                .accessibilityIdentifier("showSettings.done")
        }
        .padding(.leading, 16).padding(.trailing, 8).padding(.top, 26).padding(.bottom, 4)
    }

    private func update(_ change: (inout PodcastSettings) -> Void) { store.updateSettings(podcastId, change) }

    private var newEpisodesExplanation: String {
        let shown = r.autoAdd.value.shown
        guard store.queueOrder != .manual, shown != .dontAdd else { return shown.explanation }
        if let rank = store.priorityRank(for: podcastId) {
            return "Priority #\(rank) · new episodes join Up Next, ordered \(store.priorityQueueOrder.label.lowercased())."
        }
        return "New episodes join Up Next, ordered \(store.queueOrder.label.lowercased())."
    }

    private func label(_ title: String, isOverride: Bool) -> some View {
        HStack(spacing: 6) {
            Text(title).textFont(16).foregroundStyle(Palette.ink)
            if isOverride { PinGlyph().frame(width: 12, height: 12).foregroundStyle(Palette.goldInk) }
        }
    }

    private func secondsText(_ v: Double) -> String { v == 0 ? "Off" : "\(Int(v)) s" }

    private func stepSeconds(_ key: WritableKeyPath<PodcastSettings, Double?>, _ delta: Double) {
        update { s in
            let current = s[keyPath: key] ?? 0
            let next = min(600, max(0, current + delta))
            s[keyPath: key] = next == 0 ? nil : next
        }
    }

    private func stepKeep(_ delta: Int) {
        update { s in
            let next = (s.keepLatest ?? g.keepLatest).stepped(delta)
            s.keepLatest = next == g.keepLatest ? nil : next
        }
    }

    private func boolMenu(_ title: String, key: WritableKeyPath<PodcastSettings, Bool?>, global: Bool) -> some View {
        let current = s[keyPath: key]
        let text = current.map { $0 ? "On for this show" : "Off for this show" } ?? "Default (\(global ? "on" : "off"))"
        return Menu {
            Picker(title, selection: Binding(get: { current }, set: { v in update { $0[keyPath: key] = v } })) {
                Text("Use default (\(global ? "on" : "off"))").tag(Bool?.none)
                Text("On for this show").tag(Bool?.some(true))
                Text("Off for this show").tag(Bool?.some(false))
            }
        } label: {
            Cell(title: title) { MenuValue(text: text, isOverride: current != nil) }
                .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain)
    }

    private func enumMenu<V: Hashable>(_ title: String, key: WritableKeyPath<PodcastSettings, V?>, all: [V], global: V, label: KeyPath<V, String>) -> some View {
        let current = s[keyPath: key]
        let text = current.map { $0[keyPath: label] } ?? "\(global[keyPath: label]) (default)"
        return Menu {
            Picker(title, selection: Binding(get: { current }, set: { v in update { $0[keyPath: key] = v } })) {
                Text("Use default (\(global[keyPath: label]))").tag(V?.none)
                ForEach(all, id: \.self) { Text($0[keyPath: label]).tag(V?.some($0)) }
            }
        } label: {
            Cell(title: title) { MenuValue(text: text, isOverride: current != nil) }
                .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain)
    }
}

/// "Speed  − 1.20× +" plus a 0.5–3.0× slider with a DEFAULT marker.
private struct SpeedSliderRow: View {
    var value: Double
    var isCustom: Bool
    var defaultSpeed: Double
    var onChange: (Double) -> Void
    @State private var drag: Double?

    var body: some View {
        let shown = drag ?? value
        VStack(spacing: 4) {
            HStack(spacing: 12) {
                Text("Speed").textFont(16).foregroundStyle(Palette.ink)
                HStack {
                    RepeatButton(systemImage: "minus", label: "Slower") { onChange(Speed.snap(value - 0.05)) }
                    Spacer()
                    Text(Format.speedPrecise(shown) + "×").roundedFont(17, .heavy).monospacedDigit()
                        .foregroundStyle(isCustom ? Palette.ink : Palette.ink3)
                        .contentTransition(.numericText(value: shown))
                    Spacer()
                    RepeatButton(systemImage: "plus", label: "Faster") { onChange(Speed.snap(value + 0.05)) }
                }
                .frame(height: 40)
                .well(Capsule())
            }
            .padding(.top, 12)

            GeometryReader { geo in
                let w = geo.size.width
                let x = { (v: Double) -> CGFloat in CGFloat((v - 0.5) / 2.5) * w }
                ZStack(alignment: .topLeading) {
                    Text("DEFAULT").roundedFont(9, .bold).tracking(0.36).foregroundStyle(Palette.ink3)
                        .fixedSize().position(x: x(defaultSpeed), y: 0)
                    CurlLine().fill(Palette.apricot)
                        .frame(height: 10).offset(y: 14.5)
                    CurlLine(fraction: x(shown) / max(1, w)).fill(Palette.tomato)
                        .frame(height: 10).offset(y: 14.5)
                    ForEach(0..<11) { i in
                        Rectangle().fill(Palette.ink3.opacity(0.6)).frame(width: 1, height: 5)
                            .offset(x: w * CGFloat(i) / 10, y: 28)
                    }
                    Circle()
                        .fill(Palette.creamWhite)
                        .overlay(Circle().stroke(Palette.cardEdge, lineWidth: 1.5))
                        .floatShadow(3, y: 2, opacity: 0.3)
                        .overlay(Capsule().fill(Palette.tomato).frame(width: 2, height: 12))
                        .frame(width: 26, height: 26)
                        .position(x: x(shown), y: 19.5)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { g in drag = Speed.snap(0.5 + Double(g.location.x / w) * 2.5) }
                        .onEnded { _ in
                            if let d = drag { onChange(d) }
                            drag = nil
                        }
                )
            }
            .frame(height: 34)
            .padding(.top, 10)
            HStack {
                ForEach(["0.5×", "1.0×", "1.5×", "2.0×", "2.5×", "3.0×"], id: \.self) { l in
                    Text(l)
                    if l != "3.0×" { Spacer() }
                }
            }
            .roundedFont(10.5, .semibold).foregroundStyle(Palette.ink3)
        }
        .padding(.horizontal, 16).padding(.bottom, 12)
        .sensoryFeedback(.selection, trigger: Speed.detent(shown))
        .opacity(isCustom ? 1 : 0.55)
        .disabled(!isCustom)
    }
}

extension AutoAdd {
    /// The new-episode choices the app offers (decisions.md). There's no Inbox any more.
    static let choices: [AutoAdd] = [.upNextBottom, .upNextTop, .dontAdd]

    /// A stored `inbox` shows as "Up Next bottom", which is what the backend turns it into.
    var shown: AutoAdd { self == .inbox ? .upNextBottom : self }

    var choiceLabel: String {
        switch shown {
        case .upNextTop: "Up Next top"
        case .dontAdd: "Don't add"
        default: "Up Next bottom"
        }
    }

    var explanation: String {
        switch shown {
        case .upNextTop: "A priority show: new episodes jump to the top of Up Next."
        case .dontAdd: "New episodes stay on the show's page until you add them."
        default: "New episodes join the bottom of Up Next."
        }
    }
}
