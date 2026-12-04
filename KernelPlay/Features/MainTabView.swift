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
        }
        .tint(.white)
        .preferredColorScheme(.dark)
    }
}
