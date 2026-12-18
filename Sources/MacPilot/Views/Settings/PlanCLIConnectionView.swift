import SwiftUI

struct PlanCLIConnectionView: View {
    let provider: AIProviderID
    var onConnected: () -> Void = {}

    @State private var busy = false
    @State private var status: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if PlanCLIClient.executable(for: provider) == nil {
                Text("Install \(provider == .geminiPlan ? "Antigravity CLI (agy)" : "GitHub Copilot CLI (copilot)") to connect this plan.")
                    .font(.callout).foregroundStyle(.secondary)
                Link("Installation guide", destination: provider == .geminiPlan
                     ? URL(string: "https://antigravity.google/docs/install/")!
                     : URL(string: "https://docs.github.com/en/copilot/how-tos/copilot-cli/set-up-copilot-cli/install-copilot-cli")!)
            } else {
                HStack {
                    if provider.hasCredentials {
                        Label("Signed in with \(provider.shortName)", systemImage: "checkmark.circle.fill")
                    }
                    Button(provider.hasCredentials ? "Reconnect" : "Continue with \(provider.shortName)") {
                        signIn()
                    }
                    .disabled(busy)
                }
                if busy {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Finish signing in in your browser.").font(.caption)
                    }
                }
                if let status { Text(status).font(.caption).foregroundStyle(.secondary) }
            }
        }
    }

    private func signIn() {
        busy = true
        status = nil
        Task {
            defer { busy = false }
            do {
                try await PlanCLIClient.signIn(provider)
                status = "Connected to \(provider.shortName)."
                onConnected()
            } catch {
                status = AIError.describe(error)
            }
        }
    }
}
