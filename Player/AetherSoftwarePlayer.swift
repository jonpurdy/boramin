#if canImport(AetherEngine)
import SwiftUI
import AetherEngine
import AVFoundation
import Combine
import OSLog
#if os(tvOS)
import Accelerate
#endif

private let softwareLog = Logger(subsystem: BoraMinIdentity.bundleIdentifier, category: "SoftwarePlayback")

/// Uses only AetherEngine's public surface/transport API and standard SwiftUI controls.
/// AetherPlayer's separate surface + transport design is the reference; no UI source is copied.
@MainActor final class AetherSoftwareModel: ObservableObject {
    let media: PreparedMedia
    let backend: AetherMKVPlayback
    private let positions: PlaybackPositions
    @Published var position = 0.0
    @Published var debugText = ""
    @Published private(set) var debugStatusLight: PlaybackStatusLight = .blue
    private var started = false
    private var stopped = false
    private var completed = false
    #if os(tvOS)
    struct WaveformSeek: Equatable {
        let id = UUID()
        let position: Double
    }
    @Published private(set) var waveformSeek: WaveformSeek?

    @Published private(set) var debugLightOffset = CGPoint.zero
    private var debugLightPlacement = PlaybackStatusLightPlacement()

    func updateDebugLightPosition(enabled: Bool, now: Double = ProcessInfo.processInfo.systemUptime) {
        let offset = debugLightPlacement.offset(enabled: enabled, now: now)
        if debugLightOffset != offset { debugLightOffset = offset }
    }

    let directionalHold = PassthroughSubject<MoveCommandDirection, Never>()
    let directionalTap = PassthroughSubject<MoveCommandDirection, Never>()
    var acceptsDirectionalPress = false
    private var directionalTrace: [String] = []

    func traceDirectionalInput(_ event: String) {
        guard UserDefaults.standard.bool(forKey: "showDebugInfo") else { return }
        let line = "\(event) · \(engine.state)"
        directionalTrace.append(line)
        if directionalTrace.count > 5 { directionalTrace.removeFirst() }
        softwareLog.notice("tvOS directional input: \(line, privacy: .public)")
    }
    #endif
    private var restored = false
    private var lastCheckpoint = 0.0
    private var lastBytes: Int64 = 0
    private var lastSample = ProcessInfo.processInfo.systemUptime
    private let stats = PlaybackDebugStats()
    private var seekTask: Task<Void, Never>?
    private var repeatTask: Task<Void, Never>?
    private var scrubExtractor: FrameExtractor?
    var engine: AetherEngine { backend.engine }
    var decoderLabel: String {
        let decoder = engine.activeVideoDecoder ?? ""
        if decoder.contains("(HW)") { return "Hardware Decoding" }
        if decoder.contains("(SW)") { return "Software Decoding" }
        return "System Decoding (HW/SW unknown)"
    }
    var duration: Double { engine.duration.isFinite && engine.duration > 0 ? engine.duration : max(0, media.info.duration) }
    init(media: PreparedMedia, backend: AetherMKVPlayback, positions: PlaybackPositions? = nil) {
        self.media = media; self.backend = backend; self.positions = positions ?? .shared
    }
    func start() async {
        guard !started, !stopped else { return }
        started = true
        let title = AVMutableMetadataItem()
        title.identifier = .commonIdentifierTitle
        title.value = media.title as NSString
        engine.setExternalMetadata([title])
        softwareLog.notice("Software playback opened session=\(self.media.id.uuidString, privacy: .public) title=\(self.media.title, privacy: .private)")
        if let position = media.reopenPosition {
            await engine.seek(to: position)
        } else if engine.currentTime < 0.25, !CommandLine.arguments.contains("--no-playback-history"), let key = media.positionKey,
           let saved = positions.position(for: key, duration: duration) {
            await engine.seek(to: saved)
        }
        guard !Task.isCancelled, !stopped else { return }
        restored = true
        lastBytes = media.streaming?.source.fetchedBytes ?? 0
        lastSample = ProcessInfo.processInfo.systemUptime
        engine.play()
    }
    func seek(to value: Double, resumeAfterSeek: Bool = false) {
        guard !stopped, repeatTask == nil, value.isFinite, duration > 0 else { return }
        // AetherEngine parks seeks within 0.5 seconds of EOF and rewinds on Play.
        // Leave enough media to resume at the tail and let EOF finish the session.
        let endMargin = engine.isLive ? 0.1 : 0.75
        let target = min(max(0, value), max(0, duration - endMargin))
        #if os(tvOS)
        if engine.videoRoute == .audio { waveformSeek = WaveformSeek(position: target) }
        #endif
        seekTask?.cancel()
        seekTask = Task {
            await engine.seek(to: target)
            guard resumeAfterSeek, !Task.isCancelled, !stopped,
                  engine.state == .paused || engine.state == .seeking else { return }
            engine.play()
        }
    }
    func scrubThumbnail(at target: Double) async -> CGImage? {
        let generation = engine.scrubPreviewSourceGeneration
        let frame = await engine.scrubPreviewFrame(atSeconds: target, refined: false,
                                                   isCancelled: { Task.isCancelled })
        guard !Task.isCancelled, !stopped, generation == engine.scrubPreviewSourceGeneration else { return nil }
        if let frame { return frame.image }
        if scrubExtractor == nil { scrubExtractor = engine.makeFrameExtractor() }
        return await scrubExtractor?.thumbnail(at: target)
    }
    func resetScrubExtractor() {
        guard let extractor = scrubExtractor else { return }
        scrubExtractor = nil
        Task { await extractor.shutdown() }
    }
    func tick(debug: Bool, showStatusLight: Bool, tracks: PlaybackTracks) {
        guard !stopped else { return }
        let time = engine.currentTime
        if time.isFinite { position = max(0, time) }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastCheckpoint >= 5 { save(); lastCheckpoint = now }
        guard debug || showStatusLight, now - lastSample >= 1 else { return }
        #if os(tvOS)
        updateDebugLightPosition(enabled: showStatusLight && UserDefaults.standard.bool(forKey: "oledMode"), now: now)
        #endif
        let metrics = media.streaming?.source.transferMetrics
        let speed = metrics.map { Double(max(0, $0.fetched - lastBytes)) / max(0.001, now - lastSample) / 1_000_000 } ?? 0
        lastBytes = metrics?.fetched ?? 0; lastSample = now
        let debugLines = stats.lines(media: media, player: nil, video: nil, engine: engine, includeDetails: debug)
        if showStatusLight, debugStatusLight != stats.statusLight { debugStatusLight = stats.statusLight }
        guard debug else { return }
        debugText = ([String(format: "Network: %.2f MB/s", speed),
                     metrics.map { String(format: "Cache: %.1f / %.0f MiB", Double($0.cached) / 1048576, Double($0.capacity) / 1048576) } ?? "Cache: unavailable",
                     String(format: "Video: %d × %d, %.2f fps", media.info.width, media.info.height, media.info.frame_rate),
                     "Decoder: \(engine.activeVideoDecoder ?? decoderLabel)"]
             + media.codecDebugLines(tracks: tracks) + debugLines).joined(separator: "\n")
        #if os(tvOS)
        if !directionalTrace.isEmpty { debugText += "\n" + directionalTrace.joined(separator: "\n") }
        #endif
    }
    func finish(onFailure: @escaping (String) -> Void) -> Bool {
        guard !stopped, !completed else { return false }
        completed = true
        if let key = media.positionKey {
            positions.complete(key, duration: duration, subtitle: media.subtitleSelection, audio: media.audioSelection)
        }
        guard media.repeatsCurrentItem() else { return true }
        seekTask?.cancel()
        repeatTask = Task {
            defer { repeatTask = nil }
            do {
                try await backend.restartFromBeginning()
                guard !Task.isCancelled, !stopped else { return }
                completed = false
                engine.play()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, !stopped else { return }
                stop()
                onFailure(RemoteErrorMessage.message(for: error))
            }
        }
        return false
    }
    private func save() {
        guard restored, !stopped, !completed, !CommandLine.arguments.contains("--no-playback-history"),
              let key = media.positionKey else { return }
        positions.save(engine.currentTime, duration: duration, for: key, subtitle: media.subtitleSelection, audio: media.audioSelection)
    }
    func stop() {
        guard !stopped else { return }
        save(); stopped = true; seekTask?.cancel(); repeatTask?.cancel()
        resetScrubExtractor()
        softwareLog.notice("Software playback closing session=\(self.media.id.uuidString, privacy: .public) position=\(self.position) completed=\(self.completed)")
        media.streaming?.stop(); backend.stop()
        NotificationCenter.default.post(name: Notification.Name("BoraMinPlaybackSync"), object: nil)
    }
}

@MainActor struct AetherSoftwarePlayer: View {
    @StateObject private var model: AetherSoftwareModel
    @StateObject private var tracks: PlaybackTracks
    @State private var tracksPresented = false
    @ObservedObject private var engine: AetherEngine
    @AppStorage("showDebugInfo") private var showDebug = false
    @AppStorage(PlaybackStatusLightMode.preferenceKey) private var statusLightMode = PlaybackStatusLightMode.legacyDefault
    private var statusLightOffset: CGPoint {
        #if os(tvOS)
        oledMode ? model.debugLightOffset : .zero
        #else
        .zero
        #endif
    }
    @Environment(\.scenePhase) private var scenePhase
    #if os(tvOS)
    @AppStorage("oledMode") private var oledMode = false
    @AppStorage(OLEDDimming.key) private var oledDimming = OLEDDimming.defaultValue
    @State private var userPaused = false
    @State private var pauseDimmed = false
    @State private var pauseTimerGeneration = 0
    @State private var resumeAfterScrub = false
    @State private var scanRate: Int?
    // The labels identify scan levels; the rates are video seconds per real second.
    private static let scanSpeeds: [(label: Int, rate: Double)] = [
        (2, 24), (4, 96), (8, 192), (16, 384), (32, 768), (64, 1536)
    ]
    @State private var pendingScanDirection: MoveCommandDirection?
    @State private var lastScrubMove: Date?
    @State private var scrubDirection: MoveCommandDirection?
    @State private var scrubRepeatCount = 0
    private var shouldDimPause: Bool {
        oledMode && userPaused && !scrubbing && engine.state == .paused && scenePhase == .active
    }
    @FocusState private var playbackFocus: TVPlaybackFocus?
    @State private var presentedPlaybackMenu: TVPlaybackFocus?
    private enum Visualization: String {
        case none, waveform, rainbowSpectrum, rgbStarfield, variableAccentStarfield
    }

    @AppStorage("tvAudioVisualization") private var visualization = Visualization.none

    private var activeVisualization: Visualization {
        if engine.audioOnlyTapPlaybackTime == nil && (visualization == .waveform || visualization == .rainbowSpectrum) {
            return .none
        }
        return visualization
    }
    #endif
    @State private var controlsVisible = true
    @State private var lastInteraction = Date()
    @State private var scrubbing = false
    @State private var scrubPosition = 0.0
    @State private var scrubImage: CGImage?
    @State private var scrubImageRequest: ScrubRequest?
    private var canAutoHideControls: Bool {
        #if os(tvOS)
        presentedPlaybackMenu == nil
        #else
        !tracksPresented
        #endif
    }
    private var controlsHideDeadline: Date? {
        guard controlsVisible, !scrubbing, previewPosition == nil,
              canAutoHideControls, engine.state == .playing else { return nil }
        return lastInteraction.addingTimeInterval(5)
    }
    private struct ScrubRequest: Equatable {
        let seconds: Double
        let generation: UUID
    }
    private var timelinePosition: Double {
        scrubbing ? scrubPosition : min(model.position, model.duration)
    }
    private var previewPosition: Double? {
        guard controlsVisible, model.duration > 0,
              engine.videoRoute == .software else { return nil }
        #if os(iOS)
        guard scenePhase == .active else { return nil }
        #endif
        return scrubbing ? scrubPosition : nil
    }
    private var scrubRequest: ScrubRequest? {
        guard let previewPosition else { return nil }
        let seconds = (previewPosition * 4).rounded(.down) / 4
        return ScrubRequest(seconds: min(seconds, max(0, model.duration - 0.1)),
                            generation: engine.scrubPreviewSourceGeneration)
    }
    private let close: () -> Void
    private let failure: (String) -> Void
    init(media: PreparedMedia, backend: AetherMKVPlayback, close: @escaping () -> Void, failure: @escaping (String) -> Void) {
        self.init(model: AetherSoftwareModel(media: media, backend: backend), close: close, failure: failure)
    }
    init(model: AetherSoftwareModel, close: @escaping () -> Void, failure: @escaping (String) -> Void) {
        _model = StateObject(wrappedValue: model)
        _tracks = StateObject(wrappedValue: PlaybackTracks(media: model.media))
        _engine = ObservedObject(wrappedValue: model.engine)
        self.close = close; self.failure = failure
    }
    var body: some View {
        ZStack {
            Color.black
            AetherPlayerSurface(engine: engine)
                #if os(tvOS)
                // Focus belongs to the transport or the nonvisual focus target, never the engine view.
                .allowsHitTesting(false)
                #else
                .contentShape(Rectangle())
                .onTapGesture { controlsVisible.toggle(); lastInteraction = Date() }
                #endif
            #if os(tvOS)
            if engine.videoRoute == .audio {
                Group {
                    switch activeVisualization {
                    case .none: EmptyView()
                    case .rgbStarfield: TestPattern.rgbStarfield.display
                    case .variableAccentStarfield: TestPattern.variableAccentStarfield.display
                    case .waveform, .rainbowSpectrum:
                        AudioWaveform(engine: engine, seek: model.waveformSeek, rainbow: activeVisualization == .rainbowSpectrum)
                    }
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            #endif
            PlaybackSubtitleOverlay(media: model.media, controlsVisible: controlsVisible)
                .allowsHitTesting(false)
            if showDebug {
                Text(model.debugText).font(.system(.caption2, design: .monospaced))
                    .padding(10).background(.black.opacity(0.65))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing).padding(24)
                    .allowsHitTesting(false)
            }
            if engine.state == .loading || engine.state == .seeking { ProgressView().allowsHitTesting(false) }
            #if os(tvOS)
            if !controlsVisible {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .focusable()
                    .focusEffectDisabled()
                    .accessibilityLabel("Show playback controls")
                    .focused($playbackFocus, equals: .surface)
                    .onTapGesture { activity() }
                    .onMoveCommand(perform: handleTVMove)
            }
            #endif
            if controlsVisible {
                #if os(tvOS)
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    tvTransportOverlay
                }
                #else
                VStack {
                    HStack {
                        Button("Close", systemImage: "xmark") { model.stop(); close() }
                        Text(model.media.title).lineLimit(1)
                        Spacer()
                        trackAndSettingsButtons
                    }
                    Spacer()
                    transport
                }
                .padding(30)
                .background(LinearGradient(colors: [.black.opacity(0.7), .clear, .black.opacity(0.8)], startPoint: .top, endPoint: .bottom))
                #endif
            }
        }
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .ignoresSafeArea()
        #if os(iOS)
        .simultaneousGesture(
            MagnifyGesture(minimumScaleDelta: 0.08).onEnded { value in
                guard engine.videoRoute == .software else { return }
                let gravity: AVLayerVideoGravity = value.magnification > 1 ? .resizeAspectFill : .resizeAspect
                if engine.videoGravity != gravity { engine.videoGravity = gravity }
            }
        )
        #endif
        .overlay(alignment: .topTrailing) {
            if statusLightMode.shows(model.debugStatusLight) {
                Circle()
                    .fill(model.debugStatusLight.color)
                    .frame(width: PlaybackStatusLight.diameter, height: PlaybackStatusLight.diameter)
                    .padding(.top, PlaybackStatusLight.topInset + statusLightOffset.y)
                    .padding(.trailing, PlaybackStatusLight.trailingInset + statusLightOffset.x)
                    .animation(nil, value: statusLightOffset)
                    .allowsHitTesting(false)
                    .accessibilityLabel(model.debugStatusLight.accessibilityLabel)
            }
        }
        #if os(macOS)
        .onContinuousHover { phase in
            if case .active = phase { activity() }
        }
        #endif
        .task {
            #if os(iOS)
            engine.videoGravity = .resizeAspect
            #endif
            tracks.bind(player: model.backend.player)
            await model.start()
            while !Task.isCancelled {
                model.tick(debug: showDebug, showStatusLight: statusLightMode != .off, tracks: tracks)
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
        }
        .task(id: controlsHideDeadline) { [deadline = controlsHideDeadline] in
            guard let deadline else { return }
            do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) } catch { return }
            guard !Task.isCancelled, controlsHideDeadline == deadline else { return }
            controlsVisible = false
        }
        .onChange(of: engine.state, initial: true) { _, state in
            #if os(tvOS)
            if state == .playing { userPaused = false }
            #endif
            switch state {
            case .ended:
                if model.finish(onFailure: failure) { model.stop(); close() }
            case .error(let message):
                softwareLog.error("Software playback failed: \(message, privacy: .private)")
                model.stop(); failure(message)
            case .paused: activity(wakeOLED: false)
            default: break
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { model.stop(); close() }
        }
        .onChange(of: engine.scrubPreviewSourceGeneration) { _, _ in model.resetScrubExtractor() }
        .task(id: scrubRequest?.generation) {
            await updateScrubThumbnails()
        }
        .onDisappear { tracks.stop(); model.stop() }
        #if os(tvOS)
        .onChange(of: statusLightMode != .off && oledMode, initial: true) { _, enabled in
            model.updateDebugLightPosition(enabled: enabled)
        }
        .onAppear {
            playbackFocus = .timeline
        }
        .onChange(of: playbackFocus == .timeline || playbackFocus == .surface, initial: true) { _, accepts in
            model.acceptsDirectionalPress = accepts && engine.videoRoute == .software
        }
        .onReceive(model.directionalTap) { direction in
            if scanRate != nil { changeTVScanSpeed(direction) }
        }
        .onReceive(model.directionalHold) { direction in
            guard scanRate == nil else { return }
            if engine.state == .seeking {
                pendingScanDirection = direction
                model.traceDirectionalInput("Hold waiting for seek")
            } else {
                startTVScan(direction)
            }
        }
        .onChange(of: engine.state) { _, state in
            guard state != .seeking, let direction = pendingScanDirection else { return }
            pendingScanDirection = nil
            if model.acceptsDirectionalPress { startTVScan(direction) }
        }
        .task(id: scanRate) { [rate = scanRate] in
            guard let rate, let level = Self.scanSpeeds.first(where: { $0.label == abs(rate) }) else { return }
            let speed = level.rate * Double(rate.signum())
            let start = scrubPosition
            let startedAt = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard !Task.isCancelled else { return }
                let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
                scrubPosition = min(model.duration, max(0, start + elapsed * speed))
                if scrubPosition <= 0 || scrubPosition >= model.duration { return }
            }
        }
        .onChange(of: controlsVisible) { _, visible in
            if !visible { playbackFocus = .surface }
            else if playbackFocus?.isTransportAction != true { playbackFocus = .timeline }
        }
        .onChange(of: playbackFocus) { previous, focus in
            lastInteraction = Date()
            if previous == .timeline, focus != .timeline, scrubbing {
                finishTVScrub(commit: false)
            }
        }
        .overlay {
            Color.black.opacity(shouldDimPause && pauseDimmed ? oledDimming.opacity : 0)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .task(id: shouldDimPause ? pauseTimerGeneration : nil) {
            pauseDimmed = false
            guard shouldDimPause else { return }
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            pauseDimmed = true
        }
        .onPlayPauseCommand {
            if scrubbing { finishTVScrub(commit: true); return }
            userPaused = engine.state == .playing
            engine.togglePlayPause()
            activity(wakeOLED: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIFocusSystem.didUpdateNotification)) { notification in
            if let context = notification.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey] as? UIFocusUpdateContext,
               !context.focusHeading.isEmpty {
                if controlsVisible { lastInteraction = Date() }
                restartPausedOLEDDimming()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIFocusSystem.movementDidFailNotification)) { _ in
            restartPausedOLEDDimming()
        }
        .onExitCommand {
            guard presentedPlaybackMenu == nil else { return }
            pendingScanDirection = nil
            restartPausedOLEDDimming()
            if scrubbing { finishTVScrub(commit: false); return }
            if playbackFocus?.isTransportAction == true {
                playbackFocus = .timeline
                activity()
                return
            }
            if controlsVisible { controlsVisible = false } else { model.stop(); close() }
        }
        #endif
    }
    #if os(tvOS)
    private func handleTVMove(_ direction: MoveCommandDirection) {
        switch direction {
        case .up:
            pendingScanDirection = nil
            activity()
            finishTVScrub(commit: false)
            if engine.videoRoute == .audio {
                playbackFocus = .visualization
            } else {
                playbackFocus = tracks.audio.isEmpty ? .subtitles : .audio
            }
        case .left, .right:
            model.traceDirectionalInput("Move \(direction)")
            moveTVHorizontally(direction)
        case .down:
            if !controlsVisible { activity() }
        @unknown default:
            break
        }
    }

    private func startTVScan(_ direction: MoveCommandDirection) {
        if scanRate == nil, scrubbing || beginTVScrub() {
            scanRate = direction == .left ? -2 : 2
            model.traceDirectionalInput("Scan started")
        } else {
            model.traceDirectionalInput("Scan unavailable")
        }
    }

    private func moveTVHorizontally(_ direction: MoveCommandDirection) {
        activity()
        // A held arrow can emit multiple move commands. Only a separate tap changes scan speed.
        guard scanRate == nil else { return }
        if scrubbing {
            moveTVScrub(direction)
        } else if engine.state == .playing || engine.state == .paused || engine.state == .seeking {
            model.seek(to: engine.currentTime + (direction == .left ? -10 : 10))
        }
    }

    private func selectTVTimeline() {
        if scrubbing { finishTVScrub(commit: true) }
        else { _ = beginTVScrub() }
    }

    private func beginTVScrub() -> Bool {
        guard engine.videoRoute == .software, model.duration > 0,
              engine.state == .playing || engine.state == .paused else { return false }
        activity()
        scrubPosition = min(model.duration, max(0, engine.currentTime))
        resumeAfterScrub = engine.state == .playing
        if resumeAfterScrub { engine.pause() }
        scrubbing = true
        return true
    }

    private func changeTVScanSpeed(_ direction: MoveCommandDirection) {
        guard let scanRate else { return }
        let sign = direction == .left ? -1 : 1
        let speeds = Self.scanSpeeds
        let current = speeds.firstIndex { $0.label == abs(scanRate) } ?? 0
        let next = scanRate.signum() == sign ? (current + 1) % speeds.count : 0
        self.scanRate = sign * speeds[next].label
    }

    private func moveTVScrub(_ direction: MoveCommandDirection) {
        let now = Date()
        if direction == scrubDirection, let lastScrubMove, now.timeIntervalSince(lastScrubMove) < 0.45 {
            scrubRepeatCount = min(4, scrubRepeatCount + 1)
        } else {
            scrubRepeatCount = 0
        }
        scrubDirection = direction
        lastScrubMove = now
        let step = [10.0, 10, 20, 30, 60][scrubRepeatCount]
        scrubPosition = min(model.duration, max(0, scrubPosition + (direction == .left ? -step : step)))
    }

    private func finishTVScrub(commit: Bool) {
        guard scrubbing else { return }
        let shouldResume = resumeAfterScrub || scanRate != nil
        scanRate = nil
        scrubbing = false
        lastScrubMove = nil
        if commit {
            model.seek(to: scrubPosition, resumeAfterSeek: shouldResume)
        } else if resumeAfterScrub {
            engine.play()
        }
        resumeAfterScrub = false
        restartPausedOLEDDimming()
        lastInteraction = Date()
    }

    private var tvTransportOverlay: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text(model.media.title)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                trackAndSettingsButtons
            }
            .focusSection()
            .onMoveCommand { direction in
                guard presentedPlaybackMenu == nil, direction == .down,
                      playbackFocus?.isTransportAction == true else { return }
                playbackFocus = .timeline
                activity()
            }
            // The thumbnail occupies this space during a scrub. Keep the row in
            // layout so the timeline does not jump when scrubbing starts.
            .opacity(scrubbing ? 0 : 1)
            .accessibilityHidden(scrubbing)
            transport
        }
        .padding(.horizontal, 90)
        .padding(.top, 40)
        .padding(.bottom, 60)
        .background(alignment: .bottom) {
            LinearGradient(colors: [.clear, .black.opacity(0.85)], startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)
        }
    }

    private func tvMenuButton(_ focus: TVPlaybackFocus, title: String, symbol: String,
                              items: @escaping () -> [UIMenuElement]) -> some View {
        TVPlaybackMenuButton(title: title, symbol: symbol, wantsFocus: playbackFocus == focus, items: items,
                             onFocus: { playbackFocus = focus }) { presented in
            if presented {
                presentedPlaybackMenu = focus
                activity()
            } else if presentedPlaybackMenu == focus {
                // Start a fresh interval after closing, even when focus stays on the button.
                lastInteraction = Date()
                presentedPlaybackMenu = nil
            }
        }
        .frame(width: 60, height: 60)
        .focusEffectDisabled()
    }
    #endif

    private var trackAndSettingsButtons: some View {
        #if os(tvOS)
        let spacing: CGFloat? = 8
        #else
        let spacing: CGFloat? = nil
        #endif
        return HStack(spacing: spacing) {
            #if os(tvOS)
            if engine.videoRoute == .audio {
                tvMenuButton(.visualization, title: "Visualization", symbol: "sparkles.tv") {
                    let none = UIAction(title: "None", state: activeVisualization == .none ? .on : .off) { _ in
                        visualization = .none
                    }
                    let patterns: [(TestPattern, Visualization)] = [
                        (.rgbStarfield, .rgbStarfield), (.variableAccentStarfield, .variableAccentStarfield)
                    ]
                    let presets = patterns.map { pattern, option in
                        UIAction(title: pattern.rawValue, state: activeVisualization == option ? .on : .off) { _ in
                            visualization = option
                        }
                    }
                    guard engine.audioOnlyTapPlaybackTime != nil else { return [none] + presets }
                    let waveform = UIAction(title: "Mirrored Spectrum", state: visualization == .waveform ? .on : .off) { _ in
                        visualization = .waveform
                    }
                    let rainbow = UIAction(title: "Mirrored Spectrum - Rainbow", state: visualization == .rainbowSpectrum ? .on : .off) { _ in
                        visualization = .rainbowSpectrum
                    }
                    return [none, waveform, rainbow] + presets
                }
            }
            if !tracks.audio.isEmpty {
                tvMenuButton(.audio, title: "Audio", symbol: "speaker.wave.2") {
                    tracks.trackMenus(includeSubtitles: false).first?.children ?? []
                }
            }
            tvMenuButton(.subtitles, title: "Subtitles", symbol: "captions.bubble") {
                tracks.trackMenus(includeSubtitles: true).last?.children ?? []
            }
            tvMenuButton(.settings, title: "Settings", symbol: "gearshape") {
                tvPlaybackSettingsItems(onRouteChanged: reopenAfterRouteChange)
            }
            #else
            PlaybackTracksButton(tracks: tracks) { presented in
                tracksPresented = presented
                activity()
            }
            PlaybackSettingsMenu(mediaID: model.media.id, onRouteChanged: reopenAfterRouteChange)
                .equatable()
            #endif
        }
        .onChange(of: showDebug) { _, _ in activity() }
    }

    private func reopenAfterRouteChange() {
        guard model.media.requestReopen?(engine.currentTime) == true else { return }
        model.stop()
        close()
    }

    private var transport: some View {
        VStack(spacing: 14) {
            HStack {
                Text(timecode(timelinePosition))
                #if os(tvOS)
                if let scanRate {
                    Label("\(abs(scanRate))×", systemImage: scanRate < 0 ? "backward.fill" : "forward.fill")
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(scanRate < 0 ? "Rewind speed" : "Fast-forward speed")
                        .accessibilityValue("\(abs(scanRate))×")
                        .accessibilityIdentifier("playback.scanRate")
                }
                ProgressView(value: timelinePosition, total: max(1, model.duration))
                    .progressViewStyle(.linear)
                    .tint(.white.opacity(playbackFocus == .timeline ? 1 : 0.65))
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
                    .focusable()
                    .focusEffectDisabled()
                    .focused($playbackFocus, equals: .timeline)
                    .onTapGesture { selectTVTimeline() }
                    .accessibilityLabel("Playback position")
                    .accessibilityIdentifier("playback.timeline")
                    .accessibilityValue(timecode(timelinePosition))
                    .accessibilityHint(engine.videoRoute == .audio
                                       ? "Press left or right to seek ten seconds"
                                       : "Press left or right to seek ten seconds. Hold left or right to scan. Press select for thumbnail scrubbing.")
                    .accessibilityAction { selectTVTimeline() }
                    .onMoveCommand(perform: handleTVMove)
                    .overlay(alignment: .top) { scrubPreview }
                #else
                Slider(value: Binding(get: { scrubbing ? scrubPosition : min(model.position, model.duration) }, set: { scrubPosition = $0; activity() }), in: 0...max(1, model.duration), onEditingChanged: { editing in
                    if editing {
                        scrubPosition = model.position
                        scrubImage = nil
                        scrubImageRequest = nil
                    }
                    scrubbing = editing; activity()
                    if !editing { model.seek(to: scrubPosition) }
                })
                .overlay(alignment: .top) { scrubPreview }
                #endif
                Text(timecode(model.duration))
            }.monospacedDigit().font(.caption)
            #if !os(tvOS)
            HStack(spacing: 35) {
                transportButton("Back 10 seconds", icon: "gobackward.10") { model.seek(to: model.position - 10) }
                transportButton(engine.state == .playing ? "Pause" : "Play",
                                icon: engine.state == .playing ? "pause.fill" : "play.fill") { engine.togglePlayPause() }
                transportButton("Forward 10 seconds", icon: "goforward.10") { model.seek(to: model.position + 10) }
            }
            .labelStyle(.iconOnly)
            #if os(macOS)
            .font(.title)
            #else
            .font(.title2)
            #endif
            #endif
        }
    }
    private func updateScrubThumbnails() async {
        guard !Task.isCancelled else { return }
        guard let generation = scrubRequest?.generation else {
            scrubImage = nil
            scrubImageRequest = nil
            return
        }
        // Finish one frame before taking the latest target so rapid input cannot starve decoding.
        while !Task.isCancelled, let request = scrubRequest, request.generation == generation {
            var delay: Duration = .milliseconds(40)
            if scrubImageRequest != request {
                let image = await model.scrubThumbnail(at: request.seconds)
                guard !Task.isCancelled, scrubRequest?.generation == generation else { return }
                if let image {
                    scrubImage = image
                    scrubImageRequest = request
                } else {
                    delay = .milliseconds(120)
                }
            }
            do { try await Task.sleep(for: delay) } catch { return }
        }
    }
    @ViewBuilder private var scrubPreview: some View {
        if let request = scrubRequest, let previewPosition {
            let image = scrubImageRequest?.generation == request.generation ? scrubImage : nil
            #if os(tvOS)
            let showBubble = scrubbing || image != nil
            #else
            let showBubble = true
            #endif
            if showBubble {
                GeometryReader { geometry in
                    #if os(tvOS)
                    let width: CGFloat = 240
                    #else
                    let width: CGFloat = 144
                    #endif
                    let previewWidth = min(width, geometry.size.width)
                    let halfWidth = previewWidth / 2
                    let progress = min(1, max(0, previewPosition / model.duration))
                    let center = min(geometry.size.width - halfWidth,
                                     max(halfWidth, geometry.size.width * progress))
                    #if os(tvOS)
                    let spacing: CGFloat = 0
                    #else
                    let spacing: CGFloat = 4
                    #endif
                    VStack(spacing: spacing) {
                        if let image {
                            Image(decorative: image, scale: 1)
                                .resizable()
                                .scaledToFit()
                                .frame(width: previewWidth, height: previewWidth * 9 / 16)
                        }
                        #if !os(tvOS)
                        if image == nil {
                            Color.clear.frame(width: previewWidth, height: previewWidth * 9 / 16)
                        }
                        #endif
                        Text(timecode(previewPosition))
                            #if os(tvOS)
                            .monospacedDigit()
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity)
                            #else
                            .padding(6)
                            #endif
                    }
                    .frame(width: previewWidth)
                    .background(.black.opacity(0.9))
                    .clipShape(.rect(cornerRadius: 8))
                    .frame(width: geometry.size.width, height: 0, alignment: .bottomLeading)
                    .offset(x: center - halfWidth, y: -8)
                }
                .allowsHitTesting(false)
                #if os(tvOS) && BORAMIN_TV_UI_TEST
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Preview")
                .accessibilityIdentifier("playback.thumbnail")
                .accessibilityHidden(image == nil)
                #else
                .accessibilityHidden(true)
                #endif
            }
        }
    }
    #if !os(tvOS)
    private func transportButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button {
            action()
            activity()
        } label: {
            Label(title, systemImage: icon)
                #if os(macOS)
                .frame(width: 48, height: 36)
                #endif
        }
    }
    #endif

    private func activity(wakeOLED: Bool = true) {
        #if os(tvOS)
        if wakeOLED { restartPausedOLEDDimming() }
        #endif
        lastInteraction = Date()
        controlsVisible = true
    }
    #if os(tvOS)
    private func restartPausedOLEDDimming() {
        guard userPaused else { return }
        pauseDimmed = false
        pauseTimerGeneration += 1
    }
    #endif
    private func timecode(_ seconds: Double) -> String {
        let value = seconds.isFinite ? Int(max(0, min(seconds, Double(Int.max / 4)))) : 0
        return String(format: "%02d:%02d:%02d", value / 3600, value / 60 % 60, value % 60)
    }
}

struct AetherPlainSubtitles: View {
    @ObservedObject var engine: AetherEngine
    let videoSize: CGSize
    let controlsVisible: Bool
    let time: Double
    var body: some View {
        GeometryReader { geometry in
            let ratio = videoSize.width > 0 && videoSize.height > 0 ? videoSize.width / videoSize.height : 16.0 / 9.0
            let width = min(geometry.size.width, geometry.size.height * ratio)
            let height = width / ratio
            let origin = CGPoint(x: (geometry.size.width - width) / 2, y: (geometry.size.height - height) / 2)
            let cues = engine.subtitleCues.filter { time >= $0.startTime && time < $0.endTime }
            ZStack(alignment: .bottom) {
                ForEach(cues) { cue in
                    if case .image(let bitmap) = cue.body {
                        Image(decorative: bitmap.cgImage, scale: 1)
                            .resizable()
                            .frame(width: bitmap.position.width * width, height: bitmap.position.height * height)
                            .position(x: origin.x + bitmap.position.midX * width, y: origin.y + bitmap.position.midY * height)
                    }
                }
                VStack {
                    Spacer()
                    ForEach(cues) { cue in
                        if let text = cue.text {
                            Text(text).font(.title3).multilineTextAlignment(.center)
                                .padding(6).background(.black.opacity(0.65))
                        }
                    }
                }
                .padding(.horizontal, 30)
                .padding(.bottom, controlsVisible ? 160 : 35)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
    }
}
#endif

#if os(tvOS) && canImport(AetherEngine)
@MainActor private struct AudioWaveform: View {
    @ObservedObject var engine: AetherEngine
    let seek: AetherSoftwareModel.WaveformSeek?
    let rainbow: Bool
    @State private var analyzer = SpectrumAnalyzer()
    @State private var preview: [Float]?
    @State private var hasRequestedPreview = false

    private var paused: Bool { engine.state == .paused }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: paused)) { _ in
            let snapshot = engine.state == .seeking ? nil
                : engine.audioOnlyVisualizationSnapshot(duration: SpectrumAnalyzer.windowDuration)
            let live = snapshot.flatMap { SpectrumAnalyzer.window(in: $0.buffers, endingAt: $0.end) }
            let levels = live.map { analyzer.levels(for: $0) } ?? preview
            Canvas { context, size in
                let width = size.width * 0.68
                let spacing = width / Double(SpectrumAnalyzer.bandCount)
                let barWidth = spacing * 0.72
                let firstCenter = size.width / 2 - spacing * Double(SpectrumAnalyzer.bandCount - 1) / 2
                for index in 0..<SpectrumAnalyzer.bandCount {
                    let level = Double(levels?[index] ?? 0)
                    let height = max(barWidth, level * size.height * 0.32)
                    let rect = CGRect(x: firstCenter + spacing * Double(index) - barWidth / 2,
                                      y: (size.height - height) / 2, width: barWidth, height: height)
                    let hue = 0.77 * Double(index) / Double(SpectrumAnalyzer.bandCount - 1)
                    let tint = rainbow ? Color(hue: hue, saturation: 0.78, brightness: 0.92) : Color(white: 0.62)
                    context.fill(Path(roundedRect: rect, cornerRadius: barWidth * 0.32), with: .color(tint))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .task(id: seek) {
            let target = hasRequestedPreview ? seek?.position : nil
            hasRequestedPreview = true
            preview = nil
            guard let result = await engine.audioTapPreview(at: target), !Task.isCancelled else { return }
            if let window = SpectrumAnalyzer.window(in: result.buffers, endingAt: result.start + SpectrumAnalyzer.windowDuration) {
                preview = analyzer.levels(for: window)
            }
        }
    }
}

private final class SpectrumAnalyzer {
    static let sampleCount = 4096
    static let sampleRate = 48_000.0
    static let windowDuration = Double(sampleCount) / sampleRate
    static let bandCount = 48

    static func window(in blocks: [AudioTapBuffer], endingAt end: Double) -> [Float]? {
        guard end.isFinite, let last = blocks.last, endTime(of: last) >= end - 0.02 else { return nil }
        let start = end - SpectrumAnalyzer.windowDuration
        let rate = SpectrumAnalyzer.sampleRate
        var result = Array(repeating: Float.zero, count: SpectrumAnalyzer.sampleCount)
        var copied = 0
        for block in blocks.reversed() {
            if endTime(of: block) <= start { break }
            guard block.sourceTime < end, let channel = block.buffer.floatChannelData?[0] else { continue }
            let offset = Int(((block.sourceTime - start) * rate).rounded())
            let first = max(0, -offset)
            let limit = min(Int(block.buffer.frameLength), result.count - offset)
            guard first < limit else { continue }
            for index in first..<limit {
                let sample = channel[index]
                result[offset + index] = sample.isFinite ? sample : 0
            }
            copied += limit - first
        }
        return copied >= 512 ? result : nil
    }

    private static func endTime(of chunk: AudioTapBuffer) -> Double {
        chunk.sourceTime + Double(chunk.buffer.frameLength) / sampleRate
    }

    private let setup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(sampleCount), .FORWARD)
    private let window = (0..<sampleCount).map { index in
        Float(0.5 - 0.5 * cos(2 * Double.pi * Double(index) / Double(sampleCount - 1)))
    }
    private let bandBins: [Range<Int>] = {
        let edges = (0...bandCount).map { band in
            let frequency = 45 * pow(16_000.0 / 45, Double(band) / Double(bandCount))
            return Int((frequency * Double(sampleCount) / sampleRate).rounded())
        }
        return zip(edges, edges.dropFirst()).map { lower, upper in lower..<max(lower + 1, upper) }
    }()

    deinit {
        if let setup { vDSP_DFT_DestroySetup(setup) }
    }

    func levels(for samples: [Float]) -> [Float] {
        guard let setup else { return Array(repeating: 0, count: Self.bandCount) }
        var real = Array(repeating: Float.zero, count: Self.sampleCount)
        var imaginary = real
        let input = vDSP.multiply(samples, window)
        let zeros = Array(repeating: Float.zero, count: Self.sampleCount)
        vDSP_DFT_Execute(setup, input, zeros, &real, &imaginary)
        return bandBins.map { bins in
            let power = bins.reduce(Float.zero) { peak, bin in
                max(peak, real[bin] * real[bin] + imaginary[bin] * imaginary[bin])
            }
            let magnitude = sqrt(power) * (4 / Float(Self.sampleCount))
            let decibels = 20 * log10(max(magnitude, 0.0001))
            return min(1, max(0, (decibels + 65) / 62))
        }
    }
}
#endif

#if canImport(AetherEngine) && (os(tvOS) || os(iOS))
@MainActor struct AetherPlaybackPresentation: View {
    let media: PreparedMedia
    let backend: AetherMKVPlayback
    let close: () -> Void
    let failure: (String) -> Void
    @ObservedObject private var engine: AetherEngine
    @State private var lastUsesSoftware: Bool?
    init(media: PreparedMedia, backend: AetherMKVPlayback, close: @escaping () -> Void, failure: @escaping (String) -> Void) {
        self.media = media; self.backend = backend; self.close = close; self.failure = failure
        _engine = ObservedObject(wrappedValue: backend.engine)
    }
    private var usesSoftware: Bool? {
        guard engine.videoRoute != .none else { return lastUsesSoftware }
        return engine.videoRoute == .software || engine.videoRoute == .audio
    }
    var body: some View {
        Group {
            playbackView
        }
        .onChange(of: usesSoftware, initial: true) { _, usesSoftware in
            if let usesSoftware { lastUsesSoftware = usesSoftware }
        }
    }
    @ViewBuilder private var playbackView: some View {
        if usesSoftware == true {
            AetherSoftwarePresentation(media: media, backend: backend, close: close, failure: failure)
        } else if usesSoftware == nil {
            Color.black
        } else {
            NativeAVPlayer(media: media) { message in
                // The engine may recover an AVPlayer decoder failure by switching routes.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(500))
                    guard !Task.isCancelled, engine.state != .idle,
                          media.streaming?.source.cancellation.cancelled != true,
                          engine.videoRoute != .software, engine.videoRoute != .audio else { return }
                    failure(message)
                }
            }
        }
    }
}

@MainActor struct AetherSoftwarePresentation: UIViewControllerRepresentable {
    let media: PreparedMedia
    let backend: AetherMKVPlayback
    let close: () -> Void
    let failure: (String) -> Void
    func makeUIViewController(context: Context) -> AetherSoftwareHostingController {
        AetherSoftwareHostingController(media: media, backend: backend, close: close, failure: failure)
    }
    func updateUIViewController(_ controller: AetherSoftwareHostingController, context: Context) { }
    static func dismantleUIViewController(_ controller: AetherSoftwareHostingController, coordinator: ()) { controller.stop() }
}

@MainActor final class AetherSoftwareHostingController: UIHostingController<AetherSoftwarePlayer> {
    private let model: AetherSoftwareModel
    #if os(iOS)
    private let orientationID = UUID()
    private weak var playbackScene: UIWindowScene?
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { .landscapeRight }
    override var shouldAutorotate: Bool { true }
    #endif
    init(media: PreparedMedia, backend: AetherMKVPlayback, close: @escaping () -> Void, failure: @escaping (String) -> Void) {
        let model = AetherSoftwareModel(media: media, backend: backend)
        self.model = model
        super.init(rootView: AetherSoftwarePlayer(model: model, close: close, failure: failure))
        #if os(iOS)
        PlaybackOrientation.players.insert(orientationID)
        #endif
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) unsupported") }
    #if os(tvOS)
    override func viewDidLoad() {
        super.viewDidLoad()
        let recognizer = TVDirectionalPressRecognizer(target: self, action: #selector(didPressDirection(_:)))
        recognizer.allowedPressTypes = [UIPress.PressType.leftArrow, .rightArrow].map { NSNumber(value: $0.rawValue) }
        recognizer.delegate = self
        recognizer.cancelsTouchesInView = false
        recognizer.trace = { [weak self] event in self?.model.traceDirectionalInput(event) }
        recognizer.onTap = { [weak self] direction in self?.model.directionalTap.send(direction) }
        view.addGestureRecognizer(recognizer)
    }

    @objc private func didPressDirection(_ gesture: TVDirectionalPressRecognizer) {
        guard model.acceptsDirectionalPress, gesture.state == .began, let direction = gesture.direction else { return }
        model.traceDirectionalInput("Hold \(direction)")
        model.directionalHold.send(direction)
    }
    #endif

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        #if os(iOS)
        setNeedsUpdateOfSupportedInterfaceOrientations()
        if let scene = view.window?.windowScene ?? presentingViewController?.view.window?.windowScene {
            playbackScene = scene
            scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape))
        }
        #endif
    }
    func stop() {
        model.stop()
        #if os(iOS)
        PlaybackOrientation.players.remove(orientationID)
        if PlaybackOrientation.players.isEmpty, let scene = playbackScene {
            scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            let mask: UIInterfaceOrientationMask = UIDevice.current.orientation.isLandscape ? .landscape : .portrait
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask))
        }
        #endif
    }
}
#if os(tvOS)
extension AetherSoftwareHostingController: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive press: UIPress) -> Bool {
        model.traceDirectionalInput("Press \(press.type.rawValue), eligible \(model.acceptsDirectionalPress)")
        return model.acceptsDirectionalPress
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        false
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }
}

/// Observe holds while letting SwiftUI handle ordinary move commands.
@MainActor private final class TVDirectionalPressRecognizer: UIGestureRecognizer {
    private(set) var direction: MoveCommandDirection?
    var trace: ((String) -> Void)?
    var onTap: ((MoveCommandDirection) -> Void)?
    private var activePress: UIPress.PressType?
    private var startedAt = 0.0
    private var holdTask: Task<Void, Never>?

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent) {
        guard activePress == nil,
              let press = presses.first(where: { $0.type == .leftArrow || $0.type == .rightArrow }) else { return }
        activePress = press.type
        startedAt = ProcessInfo.processInfo.systemUptime
        trace?("Direction began")
        direction = press.type == .leftArrow ? .left : .right
        holdTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard !Task.isCancelled, let self, self.state == .possible else { return }
            self.trace?("Hold threshold reached")
            self.state = .began
        }
    }

    override func pressesChanged(_ presses: Set<UIPress>, with event: UIPressesEvent) {}

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent) {
        guard presses.contains(where: { $0.type == activePress }) else { return }
        traceEnd("Direction ended")
        holdTask?.cancel()
        if state == .possible, let direction { onTap?(direction) }
        state = state == .began ? .ended : .failed
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent) {
        guard presses.contains(where: { $0.type == activePress }) else { return }
        traceEnd("Direction cancelled")
        holdTask?.cancel()
        state = state == .began ? .cancelled : .failed
    }

    private func traceEnd(_ event: String) {
        let milliseconds = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1_000)
        trace?("\(event) after \(milliseconds) ms")
    }

    override func reset() {
        holdTask?.cancel()
        holdTask = nil
        activePress = nil
        direction = nil
        super.reset()
    }
}
#endif
#endif
