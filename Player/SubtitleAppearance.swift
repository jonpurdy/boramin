import Foundation
import Combine
import SwiftUI

/// Per-device preference. Native AVKit captions retain the system's appearance settings.
@MainActor final class SubtitleAppearance: ObservableObject {
    static let shared = SubtitleAppearance()
    static let sizes = [100, 125, 150, 200]
    static let sizeSettingTitle = "Subtitle Size"
    static let key = "subtitleSizePercent"
    private static let scaleAllTextKey = "subtitleScaleAllText"
    struct Scaling: Equatable {
        var percent: Int
        var scaleAllText: Bool
        var factor: Double { Double(percent) / 100 }
    }
    @Published private(set) var scaling: Scaling
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = defaults.integer(forKey: Self.key)
        scaling = Scaling(
            percent: Self.sizes.contains(saved) ? saved : 125,
            scaleAllText: defaults.object(forKey: Self.scaleAllTextKey) as? Bool ?? true
        )
    }
    func select(_ percent: Int) {
        guard Self.sizes.contains(percent), scaling.percent != percent else { return }
        scaling.percent = percent
        defaults.set(percent, forKey: Self.key)
    }
    func setScaleAllText(_ enabled: Bool) {
        guard scaling.scaleAllText != enabled else { return }
        scaling.scaleAllText = enabled
        defaults.set(enabled, forKey: Self.scaleAllTextKey)
    }
}

struct SubtitleSizePicker: View {
    @ObservedObject private var appearance = SubtitleAppearance.shared
    var showsManualCheckmark = true

    var body: some View {
        Picker(SubtitleAppearance.sizeSettingTitle, selection: Binding(get: { appearance.scaling.percent }, set: { appearance.select($0) })) {
            ForEach(SubtitleAppearance.sizes, id: \.self) { size in
                #if os(tvOS)
                Text(showsManualCheckmark && size == appearance.scaling.percent ? "✓ \(size)%" : "\(size)%").tag(size)
                #else
                Text("\(size)%").tag(size)
                #endif
            }
        }
    }
}

struct SubtitleSizeMenu: View {
    var body: some View {
        #if os(macOS)
        SubtitleSizePicker(showsManualCheckmark: false)
        #else
        Menu(SubtitleAppearance.sizeSettingTitle) {
            SubtitleSizePicker(showsManualCheckmark: false)
        }
        #endif
    }
}

struct AVPlayerPreferenceToggle: View {
    @AppStorage(PlaybackRoute.alwaysUseAetherKey) private var alwaysUseAether = PlaybackRoute.defaultAlwaysUseAether
    var onChange: () -> Void = {}

    var body: some View {
        Toggle(PlaybackRoute.avPlayerSettingTitle, isOn: Binding(
            get: { !alwaysUseAether }, set: { enabled in
                guard enabled == alwaysUseAether else { return }
                alwaysUseAether = !enabled
                onChange()
            }
        ))
    }
}

struct SubtitleSizeSetting: View {
    @ObservedObject private var appearance = SubtitleAppearance.shared
    var body: some View {
        #if !os(tvOS)
        SubtitleSizePicker()
        #endif
        #if os(iOS)
        VStack(alignment: .leading, spacing: 6) {
            scaleAllTextToggle
            scaleAllTextDescription
        }
        #elseif os(macOS)
        scaleAllTextToggle
        scaleAllTextDescription
        #else
        scaleAllTextToggle
        #endif
    }

    private var scaleAllTextToggle: some View {
        Toggle("Scale All Text", isOn: Binding(
            get: { appearance.scaling.scaleAllText }, set: { appearance.setScaleAllText($0) }
        ))
        .toggleStyle(.switch)
    }

    private var scaleAllTextDescription: some View {
        Text("Scales not just subtitles but positioned text overlays.")
            .font(.body).foregroundStyle(.secondary)
    }
}

struct ThumbnailSettings: View {
    @AppStorage("showVideoThumbnails") private var showThumbnails = false

    var body: some View {
        Toggle("Show Thumbnails", isOn: Binding(
            get: { showThumbnails },
            set: { enabled in
                guard enabled != showThumbnails else { return }
                showThumbnails = enabled
                if !enabled { ClearThumbnailsCacheButton.clearCache() }
            }
        ))
        #if os(tvOS)
        .toggleStyle(.switch)
        #endif
        if showThumbnails { ClearThumbnailsCacheButton() }
    }
}

private struct ClearThumbnailsCacheButton: View {
    @ObservedObject private var cache = ThumbnailCache.shared
    private var title: String {
        let bytes = cache.cachedByteCount
        if bytes < 1024 { return "Clear Thumbnail Cache (\(bytes) B)" }
        let isMiB = bytes >= 1024 * 1024
        let size = Double(bytes) / (isMiB ? 1024 * 1024 : 1024)
        return "Clear Thumbnail Cache (\(size.formatted(.number.precision(.fractionLength(0...1)))) \(isMiB ? "MiB" : "KiB"))"
    }

    var body: some View {
        Button(title, action: Self.clearCache)
    }

    static func clearCache() {
        ThumbnailCache.shared.clear()
        #if os(tvOS)
        TopShelfPublisher.clearArtworkCache()
        #endif
    }
}

struct SettingsVersionFooter: View {
    var body: some View {
        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String {
            Text(verbatim: "v\(version) (\(build))")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}
