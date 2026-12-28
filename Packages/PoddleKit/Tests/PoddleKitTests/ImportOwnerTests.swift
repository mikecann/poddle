import Foundation
import Testing
@testable import PoddleKit

private final class HeldImportUpload: ConvexTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let fallback = FakeTransport()
    private var source: (any AuthTokenSource)?
    private var waiting: CheckedContinuation<Data, Never>?
    private var started = false
    private var names: [String] = []
    private var token: String?
    var uploadStarted: Bool { lock.withLock { started } }
    var calls: [String] { lock.withLock { names } }
    var urlOwnerToken: String? { lock.withLock { token } }
    func release() { lock.withLock { waiting?.resume(returning: Data(#"{"storageId":"synthetic"}"#.utf8)); waiting = nil } }
    func setAuth(_ source: (any AuthTokenSource)?) async { lock.withLock { self.source = source } }
    func query(_ name: String, _ args: [String: JSONValue]) async throws -> Data { try await fallback.query(name, args) }
    func mutation(_ name: String, _ args: [String: JSONValue]) async throws -> Data {
        let origin = lock.withLock { names.append(name); return source }
        let value = await origin?.accessToken(forceRefresh: false)
        lock.withLock { token = value }
        return name == "overcastImport:generateUploadUrl" ? Data(#""https://uploads.fixture.invalid/owned""#.utf8) : Data(#""batch""#.utf8)
    }
    func action(_ name: String, _ args: [String: JSONValue]) async throws -> Data { try await fallback.action(name, args) }
    func subscribe(_ name: String, _ args: [String: JSONValue]) -> AsyncThrowingStream<Data, Error> { fallback.subscribe(name, args) }
    func connectionStates() -> AsyncStream<Bool> { fallback.connectionStates() }
    func upload(to url: URL, data: Data, contentType: String) async throws -> Data {
        await withCheckedContinuation { c in lock.withLock { waiting = c; started = true } }
    }
}

@Suite struct ImportOwnerTests {
    @Test func importAuthenticatesBeforeItsFirstMutationAndCannotStartAfterHeldUploadRetires() async throws {
        let disk = tempDisk(); defer { disk.erase() }
        let transport = HeldImportUpload()
        let live = LiveStore(deploymentURL: URL(string: "http://127.0.0.1:3450")!, deviceId: "d", userId: "A", auth: FixedToken("A"),
            transport: { _ in transport }, disk: { _, _ in disk }, timing: .fast)
        let importer = Task {
            do { for try await _ in await live.importOvercast(fileName: "A.opml", data: Data(), assumedSpeed: 2) {} }
            catch {}
        }
        #expect(await eventually { transport.uploadStarted })
        #expect(transport.urlOwnerToken == "A")
        await live.switchAccount(userId: "B", auth: FixedToken("B"))
        transport.release()
        await importer.value
        #expect(transport.calls == ["overcastImport:generateUploadUrl"])
        #expect(await live.userId == "B")
        await live.stop()
    }

    @Test func anObsoleteImportPermitCannotBeginANewUpload() async throws {
        let disk = tempDisk(); defer { disk.erase() }
        let transport = HeldImportUpload()
        let live = LiveStore(deploymentURL: URL(string: "http://127.0.0.1:3450")!, deviceId: "d", userId: "A", auth: FixedToken("A"),
            transport: { _ in transport }, disk: { _, _ in disk }, timing: .fast)
        let permit = live.captureConnectionPermit()
        await live.switchAccount(userId: "B", auth: FixedToken("B"))
        var stream = await live.importOvercast(fileName: "A.opml", data: Data(), assumedSpeed: 2, permit: permit).makeAsyncIterator()
        do { _ = try await stream.next(); Issue.record("Obsolete import should fail before yielding") }
        catch { #expect(error is TransportError) }
        #expect(transport.calls.isEmpty)
        #expect(!transport.uploadStarted)
        await live.stop()
    }
}
