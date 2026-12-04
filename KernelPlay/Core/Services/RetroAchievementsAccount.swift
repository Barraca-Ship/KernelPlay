import Foundation
import Observation

/// RetroAchievements account link.
///
/// Signs in through the official client endpoint (`dorequest.php?r=login2`) the same way
/// emulators using rcheevos do. Only the session token is kept, in the Keychain; the password
/// is sent once over HTTPS and never stored. The token is what rcheevos (`rc_client`) uses later
/// to start game sessions and award achievements while playing.
@MainActor
@Observable
public final class RetroAchievementsAccount {
    public static let shared = RetroAchievementsAccount()

    public struct Profile: Codable, Equatable, Sendable {
        public let username: String
        public let avatarURL: URL?
        public let hardcoreScore: Int
        public let softcoreScore: Int
        public let unreadMessages: Int
    }

    public enum AccountError: LocalizedError, Equatable {
        case invalidCredentials
        case server(String)
        case network(String)

        public var errorDescription: String? {
            switch self {
            case .invalidCredentials:
                return "Usuario o contraseña incorrectos."
            case .server(let message):
                return message
            case .network(let message):
                return "Sin conexión con RetroAchievements: \(message)"
            }
        }
    }

    public private(set) var profile: Profile?
    public private(set) var isWorking = false
    public private(set) var lastError: String?

    /// Hardcore mode: no savestates, rewind, cheats or slow motion; achievements count double on RA.
    public var hardcoreEnabled: Bool {
        didSet { UserDefaults.standard.set(hardcoreEnabled, forKey: Self.hardcoreKey) }
    }

    public var isLoggedIn: Bool { profile != nil && token != nil }

    /// Session token for rcheevos. Not exposed to the UI.
    var token: String? {
        SourceCredentialStore.loadSecureData(for: Self.tokenAccount).flatMap { String(data: $0, encoding: .utf8) }
    }

    private static let endpoint = URL(string: "https://retroachievements.org/dorequest.php")!
    private static let tokenAccount = "retroachievements.token"
    private static let profileKey = "ra.profile"
    private static let hardcoreKey = "ra.hardcore"

    private let session: URLSession

    private init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.httpAdditionalHeaders = ["User-Agent": Self.userAgent]
        self.session = URLSession(configuration: config)
        self.hardcoreEnabled = UserDefaults.standard.bool(forKey: Self.hardcoreKey)
        if let data = UserDefaults.standard.data(forKey: Self.profileKey),
           let cached = try? JSONDecoder().decode(Profile.self, from: data),
           SourceCredentialStore.loadSecureData(for: Self.tokenAccount) != nil {
            self.profile = cached
        }
    }

    /// RA asks clients to identify themselves: "<Emulator>/<version> (<platform>)".
    static var userAgent: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return "KernelPlay/\(version) (iOS \(os.majorVersion).\(os.minorVersion))"
    }

    // MARK: - Session

    public func login(username: String, password: String) async {
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty, !password.isEmpty else {
            lastError = "Escribe tu usuario y contraseña."
            return
        }
        await authenticate(["r": "login2", "u": user, "p": password])
    }

    /// Re-validates the stored token (refreshes score and avatar). Keeps the cached profile offline.
    public func refresh() async {
        guard let profile, let token else { return }
        await authenticate(["r": "login2", "u": profile.username, "t": token], keepOnNetworkError: true)
    }

    public func logout() {
        SourceCredentialStore.deleteSecret(for: Self.tokenAccount)
        UserDefaults.standard.removeObject(forKey: Self.profileKey)
        profile = nil
        lastError = nil
    }

    private func authenticate(_ fields: [String: String], keepOnNetworkError: Bool = false) async {
        isWorking = true
        lastError = nil
        defer { isWorking = false }

        do {
            let response = try await post(fields)
            guard response.success, let token = response.token, let user = response.user else {
                if response.code == "invalid_credentials" || response.code == "invalid_token" {
                    throw AccountError.invalidCredentials
                }
                throw AccountError.server(response.error ?? "RetroAchievements rechazó el inicio de sesión.")
            }
            SourceCredentialStore.saveSecureData(Data(token.utf8), for: Self.tokenAccount)
            let profile = Profile(
                username: user,
                avatarURL: response.avatarUrl.flatMap(URL.init(string:)),
                hardcoreScore: response.score ?? 0,
                softcoreScore: response.softcoreScore ?? 0,
                unreadMessages: response.messages ?? 0
            )
            self.profile = profile
            if let data = try? JSONEncoder().encode(profile) {
                UserDefaults.standard.set(data, forKey: Self.profileKey)
            }
        } catch let error as AccountError {
            if case .invalidCredentials = error, fields["t"] != nil {
                // Token revoked on the website: sign out locally.
                logout()
            }
            lastError = error.errorDescription
        } catch {
            if keepOnNetworkError { return }
            lastError = AccountError.network(error.localizedDescription).errorDescription
        }
    }

    // MARK: - HTTP

    private struct LoginResponse: Decodable {
        let success: Bool
        let user: String?
        let token: String?
        let avatarUrl: String?
        let score: Int?
        let softcoreScore: Int?
        let messages: Int?
        let error: String?
        let code: String?

        enum CodingKeys: String, CodingKey {
            case success = "Success"
            case user = "User"
            case token = "Token"
            case avatarUrl = "AvatarUrl"
            case score = "Score"
            case softcoreScore = "SoftcoreScore"
            case messages = "Messages"
            case error = "Error"
            case code = "Code"
        }
    }

    private func post(_ fields: [String: String]) async throws -> LoginResponse {
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formEncode(fields).data(using: .utf8)

        let (data, _) = try await session.data(for: request)
        // RA answers errors with HTTP 401/403 and a JSON body, so decode regardless of status.
        do {
            return try JSONDecoder().decode(LoginResponse.self, from: data)
        } catch {
            throw AccountError.server("Respuesta inesperada de RetroAchievements.")
        }
    }

    private static func formEncode(_ fields: [String: String]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return fields
            .sorted { $0.key < $1.key }
            .map { key, value in
                let encoded = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
                return "\(key)=\(encoded)"
            }
            .joined(separator: "&")
    }
}
