import Foundation
import Observation

@MainActor
@Observable
public final class AppSettingsStore {
    public static let shared = AppSettingsStore()

    public var circularCacheLimit: VFSCacheLimitOption {
        didSet { persist() }
    }
    public var defaultBlockSize: VFSBlockSizeOption {
        didSet { persist() }
    }
    public var graphicsBackend: GraphicsBackend {
        didSet { persist() }
    }
    public var resolutionScale: Double {
        didSet { persist() }
    }
    public var persistShaderCache: Bool {
        didSet { persist() }
    }
    public var iCloudSaveSyncEnabled: Bool {
        didSet { persist() }
    }
    public var webDAVSaveSyncURL: String {
        didSet { persist() }
    }
    public var touchControlsAutoHide: Bool {
        didSet { persist() }
    }
    public var videoFilterNearest: Bool {
        didSet { persist() }
    }
    /// On-device optimizer: picks resolution/engine per game and device and adapts while playing.
    public var autoOptimizeEnabled: Bool {
        didSet { persist() }
    }
    /// PS1 engine: automatic (optimizer), or forced performance/quality core.
    public var ps1EngineChoice: PS1EngineChoice {
        didSet { persist() }
    }
    /// Lets the optimizer watch FPS/temperature during play and lower quality on its own.
    /// Off: only the starting quality is chosen; nothing changes mid-game.
    public var liveTuningEnabled: Bool {
        didSet { persist() }
    }

    private struct StoredPrefs: Codable {
        var circularCacheLimit: VFSCacheLimitOption
        var defaultBlockSize: VFSBlockSizeOption
        var graphicsBackend: GraphicsBackend
        var resolutionScale: Double
        var persistShaderCache: Bool
        var iCloudSaveSyncEnabled: Bool
        var webDAVSaveSyncURL: String
        var touchControlsAutoHide: Bool
        var videoFilterNearest: Bool?
        var autoOptimizeEnabled: Bool?
        var ps1EngineChoice: PS1EngineChoice?
        var liveTuningEnabled: Bool?
    }

    private let prefsURL: URL

    private init() {
        StorageLayout.ensurePersistentDirectoriesExist()
        self.prefsURL = StorageLayout.appDataDirectory.appendingPathComponent("app_settings.json")

        if let data = try? Data(contentsOf: prefsURL),
           let decoded = try? JSONDecoder().decode(StoredPrefs.self, from: data) {
            self.circularCacheLimit = decoded.circularCacheLimit
            self.defaultBlockSize = decoded.defaultBlockSize
            self.graphicsBackend = decoded.graphicsBackend
            self.resolutionScale = decoded.resolutionScale
            self.persistShaderCache = decoded.persistShaderCache
            self.iCloudSaveSyncEnabled = decoded.iCloudSaveSyncEnabled
            self.webDAVSaveSyncURL = decoded.webDAVSaveSyncURL
            self.touchControlsAutoHide = decoded.touchControlsAutoHide
            self.videoFilterNearest = decoded.videoFilterNearest ?? true
            self.autoOptimizeEnabled = decoded.autoOptimizeEnabled ?? true
            self.ps1EngineChoice = decoded.ps1EngineChoice ?? .automatic
            self.liveTuningEnabled = decoded.liveTuningEnabled ?? true
        } else {
            self.circularCacheLimit = .threeGB
            self.defaultBlockSize = .fourMB
            self.graphicsBackend = .metal
            self.resolutionScale = 1.0
            self.persistShaderCache = true
            self.iCloudSaveSyncEnabled = false
            self.webDAVSaveSyncURL = ""
            self.touchControlsAutoHide = true
            self.videoFilterNearest = true
            self.autoOptimizeEnabled = true
            self.ps1EngineChoice = .automatic
            self.liveTuningEnabled = true
        }
    }

    public func makeVFSConfiguration(
        for game: Game,
        auth: StreamAuthCredential = .none,
        sourceProfile: StreamSourceProfile = .standard
    ) -> VFSConfiguration {
        let spec = game.consoleSpec
        let blockSize: Int
        if (sourceProfile == .teldrive || sourceProfile == .telegramDirect) && spec.id == .ps1 {
            blockSize = VFSBlockSizeOption.twoMB.rawValue
        } else {
            blockSize = spec.defaultBlockSizeBytes
        }
        let ramBufferCap = spec.maxRamBufferBytes
        let maxConcurrency: Int
        switch sourceProfile {
        case .teldrive:
            maxConcurrency = 2
        case .telegramDirect:
            maxConcurrency = spec.tier == .tier1 ? 2 : 3
        case .standard:
            maxConcurrency = spec.tier == .tier1 ? 2 : 3
        }
        let readAheadCount = (sourceProfile == .teldrive || sourceProfile == .telegramDirect) ? 1 : 2

        return VFSConfiguration(
            cacheRootDirectory: StorageLayout.cloudStreamCacheRoot,
            cacheCapacityBytes: circularCacheLimit.rawValue,
            blockSizeBytes: blockSize,
            pinnedHeaderBytes: VFSConfiguration.defaultPinnedHeaderBytes,
            maxRAMDownloadBufferBytes: ramBufferCap,
            maxConcurrentDownloads: maxConcurrency,
            readAheadBlockCount: readAheadCount,
            headerPrefetchBytes: min(game.fileSizeBytes, 32 * 1024 * 1024),
            authCredential: auth,
            sourceProfile: sourceProfile,
            maxRetryAttempts: sourceProfile == .teldrive ? 8 : 5
        )
    }

    public func makeCoreConfiguration(for game: Game) -> EmulatorCoreConfiguration {
        let plan = GameOptimizer.shared.launchPlan(
            for: game,
            autoOptimize: autoOptimizeEnabled,
            manualScale: resolutionScale,
            ps1Choice: ps1EngineChoice
        )
        return EmulatorCoreConfiguration(
            resolutionScale: plan.resolutionScale,
            graphicsBackend: graphicsBackend,
            enableShaderCache: persistShaderCache,
            cacheLimit: circularCacheLimit,
            blockSize: game.consoleSpec.defaultBlockSize,
            savesDirectory: StorageLayout.savesDirectory(console: game.console, gameID: game.id),
            systemFilesDirectory: StorageLayout.systemFilesDirectory(console: game.console),
            shaderCacheDirectory: StorageLayout.shaderCacheDirectory(console: game.console, gameID: game.id),
            ps1Engine: plan.ps1Engine,
            coreOptionOverrides: plan.coreOptions
        )
    }

    private func persist() {
        let payload = StoredPrefs(
            circularCacheLimit: circularCacheLimit,
            defaultBlockSize: defaultBlockSize,
            graphicsBackend: graphicsBackend,
            resolutionScale: resolutionScale,
            persistShaderCache: persistShaderCache,
            iCloudSaveSyncEnabled: iCloudSaveSyncEnabled,
            webDAVSaveSyncURL: webDAVSaveSyncURL,
            touchControlsAutoHide: touchControlsAutoHide,
            videoFilterNearest: videoFilterNearest,
            autoOptimizeEnabled: autoOptimizeEnabled,
            ps1EngineChoice: ps1EngineChoice,
            liveTuningEnabled: liveTuningEnabled
        )
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: prefsURL, options: .atomic)
        }
    }
}
