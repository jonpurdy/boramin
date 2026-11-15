import Foundation
import Combine

@main struct MediaMetadataTests {
    @MainActor static func main() {
        let vp9 = MediaCodecs(video: MediaCodecs.label("vp9"), audio: MediaCodecs.label("opus"))
        let h264 = MediaCodecs(video: MediaCodecs.label("h264"), audio: MediaCodecs.label("aac"))
        let silent = MediaCodecs(video: MediaCodecs.label("hevc"), audio: nil)
        precondition(vp9.listText == "VP9 / OPUS" && h264.listText == "H.264 / AAC")
        precondition(silent.listText == "HEVC")
        let domain = "BoraMin.MetadataTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let legacy = #"{"legacy":{"duration":45,"route":"AVP","modified":1,"stored":1}}"#
        defaults.set(Data(legacy.utf8), forKey: "mediaMetadata.v1")
        let cache = MediaMetadataCache(defaults: defaults, limit: 2)
        precondition(cache.value(for: "legacy")?.duration == 45 && cache.value(for: "legacy")?.codecs == nil)
        var changes = 0
        let observer = cache.objectWillChange.sink { changes += 1 }
        defer { observer.cancel() }
        let server = URL(string: "smb://example.invalid")!
        let key = MediaMetadataCache.key(server: server, connectionID: "a", share: "Media", path: "movie.mkv", size: 10)
        cache.save(duration: 120, codecs: vp9, modified: 1, for: key)
        precondition(changes > 0, "Watching details must receive cache publication when the label is discovered")
        precondition(cache.value(for: key, modified: 1)?.duration == 120)
        precondition(cache.value(for: key, modified: 2) == nil)
        precondition(MediaMetadataCache(defaults: defaults).value(for: key)?.codecs == vp9)
        for otherKey in [
            MediaMetadataCache.key(server: server, connectionID: "b", share: "Media", path: "movie.mkv", size: 10),
            MediaMetadataCache.key(server: server, connectionID: "a", share: "Media", path: "movie.mkv", size: 11),
            MediaMetadataCache.key(server: URL(string: "smb://other.invalid")!, connectionID: "a", share: "Media", path: "movie.mkv", size: 10)
        ] { precondition(cache.value(for: otherKey) == nil) }
        cache.save(duration: .nan, codecs: silent, modified: 2, for: key)
        precondition(cache.value(for: key, modified: 2)?.duration == nil)
        precondition(cache.value(for: key)?.codecs == silent)
        cache.save(duration: 1, codecs: h264, modified: 1, for: "second")
        cache.save(duration: 1, codecs: silent, modified: 1, for: "third")
        precondition(cache.value(for: key) == nil && cache.value(for: "second") != nil && cache.value(for: "third") != nil)
        let json = String(data: defaults.data(forKey: "mediaMetadata.v1")!, encoding: .utf8)!
        precondition(!json.contains("example.invalid") && !json.contains("movie.mkv"))
        print("PASS: codec labels and legacy cache loading, local persistence, changed file/account/server invalidation, invalid duration and bounded metadata eviction")
    }
}
