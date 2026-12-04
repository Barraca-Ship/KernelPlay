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

        let waitResult = group.wait(timeout: .now() + 20.0)
        if waitResult != .success {
            // Drain workers before deferred csvfs_close destroys the C++ instance mutex.
            group.wait()
        }
        XCTAssertEqual(waitResult, .success)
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

        let waitResult = group.wait(timeout: .now() + 20.0)
        if waitResult != .success {
            // Drain workers before deferred csvfs_close destroys the C++ instance mutex.
            group.wait()
        }
        XCTAssertEqual(waitResult, .success)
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
        XCTAssertEqual(LibretroCoreAdapter.subCoreFrameworkName(for: .ps1, ps1Engine: .quality), "CoreSwanStation.framework")
        XCTAssertEqual(LibretroCoreAdapter.subCoreFrameworkName(for: .n64), "CoreMupen64PlusNext.framework")
        XCTAssertEqual(LibretroCoreAdapter.subCoreFrameworkName(for: .megadrive), "CoreGenesisPlusGX.framework")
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

    // MARK: - Phase 3.5: Teldrive Catalog, Normalizer, Profile & NDS Touch Mapping Tests

    func testRomTitleNormalizerAndLibretroCandidates() {
        XCTAssertEqual(
            RomTitleNormalizer.normalize("Super Metroid (Japan, USA) (En,Ja) [!].sfc"),
            "Super Metroid"
        )
        XCTAssertEqual(
            RomTitleNormalizer.normalize("Legend of Zelda, The - A Link to the Past (USA) (Rev 1).smc"),
            "The Legend of Zelda - A Link to the Past"
        )
        XCTAssertEqual(
            RomTitleNormalizer.normalize("Final Fantasy VII (USA) (Disc 1).chd"),
            "Final Fantasy VII"
        )
        XCTAssertEqual(
            RomTitleNormalizer.normalize("Chrono.Trigger.sfc"),
            "Chrono Trigger"
        )
        XCTAssertEqual(
            RomTitleNormalizer.libretroThumbnailFilename("Pokemon: Ruby Version & Stuff / Test"),
            "Pokemon_ Ruby Version _ Stuff _ Test"
        )
        let candidates = RomTitleNormalizer.libretroCandidates(
            forRawFilename: "Mario Kart DS (USA).nds",
            cleanTitle: "Mario Kart DS"
        )
        XCTAssertTrue(candidates.contains("Mario Kart DS (USA)"))
        XCTAssertTrue(candidates.contains("Mario Kart DS"))
    }

    func testTeldriveCatalogProviderParsingAnd429Retry() async throws {
        final class MockTeldriveHTTP: TeldriveHTTPClient, @unchecked Sendable {
            private let lock = NSLock()
            var requests: [URLRequest] = []
            private var returned429Once = false

            func data(for request: URLRequest) async throws -> (Data, URLResponse) {
                lock.lock()
                requests.append(request)
                let should429 = !returned429Once
                returned429Once = true
                lock.unlock()

                let url = request.url!
                if should429 {
                    let resp = HTTPURLResponse(
                        url: url,
                        statusCode: 429,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Retry-After": "0"]
                    )!
                    return (Data(), resp)
                }

                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let parentId = query.first(where: { $0.name == "parentId" })?.value
                let cursor = query.first(where: { $0.name == "cursor" })?.value
                let pathParam = query.first(where: { $0.name == "path" })?.value

                let json: String
                if pathParam == "/KernelPlay" && cursor == nil {
                    json = """
                    {
                      "items": [
                        { "id": "fld-snes", "name": "SNES", "kind": "folder" },
                        { "id": "fld-nds", "name": "NDS", "kind": "folder" },
                        { "id": "file-chd", "name": "Crash Bandicoot (USA).chd", "kind": "file", "size": 524288000, "hash": "abc123" }
                      ],
                      "nextCursor": "cur-2"
                    }
                    """
                } else if pathParam == "/KernelPlay" && cursor == "cur-2" {
                    json = """
                    {
                      "items": [
                        { "id": "file-zip", "name": "BadArchive.zip", "kind": "file", "size": 102400 },
                        { "id": "file-nsz", "name": "CompressedSwitch.nsz", "kind": "file", "size": 2048000 }
                      ]
                    }
                    """
                } else if parentId == "fld-snes" {
                    json = """
                    {
                      "items": [
                        { "id": "file-smc", "name": "Chrono Trigger (USA).smc", "kind": "file", "size": 4194304, "hash": "h1" }
                      ]
                    }
                    """
                } else if parentId == "fld-nds" {
                    json = """
                    {
                      "items": [
                        { "id": "file-nds", "name": "Mario Kart DS (USA).nds", "kind": "file", "size": 33554432, "hash": "h2" }
                      ]
                    }
                    """
                } else {
                    json = "{ \"items\": [] }"
                }

                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data(json.utf8), resp)
            }
        }

        let mockHTTP = MockTeldriveHTTP()
        let provider = TeldriveCatalogProvider(httpClient: mockHTTP)
        let baseURL = URL(string: "https://teldrive.example.com")!

        let result = try await provider.syncCatalog(
            baseURL: baseURL,
            rootPath: "/KernelPlay",
            authType: .cookie,
            secret: "my_secret_cookie_val"
        )

        XCTAssertEqual(result.apiMode, .v2)
        XCTAssertEqual(result.foldersScanned, 3)
        XCTAssertEqual(result.games.count, 3)
        XCTAssertEqual(result.rejectedFiles.count, 2)

        let byConsole = Dictionary(uniqueKeysWithValues: result.games.map { ($0.console, $0) })
        XCTAssertEqual(byConsole[.snes]?.title, "Chrono Trigger")
        XCTAssertEqual(byConsole[.snes]?.format, "smc")
        XCTAssertEqual(byConsole[.nds]?.title, "Mario Kart DS")
        XCTAssertEqual(byConsole[.ps1]?.title, "Crash Bandicoot")
        XCTAssertTrue(byConsole[.ps1]?.romUrl.absoluteString.contains("/api/v1/files/file-chd/content/") == true)
        XCTAssertTrue(
            mockHTTP.requests.allSatisfy {
                ($0.value(forHTTPHeaderField: "Cookie") ?? "").contains("teldrive_access=my_secret_cookie_val")
            }
        )
    }

    @MainActor
    func testTeldriveProfileLimitsAndRetryAfterParser() {
        let config = VFSConfiguration(
            cacheRootDirectory: tempCacheRoot,
            cacheCapacityBytes: VFSCacheLimitOption.threeGB.rawValue,
            blockSizeBytes: VFSBlockSizeOption.twoMB.rawValue,
            maxRAMDownloadBufferBytes: VFSConfiguration.midTierRamBufferLimit,
            maxConcurrentDownloads: 6,
            readAheadBlockCount: 4,
            sourceProfile: .teldrive,
            maxRetryAttempts: 3
        )
        XCTAssertLessThanOrEqual(config.maxConcurrentDownloads, 2)
        XCTAssertLessThanOrEqual(config.readAheadBlockCount, 1)
        XCTAssertGreaterThanOrEqual(config.maxRetryAttempts, 8)

        let ps1Game = Game(
            id: "ps1-TEST00001",
            title: "Test PS1 Game",
            console: .ps1,
            releaseDate: "2000-01-01",
            synopsis: "",
            coverUrl: URL(string: "https://example.invalid/cover.jpg")!,
            backdropUrl: URL(string: "https://example.invalid/backdrop.jpg")!,
            romUrl: URL(string: "https://example.invalid/roms/test.chd")!,
            format: "chd",
            fileSizeBytes: 700_000_000,
            requiresJIT: false,
            genres: [],
            developer: nil,
            estimatedPlaytimeHours: nil
        )
        let vfsCfg = AppSettingsStore.shared.makeVFSConfiguration(
            for: ps1Game,
            auth: .cookie(value: "tok"),
            sourceProfile: .teldrive
        )
        XCTAssertEqual(vfsCfg.blockSizeBytes, VFSBlockSizeOption.twoMB.rawValue)
        XCTAssertEqual(vfsCfg.maxConcurrentDownloads, 2)

        let resp = HTTPURLResponse(
            url: URL(string: "https://teldrive.example.com")!,
            statusCode: 429,
            httpVersion: "HTTP/1.1",
            headerFields: ["Retry-After": "4"]
        )
        XCTAssertEqual(AppleURLSessionTransport.parseRetryAfterSeconds(from: resp), 4.0)
    }

    func testNDSTouchCoordinateMappingAndCoreRouting() {
        XCTAssertEqual(LibretroCoreAdapter.subCoreFrameworkName(for: .snes), "CoreSnes9x.framework")
        XCTAssertEqual(LibretroCoreAdapter.subCoreFrameworkName(for: .nds), "CoreMelonDS.framework")
        XCTAssertEqual(LibretroCoreAdapter.subCoreFrameworkName(for: .psp), "KernelCorePPSSPP.framework")
        XCTAssertEqual(LibretroCoreAdapter.subCoreFrameworkName(for: .threeDS), "KernelCoreAzahar.framework")
        XCTAssertEqual(ConsoleID.threeDS.spec.frameworkName, "KernelCoreLibretro.framework")
        XCTAssertTrue(ROMFormatValidator.validate(format: "zcci", for: .threeDS).isValid)
        XCTAssertTrue(ROMFormatValidator.validate(format: ".CCI", for: .threeDS).isValid)
        if case .rejectedSolidCompression(let format, _) = ROMFormatValidator.validate(format: "cia", for: .threeDS) {
            XCTAssertEqual(format, "cia")
        } else {
            XCTFail(".cia must be rejected for 3DS with a warning")
        }
        XCTAssertEqual(TeldriveCatalogProvider.detectConsole(folderPath: "/roms", fileName: "Game.zcci"), .threeDS)
        XCTAssertEqual(ConsoleID.psp.spec.frameworkName, "KernelCoreLibretro.framework")

        // Container wide landscape (800x400), vertical NDS dual screen aspect 256/384 = 0.6667
        let landscapeSize = CGSize(width: 800, height: 400)
        let videoRect = NDSTouchCoordinateMapper.displayedVideoRect(
            in: landscapeSize,
            aspectRatio: Float(256.0 / 384.0)
        )
        XCTAssertEqual(videoRect.height, 400, accuracy: 0.5)
        XCTAssertEqual(videoRect.width, 400.0 * (256.0 / 384.0), accuracy: 0.5)

        // Touch in left black pillarbox bar must return nil
        XCTAssertNil(
            NDSTouchCoordinateMapper.mapToLibretroPointer(
                point: CGPoint(x: 20, y: 200),
                containerSize: landscapeSize,
                aspectRatio: Float(256.0 / 384.0)
            )
        )

        // Touch exactly in center of rendered quad maps near (0, 0)
        let centerCoords = NDSTouchCoordinateMapper.mapToLibretroPointer(
            point: CGPoint(x: videoRect.midX, y: videoRect.midY),
            containerSize: landscapeSize,
            aspectRatio: Float(256.0 / 384.0)
        )
        XCTAssertNotNil(centerCoords)
        XCTAssertLessThan(abs(Int(centerCoords?.x ?? 999)), 4)
        XCTAssertLessThan(abs(Int(centerCoords?.y ?? 999)), 4)

        // Touch inside bottom-screen quadrant maps positive Y (+16383 ~ middle of bottom screen)
        let bottomCenter = NDSTouchCoordinateMapper.mapToLibretroPointer(
            point: CGPoint(x: videoRect.midX, y: videoRect.minY + videoRect.height * 0.75),
            containerSize: landscapeSize,
            aspectRatio: Float(256.0 / 384.0)
        )
        XCTAssertNotNil(bottomCenter)
        XCTAssertGreaterThan(bottomCenter?.y ?? 0, 15_000)

        let manager = ControllerInputManager()
        manager.handleVirtualInput(.pointerChanged(pressed: true, x: 1234, y: 16384))
        XCTAssertEqual(manager.readInputState(port: 0, device: 6, index: 0, id: 2), 1)
        XCTAssertEqual(manager.readInputState(port: 0, device: 6, index: 0, id: 0), 1234)
        XCTAssertEqual(manager.readInputState(port: 0, device: 6, index: 0, id: 1), 16384)
        manager.handleVirtualInput(.pointerChanged(pressed: false, x: 1234, y: 16384))
        XCTAssertEqual(manager.readInputState(port: 0, device: 6, index: 0, id: 2), 0)
    }

    func testDolphinRoutingNKitRejectionAndSubclassedDevices() {
        XCTAssertEqual(LibretroCoreAdapter.subCoreFrameworkName(for: .gamecube), "KernelCoreDolphin.framework")
        XCTAssertEqual(LibretroCoreAdapter.subCoreFrameworkName(for: .wii), "KernelCoreDolphin.framework")

        XCTAssertTrue(ROMFormatValidator.validate(fileName: "Game.rvz", format: "rvz", for: .wii).isValid)
        XCTAssertTrue(ROMFormatValidator.validate(fileName: "Game.wbfs", format: "wbfs", for: .wii).isValid)
        XCTAssertTrue(ROMFormatValidator.validate(fileName: "Game.iso", format: "iso", for: .gamecube).isValid)
        XCTAssertFalse(ROMFormatValidator.validate(fileName: "Game.nkit.iso", format: "iso", for: .gamecube).isValid)
        XCTAssertFalse(ROMFormatValidator.validate(fileName: "Game.NKit.GCZ", format: "gcz", for: .wii).isValid)
        // NKit naming only matters for Dolphin consoles.
        XCTAssertTrue(ROMFormatValidator.validate(fileName: "Game.nkit.iso", format: "iso", for: .psp).isValid)

        XCTAssertEqual(DolphinControllerLayout.defaultLayout(for: .wii), .wiimoteNunchuk)
        XCTAssertEqual(DolphinControllerLayout.defaultLayout(for: .gamecube), .gameCube)
        XCTAssertEqual(DolphinControllerLayout.choices(for: .gamecube), [.gameCube])
        XCTAssertEqual(DolphinControllerLayout.wiimoteNunchuk.next(for: .wii), .classic)
        XCTAssertEqual(DolphinControllerLayout.classic.wiiDeviceOptionValue, "classic")

        // Dolphin queries subclassed joypads ((n << 8) | RETRO_DEVICE_JOYPAD) for Wiimote extensions.
        let manager = ControllerInputManager()
        manager.handleVirtualInput(.buttonChanged(.a, pressed: true, value: 1))
        let classicDevice: UInt32 = (4 << 8) | 1
        XCTAssertEqual(manager.readInputState(port: 0, device: classicDevice, index: 0, id: 8), 1)
    }

    @MainActor
    func testTelegramDirectURLRoutingMultipartMappingAndConsoleDetection() {
        let fakeChannelID: Int64 = -1001234567890

        // Hashtags take priority over extension defaults; split suffixes (.001/.002/.part1) are stripped cleanly.
        XCTAssertEqual(
            TelegramDirectCatalogProvider.detectConsole(fileName: "Crisis Core (USA).iso.001", caption: "Subido para #PSP"),
            .psp
        )
        XCTAssertEqual(
            TelegramDirectCatalogProvider.detectConsole(fileName: "Xenoblade 3.xci.002", caption: "", topicHeader: "#Switch"),
            .switch
        )
        XCTAssertEqual(
            TelegramDirectCatalogProvider.detectConsole(fileName: "Metroid Prime.rvz.part1"),
            .wii
        )
        XCTAssertNil(TelegramDirectCatalogProvider.detectConsole(fileName: "Mario.zip"))
        XCTAssertNil(TelegramDirectCatalogProvider.detectConsole(fileName: "Tears.nsz.001"))
        XCTAssertNil(TelegramDirectCatalogProvider.detectConsole(fileName: "Archive.rar"))

        XCTAssertEqual(RomTitleNormalizer.normalize("Xenoblade Chronicles 3 (USA).xci.001"), "Xenoblade Chronicles 3")

        let entry = TelegramVirtualFileDTO(
            virtualId: "tgv_101",
            displayName: "Xenoblade Chronicles 3",
            fileName: "Xenoblade Chronicles 3 (USA).xci",
            consoleId: ConsoleID.switch.rawValue,
            totalSize: 3_500_000_000,
            caption: "#Switch",
            topicHeader: nil,
            parts: [
                TelegramVirtualPartDTO(msgId: 101, partNumber: 1, offsetStart: 0, size: 2_000_000_000),
                TelegramVirtualPartDTO(msgId: 102, partNumber: 2, offsetStart: 2_000_000_000, size: 1_500_000_000)
            ]
        )

        let games = TelegramDirectCatalogProvider.buildGames(from: [entry], channelID: fakeChannelID)
        XCTAssertEqual(games.count, 1)
        let game = games[0]
        XCTAssertEqual(game.title, "Xenoblade Chronicles 3")
        XCTAssertEqual(game.console, .switch)
        XCTAssertEqual(game.fileSizeBytes, 3_500_000_000)
        XCTAssertTrue(game.romUrl.absoluteString.hasPrefix("tgdirect://"))
        XCTAssertEqual(CatalogService.shared.sourceProfile(for: game), .telegramDirect)

        let parsed = TelegramDirectTransport.parseVirtualURL(game.romUrl)
        XCTAssertEqual(parsed?.channelID, fakeChannelID)
        XCTAssertEqual(parsed?.virtualID, "tgv_101")
        XCTAssertEqual(parsed?.knownSize, 3_500_000_000)

        let transport = TelegramDirectTransport()
        let head = transport.performHead(url: game.romUrl)
        XCTAssertEqual(head.statusCode, 200)
        XCTAssertTrue(head.acceptRangesBytes)
        XCTAssertEqual(head.contentLength, 3_500_000_000)

        let tokens = TelegramDirectBridge.parseBotTokenLines("""
        # comment
        111111:FAKE_BOT_TOKEN_ALPHA

        111111:FAKE_BOT_TOKEN_ALPHA
        222222:FAKE_BOT_TOKEN_BETA
        """)
        XCTAssertEqual(tokens, ["111111:FAKE_BOT_TOKEN_ALPHA", "222222:FAKE_BOT_TOKEN_BETA"])
    }
}
