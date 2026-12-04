import Foundation
import Observation

/// PS1 engine preference from settings. `automatic` lets the optimizer choose per device/game.
public enum PS1EngineChoice: String, Codable, CaseIterable, Identifiable, Sendable {
    case automatic
    case performance
    case quality

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .automatic: return "Automático"
        case .performance: return "Rendimiento"
        case .quality: return "Calidad"
        }
    }
}

/// One rung of a console's quality ladder (index 0 = lightest).
public struct QualityStep: Equatable, Sendable {
    public let title: String
    public let resolutionScale: Double
    public let ps1Engine: PS1CoreEngine
    /// Options the core re-reads live (frameskip and similar). Also applied at launch.
    public let liveOptions: [String: String]

    init(_ title: String, scale: Double = 1, engine: PS1CoreEngine = .performance, live: [String: String] = [:]) {
        self.title = title
        self.resolutionScale = scale
        self.ps1Engine = engine
        self.liveOptions = live
    }

    /// Changing between steps that differ here needs a fresh core instance.
    func needsRestart(from other: QualityStep) -> Bool {
        resolutionScale != other.resolutionScale || ps1Engine != other.ps1Engine
    }
}

/// What the optimizer decided for one launch.
public struct LaunchPlan: Equatable, Sendable {
    public let resolutionScale: Double
    public let ps1Engine: PS1CoreEngine
    public let coreOptions: [String: String]
    public let stepIndex: Int?
    public let ladderKey: String
}

/// Local, rule-based optimizer: picks a starting quality from the device class and what it learned
/// from earlier sessions of the same game on this device, then watches emulated FPS and thermal
/// state while playing. Drops quality when the game can't hold full speed (live options at once,
/// heavier changes on the next launch or on demand) and raises it after a long stable stretch.
/// Everything stays on the device in `Documents/AppData/game_optimizer.json`.
@MainActor
@Observable
public final class GameOptimizer {
    public static let shared = GameOptimizer()

    // MARK: Session state (UI)

    public private(set) var statusText: String?
    /// Lighter step decided mid-game that needs a core restart; nil when nothing is pending.
    public private(set) var pendingRestartStep: QualityStep?
    public private(set) var activeStep: QualityStep?
    public private(set) var lastRatio: Double?

    // MARK: Persistence

    private struct Record: Codable {
        var level: Int
        var averageRatio: Double?
        var sessions: Int
        var updatedAt: Date
    }

    private struct StoreFile: Codable {
        var records: [String: Record] = [:]
        /// Machines where SwanStation failed to start (Vulkan/BIOS): the auto ladder skips it.
        var qualityEngineFailedMachines: Set<String> = []
    }

    private var store: StoreFile
    private let storeURL: URL
    private let device = DeviceProfile.current

    // MARK: Tuner state

    private var tunerTask: Task<Void, Never>?
    private var session: (game: Game, ladder: [QualityStep], ladderKey: String, level: Int)?
    private var sessionDowngraded = false
    private var upgradeProposed = false
    private var ratioSum = 0.0
    private var ratioCount = 0

    private init() {
        StorageLayout.ensurePersistentDirectoriesExist()
        storeURL = StorageLayout.appDataDirectory.appendingPathComponent("game_optimizer.json")
        if let data = try? Data(contentsOf: storeURL),
           let decoded = try? JSONDecoder().decode(StoreFile.self, from: data) {
            store = decoded
        } else {
            store = StoreFile()
        }
    }

    // MARK: - Ladders

    static let ps1PerformanceLadder: [QualityStep] = [
        QualityStep("PCSX-ReARMed · salto de frames", live: ["pcsx_rearmed_frameskip_type": "auto"]),
        QualityStep("PCSX-ReARMed · nativo", live: ["pcsx_rearmed_frameskip_type": "disabled"]),
    ]

    static let ps1QualityLadder: [QualityStep] = [
        QualityStep("SwanStation 1x", engine: .quality, live: ["swanstation_GPU_PGXPEnable": "false"]),
        QualityStep("SwanStation 1x · PGXP", engine: .quality, live: ["swanstation_GPU_PGXPEnable": "true"]),
        QualityStep("SwanStation 2x · PGXP", scale: 2, engine: .quality, live: ["swanstation_GPU_PGXPEnable": "true"]),
        QualityStep("SwanStation 3x · PGXP", scale: 3, engine: .quality, live: ["swanstation_GPU_PGXPEnable": "true"]),
    ]

    func ladder(for console: ConsoleID, ps1Choice: PS1EngineChoice) -> (key: String, steps: [QualityStep]) {
        switch console {
        case .ps1:
            let swanAvailable = LibretroCoreAdapter.isSubCoreEmbedded(for: .ps1, ps1Engine: .quality)
                && !store.qualityEngineFailedMachines.contains(device.machine)
            switch ps1Choice {
            case .performance:
                return ("ps1-performance", Self.ps1PerformanceLadder)
            case .quality where swanAvailable:
                return ("ps1-quality", Self.ps1QualityLadder)
            case .automatic where swanAvailable:
                return ("ps1-auto", Self.ps1PerformanceLadder + Self.ps1QualityLadder.dropFirst())
            default:
                return ("ps1-performance", Self.ps1PerformanceLadder)
            }
        case .psp:
            return ("psp", [
                QualityStep("1x · salto de frames", live: ["ppsspp_frameskip": "1"]),
                QualityStep("1x · 480×272", live: ["ppsspp_frameskip": "disabled"]),
                QualityStep("2x · 960×544", scale: 2, live: ["ppsspp_frameskip": "disabled"]),
                QualityStep("3x · 1440×816", scale: 3, live: ["ppsspp_frameskip": "disabled"]),
            ])
        case .threeDS:
            return ("3ds", [QualityStep("1x nativa"), QualityStep("2x", scale: 2), QualityStep("3x", scale: 3)])
        case .gamecube, .wii:
            return ("dolphin", [QualityStep("1x nativa"), QualityStep("2x", scale: 2), QualityStep("3x", scale: 3)])
        case .n64:
            return ("n64", [QualityStep("ParaLLEl-RDP 1x"), QualityStep("ParaLLEl-RDP 2x", scale: 2)])
        case .nds, .gba, .snes, .megadrive, .switch:
            return ("\(console.rawValue)-native", [QualityStep("Nativo")])
        }
    }

    /// Starting rung for a device class before anything was learned.
    func initialLevel(for console: ConsoleID, ladderKey: String, count: Int) -> Int {
        let tier = device.tier.rawValue          // 0 entry … 3 flagship
        let jitBonus = device.jitAvailable ? 1 : 0
        let level: Int
        switch ladderKey {
        case "ps1-auto": level = [1, 2, 3, 4][tier]
        case "ps1-quality": level = [1, 1, 2, 3][tier]
        case "ps1-performance": level = 1
        case "psp": level = [1, 1, 2, 2][tier] + jitBonus
        case "3ds": level = [0, 0, 0, 1][tier] + jitBonus
        case "dolphin": level = [0, 0, 1, 1][tier] + jitBonus
        case "n64": level = [0, 0, 0, 1][tier]
        default: level = count - 1
        }
        return min(max(level, 0), count - 1)
    }

    private func recordKey(game: Game, ladderKey: String) -> String {
        "\(device.machine)|\(game.id)|\(ladderKey)"
    }

    // MARK: - Launch

    public var deviceSummary: String {
        "\(device.machine) · \(device.tier.label) · \(String(format: "%.0f", device.memoryGB.rounded())) GB"
            + (device.jitAvailable ? " · JIT" : "")
    }

    /// Title of the rung the next launch of `game` would use, without touching session state.
    public func previewStepTitle(for game: Game, ps1Choice: PS1EngineChoice) -> String {
        let (key, steps) = ladder(for: game.console, ps1Choice: ps1Choice)
        let level = store.records[recordKey(game: game, ladderKey: key)]?.level
            ?? initialLevel(for: game.console, ladderKey: key, count: steps.count)
        return steps[min(max(level, 0), steps.count - 1)].title
    }

    public func launchPlan(
        for game: Game,
        autoOptimize: Bool,
        manualScale: Double,
        ps1Choice: PS1EngineChoice
    ) -> LaunchPlan {
        let (key, steps) = ladder(for: game.console, ps1Choice: ps1Choice)

        guard autoOptimize else {
            let engine: PS1CoreEngine
            switch ps1Choice {
            case .quality: engine = steps.contains { $0.ps1Engine == .quality } ? .quality : .performance
            case .performance: engine = .performance
            case .automatic: engine = (device.tier >= .high && key == "ps1-auto") ? .quality : .performance
            }
            activeStep = nil
            return LaunchPlan(resolutionScale: manualScale, ps1Engine: engine, coreOptions: [:], stepIndex: nil, ladderKey: key)
        }

        var level = store.records[recordKey(game: game, ladderKey: key)]?.level
            ?? initialLevel(for: game.console, ladderKey: key, count: steps.count)
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal == .serious || thermal == .critical || ProcessInfo.processInfo.isLowPowerModeEnabled {
            level -= 1
        }
        level = min(max(level, 0), steps.count - 1)
        let step = steps[level]
        activeStep = step
        return LaunchPlan(
            resolutionScale: step.resolutionScale,
            ps1Engine: step.ps1Engine,
            coreOptions: step.liveOptions,
            stepIndex: level,
            ladderKey: key
        )
    }

    /// The user picked a resolution by hand while auto mode is on: remember the matching rung.
    public func pinResolution(_ scale: Double, for game: Game, ps1Choice: PS1EngineChoice) {
        let (key, steps) = ladder(for: game.console, ps1Choice: ps1Choice)
        guard let index = steps.lastIndex(where: { $0.resolutionScale == scale }) else { return }
        update(game: game, ladderKey: key, count: steps.count) { $0.level = index }
    }

    /// SwanStation could not boot on this device: stop choosing it automatically.
    public func reportLaunchFailure(game: Game, plan: EmulatorCoreConfiguration) {
        guard game.console == .ps1, plan.ps1Engine == .quality else { return }
        store.qualityEngineFailedMachines.insert(device.machine)
        save()
    }

    // MARK: - Runtime tuner

    /// Starts watching a running session. `plan` must be the configuration the core launched with.
    public func beginSession(
        game: Game,
        core: LibretroCoreAdapter,
        plan: EmulatorCoreConfiguration,
        ps1Choice: PS1EngineChoice,
        autoOptimize: Bool,
        liveTuning: Bool = true
    ) {
        endSession()
        guard autoOptimize else {
            statusText = nil
            return
        }
        let (key, steps) = ladder(for: game.console, ps1Choice: ps1Choice)
        let level = steps.firstIndex(where: { step in
            step.resolutionScale == plan.resolutionScale
                && step.ps1Engine == plan.ps1Engine
                && step.liveOptions.allSatisfy { plan.coreOptionOverrides[$0.key] == $0.value }
        }) ?? (steps.count - 1)
        session = (game, steps, key, level)
        activeStep = steps[level]
        sessionDowngraded = false
        upgradeProposed = false
        ratioSum = 0
        ratioCount = 0
        statusText = "Optimizado para este \(deviceLabel): \(steps[level].title)"
        guard liveTuning else { return }

        tunerTask = Task { @MainActor [weak self, weak core] in
            try? await Task.sleep(for: .seconds(12)) // boot, shader warm-up and streaming prefetch
            var window: [Double] = []
            var stableSeconds = 0
            var cooldown = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let core, !Task.isCancelled else { return }
                guard core.lifecycleState == .running else {
                    window.removeAll()
                    continue
                }
                if cooldown > 0 {
                    cooldown -= 1
                    continue
                }
                let nominal = max(core.nominalFrameRate, 1)
                let ratio = min(core.currentFrameTelemetry().fps / nominal, 1.05)
                window.append(ratio)
                guard window.count >= 8 else { continue }
                let average = window.reduce(0, +) / Double(window.count)
                window.removeAll()
                self.lastRatio = average
                self.ratioSum += average
                self.ratioCount += 1

                let thermal = ProcessInfo.processInfo.thermalState
                if average < 0.88 || thermal == .serious || thermal == .critical {
                    stableSeconds = 0
                    await self.stepDown(core: core, reason: thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue
                        ? "temperatura alta"
                        : "\(Int((average * 100).rounded()))% de velocidad")
                    cooldown = 20
                } else if average >= 0.97 && thermal.rawValue <= ProcessInfo.ThermalState.fair.rawValue {
                    stableSeconds += 8
                    if stableSeconds >= 120 {
                        self.proposeStepUp()
                        stableSeconds = 0
                    }
                } else {
                    stableSeconds = 0
                }
            }
        }
    }

    /// Stops the tuner and stores what this session learned.
    public func endSession() {
        tunerTask?.cancel()
        tunerTask = nil
        if let session, ratioCount > 0 {
            let average = ratioSum / Double(ratioCount)
            update(game: session.game, ladderKey: session.ladderKey, count: session.ladder.count) { record in
                record.sessions += 1
                record.averageRatio = record.averageRatio.map { $0 * 0.6 + average * 0.4 } ?? average
            }
        }
        session = nil
        pendingRestartStep = nil
        lastRatio = nil
        ratioSum = 0
        ratioCount = 0
    }

    /// Turns in-game tuning off for the running session (the starting quality stays).
    public func stopLiveTuning() {
        tunerTask?.cancel()
        tunerTask = nil
        pendingRestartStep = nil
        if let session {
            statusText = "Ajuste en partida desactivado · \(session.ladder[session.level].title)"
        }
    }

    /// Called after the user accepted a pending restart (the next launch reads the stored level).
    public func clearPendingRestart() {
        pendingRestartStep = nil
    }

    private func stepDown(core: LibretroCoreAdapter, reason: String) async {
        guard var current = session else { return }
        guard current.level > 0 else {
            statusText = "Calidad mínima alcanzada (\(reason))"
            return
        }
        let from = current.ladder[current.level]
        let target = current.ladder[current.level - 1]
        for (key, value) in target.liveOptions.sorted(by: { $0.key < $1.key }) {
            await core.setCoreOption(key: key, value: value)
        }
        current.level -= 1
        session = current
        sessionDowngraded = true
        let newLevel = current.level
        update(game: current.game, ladderKey: current.ladderKey, count: current.ladder.count) { $0.level = newLevel }
        if target.needsRestart(from: from) {
            pendingRestartStep = target
            statusText = "Rendimiento bajo (\(reason)): se recomienda \(target.title)"
        } else {
            activeStep = target
            statusText = "Rendimiento bajo (\(reason)): aplicado \(target.title)"
        }
    }

    private func proposeStepUp() {
        guard let current = session, !sessionDowngraded, !upgradeProposed,
              current.level < current.ladder.count - 1 else { return }
        upgradeProposed = true
        let target = current.ladder[current.level + 1]
        update(game: current.game, ladderKey: current.ladderKey, count: current.ladder.count) { $0.level = current.level + 1 }
        statusText = "Va sobrado: la próxima partida usará \(target.title)"
    }

    // MARK: - Helpers

    private var deviceLabel: String {
        device.machine.hasPrefix("iPad") ? "iPad (\(device.tier.label))" : "iPhone (\(device.tier.label))"
    }

    private func update(game: Game, ladderKey: String, count: Int, _ change: (inout Record) -> Void) {
        let key = recordKey(game: game, ladderKey: ladderKey)
        var record = store.records[key] ?? Record(
            level: initialLevel(for: game.console, ladderKey: ladderKey, count: count),
            averageRatio: nil,
            sessions: 0,
            updatedAt: Date()
        )
        change(&record)
        record.updatedAt = Date()
        store.records[key] = record
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(store) {
            try? data.write(to: storeURL, options: .atomic)
        }
    }
}
