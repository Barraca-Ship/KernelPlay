import AVKit
import SwiftUI
import UIKit

@MainActor
public struct GameDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(CatalogService.self) private var catalogService
    @Environment(CollectionStore.self) private var collectionStore
    @Environment(SystemFilesManager.self) private var systemFilesManager
    @Environment(JITDetector.self) private var jitDetector
    @Environment(CoreLifecycleManager.self) private var coreLifecycleManager
    @Environment(MemoryDietManager.self) private var memoryDietManager
    @Environment(PlayHistoryStore.self) private var history
    @Environment(MilestoneEngine.self) private var milestones

    let game: Game
    let backTitle: String
    /// Starts the play preflight as soon as the page appears (Home "Continuar").
    let autoStart: Bool
    @State private var didAutoStart = false

    @State private var extractedPalette: ExtractedColorPalette = .neutralFallback
    @State private var isSynopsisExpanded = false

    @State private var showCollectionPicker = false
    @State private var showServerInfoSheet = false
    @State private var showTrailerSheet = false
    @State private var selectedScreenshot: ScreenshotSelection? = nil
    @State private var showSavesSheet = false
    @State private var showCoreSettingsSheet = false
    @State private var showJITSheet = false
    @State private var showMissingFilesSheet = false
    @State private var showBlockedFormatAlert = false
    @State private var pendingCoreSwitchAdvisory: CoreSwitchAdvisory? = nil
    @State private var launchGameSession = false

    public init(game: Game, backTitle: String = "Inicio", autoStart: Bool = false) {
        self.game = game
        self.backTitle = backTitle
        self.autoStart = autoStart
    }

    private var readiness: CoreReadinessState {
        systemFilesManager.readiness(
            for: game,
            jitEnabled: jitDetector.isJITEnabled,
            deviceMemory: jitDetector.memoryProfile
        )
    }

    private var subtitleText: String {
        if let warning = game.formatValidation.warningMessage, !game.isStreamableFormat {
            return "\(game.consoleSpec.displayName) · Formato .\(game.format.lowercased()) rechazado"
        }
        if case .ready = readiness {
            return "\(game.consoleSpec.displayName) · Streaming listo"
        }
        return "\(game.consoleSpec.displayName) · \(game.formattedCloudSize) en nube"
    }

    private var isSavedInCollections: Bool {
        collectionStore.isGameInAnyCollection(game.id)
    }

    public var body: some View {
        ZStack(alignment: .top) {
            KernelTheme.oledBackground.ignoresSafeArea()

            if !memoryDietManager.isHeavyUIEffectsPaused {
                reactiveBackdropGlow
                    .ignoresSafeArea()
            }

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    topNavigationRow
                    centeredPosterHeader
                    synopsisAndMetadataBlock
                    primaryActionsRow
                    secondaryPillsRow
                    playProgressBlock
                    screenshotsGallery
                    gameMilestonesBlock
                    moreFromConsoleRow
                }
                .padding(.bottom, 44)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $showCollectionPicker) {
            AddToCollectionSheet(game: game)
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showServerInfoSheet) {
            RemoteSourceInspectorSheet(game: game, readiness: readiness)
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
        .fullScreenCover(item: $selectedScreenshot) { selection in
            ScreenshotViewerSheet(urls: game.screenshotUrls, initialIndex: selection.index)
        }
        .sheet(isPresented: $showTrailerSheet) {
            TrailerPreviewSheet(game: game)
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showSavesSheet) {
            SaveStatesSheet(game: game)
        }
        .sheet(isPresented: $showCoreSettingsSheet) {
            CoreSettingsSheet(game: game)
        }
        .sheet(isPresented: $showJITSheet) {
            JITActivationSheet(game: game) {
                launchGameSession = true
            }
        }
        .sheet(isPresented: $showMissingFilesSheet) {
            NavigationStack {
                SystemFilesView(filterConsole: game.console)
            }
        }
        .alert("Formato no compatible en streaming", isPresented: $showBlockedFormatAlert) {
            Button("Entendido", role: .cancel) {}
        } message: {
            Text(game.formatValidation.warningMessage ?? "Este formato requiere conversión a un formato indexado por bloques.")
        }
        .alert(
            "Runtime previo en memoria",
            isPresented: Binding(
                get: { pendingCoreSwitchAdvisory != nil },
                set: { if !$0 { pendingCoreSwitchAdvisory = nil } }
            ),
            presenting: pendingCoreSwitchAdvisory
        ) { _ in
            Button("Continuar igualmente") {
                pendingCoreSwitchAdvisory = nil
                launchVerifiedSession()
            }
            Button("Cancelar", role: .cancel) {
                pendingCoreSwitchAdvisory = nil
            }
        } message: { advisory in
            Text(advisory.message)
        }
        .fullScreenCover(isPresented: $launchGameSession) {
            GameSessionView(game: game)
        }
        .task(id: game.id) {
            jitDetector.refresh()
            if autoStart && !didAutoStart {
                didAutoStart = true
                handlePlayTapped()
            }
        }
    }

    // MARK: - Reactive Chromatic Glow

    private var reactiveBackdropGlow: some View {
        GeometryReader { geo in
            ZStack(alignment: .top) {
                RadialGradient(
                    colors: [
                        extractedPalette.primary.opacity(0.68),
                        extractedPalette.secondary.opacity(0.38),
                        Color.black.opacity(0.0)
                    ],
                    center: UnitPoint(x: 0.5, y: 0.16),
                    startRadius: 10,
                    endRadius: geo.size.width * 0.95
                )
                .frame(height: geo.size.height * 0.72)

                LinearGradient(
                    colors: [
                        extractedPalette.secondary.opacity(0.24),
                        Color.black.opacity(0.55),
                        KernelTheme.oledBackground
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: geo.size.height * 0.68)
            }
        }
        .animation(.easeInOut(duration: 0.45), value: extractedPalette)
    }

    // MARK: - Top Minimal Back Bar

    private var topNavigationRow: some View {
        HStack {
            Button {
                dismiss()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 16, weight: .semibold))
                    Text(backTitle)
                        .font(.system(size: 17, weight: .regular))
                }
                .foregroundStyle(Color.white.opacity(0.94))
                .padding(.vertical, 8)
                .padding(.trailing, 12)
            }
            .buttonStyle(.plain)

            Spacer()
        }
        .padding(.horizontal, KernelTheme.horizontalPadding)
        .padding(.top, 6)
    }

    // MARK: - Centered Poster, Title & Subtitle

    private var centeredPosterHeader: some View {
        VStack(spacing: 16) {
            KernelArtworkImage(
                url: game.coverUrl,
                cornerRadius: KernelTheme.detailPosterCornerRadius,
                contentMode: .fill
            ) { uiImage in
                Task {
                    let palette = await ColorExtractor.shared.palette(
                        for: uiImage,
                        cacheKey: game.id
                    )
                    await MainActor.run {
                        self.extractedPalette = palette
                    }
                }
            }
            .frame(width: 172, height: 258)
            .shadow(color: .black.opacity(0.62), radius: 28, x: 0, y: 14)

            VStack(spacing: 6) {
                Text(game.title)
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(KernelTheme.primaryText)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)

                Text(subtitleText)
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(Color.white.opacity(0.70))
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.top, 14)
    }

    // MARK: - Synopsis & Two Metadata Lines

    private var synopsisAndMetadataBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !game.synopsis.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(game.synopsis)
                        .font(.system(size: 15, weight: .regular))
                        .foregroundStyle(KernelTheme.softBodyText)
                        .lineSpacing(3)
                        .lineLimit(isSynopsisExpanded ? nil : 3)

                    if game.synopsis.count > 120 {
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                isSynopsisExpanded.toggle()
                            }
                        } label: {
                            Text(isSynopsisExpanded ? "menos" : "más")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Color.white.opacity(0.66))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(metadataLineOne)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(KernelTheme.mutedMetadataText)
                    .lineLimit(1)

                Text(metadataLineTwo)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(KernelTheme.mutedMetadataText)
                    .lineLimit(1)
            }
            .padding(.top, 2)

            if let warning = game.formatValidation.warningMessage, !game.isStreamableFormat {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(KernelTheme.alertRed)
                    Text(warning)
                        .font(.system(size: 13))
                        .foregroundStyle(Color.white.opacity(0.88))
                }
                .padding(12)
                .kernelGlassSurface(cornerRadius: 12, fillOpacity: 0.35, borderOpacity: 0.14)
                .padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, KernelTheme.horizontalPadding)
        .padding(.top, 22)
    }

    @ViewBuilder
    private var screenshotsGallery: some View {
        if !game.screenshotUrls.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Capturas")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, KernelTheme.horizontalPadding)

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 12) {
                        ForEach(Array(game.screenshotUrls.enumerated()), id: \.offset) { index, url in
                            Button {
                                selectedScreenshot = ScreenshotSelection(index: index)
                            } label: {
                                KernelArtworkImage(url: url, cornerRadius: 12, contentMode: .fill)
                                    .frame(width: 260, height: 146)
                                    .clipped()
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, KernelTheme.horizontalPadding)
                }
                .frame(height: 146)
            }
            .padding(.top, 28)
        }
    }

    private var metadataLineOne: String {
        var parts: [String] = [game.releaseDate]
        if let developer = game.developer {
            parts.append(developer)
        }
        if !game.genres.isEmpty {
            parts.append(game.genres.prefix(2).joined(separator: ", "))
        }
        return parts.joined(separator: " · ")
    }

    private var metadataLineTwo: String {
        var parts: [String] = []
        if let hours = game.estimatedPlaytimeHours {
            parts.append("~\(hours) h")
        }
        parts.append("\(game.formattedCloudSize) (.\(game.format.lowercased()))")
        parts.append(game.requiresJIT ? (jitDetector.isJITEnabled ? "JIT activo" : "Requiere JIT") : "Sin JIT")
        return parts.joined(separator: " · ")
    }

    // MARK: - Primary & Secondary Action Rows

    private var primaryActionsRow: some View {
        HStack(spacing: 12) {
            KernelPrimaryPillButton(
                title: playButtonTitle,
                systemImage: game.isStreamableFormat ? "play.fill" : "exclamationmark.triangle.fill",
                isDisabledLook: !game.isStreamableFormat
            ) {
                handlePlayTapped()
            }

            Spacer()

            KernelGlassCircleButton(
                systemImage: isSavedInCollections ? "checkmark" : "plus",
                isActive: isSavedInCollections
            ) {
                showCollectionPicker = true
            }

            KernelGlassCircleButton(systemImage: "network") {
                showServerInfoSheet = true
            }
        }
        .padding(.horizontal, KernelTheme.horizontalPadding)
        .padding(.top, 22)
    }

    private var playButtonTitle: String {
        if !game.isStreamableFormat {
            return "Bloqueado"
        }
        return "Jugar"
    }

    private var secondaryPillsRow: some View {
        HStack(spacing: 10) {
            KernelGlassPillButton(title: "Tráiler", systemImage: "play.fill") {
                showTrailerSheet = true
            }

            KernelGlassPillButton(title: "Partidas", systemImage: "externaldrive.fill") {
                showSavesSheet = true
            }

            KernelGlassPillButton(title: "Núcleo", systemImage: "gearshape.fill") {
                showCoreSettingsSheet = true
            }
        }
        .padding(.horizontal, KernelTheme.horizontalPadding)
        .padding(.top, 14)
    }

    // MARK: - Player Progress

    /// "Tu progreso": real local play time, sessions, last session and a status the player can set.
    private var playProgressBlock: some View {
        let record = history.record(for: game.id)
        let status = history.status(for: game)
        let accent = Color(hex: game.consoleSpec.accentHex)

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Tu progreso")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(KernelTheme.primaryText)
                Spacer()
                Menu {
                    ForEach(GamePlayStatus.selectable) { option in
                        Button {
                            history.setStatus(option, for: game)
                            milestones.evaluate(history: history, gameTitles: [game.id: game.title])
                        } label: {
                            Label(option.label, systemImage: option.symbolName)
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: status.symbolName)
                        Text(status.label)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .bold))
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(KernelTheme.primaryText)
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(Capsule().fill(accent.opacity(0.22)))
                }
            }

            HStack(spacing: 10) {
                StatChip(
                    value: PlayHistoryStore.formattedPlaytime(history.totalSeconds(for: game.id)),
                    label: "Tiempo jugado",
                    symbolName: "clock.fill",
                    tint: accent
                )
                StatChip(
                    value: "\(record?.sessionCount ?? 0)",
                    label: "Sesiones",
                    symbolName: "arrow.clockwise",
                    tint: accent
                )
                StatChip(
                    value: history.lastPlayedRelativeString(for: game.id) ?? "Nunca",
                    label: "Última partida",
                    symbolName: "calendar",
                    tint: accent
                )
            }

            if let progress = game.estimatedProgress(history: history), let hours = game.estimatedPlaytimeHours {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: progress)
                        .tint(accent)
                    Text("≈\(Int(progress * 100))% según tu tiempo de juego (la historia dura unas \(hours) h)")
                        .font(.system(size: 12))
                        .foregroundStyle(KernelTheme.secondaryText)
                }
            }
        }
        .padding(.horizontal, KernelTheme.horizontalPadding)
        .padding(.top, 26)
    }

    private var gameMilestonesBlock: some View {
        let list = milestones.gameMilestones(for: game)
        let context = milestones.context(history: history)
        return VStack(alignment: .leading, spacing: 10) {
            Text("Hitos del juego")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(KernelTheme.primaryText)
            ForEach(list) { milestone in
                MilestoneRow(
                    milestone: milestone,
                    unlockedAt: milestones.unlocked[milestone.id],
                    progress: milestone.progress(in: context)
                )
            }
        }
        .padding(.horizontal, KernelTheme.horizontalPadding)
        .padding(.top, 26)
    }

    @ViewBuilder
    private var moreFromConsoleRow: some View {
        let others = catalogService.games(for: game.console).filter { $0.id != game.id }
        if !others.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ShelfRow(
                    title: "Más de \(game.consoleSpec.shortName)",
                    seeAll: LibraryScope(title: game.consoleSpec.displayName, console: game.console, preset: .all),
                    games: Array((history.recentlyPlayed(in: others) + others.shuffledStable()).uniqued().prefix(12)),
                    tileWidth: 104
                ) { other in
                    GamePosterTile(game: other)
                }
            }
            .padding(.top, 26)
        }
    }

    // MARK: - Launch Preflight Pipeline

    private func handlePlayTapped() {
        guard game.isStreamableFormat else {
            showBlockedFormatAlert = true
            return
        }

        let missingFiles = systemFilesManager.missingMandatoryRequirements(for: game.console)
        if !missingFiles.isEmpty {
            showMissingFilesSheet = true
            return
        }

        jitDetector.refresh()
        if game.requiresJIT && !jitDetector.isJITEnabled {
            showJITSheet = true
            return
        }

        // Same rules as the readiness badge (console-level JIT requirement, Switch on devices
        // below its RAM recommendation without JIT). Every way of starting a game — Play button,
        // Siri, Spotlight, Home Screen quick actions — ends here, so none can skip them.
        let state = readiness
        if state.isBlockingLaunch {
            switch state {
            case .missingSystemFiles:
                showMissingFilesSheet = true
            case .unsupportedFormat:
                showBlockedFormatAlert = true
            default:
                showJITSheet = true
            }
            return
        }

        if let advisory = coreLifecycleManager.switchAdvisory(for: game.console) {
            pendingCoreSwitchAdvisory = advisory
            return
        }

        launchVerifiedSession()
    }

    private func launchVerifiedSession() {
        // Play time and "last played" are recorded by GameSessionView once the core is running.
        Task {
            await memoryDietManager.engageGameDietMode()
            launchGameSession = true
        }
    }
}

// MARK: - Supporting Detail Sheets

private struct AddToCollectionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(CollectionStore.self) private var collectionStore

    let game: Game

    var body: some View {
        NavigationStack {
            List {
                ForEach(collectionStore.manualEditableCollections()) { collection in
                    let isAdded = collectionStore.contains(gameID: game.id, in: collection.id)
                    Button {
                        collectionStore.toggle(gameID: game.id, in: collection.id)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: collection.iconSymbol)
                                .foregroundStyle(.white.opacity(0.85))
                                .frame(width: 24)
                            Text(collection.name)
                                .foregroundStyle(.white)
                            Spacer()
                            Image(systemName: isAdded ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(isAdded ? KernelTheme.readyGreen : KernelTheme.secondaryText)
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color(red: 0.06, green: 0.06, blue: 0.07))
            .navigationTitle("Añadir a colección")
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

private struct RemoteSourceInspectorSheet: View {
    @Environment(\.dismiss) private var dismiss

    let game: Game
    let readiness: CoreReadinessState

    var body: some View {
        NavigationStack {
            List {
                Section("Estado del streaming") {
                    LabeledContent("Disponibilidad") {
                        KernelReadinessChip(state: readiness)
                    }
                    LabeledContent("Formato remoto", value: ".\(game.format.lowercased())")
                    LabeledContent("Tamaño total", value: game.formattedCloudSize)
                    LabeledContent("Bloque recomendado", value: game.consoleSpec.defaultBlockSize.shortLabel)
                }

                Section("Origen remoto (HTTP Range)") {
                    LabeledContent("Host", value: game.romUrl.host ?? "Desconocido")
                    Text(game.romUrl.absoluteString)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(KernelTheme.secondaryText)
                        .textSelection(.enabled)
                }

                Section("Compartir ficha") {
                    ShareLink(item: game.romUrl, subject: Text(game.title)) {
                        Label("Compartir enlace de catálogo", systemImage: "square.and.arrow.up")
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color(red: 0.06, green: 0.06, blue: 0.07))
            .navigationTitle("Información de red")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Cerrar") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

private struct ScreenshotSelection: Identifiable {
    let index: Int
    var id: Int { index }
}

private struct ScreenshotViewerSheet: View {
    @Environment(\.dismiss) private var dismiss

    let urls: [URL]
    @State private var currentIndex: Int

    init(urls: [URL], initialIndex: Int) {
        self.urls = urls
        _currentIndex = State(initialValue: min(max(initialIndex, 0), max(urls.count - 1, 0)))
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()

            TabView(selection: $currentIndex) {
                ForEach(Array(urls.enumerated()), id: \.offset) { index, url in
                    KernelArtworkImage(url: url, cornerRadius: 0, contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .always))
            .ignoresSafeArea()

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .padding(.top, 12)
            .padding(.trailing, 16)
        }
        .preferredColorScheme(.dark)
    }
}

/// Plays HLS/MP4 trailers (e.g. Steam `hls_h264`) inline with AVKit; for YouTube links or titles
/// without a resolved trailer it offers to open a YouTube search instead (no scraping).
private struct TrailerPreviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    let game: Game
    @State private var player: AVPlayer?

    private static func isYouTube(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        return host.contains("youtube.com") || host.contains("youtu.be")
    }

    private var playableTrailerURL: URL? {
        guard let url = game.trailerUrl, !Self.isYouTube(url) else { return nil }
        return url
    }

    private var youtubeURL: URL? {
        if let url = game.trailerUrl, Self.isYouTube(url) {
            return url
        }
        var components = URLComponents(string: "https://www.youtube.com/results")
        components?.queryItems = [
            URLQueryItem(name: "search_query", value: "\(game.title) \(game.console.spec.shortName) trailer")
        ]
        return components?.url
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                Group {
                    if let player {
                        VideoPlayer(player: player)
                    } else {
                        ZStack {
                            KernelArtworkImage(
                                url: game.effectiveBackdropURL,
                                cornerRadius: 16,
                                contentMode: .fill
                            )
                            Circle()
                                .fill(.ultraThinMaterial)
                                .frame(width: 60, height: 60)
                                .overlay {
                                    Image(systemName: "play.slash.fill")
                                        .font(.system(size: 22))
                                        .foregroundStyle(.white)
                                }
                        }
                    }
                }
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .padding(.horizontal, 20)

                if playableTrailerURL == nil {
                    Text("No hay tráiler reproducible para este título. Puedes buscarlo en YouTube.")
                        .font(.system(size: 14))
                        .foregroundStyle(KernelTheme.secondaryText)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }

                if let youtubeURL {
                    Button {
                        player?.pause()
                        openURL(youtubeURL)
                    } label: {
                        Label("Buscar tráiler en YouTube", systemImage: "play.rectangle.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(red: 0.86, green: 0.12, blue: 0.12))
                    .padding(.horizontal, 20)
                }

                Spacer()
            }
            .padding(.top, 20)
            .background(Color(red: 0.06, green: 0.06, blue: 0.07).ignoresSafeArea())
            .navigationTitle("Tráiler · \(game.title)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Cerrar") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            guard player == nil, let url = playableTrailerURL else { return }
            let newPlayer = AVPlayer(url: url)
            player = newPlayer
            newPlayer.play()
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }
}
