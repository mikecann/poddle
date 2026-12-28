import CryptoKit
import Foundation
import ImageIO
import PoddleKit
import SwiftUI
import UniformTypeIdentifiers

/// Podcast art is often 3000×3000 px. Decoding that for a 60 pt row is slow on an A12, so this
/// downsamples to the size shown, off the main thread, and keeps the result in memory and on disk.
nonisolated final class ArtworkThumbnails: @unchecked Sendable {
    static let shared = ArtworkThumbnails()

    private let memory = NSCache<NSString, CGImage>()
    private var directory = URL.cachesDirectory.appending(path: "Poddle/SignedOut/Artwork", directoryHint: .isDirectory)
    private let lock = NSLock()
    /// Held to save or erase a picture, so one can't be saved into a folder that has just been erased.
    /// Separate from `lock`, and taken before it, so drawing never waits for the disk.
    private let filesLock = NSLock()
    private var inFlight: [String: Task<CGImage?, Never>] = [:]
    private var generation = 0

    private init() {
        memory.countLimit = 300
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Switches the same thumbnail service to the active account before its views start work.
    func switchOwner(to directory: URL) {
        lock.withLock {
            guard self.directory != directory else { return }
            retireRequests()
            self.directory = directory
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    /// Clears only this owner's files. A late confirmation for A leaves B's images and fetches alone.
    func eraseOwner(directory: URL) throws {
        try filesLock.withLock {
            let active = lock.withLock {
                guard self.directory == directory else { return false }
                retireRequests()
                return true
            }
            if FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)) { try FileManager.default.removeItem(at: directory) }
            if active { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        }
    }

    /// Caller holds the thumbnail lock while retiring this owner's work.
    private func retireRequests() {
        generation += 1
        for task in inFlight.values { task.cancel() }
        inFlight = [:]
        memory.removeAllObjects()
        ArtworkRequests.shared.retire()
    }

    /// Sizes round up to steps of 64 px, so nearby sizes share a thumbnail.
    static func pixels(for points: CGFloat, scale: CGFloat) -> Int {
        max(64, Int((points * scale / 64).rounded(.up)) * 64)
    }

    private static func key(_ url: URL, _ pixels: Int) -> String { "\(url.absoluteString)@\(pixels)" }

    /// Synchronous, so a row scrolled back into view draws its art straight away.
    func cached(_ url: URL, pixels: Int) -> CGImage? { memory.object(forKey: Self.key(url, pixels) as NSString) }

    func image(_ url: URL, pixels: Int) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let key = Self.key(url, pixels)
        if let hit = memory.object(forKey: key as NSString) { return hit }
        let (task, started): (Task<CGImage?, Never>, Int) = lock.withLock {
            if let running = inFlight[key] { return (running, generation) }
            let gen = generation
            let directory = directory
            let task = Task.detached(priority: .utility) { [self] in await load(url, pixels: pixels, key: key, gen: gen, directory: directory) }
            inFlight[key] = task
            return (task, gen)
        }
        let image = await task.value
        return lock.withLock {
            guard generation == started else { return nil }
            inFlight[key] = nil
            return image
        }
    }

    /// A thumbnail as the bytes of an image file, for the lock screen. It loads in the caller's own
    /// task, unlike `image`, so cancelling that stops it.
    func data(_ url: URL, pixels: Int, keep: Bool) async -> Data? {
        let (gen, directory) = lock.withLock { (generation, self.directory) }
        let data = await loadData(url, pixels: pixels, keep: keep, gen: gen, directory: directory)
        return isCurrent(gen) ? data : nil
    }

    @concurrent private func loadData(_ url: URL, pixels: Int, keep: Bool, gen: Int, directory: URL) async -> Data? {
        let file = Self.file(Self.key(url, pixels), in: directory)
        if let kept = try? Data(contentsOf: file) { return kept }
        guard let data = try? await ArtworkRequests.shared.data(from: url),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let png = Self.thumbnail(source, pixels: pixels).flatMap(Self.png) else { return nil }
        if keep { save(png, to: file, gen: gen) }
        return png
    }

    /// The biggest size of it that's already here, for when the right one can't be fetched.
    @concurrent func kept(_ url: URL, upTo pixels: Int) async -> Data? {
        let (gen, directory) = lock.withLock { (generation, self.directory) }
        for size in stride(from: pixels, through: 64, by: -64) {
            if let data = try? Data(contentsOf: Self.file(Self.key(url, size), in: directory)) { return isCurrent(gen) ? data : nil }
        }
        return nil
    }

    private static func file(_ key: String, in directory: URL) -> URL {
        directory.appending(path: Insecure.SHA1.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined() + ".png")
    }

    private func load(_ url: URL, pixels: Int, key: String, gen: Int, directory: URL) async -> CGImage? {
        guard !Task.isCancelled, isCurrent(gen) else { return nil }
        let file = Self.file(key, in: directory)
        // Decoded and encoded outside the locks, so a screen full of artwork loads side by side.
        if let image = Self.decode(file: file, pixels: pixels) { return remember(image, key: key, gen: gen) ? image : nil }
        guard let data = try? await ArtworkRequests.shared.data(from: url),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = Self.thumbnail(source, pixels: pixels),
              remember(image, key: key, gen: gen) else { return nil }
        if let png = Self.png(image) { save(png, to: file, gen: gen) }
        return image
    }

    /// Whether the account a picture was asked for is still the one here.
    private func isCurrent(_ gen: Int) -> Bool { lock.withLock { generation == gen } }

    /// False once that account has gone.
    private func remember(_ image: CGImage, key: String, gen: Int) -> Bool {
        lock.withLock {
            guard generation == gen else { return false }
            memory.setObject(image, forKey: key as NSString)
            return true
        }
    }

    private func save(_ png: Data, to file: URL, gen: Int) {
        filesLock.withLock {
            guard isCurrent(gen) else { return }
            try? png.write(to: file, options: .atomic)
        }
    }

    private static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    private static func decode(file: URL, pixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        return thumbnail(source, pixels: pixels)
    }

    private static func thumbnail(_ source: CGImageSource, pixels: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

/// A downsampled, cached remote image over a placeholder, which is only drawn until the image is in.
struct RemoteArtwork<Placeholder: View>: View {
    var url: URL
    var size: CGFloat
    @ViewBuilder var placeholder: Placeholder
    @Environment(\.displayScale) private var scale
    @State private var loaded: (key: String, image: CGImage)?

    var body: some View {
        let pixels = ArtworkThumbnails.pixels(for: size, scale: scale)
        let key = "\(url.absoluteString)@\(pixels)"
        let image = loaded?.key == key ? loaded?.image : ArtworkThumbnails.shared.cached(url, pixels: pixels)
        Group {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFill()
            } else {
                placeholder
            }
        }
        .task(id: key) {
            guard image == nil, let fetched = await ArtworkThumbnails.shared.image(url, pixels: pixels) else { return }
            loaded = (key, fetched)
        }
    }
}
