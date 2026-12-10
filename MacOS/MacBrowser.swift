import SwiftUI
import AppKit

private enum LibrarySection: String, CaseIterable, Identifiable {
    case favorites = "Favorites", watching = "Watching", files = "Connections"
    var id: Self { self }
    var symbol: String { switch self { case .files: "network"; case .favorites: "star"; case .watching: "play.rectangle" } }
}

struct MacLibraryView: View {
    @ObservedObject var library: MacLibrary
    @ObservedObject private var filesBrowser: Browser
    @ObservedObject private var favoritesBrowser: Browser
    @ObservedObject private var watchingBrowser: Browser
    @StateObject private var favorites = Favorites()
    @State private var section: LibrarySection? = .favorites
    @State private var favoriteOpen = false
    @State private var favoriteRoot = ""
    @State private var favoriteSelection = Set<String>()
    @State private var favoriteSort: [KeyPathComparator<MacFavoriteRow>] = []
    @State private var watchingSort: [KeyPathComparator<MacWatchingRow>] = []
    @State private var recentlyWatchedSort: [KeyPathComparator<MacWatchingRow>] = []
    @ObservedObject private var metadataCache = MediaMetadataCache.shared
    @State private var watchingSelection = Set<String>()
    @State private var watching: [WatchingVideo] = []
    @State private var watchingSection: WatchingSection = .current
    @State private var recentlyWatched: [RecentlyWatchedVideo] = []
    @State private var recentlyWatchedSelection = Set<String>()
    @State private var watchingFileToDelete: PlaybackFile?
    @State private var search = ""
    @StateObject private var librarySearch = LibrarySearch()
    @State private var showingLibrarySearch = false
    @AppStorage("showVideoThumbnails") private var showVideoThumbnails = false
    @Environment(\.defaultMinListRowHeight) private var defaultRowHeight
    @Environment(\.scenePhase) private var phase

    init(library: MacLibrary) {
        self.library = library
        filesBrowser = library.files
        favoritesBrowser = library.favoritesBrowser
        watchingBrowser = library.watchingBrowser
    }

    private var canShowUpdate: Bool {
        phase == .active && !library.showConnection &&
            [filesBrowser, favoritesBrowser, watchingBrowser].allSatisfy { !$0.busy && $0.playing == nil }
    }

    var body: some View {
        NavigationSplitView {
            List(LibrarySection.allCases, selection: $section) { item in
                Label(item.rawValue, systemImage: item.symbol).tag(item)
            }
            .navigationTitle("BoraMin")
            .navigationSplitViewColumnWidth(min: 160, ideal: 190, max: 240)
            .safeAreaInset(edge: .bottom) {
                HStack { SettingsLink { Label("Settings", systemImage: "gearshape") }; Spacer() }
                    .buttonStyle(.borderless).padding(12)
            }
        } detail: {
            if showingLibrarySearch {
                LibrarySearchView(search: librarySearch, completedKeys: Set(recentlyWatched.map(\.id)),
                                  openFile: { library.watchingBrowser.openWatching($0) },
                                  openFolder: { folder in
                                      guard !library.files.busy, library.files.playing == nil else { return }
                                      closeSearch()
                                      section = .files
                                      library.files.openFolder(folder) {}
                                  })
                .toolbar {
                    Button("Done", action: closeSearch)
                }
            } else {
                Group {
                    switch section ?? .favorites {
                    case .files:
                        MacFilesRoot(browser: library.files, favorites: favorites, search: search,
                                     completedKeys: Set(recentlyWatched.map(\.id)), openSearch: openSearch,
                                     showConnection: { library.showConnection = true })
                    case .favorites:
                        if favoriteOpen {
                            MacFilesView(browser: library.favoritesBrowser, favorites: favorites, search: search,
                                completedKeys: Set(recentlyWatched.map(\.id)),
                                rootPath: favoriteRoot, rootBack: { favoriteOpen = false }, openSearch: openSearch,
                                showConnection: { library.showConnection = true })
                        } else { favoriteTable }
                    case .watching: watchingScreen
                    }
                }
                .searchable(text: $search, prompt: "Filter \((section ?? .favorites).rawValue)")
            }

        }
        .sheet(isPresented: $library.showConnection) {
            ConnectionsPanel(onSearch: { openSearch(.connection($0)) })
        }
        .background {
            PlaybackPresenter(browser: library.files)
            PlaybackPresenter(browser: library.favoritesBrowser)
            PlaybackPresenter(browser: library.watchingBrowser)
        }
        .modifier(AppUpdateAlert(canPresent: canShowUpdate))
        .task { refreshSavedLists() }
        .onChange(of: section) { _, _ in
            if showingLibrarySearch { closeSearch() }
            search = ""
            refreshSavedLists()
        }
        .onChange(of: phase) { _, value in
            if value == .active { ICloudSync.shared.schedule(); refreshSavedLists() }
        }
        .onReceive(NotificationCenter.default.publisher(for: ICloudSync.dataChanged)) { _ in
            Task { await library.files.automaticallyConnect() }
        }
        .onReceive(ICloudSync.browserChanges) { _ in refreshSavedLists() }
    }
    private var favoriteTable: some View {
        let rows = favorites.locations.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
            .map { MacFavoriteRow(id: $0.id, name: $0.name, location: $0.currentLocation) }
            .sorted(using: favoriteSort)
        return Table(rows, selection: $favoriteSelection, sortOrder: $favoriteSort) {
            TableColumn("Name", value: \.name) { row in Label(row.name, systemImage: "folder") }
            TableColumn("Location", value: \.location)
        }
        .contextMenu(forSelectionType: String.self) { ids in
            if let item = favorites.locations.first(where: { ids.contains($0.id) }) {
                Button("Open") { openFavorite(item) }
                Button("Search…", systemImage: "magnifyingglass") { openSearch(.folder(item)) }
                Button("Remove Favorite", role: .destructive) { favorites.remove(item) }
            }
        } primaryAction: { ids in
            if let item = favorites.locations.first(where: { ids.contains($0.id) }) { openFavorite(item) }
        }
        .overlay { if favorites.locations.isEmpty { ContentUnavailableView("No Favorites", systemImage: "star", description: Text("Control-click a folder or share in Connections and choose Favorite.")) } }
        .navigationTitle("Favorites")
    }
    private var watchingScreen: some View {
        VStack(spacing: 0) {
            WatchingSectionPicker(selection: $watchingSection)
                .labelsHidden()
                .fixedSize()
                .padding(8)
            switch watchingSection {
            case .current: watchingTable
            case .recent: recentlyWatchedTable
            }
        }
        .navigationTitle("Watching")
    }
    private var recentlyWatchedTable: some View {
        let rows = recentlyWatched.filter { search.isEmpty || $0.file.name.localizedCaseInsensitiveContains(search) }
            .map { MacWatchingRow(id: $0.id, file: $0.file, duration: $0.duration, date: $0.completedAt) }
            .sorted(using: recentlyWatchedSort)
        return Table(rows, selection: $recentlyWatchedSelection, sortOrder: $recentlyWatchedSort) {
            TableColumn("Name", value: \.name) { row in
                HStack(spacing: 6) {
                    MacArtworkColumn(browser: library.watchingBrowser, enabled: showVideoThumbnails,
                                     symbol: "film", file: row.file, duration: row.duration, watched: true)
                    Text(row.name)
                }
            }
            watchingMetadataColumns
            TableColumn("Completed", value: \.date) { row in Text(row.date, style: .relative) }.width(130)
        }
        .environment(\.defaultMinListRowHeight, showVideoThumbnails ? 44 : defaultRowHeight)
        .contextMenu(forSelectionType: String.self) { ids in
            if let video = recentlyWatched.first(where: { ids.contains($0.id) }) {
                Button("Play") { library.watchingBrowser.openWatching(video.file) }
                Button("Reset Playback") { PlaybackPositions.shared.clear(video.id); refreshSavedLists() }
            }
        } primaryAction: { ids in
            if let video = recentlyWatched.first(where: { ids.contains($0.id) }) {
                library.watchingBrowser.openWatching(video.file)
            }
        }
        .overlay {
            if recentlyWatched.isEmpty { ContentUnavailableView("No Completed Videos", systemImage: "clock") }
        }
    }
    private var watchingTable: some View {
        let rows = watching.filter { search.isEmpty || ($0.file?.name ?? "").localizedCaseInsensitiveContains(search) }
            .map {
                MacWatchingRow(id: $0.id, file: $0.file, duration: $0.progress.duration,
                               date: Date(timeIntervalSince1970: $0.lastSaved), progress: $0.progress)
            }
            .sorted(using: watchingSort)
        return Table(rows, selection: $watchingSelection, sortOrder: $watchingSort) {
            TableColumn("Name", value: \.name) { row in
                HStack(alignment: .center, spacing: 6) {
                    MacArtworkColumn(browser: library.watchingBrowser, enabled: showVideoThumbnails,
                                     symbol: "film", file: row.file, duration: row.duration, progress: row.progress)
                    Text(row.name)
                }
            }
            watchingMetadataColumns
            TableColumn("Last Saved", value: \.date) { row in Text(row.date, style: .relative) }.width(130)
        }
        .environment(\.defaultMinListRowHeight, showVideoThumbnails ? 44 : defaultRowHeight)
        .contextMenu(forSelectionType: String.self) { ids in
            if let item = watching.first(where: { ids.contains($0.id) }) {
                if let file = item.file { Button("Resume") { library.watchingBrowser.openWatching(file) } }
                Button("Reset Playback") { PlaybackPositions.shared.clear(item.id); refreshSavedLists() }
                if let file = item.file {
                    Button("Mark as Watched", systemImage: "checkmark.circle") {
                        PlaybackPositions.shared.markWatched(file)
                        refreshSavedLists()
                    }
                    if library.files.canDelete(file) {
                        Button("Delete File…", role: .destructive) { watchingFileToDelete = file }
                            .disabled(library.watchingBrowser.busy)
                    }
                }
            }
        } primaryAction: { ids in
            if let file = watching.first(where: { ids.contains($0.id) })?.file { library.watchingBrowser.openWatching(file) }
        }
        .overlay { if watching.isEmpty { ContentUnavailableView("Nothing in Progress", systemImage: "play.rectangle", description: Text("Videos you leave unfinished appear here, most recently saved first.")) } }
        .alert("Delete File?", isPresented: Binding(get: { watchingFileToDelete != nil }, set: { if !$0 { watchingFileToDelete = nil } }), presenting: watchingFileToDelete) { file in
            Button("Delete", role: .destructive) {
                library.watchingBrowser.deleteWatchingFile(file) { refreshSavedLists() }
                watchingFileToDelete = nil
            }
            Button("Cancel", role: .cancel) { watchingFileToDelete = nil }
        } message: { file in Text("Permanently delete \(file.name) and its matching external subtitles from the server? Subtitles shared by another video are kept. This cannot be undone.") }
    }
    private func openSearch(_ scope: LibrarySearchScope) {
        librarySearch.open(scope)
        showingLibrarySearch = true
    }
    private func closeSearch() {
        librarySearch.cancel()
        showingLibrarySearch = false
    }
    private func openFavorite(_ item: FavoriteLocation) {
        let browser = library.favoritesBrowser
        browser.openFavorite(item) { favoriteRoot = item.path; favoriteOpen = true }
    }
    @TableColumnBuilder<MacWatchingRow, KeyPathComparator<MacWatchingRow>>
    private var watchingMetadataColumns: some TableColumnContent<MacWatchingRow, KeyPathComparator<MacWatchingRow>> {
        TableColumn("Codecs", value: \.codecs, comparator: MacOptionalComparator<String>()) { row in
            if let file = row.file {
                WatchingPlaybackDetails(file: file, duration: row.duration ?? 0,
                                         browser: watchingBrowser, codecsOnly: true)
                    .foregroundStyle(.secondary)
            }
        }.width(min: 100, ideal: 135)
        TableColumn("Duration", value: \.duration, comparator: MacOptionalComparator<Double>()) { row in
            Text(BrowserEntry.durationText(row.duration) ?? "—").foregroundStyle(.secondary)
        }.width(80)
        TableColumn("Size", value: \.size, comparator: MacOptionalComparator<Int64>()) { row in
            Text(row.size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—")
                .foregroundStyle(.secondary)
        }.width(90)
    }

    private func refreshSavedLists() { favorites.reload(); watching = PlaybackPositions.shared.watching(); recentlyWatched = PlaybackPositions.shared.recentlyWatched(); library.files.refreshProgress(); library.favoritesBrowser.refreshProgress() }
}

private struct MacFilesRoot: View {
    @ObservedObject var browser: Browser
    @ObservedObject var favorites: Favorites
    let search: String
    let completedKeys: Set<String>
    let openSearch: (LibrarySearchScope) -> Void
    let showConnection: () -> Void
    var body: some View {
        if browser.showingConnections {
            ConnectionsList(onOpen: { browser.openConnection($0) }, onSearch: { openSearch(.connection($0)) })
        } else {
            MacFilesView(browser: browser, favorites: favorites, search: search, completedKeys: completedKeys, rootBack: nil, openSearch: openSearch, showConnection: showConnection)
        }
    }
}

private struct MacFavoriteRow: Identifiable {
    let id: String
    let name: String
    let location: String
}

private struct MacWatchingRow: Identifiable {
    let id: String
    let file: PlaybackFile?
    let duration: Double?
    let date: Date
    var progress: PlaybackProgress? = nil
    var name: String { file?.name ?? "Unavailable video" }
    var size: Int64? { file?.size }
    let codecs: String?

    @MainActor init(id: String, file: PlaybackFile?, duration: Double?, date: Date, progress: PlaybackProgress? = nil) {
        self.id = id
        self.file = file
        self.duration = BrowserEntry.durationText(duration) == nil ? nil : duration
        self.date = date
        self.progress = progress
        codecs = file?.listPlaybackEntry(duration: duration ?? 0).codecs?.listText
    }
}

private struct MacOptionalComparator<Value: Comparable & Sendable>: SortComparator {
    var order: SortOrder = .forward

    func compare(_ lhs: Value?, _ rhs: Value?) -> ComparisonResult {
        switch (lhs, rhs) {
        case (nil, nil): return .orderedSame
        case (nil, _): return .orderedDescending
        case (_, nil): return .orderedAscending
        case (let lhs?, let rhs?):
            if lhs == rhs { return .orderedSame }
            return (lhs < rhs) == (order == .forward) ? .orderedAscending : .orderedDescending
        }
    }
}

private struct MacFileRow: Identifiable {
    let id: String
    let name: String
    let directory: Bool
    let size: Int64
    let entry: BrowserEntry?
    var codecs: String? { entry?.codecs?.listText }
    var duration: Double? { entry?.durationText == nil ? nil : entry?.duration ?? entry?.progress?.duration }
    var fileSize: Int64? { directory ? nil : size }
    var kind: String {
        if entry == nil { return "SMB Share" }
        if directory { return "Folder" }
        let ext = (name as NSString).pathExtension.uppercased()
        return ext.isEmpty ? "File" : ext + (entry?.playable == true ? " video" : " file")
    }
}

private struct MacFilesView: View {
    @ObservedObject var browser: Browser
    @ObservedObject var favorites: Favorites
    let search: String
    let completedKeys: Set<String>
    var rootPath: String? = nil
    let rootBack: (() -> Void)?
    let openSearch: (LibrarySearchScope) -> Void
    let showConnection: () -> Void
    @AppStorage("displayAllFiles") private var allFiles = false
    @State private var selection = Set<String>()
    @State private var speedTestEntry: BrowserEntry?
    @State private var fileToDelete: BrowserEntry?
    @State private var sortOrder = [KeyPathComparator(\MacFileRow.name, comparator: .localizedStandard)]
    @AppStorage("showVideoThumbnails") private var showVideoThumbnails = false
    @Environment(\.defaultMinListRowHeight) private var defaultRowHeight
    @Environment(\.scenePhase) private var phase
    private func makeRows() -> [MacFileRow] {
        let rows = browser.isShareListing ? browser.shares.map { MacFileRow(id: $0, name: $0, directory: true, size: 0, entry: nil) } :
            browser.entries.filter { allFiles || $0.directory || $0.playable }.map { MacFileRow(id: $0.id, name: $0.name, directory: $0.directory, size: $0.size, entry: $0) }
        return rows.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }.sorted(using: sortOrder)
    }
    var body: some View {
        let rows = makeRows()
        Table(rows, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("Name", value: \.name) { row in
                HStack(alignment: .center, spacing: 6) {
                    MacArtworkColumn(browser: browser, enabled: showVideoThumbnails,
                                     symbol: row.directory ? "folder" : "film",
                                     file: showVideoThumbnails ? row.entry.flatMap { browser.thumbnailFile(for: $0) } : nil,
                                     modified: row.entry?.modified, duration: row.entry?.duration, progress: row.entry?.progress,
                                     watched: row.entry.map { browser.isWatched($0, completedKeys: completedKeys) } ?? false)
                    Text(row.name)
                }.lineLimit(1)
            }.width(min: 250, ideal: 440)
            TableColumn("Kind", value: \.kind) { row in Text(row.kind).foregroundStyle(.secondary) }.width(100)
            TableColumn("Codecs", value: \.codecs, comparator: MacOptionalComparator<String>()) { row in
                Text(row.codecs ?? "—")
                    .foregroundStyle(.secondary)
                    .task(id: row.entry.map { browser.metadataTaskID($0) } ?? row.id) {
                        if let entry = row.entry { await browser.loadMetadata(entry) }
                    }
            }.width(min: 100, ideal: 135)
            TableColumn("Duration", value: \.duration, comparator: MacOptionalComparator<Double>()) { row in
                Text(row.entry?.durationText ?? "—").foregroundStyle(.secondary)
            }.width(80)
            TableColumn("Size", value: \.fileSize, comparator: MacOptionalComparator<Int64>()) { row in
                Text(row.directory ? "—" : ByteCountFormatter.string(fromByteCount: row.size, countStyle: .file))
                    .foregroundStyle(.secondary)
            }.width(90)
        }
        .environment(\.defaultMinListRowHeight, showVideoThumbnails ? 44 : defaultRowHeight)
        .alternatingRowBackgrounds(browser.connectionError != nil && !browser.busy && !browser.connected ? .disabled : .automatic)
        .contextMenu(forSelectionType: String.self) { ids in
            if let row = rows.first(where: { ids.contains($0.id) }) {
                Button(row.directory ? "Open" : "Play") { open(row, in: rows) }.disabled(browser.busy || (!row.directory && row.entry?.playable != true))
                if row.directory, let favorite = location(row) {
                    Button("Search…", systemImage: "magnifyingglass") { openSearch(.folder(favorite)) }
                    if favorites.contains(favorite) { Button("Remove Favorite") { favorites.remove(favorite) } }
                    else { Button("Favorite") { favorites.add(favorite) } }
                }
                if let entry = row.entry, !entry.directory, entry.size > 0, ids.count == 1 {
                    Button("Speed test…", systemImage: "speedometer") { speedTestEntry = entry }
                }
                if let entry = row.entry, !entry.directory, browser.canDeleteFiles {
                    Button("Delete File…", role: .destructive) { fileToDelete = entry }
                }
                if let entry = row.entry, !entry.directory, entry.playable {
                    let watched = browser.isWatched(entry, completedKeys: completedKeys)
                    if !watched, entry.size > 0 {
                        Button("Mark as Watched", systemImage: "checkmark.circle") { browser.markWatched(entry) }
                    }
                    if entry.progress != nil || watched { Button("Reset Playback") { browser.resetPlayback(entry) } }
                }
            }
        } primaryAction: { ids in if let row = rows.first(where: { ids.contains($0.id) }), !browser.busy { open(row, in: rows) } }
        .sheet(item: $speedTestEntry) { RemoteSpeedTestSheet(browser: browser, entry: $0) }
        .alert("Delete File?", isPresented: Binding(get: { fileToDelete != nil }, set: { if !$0 { fileToDelete = nil } }), presenting: fileToDelete) { entry in
            Button("Delete", role: .destructive) { browser.deleteFile(entry); fileToDelete = nil; selection.remove(entry.id) }
            Button("Cancel", role: .cancel) { fileToDelete = nil }
        } message: { entry in Text(entry.playable ? "Permanently delete \(entry.name) and its matching external subtitles from the server? Subtitles shared by another video are kept. This cannot be undone." : "Permanently delete \(entry.name) from the server? This cannot be undone.") }
        .navigationTitle(browser.isShareListing ? "Connections" : browser.folderTitle)
        .navigationSubtitle(browser.isShareListing ? "SMB Shares" : (browser.share.isEmpty ? browser.path : "\(browser.share)/\(browser.path)"))
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button { if let rootBack, browser.path == rootPath { rootBack() } else { browser.back() } } label: { Label("Enclosing Folder", systemImage: "chevron.left") }
                    .keyboardShortcut(.upArrow, modifiers: .command).disabled(browser.busy || (rootBack == nil && browser.showingConnections))
                Button { browser.refreshConnection() } label: { Label("Refresh", systemImage: "arrow.clockwise") }.keyboardShortcut("r").disabled(browser.busy || !browser.connected)
            }
            ToolbarItem { Button(action: showConnection) { Label("Connections", systemImage: "network") }.help("Connections") }
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                if browser.busy { ProgressView().controlSize(.small); Text(browser.status); Button("Cancel") { browser.cancel() }.buttonStyle(.link) }
                else { Text("\(rows.count) items"); Spacer(); Text(browser.connected ? "Connected" : "Disconnected").foregroundStyle(.secondary) }
            }.font(.caption).padding(.horizontal, 14).padding(.vertical, 8).background(.bar)
        }
        .overlay {
            if !browser.busy, !browser.connected {
                ContentUnavailableView { Label("Connect to Your Media", systemImage: "externaldrive.connected.to.line.below") }
                    description: { Text(browser.connectionError ?? "Choose a saved connection to browse your videos.") }
                    actions: { Button("Connections") { browser.showConnections() }; if let id = browser.connectionID, let saved = ConnectionPreferences.shared.connection(id: id) { ConnectionEditButton(connection: saved) }; if browser.hasSavedConnection { Button("Retry") { Task { await browser.automaticallyConnect(retry: true) } } } }
            } else if !browser.busy, rows.isEmpty { ContentUnavailableView.search(text: search) }
        }
        .task { await browser.automaticallyConnect() }
        .onChange(of: browser.path) { _, _ in selection.removeAll() }
        .onChange(of: browser.share) { _, _ in selection.removeAll() }
        .alert("Unable to Complete Action", isPresented: Binding(get: { browser.error != nil }, set: { if !$0 { browser.error = nil } })) {
            Button("OK") { browser.error = nil }
        } message: { Text(browser.error ?? "") }
    }
    private func open(_ row: MacFileRow, in rows: [MacFileRow]) {
        if let entry = row.entry {
            if entry.directory { browser.openDirectory(entry.path) }
            else if entry.playable { browser.play(entry, orderedEntries: rows.compactMap(\.entry)) }
        } else { browser.openShare(row.id) }
    }
    private func location(_ row: MacFileRow) -> FavoriteLocation? {
        row.entry == nil ? browser.favoriteShare(row.id) : browser.favoriteLocation(path: row.id)
    }
}

private struct MacArtworkColumn: View {
    @ObservedObject var browser: Browser
    let enabled: Bool
    let symbol: String
    let file: PlaybackFile?
    var modified: Double? = nil
    var duration: Double? = nil
    var progress: PlaybackProgress? = nil
    var watched = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Group {
            if enabled, let file {
                VideoThumbnail(file: file, modified: modified, duration: duration,
                               progress: progress, watched: watched,
                               canLoad: phase == .active && !browser.busy && browser.playing == nil)
            } else {
                PlaybackMediaIcon(symbol: symbol, progress: progress, watched: watched)
            }
        }
        .frame(width: enabled ? VideoThumbnail.width : nil)
    }
}

private struct PlaybackPresenter: View {
    @ObservedObject var browser: Browser
    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .onChange(of: browser.playing?.id) { _, _ in
                guard let media = browser.playing else { return }
                MacPlaybackWindow.present(media: media) {
                    // Replacing a video may already have installed the next stream
                    // on this Browser. The outgoing window must not stop that stream.
                    if browser.playing?.id == media.id { browser.playbackEnded() }
                    else { browser.refreshProgress() }
                }
            }
            .alert("Unable to Complete Action", isPresented: Binding(get: { browser.error != nil }, set: { if !$0 { browser.error = nil } })) {
                Button("OK") { browser.error = nil }
            } message: { Text(browser.error ?? "") }
    }
}
