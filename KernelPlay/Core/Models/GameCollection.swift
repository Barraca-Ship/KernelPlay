import Foundation

public enum CollectionKind: String, Codable, Sendable {
    case systemSmart
    case userCustom
}

public enum SmartCollectionRule: Codable, Hashable, Sendable {
    case pending
    case completed
    case favorites
    case console(ConsoleID)
    case genre(String)
}

public struct GameCollection: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public var name: String
    public let kind: CollectionKind
    public let smartRule: SmartCollectionRule?
    public var gameIDs: [String]
    public var iconSymbol: String
    public let createdAt: Date

    public init(
        id: String = UUID().uuidString,
        name: String,
        kind: CollectionKind = .userCustom,
        smartRule: SmartCollectionRule? = nil,
        gameIDs: [String] = [],
        iconSymbol: String = "rectangle.stack.fill",
        createdAt: Date = .now
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.smartRule = smartRule
        self.gameIDs = gameIDs
        self.iconSymbol = iconSymbol
        self.createdAt = createdAt
    }

    public static let defaultCollections: [GameCollection] = [
        GameCollection(
            id: "smart-favorites",
            name: "Favoritos",
            kind: .systemSmart,
            smartRule: .favorites,
            gameIDs: ["switch-01007EF00011E000", "gamecube-GM8E01", "snes-CT", "psp-ULUS10509"],
            iconSymbol: "heart.fill"
        ),
        GameCollection(
            id: "smart-pending",
            name: "Pendientes",
            kind: .systemSmart,
            smartRule: .pending,
            gameIDs: ["switch-0100F2C0115B6000", "ps1-SLUS00707", "3ds-0004000000055D00"],
            iconSymbol: "bookmark.fill"
        ),
        GameCollection(
            id: "smart-completed",
            name: "Completados",
            kind: .systemSmart,
            smartRule: .completed,
            gameIDs: ["gba-BPEE", "n64-NSME"],
            iconSymbol: "checkmark.seal.fill"
        ),
        GameCollection(
            id: "smart-switch",
            name: "Switch",
            kind: .systemSmart,
            smartRule: .console(.switch),
            gameIDs: [],
            iconSymbol: "switch.2"
        ),
        GameCollection(
            id: "smart-jrpg",
            name: "JRPGs",
            kind: .systemSmart,
            smartRule: .genre("JRPG"),
            gameIDs: [],
            iconSymbol: "sparkles"
        ),
        GameCollection(
            id: "smart-multiplayer",
            name: "Multijugador",
            kind: .systemSmart,
            smartRule: .genre("Multijugador"),
            gameIDs: [],
            iconSymbol: "person.2.fill"
        )
    ]
}
