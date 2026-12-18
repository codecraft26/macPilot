import AppKit
import SwiftUI

/// Opens the user's own Claude Code session in Terminal. MacPilot does not read its credentials.
struct ClaudeCodeLauncherView: View {
    @State private var error: String?

    var body: some View {
        GroupBox("Claude Code") {
            VStack(alignment: .leading, spacing: 8) {
                Text("Use your Claude Code account in Terminal. MacPilot's Claude provider uses an Anthropic API key.")
                    .font(.callout).foregroundStyle(.secondary)
                if let executable = PlanCLIClient.findExecutable(named: "claude") {
                    Button("Open Claude Code") { launch(executable) }
                } else {
                    Link("Install Claude Code", destination: URL(string: "https://code.claude.com/docs/en/setup")!)
                }
                if let error { Text(error).font(.caption).foregroundStyle(.orange) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }

    private func launch(_ executable: String) {
        do {
            let script = FileManager.default.temporaryDirectory
                .appending(path: "macpilot-claude-\(UUID().uuidString).command")
            let quoted = "'" + executable.replacingOccurrences(of: "'", with: "'\\''") + "'"
            try "#!/bin/zsh\nrm -- \"$0\"\nexec \(quoted)\n".write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            guard NSWorkspace.shared.open(script) else {
                try? FileManager.default.removeItem(at: script)
                throw AIError.stream("Terminal could not open Claude Code.")
            }
            error = nil
        } catch {
            self.error = AIError.describe(error)
        }
    }
}
