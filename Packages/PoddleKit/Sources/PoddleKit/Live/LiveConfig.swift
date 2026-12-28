import Foundation
import Security

/// Which deployment to talk to. Who's signed in is `Account`'s business.
public struct LiveConfig: Sendable, Hashable {
    public var deploymentURL: URL
    /// Set when the site isn't the `.convex.cloud` address's `.convex.site` twin (a local backend).
    private var explicitSiteURL: URL?

    public init(deploymentURL: URL, siteURL: URL? = nil) {
        self.deploymentURL = deploymentURL
        explicitSiteURL = siteURL
    }

    /// `https://<name>.<region>.convex.site`, where HTTP actions (and Convex Auth's sign-in pages) live.
    public var siteURL: URL {
        if let explicitSiteURL { return explicitSiteURL }
        guard var parts = URLComponents(url: deploymentURL, resolvingAgainstBaseURL: false),
              let host = parts.host, host.hasSuffix(".convex.cloud") else { return deploymentURL }
        parts.host = String(host.dropLast(".convex.cloud".count)) + ".convex.site"
        return parts.url ?? deploymentURL
    }

    /// "striped-turtle-260"
    public var deploymentName: String {
        deploymentURL.host()?.split(separator: ".").first.map(String.init) ?? deploymentURL.absoluteString
    }
}

/// The build's deployment (Info.plist `PoddleConvexURL`, from Config/Debug.xcconfig or
/// Release.xcconfig) and this install's device ID.
public enum LiveConfigStore {
    private static let service = "com.mikecann.poddle.connection"

    /// The build's own deployment.
    public static func bundled(_ bundle: Bundle = .main) -> LiveConfig? {
        guard let raw = bundle.object(forInfoDictionaryKey: "PoddleConvexURL") as? String else { return nil }
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !t.hasPrefix("$("), let url = URL(string: t), url.host() != nil else { return nil }
        return LiveConfig(deploymentURL: url)
    }

    /// A stable ID for this install, for `deviceId` on positions and device registration.
    public static func deviceId() -> String {
        if let id = Keychain.read(service: service, account: "deviceId") { return id }
        let id = UUID().uuidString
        Keychain.write(service: service, account: "deviceId", id)
        // The API token used to live here too; it's gone now accounts sign in.
        for old in ["token", "seedToken", "url", "seedURL", "manual"] { Keychain.delete(service: service, account: old) }
        return id
    }
}

/// Generic-password Keychain items, readable after the first unlock so background work can sync.
enum Keychain {
    private static func query(_ service: String, _ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    static func readData(service: String, account: String) -> Data? {
        try? readDataChecked(service: service, account: account)
    }

    static func readDataChecked(service: String, account: String) throws -> Data? {
        var q = query(service, account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        return out as? Data
    }

    static func read(service: String, account: String) -> String? {
        readData(service: service, account: account).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func write(service: String, account: String, _ value: String) {
        writeData(service: service, account: account, Data(value.utf8))
    }

    static func writeData(service: String, account: String, _ data: Data) {
        try? writeDataChecked(service: service, account: account, data)
    }

    static func writeDataChecked(service: String, account: String, _ data: Data) throws {
        var status = SecItemUpdate(query(service, account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var q = query(service, account)
            q[kSecValueData as String] = data
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            status = SecItemAdd(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    static func delete(service: String, account: String) { SecItemDelete(query(service, account) as CFDictionary) }
}
