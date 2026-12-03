import Foundation

/// Phase 1 actor implementing `StreamVFSProtocol` so the UI preflight, header warm-up HUD,
/// real `Library/Caches/CloudStreamCache` lifecycle purge, and Kernel pause telemetry overlay
/// operate end-to-end before Phase 2 links the C++ HTTP/2 Range & LRU disk block engine.
public actor MockStreamVFS: StreamVFSProtocol {
    private var currentGame: Game?
    private var currentConfig: VFSConfiguration?
    private var snapshot: VFSTelemetrySnapshot = .empty()
    private var continuations: [UUID: AsyncStream<VFSTelemetrySnapshot>.Continuation] = [:]

    public init() {}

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
        guard url.scheme == "http" || url.scheme == "https" else {
            throw StreamVFSError.invalidRemoteURL
        }
        // Phase 2 executes live HTTP/2 HEAD here; Phase 1 returns synthetic probe descriptor for preview URLs.
        return VFSRemoteDescriptor(
            gameID: currentGame?.id ?? "probe",
            romURL: url,
            totalSizeBytes: currentGame?.fileSizeBytes ?? 1_073_741_824,
            supportsByteRanges: true
        )
    }

    public func open(game: Game, configuration: VFSConfiguration) async throws -> VFSRemoteDescriptor {
        let validation = game.formatValidation
        if case .rejectedSolidCompression(let ext, _) = validation {
            throw StreamVFSError.unsupportedSolidArchiveFormat(ext)
        }

        self.currentGame = game
        self.currentConfig = configuration

        let gameCacheDir = StorageLayout.gameStreamCacheDirectory(gameID: game.id)
        try? FileManager.default.createDirectory(at: gameCacheDir, withIntermediateDirectories: true)

        snapshot = VFSTelemetrySnapshot(
            gameID: game.id,
            cacheUsedBytes: 0,
            cacheCapacityBytes: configuration.cacheCapacityBytes,
            pinnedHeaderBytes: 0,
            cachedBlockCount: 0,
            evictedBlockCount: 0,
            cacheHits: 0,
            cacheMisses: 0,
            downloadSpeedBytesPerSec: 0,
            activeRAMBufferBytes: 0,
            lruIndexRAMBytes: 24_576,
            appMemoryFootprintBytes: kp_get_process_memory_footprint(),
            networkHealth: .wifi,
            headerPrefetchProgress: 0
        )
        broadcastTelemetry()

        return VFSRemoteDescriptor(
            gameID: game.id,
            romURL: game.romUrl,
            totalSizeBytes: game.fileSizeBytes,
            supportsByteRanges: true
        )
    }

    public func prefetchHeader(bytes: Int64) async throws {
        guard let game = currentGame, let config = currentConfig else {
            throw StreamVFSError.notOpened
        }

        let targetBytes = min(bytes, game.fileSizeBytes)
        let steps = 8
        let chunkBytes = targetBytes / Int64(steps)
        let blockSize = Int64(config.blockSizeBytes)

        for step in 1...steps {
            try await Task.sleep(for: .milliseconds(110))
            let downloaded = min(targetBytes, chunkBytes * Int64(step))
            let blocks = Int((downloaded + blockSize - 1) / blockSize)
            let progress = Double(step) / Double(steps)

            snapshot = VFSTelemetrySnapshot(
                gameID: game.id,
                cacheUsedBytes: downloaded,
                cacheCapacityBytes: config.cacheCapacityBytes,
                pinnedHeaderBytes: downloaded,
                cachedBlockCount: blocks,
                evictedBlockCount: 0,
                cacheHits: Int64(step * 18),
                cacheMisses: Int64(blocks),
                downloadSpeedBytesPerSec: 46.8 * 1_048_576.0,
                activeRAMBufferBytes: Int64(min(config.maxRAMDownloadBufferBytes, 16 * 1_048_576)),
                lruIndexRAMBytes: Int64(blocks * 128),
                appMemoryFootprintBytes: kp_get_process_memory_footprint(),
                networkHealth: .wifi,
                headerPrefetchProgress: progress
            )
            broadcastTelemetry()
        }
    }

    public func read(offset: Int64, length: Int, into destination: VFSUnsafeBuffer) async throws -> Int {
        guard let game = currentGame, let config = currentConfig else {
            throw StreamVFSError.notOpened
        }
        guard offset >= 0 && offset <= game.fileSizeBytes else {
            throw StreamVFSError.outOfBoundsRead(offset: offset, length: length, fileSize: game.fileSizeBytes)
        }
        let clampedLength = min(length, destination.capacity, Int(max(0, game.fileSizeBytes - offset)))
        memset(destination.baseAddress, 0, clampedLength)

        snapshot = VFSTelemetrySnapshot(
            gameID: game.id,
            cacheUsedBytes: snapshot.cacheUsedBytes,
            cacheCapacityBytes: config.cacheCapacityBytes,
            pinnedHeaderBytes: snapshot.pinnedHeaderBytes,
            cachedBlockCount: snapshot.cachedBlockCount,
            evictedBlockCount: snapshot.evictedBlockCount,
            cacheHits: snapshot.cacheHits + 1,
            cacheMisses: snapshot.cacheMisses,
            downloadSpeedBytesPerSec: 0,
            activeRAMBufferBytes: 0,
            lruIndexRAMBytes: snapshot.lruIndexRAMBytes,
            appMemoryFootprintBytes: kp_get_process_memory_footprint(),
            networkHealth: .wifi,
            headerPrefetchProgress: 1.0
        )
        broadcastTelemetry()
        return clampedLength
    }

    public func readData(offset: Int64, length: Int) async throws -> Data {
        var data = Data(count: max(0, length))
        let bytesRead = try await data.withUnsafeMutableBytes { rawBuffer -> Int in
            guard let baseAddress = rawBuffer.baseAddress else { return 0 }
            let slice = VFSUnsafeBuffer(baseAddress: baseAddress, capacity: rawBuffer.count)
            return try await read(offset: offset, length: length, into: slice)
        }
        return data.prefix(bytesRead)
    }

    public func closeAndPurge(gameID: String) async {
        StorageLayout.purgeGameStreamCache(gameID: gameID)
        currentGame = nil
        currentConfig = nil
        snapshot = .empty()
        broadcastTelemetry()
    }

    public func purgeAllStaleCaches() async {
        StorageLayout.purgeAllResidualStreamCaches()
    }

    public func handleMemoryWarning() async {
        guard let game = currentGame, let config = currentConfig else { return }
        snapshot = VFSTelemetrySnapshot(
            gameID: game.id,
            cacheUsedBytes: snapshot.cacheUsedBytes,
            cacheCapacityBytes: config.cacheCapacityBytes,
            pinnedHeaderBytes: snapshot.pinnedHeaderBytes,
            cachedBlockCount: snapshot.cachedBlockCount,
            evictedBlockCount: snapshot.evictedBlockCount,
            cacheHits: snapshot.cacheHits,
            cacheMisses: snapshot.cacheMisses,
            downloadSpeedBytesPerSec: 0,
            activeRAMBufferBytes: 0,
            lruIndexRAMBytes: snapshot.lruIndexRAMBytes,
            appMemoryFootprintBytes: kp_get_process_memory_footprint(),
            networkHealth: snapshot.networkHealth,
            headerPrefetchProgress: snapshot.headerPrefetchProgress
        )
        broadcastTelemetry()
    }

    public func currentTelemetry() async -> VFSTelemetrySnapshot {
        snapshot
    }

    private func registerContinuation(id: UUID, continuation: AsyncStream<VFSTelemetrySnapshot>.Continuation) {
        continuations[id] = continuation
        continuation.yield(snapshot)
    }

    private func unregisterContinuation(id: UUID) {
        continuations.removeValue(forKey: id)
    }

    private func broadcastTelemetry() {
        for continuation in continuations.values {
            continuation.yield(snapshot)
        }
    }
}
