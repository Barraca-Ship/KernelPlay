import CCloudStreamVFS
import CryptoKit
import Foundation
import Network

// MARK: - AWS Signature Version 4 Signer (Native CryptoKit, Zero OpenSSL)

public enum AWSSigV4Signer {
    public static let emptyPayloadSHA256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

    private static let unreservedCharSet: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-_.~")
        return set
    }()

    public static func signRequest(
        url: URL,
        method: String,
        extraHeaders: [String: String] = [:],
        accessKey: String,
        secretKey: String,
        region: String,
        service: String = "s3",
        date: Date = .now,
        payloadSHA256: String = emptyPayloadSHA256
    ) -> [String: String] {
        let amzDate = formatAMZDate(date)
        let dateStamp = String(amzDate.prefix(8))

        let hostHeader: String = {
            guard let host = url.host else { return "" }
            if let port = url.port,
               !((url.scheme == "https" && port == 443) || (url.scheme == "http" && port == 80)) {
                return "\(host):\(port)"
            }
            return host
        }()

        var headersToSign: [String: String] = [
            "host": hostHeader,
            "x-amz-content-sha256": payloadSHA256,
            "x-amz-date": amzDate
        ]
        for (key, value) in extraHeaders {
            headersToSign[key.lowercased()] = value.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let sortedHeaderKeys = headersToSign.keys.sorted()
        let canonicalHeaders = sortedHeaderKeys
            .map { "\($0):\(headersToSign[$0] ?? "")\n" }
            .joined()
        let signedHeaders = sortedHeaderKeys.joined(separator: ";")

        let canonicalURI = encodeCanonicalURI(url: url)
        let canonicalQuery = encodeCanonicalQuery(url: url)

        let canonicalRequest = [
            method.uppercased(),
            canonicalURI,
            canonicalQuery,
            canonicalHeaders,
            signedHeaders,
            payloadSHA256
        ].joined(separator: "\n")

        let canonicalHash = sha256Hex(Data(canonicalRequest.utf8))
        let credentialScope = "\(dateStamp)/\(region)/\(service)/aws4_request"
        let stringToSign = [
            "AWS4-HMAC-SHA256",
            amzDate,
            credentialScope,
            canonicalHash
        ].joined(separator: "\n")

        let kDate = hmacSHA256(key: Data("AWS4\(secretKey)".utf8), message: Data(dateStamp.utf8))
        let kRegion = hmacSHA256(key: kDate, message: Data(region.utf8))
        let kService = hmacSHA256(key: kRegion, message: Data(service.utf8))
        let kSigning = hmacSHA256(key: kService, message: Data("aws4_request".utf8))
        let signature = hmacSHA256Hex(key: kSigning, message: Data(stringToSign.utf8))

        let authorization = "AWS4-HMAC-SHA256 Credential=\(accessKey)/\(credentialScope), SignedHeaders=\(signedHeaders), Signature=\(signature)"

        var finalHeaders = extraHeaders
        finalHeaders["Host"] = hostHeader
        finalHeaders["x-amz-date"] = amzDate
        finalHeaders["x-amz-content-sha256"] = payloadSHA256
        finalHeaders["Authorization"] = authorization
        return finalHeaders
    }

    public static func formatAMZDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .iso8601)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return formatter.string(from: date)
    }

    private static func encodeCanonicalURI(url: URL) -> String {
        let rawPath = url.path
        if rawPath.isEmpty || rawPath == "/" {
            return "/"
        }
        let segments = rawPath.split(separator: "/", omittingEmptySubsequences: false)
        let encoded = segments.map { percentEncodeRFC3986(String($0)) }
        let joined = encoded.joined(separator: "/")
        return joined.hasPrefix("/") ? joined : "/\(joined)"
    }

    private static func encodeCanonicalQuery(url: URL) -> String {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems,
              !items.isEmpty else {
            return ""
        }
        let pairs: [(String, String)] = items.map { item in
            (percentEncodeRFC3986(item.name), percentEncodeRFC3986(item.value ?? ""))
        }
        return pairs
            .sorted { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 < $1.0 }
            .map { "\($0.0)=\($0.1)" }
            .joined(separator: "&")
    }

    private static func percentEncodeRFC3986(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreservedCharSet) ?? value
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func hmacSHA256(key: Data, message: Data) -> Data {
        let symKey = SymmetricKey(data: key)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: symKey)
        return Data(mac)
    }

    private static func hmacSHA256Hex(key: Data, message: Data) -> String {
        hmacSHA256(key: key, message: message).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Transport Abstraction & Bridge to C `CSHttpTransport`

public struct TransportHeadResponse: Sendable {
    public let statusCode: Int32
    public let contentLength: Int64
    public let acceptRangesBytes: Bool
    public let eTag: String?
    public let errorMessage: String?

    public init(
        statusCode: Int32,
        contentLength: Int64,
        acceptRangesBytes: Bool,
        eTag: String? = nil,
        errorMessage: String? = nil
    ) {
        self.statusCode = statusCode
        self.contentLength = contentLength
        self.acceptRangesBytes = acceptRangesBytes
        self.eTag = eTag
        self.errorMessage = errorMessage
    }
}

public struct TransportRangeResponse: Sendable {
    public let statusCode: Int32
    public let bytesReceived: UInt64
    public let cancelled: Bool
    public let errorMessage: String?

    public init(
        statusCode: Int32,
        bytesReceived: UInt64,
        cancelled: Bool = false,
        errorMessage: String? = nil
    ) {
        self.statusCode = statusCode
        self.bytesReceived = bytesReceived
        self.cancelled = cancelled
        self.errorMessage = errorMessage
    }
}

/// Synchronous, thread-safe transport provider bridged into `CSHttpTransport` C callbacks.
public protocol CloudRangeTransportProvider: AnyObject, Sendable {
    var currentNetworkHealth: VFSNetworkHealth { get }
    var currentRetryWaitStatus: String? { get }
    func performHead(url: URL) -> TransportHeadResponse
    func performRange(
        url: URL,
        startByte: UInt64,
        endByte: UInt64,
        destination: UnsafeMutablePointer<UInt8>,
        capacity: Int
    ) -> TransportRangeResponse
    func cancelAll()
    func onStreamClosed()
}

public extension CloudRangeTransportProvider {
    var currentNetworkHealth: VFSNetworkHealth { .wifi }
    var currentRetryWaitStatus: String? { nil }
    func onStreamClosed() {}
}

public final class CTransportBridgeBox: @unchecked Sendable {
    public let provider: any CloudRangeTransportProvider

    public init(provider: any CloudRangeTransportProvider) {
        self.provider = provider
    }

    public func makeCTransport(unmanagedPointer: UnsafeMutableRawPointer) -> CSHttpTransport {
        CSHttpTransport(
            context: unmanagedPointer,
            head: { ctx, urlPtr, outResultPtr in
                guard let ctx, let urlPtr, let outResultPtr else { return false }
                let box = Unmanaged<CTransportBridgeBox>.fromOpaque(ctx).takeUnretainedValue()
                let urlString = String(cString: urlPtr)
                guard let url = URL(string: urlString) else {
                    outResultPtr.pointee.status_code = 400
                    CTransportBridgeBox.copyCString("URL inválida", into: &outResultPtr.pointee.error_message)
                    return false
                }

                let res = box.provider.performHead(url: url)
                outResultPtr.pointee.status_code = res.statusCode
                outResultPtr.pointee.content_length = res.contentLength
                outResultPtr.pointee.accept_ranges_bytes = res.acceptRangesBytes
                if let etag = res.eTag {
                    CTransportBridgeBox.copyCString(etag, into: &outResultPtr.pointee.etag)
                }
                if let err = res.errorMessage {
                    CTransportBridgeBox.copyCString(err, into: &outResultPtr.pointee.error_message)
                }
                return res.acceptRangesBytes && (res.statusCode == 200 || res.statusCode == 206)
            },
            fetch_range: { ctx, urlPtr, startByte, endByte, outBuffer, capacity, outResultPtr in
                guard let ctx, let urlPtr, let outBuffer, let outResultPtr else { return false }
                let box = Unmanaged<CTransportBridgeBox>.fromOpaque(ctx).takeUnretainedValue()
                let urlString = String(cString: urlPtr)
                guard let url = URL(string: urlString) else {
                    outResultPtr.pointee.status_code = 400
                    CTransportBridgeBox.copyCString("URL inválida", into: &outResultPtr.pointee.error_message)
                    return false
                }

                let res = box.provider.performRange(
                    url: url,
                    startByte: startByte,
                    endByte: endByte,
                    destination: outBuffer,
                    capacity: capacity
                )
                outResultPtr.pointee.status_code = res.statusCode
                outResultPtr.pointee.bytes_received = res.bytesReceived
                outResultPtr.pointee.cancelled = res.cancelled
                if let err = res.errorMessage {
                    CTransportBridgeBox.copyCString(err, into: &outResultPtr.pointee.error_message)
                }
                return !res.cancelled && res.statusCode == 206 && res.bytesReceived > 0
            },
            cancel_all: { ctx in
                guard let ctx else { return }
                let box = Unmanaged<CTransportBridgeBox>.fromOpaque(ctx).takeUnretainedValue()
                box.provider.cancelAll()
            }
        )
    }

    private static func copyCString<T>(_ string: String, into tuple: inout T) {
        withUnsafeMutableBytes(of: &tuple) { rawBuf in
            _ = rawBuf.initializeMemory(as: CChar.self, repeating: 0)
            let utf8 = Array(string.utf8.prefix(max(0, rawBuf.count - 1)))
            for (index, byte) in utf8.enumerated() {
                rawBuf[index] = byte
            }
        }
    }
}

// MARK: - Native Apple URLSession HTTP/2 & HTTP/3 QUIC Transport

/// Implements HTTP/2 & HTTP/3 Range transport using Apple's native `URLSession` + `CryptoKit`.
/// Zero `libcurl` or OpenSSL dependencies; uses ephemeral URLSession so OS never caches duplicate ROMs.
public final class AppleURLSessionTransport: CloudRangeTransportProvider, @unchecked Sendable {
    private let session: URLSession
    private let authCredential: StreamAuthCredential
    private let sourceProfile: StreamSourceProfile
    private let maxRetries: Int
    private let requestTimeout: TimeInterval

    private let stateLock = NSLock()
    private var activeTasks: [UUID: URLSessionDataTask] = [:]
    private var activeTaskStartTimes: [UUID: Date] = [:]
    private var activeSemaphores: [UUID: DispatchSemaphore] = [:]
    private var activeBackoffUntil: Date?
    private var isCancelled = false

    private let pathMonitor: NWPathMonitor
    private let monitorQueue = DispatchQueue(label: "com.kernelplay.vfs.pathmonitor")
    private var latestNetworkHealth: VFSNetworkHealth = .wifi

    public init(
        authCredential: StreamAuthCredential = .none,
        sourceProfile: StreamSourceProfile = .standard,
        maxRetries: Int = 5,
        requestTimeout: TimeInterval = 25
    ) {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = requestTimeout * 2
        config.httpMaximumConnectionsPerHost = sourceProfile == .teldrive ? 2 : 4
        config.allowsCellularAccess = true
        config.allowsExpensiveNetworkAccess = true
        config.allowsConstrainedNetworkAccess = true

        self.session = URLSession(configuration: config)
        self.authCredential = authCredential
        self.sourceProfile = sourceProfile
        self.maxRetries = max(1, maxRetries)
        self.requestTimeout = requestTimeout

        self.pathMonitor = NWPathMonitor()
        self.pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.stateLock.lock()
            if path.status != .satisfied {
                self.latestNetworkHealth = .offline
            } else if path.usesInterfaceType(.wifi) {
                self.latestNetworkHealth = .wifi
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
        session.invalidateAndCancel()
    }

    public var currentNetworkHealth: VFSNetworkHealth {
        stateLock.lock()
        defer { stateLock.unlock() }
        return latestNetworkHealth
    }

    /// Surfaces a localized wait message when Telegram / Teldrive responses take > 1.5s or hit HTTP 429/503 Retry-After.
    public var currentRetryWaitStatus: String? {
        guard sourceProfile == .teldrive else { return nil }
        let now = Date()
        stateLock.lock()
        defer { stateLock.unlock() }
        if let until = activeBackoffUntil, until > now {
            return "Esperando respuesta de Telegram..."
        }
        if let oldest = activeTaskStartTimes.values.min(), now.timeIntervalSince(oldest) > 1.5 {
            return "Esperando respuesta de Telegram..."
        }
        return nil
    }

    public func cancelAll() {
        stateLock.lock()
        isCancelled = true
        activeBackoffUntil = nil
        activeTaskStartTimes.removeAll()
        let tasks = Array(activeTasks.values)
        let semaphores = Array(activeSemaphores.values)
        activeTasks.removeAll()
        stateLock.unlock()

        for task in tasks {
            task.cancel()
        }
        for sem in semaphores {
            sem.signal()
        }
    }

    public func performHead(url: URL) -> TransportHeadResponse {
        for attempt in 0..<maxRetries {
            if checkCancelled() {
                return TransportHeadResponse(statusCode: 0, contentLength: 0, acceptRangesBytes: false, errorMessage: "Cancelado")
            }

            var request = buildAuthorizedRequest(url: url, method: "HEAD")
            request.timeoutInterval = requestTimeout

            let (data, response, error) = executeSync(request: request)
            if checkCancelled() {
                return TransportHeadResponse(statusCode: 0, contentLength: 0, acceptRangesBytes: false, errorMessage: "Cancelado")
            }

            if let http = response as? HTTPURLResponse {
                _ = data
                let status = Int32(http.statusCode)
                if status == 401 || status == 403 {
                    return TransportHeadResponse(
                        statusCode: status,
                        contentLength: 0,
                        acceptRangesBytes: false,
                        errorMessage: "Autenticación rechazada (\(status))"
                    )
                }

                if status == 429 || status == 503 {
                    if attempt + 1 < maxRetries {
                        waitBackoff(attempt: attempt, response: http)
                        continue
                    }
                }

                let acceptRanges = (http.value(forHTTPHeaderField: "Accept-Ranges") ?? "").lowercased()
                let contentLength = Int64(http.value(forHTTPHeaderField: "Content-Length") ?? "0") ?? 0
                let eTag = http.value(forHTTPHeaderField: "ETag")

                if acceptRanges.contains("none") {
                    return TransportHeadResponse(
                        statusCode: status,
                        contentLength: contentLength,
                        acceptRangesBytes: false,
                        eTag: eTag,
                        errorMessage: "Servidor declara Accept-Ranges: none"
                    )
                }

                if (status == 200 || status == 206) && acceptRanges.contains("bytes") && contentLength > 0 {
                    return TransportHeadResponse(
                        statusCode: status,
                        contentLength: contentLength,
                        acceptRangesBytes: true,
                        eTag: eTag
                    )
                }

                // Some S3/CDN/Teldrive proxies omit Accept-Ranges on HEAD; confirm via 1-byte Range probe
                let probeRequest = buildAuthorizedRequest(
                    url: url,
                    method: "GET",
                    extraHeaders: ["Range": "bytes=0-0"]
                )
                let (_, probeResponse, probeError) = executeSync(request: probeRequest)
                if let probeHTTP = probeResponse as? HTTPURLResponse {
                    let probeStatus = Int32(probeHTTP.statusCode)
                    if (probeStatus == 429 || probeStatus == 503), attempt + 1 < maxRetries {
                        waitBackoff(attempt: attempt, response: probeHTTP)
                        continue
                    }
                    let parsedTotal = Self.parseTotalLength(fromContentRange: probeHTTP.value(forHTTPHeaderField: "Content-Range"))
                        ?? contentLength
                    let supportsRanges = (probeStatus == 206) && parsedTotal > 0

                    return TransportHeadResponse(
                        statusCode: probeStatus,
                        contentLength: parsedTotal,
                        acceptRangesBytes: supportsRanges,
                        eTag: probeHTTP.value(forHTTPHeaderField: "ETag") ?? eTag,
                        errorMessage: supportsRanges ? nil : "El servidor devolvió HTTP \(probeStatus) en lugar de 206 Partial Content"
                    )
                }

                if let probeError {
                    if shouldRetry(error: probeError, response: nil), attempt + 1 < maxRetries {
                        waitBackoff(attempt: attempt, response: nil)
                        continue
                    }
                    return TransportHeadResponse(
                        statusCode: status,
                        contentLength: contentLength,
                        acceptRangesBytes: false,
                        errorMessage: probeError.localizedDescription
                    )
                }
            } else if let error {
                if shouldRetry(error: error, response: nil), attempt + 1 < maxRetries {
                    waitBackoff(attempt: attempt, response: nil)
                    continue
                }
                return TransportHeadResponse(
                    statusCode: 0,
                    contentLength: 0,
                    acceptRangesBytes: false,
                    errorMessage: error.localizedDescription
                )
            }
        }

        return TransportHeadResponse(
            statusCode: 0,
            contentLength: 0,
            acceptRangesBytes: false,
            errorMessage: "No se pudo verificar soporte HTTP Range tras múltiples reintentos"
        )
    }

    public func performRange(
        url: URL,
        startByte: UInt64,
        endByte: UInt64,
        destination: UnsafeMutablePointer<UInt8>,
        capacity: Int
    ) -> TransportRangeResponse {
        let rangeHeader = "bytes=\(startByte)-\(endByte)"

        for attempt in 0..<maxRetries {
            if checkCancelled() {
                return TransportRangeResponse(statusCode: 0, bytesReceived: 0, cancelled: true)
            }

            let request = buildAuthorizedRequest(
                url: url,
                method: "GET",
                extraHeaders: ["Range": rangeHeader]
            )
            let (data, response, error) = executeSync(request: request)

            if checkCancelled() {
                return TransportRangeResponse(statusCode: 0, bytesReceived: 0, cancelled: true)
            }

            if let http = response as? HTTPURLResponse {
                let code = Int32(http.statusCode)
                if code == 206, let data {
                    let expectedCount = Int(endByte - startByte + 1)
                    let copyCount = min(data.count, capacity, expectedCount)
                    data.copyBytes(to: destination, count: copyCount)
                    if copyCount == expectedCount {
                        return TransportRangeResponse(statusCode: code, bytesReceived: UInt64(copyCount))
                    }
                } else if code == 401 || code == 403 || code == 404 || code == 416 {
                    return TransportRangeResponse(
                        statusCode: code,
                        bytesReceived: 0,
                        errorMessage: "HTTP \(code)"
                    )
                } else if code == 200 {
                    // Reject non-range full responses so we don't accidentally stream gigabytes on 200 OK
                    return TransportRangeResponse(
                        statusCode: code,
                        bytesReceived: 0,
                        errorMessage: "El servidor ignoró la cabecera Range (devolvió 200 OK)"
                    )
                }
            }

            let isRetryable = shouldRetry(error: error, response: response)
            if !isRetryable || attempt + 1 >= maxRetries {
                let code = Int32((response as? HTTPURLResponse)?.statusCode ?? 0)
                return TransportRangeResponse(
                    statusCode: code,
                    bytesReceived: 0,
                    errorMessage: error?.localizedDescription ?? "HTTP \(code)"
                )
            }

            waitBackoff(attempt: attempt, response: response as? HTTPURLResponse)
        }

        return TransportRangeResponse(statusCode: 0, bytesReceived: 0, errorMessage: "Reintentos agotados")
    }

    // MARK: - Helpers

    public static func parseRetryAfterSeconds(from response: HTTPURLResponse?) -> TimeInterval? {
        guard let raw = response?.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        if let numeric = TimeInterval(raw) {
            return max(0.0, numeric)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = formatter.date(from: raw) {
            return max(0.0, date.timeIntervalSinceNow)
        }
        return nil
    }

    private func waitBackoff(attempt: Int, response: HTTPURLResponse?) {
        let retryAfter = Self.parseRetryAfterSeconds(from: response)
        let baseDelay: TimeInterval
        if let retryAfter {
            baseDelay = min(60.0, max(0.25, retryAfter))
        } else if sourceProfile == .teldrive {
            baseDelay = min(15.0, 0.45 * pow(2.0, Double(attempt)))
        } else {
            baseDelay = min(4.0, 0.15 * pow(2.0, Double(attempt)))
        }
        let jitter = Double.random(in: 0.0...0.2)
        let delaySeconds = baseDelay + jitter

        let sem = DispatchSemaphore(value: 0)
        let waitID = UUID()
        let isThrottleStatus = response.map { $0.statusCode == 429 || $0.statusCode == 503 } ?? false

        stateLock.lock()
        if !isCancelled {
            activeSemaphores[waitID] = sem
            if isThrottleStatus || delaySeconds >= 1.5 {
                activeBackoffUntil = Date().addingTimeInterval(delaySeconds)
            }
        }
        stateLock.unlock()

        _ = sem.wait(timeout: .now() + delaySeconds)

        stateLock.lock()
        activeSemaphores.removeValue(forKey: waitID)
        activeBackoffUntil = nil
        stateLock.unlock()
    }

    private func checkCancelled() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isCancelled
    }

    private func buildAuthorizedRequest(
        url: URL,
        method: String,
        extraHeaders: [String: String] = [:]
    ) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData

        switch authCredential {
        case .none:
            for (k, v) in extraHeaders {
                request.setValue(v, forHTTPHeaderField: k)
            }
        case .bearer(let token):
            for (k, v) in extraHeaders {
                request.setValue(v, forHTTPHeaderField: k)
            }
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        case .cookie(let value):
            for (k, v) in extraHeaders {
                request.setValue(v, forHTTPHeaderField: k)
            }
            let cookieHeader = value.contains("=")
                ? value
                : "teldrive_access=\(value); access_token=\(value)"
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        case .basic(let username, let password):
            for (k, v) in extraHeaders {
                request.setValue(v, forHTTPHeaderField: k)
            }
            let raw = "\(username):\(password)"
            let b64 = Data(raw.utf8).base64EncodedString()
            request.setValue("Basic \(b64)", forHTTPHeaderField: "Authorization")
        case .awsSigV4(let accessKey, let secretKey, let region, let service):
            let signedHeaders = AWSSigV4Signer.signRequest(
                url: url,
                method: method,
                extraHeaders: extraHeaders,
                accessKey: accessKey,
                secretKey: secretKey,
                region: region,
                service: service
            )
            for (k, v) in signedHeaders {
                request.setValue(v, forHTTPHeaderField: k)
            }
        }

        return request
    }

    private func executeSync(request: URLRequest) -> (Data?, URLResponse?, Error?) {
        if checkCancelled() {
            return (nil, nil, URLError(.cancelled))
        }

        let taskID = UUID()
        let semaphore = DispatchSemaphore(value: 0)
        var outData: Data?
        var outResponse: URLResponse?
        var outError: Error?

        let task = session.dataTask(with: request) { data, response, error in
            outData = data
            outResponse = response
            outError = error
            semaphore.signal()
        }

        stateLock.lock()
        if isCancelled {
            stateLock.unlock()
            return (nil, nil, URLError(.cancelled))
        }
        activeTasks[taskID] = task
        activeTaskStartTimes[taskID] = Date()
        activeSemaphores[taskID] = semaphore
        stateLock.unlock()

        task.resume()
        _ = semaphore.wait(timeout: .now() + requestTimeout + 5.0)

        stateLock.lock()
        activeTasks.removeValue(forKey: taskID)
        activeTaskStartTimes.removeValue(forKey: taskID)
        activeSemaphores.removeValue(forKey: taskID)
        stateLock.unlock()

        return (outData, outResponse, outError)
    }

    private func shouldRetry(error: Error?, response: URLResponse?) -> Bool {
        if let http = response as? HTTPURLResponse {
            return [429, 500, 502, 503, 504].contains(http.statusCode)
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .networkConnectionLost, .notConnectedToInternet,
                 .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return true
            default:
                return false
            }
        }
        return false
    }

    private static func parseTotalLength(fromContentRange header: String?) -> Int64? {
        guard let header else { return nil }
        // Expected format: "bytes 0-0/14415732736"
        guard let slashIndex = header.lastIndex(of: "/") else { return nil }
        let suffix = header[header.index(after: slashIndex)...].trimmingCharacters(in: .whitespaces)
        return Int64(suffix)
    }
}
