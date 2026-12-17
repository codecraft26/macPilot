import SwiftUI

@MainActor
struct ChatGPTAccountView: View {
    private let account = ChatGPTAccount.shared
    @State private var signIn: Task<Void, Never>?
    var onConnected: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Use an eligible ChatGPT plan or credits for MacPilot requests.")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack {
                if let active = account.activeProfile, account.isConnected {
                    Label(active.label, systemImage: "checkmark.circle.fill")
                        .help("Connected to ChatGPT")
                    Button("Sign out") { Task { await account.disconnect() } }
                        .disabled(account.busy)
                } else {
                    Button("Continue with ChatGPT") {
                        let saved = account.profiles.count == 1 ? account.profiles.first : nil
                        connect(account.activeProfile ?? saved)
                    }
                        .disabled(account.busy)
                }
                if !account.profiles.isEmpty {
                    Menu("Accounts") {
                        ForEach(account.profiles) { profile in
                            Button(profile.id == account.activeID ? "Reconnect \(profile.label)" : profile.label) {
                                if profile.id == account.activeID || profile.needsPlanConsent == true {
                                    connect(profile)
                                } else {
                                    Task {
                                        await account.select(profile)
                                        if account.activeID == profile.id { onConnected() }
                                    }
                                }
                            }
                        }
                        Divider()
                        Button("Add ChatGPT account…") { connect(nil) }
                    }
                    .fixedSize()
                    .disabled(account.busy)
                }
                Link("Manage usage", destination: ChatGPTAccount.usageURL)
            }
            if account.signingIn {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Finish signing in in your browser.").font(.caption)
                    if let signIn { Button("Cancel") { signIn.cancel() } }
                }
            } else if account.busy {
                ProgressView().controlSize(.small)
            }
            if let status = account.status {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
        }
        .alert("You’re using your ChatGPT plan", isPresented: Binding(
            get: { account.showWelcome }, set: { account.showWelcome = $0 }
        )) {
            Button("Got it", role: .cancel) {}
        } message: {
            Text("Eligible MacPilot requests use your ChatGPT plan or credits. You can manage usage in ChatGPT settings.")
        }
    }

    private func connect(_ profile: ChatGPTAccount.Profile?) {
        signIn = Task {
            await account.connect(profile)
            if !Task.isCancelled, account.isConnected, account.status == nil { onConnected() }
            signIn = nil
        }
    }
}

struct ChatGPTPlanUsageLabel: View {
    var body: some View {
        HStack(spacing: 6) {
            Text("Using ChatGPT plan").foregroundStyle(.secondary)
            Link("Manage usage", destination: ChatGPTAccount.usageURL)
        }
        .font(.caption)
    }
}
