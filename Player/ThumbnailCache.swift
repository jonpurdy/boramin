import Foundation
import Combine
import CryptoKit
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
        var contentDigest: String?
    }
    private let directory: URL
    private let byteLimit: Int
    private let entryLimit: Int
    private var records: [String: Record]
    @Published private(set) var generation = 0
    @Published private(set) var cachedByteCount = 0
    private enum ImageChange {
        case write(Data)
        case remove
    }
    private let disk = DispatchQueue(label: "BoraMin.thumbnail-cache", qos: .utility)
    private var pending: [String: ImageChange] = [:]
    private var writing: [String: ImageChange] = [:]
    private var clearPending = false
    private var indexDirty = false
    private var flushTask: Task<Void, Never>?

    init(directory: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("EmbeddedArtwork-v1", isDirectory: true), byteLimit: Int = 64 * 1024 * 1024, entryLimit: Int = 1000) {
        self.directory = directory; self.byteLimit = byteLimit; self.entryLimit = entryLimit
        records = (try? Data(contentsOf: directory.appendingPathComponent("index.json")))
            .flatMap { try? JSONDecoder().decode([String: Record].self, from: $0) } ?? [:]
        cachedByteCount = records.values.reduce(0) { $0 + $1.bytes }
        // Recover orphan images once, before this instance performs any disk mutations.
        let retained = Set(records.keys)
        disk.async {
            let manager = FileManager.default
            guard let files = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
            for file in files where file.pathExtension == "png" && !retained.contains(file.deletingPathExtension().lastPathComponent) {
                try? manager.removeItem(at: file)
            }
        }
    }
    private nonisolated static func validKey(_ key: String) -> Bool {
        key.count == 64 && key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    private func url(_ key: String) -> URL { directory.appendingPathComponent(key + ".png") }
    func contains(_ key: String, modified: Double? = nil, includingVideoFrames: Bool = false) -> Bool {
        guard Self.validKey(key), let record = records[key], modified == nil || record.modified == modified else { return false }
        // Revisit negative results periodically, without re-probing every shelf refresh.
        if record.bytes == 0 {
            let retryInterval: TimeInterval = record.searchedVideoFrames == true ? 600 : 7 * 86400
            return (!includingVideoFrames || record.searchedVideoFrames == true) &&
                Date().timeIntervalSince1970 - record.stored < retryInterval
        }
        if case .write = pending[key] ?? writing[key] { return true }
        return FileManager.default.fileExists(atPath: url(key).path)
    }
    func data(for key: String) -> Data? {
        guard contains(key), records[key]?.bytes ?? 0 > 0 else { return nil }
        if case .write(let png) = pending[key] ?? writing[key] { return png }
        return try? Data(contentsOf: url(key))
    }
    /// Publish the content-addressed copy used by the Top Shelf extension.
    func publishArtwork(for key: String, in directory: URL) async -> String? {
        guard Self.validKey(key), let record = records[key], record.bytes > 0 else { return nil }
        let source = url(key)
        let generation = self.generation
        let change = pending[key] ?? writing[key]
        let result: (filename: String, digest: String)? = await withCheckedContinuation { continuation in
            disk.async {
                continuation.resume(returning: Self.publishArtwork(record: record, change: change,
                    source: source, directory: directory))
            }
        }
        guard let result, self.generation == generation, records[key]?.stored == record.stored else { return nil }
        if records[key]?.contentDigest != result.digest {
            records[key]?.contentDigest = result.digest
            indexDirty = true
            scheduleFlush()
        }
        return result.filename
    }

    private nonisolated static func publishArtwork(record: Record, change: ImageChange?, source: URL,
                                                   directory: URL) -> (filename: String, digest: String)? {
        let manager = FileManager.default
        let pendingPNG: Data?
        if case .write(let png) = change { pendingPNG = png }
        else { pendingPNG = nil }
        guard pendingPNG != nil || manager.fileExists(atPath: source.path) else { return nil }
        if let digest = record.contentDigest, validKey(digest) {
            let filename = digest + ".png"
            if manager.fileExists(atPath: directory.appendingPathComponent(filename).path) { return (filename, digest) }
        }

        guard let png = pendingPNG ?? (try? Data(contentsOf: source)) else { return nil }
        let digest = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
        let filename = digest + ".png"
        let destination = directory.appendingPathComponent(filename)
        do {
            if !manager.fileExists(atPath: destination.path) {
                try manager.createDirectory(at: directory, withIntermediateDirectories: true)
                try png.write(to: destination, options: .atomic)
            }
            return (filename, digest)
        } catch { return nil }
    }

    func invalidate(_ key: String) {
        guard Self.validKey(key) else { return }
        if let removed = records.removeValue(forKey: key) { cachedByteCount -= removed.bytes }
        pending[key] = .remove
        scheduleFlush()
    }
    func clear() {
        generation += 1
        records.removeAll()
        cachedByteCount = 0
        pending.removeAll()
        clearPending = true
        scheduleFlush()
    }
    func save(_ result: EmbeddedArtworkResult, for key: String, modified: Double) {
        guard Self.validKey(key), modified.isFinite else { return }
        let record = Record(modified: modified, stored: Date().timeIntervalSince1970,
                            bytes: result.png?.count ?? 0, searchedVideoFrames: result.searchedVideoFrames)
        let previous = records.updateValue(record, forKey: key)
        var bytes = cachedByteCount + record.bytes - (previous?.bytes ?? 0)
        pending[key] = result.png.map(ImageChange.write) ?? .remove
        if records.count > entryLimit || bytes > byteLimit {
            for (victim, record) in records.sorted(by: { $0.value.stored < $1.value.stored }) {
                records.removeValue(forKey: victim)
                pending[victim] = .remove
                bytes -= record.bytes
                if records.count <= entryLimit && bytes <= byteLimit { break }
            }
        }
        if cachedByteCount != bytes { cachedByteCount = bytes }
        scheduleFlush()
    }

    private func scheduleFlush() {
        guard flushTask == nil else { return }
        flushTask = Task {
            // Coalesce nearby probe completions into one atomic index write.
            if !clearPending { try? await Task.sleep(for: .milliseconds(250)) }
            while clearPending || indexDirty || !pending.isEmpty {
                indexDirty = false
                writing = pending
                pending.removeAll()
                let clear = clearPending
                clearPending = false
                let failed = await withCheckedContinuation { continuation in
                    disk.async { [directory, writing, records] in
                        continuation.resume(returning: Self.persist(writing, records: records, directory: directory, clear: clear))
                    }
                }
                for key in failed where pending[key] == nil {
                    if let removed = records.removeValue(forKey: key) { cachedByteCount -= removed.bytes }
                }
                writing.removeAll()
            }
            flushTask = nil
        }
    }

    func flush() async { await flushTask?.value }

    private nonisolated static func persist(_ changes: [String: ImageChange], records: [String: Record],
                                            directory: URL, clear: Bool) -> [String] {
        let manager = FileManager.default
        if clear { try? manager.removeItem(at: directory) }
        guard !records.isEmpty || !changes.isEmpty else { return [] }
        var index = records
        var failed: [String] = []
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch { return Array(changes.keys) }
        for (key, change) in changes {
            let url = directory.appendingPathComponent(key + ".png")
            switch change {
            case .write(let png):
                do { try png.write(to: url, options: .atomic) }
                catch {
                    try? manager.removeItem(at: url)
                    index.removeValue(forKey: key)
                    failed.append(key)
                }
            case .remove:
                try? manager.removeItem(at: url)
            }
        }
        if let data = try? JSONEncoder().encode(index) {
            try? data.write(to: directory.appendingPathComponent("index.json"), options: .atomic)
        }
        return failed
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
