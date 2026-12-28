#if DEBUG
import Foundation
import PoddleKit

enum DeletionChecks {
    static func seedPendingOwner(config: LiveConfig) {
        let defaults = UserDefaults.standard
        guard ["127.0.0.1", "localhost"].contains(config.deploymentURL.host() ?? ""),
              let userId = defaults.string(forKey: "PoddlePendingDeletedOwner"),
              let requestId = defaults.string(forKey: "PoddlePendingDeletionReceipt"),
              !defaults.bool(forKey: "PoddlePendingOwnerSeeded") else { return }
        let files = LocalAccountFiles(userId: userId, deploymentURL: config.deploymentURL)
        do {
            try FileAccountCleanupStore(deployment: config).save([AccountCleanup(userId: userId, requestId: requestId, phase: .requested)])
            try LiveDisk.forUser(userId, deployment: config.deploymentURL).save(LiveCache())
            try LiveDisk.forUser(userId, deployment: config.deploymentURL).save(OutboxFile())
            try seedMedia(files: files, episodeId: "retired-fixture", name: "retired-owner")
            defaults.set(true, forKey: "PoddlePendingOwnerSeeded")
        } catch { defaults.set(false, forKey: "PoddlePendingOwnerSeeded") }
    }

    static func seedMedia(files: LocalAccountFiles, episodeId: String, name: String) throws {
        for file in [files.downloadsDirectory.appending(path: "\(name).mp3"), files.artworkDirectory.appending(path: "\(name).png")] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("fixture".utf8).write(to: file, options: .atomic)
        }
        let now = Date().timeIntervalSince1970 * 1000
        let report = SessionInput(sessionId: "\(name)-report", episodeId: episodeId, deviceId: "fixture", startedAt: now - 1_000,
            endedAt: now, contentStart: 0, contentEnd: 1, rate: 1, smartSpeed: false, smartRemovedContent: 0, voiceBoost: false,
            route: nil, utcOffsetMinutes: 0)
        try FileManager.default.createDirectory(at: files.directory, withIntermediateDirectories: true)
        try JSONEncoder().encode([report.sessionId: report]).write(to: files.sessionsURL, options: .atomic)
    }

    static func scopeStatus(account: Account, playing: Bool, episodeId: String?) -> String {
        let defaults = UserDefaults.standard
        guard let old = defaults.string(forKey: "PoddlePendingDeletedOwner"), let current = account.userId else { return "Checking owners" }
        let files = LocalAccountFiles(userId: current, deploymentURL: account.config.deploymentURL)
        let manager = FileManager.default
        let currentKept = playing && episodeId != nil && manager.fileExists(atPath: files.downloadsDirectory.appending(path: "current-owner.mp3").path(percentEncoded: false))
            && manager.fileExists(atPath: files.artworkDirectory.appending(path: "current-owner.png").path(percentEncoded: false))
            && manager.fileExists(atPath: files.sessionsURL.path(percentEncoded: false))
        if defaults.bool(forKey: "PoddleFailRetiredCleanup") {
            let failed = defaults.object(forKey: "PoddleCleanupFailureCode") != nil
            return currentKept && failed && account.pendingCleanup.contains(where: { $0.userId == old && $0.phase == .confirmed })
                ? "Cleanup waiting; current account ready" : "Checking owners"
        }
        let oldFiles = LocalAccountFiles(userId: old, deploymentURL: account.config.deploymentURL)
        let oldGone = !manager.fileExists(atPath: oldFiles.directory.path(percentEncoded: false)) && !manager.fileExists(atPath: oldFiles.artworkDirectory.path(percentEncoded: false))
            && !account.pendingCleanup.contains(where: { $0.userId == old })
        return currentKept && oldGone ? "Other account cleared; playback kept" : "Checking owners"
    }

    static func seedLocalFiles() {
        guard UserDefaults.standard.bool(forKey: "PoddleSeedDeletionFiles"),
              !UserDefaults.standard.bool(forKey: "PoddleDeletionFilesSeeded") else { return }
        let audio = DownloadManager.defaultDirectory.appending(path: "account-deletion-check.mp3")
        let artwork = URL.cachesDirectory.appending(path: "Artwork/account-deletion-check.png")
        let reports = URL.applicationSupportDirectory.appending(path: "pending-sessions.json")
        do {
            for file in [audio, artwork, reports] {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("{}".utf8).write(to: file, options: .atomic)
            }
            UserDefaults.standard.set(true, forKey: "PoddleDeletionFilesSeeded")
        } catch {
            UserDefaults.standard.set(false, forKey: "PoddleDeletionFilesSeeded")
        }
    }
}

/// Test the real committed transaction with a response lost at the native HTTP boundary.
struct DeletionCheckHTTP: ConvexHTTPCalling {
    let config: LiveConfig
    func call(_ kind: String, _ path: String, _ args: [String: JSONValue], token: String?) async throws -> JSONValue {
        if path == "auth:refreshSession", UserDefaults.standard.bool(forKey: "PoddleForceNoSessionNow") {
            return ["kind": "noSession"]
        }
        if ["users:deletionReceipt", "users:isDeleted"].contains(path), UserDefaults.standard.bool(forKey: "PoddleReleaseOldReceiptWhilePlaying"),
           !UserDefaults.standard.bool(forKey: "PoddleOldReceiptReleased") {
            throw AccountError.network("Receipt deliberately held until playback")
        }
        let result = try await ConvexHTTP(deploymentURL: config.deploymentURL).call(kind, path, args, token: token)
        if path == "users:deleteAccount", UserDefaults.standard.bool(forKey: "PoddleDropDeletionReply") {
            throw AccountError.network("Deletion reply deliberately lost")
        }
        return result
    }
}
#endif
