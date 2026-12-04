import SwiftUI
import UIKit

public enum KernelTab: Hashable {
    case home
    case consoles
    case achievements
    case collections
    case search
}

@MainActor
public struct MainTabView: View {
    @State private var selectedTab: KernelTab = .home
    @Environment(CatalogService.self) private var catalogService
    @Environment(PlayHistoryStore.self) private var history
    @Environment(MilestoneEngine.self) private var milestones
    @State private var quickLaunch = QuickLaunchCenter.shared
    @State private var quickLaunchGame: Game?

    private func resolveQuickLaunch() {
        guard quickLaunch.pending != nil else { return }
        var games = catalogService.games
        if games.isEmpty { games = LocalLibrary.shared.games }
        if let game = quickLaunch.resolve(in: games, history: history) {
            quickLaunchGame = nil
            DispatchQueue.main.async { quickLaunchGame = game }
        }
    }

    public init() {
        let appearance = UITabBarAppearance()
        appearance.configureWithDefaultBackground()
        appearance.backgroundEffect = UIBlurEffect(style: .systemChromeMaterialDark)
        appearance.backgroundColor = UIColor.black.withAlphaComponent(0.68)
        appearance.shadowColor = UIColor.white.withAlphaComponent(0.08)

        let itemAppearance = UITabBarItemAppearance()
        itemAppearance.normal.iconColor = UIColor.systemGray
        itemAppearance.normal.titleTextAttributes = [
            .foregroundColor: UIColor.systemGray,
            .font: UIFont.systemFont(ofSize: 10, weight: .medium)
        ]
        itemAppearance.selected.iconColor = UIColor.white
        itemAppearance.selected.titleTextAttributes = [
            .foregroundColor: UIColor.white,
            .font: UIFont.systemFont(ofSize: 10, weight: .semibold)
        ]

        appearance.stackedLayoutAppearance = itemAppearance
        appearance.inlineLayoutAppearance = itemAppearance
        appearance.compactInlineLayoutAppearance = itemAppearance

        UITabBar.appearance().standardAppearance = appearance
        UITabBar.appearance().scrollEdgeAppearance = appearance
    }

    public var body: some View {
        TabView(selection: $selectedTab) {
            HomeView()
                .tabItem {
                    Label("Inicio", systemImage: "house.fill")
                }
                .tag(KernelTab.home)

            ConsolesView()
                .tabItem {
                    Label("Consolas", systemImage: "gamecontroller.fill")
                }
                .tag(KernelTab.consoles)

            AchievementsView()
                .tabItem {
                    Label("Logros", systemImage: "trophy.fill")
                }
                .tag(KernelTab.achievements)

            CollectionsView()
                .tabItem {
                    Label("Colecciones", systemImage: "rectangle.stack.fill")
                }
                .tag(KernelTab.collections)

            SearchView()
                .tabItem {
                    Label("Buscar", systemImage: "magnifyingglass")
                }
                .tag(KernelTab.search)
        }
        .overlay {
            AchievementToastOverlay()
        }
        .task(id: catalogService.games.count) {
            history.noteCatalog(catalogService.games)
            milestones.evaluate(history: history)
            quickLaunch.publish(games: catalogService.games, history: history)
            resolveQuickLaunch()
        }
        // Siri/Shortcuts, Spotlight and Home Screen quick actions.
        .onChange(of: quickLaunch.pending) { _, _ in resolveQuickLaunch() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            quickLaunch.updateQuickActions(games: catalogService.games, history: history)
        }
        .fullScreenCover(item: $quickLaunchGame) { game in
            NavigationStack {
                GameDetailView(game: game, backTitle: "Inicio", autoStart: true)
                    .kernelBrowseDestinations(backTitle: game.title)
            }
        }
        .tint(.white)
        .preferredColorScheme(.dark)
    }
}
