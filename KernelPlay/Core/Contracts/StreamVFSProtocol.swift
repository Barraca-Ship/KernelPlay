import Foundation

// MARK: - CloudStreamVFS Authentication & Configuration

public enum SourceAuthType: String, Codable, CaseIterable, Identifiable, Sendable {
    case none
    case bearer
    case cookie
    case basic
    case awsSigV4 = "aws_sigv4"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .none: return "Sin autenticación (HTTPS directo)"
        case .bearer: return "Bearer JWT / Token"
        case .cookie: return "Cookie (access_token / teldrive_access)"
        case .basic: return "Basic Auth (WebDAV)"
        case .awsSigV4: return "AWS SigV4 (S3 / Cloudflare R2)"
        }
    }
}

public enum StreamAuthCredential: Equatable, Sendable {
    case none
    case bearer(token: String)
    case cookie(value: String)
    case basic(username: String, password: String)
    case awsSigV4(accessKey: String, secretKey: String, region: String, service: String)
}

public enum StreamSourceProfile: String, Codable, Equatable, Sendable {
    case standard
    case teldrive
    case telegramDirect
}

public struct VFSConfiguration: Equatable, Sendable {
    /// Strict path inside `Library/Caches/CloudStreamCache/<gameId>/` — purged to 0 bytes on exit.
    public let cacheRootDirectory: URL
    public let cacheCapacityBytes: Int64
    public let blockSizeBytes: Int
    /// First 32–64 MB pinned in the circular cache to avoid re-downloading partition/header tables.
    public let pinnedHeaderBytes: Int64
    /// Strict RAM ceiling for concurrent HTTP Range transfer buffers (12 MB Switch/6GB, 24 MB mid-tier, max 32 MB).
    public let maxRAMDownloadBufferBytes: Int
    /// Concurrency limit enforced alongside `maxRAMDownloadBufferBytes` (2–3 blocks max, 2 for Teldrive).
    public let maxConcurrentDownloads: Int
    /// Sequential read-ahead blocks queued at lower priority after each sequential cache miss.
    public let readAheadBlockCount: Int
    /// Initial header warm-up range fetched before entering the Metal/SDL2 render surface.
    public let headerPrefetchBytes: Int64
    public let authCredential: StreamAuthCredential
    public let sourceProfile: StreamSourceProfile
    public let maxRetryAttempts: Int

    public static let defaultRAMDownloadBufferCap = 32 * 1024 * 1024
    public static let switch6GBRamBufferLimit = 12 * 1024 * 1024
    public static let midTierRamBufferLimit = 24 * 1024 * 1024
    public static let defaultPinnedHeaderBytes: Int64 = 32 * 1024 * 1024

    public init(
        cacheRootDirectory: URL,
        cacheCapacityBytes: Int64 = VFSCacheLimitOption.threeGB.rawValue,
        blockSizeBytes: Int = VFSBlockSizeOption.fourMB.rawValue,
        pinnedHeaderBytes: Int64 = VFSConfiguration.defaultPinnedHeaderBytes,
        maxRAMDownloadBufferBytes: Int = VFSConfiguration.switch6GBRamBufferLimit,
        maxConcurrentDownloads: Int = 3,
        readAheadBlockCount: Int = 2,
        headerPrefetchBytes: Int64 = 32 * 1024 * 1024,
        authCredential: StreamAuthCredential = .none,
        sourceProfile: StreamSourceProfile = .standard,
        maxRetryAttempts: Int = 5
    ) {
        self.cacheRootDirectory = cacheRootDirectory
        let safeBlock = max(64 * 1024, blockSizeBytes)
        self.blockSizeBytes = safeBlock
        self.cacheCapacityBytes = max(Int64(safeBlock), cacheCapacityBytes)
        self.pinnedHeaderBytes = min(max(0, pinnedHeaderBytes), 64 * 1024 * 1024)
        let boundedRAM = min(max(safeBlock, maxRAMDownloadBufferBytes), Self.defaultRAMDownloadBufferCap)
        self.maxRAMDownloadBufferBytes = boundedRAM
        self.sourceProfile = sourceProfile
        let ramBoundConc = max(1, boundedRAM / safeBlock)
        let requestedConc = sourceProfile == .teldrive ? min(2, maxConcurrentDownloads) : maxConcurrentDownloads
        self.maxConcurrentDownloads = min(max(1, requestedConc), ramBoundConc)
        self.readAheadBlockCount = sourceProfile == .teldrive
            ? min(1, max(0, readAheadBlockCount))
            : max(0, readAheadBlockCount)
        self.headerPrefetchBytes = headerPrefetchBytes
        self.authCredential = authCredential
        self.maxRetryAttempts = sourceProfile == .teldrive ? max(8, maxRetryAttempts) : max(1, maxRetryAttempts)
    }
}

// MARK: - Remote File Descriptor & Errors

public struct VFSRemoteDescriptor: Equatable, Sendable {
    public let gameID: String
    public let romURL: URL
    public let totalSizeBytes: Int64
    public let supportsByteRanges: Bool
    public let eTag: String?
    public let lastModified: String?

    public init(
        gameID: String,
        romURL: URL,
        totalSizeBytes: Int64,
        supportsByteRanges: Bool,
        eTag: String? = nil,
        lastModified: String? = nil
    ) {
        self.gameID = gameID
        self.romURL = romURL
        self.totalSizeBytes = totalSizeBytes
        self.supportsByteRanges = supportsByteRanges
        self.eTag = eTag
        self.lastModified = lastModified
    }
}

public enum StreamVFSError: LocalizedError, Equatable, Sendable {
    case invalidRemoteURL
    case rangeRequestsUnsupported(statusCode: Int)
    case missingContentLength
    case unsupportedSolidArchiveFormat(String)
    case authenticationFailed(statusCode: Int)
    case networkFailure(String)
    case diskSpaceExhausted
    case notOpened
    case outOfBoundsRead(offset: Int64, length: Int, fileSize: Int64)

    public var errorDescription: String? {
        switch self {
        case .invalidRemoteURL:
            return "La URL remota de la ROM no es válida."
        case .rangeRequestsUnsupported(let code):
            return "El servidor remoto no soporta cabeceras HTTP Range (código \(code))."
        case .missingContentLength:
            return "El servidor no devolvió Content-Length en la comprobación HEAD."
        case .unsupportedSolidArchiveFormat(let ext):
            return "El formato .\(ext) usa compresión sólida y no permite streaming por bloques."
        case .authenticationFailed(let code):
            return "Error de autenticación con la fuente remota (HTTP \(code))."
        case .networkFailure(let reason):
            return "Fallo de red durante la lectura en streaming: \(reason)"
        case .diskSpaceExhausted:
            return "Espacio insuficiente en el dispositivo para la caché circular."
        case .notOpened:
            return "CloudStreamVFS no tiene ningún juego abierto actualmente."
        case .outOfBoundsRead(let offset, let length, let size):
            return "Lectura fuera de límites (offset: \(offset), len: \(length), tamaño: \(size))."
        }
    }
}

/// Sendable wrapper for caller-owned native C/C++/C# memory slices passed into CloudStreamVFS.
public struct VFSUnsafeBuffer: @unchecked Sendable {
    public let baseAddress: UnsafeMutableRawPointer
    public let capacity: Int

    public init(baseAddress: UnsafeMutableRawPointer, capacity: Int) {
        self.baseAddress = baseAddress
        self.capacity = capacity
    }
}

// MARK: - Core VFS Contract

/// In-process Virtual File System implemented in C++/Swift (Phase 2) and exposed via C ABI to
/// Dolphin (`DiscIO::BlobReader`), PPSSPP (`FileLoader`), Azahar (`FileSys::IOFile`), and C# (`LibHac.Fs.IStorage`).
public protocol StreamVFSProtocol: AnyObject, Sendable {
    /// Executes an HTTP HEAD preflight check verifying `Accept-Ranges: bytes` and `Content-Length`.
    func probeRemoteSource(url: URL, auth: StreamAuthCredential) async throws -> VFSRemoteDescriptor

    /// Opens a streaming session for `game` using a strict circular LRU disk cache under `Library/Caches`.
    func open(game: Game, configuration: VFSConfiguration) async throws -> VFSRemoteDescriptor

    /// Pre-warms and pins the initial header/partition blocks (`~32-48 MB`) before launching rendering.
    func prefetchHeader(bytes: Int64) async throws

    /// Random-access read translating byte ranges to fixed blocks, deduplicating concurrent misses,
    /// using `pread()` on hits, and scheduling background read-ahead for `[block+1, block+2]`.
    func read(offset: Int64, length: Int, into destination: VFSUnsafeBuffer) async throws -> Int

    /// Convenience Swift Data read for tests and Tier 5 adapters.
    func readData(offset: Int64, length: Int) async throws -> Data

    /// Immediately deletes `Library/Caches/CloudStreamCache/<gameId>/` leaving 0 bytes of ROMs at rest.
    func closeAndPurge(gameID: String) async

    /// Crash-recovery sweep executed at app launch to wipe any orphaned cache directories.
    func purgeAllStaleCaches() async

    /// Drops transient in-flight RAM buffers on `didReceiveMemoryWarningNotification` without purging saves.
    func handleMemoryWarning() async

    /// Returns the latest telemetry snapshot (cache usage, hit rate, download MB/s, Jetsam footprint).
    func currentTelemetry() async -> VFSTelemetrySnapshot

    /// Async stream of telemetry updates for the invisible preflight HUD and Kernel pause overlay.
    var telemetryUpdates: AsyncStream<VFSTelemetrySnapshot> { get }
}
