import SwiftUI
import UIKit

public enum KernelTab: Hashable {
    case discover
    case consoles
    case search
    case collections
}

@MainActor
public struct MainTabView: View {
    @State private var selectedTab: KernelTab = .discover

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
            DiscoverView()
                .tabItem {
                    Label("Descubrir", systemImage: "sparkles")
                }
                .tag(KernelTab.discover)

            ConsolesView()
                .tabItem {
                    Label("Consolas", systemImage: "gamecontroller.fill")
                }
                .tag(KernelTab.consoles)

            SearchView()
                .tabItem {
                    Label("Buscar", systemImage: "magnifyingglass")
                }
                .tag(KernelTab.search)

            CollectionsView()
                .tabItem {
                    Label("Colecciones", systemImage: "rectangle.stack.fill")
                }
                .tag(KernelTab.collections)
        }
        .tint(.white)
        .preferredColorScheme(.dark)
    }
}
