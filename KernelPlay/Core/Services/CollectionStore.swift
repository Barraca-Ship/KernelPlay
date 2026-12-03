import Foundation
import Observation

@MainActor
@Observable
public final class CollectionStore {
    public static let shared = CollectionStore()

    public private(set) var collections: [GameCollection] = []

    private let storeURL: URL

    private init() {
        StorageLayout.ensurePersistentDirectoriesExist()
        self.storeURL = StorageLayout.appDataDirectory.appendingPathComponent("collections.json")
        load()
    }

    public func resolvedGames(for collection: GameCollection, in catalog: [Game]) -> [Game] {
        if let rule = collection.smartRule {
            switch rule {
            case .pending, .completed, .favorites:
                let idSet = Set(collection.gameIDs)
                return catalog.filter { idSet.contains($0.id) }
            case .console(let consoleID):
                return catalog.filter { $0.console == consoleID }
            case .genre(let genreName):
                return catalog.filter { game in
                    game.genres.contains { $0.localizedCaseInsensitiveContains(genreName) }
                }
            }
        }
        let idSet = Set(collection.gameIDs)
        return catalog.filter { idSet.contains($0.id) }
    }

    public func contains(gameID: String, in collectionID: String) -> Bool {
        collections.first(where: { $0.id == collectionID })?.gameIDs.contains(gameID) ?? false
    }

    public func isGameInAnyCollection(_ gameID: String) -> Bool {
        collections.contains { $0.gameIDs.contains(gameID) }
    }

    public func toggle(gameID: String, in collectionID: String) {
        guard let index = collections.firstIndex(where: { $0.id == collectionID }) else { return }
        // Only manual lists (favorites, pending, completed, userCustom) store explicit IDs
        if let rule = collections[index].smartRule {
            switch rule {
            case .console, .genre:
                return
            case .pending, .completed, .favorites:
                break
            }
        }

        if let existingIdx = collections[index].gameIDs.firstIndex(of: gameID) {
            collections[index].gameIDs.remove(at: existingIdx)
        } else {
            collections[index].gameIDs.append(gameID)
        }
        persist()
    }

    public func createCollection(name: String, iconSymbol: String = "rectangle.stack.fill") {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let newCollection = GameCollection(
            name: trimmed,
            kind: .userCustom,
            smartRule: nil,
            gameIDs: [],
            iconSymbol: iconSymbol
        )
        collections.append(newCollection)
        persist()
    }

    public func deleteCollection(id: String) {
        collections.removeAll { $0.id == id && $0.kind == .userCustom }
        persist()
    }

    public func manualEditableCollections() -> [GameCollection] {
        collections.filter { col in
            switch col.smartRule {
            case .console, .genre:
                return false
            case .pending, .completed, .favorites, .none:
                return true
            }
        }
    }

    private func load() {
        if let data = try? Data(contentsOf: storeURL),
           let decoded = try? JSONDecoder().decode([GameCollection].self, from: data),
           !decoded.isEmpty {
            collections = decoded
        } else {
            collections = GameCollection.defaultCollections
            persist()
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(collections) {
            try? data.write(to: storeURL, options: .atomic)
        }
    }
}
