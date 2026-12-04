import Foundation
import Observation

/// One cheat code of a game (Game Genie, Action Replay, GameShark, raw RAM codes…).
public struct CheatCode: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    /// Raw code text as typed or pasted; several lines are joined with `+` for the core.
    public var code: String
    public var enabled: Bool

    public init(id: UUID = UUID(), name: String, code: String, enabled: Bool = true) {
        self.id = id
        self.name = name
        self.code = code
        self.enabled = enabled
    }

    /// Code in the form libretro cores expect: lines and spaces between codes become `+`.
    public var normalizedCode: String {
        code
            .components(separatedBy: CharacterSet.newlines.union(CharacterSet(charactersIn: ",;")))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "+")
    }
}

/// Per-game cheats, saved next to the game's saves (`Saves/<console>/<game>/cheats.json`)
/// so they travel with save backups.
@MainActor
@Observable
public final class CheatStore {
    public static let shared = CheatStore()

    /// "console/gameID" -> cheats (loaded lazily).
    private var cache: [String: [CheatCode]] = [:]

    private init() {}

    public static func fileURL(console: ConsoleID, gameID: String) -> URL {
        StorageLayout.savesDirectory(console: console, gameID: gameID)
            .appendingPathComponent("cheats.json", isDirectory: false)
    }

    public func cheats(console: ConsoleID, gameID: String) -> [CheatCode] {
        let key = "\(console.rawValue)/\(gameID)"
        if let cached = cache[key] { return cached }
        let url = Self.fileURL(console: console, gameID: gameID)
        let loaded = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([CheatCode].self, from: $0) } ?? []
        cache[key] = loaded
        return loaded
    }

    public func activeCodes(console: ConsoleID, gameID: String) -> [String] {
        cheats(console: console, gameID: gameID)
            .filter(\.enabled)
            .map(\.normalizedCode)
            .filter { !$0.isEmpty }
    }

    public func save(_ cheats: [CheatCode], console: ConsoleID, gameID: String) {
        cache["\(console.rawValue)/\(gameID)"] = cheats
        let url = Self.fileURL(console: console, gameID: gameID)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if cheats.isEmpty {
            try? FileManager.default.removeItem(at: url)
        } else if let data = try? JSONEncoder().encode(cheats) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Forgets cached data (after a backup restore).
    public func reload() {
        cache.removeAll()
    }
}
