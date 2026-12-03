import Foundation

public struct ResolvedArtworkRecord: Codable, Equatable, Sendable {
    public let cacheKey: String
    public let cleanTitle: String
    public let coverURL: URL
    public let backdropURL: URL?
    public let resolvedAt: Date

    public init(
        cacheKey: String,
        cleanTitle: String,
        coverURL: URL,
        backdropURL: URL?,
        resolvedAt: Date = .now
    ) {
        self.cacheKey = cacheKey
        self.cleanTitle = cleanTitle
        self.coverURL = coverURL
        self.backdropURL = backdropURL
        self.resolvedAt = resolvedAt
    }
}

public protocol ArtworkLookupHTTPClient: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

public struct URLSessionArtworkHTTPClient: ArtworkLookupHTTPClient {
    private let session: URLSession

    public init(timeoutSeconds: TimeInterval = 8) {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = timeoutSeconds * 2
        self.session = URLSession(configuration: config)
    }

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }
}

/// Automatically enriches clean game titles, `2:3` vertical covers, and `16:9` backdrops
/// using optional SteamGridDB (Level 1) and zero-config Libretro Thumbnails (Level 2),
/// persisting only tiny JSON metadata records in `Documents/CatalogCache/`.
public actor ArtworkMetadataResolver {
    public static let shared = ArtworkMetadataResolver()

    private let httpClient: any ArtworkLookupHTTPClient
    private let indexURL: URL
    private var cachedRecords: [String: ResolvedArtworkRecord] = [:]

    public init(
        httpClient: any ArtworkLookupHTTPClient = URLSessionArtworkHTTPClient(),
        cacheDirectory: URL = StorageLayout.catalogCacheDirectory
    ) {
        self.httpClient = httpClient
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        self.indexURL = cacheDirectory.appendingPathComponent("artwork_index.json", isDirectory: false)
        self.cachedRecords = Self.loadIndex(from: indexURL)
    }

    public func resolveMetadata(
        for games: [Game],
        steamGridDBApiKey: String?
    ) async -> [Game] {
        guard !games.isEmpty else { return [] }

        let apiKey = steamGridDBApiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSteamGridKey = !(apiKey?.isEmpty ?? true)

        var enriched = games
        var dirtyIndex = false

        // Limit concurrent network probes so syncing large libraries finishes swiftly without stalls.
        let batchSize = 6
        var cursor = 0

        while cursor < enriched.count {
            let end = min(cursor + batchSize, enriched.count)
            let slice = Array(enriched[cursor..<end].enumerated())

            await withTaskGroup(of: (Int, Game, ResolvedArtworkRecord?).self) { group in
                for (offset, game) in slice {
                    let globalIdx = cursor + offset
                    group.addTask {
                        let cleanTitle = RomTitleNormalizer.normalize(game.title)
                        let key = Self.recordKey(console: game.console, cleanTitle: cleanTitle)

                        // Skip already-custom URLs (e.g. LAN server embedded covers or non-mock URLs)
                        if game.coverUrl.scheme != "kernel-mock" && !game.coverUrl.absoluteString.isEmpty {
                            return (globalIdx, self.updatingTitle(game, title: cleanTitle), nil)
                        }

                        if let cached = await self.cachedRecord(forKey: key),
                           (!hasSteamGridKey || cached.coverURL.host?.contains("steamgriddb") == true) {
                            let updated = self.applying(record: cached, to: game)
                            return (globalIdx, updated, nil)
                        }

                        if let apiKey, !apiKey.isEmpty,
                           let sgdb = await self.lookupSteamGridDB(cleanTitle: cleanTitle, key: apiKey, cacheKey: key) {
                            return (globalIdx, self.applying(record: sgdb, to: game), sgdb)
                        }

                        if let libretro = await self.lookupLibretroThumbnails(game: game, cleanTitle: cleanTitle, cacheKey: key) {
                            return (globalIdx, self.applying(record: libretro, to: game), libretro)
                        }

                        return (globalIdx, self.updatingTitle(game, title: cleanTitle), nil)
                    }
                }

                for await (globalIdx, updatedGame, newRecord) in group {
                    enriched[globalIdx] = updatedGame
                    if let newRecord {
                        cachedRecords[newRecord.cacheKey] = newRecord
                        dirtyIndex = true
                    }
                }
            }

            cursor = end
        }

        if dirtyIndex {
            saveIndex()
        }

        return enriched
    }

    private func cachedRecord(forKey key: String) -> ResolvedArtworkRecord? {
        guard let record = cachedRecords[key] else { return nil }
        if Date().timeIntervalSince(record.resolvedAt) > 30 * 86_400 {
            return nil
        }
        return record
    }

    // MARK: - Level 1: SteamGridDB API v2

    private struct SGDBSearchResponse: Decodable {
        struct Item: Decodable {
            let id: Int
            let name: String
        }
        let success: Bool
        let data: [Item]
    }

    private struct SGDBMediaResponse: Decodable {
        struct MediaItem: Decodable {
            let url: URL
        }
        let success: Bool
        let data: [MediaItem]
    }

    private nonisolated func lookupSteamGridDB(cleanTitle: String, key: String, cacheKey: String) async -> ResolvedArtworkRecord? {
        guard let encoded = cleanTitle.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let searchURL = URL(string: "https://www.steamgriddb.com/api/v2/search/autocomplete/\(encoded)") else {
            return nil
        }

        var searchReq = URLRequest(url: searchURL)
        searchReq.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")

        guard let (searchData, searchResp) = try? await httpClient.data(for: searchReq),
              let http = searchResp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let parsedSearch = try? JSONDecoder().decode(SGDBSearchResponse.self, from: searchData),
              parsedSearch.success,
              let firstGame = parsedSearch.data.first else {
            return nil
        }

        // Fetch vertical 2:3 cover grid & panoramic 16:9 hero in parallel
        async let gridURL = fetchSGDBAssetURL(
            endpoint: "https://www.steamgriddb.com/api/v2/grids/game/\(firstGame.id)?dimensions=600x900",
            apiKey: key
        )
        async let heroURL = fetchSGDBAssetURL(
            endpoint: "https://www.steamgriddb.com/api/v2/heroes/game/\(firstGame.id)",
            apiKey: key
        )

        guard let cover = await gridURL else { return nil }
        let backdrop = await heroURL

        return ResolvedArtworkRecord(
            cacheKey: cacheKey,
            cleanTitle: cleanTitle,
            coverURL: cover,
            backdropURL: backdrop
        )
    }

    private nonisolated func fetchSGDBAssetURL(endpoint: String, apiKey: String) async -> URL? {
        guard let url = URL(string: endpoint) else { return nil }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        guard let (data, resp) = try? await httpClient.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let decoded = try? JSONDecoder().decode(SGDBMediaResponse.self, from: data),
              decoded.success else {
            return nil
        }
        return decoded.data.first?.url
    }

    // MARK: - Level 2: Libretro Thumbnails (Zero-Config)

    private nonisolated func lookupLibretroThumbnails(game: Game, cleanTitle: String, cacheKey: String) async -> ResolvedArtworkRecord? {
        guard let systemFolder = Self.libretroSystemFolder(for: game.console),
              let encodedSystem = systemFolder.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            return nil
        }

        let candidates = RomTitleNormalizer.libretroCandidates(forRawFilename: game.title, cleanTitle: cleanTitle)

        for candidate in candidates {
            guard let encodedTitle = candidate.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                  let boxartURL = URL(string: "https://thumbnails.libretro.com/\(encodedSystem)/Named_Boxarts/\(encodedTitle).png") else {
                continue
            }

            if await urlExists(boxartURL) {
                var snapURL: URL?
                if let candidateSnap = URL(string: "https://thumbnails.libretro.com/\(encodedSystem)/Named_Snaps/\(encodedTitle).png"),
                   await urlExists(candidateSnap) {
                    snapURL = candidateSnap
                }
                return ResolvedArtworkRecord(
                    cacheKey: cacheKey,
                    cleanTitle: cleanTitle,
                    coverURL: boxartURL,
                    backdropURL: snapURL ?? boxartURL
                )
            }
        }

        return nil
    }

    private nonisolated func urlExists(_ url: URL) async -> Bool {
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 5
        guard let (_, resp) = try? await httpClient.data(for: req),
              let http = resp as? HTTPURLResponse else {
            return false
        }
        return (200...299).contains(http.statusCode)
    }

    public static func libretroSystemFolder(for console: ConsoleID) -> String? {
        switch console {
        case .gba: return "Nintendo - Game Boy Advance"
        case .snes: return "Nintendo - Super Nintendo Entertainment System"
        case .nds: return "Nintendo - Nintendo DS"
        case .n64: return "Nintendo - Nintendo 64"
        case .gamecube: return "Nintendo - GameCube"
        case .wii: return "Nintendo - Wii"
        case .threeDS: return "Nintendo - Nintendo 3DS"
        case .ps1: return "Sony - PlayStation"
        case .psp: return "Sony - PlayStation Portable"
        case .megadrive: return "Sega - Mega Drive - Genesis"
        case .switch: return "Nintendo - Switch"
        }
    }

    // MARK: - Helpers & Disk Persistence

    private nonisolated func applying(record: ResolvedArtworkRecord, to game: Game) -> Game {
        Game(
            id: game.id,
            title: record.cleanTitle,
            console: game.console,
            releaseDate: game.releaseDate,
            synopsis: game.synopsis,
            coverUrl: record.coverURL,
            backdropUrl: record.backdropURL ?? game.backdropUrl,
            trailerUrl: game.trailerUrl,
            romUrl: game.romUrl,
            format: game.format,
            fileSizeBytes: game.fileSizeBytes,
            requiresJIT: game.requiresJIT,
            genres: game.genres,
            developer: game.developer,
            estimatedPlaytimeHours: game.estimatedPlaytimeHours
        )
    }

    private nonisolated func updatingTitle(_ game: Game, title: String) -> Game {
        guard title != game.title else { return game }
        return Game(
            id: game.id,
            title: title,
            console: game.console,
            releaseDate: game.releaseDate,
            synopsis: game.synopsis,
            coverUrl: game.coverUrl,
            backdropUrl: game.backdropUrl,
            trailerUrl: game.trailerUrl,
            romUrl: game.romUrl,
            format: game.format,
            fileSizeBytes: game.fileSizeBytes,
            requiresJIT: game.requiresJIT,
            genres: game.genres,
            developer: game.developer,
            estimatedPlaytimeHours: game.estimatedPlaytimeHours
        )
    }

    private static func recordKey(console: ConsoleID, cleanTitle: String) -> String {
        "\(console.rawValue)::\(cleanTitle.lowercased())"
    }

    private static func loadIndex(from url: URL) -> [String: ResolvedArtworkRecord] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: ResolvedArtworkRecord].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func saveIndex() {
        if let data = try? JSONEncoder().encode(cachedRecords) {
            try? data.write(to: indexURL, options: .atomic)
        }
    }
}
