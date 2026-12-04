import Foundation
import Network

/// Streams `tgdirect://<channelId>/<virtualId>?size=<totalSize>` directly through the embedded Go MTProto bot pool
/// into `CloudStreamVFS`'s circular disk LRU cache (`Library/Caches/CloudStreamCache/`).
public final class TelegramDirectTransport: CloudRangeTransportProvider, @unchecked Sendable {
    private let bridge: TelegramDirectBridge
    private let pathMonitor: NWPathMonitor
    private let monitorQueue = DispatchQueue(label: "com.kernelplay.tgdirect.pathmonitor")
    private let stateLock = NSLock()
    private var latestNetworkHealth: VFSNetworkHealth = .wifi

    public init(bridge: TelegramDirectBridge = .shared) {
        self.bridge = bridge
        self.pathMonitor = NWPathMonitor()
        self.pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.stateLock.lock()
            if path.status != .satisfied {
                self.latestNetworkHealth = .offline
            } else if path.usesInterfaceType(.cellular) {
                self.latestNetworkHealth = .cellular
            } else {
                self.latestNetworkHealth = .wifi
            }
            self.stateLock.unlock()
        }
        self.pathMonitor.start(queue: monitorQueue)
    }

    deinit {
        pathMonitor.cancel()
    }

    public var currentNetworkHealth: VFSNetworkHealth {
        stateLock.lock()
        defer { stateLock.unlock() }
        return latestNetworkHealth
    }

    public var currentRetryWaitStatus: String? {
        guard let tel = bridge.currentTelemetrySync() else { return nil }
        if tel.floodWaitActive {
            if let text = tel.statusText, !text.isEmpty {
                return text
            }
            return "Telegram FloodWait (\(tel.floodWaitRemainingSec)s)..."
        }
        if tel.activeWorkers > 0 {
            let botCount = max(1, tel.poolSize)
            return "MTProto (\(botCount) bot\(botCount == 1 ? "" : "s") activos)"
        }
        return nil
    }

    public func performHead(url: URL) -> TransportHeadResponse {
        guard let parsed = Self.parseVirtualURL(url) else {
            return TransportHeadResponse(
                statusCode: 400,
                contentLength: 0,
                acceptRangesBytes: false,
                errorMessage: "URL tgdirect:// inválida"
            )
        }

        if let registeredSize = bridge.virtualFileTotalSize(virtualID: parsed.virtualID, channelIDHint: parsed.channelID),
           registeredSize > 0 {
            return TransportHeadResponse(
                statusCode: 200,
                contentLength: registeredSize,
                acceptRangesBytes: true,
                eTag: parsed.virtualID
            )
        }

        if let fallbackSize = parsed.knownSize, fallbackSize > 0 {
            return TransportHeadResponse(
                statusCode: 200,
                contentLength: fallbackSize,
                acceptRangesBytes: true,
                eTag: parsed.virtualID
            )
        }

        return TransportHeadResponse(
            statusCode: 404,
            contentLength: 0,
            acceptRangesBytes: false,
            errorMessage: "Vuelve a sincronizar Telegram Directo en Ajustes para registrar las partes del archivo."
        )
    }

    public func performRange(
        url: URL,
        startByte: UInt64,
        endByte: UInt64,
        destination: UnsafeMutablePointer<UInt8>,
        capacity: Int
    ) -> TransportRangeResponse {
        guard let parsed = Self.parseVirtualURL(url) else {
            return TransportRangeResponse(statusCode: 400, bytesReceived: 0, cancelled: false, errorMessage: "URL tgdirect:// inválida")
        }
        guard endByte >= startByte else {
            return TransportRangeResponse(statusCode: 416, bytesReceived: 0, cancelled: false, errorMessage: "Rango invertido")
        }

        let requestedLength = Int64(endByte - startByte + 1)
        guard requestedLength > 0 && requestedLength <= Int64(capacity) else {
            return TransportRangeResponse(statusCode: 416, bytesReceived: 0, cancelled: false, errorMessage: "Buffer destino insuficiente")
        }

        let res = bridge.readRangeSync(
            virtualID: parsed.virtualID,
            channelID: parsed.channelID,
            offset: Int64(startByte),
            length: requestedLength,
            destination: destination
        )

        if res.statusCode == 206 && res.bytesRead > 0 {
            return TransportRangeResponse(
                statusCode: 206,
                bytesReceived: UInt64(res.bytesRead),
                cancelled: false,
                errorMessage: nil
            )
        }

        let cancelled = (res.errorMessage?.localizedCaseInsensitiveContains("cancel") ?? false)
        return TransportRangeResponse(
            statusCode: res.statusCode,
            bytesReceived: UInt64(max(0, res.bytesRead)),
            cancelled: cancelled,
            errorMessage: res.errorMessage ?? "Error de lectura MTProto"
        )
    }

    public func cancelAll() {
        bridge.cancelAllActiveReads()
    }

    public func onStreamClosed() {
        bridge.suspendIdleConnections()
    }

    // MARK: - URL Helper (`tgdirect://<channelId>/<virtualId>?size=<bytes>`)

    public static func makeVirtualURL(channelID: Int64, virtualID: String, totalSize: Int64) -> URL? {
        var comps = URLComponents()
        comps.scheme = "tgdirect"
        comps.host = String(channelID)
        comps.path = "/\(virtualID)"
        if totalSize > 0 {
            comps.queryItems = [URLQueryItem(name: "size", value: String(totalSize))]
        }
        return comps.url
    }

    public static func parseVirtualURL(_ url: URL) -> (channelID: Int64, virtualID: String, knownSize: Int64?)? {
        guard url.scheme?.lowercased() == "tgdirect",
              let host = url.host,
              let channelID = Int64(host) else {
            return nil
        }
        let virtualID = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !virtualID.isEmpty else { return nil }

        let sizeValue = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first(where: { $0.name == "size" })?
            .value
            .flatMap(Int64.init)
        return (channelID, virtualID, sizeValue)
    }
}
