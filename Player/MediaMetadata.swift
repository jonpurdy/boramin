import Foundation
import CryptoKit
import Combine

enum PlaybackRoute {
    static let alwaysUseAetherKey = "alwaysUseAetherPlayer"
    static let defaultAlwaysUseAether = true
    static let avPlayerSettingTitle = "Use AVPlayer when possible (Experimental)"

    static var prefersAVPlayer: Bool {
        get {
            !(UserDefaults.standard.object(forKey: alwaysUseAetherKey) as? Bool ?? defaultAlwaysUseAether)
        }
        set {
            UserDefaults.standard.set(!newValue, forKey: alwaysUseAetherKey)
        }
    }
}

struct MediaCodecs: Codable, Equatable {
    let video: String?
    let audio: String?
    let audioTrackCount: Int?

    var listText: String? {
        let audioLabel: String?
        if let audioTrackCount, audioTrackCount > 1 {
            audioLabel = "\(audio ?? "Unknown") +\(audioTrackCount - 1)"
        } else {
            audioLabel = audio
        }
        let labels = [video, audioLabel].compactMap { $0 }
        return labels.isEmpty ? nil : labels.joined(separator: " / ")
    }

    static func label(_ name: String?) -> String? {
        guard let name, !name.isEmpty, name != "none", name != "unknown" else { return nil }
        switch name.lowercased() {
        case "h264", "avc1", "avc3": return "H.264"
        case "hevc", "h265", "hvc1", "hev1": return "HEVC"
        case "mpeg4", "mp4v": return "MPEG-4"
        case "mpeg2video": return "MPEG-2"
        case "aac", "mp4a", "aach", "aacp", "aacl": return "AAC"
        case "ac3", "ac-3": return "AC-3"
        case "eac3", "ec-3": return "E-AC-3"
        case "dca", "dtsc", "dtsh", "dtsl": return "DTS"
        case "mlpa": return "TrueHD"
        default:
            return name.hasPrefix("pcm_") || name == "lpcm" ? "PCM" : name.uppercased()
        }
    }
}

/// Local, bounded metadata only. Not included in the CloudKit snapshots.
@MainActor final class MediaMetadataCache: ObservableObject {
    static let shared = MediaMetadataCache()
    struct Record: Codable {
        var duration: Double?
        var codecs: MediaCodecs?
        var modified: Double
        var stored: Double
    }
    private actor Persistence {
        let defaults: UserDefaults
        init(defaults: UserDefaults) { self.defaults = defaults }

        func write(_ records: [String: Record], forKey key: String) {
            if let data = try? JSONEncoder().encode(records) { defaults.set(data, forKey: key) }
        }
    }
    private let persistence: Persistence
    private var persistenceTask: Task<Void, Never>?
    private var needsPersistence = false
    private let limit: Int
    private let storageKey = "mediaMetadata.v1"
    @Published private var records: [String: Record]
    init(defaults: UserDefaults = .standard, limit: Int = 1000) {
        self.persistence = Persistence(defaults: defaults)
        self.limit = max(1, limit)
        records = defaults.data(forKey: storageKey).flatMap { try? JSONDecoder().decode([String: Record].self, from: $0) } ?? [:]
    }
    nonisolated static func key(server: URL, connectionID: String?, share: String, path: String, size: Int64) -> String {
        let address = server.scheme == "smb" ? (server.host?.lowercased() ?? "") : server.absoluteString
        let parts = [connectionID ?? "", address, String(server.port ?? 445), share.lowercased(), path, String(size)]
        return SHA256.hash(data: Data(parts.joined(separator: "\0").utf8)).map { String(format: "%02x", $0) }.joined()
    }
    func value(for key: String, modified: Double? = nil) -> Record? {
        guard let record = records[key], modified == nil || record.modified == modified else { return nil }
        return record
    }
    func save(duration: Double?, codecs: MediaCodecs, modified: Double, for key: String) {
        guard modified.isFinite else { return }
        let duration = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        records[key] = Record(duration: duration, codecs: codecs, modified: modified,
                              stored: Date().timeIntervalSince1970)
        if records.count > limit {
            for key in records.keys.sorted(by: { records[$0]!.stored > records[$1]!.stored }).dropFirst(limit) { records.removeValue(forKey: key) }
        }
        needsPersistence = true
        guard persistenceTask == nil else { return }
        persistenceTask = Task {
            // A fixed window also makes progress while probes arrive continuously.
            while needsPersistence {
                try? await Task.sleep(for: .milliseconds(250))
                needsPersistence = false
                await persistence.write(records, forKey: storageKey)
            }
            persistenceTask = nil
        }
    }

    func flush() async {
        await persistenceTask?.value
    }
}
