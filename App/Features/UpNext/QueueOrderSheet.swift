import SwiftUI
import PoddleKit

/// Queue ordering sheet opened from Up Next's `⇅` button: choose Newest first, Oldest first,
/// or Manual, and rank a shortlist of priority shows that always sit at the top of Up Next.
struct QueueOrderSheet: View {
    @Environment(PoddleStore.self) private var store
    @Environment(\.player) private var player
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var confirmClear = false
    /// Remembers whether Other shows was Newest or Oldest first when toggling Auto → Manual → Auto.
    @AppStorage("queueOrder.lastAuto") private var lastAutoOrderRaw = QueueOrder.newestFirst.rawValue

    private var isAuto: Bool { store.queueOrder != .manual }
    private var lastAutoOrder: QueueOrder {
        QueueOrder(rawValue: lastAutoOrderRaw).flatMap { $0 == .manual ? nil : $0 } ?? .newestFirst
    }
    private var upNextItems: [EpisodeItem] { store.upNext(excluding: player.currentEpisodeId) }
    private var priorityShows: [Podcast] { store.priorityShows }
    private var otherShows: [Podcast] {
        let priorityIds = Set(priorityShows.map(\.id))
        return store.library
            .filter { !priorityIds.contains($0.id) }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        let priority = priorityShows
        let others = otherShows
        let items = upNextItems
        let actions = EpisodeActions(store: store, player: player, app: app)

        VStack(spacing: 0) {
            HStack {
                Text("Queue order")
                    .font(.rounded(22, .heavy))
                    .foregroundStyle(Palette.ink)
                Spacer()
                TextButton(title: "Done", bold: true, pill: true) { dismiss() }
                    .accessibilityIdentifier("queueOrder.done")
            }
            .padding(.leading, 20)
            .padding(.trailing, 8)
            .padding(.top, 18)
            .padding(.bottom, 10)

            PoddleSegmented(
                options: [
                    (true, "Auto"),
                    (false, "Manual"),
                ],
                selection: Binding(
                    get: { isAuto },
                    set: { auto in
                        if auto {
                            store.setQueueOrder(lastAutoOrder)
                        } else {
                            if store.queueOrder != .manual { lastAutoOrderRaw = store.queueOrder.rawValue }
                            store.setQueueOrder(.manual)
                        }
                    }
                ),
                height: 40,
                fontSize: 13.5,
                optionId: { $0 ? "queueOrder.mode.auto" : "queueOrder.mode.manual" }
            )
            .padding(.horizontal, 16)
            .padding(.bottom, 10)

            List {
                if store.queueOrder == .manual {
                    manualBody(items)
                } else {
                    HStack(spacing: 8) {
                        SectionRule(
                            title: priority.isEmpty ? "Priority shows" : "Priority shows · \(priority.count)",
                            tint: Palette.tomato
                        )
                        directionPill(
                            label: store.priorityQueueOrder.label,
                            id: "queueOrder.priorityOrder",
                            isPriority: true
                        ) {
                            let next: EpisodeOrder = store.priorityQueueOrder == .newestFirst ? .oldestFirst : .newestFirst
                            withAnimation(.snappy) { store.setPriorityQueueOrder(next) }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 4)
                    .moveDisabled(true)
                    .plainListRow()

                    if priority.isEmpty {
                        Text("Tap + on any show below to put it first.")
                            .font(.text(14, .semibold))
                            .foregroundStyle(Palette.ink2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 14)
                            .cloudCard()
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                            .moveDisabled(true)
                            .plainListRow()
                    } else {
                        ForEach(Array(priority.enumerated()), id: \.element.id) { index, show in
                            priorityRow(show, index: index, total: priority.count)
                        }
                        .onMove { from, to in
                            withAnimation(.snappy) {
                                store.movePriorityShows(from: from, to: to)
                            }
                        }
                    }

                    if !others.isEmpty {
                        HStack(spacing: 8) {
                            SectionRule(title: "Other shows", tint: Palette.ink3)
                            directionPill(
                                label: store.queueOrder.label,
                                id: "queueOrder.otherOrder",
                                isPriority: false
                            ) {
                                let next: QueueOrder = store.queueOrder == .newestFirst ? .oldestFirst : .newestFirst
                                lastAutoOrderRaw = next.rawValue
                                withAnimation(.snappy) { store.setQueueOrder(next) }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 14)
                        .padding(.bottom, 4)
                        .moveDisabled(true)
                        .plainListRow()

                        ForEach(others) { show in
                            otherRow(show)
                        }
                    }
                }

                if !items.isEmpty {
                    HStack {
                        Spacer()
                        Button {
                            confirmClear = true
                        } label: {
                            Text("Clear queue…")
                                .font(.text(15, .bold))
                                .foregroundStyle(Palette.tomato)
                                .padding(.horizontal, 20)
                                .frame(height: 44)
                                .background(Palette.blush, in: Capsule())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("queueOrder.clear")
                        Spacer()
                    }
                    .padding(.top, 18)
                    .padding(.bottom, 24)
                    .moveDisabled(true)
                    .plainListRow()
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .animation(.spring(response: 0.32, dampingFraction: 0.85), value: store.queueOrder)
            .animation(.spring(response: 0.32, dampingFraction: 0.85), value: store.priorityQueueOrder)
            .animation(.spring(response: 0.32, dampingFraction: 0.85), value: priority.map(\.id))
        }
        .poddleSheet(detents: [.medium, .large])
        .confirmationDialog("Clear Up Next?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear \(items.count) episodes", role: .destructive) {
                withAnimation { actions.clearQueue(keeping: player.currentEpisodeId) }
                dismiss()
            }
        } message: {
            Text("Whatever's playing stays. You can undo this for a few seconds.")
        }
    }

    @ViewBuilder
    private func manualBody(_ items: [EpisodeItem]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Drag episodes in Up Next to arrange them yourself.")
                .font(.text(14, .semibold))
                .foregroundStyle(Palette.ink2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .cloudCard()

            if !items.isEmpty {
                Button {
                    withAnimation {
                        for item in items.sorted(by: { $0.remaining < $1.remaining }) {
                            store.moveToBottom(item.id)
                        }
                    }
                    dismiss()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "timer")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(Palette.tomato)
                        Text("Sort once: Shortest first")
                            .font(.text(15, .bold))
                            .foregroundStyle(Palette.ink)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 13)
                    .cloudCard()
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("queueOrder.sortShortest")
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .moveDisabled(true)
        .plainListRow()
    }

    private func priorityRow(_ show: Podcast, index: Int, total: Int) -> some View {
        HStack(spacing: 10) {
            Text("\(index + 1)")
                .font(.rounded(12.5, .heavy))
                .monospacedDigit()
                .foregroundStyle(Palette.onTomato)
                .frame(width: 24, height: 24)
                .background(Palette.tomato, in: Circle())
                .accessibilityLabel("Priority \(index + 1)")

            ArtworkView(podcast: show, size: 40, cornerRadius: 11)

            VStack(alignment: .leading, spacing: 1) {
                Text(show.title)
                    .font(.text(15, .bold))
                    .foregroundStyle(Palette.ink)
                    .lineLimit(1)
                if !show.author.isEmpty {
                    Text(show.author)
                        .font(.text(12.5, .semibold))
                        .foregroundStyle(Palette.ink2)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 5) {
                circleAction(
                    systemImage: "arrow.up",
                    label: "Move \(show.title) up",
                    id: "queueOrder.up.\(show.id)",
                    tint: Palette.ink,
                    fill: Palette.well,
                    disabled: index == 0
                ) {
                    withAnimation(.snappy) { store.movePriorityShow(show.id, by: -1) }
                }

                circleAction(
                    systemImage: "arrow.down",
                    label: "Move \(show.title) down",
                    id: "queueOrder.down.\(show.id)",
                    tint: Palette.ink,
                    fill: Palette.well,
                    disabled: index == total - 1
                ) {
                    withAnimation(.snappy) { store.movePriorityShow(show.id, by: 1) }
                }

                circleAction(
                    systemImage: "minus",
                    label: "Remove \(show.title) from priority",
                    id: "queueOrder.remove.\(show.id)",
                    tint: Palette.ink3,
                    fill: Color.clear,
                    disabled: false
                ) {
                    withAnimation(.snappy) { store.removePriorityShow(show.id) }
                }
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .padding(.vertical, 9)
        .cloudCard()
        .padding(.horizontal, 12)
        .padding(.vertical, 3.5)
        .plainListRow()
    }

    private func otherRow(_ show: Podcast) -> some View {
        HStack(spacing: 10) {
            ArtworkView(podcast: show, size: 40, cornerRadius: 11)

            VStack(alignment: .leading, spacing: 1) {
                Text(show.title)
                    .font(.text(15, .bold))
                    .foregroundStyle(Palette.ink)
                    .lineLimit(1)
                if !show.author.isEmpty {
                    Text(show.author)
                        .font(.text(12.5, .semibold))
                        .foregroundStyle(Palette.ink2)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            circleAction(
                systemImage: "plus",
                label: "Prioritize \(show.title)",
                id: "queueOrder.add.\(show.id)",
                tint: Palette.tomato,
                fill: Palette.blush,
                disabled: !store.canPrioritizeShow(show.id)
            ) {
                withAnimation(.snappy) { store.addPriorityShow(show.id) }
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .padding(.vertical, 9)
        .cloudCard()
        .padding(.horizontal, 12)
        .padding(.vertical, 3.5)
        .moveDisabled(true)
        .plainListRow()
    }

    private func directionPill(label: String, id: String, isPriority: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(label)
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 10.5, weight: .heavy))
            }
            .font(.rounded(12, .heavy))
            .foregroundStyle(isPriority ? Palette.tomato : Palette.ink)
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background {
                if isPriority {
                    Capsule().fill(Palette.blush)
                } else {
                    Color.clear.raised(Capsule())
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.borderless)
        .sensoryFeedback(.selection, trigger: label)
        .accessibilityLabel("\(isPriority ? "Priority shows" : "Other shows") order, \(label)")
        .accessibilityHint("Double-tap to flip between newest first and oldest first")
        .accessibilityIdentifier(id)
    }

    private func circleAction(
        systemImage: String,
        label: String,
        id: String,
        tint: Color,
        fill: Color,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(tint)
                .frame(width: 32, height: 32)
                .background(fill, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.borderless)
        .disabled(disabled)
        .opacity(disabled ? 0.3 : 1)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }
}
