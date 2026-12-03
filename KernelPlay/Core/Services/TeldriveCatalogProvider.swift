import Foundation

public protocol TeldriveHTTPClient: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

public struct URLSessionTeldriveHTTPClient: TeldriveHTTPClient {
    private let session: URLSession

    public init(timeoutSeconds: TimeInterval = 20) {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = timeoutSeconds * 2
        self.session = URLSession(configuration: config)
    }

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }
}

public enum TeldriveCatalogError: LocalizedError, Equatable, Sendable {
    case invalidBaseURL
    case authenticationRejected(statusCode: Int)
    case httpFailure(statusCode: Int, message: String)
    case invalidResponsePayload

    public var errorDescription: String? {
        switch self {
        case .invalidBaseURL:
            return "La URL base de Teldrive no es válida."
        case .authenticationRejected(let code):
            return "Teldrive rechazó la autenticación (HTTP \(code)). Revisa tu cookie o token JWT."
        case .httpFailure(let code, let message):
            return "Teldrive respondió HTTP \(code): \(message)"
        case .invalidResponsePayload:
            return "La respuesta de /api/files no tiene un formato JSON válido de Teldrive."
        }
    }
}

public struct TeldriveRejectedEntry: Equatable, Sendable {
    public let fileName: String
    public let folderPath: String
    public let reason: String
}

public struct TeldriveSyncResult: Equatable, Sendable {
    public let games: [Game]
    public let foldersScanned: Int
    public let rejectedFiles: [TeldriveRejectedEntry]
    public let apiMode: TeldriveAPIMode

    public init(
        games: [Game],
        foldersScanned: Int,
        rejectedFiles: [TeldriveRejectedEntry],
        apiMode: TeldriveAPIMode
    ) {
        self.games = games
        self.foldersScanned = foldersScanned
        self.rejectedFiles = rejectedFiles
        self.apiMode = apiMode
    }
}

public enum TeldriveAPIMode: String, Equatable, Sendable {
    case v2
    case v1Legacy
}

public struct TeldriveFileItem: Decodable, Sendable {
    public let id: String
    public let parentId: String?
    public let name: String
    public let kind: String
    public let size: Int64?
    public let hash: String?
    public let mimeType: String?
    public let path: String?

    private enum CodingKeys: String, CodingKey {
        case id, parentId, name, kind, type, size, hash, mimeType, path
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        parentId = try c.decodeIfPresent(String.self, forKey: .parentId)
        name = try c.decode(String.self, forKey: .name)
        kind = (try? c.decode(String.self, forKey: .kind))
            ?? (try? c.decode(String.self, forKey: .type))
            ?? "file"
        if let intSize = try? c.decodeIfPresent(Int64.self, forKey: .size) {
            size = intSize
        } else if let strSize = try? c.decodeIfPresent(String.self, forKey: .size) {
            size = Int64(strSize)
        } else {
            size = nil
        }
        hash = try c.decodeIfPresent(String.self, forKey: .hash)
        mimeType = try c.decodeIfPresent(String.self, forKey: .mimeType)
        path = try c.decodeIfPresent(String.self, forKey: .path)
    }

    public var isFolder: Bool {
        kind.lowercased() == "folder" || mimeType == "drive/folder"
    }
}

public struct TeldriveFilePage: Decodable, Sendable {
    public let items: [TeldriveFileItem]
    public let nextCursor: String?

    private enum CodingKeys: String, CodingKey {
        case items, results, files, nextCursor, nextPageToken, meta
    }

    private struct MetaCursor: Decodable {
        let nextPageToken: String?
        let nextCursor: String?
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let v2Items = try? c.decode([TeldriveFileItem].self, forKey: .items) {
            items = v2Items
        } else if let v1Results = try? c.decode([TeldriveFileItem].self, forKey: .results) {
            items = v1Results
        } else if let altFiles = try? c.decode([TeldriveFileItem].self, forKey: .files) {
            items = altFiles
        } else {
            throw TeldriveCatalogError.invalidResponsePayload
        }

        let meta = try? c.decodeIfPresent(MetaCursor.self, forKey: .meta)
        nextCursor = (try? c.decodeIfPresent(String.self, forKey: .nextCursor))
            ?? (try? c.decodeIfPresent(String.self, forKey: .nextPageToken))
            ?? meta?.nextCursor
            ?? meta?.nextPageToken
    }
}

/// Native `tgdrive/teldrive` REST client scanning folders without manual `catalog.json` manifests.
/// Automatically handles v2 (`/api/v1/files`) & v1 (`/api/files`), recursive traversal, pagination,
/// console inference, strict streaming format validation, and `429 Retry-After` backoff.
public actor TeldriveCatalogProvider {
    private let httpClient: any TeldriveHTTPClient

    public init(httpClient: any TeldriveHTTPClient = URLSessionTeldriveHTTPClient()) {
        self.httpClient = httpClient
    }

    public func syncCatalog(
        baseURL: URL,
        rootPath: String = "/",
        authType: SourceAuthType,
        secret: String?
    ) async throws -> TeldriveSyncResult {
        guard let normalizedBase = Self.normalizeBaseURL(baseURL) else {
            throw TeldriveCatalogError.invalidBaseURL
        }

        let startPath = Self.normalizeFolderPath(rootPath)
        var detectedMode: TeldriveAPIMode = .v2

        struct FolderVisit {
            let folderPath: String
            let parentID: String?
        }

        var queue: [FolderVisit] = [FolderVisit(folderPath: startPath, parentID: nil)]
        var visitedPaths: Set<String> = []
        var visitedIDs: Set<String> = []

        var games: [Game] = []
        var rejected: [TeldriveRejectedEntry] = []
        var foldersScanned = 0

        while !queue.isEmpty {
            let current = queue.removeFirst()
            if !visitedPaths.insert(current.folderPath).inserted {
                continue
            }
            if let pid = current.parentID, !visitedIDs.insert(pid).inserted {
                continue
            }
            foldersScanned += 1

            var cursor: String?
            var seenCursors: Set<String> = []

            repeat {
                let (page, activeMode) = try await fetchFolderPage(
                    baseURL: normalizedBase,
                    folderPath: current.folderPath,
                    parentID: current.parentID,
                    cursor: cursor,
                    preferredMode: detectedMode,
                    authType: authType,
                    secret: secret
                )
                detectedMode = activeMode

                for item in page.items {
                    if item.isFolder {
                        let childPath = Self.appendPath(current.folderPath, child: item.name)
                        queue.append(FolderVisit(folderPath: childPath, parentID: item.id))
                        continue
                    }

                    let ext = Self.fileExtension(item.name)
                    guard !ext.isEmpty else { continue }

                    let inferredConsole = Self.detectConsole(
                        folderPath: item.path ?? current.folderPath,
                        fileName: item.name
                    )

                    if ROMFormatValidator.forbiddenSolidFormats.contains(ext) {
                        rejected.append(TeldriveRejectedEntry(
                            fileName: item.name,
                            folderPath: current.folderPath,
                            reason: "Formato comprimido sólido .\(ext) no compatible con streaming por bloques."
                        ))
                        continue
                    }

                    guard let console = inferredConsole else { continue }
                    let validation = ROMFormatValidator.validate(fileName: item.name, format: ext, for: console)
                    guard validation.isValid else {
                        rejected.append(TeldriveRejectedEntry(
                            fileName: item.name,
                            folderPath: current.folderPath,
                            reason: validation.warningMessage ?? "Formato .\(ext) no válido para \(console.spec.shortName)."
                        ))
                        continue
                    }

                    guard let streamURL = Self.buildStreamingURL(
                        baseURL: normalizedBase,
                        mode: activeMode,
                        fileID: item.id,
                        fileName: item.name,
                        hash: item.hash
                    ) else {
                        continue
                    }

                    let sizeBytes = max(0, item.size ?? 0)
                    let gameID = "teldrive-\(console.rawValue)-\(item.id)"
                    let cleanTitle = RomTitleNormalizer.normalize(item.name)

                    games.append(Game(
                        id: gameID,
                        title: cleanTitle,
                        console: console,
                        releaseDate: "Teldrive",
                        synopsis: "Streaming directo desde Telegram vía Teldrive (\(current.folderPath)).",
                        coverUrl: URL(string: "kernel-mock://cover/\(console.rawValue)")!,
                        backdropUrl: URL(string: "kernel-mock://backdrop/\(console.rawValue)"),
                        romUrl: streamURL,
                        format: ext,
                        fileSizeBytes: sizeBytes,
                        requiresJIT: console.spec.jitRequirement == .mandatory,
                        genres: ["Telegram Cloud", console.spec.shortName],
                        developer: "Teldrive"
                    ))
                }

                if let next = page.nextCursor, !next.isEmpty, seenCursors.insert(next).inserted {
                    cursor = next
                } else {
                    cursor = nil
                }
            } while cursor != nil
        }

        return TeldriveSyncResult(
            games: games.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending },
            foldersScanned: foldersScanned,
            rejectedFiles: rejected,
            apiMode: detectedMode
        )
    }

    // MARK: - HTTP Page Fetch with v2 -> v1 Fallback & 429 Retry-After Backoff

    private func fetchFolderPage(
        baseURL: URL,
        folderPath: String,
        parentID: String?,
        cursor: String?,
        preferredMode: TeldriveAPIMode,
        authType: SourceAuthType,
        secret: String?
    ) async throws -> (TeldriveFilePage, TeldriveAPIMode) {
        var mode = preferredMode

        for attempt in 0..<5 {
            guard let request = buildListRequest(
                baseURL: baseURL,
                mode: mode,
                folderPath: folderPath,
                parentID: parentID,
                cursor: cursor,
                authType: authType,
                secret: secret
            ) else {
                throw TeldriveCatalogError.invalidBaseURL
            }

            let (data, response) = try await httpClient.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw TeldriveCatalogError.invalidResponsePayload
            }

            if http.statusCode == 401 || http.statusCode == 403 {
                throw TeldriveCatalogError.authenticationRejected(statusCode: http.statusCode)
            }

            // Fallback cleanly from Teldrive v2 (/api/v1/files) to classic v1 (/api/files)
            if http.statusCode == 404 && mode == .v2 {
                mode = .v1Legacy
                continue
            }

            if (http.statusCode == 429 || http.statusCode == 503) && attempt < 4 {
                let retryAfter = AppleURLSessionTransport.parseRetryAfterSeconds(from: http)
                let delay = min(15.0, retryAfter ?? (0.5 * pow(2.0, Double(attempt))))
                try await Task.sleep(for: .milliseconds(Int(delay * 1000)))
                continue
            }

            guard (200...299).contains(http.statusCode) else {
                let preview = String(data: data.prefix(200), encoding: .utf8) ?? ""
                throw TeldriveCatalogError.httpFailure(statusCode: http.statusCode, message: preview)
            }

            let decoded = try JSONDecoder().decode(TeldriveFilePage.self, from: data)
            return (decoded, mode)
        }

        throw TeldriveCatalogError.httpFailure(statusCode: 429, message: "Límite de peticiones de Telegram alcanzado.")
    }

    private func buildListRequest(
        baseURL: URL,
        mode: TeldriveAPIMode,
        folderPath: String,
        parentID: String?,
        cursor: String?,
        authType: SourceAuthType,
        secret: String?
    ) -> URLRequest? {
        let endpointPath = mode == .v2 ? "/api/v1/files" : "/api/files"
        guard var components = URLComponents(url: baseURL.appendingPathComponent(String(endpointPath.dropFirst())), resolvingAgainstBaseURL: false) else {
            return nil
        }

        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "limit", value: "200")
        ]
        if mode == .v2 {
            queryItems.append(URLQueryItem(name: "status", value: "active"))
            if let parentID {
                queryItems.append(URLQueryItem(name: "parentId", value: parentID))
            } else {
                queryItems.append(URLQueryItem(name: "path", value: folderPath))
            }
            if let cursor {
                queryItems.append(URLQueryItem(name: "cursor", value: cursor))
            }
        } else {
            queryItems.append(URLQueryItem(name: "path", value: folderPath))
            if let cursor {
                queryItems.append(URLQueryItem(name: "nextPageToken", value: cursor))
            }
        }

        components.queryItems = queryItems
        guard let finalURL = components.url else { return nil }

        var request = URLRequest(url: finalURL)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        Self.applyAuthHeaders(to: &request, authType: authType, secret: secret)
        return request
    }

    // MARK: - Console Detection, Streaming URL & Header Helpers

    public static func applyAuthHeaders(
        to request: inout URLRequest,
        authType: SourceAuthType,
        secret: String?
    ) {
        guard let secret, !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        let clean = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        switch authType {
        case .cookie:
            let header = clean.contains("=") ? clean : "teldrive_access=\(clean); access_token=\(clean)"
            request.setValue(header, forHTTPHeaderField: "Cookie")
        case .bearer:
            request.setValue("Bearer \(clean)", forHTTPHeaderField: "Authorization")
        case .basic:
            let b64 = Data(clean.utf8).base64EncodedString()
            request.setValue("Basic \(b64)", forHTTPHeaderField: "Authorization")
        case .none, .awsSigV4:
            break
        }
    }

    public static func buildStreamingURL(
        baseURL: URL,
        mode: TeldriveAPIMode,
        fileID: String,
        fileName: String,
        hash: String?
    ) -> URL? {
        let encodedName = fileName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fileName
        let rawPath: String
        switch mode {
        case .v2:
            rawPath = "/api/v1/files/\(fileID)/content/\(encodedName)"
        case .v1Legacy:
            rawPath = "/api/files/\(fileID)/\(encodedName)"
        }

        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        components?.path = Self.joinBasePath(baseURL.path, suffix: rawPath)
        if let hash, !hash.isEmpty {
            components?.queryItems = [URLQueryItem(name: "hash", value: hash)]
        }
        return components?.url
    }

    public static func detectConsole(folderPath: String, fileName: String) -> ConsoleID? {
        // 1. Folder hierarchy takes strict priority (from deepest folder upward)
        let folderSegments = folderPath
            .split(separator: "/")
            .map { $0.lowercased().replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "-", with: "").replacingOccurrences(of: "_", with: "") }
            .reversed()

        for segment in folderSegments {
            switch segment {
            case "switch", "nintendoswitch", "nx": return .switch
            case "wii", "nintendowii": return .wii
            case "gamecube", "ngc", "gc", "nintendogamecube": return .gamecube
            case "3ds", "nintendo3ds", "citra", "azahar": return .threeDS
            case "psp", "playstationportable": return .psp
            case "ps1", "psx", "playstation", "playstation1": return .ps1
            case "nds", "ds", "nintendods", "melonds": return .nds
            case "n64", "nintendo64": return .n64
            case "gba", "gameboyadvance": return .gba
            case "snes", "sfc", "supernintendo", "supernes": return .snes
            case "megadrive", "genesis", "md", "segamegadrive": return .megadrive
            default: continue
            }
        }

        // 2. Fallback by file extension
        switch fileExtension(fileName) {
        case "gba": return .gba
        case "nds": return .nds
        case "sfc", "smc", "swc", "fig": return .snes
        case "chd", "iso", "pbp", "bin", "img": return .ps1
        case "cso": return .psp
        case "rvz", "wbfs", "gcz": return .wii
        case "3ds", "cci", "zcci", "cia": return .threeDS
        case "xci", "nsp": return .switch
        case "z64", "n64", "v64": return .n64
        case "md", "gen": return .megadrive
        default: return nil
        }
    }

    public static func fileExtension(_ fileName: String) -> String {
        URL(fileURLWithPath: fileName).pathExtension.lowercased()
    }

    public static func normalizeBaseURL(_ url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host != nil else {
            return nil
        }
        var s = url.absoluteString
        while s.hasSuffix("/") {
            s.removeLast()
        }
        return URL(string: s)
    }

    public static func normalizeFolderPath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "/" { return "/" }
        var normalized = trimmed.hasPrefix("/") ? trimmed : "/\(trimmed)"
        while normalized.count > 1 && normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    private static func appendPath(_ base: String, child: String) -> String {
        base == "/" ? "/\(child)" : "\(base)/\(child)"
    }

    private static func joinBasePath(_ basePath: String, suffix: String) -> String {
        let cleanBase = basePath == "/" ? "" : basePath.replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        return cleanBase + suffix
    }
}
