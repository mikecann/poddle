import SwiftUI
import PoddleKit

/// Now Playing's left page: chapters (tap to jump) and the show notes, with tappable links and
/// timestamps that seek.
struct NotesPage: View {
    var item: EpisodeItem
    @Environment(PoddleStore.self) private var store
    @Environment(\.player) private var player
    @State private var blocks: [ShowNotes.Block] = []
    @State private var seeked = 0

    private var html: String { store.showNotes[item.id] ?? item.episode.showNotesHTML }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                heading
                if !player.chapters.isEmpty {
                    sectionTitle("Chapters")
                    VStack(spacing: 0) {
                        ForEach(Array(player.chapters.enumerated()), id: \.element.id) { i, chapter in
                            chapterRow(i, chapter)
                        }
                    }
                    .padding(.vertical, 4)
                    .cloudCard(fill: NP.util)
                    .padding(.horizontal, 16)
                }
                sectionTitle("Show notes")
                VStack(alignment: .leading, spacing: 12) {
                    if blocks.isEmpty {
                        Text("No show notes for this one.").textFont(15).foregroundStyle(NP.fg2)
                    }
                    ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                        blockView(block)
                    }
                }
                .tint(Palette.tomatoText)
                .textSelection(.enabled)
                .padding(.horizontal, 24)
                .padding(.bottom, 40)
            }
        }
        .scrollIndicators(.hidden)
        .environment(\.openURL, OpenURLAction { url in
            guard let seconds = ShowNotes.seekSeconds(url) else { return .systemAction }
            player.seek(to: seconds)
            seeked += 1
            return .handled
        })
        .sensoryFeedback(.impact(weight: .light), trigger: seeked)
        .task(id: item.id) { await store.loadShowNotes(item.id) }
        .task(id: html) {
            let html = html
            blocks = await Task.detached(priority: .userInitiated) { ShowNotes.blocks(html: html) }.value
        }
    }

    private var heading: some View {
        HStack(spacing: 12) {
            ArtworkView(podcast: item.podcast, size: 56, cornerRadius: 12)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.podcast.title).roundedFont(11.5, .heavy).tracking(0.8).textCase(.uppercase)
                    .foregroundStyle(Palette.tomatoText).lineLimit(1)
                Text(item.episode.title).roundedFont(19, .heavy).foregroundStyle(NP.fg).lineLimit(2)
                Text("\(Format.relativeDate(item.episode.pubDate)) · \(Format.duration(item.duration))")
                    .textFont(12.5, .medium).foregroundStyle(NP.fg2)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text).roundedFont(12, .heavy).tracking(1.1).textCase(.uppercase).foregroundStyle(NP.fg2)
            .padding(.horizontal, 24).padding(.top, 22).padding(.bottom, 8)
    }

    private func chapterRow(_ i: Int, _ chapter: Chapter) -> some View {
        let current = player.currentChapterIndex == i
        let played = (player.currentChapterIndex ?? -1) > i
        return Button { player.seek(toChapter: chapter); seeked += 1 } label: {
            HStack(spacing: 12) {
                Text("\(i + 1)").roundedFont(12, .heavy).foregroundStyle(current ? Palette.onTomato : NP.fg2)
                    .frame(width: 26, height: 26)
                    .background(current ? Palette.chipOn : NP.wellBg.opacity(0.5), in: Circle())
                Text(chapter.title).textFont(15, current ? .semibold : .regular)
                    .foregroundStyle(played ? NP.fg3 : NP.fg)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                if current {
                    Image(systemName: "waveform").symbolEffect(.variableColor.iterative, isActive: player.isPlaying)
                        .foregroundStyle(Palette.tomato)
                }
                Text(Format.clock(chapter.start)).roundedFont(12.5, .semibold).monospacedDigit().foregroundStyle(NP.fg2)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Chapter \(i + 1), \(chapter.title), at \(Format.clock(chapter.start))")
        .accessibilityIdentifier("notes.chapter.\(i)")
    }

    @ViewBuilder private func blockView(_ block: ShowNotes.Block) -> some View {
        switch block {
        case let .paragraph(text):
            Text(text).textFont(15.5).foregroundStyle(Palette.body).lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        case let .bullet(text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("•").foregroundStyle(Palette.tomato)
                Text(text).foregroundStyle(Palette.body).fixedSize(horizontal: false, vertical: true)
            }
            .textFont(15.5)
        case let .heading(text):
            Text(text).roundedFont(17, .bold).foregroundStyle(NP.fg).padding(.top, 4)
        }
    }
}
