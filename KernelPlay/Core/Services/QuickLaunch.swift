import AppIntents
import CoreSpotlight
import Foundation
import UIKit
import UniformTypeIdentifiers

/// Routes "play this game" requests from Siri/Shortcuts, Spotlight, Home Screen quick
/// actions and Handoff to the UI. `MainTabView` resolves them once the library is loaded.
@MainActor
@Observable
final class QuickLaunchCenter {
    static let shared = QuickLaunchCenter()

    enum Request: Equatable {
        case game(String)
        case continueLast
    }

    static let playActivityType = "com.kernelplay.play-game"
    static let continueShortcutType = "com.kernelplay.continue"
    static let gameShortcutType = "com.kernelplay.game"

    var pending: Request?

    private init() {}

    func request(_ request: Request) {
        pending = request
    }

    func handle(shortcut item: UIApplicationShortcutItem) {
        switch item.type {
        case Self.continueShortcutType:
            request(.continueLast)
        case Self.gameShortcutType:
            if let id = item.userInfo?["gameID"] as? String { request(.game(id)) }
        default:
            break
        }
    }

    func handle(activity: NSUserActivity) {
        if activity.activityType == CSSearchableItemActionType,
           let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String {
            request(.game(id))
        } else if activity.activityType == Self.playActivityType,
                  let id = activity.userInfo?["gameID"] as? String {
            request(.game(id))
        }
    }

    /// Takes the pending request if it can be resolved against `games`.
    func resolve(in games: [Game], history: PlayHistoryStore) -> Game? {
        guard let pending, !games.isEmpty else { return nil }
        let game: Game?
        switch pending {
        case .game(let id):
            game = games.first { $0.id == id }
        case .continueLast:
            game = history.recentlyPlayed(in: games).first
        }
        self.pending = nil
        return game
    }

    // MARK: - Library publishing (Spotlight, quick actions, Siri entity cache)

    /// Called whenever the library changes: refreshes Spotlight, quick actions and the intent cache.
    func publish(games: [Game], history: PlayHistoryStore) {
        GameIndexCache.save(games)
        SpotlightIndexer.index(games)
        updateQuickActions(games: games, history: history)
    }

    func updateQuickActions(games: [Game], history: PlayHistoryStore) {
        let recent = history.recentlyPlayed(in: games).prefix(3)
        var items: [UIApplicationShortcutItem] = []
        if !recent.isEmpty {
            items.append(UIApplicationShortcutItem(
                type: Self.continueShortcutType,
                localizedTitle: "Continuar partida",
                localizedSubtitle: recent.first?.title,
                icon: UIApplicationShortcutIcon(systemImageName: "play.fill"),
                userInfo: nil
            ))
        }
        for game in recent {
            items.append(UIApplicationShortcutItem(
                type: Self.gameShortcutType,
                localizedTitle: game.title,
                localizedSubtitle: game.console.spec.displayName,
                icon: UIApplicationShortcutIcon(systemImageName: game.console.spec.symbolName),
                userInfo: ["gameID": game.id as NSString]
            ))
        }
        UIApplication.shared.shortcutItems = items
    }
}

/// Small on-disk list of games so Siri/Shortcuts can offer them before the library loads.
enum GameIndexCache {
    struct Entry: Codable, Sendable {
        let id: String
        let title: String
        let console: String
    }

    private static var fileURL: URL {
        StorageLayout.appDataDirectory.appendingPathComponent("game_index.json")
    }

    static func save(_ games: [Game]) {
        let entries = games.map { Entry(id: $0.id, title: $0.title, console: $0.console.spec.displayName) }
        if let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    static func load() -> [Entry] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }
}

enum SpotlightIndexer {
    static let domain = "com.kernelplay.games"

    static func index(_ games: [Game]) {
        let items = games.map { game -> CSSearchableItem in
            let attributes = CSSearchableItemAttributeSet(contentType: .content)
            attributes.title = game.title
            attributes.contentDescription = "Jugar en KernelPlay · \(game.console.spec.displayName)"
            attributes.keywords = [game.console.spec.displayName, "juego", "game", "KernelPlay"]
            return CSSearchableItem(uniqueIdentifier: game.id, domainIdentifier: domain, attributeSet: attributes)
        }
        let index = CSSearchableIndex.default()
        index.deleteSearchableItems(withDomainIdentifiers: [domain]) { _ in
            guard !items.isEmpty else { return }
            index.indexSearchableItems(items) { _ in }
        }
    }
}

// MARK: - Siri & Shortcuts

struct GameEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Juego"
    static var defaultQuery = GameEntityQuery()

    let id: String
    let title: String
    let console: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: "\(console)")
    }

    init(_ entry: GameIndexCache.Entry) {
        id = entry.id
        title = entry.title
        console = entry.console
    }
}

struct GameEntityQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [GameEntity] {
        let wanted = Set(identifiers)
        return GameIndexCache.load().filter { wanted.contains($0.id) }.map(GameEntity.init)
    }

    func entities(matching string: String) async throws -> [GameEntity] {
        GameIndexCache.load()
            .filter { $0.title.localizedCaseInsensitiveContains(string) }
            .map(GameEntity.init)
    }

    func suggestedEntities() async throws -> [GameEntity] {
        GameIndexCache.load().prefix(50).map(GameEntity.init)
    }
}

struct PlayGameIntent: AppIntent {
    static var title: LocalizedStringResource = "Jugar a un juego"
    static var description = IntentDescription("Abre KernelPlay y empieza el juego elegido.")
    static var openAppWhenRun = true

    @Parameter(title: "Juego")
    var game: GameEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        QuickLaunchCenter.shared.request(.game(game.id))
        return .result()
    }
}

struct ContinueLastGameIntent: AppIntent {
    static var title: LocalizedStringResource = "Continuar última partida"
    static var description = IntentDescription("Abre KernelPlay en el último juego que jugaste.")
    static var openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        QuickLaunchCenter.shared.request(.continueLast)
        return .result()
    }
}

struct KernelPlayShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ContinueLastGameIntent(),
            phrases: [
                "Continuar partida en \(.applicationName)",
                "Seguir jugando en \(.applicationName)"
            ],
            shortTitle: "Continuar partida",
            systemImageName: "play.fill"
        )
        AppShortcut(
            intent: PlayGameIntent(),
            phrases: [
                "Jugar a un juego en \(.applicationName)"
            ],
            shortTitle: "Jugar a un juego",
            systemImageName: "gamecontroller.fill"
        )
    }
}

// MARK: - Home Screen quick actions (need a scene delegate)

final class KernelPlayAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        // The TV (external display) scene keeps its Info.plist configuration.
        guard connectingSceneSession.role == .windowApplication else {
            return connectingSceneSession.configuration
        }
        if let item = options.shortcutItem {
            QuickLaunchCenter.shared.handle(shortcut: item)
        }
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = KernelPlaySceneDelegate.self
        return configuration
    }
}

final class KernelPlaySceneDelegate: NSObject, UIWindowSceneDelegate {
    func windowScene(
        _ windowScene: UIWindowScene,
        performActionFor shortcutItem: UIApplicationShortcutItem,
        completionHandler: @escaping (Bool) -> Void
    ) {
        QuickLaunchCenter.shared.handle(shortcut: shortcutItem)
        completionHandler(true)
    }
}
