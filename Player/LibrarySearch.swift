import SwiftUI

enum LibrarySearchScope {
    case connection(SavedConnection)
    case folder(FavoriteLocation)

    var title: String {
        switch self {
        case .connection(let connection): connection.title
        case .folder(let folder): folder.name
        }
    }
}

struct LibrarySearchResult: Identifiable {
    let connection: SavedConnection
    let server: URL
    let share: String
    let entry: BrowserEntry

    var id: [String] { [connection.id, share, entry.path] }

    var parentPath: String {
        let folder = (entry.path as NSString).deletingLastPathComponent
        return [connection.title, share, folder].filter { !$0.isEmpty }.joined(separator: " › ")
    }

    var file: PlaybackFile? {
        guard !entry.directory else { return nil }
        return PlaybackFile(server: server, share: share, path: entry.path, size: entry.size,
                            username: connection.username, domain: connection.domain, connectionID: connection.id)
    }

    var folder: FavoriteLocation? {
        guard entry.directory else { return nil }
        return FavoriteLocation(server: server, share: share, path: entry.path, connectionID: connection.id)
    }
}

@MainActor final class LibrarySearch: ObservableObject {
    @Published var query = ""
    @Published private(set) var results: [LibrarySearchResult] = []
    @Published private(set) var status: String?
    @Published private(set) var skipped = 0
    @Published private(set) var isSearching = false
    @Published private(set) var scope: LibrarySearchScope?
    private(set) var submittedTerm = ""
    private var task: Task<Void, Never>?

    var searchTerm: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    func open(_ scope: LibrarySearchScope) {
        clear()
        query = ""
        self.scope = scope
    }

    func searchAllConnections() {
        scope = nil
        if searchTerm.isEmpty { clear() }
        else { start() }
    }

    func start() {
        let term = searchTerm
        guard !term.isEmpty else { return }
        cancel()
        submittedTerm = term
        results = []
        skipped = 0

        let preferences = ConnectionPreferences.shared
        preferences.reload()
        let connections: [SavedConnection]
        let share: String?
        let path: String
        switch scope {
        case .connection(let selected):
            let connection = preferences.connection(id: selected.id)
            connections = connection.map { [$0] } ?? []
            share = connection.flatMap { $0.kind == .smb && $0.share.isEmpty ? nil : $0.share }
            path = ""
        case .folder(let folder):
            let connection = preferences.resolve(id: folder.connectionID, server: folder.server, share: folder.share)
            connections = connection.map { [$0] } ?? []
            share = folder.share
            path = folder.path
        case nil:
            connections = preferences.connections
            share = nil
            path = ""
        }
        guard !connections.isEmpty else {
            status = scope == nil ? "Add a saved connection to search." : "This location’s connection is unavailable."
            return
        }

        isSearching = true
        status = nil
        task = Task { [weak self] in
            for connection in connections {
                guard let self, !Task.isCancelled else { return }
                let password = preferences.password(connectionID: connection.id) ?? ""
                await self.scan(connection, password: password, share: share, path: path, term: term)
            }
            guard let self, !Task.isCancelled else { return }
            self.isSearching = false
            self.status = self.results.isEmpty ? "No matches found." : nil
            self.task = nil
        }
    }

    func cancel() {
        guard isSearching else { return }
        task?.cancel()
        task = nil
        isSearching = false
        status = "Search canceled."
    }

    func clear() {
        cancel()
        submittedTerm = ""
        results = []
        skipped = 0
        status = nil
    }

    private func scan(_ connection: SavedConnection, password: String, share: String?, path: String, term: String) async {
        func makeSession() throws -> RemoteSession {
            try RemoteSession.make(server: connection.server, username: connection.username,
                                   domain: connection.domain, password: password, allowsUntrustedCertificate: connection.allowsUntrustedCertificate)
        }

        var shares = [share ?? connection.share]
        if share == nil, connection.kind == .smb {
            shares = connection.share.isEmpty ? [] : [connection.share]
            do {
                let session = try makeSession()
                defer { session.abort() }
                let discovered = try await session.listShares()
                var names = Set(shares.map { $0.lowercased() })
                shares += discovered.filter { names.insert($0.lowercased()).inserted }
            } catch {
                guard !Task.isCancelled else { return }
                skipped += 1
            }
        }

        for share in shares {
            guard !Task.isCancelled else { return }
            do {
                let session = try makeSession()
                defer { session.abort() }
                try await session.connectShare(name: share)
                try Task.checkCancellation()
                await scanDirectories(session, connection: connection, share: share, path: path, term: term)
            } catch {
                guard !Task.isCancelled else { return }
                skipped += 1
            }
        }
    }

    private func scanDirectories(_ session: RemoteSession, connection: SavedConnection, share: String, path: String, term: String) async {
        var pending = [path]
        var visited = Set<String>()
        while let path = pending.popLast() {
            guard !Task.isCancelled else { return }
            guard visited.insert(path).inserted else { continue }
            do {
                let entries = try await session.readDirectory(path: path)
                try Task.checkCancellation()
                var matches: [LibrarySearchResult] = []
                for entry in entries {
                    if (entry.directory || entry.playable), entry.name.localizedStandardContains(term) {
                        matches.append(LibrarySearchResult(connection: connection, server: session.url,
                                                           share: share, entry: entry))
                    }
                }
                pending.append(contentsOf: entries.reversed().filter(\.directory).map(\.path))
                if !matches.isEmpty { results.append(contentsOf: matches) }
            } catch {
                guard !Task.isCancelled else { return }
                skipped += 1
            }
        }
    }
}

struct LibrarySearchView: View {
    @ObservedObject var search: LibrarySearch
    let completedKeys: Set<String>
    let openFile: (PlaybackFile) -> Void
    let openFolder: (FavoriteLocation) -> Void

    var body: some View {
        List {
            if let scope = search.scope {
                LabeledContent("Search in", value: scope.title)
                Button("Search All Connections", action: search.searchAllConnections)
                    .buttonStyle(.bordered)
            }
            if search.isSearching {
                ProgressView("Searching…")
                #if os(tvOS)
                Button("Stop Search", role: .cancel, action: search.cancel)
                #endif
            } else if let status = search.status {
                Text(status).foregroundStyle(.secondary)
            }
            if search.skipped > 0 {
                Text("Unavailable locations skipped: \(search.skipped)")
                    .foregroundStyle(.secondary)
            }
            ForEach(search.results) { result in
                let file = result.file
                Button {
                    if let folder = result.folder { openFolder(folder) }
                    else if let file { openFile(file) }
                } label: {
                    HStack {
                        PlaybackMediaIcon(symbol: result.entry.directory ? "folder" : "film",
                                          watched: file.map { completedKeys.contains($0.key) } ?? false)
                        VStack(alignment: .leading) {
                            Text(result.entry.name)
                            Text(result.parentPath).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(!result.entry.directory && file == nil)
                .contextMenu {
                    if let folder = result.folder {
                        Button("Search…", systemImage: "magnifyingglass") { search.open(.folder(folder)) }
                    }
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle("Search")
        .searchable(text: $search.query, prompt: "Video or folder name")
        .onSubmit(of: .search, search.start)
        .onChange(of: search.searchTerm) { _, term in
            if term.isEmpty { search.clear() }
            else if term != search.submittedTerm { search.cancel() }
        }
        #if os(tvOS)
        .task(id: search.searchTerm) {
            let term = search.searchTerm
            guard !term.isEmpty, term != search.submittedTerm else { return }
            // The tvOS search keyboard can send text changes without a submit action.
            do { try await Task.sleep(for: .milliseconds(600)) }
            catch { return }
            if term == search.searchTerm, term != search.submittedTerm { search.start() }
        }
        #else
        .toolbar {
            if search.isSearching {
                Button("Stop Search", systemImage: "stop.circle", action: search.cancel)
            }
        }
        #endif
    }
}
