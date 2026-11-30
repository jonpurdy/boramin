import Foundation
import CryptoKit

/// Portable track identity saved with playback progress or a completed video.
struct SavedTrackSelection: Codable, Equatable {
    enum Kind: String, Codable { case off, external, engine, native }
    let kind: Kind
    var filename: String?
    var stream: Int?
    var name: String?
    var language: String?
    var codec: String?
    var nativePropertyList: Data?
    var nativeSubtypes: [UInt32]?
    var forced: Bool?
    var encoded: String? {
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        guard let bytes = try? encoder.encode(self), bytes.count <= 65536 else { return nil }
        return String(data: bytes, encoding: .utf8)
    }
    static func decode(_ value: String?) -> Self? {
        guard let value, let bytes = value.data(using: .utf8), bytes.count <= 65536,
              let result = try? JSONDecoder().decode(Self.self, from: bytes) else { return nil }
        switch result.kind {
        case .off: return result
        case .external:
            guard let filename = result.filename, !filename.isEmpty, filename.utf8.count <= 4096,
                  (filename as NSString).lastPathComponent == filename else { return nil }
        case .engine:
            guard let stream = result.stream, stream >= 0, result.codec != nil else { return nil }
        case .native:
            guard result.nativePropertyList != nil || result.name != nil else { return nil }
        }
        return result
    }
}

typealias SavedSubtitleSelection = SavedTrackSelection

struct PlaybackProgress: Equatable {
    let seconds: Double
    let duration: Double
    var prefix: String {
        let percent = min(99, max(0, Int(seconds / duration * 100)))
        let whole = Int(seconds)
        return String(format: "(%d%%, %02d:%02d:%02d)", percent, whole / 3600, whole / 60 % 60, whole % 60)
    }
}

/// Small, local bookmarks; all read/modify/write operations run on the main actor.
@MainActor final class PlaybackPositions {
    static let shared = PlaybackPositions()
    static let didChange = Notification.Name("BoraMinPlaybackHistoryChanged")
    static let changedKeys = "playbackKeys"
    private func notifyChanges(_ keys: Set<String>) {
        NotificationCenter.default.post(name: Self.didChange, object: defaults, userInfo: [Self.changedKeys: keys])
    }
    private let defaults: UserDefaults
    private let storageKey = "playbackPositions.v1"
    private let limit = 500
    static let audioStorageKey = "playbackAudio.v1"
    static let subtitleStorageKey = "playbackSubtitles.v1"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    nonisolated static func key(server: URL, share: String, path: String, size: Int64) -> String {
        // Identify the original SMB file, not the per-play loopback URL. No
        // credentials are included in the bookmark identity. Display/reopen metadata
        // is stored separately, without passwords.
        let components: [String]
        if server.scheme != "smb" {
            components = ["http.v1", server.absoluteString, path, String(size)]
        } else {
            components = [server.host?.lowercased() ?? "", String(server.port ?? 445),
                          share.lowercased(), path, String(size)]
        }
        let digest = SHA256.hash(data: Data(components.joined(separator: "\0").utf8))
        let digits: [UInt8] = Array("0123456789abcdef".utf8)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(SHA256.Digest.byteCount * 2)
        for byte in digest {
            bytes.append(digits[Int(byte >> 4)])
            bytes.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    func position(for key: String, duration: Double) -> Double? {
        guard let progress = progress(for: key), duration.isFinite, duration > progress.seconds else { return nil }
        return progress.seconds
    }

    func progress(for key: String) -> PlaybackProgress? {
        Self.decodeProgress(defaults.dictionary(forKey: storageKey)?[key] as? [String: Double])
    }

    func allProgress() -> [String: PlaybackProgress] {
        let records = defaults.dictionary(forKey: storageKey) as? [String: [String: Double]] ?? [:]
        return records.compactMapValues { Self.decodeProgress($0) }
    }

    nonisolated static func decodeProgress(_ record: [String: Double]?) -> PlaybackProgress? {
        guard let record,
              let seconds = record["seconds"], let duration = record["duration"],
              seconds.isFinite, duration.isFinite, seconds > 0, seconds < duration,
              seconds < Double(Int.max / 4) else { return nil }
        return PlaybackProgress(seconds: seconds, duration: duration)
    }

    func save(_ seconds: Double, duration: Double, for key: String, subtitle: SavedSubtitleSelection? = nil, audio: SavedTrackSelection? = nil) {
        guard seconds.isFinite, duration.isFinite, duration > 0, seconds >= 0 else { return }
        guard seconds > 0, seconds < duration else {
            if completions()[key] == nil { clear(key) }
            return
        }
        var records = defaults.dictionary(forKey: storageKey) as? [String: [String: Double]] ?? [:]
        var subtitles = defaults.dictionary(forKey: Self.subtitleStorageKey) as? [String: String] ?? [:]
        var resets = defaults.dictionary(forKey: "playbackResets.v1") as? [String: Double] ?? [:]
        var audioTracks = defaults.dictionary(forKey: Self.audioStorageKey) as? [String: String] ?? [:]
        let encodedAudio = audio?.encoded
        let encodedSubtitle = subtitle?.encoded
        // A nil subtitle preserves the saved choice. An unchanged checkpoint
        // must not bump Watching order or trigger persistence/cloud work, but
        // a new save must still supersede an existing reset marker.
        if records[key]?["seconds"] == seconds, records[key]?["duration"] == duration,
           encodedSubtitle == nil || subtitles[key] == encodedSubtitle,
           encodedAudio == nil || audioTracks[key] == encodedAudio, resets[key] == nil {
            return
        }
        records[key] = ["seconds": seconds, "duration": duration, "updated": Date().timeIntervalSince1970]
        var changedKeys: Set = [key]
        if records.count > limit {
            let oldest = records.keys.sorted { (records[$0]?["updated"] ?? 0) < (records[$1]?["updated"] ?? 0) }
            for key in oldest.prefix(records.count - limit) { records.removeValue(forKey: key); changedKeys.insert(key) }
        }
        defaults.set(records, forKey: storageKey)
        applyCompletion(nil, for: key)
        if let encodedSubtitle { subtitles[key] = encodedSubtitle }
        subtitles = subtitles.filter { records[$0.key] != nil }
        defaults.set(subtitles, forKey: Self.subtitleStorageKey)
        if let encodedAudio { audioTracks[key] = encodedAudio }
        defaults.set(audioTracks.filter { records[$0.key] != nil }, forKey: Self.audioStorageKey)
        if resets.removeValue(forKey:key) != nil { defaults.set(resets,forKey:"playbackResets.v1") }
        notifyChanges(changedKeys)
    }

    func complete(_ key: String, duration: Double, subtitle: SavedSubtitleSelection?, audio: SavedTrackSelection?) {
        guard !CommandLine.arguments.contains("--no-playback-history") else { return }
        let fields = defaults.dictionary(forKey: "playbackFiles.v1")?[key] as? [String: String]
        let remembered = fields.flatMap(PlaybackFile.init(fields:))
        let file = remembered?.key == key ? remembered : completions()[key].flatMap(PlaybackFile.init(fields:))
        complete(key, file: file, duration: duration, subtitle: subtitle, audio: audio)
    }

    func markWatched(_ file: PlaybackFile, duration: Double? = nil) {
        let key = file.key
        let progress = progress(for: key)
        guard completions()[key] == nil || progress != nil else { return }
        complete(key, file: file, duration: duration ?? progress?.duration, subtitle: nil, audio: nil)
    }

    private func complete(_ key: String, file: PlaybackFile?, duration: Double?,
                          subtitle: SavedSubtitleSelection?, audio: SavedTrackSelection?) {
        let savedSubtitle = subtitle ?? subtitleSelection(for: key)
        let savedAudio = audio ?? audioSelection(for: key)
        clear(key)
        guard let file else { return }
        var fields = file.fields
        if let duration, duration.isFinite, duration > 0 { fields["duration"] = String(duration) }
        fields["subtitle"] = savedSubtitle?.encoded
        fields["audio"] = savedAudio?.encoded
        applyCompletion(fields, for: key, updated: Date().timeIntervalSince1970)
    }

    func completions() -> [String: [String: String]] {
        defaults.dictionary(forKey: "playbackCompletions.v1") as? [String: [String: String]] ?? [:]
    }

    func applyCompletion(_ fields: [String: String]?, for key: String, updated: Double = 0) {
        var records = completions()
        let previous = records[key]
        records[key] = Self.completionFields(fields, for: key, updated: updated)
        if records[key] != previous {
            defaults.set(records, forKey: "playbackCompletions.v1")
            notifyChanges([key])
        }
    }

    nonisolated static func completionFields(_ fields: [String: String]?, for key: String, updated: Double) -> [String: String]? {
        guard var fields, let file = PlaybackFile(fields: fields), file.key == key, updated.isFinite else { return nil }
        fields["key"] = key
        fields["completedAt"] = String(updated)
        fields.removeValue(forKey: "seconds")
        return fields
    }

    func clear(_ key: String) {
        applyCompletion(nil, for: key)
        var records = defaults.dictionary(forKey: storageKey) ?? [:]
        records.removeValue(forKey: key)
        defaults.set(records, forKey: storageKey)
        var subtitles = defaults.dictionary(forKey: Self.subtitleStorageKey) as? [String: String] ?? [:]
        subtitles.removeValue(forKey: key)
        defaults.set(subtitles, forKey: Self.subtitleStorageKey)
        applySyncedAudio(nil, for: key)
        var resets=defaults.dictionary(forKey:"playbackResets.v1") as? [String:Double] ?? [:]
        resets[key]=Date().timeIntervalSince1970
        var changedKeys: Set = [key]
        if resets.count>500 {
            for key in resets.keys.sorted(by:{ resets[$0]! > resets[$1]! }).dropFirst(500) { resets.removeValue(forKey:key); changedKeys.insert(key) }
        }
        defaults.set(resets,forKey:"playbackResets.v1")
        notifyChanges(changedKeys)
    }
    func subtitleSelection(for key: String) -> SavedSubtitleSelection? {
        guard progress(for: key) != nil else { return nil }
        return SavedSubtitleSelection.decode(defaults.dictionary(forKey: Self.subtitleStorageKey)?[key] as? String)
    }
    /// Selecting subtitles never creates a Watching entry on its own.
    func saveSubtitle(_ selection: SavedSubtitleSelection, for key: String) {
        guard let progress = progress(for: key), subtitleSelection(for: key) != selection else { return }
        save(progress.seconds, duration: progress.duration, for: key, subtitle: selection)
    }
    func audioSelection(for key: String) -> SavedTrackSelection? {
        guard progress(for: key) != nil else { return nil }
        return SavedTrackSelection.decode(defaults.dictionary(forKey: Self.audioStorageKey)?[key] as? String)
    }

    func saveAudio(_ selection: SavedTrackSelection, for key: String) {
        guard let progress = progress(for: key), audioSelection(for: key) != selection else { return }
        save(progress.seconds, duration: progress.duration, for: key, audio: selection)
    }

    func applySyncedAudio(_ encoded: String?, for key: String) {
        applySyncedTrack(encoded, for: key, storageKey: Self.audioStorageKey)
    }

    /// Apply the subtitle field from the SAME cloud position record, retaining its timestamp.
    func applySyncedSubtitle(_ encoded: String?, for key: String) {
        applySyncedTrack(encoded, for: key, storageKey: Self.subtitleStorageKey)
    }
    private func applySyncedTrack(_ encoded: String?, for key: String, storageKey: String) {
        let previous = defaults.dictionary(forKey: storageKey) as? [String: String] ?? [:]
        var subtitles = previous
        subtitles[key] = progress(for: key) == nil ? nil : SavedSubtitleSelection.decode(encoded)?.encoded
        let active = Set(allProgress().keys)
        subtitles = subtitles.filter { active.contains($0.key) }
        if subtitles != previous { defaults.set(subtitles, forKey: storageKey) }
    }
}

/// Remote location metadata for displaying and reopening a bookmark; never stores passwords.
struct PlaybackFile: Codable, Equatable {
    let server: String
    let share: String
    let path: String
    let size: Int64
    let username: String
    let domain: String
    let connectionID: String?
    var name: String { (path as NSString).lastPathComponent }
    var folderLocation: String {
        let folder = (path as NSString).deletingLastPathComponent
        if let root = URL(string: server), root.scheme != "smb" {
            return folder.isEmpty ? server : root.appendingPathComponent(folder, isDirectory: true).absoluteString
        }
        return folder.isEmpty ? "\(server)/\(share)" : "\(server)/\(share)/\(folder)"
    }
    var key: String { PlaybackPositions.key(server: URL(string: server)!, share: share, path: path, size: size) }
    var fields: [String: String] {
        var result = ["server": server, "share": share, "path": path, "size": String(size), "username": username, "domain": domain]
        result["connectionID"] = connectionID
        return result
    }
    init?(server: URL, share: String, path: String, size: Int64, username: String, domain: String, connectionID: String? = nil) {
        if ["http", "https"].contains(server.scheme ?? "") {
            guard share.isEmpty, server.user == nil, server.password == nil, server.query == nil, server.fragment == nil,
                  server.host != nil, !path.isEmpty, size > 0 else { return nil }
            self.server = server.absoluteString; self.share = ""; self.path = path; self.size = size
            self.username = username; self.domain = ""; self.connectionID = connectionID
            return
        }
        guard server.scheme == "smb", let host = server.host, !host.isEmpty,
              !share.isEmpty, !path.isEmpty, size > 0 else { return nil }
        var clean = URLComponents()
        clean.scheme = "smb"; clean.host = host.lowercased()
        clean.port = server.port == 445 ? nil : server.port
        guard let address = clean.string else { return nil }
        self.server = address; self.share = share; self.path = path; self.size = size
        self.username = username; self.domain = domain; self.connectionID = connectionID
    }
    init?(fields: [String: String]) {
        guard let server = fields["server"].flatMap(URL.init(string:)), let share = fields["share"],
              let path = fields["path"], let size = fields["size"].flatMap(Int64.init) else { return nil }
        self.init(server: server, share: share, path: path, size: size,
                  username: fields["username"] ?? "", domain: fields["domain"] ?? "", connectionID: fields["connectionID"])
    }
}

struct WatchingVideo: Identifiable, Equatable {
    let id: String
    let file: PlaybackFile?
    let progress: PlaybackProgress
    let lastSaved: Double
}

extension PlaybackPositions {
    func allFiles() -> [String: PlaybackFile] {
        let fields = defaults.dictionary(forKey: "playbackFiles.v1") as? [String: [String: String]] ?? [:]
        return fields.reduce(into: [:]) { result, item in
            if let file = PlaybackFile(fields: item.value), file.key == item.key { result[item.key] = file }
        }
    }
    func remember(_ file: PlaybackFile) {
        var files = defaults.dictionary(forKey: "playbackFiles.v1") as? [String: [String: String]] ?? [:]
        guard files[file.key] != file.fields else { return }
        files[file.key] = file.fields
        // Keep metadata bounded alongside the 500 bookmarks, plus the video opening now.
        var changedKeys: Set = [file.key]
        if files.count > limit + 1 {
            let active = Set(allProgress().keys).union([file.key])
            let unused = files.keys.filter { !active.contains($0) }.sorted()
            for key in unused.prefix(files.count - limit - 1) { files.removeValue(forKey: key); changedKeys.insert(key) }
        }
        defaults.set(files, forKey: "playbackFiles.v1")
        notifyChanges(changedKeys)
    }
    func forgetFile(_ key: String) {
        var files = defaults.dictionary(forKey: "playbackFiles.v1") ?? [:]
        guard files.removeValue(forKey: key) != nil else { return }
        defaults.set(files, forKey: "playbackFiles.v1")
        notifyChanges([key])
    }
    func watching() -> [WatchingVideo] {
        let files = allFiles()
        let records = defaults.dictionary(forKey: storageKey) as? [String: [String: Double]] ?? [:]
        return records.compactMap { key, record -> WatchingVideo? in
            guard let progress = Self.decodeProgress(record) else { return nil }
            let updated = record["updated"] ?? 0
            return WatchingVideo(id: key, file: files[key], progress: progress, lastSaved: updated.isFinite ? updated : 0)
        }.sorted { $0.lastSaved == $1.lastSaved ? $0.id < $1.id : $0.lastSaved > $1.lastSaved }
    }
}

struct RecentlyWatchedVideo: Identifiable, Equatable {
    let file: PlaybackFile
    let duration: Double?
    let completedAt: Date
    var id: String { file.key }
}

extension PlaybackPositions {
    func recentlyWatched() -> [RecentlyWatchedVideo] {
        let progress = allProgress()
        return completions().compactMap { key, fields in
            guard progress[key] == nil, let file = PlaybackFile(fields: fields),
                  let timestamp = fields["completedAt"].flatMap(Double.init), timestamp.isFinite else { return nil }
            return RecentlyWatchedVideo(file: file, duration: fields["duration"].flatMap(Double.init),
                                        completedAt: Date(timeIntervalSince1970: timestamp))
        }.sorted { $0.completedAt == $1.completedAt ? $0.id < $1.id : $0.completedAt > $1.completedAt }
    }
}
