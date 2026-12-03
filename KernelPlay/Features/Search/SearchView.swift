import SwiftUI

public struct SearchView: View {
    @Environment(CatalogService.self) private var catalogService

    @State private var query: String = ""
    @State private var selectedConsole: ConsoleID? = nil
    @State private var showSettingsSheet = false

    private let gridColumns = [
        GridItem(.flexible(), spacing: KernelTheme.gridSpacing),
        GridItem(.flexible(), spacing: KernelTheme.gridSpacing),
        GridItem(.flexible(), spacing: KernelTheme.gridSpacing)
    ]

    public init() {}

    private var matchingGames: [Game] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return catalogService.games.filter { game in
            if let selectedConsole, game.console != selectedConsole {
                return false
            }
            guard !trimmed.isEmpty else { return true }
            return game.title.localizedCaseInsensitiveContains(trimmed)
                || game.consoleSpec.displayName.localizedCaseInsensitiveContains(trimmed)
                || game.consoleSpec.shortName.localizedCaseInsensitiveContains(trimmed)
                || (game.developer?.localizedCaseInsensitiveContains(trimmed) ?? false)
                || game.genres.contains(where: { $0.localizedCaseInsensitiveContains(trimmed) })
                || game.format.localizedCaseInsensitiveContains(trimmed)
        }
    }

    public var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(alignment: .center) {
                        Text("Buscar")
                            .font(.system(size: 34, weight: .bold))
                            .foregroundStyle(KernelTheme.primaryText)

                        Spacer()

                        KernelGlassCircleButton(systemImage: "gearshape.fill", size: 38) {
                            showSettingsSheet = true
                        }
                    }
                    .padding(.horizontal, KernelTheme.horizontalPadding)
                    .padding(.top, 10)

                    searchField
                    consoleFilterChips

                    if matchingGames.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 28, weight: .light))
                                .foregroundStyle(KernelTheme.secondaryText)
                            Text("Sin resultados en el manifiesto JSON local.")
                                .font(.system(size: 14))
                                .foregroundStyle(KernelTheme.secondaryText)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 64)
                    } else if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        // Clean poster grid when browsing without active query
                        LazyVGrid(columns: gridColumns, spacing: KernelTheme.gridSpacing) {
                            ForEach(matchingGames) { game in
                                NavigationLink(value: game) {
                                    KernelArtworkImage(
                                        url: game.coverUrl,
                                        cornerRadius: KernelTheme.gridPosterCornerRadius,
                                        contentMode: .fill
                                    )
                                    .aspectRatio(2.0 / 3.0, contentMode: .fit)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, KernelTheme.horizontalPadding)
                    } else {
                        // Fast search result rows without touching remote ROMs
                        LazyVStack(spacing: 10) {
                            ForEach(matchingGames) { game in
                                NavigationLink(value: game) {
                                    searchResultRow(game)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, KernelTheme.horizontalPadding)
                    }
                }
                .padding(.bottom, 32)
            }
            .background(KernelTheme.oledBackground.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: Game.self) { game in
                GameDetailView(game: game, backTitle: "Buscar")
            }
            .sheet(isPresented: $showSettingsSheet) {
                NavigationStack {
                    SettingsView()
                }
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(KernelTheme.secondaryText)

            TextField("Título, saga, consola o formato…", text: $query)
                .font(.system(size: 16))
                .foregroundStyle(Color.white)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)

            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(KernelTheme.secondaryText)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
        .kernelGlassSurface(cornerRadius: 14, fillOpacity: 0.25, borderOpacity: 0.12)
        .padding(.horizontal, KernelTheme.horizontalPadding)
    }

    private var consoleFilterChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                filterChip(title: "Todas", isSelected: selectedConsole == nil) {
                    selectedConsole = nil
                }
                ForEach(ConsoleSpec.ordered) { spec in
                    filterChip(title: spec.shortName, isSelected: selectedConsole == spec.id) {
                        selectedConsole = (selectedConsole == spec.id) ? nil : spec.id
                    }
                }
            }
            .padding(.horizontal, KernelTheme.horizontalPadding)
        }
    }

    private func filterChip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isSelected ? Color.black : Color.white.opacity(0.85))
                .padding(.horizontal, 13)
                .frame(height: 30)
                .background(
                    Capsule(style: .continuous)
                        .fill(isSelected ? Color.white : Color.white.opacity(0.08))
                )
        }
        .buttonStyle(.plain)
    }

    private func searchResultRow(_ game: Game) -> some View {
        HStack(spacing: 12) {
            KernelArtworkImage(url: game.coverUrl, cornerRadius: 8, contentMode: .fill)
                .frame(width: 48, height: 72)

            VStack(alignment: .leading, spacing: 4) {
                Text(game.title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(KernelTheme.primaryText)
                    .lineLimit(1)

                Text("\(game.consoleSpec.displayName) · .\(game.format.lowercased()) · \(game.formattedCloudSize)")
                    .font(.system(size: 13))
                    .foregroundStyle(KernelTheme.secondaryText)
                    .lineLimit(1)
            }

            Spacer()

            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(KernelTheme.secondaryText)
        }
        .padding(10)
        .kernelGlassSurface(cornerRadius: 14, fillOpacity: 0.22, borderOpacity: 0.08)
    }
}
