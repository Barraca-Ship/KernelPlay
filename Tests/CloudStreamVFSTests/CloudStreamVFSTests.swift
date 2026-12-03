import CCloudStreamVFS
import Foundation
import XCTest
@testable import KernelPlay

private struct SendableTestHandle: @unchecked Sendable {
    let raw: CSVFSHandle
}

final class CloudStreamVFSTests: XCTestCase {
    /// Set to `true` manually when running a full 3 GB / 4 MB physical disk stress test on macOS/iPhone.
    static let enableHeavy3GBStressTest = false

    private var tempCacheRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempCacheRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("KernelPlayVFSTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempCacheRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempCacheRoot {
            try? FileManager.default.removeItem(at: tempCacheRoot)
        }
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func openTestVFS(
        gameID: String = "test-16gb-game",
        transport: MockRangeTransport,
        diskLimitBytes: UInt64,
        blockSizeBytes: UInt32,
        pinnedHeaderBytes: UInt64,
        maxRamBufferBytes: UInt32 = 12 * 1024 * 1024,
        maxConcurrentDownloads: UInt32 = 2,
        readAheadBlocks: UInt32 = 0
    ) throws -> (handle: CSVFSHandle, retainedBox: Unmanaged<CTransportBridgeBox>) {
        let box = CTransportBridgeBox(provider: transport)
        let retained = Unmanaged.passRetained(box)
        var cTransport = box.makeCTransport(unmanagedPointer: retained.toOpaque())
        var openError: Int32 = 0

        let handle: CSVFSHandle? = gameID.withCString { gameC in
            "https://mock.kernelplay.local/roms/test.xci".withCString { urlC in
                tempCacheRoot.path.withCString { rootC in
                    var opts = CSOpenOptions(
                        game_id: gameC,
                        remote_url: urlC,
                        cache_root_dir: rootC,
                        disk_cache_limit_bytes: diskLimitBytes,
                        block_size_bytes: blockSizeBytes,
                        pinned_header_bytes: pinnedHeaderBytes,
                        max_ram_buffer_bytes: maxRamBufferBytes,
                        max_concurrent_downloads: maxConcurrentDownloads,
                        read_ahead_blocks: readAheadBlocks,
                        known_remote_size_bytes: 0
                    )
                    return csvfs_open(&opts, &cTransport, &openError)
                }
            }
        }

        guard let handle else {
            retained.release()
            XCTFail("csvfs_open failed with error code \(openError)")
            throw NSError(domain: "CloudStreamVFSTests", code: Int(openError))
        }
        return (handle, retained)
    }

    private func closeTestVFS(_ handle: CSVFSHandle, _ retainedBox: Unmanaged<CTransportBridgeBox>) {
        csvfs_close(handle)
        retainedBox.release()
    }

    private func assertReadsMatch16GB(
        handle: CSVFSHandle,
        offset: UInt64,
        length: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        var buffer = [UInt8](repeating: 0, count: length)
        let readCount = buffer.withUnsafeMutableBytes { raw -> Int64 in
            csvfs_read(handle, offset, raw.baseAddress, length)
        }
        XCTAssertEqual(readCount, Int64(length), "Unexpected read length at offset \(offset)", file: file, line: line)
        for i in 0..<length {
            let expected = MockRangeTransport.expectedByte(at: offset + UInt64(i))
            if buffer[i] != expected {
                XCTFail(
                    "Byte mismatch at offset \(offset + UInt64(i)): expected \(expected), got \(buffer[i])",
                    file: file,
                    line: line
                )
                return
            }
        }
    }

    // MARK: - 1. 16 GB Random, Misaligned & Multi-Block Boundary Reads

    func test16GBRandomMisalignedAndCrossBlockReads() throws {
        let blockSize: UInt32 = 64 * 1024 // 64 KB fast blocks over 16 GB logical file
        let transport = MockRangeTransport()
        let (handle, box) = try openTestVFS(
            transport: transport,
            diskLimitBytes: 2 * 1024 * 1024,
            blockSizeBytes: blockSize,
            pinnedHeaderBytes: 256 * 1024,
            readAheadBlocks: 0
        )
        defer { closeTestVFS(handle, box) }

        XCTAssertEqual(csvfs_get_size(handle), Int64(MockRangeTransport.virtual16GBSize))
        XCTAssertEqual(transport.headRequestCount, 1)

        // Offset 0 unaligned
        assertReadsMatch16GB(handle: handle, offset: 3, length: 4099)

        // Crosses boundary between 2 blocks (64 KB - 512 .. 64 KB + 1024)
        assertReadsMatch16GB(handle: handle, offset: UInt64(blockSize) - 512, length: 1536)

        // Spans 3 consecutive blocks around 8 GB mark
        let eightGB: UInt64 = 8 * 1024 * 1024 * 1024
        assertReadsMatch16GB(handle: handle, offset: eightGB - 1024, length: Int(blockSize) + 4096)

        // Near end of 16 GB virtual file
        let tailOffset = MockRangeTransport.virtual16GBSize - 13_337
        assertReadsMatch16GB(handle: handle, offset: tailOffset, length: 13_337)
    }

    // MARK: - 2. Circular LRU Eviction & Disk-Only Header Pinning

    func testCircularLRUEvictionAndHeaderPinningOnDisk() throws {
        let blockSize: UInt32 = 64 * 1024      // 64 KB
        let diskLimit: UInt64 = 1024 * 1024    // 1 MB -> 16 slots total
        let pinnedHeader: UInt64 = 256 * 1024  // 4 pinned header slots (blocks 0, 1, 2, 3)

        let transport = MockRangeTransport()
        let (handle, box) = try openTestVFS(
            transport: transport,
            diskLimitBytes: diskLimit,
            blockSizeBytes: blockSize,
            pinnedHeaderBytes: pinnedHeader,
            readAheadBlocks: 0
        )
        defer { closeTestVFS(handle, box) }

        // Warm pinned header (blocks 0..3)
        XCTAssertEqual(csvfs_prefetch_header(handle, pinnedHeader), Int32(CSVFS_OK))
        let httpAfterHeader = transport.rangeRequestCount
        XCTAssertEqual(httpAfterHeader, 4)

        // Read 20 non-pinned blocks (blocks 4..23), exceeding the 12 non-pinned slots
        for blockIdx: UInt64 in 4..<24 {
            assertReadsMatch16GB(handle: handle, offset: blockIdx * UInt64(blockSize) + 17, length: 512)
        }

        var telemetry = CSTelemetry()
        XCTAssertEqual(csvfs_get_telemetry(handle, &telemetry), Int32(CSVFS_OK))
        XCTAssertLessThanOrEqual(telemetry.disk_cache_used_bytes, diskLimit)
        XCTAssertGreaterThanOrEqual(telemetry.evicted_block_count, 8)
        XCTAssertLessThan(telemetry.lru_index_ram_bytes, 2 * 1024 * 1024)

        // Verify pinned header blocks (0..3) are STILL on disk with 0 extra HTTP requests
        let httpBeforeHeaderRecheck = transport.rangeRequestCount
        for headerBlock: UInt64 in 0..<4 {
            assertReadsMatch16GB(handle: handle, offset: headerBlock * UInt64(blockSize) + 100, length: 256)
        }
        XCTAssertEqual(transport.rangeRequestCount, httpBeforeHeaderRecheck, "Pinned header blocks must not be evicted")

        // Block 23 is still hot MRU -> 0 extra HTTP requests
        assertReadsMatch16GB(handle: handle, offset: 23 * UInt64(blockSize) + 9, length: 128)
        XCTAssertEqual(transport.rangeRequestCount, httpBeforeHeaderRecheck)

        // Block 4 was evicted -> must re-fetch cleanly and return exact bytes
        assertReadsMatch16GB(handle: handle, offset: 4 * UInt64(blockSize) + 9, length: 128)
        XCTAssertEqual(transport.rangeRequestCount, httpBeforeHeaderRecheck + 1)
    }

    // MARK: - 3. Concurrent Deduplication (8 Threads -> 1 HTTP Range Request)

    func testConcurrentDeduplication8ThreadsSingleHTTPRequest() throws {
        let blockSize: UInt32 = 64 * 1024
        let transport = MockRangeTransport(simulatedDelaySeconds: 0.04)
        let (handle, box) = try openTestVFS(
            transport: transport,
            diskLimitBytes: 1024 * 1024,
            blockSizeBytes: blockSize,
            pinnedHeaderBytes: 0,
            maxConcurrentDownloads: 2,
            readAheadBlocks: 0
        )
        defer { closeTestVFS(handle, box) }

        let targetOffset: UInt64 = 100 * UInt64(blockSize) + 256
        let readLen = 2048
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "test.dedup.concurrent", attributes: .concurrent)
        let resultsLock = NSLock()
        var failures: [String] = []
        let sendableHandle = SendableTestHandle(raw: handle)

        for threadID in 0..<8 {
            group.enter()
            queue.async {
                var buf = [UInt8](repeating: 0, count: readLen)
                let bytesRead = buf.withUnsafeMutableBytes { raw in
                    csvfs_read(sendableHandle.raw, targetOffset, raw.baseAddress, readLen)
                }
                if bytesRead != Int64(readLen) {
                    resultsLock.lock()
                    failures.append("Thread \(threadID) got \(bytesRead) bytes")
                    resultsLock.unlock()
                } else {
                    for i in 0..<readLen {
                        let exp = MockRangeTransport.expectedByte(at: targetOffset + UInt64(i))
                        if buf[i] != exp {
                            resultsLock.lock()
                            failures.append("Thread \(threadID) mismatch at \(i)")
                            resultsLock.unlock()
                            break
                        }
                    }
                }
                group.leave()
            }
        }

        XCTAssertEqual(group.wait(timeout: .now() + 5.0), .success)
        XCTAssertTrue(failures.isEmpty, "Failures: \(failures)")
        XCTAssertEqual(transport.rangeRequestCount, 1, "8 concurrent readers of the same block must trigger exactly 1 HTTP request")
    }

    // MARK: - 4. Asynchronous Read-Ahead & Cancellation on Random Jump

    func testReadAheadSequentialAndCancellationOnRandomJump() throws {
        let blockSize: UInt32 = 64 * 1024
        let transport = MockRangeTransport(simulatedDelaySeconds: 0.0)
        let (handle, box) = try openTestVFS(
            transport: transport,
            diskLimitBytes: 2 * 1024 * 1024,
            blockSizeBytes: blockSize,
            pinnedHeaderBytes: 0,
            readAheadBlocks: 2
        )
        defer { closeTestVFS(handle, box) }

        // Reading at offset 0 triggers background read-ahead for blocks 1 & 2
        assertReadsMatch16GB(handle: handle, offset: 0, length: 4096)

        // Wait deterministically up to 1s for the 2 background read-ahead blocks
        var telemetry = CSTelemetry()
        let deadline = Date().addingTimeInterval(1.0)
        while Date() < deadline {
            csvfs_get_telemetry(handle, &telemetry)
            if telemetry.read_ahead_completed >= 2 { break }
            Thread.sleep(forTimeInterval: 0.005)
        }
        XCTAssertGreaterThanOrEqual(telemetry.read_ahead_completed, 2)
        let missesAfterBlock0 = telemetry.cache_misses
        let hitsAfterBlock0 = telemetry.cache_hits

        assertReadsMatch16GB(handle: handle, offset: 1 * UInt64(blockSize) + 64, length: 512)
        assertReadsMatch16GB(handle: handle, offset: 2 * UInt64(blockSize) + 64, length: 512)
        csvfs_get_telemetry(handle, &telemetry)
        XCTAssertEqual(telemetry.cache_misses, missesAfterBlock0, "Blocks 1 and 2 must be served from read-ahead cache with 0 new misses")
        XCTAssertEqual(telemetry.cache_hits, hitsAfterBlock0 + 2)

        // Cancellation test: use slight latency so read-ahead blocks remain queued during jump
        let slowTransport = MockRangeTransport(simulatedDelaySeconds: 0.08)
        let (slowHandle, slowBox) = try openTestVFS(
            gameID: "test-ra-cancel",
            transport: slowTransport,
            diskLimitBytes: 2 * 1024 * 1024,
            blockSizeBytes: blockSize,
            pinnedHeaderBytes: 0,
            maxConcurrentDownloads: 1,
            readAheadBlocks: 2
        )
        defer { closeTestVFS(slowHandle, slowBox) }

        // Sequential pair 10 -> 11 queues 12 & 13 in background
        assertReadsMatch16GB(handle: slowHandle, offset: 10 * UInt64(blockSize), length: 128)
        assertReadsMatch16GB(handle: slowHandle, offset: 11 * UInt64(blockSize), length: 128)
        Thread.sleep(forTimeInterval: 0.002)

        // Random jump far away should cancel pending queued read-ahead blocks
        assertReadsMatch16GB(handle: slowHandle, offset: 5000 * UInt64(blockSize), length: 128)

        var slowTel = CSTelemetry()
        csvfs_get_telemetry(slowHandle, &slowTel)
        XCTAssertGreaterThanOrEqual(slowTel.read_ahead_cancelled, 1)
    }

    // MARK: - 5. Strict 12 MB RAM Buffer Ceiling (iPhone 14 Pro / Switch 6 GB Profile)

    func testStrict12MBRamBufferCeilingForSwitch6GBProfile() throws {
        let blockSize: UInt32 = 4 * 1024 * 1024   // 4 MB Switch block
        let ramLimit: UInt32 = 12 * 1024 * 1024   // 12 MB strict RAM ceiling
        let transport = MockRangeTransport(simulatedDelaySeconds: 0.02)
        let (handle, box) = try openTestVFS(
            gameID: "test-ram-12mb",
            transport: transport,
            diskLimitBytes: 32 * 1024 * 1024,
            blockSizeBytes: blockSize,
            pinnedHeaderBytes: 8 * 1024 * 1024,
            maxRamBufferBytes: ramLimit,
            maxConcurrentDownloads: 2,
            readAheadBlocks: 0
        )
        defer { closeTestVFS(handle, box) }

        let group = DispatchGroup()
        let queue = DispatchQueue(label: "test.ram.ceiling", attributes: .concurrent)
        let sendableHandle = SendableTestHandle(raw: handle)

        for blockIdx: UInt64 in 10..<15 {
            group.enter()
            queue.async {
                var buf = [UInt8](repeating: 0, count: 1024)
                _ = buf.withUnsafeMutableBytes { raw in
                    csvfs_read(sendableHandle.raw, blockIdx * UInt64(blockSize), raw.baseAddress, 1024)
                }
                group.leave()
            }
        }

        XCTAssertEqual(group.wait(timeout: .now() + 5.0), .success)
        XCTAssertLessThanOrEqual(transport.peakConcurrentRangeCalls, 2)

        var telemetry = CSTelemetry()
        XCTAssertEqual(csvfs_get_telemetry(handle, &telemetry), Int32(CSVFS_OK))
        XCTAssertEqual(telemetry.ram_buffer_limit_bytes, UInt64(ramLimit))
        XCTAssertEqual(telemetry.ram_buffer_used_bytes, 0, "RAM transfer buffer must return to 0 after pwrite")
        XCTAssertLessThan(telemetry.lru_index_ram_bytes, 2 * 1024 * 1024)
    }

    // MARK: - 6. AWS SigV4 Official S3 GET + Range Test Vector

    func testAWSSigV4OfficialVector() throws {
        let url = URL(string: "https://examplebucket.s3.amazonaws.com/test.txt")!
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = calendar.date(from: DateComponents(
            timeZone: TimeZone(secondsFromGMT: 0),
            year: 2013, month: 5, day: 24, hour: 0, minute: 0, second: 0
        ))!

        let headers = AWSSigV4Signer.signRequest(
            url: url,
            method: "GET",
            extraHeaders: ["Range": "bytes=0-9"],
            accessKey: "AKIAIOSFODNN7EXAMPLE",
            secretKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
            region: "us-east-1",
            service: "s3",
            date: date
        )

        let expectedAuth = "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, SignedHeaders=host;range;x-amz-content-sha256;x-amz-date, Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41"
        XCTAssertEqual(headers["x-amz-date"], "20130524T000000Z")
        XCTAssertEqual(headers["Authorization"], expectedAuth)
    }

    // MARK: - 7. 0-Byte Cleanup on Close & Crash Recovery Sweep

    func testCloseAndCrashRecoveryPurgesToZeroBytes() throws {
        let blockSize: UInt32 = 64 * 1024
        let transport = MockRangeTransport()
        let (handle, box) = try openTestVFS(
            gameID: "purge-target",
            transport: transport,
            diskLimitBytes: 1024 * 1024,
            blockSizeBytes: blockSize,
            pinnedHeaderBytes: 128 * 1024,
            readAheadBlocks: 0
        )

        assertReadsMatch16GB(handle: handle, offset: 0, length: 4096)
        XCTAssertGreaterThan(StorageLayout.directorySizeBytes(at: tempCacheRoot), 0)

        closeTestVFS(handle, box)
        XCTAssertEqual(StorageLayout.directorySizeBytes(at: tempCacheRoot), 0, "Cache directory must contain 0 bytes after csvfs_close")

        // Simulate orphaned crash directory and verify csvfs_purge_cache sweeps all leftovers
        let orphanDir = tempCacheRoot.appendingPathComponent("crashed-switch-session", isDirectory: true)
        try FileManager.default.createDirectory(at: orphanDir, withIntermediateDirectories: true)
        try Data(repeating: 0xAB, count: 4096).write(to: orphanDir.appendingPathComponent("cache.bin"))
        XCTAssertGreaterThan(StorageLayout.directorySizeBytes(at: tempCacheRoot), 0)

        let status = tempCacheRoot.path.withCString { rootC in
            csvfs_purge_cache(rootC, nil)
        }
        XCTAssertEqual(status, Int32(CSVFS_OK))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempCacheRoot.path))
    }

    // MARK: - Optional Full-Scale 3 GB / 4 MB Stress Test

    func testOptionalRealScale3GBCacheEviction() throws {
        try XCTSkipUnless(Self.enableHeavy3GBStressTest, "Desactivado por defecto para preservar SSD; activar manualmente para benchmark real de 3 GB")

        let blockSize: UInt32 = 4 * 1024 * 1024
        let diskLimit: UInt64 = 3 * 1024 * 1024 * 1024
        let transport = MockRangeTransport()
        let (handle, box) = try openTestVFS(
            gameID: "stress-3gb",
            transport: transport,
            diskLimitBytes: diskLimit,
            blockSizeBytes: blockSize,
            pinnedHeaderBytes: 32 * 1024 * 1024,
            maxRamBufferBytes: 12 * 1024 * 1024,
            readAheadBlocks: 2
        )
        defer { closeTestVFS(handle, box) }

        for i: UInt64 in 0..<800 {
            assertReadsMatch16GB(handle: handle, offset: i * UInt64(blockSize), length: 1024)
        }

        var telemetry = CSTelemetry()
        csvfs_get_telemetry(handle, &telemetry)
        XCTAssertLessThanOrEqual(telemetry.disk_cache_used_bytes, diskLimit)
        XCTAssertGreaterThan(telemetry.evicted_block_count, 0)
    }

    // MARK: - Phase 3: KernelCoreLibretro dlopen ABI, Audio & RetroPad Input Tests

    func testKernelCoreLibretroFrameworkLoadsDynamically() async throws {
        let core = try await CoreLifecycleManager.shared.loadCore(for: .gba)
        XCTAssertTrue(core is LibretroCoreAdapter, "KernelCoreLibretro.framework must instantiate LibretroCoreAdapter via kp_create_emulator_core")
        XCTAssertEqual(core.capabilities.frameworkName, "KernelCoreLibretro.framework")
        XCTAssertEqual(LibretroCoreAdapter.subCoreFrameworkName(for: .gba), "CoreMGBA.framework")
        XCTAssertEqual(LibretroCoreAdapter.subCoreFrameworkName(for: .ps1), "CorePCSXReARMed.framework")
        await CoreLifecycleManager.shared.unloadActiveCore()
    }

    func testControllerInputManagerRetroPadMapping() {
        let manager = ControllerInputManager()
        manager.handleVirtualInput(.buttonChanged(.b, pressed: true, value: 1.0))
        manager.handleVirtualInput(.buttonChanged(.a, pressed: true, value: 1.0))
        manager.handleVirtualInput(.buttonChanged(.start, pressed: true, value: 1.0))
        manager.handleVirtualInput(.buttonChanged(.l1, pressed: true, value: 1.0))

        XCTAssertEqual(manager.readInputState(port: 0, device: 1, index: 0, id: 0), 1) // RETRO_DEVICE_ID_JOYPAD_B
        XCTAssertEqual(manager.readInputState(port: 0, device: 1, index: 0, id: 8), 1) // RETRO_DEVICE_ID_JOYPAD_A
        XCTAssertEqual(manager.readInputState(port: 0, device: 1, index: 0, id: 3), 1) // START
        XCTAssertEqual(manager.readInputState(port: 0, device: 1, index: 0, id: 10), 1) // L1
        XCTAssertEqual(manager.readInputState(port: 0, device: 1, index: 0, id: 9), 0) // X unpressed

        let mask = manager.readInputState(port: 0, device: 1, index: 0, id: 256)
        let expected = Int16((1 << 0) | (1 << 8) | (1 << 3) | (1 << 10))
        XCTAssertEqual(mask, expected)

        manager.handleVirtualInput(.buttonChanged(.b, pressed: false, value: 0.0))
        XCTAssertEqual(manager.readInputState(port: 0, device: 1, index: 0, id: 0), 0)
        manager.reset()
        XCTAssertEqual(manager.readInputState(port: 0, device: 1, index: 0, id: 256), 0)
    }

    func testCoreAudioOutputRingFeed() {
        let audio = CoreAudioOutput(capacityFrames: 256, initialSourceRate: 32768.0)
        audio.setSourceSampleRate(44100.0)
        let frames: [Int16] = [1000, -1000, 2000, -2000, 3000, -3000]
        frames.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress {
                audio.pushSamples(base, frameCount: 3)
            }
        }
        audio.pause()
        audio.stop()
    }
}
