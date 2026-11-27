import Foundation
import Combine
import ImageIO
import UniformTypeIdentifiers

struct EmbeddedArtworkResult {
    let png: Data?
    var searchedVideoFrames = false
}

/// Disposable device-local artwork. Never part of CloudKit or playback snapshots.
@MainActor final class ThumbnailCache: ObservableObject {
    static let shared = ThumbnailCache()
    struct Record: Codable {
        let modified: Double
        let stored: Double
        let bytes: Int
        let searchedVideoFrames: Bool?
    }
    private let directory: URL
    private let byteLimit: Int
    private let entryLimit: Int
    private var records: [String: Record]
    @Published private(set) var generation = 0
    @Published private(set) var cachedByteCount = 0
    private var indexURL: URL { directory.appendingPathComponent("index.json") }

    init(directory: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("EmbeddedArtwork-v1", isDirectory: true), byteLimit: Int = 64 * 1024 * 1024, entryLimit: Int = 1000) {
        self.directory = directory; self.byteLimit = byteLimit; self.entryLimit = entryLimit
        records = (try? Data(contentsOf: directory.appendingPathComponent("index.json")))
            .flatMap { try? JSONDecoder().decode([String: Record].self, from: $0) } ?? [:]
        cachedByteCount = records.values.reduce(0) { $0 + $1.bytes }
    }
    private func validKey(_ key: String) -> Bool {
        key.count == 64 && key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    private func url(_ key: String) -> URL { directory.appendingPathComponent(key + ".png") }
    func contains(_ key: String, modified: Double? = nil, includingVideoFrames: Bool = false) -> Bool {
        guard validKey(key), let record = records[key], modified == nil || record.modified == modified else { return false }
        // Revisit negative results periodically, without re-probing every shelf refresh.
        if record.bytes == 0 {
            let retryInterval: TimeInterval = record.searchedVideoFrames == true ? 600 : 7 * 86400
            return (!includingVideoFrames || record.searchedVideoFrames == true) &&
                Date().timeIntervalSince1970 - record.stored < retryInterval
        }
        return FileManager.default.fileExists(atPath: url(key).path)
    }
    func data(for key: String) -> Data? {
        guard contains(key), records[key]?.bytes ?? 0 > 0 else { return nil }
        return try? Data(contentsOf: url(key))
    }
    func invalidate(_ key: String) {
        guard validKey(key) else { return }
        if let removed = records.removeValue(forKey: key) { cachedByteCount -= removed.bytes }
        try? FileManager.default.removeItem(at: url(key))
        if let data = try? JSONEncoder().encode(records) { try? data.write(to: indexURL, options: .atomic) }
    }
    func clear() {
        generation += 1
        records.removeAll()
        cachedByteCount = 0
        let discarded = directory.deletingLastPathComponent().appendingPathComponent("DiscardedThumbnails-\(UUID())")
        if (try? FileManager.default.moveItem(at: directory, to: discarded)) != nil {
            DispatchQueue.global(qos: .utility).async { try? FileManager.default.removeItem(at: discarded) }
        } else {
            try? FileManager.default.removeItem(at: directory)
        }
    }
    func save(_ result: EmbeddedArtworkResult, for key: String, modified: Double) {
        guard validKey(key), modified.isFinite else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if let png = result.png { try png.write(to: url(key), options: .atomic) }
            else { try? FileManager.default.removeItem(at: url(key)) }
            records[key] = Record(modified: modified, stored: Date().timeIntervalSince1970,
                                  bytes: result.png?.count ?? 0, searchedVideoFrames: result.searchedVideoFrames)
            var bytes = records.values.reduce(0) { $0 + $1.bytes }
            for victim in records.keys.sorted(by: { records[$0]!.stored < records[$1]!.stored }) {
                guard records.count > entryLimit || bytes > byteLimit else { break }
                bytes -= records.removeValue(forKey: victim)?.bytes ?? 0
                try? FileManager.default.removeItem(at: url(victim))
            }
            if cachedByteCount != bytes { cachedByteCount = bytes }
            // Drop orphan images left by an interrupted index write or a purged index.
            for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                where file.pathExtension == "png" && records[file.deletingPathExtension().lastPathComponent] == nil {
                try? FileManager.default.removeItem(at: file)
            }
            try JSONEncoder().encode(records).write(to: indexURL, options: .atomic)
        } catch { /* Caches are optional; retry on a later request. */ }
    }
    nonisolated static func downsample(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 16384, height <= 16384, width * height <= 64 * 1024 * 1024,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 320,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        return encodePNG(image)
    }

    nonisolated static func encodePNG(_ image: CGImage) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}
