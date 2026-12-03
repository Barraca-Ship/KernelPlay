import CCloudStreamVFS
import Foundation
@testable import KernelPlay

/// Deterministic 16 GB virtual remote source simulator with zero disk/RAM pre-allocation.
/// Every byte at any 64-bit offset up to 16 GB is computed mathematically so tests can verify
/// exact byte-for-byte integrity across misaligned reads, cross-block reads, and LRU evictions.
public final class MockRangeTransport: CloudRangeTransportProvider, @unchecked Sendable {
    public static let virtual16GBSize: UInt64 = 16 * 1024 * 1024 * 1024 // 17_179_869_184 bytes

    public let remoteSizeBytes: UInt64
    public let supportsByteRanges: Bool
    public let simulatedDelaySeconds: TimeInterval

    private let lock = NSLock()
    private var _headRequestCount = 0
    private var _rangeRequestCount = 0
    private var _requestedRanges: [(start: UInt64, end: UInt64)] = []
    private var _activeConcurrentRangeCalls = 0
    private var _peakConcurrentRangeCalls = 0
    private var _cancelled = false

    public init(
        remoteSizeBytes: UInt64 = MockRangeTransport.virtual16GBSize,
        supportsByteRanges: Bool = true,
        simulatedDelaySeconds: TimeInterval = 0.0
    ) {
        self.remoteSizeBytes = remoteSizeBytes
        self.supportsByteRanges = supportsByteRanges
        self.simulatedDelaySeconds = simulatedDelaySeconds
    }

    public var headRequestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _headRequestCount
    }

    public var rangeRequestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _rangeRequestCount
    }

    public var requestedRanges: [(start: UInt64, end: UInt64)] {
        lock.lock()
        defer { lock.unlock() }
        return _requestedRanges
    }

    public var peakConcurrentRangeCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return _peakConcurrentRangeCalls
    }

    public static func expectedByte(at offset: UInt64) -> UInt8 {
        let wordIndex = offset >> 3
        var z = wordIndex &+ 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z = z ^ (z >> 31)
        let shift = (offset & 7) * 8
        return UInt8(truncatingIfNeeded: z >> shift)
    }

    public func performHead(url: URL) -> TransportHeadResponse {
        lock.lock()
        _headRequestCount += 1
        lock.unlock()

        return TransportHeadResponse(
            statusCode: supportsByteRanges ? 200 : 200,
            contentLength: Int64(remoteSizeBytes),
            acceptRangesBytes: supportsByteRanges,
            eTag: "\"mock-16gb-v1\""
        )
    }

    public func performRange(
        url: URL,
        startByte: UInt64,
        endByte: UInt64,
        destination: UnsafeMutablePointer<UInt8>,
        capacity: Int
    ) -> TransportRangeResponse {
        lock.lock()
        if _cancelled {
            lock.unlock()
            return TransportRangeResponse(statusCode: 0, bytesReceived: 0, cancelled: true)
        }
        _rangeRequestCount += 1
        _requestedRanges.append((startByte, endByte))
        _activeConcurrentRangeCalls += 1
        if _activeConcurrentRangeCalls > _peakConcurrentRangeCalls {
            _peakConcurrentRangeCalls = _activeConcurrentRangeCalls
        }
        lock.unlock()

        defer {
            lock.lock()
            _activeConcurrentRangeCalls = max(0, _activeConcurrentRangeCalls - 1)
            lock.unlock()
        }

        if simulatedDelaySeconds > 0 {
            Thread.sleep(forTimeInterval: simulatedDelaySeconds)
        }

        lock.lock()
        let isNowCancelled = _cancelled
        lock.unlock()
        if isNowCancelled {
            return TransportRangeResponse(statusCode: 0, bytesReceived: 0, cancelled: true)
        }

        guard supportsByteRanges else {
            return TransportRangeResponse(statusCode: 200, bytesReceived: 0, errorMessage: "Range no soportado")
        }

        guard startByte < remoteSizeBytes, endByte >= startByte else {
            return TransportRangeResponse(statusCode: 416, bytesReceived: 0, errorMessage: "Requested Range Not Satisfiable")
        }

        let clampedEnd = min(endByte, remoteSizeBytes - 1)
        let byteCount = Int(clampedEnd - startByte + 1)
        let copyCount = min(byteCount, capacity)

        for i in 0..<copyCount {
            destination[i] = Self.expectedByte(at: startByte + UInt64(i))
        }

        return TransportRangeResponse(statusCode: 206, bytesReceived: UInt64(copyCount))
    }

    public func cancelAll() {
        lock.lock()
        _cancelled = true
        lock.unlock()
    }
}
