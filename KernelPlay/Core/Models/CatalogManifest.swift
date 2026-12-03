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

public struct CatalogSource: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public var name: String
    public var manifestURL: URL
    public var authType: SourceAuthType
    public var isEnabled: Bool
    public var lastSyncedAt: Date?
    public var lastGameCount: Int
    public var lastRejectedFormatCount: Int

    public init(
        id: String = UUID().uuidString,
        name: String,
        manifestURL: URL,
        authType: SourceAuthType = .none,
        isEnabled: Bool = true,
        lastSyncedAt: Date? = nil,
        lastGameCount: Int = 0,
        lastRejectedFormatCount: Int = 0
    ) {
        self.id = id
        self.name = name
        self.manifestURL = manifestURL
        self.authType = authType
        self.isEnabled = isEnabled
        self.lastSyncedAt = lastSyncedAt
        self.lastGameCount = lastGameCount
        self.lastRejectedFormatCount = lastRejectedFormatCount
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
