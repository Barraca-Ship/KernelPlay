import Foundation

/// Merged, cacheable metadata for one `(console, cleanTitle)` pair.
///
/// Every field is optional because each free source only covers part of the catalog:
/// Nintendo eShop EU (Switch/3DS), libretro-thumbnails (retro boxarts/snaps), Wikipedia
/// (cover, synopsis, screenshots) and the Steam Store (PC ports: screenshots + HLS trailer).
public struct ResolvedArtworkRecord: Codable, Equatable, Sendable {
    public let cacheKey: String
    public let cleanTitle: String
    public let coverURL: URL?
    public let backdropURL: URL?
    public let screenshotURLs: [URL]
    public let synopsis: String?
    public let genres: [String]
    public let developer: String?
    public let releaseDate: String?
    public let trailerURL: URL?
    public let sources: [String]
    public let resolvedAt: Date

    public init(
        cacheKey: String,
        cleanTitle: String,
        coverURL: URL?,
        backdropURL: URL?,
        screenshotURLs: [URL] = [],
        synopsis: String? = nil,
        genres: [String] = [],
        developer: String? = nil,
        releaseDate: String? = nil,
        trailerURL: URL? = nil,
        sources: [String] = [],
        resolvedAt: Date = .now
    ) {
        self.cacheKey = cacheKey
        self.cleanTitle = cleanTitle
        self.coverURL = coverURL
        self.backdropURL = backdropURL
        self.screenshotURLs = screenshotURLs
        self.synopsis = synopsis
        self.genres = genres
        self.developer = developer
        self.releaseDate = releaseDate
        self.trailerURL = trailerURL
        self.sources = sources
        self.resolvedAt = resolvedAt
    }

    /// Records with no artwork at all are retried sooner (sources may have been rate-limited).
    var timeToLive: TimeInterval {
        coverURL == nil ? 3 * 86_400 : 30 * 86_400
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

/// Automatically enriches every catalog entry with a clean title, `2:3` cover, `16:9` backdrop,
/// gameplay screenshots, synopsis, genres, developer, release date and trailer.
///
/// All sources are free and key-less except the optional SteamGridDB level:
/// 1. SteamGridDB (optional API key) — curated grids and heroes.
/// 2. Nintendo eShop EU Solr index — Switch/3DS packshots, banners and Spanish descriptions.
/// 3. libretro-thumbnails (GitHub raw) — retro boxarts, in-game snaps and title screens.
/// 4. Wikipedia REST — cover, Spanish/English synopsis and fair-use screenshots.
/// 5. Steam Store — screenshots and HLS trailers for titles with a PC release.
///
/// Only tiny JSON records are persisted in `Documents/CatalogCache/artwork_index_v2.json`;
/// images and videos are streamed on demand by the UI.
public actor ArtworkMetadataResolver {
    public static let shared = ArtworkMetadataResolver()

    private static let userAgent = "KernelPlay/1.0 (iOS)"
    private static let maxScreenshots = 10

    private let httpClient: any ArtworkLookupHTTPClient
    private let indexURL: URL
    private var cachedRecords: [String: ResolvedArtworkRecord] = [:]

    public init(
        httpClient: any ArtworkLookupHTTPClient = URLSessionArtworkHTTPClient(),
        cacheDirectory: URL = StorageLayout.catalogCacheDirectory
    ) {
        self.httpClient = httpClient
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        // v1 index only stored cover/backdrop; drop it so every game gets the richer v2 lookup.
        try? FileManager.default.removeItem(at: cacheDirectory.appendingPathComponent("artwork_index.json", isDirectory: false))
        self.indexURL = cacheDirectory.appendingPathComponent("artwork_index_v2.json", isDirectory: false)
        self.cachedRecords = Self.loadIndex(from: indexURL)
    }

    public func resolveMetadata(
        for games: [Game],
        steamGridDBApiKey: String?
    ) async -> [Game] {
        guard !games.isEmpty else { return [] }

        let trimmedKey = steamGridDBApiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let apiKey = (trimmedKey?.isEmpty ?? true) ? nil : trimmedKey

        var enriched = games
        var dirtyIndex = false

        // Each game fans out to up to five sources, so keep the outer batch small.
        let batchSize = 4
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

                        if let cached = await self.cachedRecord(forKey: key),
                           apiKey == nil || cached.sources.contains("sgdb") {
                            return (globalIdx, Self.applying(record: cached, to: game), nil)
                        }

                        let record = await self.lookupAllSources(
                            game: game,
                            cleanTitle: cleanTitle,
                            cacheKey: key,
                            steamGridDBApiKey: apiKey
                        )
                        return (globalIdx, Self.applying(record: record, to: game), record)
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
        if Date().timeIntervalSince(record.resolvedAt) > record.timeToLive {
            return nil
        }
        return record
    }

    // MARK: - Source fan-out & merge

    /// Partial result produced by a single metadata source.
    private struct SourceResult: Sendable {
        var source: String
        var cover: URL?
        var backdrop: URL?
        var screenshots: [URL] = []
        var synopsis: String?
        var genres: [String] = []
        var developer: String?
        var releaseDate: String?
        var trailer: URL?
    }

    private nonisolated func lookupAllSources(
        game: Game,
        cleanTitle: String,
        cacheKey: String,
        steamGridDBApiKey: String?
    ) async -> ResolvedArtworkRecord {
        async let sgdb = lookupSteamGridDB(cleanTitle: cleanTitle, key: steamGridDBApiKey)
        async let nintendo = lookupNintendoEshop(console: game.console, cleanTitle: cleanTitle)
        async let libretro = lookupLibretroThumbnails(game: game, cleanTitle: cleanTitle)
        async let wikipedia = lookupWikipedia(console: game.console, cleanTitle: cleanTitle)
        async let steam = lookupSteamStore(cleanTitle: cleanTitle)

        let results = await [sgdb, nintendo, libretro, wikipedia, steam]
        return Self.merge(
            sgdb: results[0],
            nintendo: results[1],
            libretro: results[2],
            wikipedia: results[3],
            steam: results[4],
            cacheKey: cacheKey,
            cleanTitle: cleanTitle
        )
    }

    private static func merge(
        sgdb: SourceResult?,
        nintendo: SourceResult?,
        libretro: SourceResult?,
        wikipedia: SourceResult?,
        steam: SourceResult?,
        cacheKey: String,
        cleanTitle: String
    ) -> ResolvedArtworkRecord {
        let cover = sgdb?.cover ?? nintendo?.cover ?? libretro?.cover ?? wikipedia?.cover

        let backdrop = sgdb?.backdrop
            ?? nintendo?.backdrop
            ?? steam?.backdrop
            ?? libretro?.backdrop
            ?? wikipedia?.screenshots.first

        var screenshots: [URL] = []
        var seen = Set<String>()
        let candidates = (steam?.screenshots ?? []) + (libretro?.screenshots ?? []) + (wikipedia?.screenshots ?? [])
        for url in candidates {
            guard screenshots.count < maxScreenshots else { break }
            if seen.insert(url.absoluteString).inserted {
                screenshots.append(url)
            }
        }

        let synopsis = [nintendo?.synopsis, steam?.synopsis, wikipedia?.synopsis]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }

        let genres = !(nintendo?.genres.isEmpty ?? true) ? nintendo!.genres : (steam?.genres ?? [])
        let developer = nintendo?.developer ?? steam?.developer
        let releaseDate = nintendo?.releaseDate ?? steam?.releaseDate ?? wikipedia?.releaseDate

        let sources = [sgdb, nintendo, libretro, wikipedia, steam].compactMap { $0?.source }

        return ResolvedArtworkRecord(
            cacheKey: cacheKey,
            cleanTitle: cleanTitle,
            coverURL: cover,
            backdropURL: backdrop,
            screenshotURLs: screenshots,
            synopsis: synopsis,
            genres: genres,
            developer: developer,
            releaseDate: releaseDate,
            trailerURL: steam?.trailer,
            sources: sources
        )
    }

    // MARK: - Level 1: SteamGridDB API v2 (optional key)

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

    private nonisolated func lookupSteamGridDB(cleanTitle: String, key: String?) async -> SourceResult? {
        guard let key,
              let encoded = cleanTitle.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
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

        async let gridURL = fetchSGDBAssetURL(
            endpoint: "https://www.steamgriddb.com/api/v2/grids/game/\(firstGame.id)?dimensions=600x900",
            apiKey: key
        )
        async let heroURL = fetchSGDBAssetURL(
            endpoint: "https://www.steamgriddb.com/api/v2/heroes/game/\(firstGame.id)",
            apiKey: key
        )

        guard let cover = await gridURL else { return nil }
        return SourceResult(source: "sgdb", cover: cover, backdrop: await heroURL)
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

    // MARK: - Level 2: Nintendo eShop EU (Switch / 3DS, no key)

    private nonisolated func lookupNintendoEshop(console: ConsoleID, cleanTitle: String) async -> SourceResult? {
        let systemFilter: String
        switch console {
        case .switch: systemFilter = "nintendoswitch*"
        case .threeDS: systemFilter = "nintendo3ds*"
        default: return nil
        }

        var components = URLComponents(string: "https://searching.nintendo-europe.com/es/select")
        components?.queryItems = [
            URLQueryItem(name: "q", value: cleanTitle),
            URLQueryItem(name: "fq", value: "type:GAME AND system_type:\(systemFilter)"),
            URLQueryItem(name: "rows", value: "8"),
            URLQueryItem(name: "wt", value: "json")
        ]
        guard let url = components?.url,
              let root = await fetchJSON(url) as? [String: Any],
              let response = root["response"] as? [String: Any],
              let docs = response["docs"] as? [[String: Any]],
              let doc = Self.bestTitleMatch(docs, query: cleanTitle, titleKey: "title") else {
            return nil
        }

        var result = SourceResult(source: "nintendo")
        result.cover = Self.httpsURL(doc["image_url"] as? String)
            ?? Self.httpsURL(doc["image_url_sq_s"] as? String)
        result.backdrop = Self.httpsURL(doc["image_url_h2x1_s"] as? String)
        result.synopsis = Self.cleanText(doc["product_catalog_description_s"] as? String)
            ?? Self.cleanText(doc["excerpt"] as? String)
        result.genres = (doc["pretty_game_categories_txt"] as? [String]) ?? []
        result.developer = (doc["developer"] as? String) ?? (doc["publisher"] as? String)
        if let pretty = doc["pretty_date_s"] as? String, !pretty.isEmpty {
            result.releaseDate = pretty.replacingOccurrences(of: "-", with: "/")
        }
        return result
    }

    // MARK: - Level 3: libretro-thumbnails via GitHub raw (no key)

    private nonisolated func lookupLibretroThumbnails(game: Game, cleanTitle: String) async -> SourceResult? {
        // libretro has no Switch repository; skip the useless probes.
        guard game.console != .switch,
              let systemFolder = Self.libretroSystemFolder(for: game.console) else {
            return nil
        }
        let repo = systemFolder.replacingOccurrences(of: " ", with: "_")
        guard let encodedRepo = repo.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            return nil
        }
        let base = "https://raw.githubusercontent.com/libretro-thumbnails/\(encodedRepo)/master"

        let candidates = RomTitleNormalizer.libretroCandidates(forRawFilename: game.title, cleanTitle: cleanTitle)

        for candidate in candidates {
            guard let encodedTitle = candidate.addingPercentEncoding(withAllowedCharacters: Self.pathComponentAllowed),
                  let boxartURL = URL(string: "\(base)/Named_Boxarts/\(encodedTitle).png") else {
                continue
            }
            guard await urlExists(boxartURL) else { continue }

            async let snapProbe = probe(URL(string: "\(base)/Named_Snaps/\(encodedTitle).png"))
            async let titleProbe = probe(URL(string: "\(base)/Named_Titles/\(encodedTitle).png"))
            let snap = await snapProbe
            let titleScreen = await titleProbe

            var result = SourceResult(source: "libretro")
            result.cover = boxartURL
            result.backdrop = snap ?? titleScreen
            result.screenshots = [snap, titleScreen].compactMap { $0 }
            return result
        }

        return nil
    }

    private nonisolated func probe(_ url: URL?) async -> URL? {
        guard let url else { return nil }
        return await urlExists(url) ? url : nil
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

    // MARK: - Level 4: Wikipedia REST (no key)

    private nonisolated func lookupWikipedia(console: ConsoleID, cleanTitle: String) async -> SourceResult? {
        guard let summary = await findWikipediaGameSummary(cleanTitle: cleanTitle),
              let canonical = (summary["titles"] as? [String: Any])?["canonical"] as? String else {
            return nil
        }

        let originalImage = (summary["originalimage"] as? [String: Any])?["source"] as? String
        let cover = Self.httpsURL(originalImage)

        async let spanishExtract = fetchSpanishWikipediaExtract(englishTitle: canonical)
        async let screenshots = fetchWikipediaScreenshots(canonicalTitle: canonical, coverURL: cover)

        var result = SourceResult(source: "wikipedia")
        result.cover = cover

        let englishExtract = Self.cleanText(summary["extract"] as? String)
        result.synopsis = await spanishExtract ?? englishExtract
        result.screenshots = await screenshots

        if let description = summary["description"] as? String,
           let year = description.range(of: #"\b(19|20)\d{2}\b"#, options: .regularExpression) {
            result.releaseDate = String(description[year])
        }
        return result
    }

    /// Resolves the English Wikipedia summary of the *video game* article (not a franchise page).
    private nonisolated func findWikipediaGameSummary(cleanTitle: String) async -> [String: Any]? {
        for title in ["\(cleanTitle) (video game)", cleanTitle] {
            if let summary = await fetchWikipediaSummary(host: "en.wikipedia.org", title: title),
               Self.isVideoGameArticle(summary) {
                return summary
            }
        }

        // Fallback: full-text search, then validate each hit through the summary endpoint.
        var components = URLComponents(string: "https://en.wikipedia.org/w/api.php")
        components?.queryItems = [
            URLQueryItem(name: "action", value: "query"),
            URLQueryItem(name: "list", value: "search"),
            URLQueryItem(name: "srsearch", value: "\(cleanTitle) video game"),
            URLQueryItem(name: "srlimit", value: "3"),
            URLQueryItem(name: "format", value: "json")
        ]
        guard let url = components?.url,
              let root = await fetchJSON(url) as? [String: Any],
              let hits = (root["query"] as? [String: Any])?["search"] as? [[String: Any]] else {
            return nil
        }

        let wanted = Self.normalizedMatchKey(cleanTitle)
        for hit in hits {
            guard let title = hit["title"] as? String else { continue }
            let hitKey = Self.normalizedMatchKey(
                title.replacingOccurrences(of: #"\s*\(.*\)$"#, with: "", options: .regularExpression)
            )
            guard !wanted.isEmpty, hitKey.hasPrefix(wanted) || wanted.hasPrefix(hitKey) else { continue }
            if let summary = await fetchWikipediaSummary(host: "en.wikipedia.org", title: title),
               Self.isVideoGameArticle(summary) {
                return summary
            }
        }
        return nil
    }

    private nonisolated func fetchWikipediaSummary(host: String, title: String) async -> [String: Any]? {
        let pathTitle = title.replacingOccurrences(of: " ", with: "_")
        guard let encoded = pathTitle.addingPercentEncoding(withAllowedCharacters: Self.pathComponentAllowed),
              let url = URL(string: "https://\(host)/api/rest_v1/page/summary/\(encoded)") else {
            return nil
        }
        return await fetchJSON(url) as? [String: Any]
    }

    private static func isVideoGameArticle(_ summary: [String: Any]) -> Bool {
        guard (summary["type"] as? String) == "standard",
              let description = (summary["description"] as? String)?.lowercased() else {
            return false
        }
        return description.contains("video game")
            && !description.contains("franchise")
            && !description.contains("series")
    }

    private nonisolated func fetchSpanishWikipediaExtract(englishTitle: String) async -> String? {
        var components = URLComponents(string: "https://en.wikipedia.org/w/api.php")
        components?.queryItems = [
            URLQueryItem(name: "action", value: "query"),
            URLQueryItem(name: "prop", value: "langlinks"),
            URLQueryItem(name: "lllang", value: "es"),
            URLQueryItem(name: "titles", value: englishTitle.replacingOccurrences(of: "_", with: " ")),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "formatversion", value: "2")
        ]
        guard let url = components?.url,
              let root = await fetchJSON(url) as? [String: Any],
              let pages = (root["query"] as? [String: Any])?["pages"] as? [[String: Any]],
              let links = pages.first?["langlinks"] as? [[String: Any]],
              let spanishTitle = links.first?["title"] as? String,
              let summary = await fetchWikipediaSummary(host: "es.wikipedia.org", title: spanishTitle) else {
            return nil
        }
        return Self.cleanText(summary["extract"] as? String)
    }

    /// Fair-use screenshots are uploaded locally to `/wikipedia/en/`; Commons files are usually
    /// photos of people or hardware, so they are excluded together with the cover itself.
    private nonisolated func fetchWikipediaScreenshots(canonicalTitle: String, coverURL: URL?) async -> [URL] {
        guard let encoded = canonicalTitle.addingPercentEncoding(withAllowedCharacters: Self.pathComponentAllowed),
              let url = URL(string: "https://en.wikipedia.org/api/rest_v1/page/media-list/\(encoded)"),
              let root = await fetchJSON(url) as? [String: Any],
              let items = root["items"] as? [[String: Any]] else {
            return []
        }

        let coverFile = coverURL?.lastPathComponent.removingPercentEncoding?.lowercased()
        var shots: [URL] = []
        for item in items where (item["type"] as? String) == "image" {
            guard let srcset = item["srcset"] as? [[String: Any]],
                  let src = (srcset.last?["src"] as? String) ?? (srcset.first?["src"] as? String),
                  src.contains("/wikipedia/en/") else {
                continue
            }
            if let coverFile, !coverFile.isEmpty,
               (src.removingPercentEncoding ?? src).lowercased().contains(coverFile) {
                continue
            }
            if let shot = Self.httpsURL(src) {
                shots.append(shot)
            }
            if shots.count >= 4 { break }
        }
        return shots
    }

    // MARK: - Level 5: Steam Store (no key)

    private nonisolated func lookupSteamStore(cleanTitle: String) async -> SourceResult? {
        var searchComponents = URLComponents(string: "https://store.steampowered.com/api/storesearch/")
        searchComponents?.queryItems = [
            URLQueryItem(name: "term", value: cleanTitle),
            URLQueryItem(name: "l", value: "spanish"),
            URLQueryItem(name: "cc", value: "ES")
        ]
        let wanted = Self.normalizedMatchKey(cleanTitle)
        guard !wanted.isEmpty,
              let searchURL = searchComponents?.url,
              let searchRoot = await fetchJSON(searchURL) as? [String: Any],
              let items = searchRoot["items"] as? [[String: Any]],
              // Only accept exact title matches: a wrong trailer is worse than none.
              let match = items.first(where: { Self.normalizedMatchKey(($0["name"] as? String) ?? "") == wanted }),
              let appID = (match["id"] as? Int).map(String.init) ?? (match["id"] as? String) else {
            return nil
        }

        var detailComponents = URLComponents(string: "https://store.steampowered.com/api/appdetails")
        detailComponents?.queryItems = [
            URLQueryItem(name: "appids", value: appID),
            URLQueryItem(name: "l", value: "spanish")
        ]
        guard let detailURL = detailComponents?.url,
              let detailRoot = await fetchJSON(detailURL) as? [String: Any],
              let entry = detailRoot[appID] as? [String: Any],
              (entry["success"] as? Bool) == true,
              let data = entry["data"] as? [String: Any] else {
            return nil
        }

        var result = SourceResult(source: "steam")
        result.synopsis = Self.cleanText(data["short_description"] as? String)
        result.screenshots = ((data["screenshots"] as? [[String: Any]]) ?? [])
            .compactMap { Self.httpsURL($0["path_full"] as? String) }
            .prefix(8)
            .map { $0 }
        result.backdrop = result.screenshots.first ?? Self.httpsURL(data["header_image"] as? String)
        result.genres = ((data["genres"] as? [[String: Any]]) ?? []).compactMap { $0["description"] as? String }
        result.developer = (data["developers"] as? [String])?.first
        result.releaseDate = (data["release_date"] as? [String: Any])?["date"] as? String

        if let movies = data["movies"] as? [[String: Any]] {
            let preferred = movies.first(where: { ($0["highlight"] as? Bool) == true }) ?? movies.first
            result.trailer = Self.steamMovieURL(preferred)
        }
        return result
    }

    private static func steamMovieURL(_ movie: [String: Any]?) -> URL? {
        guard let movie else { return nil }
        if let hls = httpsURL(movie["hls_h264"] as? String) {
            return hls
        }
        // Older appdetails payloads expose progressive MP4 renditions instead of HLS.
        if let mp4 = movie["mp4"] as? [String: Any] {
            return httpsURL(mp4["max"] as? String) ?? httpsURL(mp4["480"] as? String)
        }
        return nil
    }

    // MARK: - Networking helpers

    private nonisolated func fetchJSON(_ url: URL) async -> Any? {
        var req = URLRequest(url: url)
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, resp) = try? await httpClient.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            return nil
        }
        return try? JSONSerialization.jsonObject(with: data)
    }

    private nonisolated func urlExists(_ url: URL) async -> Bool {
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 5
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        guard let (_, resp) = try? await httpClient.data(for: req),
              let http = resp as? HTTPURLResponse else {
            return false
        }
        return (200...299).contains(http.statusCode)
    }

    /// Path-safe characters for a single URL path component (`/`, `?`, `#`, `&` are escaped).
    private static let pathComponentAllowed: CharacterSet = {
        var set = CharacterSet.urlPathAllowed
        set.remove(charactersIn: "/?#&+")
        return set
    }()

    // MARK: - Text helpers

    /// Lowercased, diacritic-folded, alphanumeric-only key used to compare titles across sources.
    static func normalizedMatchKey(_ title: String) -> String {
        let folded = title
            .replacingOccurrences(of: "™", with: "")
            .replacingOccurrences(of: "®", with: "")
            .folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
            .lowercased()
        return String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    private static func bestTitleMatch(_ docs: [[String: Any]], query: String, titleKey: String) -> [String: Any]? {
        let wanted = normalizedMatchKey(query)
        guard !wanted.isEmpty else { return nil }
        if let exact = docs.first(where: { normalizedMatchKey(($0[titleKey] as? String) ?? "") == wanted }) {
            return exact
        }
        return docs.first { doc in
            let key = normalizedMatchKey((doc[titleKey] as? String) ?? "")
            guard key.count >= 4 else { return false }
            return key.hasPrefix(wanted) || wanted.hasPrefix(key)
        }
    }

    private static func httpsURL(_ raw: String?) -> URL? {
        guard var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        if value.hasPrefix("//") {
            value = "https:" + value
        } else if value.hasPrefix("http://") {
            value = "https://" + String(value.dropFirst("http://".count))
        }
        return URL(string: value)
    }

    private static func cleanText(_ raw: String?) -> String? {
        guard var text = raw, !text.isEmpty else { return nil }
        text = text.replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        let entities = [
            "&quot;": "\"", "&#39;": "'", "&apos;": "'", "&amp;": "&",
            "&lt;": "<", "&gt;": ">", "&nbsp;": " ", "&reg;": "®", "&trade;": "™"
        ]
        for (entity, replacement) in entities {
            text = text.replacingOccurrences(of: entity, with: replacement)
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    // MARK: - Applying records to games

    private static func isPlaceholder(_ url: URL?) -> Bool {
        guard let url else { return true }
        return url.scheme == "kernel-mock" || url.absoluteString.isEmpty
    }

    private static func isPlaceholderSynopsis(_ synopsis: String) -> Bool {
        let trimmed = synopsis.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed.hasPrefix("Streaming")
    }

    /// Fills only placeholder or missing fields: manifest-provided values always win.
    static func applying(record: ResolvedArtworkRecord, to game: Game) -> Game {
        let cover = isPlaceholder(game.coverUrl) ? (record.coverURL ?? game.coverUrl) : game.coverUrl
        let backdrop: URL?
        if isPlaceholder(game.backdropUrl) {
            backdrop = record.backdropURL ?? (game.backdropUrl == nil ? nil : record.coverURL) ?? game.backdropUrl
        } else {
            backdrop = game.backdropUrl
        }
        let releaseDate = (game.releaseDate.isEmpty || game.releaseDate == "Desconocida")
            ? (record.releaseDate ?? game.releaseDate)
            : game.releaseDate
        let developer = (game.developer?.isEmpty ?? true) ? (record.developer ?? game.developer) : game.developer

        return Game(
            id: game.id,
            title: record.cleanTitle,
            console: game.console,
            releaseDate: releaseDate,
            synopsis: isPlaceholderSynopsis(game.synopsis) ? (record.synopsis ?? game.synopsis) : game.synopsis,
            coverUrl: cover,
            backdropUrl: backdrop,
            trailerUrl: game.trailerUrl ?? record.trailerURL,
            romUrl: game.romUrl,
            format: game.format,
            fileSizeBytes: game.fileSizeBytes,
            requiresJIT: game.requiresJIT,
            genres: game.genres.isEmpty ? record.genres : game.genres,
            developer: developer,
            estimatedPlaytimeHours: game.estimatedPlaytimeHours,
            screenshotUrls: game.screenshotUrls.isEmpty ? record.screenshotURLs : game.screenshotUrls
        )
    }

    // MARK: - Disk persistence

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
