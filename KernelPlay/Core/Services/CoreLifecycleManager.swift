import CCoreAdapters
import Darwin
import Foundation
import Observation
import QuartzCore

public struct CoreSwitchAdvisory: Identifiable, Equatable, Sendable {
    public var id: String { "\(residentFramework)->\(targetConsole.rawValue)" }
    public let residentFramework: String
    public let targetConsole: ConsoleID
    public let message: String
}

/// Manages isolated dynamic `.framework` loading (`dlopen(..., RTLD_NOW | RTLD_LOCAL)`)
/// guaranteeing at most 1 emulator core is loaded in RAM at any instant (0 MB at rest)
/// and preventing symbol collisions between MoltenVK, SDL2, and FFmpeg across cores.
@MainActor
@Observable
public final class CoreLifecycleManager {
    public static let shared = CoreLifecycleManager()

    public private(set) var activeCore: (any EmulatorCoreProtocol)?
    public private(set) var activeConsole: ConsoleID?
    public private(set) var activeFrameworkName: String?
    /// Tracks dynamic frameworks whose runtime cannot be unloaded via `dlclose()` (e.g. MeloVertex / .NET 8).
    public private(set) var nonUnloadableResidentFrameworks: Set<String> = []

    private var activeDlopenHandle: UnsafeMutableRawPointer?

    private init() {}

    /// Checks whether switching from an already-initialized non-unloadable runtime (like .NET 8 Switch)
    /// to another heavy core risks exceeding the ~4 GB Jetsam budget on 6 GB devices.
    public func switchAdvisory(for targetConsole: ConsoleID) -> CoreSwitchAdvisory? {
        let targetSpec = targetConsole.spec
        for resident in nonUnloadableResidentFrameworks where resident != targetSpec.frameworkName {
            return CoreSwitchAdvisory(
                residentFramework: resident,
                targetConsole: targetConsole,
                message: "El núcleo anterior (\(resident)) mantiene su runtime residente en memoria porque no soporta descarga limpia. En dispositivos de 6 GB RAM (límite Jetsam ~4 GB) se recomienda reiniciar KernelPlay antes de iniciar \(targetSpec.displayName)."
            )
        }
        return nil
    }

    /// Ensures only one core exists at a time: unloads any prior core (calling `dlclose` when supported)
    /// before dynamically opening the isolated `.framework` for `consoleID`.
    /// Frameworks exporting `kp_create_emulator_core` (kernel_core_abi.h), driven by `LibretroCoreAdapter`.
    private static let kernelABIFrameworks: Set<String> = [
        "KernelCoreLibretro.framework",
        "KernelCoreDolphin.framework",
        "KernelCoreMeloVertex.framework",
    ]

    public func loadCore(for consoleID: ConsoleID) async throws -> any EmulatorCoreProtocol {
        if activeConsole == consoleID, let existing = activeCore {
            return existing
        }

        await unloadActiveCore()

        let spec = consoleID.spec
        let frameworkURL = Bundle.main.privateFrameworksURL?.appendingPathComponent(spec.frameworkName)
        let executableName = spec.frameworkName.replacingOccurrences(of: ".framework", with: "")
        let binaryURL = frameworkURL?.appendingPathComponent(executableName)

        var adapter: any EmulatorCoreProtocol = DynamicCorePlaceholderAdapter(spec: spec)

        if let binaryURL, FileManager.default.fileExists(atPath: binaryURL.path) {
            // RTLD_LOCAL isolates internal MoltenVK / SDL2 / FFmpeg symbols per dynamic framework.
            guard let handle = dlopen(binaryURL.path, RTLD_NOW | RTLD_LOCAL) else {
                let err = dlerror().map { String(cString: $0) } ?? "Error desconocido de dlopen"
                throw EmulatorCoreError.dynamicFrameworkLoadFailed(framework: spec.frameworkName, reason: err)
            }
            activeDlopenHandle = handle

            if Self.kernelABIFrameworks.contains(spec.frameworkName) {
                guard let sym = dlsym(handle, "kp_create_emulator_core") else {
                    dlclose(handle)
                    activeDlopenHandle = nil
                    throw EmulatorCoreError.entrySymbolNotFound(
                        framework: spec.frameworkName,
                        symbol: "kp_create_emulator_core"
                    )
                }
                let entryFn = unsafeBitCast(sym, to: KPCreateEmulatorCoreFn.self)
                var achievementHooks: KPCoreAchievementHooks?
                if let hooksSym = dlsym(handle, "kp_core_achievement_hooks") {
                    let getHooks = unsafeBitCast(hooksSym, to: KPGetAchievementHooksFn.self)
                    var hooks = KPCoreAchievementHooks()
                    if getHooks(&hooks) == 0 {
                        achievementHooks = hooks
                    }
                }
                var coreExtras: KPCoreExtras?
                if let extrasSym = dlsym(handle, "kp_core_extras") {
                    let getExtras = unsafeBitCast(extrasSym, to: KPGetCoreExtrasFn.self)
                    var extras = KPCoreExtras()
                    if getExtras(&extras) == 0 {
                        coreExtras = extras
                    }
                }
                adapter = LibretroCoreAdapter(
                    spec: spec,
                    entryPoint: entryFn,
                    achievementHooks: achievementHooks,
                    coreExtras: coreExtras,
                    initialNearestFilter: AppSettingsStore.shared.videoFilterNearest
                )
            }

            if !spec.canUnloadCleanly {
                nonUnloadableResidentFrameworks.insert(spec.frameworkName)
            }
        } else if Self.kernelABIFrameworks.contains(spec.frameworkName) {
            throw EmulatorCoreError.dynamicFrameworkLoadFailed(
                framework: spec.frameworkName,
                reason: "Framework \(spec.frameworkName) no encontrado en Frameworks."
            )
        } else if !spec.canUnloadCleanly {
            // Track non-unloadable simulation state in Phase 1–2 as well so UI advisories are testable.
            nonUnloadableResidentFrameworks.insert(spec.frameworkName)
        }

        activeCore = adapter
        activeConsole = consoleID
        activeFrameworkName = spec.frameworkName
        return adapter
    }

    public func unloadActiveCore() async {
        if let core = activeCore {
            await core.stop()
        }
        activeCore = nil
        let previousConsole = activeConsole
        activeConsole = nil
        activeFrameworkName = nil

        if let handle = activeDlopenHandle {
            if previousConsole?.spec.canUnloadCleanly == true {
                dlclose(handle)
            }
            activeDlopenHandle = nil
        }
    }
}

// MARK: - Phase 1/2 Core Adapter Placeholder (Replaced by Phase 3–4 Framework Entry Points)

private final class DynamicCorePlaceholderAdapter: EmulatorCoreProtocol, @unchecked Sendable {
    let capabilities: EmulatorCoreCapabilities
    private(set) var lifecycleState: EmulatorLifecycleState = .idle

    init(spec: ConsoleSpec) {
        self.capabilities = EmulatorCoreCapabilities(spec: spec)
    }

    func prepare(context: CoreLaunchContext) async throws {
        lifecycleState = .preparingHeader(progress: 0)
    }

    @MainActor
    func attachRenderLayer(_ metalLayer: CAMetalLayer) throws {
        // Phase 3/4 binds CAMetalLayer directly into PPSSPP/Dolphin/MeloVertex.
    }

    func start() async throws {
        lifecycleState = .running
    }

    func pause() async {
        lifecycleState = .paused
    }

    func resume() async {
        lifecycleState = .running
    }

    func stop() async {
        lifecycleState = .idle
    }

    func saveState(to fileURL: URL) async throws {}
    func loadState(from fileURL: URL) async throws {}
    func sendInput(_ event: ControllerInputEvent) {}

    func currentFrameTelemetry() -> CoreFrameTelemetry {
        CoreFrameTelemetry(fps: 60.0, frameTimeMs: 16.6, cpuLoadPercent: 0, jitActive: kp_is_jit_enabled())
    }
}
