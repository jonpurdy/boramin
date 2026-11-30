import Darwin
import SwiftUI

struct FeedbackView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var feedback = ""
    @State private var pendingFeedback: String?
    @State private var submissionFailed = false
    @State private var submitted = false

    private var trimmedFeedback: String {
        feedback.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        form
            .task(id: pendingFeedback) {
                guard let pendingFeedback else { return }
                await submit(pendingFeedback)
            }
            .alert("Feedback sent", isPresented: $submitted) {
                Button("OK") { dismiss() }
            }
            .alert("Couldn’t send feedback", isPresented: $submissionFailed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Your feedback is still here. You can try sending it again.")
            }
    }

    @ViewBuilder private var form: some View {
        #if os(tvOS)
        List {
            Text("Send Feedback")
                .font(.title3)
                .accessibilityAddTraits(.isHeader)
            feedbackRows
        }
        .listStyle(.plain)
        #else
        Form {
            feedbackRows
        }
        .formStyle(.grouped)
        .navigationTitle("Send Feedback")
        #endif
    }

    private var feedbackRows: some View {
        Section {
            #if os(tvOS)
            TextField("Feedback", text: $feedback)
                .disabled(pendingFeedback != nil || submitted)
            #elseif os(macOS)
            TextField("", text: $feedback, axis: .vertical)
                .lineLimit(4...8)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("Feedback")
                .disabled(pendingFeedback != nil || submitted)
            #else
            TextField("Feedback", text: $feedback, axis: .vertical)
                .lineLimit(4...8)
                .disabled(pendingFeedback != nil || submitted)
            #endif

            Text(verbatim: FeedbackSubmission.footer)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button("Send") {
                pendingFeedback = trimmedFeedback
            }
            .disabled(trimmedFeedback.isEmpty || pendingFeedback != nil || submitted)

            if pendingFeedback != nil {
                ProgressView("Sending feedback")
            }
            Button("Cancel", role: .cancel) { dismiss() }
        }
    }

    private func submit(_ text: String) async {
        do {
            try await FeedbackSubmission.send(text)
            try Task.checkCancellation()
            feedback = ""
            submitted = true
        } catch {
            guard !Task.isCancelled else { return }
            submissionFailed = true
        }
        pendingFeedback = nil
    }
}

private struct FeedbackSubmission: Encodable {
    let appName = "BoraMin"
    let feedback: String

    static let footer: String = {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let osVersion = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        #if os(macOS)
        let platform = "macOS"
        #if arch(arm64)
        let device = "Apple silicon"
        #else
        let device = "Intel"
        #endif
        #else
        #if os(tvOS)
        let platform = "tvOS"
        #else
        let platform = "iOS"
        #endif
        let device: String
        #if targetEnvironment(simulator)
        device = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"].map { "\($0) Simulator" } ?? "Simulator"
        #else
        var info = utsname()
        if uname(&info) == 0 {
            device = withUnsafeBytes(of: info.machine) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
        } else {
            device = ""
        }
        #endif
        #endif
        return ["BoraMin \(version) (build \(build))", "\(platform) \(osVersion)", device]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }()

    static func send(_ feedback: String) async throws {
        let url = URL(string: "https://feedback-collector.jonp.workers.dev/feedback")!
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(Self(feedback: "\(feedback)\n\n\(footer)"))
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200..<300).contains(httpResponse.statusCode) else {
            throw URLError(.badServerResponse)
        }
    }
}
