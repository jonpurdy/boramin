import Foundation
import AMSMB2
import CoreGraphics
#if canImport(AetherEngine)
import AetherEngine
#endif

private final class MetadataConnectionResult: @unchecked Sendable {
    var error: Error?
}

/// Serial, bounded metadata reads. The browser owns cache updates and cancellation lifetimes.
enum MetadataProbeService {
    private static let queue = DispatchQueue(label: "BoraMin.metadataProbe", qos: .utility)

    static func inspect(session: RemoteSession, path: String, size: Int64,
                        shareToConnect: String? = nil, cancellation flag: CancellationFlag) async -> (Double?, MediaCodecs?) {
        if let client = session.smb {
            // Preserve SMB's serialized connection setup and flag-based cancellation.
            return await inspectSMB(client: client, path: path, size: size,
                shareToConnect: shareToConnect, cancellation: flag)
        }
        return await withTaskCancellationHandler {
            do {
                guard !flag.cancelled else { return (nil, nil) }
                let source = try await session.openFile(path: path, size: size, cancellation: flag)
                let result = await withCheckedContinuation { continuation in
                    queue.async {
                        guard !flag.cancelled else { continuation.resume(returning: (nil as Double?, nil as MediaCodecs?)); return }
                        continuation.resume(returning: inspectMetadata(source: source))
                    }
                }
                if shareToConnect != nil { await session.disconnect() }
                return result
            } catch {
                if shareToConnect != nil { await session.disconnect() }
                return (nil, nil)
            }
        } onCancel: { flag.cancel() }
    }

    private static func inspectSMB(client: SMB2Manager, path: String, size: Int64,
                        shareToConnect: String? = nil, cancellation flag: CancellationFlag) async -> (Double?, MediaCodecs?) {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async {
                    guard !flag.cancelled else { continuation.resume(returning: (nil, nil)); return }
                    defer {
                        if shareToConnect != nil { client.disconnectShare(gracefully: true) { _ in } }
                    }
                    if let shareToConnect {
                        // Keep temporary Watching probes off the browser's active session.
                        let completed = DispatchSemaphore(value: 0)
                        let outcome = MetadataConnectionResult()
                        client.connectShare(name: shareToConnect) { error in outcome.error = error; completed.signal() }
                        while completed.wait(timeout: .now() + 0.1) == .timedOut {
                            if flag.cancelled { continuation.resume(returning: (nil, nil)); return }
                        }
                        guard outcome.error == nil, !flag.cancelled else { continuation.resume(returning: (nil, nil)); return }
                    }
                    let source = CachedRemoteFile(client: client, path: path, size: size, cancellation: flag)
                    continuation.resume(returning: inspectMetadata(source: source))
                }
            }
        } onCancel: { flag.cancel() }
    }

    /// Dedicated Top Shelf reads: the caller owns an isolated connection and its lifetime.
    static func artwork(session: RemoteSession, path: String, size: Int64,
                        cancellation flag: CancellationFlag) async -> EmbeddedArtworkResult? {
        await withTaskCancellationHandler {
            guard !flag.cancelled, let source = try? await session.openFile(path: path, size: size, cancellation: flag) else { return nil }
            return await embeddedArtwork(source: source)
        } onCancel: { flag.cancel() }
    }

    private static func embeddedArtwork(source: CachedRemoteFile, fallbackOnInvalid: Bool = false) async -> EmbeddedArtworkResult? {
        await withCheckedContinuation { continuation in
            queue.async {
                let flag = source.cancellation
                guard !flag.cancelled else { continuation.resume(returning: nil); return }
                var bytes = [UInt8](repeating: 0, count: 8 * 1024 * 1024)
                let count = media_artwork_io(source.makeIO(), &bytes, Int32(bytes.count))
                guard count >= 0, !flag.cancelled else { continuation.resume(returning: nil); return }
                let png = count > 0 ? ThumbnailCache.downsample(Data(bytes.prefix(Int(count)))) : nil
                if count > 0, png == nil, !fallbackOnInvalid {
                    continuation.resume(returning: nil); return
                }
                continuation.resume(returning: EmbeddedArtworkResult(png: png))
            }
        }
    }

    #if canImport(AetherEngine)
    @MainActor private static var activeThumbnailKeys = Set<String>()
    @MainActor private static var thumbnailWaiters: [UUID: AsyncStream<Void>.Continuation] = [:]
    #if os(tvOS)
    static let throttleBackgroundTasksKey = "throttleBackgroundTasks"
    static let throttleBackgroundTasksDefault = true
    @MainActor static var throttlesBackgroundTasks: Bool {
        UserDefaults.standard.object(forKey: throttleBackgroundTasksKey) as? Bool ?? throttleBackgroundTasksDefault
    }
    @MainActor private static var thumbnailConcurrency: Int { throttlesBackgroundTasks ? 1 : 2 }
    @MainActor private static var playbackWorkReadyAt = ContinuousClock.now
    @MainActor private static var thumbnailReadyAt = ContinuousClock.now.advanced(by: .milliseconds(400))

    @MainActor static func noteThumbnailNavigation() {
        thumbnailReadyAt = ContinuousClock.now.advanced(by: .milliseconds(400))
    }

    @MainActor static func notePlaybackDismissal() {
        playbackWorkReadyAt = ContinuousClock.now.advanced(by: .seconds(3))
    }

    @MainActor static func waitAfterPlayback() async -> Bool {
        while throttlesBackgroundTasks, ContinuousClock.now < playbackWorkReadyAt {
            do { try await ContinuousClock().sleep(until: playbackWorkReadyAt) }
            catch { return false }
        }
        return !Task.isCancelled
    }
    #else
    private static let thumbnailConcurrency = 2
    #endif

    /// On-demand, device-local thumbnails. Callers control when to request and cancel work.
    @MainActor static func thumbnail(for file: PlaybackFile, modified: Double? = nil, duration: Double? = nil,
                                     connections: ConnectionPreferences = .shared, cache: ThumbnailCache = .shared) async -> Data? {
        guard !Task.isCancelled, let server = URL(string: file.server) else { return nil }
        let key = MediaMetadataCache.key(server: server, connectionID: file.connectionID, share: file.share,
                                        path: file.path, size: file.size)
        let generation = cache.generation
        while true {
            guard !Task.isCancelled, cache.generation == generation else { return nil }
            if cache.contains(key, modified: modified, includingVideoFrames: true) { return cache.data(for: key) }
            if activeThumbnailKeys.count >= thumbnailConcurrency || activeThumbnailKeys.contains(key) {
                let id = UUID()
                let (stream, continuation) = AsyncStream<Void>.makeStream()
                thumbnailWaiters[id] = continuation
                var iterator = stream.makeAsyncIterator()
                _ = await iterator.next()
                thumbnailWaiters.removeValue(forKey: id)
                continue
            }
            #if os(tvOS)
            let readyAt = max(thumbnailReadyAt, playbackWorkReadyAt)
            if throttlesBackgroundTasks, ContinuousClock.now < readyAt {
                do { try await ContinuousClock().sleep(until: readyAt) } catch { return nil }
                continue
            }
            #endif
            break
        }
        activeThumbnailKeys.insert(key)
        defer {
            activeThumbnailKeys.remove(key)
            for waiter in thumbnailWaiters.values { waiter.finish() }
        }
        guard let saved = connections.resolve(id: file.connectionID, server: file.server, username: file.username,
                domain: file.domain, share: file.share),
              let session = try? RemoteSession.make(server: saved.server, username: saved.username, domain: saved.domain,
                password: connections.password(connectionID: saved.id) ?? "", timeout: 5, allowsUntrustedCertificate: saved.allowsUntrustedCertificate) else { return nil }
        let result = await generateThumbnail(session: session, file: file, modified: modified, duration: duration)
        await session.disconnect(gracefully: !Task.isCancelled)
        guard let result, !Task.isCancelled, cache.generation == generation else { return nil }
        let (artwork, modification) = result
        cache.save(artwork, for: key, modified: modification)
        return artwork.png
    }

    private static func generateThumbnail(session: RemoteSession, file: PlaybackFile, modified: Double?,
                                          duration: Double?) async -> (EmbeddedArtworkResult, Double)? {
        let flag = CancellationFlag()
        let deadline = Task.detached(priority: .utility) {
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            flag.cancel()
            session.abort()
        }
        defer { deadline.cancel() }
        return await withTaskCancellationHandler {
            guard (try? await session.connectShare(name: file.share)) != nil,
                  let entry = try? await session.attributes(path: file.path), !entry.directory,
                  entry.size == file.size, modified == nil || entry.modified == modified, !flag.cancelled,
                  let source = try? await session.openFile(path: file.path, size: file.size, cancellation: flag) else { return nil }
            let artwork = await embeddedArtwork(source: source, fallbackOnInvalid: true)
            guard !flag.cancelled else { return nil }
            if let artwork, artwork.png != nil { return (artwork, entry.modified) }
            let seconds: Double?
            if let duration, duration.isFinite, duration > 0 { seconds = duration }
            else { seconds = await thumbnailDuration(source: source) }
            guard let seconds, seconds.isFinite, seconds > 0, !flag.cancelled else { return nil }

            var png: Data?
            for fraction in [0.10, 0.25] {
                guard !flag.cancelled else { break }
                let extractor = FrameExtractor(reader: AetherFileReader(source: source))
                let cancellation = ProbeCancellation()
                let handler = flag.onCancel { cancellation.cancel() }
                let frame = await extractor.boundedSnapshot(at: seconds * fraction, maxSize: CGSize(width: 320, height: 320),
                    limits: ProbeLimits(maxInputBytes: 16 * 1024 * 1024, maxPackets: 180,
                                        maxPacketBytes: 8 * 1024 * 1024, timeBudget: 2), cancellation: cancellation)
                flag.removeHandler(handler)
                await extractor.shutdown()
                if let frame, let encoded = await thumbnailPNG(frame.image, allowDark: fraction == 0.25) {
                    png = encoded
                    break
                }
            }
            guard !flag.cancelled else { return nil }
            return (EmbeddedArtworkResult(png: png, searchedVideoFrames: true), entry.modified)
        } onCancel: {
            flag.cancel()
            session.abort()
        }
    }

    private static func thumbnailDuration(source: CachedRemoteFile) async -> Double? {
        await withCheckedContinuation { continuation in
            queue.async {
                let reader = AetherFileReader(source: source)
                let token = ProbeCancellation()
                let handler = source.cancellation.onCancel { token.cancel() }
                defer { source.cancellation.removeHandler(handler); reader.close() }
                let probe = try? AetherEngine.probe(source: .custom(reader, formatHint: nil),
                                                   limits: ProbeLimits(timeBudget: 2), cancellation: token)
                continuation.resume(returning: probe?.durationSeconds)
            }
        }
    }

    private static func thumbnailPNG(_ image: CGImage, allowDark: Bool) async -> Data? {
        await withCheckedContinuation { continuation in
            queue.async {
                var samples = [UInt8](repeating: 0, count: 64)
                let hasDetail = samples.withUnsafeMutableBytes { storage -> Bool in
                    guard let context = CGContext(data: storage.baseAddress, width: 8, height: 8,
                        bitsPerComponent: 8, bytesPerRow: 8, space: CGColorSpaceCreateDeviceGray(),
                        bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return true }
                    context.draw(image, in: CGRect(x: 0, y: 0, width: 8, height: 8))
                    return storage.contains { $0 > 24 }
                }
                continuation.resume(returning: allowDark || hasDetail ? ThumbnailCache.encodePNG(image) : nil)
            }
        }
    }
    #endif

    private static func inspectMetadata(source: CachedRemoteFile) -> (Double?, MediaCodecs?) {
        var info = MediaInfo(), error = [CChar](repeating: 0, count: 512)
        if let reader = media_open_io(source.makeIO(), &info, &error, error.count) {
            media_close(reader)
            return (info.duration, info.codecs)
        }
        #if canImport(AetherEngine)
        if !source.cancellation.cancelled {
            let reader = AetherFileReader(source: source)
            defer { reader.close() }
            if let probe = try? AetherEngine.probe(source: .custom(reader, formatHint: nil)) {
                return (probe.durationSeconds, MediaCodecs(video: MediaCodecs.label(probe.videoCodecName),
                    audio: MediaCodecs.label(probe.audioTracks.first?.codec), audioTrackCount: probe.audioTracks.count))
            }
        }
        #endif
        return (nil, nil)
    }
}
