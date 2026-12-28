import Foundation

/// Device files belonging to one raw auth subject on one deployment. Shared episode IDs must
/// never make media or listening reports available to the next person using this device.
public struct LocalAccountFiles: Sendable, Hashable {
    public let userId: String?
    public let deploymentURL: URL
    private let supportOverride: URL?
    private let cacheOverride: URL?
    private var supportRoot: URL { supportOverride ?? URL.applicationSupportDirectory }
    private var cacheRoot: URL { cacheOverride ?? URL.cachesDirectory }
    private var deploymentFolder: URL {
        supportOverride.map { $0.appending(path: "Poddle", directoryHint: .isDirectory).appending(path: LiveConfig(deploymentURL: deploymentURL).deploymentName, directoryHint: .isDirectory) }
            ?? LiveDisk.deploymentFolder(deploymentURL)
    }
    public var ownerKey: String { deploymentURL.absoluteString + "/" + (userId ?? "signed-out") }
    public var directory: URL { deploymentFolder.appending(path: userId ?? ".signed-out", directoryHint: .isDirectory) }
    public var downloadsDirectory: URL { directory.appending(path: "Downloads", directoryHint: .isDirectory) }
    public var sessionsURL: URL { directory.appending(path: "pending-sessions.json") }
    public var retirementURL: URL? { userId.map { deploymentFolder.appending(path: ".retired/\($0)") } }
    public var artworkDirectory: URL {
        cacheRoot.appending(path: "Poddle", directoryHint: .isDirectory)
            .appending(path: LiveConfig(deploymentURL: deploymentURL).deploymentName, directoryHint: .isDirectory)
            .appending(path: userId ?? ".signed-out", directoryHint: .isDirectory)
            .appending(path: "Artwork", directoryHint: .isDirectory)
    }
    public init(userId: String?, deploymentURL: URL, applicationSupportDirectory: URL? = nil, cachesDirectory: URL? = nil) {
        self.userId = userId; self.deploymentURL = deploymentURL
        supportOverride = applicationSupportDirectory; cacheOverride = cachesDirectory
    }

    private var legacyMediaFiles: [(URL, URL)] { get throws {
        let sessions = supportRoot.appending(path: "pending-sessions.json")
        return try [
            (supportRoot.appending(path: "Downloads", directoryHint: .isDirectory), downloadsDirectory),
            (sessions, sessionsURL),
            (cacheRoot.appending(path: "Artwork", directoryHint: .isDirectory), artworkDirectory),
        ] + SessionForwarder.movedAside(from: sessions).map { ($0, directory.appending(path: $0.lastPathComponent)) }
    } }
    private var legacyFiles: [(URL, URL)] { get throws {
        try legacyMediaFiles + ["cache.json", "outbox.json"].map { (deploymentFolder.appending(path: $0), directory.appending(path: $0)) }
    } }

    private func legacyContentExists() throws -> Bool {
        let files = FileManager.default
        for (old, _) in try legacyFiles {
            do {
                if try old.resourceValues(forKeys: [.isDirectoryKey]).isDirectory != true { return true }
                if try !files.contentsOfDirectory(at: old, includingPropertiesForKeys: nil).isEmpty { return true }
            } catch where isMissingFile(error) { continue }
        }
        return false
    }

    /// Everyone with a folder on this device for this deployment.
    func accountIds() -> [String] {
        let items = (try? FileManager.default.contentsOfDirectory(at: deploymentFolder, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? []
        return items.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }.map(\.lastPathComponent)
    }

    /// For someone who'd signed out when they updated: if theirs is the only account this device has
    /// had, the old files are theirs. This version gives an account a Downloads folder as it signs in,
    /// so one that has it may belong to someone new.
    func claimLegacyFilesForOnlyAccount(ownership: LegacyFileOwnership) throws {
        let ids = accountIds()
        // A deleted account's marker means someone else has been here too.
        let anyDeleted = FileManager.default.fileExists(atPath: deploymentFolder.appending(path: ".retired").path(percentEncoded: false))
        guard ids.count == 1, !anyDeleted, try legacyContentExists(), try ownership.owner() == nil else { return }
        let only = LocalAccountFiles(userId: ids[0], deploymentURL: deploymentURL, applicationSupportDirectory: supportOverride, cachesDirectory: cacheOverride)
        guard !FileManager.default.fileExists(atPath: only.downloadsDirectory.path(percentEncoded: false)) else { return }
        ownership.noteOriginalOwner(only.ownerKey)
        _ = try ownership.claim(only.ownerKey)
    }

    /// Settles whose the old files are without moving them, for when what proves it is about to go.
    func claimLegacyFiles(for owner: String, ownership: LegacyFileOwnership) throws {
        guard try legacyContentExists() else { return }
        _ = try ownership.claim(owner)
    }

    /// The old app used global media paths. Claim them once, before moving anything, so a
    /// partially interrupted migration can only resume for that same person.
    public func adoptLegacyFiles(ownership: LegacyFileOwnership = .shared) throws {
        guard userId != nil, try legacyContentExists() else { return }
        guard try ownership.claim(ownerKey) else { return }
        try LiveDisk(directory: directory, retirementURL: retirementURL).adoptPreAccountFiles(from: deploymentFolder)
        for (old, new) in try legacyMediaFiles {
            do { try Self.move(old, into: new) }
            catch where isMissingFile(error) { continue }
        }
    }

    public func eraseLegacyFilesIfOwned(ownership: LegacyFileOwnership = .shared) throws {
        // Nothing left from before accounts: no claim to read, so a broken claim store can't block cleanup.
        guard try legacyContentExists() else { return }
        let known: String?
        do { known = try ownership.owner() } catch {
            // An unreadable or conflicting claim only blocks the original owner, whose files
            // these may be. Anyone else's cleanup carries on with its own files.
            guard ownership.isOriginalOwner(ownerKey) else { return }
            throw error
        }
        if let known, known != ownerKey { return }
        // A missing claim is not proof of absence. The original owner (noted from the saved
        // session or the cleanup journal) retries its claim and stays pending until it lands.
        // Anyone else leaves unclaimed files alone: they were never this account's, and
        // throwing here would skip this account's own erasure on every retry.
        if known == nil {
            guard ownership.isOriginalOwner(ownerKey) else { return }
            guard try ownership.claim(ownerKey) else { throw CocoaError(.fileReadNoPermission) }
        }
        let files = FileManager.default
        for (old, _) in try legacyFiles {
            do { try files.removeItem(at: old) }
            catch where isMissingFile(error) { continue }
        }
    }

    /// The folders from before accounts had their own, if they're this account's and never moved.
    public func ownedLegacyFolders(ownership: LegacyFileOwnership = .shared) -> [URL] {
        guard ownership.isKnownOwner(ownerKey), let old = try? legacyMediaFiles.map(\.0) else { return [] }
        return old.filter(\.hasDirectoryPath)
    }

    private static func move(_ old: URL, into new: URL) throws {
        let files = FileManager.default
        try files.createDirectory(at: new.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !files.fileExists(atPath: new.path(percentEncoded: false)) { try files.moveItem(at: old, to: new); return }
        let isDirectory = (try old.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true
        if isDirectory {
            // The list of downloads last: without it nothing would know about a file that moves later.
            let children = try files.contentsOfDirectory(at: old, includingPropertiesForKeys: nil)
                .sorted { $0.lastPathComponent != "downloads.json" && $1.lastPathComponent == "downloads.json" }
            for child in children { try move(child, into: new.appending(path: child.lastPathComponent)) }
            try files.removeItem(at: old)
        } else if ["downloads.json", "pending-sessions.json"].contains(old.lastPathComponent) {
            try mergeRecords(old, into: new)
        } else {
            // Current owner-scoped files are authoritative after an interrupted adoption.
            try files.removeItem(at: old)
        }
    }

    /// A first try at adopting failed and the app has started new records since. Both files are JSON
    /// objects keyed by id, so they become one, the newer record winning. Except over a finished
    /// download: its file is moving too, and nothing else would know it's there.
    private static func mergeRecords(_ old: URL, into new: URL) throws {
        let data = try Data(contentsOf: old)
        guard let older = try? JSONDecoder().decode([String: JSONValue].self, from: data) else {
            // Unreadable: kept beside the new one, so it goes when its owner does.
            let aside = new.deletingPathExtension().appendingPathExtension("unreadable-\(UUID().uuidString).json")
            try FileManager.default.moveItem(at: old, to: aside)
            return
        }
        let newer = try JSONDecoder().decode([String: JSONValue].self, from: Data(contentsOf: new))
        let merged = older.merging(newer) { older, newer in older["state"] == "done" && newer["state"] != "done" ? older : newer }
        try JSONEncoder().encode(merged).write(to: new, options: .atomic)
        try FileManager.default.removeItem(at: old)
    }
}
