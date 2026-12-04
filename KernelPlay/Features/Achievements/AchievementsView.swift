import SwiftUI

/// "Logros" tab: KernelPlay milestones (all consoles, from real play data) and,
/// once linked, RetroAchievements progress for the supported systems.
public struct AchievementsView: View {
    private enum AchievementSection: String, CaseIterable, Identifiable {
        case general = "General"
        case consoles = "Consolas"
        case games = "Juegos"
        case packs = "Packs"
        case retro = "RetroAchievements"

        var id: String { rawValue }
    }

    private struct UnlockedEntry: Identifiable {
        let milestone: KernelMilestone
        let date: Date
        var id: String { milestone.id }
    }

    @Environment(CatalogService.self) private var catalogService
    @Environment(PlayHistoryStore.self) private var history
    @Environment(MilestoneEngine.self) private var milestones
    @Environment(RetroAchievementsAccount.self) private var retroAccount

    @State private var section: AchievementSection = .general
    @State private var showSettingsSheet = false

    public init() {}

    public var body: some View {
        let context = milestones.context(history: history)
        let all = milestones.allMilestones(history: history)
        let unlockedCount = all.filter { milestones.unlocked[$0.id] != nil }.count

        NavigationStack {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 22) {
                    HStack(alignment: .center) {
                        Text("Logros")
                            .font(.system(size: 34, weight: .bold))
                            .foregroundStyle(KernelTheme.primaryText)
                        Spacer()
                        KernelGlassCircleButton(systemImage: "gearshape.fill", size: 38) {
                            showSettingsSheet = true
                        }
                    }
                    .padding(.horizontal, KernelTheme.horizontalPadding)
                    .padding(.top, 10)

                    summaryCard(unlocked: unlockedCount, total: all.count)

                    recentUnlocks(all: all)

                    Picker("Sección", selection: $section) {
                        ForEach(AchievementSection.allCases) { section in
                            Text(section == .retro ? "RA" : section.rawValue).tag(section)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, KernelTheme.horizontalPadding)

                    switch section {
                    case .general:
                        milestoneList(milestones.globalMilestones, context: context)
                    case .consoles:
                        consolesSection(context: context)
                    case .games:
                        gamesSection(context: context)
                    case .packs:
                        AchievementPacksSection()
                    case .retro:
                        retroAchievementsSection
                    }
                }
                .padding(.bottom, 32)
            }
            .background(KernelTheme.oledBackground.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .kernelBrowseDestinations(backTitle: "Logros")
            .sheet(isPresented: $showSettingsSheet) {
                NavigationStack {
                    SettingsView()
                }
            }
        }
    }

    // MARK: - Summary

    private func summaryCard(unlocked: Int, total: Int) -> some View {
        let fraction = total == 0 ? 0 : Double(unlocked) / Double(total)
        return HStack(spacing: 18) {
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.10), lineWidth: 8)
                Circle()
                    .trim(from: 0, to: fraction)
                    .stroke(
                        AngularGradient(colors: [Color(hex: "#F5C542"), Color(hex: "#9FE7FF"), Color(hex: "#F5C542")], center: .center),
                        style: StrokeStyle(lineWidth: 8, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                VStack(spacing: 0) {
                    Text("\(Int(fraction * 100))%")
                        .font(.system(size: 20, weight: .bold, design: .rounded))
                        .foregroundStyle(KernelTheme.primaryText)
                }
            }
            .frame(width: 84, height: 84)

            VStack(alignment: .leading, spacing: 6) {
                Text("\(milestones.totalPoints) puntos")
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .foregroundStyle(KernelTheme.primaryText)
                Text("\(unlocked) de \(total) hitos desbloqueados")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(KernelTheme.secondaryText)
                HStack(spacing: 12) {
                    Label(PlayHistoryStore.shortPlaytime(history.totalSecondsAllGames), systemImage: "clock.fill")
                    Label("\(history.longestStreakDays) d", systemImage: "flame.fill")
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(KernelTheme.softBodyText)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .kernelGlassSurface(cornerRadius: 20, fillOpacity: 0.22, borderOpacity: 0.10)
        .padding(.horizontal, KernelTheme.horizontalPadding)
    }

    @ViewBuilder
    private func recentUnlocks(all: [KernelMilestone]) -> some View {
        let recent = all
            .compactMap { milestone in milestones.unlocked[milestone.id].map { UnlockedEntry(milestone: milestone, date: $0) } }
            .sorted { $0.date > $1.date }
            .prefix(10)
        if !recent.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "Desbloqueados recientemente")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(Array(recent)) { entry in
                            let milestone = entry.milestone
                            VStack(alignment: .leading, spacing: 6) {
                                Image(systemName: milestone.symbolName)
                                    .font(.system(size: 20, weight: .semibold))
                                    .foregroundStyle(Color(hex: milestone.tier.hex))
                                Text(milestone.title)
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(KernelTheme.primaryText)
                                    .lineLimit(2)
                                Text(subtitle(for: milestone, date: entry.date))
                                    .font(.system(size: 11))
                                    .foregroundStyle(KernelTheme.secondaryText)
                                    .lineLimit(2)
                            }
                            .frame(width: 132, height: 112, alignment: .topLeading)
                            .padding(12)
                            .kernelGlassSurface(cornerRadius: 16, fillOpacity: 0.2, borderOpacity: 0.08)
                        }
                    }
                }
                .contentMargins(.horizontal, KernelTheme.horizontalPadding, for: .scrollContent)
            }
        }
    }

    private func subtitle(for milestone: KernelMilestone, date: Date) -> String {
        let day = date.formatted(.dateTime.day().month(.abbreviated))
        if case .game(let gameID) = milestone.scope,
           let game = catalogService.games.first(where: { $0.id == gameID }) {
            return "\(game.title) · \(day)"
        }
        return day
    }

    // MARK: - Lists

    private func milestoneList(_ list: [KernelMilestone], context: MilestoneContext) -> some View {
        VStack(spacing: 8) {
            ForEach(sortedForDisplay(list, context: context)) { milestone in
                MilestoneRow(
                    milestone: milestone,
                    unlockedAt: milestones.unlocked[milestone.id],
                    progress: milestone.progress(in: context)
                )
            }
        }
        .padding(.horizontal, KernelTheme.horizontalPadding)
    }

    /// Unlocked first (newest first), then closest to completion.
    private func sortedForDisplay(_ list: [KernelMilestone], context: MilestoneContext) -> [KernelMilestone] {
        list.sorted { lhs, rhs in
            let lDate = milestones.unlocked[lhs.id]
            let rDate = milestones.unlocked[rhs.id]
            switch (lDate, rDate) {
            case let (l?, r?): return l > r
            case (.some, .none): return true
            case (.none, .some): return false
            case (.none, .none): return lhs.progress(in: context) > rhs.progress(in: context)
            }
        }
    }

    private func consolesSection(context: MilestoneContext) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(ConsoleSpec.ordered) { spec in
                let list = milestones.consoleMilestones[spec.id] ?? []
                let done = list.filter { milestones.unlocked[$0.id] != nil }.count
                VStack(alignment: .leading, spacing: 8) {
                    NavigationLink(value: spec.id) {
                        HStack(spacing: 8) {
                            Image(systemName: spec.symbolName)
                                .foregroundStyle(Color(hex: spec.accentHex))
                            Text(spec.displayName)
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(KernelTheme.primaryText)
                            Spacer()
                            Text("\(done)/\(list.count)")
                                .font(.system(size: 13, weight: .semibold, design: .rounded))
                                .foregroundStyle(KernelTheme.secondaryText)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(KernelTheme.secondaryText)
                        }
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, KernelTheme.horizontalPadding)

                    milestoneList(list, context: context)
                }
            }
        }
    }

    @ViewBuilder
    private func gamesSection(context: MilestoneContext) -> some View {
        let played = history.mostPlayed(in: catalogService.games)
        if played.isEmpty {
            infoCard(
                symbol: "gamecontroller",
                title: "Aún no hay partidas",
                text: "Cada juego tiene sus propios hitos de KernelPlay (tiempo, sesiones, terminarlo). Aparecerán aquí al jugar."
            )
        } else {
            VStack(spacing: 10) {
                ForEach(played) { game in
                    let list = milestones.gameMilestones(for: game)
                    let done = list.filter { milestones.unlocked[$0.id] != nil }.count
                    NavigationLink(value: game) {
                        HStack(spacing: 12) {
                            KernelArtworkImage(url: game.coverUrl, cornerRadius: 6, contentMode: .fill)
                                .frame(width: 40, height: 60)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(game.title)
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(KernelTheme.primaryText)
                                    .lineLimit(1)
                                Text("\(game.consoleSpec.shortName) · \(PlayHistoryStore.formattedPlaytime(history.totalSeconds(for: game.id)))")
                                    .font(.system(size: 12))
                                    .foregroundStyle(KernelTheme.secondaryText)
                                ProgressView(value: list.isEmpty ? 0 : Double(done) / Double(list.count))
                                    .tint(Color(hex: game.consoleSpec.accentHex))
                            }
                            Text("\(done)/\(list.count)")
                                .font(.system(size: 13, weight: .semibold, design: .rounded))
                                .foregroundStyle(KernelTheme.secondaryText)
                        }
                        .padding(10)
                        .kernelGlassSurface(cornerRadius: 14, fillOpacity: 0.18, borderOpacity: 0.07)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, KernelTheme.horizontalPadding)
        }
    }

    private var retroAchievementsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            NavigationLink {
                RetroAchievementsAccountView()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: retroAccount.isLoggedIn ? "person.crop.circle.badge.checkmark" : "person.crop.circle.badge.plus")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(Color(hex: "#F5C542"))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(retroAccount.profile?.username ?? "Vincular cuenta")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(KernelTheme.primaryText)
                        Text(retroAccountSubtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(KernelTheme.secondaryText)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(KernelTheme.secondaryText)
                }
                .padding(16)
                .kernelGlassSurface(cornerRadius: 16, fillOpacity: 0.22, borderOpacity: 0.10)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, KernelTheme.horizontalPadding)

            infoCard(
                symbol: "trophy.circle.fill",
                title: "RetroAchievements",
                text: "Logros oficiales de la comunidad RetroAchievements, verificados mientras juegas. "
                    + "Sistemas compatibles: PS1, PSP, N64, SNES, GBA, NDS, GameCube y Wii. "
                    + "Switch y 3DS usan los hitos de KernelPlay."
            )
        }
    }

    private var retroAccountSubtitle: String {
        guard let profile = retroAccount.profile else {
            return "Inicia sesión para ganar logros oficiales"
        }
        let mode = retroAccount.hardcoreEnabled ? "Hardcore" : "Softcore"
        return "\(profile.hardcoreScore) puntos · \(mode)"
    }

    private func infoCard(symbol: String, title: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: symbol)
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(KernelTheme.primaryText)
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(KernelTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .kernelGlassSurface(cornerRadius: 16, fillOpacity: 0.20, borderOpacity: 0.08)
        .padding(.horizontal, KernelTheme.horizontalPadding)
    }
}
