import PhotosUI
import SwiftUI
import UIKit

/// Steam-style player profile: banner, avatar with level ring, stats, achievement showcase,
/// favourite game, beaten games and most played. All data is local.
struct ProfileView: View {
    var showsCloseButton = false

    @Environment(\.dismiss) private var dismiss
    @Environment(CatalogService.self) private var catalog
    @Environment(PlayHistoryStore.self) private var history
    @Environment(MilestoneEngine.self) private var milestones
    @Environment(RetroAchievementsAccount.self) private var retroAchievements
    @State private var store = ProfileStore.shared
    @State private var showEditor = false

    private var accent: Color { Color(hex: store.profile.accentHex) }
    private var raProfile: RetroAchievementsAccount.Profile? { retroAchievements.profile }

    private var playedGames: [Game] {
        catalog.games.filter { history.record(for: $0.id)?.hasBeenPlayed == true }
    }
    private var beatenGames: [Game] {
        catalog.games.filter { history.status(for: $0).countsAsBeaten }
    }
    private var completedCount: Int {
        catalog.games.filter { history.status(for: $0) == .completed }.count
    }
    private var mostPlayed: [Game] { Array(history.mostPlayed(in: catalog.games).prefix(6)) }
    private var favoriteGame: Game? {
        guard let id = store.profile.favoriteGameID else { return nil }
        return catalog.games.first { $0.id == id }
    }
    private var recentMilestones: [KernelMilestone] {
        let all = milestones.allMilestones(history: history)
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return milestones.unlocked
            .sorted { $0.value > $1.value }
            .compactMap { byID[$0.key] }
            .prefix(8)
            .map { $0 }
    }
    private var raPoints: Int { (raProfile?.hardcoreScore ?? 0) + (raProfile?.softcoreScore ?? 0) }
    private var level: PlayerLevel {
        PlayerLevel(xp: PlayerLevel.xp(
            hours: history.totalSecondsAllGames / 3600,
            beatenGames: beatenGames.count,
            completedGames: completedCount,
            milestonePoints: milestones.totalPoints,
            retroAchievementsPoints: raPoints
        ))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header
                statsRow
                    .padding(.horizontal, KernelTheme.horizontalPadding)
                levelCard
                    .padding(.horizontal, KernelTheme.horizontalPadding)
                if let favoriteGame {
                    favoriteCard(favoriteGame)
                        .padding(.horizontal, KernelTheme.horizontalPadding)
                }
                showcase
                if let raProfile {
                    retroAchievementsCard(raProfile)
                        .padding(.horizontal, KernelTheme.horizontalPadding)
                }
                gameShelf(title: "Juegos terminados", systemImage: "flag.checkered", games: beatenGames,
                          empty: "Marca un juego como Terminado desde su ficha y aparecerá aquí.")
                gameShelf(title: "Más jugados", systemImage: "clock.fill", games: mostPlayed,
                          empty: "Juega un rato y aquí verás tus juegos con más horas.")
            }
            .padding(.bottom, 40)
        }
        .background(KernelTheme.oledBackground.ignoresSafeArea())
        .ignoresSafeArea(edges: .top)
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $showEditor) {
            NavigationStack { ProfileEditorView(playedGames: playedGames) }
        }
    }

    // MARK: - Header

    private var header: some View {
        ZStack(alignment: .bottomLeading) {
            banner
                .frame(height: 200)
                .frame(maxWidth: .infinity)
                .clipped()
                .overlay(
                    LinearGradient(colors: [.clear, KernelTheme.oledBackground], startPoint: .center, endPoint: .bottom)
                )
                .padding(.bottom, 60)

            HStack(alignment: .bottom, spacing: 14) {
                ProfileAvatarView(size: 104, ringProgress: level.progress)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(store.resolvedName(retroAchievementsUser: raProfile?.username))
                            .font(.system(size: 26, weight: .bold))
                            .foregroundStyle(KernelTheme.primaryText)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                        LevelBadge(level: level.level, color: accent)
                    }
                    if !store.profile.bio.isEmpty {
                        Text(store.profile.bio)
                            .font(.system(size: 14))
                            .foregroundStyle(KernelTheme.softBodyText)
                            .lineLimit(2)
                    } else {
                        Text("Jugando desde \(store.profile.createdAt.formatted(.dateTime.month(.wide).year()))")
                            .font(.system(size: 13))
                            .foregroundStyle(KernelTheme.secondaryText)
                    }
                }
                .padding(.bottom, 6)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, KernelTheme.horizontalPadding)
        }
        .overlay(alignment: .top) {
            HStack {
                if showsCloseButton {
                    KernelGlassCircleButton(systemImage: "xmark", size: 36) { dismiss() }
                }
                Spacer()
                Button {
                    showEditor = true
                } label: {
                    Label("Editar perfil", systemImage: "pencil")
                        .font(.system(size: 14, weight: .semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                .foregroundStyle(.white)
            }
            .padding(.horizontal, KernelTheme.horizontalPadding)
            .padding(.top, 58)
        }
    }

    @ViewBuilder
    private var banner: some View {
        if let image = store.bannerImage {
            Image(uiImage: image).resizable().scaledToFill()
        } else if let favoriteGame {
            KernelArtworkImage(url: favoriteGame.effectiveBackdropURL, cornerRadius: 0)
        } else {
            LinearGradient(colors: [accent, accent.opacity(0.35), KernelTheme.cardSurface],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        }
    }

    // MARK: - Stats

    private var statsRow: some View {
        HStack(spacing: 10) {
            StatTile(value: PlayHistoryStore.shortPlaytime(history.totalSecondsAllGames), label: "Jugado", systemImage: "clock.fill", color: accent)
            StatTile(value: "\(playedGames.count)", label: "Juegos", systemImage: "gamecontroller.fill", color: accent)
            StatTile(value: "\(beatenGames.count)", label: "Terminados", systemImage: "flag.checkered", color: accent)
            StatTile(value: "\(history.longestStreakDays)", label: "Mejor racha", systemImage: "flame.fill", color: accent)
        }
    }

    private var levelCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Nivel \(level.level)")
                    .font(.system(size: 17, weight: .bold))
                Spacer()
                Text("\(level.xpIntoLevel) / \(level.xpForNextLevel) XP")
                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                    .foregroundStyle(KernelTheme.secondaryText)
            }
            ProgressView(value: level.progress)
                .tint(accent)
            Text("Ganas XP jugando, terminando juegos y desbloqueando logros.")
                .font(.system(size: 12))
                .foregroundStyle(KernelTheme.mutedMetadataText)
        }
        .foregroundStyle(KernelTheme.primaryText)
        .padding(16)
        .background(KernelTheme.cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    // MARK: - Showcase

    private func favoriteCard(_ game: Game) -> some View {
        ZStack(alignment: .bottomLeading) {
            KernelArtworkImage(url: game.effectiveBackdropURL, cornerRadius: 18)
                .frame(height: 150)
                .overlay(
                    LinearGradient(colors: [.clear, .black.opacity(0.85)], startPoint: .top, endPoint: .bottom)
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                )
            VStack(alignment: .leading, spacing: 4) {
                Label("Juego favorito", systemImage: "heart.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(accent)
                Text(game.title)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text("\(game.consoleSpec.displayName) · \(PlayHistoryStore.formattedPlaytime(history.totalSeconds(for: game.id)))")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.75))
            }
            .padding(14)
        }
    }

    private var showcase: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("Vitrina de logros", systemImage: "trophy.fill", trailing: "\(milestones.unlocked.count) · \(milestones.totalPoints) pts")
            if recentMilestones.isEmpty {
                emptyText("Tus logros de KernelPlay aparecerán aquí al jugar.")
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(recentMilestones) { milestone in
                            MilestoneBadge(milestone: milestone)
                        }
                    }
                    .padding(.horizontal, KernelTheme.horizontalPadding)
                }
            }
        }
    }

    private func retroAchievementsCard(_ profile: RetroAchievementsAccount.Profile) -> some View {
        HStack(spacing: 14) {
            AsyncImage(url: profile.avatarURL) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                Color.white.opacity(0.08)
            }
            .frame(width: 48, height: 48)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text("RetroAchievements")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color(hex: "#F5C542"))
                Text(profile.username)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(KernelTheme.primaryText)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text("\(profile.hardcoreScore)")
                    .font(.system(size: 18, weight: .bold).monospacedDigit())
                    .foregroundStyle(KernelTheme.primaryText)
                Text("pts hardcore · \(profile.softcoreScore) normal")
                    .font(.system(size: 11))
                    .foregroundStyle(KernelTheme.secondaryText)
            }
        }
        .padding(14)
        .background(KernelTheme.cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func gameShelf(title: String, systemImage: String, games: [Game], empty: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle(title, systemImage: systemImage, trailing: games.isEmpty ? nil : "\(games.count)")
            if games.isEmpty {
                emptyText(empty)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(games) { game in
                            VStack(alignment: .leading, spacing: 6) {
                                KernelArtworkImage(url: game.coverUrl)
                                    .frame(width: 104, height: 146)
                                    .overlay(alignment: .topTrailing) {
                                        if history.status(for: game) == .completed {
                                            Image(systemName: "checkmark.seal.fill")
                                                .font(.system(size: 16))
                                                .foregroundStyle(Color(hex: "#F5C542"))
                                                .padding(6)
                                        }
                                    }
                                Text(game.title)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(KernelTheme.softBodyText)
                                    .lineLimit(1)
                                Text(PlayHistoryStore.shortPlaytime(history.totalSeconds(for: game.id)))
                                    .font(.system(size: 11))
                                    .foregroundStyle(KernelTheme.secondaryText)
                            }
                            .frame(width: 104)
                        }
                    }
                    .padding(.horizontal, KernelTheme.horizontalPadding)
                }
            }
        }
    }

    private func sectionTitle(_ title: String, systemImage: String, trailing: String?) -> some View {
        HStack {
            Label(title, systemImage: systemImage)
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(KernelTheme.primaryText)
            Spacer()
            if let trailing {
                Text(trailing)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(KernelTheme.secondaryText)
            }
        }
        .padding(.horizontal, KernelTheme.horizontalPadding)
    }

    private func emptyText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(KernelTheme.mutedMetadataText)
            .padding(.horizontal, KernelTheme.horizontalPadding)
    }
}

// MARK: - Pieces

/// Round avatar used on the profile and the Home header. Falls back to the RetroAchievements
/// picture (if chosen) and then to initials on the accent colour.
struct ProfileAvatarView: View {
    var size: CGFloat
    var ringProgress: Double?

    @Environment(RetroAchievementsAccount.self) private var retroAchievements
    @State private var store = ProfileStore.shared

    private var accent: Color { Color(hex: store.profile.accentHex) }

    var body: some View {
        ZStack {
            if let ringProgress {
                Circle()
                    .stroke(Color.white.opacity(0.12), lineWidth: 4)
                Circle()
                    .trim(from: 0, to: max(0.02, ringProgress))
                    .stroke(accent, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            picture
                .frame(width: size - (ringProgress == nil ? 0 : 12), height: size - (ringProgress == nil ? 0 : 12))
                .clipShape(Circle())
        }
        .frame(width: size, height: size)
        .background(Circle().fill(KernelTheme.oledBackground))
    }

    @ViewBuilder
    private var picture: some View {
        if let image = store.avatarImage {
            Image(uiImage: image).resizable().scaledToFill()
        } else if store.profile.useRetroAchievementsAvatar, let url = retroAchievements.profile?.avatarURL {
            AsyncImage(url: url) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                initials
            }
        } else {
            initials
        }
    }

    private var initials: some View {
        let name = store.resolvedName(retroAchievementsUser: retroAchievements.profile?.username)
        return ZStack {
            LinearGradient(colors: [accent, accent.opacity(0.55)], startPoint: .topLeading, endPoint: .bottomTrailing)
            Text(String(name.prefix(1)).uppercased())
                .font(.system(size: size * 0.42, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
        }
    }
}

private struct LevelBadge: View {
    let level: Int
    let color: Color

    var body: some View {
        Text("\(level)")
            .font(.system(size: 13, weight: .heavy, design: .rounded).monospacedDigit())
            .foregroundStyle(.white)
            .frame(minWidth: 28, minHeight: 28)
            .padding(.horizontal, 4)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(color.gradient)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.white.opacity(0.35), lineWidth: 1)
            )
            .accessibilityLabel("Nivel \(level)")
    }
}

private struct StatTile: View {
    let value: String
    let label: String
    let systemImage: String
    let color: Color

    var body: some View {
        VStack(spacing: 5) {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(color)
            Text(value)
                .font(.system(size: 18, weight: .bold).monospacedDigit())
                .foregroundStyle(KernelTheme.primaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(KernelTheme.secondaryText)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(KernelTheme.cardSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

private struct MilestoneBadge: View {
    let milestone: KernelMilestone

    var body: some View {
        let tint = Color(hex: milestone.tier.hex)
        VStack(spacing: 8) {
            Image(systemName: milestone.symbolName)
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 58, height: 58)
                .background(Circle().fill(tint.opacity(0.16)))
                .overlay(Circle().stroke(tint.opacity(0.6), lineWidth: 1.5))
            Text(milestone.title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(KernelTheme.softBodyText)
                .multilineTextAlignment(.center)
                .lineLimit(2)
            Text(milestone.tier.label)
                .font(.system(size: 10))
                .foregroundStyle(tint)
        }
        .frame(width: 92)
        .padding(.vertical, 12)
        .background(KernelTheme.cardSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

// MARK: - Editor

struct ProfileEditorView: View {
    let playedGames: [Game]

    @Environment(\.dismiss) private var dismiss
    @Environment(RetroAchievementsAccount.self) private var retroAchievements
    @State private var store = ProfileStore.shared
    @State private var name = ""
    @State private var bio = ""
    @State private var avatarItem: PhotosPickerItem?
    @State private var bannerItem: PhotosPickerItem?

    var body: some View {
        List {
            Section {
                HStack {
                    Spacer()
                    ProfileAvatarView(size: 96, ringProgress: nil)
                    Spacer()
                }
                .listRowBackground(Color.clear)
            }

            Section("Imágenes") {
                PhotosPicker(selection: $avatarItem, matching: .images) {
                    SettingsRow(title: "Cambiar avatar", subtitle: "Elige una foto de tu galería", systemImage: "person.crop.circle.fill", color: .blue)
                }
                PhotosPicker(selection: $bannerItem, matching: .images) {
                    SettingsRow(title: "Cambiar banner", subtitle: "Imagen ancha para la cabecera", systemImage: "photo.fill", color: .purple)
                }
                if store.avatarImage != nil {
                    Button(role: .destructive) { store.setAvatar(nil) } label: {
                        Label("Quitar avatar", systemImage: "trash")
                    }
                }
                if store.bannerImage != nil {
                    Button(role: .destructive) { store.setBanner(nil) } label: {
                        Label("Quitar banner", systemImage: "trash")
                    }
                }
                if retroAchievements.profile?.avatarURL != nil {
                    Toggle(isOn: Binding(
                        get: { store.profile.useRetroAchievementsAvatar },
                        set: { value in store.update { $0.useRetroAchievementsAvatar = value } }
                    )) {
                        SettingsRow(title: "Usar avatar de RetroAchievements", subtitle: "Si no eliges una foto", systemImage: "trophy.fill", color: .orange)
                    }
                }
            }

            Section("Sobre ti") {
                TextField("Nombre", text: $name)
                    .textInputAutocapitalization(.words)
                TextField("Frase o bio", text: $bio, axis: .vertical)
                    .lineLimit(1...3)
            }

            Section("Color") {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 8), spacing: 10) {
                    ForEach(ProfileStore.accentPresets, id: \.self) { hex in
                        Circle()
                            .fill(Color(hex: hex))
                            .frame(width: 30, height: 30)
                            .overlay(
                                Circle().stroke(Color.white, lineWidth: store.profile.accentHex == hex ? 3 : 0)
                            )
                            .onTapGesture { store.update { $0.accentHex = hex } }
                            .accessibilityAddTraits(.isButton)
                    }
                }
                .padding(.vertical, 6)
            }

            Section {
                Picker("Juego favorito", selection: Binding(
                    get: { store.profile.favoriteGameID },
                    set: { value in store.update { $0.favoriteGameID = value } }
                )) {
                    Text("Ninguno").tag(String?.none)
                    ForEach(playedGames) { game in
                        Text(game.title).tag(Optional(game.id))
                    }
                }
            } footer: {
                Text(playedGames.isEmpty ? "Juega a algo primero para poder elegirlo." : "Se muestra destacado en tu perfil.")
            }
        }
        .navigationTitle("Editar perfil")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Listo") {
                    store.update {
                        $0.displayName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        $0.bio = bio.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    dismiss()
                }
            }
        }
        .onAppear {
            name = store.profile.displayName
            bio = store.profile.bio
        }
        .onChange(of: avatarItem) { _, item in
            load(item) { store.setAvatar($0) }
        }
        .onChange(of: bannerItem) { _, item in
            load(item) { store.setBanner($0) }
        }
    }

    private func load(_ item: PhotosPickerItem?, apply: @escaping @MainActor (UIImage) -> Void) {
        guard let item else { return }
        Task { @MainActor in
            if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                apply(image)
            }
        }
    }
}
