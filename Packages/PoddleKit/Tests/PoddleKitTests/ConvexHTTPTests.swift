import Foundation
import Testing
@testable import PoddleKit

private final class AccountResponseProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let scenario = request.url!.host!
        let status = scenario == "upstream-error.invalid" ? 503 : scenario == "convex-error.invalid" ? 560 : 200
        let body = scenario == "generic-json.invalid" ? #"{"error":"upstream unavailable"}"#
            : scenario == "missing-envelope.invalid" ? #"{"status":"error"}"#
            : #"{"status":"error","errorMessage":"Transaction refused","errorData":{"code":"refused","message":"No"}}"#
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class CommittedUnexpectedResponse: ConvexHTTPCalling, @unchecked Sendable {
    let deleteHTTP: ConvexHTTP
    let auth = FakeAuthServer()
    var requestId: String?
    var receiptsAvailable = false
    init(_ http: ConvexHTTP) { deleteHTTP = http }
    func call(_ kind: String, _ path: String, _ args: [String: JSONValue], token: String?) async throws -> JSONValue {
        switch path {
        case "users:deleteAccount":
            requestId = args["requestId"]?.string // Model the commit before the uncertain HTTP reply.
            return try await deleteHTTP.call(kind, path, args, token: token)
        case "users:deletionReceipt":
            guard receiptsAvailable else { throw AccountError.network("Receipt unavailable") }
            return args["requestId"]?.string == requestId ? ["status": "deleted", "userId": "user-1", "deletionId": "d1"] : .null
        default: return try await auth.call(kind, path, args, token: token)
        }
    }
}

@MainActor @Suite struct ConvexHTTPTests {
    @Test(arguments: ["generic-json.invalid", "missing-envelope.invalid", "upstream-error.invalid"])
    func anUncertainResponsePreservesTheReceiptThroughRelaunch(scenario: String) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AccountResponseProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let config = LiveConfig(deploymentURL: URL(string: "https://\(scenario)")!)
        let server = CommittedUnexpectedResponse(ConvexHTTP(deploymentURL: config.deploymentURL, session: session))
        let sessions = MemorySessionStore()
        let journal = MemoryAccountCleanupStore()
        let first = Account(config: config, store: sessions, http: server, cleanupStore: journal)
        try await first.signInForTesting(email: nil)
        await #expect(throws: AccountError.self) { try await first.deleteAccount() }
        #expect(first.isSignedIn)
        let capability = try #require(journal.load().first?.requestId)
        #expect(journal.load().first?.phase == .requested)
        await first.signOut()
        server.receiptsAvailable = true
        let restarted = Account(config: config, store: sessions, http: server, cleanupStore: journal)
        await restarted.reconcileDeletion()
        #expect(restarted.pendingCleanup.first?.requestId == capability)
        #expect(restarted.pendingCleanup.first?.phase == .confirmed)
    }

    @Test func aGenuineConvexTransactionRefusalKeepsItsCodeAndMessage() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AccountResponseProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let http = ConvexHTTP(deploymentURL: URL(string: "https://convex-error.invalid")!, session: session)
        await #expect(throws: AccountError.refused(code: "refused", message: "No")) {
            _ = try await http.call("mutation", "users:deleteAccount", [:], token: "A")
        }
    }
}
