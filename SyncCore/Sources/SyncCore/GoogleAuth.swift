import CryptoKit
import Foundation
import Security

/// OAuth for an iOS-type Google client: PKCE, custom URL scheme redirect, no client secret.
/// The interactive browser step lives in the app (ASWebAuthenticationSession); this does the rest.
public actor GoogleAuth {
    public struct Config: Sendable {
        public var clientID: String
        public var scope = "https://www.googleapis.com/auth/tasks"

        public init(clientID: String) {
            self.clientID = clientID
        }

        /// "123-abc.apps.googleusercontent.com" → "com.googleusercontent.apps.123-abc"
        public var callbackScheme: String {
            clientID.split(separator: ".").reversed().joined(separator: ".")
        }

        public var redirectURI: String { "\(callbackScheme):/oauth2redirect" }

        /// Reads the `GoogleClientID` key from the app's Info.plist.
        public static func fromMainBundle() -> Config? {
            guard let id = Bundle.main.object(forInfoDictionaryKey: "GoogleClientID") as? String,
                  id.hasSuffix(".apps.googleusercontent.com") else { return nil }
            return Config(clientID: id)
        }
    }

    public struct AuthRequest: Sendable {
        public let url: URL
        public let callbackScheme: String
        let verifier: String
        let state: String
    }

    public enum AuthError: LocalizedError {
        case notConfigured
        case notSignedIn
        case reauthRequired
        case badCallback(String)
        case tokenEndpoint(String)

        public var errorDescription: String? {
            switch self {
            case .notConfigured: return "GOOGLE_CLIENT_ID isn't set in Config.xcconfig."
            case .notSignedIn: return "Not signed in to Google."
            case .reauthRequired: return "Google sign-in expired. Sign in again."
            case let .badCallback(s): return "Sign-in failed: \(s)"
            case let .tokenEndpoint(s): return "Google token error: \(s)"
            }
        }
    }

    public static let shared = GoogleAuth()

    private let keychain = Keychain(service: "GTasksSync.google")
    private var accessToken: String?
    private var accessTokenExpiry = Date.distantPast
    private var refreshTask: Task<String, Error>?

    public nonisolated var isSignedIn: Bool {
        Keychain(service: "GTasksSync.google").read("refresh_token") != nil
    }

    public func makeAuthRequest(config: Config) -> AuthRequest {
        let verifier = Self.randomURLSafe(32)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        let state = Self.randomURLSafe(16)
        var c = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        c.queryItems = [
            .init(name: "client_id", value: config.clientID),
            .init(name: "redirect_uri", value: config.redirectURI),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: config.scope),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "state", value: state),
        ]
        return AuthRequest(url: c.url!, callbackScheme: config.callbackScheme, verifier: verifier, state: state)
    }

    /// Finishes sign-in with the URL the browser redirected to.
    public func completeSignIn(callback: URL, request: AuthRequest, config: Config) async throws {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        if let error = value("error") { throw AuthError.badCallback(error) }
        guard value("state") == request.state else { throw AuthError.badCallback("state mismatch") }
        guard let code = value("code") else { throw AuthError.badCallback("no code") }

        let json = try await tokenRequest([
            "client_id": config.clientID,
            "code": code,
            "code_verifier": request.verifier,
            "grant_type": "authorization_code",
            "redirect_uri": config.redirectURI,
        ])
        guard let refresh = json["refresh_token"] as? String else {
            throw AuthError.tokenEndpoint("no refresh token returned")
        }
        keychain.write("refresh_token", refresh)
        try store(json)
    }

    /// A valid access token, refreshing it if needed. Concurrent callers share one refresh.
    public func accessToken(config: Config, forceRefresh: Bool = false) async throws -> String {
        if !forceRefresh, let accessToken, accessTokenExpiry > Date().addingTimeInterval(60) {
            return accessToken
        }
        if let refreshTask { return try await refreshTask.value }
        guard let refresh = keychain.read("refresh_token") else { throw AuthError.notSignedIn }

        let task = Task<String, Error> {
            do {
                let json = try await self.tokenRequest([
                    "client_id": config.clientID,
                    "refresh_token": refresh,
                    "grant_type": "refresh_token",
                ])
                return try self.store(json)
            } catch AuthError.tokenEndpoint(let message) where message.contains("invalid_grant") {
                // Revoked, or expired (apps left in Google's "Testing" mode expire after 7 days).
                self.signOutLocally()
                throw AuthError.reauthRequired
            }
        }
        refreshTask = task
        defer { refreshTask = nil }
        return try await task.value
    }

    public func signOut() async {
        if let refresh = keychain.read("refresh_token") {
            var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/revoke")!)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = "token=\(refresh)".data(using: .utf8)
            _ = try? await URLSession.shared.data(for: request)
        }
        signOutLocally()
    }

    private func signOutLocally() {
        keychain.delete("refresh_token")
        accessToken = nil
        accessTokenExpiry = .distantPast
    }

    @discardableResult
    private func store(_ json: [String: Any]) throws -> String {
        guard let token = json["access_token"] as? String else { throw AuthError.tokenEndpoint("no access token") }
        accessToken = token
        accessTokenExpiry = Date().addingTimeInterval(json["expires_in"] as? Double ?? 3000)
        return token
    }

    private func tokenRequest(_ params: [String: String]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        request.httpBody = params
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.value)" }
            .joined(separator: "&")
            .data(using: .utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            let error = json["error"] as? String ?? "unknown"
            let description = json["error_description"] as? String ?? ""
            throw AuthError.tokenEndpoint("\(error) \(description)")
        }
        return json
    }

    private static func randomURLSafe(_ bytes: Int) -> String {
        var data = Data(count: bytes)
        _ = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, bytes, $0.baseAddress!) }
        return data.base64URL
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Minimal Keychain wrapper. Items stay readable after first unlock so background syncs work.
struct Keychain {
    let service: String

    private func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: key]
    }

    func read(_ key: String) -> String? {
        var q = query(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func write(_ key: String, _ value: String) {
        delete(key)
        var q = query(key)
        q[kSecValueData as String] = Data(value.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }

    func delete(_ key: String) {
        SecItemDelete(query(key) as CFDictionary)
    }
}
