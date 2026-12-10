import SwiftUI
import ImageIO

struct PlaybackMediaIcon: View {
    let symbol: String
    var progress: PlaybackProgress? = nil
    var watched = false
    @Environment(\.isFocused) private var isFocused
    #if os(tvOS)
    @ScaledMetric(relativeTo: .body) private var badgeSize: CGFloat = 18
    #else
    @ScaledMetric(relativeTo: .body) private var badgeSize: CGFloat = 9
    #endif
    @ScaledMetric(relativeTo: .body) private var columnWidth: CGFloat = 24

    var body: some View {
        Group {
            if let progress { PlaybackProgressPie(progress: progress) }
            else if watched {
                Image(systemName: symbol)
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: badgeSize))
                            .symbolRenderingMode(.palette)
                            #if os(tvOS)
                            .foregroundStyle(isFocused ? Color.white : Color.black,
                                             isFocused ? Color.black : Color.white)
                            #else
                            .foregroundStyle(.background, .primary)
                            #endif
                            .offset(x: badgeSize / 3, y: badgeSize / 4)
                    }
                    .accessibilityLabel("Watched")
            } else { Image(systemName: symbol) }
        }
        #if os(tvOS)
        .frame(width: 48)
        #else
        .frame(width: columnWidth)
        #endif
    }
}

struct VideoThumbnail: View {
    #if os(tvOS)
    static let width: CGFloat = 160
    private let cornerRadius: CGFloat = 8
    private let badgeSize: CGFloat = 28
    #elseif os(macOS)
    static let width: CGFloat = 64
    private let cornerRadius: CGFloat = 4
    private let badgeSize: CGFloat = 14
    #else
    static let width: CGFloat = 80
    private let cornerRadius: CGFloat = 6
    private let badgeSize: CGFloat = 18
    #endif
    let file: PlaybackFile
    let modified: Double?
    let duration: Double?
    let progress: PlaybackProgress?
    let watched: Bool
    let canLoad: Bool
    var displayWidth: CGFloat = VideoThumbnail.width

    @State private var cacheGeneration = ThumbnailCache.shared.generation
    @State private var visible = false
    @State private var rendered: (Request, CGImage)?

    private struct Request: Equatable {
        let file: PlaybackFile
        let modified: Double?
        let generation: Int
    }

    var body: some View {
        let request = Request(file: file, modified: modified, generation: cacheGeneration)
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius).fill(.secondary.opacity(0.15))
            if let rendered, rendered.0 == request {
                Image(decorative: rendered.1, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .accessibilityHidden(true)
                    .overlay(alignment: .bottomTrailing) { statusBadge }
            } else {
                Image(systemName: "film")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityHidden(true)
                    .overlay(alignment: .bottomTrailing) { statusBadge }
            }
        }
        .frame(width: displayWidth, height: displayWidth * 9 / 16)
        .clipShape(.rect(cornerRadius: cornerRadius))
        .onReceive(ThumbnailCache.shared.$generation) { cacheGeneration = $0 }
        #if os(macOS)
        .onAppear { visible = true }
        .onDisappear {
            visible = false
            rendered = nil
        }
        #else
        .onScrollVisibilityChange(threshold: 0.3) { isVisible in
            visible = isVisible
            if !isVisible { rendered = nil }
        }
        #endif
        .task(id: visible && canLoad ? request : nil) {
            guard visible, canLoad, rendered?.0 != request else { return }
            #if os(tvOS)
            if !MetadataProbeService.throttlesBackgroundTasks {
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            }
            #else
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            #endif
            guard let data = await MetadataProbeService.thumbnail(for: file, modified: modified, duration: duration),
                  !Task.isCancelled else { return }
            let image = await Task.detached(priority: .utility) {
                guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil as CGImage? }
                return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
            }.value
            if let image, !Task.isCancelled { rendered = (request, image) }
        }
    }

    @ViewBuilder private var statusBadge: some View {
        if progress != nil || watched {
            Group {
                if let progress {
                    PlaybackProgressPie(progress: progress, color: .white, size: badgeSize)
                } else {
                    Image(systemName: "checkmark")
                        .font(.system(size: badgeSize * 0.65, weight: .bold))
                        .frame(width: badgeSize, height: badgeSize)
                        .foregroundStyle(.white)
                        .accessibilityLabel("Watched")
                }
            }
            .padding(badgeSize / 7)
            .background(.black.opacity(0.85), in: Circle())
            .padding(badgeSize / 5)
        }
    }
}

/// Saved playback position, starting at twelve o'clock and filling clockwise.
struct PlaybackProgressPie: View {
    let progress: PlaybackProgress
    var color: Color? = nil
    var size: CGFloat? = nil
    @Environment(\.isFocused) private var isFocused
    @ScaledMetric(relativeTo: .body) private var diameter: CGFloat = 18

    private var fraction: Double {
        guard progress.seconds.isFinite, progress.duration.isFinite, progress.duration > 0 else { return 0 }
        return min(1, max(0, progress.seconds / progress.duration))
    }

    private var indicatorColor: Color {
        if let color { return color }
        #if os(tvOS)
        return isFocused ? .black : .white
        #else
        return .primary
        #endif
    }

    var body: some View {
        ZStack {
            Circle().strokeBorder(indicatorColor, lineWidth: 2)
            PlaybackPieSector(fraction: fraction).fill(indicatorColor).padding(2)
        }
        #if os(tvOS)
        .frame(width: size ?? 28, height: size ?? 28)
        #else
        .frame(width: size ?? diameter, height: size ?? diameter)
        #endif
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Playback position")
        .accessibilityValue("\(Int(fraction * 100)) percent watched")
    }
}

private struct PlaybackPieSector: Shape {
    let fraction: Double
    func path(in rect: CGRect) -> Path {
        guard fraction > 0 else { return Path() }
        if fraction >= 1 { return Path(ellipseIn: rect) }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        var path = Path()
        path.move(to: center)
        path.addArc(center: center, radius: min(rect.width, rect.height) / 2,
                    startAngle: .degrees(-90), endAngle: .degrees(-90 + 360 * fraction), clockwise: false)
        path.closeSubpath()
        return path
    }
}

/// Saved connections use platform-standard list rows; opening connects only on demand.
struct ConnectionsList: View {
    @ObservedObject private var store = ConnectionPreferences.shared
    var onOpen: ((SavedConnection) -> Void)? = nil
    var onSearch: ((SavedConnection) -> Void)? = nil
    @State private var editor: ConnectionDraft?
    @State private var connectionToDelete: SavedConnection?
    #if os(macOS)
    @State private var selection = Set<String>()
    #endif
    var body: some View {
        connectionList
        #if os(tvOS)
        .font(.system(size: UIFont.preferredFont(forTextStyle: .headline).pointSize, weight: .regular))
        .listStyle(.plain)
        .background(Color.browserBackground.ignoresSafeArea())
        #elseif os(iOS)
        .listStyle(.plain)
        .background(Color.browserBackground.ignoresSafeArea())
        #endif
        .navigationTitle("Connections")
        .sheet(item: $editor) { draft in ConnectionEditor(draft: draft).tvBackgroundActivityIndicator() }
        .alert("Delete Connection?", isPresented: Binding(get: { connectionToDelete != nil }, set: { if !$0 { connectionToDelete = nil } }), presenting: connectionToDelete) { connection in
            Button("Delete", role: .destructive) {
                store.delete(id: connection.id)
                #if os(macOS)
                selection.remove(connection.id)
                #endif
                connectionToDelete = nil
            }
            Button("Cancel", role: .cancel) { connectionToDelete = nil }
        } message: { connection in
            Text("Delete \(connection.title)? This removes the saved connection from your synced devices when iCloud sync is enabled. Server files, favorites and playback history are kept.")
        }
        .onAppear { store.reload() }
    }
    @ViewBuilder private var connectionList: some View {
        #if os(macOS)
        List(selection: $selection) {
            ForEach(store.connections) { connection in
                row(connection).tag(connection.id)
            }
            Button("Add connection…", systemImage: "plus") { editor = ConnectionDraft() }
                .buttonStyle(.borderless)
        }
        .contextMenu(forSelectionType: String.self) { ids in
            if let connection = store.connections.first(where: { ids.contains($0.id) }) {
                if onOpen != nil { Button("Open") { open(connection) } }
                searchAction(for: connection)
                Button("Edit Connection…") { editor = ConnectionDraft(connection: connection) }
                Button("Delete Connection…", role: .destructive) { connectionToDelete = connection }
            }
        } primaryAction: { ids in
            if let connection = store.connections.first(where: { ids.contains($0.id) }) { open(connection) }
        }
        #else
        List {
            ForEach(store.connections) { connection in
                Button { open(connection) } label: { row(connection) }
                    #if os(iOS)
                    .buttonStyle(.plain)
                    #endif
                    .contextMenu {
                        searchAction(for: connection)
                        Button("Edit Connection…", systemImage: "pencil") { editor = ConnectionDraft(connection: connection) }
                        Button("Delete Connection…", systemImage: "trash", role: .destructive) { connectionToDelete = connection }
                    }
            }
            #if os(tvOS)
            Button { editor = ConnectionDraft() } label: {
                connectionRow(symbol: "plus") { Text("Add connection…") }
            }
            #else
            Button("Add connection…", systemImage: "plus") { editor = ConnectionDraft() }
                .buttonStyle(.plain)
            #endif
        }
        #endif
    }
    @ViewBuilder private func searchAction(for connection: SavedConnection) -> some View {
        if let onSearch {
            Button("Search…", systemImage: "magnifyingglass") { onSearch(connection) }
        }
    }
    private func row(_ connection: SavedConnection) -> some View {
        connectionRow(symbol: "externaldrive.connected.to.line.below") {
            VStack(alignment: .leading, spacing: 4) {
                Text(connection.title).foregroundStyle(.primary)
                Text(connection.detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
    private func connectionRow<Content: View>(symbol: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: connectionRowSpacing) {
            Image(systemName: symbol)
                #if os(tvOS)
                .frame(width: 64)
                #endif
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
    private var connectionRowSpacing: CGFloat? {
        #if os(tvOS)
        24
        #else
        nil
        #endif
    }
    private func open(_ connection: SavedConnection) {
        if let onOpen { onOpen(connection) }
        else { editor = ConnectionDraft(connection: connection) }
    }
}

private struct ConnectionDraft: Identifiable {
    var id = UUID().uuidString
    var name = ""
    var address = ""
    var path = ""
    var port = String(ConnectionScheme.smb.defaultPort)
    var httpScheme: ConnectionScheme = .https
    var allowsUntrustedCertificate = false
    var username = ""
    var password = ""
    var domain = ""
    var share = ""
    var kind: ConnectionKind = .smb
    var existing = false
    var scheme: ConnectionScheme { kind == .smb ? .smb : httpScheme }
    @MainActor init(connection: SavedConnection? = nil) {
        if let connection {
            kind = connection.kind
            id = connection.id; name = connection.name
            if let parts = URLComponents(string: connection.server) {
                httpScheme = parts.scheme == "http" ? .http : .https
                path = parts.percentEncodedPath
                // Hide the implied directory slash while preserving explicit repeated slashes.
                if kind == .http, path.hasSuffix("/"), !parts.path.hasSuffix("//") {
                    path.removeLast()
                }
                address = parts.percentEncodedHost ?? ""
                port = String(parts.port ?? scheme.defaultPort)
            }
            username = connection.username; domain = connection.domain; share = connection.share
            allowsUntrustedCertificate = connection.allowsUntrustedCertificate
            password = ConnectionPreferences.shared.password(connectionID: connection.id) ?? ""
            existing = true
        }
    }
}

private struct ConnectionEditor: View {
    @State var draft: ConnectionDraft
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    var body: some View {
        NavigationStack {
            editorFields
            #if os(iOS) || os(tvOS)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            #endif
            #if !os(tvOS)
            .navigationTitle(draft.existing ? "Edit Connection" : "Add Connection")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save).disabled(draft.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            #endif
        }
        .onChange(of: draft.scheme) { previous, current in
            draft.allowsUntrustedCertificate = false
            if draft.port.isEmpty || draft.port == String(previous.defaultPort) {
                draft.port = String(current.defaultPort)
            }
        }
        .onChange(of: draft.address) { _, _ in draft.allowsUntrustedCertificate = false }
        .onChange(of: draft.port) { _, _ in draft.allowsUntrustedCertificate = false }
        #if os(macOS)
        .formStyle(.grouped)
        .frame(width: 520, height: 520)
        #endif
    }
    @ViewBuilder private var editorFields: some View {
        #if os(tvOS)
        // Native tvOS text fields already provide their own focusable chrome.
        // Form rows add a second container around each field.
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Text(draft.existing ? "Edit Connection" : "Add Connection")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                    .frame(maxWidth: .infinity)
                fields
            }
            .padding(40)
        }
        #else
        Form { fields }
        #endif
    }
    private func pickerOption(_ title: String, selected: Bool) -> Text {
        #if os(tvOS)
        Text(verbatim: selected ? "✓ \(title)" : title)
        #else
        Text(title)
        #endif
    }

    @ViewBuilder private var fields: some View {
        if !draft.existing {
            Picker("Connection Type", selection: $draft.kind) {
                ForEach(ConnectionKind.allCases) { kind in
                    pickerOption(kind.title, selected: draft.kind == kind).tag(kind)
                }
            }
            #if os(tvOS)
            .pickerStyle(.segmented)
            #endif
        }
        textField("Name (optional)", text: $draft.name)
        if draft.kind == .http {
            Picker("Protocol", selection: $draft.httpScheme) {
                pickerOption("HTTP", selected: draft.httpScheme == .http).tag(ConnectionScheme.http)
                pickerOption("HTTPS", selected: draft.httpScheme == .https).tag(ConnectionScheme.https)
            }
            #if os(tvOS)
            .pickerStyle(.segmented)
            #else
            .pickerStyle(.menu)
            #endif
        }
        textField("Address", text: $draft.address, prompt: Text("yourserver.local"))
        textField("Port", text: $draft.port)
        #if os(iOS)
            .keyboardType(.numberPad)
        #endif
        if draft.kind == .http {
            textField("Path (optional)", text: $draft.path)
        }
        if draft.scheme == .https {
            Toggle("Allow Untrusted Certificate", isOn: $draft.allowsUntrustedCertificate)
            if draft.allowsUntrustedCertificate {
                Text("This setting syncs with the connection through iCloud. An impersonating server could receive your password or media requests.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        textField("Username (optional)", text: $draft.username)
        let passwordTitle: LocalizedStringKey = "Password (optional)"
        labeledField(passwordTitle) {
            SecureField(passwordTitle, text: $draft.password, prompt: emptyFieldPrompt)
        }
        if draft.kind == .smb {
            textField("Workgroup (optional)", text: $draft.domain)
            textField("Share (optional)", text: $draft.share)
        }
        Text(draft.kind == .http ? "Browse a Caddy JSON file listing. HTTP connections are read-only. Passwords are saved in Keychain; use HTTPS to protect credentials and media in transit." : "Leave Share empty to browse the server’s shares. Passwords are saved in Keychain. Saving does not require the server to be online. Changes apply the next time you open the connection.")
            .font(.caption).foregroundStyle(.secondary)
        if let error { Text(error).foregroundStyle(.red) }
        #if os(tvOS)
        Button("Save", action: save).disabled(draft.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        Button("Cancel") { dismiss() }
        #endif
    }

    private var emptyFieldPrompt: Text? {
        #if os(macOS)
        nil
        #else
        Text(verbatim: "")
        #endif
    }

    private func textField(_ title: LocalizedStringKey, text: Binding<String>, prompt: Text? = nil) -> some View {
        labeledField(title) {
            TextField(title, text: text, prompt: prompt ?? emptyFieldPrompt)
        }
    }

    @ViewBuilder private func labeledField(_ title: LocalizedStringKey, @ViewBuilder input: () -> some View) -> some View {
        #if os(macOS)
        input()
        #else
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            input()
                .accessibilityLabel(Text(title))
        }
        #endif
    }

    private func save() {
        guard let port = Int(draft.port.trimmingCharacters(in: .whitespacesAndNewlines)), (1...65535).contains(port) else {
            error = "Enter a port number from 1 to 65535."
            return
        }
        let address = draft.address.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = draft.path.trimmingCharacters(in: .whitespacesAndNewlines)
        var endpoint = address
        if draft.kind == .http, !path.isEmpty {
            endpoint += path.hasPrefix("/") ? path : "/" + path
        }
        guard !address.contains("/"), !address.contains("?"), !address.contains("#"),
              let url = draft.scheme.url(address: endpoint, port: port) else {
            error = draft.kind == .smb ? "Enter a server name or IP address, such as yourserver.local. Use the Port and Share fields for those details." : "Enter an address such as yourserver.local. Use the Protocol, Port, and Path fields for those details."
            return
        }
        do {
            try ConnectionPreferences.shared.save(server: url, username: draft.username, domain: draft.domain,
                share: draft.share, password: draft.password, id: draft.id,
                name: draft.name.trimmingCharacters(in: .whitespacesAndNewlines), select: false, kind: draft.kind,
                allowsUntrustedCertificate: draft.allowsUntrustedCertificate)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

#if os(macOS)
struct ConnectionsPanel: View {
    @Environment(\.dismiss) private var dismiss
    let onSearch: (SavedConnection) -> Void
    var body: some View {
        NavigationStack {
            ConnectionsList(onSearch: { connection in
                dismiss()
                onSearch(connection)
            })
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }.frame(width: 540, height: 450)
    }
}
#endif

struct ConnectionEditButton: View {
    let connection: SavedConnection
    @State private var editor: ConnectionDraft?
    var body: some View {
        VStack(spacing: 0) {
            Button("Edit Connection…") {
                guard editor == nil else { return }
                editor = ConnectionDraft(connection: connection)
            }
        }
        // Present outside the action button and reset styles inherited from
        // ContentUnavailableView.actions before hosting editable form controls.
        .sheet(item: $editor) { draft in
            ConnectionEditor(draft: draft).tvBackgroundActivityIndicator()
                #if os(iOS)
                .buttonStyle(.automatic)
                .textFieldStyle(.automatic)
                #endif
        }
    }
}

extension FavoriteLocation {
    @MainActor var currentLocation: String {
        let address = ConnectionPreferences.shared.resolve(id: connectionID, server: server, share: share)?.server ?? server
        if let root = URL(string: address), root.scheme != "smb" {
            return path.isEmpty ? address : root.appendingPathComponent(path, isDirectory: true).absoluteString
        }
        return "\(address)/\(share)\(path.isEmpty ? "" : "/\(path)")"
    }
}

extension PlaybackFile {
    @MainActor var currentFolderLocation: String {
        let address = ConnectionPreferences.shared.resolve(id: connectionID, server: server, username: username, domain: domain, share: share)?.server ?? server
        let folder = (path as NSString).deletingLastPathComponent
        if let root = URL(string: address), root.scheme != "smb" {
            return folder.isEmpty ? address : root.appendingPathComponent(folder, isDirectory: true).absoluteString
        }
        return folder.isEmpty ? "\(address)/\(share)" : "\(address)/\(share)/\(folder)"
    }
}

extension PlaybackFile {
    @MainActor func listPlaybackEntry(duration: Double) -> BrowserEntry {
        let key = MediaMetadataCache.key(server: URL(string: server)!, connectionID: connectionID, share: share, path: path, size: size)
        // Watching probes only visible uncached rows, then reuses this device-local metadata.
        let record = MediaMetadataCache.shared.value(for: key)
        return BrowserEntry(name: name, path: path, directory: false, size: size, duration: duration, codecs: record?.codecs)
    }
}

enum WatchingSection: Hashable {
    case current, recent
}

struct WatchingSectionPicker: View {
    @Binding var selection: WatchingSection

    var body: some View {
        Picker("Watching", selection: $selection) {
            Text("Currently Watching").tag(WatchingSection.current)
            Text("Recently Viewed").tag(WatchingSection.recent)
        }
        .pickerStyle(.segmented)
    }
}

struct FilePlaybackDetails: View {
    let entry: BrowserEntry
    #if os(tvOS)
    @AppStorage("showVideoThumbnails") private var showVideoThumbnails = false
    #endif

    var body: some View {
        #if os(tvOS)
        // Thumbnail rows have room for two lines; keep compact rows on one line.
        if showVideoThumbnails {
            VStack(alignment: .trailing, spacing: 4) {
                if let codecs = entry.codecs?.listText {
                    Text(codecs)
                }
                Text(entry.sizeAndDuration)
            }
        } else {
            Text(entry.playbackDetails)
        }
        #else
        Text(entry.playbackDetails)
        #endif
    }
}

struct WatchingPlaybackDetails: View {
    let file: PlaybackFile
    let duration: Double
    @ObservedObject var browser: Browser
    @ObservedObject private var cache = MediaMetadataCache.shared
    var codecsOnly = false

    var body: some View {
        let entry = file.listPlaybackEntry(duration: duration)
        Group {
            if codecsOnly {
                Text(entry.codecs?.listText ?? "—")
            } else {
                FilePlaybackDetails(entry: entry)
            }
        }
        .task(id: file.key + (file.connectionID ?? "") + (browser.busy || browser.playing != nil ? "suspended" : "visible")) {
            await browser.loadWatchingMetadata(file)
        }
    }
}
