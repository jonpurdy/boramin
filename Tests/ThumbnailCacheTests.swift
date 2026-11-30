import Foundation
import CryptoKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

@main struct ThumbnailCacheTests {
    @MainActor static func main() async throws {
        let legacy = try JSONDecoder().decode(TopShelfEntry.self, from: Data(#"{"id":"bookmark","title":"Movie"}"#.utf8))
        precondition(legacy.artwork == nil)
        let filename = String(repeating: "a", count: 64) + ".png"
        let entry = TopShelfEntry(id: "bookmark", title: "Movie", artwork: filename)
        let restoredEntry = try JSONDecoder().decode(TopShelfEntry.self, from: JSONEncoder().encode(entry))
        precondition(restoredEntry == entry)
        precondition(TopShelfSnapshot.isArtworkFilename(filename))
        for invalid in ["../cover.png", "/tmp/cover.png", "https://example.com/cover.png", "cover.png", String(repeating: "z", count: 64) + ".png"] {
            precondition(!TopShelfSnapshot.isArtworkFilename(invalid) && TopShelfSnapshot.artworkURL(invalid) == nil)
        }
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let context = CGContext(data: nil, width: 640, height: 360, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 0.5))
        context.fill(CGRect(x: 0, y: 0, width: 640, height: 360))
        let original = NSMutableData()
        let destination = CGImageDestinationCreateWithData(original, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(destination))
        try (original as Data).write(to: root.appendingPathComponent("cover.png"))
        let png = ThumbnailCache.downsample(original as Data)!
        try png.write(to: root.appendingPathComponent("illustration.png"))
        let image = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(png as CFData, nil)!, 0, nil)!
        precondition(image.width == 320 && image.height == 180)
        precondition(image.alphaInfo != .none && image.alphaInfo != .noneSkipLast)
        precondition(ThumbnailCache.downsample(Data("invalid".utf8)) == nil)
        let directory = root.appendingPathComponent("cache")
        let key = String(repeating: "a", count: 64), other = String(repeating: "b", count: 64)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let orphan = directory.appendingPathComponent(other + ".png")
        try png.write(to: orphan)
        let cache = ThumbnailCache(directory: directory, entryLimit: 2)
        cache.save(EmbeddedArtworkResult(png: png), for: key, modified: 1)
        precondition(cache.contains(key, modified: 1) && !cache.contains(key, modified: 2))
        precondition(cache.data(for: key) == png)
        await cache.flush()
        precondition(!FileManager.default.fileExists(atPath: orphan.path))
        let restored = ThumbnailCache(directory: directory)
        precondition(restored.cachedByteCount == png.count)
        precondition(restored.contains(key, modified: 1) && restored.data(for: key) == png)
        try FileManager.default.removeItem(at: directory.appendingPathComponent(key + ".png"))
        precondition(!restored.contains(key))
        restored.save(EmbeddedArtworkResult(png: nil), for: key, modified: 2)
        precondition(restored.cachedByteCount == 0)
        precondition(restored.contains(key, modified: 2) && restored.data(for: key) == nil)
        await restored.flush()
        precondition(ThumbnailCache(directory: directory).contains(key, modified: 2))
        precondition(!restored.contains(key, modified: 2, includingVideoFrames: true))
        restored.save(EmbeddedArtworkResult(png: nil, searchedVideoFrames: true), for: key, modified: 2)
        await restored.flush()
        precondition(ThumbnailCache(directory: directory).contains(key, modified: 2, includingVideoFrames: true))
        restored.save(EmbeddedArtworkResult(png: png), for: other, modified: 1)
        let generation = restored.generation
        restored.clear()
        precondition(restored.cachedByteCount == 0)
        precondition(restored.generation != generation && restored.data(for: other) == nil)
        await restored.flush()
        precondition(!ThumbnailCache(directory: directory).contains(key))
        precondition(!ThumbnailCache(directory: directory).contains(other))
        let bounded = ThumbnailCache(directory: root.appendingPathComponent("bounded"), byteLimit: png.count, entryLimit: 1)
        bounded.save(EmbeddedArtworkResult(png: png), for: key, modified: 1)
        bounded.save(EmbeddedArtworkResult(png: png), for: other, modified: 1)
        precondition(!bounded.contains(key) && bounded.contains(other))
        precondition(bounded.cachedByteCount == png.count)
        bounded.invalidate(other)
        await bounded.flush()
        precondition(!ThumbnailCache(directory: root.appendingPathComponent("bounded")).contains(other))
        // Only the last save after a clear may survive the pending writes.
        let replacement = original as Data
        restored.save(EmbeddedArtworkResult(png: png), for: other, modified: 1)
        restored.clear()
        restored.save(EmbeddedArtworkResult(png: png), for: key, modified: 3)
        restored.save(EmbeddedArtworkResult(png: replacement), for: key, modified: 4)
        precondition(restored.cachedByteCount == replacement.count && restored.data(for: key) == replacement)
        await restored.flush()
        let reopened = ThumbnailCache(directory: directory)
        precondition(reopened.cachedByteCount == replacement.count && !reopened.contains(other))
        precondition(reopened.contains(key, modified: 4) && reopened.data(for: key) == replacement)
        let shelf = root.appendingPathComponent("shelf")
        let expected = SHA256.hash(data: replacement).map { String(format: "%02x", $0) }.joined() + ".png"
        // This on-disk record predates its first publication and has no digest.
        let initialArtwork = await reopened.publishArtwork(for: key, in: shelf)
        precondition(initialArtwork == expected)
        let published = shelf.appendingPathComponent(expected)
        let publishedBytes = try Data(contentsOf: published)
        precondition(publishedBytes == replacement)
        await reopened.flush()
        let publisher = ThumbnailCache(directory: directory)
        // Keep the source path present but unreadable as a PNG. An existing
        // published file must be reusable without opening that source.
        let source = directory.appendingPathComponent(key + ".png")
        try FileManager.default.removeItem(at: source)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        let reusedArtwork = await publisher.publishArtwork(for: key, in: shelf)
        precondition(reusedArtwork == expected)
        try FileManager.default.removeItem(at: source)
        try replacement.write(to: source)
        try FileManager.default.removeItem(at: published)
        let repairedArtwork = await publisher.publishArtwork(for: key, in: shelf)
        precondition(repairedArtwork == expected)
        let repaired = try Data(contentsOf: published)
        precondition(repaired == replacement)
        publisher.save(EmbeddedArtworkResult(png: png), for: key, modified: 5)
        let newName = await publisher.publishArtwork(for: key, in: shelf)
        precondition(newName != nil && newName != expected)
        publisher.invalidate(key)
        let invalidatedArtwork = await publisher.publishArtwork(for: key, in: shelf)
        precondition(invalidatedArtwork == nil)
        await publisher.flush()
        print("PASS: Top Shelf reuses a published PNG after reopening, repairs a missing copy and tracks replacements")
        let blocked = root.appendingPathComponent("unavailable-cache")
        try Data().write(to: blocked)
        let unavailable = ThumbnailCache(directory: blocked)
        unavailable.save(EmbeddedArtworkResult(png: png), for: key, modified: 1)
        await unavailable.flush()
        precondition(!unavailable.contains(key) && unavailable.cachedByteCount == 0)
        print("PASS: a failed thumbnail write can be retried")
        print("PASS: startup orphan cleanup, replacement byte accounting and pending save/clear ordering")
        print("PASS: thumbnail downsampling, alpha, invalid images, persistence, fingerprint invalidation, purge, negative cache and eviction")
    }
}
