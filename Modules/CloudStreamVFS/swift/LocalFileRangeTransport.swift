import Foundation

/// Serves "ranges" of a ROM stored on the device (`file://`) with `pread`, so imported games
/// reuse the same VFS pipeline as cloud games without any network hop.
public final class LocalFileRangeTransport: CloudRangeTransportProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var descriptors: [String: Int32] = [:]

    public init() {}

    deinit {
        for fd in descriptors.values { close(fd) }
    }

    public var currentNetworkHealth: VFSNetworkHealth { .wifi }

    public func performHead(url: URL) -> TransportHeadResponse {
        guard url.isFileURL else {
            return TransportHeadResponse(statusCode: 400, contentLength: 0, acceptRangesBytes: false, errorMessage: "URL local inválida")
        }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.int64Value else {
            return TransportHeadResponse(statusCode: 404, contentLength: 0, acceptRangesBytes: false, errorMessage: "El archivo ya no está en el dispositivo")
        }
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return TransportHeadResponse(
            statusCode: 200,
            contentLength: size,
            acceptRangesBytes: true,
            eTag: "\"local-\(size)-\(Int64(modified))\""
        )
    }

    public func performRange(
        url: URL,
        startByte: UInt64,
        endByte: UInt64,
        destination: UnsafeMutablePointer<UInt8>,
        capacity: Int
    ) -> TransportRangeResponse {
        guard endByte >= startByte else {
            return TransportRangeResponse(statusCode: 416, bytesReceived: 0, errorMessage: "Rango invertido")
        }
        let wanted = Int(min(UInt64(capacity), endByte - startByte + 1))
        guard let fd = descriptor(for: url) else {
            return TransportRangeResponse(statusCode: 404, bytesReceived: 0, errorMessage: "No se pudo abrir el archivo local")
        }

        var total = 0
        while total < wanted {
            let n = pread(fd, destination.advanced(by: total), wanted - total, off_t(startByte) + off_t(total))
            if n > 0 {
                total += n
            } else if n == 0 {
                break
            } else if errno != EINTR {
                return TransportRangeResponse(statusCode: 500, bytesReceived: UInt64(total), errorMessage: String(cString: strerror(errno)))
            }
        }
        return TransportRangeResponse(statusCode: total > 0 ? 206 : 416, bytesReceived: UInt64(total))
    }

    public func cancelAll() {}

    public func onStreamClosed() {
        lock.lock()
        let open = descriptors
        descriptors.removeAll()
        lock.unlock()
        for fd in open.values { close(fd) }
    }

    private func descriptor(for url: URL) -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        if let fd = descriptors[url.path] { return fd }
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        descriptors[url.path] = fd
        return fd
    }
}
