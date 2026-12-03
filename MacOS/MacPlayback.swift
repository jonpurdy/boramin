import OSLog
import AppKit
import AVKit
import SwiftUI
import Combine

private let macPlaybackLog = Logger(subsystem: BoraMinIdentity.bundleIdentifier, category: "Playback")

private final class PlaybackStatusDotView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// AVKit owns the Mac transport, media menus and full-screen UI.
/// The existing demuxed-video layer is placed in AVKit's public content overlay.
final class MacPlayerView: AVPlayerView {
    #if canImport(SwiftAssRenderer)
    var subtitleHost: PlaybackSubtitleHostingView?
    var subtitleMedia: PreparedMedia?
    #endif
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Let AVKit receive pointer movement in both the playback and full-screen windows.
        window?.acceptsMouseMovedEvents = true
    }

    override func layout() {
        super.layout()
        #if canImport(SwiftAssRenderer)
        if let media = subtitleMedia, let host = subtitleHost {
            host.frame = contentOverlayView?.bounds ?? bounds
            host.rootView = PlaybackSubtitleOverlay(media: media, videoRect: videoBounds)
        }
        #endif
    }
}

private final class MacPlaybackHostWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, event.clickCount == 2,
           !styleMask.contains(.fullScreen), attachedSheet == nil,
           let contentView,
           let hit = contentView.hitTest(contentView.superview?.convert(event.locationInWindow, from: nil)
                                         ?? event.locationInWindow),
           !isPlaybackControl(hit, in: contentView) {
            toggleFullScreen(nil)
            return
        }
        super.sendEvent(event)
    }

    private func isPlaybackControl(_ hit: NSView, in contentView: NSView) -> Bool {
        var view: NSView? = hit
        while let current = view, current !== contentView {
            if current is NSControl { return true }
            view = current.superview
        }
        return false
    }
}

@MainActor final class MacPlaybackWindow: NSWindowController, NSWindowDelegate, NSMenuDelegate {
    static private(set) var current: MacPlaybackWindow?
    private let media: PreparedMedia
    private let playerView = MacPlayerView()
    private var player: AVPlayer
    private(set) var sampleVideo: HardwareVideo?
    private let debugStats = PlaybackDebugStats()
    private var audioLoader: StreamingAudioLoader?
    private var fileLoader: StreamingFileLoader?
    private var readiness: NSKeyValueObservation?
    private var playbackStatus: NSKeyValueObservation?
    private var clock: Any?
    private var notifications: [NSObjectProtocol] = []
    private var itemNotifications: [NSObjectProtocol] = []
    private var startup: Task<Void, Never>?
    private var timer: Timer?
    private var debugLabel: NSTextField?
    private var debugStatusDot: NSView?
    private var began = false
    private var restored = false
    private var reportingFailure = false
    private var stopped = false
    private var completed = false
    private var lastCheckpoint = 0.0
    private var lastSampleTime = ProcessInfo.processInfo.systemUptime
    private var lastBytes: Int64 = 0
    private var onClose: (() -> Void)?
    private var keyboard: MacPlaybackKeyboard?
    private(set) var tracks: PlaybackTracks?
    private var tracksHost: NSHostingView<PlaybackTracksButton>?
    #if canImport(AetherEngine)
    private var engineRouteObserver: AnyCancellable?
    #endif

    static func present(media: PreparedMedia, onClose: @escaping () -> Void) {
        current?.close()
        #if canImport(AetherEngine)
        MacSoftwarePlaybackWindow.current?.close()
        if let backend = media.streaming?.aetherPlayback, backend.player == nil {
            MacSoftwarePlaybackWindow.present(media: media, backend: backend, onClose: onClose)
            return
        }
        #endif
        do {
            let controller = try MacPlaybackWindow(media: media, onClose: onClose)
            current = controller
            controller.showWindow(nil)
            controller.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } catch {
            media.streaming?.stop(); onClose()
            let alert = NSAlert(); alert.messageText = "Unable to Play Video"; alert.informativeText = error.localizedDescription; alert.runModal()
        }
    }
    private init(media: PreparedMedia, onClose: @escaping () -> Void) throws {
        self.media = media; self.onClose = onClose
        let item: AVPlayerItem
        if let native = media.streaming?.aetherPlayer, let current = native.currentItem {
            item = current
        } else if media.usesSampleBufferVideo, let stream = media.streaming {
            let loader = try stream.makeAudioLoader(); audioLoader = loader
            item = AVPlayerItem(asset: loader.makeAsset())
        } else if let stream = media.streaming,
                  ["mp4", "m4v", "mov"].contains(media.timeline.pathExtension.lowercased()) {
            let loader = StreamingFileLoader(source: stream.source, fileExtension: media.timeline.pathExtension.lowercased())
            fileLoader = loader
            item = AVPlayerItem(asset: loader.makeAsset())
            macPlaybackLog.notice("Native remote-file resource loader enabled")
        } else { item = AVPlayerItem(url: media.timeline) }
        item.preferredForwardBufferDuration = media.usesSampleBufferVideo ? 3 : 0
        player = media.streaming?.aetherPlayer ?? AVPlayer(playerItem: item)
        player.appliesMediaSelectionCriteriaAutomatically = true
        if media.usesSampleBufferVideo && media.streaming != nil { player.automaticallyWaitsToMinimizeStalling = false }
        let window = MacPlaybackHostWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 540), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        macPlaybackLog.notice("Playback opened session=\(media.id.uuidString, privacy: .public) title=\(media.title, privacy: .private) sampleBuffer=\(media.usesSampleBufferVideo) codec=\(media.info.codec_type) size=\(media.info.width)x\(media.info.height) fps=\(media.info.frame_rate)")
        window.title = media.title; window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 480, height: 270)
        window.backgroundColor = .black
        window.collectionBehavior = [.fullScreenPrimary]
        window.delegate = self
        window.contentView = playerView
        keyboard = MacPlaybackKeyboard(view: playerView, togglePlayback: { [weak self] in
            guard let self, !self.stopped, self.restored else { return }
            if self.player.timeControlStatus == .paused {
                self.player.play()
            } else {
                self.player.pause()
            }
        }) { [weak self] offset in
            guard let self, !self.stopped, self.restored,
                  let item = self.player.currentItem, item.status == .readyToPlay else { return }
            let current = self.player.currentTime().seconds
            let duration = item.duration.seconds.isFinite ? item.duration.seconds : self.media.info.duration
            guard current.isFinite, duration.isFinite, duration > 0 else { return }
            let target = min(max(0, current + offset), max(0, duration - 0.1))
            self.player.seek(to: CMTime(seconds: target, preferredTimescale: 60000), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        window.center()
        notifications.append(NotificationCenter.default.addObserver(forName: AVPlayerItem.playbackStalledNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.stopped else { return }
                macPlaybackLog.warning("Playback stalled session=\(self.media.id.uuidString, privacy: .public) position=\(item.currentTime().seconds) bufferEmpty=\(item.isPlaybackBufferEmpty) likelyToKeepUp=\(item.isPlaybackLikelyToKeepUp)")
            }
        })
        notifications.append(NotificationCenter.default.addObserver(forName: AVPlayerItem.newErrorLogEntryNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.stopped, let event = item.errorLog()?.events.last else { return }
                macPlaybackLog.error("Player error log session=\(self.media.id.uuidString, privacy: .public) code=\(event.errorStatusCode) domain=\(event.errorDomain, privacy: .private) comment=\(event.errorComment ?? "none", privacy: .private)")
            }
        })
        playerView.player = player
        playerView.controlsStyle = .floating
        playerView.showsFullScreenToggleButton = true
        playerView.videoGravity = .resizeAspect
        #if canImport(SwiftAssRenderer)
        let tracks = PlaybackTracks(media: media); self.tracks = tracks
        tracks.bind(player: player)
        if media.streaming?.externalSubtitles != nil || media.streaming?.aetherPlayback != nil, let overlay = playerView.contentOverlayView {
            let host = PlaybackSubtitleHostingView(rootView: PlaybackSubtitleOverlay(media: media))
            host.frame = overlay.bounds; host.autoresizingMask = [.width, .height]
            overlay.addSubview(host); playerView.subtitleHost = host; playerView.subtitleMedia = media
        }
        if let overlay = playerView.contentOverlayView {
            let host = NSHostingView(rootView: PlaybackTracksButton(tracks: tracks))
            host.translatesAutoresizingMaskIntoConstraints = false
            overlay.addSubview(host); tracksHost = host
            NSLayoutConstraint.activate([host.trailingAnchor.constraint(equalTo: overlay.trailingAnchor, constant: -20), host.topAnchor.constraint(equalTo: overlay.topAnchor, constant: 20)])
        }
        #endif
        if media.usesSampleBufferVideo {
            let video = HardwareVideo(path: media.source.path, remote: media.streaming?.source)
            sampleVideo = video
            if let overlay = playerView.contentOverlayView {
                overlay.wantsLayer = true
                video.layer.frame = overlay.bounds
                // AVKit can resize the overlay after the player view lays out in full screen.
                video.layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
                overlay.layer?.insertSublayer(video.layer, at: 0)
            }
            video.failure = { [weak self] message in self?.fail(message) }
            notifications.append(NotificationCenter.default.addObserver(forName: AVPlayerItem.timeJumpedNotification, object: item, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.stopped else { return }
                    let time = item.currentTime().seconds
                    self.media.streaming?.updateClock(time)
                    self.sampleVideo?.seek(to: time)
                }
            })
        }
        installClock()
        observeItem(item)
        observePlayerStatus()
        installPlaybackMenu()
        installDebug()
        notifications.append(NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: UserDefaults.standard, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.installDebug() }
        })
        #if canImport(AetherEngine)
        if let backend = media.streaming?.aetherPlayback {
            backend.onItemChanged = { [weak self] player, item in
                guard let self, !self.stopped else { return }
                if self.player !== player {
                    if let clock = self.clock { self.player.removeTimeObserver(clock); self.clock = nil }
                    self.player = player; self.playerView.player = player
                    self.installClock(); self.observePlayerStatus()
                }
                self.observeItem(item); self.tracks?.bind(player: player)
            }
            engineRouteObserver = backend.engine.$videoRoute.sink { [weak self] route in
                guard route == .software || route == .audio else { return }
                Task { @MainActor [weak self] in self?.switchToSoftware(backend) }
            }
        }
        #endif
    }
    private func installClock() {
        clock = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, !self.stopped else { return }
                self.media.streaming?.updateClock(time.seconds)
                let now = ProcessInfo.processInfo.systemUptime
                if now - self.lastCheckpoint >= 15 {
                    let metrics = self.media.streaming?.source.transferMetrics
                    macPlaybackLog.notice("Playback health session=\(self.media.id.uuidString, privacy: .public) position=\(time.seconds) state=\(self.player.timeControlStatus.rawValue) residentBytes=\(media_process_resident_bytes()) cacheBytes=\(metrics?.cached ?? 0) cacheCapacity=\(metrics?.capacity ?? 0) fetchedBytes=\(metrics?.fetched ?? 0) thermal=\(ProcessInfo.processInfo.thermalState.rawValue)")
                    self.sampleVideo?.logPerformance(sessionID: self.media.id)
                    self.savePosition(); self.lastCheckpoint = now
                }
            }
        }
    }
    private func observeItem(_ item: AVPlayerItem) {
        for token in itemNotifications { NotificationCenter.default.removeObserver(token) }; itemNotifications.removeAll()
        readiness = nil
        itemNotifications.append(NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.stopped, !self.completed else { return }
                self.completed = true
                if let key = self.media.positionKey {
                    PlaybackPositions.shared.complete(key, duration: self.media.info.duration,
                                                      subtitle: self.media.subtitleSelection, audio: self.media.audioSelection)
                }
                if self.media.repeatsCurrentItem() {
                    Task { @MainActor in
                        guard !self.stopped else { return }
                        do {
                            try await self.media.restartFromBeginning(player: self.player)
                            guard !self.stopped else { return }
                            self.sampleVideo?.seek(to: 0)
                            self.completed = false
                            self.media.resumeAfterRepeat(player: self.player)
                        } catch is CancellationError {
                            return
                        } catch {
                            self.fail(RemoteErrorMessage.message(for: error), allowEngineRecovery: false)
                        }
                    }
                } else {
                    self.close()
                }
            }
        })
        itemNotifications.append(NotificationCenter.default.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main) { [weak self] note in
            MainActor.assumeIsolated { self?.fail((note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription ?? "Playback failed.") }
        })
        readiness = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor [weak self] in
                guard let self, !self.stopped else { return }
                if item.status == .failed {
                    let failure = item.error as NSError?
                    let underlying = failure?.userInfo[NSUnderlyingErrorKey] as? NSError
                    macPlaybackLog.error("Player item failed domain=\(failure?.domain ?? "unknown", privacy: .public) code=\(failure?.code ?? 0) underlyingDomain=\(underlying?.domain ?? "none", privacy: .public) underlyingCode=\(underlying?.code ?? 0)")
                    self.fail(item.error?.localizedDescription ?? "This video cannot be played."); return
                }
                guard item.status == .readyToPlay, !self.began else { return }
                self.began = true
                self.startup = Task { @MainActor [weak self] in
                    guard let self else { return }
                    if !self.media.usesSampleBufferVideo && self.media.streaming?.aetherPlayer == nil {
                        do { try await NativeAudioSelection.selectFirstSupported(in: item) }
                        catch { guard !self.stopped, !Task.isCancelled else { return }; self.fail(error.localizedDescription); return }
                    }
                    let saved = self.media.reopenPosition ?? self.media.positionKey.flatMap {
                        PlaybackPositions.shared.position(for: $0, duration: self.media.info.duration)
                    }
                    if let saved {
                        let target = self.media.usesSampleBufferVideo ? (self.media.keyframes.last(where: { $0 <= saved }) ?? saved) : saved
                        _ = await self.player.seek(to: CMTime(seconds: target, preferredTimescale: 60000), toleranceBefore: .zero, toleranceAfter: .zero)
                    }
                    guard !Task.isCancelled, !self.stopped else { return }
                    self.restored = true
                    if let video = self.sampleVideo {
                        guard let timebase = item.timebase else { self.fail("Player timeline unavailable."); return }
                        video.seek(to: item.currentTime().seconds)
                        video.start(timebase: timebase)
                        try? await Task.sleep(for: .milliseconds(350))
                    }
                    guard !Task.isCancelled, !self.stopped else { return }
                    self.player.play()
                }
            }
        }
    }
    private func observePlayerStatus() {
        playbackStatus = nil
        playbackStatus = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor [weak self] in
                guard let self, !self.stopped else { return }
                macPlaybackLog.notice("Playback state session=\(self.media.id.uuidString, privacy: .public) state=\(player.timeControlStatus.rawValue) position=\(player.currentTime().seconds) waitingReason=\(player.reasonForWaitingToPlay?.rawValue ?? "none", privacy: .public) bufferEmpty=\((player.currentItem?.isPlaybackBufferEmpty ?? false)) likelyToKeepUp=\((player.currentItem?.isPlaybackLikelyToKeepUp ?? false))")
                if player.timeControlStatus == .paused { self.savePosition() }
            }
        }
    }
    #if canImport(AetherEngine)
    private func switchToSoftware(_ backend: AetherMKVPlayback) {
        guard !stopped, media.streaming?.source.cancellation.cancelled != true else { return }
        let completion = onClose; onClose = nil
        stop(preservingAetherSession: true)
        window?.close()
        MacSoftwarePlaybackWindow.present(media: media, backend: backend) { completion?() }
    }
    #endif
    required init?(coder: NSCoder) { fatalError("init(coder:) unsupported") }
    func windowWillClose(_ notification: Notification) { stop() }
    func stop(preservingAetherSession: Bool = false) {
        guard !stopped else { return }
        macPlaybackLog.notice("Playback closing session=\(self.media.id.uuidString, privacy: .public) position=\(self.player.currentTime().seconds) completed=\(self.completed)")
        if !preservingAetherSession { savePosition() }
        stopped = true
        #if canImport(AetherEngine)
        engineRouteObserver = nil
        media.streaming?.aetherPlayback?.onItemChanged = nil
        #endif
        keyboard?.stop(); keyboard = nil
        startup?.cancel(); timer?.invalidate()
        tracks?.stop(); tracks = nil; tracksHost?.removeFromSuperview(); tracksHost = nil
        readiness?.invalidate(); playbackStatus?.invalidate()
        for observer in notifications + itemNotifications { NotificationCenter.default.removeObserver(observer) }; notifications.removeAll(); itemNotifications.removeAll()
        if let clock { player.removeTimeObserver(clock); self.clock = nil }
        if !preservingAetherSession { player.pause(); media.streaming?.stop(); player.replaceCurrentItem(with: nil) }
        sampleVideo?.stop(); audioLoader?.stop(); fileLoader?.stop()
        playerView.player = nil
        let completion = onClose; onClose = nil; completion?()
        NotificationCenter.default.post(name: Notification.Name("BoraMinPlaybackSync"), object: nil)
        if Self.current === self { Self.current = nil }
    }
    private func savePosition() {
        guard !stopped, !completed, restored, let key = media.positionKey else { return }
        PlaybackPositions.shared.save(player.currentTime().seconds, duration: media.info.duration, for: key, subtitle: media.subtitleSelection, audio: media.audioSelection)
    }
    private func fail(_ message: String, allowEngineRecovery: Bool = true) {
        guard !stopped, !reportingFailure else { return }
        #if canImport(AetherEngine)
        if allowEngineRecovery, let backend = media.streaming?.aetherPlayback {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !self.stopped, backend.engine.videoRoute != .software, backend.engine.videoRoute != .audio else { return }
                self.fail(message, allowEngineRecovery: false)
            }
            return
        }
        #endif
        macPlaybackLog.error("Playback failed session=\(self.media.id.uuidString, privacy: .public) message=\(message, privacy: .private)")
        reportingFailure = true
        player.pause()
        guard let window else { return }
        let alert = NSAlert(); alert.messageText = "Playback Error"; alert.informativeText = message
        alert.beginSheetModal(for: window) { [weak self] _ in self?.close() }
    }
    private var decoder: String { media.usesSampleBufferVideo && media.info.vp9 != 0 ? "Hardware Decoding" : "System Decoding (HW/SW unknown)" }
    private func label(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        label.textColor = .white; label.backgroundColor = NSColor.black.withAlphaComponent(0.65)
        label.drawsBackground = true; label.isSelectable = false
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }
    private func installPlaybackMenu() {
        let menu = NSMenu(title: "Settings")
        menu.delegate = self
        menuNeedsUpdate(menu)
        playerView.actionPopUpButtonMenu = menu
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let route = NSMenuItem(title: PlaybackRoute.avPlayerSettingTitle, action: #selector(toggleAVPlayerPreference(_:)), keyEquivalent: "")
        route.target = self
        route.state = PlaybackRoute.prefersAVPlayer ? .on : .off
        menu.addItem(route)

        let repeatItem = NSMenuItem(title: PlaybackRepeatMode.title, action: nil, keyEquivalent: "")
        let repeatChoices = NSMenu(title: PlaybackRepeatMode.title)
        for mode in PlaybackRepeatMode.allCases {
            let choice = NSMenuItem(title: mode.rawValue, action: #selector(selectRepeatMode(_:)), keyEquivalent: "")
            choice.target = self
            choice.representedObject = mode.rawValue
            choice.state = PlaybackRepeatMode.current == mode ? .on : .off
            repeatChoices.addItem(choice)
        }
        repeatItem.submenu = repeatChoices
        menu.addItem(repeatItem)

        let subtitleSize = NSMenuItem(title: SubtitleAppearance.sizeSettingTitle, action: nil, keyEquivalent: "")
        let sizes = NSMenu(title: SubtitleAppearance.sizeSettingTitle)
        for size in SubtitleAppearance.sizes {
            let item = NSMenuItem(title: "\(size)%", action: #selector(selectSubtitleSize(_:)), keyEquivalent: "")
            item.target = self
            item.tag = size
            item.state = SubtitleAppearance.shared.scaling.percent == size ? .on : .off
            sizes.addItem(item)
        }
        subtitleSize.submenu = sizes
        menu.addItem(subtitleSize)

        let debug = NSMenuItem(title: "Show Debug Info", action: #selector(toggleDebugInfo(_:)), keyEquivalent: "")
        debug.target = self
        debug.state = UserDefaults.standard.bool(forKey: "showDebugInfo") ? .on : .off
        menu.addItem(debug)

        let light = NSMenuItem(title: PlaybackStatusLightMode.title, action: nil, keyEquivalent: "")
        let lightChoices = NSMenu(title: PlaybackStatusLightMode.title)
        let lightMode = PlaybackStatusLightMode.current
        for mode in PlaybackStatusLightMode.allCases {
            let item = NSMenuItem(title: mode.rawValue, action: #selector(selectDebugStatusLight(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = lightMode == mode ? .on : .off
            lightChoices.addItem(item)
        }
        light.submenu = lightChoices
        menu.addItem(light)
    }
    @objc private func toggleAVPlayerPreference(_ sender: NSMenuItem) {
        guard !stopped else { return }
        PlaybackRoute.prefersAVPlayer.toggle()
        sender.state = PlaybackRoute.prefersAVPlayer ? .on : .off
        if media.requestReopen?(player.currentTime().seconds) == true { close() }
    }
    @objc private func selectRepeatMode(_ sender: NSMenuItem) {
        guard !stopped, let value = sender.representedObject as? String,
              let mode = PlaybackRepeatMode(rawValue: value) else { return }
        PlaybackRepeatMode.current = mode
        for item in sender.menu?.items ?? [] {
            item.state = item === sender ? .on : .off
        }
    }
    @objc private func selectSubtitleSize(_ sender: NSMenuItem) {
        guard !stopped else { return }
        SubtitleAppearance.shared.select(sender.tag)
    }
    @objc private func toggleDebugInfo(_ sender: NSMenuItem) {
        guard !stopped else { return }
        let enabled = !UserDefaults.standard.bool(forKey: "showDebugInfo")
        UserDefaults.standard.set(enabled, forKey: "showDebugInfo")
        sender.state = enabled ? .on : .off
        installDebug()
    }
    @objc private func selectDebugStatusLight(_ sender: NSMenuItem) {
        guard !stopped, let value = sender.representedObject as? String,
              let mode = PlaybackStatusLightMode(rawValue: value) else { return }
        PlaybackStatusLightMode.current = mode
        for item in sender.menu?.items ?? [] {
            item.state = item === sender ? .on : .off
        }
        installDebug()
    }
    private func installDebug() {
        guard !stopped, let overlay = playerView.contentOverlayView else { return }
        let defaults = UserDefaults.standard
        let showDetails = defaults.bool(forKey: "showDebugInfo")
        let lightMode = PlaybackStatusLightMode.current
        let showLight = lightMode != .off
        if showDetails, debugLabel == nil {
            let label = label("")
            debugLabel = label
            overlay.addSubview(label)
            NSLayoutConstraint.activate([label.trailingAnchor.constraint(equalTo: overlay.trailingAnchor, constant: -20), label.centerYAnchor.constraint(equalTo: overlay.centerYAnchor), label.widthAnchor.constraint(lessThanOrEqualToConstant: 350)])
        } else if !showDetails {
            debugLabel?.removeFromSuperview(); debugLabel = nil
        }
        if showLight, debugStatusDot == nil {
            let dot = PlaybackStatusDotView()
            dot.translatesAutoresizingMaskIntoConstraints = false
            dot.wantsLayer = true
            dot.layer?.cornerRadius = PlaybackStatusLight.diameter / 2
            dot.layer?.backgroundColor = NSColor(debugStats.statusLight.color).cgColor
            dot.setAccessibilityElement(true)
            dot.setAccessibilityRole(.image)
            dot.setAccessibilityLabel(debugStats.statusLight.accessibilityLabel)
            overlay.addSubview(dot)
            NSLayoutConstraint.activate([
                dot.topAnchor.constraint(equalTo: overlay.topAnchor, constant: PlaybackStatusLight.topInset),
                dot.trailingAnchor.constraint(equalTo: overlay.trailingAnchor, constant: -PlaybackStatusLight.trailingInset),
                dot.widthAnchor.constraint(equalToConstant: PlaybackStatusLight.diameter),
                dot.heightAnchor.constraint(equalTo: dot.widthAnchor)
            ])
            debugStatusDot = dot
        } else if !showLight {
            debugStatusDot?.removeFromSuperview(); debugStatusDot = nil
        }
        debugStatusDot?.isHidden = !lightMode.shows(debugStats.statusLight)
        guard showDetails || showLight else {
            timer?.invalidate(); timer = nil
            return
        }
        guard timer == nil else { return }
        lastBytes = media.streaming?.source.fetchedBytes ?? 0
        lastSampleTime = ProcessInfo.processInfo.systemUptime
        updateDebug()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.updateDebug() } }
    }
    private func updateDebug() {
        let now = ProcessInfo.processInfo.systemUptime
        let lines = debugStats.lines(media: media, player: player, video: sampleVideo, includeDetails: debugLabel != nil)
        if let dot = debugStatusDot {
            dot.layer?.backgroundColor = NSColor(debugStats.statusLight.color).cgColor
            dot.setAccessibilityLabel(debugStats.statusLight.accessibilityLabel)
            dot.isHidden = !PlaybackStatusLightMode.current.shows(debugStats.statusLight)
        }
        let metrics = media.streaming?.source.transferMetrics ?? (fetched: 0, cached: 0, capacity: 0)
        let speed = Double(max(0, metrics.fetched - lastBytes)) / max(0.001, now - lastSampleTime) / 1_000_000
        debugLabel?.stringValue = String(format: " Network: %.2f MB/s \n Cache: %.1f / %.0f MiB \n Video: %d × %d, %.2f fps \n Decoder: %@ ", speed, Double(metrics.cached)/1048576, Double(metrics.capacity)/1048576, media.info.width, media.info.height, media.info.frame_rate, decoder)
        debugLabel?.stringValue += "\n " + (media.codecDebugLines(tracks: tracks) + lines).joined(separator: " \n ")
        lastBytes = metrics.fetched; lastSampleTime = now
    }
}


#if canImport(AetherEngine)
/// Separate window host only for the engine's non-AVPlayer rendering path.
@MainActor final class MacSoftwarePlaybackWindow: NSWindowController, NSWindowDelegate {
    static var current: MacSoftwarePlaybackWindow?
    private let model: AetherSoftwareModel
    private var onClose: (() -> Void)?
    private var keyboard: MacPlaybackKeyboard?
    static func present(media: PreparedMedia, backend: AetherMKVPlayback, positions: PlaybackPositions? = nil, onClose: @escaping () -> Void) {
        let host = MacSoftwarePlaybackWindow(media: media, backend: backend, positions: positions ?? .shared, onClose: onClose)
        current = host
        host.showWindow(nil); host.window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
    private init(media: PreparedMedia, backend: AetherMKVPlayback, positions: PlaybackPositions, onClose: @escaping () -> Void) {
        self.model = AetherSoftwareModel(media: media, backend: backend, positions: positions); self.onClose = onClose
        let window = MacPlaybackHostWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 540), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = media.title; window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 640, height: 360)
        window.backgroundColor = .black; window.collectionBehavior = [.fullScreenPrimary]; window.delegate = self
        window.contentView = NSHostingView(rootView: AetherSoftwarePlayer(model: model, close: { [weak self] in self?.close() }, failure: { [weak self] message in
            guard let self, let window = self.window else { return }
            let alert = NSAlert(); alert.messageText = "Unable to Play Video"; alert.informativeText = message
            alert.beginSheetModal(for: window) { [weak self] _ in self?.close() }
        }))
        if let view = window.contentView {
            keyboard = MacPlaybackKeyboard(view: view, togglePlayback: { [weak self] in
                self?.model.engine.togglePlayPause()
            }) { [weak self] offset in
                guard let self else { return }
                self.model.seek(to: self.model.engine.currentTime + offset)
            }
        }
        window.center()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) unsupported") }
    func stop() { keyboard?.stop(); keyboard = nil; model.stop() }
    func windowWillClose(_ notification: Notification) {
        stop()
        window?.contentView = nil
        let callback = onClose; onClose = nil; callback?()
        NotificationCenter.default.post(name: Notification.Name("BoraMinPlaybackSync"), object: nil)
        if Self.current === self { Self.current = nil }
    }
}

#endif
