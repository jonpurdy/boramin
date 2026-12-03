import SwiftUI

struct MacSettingsView: View {
    @ObservedObject var browser: Browser
    @ObservedObject private var cloud = ICloudSync.shared
    @AppStorage("displayAllFiles") private var allFiles = false
    @AppStorage(PlaybackRepeatMode.preferenceKey) private var repeatMode = PlaybackRepeatMode.off
    @AppStorage("showDebugInfo") private var debug = false
    @AppStorage(PlaybackStatusLightMode.preferenceKey) private var statusLightMode = PlaybackStatusLightMode.legacyDefault
    @State private var showingFeedback = false
    @State private var showingLicences = false
    @State private var showingDeveloperSettings = false
    var body: some View {
        Form {
            Section {
                Toggle("Sync via iCloud", isOn: Binding(get: { cloud.enabled }, set: { cloud.setEnabled($0) }))
                Text(cloud.statusAndLastSync).font(.body).foregroundStyle(.secondary)
                Button("Sync Now") { Task { await cloud.synchronize() } }.disabled(!cloud.enabled || cloud.syncing)
            }
            Section {
                Toggle("Display all files", isOn: $allFiles)
                PlaybackRepeatPicker(selection: $repeatMode)
            }
            Section {
                SubtitleSizeSetting()
            }
            Section {
                ThumbnailSettings()
            }
            Section {
                Toggle("Show Debug Info", isOn: $debug)
                PlaybackStatusLightPicker(selection: $statusLightMode)
                Button("Developer") { showingDeveloperSettings = true }
            }
            Section {
                Button("Send Feedback") { showingFeedback = true }
                Button("Licences") { showingLicences = true }
            } footer: {
                SettingsVersionFooter()
            }
        }
        .font(.body)
        .formStyle(.grouped)
        .sheet(isPresented: $showingDeveloperSettings) {
            NavigationStack {
                Form {
                    AVPlayerPreferenceToggle()
                }
                .formStyle(.grouped)
                .navigationTitle("Developer")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showingDeveloperSettings = false }
                    }
                }
            }
            .frame(width: 560, height: 200)
        }
        .sheet(isPresented: $showingFeedback) {
            NavigationStack {
                FeedbackView()
            }
            .frame(width: 560, height: 330)
        }
        .sheet(isPresented: $showingLicences) {
            NavigationStack {
                LicencesView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showingLicences = false }
                        }
                    }
            }
            .frame(width: 640, height: 520)
        }
    }
}
