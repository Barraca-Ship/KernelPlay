import Foundation

// MARK: - JIT Runtime State

/// Represents the current Darwin kernel CS_DEBUGGED JIT state and whether a console requires it.
public enum JITStatus: Equatable, Sendable {
    case available(csopsFlags: UInt32)
    case unavailable(csopsFlags: UInt32)
    case notRequired

    public var isEnabled: Bool {
        switch self {
        case .available, .notRequired:
            return true
        case .unavailable:
            return false
        }
    }

    public var localizedLabel: String {
        switch self {
        case .available:
            return "JIT activo (CS_DEBUGGED)"
        case .unavailable:
            return "JIT inactivo"
        case .notRequired:
            return "No requiere JIT"
        }
    }
}

/// Captures device physical memory capacity for Jetsam budgets (e.g., iPhone 14 Pro 6 GB / ~4 GB Jetsam vs 8 GB).
public struct DeviceMemoryProfile: Equatable, Sendable {
    public let physicalMemoryBytes: UInt64
    public let currentFootprintBytes: UInt64

    public init(physicalMemoryBytes: UInt64, currentFootprintBytes: UInt64) {
        self.physicalMemoryBytes = physicalMemoryBytes
        self.currentFootprintBytes = currentFootprintBytes
    }

    public var physicalMemoryGB: Double {
        Double(physicalMemoryBytes) / 1_073_741_824.0
    }

    /// iOS reports slightly below 8.0 GB (~7.4–7.9 GB) to user-space on 8 GB iPhones,
    /// and ~5.4–5.8 GB on 6 GB iPhones (iPhone 14 Pro, ~4 GB Jetsam ceiling).
    public var meetsSwitchRAMRecommendation: Bool {
        physicalMemoryBytes >= 6_800_000_000
    }

    public var is6GBJetsamProfile: Bool {
        physicalMemoryBytes < 6_800_000_000
    }

    public var effectiveJetsamLimitGB: Double {
        is6GBJetsamProfile ? 4.0 : 5.5
    }
}

// MARK: - Circular Cache Configuration & Telemetry Schema

/// Allowed maximum circular cache capacities in `Library/Caches/CloudStreamCache/`.
public enum VFSCacheLimitOption: Int64, CaseIterable, Codable, Identifiable, Sendable {
    case oneGB = 1_073_741_824
    case twoGB = 2_147_483_648
    case threeGB = 3_221_225_472
    case fourGB = 4_294_967_296

    public var id: Int64 { rawValue }

    public var displayTitle: String {
        switch self {
        case .oneGB: return "1 GB"
        case .twoGB: return "2 GB"
        case .threeGB: return "3 GB (Por defecto)"
        case .fourGB: return "4 GB"
        }
    }

    public var shortLabel: String {
        switch self {
        case .oneGB: return "1 GB"
        case .twoGB: return "2 GB"
        case .threeGB: return "3 GB"
        case .fourGB: return "4 GB"
        }
    }
}

/// Fixed aligned block size options for CloudStreamVFS range requests.
public enum VFSBlockSizeOption: Int, CaseIterable, Codable, Identifiable, Sendable {
    case oneMB = 1_048_576
    case twoMB = 2_097_152
    case fourMB = 4_194_304
    case eightMB = 8_388_608
    case sixteenMB = 16_777_216

    public var id: Int { rawValue }

    public var displayTitle: String {
        switch self {
        case .oneMB: return "1 MB (Retro ligero)"
        case .twoMB: return "2 MB (Wii / GC / 3DS / PSP)"
        case .fourMB: return "4 MB (Switch / 6 GB RAM)"
        case .eightMB: return "8 MB"
        case .sixteenMB: return "16 MB"
        }
    }

    public var shortLabel: String {
        "\(rawValue / 1_048_576) MB"
    }
}

public enum VFSNetworkHealth: Equatable, Sendable {
    case idle
    case wifi
    case cellular
    case reconnecting(attempt: Int)
    case offline

    public var badgeText: String {
        switch self {
        case .idle: return "En espera"
        case .wifi: return "Wi-Fi"
        case .cellular: return "5G / Móvil"
        case .reconnecting(let attempt): return "Reconectando (\(attempt))…"
        case .offline: return "Sin conexión"
        }
    }
}

/// Real-time telemetry snapshot pushed by CloudStreamVFS to the Kernel pause overlay & preflight HUD.
public struct VFSTelemetrySnapshot: Equatable, Sendable {
    public let gameID: String
    public let cacheUsedBytes: Int64
    public let cacheCapacityBytes: Int64
    public let pinnedHeaderBytes: Int64
    public let cachedBlockCount: Int
    public let evictedBlockCount: Int
    public let cacheHits: Int64
    public let cacheMisses: Int64
    public let downloadSpeedBytesPerSec: Double
    /// Strictly bounded to <= 32 MB in RAM to protect against iOS Jetsam kills.
    public let activeRAMBufferBytes: Int64
    /// Strictly bounded to < 2 MB in RAM for the LRU metadata map.
    public let lruIndexRAMBytes: Int64
    public let appMemoryFootprintBytes: UInt64
    public let networkHealth: VFSNetworkHealth
    public let headerPrefetchProgress: Double
    public let retryWaitStatus: String?
    public let timestamp: Date

    public init(
        gameID: String,
        cacheUsedBytes: Int64,
        cacheCapacityBytes: Int64,
        pinnedHeaderBytes: Int64,
        cachedBlockCount: Int,
        evictedBlockCount: Int,
        cacheHits: Int64,
        cacheMisses: Int64,
        downloadSpeedBytesPerSec: Double,
        activeRAMBufferBytes: Int64,
        lruIndexRAMBytes: Int64,
        appMemoryFootprintBytes: UInt64,
        networkHealth: VFSNetworkHealth,
        headerPrefetchProgress: Double,
        retryWaitStatus: String? = nil,
        timestamp: Date = .now
    ) {
        self.gameID = gameID
        self.cacheUsedBytes = cacheUsedBytes
        self.cacheCapacityBytes = cacheCapacityBytes
        self.pinnedHeaderBytes = pinnedHeaderBytes
        self.cachedBlockCount = cachedBlockCount
        self.evictedBlockCount = evictedBlockCount
        self.cacheHits = cacheHits
        self.cacheMisses = cacheMisses
        self.downloadSpeedBytesPerSec = downloadSpeedBytesPerSec
        self.activeRAMBufferBytes = activeRAMBufferBytes
        self.lruIndexRAMBytes = lruIndexRAMBytes
        self.appMemoryFootprintBytes = appMemoryFootprintBytes
        self.networkHealth = networkHealth
        self.headerPrefetchProgress = headerPrefetchProgress
        self.retryWaitStatus = retryWaitStatus
        self.timestamp = timestamp
    }

    public var cacheHitRate: Double {
        let total = cacheHits + cacheMisses
        guard total > 0 else { return 1.0 }
        return Double(cacheHits) / Double(total)
    }

    public var cacheUsageFormatted: String {
        let usedGB = Double(cacheUsedBytes) / 1_073_741_824.0
        let capGB = Double(cacheCapacityBytes) / 1_073_741_824.0
        return String(format: "%.2f / %.2f GB", usedGB, capGB)
    }

    public var downloadSpeedFormatted: String {
        let mbps = downloadSpeedBytesPerSec / 1_048_576.0
        return String(format: "%.1f MB/s", mbps)
    }

    public var appRAMFormatted: String {
        let gb = Double(appMemoryFootprintBytes) / 1_073_741_824.0
        if gb >= 1.0 {
            return String(format: "%.2f GB", gb)
        }
        let mb = Double(appMemoryFootprintBytes) / 1_048_576.0
        return String(format: "%.0f MB", mb)
    }

    public static func empty(gameID: String = "", capacityBytes: Int64 = VFSCacheLimitOption.threeGB.rawValue) -> VFSTelemetrySnapshot {
        VFSTelemetrySnapshot(
            gameID: gameID,
            cacheUsedBytes: 0,
            cacheCapacityBytes: capacityBytes,
            pinnedHeaderBytes: 0,
            cachedBlockCount: 0,
            evictedBlockCount: 0,
            cacheHits: 0,
            cacheMisses: 0,
            downloadSpeedBytesPerSec: 0,
            activeRAMBufferBytes: 0,
            lruIndexRAMBytes: 0,
            appMemoryFootprintBytes: 0,
            networkHealth: .idle,
            headerPrefetchProgress: 0
        )
    }
}

/// Consolidated preflight readiness result for a console or game.
public enum CoreReadinessState: Equatable, Sendable {
    case ready
    case missingSystemFiles([String])
    case requiresJIT
    case recommendedJITWithFallback
    case lowRAMWarning(recommendedGB: Int)
    case unsupportedFormat(String)

    public var badgeLabel: String {
        switch self {
        case .ready:
            return "Listo"
        case .missingSystemFiles:
            return "Faltan keys/BIOS"
        case .requiresJIT:
            return "Requiere JIT"
        case .recommendedJITWithFallback:
            return "JIT recomendado"
        case .lowRAMWarning(let gb):
            return "Requiere \(gb) GB RAM"
        case .unsupportedFormat:
            return "Formato inválido"
        }
    }

    public var isBlockingLaunch: Bool {
        switch self {
        case .missingSystemFiles, .requiresJIT, .unsupportedFormat:
            return true
        case .ready, .recommendedJITWithFallback, .lowRAMWarning:
            return false
        }
    }
}
