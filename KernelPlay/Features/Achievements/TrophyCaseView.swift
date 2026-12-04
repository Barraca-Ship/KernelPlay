import SwiftUI

// MARK: - Model

/// One trophy of the player's collection: a KernelPlay milestone or an in-game pack trophy.
struct TrophyEntry: Identifiable, Hashable {
    enum Origin: Hashable {
        case kernel(game: String?)
        case pack(title: String)
    }

    let id: String
    let title: String
    let detail: String
    let symbol: String
    let tier: MilestoneTier
    let imageRef: String?
    let points: Int
    let unlockedAt: Date?
    let origin: Origin
    let isSecret: Bool

    var isUnlocked: Bool { unlockedAt != nil }
    var isHidden: Bool { isSecret && !isUnlocked }
    var displayTitle: String { isHidden ? "Trofeo secreto" : title }
    var displayDetail: String { isHidden ? "Sigue jugando para descubrirlo." : detail }
    var displaySymbol: String { isHidden ? "questionmark" : symbol }

    var originLabel: String {
        switch origin {
        case .kernel(let game?): return "Hito de KernelPlay · \(game)"
        case .kernel(nil): return "Hito de KernelPlay"
        case .pack(let title): return title
        }
    }
}

@MainActor
enum TrophyLibrary {
    /// Every trophy the player can see: milestones plus the achievements of every installed pack.
    static func entries(
        milestones: MilestoneEngine,
        history: PlayHistoryStore,
        packs: AchievementPackStore,
        games: [Game]
    ) -> [TrophyEntry] {
        let titles = Dictionary(games.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        var result: [TrophyEntry] = milestones.allMilestones(history: history).map { milestone in
            var game: String?
            if case .game(let gameID) = milestone.scope { game = titles[gameID] }
            return TrophyEntry(
                id: "kp.\(milestone.id)",
                title: milestone.title,
                detail: milestone.detail,
                symbol: milestone.symbolName,
                tier: milestone.tier,
                imageRef: nil,
                points: milestone.tier.points,
                unlockedAt: milestones.unlocked[milestone.id],
                origin: .kernel(game: game),
                isSecret: milestone.isSecret
            )
        }
        for pack in packs.allPacks {
            for achievement in pack.achievements {
                result.append(TrophyEntry(
                    id: "pack.\(pack.id).\(achievement.id)",
                    title: achievement.title,
                    detail: achievement.description,
                    symbol: achievement.symbol ?? "trophy.fill",
                    tier: achievement.trophyTier,
                    imageRef: achievement.image,
                    points: achievement.points,
                    unlockedAt: packs.unlockDate(pack: pack, achievement: achievement),
                    origin: .pack(title: pack.title),
                    isSecret: false
                ))
            }
        }
        return result
    }

    /// Unlocked first (newest first), then by tier.
    static func sorted(_ entries: [TrophyEntry]) -> [TrophyEntry] {
        entries.sorted { lhs, rhs in
            switch (lhs.unlockedAt, rhs.unlockedAt) {
            case let (l?, r?): return l > r
            case (.some, .none): return true
            case (.none, .some): return false
            case (.none, .none):
                if lhs.tier != rhs.tier { return lhs.tier > rhs.tier }
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
        }
    }
}

// MARK: - Trophy case

/// Full trophy collection with tier counters, filters and a detail view per trophy.
struct TrophyCaseView: View {
    private enum Filter: String, CaseIterable, Identifiable {
        case unlocked = "Conseguidos"
        case locked = "Pendientes"
        case all = "Todos"
        var id: String { rawValue }
    }

    var showsCloseButton = false

    @Environment(\.dismiss) private var dismiss
    @Environment(CatalogService.self) private var catalog
    @Environment(PlayHistoryStore.self) private var history
    @Environment(MilestoneEngine.self) private var milestones
    @State private var packs = AchievementPackStore.shared
    @State private var filter: Filter = .unlocked
    @State private var selected: TrophyEntry?

    private let columns = [GridItem(.adaptive(minimum: 100), spacing: 12)]

    var body: some View {
        let all = TrophyLibrary.entries(milestones: milestones, history: history, packs: packs, games: catalog.games)
        let visible = TrophyLibrary.sorted(all.filter { entry in
            switch filter {
            case .unlocked: return entry.isUnlocked
            case .locked: return !entry.isUnlocked
            case .all: return true
            }
        })

        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                TrophySummaryHeader(entries: all)
                    .padding(.horizontal, KernelTheme.horizontalPadding)

                Picker("Filtro", selection: $filter) {
                    ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, KernelTheme.horizontalPadding)

                if visible.isEmpty {
                    Text(filter == .unlocked
                         ? "Aún no tienes trofeos. Juega y aparecerán aquí con su animación."
                         : "No hay trofeos en esta lista.")
                        .font(.system(size: 13))
                        .foregroundStyle(KernelTheme.mutedMetadataText)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 30)
                } else {
                    LazyVGrid(columns: columns, spacing: 16) {
                        ForEach(visible) { entry in
                            Button { selected = entry } label: {
                                TrophyCell(entry: entry)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, KernelTheme.horizontalPadding)
                }
            }
            .padding(.vertical, 16)
        }
        .background(KernelTheme.oledBackground.ignoresSafeArea())
        .navigationTitle("Trofeos")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsCloseButton {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Cerrar") { dismiss() }
                }
            }
        }
        .sheet(item: $selected) { entry in
            TrophyDetailView(entry: entry)
        }
    }
}

/// Brand header: logo, completion ring, points and one counter per tier.
struct TrophySummaryHeader: View {
    let entries: [TrophyEntry]

    private var unlocked: [TrophyEntry] { entries.filter(\.isUnlocked) }
    private var completion: Double { entries.isEmpty ? 0 : Double(unlocked.count) / Double(entries.count) }

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 14) {
                ZStack {
                    Circle().stroke(Color.white.opacity(0.1), lineWidth: 6)
                    Circle()
                        .trim(from: 0, to: max(0.01, completion))
                        .stroke(KernelBrand.borderGradient, style: StrokeStyle(lineWidth: 6, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    KernelBrandMark(size: 34)
                }
                .frame(width: 64, height: 64)

                VStack(alignment: .leading, spacing: 3) {
                    Text("Vitrina de trofeos")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(KernelTheme.primaryText)
                    Text("\(unlocked.count) de \(entries.count) · \(Int((completion * 100).rounded())) %")
                        .font(.system(size: 13, weight: .medium).monospacedDigit())
                        .foregroundStyle(KernelTheme.secondaryText)
                    Text("\(unlocked.reduce(0) { $0 + $1.points }) puntos")
                        .font(.system(size: 13, weight: .bold).monospacedDigit())
                        .foregroundStyle(KernelBrand.gradient)
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 8) {
                ForEach([MilestoneTier.platinum, .gold, .silver, .bronze], id: \.self) { tier in
                    TierCounter(tier: tier, count: unlocked.filter { $0.tier == tier }.count)
                }
            }
        }
        .padding(16)
        .background {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(LinearGradient(
                    colors: [KernelBrand.primary.opacity(0.22), KernelBrand.secondary.opacity(0.12), KernelTheme.cardSurface],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ))
        }
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(KernelBrand.borderGradient.opacity(0.5), lineWidth: 1)
        )
    }
}

private struct TierCounter: View {
    let tier: MilestoneTier
    let count: Int

    var body: some View {
        VStack(spacing: 6) {
            TrophyBadge(tier: tier, symbol: "trophy.fill", locked: count == 0, size: 34)
            Text("\(count)")
                .font(.system(size: 15, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(KernelTheme.primaryText)
            Text(tier.label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(tier.glowColor)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(Color.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

/// Grid cell: medal, title and tier.
struct TrophyCell: View {
    let entry: TrophyEntry

    var body: some View {
        VStack(spacing: 8) {
            TrophyBadge(
                tier: entry.tier,
                symbol: entry.displaySymbol,
                imageRef: entry.isHidden ? nil : entry.imageRef,
                locked: !entry.isUnlocked,
                size: 70
            )
            .padding(.top, 4)
            Text(entry.displayTitle)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(entry.isUnlocked ? KernelTheme.primaryText : KernelTheme.secondaryText)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .frame(height: 30, alignment: .top)
            Text(entry.tier.label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(entry.isUnlocked ? entry.tier.glowColor : KernelTheme.mutedMetadataText)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .padding(.horizontal, 6)
        .background(KernelTheme.cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(entry.isUnlocked ? entry.tier.glowColor.opacity(0.35) : Color.clear, lineWidth: 1)
        )
    }
}

// MARK: - Detail

/// Full-screen look at one trophy: big medal you can tilt with your finger, sparks on open,
/// tier, points, origin and unlock date.
struct TrophyDetailView: View {
    let entry: TrophyEntry

    @Environment(\.dismiss) private var dismiss
    @State private var tilt: CGSize = .zero
    @State private var appeared = false
    @State private var floating = false
    @State private var burst = false

    private var tierColor: Color { entry.tier.glowColor }

    var body: some View {
        ZStack {
            background

            VStack(spacing: 22) {
                HStack {
                    KernelBrandMark(size: 22)
                    Text("KERNELPLAY")
                        .font(.system(size: 12, weight: .heavy, design: .rounded))
                        .tracking(2)
                        .foregroundStyle(KernelTheme.mutedMetadataText)
                    Spacer()
                    KernelGlassCircleButton(systemImage: "xmark", size: 34) { dismiss() }
                }
                .padding(.horizontal, 20)
                .padding(.top, 18)

                Spacer(minLength: 0)

                ZStack {
                    if burst {
                        TrophyParticleBurst(colors: entry.tier.metalColors + [KernelBrand.primary, KernelBrand.secondary], count: 60, spread: 170, duration: 2.2)
                            .frame(width: 360, height: 360)
                    }
                    Circle()
                        .fill(tierColor.opacity(entry.isUnlocked ? 0.35 : 0.08))
                        .blur(radius: 50)
                        .frame(width: 240, height: 240)
                    TrophyBadge(
                        tier: entry.tier,
                        symbol: entry.displaySymbol,
                        imageRef: entry.isHidden ? nil : entry.imageRef,
                        locked: !entry.isUnlocked,
                        size: 210,
                        shimmer: entry.isUnlocked
                    )
                    .rotation3DEffect(.degrees(Double(tilt.width) / 6), axis: (x: 0, y: 1, z: 0), perspective: 0.5)
                    .rotation3DEffect(.degrees(Double(-tilt.height) / 6), axis: (x: 1, y: 0, z: 0), perspective: 0.5)
                    .offset(y: floating ? -6 : 6)
                    .scaleEffect(appeared ? 1 : 0.3)
                    .rotation3DEffect(.degrees(appeared ? 0 : 270), axis: (x: 0, y: 1, z: 0))
                }
                .frame(height: 300)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture()
                        .onChanged { value in
                            tilt = CGSize(
                                width: max(-180, min(180, value.translation.width)),
                                height: max(-180, min(180, value.translation.height))
                            )
                        }
                        .onEnded { _ in
                            withAnimation(.spring(response: 0.6, dampingFraction: 0.45)) { tilt = .zero }
                        }
                )

                VStack(spacing: 10) {
                    Text(entry.tier.trophyLabel.uppercased())
                        .font(.system(size: 12, weight: .heavy))
                        .tracking(1.5)
                        .foregroundStyle(LinearGradient(colors: [entry.tier.metalColors[0], tierColor], startPoint: .leading, endPoint: .trailing))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(tierColor.opacity(0.15)))
                    Text(entry.displayTitle)
                        .font(.system(size: 26, weight: .bold))
                        .foregroundStyle(KernelTheme.primaryText)
                        .multilineTextAlignment(.center)
                    Text(entry.displayDetail)
                        .font(.system(size: 15))
                        .foregroundStyle(KernelTheme.softBodyText)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 28)
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 16)

                Spacer(minLength: 0)

                HStack(spacing: 10) {
                    infoTile(value: "\(entry.points)", label: "Puntos", systemImage: "star.fill")
                    infoTile(
                        value: entry.unlockedAt.map { $0.formatted(.dateTime.day().month(.abbreviated).year()) } ?? "—",
                        label: entry.isUnlocked ? "Conseguido" : "Bloqueado",
                        systemImage: entry.isUnlocked ? "checkmark.seal.fill" : "lock.fill"
                    )
                }
                .padding(.horizontal, 20)

                Text(entry.originLabel)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(KernelTheme.mutedMetadataText)
                    .lineLimit(1)
                    .padding(.bottom, 24)
            }
        }
        .presentationBackground(.black)
        .onAppear {
            withAnimation(.spring(response: 0.8, dampingFraction: 0.6)) { appeared = true }
            withAnimation(.easeInOut(duration: 2.4).repeatForever(autoreverses: true).delay(0.8)) { floating = true }
            if entry.isUnlocked {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(450))
                    burst = true
                    TrophyHaptics.unlocked(entry.tier)
                }
            }
        }
    }

    private var background: some View {
        ZStack {
            Color.black
            RadialGradient(
                colors: [tierColor.opacity(entry.isUnlocked ? 0.35 : 0.1), .clear],
                center: .init(x: 0.5, y: 0.38),
                startRadius: 10,
                endRadius: 420
            )
            LinearGradient(
                colors: [KernelBrand.primary.opacity(0.18), .clear, KernelBrand.secondary.opacity(0.14)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
        .ignoresSafeArea()
    }

    private func infoTile(value: String, label: String, systemImage: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tierColor)
            Text(value)
                .font(.system(size: 15, weight: .bold).monospacedDigit())
                .foregroundStyle(KernelTheme.primaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(KernelTheme.secondaryText)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .kernelGlassSurface(cornerRadius: 16, fillOpacity: 0.25, borderOpacity: 0.1)
    }
}

// MARK: - Profile showcase

/// Profile section: tier counters and the latest trophies, opening the full case or a trophy.
struct ProfileTrophyShowcase: View {
    @Environment(CatalogService.self) private var catalog
    @Environment(PlayHistoryStore.self) private var history
    @Environment(MilestoneEngine.self) private var milestones
    @State private var packs = AchievementPackStore.shared
    @State private var showCase = false
    @State private var selected: TrophyEntry?

    var body: some View {
        let all = TrophyLibrary.entries(milestones: milestones, history: history, packs: packs, games: catalog.games)
        let recent = Array(TrophyLibrary.sorted(all.filter(\.isUnlocked)).prefix(10))

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Vitrina de trofeos", systemImage: "trophy.fill")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(KernelTheme.primaryText)
                Spacer()
                Button("Ver todos") { showCase = true }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(KernelBrand.primary)
            }
            .padding(.horizontal, KernelTheme.horizontalPadding)

            Button { showCase = true } label: {
                TrophySummaryHeader(entries: all)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, KernelTheme.horizontalPadding)

            if recent.isEmpty {
                Text("Tus trofeos aparecerán aquí al jugar.")
                    .font(.system(size: 13))
                    .foregroundStyle(KernelTheme.mutedMetadataText)
                    .padding(.horizontal, KernelTheme.horizontalPadding)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(recent) { entry in
                            Button { selected = entry } label: {
                                TrophyCell(entry: entry)
                                    .frame(width: 104)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, KernelTheme.horizontalPadding)
                }
            }
        }
        .sheet(isPresented: $showCase) {
            NavigationStack { TrophyCaseView(showsCloseButton: true) }
        }
        .sheet(item: $selected) { entry in
            TrophyDetailView(entry: entry)
        }
    }
}
