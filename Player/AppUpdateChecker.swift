import SwiftUI

struct AppUpdate: Equatable {
    let installedVersion: String
    let availableVersion: String

    private struct Release: Decodable {
        let tag_name: String
    }

    static func available(in data: Data, installedVersion: String) -> Self? {
        guard let release = try? JSONDecoder().decode(Release.self, from: data) else { return nil }
        let tag = release.tag_name
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard isNewer(version, than: installedVersion) else { return nil }
        return Self(installedVersion: installedVersion, availableVersion: version)
    }

    static func isNewer(_ candidate: String, than installed: String) -> Bool {
        guard let candidate = components(candidate), let installed = components(installed) else { return false }
        return installed.lexicographicallyPrecedes(candidate)
    }

    private static func components(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count) else { return nil }
        let numbers = parts.compactMap { part -> Int? in
            guard part.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(part)
        }
        guard numbers.count == parts.count else { return nil }
        return numbers.count == 2 ? numbers + [0] : numbers
    }
}

@MainActor
final class AppUpdateChecker: ObservableObject {
    static let shared = AppUpdateChecker()
    private static let endpoint = URL(string: "https://api.github.com/repos/jonpurdy/boramin/releases/latest")!
    private static let lastShownKey = "lastShownAppUpdateVersion"

    @Published private(set) var pending: AppUpdate?
    private var started = false

    private init() {}

    func start() {
        guard !started else { return }
        started = true
        guard let installed = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String else { return }

        Task {
            var request = URLRequest(url: Self.endpoint, timeoutInterval: 5)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let update = AppUpdate.available(in: data, installedVersion: installed) else { return }
            if let lastShown = UserDefaults.standard.string(forKey: Self.lastShownKey),
               !AppUpdate.isNewer(update.availableVersion, than: lastShown) { return }
            pending = update
        }
    }

    func takePendingUpdate() -> AppUpdate? {
        guard let pending else { return nil }
        UserDefaults.standard.set(pending.availableVersion, forKey: Self.lastShownKey)
        self.pending = nil
        return pending
    }
}

@MainActor
struct AppUpdateAlert: ViewModifier {
    let canPresent: Bool

    @ObservedObject private var checker = AppUpdateChecker.shared
    @State private var update: AppUpdate?
    @State private var showing = false

    func body(content: Content) -> some View {
        content
            .task { checker.start() }
            .onChange(of: canPresent ? checker.pending : nil, initial: true) { _, pending in
                guard pending != nil, !showing, let next = checker.takePendingUpdate() else { return }
                update = next
                showing = true
            }
            .alert("Update Available", isPresented: $showing, presenting: update) { _ in
                Button("OK", role: .cancel) {}
            } message: { update in
                Text("BoraMin \(update.availableVersion) is available. You’re running \(update.installedVersion).")
            }
    }
}
