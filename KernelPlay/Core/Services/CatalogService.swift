import Foundation
import Observation
import Security

/// Lightweight Keychain helper for storing catalog source credentials (Bearer tokens / Cookies / WebDAV passwords / SteamGridDB API key).
public enum SourceCredentialStore {
    private static let service = "com.kernelplay.catalog-credentials"
    public static let steamGridDBKeyAccount = "steamgriddb-api-key"

    public static func saveSecret(_ secret: String, for sourceID: String) {
        let data = Data(secret.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: sourceID
        ]
        SecItemDelete(query as CFDictionary)

        var insert = query
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(insert as CFDictionary, nil)
    }

    public static func saveSecureData(_ data: Data, for account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        guard !data.isEmpty else { return }

        var insert = query
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(insert as CFDictionary, nil)
    }

    public static func loadSecureData(for account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    public static func loadSecret(for sourceID: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: sourceID,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func deleteSecret(for sourceID: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: sourceID
        ]
        SecItemDelete(query as CFDictionary)
    }

    public static func saveSteamGridDBKey(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            deleteSecret(for: steamGridDBKeyAccount)
        } else {
            saveSecret(trimmed, for: steamGridDBKeyAccount)
        }
    }

    public static func loadSteamGridDBKey() -> String? {
        loadSecret(for: steamGridDBKeyAccount)
    }
}

@MainActor
@Observable
public final class CatalogService {
    public static let shared = CatalogService()

    public private(set) var games: [Game] = []
    public private(set) var sources: [CatalogSource] = []
    public private(set) var validationSummary: CatalogValidationSummary = .inspect([])
    public private(set) var isSyncing: Bool = false
    public private(set) var lastSyncError: String?
    /// Games from the user's remote sources; `games` adds the on-device library on top.
    private var remoteGames: [Game] = []
    private var localGames: [Game] = []
    private var gameCredentials: [String: StreamAuthCredential] = [:]
    private var gameSourceProfiles: [String: StreamSourceProfile] = [:]

    private let sourcesURL: URL
    private let catalogCacheGamesURL: URL

    private init() {
        StorageLayout.ensurePersistentDirectoriesExist()
        self.sourcesURL = StorageLayout.appDataDirectory.appendingPathComponent("catalog_sources.json")
        self.catalogCacheGamesURL = StorageLayout.catalogCacheDirectory.appendingPathComponent("catalog_games.json")
        loadPersistedState()
        localGames = LocalLibrary.shared.games
        loadInitialCatalog()
        if sources.contains(where: \.isEnabled) {
            Task { await syncRemoteSources() }
        }
    }

    public func authCredential(for gameID: String) -> StreamAuthCredential {
        gameCredentials[gameID] ?? .none
    }

    public func authCredential(for game: Game) -> StreamAuthCredential {
        let existing = authCredential(for: game.id)
        if existing != .none { return existing }
        if game.id.hasPrefix("teldrive-"),
           let telSource = sources.first(where: { $0.isEnabled && $0.sourceKind == .teldrive }) {
            let secret = SourceCredentialStore.loadSecret(for: telSource.id)
            return Self.makeCredential(authType: telSource.authType, secret: secret)
        }
        return .none
    }

    public func sourceProfile(for game: Game) -> StreamSourceProfile {
        if let profile = gameSourceProfiles[game.id] {
            return profile
        }
        if game.id.hasPrefix("tgdirect-") {
            return .telegramDirect
        }
        return game.id.hasPrefix("teldrive-") ? .teldrive : .standard
    }

    public func games(for consoleID: ConsoleID) -> [Game] {
        games.filter { $0.console == consoleID }
    }

    /// Restores the last synced catalog of the user's own sources. With no enabled source the
    /// library is empty: the app ships no demo games.
    public func loadInitialCatalog() {
        if sources.contains(where: \.isEnabled),
           let cachedData = try? Data(contentsOf: catalogCacheGamesURL),
           let cachedGames = try? JSONDecoder().decode([Game].self, from: cachedData),
           !cachedGames.isEmpty {
            remoteGames = cachedGames
            publishMergedGames()
            return
        }

        remoteGames = []
        publishMergedGames()
    }

    public func addRemoteSource(name: String, manifestURL: URL, authType: SourceAuthType, secret: String?) async {
        let source = CatalogSource(
            name: name.isEmpty ? (manifestURL.host ?? "Fuente JSON") : name,
            sourceKind: .jsonManifest,
            manifestURL: manifestURL,
            rootPath: "/",
            authType: authType
        )
        if let secret, !secret.isEmpty {
            SourceCredentialStore.saveSecret(secret, for: source.id)
        }
        sources.append(source)
        persistSources()
        await syncRemoteSources()
    }

    public func addTeldriveSource(
        name: String,
        baseURL: URL,
        rootPath: String,
        authType: SourceAuthType,
        secret: String?
    ) async {
        let source = CatalogSource(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "Teldrive (\(baseURL.host ?? "Telegram"))"
                : name.trimmingCharacters(in: .whitespacesAndNewlines),
            sourceKind: .teldrive,
            manifestURL: baseURL,
            rootPath: rootPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "/" : rootPath,
            authType: authType
        )
        if let secret, !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            SourceCredentialStore.saveSecret(secret.trimmingCharacters(in: .whitespacesAndNewlines), for: source.id)
        }
        sources.append(source)
        persistSources()
        await syncRemoteSources()
    }

    public func addTelegramDirectSource(
        name: String,
        channelID: String,
        channelTitle: String
    ) async {
        let cleanID = channelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTitle = channelTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        TelegramDirectBridge.shared.saveSelectedChannel(channelID: cleanID, title: cleanTitle)

        let displayName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (cleanTitle.isEmpty ? "Telegram Directo" : cleanTitle)
            : name.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = URL(string: "tgdirect://\(cleanID)") ?? URL(string: "tgdirect://channel")!

        if let existingIdx = sources.firstIndex(where: { $0.sourceKind == .telegramDirect }) {
            sources[existingIdx].name = displayName
            sources[existingIdx].manifestURL = url
            sources[existingIdx].rootPath = cleanID
            sources[existingIdx].isEnabled = true
        } else {
            let source = CatalogSource(
                name: displayName,
                sourceKind: .telegramDirect,
                manifestURL: url,
                rootPath: cleanID,
                authType: .none
            )
            sources.append(source)
        }
        persistSources()
        await syncRemoteSources()
    }

    public func testTeldriveConnection(
        baseURL: URL,
        rootPath: String,
        authType: SourceAuthType,
        secret: String?
    ) async throws -> TeldriveSyncResult {
        let provider = TeldriveCatalogProvider()
        return try await provider.syncCatalog(
            baseURL: baseURL,
            rootPath: rootPath,
            authType: authType,
            secret: secret
        )
    }

    public func removeSource(_ source: CatalogSource) {
        SourceCredentialStore.deleteSecret(for: source.id)
        sources.removeAll { $0.id == source.id }
        persistSources()
        Task { await syncRemoteSources() }
    }

    public func setSourceEnabled(id: String, isEnabled: Bool) {
        guard let idx = sources.firstIndex(where: { $0.id == id }) else { return }
        sources[idx].isEnabled = isEnabled
        persistSources()
        Task { await syncRemoteSources() }
    }

    public func syncRemoteSources() async {
        let activeSources = sources.filter(\.isEnabled)
        guard !activeSources.isEmpty else {
            gameCredentials.removeAll()
            gameSourceProfiles.removeAll()
            lastSyncError = nil
            loadInitialCatalog()
            return
        }

        isSyncing = true
        lastSyncError = nil
        defer { isSyncing = false }

        var aggregatedGames: [Game] = []
        var newCredentials: [String: StreamAuthCredential] = [:]
        var newProfiles: [String: StreamSourceProfile] = [:]
        var updatedSources = sources

        for index in updatedSources.indices {
            var source = updatedSources[index]
            guard source.isEnabled else { continue }

            do {
                let secret = SourceCredentialStore.loadSecret(for: source.id)
                let credential = Self.makeCredential(authType: source.authType, secret: secret)

                switch source.sourceKind {
                case .teldrive:
                    let provider = TeldriveCatalogProvider()
                    let result = try await provider.syncCatalog(
                        baseURL: source.manifestURL,
                        rootPath: source.rootPath,
                        authType: source.authType,
                        secret: secret
                    )
                    source.lastSyncedAt = .now
                    source.lastGameCount = result.games.count
                    source.lastRejectedFormatCount = result.rejectedFiles.count
                    source.lastFoldersScanned = result.foldersScanned
                    updatedSources[index] = source
                    for g in result.games {
                        newCredentials[g.id] = credential
                        newProfiles[g.id] = .teldrive
                    }
                    aggregatedGames.append(contentsOf: result.games)

                case .telegramDirect:
                    let bridge = TelegramDirectBridge.shared
                    _ = bridge.ensureInitializedFromKeychain()
                    let storedChannel = bridge.loadStoredConfig().channelID
                    let targetChannel = storedChannel.isEmpty ? source.rootPath : storedChannel
                    let provider = TelegramDirectCatalogProvider()
                    let result = try await provider.syncCatalog(channelIDRaw: targetChannel, bridge: bridge)
                    source.lastSyncedAt = .now
                    source.lastGameCount = result.games.count
                    source.lastRejectedFormatCount = result.ignoredFiles.count
                    source.lastFoldersScanned = 1
                    updatedSources[index] = source
                    for g in result.games {
                        newCredentials[g.id] = .none
                        newProfiles[g.id] = .telegramDirect
                    }
                    aggregatedGames.append(contentsOf: result.games)

                case .jsonManifest:
                    var request = URLRequest(url: source.manifestURL)
                    request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
                    request.timeoutInterval = 12
                    TeldriveCatalogProvider.applyAuthHeaders(to: &request, authType: source.authType, secret: secret)

                    let (data, response) = try await URLSession.shared.data(for: request)
                    if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                        throw URLError(.badServerResponse)
                    }

                    let manifest = try JSONDecoder().decode(CatalogManifest.self, from: data)
                    let summary = CatalogValidationSummary.inspect(manifest.games)
                    source.lastSyncedAt = .now
                    source.lastGameCount = manifest.games.count
                    source.lastRejectedFormatCount = summary.rejectedGames.count
                    source.lastFoldersScanned = 1
                    updatedSources[index] = source
                    for g in manifest.games {
                        // The source's secret only goes back to the server that published the
                        // manifest; a ROM link to any other host is downloaded without it.
                        newCredentials[g.id] = g.romUrl.isSameOrigin(as: source.manifestURL) ? credential : StreamAuthCredential.none
                        newProfiles[g.id] = .standard
                    }
                    aggregatedGames.append(contentsOf: manifest.games)
                }
            } catch {
                lastSyncError = "No se pudo sincronizar \(source.name): \(error.localizedDescription)"
            }
        }

        sources = updatedSources
        persistSources()

        if !aggregatedGames.isEmpty {
            var seen = Set<String>()
            let deduplicated = aggregatedGames.filter { seen.insert($0.id).inserted }
            let resolved = await ArtworkMetadataResolver.shared.resolveMetadata(
                for: deduplicated,
                steamGridDBApiKey: SourceCredentialStore.loadSteamGridDBKey()
            )
            gameCredentials = newCredentials
            gameSourceProfiles = newProfiles
            remoteGames = resolved
            publishMergedGames()
            persistCatalogCache(resolved)
        }
    }

    /// Called by `LocalLibrary` whenever imported games change.
    public func setLocalGames(_ games: [Game]) {
        localGames = games
        publishMergedGames()
    }

    private func publishMergedGames() {
        let remoteIDs = Set(remoteGames.map(\.id))
        games = remoteGames + localGames.filter { !remoteIDs.contains($0.id) }
        validationSummary = CatalogValidationSummary.inspect(games)
    }

    private func persistCatalogCache(_ games: [Game]) {
        if let data = try? JSONEncoder().encode(games) {
            try? data.write(to: catalogCacheGamesURL, options: .atomic)
        }
    }

    private static func makeCredential(authType: SourceAuthType, secret: String?) -> StreamAuthCredential {
        guard let secret, !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .none
        }
        let clean = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        switch authType {
        case .bearer:
            return .bearer(token: clean)
        case .cookie:
            return .cookie(value: clean)
        case .basic:
            let parts = clean.split(separator: ":", maxSplits: 1)
            if parts.count == 2 {
                return .basic(username: String(parts[0]), password: String(parts[1]))
            }
            return .none
        case .none, .awsSigV4:
            return .none
        }
    }

    private func loadPersistedState() {
        if let decoded = JSONFileStore.load([CatalogSource].self, from: sourcesURL) {
            sources = decoded
        }
    }

    private func persistSources() {
        if let data = try? JSONEncoder().encode(sources) {
            try? data.write(to: sourcesURL, options: .atomic)
        }
    }
}
