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
    @Environment(PlayHistoryStore.self) private var history
    @Environment(MilestoneEngine.self) private var milestones
    @Environment(RetroAchievementsAccount.self) private var retroAccount
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    let game: Game

    @State private var playtimeTask: Task<Void, Never>? = nil

    @State private var activeVFS: (any StreamVFSProtocol)? = nil
    @State private var telemetry: VFSTelemetrySnapshot = .empty()
    @State private var coreTelemetry = CoreFrameTelemetry(fps: 0, frameTimeMs: 0, cpuLoadPercent: 0, jitActive: false)
    @State private var telemetryTask: Task<Void, Never>? = nil

    @State private var isHeaderReady: Bool = false
    @State private var showPauseOverlay: Bool = false
    @State private var showQuickSettings: Bool = false
    @State private var showTVSheet: Bool = false
    @State private var hasPhysicalController: Bool = !GCController.controllers().isEmpty
    @State private var forceShowTouchControls: Bool = false
    @State private var ndsHorizontalLayout: Bool = false
    @State private var threeDSLayout: ThreeDSScreenLayout = .stacked
    @State private var threeDSSwapScreens: Bool = false
    @State private var dolphinLayout: DolphinControllerLayout? = nil
    @State private var isRestartingCore: Bool = false
    @State private var saveFeedback: String? = nil
    @State private var launchError: String? = nil
    @State private var gameplay: GameplaySession
    @State private var showSaveStates: Bool = false
    @State private var showCheats: Bool = false
    @State private var showNetplay: Bool = false
    @State private var showGameAchievements: Bool = false

    public init(game: Game) {
        self.game = game
        _gameplay = State(initialValue: GameplaySession(game: game))
    }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if coreLifecycleManager.activeCore is LibretroCoreAdapter {
                activeRenderSurface
                    .opacity(isHeaderReady ? 1 : 0)
                    .allowsHitTesting(isHeaderReady)
            } else if isHeaderReady {
                activeRenderSurface
            }

            if !isHeaderReady {
                headerPrefetchView
            }

            if showPauseOverlay {
                kernelPauseModal
                    .transition(.opacity.combined(with: .scale(scale: 0.97)))
            }
        }
        .overlay(alignment: .top) {
            AchievementToastOverlay()
        }
        .overlay(alignment: .top) {
            if let toast = gameplay.toast {
                Text(toast)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .kernelGlassSurface(cornerRadius: 16, fillOpacity: 0.55, borderOpacity: 0.16)
                    .padding(.top, 56)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                if isHeaderReady, !showPauseOverlay {
                    history.resumeSession()
                }
            case .background:
                history.suspendSession()
            default:
                break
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
        .sheet(isPresented: $showTVSheet) {
            TVCastSheet()
        }
        .sheet(isPresented: $showSaveStates) {
            SaveStateSlotsSheet(session: gameplay) {
                Task { await closePauseOverlay() }
            }
        }
        .sheet(isPresented: $showCheats) {
            CheatsSheet(game: game, onApply: { gameplay.applyCheats() }, isLocked: isHardcoreLocked)
        }
        .sheet(isPresented: $showGameAchievements) {
            InGameAchievementsSheet(game: game)
        }
        .sheet(isPresented: $showNetplay) {
            NetplaySheet(netplay: gameplay.netplay) {
                Task { await closePauseOverlay() }
            }
        }
        .onDisappear {
            ExternalDisplayManager.shared.activeRenderer = nil
            TVStreamServer.shared.stop()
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
            if let skinRep = activeSkinRepresentation {
                skinSurface(skinRep, landscape: skinIsLandscape)
            } else {
                GeometryReader { geo in
                    let isLandscape = geo.size.width > geo.size.height
                    // With a controller and no touch pad, portrait play uses the whole screen
                    // (centered) unless the user keeps the game at the top.
                    let fillsScreen = isLandscape
                        || (!touchControlsVisible && !GameplaySettingsStore.shared.prefs.controllerScreenAtTop)

                    VStack(spacing: 0) {
                        renderContentView
                            .frame(
                                maxWidth: .infinity,
                                maxHeight: fillsScreen ? .infinity : geo.size.height * 0.56
                            )

                        if !fillsScreen {
                            Spacer(minLength: 0)
                        }
                    }
                }

                if touchControlsVisible {
                    TouchControllerOverlay(console: game.console, dolphinLayout: currentDolphinLayout) { event in
                        coreLifecycleManager.activeCore?.sendInput(event)
                    }
                    .ignoresSafeArea()
                }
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

                    if gameplay.isAttached, gameplay.supportsExtras {
                        if gameplay.canUseRewind {
                            Image(systemName: "backward.fill")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(gameplay.rewindActive ? .black : .white.opacity(0.85))
                                .frame(width: 36, height: 36)
                                .background(Circle().fill(gameplay.rewindActive ? Color.white : Color.clear))
                                .kernelGlassSurface(cornerRadius: 18, fillOpacity: 0.35, borderOpacity: 0.14)
                                .contentShape(Circle())
                                .gesture(
                                    DragGesture(minimumDistance: 0)
                                        .onChanged { _ in gameplay.setRewinding(true) }
                                        .onEnded { _ in gameplay.setRewinding(false) }
                                )
                                .accessibilityLabel("Rebobinar (mantener)")
                                .padding(.top, 10)
                        }

                        Button {
                            gameplay.toggleFastForward()
                        } label: {
                            HStack(spacing: 2) {
                                Image(systemName: "forward.fill")
                                if gameplay.fastForwardActive {
                                    Text("×\(GameplaySession.speedLabel(gameplay.fastForwardSpeed))")
                                }
                            }
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(gameplay.fastForwardActive ? .black : .white.opacity(0.85))
                            .frame(minWidth: 36, minHeight: 36)
                            .padding(.horizontal, gameplay.fastForwardActive ? 6 : 0)
                            .background(Capsule().fill(gameplay.fastForwardActive ? Color.white : Color.clear))
                            .kernelGlassSurface(cornerRadius: 18, fillOpacity: 0.35, borderOpacity: 0.14)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Avance rápido")
                        .padding(.top, 10)
                    }

                    if gameplay.isRecording {
                        Button {
                            Task { await gameplay.toggleRecording() }
                        } label: {
                            Image(systemName: "record.circle.fill")
                                .font(.system(size: 15, weight: .bold))
                                .foregroundStyle(KernelTheme.alertRed)
                                .frame(width: 36, height: 36)
                                .kernelGlassSurface(cornerRadius: 18, fillOpacity: 0.35, borderOpacity: 0.14)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Detener grabación")
                        .padding(.top, 10)
                    }

                    if gameplay.isAttached {
                        Button {
                            Task { await gameplay.takeScreenshot() }
                        } label: {
                            Image(systemName: "camera.fill")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white.opacity(0.85))
                                .frame(width: 36, height: 36)
                                .kernelGlassSurface(cornerRadius: 18, fillOpacity: 0.35, borderOpacity: 0.14)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Captura de pantalla")
                        .padding(.top, 10)
                    }

                    if game.console == .threeDS {
                        Button {
                            Task { await applyThreeDSLayout(threeDSLayout.next) }
                        } label: {
                            Image(systemName: threeDSLayout.symbolName)
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white.opacity(0.85))
                                .frame(width: 36, height: 36)
                                .kernelGlassSurface(cornerRadius: 18, fillOpacity: 0.35, borderOpacity: 0.14)
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 10)
                    }

                    if game.console == .wii {
                        Button {
                            Task { await applyDolphinLayout(currentDolphinLayout.next(for: game.console)) }
                        } label: {
                            Image(systemName: currentDolphinLayout.symbolName)
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white.opacity(0.85))
                                .frame(width: 36, height: 36)
                                .kernelGlassSurface(cornerRadius: 18, fillOpacity: 0.35, borderOpacity: 0.14)
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 10)
                    }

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
                usesDirectMetalSurface: libretroAdapter.usesDirectMetalSurface,
                // Wii: touch drives the Wiimote IR pointer (dolphin_ir_mode = 2, RETRO_DEVICE_POINTER).
                pointerInputEnabled: game.console == .nds || game.console == .threeDS || game.console == .wii,
                onLayerAttached: { layer in
                    try? libretroAdapter.attachRenderLayer(layer)
                },
                onPointerEvent: { event in
                    libretroAdapter.sendInput(event)
                }
            )
            .onAppear {
                // TV mode (AirPlay/HDMI): mirror this renderer on the external display.
                ExternalDisplayManager.shared.activeRenderer = libretroAdapter.usesDirectMetalSurface ? nil : libretroAdapter.renderer
            }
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

                if gameplay.isAttached {
                    HStack(spacing: 10) {
                        Text("Efecto de pantalla")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(KernelTheme.secondaryText)
                        Spacer()
                        Picker("Efecto", selection: Binding(
                            get: { GameplaySettingsStore.shared.screenFilter(for: game.console) },
                            set: { gameplay.setScreenFilter($0) }
                        )) {
                            ForEach(ScreenFilter.allCases) { filter in
                                Text(filter.title).tag(filter)
                            }
                        }
                        .pickerStyle(.menu)
                        .tint(.white)
                    }
                }

                if gameplay.isAttached, gameplay.supportsExtras {
                    HStack(spacing: 10) {
                        Text("Avance rápido")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(KernelTheme.secondaryText)
                        Spacer()
                        Picker("Velocidad", selection: Binding(
                            get: { gameplay.fastForwardSpeed },
                            set: { gameplay.setFastForwardSpeed($0) }
                        )) {
                            ForEach(GameplaySettingsStore.speedChoices, id: \.self) { speed in
                                Text("×\(GameplaySession.speedLabel(speed))").tag(speed)
                            }
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 230)
                    }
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

                if game.console == .threeDS {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Disposición pantallas 3DS")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(KernelTheme.secondaryText)
                        Picker("Disposición", selection: Binding(
                            get: { threeDSLayout },
                            set: { newValue in Task { await applyThreeDSLayout(newValue) } }
                        )) {
                            ForEach(ThreeDSScreenLayout.allCases) { layout in
                                Text(layout.title).tag(layout)
                            }
                        }
                        .pickerStyle(.segmented)
                        Toggle(isOn: Binding(
                            get: { threeDSSwapScreens },
                            set: { newValue in Task { await applyThreeDSSwap(newValue) } }
                        )) {
                            Text("Pantalla inferior como principal")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.white)
                        }
                        .tint(.white)
                    }
                }

                if game.console == .wii {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Mando Wii")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(KernelTheme.secondaryText)
                        Picker("Mando", selection: Binding(
                            get: { currentDolphinLayout },
                            set: { newValue in Task { await applyDolphinLayout(newValue) } }
                        )) {
                            ForEach(DolphinControllerLayout.choices(for: game.console)) { layout in
                                Text(layout.title).tag(layout)
                            }
                        }
                        .pickerStyle(.segmented)
                        Text("Toca la pantalla para apuntar con el Wiimote.")
                            .font(.system(size: 10, weight: .regular))
                            .foregroundStyle(KernelTheme.secondaryText)
                    }
                }

                if game.console == .psp {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Resolución interna PSP")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(KernelTheme.secondaryText)
                        Picker("Resolución", selection: pspScaleBinding) {
                            Text("1x · 480×272").tag(1)
                            Text("2x · 960×544").tag(2)
                            Text("3x · 1440×816").tag(3)
                        }
                        .pickerStyle(.segmented)
                        .disabled(isRestartingCore)
                        Text(isRestartingCore
                             ? "Reiniciando núcleo con la nueva resolución…"
                             : "Se aplica reiniciando el núcleo; el progreso se conserva con un estado temporal.")
                            .font(.system(size: 10, weight: .regular))
                            .foregroundStyle(KernelTheme.secondaryText)
                    }
                }

                if let saveFeedback {
                    Text(saveFeedback)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(KernelTheme.readyGreen)
                }

                if let optimizerStatus = GameOptimizer.shared.statusText {
                    Label(optimizerStatus, systemImage: "speedometer")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }

                if settings.autoOptimizeEnabled {
                    Toggle(isOn: liveTuningBinding) {
                        Label("IA ajusta durante la partida", systemImage: "wand.and.stars")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .tint(KernelTheme.readyGreen)
                    .padding(.horizontal, 4)
                }

                if let pending = GameOptimizer.shared.pendingRestartStep {
                    Button {
                        Task { await applyPendingOptimization() }
                    } label: {
                        Label("Aplicar ahora: \(pending.title)", systemImage: "arrow.triangle.2.circlepath")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .buttonStyle(.bordered)
                    .disabled(isRestartingCore)
                }

                if let retroStatus = retroAchievementsStatusText {
                    Label(retroStatus, systemImage: "trophy.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }

                VStack(spacing: 9) {
                    KernelPrimaryPillButton(title: "Reanudar", systemImage: "play.fill") {
                        Task { await closePauseOverlay() }
                    }
                    .frame(maxWidth: .infinity)

                    if isHardcoreLocked {
                        Label("Modo hardcore de RetroAchievements: estados guardados desactivados", systemImage: "lock.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(KernelTheme.warningAmber)
                    } else if gameplay.isAttached {
                        HStack(spacing: 9) {
                            KernelGlassPillButton(title: "Guardado rápido", systemImage: "bolt.fill") {
                                Task {
                                    if await gameplay.save(to: .quick) {
                                        saveFeedback = "Guardado rápido hecho."
                                    }
                                }
                            }

                            KernelGlassPillButton(title: "Cargar rápido", systemImage: "arrow.uturn.backward") {
                                Task {
                                    if await gameplay.load(from: .quick) {
                                        await closePauseOverlay()
                                    }
                                }
                            }
                        }

                        KernelGlassPillButton(title: "Partidas guardadas", systemImage: "square.stack.3d.up.fill") {
                            showSaveStates = true
                        }
                        .frame(maxWidth: .infinity)
                    }

                    if gameplay.isAttached {
                        HStack(spacing: 9) {
                            if gameplay.supportsExtras, !isHardcoreLocked {
                                KernelGlassPillButton(title: "Trucos", systemImage: "wand.and.rays") {
                                    showCheats = true
                                }
                            }

                            if gameplay.supportsExtras {
                                KernelGlassPillButton(
                                    title: gameplay.netplay.isActive ? "En red" : "Red local",
                                    systemImage: "person.2.wave.2.fill"
                                ) {
                                    showNetplay = true
                                }
                            }

                            if gameplay.canRecord || gameplay.isRecording {
                                KernelGlassPillButton(
                                    title: gameplay.isRecording ? "Parar vídeo" : "Grabar vídeo",
                                    systemImage: gameplay.isRecording ? "stop.circle" : "record.circle"
                                ) {
                                    Task {
                                        await gameplay.toggleRecording()
                                        if gameplay.isRecording { await closePauseOverlay() }
                                    }
                                }
                            }
                        }
                    }

                    if gameplay.isAttached, game.console.rcheevosConsoleID != nil {
                        KernelGlassPillButton(title: "Logros del juego", systemImage: "trophy.fill") {
                            showGameAchievements = true
                        }
                        .frame(maxWidth: .infinity)
                    }

                    KernelGlassPillButton(title: "Ajustes de núcleo y caché", systemImage: "slider.horizontal.3") {
                        showQuickSettings = true
                    }
                    .frame(maxWidth: .infinity)

                    KernelGlassPillButton(title: "Ver en la TV", systemImage: "tv") {
                        showTVSheet = true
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

    private var touchControlsVisible: Bool {
        forceShowTouchControls || !(hasPhysicalController && settings.touchControlsAutoHide)
    }

    // MARK: - Controller skins

    private var skinIsLandscape: Bool { verticalSizeClass == .compact }

    /// The imported skin layout for this console and orientation, if any (only with touch controls on).
    private var activeSkinRepresentation: SkinRepresentation? {
        guard touchControlsVisible, let skin = SkinStore.shared.selectedSkin(for: game.console) else { return nil }
        let hasHomeIndicator = (UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first?.keyWindow?.safeAreaInsets.bottom ?? 0) > 0
        return skin.representation(landscape: skinIsLandscape, edgeToEdge: hasHomeIndicator)
    }

    private func skinSurface(_ rep: SkinRepresentation, landscape: Bool) -> some View {
        GeometryReader { geo in
            let screen = rep.screenRect(in: geo.size, landscape: landscape)
            ZStack(alignment: .topLeading) {
                Color.black
                renderContentView
                    .frame(width: screen.width, height: screen.height)
                    .offset(x: screen.minX, y: screen.minY)
                SkinControllerOverlay(
                    representation: rep,
                    console: game.console,
                    onInput: { event in coreLifecycleManager.activeCore?.sendInput(event) },
                    onAction: { action, pressed in handleSkinAction(action, pressed: pressed) }
                )
                .frame(width: geo.size.width, height: geo.size.height)
            }
        }
        .ignoresSafeArea()
    }

    private func handleSkinAction(_ action: SkinAction, pressed: Bool) {
        switch action {
        case .fastForward:
            gameplay.setFastForward(pressed)
        case .rewind:
            gameplay.setRewinding(pressed)
        case .menu:
            if pressed { Task { await openPauseOverlay() } }
        case .toggleFastForward:
            if pressed { gameplay.toggleFastForward() }
        case .quickSave:
            if pressed { Task { _ = await gameplay.save(to: .quick) } }
        case .quickLoad:
            if pressed { Task { _ = await gameplay.load(from: .quick) } }
        case .screenshot:
            if pressed { Task { await gameplay.takeScreenshot() } }
        }
    }

    private func openPauseOverlay() async {
        guard !showPauseOverlay else { return }
        saveFeedback = nil
        gameplay.setRewinding(false)
        if gameplay.fastForwardActive {
            gameplay.setFastForward(false)
        }
        if let activeCore = coreLifecycleManager.activeCore {
            coreTelemetry = activeCore.currentFrameTelemetry()
            await activeCore.pause()
        }
        history.suspendSession()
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
        history.resumeSession()
    }

    /// One-line RetroAchievements session status for the pause menu (nil when no account is linked).
    private var retroAchievementsStatusText: String? {
        let runtime = RetroAchievementsRuntime.shared
        switch runtime.phase {
        case .inactive:
            return nil
        case .identifying:
            return "RetroAchievements: identificando juego…"
        case .loading:
            return "RetroAchievements: cargando logros…"
        case .active(let title):
            let mode = runtime.hardcore ? " · hardcore" : ""
            return "\(title): \(runtime.unlockedCount)/\(runtime.totalCount) logros · \(runtime.pointsUnlocked)/\(runtime.pointsTotal) pts\(mode)"
        case .unavailable(let reason):
            return "RetroAchievements: \(reason)"
        }
    }

    /// RetroAchievements hardcore forbids savestates while a linked account is playing.
    private var isHardcoreLocked: Bool {
        retroAccount.isLoggedIn && retroAccount.hardcoreEnabled
    }

    private func makeSessionVFS() -> any StreamVFSProtocol {
        if game.romUrl.host == "cloud.example.invalid" || game.romUrl.scheme == "kernel-mock" {
            return MockStreamVFS()
        }
        return NativeCloudStreamVFS()
    }

    /// `allowQualityFallback`: when SwanStation (PS1 quality engine) fails to boot, the optimizer
    /// marks it unusable on this device and the launch is retried once with PCSX-ReARMed.
    private func startStreamingSession(allowQualityFallback: Bool = true) async {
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

        var launchedConfig: EmulatorCoreConfiguration?
        do {
            let core = try await coreLifecycleManager.loadCore(for: game.console)
            let auth = catalogService.authCredential(for: game)
            let profile = catalogService.sourceProfile(for: game)
            let vfsConfig = settings.makeVFSConfiguration(for: game, auth: auth, sourceProfile: profile)
            let descriptor = try await vfs.open(game: game, configuration: vfsConfig)
            let coreConfig = settings.makeCoreConfiguration(for: game)
            launchedConfig = coreConfig
            let launchCtx = CoreLaunchContext(
                game: game,
                remoteDescriptor: descriptor,
                streamVFS: vfs,
                configuration: coreConfig
            )
            GameplaySession.applyPreLaunchSettings()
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
            beginPlaytimeTracking()
            if let libretroCore = core as? LibretroCoreAdapter {
                GameOptimizer.shared.beginSession(
                    game: game,
                    core: libretroCore,
                    plan: coreConfig,
                    ps1Choice: settings.ps1EngineChoice,
                    autoOptimize: settings.autoOptimizeEnabled,
                    liveTuning: settings.liveTuningEnabled
                )
                let sessionGame = game
                Task { @MainActor in
                    await RetroAchievementsRuntime.shared.start(game: sessionGame, core: libretroCore)
                }
                Task { @MainActor in
                    await LocalAchievementsRuntime.shared.start(game: sessionGame, core: libretroCore)
                }
                gameplay.attach(core: libretroCore, hardcore: isHardcoreLocked)
                gameplay.onMenuRequest = {
                    Task { await openPauseOverlay() }
                }
            }
        } catch {
            if allowQualityFallback, game.console == .ps1, let launchedConfig, launchedConfig.ps1Engine == .quality {
                GameOptimizer.shared.reportLaunchFailure(game: game, plan: launchedConfig)
                await shutdownAndPurgeSession()
                launchError = nil
                await startStreamingSession(allowQualityFallback: false)
                return
            }
            launchError = error.localizedDescription
        }
    }

    // MARK: - Play time & milestones

    /// Counts play time only while the core is running and checks milestones once a minute.
    private func beginPlaytimeTracking() {
        history.beginSession(for: game)
        playtimeTask?.cancel()
        let titles = [game.id: game.title]
        playtimeTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                if Task.isCancelled { break }
                history.checkpoint()
                milestones.evaluate(history: history, gameTitles: titles)
            }
        }
    }

    private func endPlaytimeTracking() {
        playtimeTask?.cancel()
        playtimeTask = nil
        history.endSession()
        milestones.evaluate(history: history, gameTitles: [game.id: game.title])
    }

    private var pspScaleBinding: Binding<Int> {
        Binding(
            get: { min(max(Int(effectiveResolutionScale.rounded()), 1), 3) },
            set: { newValue in
                let current = min(max(Int(effectiveResolutionScale.rounded()), 1), 3)
                guard newValue != current, !isRestartingCore else { return }
                settings.resolutionScale = Double(newValue)
                if settings.autoOptimizeEnabled {
                    GameOptimizer.shared.pinResolution(Double(newValue), for: game, ps1Choice: settings.ps1EngineChoice)
                }
                Task { await restartCoreForResolutionChange() }
            }
        )
    }

    /// Pause-menu switch for in-game tuning. Turning it off stops the tuner at once; turning it
    /// on takes effect from the next launch (the tuner needs a fresh baseline).
    private var liveTuningBinding: Binding<Bool> {
        Binding(
            get: { settings.liveTuningEnabled },
            set: { enabled in
                settings.liveTuningEnabled = enabled
                if !enabled {
                    GameOptimizer.shared.stopLiveTuning()
                }
            }
        )
    }

    /// Scale the running core launched with (the optimizer's rung when auto mode is on).
    private var effectiveResolutionScale: Double {
        if settings.autoOptimizeEnabled, let step = GameOptimizer.shared.activeStep {
            return step.resolutionScale
        }
        return settings.resolutionScale
    }

    /// Restarts on the lighter rung the optimizer queued. A PS1 engine switch can't reuse the
    /// save state (different core), so progress is only carried when the engine stays the same.
    private func applyPendingOptimization() async {
        guard let pending = GameOptimizer.shared.pendingRestartStep else { return }
        let sameEngine = pending.ps1Engine == GameOptimizer.shared.activeStep?.ps1Engine
        GameOptimizer.shared.clearPendingRestart()
        await restartCoreForResolutionChange(carryState: game.console != .ps1 || sameEngine)
    }

    /// PPSSPP sizes its Vulkan render targets at context creation, so a new internal resolution
    /// needs a fresh core instance. Progress is carried over with a temporary save state.
    private func restartCoreForResolutionChange(carryState carry: Bool = true) async {
        isRestartingCore = true
        defer { isRestartingCore = false }

        let carryState = StorageLayout.savesDirectory(console: game.console, gameID: game.id)
            .appendingPathComponent("resolution_restart.state", isDirectory: false)
        var hasCarryState = false
        if carry, let core = coreLifecycleManager.activeCore {
            hasCarryState = (try? await core.saveState(to: carryState)) != nil
        }

        await shutdownAndPurgeSession()
        withAnimation(.easeInOut(duration: 0.2)) {
            isHeaderReady = false
            showPauseOverlay = false
        }
        launchError = nil
        await startStreamingSession()

        if hasCarryState, launchError == nil, let core = coreLifecycleManager.activeCore {
            try? await core.loadState(from: carryState)
        }
        try? FileManager.default.removeItem(at: carryState)
    }

    private func applyThreeDSLayout(_ layout: ThreeDSScreenLayout) async {
        threeDSLayout = layout
        await coreLifecycleManager.activeCore?.setCoreOption(
            key: "citra_layout_option",
            value: layout.coreValue
        )
    }

    private var currentDolphinLayout: DolphinControllerLayout {
        dolphinLayout ?? DolphinControllerLayout.defaultLayout(for: game.console)
    }

    /// Wii only: swaps the emulated controller live; the core re-reads
    /// `dolphin_wiimote_default_device` on the next variable update.
    private func applyDolphinLayout(_ layout: DolphinControllerLayout) async {
        dolphinLayout = layout
        guard game.console == .wii else { return }
        await coreLifecycleManager.activeCore?.setCoreOption(
            key: "dolphin_wiimote_default_device",
            value: layout.wiiDeviceOptionValue
        )
    }

    private func applyThreeDSSwap(_ swapped: Bool) async {
        threeDSSwapScreens = swapped
        await coreLifecycleManager.activeCore?.setCoreOption(
            key: "citra_swap_screen",
            value: swapped ? "Bottom" : "Top"
        )
    }

    private func toggleNDSScreenLayout() async {
        ndsHorizontalLayout.toggle()
        // melonDS DS layout values (`melonds_screen_layout1`).
        let layoutValue = ndsHorizontalLayout ? "left-right" : "top-bottom"
        await coreLifecycleManager.activeCore?.setCoreOption(
            key: "melonds_screen_layout1",
            value: layoutValue
        )
    }

    private func shutdownAndPurgeSession() async {
        ExternalDisplayManager.shared.activeRenderer = nil
        TVStreamServer.shared.stop()
        telemetryTask?.cancel()
        telemetryTask = nil
        endPlaytimeTracking()
        await gameplay.detach()
        RetroAchievementsRuntime.shared.stop()
        LocalAchievementsRuntime.shared.stop()
        GameOptimizer.shared.endSession()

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

/// Azahar dual-screen layouts (`citra_layout_option`), applied live: the core re-reads its
/// options on RETRO_ENVIRONMENT_GET_VARIABLE_UPDATE and rebuilds the framebuffer layout.
enum ThreeDSScreenLayout: String, CaseIterable, Identifiable {
    case stacked
    case sideBySide
    case largeSmall
    case single

    var id: String { rawValue }

    var coreValue: String {
        switch self {
        case .stacked: return "default"
        case .sideBySide: return "side_by_side"
        case .largeSmall: return "large_screen"
        case .single: return "single_screen"
        }
    }

    var title: String {
        switch self {
        case .stacked: return "Vertical"
        case .sideBySide: return "Lado a lado"
        case .largeSmall: return "Grande+peq."
        case .single: return "Una"
        }
    }

    var symbolName: String {
        switch self {
        case .stacked: return "rectangle.split.1x2"
        case .sideBySide: return "rectangle.split.2x1"
        case .largeSmall: return "rectangle.inset.topright.filled"
        case .single: return "rectangle"
        }
    }

    var next: ThreeDSScreenLayout {
        let all = Self.allCases
        let index = all.firstIndex(of: self) ?? 0
        return all[(index + 1) % all.count]
    }
}
