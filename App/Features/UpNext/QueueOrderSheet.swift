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
                    (QueueOrder.newestFirst, "Newest first"),
                    (QueueOrder.oldestFirst, "Oldest first"),
                    (QueueOrder.manual, "Manual"),
                ],
                selection: Binding(
                    get: { store.queueOrder },
                    set: { store.setQueueOrder($0) }
                ),
                height: 40,
                fontSize: 13.5,
                optionId: { "queueOrder.mode.\($0.rawValue)" }
            )
            .padding(.horizontal, 16)
            .padding(.bottom, 10)

            List {
                if store.queueOrder == .manual {
                    manualBody(items)
                } else {
                    SectionRule(
                        title: priority.isEmpty ? "Priority shows" : "Priority shows · \(priority.count)",
                        tint: Palette.tomato
                    )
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
                        SectionRule(title: "Other shows · \(store.queueOrder.label)", tint: Palette.ink3)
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
