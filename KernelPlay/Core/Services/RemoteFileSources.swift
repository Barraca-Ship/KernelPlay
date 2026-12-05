import AuthenticationServices
import CryptoKit
import Foundation
import Observation
import UIKit

// MARK: - Shared browsing model

public struct RemoteFileItem: Identifiable, Hashable, Sendable {
    /// Path (WebDAV/Dropbox) or file ID (Google Drive/OneDrive).
    public let id: String
    public let name: String
    public let isFolder: Bool
    public let size: Int64?

    public var looksLikeGame: Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return ext == "zip" || ConsoleSpec.ordered.contains { $0.supportedFormats.contains(ext) }
    }
}

/// Something the "browse and import" screen can walk through.
public protocol RemoteFileBrowser: Sendable {
    var title: String { get }
    /// `nil` lists the root.
    func list(folderID: String?) async throws -> [RemoteFileItem]
    func downloadRequest(for item: RemoteFileItem) async throws -> URLRequest
}

public enum RemoteSourceError: LocalizedError {
    case notConfigured(String)
    case badResponse(Int)
    case signedOut
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .notConfigured(let name): return "\(name) no está configurado en esta compilación"
        case .badResponse(401), .badResponse(403): return "Acceso denegado. Revisa la cuenta o los permisos."
        case .badResponse(404): return "La carpeta ya no existe"
        case .badResponse(let code): return "El servidor respondió \(code)"
        case .signedOut: return "La sesión caducó. Vuelve a conectar la cuenta."
        case .cancelled: return "Inicio de sesión cancelado"
        }
    }
}

// MARK: - WebDAV (NAS, Nextcloud, ownCloud, Synology, QNAP…)

public struct WebDAVServer: Codable, Identifiable, Hashable, Sendable {
    public var id: String = UUID().uuidString
    public var name: String
    public var baseURL: URL
    public var username: String

    var keychainAccount: String { "webdav-\(id)" }
}

public struct WebDAVBrowser: RemoteFileBrowser {
    public let server: WebDAVServer
    let password: String

    public var title: String { server.name }

    public init(server: WebDAVServer, password: String) {
        self.server = server
        self.password = password
    }

    private var authorization: String? {
        guard !server.username.isEmpty else { return nil }
        let token = Data("\(server.username):\(password)".utf8).base64EncodedString()
        return "Basic \(token)"
    }

    private func absoluteURL(for href: String?) -> URL {
        guard let href, !href.isEmpty else { return server.baseURL }
        if let full = URL(string: href), full.scheme != nil { return full }
        var components = URLComponents(url: server.baseURL, resolvingAgainstBaseURL: false)
        components?.percentEncodedPath = href
        components?.query = nil
        return components?.url ?? server.baseURL
    }

    /// The server's credentials only go to the server itself. A listing can contain absolute
    /// hrefs pointing at other hosts (or at plain http); those are fetched without them.
    private func authorize(_ request: inout URLRequest) {
        guard let authorization, let url = request.url, url.isSameOrigin(as: server.baseURL) else { return }
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
    }

    public func list(folderID: String?) async throws -> [RemoteFileItem] {
        let folderURL = absoluteURL(for: folderID)
        var request = URLRequest(url: folderURL)
        request.httpMethod = "PROPFIND"
        request.timeoutInterval = 20
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        authorize(&request)
        request.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <d:propfind xmlns:d="DAV:"><d:prop><d:displayname/><d:getcontentlength/><d:resourcetype/></d:prop></d:propfind>
        """.utf8)

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 207 || status == 200 else { throw RemoteSourceError.badResponse(status) }

        let parser = WebDAVMultistatusParser()
        let entries = parser.parse(data)
        let selfPath = Self.normalized(folderURL.path)
        return entries.compactMap { entry -> RemoteFileItem? in
            let entryPath = Self.normalized(URL(string: entry.href)?.path ?? entry.href.removingPercentEncoding ?? entry.href)
            guard entryPath != selfPath else { return nil }
            let fallbackName = (entryPath as NSString).lastPathComponent
            let name = (entry.displayName?.isEmpty == false ? entry.displayName! : fallbackName)
            guard !name.hasPrefix(".") else { return nil }
            return RemoteFileItem(id: entry.href, name: name, isFolder: entry.isCollection, size: entry.contentLength)
        }
        .sorted { ($0.isFolder ? 0 : 1, $0.name.lowercased()) < ($1.isFolder ? 0 : 1, $1.name.lowercased()) }
    }

    public func downloadRequest(for item: RemoteFileItem) async throws -> URLRequest {
        var request = URLRequest(url: absoluteURL(for: item.id))
        authorize(&request)
        return request
    }

    /// Checks the address and credentials before the server is saved.
    public func testConnection() async throws {
        _ = try await list(folderID: nil)
    }

    private static func normalized(_ path: String) -> String {
        var value = path.removingPercentEncoding ?? path
        while value.count > 1 && value.hasSuffix("/") { value.removeLast() }
        return value
    }
}

private final class WebDAVMultistatusParser: NSObject, XMLParserDelegate {
    struct Entry {
        var href = ""
        var displayName: String?
        var contentLength: Int64?
        var isCollection = false
    }

    private var entries: [Entry] = []
    private var current: Entry?
    private var text = ""

    func parse(_ data: Data) -> [Entry] {
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = self
        parser.parse()
        return entries
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        text = ""
        switch elementName.lowercased() {
        case "response": current = Entry()
        case "collection": current?.isCollection = true
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName.lowercased() {
        case "href": if current?.href.isEmpty == true { current?.href = value }
        case "displayname": current?.displayName = value
        case "getcontentlength": current?.contentLength = Int64(value)
        case "response":
            if let current { entries.append(current) }
            current = nil
        default: break
        }
        text = ""
    }
}

// MARK: - Cloud drives (Google Drive, Dropbox, OneDrive)

public enum CloudDriveKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case googleDrive
    case dropbox
    case oneDrive

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .googleDrive: return "Google Drive"
        case .dropbox: return "Dropbox"
        case .oneDrive: return "OneDrive"
        }
    }

    public var systemImage: String {
        switch self {
        case .googleDrive: return "triangle.fill"
        case .dropbox: return "shippingbox.fill"
        case .oneDrive: return "cloud.fill"
        }
    }

    /// Info.plist key filled from a build setting (CI secret). Never hardcoded in the repo.
    var infoPlistKey: String {
        switch self {
        case .googleDrive: return "KPGoogleClientID"
        case .dropbox: return "KPDropboxAppKey"
        case .oneDrive: return "KPOneDriveClientID"
        }
    }

    public var clientID: String? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: infoPlistKey) as? String else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty || value.hasPrefix("$(") ? nil : value
    }

    public var isConfigured: Bool { clientID != nil }

    var keychainAccount: String { "cloud-drive-\(rawValue)" }

    struct OAuthConfig {
        let authorizeURL: URL
        let tokenURL: URL
        let scope: String?
        let redirectURI: String
        let callbackScheme: String
        let extraAuthorizeParameters: [String: String]
    }

    func oauthConfig(clientID: String) -> OAuthConfig {
        switch self {
        case .googleDrive:
            // iOS OAuth clients redirect to the reversed client ID scheme.
            let scheme = clientID.split(separator: ".").reversed().joined(separator: ".")
            return OAuthConfig(
                authorizeURL: URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!,
                tokenURL: URL(string: "https://oauth2.googleapis.com/token")!,
                scope: "https://www.googleapis.com/auth/drive.readonly https://www.googleapis.com/auth/drive.file",
                redirectURI: "\(scheme):/oauth2redirect",
                callbackScheme: scheme,
                extraAuthorizeParameters: [:]
            )
        case .dropbox:
            return OAuthConfig(
                authorizeURL: URL(string: "https://www.dropbox.com/oauth2/authorize")!,
                tokenURL: URL(string: "https://api.dropboxapi.com/oauth2/token")!,
                scope: nil,
                redirectURI: "db-\(clientID)://2/token",
                callbackScheme: "db-\(clientID)",
                extraAuthorizeParameters: ["token_access_type": "offline"]
            )
        case .oneDrive:
            let bundleID = Bundle.main.bundleIdentifier ?? "com.kernelplay.app"
            return OAuthConfig(
                authorizeURL: URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/authorize")!,
                tokenURL: URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/token")!,
                scope: "Files.ReadWrite offline_access",
                redirectURI: "msauth.\(bundleID)://auth",
                callbackScheme: "msauth.\(bundleID)",
                extraAuthorizeParameters: [:]
            )
        }
    }
}

struct CloudTokens: Codable, Sendable {
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date
}

/// Connected accounts and saved WebDAV servers.
@MainActor
@Observable
public final class RemoteSourcesStore {
    public static let shared = RemoteSourcesStore()

    public private(set) var webDAVServers: [WebDAVServer] = []
    public private(set) var connectedDrives: Set<CloudDriveKind> = []

    private let serversURL: URL
    private var authSession: ASWebAuthenticationSession?
    private let presentationProvider = AuthPresentationProvider()

    private init() {
        serversURL = StorageLayout.appDataDirectory.appendingPathComponent("webdav_servers.json")
        if let decoded = JSONFileStore.load([WebDAVServer].self, from: serversURL) {
            webDAVServers = decoded
        }
        connectedDrives = Set(CloudDriveKind.allCases.filter {
            SourceCredentialStore.loadSecureData(for: $0.keychainAccount) != nil
        })
    }

    // MARK: WebDAV

    public func addWebDAVServer(_ server: WebDAVServer, password: String) {
        SourceCredentialStore.saveSecret(password, for: server.keychainAccount)
        webDAVServers.removeAll { $0.id == server.id }
        webDAVServers.append(server)
        persistServers()
    }

    public func removeWebDAVServer(_ server: WebDAVServer) {
        SourceCredentialStore.deleteSecret(for: server.keychainAccount)
        webDAVServers.removeAll { $0.id == server.id }
        persistServers()
    }

    public func browser(for server: WebDAVServer) -> WebDAVBrowser {
        WebDAVBrowser(server: server, password: SourceCredentialStore.loadSecret(for: server.keychainAccount) ?? "")
    }

    private func persistServers() {
        if let data = try? JSONEncoder().encode(webDAVServers) {
            try? data.write(to: serversURL, options: .atomic)
        }
    }

    // MARK: Cloud drives

    public func browser(for kind: CloudDriveKind) -> CloudDriveBrowser {
        CloudDriveBrowser(kind: kind)
    }

    public func disconnect(_ kind: CloudDriveKind) {
        SourceCredentialStore.deleteSecret(for: kind.keychainAccount)
        connectedDrives.remove(kind)
    }

    /// OAuth 2 authorization code + PKCE in the system web sheet. No client secret is involved.
    public func connect(_ kind: CloudDriveKind) async throws {
        guard let clientID = kind.clientID else { throw RemoteSourceError.notConfigured(kind.displayName) }
        let config = kind.oauthConfig(clientID: clientID)
        let verifier = Self.randomURLSafeString(length: 64)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncoded()
        let state = Self.randomURLSafeString(length: 24)

        var components = URLComponents(url: config.authorizeURL, resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: config.redirectURI),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state)
        ]
        if let scope = config.scope { items.append(URLQueryItem(name: "scope", value: scope)) }
        items += config.extraAuthorizeParameters.map { URLQueryItem(name: $0.key, value: $0.value) }
        components.queryItems = items

        let callback: URL = try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(url: components.url!, callbackURLScheme: config.callbackScheme) { url, error in
                if let url {
                    continuation.resume(returning: url)
                } else if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                    continuation.resume(throwing: RemoteSourceError.cancelled)
                } else {
                    continuation.resume(throwing: error ?? RemoteSourceError.cancelled)
                }
            }
            session.presentationContextProvider = presentationProvider
            session.prefersEphemeralWebBrowserSession = false
            authSession = session
            session.start()
        }
        authSession = nil

        let query = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard query.first(where: { $0.name == "state" })?.value == state,
              let code = query.first(where: { $0.name == "code" })?.value else {
            throw RemoteSourceError.cancelled
        }

        let tokens = try await CloudTokenClient.exchange(
            kind: kind,
            parameters: [
                "grant_type": "authorization_code",
                "code": code,
                "redirect_uri": config.redirectURI,
                "client_id": clientID,
                "code_verifier": verifier
            ],
            previousRefreshToken: nil
        )
        CloudTokenClient.save(tokens, for: kind)
        connectedDrives.insert(kind)
    }

    private static func randomURLSafeString(length: Int) -> String {
        // SystemRandomNumberGenerator is cryptographically secure on Apple platforms.
        let bytes = (0..<length).map { _ in UInt8.random(in: .min ... .max) }
        return Data(bytes).base64URLEncoded()
    }
}

private final class AuthPresentationProvider: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        // ASWebAuthenticationSession asks for the anchor on the main thread.
        MainActor.assumeIsolated {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            return scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? ASPresentationAnchor()
        }
    }
}

/// Token exchange/refresh, stored in the Keychain.
enum CloudTokenClient {
    static func load(_ kind: CloudDriveKind) -> CloudTokens? {
        guard let data = SourceCredentialStore.loadSecureData(for: kind.keychainAccount) else { return nil }
        return try? JSONDecoder().decode(CloudTokens.self, from: data)
    }

    static func save(_ tokens: CloudTokens, for kind: CloudDriveKind) {
        if let data = try? JSONEncoder().encode(tokens) {
            SourceCredentialStore.saveSecureData(data, for: kind.keychainAccount)
        }
    }

    /// A valid access token, refreshed when it is about to expire.
    static func accessToken(for kind: CloudDriveKind) async throws -> String {
        guard var tokens = load(kind) else { throw RemoteSourceError.signedOut }
        if tokens.expiresAt > Date().addingTimeInterval(60) {
            return tokens.accessToken
        }
        guard let refresh = tokens.refreshToken, let clientID = kind.clientID else {
            throw RemoteSourceError.signedOut
        }
        var parameters = [
            "grant_type": "refresh_token",
            "refresh_token": refresh,
            "client_id": clientID
        ]
        if let scope = kind.oauthConfig(clientID: clientID).scope, kind == .oneDrive {
            parameters["scope"] = scope
        }
        tokens = try await exchange(kind: kind, parameters: parameters, previousRefreshToken: refresh)
        save(tokens, for: kind)
        return tokens.accessToken
    }

    static func exchange(kind: CloudDriveKind, parameters: [String: String], previousRefreshToken: String?) async throws -> CloudTokens {
        guard let clientID = kind.clientID else { throw RemoteSourceError.notConfigured(kind.displayName) }
        var request = URLRequest(url: kind.oauthConfig(clientID: clientID).tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        request.httpBody = Data(parameters.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)"
        }.joined(separator: "&").utf8)

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            throw status == 400 || status == 401 ? RemoteSourceError.signedOut : RemoteSourceError.badResponse(status)
        }
        struct TokenResponse: Decodable {
            let access_token: String
            let refresh_token: String?
            let expires_in: Double?
        }
        let decoded = try JSONDecoder().decode(TokenResponse.self, from: data)
        return CloudTokens(
            accessToken: decoded.access_token,
            refreshToken: decoded.refresh_token ?? previousRefreshToken,
            expiresAt: Date().addingTimeInterval(decoded.expires_in ?? 3600)
        )
    }
}

public struct CloudDriveBrowser: RemoteFileBrowser {
    public let kind: CloudDriveKind

    public var title: String { kind.displayName }

    public func list(folderID: String?) async throws -> [RemoteFileItem] {
        let token = try await CloudTokenClient.accessToken(for: kind)
        let items: [RemoteFileItem]
        switch kind {
        case .googleDrive: items = try await listGoogle(folderID: folderID ?? "root", token: token)
        case .dropbox: items = try await listDropbox(path: folderID ?? "", token: token)
        case .oneDrive: items = try await listOneDrive(folderID: folderID, token: token)
        }
        return items
            .filter { !$0.name.hasPrefix(".") }
            .sorted { ($0.isFolder ? 0 : 1, $0.name.lowercased()) < ($1.isFolder ? 0 : 1, $1.name.lowercased()) }
    }

    public func downloadRequest(for item: RemoteFileItem) async throws -> URLRequest {
        let token = try await CloudTokenClient.accessToken(for: kind)
        var request: URLRequest
        switch kind {
        case .googleDrive:
            var components = URLComponents(string: "https://www.googleapis.com/drive/v3/files/\(item.id)")!
            components.queryItems = [
                URLQueryItem(name: "alt", value: "media"),
                URLQueryItem(name: "supportsAllDrives", value: "true")
            ]
            request = URLRequest(url: components.url!)
        case .dropbox:
            request = URLRequest(url: URL(string: "https://content.dropboxapi.com/2/files/download")!)
            request.httpMethod = "POST"
            request.setValue(Self.dropboxArgument(["path": item.id]), forHTTPHeaderField: "Dropbox-API-Arg")
        case .oneDrive:
            request = URLRequest(url: URL(string: "https://graph.microsoft.com/v1.0/me/drive/items/\(item.id)/content")!)
        }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    // MARK: Google Drive

    private func listGoogle(folderID: String, token: String) async throws -> [RemoteFileItem] {
        struct Page: Decodable {
            struct File: Decodable { let id: String; let name: String; let mimeType: String; let size: String? }
            let files: [File]
            let nextPageToken: String?
        }
        var result: [RemoteFileItem] = []
        var pageToken: String?
        repeat {
            var components = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
            var query = [
                URLQueryItem(name: "q", value: "'\(folderID)' in parents and trashed = false"),
                URLQueryItem(name: "fields", value: "nextPageToken,files(id,name,mimeType,size)"),
                URLQueryItem(name: "pageSize", value: "1000"),
                URLQueryItem(name: "supportsAllDrives", value: "true"),
                URLQueryItem(name: "includeItemsFromAllDrives", value: "true")
            ]
            if let pageToken { query.append(URLQueryItem(name: "pageToken", value: pageToken)) }
            components.queryItems = query
            var request = URLRequest(url: components.url!)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let page: Page = try await Self.fetch(request)
            result += page.files.map {
                RemoteFileItem(
                    id: $0.id,
                    name: $0.name,
                    isFolder: $0.mimeType == "application/vnd.google-apps.folder",
                    size: $0.size.flatMap { Int64($0) }
                )
            }
            pageToken = page.nextPageToken
        } while pageToken != nil
        return result
    }

    // MARK: Dropbox

    private func listDropbox(path: String, token: String) async throws -> [RemoteFileItem] {
        struct Page: Decodable {
            struct Entry: Decodable {
                let tag: String
                let name: String
                let id: String?
                let path_lower: String?
                let size: Int64?
                enum CodingKeys: String, CodingKey { case tag = ".tag", name, id, path_lower, size }
            }
            let entries: [Entry]
            let cursor: String
            let has_more: Bool
        }
        var result: [RemoteFileItem] = []
        var body: [String: Any] = ["path": path, "limit": 2000]
        var endpoint = "https://api.dropboxapi.com/2/files/list_folder"
        while true {
            var request = URLRequest(url: URL(string: endpoint)!)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let page: Page = try await Self.fetch(request)
            result += page.entries.compactMap { entry in
                guard entry.tag == "folder" || entry.tag == "file" else { return nil }
                // Folders are addressed by path (list_folder), files by id (download).
                let identifier = entry.tag == "folder" ? (entry.path_lower ?? entry.name) : (entry.id ?? entry.path_lower ?? entry.name)
                return RemoteFileItem(id: identifier, name: entry.name, isFolder: entry.tag == "folder", size: entry.size)
            }
            guard page.has_more else { break }
            endpoint = "https://api.dropboxapi.com/2/files/list_folder/continue"
            body = ["cursor": page.cursor]
        }
        return result
    }

    /// Dropbox-API-Arg must be ASCII: escape everything outside it as \uXXXX.
    private static func dropboxArgument(_ object: [String: String]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        let json = String(decoding: data, as: UTF8.self)
        return json.unicodeScalars.map { scalar in
            scalar.isASCII ? String(scalar) : String(format: "\\u%04x", scalar.value)
        }.joined()
    }

    // MARK: OneDrive

    private func listOneDrive(folderID: String?, token: String) async throws -> [RemoteFileItem] {
        struct Page: Decodable {
            struct Item: Decodable {
                struct Folder: Decodable {}
                let id: String
                let name: String
                let size: Int64?
                let folder: Folder?
            }
            let value: [Item]
            let nextLink: String?
            enum CodingKeys: String, CodingKey { case value, nextLink = "@odata.nextLink" }
        }
        let base = folderID.map { "https://graph.microsoft.com/v1.0/me/drive/items/\($0)/children" }
            ?? "https://graph.microsoft.com/v1.0/me/drive/root/children"
        var next: String? = base + "?$top=999&$select=id,name,size,folder"
        var result: [RemoteFileItem] = []
        while let link = next, let url = URL(string: link) {
            var request = URLRequest(url: url)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let page: Page = try await Self.fetch(request)
            result += page.value.map {
                RemoteFileItem(id: $0.id, name: $0.name, isFolder: $0.folder != nil, size: $0.folder == nil ? $0.size : nil)
            }
            next = page.nextLink
        }
        return result
    }

    private static func fetch<T: Decodable>(_ request: URLRequest) async throws -> T {
        var request = request
        request.timeoutInterval = 20
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            throw status == 401 ? RemoteSourceError.signedOut : RemoteSourceError.badResponse(status)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}

private extension Data {
    func base64URLEncoded() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
