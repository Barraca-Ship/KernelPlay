import Foundation
import Observation

/// Achievement packs available on this device and the achievements the player unlocked.
///
/// Bundled packs come from `Resources/AchievementPacks/*.kplogros`; imported and user-made packs
/// live in `KernelPlayData/AchievementPacks`. Unlocks are stored per pack in
/// `KernelPlayData/achievement-unlocks.json` and never leave the device.
@MainActor
@Observable
public final class AchievementPackStore {
    public static let shared = AchievementPackStore()

    public enum StoreError: LocalizedError {
        case unreadable
        case invalid(String)

        public var errorDescription: String? {
            switch self {
            case .unreadable: return "El archivo no es un pack de logros de KernelPlay."
            case .invalid(let reason): return reason
            }
        }
    }

    public private(set) var bundledPacks: [AchievementPack] = []
    public private(set) var userPacks: [AchievementPack] = []
    /// packID -> achievementID -> unlock date.
    public private(set) var unlocks: [String: [Int: Date]] = [:]

    public var allPacks: [AchievementPack] {
        // A user pack with the same id overrides the bundled one (e.g. an edited copy).
        let userIDs = Set(userPacks.map(\.id))
        return (bundledPacks.filter { !userIDs.contains($0.id) } + userPacks)
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    private let fileManager = FileManager.default

    private var userDirectory: URL {
        StorageLayout.appDataDirectory.appendingPathComponent("AchievementPacks", isDirectory: true)
    }

    private var unlocksURL: URL {
        StorageLayout.appDataDirectory.appendingPathComponent("achievement-unlocks.json")
    }

    private init() {
        reload()
    }

    public func reload() {
        bundledPacks = (Bundle.main.urls(forResourcesWithExtension: AchievementPack.fileExtension, subdirectory: nil) ?? [])
            .compactMap { try? Self.decode(Data(contentsOf: $0)) }
        try? fileManager.createDirectory(at: userDirectory, withIntermediateDirectories: true)
        let files = (try? fileManager.contentsOfDirectory(at: userDirectory, includingPropertiesForKeys: nil)) ?? []
        userPacks = files
            .filter { $0.pathExtension.lowercased() == AchievementPack.fileExtension }
            .compactMap { try? Self.decode(Data(contentsOf: $0)) }
        loadUnlocks()
    }

    // MARK: - Lookup

    public func packs(console: ConsoleID, hash: String?, title: String) -> [AchievementPack] {
        allPacks.filter { $0.matches(console: console, hash: hash, title: title) }
    }

    public func packs(for game: Game) -> [AchievementPack] {
        packs(console: game.console, hash: nil, title: game.title)
    }

    public func isUserPack(_ pack: AchievementPack) -> Bool {
        userPacks.contains { $0.id == pack.id }
    }

    public func unlockDate(pack: AchievementPack, achievement: PackAchievement) -> Date? {
        unlocks[pack.id]?[achievement.id]
    }

    public func unlockedCount(_ pack: AchievementPack) -> Int {
        let done = unlocks[pack.id] ?? [:]
        return pack.achievements.filter { done[$0.id] != nil }.count
    }

    public func unlockedPoints(_ pack: AchievementPack) -> Int {
        let done = unlocks[pack.id] ?? [:]
        return pack.achievements.filter { done[$0.id] != nil }.reduce(0) { $0 + $1.points }
    }

    public var totalUnlocked: Int {
        allPacks.reduce(0) { $0 + unlockedCount($1) }
    }

    public var totalAchievements: Int {
        allPacks.reduce(0) { $0 + $1.achievements.count }
    }

    // MARK: - Unlocks

    /// Records an unlock. Returns false when it was already unlocked.
    @discardableResult
    public func unlock(packID: String, achievementID: Int, at date: Date = Date()) -> Bool {
        var done = unlocks[packID] ?? [:]
        guard done[achievementID] == nil else { return false }
        done[achievementID] = date
        unlocks[packID] = done
        saveUnlocks()
        return true
    }

    public func resetProgress(_ pack: AchievementPack) {
        unlocks[pack.id] = nil
        saveUnlocks()
    }

    // MARK: - Import / export

    /// Imports a `.kplogros` file (Files, AirDrop, share sheet). Returns the imported pack.
    @discardableResult
    public func importPack(from url: URL) throws -> AchievementPack {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try importPack(data: Data(contentsOf: url))
    }

    /// Imports a pack downloaded from the community catalog.
    @discardableResult
    public func importPack(data: Data) throws -> AchievementPack {
        let pack = try Self.decode(data)
        try save(pack)
        return pack
    }

    /// Writes a user pack (new, imported or edited in Creator Mode).
    public func save(_ pack: AchievementPack) throws {
        try Self.validate(pack)
        try fileManager.createDirectory(at: userDirectory, withIntermediateDirectories: true)
        let data = try Self.encode(pack)
        try data.write(to: fileURL(for: pack), options: .atomic)
        userPacks.removeAll { $0.id == pack.id }
        userPacks.append(pack)
    }

    public func delete(_ pack: AchievementPack) {
        try? fileManager.removeItem(at: fileURL(for: pack))
        userPacks.removeAll { $0.id == pack.id }
    }

    /// Temporary `.kplogros` file to hand to the share sheet.
    public func exportURL(for pack: AchievementPack) throws -> URL {
        let directory = fileManager.temporaryDirectory.appendingPathComponent("SharedPacks", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(Self.fileName(for: pack))
        try Self.encode(pack).write(to: url, options: .atomic)
        return url
    }

    private func fileURL(for pack: AchievementPack) -> URL {
        userDirectory.appendingPathComponent(Self.fileName(for: pack))
    }

    private static func fileName(for pack: AchievementPack) -> String {
        let safe = pack.id.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "-" ? Character($0) : "_" }
        return String(safe) + "." + AchievementPack.fileExtension
    }

    // MARK: - Coding

    public static func decode(_ data: Data) throws -> AchievementPack {
        guard let pack = try? JSONDecoder().decode(AchievementPack.self, from: data) else {
            throw StoreError.unreadable
        }
        try validate(pack)
        return pack
    }

    public static func encode(_ pack: AchievementPack) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(pack)
    }

    public static func validate(_ pack: AchievementPack) throws {
        guard pack.format <= AchievementPack.currentFormat else {
            throw StoreError.invalid("Este pack necesita una versión más nueva de KernelPlay.")
        }
        guard !pack.id.isEmpty, !pack.title.isEmpty else {
            throw StoreError.invalid("El pack no tiene identificador o título.")
        }
        var seen = Set<Int>()
        for achievement in pack.achievements {
            guard seen.insert(achievement.id).inserted else {
                throw StoreError.invalid("El logro \(achievement.id) está repetido.")
            }
            guard achievement.id > 0 else {
                throw StoreError.invalid("«\(achievement.title)» necesita un id mayor que 0.")
            }
            let size = achievement.trigger.withCString { kp_local_ach_validate($0) }
            guard size > 0 else {
                throw StoreError.invalid("La condición de «\(achievement.title)» no es válida (código \(size)).")
            }
        }
    }

    // MARK: - Persistence

    private struct StoredUnlocks: Codable {
        var packs: [String: [String: Date]]
    }

    private func loadUnlocks() {
        guard fileManager.fileExists(atPath: unlocksURL.path) else {
            unlocks = [:]
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let stored = JSONFileStore.load(StoredUnlocks.self, from: unlocksURL, decoder: decoder) else { return }
        unlocks = stored.packs.mapValues { byID in
            Dictionary(uniqueKeysWithValues: byID.compactMap { key, date in Int(key).map { ($0, date) } })
        }
    }

    private func saveUnlocks() {
        let stored = StoredUnlocks(packs: unlocks.mapValues { byID in
            Dictionary(uniqueKeysWithValues: byID.map { (String($0.key), $0.value) })
        })
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(stored) else { return }
        try? fileManager.createDirectory(at: StorageLayout.appDataDirectory, withIntermediateDirectories: true)
        try? data.write(to: unlocksURL, options: .atomic)
    }
}
