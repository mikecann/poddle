import Foundation
import Testing
@testable import PoddleKit

/// Moving the files from before accounts had folders into their owner's folder.
@MainActor @Suite struct LegacyAdoptionTests {
    private let deployment = URL(string: "https://legacy-adoption-test.convex.cloud")!

    private func files(_ root: URL, _ userId: String?) -> LocalAccountFiles {
        LocalAccountFiles(userId: userId, deploymentURL: deployment,
            applicationSupportDirectory: root.appending(path: "support"), cachesDirectory: root.appending(path: "cache"))
    }

    private func ownership(_ root: URL) -> LegacyFileOwnership {
        LegacyFileOwnership(primary: FileLegacyOwnerStore(url: root.appending(path: "a.json")), fallback: FileLegacyOwnerStore(url: root.appending(path: "b.json")))
    }

    private func write(_ text: String, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }

    /// What the version before this one leaves behind once everyone's signed out: media in one
    /// place, and a folder with only a cache for each person who has signed in.
    private func signedOutDevice(_ root: URL, accounts: [String]) throws {
        try write("audio", to: root.appending(path: "support/Downloads/private.mp3"))
        for id in accounts { try LiveDisk(directory: files(root, id).directory).save(LiveCache()) }
    }

    private func launch(_ root: URL, ownership: LegacyFileOwnership) -> Account {
        Account(config: LiveConfig(deploymentURL: deployment), store: MemorySessionStore(), http: FakeAuthServer(),
            legacyOwnership: ownership, localFiles: files(root, nil))
    }

    @Test func updatingWhileSignedOutKeepsTheOnlyPersonsDownloads() throws {
        let disk = tempDisk(); defer { disk.erase() }
        let root = disk.directory
        try signedOutDevice(root, accounts: ["A"])
        _ = launch(root, ownership: ownership(root))
        // Settled before anyone can sign in, and it survives a relaunch.
        let relaunched = ownership(root)
        #expect(try relaunched.owner() == files(root, "A").ownerKey)
        try files(root, "B").adoptLegacyFiles(ownership: relaunched)
        #expect(exists(root.appending(path: "support/Downloads/private.mp3")))
        #expect(!exists(files(root, "B").downloadsDirectory))
        try files(root, "A").adoptLegacyFiles(ownership: relaunched)
        #expect(exists(files(root, "A").downloadsDirectory.appending(path: "private.mp3")))
    }

    enum Device: CaseIterable { case twoPeople, noFolderYet, newcomerFromThisVersion, someoneElseWasDeleted, alreadyClaimed }

    @Test(arguments: Device.allCases) func oldFilesAreNotGuessedAt(on device: Device) throws {
        let disk = tempDisk(); defer { disk.erase() }
        let root = disk.directory
        try signedOutDevice(root, accounts: device == .twoPeople ? ["A", "B"] : device == .noFolderYet ? [] : ["A"])
        let owner = ownership(root)
        switch device {
        case .twoPeople, .noFolderYet: break
        // This version makes the Downloads folder as somebody signs in.
        case .newcomerFromThisVersion: try FileManager.default.createDirectory(at: files(root, "A").downloadsDirectory, withIntermediateDirectories: true)
        case .someoneElseWasDeleted: try write("", to: files(root, "B").retirementURL!)
        case .alreadyClaimed:
            owner.noteOriginalOwner(files(root, "B").ownerKey)
            #expect(try owner.claim(files(root, "B").ownerKey))
        }
        _ = launch(root, ownership: owner)
        #expect(try ownership(root).owner() == (device == .alreadyClaimed ? files(root, "B").ownerKey : nil))
        #expect(!owner.isOriginalOwner(files(root, "A").ownerKey))
        #expect(exists(root.appending(path: "support/Downloads/private.mp3")))
    }

    private func records(_ file: URL) throws -> JSONValue { try JSONValue.decode(Data(contentsOf: file)) }

    /// A first try failed part way, and the app has since started an index and reports of its own.
    @Test func aRetriedAdoptionKeepsOldAndNewRecords() throws {
        let disk = tempDisk(); defer { disk.erase() }
        let root = disk.directory, a = files(root, "A")
        let old: JSONValue = ["old": ["from": "old"], "both": ["from": "old"]], new: JSONValue = ["new": ["from": "new"], "both": ["from": "new"]]
        let pairs = [(root.appending(path: "support/Downloads/downloads.json"), a.downloadsDirectory.appending(path: "downloads.json")),
                     (root.appending(path: "support/pending-sessions.json"), a.sessionsURL)]
        for (from, to) in pairs {
            try write(old.jsonString, to: from)
            try write(new.jsonString, to: to)
        }
        try write("audio", to: root.appending(path: "support/Downloads/old.mp3"))
        let owner = ownership(root); owner.noteOriginalOwner(a.ownerKey)
        try a.adoptLegacyFiles(ownership: owner)
        for (from, to) in pairs {
            #expect(try records(to) == ["old": ["from": "old"], "both": ["from": "new"], "new": ["from": "new"]])
            #expect(!exists(from))
        }
        #expect(exists(a.downloadsDirectory.appending(path: "old.mp3")))
    }

    /// Its file is moving in beside it, so starting that episode again in the meantime doesn't lose it.
    @Test func aRetriedAdoptionKeepsAFinishedDownload() throws {
        let disk = tempDisk(); defer { disk.erase() }
        let root = disk.directory, a = files(root, "A")
        try write(#"{"kept":{"state":"done","fileName":"kept.mp3"},"both":{"state":"done","fileName":"old.mp3"},"neither":{"state":"queued","bytesWritten":1}}"#,
                  to: root.appending(path: "support/Downloads/downloads.json"))
        try write("audio", to: root.appending(path: "support/Downloads/kept.mp3"))
        try write(#"{"kept":{"state":"downloading"},"both":{"state":"done","fileName":"new.mp3"},"neither":{"state":"queued","bytesWritten":2}}"#,
                  to: a.downloadsDirectory.appending(path: "downloads.json"))
        let owner = ownership(root); owner.noteOriginalOwner(a.ownerKey)
        try a.adoptLegacyFiles(ownership: owner)
        #expect(try records(a.downloadsDirectory.appending(path: "downloads.json")) == [
            "kept": ["state": "done", "fileName": "kept.mp3"], "both": ["state": "done", "fileName": "new.mp3"],
            "neither": ["state": "queued", "bytesWritten": 2],
        ])
        #expect(exists(a.downloadsDirectory.appending(path: "kept.mp3")))
    }

    /// Without the old list nothing would know about a file that moves later.
    @Test func theOldListOfDownloadsGoesOnceItsFilesHaveMoved() throws {
        let names = (1...8).map { "episode-\($0).mp3" }
        let list = "{" + names.map { #""\#($0)":{"state":"done","fileName":"\#($0)"}"# }.joined(separator: ",") + "}"
        for stuck in names { // The disk decides which it lists first, so each has a go at stopping the rest.
            let disk = tempDisk(); defer { disk.erase() }
            let root = disk.directory, a = files(root, "A"), old = root.appending(path: "support/Downloads")
            try write(list, to: old.appending(path: "downloads.json"))
            for name in names { try write("audio", to: old.appending(path: name)) }
            try write("{}", to: a.downloadsDirectory.appending(path: "downloads.json"))
            var file = old.appending(path: stuck), values = URLResourceValues()
            values.isUserImmutable = true
            try file.setResourceValues(values)
            let owner = ownership(root); owner.noteOriginalOwner(a.ownerKey)
            #expect(throws: (any Error).self) { try a.adoptLegacyFiles(ownership: owner) }
            #expect(exists(old.appending(path: "downloads.json")))
            values.isUserImmutable = false
            try file.setResourceValues(values)
            try a.adoptLegacyFiles(ownership: owner)
            #expect(try records(a.downloadsDirectory.appending(path: "downloads.json")) == JSONValue.decode(Data(list.utf8)))
            #expect(names.allSatisfy { exists(a.downloadsDirectory.appending(path: $0)) })
        }
    }

    /// Files that never moved (the disk was full when the app updated) are what makes room for a deletion.
    @Test func onlyTheirOwnerMayGiveUpFoldersThatNeverMoved() throws {
        let disk = tempDisk(); defer { disk.erase() }
        let root = disk.directory
        try write("audio", to: root.appending(path: "support/Downloads/old.mp3"))
        let owner = ownership(root)
        func folders(_ userId: String) -> [URL] { files(root, userId).ownedLegacyFolders(ownership: owner) }
        #expect(folders("A").isEmpty)
        // Before their claim is saved too, since that may be what the full disk stopped.
        owner.noteOriginalOwner(files(root, "A").ownerKey)
        #expect(folders("A").map(\.lastPathComponent) == ["Downloads", "Artwork"] && folders("B").isEmpty)
        try files(root, "A").claimLegacyFiles(for: files(root, "A").ownerKey, ownership: owner)
        #expect(folders("A").first == root.appending(path: "support/Downloads", directoryHint: .isDirectory) && folders("B").isEmpty)
        // Nor may they while it can't be read, because it might name someone else.
        try write("broken", to: root.appending(path: "a.json")); try write("broken", to: root.appending(path: "b.json"))
        #expect(folders("A").isEmpty)
    }

    @Test func oldRecordsNobodyCanReadAreKeptAndDontHoldUpTheRest() throws {
        let disk = tempDisk(); defer { disk.erase() }
        let root = disk.directory, a = files(root, "A")
        try write("broken", to: root.appending(path: "support/Downloads/downloads.json"))
        try write(#"{"new":{}}"#, to: a.downloadsDirectory.appending(path: "downloads.json"))
        try write("picture", to: root.appending(path: "cache/Artwork/old.png"))
        let owner = ownership(root); owner.noteOriginalOwner(a.ownerKey)
        try a.adoptLegacyFiles(ownership: owner)
        #expect(try records(a.downloadsDirectory.appending(path: "downloads.json")) == ["new": [:]])
        let aside = try FileManager.default.contentsOfDirectory(at: a.downloadsDirectory, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.contains("unreadable") }
        #expect(try aside.map { String(decoding: try Data(contentsOf: $0), as: UTF8.self) } == ["broken"])
        #expect(exists(a.artworkDirectory.appending(path: "old.png")))
        #expect(!exists(root.appending(path: "support/Downloads")))
    }
}
