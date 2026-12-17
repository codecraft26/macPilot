import SwiftUI

@MainActor
struct GoogleCloudConnectionView: View {
    @AppStorage(PrefKey.googleCloudProject) private var project = ""
    @AppStorage(PrefKey.googleCloudLocation) private var location = GoogleCloudConfig.defaultLocation
    private let account = GoogleCloudConnection.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Cloud project").frame(width: 100, alignment: .leading)
                TextField("Project ID or number", text: $project)
                    .textFieldStyle(.roundedBorder)
            }
            .disabled(account.busy)
            HStack {
                Text("Location").frame(width: 100, alignment: .leading)
                TextField("global", text: $location)
                    .textFieldStyle(.roundedBorder)
            }
            .disabled(account.busy)
            Text("Use a Google Cloud project with billing and the Gemini platform API enabled. Enable Claude in Model Garden to use it on that project.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                if account.signedIn {
                    Label("Signed in to Google Cloud", systemImage: "checkmark.circle")
                    Button("Sign out") { Task { await account.disconnect() } }
                } else {
                    Button("Sign in with Google Cloud") { Task { await account.connect() } }
                        .disabled((try? GoogleCloudConfig.Endpoint(project: project, location: location)) == nil)
                }
                if account.busy { ProgressView().controlSize(.small) }
            }
            .disabled(account.busy)
            HStack {
                Link("Install Google Cloud CLI", destination: GoogleCloudConfig.setupURL)
                Link("Model Garden", destination: GoogleCloudConfig.modelsURL)
            }
            .font(.caption)
            if let message = account.message {
                Text(message).font(.caption).foregroundStyle(.secondary)
            } else if account.busy && !account.signedIn {
                Text("Finish signing in in your browser.").font(.caption)
            }
        }
    }
}
