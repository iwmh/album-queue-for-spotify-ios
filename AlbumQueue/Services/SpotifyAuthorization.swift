import AuthenticationServices
import CryptoKit
import Foundation
import os
import Security
import UIKit

struct AppConfiguration: Sendable {
    let clientID: String
    let redirectURI: URL?
    let musicBrainzAgent: String?

    init(bundle: Bundle = .main) {
        clientID = bundle.object(forInfoDictionaryKey: "SpotifyClientID") as? String ?? ""
        let host = bundle.object(forInfoDictionaryKey: "SpotifyRedirectHost") as? String ?? ""
        let path = bundle.object(forInfoDictionaryKey: "SpotifyRedirectPath") as? String ?? ""
        var redirect = URLComponents()
        redirect.scheme = "https"
        redirect.host = host
        redirect.path = path
        redirectURI = !host.isEmpty && host != "auth.example.com" && path.hasPrefix("/") && path.count > 1
            && redirect.url?.host == host ? redirect.url : nil

        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let contact = bundle.object(forInfoDictionaryKey: "MusicBrainzContact") as? String ?? ""
        if !contact.isEmpty && !contact.contains("example.com") && !contact.contains(where: \.isNewline)
            && (contact.contains("@") || URL(string: contact)?.scheme == "https") {
            musicBrainzAgent = "AlbumQueue/\(version) (\(contact))"
        } else {
            musicBrainzAgent = nil
        }
    }
}

@MainActor
final class SpotifyAuthorization: SpotifySigningIn {
    private let configuration: AppConfiguration
    private let credentials: SpotifyCredentials
    private var session: ASWebAuthenticationSession?

    init(configuration: AppConfiguration, credentials: SpotifyCredentials) {
        self.configuration = configuration
        self.credentials = credentials
    }

    func signIn() async throws -> Bool {
        guard configuration.clientID.isSpotifyID, configuration.clientID != "YOUR_SPOTIFY_CLIENT_ID",
              let redirect = configuration.redirectURI, let host = redirect.host
        else { throw AppError.configuration("SpotifyのClient IDとHTTPSコールバックをConfiguration/Local.xcconfigに設定してください。") }
        let redirectPath = redirect.path(percentEncoded: false)
        guard session == nil else { return false }
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .filter({ $0.activationState == .foregroundActive }).compactMap(\.keyWindow).first
        else { throw AppError.authorization("アプリを前面にしてログインし直してください。") }

        let verifier = try randomString()
        let state = try randomString()
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        var authorization = URLComponents(string: "https://accounts.spotify.com/authorize")!
        authorization.queryItems = [
            .init(name: "client_id", value: configuration.clientID),
            .init(name: "response_type", value: "code"),
            .init(name: "redirect_uri", value: redirect.absoluteString),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "code_challenge", value: challenge),
            .init(name: "state", value: state),
            .init(name: "scope", value: SpotifyCredentials.scopes.joined(separator: " "))
        ]

        let presentation = AuthenticationWindow(window)
        defer {
            withExtendedLifetime(presentation) {}
            session = nil
        }
        let callback: URL? = try await withCheckedThrowingContinuation { continuation in
            let pending = OSAllocatedUnfairLock(initialState: Optional(continuation))
            let finish: @Sendable (Result<URL?, any Error>) -> Void = { result in
                let continuation = pending.withLock { current in
                    let previous = current
                    current = nil
                    return previous
                }
                continuation?.resume(with: result)
            }
            let session = ASWebAuthenticationSession(url: authorization.url!,
                callback: .https(host: host, path: redirectPath)) { url, error in
                if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                    finish(.success(nil))
                } else if error != nil {
                    finish(.failure(AppError.authorization("Spotifyの認証画面を完了できませんでした。HTTPSコールバックとAssociated Domainsを確認してください。")))
                } else {
                    finish(.success(url))
                }
            }
            session.presentationContextProvider = presentation
            session.prefersEphemeralWebBrowserSession = true
            self.session = session
            if !session.start() {
                finish(.failure(AppError.authorization("Spotifyの認証画面を開けませんでした。")))
            }
        }

        guard let callback else { return false }
        guard callback.scheme == "https", callback.host == host, callback.path(percentEncoded: false) == redirectPath,
              callback.port == redirect.port, callback.user == nil, callback.password == nil,
              let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems,
              items.filter({ $0.name == "state" }).map(\.value) == [state]
        else { throw AppError.authorization("認証の照合に失敗しました。Spotifyへのログインをやり直してください。") }

        if items.contains(where: { $0.name == "error" && $0.value == "access_denied" }) { return false }
        let codes = items.filter { $0.name == "code" }
        guard codes.count == 1, let code = codes.first?.value, !code.isEmpty,
              !items.contains(where: { $0.name == "error" })
        else { throw AppError.authorization("Spotifyの認証コードを取得できませんでした。") }

        try await credentials.exchange(code: code, verifier: verifier, redirect: redirect)
        return true
    }

    nonisolated func signOut() async throws { try await credentials.clear() }

    private func randomString() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess
        else { throw AppError.authorization("Spotify認証用の乱数を生成できませんでした。") }
        return Data(bytes).base64URL
    }
}

@MainActor
private final class AuthenticationWindow: NSObject, ASWebAuthenticationPresentationContextProviding {
    private let window: UIWindow

    init(_ window: UIWindow) { self.window = window }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        window
    }
}

actor SpotifyCredentials: SpotifyAccess {
    static let scopes = ["playlist-read-private", "playlist-read-collaborative",
                         "playlist-modify-private", "playlist-modify-public",
                         "user-read-playback-state", "user-modify-playback-state"]

    private let clientID: String
    private let transport: any HTTPTransport
    private let storage: KeychainTokens
    private let rateLimit = RateLimit()
    private var current: OAuthTokens?
    private var loaded = false
    private var refresh: Task<String, Error>?
    private var generation = 0

    init(clientID: String, transport: any HTTPTransport, service: String) {
        self.clientID = clientID
        self.transport = transport
        storage = KeychainTokens(service: service, clientID: clientID)
    }

    func accessToken(rejecting rejected: String?) async throws -> String {
        if let refresh { return try await refresh.value }
        if !loaded {
            current = try storage.load()
            loaded = true
        }
        // Granting new scopes requires authorization, even when a cached token is still valid.
        guard let current, let scopes = current.scopes, scopes.isSuperset(of: Self.scopes)
        else { throw AppError.signInRequired }
        if current.expiration.timeIntervalSinceNow > 30 && current.accessToken != rejected {
            return current.accessToken
        }
        let generation = self.generation
        let refresh = Task {
            defer { if generation == self.generation { self.refresh = nil } }
            return try await self.performRefresh(current, generation: generation)
        }
        self.refresh = refresh
        return try await refresh.value
    }

    func invalidate(rejected: String) throws {
        if current?.accessToken == rejected && refresh == nil { try clear() }
    }

    func allowManualRetry() async { await rateLimit.allowManualRetry() }

    func exchange(code: String, verifier: String, redirect: URL) async throws {
        let generation = self.generation
        await rateLimit.allowManualRetry()
        let response = try await request([
            ("grant_type", "authorization_code"), ("code", code),
            ("redirect_uri", redirect.absoluteString), ("code_verifier", verifier)
        ])
        guard generation == self.generation else { throw CancellationError() }
        guard let refreshToken = response.refresh_token else { throw AppError.invalidResponse }
        let scopes = response.grantedScopes ?? Set(Self.scopes)
        guard scopes.isSuperset(of: Self.scopes) else {
            throw AppError.authorization("Spotifyでプレイリストと再生に必要な権限を許可してから、もう一度ログインしてください。")
        }
        try persist(response, refreshToken: refreshToken, scopes: scopes)
        self.generation += 1
        refresh?.cancel()
        refresh = nil
    }

    func clear() throws {
        try storage.delete()
        generation += 1
        refresh?.cancel()
        refresh = nil
        current = nil
        loaded = true
    }

    private func performRefresh(_ old: OAuthTokens, generation: Int) async throws -> String {
        do {
            let response = try await request([("grant_type", "refresh_token"), ("refresh_token", old.refreshToken)])
            guard generation == self.generation else { throw CancellationError() }
            let scopes = response.grantedScopes ?? old.scopes ?? []
            guard scopes.isSuperset(of: Self.scopes) else { throw AppError.signInRequired }
            try persist(response, refreshToken: response.refresh_token ?? old.refreshToken, scopes: scopes)
            return response.access_token
        } catch OAuthError.invalidGrant {
            guard generation == self.generation else { throw CancellationError() }
            try clear()
            throw AppError.signInRequired
        }
    }

    private func persist(_ response: OAuthResponse, refreshToken: String, scopes: Set<String>) throws {
        guard !response.access_token.isEmpty, !refreshToken.isEmpty, response.expires_in > 0
        else { throw AppError.invalidResponse }
        let tokens = OAuthTokens(accessToken: response.access_token, refreshToken: refreshToken,
                                 expiration: .now.addingTimeInterval(response.expires_in), scopes: scopes)
        try storage.save(tokens)
        current = tokens
        loaded = true
    }

    private func request(_ fields: [(String, String)]) async throws -> OAuthResponse {
        var request = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
        request.timeoutInterval = 20
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        request.httpBody = Data((fields + [("client_id", clientID)]).map { name, value in
            name + "=" + value.addingPercentEncoding(withAllowedCharacters: allowed)!
        }.joined(separator: "&").utf8)

        for attempt in 0...1 {
            try await rateLimit.check()
            let (data, response) = try await transport.send(request)
            if response.statusCode == 429 {
                let seconds = retryAfter(response)
                if attempt == 0, let seconds, seconds <= 5 {
                    _ = await rateLimit.limited(seconds: seconds)
                    try await Task.sleep(for: .seconds(seconds))
                    await rateLimit.allowManualRetry()
                    continue
                }
                throw await rateLimit.limited(seconds: seconds)
            }
            if response.statusCode == 400,
               (try? JSONDecoder().decode(OAuthFailure.self, from: data).error) == "invalid_grant" {
                if fields.first?.1 == "refresh_token" { throw OAuthError.invalidGrant }
                throw AppError.authorization("認証コードが失効しました。Spotifyへのログインをやり直してください。")
            }
            if response.statusCode == 403 { throw AppError.forbidden }
            guard (200...299).contains(response.statusCode) else { throw AppError.http(response.statusCode) }
            do { return try JSONDecoder().decode(OAuthResponse.self, from: data) }
            catch { throw AppError.invalidResponse }
        }
        throw AppError.invalidResponse
    }
}

private enum OAuthError: Error { case invalidGrant }
private struct OAuthFailure: Decodable { let error: String }
private struct OAuthResponse: Decodable {
    let access_token: String
    let refresh_token: String?
    let expires_in: TimeInterval
    let scope: String?

    var grantedScopes: Set<String>? {
        scope.map { Set($0.split(separator: " ").map(String.init)) }
    }
}
private struct OAuthTokens: Codable {
    let accessToken: String
    let refreshToken: String
    let expiration: Date
    let scopes: Set<String>?
}

private struct KeychainTokens {
    let service: String
    let clientID: String

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: clientID, kSecUseDataProtectionKeychain as String: true]
    }

    func load() throws -> OAuthTokens? {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw failure(status) }
        return try JSONDecoder().decode(OAuthTokens.self, from: data)
    }

    func save(_ tokens: OAuthTokens) throws {
        let data = try JSONEncoder().encode(tokens)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw failure(status) }
    }

    func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw failure(status) }
    }

    private func failure(_ status: OSStatus) -> AppError {
        .authorization("Keychainの認証情報にアクセスできませんでした（\(status)）。")
    }
}

private extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
