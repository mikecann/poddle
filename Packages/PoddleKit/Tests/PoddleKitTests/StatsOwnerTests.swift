import Foundation
import Testing
@testable import PoddleKit

private final class StatsTokens: AuthTokenSource {
    func accessToken(forceRefresh: Bool) async -> String? { "synthetic" }
}

private enum OldStatsFailure: LocalizedError {
    case failed
    var errorDescription: String? { "Deleted owner's stats error" }
}

@MainActor private final class StatsReadCompletion { var stats = false; var review = false }

/// Holds results that LiveStore already produced, after its producer-side ownership checks.
/// The finite copies contain actual cached watch values; stopping LiveStore cannot retract them.
@MainActor private final class BufferedStatsSource: PoddleDataSource {
    typealias StatsStream = AsyncThrowingStream<StatsSummary, Error>
    typealias ReviewStream = AsyncThrowingStream<YearInReview, Error>
    let root: LiveDisk
    let live: LiveStore
    let aStats: StatsSummary
    let bStats: StatsSummary
    let aReview: YearInReview
    let bReview: YearInReview
    let aYears: [Int]
    let bYears: [Int]
    var holdOld = true
    var failOld = false
    private(set) var statsCalls = 0
    private(set) var reviewCalls = 0
    private(set) var yearsCalls = 0
    private(set) var oldYearsReturned = false
    private var heldStats: (StatsStream, CheckedContinuation<StatsStream, Never>)?
    private var heldReview: (ReviewStream, CheckedContinuation<ReviewStream, Never>)?
    private var heldYears: CheckedContinuation<Void, Never>?
    private var currentStats: StatsStream.Continuation?
    private var currentReview: ReviewStream.Continuation?

    init() throws {
        let root = tempDisk()
        self.root = root
        let oldYears = [2011, 2010]
        let currentYears = [2026, 2025]
        aYears = oldYears
        bYears = currentYears
        var a = MockData.stats(year: 2026, currentYear: 2026)
        a.listenedSeconds = 111
        a.peakLabel = "Deleted owner's private summary"
        aStats = a
        var b = a
        b.listenedSeconds = 222
        b.peakLabel = "Current owner's summary"
        bStats = b
        var ar = MockData.yearInReview(year: 2026)
        ar.listenerName = "Deleted owner"
        aReview = ar
        var br = ar
        br.listenerName = "Current owner"
        bReview = br
        let aDisk = LiveDisk(directory: root.directory.appending(path: "A"))
        let bDisk = LiveDisk(directory: root.directory.appending(path: "B"))
        var cache = LiveCache()
        cache.stats = ["2026": a]
        cache.yearInReview = ["2026": ar]
        cache.years = oldYears
        try aDisk.save(cache)
        cache.stats = ["2026": b]
        cache.yearInReview = ["2026": br]
        cache.years = currentYears
        try bDisk.save(cache)
        live = LiveStore(deploymentURL: URL(string: "http://127.0.0.1:3450")!, deviceId: "d", userId: "A", auth: StatsTokens(),
                         transport: { _ in FakeTransport() }, disk: { _, user in user == "A" ? aDisk : bDisk }, timing: .fast)
    }

    var oldResultsReady: Bool { heldStats != nil && heldReview != nil && heldYears != nil }

    func switchToB() async {
        holdOld = false
        await live.switchAccount(userId: "B", auth: StatsTokens())
    }

    func releaseYears() { let c = heldYears; heldYears = nil; c?.resume() }
    func releaseViews() {
        let s = heldStats; heldStats = nil; if let s { s.1.resume(returning: s.0) }
        let r = heldReview; heldReview = nil; if let r { r.1.resume(returning: r.0) }
    }
    func finishCurrent() { currentStats?.finish(); currentReview?.finish() }
    func close() async { releaseYears(); releaseViews(); finishCurrent(); await live.stop(); root.erase() }

    func watchStats(year: Int) async -> StatsStream {
        statsCalls += 1
        let held = holdOld
        do {
            for try await value in await live.watchStats(year: year) {
                let (stream, c) = StatsStream.makeStream()
                if held {
                    if failOld { c.finish(throwing: OldStatsFailure.failed) } else { c.yield(value); c.finish() }
                    return await withCheckedContinuation { heldStats = (stream, $0) }
                }
                currentStats = c
                c.yield(value)
                return stream
            }
            return StatsStream { $0.finish() }
        } catch { return StatsStream { $0.finish(throwing: error) } }
    }

    func watchYearInReview(year: Int) async -> ReviewStream {
        reviewCalls += 1
        let held = holdOld
        do {
            for try await value in await live.watchYearInReview(year: year) {
                let (stream, c) = ReviewStream.makeStream()
                if held {
                    if failOld { c.finish(throwing: OldStatsFailure.failed) } else { c.yield(value); c.finish() }
                    return await withCheckedContinuation { heldReview = (stream, $0) }
                }
                currentReview = c
                c.yield(value)
                return stream
            }
            return ReviewStream { $0.finish() }
        } catch { return ReviewStream { $0.finish(throwing: error) } }
    }

    func availableYears() async throws -> [Int] {
        yearsCalls += 1
        let held = holdOld
        let value = try await live.availableYears()
        if held {
            // Ignore cancellation deliberately: an already-completed return still needs a consumer fence.
            await withCheckedContinuation { heldYears = $0 }
            oldYearsReturned = true
        }
        return value
    }

    func snapshots() async -> AsyncStream<LibrarySnapshot> { AsyncStream { $0.finish() } }
    func send(_ mutation: Mutation) async throws {}
    func stats(year: Int) async throws -> StatsSummary { try await live.stats(year: year) }
    func yearInReview(year: Int) async throws -> YearInReview { try await live.yearInReview(year: year) }
    func search(_ term: String) async throws -> SearchResponse { throw URLError(.unsupportedURL) }
    func resolve(url: String) async throws -> SearchResult? { nil }
    func importOvercast(fileName: String, data: Data, assumedSpeed: Double) async -> AsyncThrowingStream<ImportProgress, Error> { AsyncThrowingStream { $0.finish() } }
    func chapters(for episode: Episode) async -> [Chapter] { [] }
    func recordSessions(_ sessions: [SessionInput]) async throws {}
    func registerDevice(apnsToken: String, environment: APNsEnvironment) async throws {}
}

@MainActor @Suite struct StatsOwnerTests {
    @Test func aRetiredLiveConnectionCannotPresentItsCachedStatsBeforeTheViewResets() async throws {
        let source = try BufferedStatsSource()
        await source.live.stop()
        let store = PoddleStore(dataSource: source.live, sync: false)
        let finished = StatsReadCompletion()
        let stats = Task { await store.loadStats(year: 2026); finished.stats = true }
        let review = Task { await store.loadYearInReview(year: 2026); finished.review = true }
        defer { stats.cancel(); review.cancel() }
        #expect(await eventually { await MainActor.run { finished.stats && finished.review } })
        stats.cancel(); review.cancel()
        await stats.value
        await review.value
        #expect(store.stats == nil && store.years.isEmpty && store.yearInReview == nil)
        #expect(store.lastError == nil)
        await source.close()
    }

    @Test(arguments: [false, true], [false, true])
    func bufferedResultsAndErrorsCannotOverwriteB(cancelOld: Bool, failOld: Bool) async throws {
        try await exerciseBufferedReads(reset: true, cancelOld: cancelOld, failOld: failOld)
    }

    @Test func cancellingTheOldViewAlsoCancelsItsYearsReadWithoutAnAccountReset() async throws {
        try await exerciseBufferedReads(reset: false, cancelOld: true, failOld: false)
    }

    private func exerciseBufferedReads(reset: Bool, cancelOld: Bool, failOld: Bool) async throws {
        let source = try BufferedStatsSource()
        source.failOld = failOld
        let store = PoddleStore(dataSource: source, sync: false)
        let oldStats = Task { await store.loadStats(year: 2026) }
        let oldReview = Task { await store.loadYearInReview(year: 2026) }
        defer { oldStats.cancel(); oldReview.cancel(); source.releaseYears(); source.releaseViews(); source.finishCurrent() }
        try #require(await eventually { await MainActor.run { source.oldResultsReady } })
        if reset { store.resetForAccountChange(seed: LibrarySnapshot()) }
        await source.switchToB()
        let currentStats = Task { await store.loadStats(year: 2026) }
        let currentReview = Task { await store.loadYearInReview(year: 2026) }
        defer { currentStats.cancel(); currentReview.cancel(); source.finishCurrent() }
        try #require(await eventually { await MainActor.run {
            store.stats == source.bStats && store.years == source.bYears && store.yearInReview == source.bReview
        } })
        if cancelOld { oldStats.cancel(); oldReview.cancel() }
        source.releaseYears()
        try #require(await eventually { await MainActor.run { source.oldYearsReturned } })
        #expect(store.years == source.bYears)
        source.releaseViews()
        await oldStats.value
        await oldReview.value
        #expect(store.stats == source.bStats)
        #expect(store.years == source.bYears)
        #expect(store.yearInReview == source.bReview)
        #expect(store.lastError == nil)
        source.finishCurrent()
        await currentStats.value
        await currentReview.value
        await source.close()
    }

    @Test func tasksCancelledBeforeEntryCannotClearTheCurrentStatsLoadingPresentation() async throws {
        let source = try BufferedStatsSource()
        await source.switchToB()
        let store = PoddleStore(dataSource: source, sync: false)
        let currentStats = Task { await store.loadStats(year: 2026) }
        let currentReview = Task { await store.loadYearInReview(year: 2026) }
        defer { currentStats.cancel(); currentReview.cancel(); source.finishCurrent() }
        try #require(await eventually { await MainActor.run {
            store.stats == source.bStats && store.years == source.bYears && store.yearInReview == source.bReview
        } })
        let calls = (source.statsCalls, source.reviewCalls, source.yearsCalls)
        let cancelledStats = Task { await store.loadStats(year: 2025) }
        let cancelledReview = Task { await store.loadYearInReview(year: 2025) }
        cancelledStats.cancel(); cancelledReview.cancel()
        await cancelledStats.value
        await cancelledReview.value
        #expect(store.stats == source.bStats)
        #expect(store.years == source.bYears)
        #expect(store.yearInReview == source.bReview)
        #expect(store.lastError == nil)
        #expect(source.statsCalls == calls.0 && source.reviewCalls == calls.1 && source.yearsCalls == calls.2)
        source.finishCurrent()
        await currentStats.value
        await currentReview.value
        await source.close()
    }
}
