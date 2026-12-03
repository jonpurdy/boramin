import SwiftUI

#if os(tvOS) || os(iOS)
struct BrowserScreen: View {
    private var listPrimaryFont: Font? {
        #if os(tvOS)
        .headline.weight(.regular)
        #else
        nil
        #endif
    }
    private var listSecondaryFont: Font {
        #if os(tvOS)
        .body
        #else
        .caption
        #endif
    }
    private var fileDetailsFont: Font? {
        #if os(tvOS)
        .body
        #else
        nil
        #endif
    }
    private enum Destination: Hashable {
        case files, favoriteFiles(FavoriteLocation), connections
        #if os(tvOS)
        case folder(Browser.FolderListing, favorite: FavoriteLocation?)
        #endif

        var favorite: FavoriteLocation? {
            switch self {
            case .favoriteFiles(let favorite): favorite
            #if os(tvOS)
            case .folder(_, let favorite): favorite
            #endif
            default: nil
            }
        }

        #if os(tvOS)
        var listing: Browser.FolderListing? {
            if case .folder(let listing, _) = self { return listing }
            return nil
        }
        #endif
    }
    fileprivate enum LibraryTab: Hashable {
        #if os(tvOS)
        case home
        #endif
        case favorites, watching, connections, settings
    }
    @StateObject private var filesBrowser = Browser()
    @StateObject private var librarySearch = LibrarySearch()
    @State private var showingLibrarySearch = false
    @StateObject private var favoriteBrowser = Browser()
    @StateObject private var watchingBrowser = Browser()
    @State private var watching = PlaybackPositions.shared.watching()
    #if os(tvOS)
    @State private var watchingPath: [WatchingSection] = []
    #else
    @State private var watchingSection: WatchingSection = .current
    #endif
    @State private var recentlyWatched = PlaybackPositions.shared.recentlyWatched()
    @State private var watchingFileToDelete: PlaybackFile?
    @StateObject private var favorites = Favorites()
    @StateObject private var cloud = ICloudSync.shared
    @State private var favoriteNavigation: [Destination] = []
    #if os(tvOS)
    @State private var selectedTab: LibraryTab = .home
    @FocusState private var focusedHome: LibraryTab?
    @FocusState private var focusedNavigationStyle: NavigationStyle?
    @State private var homeReturnTab: LibraryTab = .favorites
    @FocusState private var focusedFolderRow: String?
    @State private var connectionsNavigation: [Destination] = []
    private enum NavigationStyle: String, CaseIterable, Identifiable {
        case tabBar = "Tab Bar"
        case sidebar = "Sidebar"
        case noBar = "No Bar"

        var id: Self { self }
    }

    private enum HomeScreenStyle: String, CaseIterable, Identifiable {
        case old = "Old"
        case new = "New"

        var id: Self { self }
    }

    private enum FolderScrollAnchor { case heading }
    private enum SettingsDestination: Hashable {
        case developer, navigationStyle, homeScreen, listSort, oledDimming, subtitleSize, testPatterns, statusLight, repeatMode, feedback, licences
    }
    private enum SettingsHelp: Hashable {
        case iCloud, oledMode, filenameExpansion, scaleAllText

        var description: String {
            switch self {
            case .iCloud:
                "Sync connections, encrypted passwords, favorites, and playback history across your devices. Turning this off keeps your local data."
            case .oledMode:
                "Dim the screen after ten seconds of inactivity."
            case .filenameExpansion:
                "Expands the full filename immediately, instead of after a 1-second delay."
            case .scaleAllText:
                "Scales not just subtitles but positioned text overlays."
            }
        }
    }
    @ObservedObject private var subtitleAppearance = SubtitleAppearance.shared
    @State private var settingsPath: [SettingsDestination] = []
    #else
    @State private var selectedTab: LibraryTab = .favorites
    #endif
    @State private var speedTestEntry: BrowserEntry?
    @State private var fileToDelete: BrowserEntry?
    @AppStorage("displayAllFiles") private var displayAllFiles = false
    @AppStorage("showVideoThumbnails") private var showVideoThumbnails = false
    @AppStorage("showDebugInfo") private var showDebugInfo = false
    @AppStorage(PlaybackRepeatMode.preferenceKey) private var repeatMode = PlaybackRepeatMode.off
    @AppStorage(PlaybackStatusLightMode.preferenceKey) private var statusLightMode = PlaybackStatusLightMode.legacyDefault
    #if os(tvOS)
    @AppStorage(FolderSortOrder.key) private var folderSortOrder = FolderSortOrder.filenameAscending
    @AppStorage("expandFilenameImmediately") private var expandFilenameImmediately = false
    @AppStorage("oledMode") private var oledMode = false
    @AppStorage("useSidebarInsteadOfTabBar") private var legacyUseSidebar = true
    @AppStorage("tvNavigationStyle") private var savedNavigationStyle: NavigationStyle?
    @AppStorage("tvHomeScreenStyle") private var savedHomeScreenStyle = HomeScreenStyle.old
    @AppStorage(MetadataProbeService.throttleBackgroundTasksKey)
    private var throttleBackgroundTasks = MetadataProbeService.throttleBackgroundTasksDefault
    @AppStorage(OLEDDimming.key) private var oledDimming = OLEDDimming.defaultValue
    #endif
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif
    @Namespace private var listingFocus
    private var browser: Browser {
        switch selectedTab {
        #if os(tvOS)
        case .home: return filesBrowser
        #endif
        case .favorites: return favoriteBrowser
        case .watching: return watchingBrowser
        case .connections, .settings: return filesBrowser
        }
    }
    private func visibleEntries(_ entries: [BrowserEntry]) -> [BrowserEntry] {
        let entries = entries.filter { displayAllFiles || $0.directory || $0.playable }
        #if os(tvOS)
        return entries.sorted(by: folderSortOrder.precedes)
        #else
        return entries
        #endif
    }
    private func atFavoriteRoot(_ destination: Destination, browser: Browser) -> Bool {
        guard case .favoriteFiles(let favorite) = destination else { return false }
        return browser.share == favorite.share && browser.path == favorite.path
    }
    private func title(for destination: Destination, browser: Browser) -> String {
        if destination == .connections { return "Connections" }
        #if os(tvOS)
        if let listing = destination.listing {
            if !listing.path.isEmpty { return (listing.path as NSString).lastPathComponent }
            return listing.share.isEmpty ? browser.connectionTitle : listing.share
        }
        return browser.folderTitle
        #else
        if browser.isShareListing { return "Connections" }
        return browser.share.isEmpty ? browser.folderTitle : "\(browser.share)\(browser.path.isEmpty ? "" : " / \(browser.path)")"
        #endif
    }
    #if os(tvOS)
    private func folderBreadcrumb(for destination: Destination, browser: Browser) -> String? {
        let listing = destination.listing ?? browser.folderListing
        let current = listing.path.split(separator: "/")
        if destination.favorite == nil {
            var parents = ["Connections"]
            if !listing.share.isEmpty && browser.directShare.isEmpty {
                parents.append(browser.connectionTitle)
            }
            if !current.isEmpty {
                parents.append(listing.share.isEmpty ? browser.connectionTitle : listing.share)
                parents.append(contentsOf: current.dropLast().map(String.init))
            }
            return parents.joined(separator: " › ")
        }
        guard let favorite = destination.favorite, listing.share == favorite.share else { return nil }
        let root = favorite.path.split(separator: "/")
        guard current.starts(with: root) else { return nil }
        if current.count == root.count { return "Favorites" }
        let parents = current.dropFirst(root.count).dropLast().map(String.init)
        return (["Favorites", favorite.name] + parents).joined(separator: " › ")
    }

    #endif
    private func refreshWatchingHistory() {
        let updatedWatching = PlaybackPositions.shared.watching()
        let updatedRecentlyWatched = PlaybackPositions.shared.recentlyWatched()
        if watching != updatedWatching { watching = updatedWatching }
        if recentlyWatched != updatedRecentlyWatched { recentlyWatched = updatedRecentlyWatched }
    }

    private var browsingBusy: Bool { filesBrowser.busy || favoriteBrowser.busy || watchingBrowser.busy }
    private var isPlaying: Bool { filesBrowser.playing != nil || favoriteBrowser.playing != nil || watchingBrowser.playing != nil }
    #if os(tvOS)
    private var tvMetadataLoading: Bool {
        filesBrowser.loadingMetadata || favoriteBrowser.loadingMetadata || watchingBrowser.loadingMetadata
    }
    #endif
    var body: some View {
        libraryNavigation
        #if os(tvOS)
        .onAppear {
            MetadataProbeService.noteThumbnailNavigation()
            if savedNavigationStyle == nil { savedNavigationStyle = navigationStyle }
        }
        .onChange(of: selectedTab) { previousTab, tab in
            MetadataProbeService.noteThumbnailNavigation()
            if tab == .home, previousTab != .home { homeReturnTab = previousTab }
            resetToRoot(previousTab)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIFocusSystem.didUpdateNotification)) { _ in
            MetadataProbeService.noteThumbnailNavigation()
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            MetadataProbeService.noteThumbnailNavigation()
            guard !showingLibrarySearch else { return }
            let destination = selectedTab == .favorites ? favoriteNavigation.last : connectionsNavigation.last
            guard selectedTab == .favorites || selectedTab == .connections,
                  let listing = destination?.listing else { return }
            refreshFolder(browser, listing: listing)
        }
        .modifier(TopShelfLifecycle(busy: browsingBusy || isPlaying,
                                    loading: browsingBusy || tvMetadataLoading, playing: isPlaying))
        .onReceive(NotificationCenter.default.publisher(for: .topShelfOpenItem)) { notification in
            guard let url = notification.object as? URL else { return }
            guard url.scheme == "boramin", url.host == "watching",
                  let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "id" })?.value else { return }
            watching = PlaybackPositions.shared.watching()
            watchingPath.removeAll()
            selectedTab = .watching
            if let file = watching.first(where: { $0.id == id })?.file {
                watchingBrowser.openWatching(file)
            }
        }
        #endif
        .background(Color.browserBackground.ignoresSafeArea())
        .modifier(AppUpdateAlert(canPresent: scenePhase == .active && !isPlaying && !browsingBusy))
        .disabled(browser.busy)
        .task {
            #if os(tvOS)
            TopShelfPublisher.refresh()
            #endif
            cloud.activate()
            filesBrowser.runSmokeTestIfRequested()
            if filesBrowser.busy || filesBrowser.playing != nil { selectedTab = .connections }
            if CommandLine.arguments.contains("--icloud-sync-check") {
                await cloud.runPreferenceCheckIfRequested()
                await cloud.synchronize()
                UserDefaults.standard.set(cloud.diagnosticSummary(),forKey:"cloudDiagnosticSummary")
                print("BORAMIN_ICLOUD_CHECK \(cloud.status) pending=\(cloud.pendingCount)")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for:ICloudSync.dataChanged)) { _ in
            filesBrowser.reloadSelectedConnection()
            favoriteBrowser.reloadSelectedConnection()
        }
        .onReceive(ICloudSync.browserChanges) { _ in
            favorites.reload()
            refreshWatchingHistory()
            #if os(tvOS)
            TopShelfPublisher.refresh()
            #endif
            filesBrowser.refreshProgress()
            favoriteBrowser.refreshProgress()
        }
            .sheet(item: $speedTestEntry) { RemoteSpeedTestSheet(browser: browser, entry: $0) }
            .alert("Delete File?", isPresented: Binding(get: { fileToDelete != nil }, set: { if !$0 { fileToDelete = nil } }), presenting: fileToDelete) { entry in
                Button("Delete", role: .destructive) { browser.deleteFile(entry); fileToDelete = nil }
                Button("Cancel", role: .cancel) { fileToDelete = nil }
            } message: { entry in Text(entry.playable ? "Permanently delete \(entry.name) and its matching external subtitles from the server? Subtitles shared by another video are kept. This cannot be undone." : "Permanently delete \(entry.name) from the server? This cannot be undone.") }
            .browserPlaybackPresentation(browser, enabled: !showingLibrarySearch)
        #if os(tvOS)
            .fullScreenCover(isPresented: $showingLibrarySearch, onDismiss: librarySearch.cancel) {
                librarySearchScreen
                    .presentationBackground(Color.browserBackground)
            }
        #else
            .sheet(isPresented: $showingLibrarySearch, onDismiss: librarySearch.cancel) {
                librarySearchScreen
            }
        #endif
        #if os(tvOS)
        .preferredColorScheme(.dark)
        #endif
        .background(Color.browserBackground.ignoresSafeArea())
        #if os(tvOS)
        .modifier(TVOLEDMode(active: !isPlaying, tab: selectedTab,
                             favoriteDepth: selectedTab == .favorites ? favoriteNavigation.count : 0,
                             watchingSection: selectedTab == .watching ? watchingPath.last : nil))
        #endif
        .tvBackgroundActivityIndicator()
    }
    @ViewBuilder private var libraryNavigation: some View {
        #if os(tvOS)
        Group {
            if navigationStyle == .sidebar {
                libraryTabs.tabViewStyle(.sidebarAdaptable)
            } else if selectedTab == .home, homeScreenStyle == .old {
                oldHome.defaultFocus($focusedHome, navigationStyle == .noBar ? homeReturnTab : .favorites)
            } else if navigationStyle == .noBar {
                barlessLibrary
            } else {
                libraryTabs
            }
        }
        .onExitCommand(perform: tabBackAction)
        #else
        libraryTabs.environment(\.horizontalSizeClass, .compact)
        #endif
    }

    #if os(tvOS)
    private var navigationStyle: NavigationStyle {
        savedNavigationStyle ?? (legacyUseSidebar ? .sidebar : .tabBar)
    }

    private var homeScreenStyle: HomeScreenStyle {
        navigationStyle == .noBar ? .old : savedHomeScreenStyle
    }

    @ViewBuilder private var barlessLibrary: some View {
        switch selectedTab {
        case .home: home
        case .favorites: favoritesTab
        case .watching: watchingTab
        case .connections: connectionsTab
        case .settings: settingsTab
        }
    }

    private var tabBackAction: (() -> Void)? {
        guard selectedTab != .home, !isPlaying else { return nil }
        switch selectedTab {
        case .favorites:
            if !favoriteNavigation.isEmpty {
                return { popFolder(in: .favorites) }
            }
        case .connections where !connectionsNavigation.isEmpty:
            return { popFolder(in: .connections) }
        case .watching where !watchingPath.isEmpty:
            return { watchingPath.removeLast() }
        case .settings where !settingsPath.isEmpty:
            return { settingsPath.removeLast() }
        default:
            break
        }
        return {
            homeReturnTab = selectedTab
            selectedTab = .home
        }
    }
    #endif

    private var libraryTabs: some View {
        TabView(selection: $selectedTab) {
            #if os(tvOS)
            if navigationStyle == .sidebar || homeScreenStyle == .new {
                Tab("Home", systemImage: "house", value: .home) { home }
            }
            #endif
            Tab("Favorites", systemImage: "star", value: .favorites) { favoritesTab }
            Tab("Watching", systemImage: "play.rectangle", value: .watching) { watchingTab }
            Tab("Connections", systemImage: "network", value: .connections) { connectionsTab }
            Tab("Settings", systemImage: "gearshape", value: .settings) { settingsTab }
        }
    }

    private var favoritesTab: some View {
        NavigationStack(path: favoriteStackPath) {
            favoritesList
                #if os(tvOS)
                .modifier(TVBarlessHeader(enabled: navigationStyle == .noBar) { tvOSPageHeading("Favorites") })
                #endif
                #if os(iOS)
                .navigationTitle("Favorites")
                .navigationBarTitleDisplayMode(.large)
                #endif
                .navigationDestination(for: Destination.self) { destination in
                    if destination.favorite != nil {
                        files(browser: favoriteBrowser, destination: destination,
                              isActive: selectedTab == .favorites && favoriteNavigation.last == destination)
                            #if os(iOS)
                            .navigationTitle(title(for: destination, browser: favoriteBrowser))
                            .navigationBarTitleDisplayMode(.large)
                            .navigationBarBackButtonHidden(favoriteBrowser.connected)
                            #endif
                    } else if destination == .connections {
                        ConnectionsList(onSearch: { openSearch(.connection($0)) })
                            #if os(iOS)
                            .toolbar(.visible, for: .navigationBar)
                            .navigationBarTitleDisplayMode(.large)
                            #endif
                    }
                }
        }
        #if os(tvOS)
        .scrollEdgeEffectHidden(navigationStyle == .tabBar, for: .top)
        #else
        .environment(\.horizontalSizeClass, horizontalSizeClass)
        #endif
    }

    private var watchingTab: some View {
        #if os(tvOS)
        NavigationStack(path: $watchingPath) {
            watchingList
                .modifier(TVBarlessHeader(enabled: navigationStyle == .noBar) { tvOSPageHeading("Watching") })
                .toolbar(.hidden, for: .navigationBar)
                .navigationDestination(for: WatchingSection.self) { _ in
                    recentlyWatchedList
                        .toolbar(.hidden, for: .navigationBar)
                }
        }
        .scrollEdgeEffectHidden(navigationStyle == .tabBar, for: .top)
        #else
        NavigationStack {
            watchingScreen
                .toolbar(.hidden, for: .navigationBar)
        }
        .environment(\.horizontalSizeClass, horizontalSizeClass)
        #endif
    }

    private var connectionsTab: some View {
        #if os(tvOS)
        NavigationStack(path: folderStackPath(for: .connections)) {
            ConnectionsList(onOpen: { connection in
                guard !filesBrowser.busy, filesBrowser.playing == nil else { return }
                filesBrowser.openConnection(connection)
                connectionsNavigation.append(.folder(filesBrowser.folderListing, favorite: nil))
            }, onSearch: { openSearch(.connection($0)) })
                .modifier(TVBarlessHeader(enabled: navigationStyle == .noBar) { tvOSPageHeading("Connections") })
                .toolbar(.hidden, for: .navigationBar)
                .navigationDestination(for: Destination.self) { destination in
                    files(browser: filesBrowser, destination: destination,
                          isActive: selectedTab == .connections && connectionsNavigation.last == destination)
                }
        }
        .scrollEdgeEffectHidden(navigationStyle == .tabBar, for: .top)
        #else
        NavigationStack {
            files(browser: filesBrowser, destination: .files, isActive: selectedTab == .connections)
                .navigationTitle(filesBrowser.showingConnections ? "Connections" : title(for: .files, browser: filesBrowser))
                .navigationBarTitleDisplayMode(.large)
        }
        .environment(\.horizontalSizeClass, horizontalSizeClass)
        #endif
    }

    private var settingsTab: some View {
        #if os(tvOS)
        NavigationStack(path: $settingsPath) {
            settings
                .toolbar(.hidden, for: .navigationBar)
                .navigationDestination(for: SettingsDestination.self) { destination in
                    tvSettingsDestination(destination)
                }
        }
        .scrollEdgeEffectHidden(navigationStyle == .tabBar, for: .top)
        #else
        NavigationStack {
            settings
                .navigationTitle("Settings")
                .navigationBarTitleDisplayMode(.large)
        }
        .environment(\.horizontalSizeClass, horizontalSizeClass)
        #endif
    }

    #if os(tvOS)
    @ViewBuilder private func tvSettingsDestination(_ destination: SettingsDestination) -> some View {
        switch destination {
        case .developer: developerSettings
        case .navigationStyle: navigationStyleSettings
        case .homeScreen: homeScreenSettings
        case .listSort: listSortSettings
        case .oledDimming: oledDimmingSettings
        case .subtitleSize:
            settingsChoices(SubtitleAppearance.sizeSettingTitle) {
                SubtitleSizePicker(showsManualCheckmark: false)
            }
        case .testPatterns: testPatternSettings
        case .repeatMode:
            settingsChoices(PlaybackRepeatMode.title) {
                PlaybackRepeatPicker(selection: Binding(get: { repeatMode }, set: { mode in
                    repeatMode = mode
                    if settingsPath.last == .repeatMode { settingsPath.removeLast() }
                }))
            }
        case .statusLight:
            settingsChoices(PlaybackStatusLightMode.title) {
                ForEach(PlaybackStatusLightMode.allCases, id: \.self) { mode in
                    Button {
                        statusLightMode = mode
                        if settingsPath.last == .statusLight { settingsPath.removeLast() }
                    } label: {
                        HStack {
                            Text(mode.rawValue)
                            Spacer()
                            if statusLightMode == mode {
                                Image(systemName: "checkmark").accessibilityHidden(true)
                            }
                        }
                    }
                    .accessibilityAddTraits(statusLightMode == mode ? .isSelected : [])
                }
            }
        case .feedback:
            FeedbackView()
                .contentMargins(.leading, settingsFocusInset, for: .scrollContent)
                .font(listPrimaryFont ?? .body)
                .background(Color.browserBackground.ignoresSafeArea())
        case .licences: LicencesView()
        }
    }
    #endif

    #if os(tvOS)
    @ViewBuilder private var home: some View {
        switch homeScreenStyle {
        case .old: oldHome
        case .new: newHome
        }
    }

    private var oldHome: some View {
        HStack(spacing: 70 * homeScale) {
            homeLink("Favorites", symbol: "star", destination: .favorites)
            homeLink("Watching", symbol: "play.rectangle", destination: .watching)
            homeLink("Connections", symbol: "network", destination: .connections)
            homeLink("Settings", symbol: "gearshape", destination: .settings)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.browserBackground)
    }

    private var newHome: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 36) {
                homeShelf("Favorites", emptyMessage: "No Favorites", items: favorites.locations) { favorite in
                    Button {
                        selectedTab = .favorites
                        openTVFavorite(favorite)
                    } label: {
                        homeCard(favorite.name) {
                            homeCardPlaceholder {
                                Image(systemName: "folder")
                            }
                        }
                    }
                }
                homeShelf("Currently Watching", emptyMessage: "Nothing in Progress", items: watching) { video in
                    Button {
                        guard let file = video.file else { return }
                        watchingPath.removeAll()
                        selectedTab = .watching
                        watchingBrowser.openWatching(file)
                    } label: {
                        homeCard(video.file?.name ?? "Saved video · \(video.id.prefix(6))") {
                            if showVideoThumbnails, let file = video.file {
                                VideoThumbnail(file: file, modified: nil, duration: video.progress.duration,
                                               progress: video.progress, watched: false,
                                               canLoad: selectedTab == .home && scenePhase == .active
                                                   && !isPlaying && !browsingBusy && !showingLibrarySearch,
                                               displayWidth: homeCardWidth)
                            } else {
                                homeCardPlaceholder {
                                    PlaybackMediaIcon(symbol: "film", progress: video.progress)
                                }
                            }
                        }
                    }
                    .disabled(video.file == nil)
                }
            }
            .padding(.vertical, 24)
        }
        .background(Color.browserBackground.ignoresSafeArea())
    }

    private func homeShelf<Item: Identifiable, Card: View>(
        _ title: String, emptyMessage: String, items: [Item], @ViewBuilder card: @escaping (Item) -> Card
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 32)
            if items.isEmpty {
                Text(emptyMessage)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 32)
                    .padding(.vertical, 12)
            } else {
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 28) {
                        ForEach(items, content: card)
                    }
                    .padding(.horizontal, 32)
                    .padding(.vertical, 16)
                }
                .scrollIndicators(.hidden)
                .buttonStyle(.card)
                .focusSection()
            }
        }
    }

    private let homeCardWidth: CGFloat = 300

    private func homeCard<Artwork: View>(_ title: String, @ViewBuilder artwork: () -> Artwork) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            artwork()
            Text(title)
                .font(.callout)
                .lineLimit(2)
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
        }
        .frame(width: homeCardWidth, alignment: .leading)
    }

    private func homeCardPlaceholder<Icon: View>(@ViewBuilder icon: () -> Icon) -> some View {
        icon()
            .frame(width: homeCardWidth, height: homeCardWidth * 9 / 16)
            .background(.secondary.opacity(0.15), in: .rect(cornerRadius: 8))
    }

    private func openTVFavorite(_ favorite: FavoriteLocation) {
        favoriteBrowser.openFavorite(favorite) {
            favoriteNavigation.append(.folder(favoriteBrowser.folderListing, favorite: favorite))
        }
    }

    private let homeScale: CGFloat = 0.65
    private func homeLink(_ name: String, symbol: String, destination: LibraryTab) -> some View {
        Button { selectedTab = destination } label: {
            VStack(spacing: 24 * homeScale) {
                Image(systemName: symbol).font(.system(size: 76 * homeScale))
                Text(name).font(.system(size: UIFont.preferredFont(forTextStyle: .title2).pointSize * homeScale))
            }
            .frame(width: 270 * homeScale * 1.25, height: 240 * homeScale * 1.25)
            .padding(24 * homeScale * 1.25)
            .foregroundStyle(focusedHome == destination ? Color.black : Color.white)
            .background(focusedHome == destination ? Color(white: 0.95) : Color(white: 32.0 / 255),
                        in: RoundedRectangle(cornerRadius: 20 * homeScale))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .hoverEffectDisabled()
        .focused($focusedHome, equals: destination)
    }
    #endif

    private func files(browser: Browser, destination: Destination, isActive: Bool = true) -> some View {
        #if os(tvOS)
        let listing = destination.listing ?? browser.folderListing
        let path = listing.path
        let contents = listing.entries
        let shares = listing.shares
        let isShareListing = URL(string: browser.host)?.scheme == "smb" && listing.share.isEmpty
        #else
        let path = browser.path
        let contents = browser.entries
        let shares = browser.shares
        let isShareListing = browser.isShareListing
        #endif
        let entries = visibleEntries(contents)
        let completedKeys = Set(recentlyWatched.map(\.id))
        let firstFocusableEntry = entries.first { $0.directory || $0.playable }?.id
        return Group {
            if destination == .files && browser.showingConnections {
                ConnectionsList(onOpen: { filesBrowser.openConnection($0) },
                                onSearch: { openSearch(.connection($0)) })
                    #if os(tvOS)
                    .toolbar(.hidden, for: .navigationBar)
                    #endif
            } else if !browser.connected {
                ContentUnavailableView {
                    Label("Connection unavailable", systemImage: "externaldrive.connected.to.line.below")
                } description: {
                    Text(browser.connectionError ?? "Choose a saved connection or add one in Settings.")
                } actions: {
                    Button("Retry") { Task { await browser.automaticallyConnect(retry: true) } }
                    Button("Connections") {
                        #if os(tvOS)
                        if destination.favorite == nil { resetToRoot(.connections) }
                        else { favoriteNavigation.append(.connections) }
                        #else
                        if destination == .files { browser.showConnections() } else { favoriteNavigation.append(.connections) }
                        #endif
                    }
                    if let id = browser.connectionID, let saved = ConnectionPreferences.shared.connection(id: id) {
                        ConnectionEditButton(connection: saved)
                    }
                }
            }
            else {
                ScrollViewReader { scroll in
                    List {
                        #if os(tvOS)
                        if navigationStyle != .noBar {
                            folderHeading(for: destination, browser: browser)
                                .id(FolderScrollAnchor.heading)
                        }
                        Button("‹ Parent") { navigateBack(from: destination, browser: browser) }
                            .browserMediaRowButton()
                            .accessibilityLabel("Parent folder")
                        #endif
                        Group {
                        #if os(iOS)
                        Button(atFavoriteRoot(destination, browser: browser) ? "Back to Favorites" : (browser.path.isEmpty ? "Back" : "Parent folder"), systemImage: "chevron.left") { navigateBack(from: destination, browser: browser) }
                        #endif
                        if isShareListing {
                            ForEach(shares, id: \.self) { share in
                                Button {
                                    #if os(tvOS)
                                    browser.openShare(share) {
                                        connectionsNavigation.append(.folder(browser.folderListing, favorite: nil))
                                    }
                                    #else
                                    browser.openShare(share)
                                    #endif
                                } label: {
                                    #if os(tvOS)
                                    HStack(spacing: 24) {
                                        Image(systemName: "externaldrive.connected.to.line.below")
                                            .frame(width: 64)
                                        Text(share)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    #else
                                    Label(share, systemImage: "externaldrive.connected.to.line.below")
                                    #endif
                                }
                                    .browserDefaultFocus(share == shares.first, in: listingFocus)
                                    #if os(tvOS)
                                    .focused($focusedFolderRow, equals: share)
                                    #endif
                                    .contextMenu { folderMenu(browser.favoriteShare(share)) }
                            }
                            if shares.isEmpty { fileListMessage("No shares found. Reconnect with a share name.") }
                        } else {
                            ForEach(entries) { entry in
                                Button {
                                    if entry.directory { openDirectory(entry.path, from: destination, browser: browser) }
                                    else if entry.playable { browser.play(entry, orderedEntries: entries) }
                                } label: {
                                    let thumbnailFile = showVideoThumbnails && isActive ? browser.thumbnailFile(for: entry) : nil
                                    mediaRow(symbol: entry.directory ? "folder" : "film", name: entry.name, progress: entry.progress,
                                             watched: browser.isWatched(entry, completedKeys: completedKeys),
                                             thumbnailFile: thumbnailFile, thumbnailModified: entry.modified,
                                             thumbnailDuration: entry.duration) {
                                        if !entry.directory { Text(entry.playbackDetails) }
                                    }
                                }
                                    .browserMediaRowButton()
                                    .task(id: isActive ? browser.metadataTaskID(entry) : nil) {
                                        if isActive { await browser.loadMetadata(entry) }
                                    }
                                    .browserDefaultFocus(entry.id == (firstFocusableEntry ?? entries.first?.id), in: listingFocus)
                                    #if os(tvOS)
                                    .focused($focusedFolderRow, equals: entry.id)
                                    #endif
                                    .contextMenu {
                                        if entry.directory { folderMenu(browser.favoriteLocation(path: entry.path)) }
                                        else {
                                            if entry.size > 0 {
                                                Button("Speed test…", systemImage: "speedometer") { speedTestEntry = entry }
                                            }
                                            if entry.playable {
                                                let watched = browser.isWatched(entry, completedKeys: completedKeys)
                                                if !watched, entry.size > 0 {
                                                    Button("Mark as Watched", systemImage: "checkmark.circle") {
                                                        browser.markWatched(entry)
                                                    }
                                                }
                                                Button("Reset Playback", systemImage: "arrow.counterclockwise") {
                                                    browser.resetPlayback(entry)
                                                }
                                                .disabled(entry.progress == nil && !watched)
                                            }
                                            if browser.canDeleteFiles { Button("Delete File…", systemImage: "trash", role: .destructive) { fileToDelete = entry } }
                                        }
                                    }
                            }
                            if entries.isEmpty {
                                #if os(tvOS)
                                fileListMessage(contents.isEmpty ? "Empty folder" : "No playable media in this folder.")
                                #else
                                fileListMessage(browser.entries.isEmpty ? "This folder is empty." : "No playable media in this folder.")
                                #endif
                            }
                        }
                        }
                    }
                    .listStyle(.plain)
                    .font(listPrimaryFont)
                    .buttonBorderShape(.roundedRectangle)
                    .background(Color.browserBackground)
                    .browserFocusScope(listingFocus)
                    #if os(tvOS)
                    .modifier(TVBarlessHeader(enabled: navigationStyle == .noBar) {
                        folderHeading(for: destination, browser: browser)
                    })
                    .toolbar(.hidden, for: .navigationBar)
                    .onChange(of: focusedFolderRow) { _, row in
                        guard isActive, navigationStyle == .tabBar, let row else { return }
                        let firstRow = isShareListing ? shares.first : entries.first?.id
                        // The heading above the first focusable row must scroll back into view too.
                        if row == firstRow { scroll.scrollTo(FolderScrollAnchor.heading, anchor: .top) }
                    }
                    #endif
                    // A new directory gets a fresh list and its preferred initial focus.
                    .id([browser.host, browser.share, path, displayAllFiles ? "all" : "media"])
                    .browserExitCommand(destination == .files ? {
                        guard !browser.busy, browser.playing == nil else { return }
                        navigateBack(from: destination, browser: browser)
                    } : nil)
                }
            }
        }
        .background(Color.browserBackground.ignoresSafeArea())
        #if os(iOS)
        .task(id: isActive ? scenePhase : nil) {
            guard isActive, scenePhase == .active, !browser.showingConnections else { return }
            if browser.connected { browser.refreshConnection() }
            else { await browser.automaticallyConnect() }
        }
        #endif
    }

    private func fileListMessage(_ message: String) -> some View {
        Text(message)
            #if os(tvOS)
            .foregroundStyle(.secondary)
            // Keep the list in the focus chain so Remote Back still reaches it.
            .focusable()
            .focusEffectDisabled()
            .browserDefaultFocus(true, in: listingFocus)
            #endif
    }

    private var settings: some View {
        List {
            #if os(iOS)
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Sync via iCloud", isOn: Binding(get: { cloud.enabled }, set: { cloud.setEnabled($0) }))
                    if cloud.enabled {
                        Text(cloud.statusAndLastSync).foregroundStyle(.secondary)
                    }
                }
                if cloud.enabled {
                    Button("Sync now") { Task { await cloud.synchronize() } }.disabled(cloud.syncing)
                }
            } footer: {
                Text("Sync connections, encrypted passwords, favorites, and playback history across your devices. Turning this off keeps your local data.")
            }
            Section {
                Toggle("Display all files", isOn: $displayAllFiles)
                PlaybackRepeatPicker(selection: $repeatMode)
            }
            Section {
                SubtitleSizeSetting()
            }
            Section {
                ThumbnailSettings()
            }
            Section {
                Toggle("Show Debug Info", isOn: $showDebugInfo)
                PlaybackStatusLightPicker(selection: $statusLightMode)
                NavigationLink("Developer") {
                    List {
                        AVPlayerPreferenceToggle()
                            .toggleStyle(.switch)
                    }
                    .listStyle(.insetGrouped)
                    .navigationTitle("Developer")
                    .navigationBarTitleDisplayMode(.large)
                }
            }
            Section {
                NavigationLink("Send Feedback") { FeedbackView() }
                NavigationLink("Licences") { LicencesView() }
            } footer: {
                SettingsVersionFooter()
            }
            #else
            Section {
                settingsHelpToggle("Sync via iCloud", help: .iCloud, isOn: Binding(
                    get: { cloud.enabled }, set: { cloud.setEnabled($0) }
                ))
                if cloud.enabled {
                    Text(cloud.statusAndLastSync).font(.body).foregroundStyle(.secondary)
                    Button("Sync now") { Task { await cloud.synchronize() } }.disabled(cloud.syncing)
                }
            }
            #if os(tvOS)
            Divider().accessibilityHidden(true)
            Section {
                Text("tvOS-Specific")
                    .font(.headline)
                    .foregroundStyle(.gray)
                    .accessibilityAddTraits(.isHeader)
                settingsHelpToggle("OLED Mode", help: .oledMode, isOn: $oledMode)
                if oledMode {
                    settingsChoiceRow("OLED Dimming",
                                      value: oledDimming.remainingBrightness.formatted(.percent),
                                      destination: .oledDimming)
                }
                settingsHelpToggle("Expand filename immediately in list views", help: .filenameExpansion,
                                   isOn: $expandFilenameImmediately)
                settingsChoiceRow("List View Sort", value: folderSortOrder.rawValue, destination: .listSort)
            }
            #endif
            Divider().accessibilityHidden(true)
            Section {
                Toggle("Display all files", isOn: $displayAllFiles)
                settingsChoiceRow(PlaybackRepeatMode.title, value: repeatMode.rawValue, destination: .repeatMode)
            }
            Divider().accessibilityHidden(true)
            Section {
                #if os(tvOS)
                settingsChoiceRow(SubtitleAppearance.sizeSettingTitle,
                                  value: "\(subtitleAppearance.scaling.percent)%",
                                  destination: .subtitleSize)
                settingsHelpToggle("Scale All Text", help: .scaleAllText, isOn: Binding(
                    get: { subtitleAppearance.scaling.scaleAllText }, set: { subtitleAppearance.setScaleAllText($0) }
                ))
                #else
                SubtitleSizeSetting()
                #endif
            }
            #if os(tvOS)
            Divider().accessibilityHidden(true)
            Section {
                ThumbnailSettings()
            }
            #endif
            Divider().accessibilityHidden(true)
            Section {
                Toggle("Show Debug Info", isOn: $showDebugInfo)
                    .toggleStyle(.switch)
                settingsChoiceRow(PlaybackStatusLightMode.title, value: statusLightMode.rawValue, destination: .statusLight)
                #if os(tvOS)
                NavigationLink("Developer", value: SettingsDestination.developer)
                #endif
            }
            Divider().accessibilityHidden(true)
            Section {
                NavigationLink("Send Feedback", value: SettingsDestination.feedback)
                NavigationLink("Licences", value: SettingsDestination.licences)
            } footer: {
                SettingsVersionFooter()
            }
            #endif
        }
        .font(listPrimaryFont ?? .body)
        #if os(iOS)
        .listStyle(.insetGrouped)
        .toggleStyle(.switch)
        #else
        .listStyle(.plain)
        #endif
        .background(Color.browserBackground.ignoresSafeArea())
    }
    #if os(tvOS)
    // Focused rows can extend beyond their resting bounds.
    private var settingsFocusInset: CGFloat { 24 }

    @ViewBuilder private func settingsHelpToggle(_ title: String, help: SettingsHelp, isOn: Binding<Bool>) -> some View {
        Toggle(title, isOn: isOn)
            .toggleStyle(.switch)
            .accessibilityHint(help.description)
        Text(help.description)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
    }

    private func settingsChoiceRow(_ title: String, value: String, destination: SettingsDestination) -> some View {
        NavigationLink(value: destination) {
            LabeledContent(title, value: value)
        }
    }

    private func settingsChoices<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        List {
            tvOSPageHeading(title)
            content()
                .pickerStyle(.inline)
                .labelsHidden()
        }
        .listStyle(.plain)
        .contentMargins(.leading, settingsFocusInset, for: .scrollContent)
        .font(listPrimaryFont ?? .body)
        .background(Color.browserBackground.ignoresSafeArea())
    }

    private func tvOSPageHeading(_ title: String) -> some View {
        Text(title)
            .font(.title3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }

    private func folderHeading(for destination: Destination, browser: Browser) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let breadcrumb = folderBreadcrumb(for: destination, browser: browser) {
                Text(breadcrumb)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Text(title(for: destination, browser: browser))
                .font(.title3)
                .accessibilityAddTraits(.isHeader)
        }
        .lineLimit(navigationStyle == .sidebar ? 1 : nil)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var navigationStyleSettings: some View {
        settingsChoices("Navigation Style") {
            ForEach(NavigationStyle.allCases) { style in
                Button {
                    savedNavigationStyle = style
                } label: {
                    HStack {
                        Text(style.rawValue)
                        Spacer()
                        if navigationStyle == style {
                            Image(systemName: "checkmark").accessibilityHidden(true)
                        }
                    }
                }
                .accessibilityAddTraits(navigationStyle == style ? .isSelected : [])
                .focused($focusedNavigationStyle, equals: style)
            }
        }
        .defaultFocus($focusedNavigationStyle, navigationStyle)
    }

    private var listSortSettings: some View {
        settingsChoices("List View Sort") {
            Picker("List View Sort", selection: $folderSortOrder) {
                ForEach(FolderSortOrder.allCases, id: \.self) { order in
                    Text(order.rawValue).tag(order)
                }
            }
        }
    }

    private var oledDimmingSettings: some View {
        settingsChoices("OLED Dimming") {
            Picker("OLED Dimming", selection: $oledDimming) {
                ForEach(OLEDDimming.allCases, id: \.self) { level in
                    Text(level.remainingBrightness.formatted(.percent)).tag(level)
                }
            }
        }
    }

    private var homeScreenSettings: some View {
        settingsChoices("Home Screen") {
            Picker("Home Screen", selection: $savedHomeScreenStyle) {
                ForEach(HomeScreenStyle.allCases) { style in
                    Text(style.rawValue).tag(style)
                }
            }
        }
    }

    private var developerSettings: some View {
        List {
            tvOSPageHeading("Developer")
            AVPlayerPreferenceToggle()
                .toggleStyle(.switch)
            settingsChoiceRow("Navigation Style", value: navigationStyle.rawValue, destination: .navigationStyle)
            settingsChoiceRow("Home Screen", value: homeScreenStyle.rawValue, destination: .homeScreen)
                .disabled(navigationStyle == .noBar)
            Toggle("Throttle Background Tasks", isOn: $throttleBackgroundTasks)
                .toggleStyle(.switch)
            NavigationLink("Test Patterns", value: SettingsDestination.testPatterns)
        }
        .listStyle(.plain)
        .font(listPrimaryFont ?? .body)
        .background(Color.browserBackground.ignoresSafeArea())
    }

    private var testPatternSettings: some View {
        TestPatternList()
            .listStyle(.plain)
            .contentMargins(.leading, settingsFocusInset, for: .scrollContent)
            .font(listPrimaryFont ?? .body)
            .background(Color.browserBackground.ignoresSafeArea())
    }
    #endif
    private var favoritesList: some View {
        Group {
            if favorites.locations.isEmpty {
                ContentUnavailableView("No Favorites", systemImage: "star", description:
                    Text("In Connections, press and hold a folder or share and choose Favorite."))
            } else {
                List(favorites.locations) { favorite in
                    Button {
                        #if os(tvOS)
                        openTVFavorite(favorite)
                        #else
                        favoriteBrowser.openFavorite(favorite) {
                            favoriteNavigation.append(.favoriteFiles(favorite))
                        }
                        #endif
                    } label: {
                        HStack(spacing: 24) {
                            Image(systemName: "folder")
                            VStack(alignment: .leading, spacing: 6) {
                                Text(favorite.name)
                                Text(favorite.currentLocation).font(listSecondaryFont).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .contextMenu {
                        Button("Search…", systemImage: "magnifyingglass") { openSearch(.folder(favorite)) }
                        Button("Remove favorite", systemImage: "star.slash", role: .destructive) {
                            favorites.remove(favorite)
                        }
                    }
                }
                .listStyle(.plain)
                .font(listPrimaryFont)
                .buttonBorderShape(.roundedRectangle)
            }
        }
        .background(Color.browserBackground.ignoresSafeArea())
    }
    #if os(iOS)
    private var watchingScreen: some View {
        VStack(spacing: 0) {
            WatchingSectionPicker(selection: $watchingSection)
                .padding(.horizontal)
                .padding(.vertical, 8)
            Group {
                switch watchingSection {
                case .current: watchingList
                case .recent: recentlyWatchedList
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
    #endif
    private var recentlyWatchedList: some View {
        Group {
            #if os(tvOS)
            List {
                if navigationStyle != .noBar { tvOSPageHeading("Recently Viewed") }
                if recentlyWatched.isEmpty {
                    Text("No Completed Videos")
                        .foregroundStyle(.secondary)
                }
                ForEach(recentlyWatched, content: recentlyWatchedRow)
            }
            .listStyle(.plain)
            .font(listPrimaryFont)
            .buttonBorderShape(.roundedRectangle)
            .modifier(TVBarlessHeader(enabled: navigationStyle == .noBar) { tvOSPageHeading("Recently Viewed") })
            #else
            if recentlyWatched.isEmpty {
                ContentUnavailableView("No Completed Videos", systemImage: "clock")
            } else {
                List(recentlyWatched, rowContent: recentlyWatchedRow)
                    .listStyle(.plain)
                    .font(listPrimaryFont)
                    .buttonBorderShape(.roundedRectangle)
            }
            #endif
        }
        .background(Color.browserBackground.ignoresSafeArea())
        .onAppear { recentlyWatched = PlaybackPositions.shared.recentlyWatched() }
    }

    private func recentlyWatchedRow(_ video: RecentlyWatchedVideo) -> some View {
        Button {
            watchingBrowser.openWatching(video.file)
        } label: {
            mediaRow(symbol: "film", name: video.file.name, watched: true, location: video.file.currentFolderLocation,
                     thumbnailFile: selectedTab == .watching ? video.file : nil, thumbnailDuration: video.duration) {
                WatchingPlaybackDetails(file: video.file, duration: video.duration ?? 0, browser: watchingBrowser)
            }
        }
        .browserMediaRowButton()
        .contextMenu {
            Button("Reset Playback", systemImage: "arrow.counterclockwise") {
                PlaybackPositions.shared.clear(video.id)
                recentlyWatched = PlaybackPositions.shared.recentlyWatched()
            }
        }
    }

    private var watchingList: some View {
        Group {
            #if os(tvOS)
            List {
                if watching.isEmpty {
                    Text("Nothing in Progress")
                        .foregroundStyle(.secondary)
                }
                ForEach(watching, content: watchingRow)
                NavigationLink("Recently Viewed", value: WatchingSection.recent)
            }
            .listStyle(.plain)
            .font(listPrimaryFont)
            .buttonBorderShape(.roundedRectangle)
            #else
            if watching.isEmpty {
                ContentUnavailableView("Nothing in Progress", systemImage: "play.rectangle",
                    description: Text("Videos with a saved playback position appear here."))
            } else {
                List(watching, rowContent: watchingRow)
                    .listStyle(.plain)
                    .font(listPrimaryFont)
                    .buttonBorderShape(.roundedRectangle)
            }
            #endif
        }
        .background(Color.browserBackground.ignoresSafeArea())
        .alert("Delete File?", isPresented: Binding(get: { watchingFileToDelete != nil }, set: { if !$0 { watchingFileToDelete = nil } }), presenting: watchingFileToDelete) { file in
            Button("Delete", role: .destructive) {
                watchingBrowser.deleteWatchingFile(file) { watching = PlaybackPositions.shared.watching() }
                watchingFileToDelete = nil
            }
            Button("Cancel", role: .cancel) { watchingFileToDelete = nil }
        } message: { file in Text("Permanently delete \(file.name) and its matching external subtitles from the server? Subtitles shared by another video are kept. This cannot be undone.") }
        .onAppear { watching = PlaybackPositions.shared.watching() }
        .task {
            for location in favorites.locations {
                guard !Task.isCancelled, watching.contains(where: { $0.file == nil }) else { return }
                await watchingBrowser.recoverWatchingMetadata(at: location)
                watching = PlaybackPositions.shared.watching()
            }
        }
    }
    private func watchingRow(_ video: WatchingVideo) -> some View {
        Button {
            if let file = video.file { watchingBrowser.openWatching(file) }
        } label: {
            mediaRow(symbol: "film",
                     name: video.file?.name ?? "Saved video · \(video.id.prefix(6))",
                     progress: video.progress,
                     location: video.file?.currentFolderLocation ?? "Open this video's folder in Connections to recover its name and location.",
                     thumbnailFile: selectedTab == .watching ? video.file : nil, thumbnailDuration: video.progress.duration) {
                if let file = video.file {
                    WatchingPlaybackDetails(file: file, duration: video.progress.duration, browser: watchingBrowser)
                }
            }
        }
        .browserMediaRowButton()
        .disabled(video.file == nil)
        .contextMenu {
            Button("Reset playback", systemImage: "arrow.counterclockwise") {
                PlaybackPositions.shared.clear(video.id)
                watching = PlaybackPositions.shared.watching()
            }
            if let file = video.file {
                Button("Mark as Watched", systemImage: "checkmark.circle") {
                    PlaybackPositions.shared.markWatched(file)
                }
                if watchingBrowser.canDelete(file) {
                    Button("Delete File…", systemImage: "trash", role: .destructive) { watchingFileToDelete = file }
                        .disabled(watchingBrowser.busy)
                }
            }
        }
    }

    private var stacksFileDetails: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone && verticalSizeClass != .compact
        #else
        false
        #endif
    }
    private func mediaRow<Details: View>(symbol: String, name: String, progress: PlaybackProgress? = nil,
                                         watched: Bool = false, location: String? = nil,
                                         thumbnailFile: PlaybackFile? = nil, thumbnailModified: Double? = nil,
                                         thumbnailDuration: Double? = nil,
                                         @ViewBuilder details: () -> Details) -> some View {
        #if os(tvOS)
        let thumbnailSpacing: CGFloat = 24
        #else
        let thumbnailSpacing: CGFloat = 12
        #endif
        return HStack(spacing: showVideoThumbnails ? thumbnailSpacing : nil) {
            if showVideoThumbnails {
                Group {
                    if let thumbnailFile {
                        VideoThumbnail(file: thumbnailFile, modified: thumbnailModified, duration: thumbnailDuration,
                                         progress: progress, watched: watched,
                                         canLoad: scenePhase == .active && !isPlaying && !browsingBusy && !showingLibrarySearch)
                    } else {
                        PlaybackMediaIcon(symbol: symbol, progress: progress, watched: watched)
                    }
                }
                .frame(width: VideoThumbnail.width)
            } else {
                PlaybackMediaIcon(symbol: symbol, progress: progress, watched: watched)
            }
            VStack(alignment: .leading, spacing: 6) {
                MediaFilename(name: name)
                if let location {
                    Text(location).font(listSecondaryFont).foregroundStyle(.secondary)
                }
                if stacksFileDetails {
                    details().font(listSecondaryFont).foregroundStyle(.secondary)
                }
            }
            if stacksFileDetails {
                Spacer(minLength: 0)
            } else {
                Spacer()
                details().font(fileDetailsFont).foregroundStyle(.secondary)
            }
        }
        #if os(tvOS)
        .fixedSize(horizontal: false, vertical: true)
        // Keep the text and its highlight in the same layout transaction.
        .transaction { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
        #endif
    }
    private var librarySearchScreen: some View {
        NavigationStack {
            LibrarySearchView(search: librarySearch, completedKeys: Set(recentlyWatched.map(\.id)),
                              openFile: { watchingBrowser.openWatching($0) },
                              openFolder: { folder in
                                  guard !filesBrowser.busy, filesBrowser.playing == nil else { return }
                                  showingLibrarySearch = false
                                  selectedTab = .connections
                                  filesBrowser.openFolder(folder) {
                                      #if os(tvOS)
                                      openConnectionFolderFromSearch()
                                      #endif
                                  }
                              })
                #if os(iOS)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { showingLibrarySearch = false }
                    }
                }
                #endif
        }
        .disabled(watchingBrowser.busy)
        .interactiveDismissDisabled(watchingBrowser.busy)
        .browserPlaybackPresentation(watchingBrowser)
    }

    private func openSearch(_ scope: LibrarySearchScope) {
        librarySearch.open(scope)
        showingLibrarySearch = true
    }
    @ViewBuilder private func folderMenu(_ location: FavoriteLocation?) -> some View {
        if let location {
            Button("Search…", systemImage: "magnifyingglass") { openSearch(.folder(location)) }
            Button("Favorite", systemImage: "star") { favorites.add(location) }
                .disabled(favorites.contains(location))
        }
    }
    #if os(tvOS)
    private func resetToRoot(_ tab: LibraryTab) {
        switch tab {
        case .favorites:
            favoriteNavigation.removeAll()
            favoriteBrowser.disconnect()
        case .connections:
            guard !filesBrowser.showingConnections, filesBrowser.playing == nil else { return }
            if filesBrowser.busy { filesBrowser.cancel() }
            connectionsNavigation.removeAll()
            filesBrowser.showConnections()
        default:
            break
        }
    }

    private func folderStackPath(for tab: LibraryTab) -> Binding<[Destination]> {
        let navigation = tab == .favorites ? $favoriteNavigation : $connectionsNavigation
        let browser = tab == .favorites ? favoriteBrowser : filesBrowser
        return Binding(get: { navigation.wrappedValue }, set: { path in
            guard path != navigation.wrappedValue, !browser.busy, browser.playing == nil else { return }
            if path.isEmpty {
                resetToRoot(tab)
            } else {
                navigation.wrappedValue = path
                if let listing = path.last?.listing {
                    browser.useFolderListing(listing)
                    refreshFolder(browser, listing: listing)
                }
            }
        })
    }

    private func refreshFolder(_ browser: Browser, listing: Browser.FolderListing) {
        guard browser.folderListing === listing, !browser.busy, browser.playing == nil else { return }
        if browser.connected {
            browser.refreshConnection()
        } else {
            Task { @MainActor in
                guard browser.folderListing === listing else { return }
                await browser.automaticallyConnect()
            }
        }
    }

    private func popFolder(in tab: LibraryTab) {
        let navigation = folderStackPath(for: tab)
        navigation.wrappedValue = Array(navigation.wrappedValue.dropLast())
    }

    private func openConnectionFolderFromSearch() {
        let folder = filesBrowser.folderListing
        let components = folder.path.split(separator: "/")
        var destinations: [Destination] = []
        if !folder.share.isEmpty, filesBrowser.directShare.isEmpty {
            destinations.append(.folder(Browser.FolderListing(), favorite: nil))
        }
        for depth in components.indices {
            let path = components.prefix(depth).joined(separator: "/")
            destinations.append(.folder(Browser.FolderListing(share: folder.share, path: path), favorite: nil))
        }
        connectionsNavigation = destinations + [.folder(folder, favorite: nil)]
    }
    #endif

    private var favoriteStackPath: Binding<[Destination]> {
        #if os(tvOS)
        folderStackPath(for: .favorites)
        #else
        $favoriteNavigation
        #endif
    }
    private func openDirectory(_ path: String, from destination: Destination, browser: Browser) {
        #if os(tvOS)
        if destination.listing != nil {
            browser.openDirectory(path) {
                let child = Destination.folder(browser.folderListing, favorite: destination.favorite)
                if destination.favorite != nil { favoriteNavigation.append(child) }
                else { connectionsNavigation.append(child) }
            }
            return
        }
        #endif
        browser.openDirectory(path)
    }
    private func navigateBack(from destination: Destination, browser: Browser) {
        guard !browser.busy, browser.playing == nil else { return }
        #if os(tvOS)
        if destination.listing != nil {
            popFolder(in: destination.favorite == nil ? .connections : .favorites)
            return
        }
        #endif
        if atFavoriteRoot(destination, browser: browser) {
            if favoriteNavigation.last == destination { favoriteNavigation.removeLast() }
        } else if destination == .files && !browser.showingConnections && browser.path.isEmpty && browser.share.isEmpty {
            browser.showConnections()
        } else if destination == .files && !browser.showingConnections && browser.path.isEmpty && !browser.directShare.isEmpty {
            browser.showConnections()
        } else if !browser.path.isEmpty || (!browser.share.isEmpty && browser.directShare.isEmpty) {
            browser.back()
        } else if favoriteNavigation.last == destination {
            favoriteNavigation.removeLast()
        }
    }
}

private struct MediaFilename: View {
    let name: String
    @Environment(\.isFocused) private var isFocused
    #if os(tvOS)
    @AppStorage("expandFilenameImmediately") private var expandImmediately = false
    @State private var delayedExpansion = false
    private struct ExpansionRequest: Hashable {
        let name: String
        let focused: Bool
        let immediate: Bool
    }
    #endif

    var body: some View {
        Text(name)
            #if os(tvOS)
            .lineLimit(isFocused && (expandImmediately || delayedExpansion) ? nil : 1)
            .onChange(of: isFocused) { _, _ in delayedExpansion = false }
            .task(id: ExpansionRequest(name: name, focused: isFocused, immediate: expandImmediately)) {
                delayedExpansion = false
                guard isFocused, !expandImmediately else { return }
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
                guard !Task.isCancelled else { return }
                delayedExpansion = true
            }
            #else
            .lineLimit(nil)
            #endif
            .truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: true)
            #if os(tvOS)
            // Focus changes the line count; do not interpolate the text layout
            // through the native button's focus animation.
            .transaction { transaction in
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
            #endif
    }
}

#if os(tvOS)
private struct MediaRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(MediaRowFocusHighlight())
    }
}

private struct MediaRowFocusHighlight: ViewModifier {
    @Environment(\.isFocused) private var isFocused

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
            .foregroundStyle(isFocused ? Color.black : Color.primary)
            .background {
                RoundedRectangle(cornerRadius: 24)
                    .fill(isFocused ? Color.white : Color.clear)
            }
            .transaction(value: isFocused) { transaction in
                // Change the label and its highlight together when focus moves.
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
    }
}
#endif

private extension View {
    func browserPlaybackPresentation(_ browser: Browser, enabled: Bool = true) -> some View {
        self
            .overlay {
                if enabled, browser.busy {
                    VStack(spacing: 24) {
                        #if !os(tvOS)
                        ProgressView()
                        #endif
                        Text(browser.status).multilineTextAlignment(.center)
                        if browser.status.hasPrefix("Opening stream") || browser.status.hasPrefix("Preparing") {
                            Button("Cancel") { browser.cancel() }
                        }
                    }.padding(50).background(Color.browserPanelBackground, in: RoundedRectangle(cornerRadius: 24))
                }
            }
            .alert("Unable to continue", isPresented: Binding(get: { enabled && browser.error != nil }, set: { if !$0 { browser.error = nil } })) {
                Button("OK") { browser.error = nil }
            } message: { Text(browser.error ?? "") }
            .fullScreenCover(item: Binding(get: { enabled ? browser.playing : nil }, set: { browser.playing = $0 }), onDismiss: { browser.playbackEnded() }) { media in
                NativePlayer(media: media) { message in
                    browser.playing = nil
                    // Present the error after the system player dismisses.
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(500)); browser.error = message
                    }
                }.ignoresSafeArea()
                    .preferredColorScheme(.dark)
            }
    }

    @ViewBuilder func browserMediaRowButton() -> some View {
        #if os(tvOS)
        buttonStyle(MediaRowButtonStyle())
            .focusEffectDisabled()
        #else
        self
        #endif
    }
    @ViewBuilder func browserDefaultFocus(_ preferred: Bool, in namespace: Namespace.ID) -> some View {
        #if os(tvOS)
        prefersDefaultFocus(preferred, in: namespace)
        #else
        self
        #endif
    }
    @ViewBuilder func browserFocusScope(_ namespace: Namespace.ID) -> some View {
        #if os(tvOS)
        focusScope(namespace)
        #else
        self
        #endif
    }
    @ViewBuilder func browserExitCommand(_ action: (() -> Void)?) -> some View {
        #if os(tvOS)
        onExitCommand(perform: action)
        #else
        self
        #endif
    }
}

#endif

#if os(tvOS)
private struct TVBarlessHeader<Header: View>: ViewModifier {
    let enabled: Bool
    @ViewBuilder let header: () -> Header
    private let focusClearance: CGFloat = 16

    func body(content: Content) -> some View {
        if enabled {
            VStack(spacing: 0) {
                header()
                    .padding(.horizontal, 24)
                    .padding(.vertical, 8)
                    .background(Color.browserBackground)
                    .zIndex(1)
                content
                    .scrollClipDisabled()
                    .scrollEdgeEffectHidden(true, for: .top)
                    // Make room outside the scroll viewport for the focused row.
                    .padding(.top, focusClearance)
            }
        } else {
            content
        }
    }
}

/// SwiftUI scene lifecycle owns foreground artwork work, including multi-scene app lifecycles.
private struct TopShelfLifecycle: ViewModifier {
    let busy: Bool
    let loading: Bool
    let playing: Bool
    @Environment(\.scenePhase) private var phase
    func body(content: Content) -> some View {
        content
            .onChange(of: phase, initial: true) { _, phase in
                TopShelfPublisher.setForeground(phase == .active)
            }
            .onChange(of: busy, initial: true) { _, busy in
                TopShelfPublisher.setBrowsingBusy(busy)
            }
            .onChange(of: loading, initial: true) { _, loading in
                TVBackgroundActivity.shared.loading = loading
            }
            .onChange(of: playing, initial: true) { _, playing in
                TVBackgroundActivity.shared.playing = playing
            }
    }
}
#endif

#if os(tvOS)
private struct TVActivityOverlay: ViewModifier {
    @ObservedObject private var activity = TVBackgroundActivity.shared
    @ObservedObject private var cloud = ICloudSync.shared
    func body(content: Content) -> some View {
        content.overlay(alignment: .topTrailing) {
            if !activity.playing && (activity.loading || activity.artwork || cloud.syncing) {
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(.white)
                    .padding(.top, 24)
                    .padding(.trailing, 40)
                    .allowsHitTesting(false)
                    .accessibilityLabel("Background activity")
            }
        }
    }
}
#endif

extension View {
    @ViewBuilder func tvBackgroundActivityIndicator() -> some View {
        #if os(tvOS)
        modifier(TVActivityOverlay())
        #else
        self
        #endif
    }
}

#if os(tvOS)
enum OLEDDimming: Int, CaseIterable {
    case low = 25
    case medium = 50
    case high = 75

    static let key = "oledDimming"
    static let defaultValue = Self.medium
    var remainingBrightness: Double { Double(rawValue) / 100 }
    var opacity: Double { 1 - remainingBrightness }
}

private struct TVOLEDMode: ViewModifier {
    let active: Bool
    let tab: BrowserScreen.LibraryTab
    let favoriteDepth: Int
    let watchingSection: WatchingSection?
    @AppStorage("oledMode") private var enabled = false
    @AppStorage(OLEDDimming.key) private var dimming = OLEDDimming.defaultValue
    @Environment(\.scenePhase) private var phase
    @State private var dimmed = false
    @State private var generation = 0

    private func wake() {
        guard enabled, active, phase == .active else { return }
        dimmed = false
        generation += 1
    }
    func body(content: Content) -> some View {
        content
            .overlay {
                Color.black
                    .opacity(enabled && active && dimmed ? dimming.opacity : 0)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .task(id: enabled && active && phase == .active ? generation : nil) {
                dimmed = false
                guard enabled, active, phase == .active else { return }
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.3)) { dimmed = true }
            }
            .onChange(of: tab) { _, _ in wake() }
            .onChange(of: favoriteDepth) { _, _ in wake() }
            .onChange(of: watchingSection) { _, _ in wake() }
            .onReceive(NotificationCenter.default.publisher(for: UIFocusSystem.didUpdateNotification)) { _ in wake() }
            .onReceive(NotificationCenter.default.publisher(for: UIFocusSystem.movementDidFailNotification)) { _ in wake() }
            .simultaneousGesture(TapGesture().onEnded { wake() })
    }
}
#endif

// Browsing follows the iOS appearance; tvOS retains its black presentation.
extension Color {
    static var browserBackground: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #else
        .black
        #endif
    }
    static var browserPanelBackground: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemBackground)
        #else
        .black
        #endif
    }
}


struct RemoteSpeedTestSheet: View {
    let browser: Browser
    let entry: BrowserEntry
    @Environment(\.dismiss) private var dismiss
    @State private var bytes: Int64 = 0
    @State private var fraction = 0.0
    @State private var deadline: ContinuousClock.Instant?
    @State private var sample: RemoteSpeedTest.Sample?
    @State private var failure: String?

    var body: some View {
        VStack(spacing: 20) {
            Text("Speed Test").font(.headline)
            Text(entry.name).lineLimit(2)
            if let sample {
                Text("\(sample.megabytesPerSecond, format: .number.precision(.fractionLength(2))) MB/s")
                    .font(.title)
                Text("\(sample.megabytesPerSecond * 8, format: .number.precision(.fractionLength(2))) Mbps")
                Text("\(sample.bytes.formatted()) bytes in \(sample.seconds, format: .number.precision(.fractionLength(3))) s")
            } else if let failure {
                Text("Speed test failed").font(.headline)
                Text(failure)
            } else if let deadline {
                ProgressView(value: fraction) {
                    Text("\(bytes.formatted()) bytes read")
                }
                TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                    let remaining = ContinuousClock().now.duration(to: deadline)
                    let parts = remaining.components
                    let seconds = max(0, parts.seconds + (parts.attoseconds > 0 ? 1 : 0))
                    Text("\(seconds) s remaining").monospacedDigit()
                }
            } else {
                ProgressView("Connecting…")
            }
            Button(sample == nil && failure == nil ? "Cancel" : "Done") { dismiss() }
        }
        .multilineTextAlignment(.center)
        .padding(30)
        #if os(macOS)
        .frame(minWidth: 400)
        #endif
        .task {
            do {
                sample = try await browser.speedTest(entry) { count, progress, end in
                    bytes = count
                    fraction = progress
                    deadline = end
                }
            } catch {
                if !Task.isCancelled { failure = RemoteErrorMessage.message(for: error) }
            }
        }
    }
}
