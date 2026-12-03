import SwiftUI

public enum DiscoverJITFilter: String, CaseIterable, Identifiable {
    case all = "Todos"
    case noJITNeeded = "Sin JIT (listos)"
    case jitRequired = "Requieren JIT"

    public var id: String { rawValue }
}

public struct DiscoverView: View {
    @Environment(CatalogService.self) private var catalogService

    @State private var selectedConsoleFilter: ConsoleID? = nil
    @State private var selectedJITFilter: DiscoverJITFilter = .all
    @State private var selectedGenreFilter: String? = nil
    @State private var showOnlyStreamable: Bool = false
    @State private var showFilterSheet: Bool = false
    @State private var showSettingsSheet: Bool = false

    private let gridColumns = [
        GridItem(.flexible(), spacing: KernelTheme.gridSpacing),
        GridItem(.flexible(), spacing: KernelTheme.gridSpacing),
        GridItem(.flexible(), spacing: KernelTheme.gridSpacing)
    ]

    public init() {}

    private var availableGenres: [String] {
        let all = Set(catalogService.games.flatMap(\.genres))
        return all.sorted()
    }

    private var filteredLibraryGames: [Game] {
        catalogService.games.filter { game in
            if let console = selectedConsoleFilter, game.console != console {
                return false
            }
            switch selectedJITFilter {
            case .all:
                break
            case .noJITNeeded:
                if game.requiresJIT { return false }
            case .jitRequired:
                if !game.requiresJIT { return false }
            }
            if let genre = selectedGenreFilter, !game.genres.contains(genre) {
                return false
            }
            if showOnlyStreamable && !game.isStreamableFormat {
                return false
            }
            return true
        }
    }

    private var hasActiveFilters: Bool {
        selectedConsoleFilter != nil
            || selectedJITFilter != .all
            || selectedGenreFilter != nil
            || showOnlyStreamable
    }

    public var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 26) {
                    headerBar
                    heroCarouselSection
                    libraryGridSection
                }
                .padding(.bottom, 32)
            }
            .background(KernelTheme.oledBackground.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: Game.self) { game in
                GameDetailView(game: game, backTitle: "Descubrir")
            }
            .sheet(isPresented: $showFilterSheet) {
                DiscoverFilterSheet(
                    selectedConsole: $selectedConsoleFilter,
                    selectedJITFilter: $selectedJITFilter,
                    selectedGenre: $selectedGenreFilter,
                    showOnlyStreamable: $showOnlyStreamable,
                    availableGenres: availableGenres
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
            .sheet(isPresented: $showSettingsSheet) {
                NavigationStack {
                    SettingsView()
                }
            }
        }
    }

    private var headerBar: some View {
        HStack(alignment: .center) {
            Text("Descubrir")
                .font(.system(size: 34, weight: .bold))
                .foregroundStyle(KernelTheme.primaryText)

            Spacer()

            KernelGlassCircleButton(systemImage: "gearshape.fill", size: 38) {
                showSettingsSheet = true
            }
        }
        .padding(.horizontal, KernelTheme.horizontalPadding)
        .padding(.top, 10)
    }

    private var heroCarouselSection: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 12) {
                ForEach(catalogService.heroGames) { game in
                    NavigationLink(value: game) {
                        HeroBackdropCard(
                            game: game,
                            statusText: game.heroStatusText(
                                lastPlayedRelative: catalogService.lastPlayedRelativeString(for: game.id)
                            )
                        )
                        .containerRelativeFrame(.horizontal) { width, _ in
                            max(260, width - 22)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .scrollTargetLayout()
        }
        .contentMargins(.horizontal, KernelTheme.horizontalPadding, for: .scrollContent)
        .scrollTargetBehavior(.viewAligned)
    }

    private var libraryGridSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center) {
                Text("Tu biblioteca")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(KernelTheme.primaryText)

                Spacer()

                Button {
                    showFilterSheet = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 14, weight: .semibold))
                        if hasActiveFilters {
                            Circle()
                                .fill(Color.white)
                                .frame(width: 5, height: 5)
                        }
                    }
                    .foregroundStyle(Color.white.opacity(0.9))
                    .padding(.horizontal, 12)
                    .frame(height: 32)
                    .kernelGlassSurface(cornerRadius: 16, fillOpacity: 0.25, borderOpacity: 0.12)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, KernelTheme.horizontalPadding)

            if filteredLibraryGames.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "gamecontroller")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(KernelTheme.secondaryText)
                    Text("Ningún juego coincide con los filtros activos.")
                        .font(.system(size: 14))
                        .foregroundStyle(KernelTheme.secondaryText)
                    Button("Restablecer filtros") {
                        selectedConsoleFilter = nil
                        selectedJITFilter = .all
                        selectedGenreFilter = nil
                        showOnlyStreamable = false
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .padding(.top, 4)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 48)
            } else {
                // Pure 3-column poster grid: zero text, zero thick borders, zero overlay badges.
                LazyVGrid(columns: gridColumns, spacing: KernelTheme.gridSpacing) {
                    ForEach(filteredLibraryGames) { game in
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
            }
        }
    }
}

// MARK: - Filter Sheet

private struct DiscoverFilterSheet: View {
    @Environment(\.dismiss) private var dismiss

    @Binding var selectedConsole: ConsoleID?
    @Binding var selectedJITFilter: DiscoverJITFilter
    @Binding var selectedGenre: String?
    @Binding var showOnlyStreamable: Bool
    let availableGenres: [String]

    var body: some View {
        NavigationStack {
            List {
                Section("Consola") {
                    Picker("Sistema", selection: $selectedConsole) {
                        Text("Todas las consolas").tag(ConsoleID?.none)
                        ForEach(ConsoleSpec.ordered) { spec in
                            Text(spec.displayName).tag(ConsoleID?.some(spec.id))
                        }
                    }
                    .pickerStyle(.menu)
                }

                Section("Requisito de JIT") {
                    Picker("Modo JIT", selection: $selectedJITFilter) {
                        ForEach(DiscoverJITFilter.allCases) { option in
                            Text(option.rawValue).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                if !availableGenres.isEmpty {
                    Section("Género") {
                        Picker("Género", selection: $selectedGenre) {
                            Text("Todos").tag(String?.none)
                            ForEach(availableGenres, id: \.self) { genre in
                                Text(genre).tag(String?.some(genre))
                            }
                        }
                        .pickerStyle(.menu)
                    }
                }

                Section("Streaming") {
                    Toggle("Ocultar formatos bloqueados (.nsz/.zip)", isOn: $showOnlyStreamable)
                }

                Section {
                    Button("Limpiar todos los filtros", role: .destructive) {
                        selectedConsole = nil
                        selectedJITFilter = .all
                        selectedGenre = nil
                        showOnlyStreamable = false
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color(red: 0.07, green: 0.07, blue: 0.08))
            .navigationTitle("Filtros")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Listo") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
