import SwiftUI
import PoddleKit

/// Search the Apple Podcasts directory for shows and episodes, or add any feed by URL (offered
/// straight from the clipboard). Shows and episodes open without following (decisions.md, 27 Oct 2026).
struct DiscoverView: View {
    @Environment(PoddleStore.self) private var store
    @Environment(AppModel.self) private var app
    @State private var query = ""
    @State private var response: SearchResponse?
    @State private var searching = false
    @State private var searchError: String?
    @State private var clipboard = ClipboardState.none
    @State private var manualURL = ""
    @State private var showManual = false
    @State private var toast: String?
    @State private var followed = 0
    /// Bumped by every search; only the latest may set the results, the error or the spinner.
    @State private var searchRun = 0
    /// Looking up a pasted or typed link, which can take a while for a slow feed host.
    @State private var adding = false
    /// The result being fetched so its page can open, for its spinner.
    @State private var opening: String?
    @FocusState private var focused: Bool
    @State private var forYou: ForYou?
    @State private var addingKey = false
    @AppStorage("discover.searchOrder") private var order: SearchOrder = .relevant

    enum ClipboardState: Equatable {
        case none
        /// iOS knows there's a link without reading it (no paste prompt).
        case hasLink
        case link(String)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                TopBar { BrandLockup() } trailing: { EmptyView() }
                    .frame(height: 52)
                LargeTitle(title: "Discover").padding(.top, 2)
                searchBar.padding(.top, 12)
                // Icon, words and Paste side by side: stops at the biggest standard text size.
                urlCard.padding(.top, 14).dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                results
            }
        }
        .scrollDismissesKeyboard(.immediately)
        .overlay(alignment: .top) { toastView }
        .sensoryFeedback(.success, trigger: followed)
        .task(id: query) { await runSearch() }
        .task { await checkClipboard() }
        // Again each time Discover's opened, and when the key sheet closes. The tab can be set up while
        // it's hidden, before sign-in has finished, and that first try fails.
        .task(id: "\(addingKey) \(app.tab == .discover)") { if !addingKey && app.tab == .discover { await loadForYou() } }
        .sheet(isPresented: $addingKey) { ExaKeySheet() }
        .onAppear { if query.isEmpty && !app.discoverQuery.isEmpty { query = app.discoverQuery } }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            Task { await checkClipboard() }
        }
        #endif
    }

    // MARK: Search

    private var searchBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 16, weight: .bold)).foregroundStyle(Palette.ink2)
                TextField("Shows, people, topics", text: $query)
                    .textFont(17, .medium)
                    .foregroundStyle(Palette.ink)
                    .tint(Palette.tomato)
                    .focused($focused)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("discover.search")
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 17)).foregroundStyle(Palette.ink3)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear")
                    .accessibilityIdentifier("discover.clear")
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 46)
            .well(Capsule())
            if focused || !query.isEmpty {
                Button("Cancel") { query = ""; focused = false }
                    .textFont(17, .bold).foregroundStyle(Palette.tomato)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                    .accessibilityIdentifier("discover.cancel")
            }
        }
        .padding(.horizontal, 16)
        .animation(.snappy, value: focused || !query.isEmpty)
    }

    /// Picks are made in the background after a key is added, so it keeps looking until they land.
    /// It also keeps trying until the first answer, in case the app is still signing in. It gives up
    /// a little after the server would call a refresh dead (5 minutes).
    private func loadForYou() async {
        var attempts = 0
        repeat {
            if attempts > 0 { try? await Task.sleep(for: .seconds(3)) }
            guard !Task.isCancelled else { return }
            if let latest = try? await store.forYou() {
                withAnimation(.snappy) { forYou = latest }
            }
            attempts += 1
        } while (forYou == nil || forYou?.refreshing == true) && attempts < 110
    }

    private func runSearch() async {
        // "Try again" runs outside the query's task, so nothing cancels it when the query changes,
        // and a cancelled search still finishes: only the latest search gets a say.
        searchRun += 1
        let run = searchRun
        let current = { run == searchRun }
        let term = query.trimmingCharacters(in: .whitespaces)
        searchError = nil
        guard !term.isEmpty else { response = nil; searching = false; return }
        try? await Task.sleep(for: .milliseconds(400)) // debounce, Apple allows ~20 calls a minute
        guard !Task.isCancelled, current() else { return }
        searching = true
        defer { if current() { searching = false } }
        do {
            let r = try await store.search(term)
            guard !Task.isCancelled, current() else { return }
            withAnimation(.snappy) { response = r }
        } catch {
            if !Task.isCancelled, current() { searchError = "Please try again, or paste a show's feed URL above." }
        }
    }

    @ViewBuilder private var results: some View {
        if searching {
            BrandPlaceholder(pose: .searching, title: "Searching…", message: "Looking through Apple Podcasts.")
        } else if let searchError {
            BrandPlaceholder(title: "Couldn't search", message: searchError)
            PoddleButton(title: "Try again", kind: .quiet) { Task { await runSearch() } }
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("discover.retry")
        } else if let response, !query.isEmpty {
            if response.results.isEmpty && response.episodes.isEmpty {
                BrandPlaceholder(pose: .searching, title: "Nothing found",
                                 message: "Nothing for \"\(query)\". Try a show's or an episode's name, or paste a feed URL above.")
            }
            if !response.results.isEmpty {
                showsHeader(count: response.totalCount)
            }
            LazyVStack(spacing: 8) {
                ForEach(order.apply(response.results)) { r in
                    // One-line rows with a Follow button: stop at the biggest standard text size.
                    resultRow(r).dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .cloudCard()
                        .padding(.horizontal, 12)
                        // A container, so the Follow button keeps its own identifier.
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("discover.result.\(r.id)")
                }
            }
            if !response.episodes.isEmpty {
                sectionHeader("Episodes", count: response.episodes.count == 1 ? "1 episode" : "\(response.episodes.count) episodes")
                    .accessibilityIdentifier("discover.episodes")
                LazyVStack(spacing: 8) {
                    ForEach(response.episodes) { e in
                        episodeRow(e)
                            .cloudCard()
                            .padding(.horizontal, 12)
                            .accessibilityElement(children: .combine)
                            .accessibilityAddTraits(.isButton)
                            .accessibilityIdentifier("discover.episode.\(e.id)")
                    }
                }
            }
            Color.clear.frame(height: 20)
        } else {
            if let forYou {
                ForYouSection(forYou: forYou, opening: opening, addKey: { addingKey = true }) { pick in
                    Task { await open(pick.target, id: pick.id) }
                }
            }
            if forYou?.picks.isEmpty != false {
                Companion(pose: .searching, motion: .sway, size: 140)
                    .frame(height: 140)
                    .frame(maxWidth: .infinity).padding(.top, 20)
            }
            VStack(alignment: .leading, spacing: 12) {
                Text("Try").roundedFont(22, .heavy).foregroundStyle(Palette.ink)
                FlowChips(items: ["ai", "web dev", "history", "apple", "design", "comedy", "security", "business"]) { query = $0 }
            }
            .padding(.horizontal, 20).padding(.top, 24)
        }
    }

    private func sectionHeader(_ title: String, count: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).roundedFont(22, .heavy).foregroundStyle(Palette.ink)
            Spacer()
            Text(count).textFont(13.5, .semibold).foregroundStyle(Palette.ink2)
        }
        .padding(.horizontal, 20).padding(.top, 20).padding(.bottom, 4)
        // Title and count side by side: stops at the biggest standard text size.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    /// The shows' header, with the order menu in place of a plain count.
    private func showsHeader(count: Int) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Apple Podcasts").roundedFont(22, .heavy).foregroundStyle(Palette.ink)
            Spacer()
            Menu {
                Picker("Order", selection: $order.animation(.snappy)) {
                    ForEach(SearchOrder.allCases, id: \.self) { Text($0.label).tag($0) }
                }
            } label: {
                HStack(spacing: 3) {
                    Text("\(count) · \(order.label)")
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .bold))
                }
                .textFont(13.5, .semibold).foregroundStyle(Palette.ink2)
            }
            .accessibilityIdentifier("discover.order")
        }
        .padding(.horizontal, 20).padding(.top, 20).padding(.bottom, 4)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    private func episodeRow(_ e: EpisodeSearchResult) -> some View {
        let details = [e.showTitle, e.pubDate.map { Format.relativeDate($0) }, e.duration.map { Format.duration($0) }].compactMap { $0 }
        return HStack(spacing: 12) {
            ArtworkView(title: e.showTitle, artworkURL: e.artworkURL, size: 48, cornerRadius: 10)
            VStack(alignment: .leading, spacing: 2) {
                Text(e.title).textFont(15.5, .bold).foregroundStyle(Palette.ink).lineLimit(2)
                Text(details.joined(separator: " · ")).textFont(13).foregroundStyle(Palette.ink2).lineLimit(1)
            }
            Spacer(minLength: 4)
            if opening == e.id {
                ProgressView().tint(Palette.tomato)
            } else {
                Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.ink3)
            }
        }
        .padding(.leading, 12).padding(.trailing, 14).padding(.vertical, 10)
        .contentShape(Rectangle())
        .onTapGesture { Task { await open(.episode(e), id: e.id) } }
    }

    /// Shows and episodes you don't follow are fetched first, then open like any other page.
    private func open(_ target: DiscoverTarget, id: String) async {
        guard opening == nil else { return }
        opening = id
        defer { opening = nil }
        guard let opened = await store.open(target) else {
            if case .episode = target { show("Couldn't open that episode") } else { show("Couldn't open that show") }
            return
        }
        focused = false
        if let episodeId = opened.episodeId {
            app.push(.episode(episodeId))
        } else {
            app.push(.podcast(opened.podcastId))
        }
    }

    private func resultRow(_ r: SearchResult) -> some View {
        let following = store.isFollowing(feedURL: r.feedURL)
        return HStack(spacing: 12) {
            ArtworkView(title: r.title, artworkURL: r.artworkURL, size: 56, cornerRadius: 12)
            VStack(alignment: .leading, spacing: 1) {
                Text(r.title).textFont(16, .bold).foregroundStyle(Palette.ink).lineLimit(1)
                Text(r.author).textFont(13).foregroundStyle(Palette.ink2).lineLimit(1)
                // How fresh the show is, which tells apart shows with the same name.
                let freshness = [r.latestEpisodeAt.map { Format.episodeAge($0) },
                                 r.episodeCount.map { $0 == 1 ? "1 episode" : "\($0) episodes" }].compactMap { $0 }
                if !freshness.isEmpty {
                    Text(freshness.joined(separator: " · ")).textFont(12.5).foregroundStyle(Palette.ink3).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if opening == r.id { ProgressView().tint(Palette.tomato) }
            Button {
                if following {
                    if let id = store.podcastId(feedURL: r.feedURL) { app.push(.podcast(id)) }
                } else {
                    withAnimation(.snappy) { store.subscribe(r) }
                    followed += 1
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: following ? "checkmark" : "plus").font(.system(size: 13, weight: .heavy))
                    Text(following ? "Following" : "Follow")
                }
                .roundedFont(14, .heavy)
                .foregroundStyle(following ? Palette.fern : Palette.onTomato)
                .padding(.horizontal, 14).frame(height: 36)
                .background { if following { Capsule().fill(Palette.fern.opacity(0.12)) } else { Color.clear.raised(Capsule(), fill: Palette.chipOn) } }
                .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.pressable)
            // Its whole label, always: the show's name gives way instead.
            .fixedSize()
            .accessibilityIdentifier("discover.follow.\(r.id)")
        }
        .padding(.leading, 12).padding(.trailing, 12).padding(.vertical, 10)
        .contentShape(Rectangle())
        .onTapGesture { Task { await open(.show(r), id: r.id) } }
    }

    // MARK: Add by URL

    private var urlCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: "link").font(.system(size: 18, weight: .bold)).foregroundStyle(Palette.onTomato)
                    .frame(width: 44, height: 44)
                    .background(Palette.chipOn, in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text("Add by URL").textFont(16, .bold).foregroundStyle(Palette.ink)
                    switch clipboard {
                    case let .link(url):
                        Text("Found on your clipboard:").textFont(12.5).foregroundStyle(Palette.ink2)
                        Text(displayURL(url)).monoFont(12).foregroundStyle(Palette.ink).lineLimit(1).truncationMode(.tail)
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(Palette.wash, in: RoundedRectangle(cornerRadius: 4))
                    case .hasLink:
                        Text("There's a link on your clipboard").textFont(12.5).foregroundStyle(Palette.ink2)
                    case .none:
                        Text("RSS, Apple Podcasts or Overcast links. Private feeds too.").textFont(12.5).foregroundStyle(Palette.ink2)
                    }
                }
                Spacer(minLength: 4)
                if clipboard != .none {
                    PoddleButton(title: adding ? "Adding…" : "Paste", kind: .primary) { Task { await pasteFromClipboard() } }
                        .fixedSize()
                        .disabled(adding)
                        .accessibilityIdentifier("discover.paste")
                } else {
                    PoddleButton(title: showManual ? "Close" : "Type", kind: .quiet) { withAnimation(.snappy) { showManual.toggle() } }
                        .fixedSize()
                        .accessibilityIdentifier("discover.type")
                }
            }
            if showManual {
                HStack(spacing: 8) {
                    TextField("https://…", text: $manualURL)
                        .monoFont(13)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                        .padding(.horizontal, 12).frame(height: 40)
                        .well(Capsule())
                        .onSubmit { Task { await add(manualURL) } }
                        .disabled(adding)
                        .accessibilityIdentifier("discover.urlField")
                    PoddleButton(title: adding ? "Adding…" : "Add", kind: .primary) { Task { await add(manualURL) } }.fixedSize()
                        .disabled(adding)
                        .accessibilityIdentifier("discover.add")
                }
            }
        }
        .padding(.leading, 14).padding(.trailing, 12).padding(.vertical, 14)
        .cloudCard()
        .padding(.horizontal, 16)
    }

    private func displayURL(_ s: String) -> String {
        s.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "")
    }

    private func checkClipboard() async {
        if let fake = app.fakeClipboard { clipboard = .link(fake); return }
        #if os(iOS)
        let pb = UIPasteboard.general
        guard pb.hasURLs || pb.hasStrings else { clipboard = .none; return }
        // Detecting a pattern doesn't trigger the paste prompt; reading does, so we wait for a tap.
        let patterns = (try? await pb.detectedPatterns(for: [\.probableWebURL])) ?? []
        clipboard = pb.hasURLs || patterns.contains(\.probableWebURL) ? .hasLink : .none
        #else
        if let s = NSPasteboard.general.string(forType: .string), s.hasPrefix("http") { clipboard = .link(s) } else { clipboard = .none }
        #endif
    }

    private func pasteFromClipboard() async {
        var url: String?
        if case let .link(s) = clipboard { url = s }
        #if os(iOS)
        if url == nil { url = UIPasteboard.general.url?.absoluteString ?? UIPasteboard.general.string }
        #endif
        guard let url, !url.isEmpty else {
            // They said no to the paste prompt (or it's empty). Paste used to do nothing here, and
            // with "Type" swapped out for it there was no way left to enter a link.
            withAnimation(.snappy) {
                clipboard = .none
                showManual = true
            }
            show("Couldn't read the clipboard. Paste or type the link here.")
            return
        }
        await add(url)
    }

    private func add(_ url: String) async {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !adding else { return }
        adding = true
        defer { adding = false }
        // Token-in-URL feeds are private: never sent to directory lookups or shown on share cards.
        let isPrivate = trimmed.contains("token=") || trimmed.contains("@") || trimmed.contains("/private")
        let found: SearchResult?
        do {
            found = try await store.resolve(url: trimmed)
        } catch let error as TransportError where error.userMessage != nil {
            // The server's reason, e.g. "Couldn't reach feeds.example.com. Try again later."
            // (PODDLE-E). Long enough to need longer than the usual 2 seconds to read.
            show(error.userMessage!, for: 4)
            return
        } catch {
            found = nil
        }
        if let found {
            if store.isFollowing(feedURL: found.feedURL) {
                show("Already following \(found.title)")
            } else {
                store.subscribe(found, isPrivate: isPrivate)
                show("Following \(found.title)")
                followed += 1
            }
            manualURL = ""
            showManual = false
            clipboard = .none
        } else {
            show("Couldn't find a feed at that link")
        }
    }

    private func show(_ message: String, for seconds: Double = 2) {
        withAnimation(.spring) { toast = message }
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            withAnimation { toast = nil }
        }
    }

    @ViewBuilder private var toastView: some View {
        if let toast {
            Text(toast).textFont(14.5, .bold).foregroundStyle(Palette.inverseInk)
                .padding(.horizontal, 18).padding(.vertical, 11)
                .background(Palette.inverse, in: Capsule())
                .floatShadow(8, y: 4, opacity: 0.25)
                .accessibilityIdentifier("discover.toast")
                .padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}

/// Wrapping row of suggestion chips.
private struct FlowChips: View {
    var items: [String]
    var onTap: (String) -> Void
    var body: some View {
        FlowLayout(spacing: 8) {
            ForEach(items, id: \.self) { item in
                Chip(title: item, count: nil, isOn: false) { onTap(item) }
                    .accessibilityIdentifier("discover.suggestion.\(item)")
            }
        }
    }
}

struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? 360, subviews: subviews).size
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(width: bounds.width, subviews: subviews)
        for (i, p) in result.points.enumerated() {
            subviews[i].place(at: CGPoint(x: bounds.minX + p.x, y: bounds.minY + p.y), proposal: .unspecified)
        }
    }
    private func arrange(width: CGFloat, subviews: Subviews) -> (points: [CGPoint], size: CGSize) {
        var points: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, maxX: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x + size.width > width && x > 0 { x = 0; y += rowH + spacing; rowH = 0 }
            points.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            maxX = max(maxX, x)
            rowH = max(rowH, size.height)
        }
        return (points, CGSize(width: maxX, height: y + rowH))
    }
}
