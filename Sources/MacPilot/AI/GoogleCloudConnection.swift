import Foundation
import Observation

/// A dedicated Cloud SDK configuration keeps MacPilot's login separate from other local tools.
enum GoogleCloudConfig {
    static let defaultLocation = "global"
    static let setupURL = URL(string: "https://docs.cloud.google.com/sdk/docs/install")!
    static let modelsURL = URL(string: "https://console.cloud.google.com/vertex-ai/model-garden")!
    static let directory = URL.applicationSupportDirectory.appending(path: "MacPilot/GoogleCloud")
    private static let adcFile = directory.appending(path: "application_default_credentials.json")

    static var signedIn: Bool { FileManager.default.fileExists(atPath: adcFile.path) }
    static var isConfigured: Bool { signedIn && executable != nil && (try? Endpoint.current()) != nil }

    static var executable: String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let usual = ["/opt/homebrew/bin/gcloud", "/usr/local/bin/gcloud", "\(home)/google-cloud-sdk/bin/gcloud"]
        let configured = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .filter { $0.hasPrefix("/") }
            .map { "\($0)/gcloud" }
        return (usual + configured).first(where: FileManager.default.isExecutableFile(atPath:))
    }

    struct Endpoint {
        let project: String
        let location: String

        static func current() throws -> Endpoint {
            let defaults = UserDefaults.standard
            return try Endpoint(project: defaults.string(forKey: PrefKey.googleCloudProject) ?? "",
                                location: defaults.string(forKey: PrefKey.googleCloudLocation) ?? defaultLocation)
        }

        init(project: String, location: String) throws {
            let project = project.trimmingCharacters(in: .whitespacesAndNewlines)
            let location = location.trimmingCharacters(in: .whitespacesAndNewlines)
            guard project.range(of: #"^([a-z][a-z0-9-]{4,28}[a-z0-9]|[0-9]{1,20})$"#, options: .regularExpression) != nil else {
                throw AIError.stream("Enter a Google Cloud project ID or number in Settings → Providers.")
            }
            guard location.range(of: #"^[a-z][a-z0-9-]{0,39}$"#, options: .regularExpression) != nil else {
                throw AIError.stream("Enter a Google Cloud location such as global or us-east5.")
            }
            self.project = project
            self.location = location
        }

        private var baseURL: URL {
            let host = location == "global" ? "aiplatform.googleapis.com" : "\(location)-aiplatform.googleapis.com"
            return URL(string: "https://\(host)/v1/projects/\(project)/locations/\(location)")!
        }

        var geminiURL: URL { baseURL.appending(path: "endpoints/openapi/chat/completions") }

        func claudeURL(model: String, streaming: Bool) throws -> URL {
            guard model.range(of: #"^claude-[a-z0-9][a-z0-9.@-]*$"#, options: .regularExpression) != nil else {
                throw AIError.stream("Enter a Claude model ID from Google Cloud Model Garden.")
            }
            let method = streaming ? "streamRawPredict" : "rawPredict"
            return baseURL.appending(path: "publishers/anthropic/models/\(model):\(method)")
        }

        func request(url: URL, token: String, body: [String: Any]) throws -> URLRequest {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 600
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue(project, forHTTPHeaderField: "X-Goog-User-Project")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            return request
        }
    }
}

@MainActor @Observable
final class GoogleCloudConnection {
    static let shared = GoogleCloudConnection()
    private(set) var signedIn = GoogleCloudConfig.signedIn
    private(set) var busy = false
    private(set) var message: String?
    private var tokenTask: Task<String, Error>?

    func connect() async {
        guard !busy else { return }
        busy = true
        message = nil
        defer { busy = false; signedIn = GoogleCloudConfig.signedIn }
        do {
            _ = try GoogleCloudConfig.Endpoint.current()
            _ = try await run(["auth", "application-default", "login", "--disable-quota-project", "--quiet"], timeout: 300)
            guard GoogleCloudConfig.signedIn else { throw AIError.stream("Google Cloud did not finish sign-in.") }
            message = "Google Cloud connected. Enable and test the providers you want to use."
        } catch {
            message = AIError.describe(error)
        }
    }

    func disconnect() async {
        guard !busy, GoogleCloudConfig.signedIn else { return }
        busy = true
        defer { busy = false; signedIn = GoogleCloudConfig.signedIn }
        do {
            if let tokenTask { _ = try? await tokenTask.value }
            _ = try await run(["auth", "application-default", "revoke", "--quiet"])
            guard !GoogleCloudConfig.signedIn else { throw AIError.stream("Google Cloud did not finish signing out.") }
            message = "Signed out of Google Cloud."
        } catch {
            message = AIError.describe(error)
        }
    }

    func accessToken() async throws -> String {
        guard !busy, GoogleCloudConfig.signedIn else {
            throw AIError.stream("Sign in to Google Cloud in Settings → Providers.")
        }
        let task: Task<String, Error>
        if let tokenTask {
            task = tokenTask
        } else {
            task = Task {
                defer { tokenTask = nil }
                let token = try await run(["auth", "application-default", "print-access-token", "--quiet"])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !token.isEmpty, token.utf8.count < 16_384, !token.contains(where: \.isWhitespace) else {
                    throw AIError.stream("Google Cloud returned an invalid access token. Sign in again.")
                }
                return token
            }
            tokenTask = task
        }
        let token = try await task.value
        try Task.checkCancellation()
        guard !busy, GoogleCloudConfig.signedIn else { throw CancellationError() }
        return token
    }

    private func run(_ arguments: [String], timeout: TimeInterval = 30) async throws -> String {
        guard let executable = GoogleCloudConfig.executable else {
            throw AIError.stream("Install the Google Cloud CLI before connecting.")
        }
        let directory = GoogleCloudConfig.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // Keep the CLI from using a service account or access token inherited from the launcher.
        var environment = ProcessInfo.processInfo.environment.filter { entry in
            !entry.key.hasPrefix("CLOUDSDK_") && entry.key != "GOOGLE_APPLICATION_CREDENTIALS"
        }
        environment["CLOUDSDK_CONFIG"] = directory.path
        environment["CLOUDSDK_CORE_LOG_HTTP"] = "false"
        environment["CLOUDSDK_CORE_DISABLE_FILE_LOGGING"] = "true"
        let result = await Shell.run(executable, arguments, timeout: timeout, environment: environment)
        if result.timedOut { throw AIError.stream("The Google Cloud CLI timed out. Try again.") }
        guard result.ok else {
            // CLI output may contain credentials or browser sign-in details.
            throw AIError.stream("The Google Cloud CLI could not complete authentication. Check the CLI installation and sign in again.")
        }
        return result.stdout
    }
}
