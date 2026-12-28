import ConvexMobile
import Foundation
import Testing
@testable import PoddleKit

/// A ConvexError's message is written for people and worth showing (PODDLE-E: adding a show by
/// a link that couldn't be reached). Any other server error is hidden text in prod, so it isn't.
@Suite struct TransportErrorTests {
    @Test func aConvexErrorCarriesItsMessageForPeople() {
        let error = ConvexMobileTransport.map(ClientError.ConvexError(
            data: #"{"code":"feedUnreachable","message":"Couldn't reach feeds.example.com. Try again later."}"#
        ))
        #expect(error == .refused(code: "feedUnreachable", message: "Couldn't reach feeds.example.com. Try again later."))
        #expect(error.userMessage == "Couldn't reach feeds.example.com. Try again later.")
        #expect(!error.isRetryable)
    }

    @Test func aHiddenServerErrorHasNothingToShow() {
        let error = ConvexMobileTransport.map(ClientError.ServerError(msg: "[Request ID: abc] Server Error"))
        #expect(error.userMessage == nil)
        #expect(!error.isRetryable)
    }

    @Test func signInRefusalsStillRetryOnceThereIsASession() {
        let error = ConvexMobileTransport.map(ClientError.ConvexError(data: #"{"code":"unauthenticated","message":"Sign in first"}"#))
        #expect(error == .unauthorized("Sign in first"))
        #expect(error.isRetryable)
    }

    @Test func accountDeletionIsTerminalEvenThoughOrdinaryAuthFailuresCanRecover() {
        let error = ConvexMobileTransport.map(ClientError.ConvexError(data: #"{"code":"accountDeleted","message":"Account deleted"}"#))
        #expect(error == .refused(code: "accountDeleted", message: "Account deleted"))
        #expect(!error.isRetryable)
    }
}

private final class OversizedUploadProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let status = Int(request.url!.lastPathComponent) ?? 413
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("Private upstream diagnostic must not appear in the UI".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite struct UploadErrorTests {
    @Test func expiredUploadTicketsAskForTheFileAgainWithoutEndingTheSession() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OversizedUploadProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let transport = ConvexMobileTransport(deploymentURL: URL(string: "http://127.0.0.1:3450")!, uploadSession: session)
        await #expect(throws: TransportError.refused(code: "uploadExpired", message: "Upload expired. Please choose the file again.")) {
            _ = try await transport.upload(to: URL(string: "https://uploads.poddle.invalid/403")!, data: Data(), contentType: "text/xml")
        }
    }

    @Test(arguments: [401]) func rejectedUploadsReconcileAuthenticationWithoutExposingTheResponseBody(status: Int) async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OversizedUploadProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let transport = ConvexMobileTransport(deploymentURL: URL(string: "http://127.0.0.1:3450")!, uploadSession: session)
        await #expect(throws: TransportError.unauthorized("The upload is no longer authorised.")) {
            _ = try await transport.upload(to: URL(string: "https://uploads.poddle.invalid/\(status)")!, data: Data(), contentType: "text/xml")
        }
    }

    @Test func oversizedUploadsShowTheLimitWithoutExposingTheResponseBody() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OversizedUploadProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let transport = ConvexMobileTransport(deploymentURL: URL(string: "http://127.0.0.1:3450")!, uploadSession: session)
        await #expect(throws: TransportError.refused(code: "uploadTooLarge", message: "Files must be 16 MB or smaller. Please choose a smaller file.")) {
            _ = try await transport.upload(to: URL(string: "https://uploads.poddle.invalid/example")!, data: Data(), contentType: "audio/m4a")
        }
    }
}
