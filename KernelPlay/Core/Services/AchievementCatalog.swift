import Foundation
import Observation

/// Community catalog of achievement packs: a static `index.json` plus `.kplogros` files hosted
/// on GitHub (no server, no account). Anyone can propose a pack with a pull request.
@MainActor
@Observable
public final class AchievementCatalog {
    public static let shared = AchievementCatalog()

    /// Raw GitHub folder holding `index.json` and the pack files it lists.
    public static let baseURL = URL(string: "https://raw.githubusercontent.com/Barraca-Ship/KernelPlay/main/community/achievements/")!

    public struct Entry: Codable, Identifiable, Hashable, Sendable {
        public var id: String
        public var console: ConsoleID
        public var title: String
        public var author: String
        public var achievements: Int
        public var points: Int
        public var version: Int
        public var license: String?
        public var notes: String?
        /// Path relative to `baseURL`.
        public var file: String
    }

    private struct Index: Codable {
        var format: Int
        var packs: [Entry]
    }

    public private(set) var entries: [Entry] = []
    public private(set) var isLoading = false
    public private(set) var errorMessage: String?
    public private(set) var downloading: Set<String> = []

    private init() {}

    public func refresh() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let url = Self.baseURL.appendingPathComponent("index.json")
            let (data, response) = try await URLSession.shared.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let index = try JSONDecoder().decode(Index.self, from: data)
            entries = index.packs
                .filter { $0.console.rcheevosConsoleID != nil }
                .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
            errorMessage = nil
        } catch {
            errorMessage = "No se pudo cargar el catálogo. Comprueba la conexión e inténtalo otra vez."
        }
    }

    /// Installed version of `entry`, nil when not installed.
    public func installedVersion(of entry: Entry) -> Int? {
        AchievementPackStore.shared.allPacks.first { $0.id == entry.id }?.version
    }

    public func install(_ entry: Entry) async throws {
        downloading.insert(entry.id)
        defer { downloading.remove(entry.id) }
        guard let url = URL(string: entry.file, relativeTo: Self.baseURL) else { throw URLError(.badURL) }
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        try AchievementPackStore.shared.importPack(data: data)
        LocalAchievementsRuntime.shared.reloadPacks()
    }
}
