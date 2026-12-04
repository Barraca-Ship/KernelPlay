import SwiftUI

/// Console picker: one card per system with library size, play time and core readiness.
/// Each card opens that console's own hub (`ConsoleHubView`).
public struct ConsolesView: View {
    @Environment(CatalogService.self) private var catalogService
    @Environment(SystemFilesManager.self) private var systemFilesManager
    @Environment(JITDetector.self) private var jitDetector
    @Environment(PlayHistoryStore.self) private var history

    @State private var showSettingsSheet = false

    public init() {}

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    public var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(alignment: .center) {
                        Text("Consolas")
                            .font(.system(size: 34, weight: .bold))
                            .foregroundStyle(KernelTheme.primaryText)

                        Spacer()

                        KernelGlassCircleButton(systemImage: "gearshape.fill", size: 38) {
                            showSettingsSheet = true
                        }
                    }
                    .padding(.horizontal, KernelTheme.horizontalPadding)
                    .padding(.top, 10)

                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(sortedSpecs) { spec in
                            consoleCard(for: spec)
                        }
                    }
                    .padding(.horizontal, KernelTheme.horizontalPadding)
                }
                .padding(.bottom, 32)
            }
            .background(KernelTheme.oledBackground.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .kernelBrowseDestinations(backTitle: "Consolas")
            .sheet(isPresented: $showSettingsSheet) {
                NavigationStack {
                    SettingsView()
                }
            }
        }
    }

    /// Consoles with games first (keeping the catalog order), empty ones at the end.
    private var sortedSpecs: [ConsoleSpec] {
        let withGames = ConsoleSpec.ordered.filter { !catalogService.games(for: $0.id).isEmpty }
        let empty = ConsoleSpec.ordered.filter { catalogService.games(for: $0.id).isEmpty }
        return withGames + empty
    }

    private func consoleCard(for spec: ConsoleSpec) -> some View {
        let games = catalogService.games(for: spec.id)
        let seconds = history.totalSeconds(for: spec.id)
        let accent = Color(hex: spec.accentHex)
        let readiness = systemFilesManager.readiness(
            for: spec.id,
            jitEnabled: jitDetector.isJITEnabled,
            deviceMemory: jitDetector.memoryProfile
        )

        return NavigationLink(value: spec.id) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top) {
                    Image(systemName: spec.symbolName)
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(accent)
                        .frame(width: 42, height: 42)
                        .background(Circle().fill(accent.opacity(0.16)))
                    Spacer(minLength: 0)
                    coverStack(for: games)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(spec.shortName)
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(KernelTheme.primaryText)
                        .lineLimit(1)
                    Text(games.isEmpty ? "Sin juegos" : "\(games.count) juegos" + (seconds > 0 ? " · \(PlayHistoryStore.shortPlaytime(seconds))" : ""))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(KernelTheme.secondaryText)
                        .lineLimit(1)
                }

                // Not a nested button: the hub page has the "import system files" action.
                KernelReadinessChip(state: readiness)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(
                LinearGradient(
                    colors: [accent.opacity(0.24), KernelTheme.cardSurface],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: 18, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(accent.opacity(0.25), lineWidth: 0.8)
            )
            .opacity(games.isEmpty ? 0.6 : 1)
        }
        .buttonStyle(.plain)
    }

    /// Up to three fanned covers of the console's most recently played (or first) games.
    private func coverStack(for games: [Game]) -> some View {
        let picks = Array((history.recentlyPlayed(in: games) + games).uniqued().prefix(3))
        return ZStack {
            ForEach(Array(picks.enumerated().reversed()), id: \.element.id) { index, game in
                KernelArtworkImage(url: game.coverUrl, cornerRadius: 5, contentMode: .fill)
                    .frame(width: 28, height: 42)
                    .rotationEffect(.degrees(Double(index) * 8))
                    .offset(x: CGFloat(index) * -10)
                    .shadow(color: .black.opacity(0.4), radius: 3, y: 2)
            }
        }
        .frame(width: 56, height: 46, alignment: .trailing)
    }
}
