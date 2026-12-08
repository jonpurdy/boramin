import OSLog
import Foundation
import Combine
import AMSMB2

private let browserLog = Logger(subsystem: BoraMinIdentity.bundleIdentifier, category: "Browser")

@MainActor final class Browser: ObservableObject {
    @Published var host = UserDefaults.standard.string(forKey: "server") ?? ""
    @Published var username = UserDefaults.standard.string(forKey: "username") ?? ""
    @Published var domain = UserDefaults.standard.string(forKey: "domain") ?? ""
    @Published var password = ""
    @Published var directShare = UserDefaults.standard.string(forKey: "share") ?? ""
    @Published var connected = false
    @Published private(set) var showingConnections = true
    var connectionID: String?
    @Published private(set) var connectionNeedsSetup = false
    @Published private(set) var connectionError: String?
    #if os(tvOS)
    @MainActor final class FolderListing: Hashable {
        var share: String
        var path: String
        var entries: [BrowserEntry]
        var shares: [String] = []

        init(share: String = "", path: String = "", entries: [BrowserEntry] = []) {
            self.share = share
            self.path = path
            self.entries = entries
        }

        nonisolated static func == (lhs: FolderListing, rhs: FolderListing) -> Bool { lhs === rhs }
        nonisolated func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
    }

    @Published private(set) var folderListing = FolderListing()
    private(set) var shares: [String] {
        get { folderListing.shares }
        set { objectWillChange.send(); folderListing.shares = newValue }
    }
    var share: String {
        get { folderListing.share }
        set { objectWillChange.send(); folderListing.share = newValue }
    }
    var path: String {
        get { folderListing.path }
        set { objectWillChange.send(); folderListing.path = newValue }
    }
    var entries: [BrowserEntry] {
        get { folderListing.entries }
        set { objectWillChange.send(); folderListing.entries = newValue }
    }

    func useFolderListing(_ listing: FolderListing) {
        guard folderListing !== listing else { return }
        metadataJobs.values.forEach { $0.cancel() }
        folderListing = listing
        refreshProgress()
    }
    #else
    @Published private(set) var shares: [String] = []
    @Published var share = ""
    @Published var path = ""
    @Published var entries: [BrowserEntry] = []
    #endif
    @Published private(set) var busy = false
    @Published private(set) var status = ""
    @Published var error: String?
    @Published var playing: PreparedMedia? {
        didSet {
            #if os(tvOS)
            if oldValue != nil, playing == nil { MetadataProbeService.notePlaybackDismissal() }
            #endif
        }
    }
    let connections: ConnectionPreferences
    private let metadataCache: MediaMetadataCache
    private var session: RemoteSession?
    // Retained for existing SMB-only diagnostics; app operations use the neutral session.
    var client: SMB2Manager? {
        get { session?.smb }
        set { session = newValue.map { RemoteSession(smb: $0) } }
    }
    var isShareListing: Bool { URL(string: host)?.scheme == "smb" && share.isEmpty }
    var canDeleteFiles: Bool { session?.canDelete == true }
    var folderTitle: String {
        if !path.isEmpty { return (path as NSString).lastPathComponent }
        if !share.isEmpty { return share }
        return connectionTitle
    }
    var connectionTitle: String {
        connectionID.flatMap { connections.connection(id: $0)?.title } ?? URL(string: host)?.host ?? "Files"
    }
    func canDelete(_ file: PlaybackFile) -> Bool { URL(string: file.server)?.scheme == "smb" }
    private var metadataJobs: [UUID: CancellationFlag] = [:] {
        didSet {
            let loading = !metadataJobs.isEmpty
            if loadingMetadata != loading { loadingMetadata = loading }
        }
    }
    @Published private(set) var loadingMetadata = false
    var cancellation = CancellationFlag()
    private var operation: Task<Void, Never>?
    private var operationID: UUID?
    var playbackDirectory: URL?
    var activeStream: StreamingSession?
    private var pendingPlaybackReopen: (() -> Void)?
    private var playbackRemoteSession: RemoteSession?
    static var cache: URL { FileManager.default.temporaryDirectory.appendingPathComponent("BoraMin", isDirectory: true) }

    private static let prepareCache: Void = {
        // Previous-process downloads are disposable; never persist passwords in UserDefaults.
        try? FileManager.default.removeItem(at: Browser.cache)
        try? FileManager.default.createDirectory(at: Browser.cache, withIntermediateDirectories: true)
    }()
    init(connections: ConnectionPreferences? = nil, metadataCache: MediaMetadataCache? = nil) {
        let connections = connections ?? ConnectionPreferences.shared
        self.connections = connections
        self.metadataCache = metadataCache ?? MediaMetadataCache.shared
        _ = Self.prepareCache
        connections.reload()
        if let saved = connections.selected {
            connectionID = saved.id; host = saved.server; username = saved.username
            domain = saved.domain; directShare = saved.share
        }
        password = connections.password(connectionID: connectionID) ?? ""
    }
    func reloadSelectedConnection() {
        guard !connected, !busy else { return }
        connections.reload()
        guard let id = connectionID, let saved = connections.connection(id: id) else { return }
        host = saved.server; username = saved.username; domain = saved.domain; directShare = saved.share
        password = connections.password(connectionID: connectionID) ?? ""
    }
    func openConnection(_ saved: SavedConnection) {
        guard !busy, playing == nil else { return }
        disconnect()
        connectionID = saved.id; host = saved.server; username = saved.username
        domain = saved.domain; directShare = saved.share
        password = connections.password(connectionID: connectionID) ?? ""
        connections.select(saved)
        showingConnections = false; connectionNeedsSetup = false; connectionError = nil; error = nil
        beginConnection(preservingLocation: false)
    }
    func showConnections() {
        guard !busy, playing == nil else { return }
        disconnect(); showingConnections = true; connectionNeedsSetup = false; connectionError = nil; error = nil
    }
    var hasSavedConnection: Bool {
        !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    // Once an opening attempt fails, the Retry button starts the next attempt.
    func automaticallyConnect(retry: Bool = false) async {
        guard !showingConnections, !connected, !busy, playing == nil else { return }
        guard retry || connectionError == nil else { return }
        reloadSelectedConnection()
        guard hasSavedConnection else { connectionNeedsSetup = true; return }
        beginConnection(preservingLocation: true)
        await operation?.value
    }
    private func beginConnection(preservingLocation: Bool) {
        connectionError = nil
        // The model owns this task. A SwiftUI screen task disappearing must not cancel a user's connection request.
        perform("Connecting…", invalidateConnectionOnFailure: false) { [self] in
            do {
                try await ConnectionRetry.run { attempt in
                    if attempt > 1 { status = "Reconnecting…" }
                    try await establishConnection(preservingLocation: preservingLocation, attempt: attempt)
                }
            }
            catch is CancellationError { throw CancellationError() }
            catch {
                try Task.checkCancellation()
                let targetShare = preservingLocation && !share.isEmpty ? share : directShare
                connectionError = connectionFailureMessage(error, share: targetShare)
                connectionNeedsSetup = Self.needsConnectionSetup(error)
                let failure = error as NSError
                browserLog.error("Connection failed domain=\(failure.domain, privacy: .public) code=\(failure.code)")
                Self.reportDiagnosticFailure(failure)
            }
        }
    }
    private func connectionFailureMessage(_ error: Error, share: String) -> String {
        let message = RemoteErrorMessage.message(for: error)
        guard let url = ConnectionPreferences.connectionURL(host) else { return message }
        let address = "\n\nConnection URL: \(url.absoluteString)"
        let shareDetails = url.scheme == "smb" && !share.isEmpty ? "\nShare: \(share)" : ""
        return message + address + shareDetails
    }
    private static func needsConnectionSetup(_ error: Error) -> Bool {
        if error is PlayerError { return true }
        let error = error as NSError
        return error.domain == NSPOSIXErrorDomain && [EACCES, EPERM, EINVAL, ENOENT].contains(Int32(error.code))
    }
    private func establishConnection(preservingLocation: Bool = false, attempt: Int = 1) async throws {
        let saved = connectionID.flatMap { connections.connection(id: $0) }
        let allowsUntrustedCertificate = saved?.server == ConnectionPreferences.connectionURL(host)?.absoluteString &&
            saved?.allowsUntrustedCertificate == true
        let manager = try RemoteSession.make(server: host, username: username, domain: domain, password: password,
                                             allowsUntrustedCertificate: allowsUntrustedCertificate)
        // Build the new session before replacing a working one (including on failed edits).
        let targetShare = preservingLocation && !share.isEmpty ? share : directShare
        let targetPath = preservingLocation ? path : ""
        let newShares: [String]
        let newEntries: [BrowserEntry]
        let started = ProcessInfo.processInfo.systemUptime
        let phase = targetShare.isEmpty && manager.supportsShares ? "shares" : "directory"
        browserLog.notice("Connection opening phase=\(phase, privacy: .public) attempt=\(attempt)")
        do {
            if targetShare.isEmpty && manager.supportsShares {
                newShares = try await manager.listShares()
                newEntries = []
            } else {
                newShares = []
                newEntries = try await readDirectory(targetPath, shareName: targetShare, manager: manager)
            }
            try Task.checkCancellation()
        } catch {
            let failure = error as NSError
            browserLog.error("Connection attempt failed phase=\(phase, privacy: .public) attempt=\(attempt) domain=\(failure.domain, privacy: .public) code=\(failure.code) elapsed=\(ProcessInfo.processInfo.systemUptime - started)")
            await manager.disconnect(gracefully: false)
            throw error
        }
        browserLog.notice("Connection opened phase=\(phase, privacy: .public) attempt=\(attempt) elapsed=\(ProcessInfo.processInfo.systemUptime - started)")
        let old = session
        session = manager; shares = newShares; entries = newEntries
        share = targetShare; path = targetPath; connected = true
        showingConnections = false; connectionNeedsSetup = false; connectionError = nil
        Task { await old?.disconnect() }
    }
    func refreshConnection() {
        guard connected, !busy, playing == nil else { return }
        if isShareListing {
            perform("Reconnecting…") { [self] in
                guard let session else { return }
                let names = try await session.listShares()
                try Task.checkCancellation()
                shares = names
            }
        } else { openDirectory(path) }
    }
    func openShare(_ name: String, onOpen: (@MainActor () -> Void)? = nil) {
        perform("Opening \(name)…") { [self] in
            let contents = try await readDirectory("", shareName: name)
            try Task.checkCancellation()
            #if os(tvOS)
            if onOpen != nil { folderListing = FolderListing(share: name, entries: contents) }
            else { share = name; path = ""; entries = contents }
            #else
            share = name; path = ""; entries = contents
            #endif
            onOpen?()
        }
    }
    func openDirectory(_ target: String, onOpen: (@MainActor () -> Void)? = nil) {
        perform("Loading folder…") { [self] in
            let contents = try await readDirectory(target)
            try Task.checkCancellation()
            #if os(tvOS)
            if onOpen != nil { folderListing = FolderListing(share: share, path: target, entries: contents) }
            else { path = target; entries = contents }
            #else
            path = target; entries = contents
            #endif
            onOpen?()
        }
    }
    func favoriteLocation(path: String) -> FavoriteLocation? {
        guard let session else { return nil }
        return FavoriteLocation(server: session.url, share: share, path: path, connectionID: connectionID)
    }
    func favoriteShare(_ name: String) -> FavoriteLocation? {
        guard let session else { return nil }
        return FavoriteLocation(server: session.url, share: name, path: "", connectionID: connectionID)
    }
    func openFavorite(_ favorite: FavoriteLocation, onOpen: @escaping @MainActor () -> Void) {
        openFolder(favorite, activity: "Opening favorite…", onOpen: onOpen)
    }
    func openFolder(_ favorite: FavoriteLocation, activity: String = "Opening folder…",
                    onOpen: @escaping @MainActor () -> Void) {
        guard playing == nil else { return }
        perform(activity) { [self] in
            connections.reload()
            guard let saved = connections.resolve(id: favorite.connectionID, server: favorite.server, share: favorite.share),
                  let url = URL(string: saved.server),
                  let manager = try? RemoteSession.make(server: url.absoluteString, username: saved.username, domain: saved.domain,
                    password: connections.password(connectionID: saved.id) ?? "", allowsUntrustedCertificate: saved.allowsUntrustedCertificate) else { throw PlayerError("This folder’s connection is unavailable. Check Connections in Settings.") }
            let contents: [BrowserEntry]
            do {
                contents = try await readDirectory(favorite.path, shareName: favorite.share, manager: manager, connection: saved)
                try Task.checkCancellation()
            }
            catch { await manager.disconnect(); throw error }
            let old = session
            session = manager; host = saved.server; connectionID = saved.id
            username = saved.username; domain = saved.domain
            password = connections.password(connectionID: saved.id) ?? ""
            directShare = saved.share; showingConnections = false
            #if os(tvOS)
            folderListing = FolderListing(share: favorite.share, path: favorite.path, entries: contents)
            #else
            share = favorite.share; path = favorite.path; entries = contents
            #endif
            connected = true
            onOpen()
            Task { await old?.disconnect() }
        }
    }
    func back() {
        if !path.isEmpty {
            let parent = (path as NSString).deletingLastPathComponent
            openDirectory(parent == "/" ? "" : parent)
        } else if session?.supportsShares == true && !share.isEmpty && directShare.isEmpty {
            perform("Loading shares…") { [self] in
                guard let session else { return }
                // Some SMB servers reject logoff even after a successful transfer.
                // Share enumeration opens its own connection, so teardown is best effort.
                await session.disconnect()
                let names = try await session.listShares(naturalOrder: false)
                try Task.checkCancellation()
                shares = names; share = ""; entries = []
            }
        } else { showConnections() }
    }
    func disconnect() {
        if busy { cancel() }
        metadataJobs.values.forEach { $0.cancel() }
        let old = session
        session = nil; connected = false
        #if os(tvOS)
        folderListing = FolderListing()
        #else
        entries = []; shares = []; share = ""; path = ""
        #endif
        password = connections.password(connectionID: connectionID) ?? ""
        Task { await old?.disconnect() }
    }
    private func ensureShareConnection(_ manager: RemoteSession, name: String) async throws {
        // AMSMB2 checks the session with SMB echo and reconnects expired/dropped sessions.
        do { try await manager.connectShare(name: name) }
        catch {
            try Task.checkCancellation()
            if manager === session, Self.needsConnectionSetup(error) {
                connected = false; connectionNeedsSetup = true
                connectionError = connectionFailureMessage(error, share: name)
            }
            throw error
        }
    }
    func readDirectory(_ target: String, shareName: String? = nil, manager: RemoteSession? = nil, connection: SavedConnection? = nil) async throws -> [BrowserEntry] {
        guard let session = manager ?? session else { throw PlayerError("Connect to a server first.") }
        let progress = PlaybackPositions.shared.allProgress()
        try await ensureShareConnection(session, name: shareName ?? share)
        try Task.checkCancellation()
        let contents = try await session.readDirectory(path: target)
        try Task.checkCancellation()
        return contents.map { original in
            var entry = original
            if !entry.directory {
                entry.progress = progress[PlaybackPositions.key(server: session.url,
                    share: shareName ?? share, path: entry.path, size: entry.size)]
                if entry.progress != nil, let file = PlaybackFile(server: session.url, share: shareName ?? share,
                    path: entry.path, size: entry.size, username: connection?.username ?? username, domain: connection?.domain ?? domain, connectionID: connection?.id ?? connectionID) {
                    PlaybackPositions.shared.remember(file)
                }
            }
            return entry
        }
    }
    func play(_ entry: BrowserEntry, orderedEntries: [BrowserEntry]? = nil, resumeAt: Double? = nil) {
        perform("Opening stream…") { [self] in
            let flag = cancellation
            guard let session else { throw PlayerError("Connection closed.") }
            try await ensureShareConnection(session, name: share)
            try Task.checkCancellation()
            let positionKey = Self.diagnosticPlaybackHistoryEnabled ?
                PlaybackPositions.key(server: session.url, share: share, path: entry.path, size: entry.size) : nil
            let media = try await PreparedMedia.stream(session: session, path: entry.path, size: entry.size,
                title: entry.name, directory: Self.cache, cancellation: flag, positionKey: positionKey)
            if flag.cancelled || Task.isCancelled { media.streaming?.stop(); throw CancellationError() }
            let key = MediaMetadataCache.key(server: session.url, connectionID: connectionID, share: share, path: entry.path, size: entry.size)
            metadataCache.save(duration: media.info.duration, codecs: media.codecs, modified: entry.modified, for: key)
            if let record = metadataCache.value(for: key, modified: entry.modified),
               let index = entries.firstIndex(where: { $0.id == entry.id && $0.size == entry.size && $0.modified == entry.modified }) {
                entries[index].codecs = record.codecs
                entries[index].duration = record.duration
            }
            let files = (orderedEntries ?? []).compactMap { entry in
                entry.directory || !entry.playable ? nil : playbackFile(for: entry, session: session)
            }
            if let file = playbackFile(for: entry, session: session) {
                PlaybackPositions.shared.remember(file)
                presentQueuedPlayback(media, file: file, orderedFiles: files, resumeAt: resumeAt, useDedicatedSession: true)
            } else {
                presentPlayback(media, resumeAt: resumeAt, advance: nil) { [weak self] seconds in
                    self?.play(entry, resumeAt: seconds)
                }
            }
        }
    }
    func recoverWatchingMetadata(at location: FavoriteLocation) async {
        guard !Task.isCancelled,
              let saved = connections.resolve(id: location.connectionID, server: location.server, share: location.share),
              let url = URL(string: saved.server),
              let manager = try? RemoteSession.make(server: url.absoluteString, username: saved.username, domain: saved.domain,
                    password: connections.password(connectionID: saved.id) ?? "", timeout: 5, allowsUntrustedCertificate: saved.allowsUntrustedCertificate) else { return }
        _ = try? await readDirectory(location.path, shareName: location.share, manager: manager, connection: saved)
        await manager.disconnect()
    }
    func openWatching(_ file: PlaybackFile, orderedFiles: [PlaybackFile]? = nil, resumeAt: Double? = nil,
                      useDedicatedSession: Bool = false, advancing: Bool = false) {
        if advancing, busy {
            error = "Unable to open the next file while another browser operation is in progress."
            return
        }
        perform("Opening stream…", invalidateConnectionOnFailure: !advancing && !useDedicatedSession) { [self] in
            let flag = cancellation
            connections.reload()
            guard let saved = connections.resolve(id: file.connectionID, server: file.server,
                    username: file.username, domain: file.domain, share: file.share),
                  let url = URL(string: saved.server),
                  let manager = try? RemoteSession.make(server: url.absoluteString, username: saved.username, domain: saved.domain,
                    password: connections.password(connectionID: saved.id) ?? "", allowsUntrustedCertificate: saved.allowsUntrustedCertificate) else { throw PlayerError("This video’s connection is unavailable. Check Connections in Settings.") }
            var adopted = false
            defer { if !adopted { manager.abort() } }
            try await manager.connectShare(name: file.share)
            let attributes = try await manager.attributes(path: file.path)
            try Task.checkCancellation()
            guard !attributes.directory, attributes.size == file.size else {
                throw PlayerError("This file has changed. Open it again from Connections.")
            }
            let queue: [PlaybackFile]
            if let orderedFiles {
                queue = orderedFiles
            } else {
                let parent = (file.path as NSString).deletingLastPathComponent
                var entries = (try? await manager.readDirectory(path: parent == "/" ? "" : parent)) ?? []
                try Task.checkCancellation()
                #if os(tvOS)
                let order = UserDefaults.standard.string(forKey: FolderSortOrder.key)
                    .flatMap(FolderSortOrder.init(rawValue:)) ?? .filenameAscending
                entries.sort(by: order.precedes)
                #endif
                queue = entries.compactMap { entry in
                    guard !entry.directory, entry.playable else { return nil }
                    if entry.path == file.path, entry.size == file.size { return file }
                    return PlaybackFile(server: url, share: file.share, path: entry.path, size: entry.size,
                                        username: saved.username, domain: saved.domain, connectionID: saved.id)
                }
            }
            let media = try await PreparedMedia.stream(session: manager, path: file.path, size: file.size,
                title: file.name, directory: Self.cache, cancellation: flag, positionKey: Self.diagnosticPlaybackHistoryEnabled ? file.key : nil)
            if flag.cancelled || Task.isCancelled { media.streaming?.stop(); throw CancellationError() }
            if media.positionKey != nil { PlaybackPositions.shared.remember(file) }
            let key = MediaMetadataCache.key(server: URL(string: file.server)!, connectionID: file.connectionID, share: file.share, path: file.path, size: file.size)
            let modified = attributes.modified
            metadataCache.save(duration: media.info.duration, codecs: media.codecs, modified: modified, for: key)
            if useDedicatedSession {
                playbackRemoteSession = manager
            } else {
                let old = session
                session = manager
                connectionID = saved.id; host = saved.server; username = saved.username; domain = saved.domain
                password = connections.password(connectionID: saved.id) ?? ""
                Task { await old?.disconnect() }
            }
            adopted = true
            presentQueuedPlayback(media, file: file, orderedFiles: queue, resumeAt: resumeAt,
                                  useDedicatedSession: useDedicatedSession)
        }
    }

    func cancel() {
        metadataJobs.values.forEach { $0.cancel() }
        guard busy else { return }
        cancellation.cancel()
        operation?.cancel()
        operationID = nil; operation = nil
        busy = false; status = ""; error = nil
        // Do not reuse a session whose outstanding callbacks may still be unwinding.
        // The next connection attempt creates a fresh manager, preserving the current location.
        let old = session
        session = old.flatMap { $0.replacement() }
        if session == nil { connected = false }
        if let old { old.abort() }
    }
    func playbackEnded() {
        let reopen = pendingPlaybackReopen
        pendingPlaybackReopen = nil
        activeStream?.stop(); activeStream = nil
        playbackRemoteSession?.abort(); playbackRemoteSession = nil
        playing = nil
        refreshProgress()
        if let directory = playbackDirectory { try? FileManager.default.removeItem(at: directory) }
        playbackDirectory = nil
        Self.reportDiagnosticPlaybackEnded()
        reopen?()
    }
    private func presentQueuedPlayback(_ media: PreparedMedia, file: PlaybackFile, orderedFiles: [PlaybackFile],
                                       resumeAt: Double?, useDedicatedSession: Bool) {
        let next = orderedFiles.firstIndex(of: file)
            .flatMap { PlaybackRepeatMode.nextIndex(selected: $0, count: orderedFiles.count) }
            .map { orderedFiles[$0] }
        presentPlayback(media, resumeAt: resumeAt, advance: next.map { next in
            { [weak self] in
                self?.openWatching(next, orderedFiles: orderedFiles, resumeAt: 0,
                                   useDedicatedSession: useDedicatedSession, advancing: true)
            }
        }) { [weak self] seconds in
            self?.openWatching(file, orderedFiles: orderedFiles, resumeAt: seconds,
                               useDedicatedSession: useDedicatedSession)
        }
    }
    private func presentPlayback(_ media: PreparedMedia, resumeAt: Double?, advance: (() -> Void)?,
                                 reopen: @escaping (Double) -> Void) {
        media.reopenPosition = resumeAt
        let mediaID = media.id
        if let advance {
            media.requestAdvance = { [weak self] in
                guard let self, self.playing?.id == mediaID, self.pendingPlaybackReopen == nil else { return false }
                self.pendingPlaybackReopen = advance
                return true
            }
        }
        media.requestReopen = { [weak self] seconds in
            guard let self, self.playing?.id == mediaID, self.pendingPlaybackReopen == nil else { return false }
            let target = seconds.isFinite ? max(0, seconds) : 0
            self.pendingPlaybackReopen = { reopen(target) }
            return true
        }
        activeStream = media.streaming
        playing = media
    }
    func metadataTaskID(_ entry: BrowserEntry) -> String {
        [connectionID ?? "", host, share, entry.id, String(entry.size), String(entry.modified), busy || playing != nil ? "suspended" : "visible"].joined(separator: "\0")
    }
    func loadMetadata(_ entry: BrowserEntry) async {
        guard !busy, playing == nil, !entry.directory, entry.playable, entry.codecs?.audioTrackCount == nil, let session, connected else { return }
        let currentShare = share
        let key = MediaMetadataCache.key(server: session.url, connectionID: connectionID, share: share, path: entry.path, size: entry.size)
        var record = metadataCache.value(for: key, modified: entry.modified)
        if record?.codecs?.audioTrackCount == nil {
            #if os(tvOS)
            guard await MetadataProbeService.waitAfterPlayback(), !busy, playing == nil,
                  self.session === session, share == currentShare else { return }
            #endif
            let flag = CancellationFlag()
            let job = UUID()
            metadataJobs[job] = flag
            defer { metadataJobs.removeValue(forKey: job) }
            let result = await MetadataProbeService.inspect(session: session, path: entry.path, size: entry.size,
                cancellation: flag)
            guard !Task.isCancelled, !flag.cancelled, let codecs = result.1 else { return }
            metadataCache.save(duration: result.0, codecs: codecs, modified: entry.modified, for: key)
            record = metadataCache.value(for: key, modified: entry.modified)
        }
        guard !Task.isCancelled, let record, self.session === session, share == currentShare,
              let index = entries.firstIndex(where: { $0.id == entry.id && $0.size == entry.size && $0.modified == entry.modified }) else { return }
        var updatedEntry = entries[index]
        updatedEntry.duration = record.duration
        updatedEntry.codecs = record.codecs
        entries[index] = updatedEntry
    }
    func loadWatchingMetadata(_ file: PlaybackFile) async {
        guard !busy, playing == nil else { return }
        let key = MediaMetadataCache.key(server: URL(string: file.server)!, connectionID: file.connectionID, share: file.share, path: file.path, size: file.size)
        guard metadataCache.value(for: key)?.codecs?.audioTrackCount == nil else { return }
        #if os(tvOS)
        guard await MetadataProbeService.waitAfterPlayback(), !busy, playing == nil,
              metadataCache.value(for: key)?.codecs?.audioTrackCount == nil else { return }
        #endif
        guard let saved = connections.resolve(id: file.connectionID, server: file.server, username: file.username, domain: file.domain, share: file.share),
              let url = URL(string: saved.server),
              let manager = try? RemoteSession.make(server: url.absoluteString, username: saved.username, domain: saved.domain,
                    password: connections.password(connectionID: saved.id) ?? "", timeout: 5, allowsUntrustedCertificate: saved.allowsUntrustedCertificate) else { return }
        let flag = CancellationFlag(), job = UUID()
        metadataJobs[job] = flag
        defer { metadataJobs.removeValue(forKey: job) }
        let result = await MetadataProbeService.inspect(session: manager, path: file.path, size: file.size,
            shareToConnect: file.share, cancellation: flag)
        guard !Task.isCancelled, !flag.cancelled, let codecs = result.1 else { return }
        metadataCache.save(duration: result.0, codecs: codecs, modified: 0, for: key)
    }
    func speedTest(_ entry: BrowserEntry,
                   progress: @escaping @MainActor @Sendable (Int64, Double, ContinuousClock.Instant) -> Void) async throws -> RemoteSpeedTest.Sample {
        guard connected, let session, !entry.directory, entry.size > 0 else {
            throw PlayerError("The file’s connection is unavailable.")
        }
        let benchmark = try RemoteSession.make(server: session.url.absoluteString, username: username,
                                               domain: domain, password: password, allowsUntrustedCertificate: session.http?.allowsUntrustedCertificate ?? false)
        return try await RemoteSpeedTest.run(session: benchmark, share: share, path: entry.path, progress: progress)
    }

    func deleteFile(_ entry: BrowserEntry) {
        guard !busy, playing == nil, !entry.directory, let session, session.canDelete,
              entries.contains(where: { $0.path == entry.path && !$0.directory }) else { return }
        perform("Deleting file…", invalidateConnectionOnFailure: false) { [self] in
            let deletedShare = share
            let result = try await session.removeFileWithSubtitles(entry: entry)
            PlaybackPositions.shared.clear(PlaybackPositions.key(server: session.url, share: deletedShare, path: entry.path, size: entry.size))
            if self.session === session, share == deletedShare {
                entries.removeAll { result.removedPaths.contains($0.path) }
            }
            try reportSubtitleDeletionFailures(result.failedSubtitleNames)
        }
    }
    func deleteWatchingFile(_ file: PlaybackFile, onDelete: @escaping () -> Void) {
        guard !busy, playing == nil, canDelete(file) else { return }
        perform("Deleting file…", invalidateConnectionOnFailure: false) { [self] in
            connections.reload()
            guard let saved = connections.resolve(id: file.connectionID, server: file.server,
                    username: file.username, domain: file.domain, share: file.share),
                  let url = URL(string: saved.server),
                  let manager = try? RemoteSession.make(server: url.absoluteString, username: saved.username, domain: saved.domain,
                    password: connections.password(connectionID: saved.id) ?? "", allowsUntrustedCertificate: saved.allowsUntrustedCertificate) else { throw PlayerError("This video’s connection is unavailable. Check Connections in Settings.") }
            defer { Task { await manager.disconnect() } }
            try await manager.connectShare(name: file.share)
            let expected = BrowserEntry(name: file.name, path: file.path, directory: false, size: file.size)
            let result = try await manager.removeFileWithSubtitles(entry: expected)
            PlaybackPositions.shared.clear(file.key)
            onDelete()
            NotificationCenter.default.post(name: Notification.Name("BoraMinPlaybackSync"), object: nil)
            try reportSubtitleDeletionFailures(result.failedSubtitleNames)
        }
    }
    private func reportSubtitleDeletionFailures(_ names: [String]) throws {
        guard !names.isEmpty else { return }
        throw PlayerError("The video was deleted, but these associated subtitles could not be deleted: \(names.joined(separator: ", ")).")
    }
    func isWatched(_ entry: BrowserEntry, completedKeys: Set<String>) -> Bool {
        guard !completedKeys.isEmpty, entry.playable, let session else { return false }
        return completedKeys.contains(PlaybackPositions.key(server: session.url, share: share,
                                                             path: entry.path, size: entry.size))
    }
    private func playbackFile(for entry: BrowserEntry, session: RemoteSession) -> PlaybackFile? {
        PlaybackFile(server: session.url, share: share, path: entry.path, size: entry.size,
                     username: username, domain: domain, connectionID: connectionID)
    }
    func thumbnailFile(for entry: BrowserEntry) -> PlaybackFile? {
        guard !entry.directory, entry.playable, let session else { return nil }
        return playbackFile(for: entry, session: session)
    }
    func markWatched(_ entry: BrowserEntry) {
        guard !busy, playing == nil, !entry.directory, entry.playable, let session,
              let file = playbackFile(for: entry, session: session) else { return }
        PlaybackPositions.shared.markWatched(file, duration: entry.duration)
        refreshProgress()
    }
    func resetPlayback(_ entry: BrowserEntry) {
        guard !busy, playing == nil, entry.playable, let session else { return }
        let key = PlaybackPositions.key(server: session.url, share: share, path: entry.path, size: entry.size)
        PlaybackPositions.shared.clear(key)
        refreshProgress()
    }
    func refreshProgress() {
        guard let session, !entries.isEmpty else { return }
        let progress = PlaybackPositions.shared.allProgress()
        let server = session.url
        let share = self.share
        var updatedEntries: [BrowserEntry]?
        for (index, entry) in entries.enumerated() where !entry.directory {
            let updated = progress.isEmpty ? nil : progress[PlaybackPositions.key(server: server,
                share: share, path: entry.path, size: entry.size)]
            if updated != entry.progress {
                if updatedEntries == nil { updatedEntries = entries }
                updatedEntries?[index].progress = updated
            }
        }
        if let updatedEntries { entries = updatedEntries }
    }
    func perform(_ message: String, invalidateConnectionOnFailure: Bool = true, action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        metadataJobs.values.forEach { $0.cancel() }
        let flag = CancellationFlag(); cancellation = flag
        let id = UUID(); operationID = id
        busy = true; status = message; error = nil
        operation = Task {
            defer {
                if operationID == id { busy = false; status = ""; operation = nil; operationID = nil }
            }
            do {
                try Task.checkCancellation()
                try await withTaskCancellationHandler {
                    try await action()
                } onCancel: { flag.cancel() }
            }
            catch is CancellationError { }
            catch {
                guard operationID == id, !Task.isCancelled, !flag.cancelled else { return }
                browserLog.error("BORAMIN_ERROR \(error.localizedDescription)")
                let failure = error as NSError
                browserLog.error("Operation failed domain=\(failure.domain, privacy: .public) code=\(failure.code)")
                Self.reportDiagnosticFailure(failure)
                let transportCodes: [Int32] = [ENOTCONN, ECONNRESET, ECONNABORTED, ENETRESET, ENOLINK,
                                               EPIPE, ETIMEDOUT, ENETDOWN, ENETUNREACH, EHOSTDOWN, EHOSTUNREACH, ECONNREFUSED]
                if invalidateConnectionOnFailure, failure.domain == NSPOSIXErrorDomain, transportCodes.contains(Int32(failure.code)) {
                    connected = false
                    connectionError = connectionFailureMessage(error, share: share)
                }
                self.error = RemoteErrorMessage.message(for: error)
            }
        }
    }
}
