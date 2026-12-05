import CCloudStreamVFS
import CCoreAdapters
import Foundation
import QuartzCore
import UIKit

private final class SwiftStreamFallbackBox: @unchecked Sendable {
    let vfs: any StreamVFSProtocol
    let totalSize: Int64
    let blockSize: UInt32

    init(vfs: any StreamVFSProtocol, totalSize: Int64, blockSize: UInt32) {
        self.vfs = vfs
        self.totalSize = totalSize
        self.blockSize = blockSize
    }
}

private struct SendableCorePointer: @unchecked Sendable {
    let fn: KPCreateEmulatorCoreFn
}

private struct SendableCoreVTable: @unchecked Sendable {
    let vtable: KPEmulatorCoreVTable
}

private struct SendableVTableBox: @unchecked Sendable {
    let vtable: CSStreamVTable
}

public final class LibretroCoreAdapter: EmulatorCoreProtocol, @unchecked Sendable {
    public let capabilities: EmulatorCoreCapabilities
    public let renderer: MetalVideoRenderer
    public let audioOutput: CoreAudioOutput
    public let inputManager: ControllerInputManager

    private let stateLock = NSLock()
    private var _lifecycleState: EmulatorLifecycleState = .idle
    public var lifecycleState: EmulatorLifecycleState {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _lifecycleState
    }

    private let entryFnBox: SendableCorePointer
    private var context: CoreLaunchContext?
    private weak var attachedMetalLayer: CAMetalLayer?
    private var coreVTableBox: SendableCoreVTable?
    private var fallbackStreamBoxUnmanaged: Unmanaged<SwiftStreamFallbackBox>?
    /// `kp_core_achievement_hooks` from the core framework (nil when the core does not export it).
    private let achievementHooks: KPCoreAchievementHooks?
    /// `kp_core_extras` (speed, rewind, run-ahead, cheats, rumble, in-memory states). nil when absent.
    private let coreExtras: KPCoreExtras?
    /// ROM stream kept for the RetroAchievements hash while the core runs.
    private var achievementStreamVTable: CSStreamVTable?

    private var nominalFPS: Double = 60.0
    private var autoSaveTask: Task<Void, Never>?
    private var appObservers: [NSObjectProtocol] = []
    /// True while the core is paused because the app is inactive or in the background (not by
    /// the player). Guarded by `stateLock`.
    private var _systemSuspended = false
    /// Serialises the system pause/resume calls so a quick inactive → active bounce cannot run
    /// the resume before the pause.
    private let systemControlQueue = DispatchQueue(label: "com.kernelplay.core-system-control", qos: .userInitiated)

    public init(
        spec: ConsoleSpec,
        entryPoint: KPCreateEmulatorCoreFn,
        achievementHooks: KPCoreAchievementHooks? = nil,
        coreExtras: KPCoreExtras? = nil,
        initialNearestFilter: Bool = true
    ) {
        self.capabilities = EmulatorCoreCapabilities(spec: spec)
        self.entryFnBox = SendableCorePointer(fn: entryPoint)
        self.achievementHooks = achievementHooks
        self.coreExtras = coreExtras
        self.renderer = MetalVideoRenderer(useNearestFilter: initialNearestFilter)
        self.audioOutput = CoreAudioOutput(capacityFrames: 8192, initialSourceRate: 44_100.0)
        self.inputManager = ControllerInputManager()
    }

    deinit {
        for observer in appObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        fallbackStreamBoxUnmanaged?.release()
    }

    public func prepare(context: CoreLaunchContext) async throws {
        setState(.preparingHeader(progress: 0.0))
        stateLock.lock()
        self.context = context
        stateLock.unlock()
    }

    public var usesDirectMetalSurface: Bool {
        capabilities.supportedConsoles.contains { $0 == .gamecube || $0 == .wii || $0 == .switch }
    }

    @MainActor
    public func attachRenderLayer(_ metalLayer: CAMetalLayer) throws {
        stateLock.lock()
        self.attachedMetalLayer = metalLayer
        let existingVTable = coreVTableBox?.vtable
        stateLock.unlock()

        if !usesDirectMetalSurface {
            renderer.attach(layer: metalLayer)
        }
        if let existingVTable, let instance = existingVTable.instance, let attachFn = existingVTable.attach_metal_layer {
            _ = attachFn(instance, Unmanaged.passUnretained(metalLayer).toOpaque())
        }
    }

    public func start() async throws {
        if usesDirectMetalSurface {
            for _ in 0..<25 {
                stateLock.lock()
                let hasLayer = attachedMetalLayer != nil
                stateLock.unlock()
                if hasLayer { break }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }

        stateLock.lock()
        let launchContext = self.context
        let metalLayerPtr: UnsafeMutableRawPointer? = attachedMetalLayer.map {
            Unmanaged.passUnretained($0).toOpaque()
        }
        stateLock.unlock()

        guard let launchContext else {
            throw EmulatorCoreError.coreNotPrepared
        }

        let ps1Engine = launchContext.configuration.ps1Engine
        guard let subCoreBinaryURL = Self.subCoreBinaryURL(for: launchContext.game.console, ps1Engine: ps1Engine),
              FileManager.default.fileExists(atPath: subCoreBinaryURL.path) else {
            throw EmulatorCoreError.dynamicFrameworkLoadFailed(
                framework: Self.subCoreFrameworkName(for: launchContext.game.console, ps1Engine: ps1Engine),
                reason: "El framework del sub-núcleo no está embebido en Payload/KernelPlay.app/Frameworks."
            )
        }

        let streamVTableBox = await resolveStreamVTable(for: launchContext)
        stateLock.lock()
        achievementStreamVTable = streamVTableBox.vtable
        stateLock.unlock()
        let savesDir = launchContext.configuration.savesDirectory
        let systemDir = launchContext.configuration.systemFilesDirectory
        let fallbackSystemDir = StorageLayout.documentsRoot.appendingPathComponent("System", isDirectory: true)
        let shaderDir = launchContext.configuration.shaderCacheDirectory
        try? FileManager.default.createDirectory(at: savesDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: systemDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: fallbackSystemDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: shaderDir, withIntermediateDirectories: true)
        if launchContext.game.console == .psp {
            Self.installPPSSPPAssetsIfNeeded(into: systemDir)
        }
        if launchContext.game.console == .gamecube || launchContext.game.console == .wii {
            Self.installDolphinAssetsIfNeeded(into: systemDir)
        }
        if launchContext.game.console == .threeDS {
            Self.syncAzaharSysdata(
                from: [systemDir, fallbackSystemDir.appendingPathComponent("3ds", isDirectory: true)],
                savesDir: savesDir
            )
        }

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let entryFn = self.entryFnBox.fn

        let createResult: (Int32, SendableCoreVTable?) = await Task.detached(priority: .userInitiated) {
            var vtable = KPEmulatorCoreVTable()
            let code: Int32 = subCoreBinaryURL.path.withCString { corePathC in
                launchContext.game.id.withCString { gameIdC in
                    launchContext.game.fileExtension.withCString { extC in
                        savesDir.path.withCString { savesC in
                            systemDir.path.withCString { sysC in
                                fallbackSystemDir.path.withCString { fallbackSysC in
                                    shaderDir.path.withCString { shaderC in
                                        var params = KPCoreInitParams(
                                            abi_version: KERNEL_CORE_ABI_VERSION,
                                            rom_stream: streamVTableBox.vtable,
                                            core_library_path: corePathC,
                                            game_id: gameIdC,
                                            rom_format: extC,
                                            saves_dir: savesC,
                                            system_files_dir: sysC,
                                            fallback_system_dir: fallbackSysC,
                                            shader_cache_dir: shaderC,
                                            metal_layer: metalLayerPtr,
                                            resolution_scale: launchContext.configuration.resolutionScale,
                                            callback_context: selfPtr,
                                            on_video_frame: { ctx, data, width, height, pitch, pixelFmt, aspect in
                                                guard let ctx, let data else { return }
                                                let adapter = Unmanaged<LibretroCoreAdapter>.fromOpaque(ctx).takeUnretainedValue()
                                                if aspect > 0.05 {
                                                    adapter.renderer.updateAspectRatio(Float(aspect))
                                                }
                                                adapter.renderer.renderFrame(
                                                    data: data,
                                                    width: Int(width),
                                                    height: Int(height),
                                                    pitch: pitch,
                                                    pixelFormat: pixelFmt
                                                )
                                            },
                                            on_audio_samples: { ctx, frames, count in
                                                guard let ctx, let frames, count > 0 else { return count }
                                                let adapter = Unmanaged<LibretroCoreAdapter>.fromOpaque(ctx).takeUnretainedValue()
                                                adapter.audioOutput.pushSamples(frames, frameCount: count)
                                                return count
                                            },
                                            on_av_info: { ctx, fps, sampleRate, _, _, aspect in
                                                guard let ctx else { return }
                                                let adapter = Unmanaged<LibretroCoreAdapter>.fromOpaque(ctx).takeUnretainedValue()
                                                adapter.stateLock.lock()
                                                if fps > 1.0 {
                                                    adapter.nominalFPS = fps
                                                }
                                                adapter.stateLock.unlock()
                                                if aspect > 0.05 {
                                                    adapter.renderer.updateAspectRatio(Float(aspect))
                                                }
                                                if sampleRate > 1000.0 {
                                                    adapter.audioOutput.setSourceSampleRate(sampleRate)
                                                }
                                            },
                                            on_input_poll: { ctx in
                                                guard let ctx else { return }
                                                let adapter = Unmanaged<LibretroCoreAdapter>.fromOpaque(ctx).takeUnretainedValue()
                                                adapter.inputManager.pollPhysicalControllers()
                                            },
                                            on_input_state: { ctx, port, device, index, id in
                                                guard let ctx else { return 0 }
                                                let adapter = Unmanaged<LibretroCoreAdapter>.fromOpaque(ctx).takeUnretainedValue()
                                                return adapter.inputManager.readInputState(
                                                    port: port,
                                                    device: device,
                                                    index: index,
                                                    id: id
                                                )
                                            }
                                        )
                                        return entryFn(&params, &vtable)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            return (code, code == 0 ? SendableCoreVTable(vtable: vtable) : nil)
        }.value

        guard createResult.0 == 0, let createdBox = createResult.1 else {
            throw EmulatorCoreError.dynamicFrameworkLoadFailed(
                framework: capabilities.frameworkName,
                reason: "kp_create_emulator_core devolvió error \(createResult.0)."
            )
        }

        stateLock.lock()
        self.coreVTableBox = createdBox
        stateLock.unlock()

        // Optimizer/per-game overrides: the host seeded its curated defaults during create and the
        // ROM is only loaded by start(), so the core reads these values on its first GET_VARIABLE.
        for (key, value) in launchContext.configuration.coreOptionOverrides.sorted(by: { $0.key < $1.key }) {
            await setCoreOption(key: key, value: value)
        }

        if !usesDirectMetalSurface {
            renderer.setPaused(false)
        }
        audioOutput.start()

        let startCode: Int32 = await Task.detached(priority: .userInitiated) {
            guard let instance = createdBox.vtable.instance, let startFn = createdBox.vtable.start else {
                return -1
            }
            return startFn(instance)
        }.value

        if startCode != 0 {
            audioOutput.stop()
            renderer.teardown()
            await Task.detached(priority: .userInitiated) {
                if let instance = createdBox.vtable.instance {
                    createdBox.vtable.destroy?(instance)
                }
            }.value
            stateLock.lock()
            self.coreVTableBox = nil
            stateLock.unlock()
            let knownReason = Self.startFailureReason(code: startCode, console: launchContext.game.console)
            setState(.failed(knownReason ?? "Error al iniciar la ROM en el núcleo (código \(startCode))."))
            throw EmulatorCoreError.dynamicFrameworkLoadFailed(
                framework: Self.subCoreFrameworkName(for: launchContext.game.console, ps1Engine: ps1Engine),
                reason: knownReason ?? "El núcleo no pudo iniciar la ROM (código \(startCode)). Verifica formato de ROM o archivos del sistema."
            )
        }

        stateLock.lock()
        _systemSuspended = false
        stateLock.unlock()
        setState(.running)
        startMaintenanceTasks()
        // Launched while the app was already inactive (e.g. Siri or a system alert on screen):
        // apply the system pause now, as the resign notification fired before the observers.
        if await MainActor.run(body: { UIApplication.shared.applicationState != .active }) {
            suspendForSystem()
        }
    }

    public func pause() async {
        setState(.paused)
        renderer.setPaused(true)
        audioOutput.pause()

        stateLock.lock()
        let box = coreVTableBox
        stateLock.unlock()

        if let box, let instance = box.vtable.instance {
            await Task.detached(priority: .userInitiated) {
                box.vtable.pause?(instance)
            }.value
        }
    }

    public func resume() async {
        stateLock.lock()
        let box = coreVTableBox
        stateLock.unlock()

        renderer.setPaused(false)
        audioOutput.resume()

        if let box, let instance = box.vtable.instance {
            await Task.detached(priority: .userInitiated) {
                box.vtable.resume?(instance)
            }.value
        }
        setState(.running)
    }

    public func stop() async {
        // rcheevos reads core memory every frame: unhook it before the core goes away.
        kp_ra_detach_core()
        extrasHandlerLock.lock()
        rumbleHandler = nil
        preFrameHandler = nil
        extrasHandlerLock.unlock()
        setState(.stopping)
        stopMaintenanceTasks()

        renderer.setPaused(true)
        audioOutput.stop()
        inputManager.reset()

        stateLock.lock()
        let box = coreVTableBox
        self.coreVTableBox = nil
        _systemSuspended = false
        let retainedFallback = fallbackStreamBoxUnmanaged
        self.fallbackStreamBoxUnmanaged = nil
        self.achievementStreamVTable = nil
        stateLock.unlock()

        if let box, let instance = box.vtable.instance {
            await Task.detached(priority: .userInitiated) {
                box.vtable.stop?(instance)
                box.vtable.destroy?(instance)
            }.value
        }

        retainedFallback?.release()
        renderer.teardown()
        setState(.idle)
    }

    public func saveState(to fileURL: URL) async throws {
        stateLock.lock()
        let box = coreVTableBox
        stateLock.unlock()
        guard let box, let instance = box.vtable.instance, let saveFn = box.vtable.save_state else {
            throw EmulatorCoreError.coreNotPrepared
        }
        let status = await Task.detached(priority: .userInitiated) {
            fileURL.path.withCString { pathC in
                saveFn(instance, pathC)
            }
        }.value
        if status != 0 {
            throw EmulatorCoreError.dynamicFrameworkLoadFailed(
                framework: capabilities.frameworkName,
                reason: "No se pudo guardar el estado rápido (código \(status))."
            )
        }
    }

    public func loadState(from fileURL: URL) async throws {
        stateLock.lock()
        let box = coreVTableBox
        stateLock.unlock()
        guard let box, let instance = box.vtable.instance, let loadFn = box.vtable.load_state else {
            throw EmulatorCoreError.coreNotPrepared
        }
        let status = await Task.detached(priority: .userInitiated) {
            fileURL.path.withCString { pathC in
                loadFn(instance, pathC)
            }
        }.value
        if status != 0 {
            throw EmulatorCoreError.dynamicFrameworkLoadFailed(
                framework: capabilities.frameworkName,
                reason: "No existe un estado guardado válido o es incompatible (código \(status))."
            )
        }
    }

    public func saveSRAM() async {
        stateLock.lock()
        let box = coreVTableBox
        stateLock.unlock()
        guard let box, let instance = box.vtable.instance, let sramFn = box.vtable.save_sram else {
            return
        }
        await Task.detached(priority: .utility) {
            _ = sramFn(instance)
        }.value
    }

    // MARK: - RetroAchievements

    /// True when the core framework exposes its memory to rcheevos.
    public var supportsRetroAchievements: Bool { achievementHooks != nil }

    /// Maps the running core's memory for `consoleID` (RA console id) and hooks rc_client into
    /// every emulated frame. Returns 0 on success.
    public func attachRetroAchievements(consoleID: UInt32) -> Int32 {
        stateLock.lock()
        let instance = coreVTableBox?.vtable.instance
        stateLock.unlock()
        guard var hooks = achievementHooks, let instance else { return -1 }
        return withUnsafePointer(to: &hooks) { hooksPtr in
            kp_ra_attach_core(UnsafeMutableRawPointer(instance), UnsafeRawPointer(hooksPtr), consoleID)
        }
    }

    /// Maps the running core's memory for local achievement packs (shared with RetroAchievements
    /// when both run). Returns 0 on success, -2 while the core has no readable memory yet.
    public func attachLocalAchievements(consoleID: UInt32) -> Int32 {
        stateLock.lock()
        let instance = coreVTableBox?.vtable.instance
        stateLock.unlock()
        guard var hooks = achievementHooks, let instance else { return -1 }
        return withUnsafePointer(to: &hooks) { hooksPtr in
            kp_local_ach_attach_core(UnsafeMutableRawPointer(instance), UnsafeRawPointer(hooksPtr), consoleID)
        }
    }

    /// RetroAchievements hash of the ROM, read through the same CloudStream used by the core.
    public func retroAchievementsHash(consoleID: UInt32, fileExtension: String) async -> String? {
        stateLock.lock()
        let stream = achievementStreamVTable.map { SendableVTableBox(vtable: $0) }
        stateLock.unlock()
        guard let stream else { return nil }
        let virtualPath = "kernelplay-rom." + fileExtension.lowercased()
        return await Task.detached(priority: .utility) {
            var vtable = stream.vtable
            var hash = [CChar](repeating: 0, count: 33)
            let ok: Int32 = withUnsafePointer(to: &vtable) { vtablePtr in
                virtualPath.withCString { pathC in
                    kp_ra_hash_rom(UnsafeRawPointer(vtablePtr), pathC, consoleID, &hash)
                }
            }
            return ok == 1 ? String(cString: hash) : nil
        }.value
    }

    // MARK: - Gameplay extras (kp_core_extras)

    /// True when the core framework exports `kp_core_extras` (libretro host cores).
    public var supportsExtras: Bool { coreExtras != nil }

    private func extrasInstance() -> KPEmulatorCoreHandle? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return coreVTableBox?.vtable.instance
    }

    /// 1.0 normal, >1 fast-forward, <1 slow motion.
    public func setSpeed(_ multiplier: Double) {
        guard let fn = coreExtras?.set_speed, let instance = extrasInstance() else { return }
        fn(instance, multiplier)
    }

    /// Returns false when the core cannot rewind (no serialization or states too large).
    @discardableResult
    public func setRewindEnabled(_ enabled: Bool, bufferMB: UInt32 = 64) -> Bool {
        guard let fn = coreExtras?.set_rewind_enabled, let instance = extrasInstance() else { return false }
        return fn(instance, enabled ? 1 : 0, bufferMB) == 0
    }

    public func setRewinding(_ active: Bool) {
        guard let fn = coreExtras?.set_rewinding, let instance = extrasInstance() else { return }
        fn(instance, active ? 1 : 0)
    }

    @discardableResult
    public func setRunAhead(frames: UInt32) -> Bool {
        guard let fn = coreExtras?.set_run_ahead, let instance = extrasInstance() else { return false }
        return fn(instance, frames) == 0
    }

    /// Applies the enabled cheats (codes joined with "+"). Returns false when the core has no cheat support.
    @discardableResult
    public func applyCheats(_ codes: [String]) -> Bool {
        guard let reset = coreExtras?.cheat_reset, let set = coreExtras?.cheat_set,
              let instance = extrasInstance() else { return false }
        guard reset(instance) == 0 else { return false }
        for (index, code) in codes.enumerated() {
            _ = code.withCString { set(instance, UInt32(index), 1, $0) }
        }
        return true
    }

    private let extrasHandlerLock = NSLock()
    private var rumbleHandler: ((UInt32, UInt32, UInt16) -> Void)?
    private var preFrameHandler: (() -> Void)?

    /// `handler(port, effect, strength)`; effect 0 = strong motor, 1 = weak. Runs on the emulation thread.
    public func setRumbleHandler(_ handler: ((UInt32, UInt32, UInt16) -> Void)?) {
        extrasHandlerLock.lock()
        rumbleHandler = handler
        extrasHandlerLock.unlock()
        guard let fn = coreExtras?.set_rumble_callback, let instance = extrasInstance() else { return }
        if handler == nil {
            fn(instance, nil, nil)
            return
        }
        fn(instance, { ctx, port, effect, strength in
            guard let ctx else { return }
            let adapter = Unmanaged<LibretroCoreAdapter>.fromOpaque(ctx).takeUnretainedValue()
            adapter.extrasHandlerLock.lock()
            let handler = adapter.rumbleHandler
            adapter.extrasHandlerLock.unlock()
            handler?(port, effect, strength)
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    /// Runs on the emulation thread before every frame, without the core lock (it may block).
    public func setPreFrameHandler(_ handler: (() -> Void)?) {
        extrasHandlerLock.lock()
        preFrameHandler = handler
        extrasHandlerLock.unlock()
        guard let fn = coreExtras?.set_pre_frame_callback, let instance = extrasInstance() else { return }
        if handler == nil {
            fn(instance, nil, nil)
            return
        }
        fn(instance, { ctx in
            guard let ctx else { return }
            let adapter = Unmanaged<LibretroCoreAdapter>.fromOpaque(ctx).takeUnretainedValue()
            adapter.extrasHandlerLock.lock()
            let handler = adapter.preFrameHandler
            adapter.extrasHandlerLock.unlock()
            handler?()
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    /// Serialized state in memory (netplay sync), nil when unsupported.
    public func copyState() -> Data? {
        guard let fn = coreExtras?.copy_state, let instance = extrasInstance() else { return nil }
        let size = fn(instance, nil, 0)
        guard size > 0 else { return nil }
        var data = Data(count: size)
        let written = data.withUnsafeMutableBytes { raw in
            fn(instance, raw.bindMemory(to: UInt8.self).baseAddress, size)
        }
        return written == size ? data : nil
    }

    @discardableResult
    public func restoreState(_ data: Data) -> Bool {
        guard let fn = coreExtras?.restore_state, let instance = extrasInstance(), !data.isEmpty else { return false }
        return data.withUnsafeBytes { raw in
            fn(instance, raw.bindMemory(to: UInt8.self).baseAddress, data.count) == 0
        }
    }

    public func setVideoFilterNearest(_ nearest: Bool) {
        guard !usesDirectMetalSurface else { return }
        renderer.setNearestFilter(nearest)
    }

    public func setCoreOption(key: String, value: String) async {
        stateLock.lock()
        let box = coreVTableBox
        stateLock.unlock()
        guard let box, let instance = box.vtable.instance, let setOpt = box.vtable.set_core_option else {
            return
        }
        key.withCString { k in
            value.withCString { v in
                setOpt(instance, k, v)
            }
        }
    }

    public func sendInput(_ event: ControllerInputEvent) {
        inputManager.handleVirtualInput(event)
    }

    /// Frame rate the running core targets (from retro_get_system_av_info), e.g. 60 or 59.94.
    public var nominalFrameRate: Double {
        stateLock.lock()
        defer { stateLock.unlock() }
        return nominalFPS
    }

    public func currentFrameTelemetry() -> CoreFrameTelemetry {
        stateLock.lock()
        let box = coreVTableBox
        let state = _lifecycleState
        let defaultFPS = nominalFPS
        stateLock.unlock()

        var fps: Double = 0
        if state == .running, let box, let instance = box.vtable.instance, let fpsFn = box.vtable.get_current_fps {
            fps = fpsFn(instance)
            if fps <= 0.01 {
                fps = defaultFPS
            }
        }
        let frameTime = fps > 0.1 ? (1000.0 / fps) : 0
        return CoreFrameTelemetry(
            fps: fps,
            frameTimeMs: frameTime,
            cpuLoadPercent: 0,
            jitActive: kp_is_jit_enabled()
        )
    }

    // MARK: - Sub-core Paths & Stream VTable Resolution

    /// User-facing reason for the start codes a core reports synchronously (see `melo_start` in
    /// KernelMeloVertexAdapter.mm). Nil for codes without a specific explanation.
    static func startFailureReason(code: Int32, console: ConsoleID) -> String? {
        guard console == .switch else { return nil }
        switch code {
        case -2:
            return "La partida anterior de Switch no terminó de cerrarse. Cierra KernelPlay del todo y vuelve a abrirla."
        case -30:
            return "Falta prod.keys de Switch. Añádelo en Ajustes > BIOS y firmware."
        case -31, -33:
            return "No se pudo preparar el núcleo de Switch (código \(code)). Cierra KernelPlay y vuelve a intentarlo."
        case -32:
            return "No se pudo abrir el juego de Switch. Comprueba que el archivo está completo."
        default:
            return nil
        }
    }

    public static func subCoreFrameworkName(for console: ConsoleID, ps1Engine: PS1CoreEngine = .performance) -> String {
        switch console {
        case .gba:
            return "CoreMGBA.framework"
        case .ps1:
            return ps1Engine == .quality ? "CoreSwanStation.framework" : "CorePCSXReARMed.framework"
        case .n64:
            return "CoreMupen64PlusNext.framework"
        case .megadrive:
            return "CoreGenesisPlusGX.framework"
        case .snes:
            return "CoreSnes9x.framework"
        case .nds:
            return "CoreMelonDS.framework"
        case .psp:
            return "KernelCorePPSSPP.framework"
        case .threeDS:
            return "KernelCoreAzahar.framework"
        case .gamecube, .wii:
            return "KernelCoreDolphin.framework"
        case .switch:
            return "KernelCoreMeloVertex.framework"
        }
    }

    /// True when the sub-core framework is embedded in this build.
    public static func isSubCoreEmbedded(for console: ConsoleID, ps1Engine: PS1CoreEngine = .performance) -> Bool {
        guard let url = subCoreBinaryURL(for: console, ps1Engine: ps1Engine) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// PPSSPP's libretro core resolves its base dir as `<system>/PPSSPP` (compat.ini, flash0
    /// fonts, ppge atlas, lang, shaders). The GPL/CC assets ship inside
    /// KernelCorePPSSPP.framework/PPSSPP and are copied once per asset version. The marker is a
    /// regular top-level file so the host keeps `systemDir` instead of the shared fallback.
    private static let ppssppAssetsVersion = "1.20.4"

    private static func installPPSSPPAssetsIfNeeded(into systemDir: URL) {
        let fm = FileManager.default
        let marker = systemDir.appendingPathComponent("ppsspp_assets.version", isDirectory: false)
        let target = systemDir.appendingPathComponent("PPSSPP", isDirectory: true)
        if let current = try? String(contentsOf: marker, encoding: .utf8),
           current == ppssppAssetsVersion,
           fm.fileExists(atPath: target.appendingPathComponent("compat.ini").path) {
            return
        }
        guard let source = Bundle.main.privateFrameworksURL?
            .appendingPathComponent("KernelCorePPSSPP.framework", isDirectory: true)
            .appendingPathComponent("PPSSPP", isDirectory: true),
              fm.fileExists(atPath: source.path) else {
            return
        }
        // Only the bundled asset tree is replaced; user data (memstick/saves) lives in Saves/psp.
        try? fm.removeItem(at: target)
        do {
            try fm.copyItem(at: source, to: target)
            try ppssppAssetsVersion.write(to: marker, atomically: true, encoding: .utf8)
        } catch {
            try? fm.removeItem(at: marker)
        }
    }

    /// Dolphin's libretro core resolves Sys as `<system>/dolphin-emu/Sys` (GameSettings, shaders,
    /// fonts, GC/Wii data tables) and its user dir as `<saves>/User` (memory cards, Wii NAND
    /// saves, config). The Sys tree ships inside KernelCoreDolphin.framework/dolphin-emu and is
    /// copied once per asset version; no IPL/firmware is bundled.
    private static let dolphinAssetsVersion = "7cac54161659"

    private static func installDolphinAssetsIfNeeded(into systemDir: URL) {
        let fm = FileManager.default
        let marker = systemDir.appendingPathComponent("dolphin_assets.version", isDirectory: false)
        let target = systemDir
            .appendingPathComponent("dolphin-emu", isDirectory: true)
            .appendingPathComponent("Sys", isDirectory: true)
        if let current = try? String(contentsOf: marker, encoding: .utf8),
           current == dolphinAssetsVersion,
           fm.fileExists(atPath: target.appendingPathComponent("GameSettings").path) {
            return
        }
        guard let source = Bundle.main.privateFrameworksURL?
            .appendingPathComponent("KernelCoreDolphin.framework", isDirectory: true)
            .appendingPathComponent("dolphin-emu", isDirectory: true)
            .appendingPathComponent("Sys", isDirectory: true),
              fm.fileExists(atPath: source.path) else {
            return
        }
        try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: target)
        do {
            try fm.copyItem(at: source, to: target)
            try dolphinAssetsVersion.write(to: marker, atomically: true, encoding: .utf8)
        } catch {
            try? fm.removeItem(at: marker)
        }
    }

    /// Azahar's user dir is `<saves>/Azahar/` (citra_use_libretro_save_path = LibRetro Default) and
    /// it reads keys from `sysdata/` (aes_keys.txt, seeddb.bin, ...). The user imports them into
    /// Documents/SystemFiles/3ds (or Documents/System/3ds); top-level regular files are copied
    /// into sysdata when missing or changed. Nothing proprietary ships with the app.
    static func syncAzaharSysdata(from sourceDirs: [URL], savesDir: URL) {
        let fm = FileManager.default
        let sysdata = savesDir
            .appendingPathComponent("Azahar", isDirectory: true)
            .appendingPathComponent("sysdata", isDirectory: true)
        try? fm.createDirectory(at: sysdata, withIntermediateDirectories: true)
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        for dir in sourceDirs {
            guard let items = try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
            ) else { continue }
            for src in items {
                guard let values = try? src.resourceValues(forKeys: Set(keys)),
                      values.isRegularFile == true else { continue }
                let dst = sysdata.appendingPathComponent(src.lastPathComponent, isDirectory: false)
                if let dstValues = try? dst.resourceValues(forKeys: Set(keys)),
                   dstValues.fileSize == values.fileSize,
                   let srcDate = values.contentModificationDate,
                   let dstDate = dstValues.contentModificationDate,
                   dstDate >= srcDate {
                    continue
                }
                try? fm.removeItem(at: dst)
                try? fm.copyItem(at: src, to: dst)
            }
        }
    }

    private static func subCoreBinaryURL(for console: ConsoleID, ps1Engine: PS1CoreEngine = .performance) -> URL? {
        let fwName = subCoreFrameworkName(for: console, ps1Engine: ps1Engine)
        let exeName = fwName.replacingOccurrences(of: ".framework", with: "")
        return Bundle.main.privateFrameworksURL?
            .appendingPathComponent(fwName, isDirectory: true)
            .appendingPathComponent(exeName, isDirectory: false)
    }

    private func resolveStreamVTable(for launchContext: CoreLaunchContext) async -> SendableVTableBox {
        if let native = launchContext.streamVFS as? NativeCloudStreamVFS,
           let sendable = await native.makeSendableStreamVTable() {
            return SendableVTableBox(vtable: sendable.vtable)
        }

        let box = SwiftStreamFallbackBox(
            vfs: launchContext.streamVFS,
            totalSize: launchContext.remoteDescriptor.totalSizeBytes,
            blockSize: UInt32(launchContext.game.consoleSpec.defaultBlockSizeBytes)
        )
        let retained = Unmanaged.passRetained(box)
        stateLock.lock()
        fallbackStreamBoxUnmanaged?.release()
        fallbackStreamBoxUnmanaged = retained
        stateLock.unlock()

        let vtable = CSStreamVTable(
            context: retained.toOpaque(),
            read: { ctx, offset, dest, length in
                guard let ctx, let dest else { return -1 }
                if length == 0 { return 0 }
                let box = Unmanaged<SwiftStreamFallbackBox>.fromOpaque(ctx).takeUnretainedValue()
                let sem = DispatchSemaphore(value: 0)
                final class ResultHolder: @unchecked Sendable {
                    var bytesRead: Int64 = -1
                }
                let holder = ResultHolder()
                let destPtr = UnsafeMutableRawPointer(dest)
                let copyableLen = length
                Task.detached(priority: .userInitiated) {
                    do {
                        let data = try await box.vfs.readData(offset: Int64(offset), length: copyableLen)
                        data.copyBytes(to: destPtr.assumingMemoryBound(to: UInt8.self), count: data.count)
                        holder.bytesRead = Int64(data.count)
                    } catch {
                        holder.bytesRead = -2
                    }
                    sem.signal()
                }
                sem.wait()
                return holder.bytesRead
            },
            get_size: { ctx in
                guard let ctx else { return -1 }
                let box = Unmanaged<SwiftStreamFallbackBox>.fromOpaque(ctx).takeUnretainedValue()
                return box.totalSize
            },
            get_block_size: { ctx in
                guard let ctx else { return 1024 * 1024 }
                let box = Unmanaged<SwiftStreamFallbackBox>.fromOpaque(ctx).takeUnretainedValue()
                return box.blockSize
            },
            get_telemetry: nil
        )
        return SendableVTableBox(vtable: vtable)
    }

    // MARK: - Maintenance & Lifecycle Observers

    private func setState(_ newState: EmulatorLifecycleState) {
        stateLock.lock()
        _lifecycleState = newState
        stateLock.unlock()
    }

    private func startMaintenanceTasks() {
        stopMaintenanceTasks()

        autoSaveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                if Task.isCancelled { break }
                guard let self else { break }
                if self.lifecycleState == .running {
                    await self.saveSRAM()
                }
            }
        }

        let center = NotificationCenter.default
        let resignObs = center.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.suspendForSystem()
            MainActor.assumeIsolated {
                BackgroundWork.run("KernelPlay.SaveSRAM") { [weak self] in
                    await self?.saveSRAM()
                }
            }
        }
        let activeObs = center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.resumeFromSystem()
        }
        let bgObs = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.suspendForSystem()
            MainActor.assumeIsolated {
                BackgroundWork.run("KernelPlay.SaveSRAM") { [weak self] in
                    await self?.saveSRAM()
                }
            }
        }
        appObservers = [resignObs, activeObs, bgObs]
    }

    /// Pauses the core itself, not only video and audio, while the app is inactive or in the
    /// background. A running core keeps submitting GPU work, which iOS punishes by terminating
    /// the app, and the game would keep advancing while the player is away. Cores that are
    /// already paused by the player are left alone.
    private func suspendForSystem() {
        stateLock.lock()
        guard _lifecycleState == .running, !_systemSuspended else {
            stateLock.unlock()
            return
        }
        _systemSuspended = true
        let box = coreVTableBox
        stateLock.unlock()

        renderer.setPaused(true)
        audioOutput.pause()
        if let box, let instance = box.vtable.instance {
            systemControlQueue.async {
                box.vtable.pause?(instance)
            }
        }
    }

    /// Undoes `suspendForSystem` when the app is active again, unless the player paused the
    /// game in the meantime.
    private func resumeFromSystem() {
        stateLock.lock()
        let wasSuspended = _systemSuspended
        _systemSuspended = false
        let isRunning = _lifecycleState == .running
        let box = coreVTableBox
        stateLock.unlock()

        guard isRunning else { return }
        renderer.setPaused(false)
        audioOutput.resume()
        if wasSuspended, let box, let instance = box.vtable.instance {
            systemControlQueue.async {
                box.vtable.resume?(instance)
            }
        }
    }

    private func stopMaintenanceTasks() {
        autoSaveTask?.cancel()
        autoSaveTask = nil
        for observer in appObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        appObservers.removeAll()
    }
}
