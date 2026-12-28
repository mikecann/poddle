import Foundation

public protocol LegacyOwnerStore: Sendable {
    func load() throws -> String?
    func save(_ owner: String) throws
}

public struct FileLegacyOwnerStore: LegacyOwnerStore {
    public let url: URL
    public init(url: URL = URL.applicationSupportDirectory.appending(path: "poddle-legacy-file-owner.json")) { self.url = url }
    public func load() throws -> String? {
        do { return try JSONDecoder().decode(String.self, from: Data(contentsOf: url)) }
        catch where isMissingFile(error) { return nil }
    }
    public func save(_ owner: String) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(owner).write(to: url, options: .atomic)
    }
}

func isMissingFile(_ error: Error) -> Bool {
    guard let error = error as? CocoaError else { return false }
    return error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile
}

public struct KeychainLegacyOwnerStore: LegacyOwnerStore {
    private static let service = "com.mikecann.poddle.legacy-file-owner"
    public init() {}
    public func load() throws -> String? {
        guard let data = try Keychain.readDataChecked(service: Self.service, account: "owner") else { return nil }
        return try JSONDecoder().decode(String.self, from: data)
    }
    public func save(_ owner: String) throws {
        try Keychain.writeDataChecked(service: Self.service, account: "owner", JSONEncoder().encode(owner))
    }
    #if DEBUG
    public func deleteForTesting() { Keychain.delete(service: Self.service, account: "owner") }
    #endif
}

/// The original signed-in session can establish ownership of pre-account media once. A new
/// sign-in cannot claim unresolved files, even if the first disk claim failed or was corrupted.
public final class LegacyFileOwnership: @unchecked Sendable {
    public static let shared = LegacyFileOwnership(primary: FileLegacyOwnerStore(), fallback: KeychainLegacyOwnerStore())
    private let lock = NSLock()
    private let primary: any LegacyOwnerStore
    private let fallback: any LegacyOwnerStore
    private var originalOwner: String?

    public init(primary: any LegacyOwnerStore, fallback: any LegacyOwnerStore) { self.primary = primary; self.fallback = fallback }

    public func noteOriginalOwner(_ owner: String) {
        lock.withLock { if originalOwner == nil { originalOwner = owner } }
    }

    public func owner() throws -> String? { try lock.withLock { try readOwner() } }
    public func isOriginalOwner(_ owner: String) -> Bool {
        lock.withLock {
            do { return try readOwner().map { $0 == owner } ?? (originalOwner == owner) }
            catch { return originalOwner == owner }
        }
    }

    /// Whether the files are certainly theirs, even if a full disk has kept their claim from being saved.
    func isKnownOwner(_ owner: String) -> Bool {
        lock.withLock { (try? readOwner() ?? originalOwner) == owner }
    }

    public func claim(_ owner: String) throws -> Bool {
        try lock.withLock {
            if let existing = try readOwner() { return existing == owner }
            guard originalOwner == owner else { throw CocoaError(.fileReadNoPermission) }
            var saved = false
            do { try primary.save(owner); saved = true } catch {}
            do { try fallback.save(owner); saved = true } catch {}
            guard saved else { throw CocoaError(.fileWriteUnknown) }
            return true
        }
    }

    private func readOwner() throws -> String? {
        var first: String?
        var second: String?
        var firstError: Error?
        var secondError: Error?
        do { first = try primary.load() } catch { firstError = error }
        do { second = try fallback.load() } catch { secondError = error }
        if let first, let second, first != second { throw CocoaError(.fileReadCorruptFile) }
        if let owner = first ?? second { return owner }
        if let error = firstError ?? secondError { throw error }
        return nil
    }
}
