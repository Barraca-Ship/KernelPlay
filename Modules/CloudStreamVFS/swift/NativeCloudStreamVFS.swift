import CCloudStreamVFS
import Foundation

/// Swift `StreamVFSProtocol` implementation backed by the C++17 `CloudStreamVFS` engine (`csvfs_*` C ABI)
/// and an injected `CloudRangeTransportProvider` (by default `AppleURLSessionTransport` using native HTTP/2/3).
public actor NativeCloudStreamVFS: StreamVFSProtocol {
    private var handle: CSVFSHandle?
    private var transportBoxUnmanaged: Unmanaged<CTransportBridgeBox>?
    private var currentProvider: (any CloudRangeTransportProvider)?
    private var currentConfig: VFSConfiguration?
    private var currentGame: Game?

    private var continuations: [UUID: AsyncStream<VFSTelemetrySnapshot>.Continuation] = [:]
    private var telemetryLoopTask: Task<Void, Never>?
    private let transportFactory: @Sendable (StreamAuthCredential, Int) -> any CloudRangeTransportProvider

    public init(
        transportFactory: @escaping @Sendable (StreamAuthCredential, Int) -> any CloudRangeTransportProvider = { auth, retries in
            AppleURLSessionTransport(authCredential: auth, maxRetries: retries)
        }
    ) {
        self.transportFactory = transportFactory
    }

    deinit {
        telemetryLoopTask?.cancel()
        if let handle {
            csvfs_close(handle)
        }
        transportBoxUnmanaged?.release()
    }

    public nonisolated var telemetryUpdates: AsyncStream<VFSTelemetrySnapshot> {
        AsyncStream { continuation in
            let id = UUID()
            Task { await self.registerContinuation(id: id, continuation: continuation) }
            continuation.onTermination = { _ in
                Task { await self.unregisterContinuation(id: id) }
            }
        }
    }

    public func probeRemoteSource(url: URL, auth: StreamAuthCredential) async throws -> VFSRemoteDescriptor {
        let provider = transportFactory(auth, 3)
        let head = await Task.detached(priority: .userInitiated) {
            provider.performHead(url: url)
        }.value

        if head.statusCode == 401 || head.statusCode == 403 {
            throw StreamVFSError.authenticationFailed(statusCode: Int(head.statusCode))
        }
        guard head.acceptRangesBytes else {
            throw StreamVFSError.rangeRequestsUnsupported(statusCode: Int(head.statusCode))
        }
        guard head.contentLength > 0 else {
            throw StreamVFSError.missingContentLength
        }

        return VFSRemoteDescriptor(
            gameID: currentGame?.id ?? "probe",
            romURL: url,
            totalSizeBytes: head.contentLength,
            supportsByteRanges: true,
            eTag: head.eTag
        )
    }

    public func open(game: Game, configuration: VFSConfiguration) async throws -> VFSRemoteDescriptor {
        let validation = game.formatValidation
        if case .rejectedSolidCompression(let ext, _) = validation {
            throw StreamVFSError.unsupportedSolidArchiveFormat(ext)
        }

        if let existingGame = currentGame {
            await closeAndPurge(gameID: existingGame.id)
        }

        let provider = transportFactory(configuration.authCredential, configuration.maxRetryAttempts)
        let box = CTransportBridgeBox(provider: provider)
        let retained = Unmanaged.passRetained(box)
        let cTransport = box.makeCTransport(unmanagedPointer: retained.toOpaque())

        let result: (CSVFSHandle?, Int32) = await Task.detached(priority: .userInitiated) {
            game.id.withCString { gameIDC in
                game.romUrl.absoluteString.withCString { urlC in
                    configuration.cacheRootDirectory.path.withCString { rootC in
                        var opts = CSOpenOptions(
                            game_id: gameIDC,
                            remote_url: urlC,
                            cache_root_dir: rootC,
                            disk_cache_limit_bytes: UInt64(configuration.cacheCapacityBytes),
                            block_size_bytes: UInt32(configuration.blockSizeBytes),
                            pinned_header_bytes: UInt64(configuration.pinnedHeaderBytes),
                            max_ram_buffer_bytes: UInt32(configuration.maxRAMDownloadBufferBytes),
                            max_concurrent_downloads: UInt32(configuration.maxConcurrentDownloads),
                            read_ahead_blocks: UInt32(configuration.readAheadBlockCount),
                            known_remote_size_bytes: UInt64(max(0, game.fileSizeBytes))
                        )
                        var transportCopy = cTransport
                        var err: Int32 = 0
                        let h = csvfs_open(&opts, &transportCopy, &err)
                        return (h, err)
                    }
                }
            }
        }.value

        guard let openedHandle = result.0 else {
            retained.release()
            throw Self.mapCError(result.1)
        }

        self.handle = openedHandle
        self.transportBoxUnmanaged = retained
        self.currentProvider = provider
        self.currentConfig = configuration
        self.currentGame = game

        let totalSize = csvfs_get_size(openedHandle)
        startTelemetryPolling()

        return VFSRemoteDescriptor(
            gameID: game.id,
            romURL: game.romUrl,
            totalSizeBytes: totalSize,
            supportsByteRanges: true
        )
    }

    public func prefetchHeader(bytes: Int64) async throws {
        guard let handle else { throw StreamVFSError.notOpened }
        let target = UInt64(max(0, bytes))
        let status = await Task.detached(priority: .userInitiated) {
            csvfs_prefetch_header(handle, target)
        }.value

        broadcastCurrentTelemetry(headerProgressOverride: status == CSVFS_OK ? 1.0 : nil)
        if status != CSVFS_OK {
            throw Self.mapCError(status)
        }
    }

    public func read(offset: Int64, length: Int, into destination: VFSUnsafeBuffer) async throws -> Int {
        guard let handle else { throw StreamVFSError.notOpened }
        guard offset >= 0 && length >= 0 && length <= destination.capacity else {
            throw StreamVFSError.outOfBoundsRead(
                offset: offset,
                length: length,
                fileSize: csvfs_get_size(handle)
            )
        }
        if length == 0 { return 0 }

        let bytesRead = await Task.detached(priority: .userInitiated) {
            csvfs_read(handle, UInt64(offset), destination.baseAddress, length)
        }.value

        if bytesRead < 0 {
            throw Self.mapCError(Int32(bytesRead))
        }
        return Int(bytesRead)
    }

    public func readData(offset: Int64, length: Int) async throws -> Data {
        var buffer = Data(count: max(0, length))
        let bytesRead = try await buffer.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            let slice = VFSUnsafeBuffer(baseAddress: base, capacity: raw.count)
            return try await read(offset: offset, length: length, into: slice)
        }
        return buffer.prefix(bytesRead)
    }

    /// Exposes the underlying `CSVFSHandle` for Phase 3/4 C++ & C# core adapters.
    public func unsafeCHandle() -> CSVFSHandle? {
        handle
    }

    /// Builds an isolated `CSStreamVTable` injected across `dlopen(..., RTLD_LOCAL)` framework boundaries.
    public func makeStreamVTable() -> CSStreamVTable? {
        guard let handle else { return nil }
        return csvfs_make_vtable(handle)
    }

    public func closeAndPurge(gameID: String) async {
        telemetryLoopTask?.cancel()
        telemetryLoopTask = nil

        if let handle {
            await Task.detached(priority: .userInitiated) {
                csvfs_close(handle)
            }.value
            self.handle = nil
        }

        transportBoxUnmanaged?.release()
        transportBoxUnmanaged = nil
        currentProvider = nil
        currentConfig = nil
        currentGame = nil

        StorageLayout.purgeGameStreamCache(gameID: gameID)
        broadcastSnapshot(.empty(gameID: gameID))
    }

    public func purgeAllStaleCaches() async {
        StorageLayout.cloudStreamCacheRoot.path.withCString { rootC in
            _ = csvfs_purge_cache(rootC, nil)
        }
    }

    public func handleMemoryWarning() async {
        if let handle {
            csvfs_handle_memory_warning(handle)
        }
        broadcastCurrentTelemetry()
    }

    public func currentTelemetry() async -> VFSTelemetrySnapshot {
        buildSnapshot()
    }

    // MARK: - Telemetry Helpers

    private func startTelemetryPolling() {
        telemetryLoopTask?.cancel()
        telemetryLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.broadcastCurrentTelemetry()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func broadcastCurrentTelemetry(headerProgressOverride: Double? = nil) {
        let snap = buildSnapshot(headerProgressOverride: headerProgressOverride)
        broadcastSnapshot(snap)
    }

    private func broadcastSnapshot(_ snap: VFSTelemetrySnapshot) {
        for continuation in continuations.values {
            continuation.yield(snap)
        }
    }

    private func buildSnapshot(headerProgressOverride: Double? = nil) -> VFSTelemetrySnapshot {
        guard let handle, let game = currentGame else {
            return .empty()
        }
        var cTel = CSTelemetry()
        csvfs_get_telemetry(handle, &cTel)

        let headerTarget = max(1.0, Double(currentConfig?.headerPrefetchBytes ?? 1))
        let computedProgress = min(1.0, Double(cTel.disk_cache_used_bytes) / headerTarget)
        let networkHealth: VFSNetworkHealth = (currentProvider as? AppleURLSessionTransport)?.currentNetworkHealth ?? .wifi

        return VFSTelemetrySnapshot(
            gameID: game.id,
            cacheUsedBytes: Int64(cTel.disk_cache_used_bytes),
            cacheCapacityBytes: Int64(cTel.disk_cache_limit_bytes),
            pinnedHeaderBytes: Int64(cTel.pinned_header_bytes),
            cachedBlockCount: Int(cTel.cached_block_count),
            evictedBlockCount: Int(cTel.evicted_block_count),
            cacheHits: Int64(cTel.cache_hits),
            cacheMisses: Int64(cTel.cache_misses),
            downloadSpeedBytesPerSec: cTel.instant_speed_mbps * 1_048_576.0,
            activeRAMBufferBytes: Int64(cTel.ram_buffer_used_bytes),
            lruIndexRAMBytes: Int64(cTel.lru_index_ram_bytes),
            appMemoryFootprintBytes: kp_get_process_memory_footprint(),
            networkHealth: networkHealth,
            headerPrefetchProgress: headerProgressOverride ?? computedProgress
        )
    }

    private func registerContinuation(id: UUID, continuation: AsyncStream<VFSTelemetrySnapshot>.Continuation) {
        continuations[id] = continuation
        continuation.yield(buildSnapshot())
    }

    private func unregisterContinuation(id: UUID) {
        continuations.removeValue(forKey: id)
    }

    private static func mapCError(_ code: Int32) -> StreamVFSError {
        switch code {
        case CSVFS_ERR_RANGE_UNSUPPORTED:
            return .rangeRequestsUnsupported(statusCode: 200)
        case CSVFS_ERR_AUTH:
            return .authenticationFailed(statusCode: 401)
        case CSVFS_ERR_OUT_OF_BOUNDS:
            return .outOfBoundsRead(offset: 0, length: 0, fileSize: 0)
        case CSVFS_ERR_DISK_FULL:
            return .diskSpaceExhausted
        case CSVFS_ERR_CANCELLED:
            return .networkFailure("Operación cancelada")
        default:
            return .networkFailure("Código VFS \(code)")
        }
    }
}
