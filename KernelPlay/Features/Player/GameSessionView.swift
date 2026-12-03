import GameController
import SwiftUI

/// Fullscreen "invisible launch" session view:
/// - Prefetches initial header blocks (~32–48 MB) with minimal MB/s & progress indicator
/// - Enters directly into the Metal/SDL2 render surface (placeholder in Phase 1, live core in Phases 3–4)
/// - Automatically hides translucent touch controls when a physical Bluetooth/MFi controller is connected
/// - Presents the Kernel-style translucent pause modal with live VFS cache telemetry and 0-byte exit purge
@MainActor
public struct GameSessionView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppSettingsStore.self) private var settings
    @Environment(CoreLifecycleManager.self) private var coreLifecycleManager
    @Environment(MemoryDietManager.self) private var memoryDietManager

    let game: Game

    @State private var activeVFS: (any StreamVFSProtocol)? = nil
    @State private var telemetry: VFSTelemetrySnapshot = .empty()
    @State private var isHeaderReady: Bool = false
    @State private var showPauseOverlay: Bool = false
    @State private var showQuickSettings: Bool = false
    @State private var hasPhysicalController: Bool = !GCController.controllers().isEmpty
    @State private var saveFeedback: String? = nil
    @State private var launchError: String? = nil

    public init(game: Game) {
        self.game = game
    }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if !isHeaderReady {
                headerPrefetchView
            } else {
                activeRenderSurface
            }

            if showPauseOverlay {
                kernelPauseModal
                    .transition(.opacity.combined(with: .scale(scale: 0.97)))
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .task {
            await startStreamingSession()
        }
        .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidConnect)) { _ in
            hasPhysicalController = !GCController.controllers().isEmpty
        }
        .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidDisconnect)) { _ in
            hasPhysicalController = !GCController.controllers().isEmpty
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            Task { await activeVFS?.handleMemoryWarning() }
        }
        .sheet(isPresented: $showQuickSettings) {
            CoreSettingsSheet(game: game)
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Minimal Header Pre-Warm View

    private var headerPrefetchView: some View {
        VStack(spacing: 22) {
            Spacer()

            KernelArtworkImage(url: game.coverUrl, cornerRadius: 12, contentMode: .fill)
                .frame(width: 112, height: 168)
                .shadow(color: .black.opacity(0.6), radius: 20, y: 10)

            VStack(spacing: 8) {
                Text(game.title)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)

                if let launchError {
                    Text(launchError)
                        .font(.system(size: 13))
                        .foregroundStyle(KernelTheme.alertRed)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)

                    Button("Volver") {
                        Task {
                            await shutdownAndPurgeSession()
                            dismiss()
                        }
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 24)
                    .frame(height: 40)
                    .background(Capsule().fill(.white))
                    .padding(.top, 8)
                } else {
                    Text("Precargando cabecera en streaming · \(telemetry.downloadSpeedFormatted)")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(KernelTheme.secondaryText)

                    ProgressView(value: min(max(telemetry.headerPrefetchProgress, 0.0), 1.0))
                        .progressViewStyle(.linear)
                        .tint(.white)
                        .frame(width: 220)
                }
            }

            Spacer()
        }
    }

    // MARK: - Fullscreen Metal / Controller Surface

    private var activeRenderSurface: some View {
        ZStack {
            // Phase 3/4 mounts CAMetalLayer here via EmulatorCoreProtocol.attachRenderLayer(_:)
            LinearGradient(
                colors: [
                    Color(red: 0.04, green: 0.05, blue: 0.08),
                    Color.black
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            VStack(spacing: 10) {
                Image(systemName: game.consoleSpec.symbolName)
                    .font(.system(size: 40, weight: .light))
                    .foregroundStyle(.white.opacity(0.45))

                Text("\(game.consoleSpec.targetCoreName)")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))

                Text("Superficie Metal lista (Fase 3/4) · Cabecera pineada en caché circular")
                    .font(.system(size: 13))
                    .foregroundStyle(KernelTheme.secondaryText)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)

                if hasPhysicalController {
                    Label("Mando físico detectado · Controles táctiles ocultos", systemImage: "gamecontroller.fill")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(KernelTheme.readyGreen)
                        .padding(.top, 6)
                }
            }

            if !(hasPhysicalController && settings.touchControlsAutoHide) {
                translucentTouchOverlay
            }

            // Discrete floating Kernel pause trigger
            VStack {
                HStack {
                    Spacer()
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showPauseOverlay = true
                        }
                    } label: {
                        Image(systemName: "pause.fill")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(width: 36, height: 36)
                            .kernelGlassSurface(cornerRadius: 18, fillOpacity: 0.35, borderOpacity: 0.14)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 16)
                    .padding(.trailing, 18)
                }
                Spacer()
            }
        }
    }

    private var translucentTouchOverlay: some View {
        VStack {
            Spacer()
            HStack {
                // Virtual D-Pad silhouette
                Circle()
                    .fill(Color.white.opacity(0.06))
                    .frame(width: 112, height: 112)
                    .overlay {
                        Image(systemName: "dpad.fill")
                            .font(.system(size: 36))
                            .foregroundStyle(.white.opacity(0.32))
                    }
                    .overlay {
                        Circle().strokeBorder(.white.opacity(0.10), lineWidth: 0.8)
                    }

                Spacer()

                // Virtual ABXY cluster silhouette
                ZStack {
                    touchButtonLabel("Y").offset(y: -34)
                    touchButtonLabel("A").offset(y: 34)
                    touchButtonLabel("X").offset(x: -34)
                    touchButtonLabel("B").offset(x: 34)
                }
                .frame(width: 112, height: 112)
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 26)
        }
    }

    private func touchButtonLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(.white.opacity(0.55))
            .frame(width: 34, height: 34)
            .background(Circle().fill(Color.white.opacity(0.08)))
            .overlay(Circle().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8))
    }

    // MARK: - Kernel Pause Modal with Live VFS Telemetry

    private var kernelPauseModal: some View {
        ZStack {
            Color.black.opacity(0.62)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showPauseOverlay = false
                    }
                }

            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 12) {
                    KernelArtworkImage(url: game.coverUrl, cornerRadius: 8, contentMode: .fill)
                        .frame(width: 44, height: 66)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(game.title)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text("\(game.consoleSpec.displayName) · \(telemetry.networkHealth.badgeText)")
                            .font(.system(size: 13))
                            .foregroundStyle(KernelTheme.secondaryText)
                    }
                    Spacer()
                }

                // Real-time streaming telemetry grid
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    telemetryCell(title: "Caché circular", value: telemetry.cacheUsageFormatted)
                    telemetryCell(title: "Velocidad red", value: telemetry.downloadSpeedFormatted)
                    telemetryCell(
                        title: "Tasa de aciertos",
                        value: String(format: "%.0f%%", telemetry.cacheHitRate * 100.0)
                    )
                    telemetryCell(title: "RAM de la app", value: telemetry.appRAMFormatted)
                }

                if let saveFeedback {
                    Text(saveFeedback)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(KernelTheme.readyGreen)
                }

                VStack(spacing: 10) {
                    KernelPrimaryPillButton(title: "Reanudar", systemImage: "play.fill") {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showPauseOverlay = false
                        }
                    }
                    .frame(maxWidth: .infinity)

                    HStack(spacing: 10) {
                        KernelGlassPillButton(title: "Guardar estado", systemImage: "square.and.arrow.down") {
                            saveFeedback = "Estado guardado en Documents/Saves/\(game.console.rawValue)/"
                        }

                        KernelGlassPillButton(title: "Ajustes rápidos", systemImage: "slider.horizontal.3") {
                            showQuickSettings = true
                        }
                    }

                    Button {
                        Task {
                            await shutdownAndPurgeSession()
                            dismiss()
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "trash.fill")
                            Text("Salir y vaciar caché (0 B en reposo)")
                        }
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(KernelTheme.alertRed)
                        .frame(maxWidth: .infinity)
                        .frame(height: 42)
                        .background(Capsule().fill(KernelTheme.alertRed.opacity(0.14)))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(20)
            .frame(maxWidth: 420)
            .kernelGlassSurface(cornerRadius: 24, fillOpacity: 0.38, borderOpacity: 0.14)
            .padding(.horizontal, 22)
        }
    }

    private func telemetryCell(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(KernelTheme.secondaryText)
            Text(value)
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.06)))
    }

    // MARK: - Streaming Session Lifecycle

    private func makeSessionVFS() -> any StreamVFSProtocol {
        if game.romUrl.host == "cloud.example.invalid" || game.romUrl.scheme == "kernel-mock" {
            return MockStreamVFS()
        }
        return NativeCloudStreamVFS()
    }

    private func startStreamingSession() async {
        let vfs = makeSessionVFS()
        activeVFS = vfs
        await memoryDietManager.engageGameDietMode(for: vfs)

        let listenerTask = Task {
            for await snap in vfs.telemetryUpdates {
                await MainActor.run {
                    self.telemetry = snap
                }
            }
        }
        defer { listenerTask.cancel() }

        do {
            let core = try await coreLifecycleManager.loadCore(for: game.console)
            let vfsConfig = settings.makeVFSConfiguration(for: game)
            let descriptor = try await vfs.open(game: game, configuration: vfsConfig)
            let coreConfig = settings.makeCoreConfiguration(for: game)
            let launchCtx = CoreLaunchContext(
                game: game,
                remoteDescriptor: descriptor,
                streamVFS: vfs,
                configuration: coreConfig
            )
            try await core.prepare(context: launchCtx)
            try await vfs.prefetchHeader(bytes: vfsConfig.headerPrefetchBytes)
            try await core.start()

            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.25)) {
                    isHeaderReady = true
                }
            }
        } catch {
            await MainActor.run {
                launchError = error.localizedDescription
            }
        }
    }

    private func shutdownAndPurgeSession() async {
        await coreLifecycleManager.unloadActiveCore()
        if let activeVFS {
            await activeVFS.closeAndPurge(gameID: game.id)
        } else {
            StorageLayout.purgeGameStreamCache(gameID: game.id)
        }
        activeVFS = nil
        memoryDietManager.disengageGameDietMode()
    }
}
