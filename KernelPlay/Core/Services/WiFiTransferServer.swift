import Foundation
import Network
import Observation
import UIKit

/// Tiny HTTP server so games can be sent from a computer's browser on the same Wi-Fi.
/// `GET /` serves an upload page; `PUT /upload?name=…` streams the body straight to disk.
@MainActor
@Observable
public final class WiFiTransferServer {
    public static let shared = WiFiTransferServer()

    public private(set) var isRunning = false
    public private(set) var address: String?
    public private(set) var receivedCount = 0
    public private(set) var activeUpload: String?
    public private(set) var errorMessage: String?

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.kernelplay.wifi-transfer")
    private static let preferredPort: NWEndpoint.Port = 8080
    /// Random code that is part of the upload URL. Anyone else on the same network who does
    /// not know it gets nothing but an explanation page.
    private var accessCode = ""

    private init() {}

    public func start() {
        guard listener == nil else { return }
        errorMessage = nil
        accessCode = String(format: "%06d", Int.random(in: 0...999_999))
        let gate = UploadAccessGate(code: accessCode)
        do {
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            // Never reachable from the mobile network (cellular IPv6 can be publicly routable).
            parameters.prohibitedInterfaceTypes = [.cellular]
            let listener: NWListener
            do {
                listener = try NWListener(using: parameters, on: Self.preferredPort)
            } catch {
                listener = try NWListener(using: parameters)
            }
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in self?.handle(state: state, port: listener.port) }
            }
            let queue = self.queue
            let report: @Sendable (Event) -> Void = { [weak self] event in
                Task { @MainActor in self?.handle(event: event) }
            }
            listener.newConnectionHandler = { connection in
                UploadConnection(connection: connection, queue: queue, gate: gate, report: report).start()
            }
            listener.start(queue: queue)
            self.listener = listener
            IdleTimerGuard.hold("wifi-transfer")
        } catch {
            errorMessage = "No se pudo abrir el servidor: \(error.localizedDescription)"
        }
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        address = nil
        activeUpload = nil
        IdleTimerGuard.release("wifi-transfer")
    }

    private func handle(state: NWListener.State, port: NWEndpoint.Port?) {
        switch state {
        case .ready:
            isRunning = true
            if let ip = Self.wifiIPv4Address(), let port {
                address = "http://\(ip):\(port.rawValue)/\(accessCode)"
            } else {
                address = nil
                errorMessage = "Conéctate a una red Wi-Fi para usar la transferencia."
            }
        case .failed(let error):
            errorMessage = "El servidor se detuvo: \(error.localizedDescription)"
            stop()
        case .cancelled:
            isRunning = false
        default:
            break
        }
    }

    fileprivate enum Event: Sendable {
        case started(String)
        case finished(URL, String)
        case failed(String)
    }

    private func handle(event: Event) {
        switch event {
        case .started(let name):
            activeUpload = name
        case .finished(let file, let name):
            activeUpload = nil
            receivedCount += 1
            Task { await LocalLibrary.shared.importReceivedFile(at: file, name: name) }
        case .failed(let message):
            activeUpload = nil
            errorMessage = message
        }
    }

    /// IPv4 of the Wi-Fi interface (en0), the address the computer must open.
    nonisolated static func wifiIPv4Address() -> String? {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return nil }
        defer { freeifaddrs(pointer) }
        var fallback: String?
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let addr = entry.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            if name == "en0" { return ip }
            if name.hasPrefix("en"), fallback == nil { fallback = ip }
        }
        return fallback
    }
}

/// Access code check shared by every connection of one server run. Only touched on the
/// server's serial queue.
private final class UploadAccessGate: @unchecked Sendable {
    let code: String
    /// Wrong codes per remote address. A host that reaches the limit is refused until the
    /// server restarts, so the 6-digit code cannot be brute-forced from one machine.
    private var failuresByHost: [String: Int] = [:]
    /// Wrong codes from all hosts together: caps guessing spread over many addresses
    /// (100 guesses out of a million codes).
    private var totalFailures = 0
    /// Hosts that sent the right code. They keep working even when the global limit is hit,
    /// so another machine on the network cannot lock out the user mid-transfer.
    private var trustedHosts: Set<String> = []
    static let maxFailuresPerHost = 10
    static let maxTotalFailures = 100

    init(code: String) {
        self.code = code
    }

    func isLocked(host: String) -> Bool {
        if trustedHosts.contains(host) { return false }
        return failuresByHost[host, default: 0] >= Self.maxFailuresPerHost
            || totalFailures >= Self.maxTotalFailures
    }

    /// Splits "/<code>/rest" and checks the code. Returns the rest ("/" or "/upload") when valid.
    func authorize(path: String, host: String) -> String? {
        let parts = path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true)
        guard let first = parts.first else { return nil }
        guard Self.constantTimeEquals(String(first), code) else {
            failuresByHost[host, default: 0] += 1
            totalFailures += 1
            return nil
        }
        trustedHosts.insert(host)
        return parts.count > 1 ? "/" + parts[1] : "/"
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8), b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }
}

/// One HTTP/1.1 request per connection (`Connection: close`).
private final class UploadConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let gate: UploadAccessGate
    private let report: @Sendable (WiFiTransferServer.Event) -> Void

    private var header = Data()
    private var output: FileHandle?
    private var outputURL: URL?
    private var fileName = "juego"
    private var expected: Int64 = 0
    private var written: Int64 = 0
    private var idleTimer: DispatchWorkItem?
    private var isClosed = false

    /// Time allowed to send the request header, and between two body chunks.
    private static let headerTimeout: TimeInterval = 15
    private static let bodyIdleTimeout: TimeInterval = 60
    /// Space left free on the device after an upload.
    private static let freeSpaceMargin: Int64 = 512 * 1024 * 1024

    init(
        connection: NWConnection,
        queue: DispatchQueue,
        gate: UploadAccessGate,
        report: @escaping @Sendable (WiFiTransferServer.Event) -> Void
    ) {
        self.connection = connection
        self.queue = queue
        self.gate = gate
        self.report = report
    }

    /// Remote address, used to count wrong codes per machine.
    private var remoteHost: String {
        if case let .hostPort(host, _) = connection.endpoint {
            return "\(host)"
        }
        return "unknown"
    }

    func start() {
        connection.start(queue: queue)
        armIdleTimer(Self.headerTimeout)
        receiveHeader()
    }

    /// Drops connections that stop sending (slow or abandoned clients would otherwise keep a
    /// socket and a half-written temporary file forever).
    private func armIdleTimer(_ seconds: TimeInterval) {
        idleTimer?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.isClosed else { return }
            if self.output != nil {
                self.abortUpload("Transferencia de \(self.fileName) interrumpida")
            } else {
                self.close()
            }
        }
        idleTimer = item
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func close() {
        guard !isClosed else { return }
        isClosed = true
        idleTimer?.cancel()
        idleTimer = nil
        connection.cancel()
    }

    private func receiveHeader() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [self] data, _, isComplete, error in
            guard !isClosed else { return }
            if let data { header.append(data) }
            if let end = header.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: header[header.startIndex..<end.lowerBound], as: UTF8.self)
                let body = header[end.upperBound...]
                route(head: head, leftover: Data(body))
            } else if error != nil || isComplete || header.count > 64 * 1024 {
                close()
            } else {
                receiveHeader()
            }
        }
    }

    private func route(head: String, leftover: Data) {
        let lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.first?.split(separator: " ") ?? []
        guard requestLine.count >= 2 else { return respond(status: "400 Bad Request", body: "bad request") }
        let method = String(requestLine[0]).uppercased()
        let target = String(requestLine[1])
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }

        let components = URLComponents(string: "http://device\(target)")
        let rawPath = components?.path ?? "/"
        let host = remoteHost
        guard !gate.isLocked(host: host) else {
            return respond(status: "429 Too Many Requests", contentType: "text/html; charset=utf-8", body: Self.lockedPage)
        }
        // Requests without the code (the bare address, the favicon the browser asks for) get an
        // explanation and do not count as failed attempts.
        if rawPath == "/" || rawPath == "/index.html" {
            return respond(status: "403 Forbidden", contentType: "text/html; charset=utf-8", body: Self.missingCodePage)
        }
        if rawPath == "/favicon.ico" {
            return respond(status: "404 Not Found", body: "not found")
        }
        guard let path = gate.authorize(path: rawPath, host: host) else {
            return respond(status: "403 Forbidden", contentType: "text/html; charset=utf-8", body: Self.missingCodePage)
        }
        switch (method, path) {
        case ("GET", "/"), ("GET", "/index.html"):
            respond(status: "200 OK", contentType: "text/html; charset=utf-8", body: Self.page)
        case ("PUT", "/upload"), ("POST", "/upload"):
            let rawName = components?.queryItems?.first(where: { $0.name == "name" })?.value ?? "juego"
            fileName = LocalLibrary.safeFileName(rawName)
            expected = Int64(headers["content-length"] ?? "") ?? -1
            guard expected > 0 else { return respond(status: "411 Length Required", body: "missing length") }
            beginUpload(leftover: leftover)
        default:
            respond(status: "404 Not Found", body: "not found")
        }
    }

    private func beginUpload(leftover: Data) {
        let temporary = FileManager.default.temporaryDirectory
        if let available = try? temporary.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage,
           available < expected + Self.freeSpaceMargin {
            report(.failed("Sin espacio para \(fileName)"))
            return respond(status: "507 Insufficient Storage", body: "not enough free space on the device")
        }
        let url = temporary.appendingPathComponent("kp-wifi-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: url.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: url) else {
            return respond(status: "500 Internal Server Error", body: "disk error")
        }
        output = handle
        outputURL = url
        report(.started(fileName))
        armIdleTimer(Self.bodyIdleTimeout)
        write(leftover)
        guard !isClosed else { return }
        if written >= expected { finishUpload() } else { receiveBody() }
    }

    private func receiveBody() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4 * 1024 * 1024) { [self] data, _, isComplete, error in
            guard !isClosed else { return }
            if let data, !data.isEmpty {
                armIdleTimer(Self.bodyIdleTimeout)
                write(data)
                guard !isClosed else { return }
            }
            if written >= expected {
                finishUpload()
            } else if error != nil || isComplete {
                abortUpload("Transferencia de \(fileName) interrumpida")
            } else {
                receiveBody()
            }
        }
    }

    private func write(_ data: Data) {
        guard !data.isEmpty, let output else { return }
        let slice = data.prefix(Int(max(0, expected - written)))
        do {
            try output.write(contentsOf: slice)
            written += Int64(slice.count)
        } catch {
            abortUpload("Sin espacio para \(fileName)")
        }
    }

    private func finishUpload() {
        try? output?.close()
        output = nil
        guard let outputURL else { return close() }
        report(.finished(outputURL, fileName))
        respond(status: "200 OK", contentType: "application/json", body: "{\"ok\":true}")
    }

    private func abortUpload(_ message: String) {
        try? output?.close()
        output = nil
        if let outputURL { try? FileManager.default.removeItem(at: outputURL) }
        outputURL = nil
        report(.failed(message))
        close()
    }

    private func respond(status: String, contentType: String = "text/plain; charset=utf-8", body: String) {
        let payload = Data(body.utf8)
        // No CORS header: only the page served from this same address may upload.
        var response = Data("HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(payload.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n".utf8)
        response.append(payload)
        // Bound the time spent sending the response too.
        armIdleTimer(Self.headerTimeout)
        connection.send(content: response, completion: .contentProcessed { [self] _ in
            close()
        })
    }

    private static let missingCodePage = """
    <!doctype html><html lang="es"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1"><title>KernelPlay</title>
    <style>body{margin:0;font-family:-apple-system,Segoe UI,Roboto,sans-serif;background:#0b0b0d;color:#f2f2f7;display:flex;justify-content:center}
    main{width:min(560px,92vw);padding:48px 0}p{color:#9a9aa2}</style></head><body><main>
    <h1>Falta el código</h1>
    <p>Escribe la dirección completa que muestra KernelPlay en el iPhone, incluido el código final (por ejemplo http://192.168.1.20:8080/123456).</p>
    </main></body></html>
    """

    private static let lockedPage = """
    <!doctype html><html lang="es"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1"><title>KernelPlay</title>
    <style>body{margin:0;font-family:-apple-system,Segoe UI,Roboto,sans-serif;background:#0b0b0d;color:#f2f2f7;display:flex;justify-content:center}
    main{width:min(560px,92vw);padding:48px 0}p{color:#9a9aa2}</style></head><body><main>
    <h1>Demasiados intentos</h1>
    <p>Se han probado demasiados códigos incorrectos. Cierra y vuelve a abrir «Enviar por Wi-Fi» en el iPhone para obtener un código nuevo.</p>
    </main></body></html>
    """

    private static let page = """
    <!doctype html><html lang="es"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1">
    <title>KernelPlay · Enviar juegos</title>
    <style>
    body{margin:0;font-family:-apple-system,Segoe UI,Roboto,sans-serif;background:#0b0b0d;color:#f2f2f7;display:flex;justify-content:center}
    main{width:min(640px,92vw);padding:40px 0}
    h1{font-size:28px;margin:0 0 6px}p{color:#9a9aa2;margin:0 0 24px}
    #drop{border:2px dashed #3a3a40;border-radius:20px;padding:48px 20px;text-align:center;cursor:pointer;transition:.2s}
    #drop.on{border-color:#30d158;background:#30d15814}
    #drop b{display:block;font-size:18px;margin-bottom:6px}
    .row{background:#1c1c1f;border-radius:14px;padding:12px 14px;margin-top:10px}
    .name{display:flex;justify-content:space-between;font-size:14px;gap:12px}
    .bar{height:6px;background:#2c2c30;border-radius:3px;margin-top:8px;overflow:hidden}
    .bar i{display:block;height:100%;width:0;background:#30d158;transition:width .2s}
    .ok{color:#30d158}.err{color:#ff453a}
    </style></head><body><main>
    <h1>Enviar juegos a KernelPlay</h1>
    <p>Arrastra aquí tus ROMs o archivos .zip. Mantén la app abierta en el iPhone hasta que terminen.</p>
    <div id="drop"><b>Suelta los archivos aquí</b>o haz clic para elegirlos<input id="pick" type="file" multiple hidden></div>
    <div id="list"></div>
    <script>
    const drop=document.getElementById('drop'),pick=document.getElementById('pick'),list=document.getElementById('list');
    let queue=Promise.resolve();
    drop.onclick=()=>pick.click();
    pick.onchange=()=>add(pick.files);
    ['dragenter','dragover'].forEach(e=>drop.addEventListener(e,ev=>{ev.preventDefault();drop.classList.add('on')}));
    ['dragleave','drop'].forEach(e=>drop.addEventListener(e,ev=>{ev.preventDefault();drop.classList.remove('on')}));
    drop.addEventListener('drop',ev=>add(ev.dataTransfer.files));
    function fmt(b){const u=['B','KB','MB','GB'];let i=0;while(b>=1024&&i<3){b/=1024;i++}return b.toFixed(i?1:0)+' '+u[i]}
    function add(files){for(const f of files){const row=document.createElement('div');row.className='row';
    row.innerHTML='<div class="name"><span></span><span class="st">En cola</span></div><div class="bar"><i></i></div>';
    row.querySelector('span').textContent=f.name;list.prepend(row);queue=queue.then(()=>send(f,row))}}
    function send(f,row){return new Promise(done=>{const x=new XMLHttpRequest(),st=row.querySelector('.st'),bar=row.querySelector('i');
    x.open('PUT',location.pathname.replace(/\\/(index\\.html)?$/,'')+'/upload?name='+encodeURIComponent(f.name));
    x.upload.onprogress=e=>{if(e.lengthComputable){bar.style.width=(e.loaded/e.total*100)+'%';st.textContent=fmt(e.loaded)+' / '+fmt(e.total)}};
    x.onload=()=>{const ok=x.status==200;st.textContent=ok?'Enviado':'Error '+x.status;st.className='st '+(ok?'ok':'err');bar.style.width='100%';done()};
    x.onerror=()=>{st.textContent='Conexión perdida';st.className='st err';done()};x.send(f)})}
    </script></main></body></html>
    """
}
