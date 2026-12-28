import Foundation
import Observation

/// Session tokens from Convex Auth, plus who they belong to.
public struct AuthSession: Codable, Sendable, Hashable {
    public var accessToken: String
    /// Milliseconds since 1970, as Convex Auth sends them.
    public var accessTokenExpiresAt: Double
    public var refreshToken: String
    public var refreshTokenExpiresAt: Double
    public var userId: String
    public var name: String?
    public var email: String?
    /// Their Google photo. Apple doesn't give one.
    public var picture: String?
    /// Recovery metadata survives a full/read-only journal volume without making credentials active.
    public var cleanupRecovery: [AccountCleanup]?
    public var signedOutForRecovery: Bool?
    /// Missing only on sessions saved by the app that still used global media directories.
    public var legacyMigrationEligible: Bool?

    public init(accessToken: String, accessTokenExpiresAt: Double, refreshToken: String, refreshTokenExpiresAt: Double,
                userId: String, name: String? = nil, email: String? = nil, picture: String? = nil) {
        self.accessToken = accessToken; self.accessTokenExpiresAt = accessTokenExpiresAt
        self.refreshToken = refreshToken; self.refreshTokenExpiresAt = refreshTokenExpiresAt
        self.userId = userId; self.name = name; self.email = email; self.picture = picture
    }

    /// A recovery-only record needs the raw owner and deletion capability, never credentials or
    /// a profile. Keep its Codable shape readable by older saved-session decoders.
    fileprivate mutating func redactForRecovery() {
        accessToken = ""; accessTokenExpiresAt = 0
        refreshToken = ""; refreshTokenExpiresAt = 0
        name = nil; email = nil; picture = nil
        legacyMigrationEligible = false
    }
}

/// Hands the Convex client a fresh access token. `Account` is the real one.
public protocol AuthTokenSource: AnyObject, Sendable {
    /// The current access token, refreshed first if it's about to run out (or `forceRefresh`).
    /// Nil when signed out.
    func accessToken(forceRefresh: Bool) async -> String?
    /// Reconciles a server refusal for this person. True means personal work must stop.
    func sessionRejected(_ error: TransportError, userId: String) async -> Bool
    /// Called when the connection is created, before it can suspend or the account can change.
    func connectionTokenSource(userId: String) -> any AuthTokenSource
    func retireConnection()
    var connectionIsActive: Bool { get }
}

public extension AuthTokenSource {
    func sessionRejected(_ error: TransportError, userId: String) async -> Bool { false }
    func connectionTokenSource(userId: String) -> any AuthTokenSource { ConnectionTokenSource(source: self, userId: userId) }
    func retireConnection() {}
    var connectionIsActive: Bool { true }
}

/// Where the session is kept between launches. The Keychain, or memory in tests.
public protocol SessionStore: Sendable {
    func load() -> AuthSession?
    func save(_ session: AuthSession)
    func delete()
}

/// The session in the Keychain, one per deployment so dev and prod never mix.
public struct KeychainSessionStore: SessionStore {
    let account: String
    static let service = "com.mikecann.poddle.session"
    public init(deployment: LiveConfig) { account = deployment.deploymentName }
    public func load() -> AuthSession? {
        Keychain.readData(service: Self.service, account: account).flatMap { try? JSONDecoder().decode(AuthSession.self, from: $0) }
    }
    public func save(_ session: AuthSession) {
        guard let data = try? JSONEncoder().encode(session) else { return }
        Keychain.writeData(service: Self.service, account: account, data)
    }
    public func delete() { Keychain.delete(service: Self.service, account: account) }
}

public enum AccountError: Error, Sendable, Hashable, LocalizedError {
    /// Closed the sign-in sheet.
    case cancelled
    /// Not on the allowlist (`PODDLE_ALLOWED_EMAILS`).
    case inviteOnly(String)
    /// Couldn't reach the deployment.
    case network(String)
    /// The server said no, or sent something unexpected.
    case failed(String)
    /// A definite rejection, as opposed to a lost or malformed response.
    case refused(code: String?, message: String)
    /// iOS wouldn't open the web sign-in sheet at all (with its error code, when it gave one).
    /// Apple's automated check of each submission gets this every time (PODDLE-A). Sign-in
    /// falls back to Safari when it happens.
    case sheetRefused(Int?)

    public var errorDescription: String? {
        switch self {
        case .cancelled: nil
        case let .inviteOnly(m): m
        case let .network(m): "Can't reach Poddle (\(m)). Check your connection and try again."
        case let .failed(m): m
        case let .refused(_, m): m
        case let .sheetRefused(code): "Couldn't open the sign-in page\(code.map { " (\($0))" } ?? ""). Try again."
        }
    }
}

/// Plain request/response calls to Convex's HTTP API (`/api/query`, `/api/mutation`), for
/// signing in and refreshing before the live client has a session.
public protocol ConvexHTTPCalling: Sendable {
    func call(_ kind: String, _ path: String, _ args: [String: JSONValue], token: String?) async throws -> JSONValue
}

public struct ConvexHTTP: ConvexHTTPCalling {
    public let deploymentURL: URL
    private let session: URLSession
    public init(deploymentURL: URL, session: URLSession = .shared) { self.deploymentURL = deploymentURL; self.session = session }

    public func call(_ kind: String, _ path: String, _ args: [String: JSONValue], token: String?) async throws -> JSONValue {
        var request = URLRequest(url: deploymentURL.appending(path: "api/\(kind)"), timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let body: JSONValue = ["path": .string(path), "args": .object(args), "format": "json"]
        request.httpBody = Data(body.jsonString.utf8)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw AccountError.network((error as? URLError).map { "\($0.code.rawValue)" } ?? error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw AccountError.network("No HTTP response") }
        // 560 is Convex's function-error status. Intermediary 4xx/5xx responses do not prove
        // that a transaction was rejected, even if their body happens to be JSON.
        guard (200..<300).contains(http.statusCode) || http.statusCode == 560 else {
            throw AccountError.network("HTTP \(http.statusCode)")
        }
        guard let envelope = try? JSONValue.decode(data) else { throw AccountError.failed("The server sent something unexpected.") }
        if (200..<300).contains(http.statusCode), envelope["status"]?.string == "success", let value = envelope["value"] { return value }
        guard envelope["status"]?.string == "error", let errorMessage = envelope["errorMessage"]?.string, !errorMessage.isEmpty else {
            throw AccountError.failed("The server sent something unexpected.")
        }
        let code = envelope["errorData"]?["code"]?.string
        let message = envelope["errorData"]?["message"]?.string ?? envelope["errorData"]?.string ?? envelope["errorMessage"]?.string
            ?? "Something went wrong signing in. Try again."
        throw code == "inviteOnly" ? AccountError.inviteOnly(message) : AccountError.refused(code: code, message: message)
    }
}

/// Who's signed in, with Convex Auth v2 (Apple, Google, or test sign-in on dev). Keeps the
/// session in the Keychain and refreshes the short-lived access token for the Convex client.
/// The web sign-in sheet itself is the app's job (`SignInSheet`): it gets a page from
/// `startWebSignIn` and hands the code it comes back with to `completeWebSignIn`.
@MainActor
@Observable
public final class Account: AuthTokenSource {
    public enum Provider: String, Sendable {
        case apple = "Apple"
        case google = "Google"
    }

    /// What screens show about who's signed in. Changes on sign-in and sign-out, never on a refresh.
    public struct Profile: Sendable, Hashable {
        public var userId: String
        public var name: String?
        public var email: String?
        public var picture: String?
    }

    public private(set) var profile: Profile?
    public var isSignedIn: Bool { profile != nil }
    public var userId: String? { profile?.userId }
    private var cleanupRecords: [AccountCleanup]
    public var pendingCleanup: [AccountCleanup] { cleanupRecords.filter { $0.phase != .erased } }
    public private(set) var cleanupPersistenceError: String?
    public private(set) var sessionRevision = 0

    @ObservationIgnored public let config: LiveConfig
    @ObservationIgnored private var session: AuthSession? {
        didSet {
            let next = session.map { Profile(userId: $0.userId, name: $0.name, email: $0.email, picture: $0.picture) }
            if next != profile { profile = next }
        }
    }
    @ObservationIgnored private let store: any SessionStore
    @ObservationIgnored private let http: any ConvexHTTPCalling
    @ObservationIgnored private let cleanupStore: any AccountCleanupStore
    @ObservationIgnored private let fallbackCleanupStore: any AccountCleanupStore
    @ObservationIgnored private let legacyOwnership: LegacyFileOwnership?
    /// Where everyone who's signed in on this device keeps their files. Nil in tests that don't look there.
    @ObservationIgnored private let localFiles: LocalAccountFiles?
    @ObservationIgnored private var undurableRetirements = Set<String>()
    @ObservationIgnored private var relyingOnRecoverySession = false
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var refreshing: Task<AuthSession?, Never>?
    @ObservationIgnored nonisolated private let sessionLifetime: AccountSessionLifetime
    @ObservationIgnored private var sessionObservers: [UUID: @MainActor (String?) -> Void] = [:]

    public init(config: LiveConfig, store: (any SessionStore)? = nil, http: (any ConvexHTTPCalling)? = nil,
                cleanupStore: (any AccountCleanupStore)? = nil,
                fallbackCleanupStore: (any AccountCleanupStore)? = nil,
                legacyOwnership: LegacyFileOwnership? = nil, localFiles: LocalAccountFiles? = nil,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.config = config
        self.store = store ?? KeychainSessionStore(deployment: config)
        self.http = http ?? ConvexHTTP(deploymentURL: config.deploymentURL)
        self.cleanupStore = cleanupStore ?? (store == nil ? FileAccountCleanupStore(deployment: config) : MemoryAccountCleanupStore())
        self.fallbackCleanupStore = fallbackCleanupStore ?? (store == nil ? KeychainAccountCleanupStore(deployment: config) : MemoryAccountCleanupStore())
        self.legacyOwnership = legacyOwnership ?? (store == nil ? .shared : nil)
        self.localFiles = localFiles ?? (store == nil ? LocalAccountFiles(userId: nil, deploymentURL: config.deploymentURL) : nil)
        let savedSession = self.store.load()
        cleanupRecords = []
        self.now = now
        session = savedSession?.signedOutForRecovery == true ? nil : savedSession
        sessionLifetime = AccountSessionLifetime(userId: session?.userId)
        profile = session.map { Profile(userId: $0.userId, name: $0.name, email: $0.email, picture: $0.picture) }
        resumeCleanup(savedSession)
    }

    // MARK: Signing in

    /// Where the provider's sign-in page should send people back to: the deployment's own site,
    /// which bounces to poddle://signed-in (convex/http.ts).
    public var returnURL: URL { config.siteURL.appending(path: "app/signed-in") }

    /// Starts Apple or Google sign-in. Open `page` in the sheet, then pass what it lands on to
    /// `completeWebSignIn` with `state`.
    public func startWebSignIn(_ provider: Provider) async throws -> (page: URL, state: String) {
        let start = try await http.call("mutation", "auth:startSignInWith\(provider.rawValue)",
                                        ["redirectTo": .string(returnURL.absoluteString)], token: nil)
        guard let redirect = start["redirect"]?.string.flatMap(URL.init(string:)), let state = start["state"]?.string else {
            throw AccountError.failed("Something went wrong signing in. Try again.")
        }
        return (redirect, state)
    }

    /// Finishes sign-in with the URL the sheet came back on (`poddle://signed-in?convexAuthCode=…`).
    public func completeWebSignIn(_ provider: Provider, landedOn url: URL, state: String) async throws {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if let error = query.first(where: { $0.name == "convexAuthError" })?.value {
            throw error == "access_denied" ? AccountError.cancelled : AccountError.failed("Sign-in didn't finish (\(error)). Try again.")
        }
        guard let code = query.first(where: { $0.name == "convexAuthCode" })?.value else {
            throw AccountError.failed("Sign-in didn't finish. Try again.")
        }
        let result = try await http.call("mutation", "auth:completeSignInWith\(provider.rawValue)",
                                         ["code": .string(code), "state": .string(state)], token: nil)
        try await finish(result)
    }

    /// Native Sign in with Apple: swaps the identity token from the iPhone's own Apple sheet
    /// (with the raw nonce whose hash the request carried) for a session. Apple only gives the
    /// name the first time someone signs in, so it's passed on when there is one.
    public func signInWithApple(identityToken: String, nonce: String, firstName: String?, lastName: String?) async throws {
        var args: [String: JSONValue] = ["identityToken": .string(identityToken), "nonce": .string(nonce)]
        if let firstName, !firstName.isEmpty { args["firstName"] = .string(firstName) }
        if let lastName, !lastName.isEmpty { args["lastName"] = .string(lastName) }
        try await finish(try await http.call("action", "auth:signInWithAppleNative", args, token: nil))
    }

    #if DEBUG
    /// Dev only (`PODDLE_TEST_SIGNIN=1` on the deployment): sign in as `email`, or as a fresh test
    /// user without one. The server refuses it everywhere else, and Release builds don't have it.
    public func signInForTesting(email: String?) async throws {
        var args: [String: JSONValue] = [:]
        if let email, !email.isEmpty { args["email"] = .string(email) }
        try await finish(try await http.call("mutation", "auth:signInForTesting", args, token: nil))
    }
    #endif

    private func finish(_ result: JSONValue) async throws {
        guard result["status"]?.string == "complete", let tokens = result["tokens"],
              var next = try? JSONDecoder().decode(AuthSession.self, from: Data(tokens.jsonString.utf8)) else {
            throw AccountError.failed("Something went wrong signing in. Try again.")
        }
        // Who this is, for Settings. Not essential, so a hiccup here doesn't stop sign-in.
        if let me = try? await http.call("query", "users:me", [:], token: next.accessToken) {
            next.name = me["name"]?.string
            next.email = me["email"]?.string
            next.picture = me["picture"]?.string
        }
        next.legacyMigrationEligible = false
        // Before the first unlock after a restart the Keychain can't be read, so a launch then missed this.
        noteLegacyOwner(store.load())
        try save(next, newSignIn: true)
    }

    /// Whose the files from before accounts had folders are: the person signed in when this version
    /// arrived or, if they'd signed out, the only one who had ever signed in here.
    private func noteLegacyOwner(_ saved: AuthSession?) {
        guard let legacyOwnership else { return }
        if let saved, saved.legacyMigrationEligible != false {
            let owner = LocalAccountFiles(userId: saved.userId, deploymentURL: config.deploymentURL).ownerKey
            legacyOwnership.noteOriginalOwner(owner)
            // On disk too: this session is all that says so, and the next sign-in replaces it.
            try? localFiles?.claimLegacyFiles(for: owner, ownership: legacyOwnership)
        } else if session == nil {
            try? localFiles?.claimLegacyFilesForOnlyAccount(ownership: legacyOwnership)
        }
    }

    // MARK: Using the session

    public nonisolated func accessToken(forceRefresh: Bool) async -> String? {
        await token(forceRefresh: forceRefresh)
    }

    public nonisolated func connectionTokenSource(userId: String) -> any AuthTokenSource {
        let lifetime = sessionLifetime
        let epoch = lifetime.capture(userId: userId)
        return ConnectionTokenSource(source: self, userId: userId) { lifetime.owns(userId: userId, epoch: epoch) }
    }

    public nonisolated func sessionPermit(userId: String) -> @Sendable () -> Bool {
        let lifetime = sessionLifetime
        let epoch = lifetime.capture(userId: userId)
        return { lifetime.owns(userId: userId, epoch: epoch) }
    }

    public func observeSessionChanges(_ observer: @escaping @MainActor (String?) -> Void) -> UUID {
        let id = UUID()
        sessionObservers[id] = observer
        observer(userId)
        return id
    }

    public func removeSessionObserver(_ id: UUID) { sessionObservers[id] = nil }

    /// The access token, refreshed first if it runs out in the next few seconds. Offline, the old
    /// one comes back (the server will refuse it, and the client asks again when it reconnects).
    public func token(forceRefresh: Bool = false) async -> String? {
        guard let session else { return nil }
        let nowMs = now().timeIntervalSince1970 * 1000
        if !forceRefresh, session.accessTokenExpiresAt - nowMs > 5_000 { return session.accessToken }
        let next = await refreshed()
        // Signed out, or someone else signed in meanwhile: nothing, rather than another person's token.
        guard self.session?.userId == session.userId else { return nil }
        // Refresh failed (offline): the old token, if it's still the same session.
        return next?.accessToken ?? (self.session?.refreshToken == session.refreshToken ? session.accessToken : nil)
    }

    /// One refresh at a time: refresh tokens rotate, so two at once would trip over each other.
    private func refreshed() async -> AuthSession? {
        if let refreshing { return await refreshing.value }
        guard let current = session else { return nil }
        let http = http
        let task = Task { () -> AuthSession? in
            do {
                let result = try await http.call("mutation", "auth:refreshSession", ["refreshToken": .string(current.refreshToken)], token: nil)
                guard result["kind"]?.string == "rotated", let tokens = result["tokens"],
                      var next = try? JSONDecoder().decode(AuthSession.self, from: Data(tokens.jsonString.utf8)) else {
                    guard result["kind"]?.string == "noSession" else { return nil }
                    // The session's over (expired, revoked or the account's gone): signed out.
                    if self.session?.refreshToken == current.refreshToken {
                        if await self.isDeleted(current.userId) { self.confirmCleanup(userId: current.userId) }
                        if self.session?.refreshToken == current.refreshToken { self.clear() }
                    }
                    return nil
                }
                // Signed out (or someone else signed in) while this was on its way: don't bring
                // the old session back.
                guard self.session?.refreshToken == current.refreshToken else { return nil }
                next.name = current.name
                next.email = current.email
                next.picture = current.picture
                next.legacyMigrationEligible = current.legacyMigrationEligible
                try self.save(next)
                return next
            } catch {
                // Offline or the server's having a moment: keep the session and try later.
                return nil
            }
        }
        refreshing = task
        let result = await task.value
        // Signing out let go of it, and the next session may have its own on the way by now.
        if refreshing == task { refreshing = nil }
        return result
    }

    /// Signed out here straight away, then the server's told (best effort).
    public func signOut() async {
        let refreshToken = session?.refreshToken
        clear()
        if let refreshToken {
            _ = try? await http.call("mutation", "auth:signOut", ["refreshToken": .string(refreshToken)], token: nil)
        }
    }

    /// Persists the request before sending it and the wipe before ending the session. A random
    /// receipt lets a relaunch reconcile a committed request even after its access JWT expires.
    public func deleteAccount() async throws {
        guard let userId else { return }
        let previousRequest = pendingCleanup.first(where: { $0.userId == userId })
        let requestId = previousRequest?.requestId
            ?? (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
        try replaceCleanup(AccountCleanup(userId: userId, requestId: requestId, phase: .requested))
        guard let token = await token() else {
            await reconcileReceipts()
            if pendingCleanup.contains(where: { $0.userId == userId && $0.phase == .confirmed }) { return }
            throw AccountError.failed("Couldn't reach Poddle. Check your connection and try again.")
        }
        guard self.userId == userId else { throw AccountError.cancelled }
        do {
            let result = try await http.call("mutation", "users:deleteAccount", ["requestId": .string(requestId)], token: token)
            guard result["deletionId"]?.string != nil else { throw AccountError.failed("The server sent something unexpected.") }
            if pendingCleanup.contains(where: { $0.userId == userId && $0.requestId == requestId }) {
                confirmCleanup(userId: userId)
            }
            if self.userId == userId { await signOut() }
        } catch {
            await reconcileReceipts()
            if pendingCleanup.contains(where: { $0.userId == userId && $0.phase == .confirmed }) { return }
            if case AccountError.refused = error, previousRequest == nil {
                // A first attempt rejected transactionally did not commit. A rejected retry
                // cannot disprove an earlier uncertain commit, so its receipt must survive.
                try removeCleanup(userId: userId)
            }
            throw error
        }
    }

    /// Picks up the accounts still to be wiped, from everywhere they're saved, and saves them everywhere again.
    private func resumeCleanup(_ saved: AuthSession?) {
        noteLegacyOwner(saved)
        let records = [cleanupStore.load(), fallbackCleanupStore.load(), saved?.cleanupRecovery ?? []].reduce(cleanupRecords, AccountCleanup.reconcile)
        guard !records.isEmpty else { return }
        if records != cleanupRecords { cleanupRecords = records }
        for record in records where record.legacyOwner == true && record.phase != .erased {
            legacyOwnership?.noteOriginalOwner(LocalAccountFiles(userId: record.userId, deploymentURL: config.deploymentURL).ownerKey)
        }
        _ = persistCleanup(records)
        // With someone signed in, persistCleanup has just saved their session over it.
        if session == nil, saved?.signedOutForRecovery == true, !relyingOnRecoverySession { store.delete() }
        if records.contains(where: { $0.userId == session?.userId && $0.phase != .requested }) { clear() }
    }

    /// Called at launch and whenever the app comes to the front, including while signed out.
    public func reconcileDeletion() async {
        // Again, because a launch before the first unlock after a restart can't read any of it.
        resumeCleanup(store.load())
        await reconcileReceipts()
        // Anyone else with files here may have deleted their account while this device was closed,
        // offline or signed out of it.
        for id in localFiles?.accountIds() ?? []
            where id != userId && !cleanupRecords.contains(where: { $0.userId == id && $0.phase != .requested }) {
            if await isDeleted(id) { await retire(id) }
        }
    }

    private func reconcileReceipts() async {
        let requests = pendingCleanup.filter { $0.phase == .requested }
        for request in requests {
            guard let id = request.requestId,
                  let receipt = try? await http.call("query", "users:deletionReceipt", ["requestId": .string(id)], token: nil),
                  receipt["status"]?.string == "deleted" else { continue }
            guard pendingCleanup.contains(where: { $0.userId == request.userId && $0.requestId == id && $0.phase == .requested }) else { continue }
            await retire(request.userId)
        }
    }

    /// Only a definite yes: an error, or a server too old to say, is no reason to erase anything.
    /// Asked without a token, since the one a closed device has left ran out within a minute.
    private func isDeleted(_ userId: String) async -> Bool {
        (try? await http.call("query", "users:isDeleted", ["userId": .string(userId)], token: nil))?.bool == true
    }

    /// The server says this account is gone. By user id: its tokens may have rotated since we asked.
    private func retire(_ userId: String) async {
        confirmCleanup(userId: userId)
        if self.userId == userId { await signOut() }
    }

    public func sessionRejected(_ error: TransportError, userId: String) async -> Bool {
        guard self.userId == userId else { return true }
        if case .refused(code: "accountDeleted", message: _) = error {
            await retire(userId)
            return true
        }
        guard case .unauthorized = error else { return false }
        if await isDeleted(userId) {
            await retire(userId)
            return true
        }
        _ = await token(forceRefresh: true)
        return self.userId != userId
    }

    /// The caller must have finished erasing this account's cache, outbox, media and artwork.
    /// A throwing erase leaves the confirmed marker in place for the next launch.
    public func finishCleanup(userId: String, erase: () throws -> Void) throws {
        guard pendingCleanup.contains(where: { $0.userId == userId && $0.phase == .confirmed }) else { return }
        try erase()
        // An erased receipt wins over a stale confirmed copy if only one journal is writable.
        let erased = cleanupRecords.filter { $0.userId != userId } + [AccountCleanup(userId: userId, requestId: nil, phase: .erased)]
        let saved = persistCleanup(erased)
        guard saved.primary || saved.fallback || saved.session else { throw CocoaError(.fileWriteUnknown) }
        cleanupRecords = erased
        undurableRetirements.remove(userId)
        cleanupPersistenceError = undurableRetirements.isEmpty ? nil : cleanupPersistenceError
        if store.load()?.userId == userId, session?.userId != userId, !relyingOnRecoverySession { store.delete() }
        if saved.primary && saved.fallback {
            // Both journals saw the terminal state. Stale terminal copies are harmless if one
            // compaction write fails, and ordinary successful cleanup leaves both stores empty.
            let compacted = erased.filter { $0.phase != .erased }
            let compactedSave = persistCleanup(compacted)
            if compactedSave.primary || compactedSave.fallback { cleanupRecords = compacted }
        }
    }

    private func confirmCleanup(userId: String) {
        if cleanupRecords.contains(where: { $0.userId == userId && $0.phase == .erased }) { return }
        if self.userId == userId {
            sessionLifetime.replace(userId: nil)
            sessionRevision += 1
            for observer in Array(sessionObservers.values) { observer(nil) }
        }
        let request = pendingCleanup.first { $0.userId == userId }
        var confirmed = AccountCleanup(userId: userId, requestId: request?.requestId, phase: .confirmed)
        confirmed.legacyOwner = request?.legacyOwner
        // Decide legacy ownership before the write can fail: the in-memory copy kept below is
        // what a later save persists, and losing the flag would erase nothing yet finish cleanup.
        if isLegacyOwner(userId) { confirmed.legacyOwner = true }
        do { try replaceCleanup(confirmed) } catch {
            // Server deletion is authoritative even when the disk is full. Leave the signed-in
            // UI, keep the intent in memory and retry the journal once erasing files frees space.
            cleanupRecords = cleanupRecords.filter { $0.userId != userId } + [confirmed]
            undurableRetirements.insert(userId)
            cleanupPersistenceError = "Poddle couldn't save account cleanup. It will try again when storage is available."
        }
    }

    private func isLegacyOwner(_ userId: String) -> Bool {
        legacyOwnership?.isOriginalOwner(LocalAccountFiles(userId: userId, deploymentURL: config.deploymentURL).ownerKey) == true
    }

    private func replaceCleanup(_ entry: AccountCleanup) throws {
        var entry = entry
        if entry.phase != .erased, isLegacyOwner(entry.userId) { entry.legacyOwner = true }
        // A confirmed wipe never goes back to awaiting a server response.
        if pendingCleanup.contains(where: { $0.userId == entry.userId && $0.phase == .confirmed }), entry.phase == .requested { return }
        let next = cleanupRecords.filter { $0.userId != entry.userId } + [entry]
        let saved = persistCleanup(next)
        guard saved.primary || saved.fallback || saved.session else { throw CocoaError(.fileWriteUnknown) }
        cleanupRecords = next
        undurableRetirements.remove(entry.userId)
        if undurableRetirements.isEmpty { cleanupPersistenceError = nil }
    }

    private func removeCleanup(userId: String) throws {
        let next = cleanupRecords.filter { $0.userId != userId }
        let saved = persistCleanup(next)
        guard saved.primary || saved.fallback || saved.session else { throw CocoaError(.fileWriteUnknown) }
        cleanupRecords = next
    }

    private func persistCleanup(_ entries: [AccountCleanup]) -> (primary: Bool, fallback: Bool, session: Bool) {
        var primary = false
        var fallback = false
        do { try cleanupStore.save(entries); primary = true } catch {}
        do { try fallbackCleanupStore.save(entries); fallback = true } catch {}
        var recovered = false
        if var recovery = session ?? store.load() {
            recovery.cleanupRecovery = entries
            // Mark retirement in the same write that first records the authoritative receipt.
            // If storage stops working before clear(), relaunch must still keep tokens inactive.
            // Not just because nobody's signed in: this launch may not have been able to read a good session.
            recovery.signedOutForRecovery = recovery.signedOutForRecovery == true || entries.contains { $0.userId == recovery.userId && $0.phase != .requested }
            if recovery.signedOutForRecovery == true { recovery.redactForRecovery() }
            store.save(recovery)
            let written = store.load()
            recovered = written == recovery
        }
        relyingOnRecoverySession = !primary && !fallback
        return (primary, fallback, recovered)
    }

    private func save(_ next: AuthSession, newSignIn: Bool = false) throws {
        var next = next
        next.cleanupRecovery = cleanupRecords.isEmpty ? nil : cleanupRecords
        next.signedOutForRecovery = false
        store.save(next)
        if relyingOnRecoverySession, !cleanupRecords.isEmpty {
            guard store.load() == next else { throw AccountError.failed(cleanupPersistenceError ?? "Account cleanup is waiting for storage.") }
            undurableRetirements = []
            cleanupPersistenceError = nil
        }
        if newSignIn || session?.userId != next.userId { sessionLifetime.replace(userId: next.userId) }
        session = next
        if newSignIn {
            sessionRevision += 1
            for observer in Array(sessionObservers.values) { observer(next.userId) }
        }
    }

    private func clear() {
        sessionLifetime.replace(userId: nil)
        let previous = session ?? store.load()
        let keepRecovery = previous.map { undurableRetirements.contains($0.userId) } == true || (relyingOnRecoverySession && !cleanupRecords.isEmpty)
        session = nil
        // A refresh still on its way belongs to the old session: the next one mustn't wait on it.
        refreshing = nil
        // If every durable write failed, stop all active use but preserve the last persisted
        // identity as recovery information. A later sign-in cannot overwrite it until saved.
        if keepRecovery, var recovery = previous {
            recovery.cleanupRecovery = cleanupRecords
            recovery.signedOutForRecovery = true
            recovery.redactForRecovery()
            store.save(recovery)
        } else { store.delete() }
        sessionRevision += 1
        for observer in Array(sessionObservers.values) { observer(nil) }
    }
}

/// An in-memory `SessionStore`, for tests and previews.
public final class MemorySessionStore: SessionStore, @unchecked Sendable {
    private let lock = NSLock()
    private var value: AuthSession?
    public init(_ value: AuthSession? = nil) { self.value = value }
    public func load() -> AuthSession? { lock.withLock { value } }
    public func save(_ session: AuthSession) { lock.withLock { value = session } }
    public func delete() { lock.withLock { value = nil } }
}
