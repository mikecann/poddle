import Foundation
import Testing
@testable import PoddleKit

private let t0 = Date(timeIntervalSince1970: 1_792_000_000) // a Tuesday afternoon in Oct 2026
private let sydney: Calendar = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "Australia/Sydney")!
    return c
}()

@Suite struct DownloadPolicyTests {
    let wifiOnly = DownloadPolicy(settings: DownloadSettings())

    @Test func wifiOnlyByDefault() {
        #expect(DownloadSettings().mode == .wifiOnly)
        #expect(wifiOnly.decisionForTap(on: .wifi, now: t0) == .start(allowsMobile: false))
        #expect(wifiOnly.decisionForTap(on: .offline, now: t0) == .start(allowsMobile: false))
        #expect(!wifiOnly.allowsMobileForAutoDownload(now: t0))
    }

    @Test func tapOnMobileAsks() {
        #expect(wifiOnly.decisionForTap(on: .mobile, now: t0) == .ask)
        let both = DownloadPolicy(settings: DownloadSettings(mode: .wifiAndMobile))
        #expect(both.decisionForTap(on: .mobile, now: t0) == .start(allowsMobile: true))
        #expect(both.allowsMobileForAutoDownload(now: t0))
    }

    @Test func allowanceLastsAndExpires() {
        let until = MobileAllowance.oneHour.expiry(from: t0)
        #expect(until == t0.addingTimeInterval(3_600))
        #expect(MobileAllowance.threeHours.expiry(from: t0) == t0.addingTimeInterval(3 * 3_600))
        let p = DownloadPolicy(settings: DownloadSettings(mobileAllowedUntil: until))
        #expect(p.isAllowanceActive(now: t0))
        #expect(p.allowanceRemaining(now: t0.addingTimeInterval(600)) == 3_000)
        #expect(p.decisionForTap(on: .mobile, now: t0) == .start(allowsMobile: true))
        #expect(p.allowsMobileForAutoDownload(now: t0))

        let later = t0.addingTimeInterval(3_601)
        #expect(!p.isAllowanceActive(now: later))
        #expect(p.allowanceRemaining(now: later) == nil)
        #expect(p.decisionForTap(on: .mobile, now: later) == .ask)
    }

    @Test func untilTomorrowEndsAtLocalMidnight() {
        let until = MobileAllowance.untilTomorrow.expiry(from: t0, calendar: sydney)
        #expect(sydney.component(.hour, from: until) == 0)
        #expect(sydney.isDate(until, inSameDayAs: sydney.date(byAdding: .day, value: 1, to: t0)!))
        #expect(until > t0 && until.timeIntervalSince(t0) <= 86_400)
    }

    @Test func promptChoices() {
        let now = wifiOnly.resolve(.downloadNowOnMobile, now: t0)
        #expect(now.allowsMobile && now.oneOff)
        #expect(now.settings == wifiOnly.settings) // doesn't turn on the allowance

        let hour = wifiOnly.resolve(.allowMobileForOneHour, now: t0)
        #expect(hour.allowsMobile && !hour.oneOff)
        #expect(hour.settings.mobileAllowedUntil == t0.addingTimeInterval(3_600))

        let wait = wifiOnly.resolve(.waitForWifi, now: t0)
        #expect(!wait.allowsMobile && !wait.oneOff)
        #expect(wait.settings == wifiOnly.settings)

        #expect(MobilePromptChoice.allCases.map(\.label) == ["Download now on mobile", "Allow mobile for 1 hour", "Wait for Wi-Fi"])
    }

    @Test func expiryPausesMobileDownloadsUntilWifi() {
        let p = DownloadPolicy(settings: DownloadSettings(mobileAllowedUntil: t0.addingTimeInterval(3_600)))
        let during = t0.addingTimeInterval(60), after = t0.addingTimeInterval(3_700)
        #expect(p.adjustment(taskAllowsMobile: true, oneOff: false, isPausedForWifi: false, network: .mobile, now: during) == .none)
        #expect(p.adjustment(taskAllowsMobile: true, oneOff: false, isPausedForWifi: false, network: .mobile, now: after) == .pauseUntilWifi)
        // "Download now on mobile" isn't tied to the allowance.
        #expect(p.adjustment(taskAllowsMobile: true, oneOff: true, isPausedForWifi: false, network: .mobile, now: after) == .none)
        // Paused ones wait on mobile and resume on Wi-Fi.
        #expect(p.adjustment(taskAllowsMobile: true, oneOff: false, isPausedForWifi: true, network: .mobile, now: after) == .none)
        #expect(p.adjustment(taskAllowsMobile: true, oneOff: false, isPausedForWifi: true, network: .wifi, now: after) == .resume)
        // On Wi-Fi it carries on, but Wi-Fi-only, so it can't slip onto mobile while suspended.
        #expect(p.adjustment(taskAllowsMobile: true, oneOff: false, isPausedForWifi: false, network: .wifi, now: after) == .restartWifiOnly)
        #expect(p.adjustment(taskAllowsMobile: true, oneOff: false, isPausedForWifi: false, network: .wifi, now: during) == .none)
        #expect(p.adjustment(taskAllowsMobile: false, oneOff: false, isPausedForWifi: false, network: .wifi, now: after) == .none)
        // Turning the allowance on restarts Wi-Fi-only requests stuck on mobile.
        #expect(p.adjustment(taskAllowsMobile: false, oneOff: false, isPausedForWifi: false, network: .mobile, now: during) == .restartAllowingMobile)
    }
}

@Suite struct DownloadPlannerTests {
    let day: Millis = 86_400_000
    let nowMs = t0.timeIntervalSince1970 * 1000
    let gb: Int64 = 1_073_741_824

    func file(_ id: String, show: String = "a", gb size: Double = 0.1, daysOld: Double = 1, playedHoursAgo: Double? = nil) -> DownloadedFile {
        DownloadedFile(episodeId: id, podcastId: show, bytes: Int64(size * Double(gb)), pubDate: nowMs - daysOld * day,
                       playedAt: playedHoursAgo.map { nowMs - $0 * 3_600_000 })
    }

    @Test func autoDownloadsFirstTenUpNextThenPriorityNew() {
        let queue = (1...14).map { DownloadPlanner.Candidate(episodeId: "q\($0)", podcastId: $0 == 2 ? "off" : "a", pubDate: nowMs - day) }
        let episodes = [
            DownloadPlanner.Candidate(episodeId: "p1", podcastId: "prio", pubDate: nowMs - day),
            DownloadPlanner.Candidate(episodeId: "p2", podcastId: "prio", pubDate: nowMs - 2 * day),
            DownloadPlanner.Candidate(episodeId: "p3", podcastId: "prio", pubDate: nowMs - 3 * day),
            DownloadPlanner.Candidate(episodeId: "pOld", podcastId: "prio", pubDate: nowMs - 30 * day),
            DownloadPlanner.Candidate(episodeId: "pPlayed", podcastId: "prio", pubDate: nowMs - day / 2, played: true),
            DownloadPlanner.Candidate(episodeId: "n1", podcastId: "normal", pubDate: nowMs - day),
            DownloadPlanner.Candidate(episodeId: "ghost", podcastId: "prio", pubDate: nowMs, hasEnclosure: false),
        ]
        let wanted = DownloadPlanner.autoDownloads(
            queue: queue, episodes: episodes, upNextCount: 10,
            autoDownload: { $0 != "off" }, isPriority: { $0 == "prio" }, keepLatest: { _ in 2 }, now: nowMs)
        #expect(wanted == ["q1", "q3", "q4", "q5", "q6", "q7", "q8", "q9", "q10", "p1", "p2"])
    }

    @Test func deletesPlayedAfter24Hours() {
        let files = [file("fresh", playedHoursAgo: 2), file("stale", playedHoursAgo: 25), file("unplayed")]
        let doomed = DownloadPlanner.filesToDelete(
            files: files, queue: [], playing: nil, keepLatest: { _ in 10 }, deletePlayedAfter: 86_400, capBytes: 5 * gb, now: nowMs)
        #expect(doomed == ["stale"])
        let never = DownloadPlanner.filesToDelete(
            files: files, queue: [], playing: nil, keepLatest: { _ in 10 }, deletePlayedAfter: nil, capBytes: 5 * gb, now: nowMs)
        #expect(never.isEmpty)
    }

    @Test func keepLatestNeverDeletesWhatAutoDownloadWants() {
        // Keep latest 1 on a priority show: the newest file is one played an hour ago (inside its
        // 24 h), so the fresh episode auto-download wants is the second-newest file.
        let wanted = DownloadPlanner.autoDownloads(
            queue: [], episodes: [
                DownloadPlanner.Candidate(episodeId: "fresh", podcastId: "abc", pubDate: nowMs - day),
                DownloadPlanner.Candidate(episodeId: "heard", podcastId: "abc", pubDate: nowMs - day / 2, played: true),
            ],
            autoDownload: { _ in true }, isPriority: { _ in true }, keepLatest: { _ in 1 }, now: nowMs)
        #expect(wanted == ["fresh"])
        let doomed = DownloadPlanner.filesToDelete(
            files: [file("fresh", show: "abc", daysOld: 1), file("heard", show: "abc", daysOld: 0.5, playedHoursAgo: 1)],
            queue: [], playing: nil, keepLatest: { _ in 1 }, deletePlayedAfter: 86_400, capBytes: 5 * gb,
            wanted: Set(wanted), now: nowMs)
        #expect(doomed.isEmpty)
    }

    @Test func keepsLatestNPerShowButNeverUpNext() {
        let files = [
            file("a1", daysOld: 1), file("a2", daysOld: 2), file("a3", daysOld: 3), file("a4", daysOld: 4),
            file("b1", show: "b", daysOld: 9),
        ]
        let doomed = DownloadPlanner.filesToDelete(
            files: files, queue: ["a4"], playing: nil, keepLatest: { $0 == "a" ? 2 : 1 }, deletePlayedAfter: 86_400, capBytes: 5 * gb, now: nowMs)
        #expect(Set(doomed) == ["a3"])
    }

    @Test func storageCapNeverTouchesTopThree() {
        // 8 × 1 GB, all in Up Next, cap 5 GB: delete from the bottom, never q1–q3.
        let files = (1...8).map { file("q\($0)", gb: 1, daysOld: Double($0)) }
        let queue = (1...8).map { "q\($0)" }
        let doomed = DownloadPlanner.filesToDelete(
            files: files, queue: queue, playing: nil, keepLatest: { _ in 1 }, deletePlayedAfter: 86_400, capBytes: 5 * gb, now: nowMs)
        #expect(doomed == ["q8", "q7", "q6"])

        // A cap the top three alone exceed: they stay anyway.
        let tight = DownloadPlanner.filesToDelete(
            files: files, queue: queue, playing: nil, keepLatest: { _ in 1 }, deletePlayedAfter: 86_400, capBytes: gb, now: nowMs)
        #expect(Set(tight) == Set((4...8).map { "q\($0)" }))
    }

    @Test func capPrefersPlayedThenOldestOutsideUpNext() {
        let files = [
            file("q1", gb: 2), file("old", show: "x", gb: 2, daysOld: 30), file("new", show: "y", gb: 2, daysOld: 2),
            file("played", show: "z", gb: 2, daysOld: 1, playedHoursAgo: 1),
        ]
        let doomed = DownloadPlanner.filesToDelete(
            files: files, queue: ["q1"], playing: nil, keepLatest: { _ in 5 }, deletePlayedAfter: 86_400, capBytes: 5 * gb, now: nowMs)
        #expect(doomed == ["played", "old"])
    }

    @Test func keepLatestAllDeletesNothingButStillCleansUp() {
        // "All" (nil): no show's extras go, but played files and the cap still apply.
        let files = [
            file("a1", gb: 1, daysOld: 1), file("a2", gb: 1, daysOld: 2), file("a3", gb: 1, daysOld: 3), file("a4", gb: 1, daysOld: 4),
            file("played", gb: 1, daysOld: 5, playedHoursAgo: 25),
        ]
        let doomed = DownloadPlanner.filesToDelete(
            files: files, queue: [], playing: nil, keepLatest: { _ in nil }, deletePlayedAfter: 86_400, capBytes: 5 * gb, now: nowMs)
        #expect(doomed == ["played"])
        let overCap = DownloadPlanner.filesToDelete(
            files: files, queue: [], playing: nil, keepLatest: { _ in nil }, deletePlayedAfter: nil, capBytes: 3 * gb, now: nowMs)
        #expect(overCap == ["played", "a4"])
    }

    @Test func priorityShowWithAllStillDownloadsOnlyTheNewestFew() {
        let episodes = (1...6).map { DownloadPlanner.Candidate(episodeId: "p\($0)", podcastId: "prio", pubDate: nowMs - Double($0) * day / 2) }
        let wanted = DownloadPlanner.autoDownloads(
            queue: [], episodes: episodes, autoDownload: { _ in true }, isPriority: { _ in true }, keepLatest: { _ in nil }, now: nowMs)
        #expect(wanted == ["p1", "p2", "p3"])
        #expect(DownloadPlanner.priorityDownloadsWithoutLimit == 3)
    }

    @Test func neverDeletesWhatsPlaying() {
        let files = [file("playing", playedHoursAgo: 48)]
        let doomed = DownloadPlanner.filesToDelete(
            files: files, queue: [], playing: "playing", keepLatest: { _ in 0 }, deletePlayedAfter: 0, capBytes: 0, now: nowMs)
        #expect(doomed.isEmpty)
    }
}

@MainActor
@Suite(.serialized) struct DownloadManagerTests {
    let dir = FileManager.default.temporaryDirectory.appending(path: "poddle-dl-\(UUID().uuidString)")
    let defaults = UserDefaults(suiteName: "poddle-dl-tests-\(UUID().uuidString)")!

    func makeManager(_ network: ManualNetworkMonitor, now: @escaping () -> Date = { t0 }) -> DownloadManager {
        DownloadManager(directory: dir, configuration: .ephemeral, monitor: network, defaults: defaults, now: now)
    }

    /// A small local "enclosure" (URLSession downloads file:// URLs too).
    func sampleFile() throws -> URL {
        let src = FileManager.default.temporaryDirectory.appending(path: "poddle-src-\(UUID().uuidString).mp3")
        try Data(repeating: 7, count: 64_000).write(to: src)
        return src
    }

    func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(20)) }
    }

    @Test func downloadsOnWifiAndHandsOffTheFile() async throws {
        let net = ManualNetworkMonitor(.wifi)
        let manager = makeManager(net)
        var ready: (String, URL)?
        manager.onFileReady = { ready = ($0, $1) }
        let src = try sampleFile()
        #expect(manager.request("ep1", url: src) == .started)
        await waitFor { manager.records["ep1"]?.state == .done }
        #expect(manager.downloads["ep1"]?.state == .done)
        #expect(ready?.0 == "ep1")
        let local = try #require(manager.localFile(for: "ep1"))
        #expect(local.pathExtension == "mp3")
        #expect(manager.storageUsed == 64_000)
        #expect(manager.request("ep1", url: src) == .alreadyDownloaded)

        manager.setLoudness(-19.5, for: "ep1")
        // State survives a relaunch.
        let again = makeManager(net)
        #expect(again.localFile(for: "ep1") != nil)
        #expect(again.loudness(for: "ep1") == -19.5)

        again.remove("ep1")
        #expect(again.localFile(for: "ep1") == nil)
        #expect(!FileManager.default.fileExists(atPath: local.path(percentEncoded: false)))
    }

    @Test func aRecordThisBuildCantReadDoesntForgetTheRest() async throws {
        let net = ManualNetworkMonitor(.wifi)
        let manager = makeManager(net)
        _ = manager.request("ep1", url: try sampleFile())
        await waitFor { manager.records["ep1"]?.state == .done }

        // An older build's record (no isAuto yet) next to a newer build's (a state this one doesn't have).
        let index = dir.appending(path: "downloads.json")
        guard case var .object(records) = try JSONValue.decode(Data(contentsOf: index)),
              case var .object(ep1)? = records["ep1"] else { Issue.record("no index"); return }
        var ep2 = ep1
        ep2["episodeId"] = "ep2"
        ep2["state"] = "removedByUser"
        ep1.removeValue(forKey: "isAuto")
        records["ep1"] = .object(ep1)
        records["ep2"] = .object(ep2)
        records["ep3"] = ["episodeId": "ep3", "source": ["kind": "cdn"]]  // a shape this build can't read
        try Data(JSONValue.object(records).jsonString.utf8).write(to: index)

        let again = makeManager(net)
        #expect(again.localFile(for: "ep1") != nil)
        // The newer build's record has its file on disk, so it reads as downloaded.
        #expect(again.localFile(for: "ep2") != nil)
        again.setLoudness(-20, for: "ep1")
        #expect(makeManager(net).localFile(for: "ep1") != nil)
        #expect(String(decoding: try Data(contentsOf: index), as: UTF8.self).contains("ep3"))
    }

    @Test func anIndexInAShapeThisBuildDoesntKnowIsMovedAsideNotWrittenInto() async throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let index = dir.appending(path: "downloads.json")
        try Data(#"{"version":2,"records":{"ep1":{"episodeId":"ep1"}}}"#.utf8).write(to: index)
        let manager = makeManager(ManualNetworkMonitor(.wifi))
        #expect(manager.records.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: index.path(percentEncoded: false)))
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path(percentEncoded: false))
        #expect(names.contains { $0.hasPrefix("downloads-unreadable-") })
    }

    @Test func aLateFailureDoesntHideAFinishedFile() async throws {
        let manager = makeManager(ManualNetworkMonitor(.wifi))
        _ = manager.request("ep1", url: try sampleFile())
        await waitFor { manager.records["ep1"]?.state == .done }
        // A second task for the same episode (a relaunch race) is cancelled or fails afterwards.
        manager.handle(.failed("ep1", taskId: 9_999, message: "cancelled", resumeData: nil,
                               transferId: try #require(manager.records["ep1"]?.transferId), ownerKey: manager.ownerKey))
        #expect(manager.localFile(for: "ep1") != nil)
    }

    @Test func theMobilePromptDoesntRestartADownloadThatFinished() async throws {
        let manager = makeManager(ManualNetworkMonitor(.wifi))
        _ = manager.request("ep1", url: try sampleFile())
        await waitFor { manager.records["ep1"]?.state == .done }
        // The prompt was still up when Wi-Fi came back and the download finished.
        manager.resolvePrompt(.waitForWifi, episodeId: "ep1", url: slow("ep1"))
        #expect(manager.localFile(for: "ep1") != nil)
        manager.remove("ep1")
    }

    @Test func removeAllDeletesEveryFile() async throws {
        let net = ManualNetworkMonitor(.wifi)
        let manager = makeManager(net)
        let src = try sampleFile()
        _ = manager.request("ep1", url: src)
        _ = manager.request("ep2", url: src)
        await waitFor { manager.records["ep1"]?.state == .done && manager.records["ep2"]?.state == .done }
        // And a file only an index this build couldn't read knew about.
        let orphan = dir.appending(path: "ep9.mp3")
        try Data(repeating: 1, count: 10).write(to: orphan)
        let files = [try #require(manager.localFile(for: "ep1")), try #require(manager.localFile(for: "ep2")), orphan]
        manager.removeAll()
        #expect(manager.records.isEmpty)
        #expect(manager.storageUsed == 0)
        for f in files { #expect(!FileManager.default.fileExists(atPath: f.path(percentEncoded: false))) }
        // And it stays that way after a relaunch.
        #expect(makeManager(net).records.isEmpty)
    }

    @Test func mobileTapPromptsAndAllowanceChipCountsDown() async throws {
        let net = ManualNetworkMonitor(.mobile)
        var clock = t0
        let manager = makeManager(net, now: { clock })
        await waitFor { manager.network == .mobile }
        let src = try sampleFile()
        #expect(manager.request("ep2", url: src) == .needsMobilePrompt)
        #expect(manager.records["ep2"] == nil)

        manager.resolvePrompt(.allowMobileForOneHour, episodeId: "ep2", url: src)
        #expect(manager.mobileAllowanceRemaining == 3_600)
        #expect(manager.records["ep2"]?.taskAllowsMobile == true)
        clock = t0.addingTimeInterval(1_800)
        #expect(manager.mobileAllowanceRemaining == 1_800)
        #expect(manager.request("ep3", url: src) == .started)

        manager.stopMobileAllowance()
        #expect(manager.mobileAllowanceRemaining == nil)
        #expect(manager.request("ep4", url: src) == .needsMobilePrompt)
        // Persisted per device.
        manager.setMode(.wifiAndMobile)
        #expect(makeManager(net).settings.mode == .wifiAndMobile)
    }

    /// A download started on mobile under the allowance, paused when it ran out, then resumed on
    /// Wi-Fi mustn't resume from its resume data: that request may still use mobile.
    @Test func resumingAfterTheAllowanceEndsIsWifiOnly() async throws {
        #expect(DownloadManager.canResume(taskAllowsMobile: true, allowsMobile: false) == false)
        #expect(DownloadManager.canResume(taskAllowsMobile: false, allowsMobile: false))
        #expect(DownloadManager.canResume(taskAllowsMobile: true, allowsMobile: true))

        let net = ManualNetworkMonitor(.mobile)
        let manager = makeManager(net)
        await waitFor { manager.network == .mobile }
        // Never answers, so it stays in flight (TEST-NET-1).
        let slow = URL(string: "http://192.0.2.1/episode.mp3")!
        manager.resolvePrompt(.allowMobileForOneHour, episodeId: "ep6", url: slow)
        #expect(manager.records["ep6"]?.taskAllowsMobile == true)

        manager.stopMobileAllowance()
        #expect(manager.records["ep6"]?.state == .pausedForWifi)
        // Resume data from the mobile-allowed request.
        try Data("resume".utf8).write(to: manager.resumeURL("ep6"))

        net.set(.wifi)
        await waitFor { manager.network == .wifi }
        #expect(manager.records["ep6"]?.state == .downloading)
        #expect(manager.records["ep6"]?.taskAllowsMobile == false)
        #expect(!FileManager.default.fileExists(atPath: manager.resumeURL("ep6").path(percentEncoded: false)))
        manager.remove("ep6")
    }

    @Test func allowanceEndingOnWifiRestartsWifiOnly() async throws {
        let net = ManualNetworkMonitor(.mobile)
        let manager = makeManager(net)
        await waitFor { manager.network == .mobile }
        let slow = URL(string: "http://192.0.2.1/episode2.mp3")!
        manager.resolvePrompt(.allowMobileForOneHour, episodeId: "ep7", url: slow)
        net.set(.wifi)
        await waitFor { manager.network == .wifi }
        #expect(manager.records["ep7"]?.taskAllowsMobile == true)
        manager.stopMobileAllowance()
        #expect(manager.records["ep7"]?.state == .downloading)
        #expect(manager.records["ep7"]?.taskAllowsMobile == false)
        manager.remove("ep7")
    }

    @Test func waitForWifiQueuesAWifiOnlyRequest() async throws {
        let net = ManualNetworkMonitor(.mobile)
        let manager = makeManager(net)
        await waitFor { manager.network == .mobile }
        let src = try sampleFile()
        manager.resolvePrompt(.waitForWifi, episodeId: "ep5", url: src)
        #expect(manager.records["ep5"]?.taskAllowsMobile == false)
        // (A file:// URL ignores the network, so it may already be done.)
        #expect([.waitingForWifi, .done].contains(manager.downloads["ep5"]?.state))
    }

    /// Never answers, so a task stays in flight (TEST-NET-1).
    func slow(_ name: String) -> URL { URL(string: "http://192.0.2.1/\(name).mp3")! }

    @Test func atMostTwoAtOnceInUpNextOrder() async throws {
        let manager = makeManager(ManualNetworkMonitor(.wifi))
        await waitFor { manager.network == .wifi }
        for id in ["a", "b", "c", "d"] { manager.request(id, url: slow(id), auto: true) }
        #expect(manager.records.values.filter { $0.state == .downloading }.map(\.episodeId).sorted() == ["a", "b"])
        #expect(manager.records["c"]?.state == .queued && manager.records["d"]?.state == .queued)
        #expect(manager.download(for: "d")?.state == .queued)

        // A slot frees up: the next in Up Next order starts, not the next requested.
        manager.setOrder(["d", "c"])
        #expect(manager.records["d"]?.state == .queued)
        manager.remove("a")
        #expect(manager.records["d"]?.state == .downloading)
        #expect(manager.records["c"]?.state == .queued)

        // A tap goes ahead of auto-downloads.
        manager.request("tap", url: slow("tap"))
        #expect(manager.records["tap"]?.state == .queued)
        manager.remove("b")
        #expect(manager.records["tap"]?.state == .downloading)
        #expect(manager.records["c"]?.state == .queued)

        // Failures free slots too.
        let taskId = try #require(manager.taskIdentifier(for: "d"))
        manager.handle(.failed("d", taskId: taskId, message: "nope", resumeData: nil, transferId: try #require(manager.records["d"]?.transferId), ownerKey: manager.ownerKey))
        #expect(manager.records["d"]?.state == .failed)
        #expect(manager.records["c"]?.state == .downloading)
        for id in ["c", "d", "tap"] { manager.remove(id) }
    }

    /// iOS only hurries downloads it was handed from the foreground, so on the way out everything
    /// waiting starts at once. Back in front, new ones wait for a slot again.
    @Test func leavingTheForegroundStartsEverythingWaiting() async throws {
        let manager = makeManager(ManualNetworkMonitor(.wifi))
        await waitFor { manager.network == .wifi }
        for id in ["a", "b", "c", "d"] { manager.request(id, url: slow(id), auto: true) }
        #expect(manager.records.values.count { $0.state == .queued } == 2)

        manager.setInForeground(false)
        #expect(manager.records.values.allSatisfy { $0.state == .downloading })
        // A sync push in the background: straight to the system too.
        manager.request("e", url: slow("e"), auto: true)
        #expect(manager.records["e"]?.state == .downloading)

        manager.setInForeground(true)
        manager.request("f", url: slow("f"), auto: true)
        #expect(manager.records["f"]?.state == .queued)
        #expect(manager.records.values.count { $0.state == .downloading } == 5)
        for id in ["a", "b", "c", "d", "e", "f"] { manager.remove(id) }
    }

    @Test func pausedDownloadsWaitInLineWhenWifiReturns() async throws {
        let net = ManualNetworkMonitor(.mobile)
        let manager = makeManager(net)
        await waitFor { manager.network == .mobile }
        manager.allowMobile(.oneHour)
        for id in ["a", "b", "c"] { manager.request(id, url: slow(id), auto: true) }
        manager.stopMobileAllowance()
        #expect(manager.records["a"]?.state == .pausedForWifi && manager.records["b"]?.state == .pausedForWifi)
        // Nothing's running, but "c" can't use mobile, so it waits for Wi-Fi.
        #expect(manager.download(for: "c")?.state == .waitingForWifi)
        net.set(.wifi)
        await waitFor { manager.network == .wifi }
        #expect(manager.records.values.count { $0.state == .downloading } == 2)
        #expect(manager.records.values.count { $0.state == .queued } == 1)
        for id in ["a", "b", "c"] { manager.remove(id) }
    }

    /// Progress ticks redraw only the views that read `DownloadProgress`, never lists or rows.
    @Test func progressDoesNotInvalidateListsButStateChangesDo() async throws {
        var clock = t0
        let manager = makeManager(ManualNetworkMonitor(.wifi), now: { clock })
        await waitFor { manager.network == .wifi }
        let store = MockStore.makeStore(sync: false)
        store.downloader = manager
        let queued = MockData.playingEpisodeId
        #expect(store.queue.contains { $0.id == queued } && !store.inbox.isEmpty)

        manager.request(queued, url: slow("progress"))
        let taskId = try #require(manager.taskIdentifier(for: queued))
        let transferId = try #require(manager.records[queued]?.transferId)
        manager.handle(.progress(queued, taskId: taskId, written: 1_000, expected: 100_000, transferId: transferId, ownerKey: manager.ownerKey))
        #expect(store.download(for: queued)?.state == .downloading)

        let lists: [(String, () -> Void)] = [
            ("queue", { _ = store.queue }), ("inbox", { _ = store.inbox }), ("item", { _ = store.item(queued) }),
        ]
        let progress = try #require(store.downloadProgress(queued))
        var written: Int64 = 1_000
        for _ in 1...3 {
            for (name, read) in lists {
                clock = clock.addingTimeInterval(1) // past the 4-a-second throttle
                written += 4_000
                let fired = invalidates(read) {
                    manager.handle(.progress(queued, taskId: taskId, written: written, expected: 100_000, transferId: transferId, ownerKey: manager.ownerKey))
                }
                #expect(!fired, "progress invalidated \(name)")
            }
        }
        clock = clock.addingTimeInterval(1)
        #expect(invalidates({ _ = progress.fraction }) {
            manager.handle(.progress(queued, taskId: taskId, written: 50_000, expected: 100_000, transferId: transferId, ownerKey: manager.ownerKey))
        })
        #expect(progress.fraction == 0.5)
        #expect(manager.records[queued]?.bytesWritten == 1_000) // untouched since the first bytes

        let done = invalidates({ _ = store.queue; _ = store.inbox; _ = store.item(queued) }) {
            manager.handle(.finished(queued, taskId: taskId, fileName: "progress.mp3", bytes: 100_000, transferId: transferId, ownerKey: manager.ownerKey))
        }
        #expect(done)
        #expect(store.item(queued)?.isDownloaded == true)
        #expect(progress.fraction == 1)
        manager.remove(queued)
    }

}

/// Whether `change` tells whoever did `read` to redraw.
@MainActor
func invalidates(_ read: () -> Void, by change: () -> Void) -> Bool {
    let fired = Flag()
    withObservationTracking(read) { fired.value = true }
    change()
    return fired.value
}

private final class Flag: @unchecked Sendable { var value = false }

@Suite struct DeletedDownloadTests {
    @Test func lateFilesAndResumeDataCannotReturnAfterAccountCleanup() throws {
        let disk = tempDisk(); defer { disk.erase() }
        try FileManager.default.createDirectory(at: disk.directory, withIntermediateDirectories: true)
        let delegate = SessionDelegate(directory: disk.directory)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.downloadTask(with: URL(string: "https://example.invalid/episode.mp3")!)
        task.taskDescription = "old-episode"
        delegate.register(task.taskIdentifier)
        try delegate.eraseStoredFiles()
        let downloaded = disk.directory.appending(path: "old-temp")
        try Data("old audio".utf8).write(to: downloaded)
        delegate.urlSession(session, downloadTask: task, didFinishDownloadingTo: downloaded)
        let resume = disk.directory.appending(path: ".resume/old.resume")
        delegate.saveResume(Data("old resume".utf8), at: resume, episodeId: "old-episode", transferId: "retired-transfer", ownerKey: disk.directory.standardizedFileURL.path())
        #expect(!FileManager.default.fileExists(atPath: disk.directory.appending(path: "old-episode.mp3").path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: resume.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: downloaded.path(percentEncoded: false)))
    }
}

@Suite struct RelaunchedDownloadPrivacyTests {
    @Test func anUnknownCompletionCannotMoveAudioAfterDelegateRelaunch() throws {
        let disk = tempDisk(); defer { disk.erase() }
        let previous = SessionDelegate(directory: disk.directory)
        try previous.eraseStoredFiles()
        // The system can redeliver a task before a new manager's getAllTasks callback.
        let relaunched = SessionDelegate(directory: disk.directory)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let old = session.downloadTask(with: URL(string: "https://example.invalid/private-episode.mp3")!)
        old.taskDescription = "deleted-episode"
        let temporary = FileManager.default.temporaryDirectory.appending(path: "poddle-old-completion-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Data("deleted audio".utf8).write(to: temporary)
        relaunched.urlSession(session, downloadTask: old, didFinishDownloadingTo: temporary)
        #expect(!FileManager.default.fileExists(atPath: disk.directory.appending(path: "deleted-episode.mp3").path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: temporary.path(percentEncoded: false)))
    }
}

extension RelaunchedDownloadPrivacyTests {
    @Test func aCompletionNeedsItsPersistedTransferEvenBeforeReattachment() throws {
        let disk = tempDisk(); defer { disk.erase() }
        try FileManager.default.createDirectory(at: disk.directory, withIntermediateDirectories: true)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let token = UUID().uuidString
        var record = DownloadRecord(episodeId: "kept", remoteURL: "https://example.invalid/kept.mp3", state: .downloading,
                                    taskAllowsMobile: false, oneOffMobile: false, isAuto: false)
        record.transferId = token
        try JSONEncoder().encode(["kept": record]).write(to: disk.directory.appending(path: "downloads.json"), options: .atomic)
        let delegate = SessionDelegate(directory: disk.directory)
        let task = session.downloadTask(with: URL(string: record.remoteURL)!)
        task.taskDescription = DownloadTaskIdentity(episodeId: "kept", transferId: token, ownerKey: disk.directory.standardizedFileURL.path()).description
        let temporary = FileManager.default.temporaryDirectory.appending(path: "poddle-kept-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Data("kept audio".utf8).write(to: temporary)
        // It has not registered this task in memory: disk authorization permits the OS callback.
        delegate.urlSession(session, downloadTask: task, didFinishDownloadingTo: temporary)
        #expect(FileManager.default.fileExists(atPath: disk.directory.appending(path: "kept-\(token).mp3").path(percentEncoded: false)))

        try delegate.eraseStoredFiles()
        let relaunched = SessionDelegate(directory: disk.directory)
        let late = FileManager.default.temporaryDirectory.appending(path: "poddle-late-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: late) }
        try Data("retired audio".utf8).write(to: late)
        relaunched.urlSession(session, downloadTask: task, didFinishDownloadingTo: late)
        #expect(!FileManager.default.fileExists(atPath: disk.directory.appending(path: "kept-\(token).mp3").path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: late.path(percentEncoded: false)))
        let resume = disk.directory.appending(path: ".resume/kept.resume")
        relaunched.saveResume(Data("retired resume".utf8), at: resume, episodeId: "kept", transferId: token, ownerKey: disk.directory.standardizedFileURL.path())
        #expect(!FileManager.default.fileExists(atPath: resume.path(percentEncoded: false)))
    }

    @Test @MainActor func cleanupWaitsForSystemTasksAndRejectsTheirLateCallbacksAfterRelaunch() async throws {
        let disk = tempDisk(); defer { disk.erase() }
        let enumeration = DelayedDownloadEnumeration()
        let defaults = UserDefaults(suiteName: "poddle-retirement-\(UUID().uuidString)")!
        let manager = DownloadManager(directory: disk.directory, configuration: .ephemeral, monitor: nil, defaults: defaults,
                                      taskEnumerator: enumeration.take)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let forgotten = session.downloadTask(with: URL(string: "https://example.invalid/deleted.mp3")!)
        forgotten.taskDescription = DownloadTaskIdentity(episodeId: "deleted", transferId: "old-transfer", ownerKey: manager.ownerKey).description
        let finished = DownloadTestFlag()
        let retirement = Task { try await manager.cancelAllForAccountDeletion(); finished.value = true }
        for _ in 0..<100 where enumeration.count < 2 { await Task.yield() }
        #expect(enumeration.count == 2) // initial reattachment and the cleanup's enumeration
        #expect(!finished.value)
        enumeration.answer([forgotten])
        try await retirement.value
        #expect(finished.value)
        #expect(forgotten.state == .canceling || forgotten.state == .completed)
        try manager.eraseForAccountDeletion()

        // Model another process with a new delegate and no main-actor event receiver.
        let relaunched = SessionDelegate(directory: disk.directory)
        let temporary = FileManager.default.temporaryDirectory.appending(path: "poddle-after-retirement-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Data("old audio".utf8).write(to: temporary)
        relaunched.urlSession(session, downloadTask: forgotten, didFinishDownloadingTo: temporary)
        #expect(!FileManager.default.fileExists(atPath: disk.directory.appending(path: "deleted.mp3").path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: temporary.path(percentEncoded: false)))
    }
}

private final class DelayedDownloadEnumeration: @unchecked Sendable {
    private let lock = NSLock()
    private var callbacks: [@Sendable ([URLSessionTask]) -> Void] = []
    var count: Int { lock.withLock { callbacks.count } }
    func take(_ callback: @escaping @Sendable ([URLSessionTask]) -> Void) { lock.withLock { callbacks.append(callback) } }
    func answer(_ tasks: [URLSessionTask]) {
        let pending = lock.withLock { let pending = callbacks; callbacks = []; return pending }
        for callback in pending { callback(tasks) }
    }
}

private final class DownloadTestFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

extension RelaunchedDownloadPrivacyTests {
    @Test func aDifferentDelegateCannotEraseBetweenAuthorizationAndTheFileMove() async throws {
        let disk = tempDisk(); defer { disk.erase() }
        try FileManager.default.createDirectory(at: disk.directory, withIntermediateDirectories: true)
        var record = DownloadRecord(episodeId: "private", remoteURL: "https://example.invalid/private.mp3", state: .downloading,
                                    taskAllowsMobile: false, oneOffMobile: false, isAuto: false)
        record.transferId = "authorized-transfer"
        try JSONEncoder().encode(["private": record]).write(to: disk.directory.appending(path: "downloads.json"), options: .atomic)
        let authorized = DispatchSemaphore(value: 0)
        let releaseMove = DispatchSemaphore(value: 0)
        let callbackFinished = DispatchSemaphore(value: 0)
        let eraseStarted = DispatchSemaphore(value: 0)
        let eraseFinished = DispatchSemaphore(value: 0)
        let callback = SessionDelegate(directory: disk.directory, moveFile: { source, destination in
            authorized.signal() // durable authorization was read, but the file has not moved
            releaseMove.wait()
            try FileManager.default.moveItem(at: source, to: destination)
        })
        let relaunched = SessionDelegate(directory: disk.directory)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.downloadTask(with: URL(string: record.remoteURL)!)
        task.taskDescription = DownloadTaskIdentity(episodeId: "private", transferId: "authorized-transfer", ownerKey: disk.directory.standardizedFileURL.path()).description
        let temporary = FileManager.default.temporaryDirectory.appending(path: "poddle-interleaved-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Data("private audio".utf8).write(to: temporary)
        DispatchQueue.global().async {
            callback.urlSession(session, downloadTask: task, didFinishDownloadingTo: temporary)
            callbackFinished.signal()
        }
        let entered = await Task.detached { waitForDownloadSignal(authorized) }.value
        #expect(entered)
        DispatchQueue.global().async {
            eraseStarted.signal()
            try? relaunched.eraseStoredFiles()
            eraseFinished.signal()
        }
        let attempted = await Task.detached { waitForDownloadSignal(eraseStarted) }.value
        #expect(attempted)
        // A separate delegate must wait for the authorized callback's move before erasing.
        let erasedEarly = await Task.detached { waitForDownloadSignal(eraseFinished, seconds: 0.1) }.value
        #expect(!erasedEarly)
        releaseMove.signal()
        let moved = await Task.detached { waitForDownloadSignal(callbackFinished) }.value
        #expect(moved)
        if !erasedEarly {
            let erased = await Task.detached { waitForDownloadSignal(eraseFinished) }.value
            #expect(erased)
        }
        #expect(!FileManager.default.fileExists(atPath: disk.directory.appending(path: "private-authorized-transfer.mp3").path(percentEncoded: false)))
    }
}

@Suite @MainActor struct DownloadOwnerTests {
    @Test func aLateConfirmationErasesOnlyTheOldOwnerAndPreservesTheNewOwner() async throws {
        let root = tempDisk(); defer { root.erase() }
        let a = root.directory.appending(path: "owner-a/Downloads")
        let b = root.directory.appending(path: "owner-b/Downloads")
        let files = FileManager.default
        for directory in [a, b] { try files.createDirectory(at: directory, withIntermediateDirectories: true) }
        var record = DownloadRecord(episodeId: "same", remoteURL: "https://example.invalid/same.mp3", state: .done,
                                    fileName: "kept.mp3", taskAllowsMobile: false, oneOffMobile: false, isAuto: false)
        record.bytesWritten = 10
        for (directory, content) in [(a, "A's audio"), (b, "B's audio")] {
            try Data(content.utf8).write(to: directory.appending(path: "kept.mp3"))
            try JSONEncoder().encode(["same": record]).write(to: directory.appending(path: "downloads.json"), options: .atomic)
        }
        let manager = DownloadManager(directory: a, ownerKey: "A", configuration: .ephemeral, monitor: nil,
                                      taskEnumerator: { $0([]) })
        #expect(manager.localFile(for: "same") == a.appending(path: "kept.mp3"))
        await manager.switchOwner(to: b, ownerKey: "B")
        let before = try Data(contentsOf: b.appending(path: "downloads.json"))
        #expect(manager.localFile(for: "same") == b.appending(path: "kept.mp3"))
        #expect(files.fileExists(atPath: a.appending(path: "kept.mp3").path(percentEncoded: false)))
        try await manager.eraseOwner(directory: a, ownerKey: "A")
        #expect(manager.ownerKey == "B")
        #expect(manager.localFile(for: "same") == b.appending(path: "kept.mp3"))
        #expect(try Data(contentsOf: b.appending(path: "kept.mp3")) == Data("B's audio".utf8))
        #expect(try Data(contentsOf: b.appending(path: "downloads.json")) == before)
        #expect(!files.fileExists(atPath: a.appending(path: "kept.mp3").path(percentEncoded: false)))
        manager.handle(.finished("same", taskId: 999, fileName: "kept.mp3", bytes: 99,
                                 transferId: "old-A", ownerKey: "A"))
        #expect(try Data(contentsOf: b.appending(path: "kept.mp3")) == Data("B's audio".utf8))
        #expect(manager.records["same"]?.state == .done)
    }

    @Test func aForeignOwnerCannotWriteEvenWhenEpisodeAndTransferIdentifiersMatch() throws {
        let disk = tempDisk(); defer { disk.erase() }
        try FileManager.default.createDirectory(at: disk.directory, withIntermediateDirectories: true)
        var record = DownloadRecord(episodeId: "same", remoteURL: "https://example.invalid/same.mp3", state: .downloading,
                                    taskAllowsMobile: false, oneOffMobile: false, isAuto: false)
        record.transferId = "same-transfer"
        try JSONEncoder().encode(["same": record]).write(to: disk.directory.appending(path: "downloads.json"), options: .atomic)
        let kept = disk.directory.appending(path: "same-same-transfer.mp3")
        try Data("B's existing audio".utf8).write(to: kept)
        let delegate = SessionDelegate(directory: disk.directory, ownerKey: "B")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let old = session.downloadTask(with: URL(string: record.remoteURL)!)
        old.taskDescription = DownloadTaskIdentity(episodeId: "same", transferId: "same-transfer", ownerKey: "A").description
        let temporary = FileManager.default.temporaryDirectory.appending(path: "poddle-foreign-owner-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Data("A's old audio".utf8).write(to: temporary)
        delegate.urlSession(session, downloadTask: old, didFinishDownloadingTo: temporary)
        #expect(try Data(contentsOf: kept) == Data("B's existing audio".utf8))
        #expect(FileManager.default.fileExists(atPath: temporary.path(percentEncoded: false)))
    }

    @Test func erasingAnotherOwnerDoesNotCancelTheCurrentOwnersBackgroundTask() async throws {
        let root = tempDisk(); defer { root.erase() }
        let a = root.directory.appending(path: "a")
        let b = root.directory.appending(path: "b")
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        var record = DownloadRecord(episodeId: "same", remoteURL: "https://example.invalid/same.mp3", state: .downloading,
                                    taskAllowsMobile: false, oneOffMobile: false, isAuto: false)
        record.transferId = "B-transfer"
        try JSONEncoder().encode(["same": record]).write(to: b.appending(path: "downloads.json"), options: .atomic)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let old = session.downloadTask(with: URL(string: record.remoteURL)!)
        old.taskDescription = DownloadTaskIdentity(episodeId: "same", transferId: "A-transfer", ownerKey: "A").description
        let kept = session.downloadTask(with: URL(string: record.remoteURL)!)
        kept.taskDescription = DownloadTaskIdentity(episodeId: "same", transferId: "B-transfer", ownerKey: "B").description
        let enumeration = DelayedDownloadEnumeration()
        let manager = DownloadManager(directory: b, ownerKey: "B", configuration: .ephemeral, monitor: nil,
                                      taskEnumerator: enumeration.take)
        enumeration.answer([kept])
        for _ in 0..<1000 where manager.taskIdentifier(for: "same") == nil { await Task.yield() }
        #expect(manager.taskIdentifier(for: "same") == kept.taskIdentifier)
        let erase = Task { try await manager.eraseOwner(directory: a, ownerKey: "A") }
        for _ in 0..<1000 where enumeration.count == 0 { await Task.yield() }
        enumeration.answer([old, kept])
        try await erase.value
        #expect(old.state == .canceling || old.state == .completed)
        #expect(kept.state == .suspended)
        #expect(manager.taskIdentifier(for: "same") == kept.taskIdentifier)
        #expect(manager.records["same"]?.transferId == "B-transfer")
    }
}

/// Keep the blocking wait off the main actor while the callback and erase run on dispatch queues.
private func waitForDownloadSignal(_ signal: DispatchSemaphore, seconds: Double = 5) -> Bool {
    signal.wait(timeout: .now() + seconds) == .success
}

extension DownloadOwnerTests {
    @Test func aDuplicateFinishPreservesTheFileAnotherManagerAlreadyCommitted() throws {
        let disk = tempDisk(); defer { disk.erase() }
        try FileManager.default.createDirectory(at: disk.directory, withIntermediateDirectories: true)
        var record = DownloadRecord(episodeId: "same", remoteURL: "https://example.invalid/same.mp3", state: .downloading,
                                    taskAllowsMobile: false, oneOffMobile: false, isAuto: false)
        record.transferId = "transfer"
        try JSONEncoder().encode(["same": record]).write(to: disk.directory.appending(path: "downloads.json"))
        let file = disk.directory.appending(path: "same-transfer.mp3")
        try Data("valid downloaded audio".utf8).write(to: file)
        let old = DownloadManager(directory: disk.directory, ownerKey: "A", configuration: .ephemeral,
                                  monitor: nil, taskEnumerator: DelayedDownloadEnumeration().take)
        let current = DownloadManager(directory: disk.directory, ownerKey: "A", configuration: .ephemeral,
                                      monitor: nil, taskEnumerator: DelayedDownloadEnumeration().take)
        let finished = SessionDelegate.Event.finished("same", taskId: 123, fileName: file.lastPathComponent,
                                                       bytes: 22, transferId: "transfer", ownerKey: "A")
        current.handle(finished)
        let saved = try Data(contentsOf: disk.directory.appending(path: "downloads.json"))
        old.handle(finished)
        #expect(current.localFile(for: "same") == file)
        #expect(FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
        #expect(try Data(contentsOf: disk.directory.appending(path: "downloads.json")) == saved)
    }

    @Test(arguments: [false, true]) func anotherManagersEraseFencesOldErrorsProgressAndMetadata(resume: Bool) throws {
        let root = tempDisk(); defer { root.erase() }
        let disk = LiveDisk(directory: root.directory.appending(path: "Application Support/Owner/Downloads"))
        try FileManager.default.createDirectory(at: disk.directory, withIntermediateDirectories: true)
        var record = DownloadRecord(episodeId: "private", remoteURL: "https://example.invalid/private.mp3", state: .downloading,
                                    taskAllowsMobile: false, oneOffMobile: false, isAuto: false)
        record.transferId = "old-transfer"
        let saved = try JSONEncoder().encode(["private": record])
        try saved.write(to: disk.directory.appending(path: "downloads.json"))
        let old = DownloadManager(directory: disk.directory, ownerKey: "A", configuration: .ephemeral,
                                  monitor: nil, taskEnumerator: DelayedDownloadEnumeration().take)
        let newer = DownloadManager(directory: disk.directory, ownerKey: "A", configuration: .ephemeral,
                                    monitor: nil, taskEnumerator: DelayedDownloadEnumeration().take)
        let oldDelegate = SessionDelegate(directory: disk.directory, ownerKey: "A")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.downloadTask(with: URL(string: record.remoteURL)!)
        task.taskDescription = DownloadTaskIdentity(episodeId: "private", transferId: "old-transfer", ownerKey: "A").description
        let forwarded = DownloadTestFlag()
        oldDelegate.send = { _ in forwarded.value = true }
        try newer.eraseForAccountDeletion()
        // The old manager's independent session permit still says true; disk retirement wins.
        #expect(!old.hasActiveOwner)
        old.handle(.progress("private", taskId: task.taskIdentifier, written: 50, expected: 100,
                             transferId: "old-transfer", ownerKey: "A"))
        #expect(old.records["private"]?.bytesWritten == 0)
        old.handle(.failed("private", taskId: task.taskIdentifier, message: "Old failure",
                           resumeData: resume ? Data("private resume".utf8) : nil, transferId: "old-transfer", ownerKey: "A"))
        old.setLoudness(-99, for: "private")
        old.setInForeground(false)
        old.setOrder(["private"])
        old.request("new", url: URL(fileURLWithPath: "/dev/null"))
        oldDelegate.saveRecords(saved, in: disk.directory)
        let resumeURL = old.resumeURL("private")
        oldDelegate.saveResume(Data("private resume".utf8), at: resumeURL, episodeId: "private", transferId: "old-transfer", ownerKey: "A")
        oldDelegate.urlSession(session, downloadTask: task, didWriteData: 50, totalBytesWritten: 50, totalBytesExpectedToWrite: 100)
        oldDelegate.urlSession(session, task: task, didCompleteWithError: URLError(.networkConnectionLost))
        #expect(!forwarded.value)
        #expect(old.records["new"] == nil)
        #expect(old.records["private"]?.loudness == nil)
        #expect(!FileManager.default.fileExists(atPath: disk.directory.appending(path: "downloads.json").path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: resumeURL.path(percentEncoded: false)))
        let relaunched = DownloadManager(directory: disk.directory, ownerKey: "A", configuration: .ephemeral,
                                         monitor: nil, taskEnumerator: { $0([]) })
        relaunched.request("new", url: URL(fileURLWithPath: "/dev/null"))
        #expect(!relaunched.hasActiveOwner && relaunched.records.isEmpty)
    }

    @Test func erasingAFromBRetiresOnlyAAndSurvivesRemovalOfAsWholeDirectory() async throws {
        let root = tempDisk(); defer { root.erase() }
        let support = root.directory.appending(path: "Application Support")
        let a = support.appending(path: "A/Downloads")
        let b = support.appending(path: "B/Downloads")
        let retiredA = support.appending(path: ".retired/A")
        let retiredB = support.appending(path: ".retired/B")
        var record = DownloadRecord(episodeId: "private", remoteURL: "https://example.invalid/private.mp3", state: .downloading,
                                    taskAllowsMobile: false, oneOffMobile: false, isAuto: false)
        record.transferId = "A-transfer"
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try JSONEncoder().encode(["private": record]).write(to: a.appending(path: "downloads.json"))
        let aEnumeration = DelayedDownloadEnumeration()
        let old = DownloadManager(directory: a, ownerKey: "A", retirementURL: retiredA, configuration: .ephemeral,
                                  monitor: nil, taskEnumerator: aEnumeration.take)
        let oldDelegate = SessionDelegate(directory: a, ownerKey: "A", retirementURL: retiredA)
        let stale = try Data(contentsOf: a.appending(path: "downloads.json"))
        record.transferId = "B-transfer"
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        try JSONEncoder().encode(["private": record]).write(to: b.appending(path: "downloads.json"))
        let before = try Data(contentsOf: b.appending(path: "downloads.json"))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let aTask = session.downloadTask(with: URL(string: record.remoteURL)!)
        aTask.taskDescription = DownloadTaskIdentity(episodeId: "private", transferId: "A-transfer", ownerKey: "A").description
        let bTask = session.downloadTask(with: URL(string: record.remoteURL)!)
        bTask.taskDescription = DownloadTaskIdentity(episodeId: "private", transferId: "B-transfer", ownerKey: "B").description
        let bEnumeration = DelayedDownloadEnumeration()
        let current = DownloadManager(directory: b, ownerKey: "B", retirementURL: retiredB, configuration: .ephemeral,
                                      monitor: nil, taskEnumerator: bEnumeration.take)
        bEnumeration.answer([bTask])
        for _ in 0..<1000 where current.taskIdentifier(for: "private") == nil { await Task.yield() }
        let erasing = Task { try await current.eraseOwner(directory: a, ownerKey: "A", retirementURL: retiredA) }
        for _ in 0..<1000 where bEnumeration.count == 0 { await Task.yield() }
        bEnumeration.answer([aTask, bTask])
        try await erasing.value
        aEnumeration.answer([aTask, bTask])
        for _ in 0..<100 { await Task.yield() }
        #expect(FileManager.default.fileExists(atPath: retiredA.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: retiredB.path(percentEncoded: false)))
        #expect(current.hasActiveOwner && bTask.state == .suspended)
        #expect(try Data(contentsOf: b.appending(path: "downloads.json")) == before)
        try FileManager.default.removeItem(at: a.deletingLastPathComponent())
        try FileManager.default.createDirectory(at: a.appending(path: ".resume"), withIntermediateDirectories: true)
        oldDelegate.saveRecords(stale, in: a)
        old.request("late", url: URL(fileURLWithPath: "/dev/null"))
        #expect(!old.hasActiveOwner && old.records["late"] == nil)
        #expect(!FileManager.default.fileExists(atPath: a.appending(path: "downloads.json").path(percentEncoded: false)))
        #expect(current.hasActiveOwner && bTask.state == .suspended)
    }

    @Test func ordinarySignOutPreservesAudioAndANewSignInCanResumeTheSameOwner() async throws {
        let disk = tempDisk(); defer { disk.erase() }
        let account = Account(config: LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!),
                              store: MemorySessionStore(), http: FakeAuthServer())
        try await account.signInForTesting(email: nil)
        let previousPermit = account.sessionPermit(userId: "user-1")
        try FileManager.default.createDirectory(at: disk.directory, withIntermediateDirectories: true)
        let file = disk.directory.appending(path: "kept.mp3")
        try Data("kept audio".utf8).write(to: file)
        let record = DownloadRecord(episodeId: "kept", remoteURL: "https://example.invalid/kept.mp3", state: .done,
                                    fileName: "kept.mp3", taskAllowsMobile: false, oneOffMobile: false, isAuto: false)
        try JSONEncoder().encode(["kept": record]).write(to: disk.directory.appending(path: "downloads.json"))
        let manager = DownloadManager(directory: disk.directory, ownerKey: "A", ownerIsCurrent: previousPermit,
                                      configuration: .ephemeral, monitor: nil, taskEnumerator: { $0([]) })
        let observer = account.observeSessionChanges { _ in
            if !manager.hasActiveOwner { manager.suspendOwner() }
        }
        defer { account.removeSessionObserver(observer) }
        await account.signOut()
        #expect(!manager.hasActiveOwner)
        #expect(manager.localFile(for: "kept") == nil)
        #expect(FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
        try await account.signInForTesting(email: nil)
        await manager.switchOwner(to: disk.directory, ownerKey: "A", ownerIsCurrent: account.sessionPermit(userId: "user-1"))
        #expect(!previousPermit())
        #expect(manager.hasActiveOwner)
        #expect(manager.localFile(for: "kept") == file)
    }

    @Test func reauthenticationDuringAnOwnerSwitchPreservesThePreviousDiskRecordsForRetry() async throws {
        let disk = tempDisk(); defer { disk.erase() }
        let account = Account(config: LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!),
                              store: MemorySessionStore(), http: FakeAuthServer())
        try await account.signInForTesting(email: nil)
        try FileManager.default.createDirectory(at: disk.directory, withIntermediateDirectories: true)
        let file = disk.directory.appending(path: "kept.mp3")
        try Data("kept audio".utf8).write(to: file)
        let record = DownloadRecord(episodeId: "kept", remoteURL: "https://example.invalid/kept.mp3", state: .done,
                                    fileName: "kept.mp3", taskAllowsMobile: false, oneOffMobile: false, isAuto: false)
        try JSONEncoder().encode(["kept": record]).write(to: disk.directory.appending(path: "downloads.json"))
        let enumeration = DelayedDownloadEnumeration()
        let manager = DownloadManager(directory: disk.directory, ownerKey: "A", ownerIsCurrent: account.sessionPermit(userId: "user-1"),
                                      configuration: .ephemeral, monitor: nil, taskEnumerator: enumeration.take)
        let observer = account.observeSessionChanges { _ in
            if !manager.hasActiveOwner { manager.suspendOwner() }
        }
        defer { account.removeSessionObserver(observer) }
        enumeration.answer([])
        for _ in 0..<100 { await Task.yield() }
        await account.signOut()
        try await account.signInForTesting(email: nil)
        let permit = account.sessionPermit(userId: "user-1")
        let switching = Task { await manager.switchOwner(to: disk.directory, ownerKey: "A", ownerIsCurrent: permit) }
        for _ in 0..<1000 where enumeration.count == 0 { await Task.yield() }
        await account.signOut()
        try await account.signInForTesting(email: nil)
        enumeration.answer([])
        await switching.value
        #expect(!manager.hasActiveOwner)
        #expect(manager.localFile(for: "kept") == nil)
        let retry = Task {
            await manager.switchOwner(to: disk.directory, ownerKey: "A", ownerIsCurrent: account.sessionPermit(userId: "user-1"))
        }
        for _ in 0..<1000 where enumeration.count == 0 { await Task.yield() }
        enumeration.answer([])
        await retry.value
        #expect(manager.hasActiveOwner)
        #expect(manager.localFile(for: "kept") == file)
        #expect(manager.records["kept"] == record)
    }

    @Test func aBackgroundDeletionRevokesDownloadsBeforeAnySceneHandlesTheAccountChange() async throws {
        let disk = tempDisk(); defer { disk.erase() }
        let account = Account(config: LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!),
                              store: MemorySessionStore(), http: FakeAuthServer())
        try await account.signInForTesting(email: nil)
        let permit = account.sessionPermit(userId: "user-1")
        try FileManager.default.createDirectory(at: disk.directory, withIntermediateDirectories: true)
        var active = DownloadRecord(episodeId: "active", remoteURL: "https://example.invalid/active.mp3", state: .downloading,
                                    taskAllowsMobile: false, oneOffMobile: false, isAuto: false)
        active.transferId = "old-transfer"
        let queued = DownloadRecord(episodeId: "queued", remoteURL: "https://example.invalid/queued.mp3", state: .queued,
                                    taskAllowsMobile: false, oneOffMobile: false, isAuto: false)
        try JSONEncoder().encode(["active": active, "queued": queued]).write(to: disk.directory.appending(path: "downloads.json"))
        let enumeration = DelayedDownloadEnumeration()
        let manager = DownloadManager(directory: disk.directory, ownerKey: "A", ownerIsCurrent: permit,
                                      configuration: .ephemeral, monitor: nil, taskEnumerator: enumeration.take)
        let observer = account.observeSessionChanges { _ in
            if !manager.hasActiveOwner { manager.suspendOwner() }
        }
        defer { account.removeSessionObserver(observer) }

        // A background sync receives authoritative deletion; no view or owner switch runs.
        #expect(await account.sessionRejected(.refused(code: "accountDeleted", message: "Deleted"), userId: "user-1"))
        #expect(!manager.hasActiveOwner)
        let persisted = try JSONDecoder().decode([String: DownloadRecord].self,
            from: Data(contentsOf: disk.directory.appending(path: "downloads.json")))
        #expect(persisted["active"]?.transferId == nil)
        #expect(persisted["active"]?.state == .queued)
        manager.setInForeground(false)
        manager.setOrder(["queued", "active"])
        manager.reconcile()
        manager.request("new", url: URL(string: "https://example.invalid/new.mp3")!)
        enumeration.answer([])
        for _ in 0..<100 { await Task.yield() }
        #expect(manager.records["active"]?.state == .queued)
        #expect(manager.records["queued"]?.state == .queued)
        #expect(manager.records["new"] == nil)
        #expect(manager.taskIdentifier(for: "active") == nil)
        #expect(manager.taskIdentifier(for: "queued") == nil)
        #expect(account.pendingCleanup.first?.phase == .confirmed)
    }

    @Test func aRetiredSessionCannotMoveAudioEvenBeforeItsMainActorObserverRuns() async throws {
        let disk = tempDisk(); defer { disk.erase() }
        let account = Account(config: LiveConfig(deploymentURL: URL(string: "http://127.0.0.1:3450")!),
                              store: MemorySessionStore(), http: FakeAuthServer())
        try await account.signInForTesting(email: nil)
        let permit = account.sessionPermit(userId: "user-1")
        try FileManager.default.createDirectory(at: disk.directory, withIntermediateDirectories: true)
        var record = DownloadRecord(episodeId: "private", remoteURL: "https://example.invalid/private.mp3", state: .downloading,
                                    taskAllowsMobile: false, oneOffMobile: false, isAuto: false)
        record.transferId = "old-transfer"
        try JSONEncoder().encode(["private": record]).write(to: disk.directory.appending(path: "downloads.json"))
        let delegate = SessionDelegate(directory: disk.directory, ownerKey: "A", ownerIsCurrent: permit)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let old = session.downloadTask(with: URL(string: record.remoteURL)!)
        old.taskDescription = DownloadTaskIdentity(episodeId: "private", transferId: "old-transfer", ownerKey: "A").description
        let temporary = disk.directory.appending(path: "temporary-audio")
        try Data("private old bytes".utf8).write(to: temporary)
        #expect(await account.sessionRejected(.refused(code: "accountDeleted", message: "Deleted"), userId: "user-1"))
        delegate.urlSession(session, downloadTask: old, didFinishDownloadingTo: temporary)
        #expect(FileManager.default.fileExists(atPath: temporary.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: disk.directory.appending(path: "private-old-transfer.mp3").path(percentEncoded: false)))
    }

    @Test func aLateLoudnessMeasurementCannotModifyAnotherOwnerOrAReplacementFile() async throws {
        let disk = tempDisk(); defer { disk.erase() }
        let a = disk.directory.appending(path: "a")
        let b = disk.directory.appending(path: "b")
        let record = DownloadRecord(episodeId: "same", remoteURL: "https://example.invalid/same.mp3", state: .done,
                                    fileName: "original.mp3", taskAllowsMobile: false, oneOffMobile: false, isAuto: false)
        for directory in [a, b] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("audio".utf8).write(to: directory.appending(path: "original.mp3"))
            try JSONEncoder().encode(["same": record]).write(to: directory.appending(path: "downloads.json"))
        }
        let manager = DownloadManager(directory: a, ownerKey: "A", configuration: .ephemeral, monitor: nil,
                                      taskEnumerator: { $0([]) })
        let oldFile = try #require(manager.localFile(for: "same"))
        await manager.switchOwner(to: b, ownerKey: "B")
        manager.setLoudness(-99, for: "same", ownerKey: "A", fileURL: oldFile)
        manager.setLoudness(-99, for: "same", ownerKey: "B", fileURL: oldFile)
        #expect(manager.loudness(for: "same") == nil)
        let currentFile = try #require(manager.localFile(for: "same"))
        manager.setLoudness(-18, for: "same", ownerKey: "B", fileURL: currentFile)
        #expect(manager.loudness(for: "same") == -18)
        manager.remove("same")
        try Data("replacement".utf8).write(to: b.appending(path: "replacement.mp3"))
        var replacement = record
        replacement.fileName = "replacement.mp3"
        try JSONEncoder().encode(["same": replacement]).write(to: b.appending(path: "downloads.json"))
        let relaunched = DownloadManager(directory: b, ownerKey: "B", configuration: .ephemeral, monitor: nil,
                                         taskEnumerator: { $0([]) })
        relaunched.setLoudness(-99, for: "same", ownerKey: "B", fileURL: currentFile)
        #expect(relaunched.loudness(for: "same") == nil)
    }

    @Test func aSwitchingServiceHidesThePreviousOwnersMediaWhileSystemEnumerationWaits() async throws {
        let root = tempDisk(); defer { root.erase() }
        let a = root.directory.appending(path: "a")
        let b = root.directory.appending(path: "b")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try Data("A's audio".utf8).write(to: a.appending(path: "a.mp3"))
        let record = DownloadRecord(episodeId: "a", remoteURL: "https://example.invalid/a.mp3", state: .done,
                                    fileName: "a.mp3", taskAllowsMobile: false, oneOffMobile: false, isAuto: false)
        try JSONEncoder().encode(["a": record]).write(to: a.appending(path: "downloads.json"), options: .atomic)
        let enumeration = DelayedDownloadEnumeration()
        let manager = DownloadManager(directory: a, ownerKey: "A", configuration: .ephemeral, monitor: nil,
                                      taskEnumerator: enumeration.take)
        let changing = Task { await manager.switchOwner(to: b, ownerKey: "B") }
        for _ in 0..<1000 where enumeration.count < 2 { await Task.yield() }
        #expect(enumeration.count == 2)
        #expect(manager.records.isEmpty)
        #expect(manager.localFile(for: "a") == nil)
        #expect(FileManager.default.fileExists(atPath: a.appending(path: "a.mp3").path(percentEncoded: false)))
        enumeration.answer([])
        await changing.value
        #expect(manager.ownerKey == "B")
        #expect(manager.records.isEmpty)
    }
}

/// One that ended while the app was closed is still listed when it opens, and how it ended arrives just after.
@Suite @MainActor struct DownloadsThatEndedWhileClosedTests {
    @Test(arguments: [true, false]) func theyArentStartedOver(finished: Bool) async throws {
        let disk = tempDisk(); defer { disk.erase() }
        let files = FileManager.default
        try files.createDirectory(at: disk.directory, withIntermediateDirectories: true)
        var record = DownloadRecord(episodeId: "ep", remoteURL: "https://example.invalid/ep.mp3", state: .downloading,
                                    taskAllowsMobile: false, oneOffMobile: false, isAuto: true)
        record.transferId = "transfer"
        try JSONEncoder().encode(["ep": record]).write(to: disk.directory.appending(path: "downloads.json"))
        let audio = disk.directory.appending(path: "ep-transfer.mp3")
        try Data("audio".utf8).write(to: audio)

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.downloadTask(with: audio)
        task.taskDescription = DownloadTaskIdentity(episodeId: "ep", transferId: "transfer", ownerKey: "A").description
        task.resume()
        for _ in 0..<400 where task.state != .completed { try await Task.sleep(for: .milliseconds(5)) }
        #expect(task.state == .completed)

        let enumeration = DelayedDownloadEnumeration()
        let manager = DownloadManager(directory: disk.directory, ownerKey: "A", configuration: .ephemeral, monitor: nil,
                                      taskEnumerator: enumeration.take)
        enumeration.answer([task])
        for _ in 0..<1000 where manager.taskIdentifier(for: "ep") == nil { await Task.yield() }
        if finished {
            manager.handle(.finished("ep", taskId: task.taskIdentifier, fileName: audio.lastPathComponent, bytes: 5, transferId: "transfer", ownerKey: "A"))
            #expect(manager.localFile(for: "ep") == audio)
        } else {
            // Swiped away in the app switcher, iOS stops it and hands over what it had.
            manager.handle(.failed("ep", taskId: task.taskIdentifier, message: "Cancelled", resumeData: Data("so far".utf8), transferId: "transfer", ownerKey: "A"))
            #expect(manager.records["ep"]?.state == .pausedForWifi)
            #expect(files.contents(atPath: manager.resumeURL("ep").path(percentEncoded: false)) == Data("so far".utf8))
        }
        #expect(manager.records["ep"]?.transferId == "transfer")
    }

    private func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    /// Its finish handed over the way iOS does, after `meanwhile` has happened to the download.
    private func finishes(on network: NetworkPath, meanwhile: @MainActor (DownloadManager) async -> Void) async throws -> (DownloadManager, kept: Bool) {
        let disk = tempDisk()
        let files = FileManager.default
        try files.createDirectory(at: disk.directory, withIntermediateDirectories: true)
        // Never answers (TEST-NET-1), so one that's started over is still going when the old one's file arrives.
        let url = URL(string: "http://192.0.2.1/ep.mp3")!
        var record = DownloadRecord(episodeId: "ep", remoteURL: url.absoluteString, state: .downloading,
                                    taskAllowsMobile: true, oneOffMobile: false, isAuto: true)
        record.transferId = "transfer"
        try JSONEncoder().encode(["ep": record]).write(to: disk.directory.appending(path: "downloads.json"))

        let session = URLSession(configuration: .ephemeral)
        let task = session.downloadTask(with: url)
        task.taskDescription = DownloadTaskIdentity(episodeId: "ep", transferId: "transfer", ownerKey: "A").description
        task.cancel()
        for _ in 0..<400 where task.state != .completed { try await Task.sleep(for: .milliseconds(5)) }
        #expect(task.state == .completed)

        let enumeration = DelayedDownloadEnumeration()
        let manager = DownloadManager(directory: disk.directory, ownerKey: "A", configuration: .ephemeral, monitor: ManualNetworkMonitor(network),
                                      defaults: UserDefaults(suiteName: "poddle-ended-\(UUID().uuidString)")!, taskEnumerator: enumeration.take)
        await waitFor { manager.network == network }
        enumeration.answer([task])
        await meanwhile(manager)

        let events = AsyncStream.makeStream(of: SessionDelegate.Event.self)
        let delegate = SessionDelegate(directory: disk.directory, ownerKey: "A")
        delegate.send = { events.continuation.yield($0) }
        let temporary = files.temporaryDirectory.appending(path: "poddle-ended-\(UUID().uuidString)")
        try Data("audio".utf8).write(to: temporary)
        delegate.urlSession(session, downloadTask: task, didFinishDownloadingTo: temporary)
        events.continuation.finish()
        for await event in events.stream { manager.handle(event) }
        try? files.removeItem(at: temporary)
        session.invalidateAndCancel()
        let kept = files.fileExists(atPath: disk.directory.appending(path: "ep-transfer.mp3").path(percentEncoded: false))
        return (manager, kept)
    }

    /// "Allow mobile for 1 hour" ran out while the app was closed. The rules are applied as it opens,
    /// just before the finish arrives, and start the download over (on Wi-Fi) or pause it (on mobile).
    @Test(arguments: [NetworkPath.wifi, .mobile]) func itsFileIsKeptEvenIfTheRulesStoppedItFirst(network: NetworkPath) async throws {
        let (manager, kept) = try await finishes(on: network) { manager in
            await waitFor { network == .wifi ? manager.records["ep"]?.transferId != "transfer" : manager.records["ep"]?.state == .pausedForWifi }
            #expect(manager.records["ep"]?.state == (network == .wifi ? .downloading : .pausedForWifi))
        }
        defer { try? FileManager.default.removeItem(at: manager.directory) }
        #expect(kept)
        #expect(manager.localFile(for: "ep")?.lastPathComponent == "ep-transfer.mp3")
        // Nothing left fetching it again, and the next launch still has it.
        #expect(manager.taskIdentifier(for: "ep") == nil)
        let relaunched = DownloadManager(directory: manager.directory, ownerKey: "A", configuration: .ephemeral, monitor: nil, taskEnumerator: { $0([]) })
        #expect(relaunched.localFile(for: "ep") != nil)
    }

    @Test(arguments: [nil, "http://192.0.2.1/another.mp3"]) func itsFileIsntKeptOnceItsRemovedOrIsForAnotherAddress(replacement: String?) async throws {
        let (manager, kept) = try await finishes(on: .wifi) { manager in
            await waitFor { manager.records["ep"]?.transferId != "transfer" }
            manager.remove("ep")
            if let replacement { manager.request("ep", url: URL(string: replacement)!) }
        }
        defer { try? FileManager.default.removeItem(at: manager.directory) }
        #expect(!kept)
        #expect(manager.localFile(for: "ep") == nil)
        #expect(manager.records["ep"]?.remoteURL == replacement)
        manager.remove("ep")
    }
}

/// A full disk, stood in for by a folder nothing can be written to.
@Suite @MainActor struct FullDiskDownloadTests {
    private let files = FileManager.default

    private func setWritable(_ writable: Bool, _ directory: URL) throws {
        for folder in [directory.appending(path: ".resume"), directory] {
            try files.setAttributes([.posixPermissions: writable ? 0o700 : 0o500], ofItemAtPath: folder.path(percentEncoded: false))
        }
    }

    /// A manager with one download on its way, whose disk then fills up.
    private func downloading(in directory: URL, allowsMobile: Bool = false, monitor: ManualNetworkMonitor? = nil) throws -> DownloadManager {
        try files.createDirectory(at: directory.appending(path: ".resume"), withIntermediateDirectories: true)
        var record = DownloadRecord(episodeId: "ep", remoteURL: "https://example.invalid/ep.mp3", state: .downloading,
                                    taskAllowsMobile: allowsMobile, oneOffMobile: false, isAuto: false)
        record.transferId = "transfer"
        try JSONEncoder().encode(["ep": record]).write(to: directory.appending(path: "downloads.json"))
        try Data("audio".utf8).write(to: directory.appending(path: "ep-transfer.mp3"))
        let manager = DownloadManager(directory: directory, ownerKey: "A", configuration: .ephemeral, monitor: monitor,
                                      taskEnumerator: DelayedDownloadEnumeration().take)
        try setWritable(false, directory)
        return manager
    }

    @Test(arguments: [true, false]) func aDownloadThatStopsIsntStuckAsDownloading(canResume: Bool) throws {
        let disk = tempDisk(); defer { disk.erase() }
        let manager = try downloading(in: disk.directory)
        defer { try? setWritable(true, disk.directory) }
        manager.handle(.failed("ep", taskId: 1, message: "Dropped", resumeData: canResume ? Data("so far".utf8) : nil,
                               transferId: "transfer", ownerKey: "A"))
        #expect(manager.records["ep"]?.state == (canResume ? .pausedForWifi : .failed))
    }

    @Test func aDownloadThatFinishesIsKept() throws {
        let disk = tempDisk(); defer { disk.erase() }
        let manager = try downloading(in: disk.directory)
        defer { try? setWritable(true, disk.directory) }
        manager.handle(.finished("ep", taskId: 1, fileName: "ep-transfer.mp3", bytes: 5, transferId: "transfer", ownerKey: "A"))
        let file = disk.directory.appending(path: "ep-transfer.mp3")
        #expect(manager.localFile(for: "ep") == file)
        // Once there's room, the next save has it.
        try setWritable(true, disk.directory)
        manager.setLoudness(-14, for: "ep")
        let relaunched = DownloadManager(directory: disk.directory, ownerKey: "A", configuration: .ephemeral, monitor: nil, taskEnumerator: { $0([]) })
        #expect(relaunched.localFile(for: "ep") == file)
    }

    /// Nor could it be saved that the rules on mobile data had just paused it.
    @Test func soIsOneThatWasPausedAsItFinished() async throws {
        let disk = tempDisk(); defer { disk.erase() }
        let manager = try downloading(in: disk.directory, allowsMobile: true, monitor: ManualNetworkMonitor(.mobile))
        defer { try? setWritable(true, disk.directory) }
        for _ in 0..<200 where manager.records["ep"]?.state != .pausedForWifi { try await Task.sleep(for: .milliseconds(5)) }
        #expect(manager.records["ep"]?.state == .pausedForWifi)
        manager.handle(.finished("ep", taskId: 1, fileName: "ep-transfer.mp3", bytes: 5, transferId: "transfer", ownerKey: "A",
                                 remoteURL: "https://example.invalid/ep.mp3"))
        #expect(manager.localFile(for: "ep") == disk.directory.appending(path: "ep-transfer.mp3"))
    }

    /// The markers that refuse late writes need a little room themselves. Someone with nothing
    /// downloaded still has their library's copy and artwork to give up.
    @Test(arguments: ["Downloads/big.mp3", "cache.json"]) func deletingAnAccountMakesItsOwnRoom(inTheWay: String) throws {
        let disk = tempDisk(); defer { disk.erase() }
        let account = disk.directory.appending(path: "A"), retirement = disk.directory.appending(path: ".retired/A")
        let downloads = account.appending(path: "Downloads"), big = account.appending(path: inTheWay)
        try files.createDirectory(at: big.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("big".utf8).write(to: big)
        let path = big.path(percentEncoded: false)
        let delegate = SessionDelegate(directory: downloads, ownerKey: "A", retirementURL: retirement, writeMarker: { url in
            if FileManager.default.fileExists(atPath: path) { throw CocoaError(.fileWriteOutOfSpace) }
            try Data().write(to: url)
        })
        try delegate.eraseStoredFiles(otherFiles: [account])
        #expect(!files.fileExists(atPath: path))
        #expect(files.fileExists(atPath: retirement.path(percentEncoded: false)))
        #expect(!delegate.permitsFiles(in: downloads))
    }
}

/// Records another build wrote are kept, but only ever for the account they belong to.
@Suite @MainActor struct UnreadableDownloadOwnerTests {
    let files = FileManager.default

    /// An index with a download on its way and a record this build can't read.
    private func seed(_ directory: URL, transferId: String) throws {
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let kept = DownloadRecord(episodeId: "kept", remoteURL: "https://example.invalid/kept.mp3", transferId: transferId, state: .downloading,
                                  taskAllowsMobile: false, oneOffMobile: false, isAuto: false)
        let index: [String: JSONValue] = ["kept": try JSONValue.decode(JSONEncoder().encode(kept)),
                                          "newer": ["episodeId": "newer", "source": ["kind": "cdn"]]]
        try JSONEncoder().encode(index).write(to: directory.appending(path: "downloads.json"))
    }
    private func index(_ directory: URL) throws -> String { String(decoding: try Data(contentsOf: directory.appending(path: "downloads.json")), as: UTF8.self) }
    private func names(_ directory: URL) throws -> Set<String> { Set(try files.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) }
    private func exists(_ url: URL) -> Bool { files.fileExists(atPath: url.path(percentEncoded: false)) }

    private func finish(_ task: URLSessionDownloadTask, through delegate: SessionDelegate, _ session: URLSession) throws -> URL {
        let temporary = files.temporaryDirectory.appending(path: "poddle-finished-\(UUID().uuidString)")
        try Data("audio".utf8).write(to: temporary)
        delegate.urlSession(session, downloadTask: task, didFinishDownloadingTo: temporary)
        return temporary
    }

    @Test func oneUnreadableRecordDoesntRefuseTheOtherDownloads() throws {
        let disk = tempDisk(); defer { disk.erase() }
        try seed(disk.directory, transferId: "transfer")
        let session = URLSession(configuration: .ephemeral); defer { session.invalidateAndCancel() }
        let task = session.downloadTask(with: URL(string: "https://example.invalid/kept.mp3")!)
        task.taskDescription = DownloadTaskIdentity(episodeId: "kept", transferId: "transfer", ownerKey: "A").description
        // Before any manager has loaded, as after a background launch.
        let temporary = try finish(task, through: SessionDelegate(directory: disk.directory, ownerKey: "A"), session)
        defer { try? files.removeItem(at: temporary) }
        let file = disk.directory.appending(path: "kept-transfer.mp3")
        #expect(exists(file))
        let manager = DownloadManager(directory: disk.directory, ownerKey: "A", configuration: .ephemeral, monitor: nil,
                                      taskEnumerator: DelayedDownloadEnumeration().take)
        manager.handle(.finished("kept", taskId: task.taskIdentifier, fileName: file.lastPathComponent, bytes: 5, transferId: "transfer", ownerKey: "A"))
        #expect(manager.localFile(for: "kept") == file)
        #expect(try index(disk.directory).contains("cdn"))
    }

    @Test func aTaskForAnUnreadableRecordIsTakenOnOnlyForItsOwner() async throws {
        let disk = tempDisk(); defer { disk.erase() }
        try seed(disk.directory, transferId: "transfer")
        let session = URLSession(configuration: .ephemeral); defer { session.invalidateAndCancel() }
        func task(_ owner: String) -> URLSessionDownloadTask {
            var request = URLRequest(url: URL(string: "https://example.invalid/newer.mp3")!)
            // As the app makes them: one that could use mobile data would be restarted.
            request.allowsExpensiveNetworkAccess = false
            let task = session.downloadTask(with: request)
            task.taskDescription = DownloadTaskIdentity(episodeId: "newer", transferId: "transfer-\(owner)", ownerKey: owner).description
            return task
        }
        let theirs = task("B"), ours = task("A")
        let enumeration = DelayedDownloadEnumeration()
        let manager = DownloadManager(directory: disk.directory, ownerKey: "A", configuration: .ephemeral, monitor: nil,
                                      taskEnumerator: enumeration.take)
        enumeration.answer([theirs, ours])
        for _ in 0..<1000 where manager.taskIdentifier(for: "newer") == nil { await Task.yield() }
        #expect(manager.taskIdentifier(for: "newer") == ours.taskIdentifier)
        #expect(ours.state == .suspended)
        #expect(theirs.state == .canceling || theirs.state == .completed)
        let file = disk.directory.appending(path: "newer-transfer-A.mp3")
        try Data("audio".utf8).write(to: file)
        manager.handle(.finished("newer", taskId: ours.taskIdentifier, fileName: file.lastPathComponent, bytes: 5, transferId: "transfer-A", ownerKey: "A"))
        #expect(manager.localFile(for: "newer") == file)
    }

    @Test func aFileThatFinishedForAnUnreadableRecordIsKeptUntilItsAccountIsDeleted() async throws {
        let disk = tempDisk(); defer { disk.erase() }
        try seed(disk.directory, transferId: "transfer")
        let manager = DownloadManager(directory: disk.directory, ownerKey: "A", configuration: .ephemeral, monitor: nil, taskEnumerator: { $0([]) })
        func finished(_ episode: String, owner: String) throws -> URL {
            let file = disk.directory.appending(path: "\(episode)-\(owner).mp3")
            try Data("audio".utf8).write(to: file)
            manager.handle(.finished(episode, taskId: 7, fileName: file.lastPathComponent, bytes: 5, transferId: "transfer-\(owner)", ownerKey: owner))
            return file
        }
        let file = try finished("newer", owner: "A")
        #expect(manager.localFile(for: "newer") == file)
        // The same episode for someone else is never taken on.
        _ = try finished("other", owner: "B")
        #expect(manager.records["other"] == nil)
        try await manager.cancelAllForAccountDeletion()
        #expect(try names(disk.directory) == [".account-deleted", ".resume"])
        let late = try finished("newer", owner: "A")
        #expect(manager.records.isEmpty)
        #expect(!exists(late))
    }

    @Test func unreadableRecordsNeverReachTheNextAccount() async throws {
        let root = tempDisk(); defer { root.erase() }
        let a = root.directory.appending(path: "A/Downloads"), b = root.directory.appending(path: "B/Downloads")
        try seed(a, transferId: "transfer")
        let manager = DownloadManager(directory: a, ownerKey: "A", configuration: .ephemeral, monitor: nil, taskEnumerator: { $0([]) })
        await manager.switchOwner(to: b, ownerKey: "B")
        manager.request("theirs", url: URL(string: "http://192.0.2.1/theirs.mp3")!)
        #expect(try index(b).contains("theirs"))
        #expect(try !index(b).contains("newer"))
        #expect(try index(a).contains("cdn"))
        // B's index is whole, so an unknown transfer isn't taken on because A's wasn't.
        manager.handle(.finished("stray", taskId: 9, fileName: "stray.mp3", bytes: 5, transferId: "unknown", ownerKey: "B"))
        #expect(manager.records["stray"] == nil)
        manager.remove("theirs")
    }

    @Test func deletionErasesAMovedAsideIndexAndTheFilesOnlyItKnewAbout() async throws {
        let root = tempDisk(); defer { root.erase() }
        let a = root.directory.appending(path: "A/Downloads"), b = root.directory.appending(path: "B/Downloads")
        try files.createDirectory(at: a, withIntermediateDirectories: true)
        try Data(#"{"version":2,"records":{"private":{"episodeId":"private"}}}"#.utf8).write(to: a.appending(path: "downloads.json"))
        try Data("audio".utf8).write(to: a.appending(path: "private.mp3"))
        let manager = DownloadManager(directory: a, ownerKey: "A", configuration: .ephemeral, monitor: nil, taskEnumerator: { $0([]) })
        #expect(try names(a).contains { $0.hasPrefix("downloads-unreadable-") })
        await manager.switchOwner(to: b, ownerKey: "B")
        try await manager.eraseOwner(directory: a, ownerKey: "A")
        #expect(try names(a) == [".account-deleted"])
    }
}
