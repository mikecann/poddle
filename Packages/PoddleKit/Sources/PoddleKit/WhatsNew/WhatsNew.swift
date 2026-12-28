import Foundation

// The What's new tour's data and rules. The release notes are `whats-new.json` in this package,
// one entry per app version. Feature requests that shipped on Chef (Seth's feedback board) since
// you last looked go on the end as pages of their own. Everything here is plain values, so the
// tests check every rule without the app.

/// One app version's notes: a page per change, and maybe a web page with the rest.
public struct WhatsNewRelease: Decodable, Equatable, Sendable {
    public var version: String
    public var detailsUrl: URL?
    public var pages: [WhatsNewPage]

    private enum CodingKeys: String, CodingKey { case version, detailsUrl, pages }

    public init(version: String, detailsUrl: URL? = nil, pages: [WhatsNewPage]) {
        self.version = version
        self.detailsUrl = detailsUrl
        self.pages = pages
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(String.self, forKey: .version)
        // null or "" means there's no page to link to.
        detailsUrl = try container.decodeIfPresent(String.self, forKey: .detailsUrl)
            .flatMap { $0.isEmpty ? nil : URL(string: $0) }
        pages = try container.decode([WhatsNewPage].self, forKey: .pages)
    }
}

/// One change: its picture, a short title and a line or two on what changed.
public struct WhatsNewPage: Decodable, Equatable, Sendable {
    /// Which little Poddle scene goes above the words. Each is drawn in code.
    public enum Art: String, Decodable, Sendable {
        /// Up Next rows with their age pills popping in.
        case episodeAges
        /// Up Next rows with the queue order menu.
        case queueOrder
        /// Two phones, an episode going from both.
        case twoPhones
        /// The lightbulb and a cheering Poddle: something someone asked for on Chef.
        case request

        /// An art kind this version doesn't know draws as the plain one.
        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Art(rawValue: raw) ?? .request
        }
    }

    public var art: Art
    public var title: String
    public var text: String

    public init(art: Art, title: String, text: String) {
        self.art = art
        self.title = title
        self.text = text
    }
}

/// A `chef:whatsNew` row: a feature request that shipped, in the words Mike wrote for it.
public struct ChefShippedRequest: Decodable, Equatable, Sendable {
    public var id: String
    public var text: String
    public var shippedAtMs: Double

    private enum CodingKeys: String, CodingKey {
        case id, text
        case shippedAtMs = "at"
    }

    public init(id: String, text: String, shippedAtMs: Double) {
        self.id = id
        self.text = text
        self.shippedAtMs = shippedAtMs
    }
}

/// What a tour shows, and what seeing it covers.
public struct WhatsNewTour: Equatable, Sendable, Identifiable {
    public let id = UUID()
    public var pages: [WhatsNewPage]
    public var detailsUrl: URL?
    /// The newest shipped time (the server's) of the Chef requests on it. Closing the tour marks
    /// Chef seen up to here. Nil when there were none, or Chef didn't answer.
    public var chefSeenUpToMs: Double?
    /// How many of `pages` came from Chef. They're the last ones.
    public var chefPageCount: Int

    public init(pages: [WhatsNewPage], detailsUrl: URL? = nil, chefSeenUpToMs: Double? = nil, chefPageCount: Int = 0) {
        self.pages = pages
        self.detailsUrl = detailsUrl
        self.chefSeenUpToMs = chefSeenUpToMs
        self.chefPageCount = chefPageCount
    }

    /// The release's pages on their own, or nil when there are none.
    public var withoutChefPages: WhatsNewTour? {
        let pages = pages.dropLast(chefPageCount)
        return pages.isEmpty ? nil : WhatsNewTour(pages: Array(pages), detailsUrl: detailsUrl)
    }
}

/// What this device has already been shown, kept in UserDefaults.
public struct WhatsNewSeen: Codable, Equatable, Sendable {
    /// The app version whose notes were last seen. Nil on a device that had Poddle before the
    /// tour existed, so the first tour still shows.
    public var version: String?
    /// Chef requests that shipped up to here have been seen (ms since 1970).
    public var chefShippedAtMs: Double?

    public init(version: String?, chefShippedAtMs: Double?) {
        self.version = version
        self.chefShippedAtMs = chefShippedAtMs
    }
}

public enum WhatsNewRules {
    /// The title on a shipped Chef request's page.
    public static let chefTitle = "You asked for this"
    /// Where ChefKit kept the last time its own What's new sheet was seen (ms since 1970).
    public static let chefKitSeenKey = "ChefKit.whatsNewSeen.chef"

    public static func listReleases(from data: Data) -> [WhatsNewRelease] {
        struct File: Decodable { var releases: [WhatsNewRelease] }
        return (try? JSONDecoder().decode(File.self, from: data))?.releases ?? []
    }

    /// -1, 0 or 1, comparing dotted versions by number: 1.0.10 is after 1.0.9, and 1.1 is 1.1.0.
    public static func compareVersions(_ a: String, _ b: String) -> Int {
        let left = a.split(separator: ".").map { Int($0) ?? 0 }
        let right = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(left.count, right.count) {
            let l = i < left.count ? left[i] : 0
            let r = i < right.count ? right[i] : 0
            if l != r { return l < r ? -1 : 1 }
        }
        return 0
    }

    /// The newest release this app version has, for Settings' "What's new".
    public static func findLatestRelease(in releases: [WhatsNewRelease], appVersion: String) -> WhatsNewRelease? {
        releases
            .filter { compareVersions($0.version, appVersion) <= 0 && !$0.pages.isEmpty }
            .max { compareVersions($0.version, $1.version) < 0 }
    }

    /// The newest release this app version has, if it's newer than the one last seen.
    public static func findUnseenRelease(in releases: [WhatsNewRelease], appVersion: String, seenVersion: String?) -> WhatsNewRelease? {
        guard let latest = findLatestRelease(in: releases, appVersion: appVersion) else { return nil }
        guard let seenVersion else { return latest }
        return compareVersions(latest.version, seenVersion) > 0 ? latest : nil
    }

    /// A page for each request that shipped after `seenAtMs`, oldest first, once each.
    public static func listChefPages(_ requests: [ChefShippedRequest], after seenAtMs: Double) -> [WhatsNewPage] {
        var ids = Set<String>()
        return requests
            .filter { $0.shippedAtMs > seenAtMs }
            .sorted { $0.shippedAtMs < $1.shippedAtMs }
            .compactMap { request in
                let text = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty, ids.insert(request.id).inserted else { return nil }
                return WhatsNewPage(art: .request, title: chefTitle, text: text)
            }
    }

    /// The newest shipped time among the requests after `seenAtMs`: how far closing the tour
    /// marks Chef seen. The server's times, never this device's clock, which can be off either way.
    public static func findChefSeenUpTo(_ requests: [ChefShippedRequest], after seenAtMs: Double) -> Double? {
        requests.map(\.shippedAtMs).filter { $0 > seenAtMs }.max()
    }

    /// The release's pages then Chef's, or nil when there's nothing to show.
    public static func findTour(release: WhatsNewRelease?, chefPages: [WhatsNewPage], chefSeenUpToMs: Double?) -> WhatsNewTour? {
        let pages = (release?.pages ?? []) + chefPages
        guard !pages.isEmpty else { return nil }
        return WhatsNewTour(pages: pages, detailsUrl: release?.detailsUrl, chefSeenUpToMs: chefSeenUpToMs, chefPageCount: chefPages.count)
    }

    /// What counts as seen the first time the tour looks on this device. A fresh install has seen
    /// everything up to now. A device that had Poddle before the tour has seen no release notes
    /// yet, and whatever ChefKit's own sheet last showed.
    public static func getSeenAtLaunch(stored: WhatsNewSeen?, chefKitSeenAtMs: Double?, isFreshInstall: Bool,
                                       appVersion: String, nowMs: Double) -> WhatsNewSeen {
        if let stored { return stored }
        if isFreshInstall { return WhatsNewSeen(version: appVersion, chefShippedAtMs: nowMs) }
        return WhatsNewSeen(version: nil, chefShippedAtMs: chefKitSeenAtMs ?? nowMs)
    }

    /// Seen once a tour's closed: this version's notes, and Chef's up to the newest it showed.
    /// Neither ever goes backwards.
    public static func getSeenAfterDismissing(_ tour: WhatsNewTour, seen: WhatsNewSeen, appVersion: String) -> WhatsNewSeen {
        var next = seen
        if next.version.map({ compareVersions(appVersion, $0) > 0 }) ?? true { next.version = appVersion }
        if let upToMs = tour.chefSeenUpToMs {
            next.chefShippedAtMs = max(upToMs, seen.chefShippedAtMs ?? 0)
        }
        return next
    }
}
