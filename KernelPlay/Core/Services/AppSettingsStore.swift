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
    /// PSP online play (PPSSPP ad hoc over a PRO Ad Hoc server).
    public var pspOnlineEnabled: Bool {
        didSet { persist() }
    }
    public var pspAdhocServer: String {
        didSet { persist() }
    }
    /// DS online play: DNS of a Nintendo WFC replacement (melonDS DS), or `"disabled"`.
    public var dsOnlineServer: String {
        didSet { persist() }
    }
    /// Stable per-device MAC (12 hex digits) so PSP games see the same player every session.
    private var pspMACAddress: String

    public struct OnlineServer: Hashable, Sendable {
        public let value: String
        public let label: String
        init(_ value: String, _ label: String) { self.value = value; self.label = label }
    }

    public static let pspAdhocServers: [OnlineServer] = [
        .init("socom.cc", "socom.cc (recomendado)"),
        .init("psp.gameplayer.club", "psp.gameplayer.club"),
        .init("myneighborsushicat.com", "myneighborsushicat.com")
    ]
    public static let dsOnlineServers: [OnlineServer] = [
        .init("178.62.43.212", "Kaeru WFC (recomendado)"),
        .init("95.217.77.181", "Wiimmfi"),
        .init("172.104.88.237", "AltWFC"),
        .init("disabled", "Sin conexión")
    ]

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
        var pspOnlineEnabled: Bool?
        var pspAdhocServer: String?
        var dsOnlineServer: String?
        var pspMACAddress: String?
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
            self.pspOnlineEnabled = decoded.pspOnlineEnabled ?? false
            self.pspAdhocServer = decoded.pspAdhocServer ?? "socom.cc"
            self.dsOnlineServer = decoded.dsOnlineServer ?? "178.62.43.212"
            self.pspMACAddress = decoded.pspMACAddress ?? Self.randomMAC()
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
            self.pspOnlineEnabled = false
            self.pspAdhocServer = "socom.cc"
            self.dsOnlineServer = "178.62.43.212"
            self.pspMACAddress = Self.randomMAC()
        }
    }

    /// Locally administered unicast MAC ("x2" first byte), as 12 lowercase hex digits.
    private static func randomMAC() -> String {
        var bytes = (0..<6).map { _ in UInt8.random(in: 0...255) }
        bytes[0] = (bytes[0] & 0xFC) | 0x02
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Core options for online play, merged on top of the optimizer's plan.
    private func onlineCoreOptions(for console: ConsoleID) -> [String: String] {
        switch console {
        case .psp:
            guard pspOnlineEnabled else { return ["ppsspp_enable_wlan": "disabled"] }
            var options = [
                "ppsspp_enable_wlan": "enabled",
                "ppsspp_change_pro_ad_hoc_server_address": pspAdhocServer,
                "ppsspp_enable_builtin_pro_ad_hoc_server": "disabled",
                "ppsspp_port_offset": "0"
            ]
            for (index, digit) in pspMACAddress.prefix(12).enumerated() {
                options[String(format: "ppsspp_change_mac_address%02d", index + 1)] = String(digit)
            }
            return options
        case .nds:
            if dsOnlineServer == "disabled" {
                return ["melonds_network_mode": "disabled"]
            }
            return ["melonds_network_mode": "indirect", "melonds_firmware_wfc_dns": dsOnlineServer]
        default:
            return [:]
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
            coreOptionOverrides: plan.coreOptions.merging(onlineCoreOptions(for: game.console)) { _, online in online }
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
            liveTuningEnabled: liveTuningEnabled,
            pspOnlineEnabled: pspOnlineEnabled,
            pspAdhocServer: pspAdhocServer,
            dsOnlineServer: dsOnlineServer,
            pspMACAddress: pspMACAddress
        )
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: prefsURL, options: .atomic)
        }
    }
}
