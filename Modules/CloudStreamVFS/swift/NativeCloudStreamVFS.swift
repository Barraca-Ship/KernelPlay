import CCloudStreamVFS
import Foundation

private struct SendableVFSHandle: @unchecked Sendable {
    let raw: CSVFSHandle
}

private struct SendableBridgeContext: @unchecked Sendable {
    let retained: Unmanaged<CTransportBridgeBox>
    let box: CTransportBridgeBox
}

public struct SendableCSStreamVTable: @unchecked Sendable {
    public let vtable: CSStreamVTable

    public init(vtable: CSStreamVTable) {
        self.vtable = vtable
    }
}

/// Swift `StreamVFSProtocol` implementation backed by the C++17 `CloudStreamVFS` engine (`csvfs_*` C ABI)
/// and an injected `CloudRangeTransportProvider` (by default `AppleURLSessionTransport` using native HTTP/2/3).
public actor NativeCloudStreamVFS: StreamVFSProtocol {
    private var handleBox: SendableVFSHandle?
    private var handle: CSVFSHandle? { handleBox?.raw }
    private var transportBoxUnmanaged: Unmanaged<CTransportBridgeBox>?
    private var currentProvider: (any CloudRangeTransportProvider)?
    private var currentConfig: VFSConfiguration?
    private var currentGame: Game?

    private var continuations: [UUID: AsyncStream<VFSTelemetrySnapshot>.Continuation] = [:]
    private var telemetryLoopTask: Task<Void, Never>?
    private let transportFactory: @Sendable (StreamAuthCredential, StreamSourceProfile, Int) -> any CloudRangeTransportProvider
    private let usesCustomTransportFactory: Bool

    public init(
        transportFactory: (@Sendable (StreamAuthCredential, StreamSourceProfile, Int) -> any CloudRangeTransportProvider)? = nil
    ) {
        if let transportFactory {
            self.transportFactory = transportFactory
            self.usesCustomTransportFactory = true
        } else {
            self.transportFactory = { auth, profile, retries in
                AppleURLSessionTransport(authCredential: auth, sourceProfile: profile, maxRetries: retries)
            }
            self.usesCustomTransportFactory = false
        }
    }

    private func resolveProvider(
        for url: URL,
        auth: StreamAuthCredential,
        profile: StreamSourceProfile,
        retries: Int
    ) -> any CloudRangeTransportProvider {
        if !usesCustomTransportFactory && url.scheme?.lowercased() == "tgdirect" {
            return TelegramDirectTransport()
        }
        if !usesCustomTransportFactory && url.isFileURL {
            return LocalFileRangeTransport()
        }
        return transportFactory(auth, profile, retries)
    }

    deinit {
        telemetryLoopTask?.cancel()
        if let rawHandle = handleBox?.raw {
            csvfs_close(rawHandle)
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
        let provider = resolveProvider(for: url, auth: auth, profile: .standard, retries: 3)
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

        let provider = resolveProvider(
            for: game.romUrl,
            auth: configuration.authCredential,
            profile: configuration.sourceProfile,
            retries: configuration.maxRetryAttempts
        )
        let box = CTransportBridgeBox(provider: provider)
        let retained = Unmanaged.passRetained(box)
        let bridgeCtx = SendableBridgeContext(retained: retained, box: box)

        let result: (SendableVFSHandle?, Int32) = await Task.detached(priority: .userInitiated) {
            let cTransport = bridgeCtx.box.makeCTransport(unmanagedPointer: bridgeCtx.retained.toOpaque())
            return game.id.withCString { gameIDC in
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
                        return (h.map(SendableVFSHandle.init), err)
                    }
                }
            }
        }.value

        guard let openedBox = result.0 else {
            retained.release()
            throw Self.mapCError(result.1)
        }

        self.handleBox = openedBox
        self.transportBoxUnmanaged = retained
        self.currentProvider = provider
        self.currentConfig = configuration
        self.currentGame = game

        let totalSize = csvfs_get_size(openedBox.raw)
        startTelemetryPolling()

        return VFSRemoteDescriptor(
            gameID: game.id,
            romURL: game.romUrl,
            totalSizeBytes: totalSize,
            supportsByteRanges: true
        )
    }

    public func prefetchHeader(bytes: Int64) async throws {
        guard let handleBox else { throw StreamVFSError.notOpened }
        let target = UInt64(max(0, bytes))
        let status = await Task.detached(priority: .userInitiated) {
            csvfs_prefetch_header(handleBox.raw, target)
        }.value

        broadcastCurrentTelemetry(headerProgressOverride: status == Int32(CSVFS_OK) ? 1.0 : nil)
        if status != Int32(CSVFS_OK) {
            throw Self.mapCError(status)
        }
    }

    public func read(offset: Int64, length: Int, into destination: VFSUnsafeBuffer) async throws -> Int {
        guard let handleBox else { throw StreamVFSError.notOpened }
        guard offset >= 0 && length >= 0 && length <= destination.capacity else {
            throw StreamVFSError.outOfBoundsRead(
                offset: offset,
                length: length,
                fileSize: csvfs_get_size(handleBox.raw)
            )
        }
        if length == 0 { return 0 }

        let bytesRead = await Task.detached(priority: .userInitiated) {
            csvfs_read(handleBox.raw, UInt64(offset), destination.baseAddress, length)
        }.value

        if bytesRead < 0 {
            throw Self.mapCError(Int32(bytesRead))
        }
        return Int(bytesRead)
    }

    public func readData(offset: Int64, length: Int) async throws -> Data {
        guard length > 0 else { return Data() }
        let rawPtr = UnsafeMutableRawPointer.allocate(byteCount: length, alignment: 8)
        defer { rawPtr.deallocate() }
        let slice = VFSUnsafeBuffer(baseAddress: rawPtr, capacity: length)
        let bytesRead = try await read(offset: offset, length: length, into: slice)
        return Data(bytes: rawPtr, count: bytesRead)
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

    public func makeSendableStreamVTable() -> SendableCSStreamVTable? {
        guard let vtable = makeStreamVTable() else { return nil }
        return SendableCSStreamVTable(vtable: vtable)
    }

    public func closeAndPurge(gameID: String) async {
        telemetryLoopTask?.cancel()
        telemetryLoopTask = nil

        if let handleBox {
            await Task.detached(priority: .userInitiated) {
                csvfs_close(handleBox.raw)
            }.value
            self.handleBox = nil
        }

        let closedProvider = currentProvider
        transportBoxUnmanaged?.release()
        transportBoxUnmanaged = nil
        currentProvider = nil
        closedProvider?.onStreamClosed()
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
        let networkHealth: VFSNetworkHealth = currentProvider?.currentNetworkHealth ?? .wifi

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
            headerPrefetchProgress: headerProgressOverride ?? computedProgress,
            retryWaitStatus: currentProvider?.currentRetryWaitStatus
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
        switch Int(code) {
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
