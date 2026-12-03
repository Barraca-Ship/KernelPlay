import SwiftUI

public struct ConsolesView: View {
    @Environment(CatalogService.self) private var catalogService
    @Environment(SystemFilesManager.self) private var systemFilesManager
    @Environment(JITDetector.self) private var jitDetector

    @State private var showSettingsSheet = false
    @State private var systemFilesTargetConsole: ConsoleID? = nil

    public init() {}

    public var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 22) {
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

                    ForEach(ConsoleSpec.ordered) { spec in
                        consoleSection(for: spec)
                    }
                }
                .padding(.bottom, 32)
            }
            .background(KernelTheme.oledBackground.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: Game.self) { game in
                GameDetailView(game: game, backTitle: "Consolas")
            }
            .sheet(isPresented: $showSettingsSheet) {
                NavigationStack {
                    SettingsView()
                }
            }
            .sheet(item: $systemFilesTargetConsole) { consoleID in
                NavigationStack {
                    SystemFilesView(filterConsole: consoleID)
                }
            }
        }
    }

    private func consoleSection(for spec: ConsoleSpec) -> some View {
        let games = catalogService.games(for: spec.id)
        let readiness = systemFilesManager.readiness(
            for: spec.id,
            jitEnabled: jitDetector.isJITEnabled,
            deviceMemory: jitDetector.memoryProfile
        )

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: spec.symbolName)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color(hex: spec.accentHex))
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(Color.white.opacity(0.08)))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(spec.displayName)
                            .font(.system(size: 18, weight: .bold))
                            .foregroundStyle(KernelTheme.primaryText)
                        Text(spec.tier.label)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(KernelTheme.secondaryText)
                    }

                    Text(spec.targetCoreName)
                        .font(.system(size: 12))
                        .foregroundStyle(KernelTheme.secondaryText)
                        .lineLimit(1)
                }

                Spacer()

                if case .missingSystemFiles = readiness {
                    Button {
                        systemFilesTargetConsole = spec.id
                    } label: {
                        KernelReadinessChip(state: readiness)
                    }
                    .buttonStyle(.plain)
                } else {
                    KernelReadinessChip(state: readiness)
                }
            }
            .padding(.horizontal, KernelTheme.horizontalPadding)

            if games.isEmpty {
                HStack {
                    Text("Sin títulos en catálogo para \(spec.shortName) · Formatos: \(spec.supportedFormats.map { ".\($0)" }.joined(separator: ", "))")
                        .font(.system(size: 12))
                        .foregroundStyle(KernelTheme.secondaryText)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .kernelGlassSurface(cornerRadius: 12, fillOpacity: 0.20, borderOpacity: 0.08)
                .padding(.horizontal, KernelTheme.horizontalPadding)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: KernelTheme.gridSpacing) {
                        ForEach(games) { game in
                            NavigationLink(value: game) {
                                // Zero text or labels below posters
                                KernelArtworkImage(
                                    url: game.coverUrl,
                                    cornerRadius: KernelTheme.gridPosterCornerRadius,
                                    contentMode: .fill
                                )
                                .frame(width: 108, height: 162)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, KernelTheme.horizontalPadding)
                }
            }
        }
    }
}
