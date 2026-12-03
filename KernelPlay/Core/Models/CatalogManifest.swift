import Foundation

/// Matches the lightweight JSON catalog manifest specification (zero massive remote directory scans).
public struct CatalogManifest: Codable, Equatable, Sendable {
    public let catalogVersion: Int
    public let serverName: String
    public let authType: SourceAuthType
    public let games: [Game]

    public init(
        catalogVersion: Int = 1,
        serverName: String,
        authType: SourceAuthType = .none,
        games: [Game]
    ) {
        self.catalogVersion = catalogVersion
        self.serverName = serverName
        self.authType = authType
        self.games = games
    }
}

public enum CatalogSourceKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case jsonManifest = "json"
    case teldrive = "teldrive"
    case telegramDirect = "telegram_direct"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .jsonManifest: return "Manifiesto JSON (LAN / HTTPS)"
        case .teldrive: return "Teldrive (Nube Telegram)"
        case .telegramDirect: return "Telegram Directo (MTProto iOS)"
        }
    }
}

public struct CatalogSource: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public var name: String
    public var sourceKind: CatalogSourceKind
    public var manifestURL: URL
    public var rootPath: String
    public var authType: SourceAuthType
    public var isEnabled: Bool
    public var lastSyncedAt: Date?
    public var lastGameCount: Int
    public var lastRejectedFormatCount: Int
    public var lastFoldersScanned: Int

    public init(
        id: String = UUID().uuidString,
        name: String,
        sourceKind: CatalogSourceKind = .jsonManifest,
        manifestURL: URL,
        rootPath: String = "/",
        authType: SourceAuthType = .none,
        isEnabled: Bool = true,
        lastSyncedAt: Date? = nil,
        lastGameCount: Int = 0,
        lastRejectedFormatCount: Int = 0,
        lastFoldersScanned: Int = 0
    ) {
        self.id = id
        self.name = name
        self.sourceKind = sourceKind
        self.manifestURL = manifestURL
        self.rootPath = rootPath.isEmpty ? "/" : rootPath
        self.authType = authType
        self.isEnabled = isEnabled
        self.lastSyncedAt = lastSyncedAt
        self.lastGameCount = lastGameCount
        self.lastRejectedFormatCount = lastRejectedFormatCount
        self.lastFoldersScanned = lastFoldersScanned
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, sourceKind, manifestURL, rootPath, authType, isEnabled
        case lastSyncedAt, lastGameCount, lastRejectedFormatCount, lastFoldersScanned
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        sourceKind = try container.decodeIfPresent(CatalogSourceKind.self, forKey: .sourceKind) ?? .jsonManifest
        manifestURL = try container.decode(URL.self, forKey: .manifestURL)
        rootPath = try container.decodeIfPresent(String.self, forKey: .rootPath) ?? "/"
        authType = try container.decodeIfPresent(SourceAuthType.self, forKey: .authType) ?? .none
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        lastSyncedAt = try container.decodeIfPresent(Date.self, forKey: .lastSyncedAt)
        lastGameCount = try container.decodeIfPresent(Int.self, forKey: .lastGameCount) ?? 0
        lastRejectedFormatCount = try container.decodeIfPresent(Int.self, forKey: .lastRejectedFormatCount) ?? 0
        lastFoldersScanned = try container.decodeIfPresent(Int.self, forKey: .lastFoldersScanned) ?? 0
    }
}

/// Validates every game entry in a remote JSON catalog without touching any game binary over the network.
public struct CatalogValidationSummary: Equatable, Sendable {
    public let totalGames: Int
    public let streamableGames: Int
    public let rejectedGames: [(gameID: String, title: String, message: String)]

    public static func == (lhs: CatalogValidationSummary, rhs: CatalogValidationSummary) -> Bool {
        lhs.totalGames == rhs.totalGames
            && lhs.streamableGames == rhs.streamableGames
            && lhs.rejectedGames.count == rhs.rejectedGames.count
    }

    public static func inspect(_ games: [Game]) -> CatalogValidationSummary {
        var rejected: [(String, String, String)] = []
        var validCount = 0

        for game in games {
            let result = game.formatValidation
            if result.isValid {
                validCount += 1
            } else if let msg = result.warningMessage {
                rejected.append((game.id, game.title, msg))
            }
        }

        return CatalogValidationSummary(
            totalGames: games.count,
            streamableGames: validCount,
            rejectedGames: rejected
        )
    }
}
