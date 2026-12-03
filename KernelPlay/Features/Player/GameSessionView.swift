import GameController
import SwiftUI

/// Fullscreen "invisible launch" session view:
/// - Prefetches initial header blocks (~32–48 MB) with minimal MB/s & progress indicator
/// - Mounts live `CAMetalLayer` rendering (`MetalVideoSurfaceView`) with aspect-ratio & Nearest/Bilinear scaling
/// - Automatically hides multi-touch translucent controls when a physical MFi/Bluetooth controller is connected
/// - Presents the Kernel-style translucent pause modal with Save/Load States, video filter toggle, live VFS/FPS telemetry, and 0-byte exit purge
@MainActor
public struct GameSessionView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppSettingsStore.self) private var settings
    @Environment(CatalogService.self) private var catalogService
    @Environment(CoreLifecycleManager.self) private var coreLifecycleManager
    @Environment(MemoryDietManager.self) private var memoryDietManager

    let game: Game

    @State private var activeVFS: (any StreamVFSProtocol)? = nil
    @State private var telemetry: VFSTelemetrySnapshot = .empty()
    @State private var coreTelemetry = CoreFrameTelemetry(fps: 0, frameTimeMs: 0, cpuLoadPercent: 0, jitActive: false)
    @State private var telemetryTask: Task<Void, Never>? = nil

    @State private var isHeaderReady: Bool = false
    @State private var showPauseOverlay: Bool = false
    @State private var showQuickSettings: Bool = false
    @State private var hasPhysicalController: Bool = !GCController.controllers().isEmpty
    @State private var forceShowTouchControls: Bool = false
    @State private var ndsHorizontalLayout: Bool = false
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
        .onChange(of: settings.videoFilterNearest) { _, isNearest in
            coreLifecycleManager.activeCore?.setVideoFilterNearest(isNearest)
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
                    Text(telemetry.retryWaitStatus ?? "Precargando cabecera en streaming · \(telemetry.downloadSpeedFormatted)")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(telemetry.retryWaitStatus != nil ? KernelTheme.warningAmber : KernelTheme.secondaryText)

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
            GeometryReader { geo in
                let isLandscape = geo.size.width > geo.size.height

                VStack(spacing: 0) {
                    renderContentView
                        .frame(
                            maxWidth: .infinity,
                            maxHeight: isLandscape ? .infinity : geo.size.height * 0.56
                        )

                    if !isLandscape {
                        Spacer(minLength: 0)
                    }
                }
            }

            if forceShowTouchControls || !(hasPhysicalController && settings.touchControlsAutoHide) {
                TouchControllerOverlay(console: game.console) { event in
                    coreLifecycleManager.activeCore?.sendInput(event)
                }
                .ignoresSafeArea()
            }

            // Discrete floating Kernel pause trigger & quick NDS screen orientation button
            VStack {
                HStack(spacing: 10) {
                    if let waitStatus = telemetry.retryWaitStatus {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                            Text(waitStatus)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .kernelGlassSurface(cornerRadius: 16, fillOpacity: 0.48, borderOpacity: 0.16)
                        .padding(.top, 10)
                        .padding(.leading, 14)
                    }

                    Spacer()

                    if game.console == .nds {
                        Button {
                            Task { await toggleNDSScreenLayout() }
                        } label: {
                            Image(systemName: ndsHorizontalLayout ? "rectangle.split.2x1" : "rectangle.split.1x2")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white.opacity(0.85))
                                .frame(width: 36, height: 36)
                                .kernelGlassSurface(cornerRadius: 18, fillOpacity: 0.35, borderOpacity: 0.14)
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 10)
                    }

                    Button {
                        Task { await openPauseOverlay() }
                    } label: {
                        Image(systemName: "pause.fill")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(width: 36, height: 36)
                            .kernelGlassSurface(cornerRadius: 18, fillOpacity: 0.35, borderOpacity: 0.14)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 10)
                    .padding(.trailing, 14)
                }
                Spacer()
            }
        }
    }

    @ViewBuilder
    private var renderContentView: some View {
        if let libretroAdapter = coreLifecycleManager.activeCore as? LibretroCoreAdapter {
            MetalVideoSurfaceView(
                renderer: libretroAdapter.renderer,
                pointerInputEnabled: game.console == .nds,
                onPointerEvent: { event in
                    libretroAdapter.sendInput(event)
                }
            )
        } else {
            ZStack {
                LinearGradient(
                    colors: [
                        Color(red: 0.04, green: 0.05, blue: 0.08),
                        Color.black
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )

                VStack(spacing: 10) {
                    Image(systemName: game.consoleSpec.symbolName)
                        .font(.system(size: 40, weight: .light))
                        .foregroundStyle(.white.opacity(0.45))

                    Text(game.consoleSpec.targetCoreName)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))

                    Text("Cabecera pineada en caché circular")
                        .font(.system(size: 13))
                        .foregroundStyle(KernelTheme.secondaryText)
                }
            }
        }
    }

    // MARK: - Kernel Pause Modal with Live VFS Telemetry, Save States & Filter

    private var kernelPauseModal: some View {
        ZStack {
            Color.black.opacity(0.64)
                .ignoresSafeArea()
                .onTapGesture {
                    Task { await closePauseOverlay() }
                }

            VStack(alignment: .leading, spacing: 15) {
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

                // Real-time streaming + core telemetry grid
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 9) {
                    telemetryCell(title: "Caché circular", value: telemetry.cacheUsageFormatted)
                    telemetryCell(
                        title: "Aciertos / Fallos",
                        value: "\(Int(telemetry.cacheHitRate * 100))% (\(telemetry.cacheHits)/\(telemetry.cacheMisses))"
                    )
                    telemetryCell(
                        title: "Red · FPS",
                        value: "\(telemetry.downloadSpeedFormatted) · \(String(format: "%.1f", coreTelemetry.fps))"
                    )
                    telemetryCell(title: "RAM física", value: telemetry.appRAMFormatted)
                }

                // Video filter selector (Nearest sharp vs Bilinear smooth)
                HStack(spacing: 10) {
                    Text("Filtro de vídeo")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(KernelTheme.secondaryText)
                    Spacer()
                    Picker(
                        "Filtro",
                        selection: Binding(
                            get: { settings.videoFilterNearest },
                            set: { settings.videoFilterNearest = $0 }
                        )
                    ) {
                        Text("Nítido (Nearest)").tag(true)
                        Text("Suave (Bilinear)").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 230)
                }

                // Touch controls manual override
                HStack {
                    Label(
                        hasPhysicalController ? "Mando físico conectado" : "Controles en pantalla",
                        systemImage: hasPhysicalController ? "gamecontroller.fill" : "hand.tap"
                    )
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(hasPhysicalController ? KernelTheme.readyGreen : KernelTheme.secondaryText)
                    Spacer()
                    Toggle("Mostrar táctil", isOn: $forceShowTouchControls)
                        .labelsHidden()
                        .tint(.white)
                }

                if game.console == .nds {
                    HStack {
                        Text("Disposición pantallas NDS")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(KernelTheme.secondaryText)
                        Spacer()
                        Button(ndsHorizontalLayout ? "Horizontal (L/R)" : "Vertical (Top/Bottom)") {
                            Task { await toggleNDSScreenLayout() }
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.white.opacity(0.12)))
                    }
                }

                if let saveFeedback {
                    Text(saveFeedback)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(KernelTheme.readyGreen)
                }

                VStack(spacing: 9) {
                    KernelPrimaryPillButton(title: "Reanudar", systemImage: "play.fill") {
                        Task { await closePauseOverlay() }
                    }
                    .frame(maxWidth: .infinity)

                    HStack(spacing: 9) {
                        KernelGlassPillButton(title: "Guardar (Slot 1)", systemImage: "square.and.arrow.down") {
                            Task { await saveStateSlot1() }
                        }

                        KernelGlassPillButton(title: "Cargar (Slot 1)", systemImage: "square.and.arrow.up") {
                            Task { await loadStateSlot1() }
                        }
                    }

                    KernelGlassPillButton(title: "Ajustes de núcleo y caché", systemImage: "slider.horizontal.3") {
                        showQuickSettings = true
                    }
                    .frame(maxWidth: .infinity)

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
            .padding(18)
            .frame(maxWidth: 420)
            .kernelGlassSurface(cornerRadius: 24, fillOpacity: 0.42, borderOpacity: 0.14)
            .padding(.horizontal, 20)
        }
    }

    private func telemetryCell(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(KernelTheme.secondaryText)
            Text(value)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(9)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.06)))
    }

    // MARK: - Pause / Save States / Streaming Session Lifecycle

    private var saveStateSlot1URL: URL {
        StorageLayout
            .savesDirectory(console: game.console, gameID: game.id)
            .appendingPathComponent("state_slot1.state", isDirectory: false)
    }

    private func openPauseOverlay() async {
        saveFeedback = nil
        if let activeCore = coreLifecycleManager.activeCore {
            coreTelemetry = activeCore.currentFrameTelemetry()
            await activeCore.pause()
        }
        if let activeVFS {
            telemetry = await activeVFS.currentTelemetry()
        }
        withAnimation(.easeInOut(duration: 0.2)) {
            showPauseOverlay = true
        }
    }

    private func closePauseOverlay() async {
        withAnimation(.easeInOut(duration: 0.2)) {
            showPauseOverlay = false
        }
        await coreLifecycleManager.activeCore?.resume()
    }

    private func saveStateSlot1() async {
        guard let core = coreLifecycleManager.activeCore else { return }
        do {
            try await core.saveState(to: saveStateSlot1URL)
            saveFeedback = "Estado Slot 1 guardado en Documents/Saves/\(game.console.rawValue)/"
        } catch {
            saveFeedback = error.localizedDescription
        }
    }

    private func loadStateSlot1() async {
        guard let core = coreLifecycleManager.activeCore else { return }
        do {
            try await core.loadState(from: saveStateSlot1URL)
            saveFeedback = "Estado Slot 1 cargado."
            await closePauseOverlay()
        } catch {
            saveFeedback = error.localizedDescription
        }
    }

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

        telemetryTask?.cancel()
        telemetryTask = Task {
            for await snap in vfs.telemetryUpdates {
                if Task.isCancelled { break }
                let coreSnap = coreLifecycleManager.activeCore?.currentFrameTelemetry()
                await MainActor.run {
                    self.telemetry = snap
                    if let coreSnap {
                        self.coreTelemetry = coreSnap
                    }
                }
            }
        }

        do {
            let core = try await coreLifecycleManager.loadCore(for: game.console)
            let auth = catalogService.authCredential(for: game)
            let profile = catalogService.sourceProfile(for: game)
            let vfsConfig = settings.makeVFSConfiguration(for: game, auth: auth, sourceProfile: profile)
            let descriptor = try await vfs.open(game: game, configuration: vfsConfig)
            let coreConfig = settings.makeCoreConfiguration(for: game)
            let launchCtx = CoreLaunchContext(
                game: game,
                remoteDescriptor: descriptor,
                streamVFS: vfs,
                configuration: coreConfig
            )
            try await core.prepare(context: launchCtx)
            core.setVideoFilterNearest(settings.videoFilterNearest)

            let prefetchTarget = min(
                descriptor.totalSizeBytes,
                vfsConfig.headerPrefetchBytes > 0 ? vfsConfig.headerPrefetchBytes : 32 * 1024 * 1024
            )
            try await vfs.prefetchHeader(bytes: prefetchTarget)
            try await core.start()

            withAnimation(.easeInOut(duration: 0.25)) {
                isHeaderReady = true
            }
        } catch {
            launchError = error.localizedDescription
        }
    }

    private func toggleNDSScreenLayout() async {
        ndsHorizontalLayout.toggle()
        let layoutValue = ndsHorizontalLayout ? "Left/Right" : "Top/Bottom"
        await coreLifecycleManager.activeCore?.setCoreOption(
            key: "melonds_screen_layout",
            value: layoutValue
        )
    }

    private func shutdownAndPurgeSession() async {
        telemetryTask?.cancel()
        telemetryTask = nil

        if let activeCore = coreLifecycleManager.activeCore {
            await activeCore.saveSRAM()
        }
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
