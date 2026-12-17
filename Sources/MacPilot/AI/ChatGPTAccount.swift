import AppKit
import Foundation
import Observation
import Security

/// OpenAI's public-client sign-in for locally hosted apps. Only profile labels and IDs are in preferences.
@MainActor @Observable
final class ChatGPTAccount {
    struct Profile: Codable, Identifiable, Equatable {
        let id: String
        let subject: String
        let email: String?
        let number: Int
        let needsPlanConsent: Bool?

        var label: String { "\(email ?? "ChatGPT account") · \(number)" }
        var keychainAccount: String { "chatgpt-plan.\(id)" }
    }

    private struct Session: Codable {
        let accessToken: String
        let refreshToken: String
        let idToken: String
        let expiry: Date
    }

    static let shared = ChatGPTAccount()
    nonisolated static let usageURL = URL(string: "https://chatgpt.com/settings/usage")!
    private nonisolated static let activeKey = "chatgptPlan.activeAccount"
    private static let profilesKey = "chatgptPlan.profiles"
    private static let hostKey = "chatgptPlan.host"
    private static let confirmationKey = "chatgptPlan.didConfirmUsage"
    private static let resource = "https://api.openai.com/v1"
    private static let issuer = "https://auth.openai.com"
    private static let callbackPath = "/auth/callback"
    private static let scopes = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
    private static let registrationID = "dynamic_agent_client"

    private(set) var profiles = (UserDefaults.standard.data(forKey: profilesKey)
        .flatMap { try? JSONDecoder().decode([Profile].self, from: $0) }) ?? []
    private(set) var activeID = UserDefaults.standard.string(forKey: activeKey)
    private(set) var busy = false
    private(set) var signingIn = false
    private(set) var status: String?
    var showWelcome = false
    private var refreshes: [String: Task<Session, Error>] = [:]
    private var generation = 0

    var activeProfile: Profile? { profiles.first { $0.id == activeID } }
    var isConnected: Bool { activeProfile != nil && Self.hasCredentials }

    nonisolated static var activeRegistration: String? { UserDefaults.standard.string(forKey: activeKey) }

    nonisolated static var hasCredentials: Bool {
        guard let id = activeRegistration else { return false }
        return KeychainStore.exists(account: "chatgpt-plan.\(id)")
    }

    func connect(_ profile: Profile? = nil) async {
        guard !busy else { return }
        busy = true
        signingIn = true
        status = nil
        defer { busy = false; signingIn = false }
        do {
            if let profile, let refresh = refreshes[profile.id] { _ = try? await refresh.value }
            let session = profile.flatMap(Self.load)
            let verifier = PKCE.verifier()
            let state = PKCE.verifier()
            let nonce = PKCE.verifier()
            let receiver = LoopbackReceiver(path: Self.callbackPath, state: state, serviceName: "ChatGPT")
            var redirect = ""
            let callback = try await receiver.waitForRedirect(timeout: 300) { port in
                redirect = "http://127.0.0.1:\(port)\(Self.callbackPath)"
                var fields = [
                    "client_id": profile?.id ?? Self.registrationID,
                    "response_type": "code", "redirect_uri": redirect, "scope": Self.scopes,
                    "resource": Self.resource, "ext_agent_host_id": Self.hostID(),
                    "state": state, "nonce": nonce,
                    "code_challenge": PKCE.challenge(for: verifier), "code_challenge_method": "S256"
                ]
                if profile == nil { fields["agent_name_hint"] = "MacPilot" }
                if let hint = session?.idToken { fields["id_token_hint"] = hint }
                if profile?.needsPlanConsent == true { fields["prompt"] = "consent" }
                var url = URLComponents(string: Self.issuer + "/api/accounts/authorize")!
                url.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
                return url.url.map { NSWorkspace.shared.open($0) } ?? false
            }
            try Task.checkCancellation()
            if callback["error"] != nil {
                throw AIError.stream("ChatGPT sign-in was declined. Allow plan usage to connect MacPilot.")
            }
            guard callback["iss"] == nil || callback["iss"] == Self.issuer,
                  let code = callback["code"], !code.isEmpty,
                  let clientID = callback["client_id"] ?? profile?.id,
                  !clientID.isEmpty, clientID != Self.registrationID, profile == nil || profile?.id == clientID else {
                throw AIError.stream("OpenAI did not complete the ChatGPT registration. Try signing in again.")
            }
            let tokens = try await Self.exchange([
                "grant_type": "authorization_code", "client_id": clientID,
                "code": code, "redirect_uri": redirect, "code_verifier": verifier
            ])
            guard let idToken = tokens.idToken else { throw AIError.invalidResponse }
            let identity = try await Self.verifyIdentity(idToken, clientID: clientID, nonce: nonce)
            try Task.checkCancellation()
            let saved = profiles.first { $0.id == clientID }
            guard saved == nil || saved?.subject == identity.subject else {
                throw AIError.stream("This ChatGPT account differs from the saved registration.")
            }
            let newProfile = Profile(id: clientID, subject: identity.subject, email: identity.email,
                                     number: saved?.number ?? ((profiles.map(\.number).max() ?? 0) + 1),
                                     needsPlanConsent: !tokens.allowsPlan)
            if tokens.allowsPlan {
                try Self.save(tokens.session(idToken: idToken), for: newProfile)
            }
            if let index = profiles.firstIndex(where: { $0.id == clientID }) {
                profiles[index] = newProfile
            } else {
                profiles.append(newProfile)
            }
            UserDefaults.standard.set(try JSONEncoder().encode(profiles), forKey: Self.profilesKey)
            if tokens.allowsPlan {
                activate(newProfile)
            } else {
                status = "This account is saved. Enable ChatGPT plan usage when you reconnect."
            }
        } catch is CancellationError {
            status = "ChatGPT sign-in canceled."
        } catch {
            status = AIError.describe(error)
        }
    }

    func select(_ profile: Profile) async {
        guard !busy, profiles.contains(profile) else { return }
        if KeychainStore.exists(account: profile.keychainAccount) {
            activate(profile)
        } else {
            await connect(profile)
        }
    }

    private func activate(_ profile: Profile) {
        if activeID != profile.id { Prefs.setCachedModels([], for: .chatGPT) }
        generation += 1
        activeID = profile.id
        UserDefaults.standard.set(profile.id, forKey: Self.activeKey)
        UserDefaults.standard.set(true, forKey: PrefKey.enabled(.chatGPT))
        status = nil
        if !UserDefaults.standard.bool(forKey: Self.confirmationKey) {
            UserDefaults.standard.set(true, forKey: Self.confirmationKey)
            showWelcome = true
        }
    }

    func disconnect() async {
        guard !busy, let profile = activeProfile else { return }
        busy = true
        defer { busy = false }
        if let refresh = refreshes[profile.id] { _ = try? await refresh.value }
        var revoked = true
        if let session = Self.load(profile) {
            revoked = await Self.revoke(session.refreshToken, clientID: profile.id)
        }
        do {
            try KeychainStore.delete(account: profile.keychainAccount)
            generation += 1
            activeID = nil
            UserDefaults.standard.removeObject(forKey: Self.activeKey)
            UserDefaults.standard.set(false, forKey: PrefKey.enabled(.chatGPT))
            Prefs.setCachedModels([], for: .chatGPT)
            status = revoked ? "Signed out of MacPilot." :
                "Signed out of MacPilot. OpenAI did not confirm revocation. You can disconnect MacPilot in ChatGPT settings."
        } catch {
            status = AIError.describe(error)
        }
    }

    func accessToken() async throws -> String {
        guard !busy, let profile = activeProfile, let session = Self.load(profile) else {
            throw AIError.missingKey(.chatGPT)
        }
        let requestGeneration = generation
        if session.expiry.timeIntervalSinceNow > 60 { return session.accessToken }
        let task: Task<Session, Error>
        if let pending = refreshes[profile.id] {
            task = pending
        } else {
            task = Task {
                defer { refreshes[profile.id] = nil }
                do {
                    let response = try await Self.exchange([
                        "grant_type": "refresh_token", "client_id": profile.id, "refresh_token": session.refreshToken
                    ])
                    guard response.scope == nil || response.allowsPlan else { throw SessionError.expired }
                    let replacement = try response.session(idToken: session.idToken, oldRefreshToken: session.refreshToken)
                    try Self.save(replacement, for: profile)
                    return replacement
                } catch SessionError.expired {
                    try KeychainStore.delete(account: profile.keychainAccount)
                    if activeID == profile.id { status = SessionError.expired.localizedDescription }
                    throw SessionError.expired
                }
            }
            refreshes[profile.id] = task
        }
        let replacement = try await task.value
        guard generation == requestGeneration, !busy else { throw CancellationError() }
        return replacement.accessToken
    }

    private static func hostID() -> String {
        let defaults = UserDefaults.standard
        if let saved = defaults.string(forKey: hostKey) { return saved }
        let id = "urn:uuid:" + UUID().uuidString.lowercased()
        defaults.set(id, forKey: hostKey)
        return id
    }

    private static func load(_ profile: Profile) -> Session? {
        guard let value = KeychainStore.read(account: profile.keychainAccount) else { return nil }
        return try? JSONDecoder().decode(Session.self, from: Data(value.utf8))
    }

    private static func save(_ session: Session, for profile: Profile) throws {
        let data = try JSONEncoder().encode(session)
        try KeychainStore.save(String(decoding: data, as: UTF8.self), account: profile.keychainAccount,
                               label: "MacPilot ChatGPT session")
    }

    private enum SessionError: LocalizedError {
        case expired
        var errorDescription: String? { "Your ChatGPT session expired. Reconnect in Settings → Providers." }
    }

    private struct TokenResponse: Decodable {
        let accessToken: String
        let refreshToken: String?
        let idToken: String?
        let expiresIn: Double
        let tokenType: String
        let scope: String?

        var allowsPlan: Bool {
            let granted = Set((scope ?? "").split(separator: " ").map(String.init))
            return Set(["chatgpt.tokens.use.direct", "resource.invoke"]).isSubset(of: granted)
        }

        func session(idToken: String, oldRefreshToken: String? = nil) throws -> Session {
            guard let refresh = refreshToken ?? oldRefreshToken, !refresh.isEmpty else { throw AIError.invalidResponse }
            return Session(accessToken: accessToken, refreshToken: refresh, idToken: idToken,
                           expiry: Date().addingTimeInterval(expiresIn))
        }
    }

    private static func exchange(_ fields: [String: String]) async throws -> TokenResponse {
        let (data, response) = try await HTTPSupport.session.data(for: formRequest("token", fields.merging(["resource": resource]) { value, _ in value }))
        guard let http = response as? HTTPURLResponse else { throw AIError.invalidResponse }
        if http.statusCode >= 500 { throw AIError.stream("ChatGPT sign-in is temporarily unavailable. Try again.") }
        guard http.statusCode == 200 else {
            let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let error = body?["error"] as? String ?? (body?["error"] as? [String: Any])?["code"] as? String
            let expired = ["invalid_grant", "invalid_refresh_token", "token_expired",
                           "refresh_token_expired", "refresh_token_invalidated", "refresh_token_reused"]
            if fields["grant_type"] == "refresh_token", let error, expired.contains(error) {
                throw SessionError.expired
            }
            throw AIError.stream("ChatGPT authorization expired or failed. Reconnect in Settings → Providers.")
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let tokens = try decoder.decode(TokenResponse.self, from: data)
        guard tokens.tokenType.caseInsensitiveCompare("Bearer") == .orderedSame,
              !tokens.accessToken.isEmpty, tokens.expiresIn.isFinite, tokens.expiresIn > 0 else {
            throw AIError.invalidResponse
        }
        return tokens
    }

    private static func formRequest(_ endpoint: String, _ fields: [String: String]) -> URLRequest {
        var request = URLRequest(url: URL(string: issuer + "/api/accounts/oauth/" + endpoint)!)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = FormEncoding.encode(fields)
        return request
    }

    private static func revoke(_ token: String, clientID: String) async -> Bool {
        let request = formRequest("revoke", ["token": token, "token_type_hint": "refresh_token", "client_id": clientID])
        for attempt in 0..<2 {
            do {
                let (_, response) = try await HTTPSupport.session.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 200 { return true }
                if (400..<500).contains(status) { return false }
            } catch is CancellationError {
                return false
            } catch {
                // Retry a connection failure once while the rotating token is still available.
            }
            if attempt == 0 { try? await Task.sleep(for: .seconds(1)) }
        }
        return false
    }

    private static func verifyIdentity(_ token: String, clientID: String, nonce: String) async throws -> (subject: String, email: String?) {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let header = json(parts[0]), header["alg"] as? String == "RS256",
              let keyID = header["kid"] as? String, let signature = decode(parts[2]) else {
            throw AIError.invalidResponse
        }
        let url = URL(string: issuer + "/.well-known/jwks.json")!
        let (data, response) = try await HTTPSupport.session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let jwks = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let keys = jwks["keys"] as? [[String: Any]],
              let jwk = keys.first(where: { $0["kid"] as? String == keyID && $0["kty"] as? String == "RSA" }),
              let n = jwk["n"] as? String, let e = jwk["e"] as? String,
              let modulus = decode(n[...]), let exponent = decode(e[...]) else { throw AIError.invalidResponse }
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
        let publicKey = der(0x30, derInteger(modulus) + derInteger(exponent))
        guard let key = SecKeyCreateWithData(publicKey as CFData, attributes, nil),
              SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256,
                                    Data("\(parts[0]).\(parts[1])".utf8) as CFData, signature as CFData, nil),
              let claims = json(parts[1]), claims["iss"] as? String == issuer,
              claims["nonce"] as? String == nonce,
              let expiry = claims["exp"] as? Double, expiry > Date().timeIntervalSince1970,
              let subject = claims["sub"] as? String, !subject.isEmpty else { throw AIError.invalidResponse }
        let audience = (claims["aud"] as? [String]) ?? (claims["aud"] as? String).map { [$0] } ?? []
        let authorizedParty = claims["azp"] as? String
        guard audience.contains(clientID), authorizedParty == nil || authorizedParty == clientID,
              audience.count == 1 || authorizedParty == clientID else { throw AIError.invalidResponse }
        return (subject, claims["email_verified"] as? Bool == true ? claims["email"] as? String : nil)
    }

    private static func decode(_ value: Substring) -> Data? {
        let base64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = (4 - base64.count % 4) % 4
        return Data(base64Encoded: base64 + String(repeating: "=", count: padding))
    }

    private static func json(_ segment: Substring) -> [String: Any]? {
        guard let data = decode(segment) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func derInteger(_ value: Data) -> Data {
        var bytes = Data(value.drop(while: { $0 == 0 }))
        if bytes.isEmpty || bytes[0] >= 128 { bytes.insert(0, at: 0) }
        return der(0x02, bytes)
    }

    private static func der(_ tag: UInt8, _ bytes: Data) -> Data {
        var length = bytes.count
        if length < 128 { return Data([tag, UInt8(length)]) + bytes }
        var encoded: [UInt8] = []
        while length > 0 {
            encoded.insert(UInt8(length & 255), at: 0)
            length >>= 8
        }
        return Data([tag, 0x80 | UInt8(encoded.count)] + encoded) + bytes
    }
}
