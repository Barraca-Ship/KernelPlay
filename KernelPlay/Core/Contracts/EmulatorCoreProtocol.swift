import Foundation
import QuartzCore

// MARK: - Core Capabilities & Configuration

public enum GraphicsBackend: String, Codable, CaseIterable, Identifiable, Sendable {
    case metal
    case vulkanMoltenVK = "moltenvk"
    case software

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .metal: return "Metal Nativo"
        case .vulkanMoltenVK: return "Vulkan (MoltenVK)"
        case .software: return "Renderizador Software"
        }
    }
}

public extension EmulatorCoreCapabilities {
    init(spec: ConsoleSpec) {
        self.init(
            coreIdentifier: spec.id.rawValue,
            displayName: spec.targetCoreName,
            frameworkName: spec.frameworkName,
            tier: spec.tier,
            supportedConsoles: [spec.id],
            supportedFormats: spec.supportedFormats,
            requiresJIT: spec.jitRequirement == .mandatory,
            supportsSaveStates: true,
            defaultBlockSizeBytes: spec.defaultBlockSizeBytes,
            maxRamBufferBytes: spec.maxRamBufferBytes,
            canUnloadCleanly: spec.canUnloadCleanly,
            minimumRAMBytes: UInt64(spec.minimumRAMGB) * 1_073_741_824
        )
    }
}

public struct EmulatorCoreCapabilities: Equatable, Sendable {
    public let coreIdentifier: String
    public let displayName: String
    public let frameworkName: String
    public let tier: CoreTier
    public let supportedConsoles: [ConsoleID]
    public let supportedFormats: [String]
    public let requiresJIT: Bool
    public let supportsSaveStates: Bool
    public let defaultBlockSizeBytes: Int
    public let maxRamBufferBytes: Int
    public let canUnloadCleanly: Bool
    public let minimumRAMBytes: UInt64
    public let entrySymbolName: String

    public init(
        coreIdentifier: String,
        displayName: String,
        frameworkName: String,
        tier: CoreTier,
        supportedConsoles: [ConsoleID],
        supportedFormats: [String],
        requiresJIT: Bool,
        supportsSaveStates: Bool,
        defaultBlockSizeBytes: Int,
        maxRamBufferBytes: Int,
        canUnloadCleanly: Bool,
        minimumRAMBytes: UInt64,
        entrySymbolName: String = "kp_create_emulator_core"
    ) {
        self.coreIdentifier = coreIdentifier
        self.displayName = displayName
        self.frameworkName = frameworkName
        self.tier = tier
        self.supportedConsoles = supportedConsoles
        self.supportedFormats = supportedFormats
        self.requiresJIT = requiresJIT
        self.supportsSaveStates = supportsSaveStates
        self.defaultBlockSizeBytes = defaultBlockSizeBytes
        self.maxRamBufferBytes = maxRamBufferBytes
        self.canUnloadCleanly = canUnloadCleanly
        self.minimumRAMBytes = minimumRAMBytes
        self.entrySymbolName = entrySymbolName
    }
}

public enum EmulatorCoreError: LocalizedError, Equatable, Sendable {
    case dynamicFrameworkLoadFailed(framework: String, reason: String)
    case entrySymbolNotFound(framework: String, symbol: String)
    case nonUnloadableRuntimeStillResident(framework: String)
    case coreNotPrepared

    public var errorDescription: String? {
        switch self {
        case .dynamicFrameworkLoadFailed(let fw, let reason):
            return "No se pudo cargar dinámicamente \(fw): \(reason)"
        case .entrySymbolNotFound(let fw, let symbol):
            return "Símbolo de entrada '\(symbol)' ausente en \(fw)."
        case .nonUnloadableRuntimeStillResident(let fw):
            return "El runtime de \(fw) no puede descargarse de memoria con dlclose(). Reinicia KernelPlay antes de cargar otro núcleo pesado."
        case .coreNotPrepared:
            return "El núcleo no ha sido preparado con un juego activo."
        }
    }
}

/// PS1 has two embedded cores: PCSX-ReARMed (fast, NEON software GPU) and SwanStation
/// (Vulkan hardware renderer with upscaling and PGXP). Only one is loaded per session.
public enum PS1CoreEngine: String, Codable, CaseIterable, Sendable {
    case performance
    case quality

    public var displayName: String {
        switch self {
        case .performance: return "Rendimiento (PCSX-ReARMed)"
        case .quality: return "Calidad (SwanStation)"
        }
    }
}

public struct EmulatorCoreConfiguration: Equatable, Sendable {
    public var resolutionScale: Double
    public var graphicsBackend: GraphicsBackend
    public var enableShaderCache: Bool
    public var cacheLimit: VFSCacheLimitOption
    public var blockSize: VFSBlockSizeOption
    public var savesDirectory: URL
    public var systemFilesDirectory: URL
    public var shaderCacheDirectory: URL
    /// Which PS1 core to load (ignored for other consoles).
    public var ps1Engine: PS1CoreEngine
    /// libretro core options applied after the host seeds its defaults and before the ROM loads.
    public var coreOptionOverrides: [String: String]

    public init(
        resolutionScale: Double = 1.0,
        graphicsBackend: GraphicsBackend = .metal,
        enableShaderCache: Bool = true,
        cacheLimit: VFSCacheLimitOption = .threeGB,
        blockSize: VFSBlockSizeOption = .fourMB,
        savesDirectory: URL,
        systemFilesDirectory: URL,
        shaderCacheDirectory: URL,
        ps1Engine: PS1CoreEngine = .performance,
        coreOptionOverrides: [String: String] = [:]
    ) {
        self.resolutionScale = resolutionScale
        self.graphicsBackend = graphicsBackend
        self.enableShaderCache = enableShaderCache
        self.cacheLimit = cacheLimit
        self.blockSize = blockSize
        self.savesDirectory = savesDirectory
        self.systemFilesDirectory = systemFilesDirectory
        self.shaderCacheDirectory = shaderCacheDirectory
        self.ps1Engine = ps1Engine
        self.coreOptionOverrides = coreOptionOverrides
    }
}

// MARK: - Lifecycle, Input & Telemetry

public enum EmulatorLifecycleState: Equatable, Sendable {
    case idle
    case preparingHeader(progress: Double)
    case running
    case paused
    case stopping
    case failed(String)

    public var isActiveSession: Bool {
        switch self {
        case .preparingHeader, .running, .paused:
            return true
        case .idle, .stopping, .failed:
            return false
        }
    }
}

public struct CoreLaunchContext: Sendable {
    public let game: Game
    public let remoteDescriptor: VFSRemoteDescriptor
    public let streamVFS: any StreamVFSProtocol
    public let configuration: EmulatorCoreConfiguration

    public init(
        game: Game,
        remoteDescriptor: VFSRemoteDescriptor,
        streamVFS: any StreamVFSProtocol,
        configuration: EmulatorCoreConfiguration
    ) {
        self.game = game
        self.remoteDescriptor = remoteDescriptor
        self.streamVFS = streamVFS
        self.configuration = configuration
    }
}

public enum ControllerButton: String, Sendable {
    case a, b, x, y
    case dpadUp, dpadDown, dpadLeft, dpadRight
    case l1, r1, l2, r2, l3, r3
    case start, select, home
}

public enum ControllerInputEvent: Sendable {
    case buttonChanged(ControllerButton, pressed: Bool, value: Float)
    case leftStickChanged(x: Float, y: Float)
    case rightStickChanged(x: Float, y: Float)
    case pointerChanged(pressed: Bool, x: Int16, y: Int16)
}

public struct CoreFrameTelemetry: Equatable, Sendable {
    public let fps: Double
    public let frameTimeMs: Double
    public let cpuLoadPercent: Double
    public let jitActive: Bool

    public init(fps: Double, frameTimeMs: Double, cpuLoadPercent: Double, jitActive: Bool) {
        self.fps = fps
        self.frameTimeMs = frameTimeMs
        self.cpuLoadPercent = cpuLoadPercent
        self.jitActive = jitActive
    }
}

// MARK: - Unified Emulator Core Protocol

/// Common Swift contract decoupling UI and CloudStreamVFS from individual C++/C# emulation cores.
/// Implementations wrap MeloVertex/LibHac (Tier 1), DolphiniOS (Tier 2), Azahar (Tier 3),
/// PPSSPP (Tier 4), and libretro cores (Tier 5).
public protocol EmulatorCoreProtocol: AnyObject, Sendable {
    var capabilities: EmulatorCoreCapabilities { get }
    var lifecycleState: EmulatorLifecycleState { get }

    /// Binds the remote VFS stream and validates console keys/BIOS & JIT preconditions.
    func prepare(context: CoreLaunchContext) async throws

    /// Attaches the Metal render surface (`CAMetalLayer`) used by SDL2/Metal/MoltenVK backends.
    @MainActor
    func attachRenderLayer(_ metalLayer: CAMetalLayer) throws

    /// Starts the emulation loop after header blocks are warmed in the circular cache.
    func start() async throws

    func pause() async
    func resume() async

    /// Stops emulation cleanly so the coordinator can purge `Library/Caches/CloudStreamCache/<gameId>/`.
    func stop() async

    func saveState(to fileURL: URL) async throws
    func loadState(from fileURL: URL) async throws
    func saveSRAM() async
    func setVideoFilterNearest(_ nearest: Bool)
    func setCoreOption(key: String, value: String) async

    func sendInput(_ event: ControllerInputEvent)
    func currentFrameTelemetry() -> CoreFrameTelemetry
}

public extension EmulatorCoreProtocol {
    func saveSRAM() async {}
    func setVideoFilterNearest(_ nearest: Bool) {}
    func setCoreOption(key: String, value: String) async {}
}
