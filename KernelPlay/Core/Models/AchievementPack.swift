import Foundation

/// A set of in-game achievements for one game, evaluated on-device (no account, no server).
///
/// Packs are plain JSON (`.kplogros`). Triggers use the rcheevos condition syntax
/// (e.g. `0xH1f2e>=96`) over the rcheevos address space of the console, so any condition editor
/// that speaks that syntax can author them. Packs ship inside the app (`Resources/AchievementPacks`)
/// or are imported/shared by users.
public struct AchievementPack: Codable, Identifiable, Hashable, Sendable {
    public static let fileExtension = "kplogros"
    public static let currentFormat = 1

    public var format: Int
    /// Stable identifier, e.g. `kp.snes.super-mario-world`.
    public var id: String
    public var console: ConsoleID
    public var title: String
    /// rcheevos ROM hashes (lowercase MD5) of the versions this pack was written for.
    public var hashes: [String]
    /// Extra titles used to match a game when its hash is unknown (compared normalized).
    public var titles: [String]
    public var author: String
    public var version: Int
    /// Where the memory addresses come from, shown in the credits.
    public var source: String?
    public var license: String?
    public var notes: String?
    public var achievements: [PackAchievement]

    public init(
        id: String,
        console: ConsoleID,
        title: String,
        hashes: [String] = [],
        titles: [String] = [],
        author: String,
        version: Int = 1,
        source: String? = nil,
        license: String? = nil,
        notes: String? = nil,
        achievements: [PackAchievement] = []
    ) {
        self.format = Self.currentFormat
        self.id = id
        self.console = console
        self.title = title
        self.hashes = hashes
        self.titles = titles
        self.author = author
        self.version = version
        self.source = source
        self.license = license
        self.notes = notes
        self.achievements = achievements
    }

    public var totalPoints: Int { achievements.reduce(0) { $0 + $1.points } }

    /// True when this pack was written for `game` (ROM hash first, then title).
    public func matches(console: ConsoleID, hash: String?, title: String) -> Bool {
        guard console == self.console else { return false }
        if let hash, !hash.isEmpty, hashes.contains(where: { $0.caseInsensitiveCompare(hash) == .orderedSame }) {
            return true
        }
        let key = Self.titleKey(title)
        guard !key.isEmpty else { return false }
        return ([self.title] + titles).contains { Self.titleKey($0) == key }
    }

    /// Lowercased, diacritic-folded, alphanumeric-only title, ignoring a leading article.
    public static func titleKey(_ title: String) -> String {
        let cleaned = RomTitleNormalizer.normalize(title)
            .folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
            .lowercased()
        var key = String(cleaned.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
        if key.hasPrefix("the"), key.count > 6 { key.removeFirst(3) }
        return key
    }
}

public struct PackAchievement: Codable, Identifiable, Hashable, Sendable {
    /// Unique inside the pack. Never reuse an id for a different achievement.
    public var id: Int
    public var title: String
    public var description: String
    public var points: Int
    /// rcheevos trigger (`0xH1234=1_0xH5678>3`).
    public var trigger: String
    /// SF Symbol shown in lists and toasts.
    public var symbol: String?
    /// Trophy tier: `bronze`, `silver`, `gold` or `platinum`. When missing it comes from `points`.
    public var tier: String?
    /// Reference picture of the trophy: `data:image/png;base64,...`, an https URL or a bundled
    /// image name. Shown inside the medal; the symbol is used when missing.
    public var image: String?

    public init(
        id: Int,
        title: String,
        description: String,
        points: Int,
        trigger: String,
        symbol: String? = nil,
        tier: String? = nil,
        image: String? = nil
    ) {
        self.id = id
        self.title = title
        self.description = description
        self.points = points
        self.trigger = trigger
        self.symbol = symbol
        self.tier = tier
        self.image = image
    }

    /// Tier shown on the medal (explicit `tier`, else derived from the points).
    public var trophyTier: MilestoneTier {
        tier.flatMap(MilestoneTier.init(name:)) ?? .forPoints(points)
    }
}

extension ConsoleID {
    /// rcheevos console id used to map core memory for local packs (nil: no memory map).
    public var rcheevosConsoleID: UInt32? {
        switch self {
        case .megadrive: return 1
        case .n64: return 2
        case .snes: return 3
        case .gba: return 5
        case .ps1: return 12
        case .gamecube: return 16
        case .nds: return 18
        case .wii: return 19
        case .psp: return 41
        case .threeDS: return 62
        case .switch: return nil
        }
    }
}
