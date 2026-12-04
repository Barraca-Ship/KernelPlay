import SwiftUI

/// One console's own home: its stats, most played, recent, unfinished stories,
/// genre shelves, console milestones and the full game grid.
public struct ConsoleHubView: View {
    @Environment(CatalogService.self) private var catalogService
    @Environment(SystemFilesManager.self) private var systemFilesManager
    @Environment(JITDetector.self) private var jitDetector
    @Environment(PlayHistoryStore.self) private var history
    @Environment(MilestoneEngine.self) private var milestones

    let console: ConsoleID

    @State private var showSystemFiles = false

    public init(console: ConsoleID) {
        self.console = console
    }

    private var spec: ConsoleSpec { console.spec }
    private var accent: Color { Color(hex: spec.accentHex) }
    private var games: [Game] { catalogService.games(for: console) }

    public var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: 26) {
                header
                statsRow

                if games.isEmpty {
                    emptyState
                } else {
                    let mostPlayed = history.mostPlayed(in: games)
                    if !mostPlayed.isEmpty {
                        ShelfRow(
                            title: "Lo más jugado",
                            seeAll: LibraryScope(title: "Más jugados de \(spec.shortName)", console: console, preset: .mostPlayed),
                            games: Array(mostPlayed.prefix(12)),
                            tileWidth: 124
                        ) { game in
                            GamePosterTile(
                                game: game,
                                caption: .titleAndDetail(PlayHistoryStore.formattedPlaytime(history.totalSeconds(for: game.id)))
                            )
                        }
                    }

                    let recent = history.recentlyPlayed(in: games)
                    if !recent.isEmpty {
                        ShelfRow(
                            title: "Jugados recientemente",
                            seeAll: LibraryScope(title: "Recientes de \(spec.shortName)", console: console, preset: .recentlyPlayed),
                            games: Array(recent.prefix(12))
                        ) { game in
                            GamePosterTile(
                                game: game,
                                caption: .titleAndDetail(history.lastPlayedRelativeString(for: game.id) ?? ""),
                                progress: game.estimatedProgress(history: history)
                            )
                        }
                    }

                    let story = history.unfinishedStoryGames(in: games)
                    if !story.isEmpty {
                        ShelfRow(
                            title: "Historias por terminar",
                            seeAll: LibraryScope(title: "Por terminar en \(spec.shortName)", console: console, preset: .storyUnfinished),
                            games: Array(story.prefix(12))
                        ) { game in
                            GamePosterTile(game: game, progress: game.estimatedProgress(history: history))
                        }
                    }

                    ShelfRow(
                        title: "Añadidos recientemente",
                        seeAll: LibraryScope(title: "Añadidos a \(spec.shortName)", console: console, preset: .recentlyAdded),
                        games: Array(history.recentlyAdded(in: games).prefix(12))
                    ) { game in
                        GamePosterTile(game: game)
                    }

                    ForEach(LibraryQuery.topGenres(in: games, limit: 3), id: \.self) { genre in
                        let genreGames = games.filter { $0.genres.contains(genre) }
                        if genreGames.count >= 3 {
                            ShelfRow(
                                title: genre,
                                seeAll: LibraryScope(title: "\(genre) · \(spec.shortName)", console: console, preset: .genre(genre)),
                                games: Array(genreGames.prefix(12))
                            ) { game in
                                GamePosterTile(game: game)
                            }
                        }
                    }

                    milestoneSection
                    allGamesLink
                }
            }
            .padding(.bottom, 32)
        }
        .background(KernelTheme.oledBackground.ignoresSafeArea())
        .navigationTitle(spec.shortName)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showSystemFiles) {
            NavigationStack {
                SystemFilesView(filterConsole: console)
            }
        }
    }

    // MARK: - Sections

    private var header: some View {
        let readiness = systemFilesManager.readiness(
            for: console,
            jitEnabled: jitDetector.isJITEnabled,
            deviceMemory: jitDetector.memoryProfile
        )
        let lastPlayed = history.recentlyPlayed(in: games).first

        return ZStack(alignment: .bottomLeading) {
            if let lastPlayed {
                Color.clear
                    .frame(maxWidth: .infinity)
                    .frame(height: 220)
                    .overlay {
                        KernelArtworkImage(url: lastPlayed.effectiveBackdropURL, cornerRadius: 0, contentMode: .fill)
                    }
                    .clipped()
                    .overlay(
                        LinearGradient(colors: [.clear, .black.opacity(0.55), .black], startPoint: .top, endPoint: .bottom)
                    )
            } else {
                LinearGradient(colors: [accent.opacity(0.45), .black], startPoint: .top, endPoint: .bottom)
                    .frame(maxWidth: .infinity)
                    .frame(height: 220)
            }

            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: spec.symbolName)
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(accent)
                Text(spec.displayName)
                    .font(.system(size: 30, weight: .bold))
                    .foregroundStyle(KernelTheme.primaryText)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                HStack(spacing: 8) {
                    Text("\(spec.tier.label) · \(spec.targetCoreName)")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(KernelTheme.softBodyText)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if case .missingSystemFiles = readiness {
                        Button {
                            showSystemFiles = true
                        } label: {
                            KernelReadinessChip(state: readiness)
                        }
                        .buttonStyle(.plain)
                    } else {
                        KernelReadinessChip(state: readiness)
                    }
                }
                if let lastPlayed {
                    NavigationLink(value: PlayRoute(game: lastPlayed)) {
                        Label("Continuar \(lastPlayed.title)", systemImage: "play.fill")
                            .font(.system(size: 14, weight: .bold))
                            .lineLimit(1)
                            .foregroundStyle(.black)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(Capsule().fill(Color.white))
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 4)
                }
            }
            .padding(.horizontal, KernelTheme.horizontalPadding)
            .padding(.bottom, 14)
        }
    }

    private var statsRow: some View {
        let played = games.filter { history.record(for: $0.id)?.hasBeenPlayed ?? false }.count
        let beaten = games.filter { history.status(for: $0).countsAsBeaten }.count
        return HStack(spacing: 10) {
            StatChip(value: "\(games.count)", label: "Juegos", symbolName: "square.stack.fill", tint: accent)
            StatChip(value: PlayHistoryStore.shortPlaytime(history.totalSeconds(for: console)), label: "Jugado",
                     symbolName: "clock.fill", tint: accent)
            StatChip(value: "\(played)", label: "Probados", symbolName: "play.circle.fill", tint: accent)
            StatChip(value: "\(beaten)", label: "Terminados", symbolName: "flag.checkered", tint: accent)
        }
        .padding(.horizontal, KernelTheme.horizontalPadding)
    }

    private var milestoneSection: some View {
        let list = milestones.consoleMilestones[console] ?? []
        let context = milestones.context(history: history)
        return VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "Hitos de \(spec.shortName)")
            VStack(spacing: 8) {
                ForEach(list) { milestone in
                    MilestoneRow(
                        milestone: milestone,
                        unlockedAt: milestones.unlocked[milestone.id],
                        progress: milestone.progress(in: context)
                    )
                }
            }
            .padding(.horizontal, KernelTheme.horizontalPadding)
        }
    }

    private var allGamesLink: some View {
        NavigationLink(value: LibraryScope(title: spec.displayName, console: console, preset: .all)) {
            HStack {
                Image(systemName: "square.grid.3x3.fill")
                    .foregroundStyle(accent)
                Text("Todos los juegos de \(spec.shortName)")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(KernelTheme.primaryText)
                Spacer()
                Text("\(games.count)")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(KernelTheme.secondaryText)
                Image(systemName: "chevron.right")
                    .foregroundStyle(KernelTheme.secondaryText)
            }
            .padding(16)
            .kernelGlassSurface(cornerRadius: 16, fillOpacity: 0.22, borderOpacity: 0.10)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, KernelTheme.horizontalPadding)
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Aún no hay juegos de \(spec.shortName)")
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(KernelTheme.primaryText)
            Text("Formatos compatibles: \(spec.supportedFormats.map { ".\($0)" }.joined(separator: ", ")). Súbelos a tu fuente y sincroniza desde Ajustes.")
                .font(.system(size: 13))
                .foregroundStyle(KernelTheme.secondaryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .kernelGlassSurface(cornerRadius: 16, fillOpacity: 0.20, borderOpacity: 0.08)
        .padding(.horizontal, KernelTheme.horizontalPadding)
    }
}

/// Row used for milestones everywhere (console hub, game detail, Logros tab).
public struct MilestoneRow: View {
    let milestone: KernelMilestone
    let unlockedAt: Date?
    let progress: Double

    public init(milestone: KernelMilestone, unlockedAt: Date?, progress: Double) {
        self.milestone = milestone
        self.unlockedAt = unlockedAt
        self.progress = progress
    }

    private var isHidden: Bool { milestone.isSecret && unlockedAt == nil }

    public var body: some View {
        let tint = Color(hex: milestone.tier.hex)
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(unlockedAt == nil ? Color.white.opacity(0.06) : tint.opacity(0.2))
                Image(systemName: isHidden ? "questionmark" : milestone.symbolName)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(unlockedAt == nil ? KernelTheme.secondaryText : tint)
            }
            .frame(width: 40, height: 40)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(isHidden ? "Hito secreto" : milestone.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(unlockedAt == nil ? KernelTheme.softBodyText : KernelTheme.primaryText)
                        .lineLimit(1)
                    Text(milestone.tier.label)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(tint)
                }
                Text(isHidden ? "Sigue jugando para descubrirlo" : milestone.detail)
                    .font(.system(size: 12))
                    .foregroundStyle(KernelTheme.secondaryText)
                    .lineLimit(2)
                if unlockedAt == nil && !isHidden && progress > 0 {
                    ProgressView(value: progress)
                        .tint(tint)
                }
            }

            Spacer(minLength: 0)

            if let unlockedAt {
                VStack(alignment: .trailing, spacing: 2) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(tint)
                    Text(unlockedAt, format: .dateTime.day().month(.abbreviated))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(KernelTheme.secondaryText)
                }
            } else if !isHidden {
                Text("\(Int(progress * 100))%")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(KernelTheme.secondaryText)
            }
        }
        .padding(12)
        .kernelGlassSurface(cornerRadius: 14, fillOpacity: 0.18, borderOpacity: 0.07)
    }
}
