import Foundation

/// One sign-in lifetime, independent of refresh-token rotation. A connection captures its epoch
/// synchronously, so a callback that begins after the next sign-in cannot acquire that session.
final class AccountSessionLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var userId: String?
    private var epoch = UUID()

    init(userId: String?) { self.userId = userId }
    func replace(userId: String?) { lock.withLock { self.userId = userId; epoch = UUID() } }
    func capture(userId: String) -> UUID? { lock.withLock { self.userId == userId ? epoch : nil } }
    func owns(userId: String, epoch: UUID?) -> Bool { lock.withLock { self.userId == userId && self.epoch == epoch } }
}

public struct LiveConnectionPermit: Sendable {
    public let userId: String?
    let epoch: UUID
    let auth: (any AuthTokenSource)?
}

final class LiveConnectionLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var permit: LiveConnectionPermit
    init(userId: String?, auth: (any AuthTokenSource)?) { permit = LiveConnectionPermit(userId: userId, epoch: UUID(), auth: auth) }
    func replace(userId: String?, auth: (any AuthTokenSource)?) { lock.withLock { permit = LiveConnectionPermit(userId: userId, epoch: UUID(), auth: auth) } }
    func capture() -> LiveConnectionPermit { lock.withLock { permit } }
    func allows(_ captured: LiveConnectionPermit) -> Bool {
        lock.withLock { permit.epoch == captured.epoch && permit.userId == captured.userId }
            && captured.userId != nil && captured.auth?.connectionIsActive == true
    }
}

/// Every transport gets its own one-way retirement switch. In-flight SDK work may keep this
/// object after detachment, but it can never follow the mutable Account to another sign-in.
final class ConnectionTokenSource: AuthTokenSource, @unchecked Sendable {
    private let lock = NSLock()
    private var retired = false
    private let source: any AuthTokenSource
    private let userId: String
    private let ownsSession: @Sendable () -> Bool

    init(source: any AuthTokenSource, userId: String, ownsSession: @escaping @Sendable () -> Bool = { true }) {
        self.source = source; self.userId = userId; self.ownsSession = ownsSession
    }

    private var active: Bool { lock.withLock { !retired } && ownsSession() }
    var connectionIsActive: Bool { active }
    func retireConnection() { lock.withLock { retired = true } }
    func connectionTokenSource(userId: String) -> any AuthTokenSource { self }
    func accessToken(forceRefresh: Bool) async -> String? {
        guard active else { return nil }
        let token = await source.accessToken(forceRefresh: forceRefresh)
        return active ? token : nil
    }
    func sessionRejected(_ error: TransportError, userId: String) async -> Bool {
        guard active, userId == self.userId else { return true }
        return await source.sessionRejected(error, userId: userId)
    }
}
