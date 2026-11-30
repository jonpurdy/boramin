import Foundation
import Combine

private final class CountingDefaults: UserDefaults {
    private let lock = NSLock()
    private var count = 0
    var metadataWrites: Int { lock.withLock { count } }

    override func set(_ value: Any?, forKey key: String) {
        super.set(value, forKey: key)
        if key == "mediaMetadata.v1" { lock.withLock { count += 1 } }
    }
}

@main struct MediaMetadataTests {
    @MainActor static func main() async {
        let vp9 = MediaCodecs(video: MediaCodecs.label("vp9"), audio: MediaCodecs.label("opus"), audioTrackCount: 1)
        let h264 = MediaCodecs(video: MediaCodecs.label("h264"), audio: MediaCodecs.label("aac"), audioTrackCount: 1)
        let silent = MediaCodecs(video: MediaCodecs.label("hevc"), audio: nil, audioTrackCount: 0)
        let multiAudio = MediaCodecs(video: "HEVC", audio: "AAC", audioTrackCount: 3)
        precondition(vp9.listText == "VP9 / OPUS" && h264.listText == "H.264 / AAC")
        precondition(silent.listText == "HEVC")
        precondition(multiAudio.listText == "HEVC / AAC +2")
        let domain = "BoraMin.MetadataTests.\(UUID().uuidString)"
        let defaults = CountingDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let legacy = #"{"legacy":{"duration":45,"route":"AVP","modified":1,"stored":1},"codecOnly":{"codecs":{"video":"HEVC","audio":"AAC"},"modified":1,"stored":1}}"#
        defaults.set(Data(legacy.utf8), forKey: "mediaMetadata.v1")
        let cache = MediaMetadataCache(defaults: defaults, limit: 2)
        precondition(cache.value(for: "legacy")?.duration == 45 && cache.value(for: "legacy")?.codecs == nil)
        precondition(cache.value(for: "codecOnly")?.codecs?.listText == "HEVC / AAC")
        precondition(cache.value(for: "codecOnly")?.codecs?.audioTrackCount == nil)
        var changes = 0
        let observer = cache.objectWillChange.sink { changes += 1 }
        defer { observer.cancel() }
        let server = URL(string: "smb://example.invalid")!
        let key = MediaMetadataCache.key(server: server, connectionID: "a", share: "Media", path: "movie.mkv", size: 10)
        cache.save(duration: 120, codecs: vp9, modified: 1, for: key)
        precondition(changes > 0, "Watching details must receive cache publication when the label is discovered")
        precondition(cache.value(for: key, modified: 1)?.duration == 120)
        precondition(cache.value(for: key, modified: 2) == nil)
        precondition(defaults.data(forKey: "mediaMetadata.v1") == Data(legacy.utf8))
        await cache.flush()
        precondition(MediaMetadataCache(defaults: defaults).value(for: key)?.codecs == vp9)
        for otherKey in [
            MediaMetadataCache.key(server: server, connectionID: "b", share: "Media", path: "movie.mkv", size: 10),
            MediaMetadataCache.key(server: server, connectionID: "a", share: "Media", path: "movie.mkv", size: 11),
            MediaMetadataCache.key(server: URL(string: "smb://other.invalid")!, connectionID: "a", share: "Media", path: "movie.mkv", size: 10)
        ] { precondition(cache.value(for: otherKey) == nil) }
        let writesBeforeBurst = defaults.metadataWrites
        cache.save(duration: .nan, codecs: silent, modified: 2, for: key)
        precondition(cache.value(for: key, modified: 2)?.duration == nil)
        precondition(cache.value(for: key)?.codecs == silent)
        cache.save(duration: 1, codecs: multiAudio, modified: 1, for: "second")
        cache.save(duration: 1, codecs: silent, modified: 1, for: "third")
        precondition(cache.value(for: key) == nil && cache.value(for: "second") != nil && cache.value(for: "third") != nil)
        precondition(MediaMetadataCache(defaults: defaults).value(for: key)?.codecs == vp9)
        await cache.flush()
        precondition(defaults.metadataWrites == writesBeforeBurst + 1)
        let reopened = MediaMetadataCache(defaults: defaults)
        precondition(reopened.value(for: key) == nil)
        precondition(reopened.value(for: "second")?.codecs == multiAudio && reopened.value(for: "third")?.codecs == silent)
        let json = String(data: defaults.data(forKey: "mediaMetadata.v1")!, encoding: .utf8)!
        precondition(!json.contains("example.invalid") && !json.contains("movie.mkv"))
        print("PASS: three metadata saves publish immediately and persist in one batch")
        print("PASS: codec labels and legacy cache loading, local persistence, changed file/account/server invalidation, invalid duration and bounded metadata eviction")
    }
}
