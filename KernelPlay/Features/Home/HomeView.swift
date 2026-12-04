import SwiftUI

/// "Inicio": the player's own library first. What you were playing, stories left to finish,
/// what you added recently and what you never started. No editorial or demo content.
public struct HomeView: View {
    @Environment(CatalogService.self) private var catalogService
    @Environment(PlayHistoryStore.self) private var history

    @State private var showSettingsSheet = false
    @State private var showAddGamesSheet = false
    @State private var showProfileSheet = false

    public init() {}

    private var games: [Game] { catalogService.games }
    private var recent: [Game] { history.recentlyPlayed(in: games) }

    public var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 28) {
                    headerBar

                    if games.isEmpty {
                        emptyLibrary
                    } else {
                        if let lastGame = recent.first {
                            continueCard(for: lastGame)
                        } else {
                            firstRunCard
                        }

                        summaryStrip

                        let keepPlaying = Array(recent.dropFirst().prefix(15))
                        if !keepPlaying.isEmpty {
                            ShelfRow(
                                title: "Seguir jugando",
                                seeAll: LibraryScope(title: "Jugados recientemente", preset: .recentlyPlayed),
                                games: keepPlaying
                            ) { game in
                                GamePosterTile(
                                    game: game,
                                    caption: .titleAndDetail(history.lastPlayedRelativeString(for: game.id) ?? ""),
                                    showsConsole: true,
                                    progress: game.estimatedProgress(history: history)
                                )
                            }
                        }

                        let story = Array(history.unfinishedStoryGames(in: games).prefix(15))
                        if !story.isEmpty {
                            ShelfRow(
                                title: "Historias por terminar",
                                subtitle: "Juegos con historia que empezaste y no has acabado",
                                seeAll: LibraryScope(title: "Historias por terminar", preset: .storyUnfinished),
                                games: story
                            ) { game in
                                GamePosterTile(
                                    game: game,
                                    caption: .titleAndDetail(progressText(for: game)),
                                    showsConsole: true,
                                    progress: game.estimatedProgress(history: history)
                                )
                            }
                        }

                        consolesStrip

                        let added = Array(history.recentlyAdded(in: games).prefix(15))
                        ShelfRow(
                            title: "Añadidos recientemente",
                            seeAll: LibraryScope(title: "Añadidos recientemente", preset: .recentlyAdded),
                            games: added
                        ) { game in
                            GamePosterTile(game: game, showsConsole: true)
                        }

                        let backlog = history.games(games, withStatus: .backlog)
                        if !backlog.isEmpty {
                            ShelfRow(
                                title: "Pendientes",
                                seeAll: LibraryScope(title: "Pendientes", preset: .status(.backlog)),
                                games: Array(backlog.prefix(15))
                            ) { game in
                                GamePosterTile(game: game, showsConsole: true)
                            }
                        }

                        let unplayed = LibraryQuery.games(
                            for: LibraryScope(title: "", preset: .unplayed), catalog: catalogService, history: history
                        )
                        if !unplayed.isEmpty {
                            ShelfRow(
                                title: "Sin empezar",
                                subtitle: "\(unplayed.count) juegos esperando su primera partida",
                                seeAll: LibraryScope(title: "Sin empezar", preset: .unplayed),
                                games: Array(unplayed.shuffledStable().prefix(15))
                            ) { game in
                                GamePosterTile(game: game, showsConsole: true)
                            }
                        }

                        let beaten = history.recentlyPlayed(in: games).filter { history.status(for: $0).countsAsBeaten }
                        if !beaten.isEmpty {
                            ShelfRow(
                                title: "Terminados",
                                seeAll: LibraryScope(title: "Terminados", preset: .status(.finished)),
                                games: Array(beaten.prefix(15))
                            ) { game in
                                GamePosterTile(
                                    game: game,
                                    caption: .titleAndDetail(history.status(for: game).label),
                                    showsConsole: true
                                )
                            }
                        }

                        allLibraryLink
                    }
                }
                .padding(.bottom, 32)
            }
            .background(KernelTheme.oledBackground.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .kernelBrowseDestinations(backTitle: "Inicio")
            .sheet(isPresented: $showSettingsSheet) {
                NavigationStack {
                    SettingsView()
                }
            }
            .sheet(isPresented: $showAddGamesSheet) {
                NavigationStack {
                    AddGamesView(showsCloseButton: true)
                }
            }
            .fullScreenCover(isPresented: $showProfileSheet) {
                NavigationStack {
                    ProfileView(showsCloseButton: true)
                }
            }
        }
    }

    // MARK: - Sections

    private var headerBar: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Text(greeting)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(KernelTheme.secondaryText)
                Text("Inicio")
                    .font(.system(size: 34, weight: .bold))
                    .foregroundStyle(KernelTheme.primaryText)
            }

            Spacer()

            KernelGlassCircleButton(systemImage: "plus", size: 38) {
                showAddGamesSheet = true
            }

            Button {
                showProfileSheet = true
            } label: {
                ProfileAvatarView(size: 38)
                    .overlay(Circle().stroke(KernelTheme.glassBorder, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Mi perfil")

            KernelGlassCircleButton(systemImage: "gearshape.fill", size: 38) {
                showSettingsSheet = true
            }
        }
        .padding(.horizontal, KernelTheme.horizontalPadding)
        .padding(.top, 10)
    }

    private var greeting: String {
        let hour = Calendar.current.component(.hour, from: .now)
        switch hour {
        case 6..<14: return "Buenos días"
        case 14..<21: return "Buenas tardes"
        default: return "Buenas noches"
        }
    }

    private func continueCard(for game: Game) -> some View {
        let played = PlayHistoryStore.formattedPlaytime(history.totalSeconds(for: game.id))
        let when = history.lastPlayedRelativeString(for: game.id) ?? ""
        return VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "Continuar")
            NavigationLink(value: PlayRoute(game: game)) {
                HeroBackdropCard(game: game, statusText: "\(played) jugado · \(when)")
                    .overlay(alignment: .topTrailing) {
                        Label("Jugar", systemImage: "play.fill")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(Color.white))
                            .padding(12)
                    }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, KernelTheme.horizontalPadding)

            if let progress = game.estimatedProgress(history: history) {
                HStack(spacing: 8) {
                    ProgressView(value: progress)
                        .tint(Color(hex: game.consoleSpec.accentHex))
                    Text("≈\(Int(progress * 100))% de la historia")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(KernelTheme.secondaryText)
                }
                .padding(.horizontal, KernelTheme.horizontalPadding)
            }
        }
    }

    private var firstRunCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Tu primera partida", systemImage: "gamecontroller.fill")
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(KernelTheme.primaryText)
            Text("Elige un juego de tu biblioteca. Aquí aparecerá lo último que jugaste, tu tiempo de juego y lo que te queda por terminar.")
                .font(.system(size: 13))
                .foregroundStyle(KernelTheme.secondaryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .kernelGlassSurface(cornerRadius: 16, fillOpacity: 0.20, borderOpacity: 0.08)
        .padding(.horizontal, KernelTheme.horizontalPadding)
    }

    private var summaryStrip: some View {
        let playedCount = games.filter { history.record(for: $0.id)?.hasBeenPlayed ?? false }.count
        return HStack(spacing: 10) {
            StatChip(
                value: PlayHistoryStore.shortPlaytime(history.totalSecondsAllGames),
                label: "Jugado",
                symbolName: "clock.fill",
                tint: Color(hex: "#60A5FA")
            )
            StatChip(
                value: "\(playedCount)/\(games.count)",
                label: "Juegos probados",
                symbolName: "square.stack.fill",
                tint: Color(hex: "#A3E635")
            )
            StatChip(
                value: "\(history.currentStreakDays) d",
                label: "Racha",
                symbolName: "flame.fill",
                tint: Color(hex: "#F59E0B")
            )
        }
        .padding(.horizontal, KernelTheme.horizontalPadding)
    }

    private var consolesStrip: some View {
        let consoles = ConsoleSpec.ordered.filter { !catalogService.games(for: $0.id).isEmpty }
        return VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "Tus consolas")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(consoles) { spec in
                        NavigationLink(value: spec.id) {
                            HStack(spacing: 8) {
                                Image(systemName: spec.symbolName)
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(Color(hex: spec.accentHex))
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(spec.shortName)
                                        .font(.system(size: 14, weight: .bold))
                                        .foregroundStyle(KernelTheme.primaryText)
                                    Text("\(catalogService.games(for: spec.id).count) juegos")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(KernelTheme.secondaryText)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .kernelGlassSurface(cornerRadius: 14, fillOpacity: 0.22, borderOpacity: 0.10)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .contentMargins(.horizontal, KernelTheme.horizontalPadding, for: .scrollContent)
        }
    }

    private var allLibraryLink: some View {
        NavigationLink(value: LibraryScope(title: "Biblioteca", preset: .all)) {
            HStack(spacing: 12) {
                Image(systemName: "square.grid.3x3.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(KernelTheme.primaryText)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Toda la biblioteca")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(KernelTheme.primaryText)
                    Text("\(games.count) juegos · ordena y filtra por consola, género o estado")
                        .font(.system(size: 12))
                        .foregroundStyle(KernelTheme.secondaryText)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .foregroundStyle(KernelTheme.secondaryText)
            }
            .padding(16)
            .kernelGlassSurface(cornerRadius: 16, fillOpacity: 0.22, borderOpacity: 0.10)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, KernelTheme.horizontalPadding)
    }

    private var emptyLibrary: some View {
        VStack(spacing: 14) {
            Image(systemName: "externaldrive.badge.plus")
                .font(.system(size: 44, weight: .semibold))
                .foregroundStyle(KernelTheme.secondaryText)
            Text("Tu biblioteca está vacía")
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(KernelTheme.primaryText)
            Text("Añade juegos desde Archivos, tu ordenador por Wi-Fi, Google Drive, Dropbox, un NAS o Telegram.")
                .font(.system(size: 14))
                .foregroundStyle(KernelTheme.secondaryText)
                .multilineTextAlignment(.center)
            KernelPrimaryPillButton(title: "Añadir juegos", systemImage: "plus") {
                showAddGamesSheet = true
            }
            .frame(maxWidth: 260)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
        .padding(.horizontal, 32)
    }

    private func progressText(for game: Game) -> String {
        let played = PlayHistoryStore.shortPlaytime(history.totalSeconds(for: game.id))
        if let progress = game.estimatedProgress(history: history) {
            return "≈\(Int(progress * 100))% · \(played)"
        }
        return played
    }
}
