import Foundation
import Observation
import UIKit

/// Local player profile (Steam-style card): name, bio, avatar, banner, accent colour and a
/// favourite game. Everything stays on the device in `appData/profile/`.
@MainActor
@Observable
public final class ProfileStore {
    public static let shared = ProfileStore()

    public struct Profile: Codable, Equatable, Sendable {
        public var displayName: String = ""
        public var bio: String = ""
        public var accentHex: String = "#4F8BFF"
        public var favoriteGameID: String?
        public var useRetroAchievementsAvatar: Bool = false
        public var createdAt: Date = .now

        public init() {}

        // Tolerant decoding so new fields never wipe an existing profile.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? ""
            bio = try c.decodeIfPresent(String.self, forKey: .bio) ?? ""
            accentHex = try c.decodeIfPresent(String.self, forKey: .accentHex) ?? "#4F8BFF"
            favoriteGameID = try c.decodeIfPresent(String.self, forKey: .favoriteGameID)
            useRetroAchievementsAvatar = try c.decodeIfPresent(Bool.self, forKey: .useRetroAchievementsAvatar) ?? false
            createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? .now
        }
    }

    /// Accent colours offered in the editor (banner gradient, level ring, highlights).
    public nonisolated static let accentPresets: [String] = [
        "#4F8BFF", "#9B5CFF", "#FF4F9A", "#FF6B3D", "#F5C542", "#2FD27A", "#22C7D6", "#C0C7D1"
    ]

    public private(set) var profile = Profile()
    public private(set) var avatarImage: UIImage?
    public private(set) var bannerImage: UIImage?

    private let directory: URL
    private var profileURL: URL { directory.appendingPathComponent("profile.json") }
    private var avatarURL: URL { directory.appendingPathComponent("avatar.jpg") }
    private var bannerURL: URL { directory.appendingPathComponent("banner.jpg") }

    private init() {
        StorageLayout.ensurePersistentDirectoriesExist()
        directory = StorageLayout.appDataDirectory.appendingPathComponent("profile", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: profileURL),
           let decoded = try? JSONDecoder().decode(Profile.self, from: data) {
            profile = decoded
        }
        avatarImage = UIImage(contentsOfFile: avatarURL.path)
        bannerImage = UIImage(contentsOfFile: bannerURL.path)
    }

    /// Name shown on the card: the user's own, else the RetroAchievements username, else "Jugador".
    public func resolvedName(retroAchievementsUser: String?) -> String {
        let trimmed = profile.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let retroAchievementsUser, !retroAchievementsUser.isEmpty { return retroAchievementsUser }
        return "Jugador"
    }

    public func update(_ change: (inout Profile) -> Void) {
        var copy = profile
        change(&copy)
        guard copy != profile else { return }
        profile = copy
        persist()
    }

    public func setAvatar(_ image: UIImage?) {
        avatarImage = image.map { Self.downscaled($0, maxSide: 512) }
        store(avatarImage, at: avatarURL)
    }

    public func setBanner(_ image: UIImage?) {
        bannerImage = image.map { Self.downscaled($0, maxSide: 1600) }
        store(bannerImage, at: bannerURL)
    }

    private func store(_ image: UIImage?, at url: URL) {
        if let image, let data = image.jpegData(compressionQuality: 0.85) {
            try? data.write(to: url, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(profile) else { return }
        try? data.write(to: profileURL, options: .atomic)
    }

    private static func downscaled(_ image: UIImage, maxSide: CGFloat) -> UIImage {
        let longest = max(image.size.width, image.size.height)
        guard longest > maxSide, longest > 0 else { return image }
        let scale = maxSide / longest
        let size = CGSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }
}

/// Player level derived from what the user actually did: hours played, games beaten,
/// KernelPlay milestones and RetroAchievements points.
public struct PlayerLevel: Equatable, Sendable {
    public let level: Int
    public let xp: Int
    public let xpIntoLevel: Int
    public let xpForNextLevel: Int

    public var progress: Double {
        xpForNextLevel > 0 ? Double(xpIntoLevel) / Double(xpForNextLevel) : 0
    }

    /// XP needed to go from `level` to `level + 1` (grows linearly: 100, 150, 200...).
    public static func cost(of level: Int) -> Int { 50 + 50 * max(1, level) }

    public init(xp: Int) {
        var remaining = max(0, xp)
        var level = 1
        while remaining >= Self.cost(of: level) {
            remaining -= Self.cost(of: level)
            level += 1
        }
        self.level = level
        self.xp = max(0, xp)
        self.xpIntoLevel = remaining
        self.xpForNextLevel = Self.cost(of: level)
    }

    public static func xp(hours: Double, beatenGames: Int, completedGames: Int, milestonePoints: Int, retroAchievementsPoints: Int) -> Int {
        Int(hours * 10) + beatenGames * 100 + completedGames * 150 + milestonePoints + retroAchievementsPoints / 2
    }
}
