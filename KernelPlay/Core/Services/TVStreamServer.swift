import CoreGraphics
import Foundation
import ImageIO
import Network
import Observation
import UniformTypeIdentifiers

/// UI state of the browser TV stream (address to type on the TV, viewers).
@MainActor
@Observable
public final class TVStreamState {
    public static let shared = TVStreamState()

    public fileprivate(set) var isRunning = false
    public fileprivate(set) var address: String?
    public fileprivate(set) var viewers = 0
    public fileprivate(set) var errorMessage: String?

    /// Frames per second sent to the browser (30 saves Wi-Fi, 60 is smoother).
    public var framesPerSecond: Int = UserDefaults.standard.object(forKey: "kp.tv.fps") as? Int ?? 30 {
        didSet {
            UserDefaults.standard.set(framesPerSecond, forKey: "kp.tv.fps")
            TVStreamServer.shared.setFramesPerSecond(framesPerSecond)
        }
    }

    private init() {}
}

/// "TV mode" for any browser: the iPhone serves the running game on the local network.
/// - `GET /` player page, `GET /stream.mjpg` MJPEG video, `GET /frame.jpg` single frame
///   (fallback for browsers without MJPEG), and a WebSocket on the next port with 16-bit
///   stereo PCM. The phone keeps the touch controls and acts as the gamepad.
public final class TVStreamServer: @unchecked Sendable {
    public static let shared = TVStreamServer()

    /// Read on the audio render thread: silence the phone while a browser plays the sound.
    nonisolated(unsafe) public static var muteLocalAudio = false

    private static let preferredPort: UInt16 = 8686
    private static let audioChunkSamples = 2048 // 1024 stereo frames (~23 ms at 44.1 kHz)

    private let queue = DispatchQueue(label: "kp.tvstream.net")
    private let encodeQueue = DispatchQueue(label: "kp.tvstream.jpeg", qos: .userInitiated)
    private let lock = NSLock()

    private var running = false
    private var httpListener: NWListener?
    private var audioListener: NWListener?
    private var audioPort: UInt16 = 0
    private var videoClients: [ObjectIdentifier: StreamClient] = [:]
    private var audioClients: [ObjectIdentifier: StreamClient] = [:]
    private var latestJPEG: Data?
    private var encoding = false
    private var lastFrameTime: TimeInterval = 0
    private var lastPollTime: TimeInterval = 0
    private var frameInterval: TimeInterval = 1.0 / 30.0
    private var audioBuffer: [Int16] = []
    private var sentSampleRate: Double = 0

    private init() {}

    // MARK: - Lifecycle

    @MainActor
    public func start() {
        lock.lock()
        if running {
            lock.unlock()
            return
        }
        running = true
        frameInterval = 1.0 / Double(max(10, TVStreamState.shared.framesPerSecond))
        lock.unlock()

        let state = TVStreamState.shared
        state.isRunning = true
        state.errorMessage = nil

        do {
            let http = try Self.makeListener(port: Self.preferredPort, websocket: false)
            let audio = try Self.makeListener(port: Self.preferredPort + 1, websocket: true)

            http.newConnectionHandler = { [weak self] connection in self?.acceptHTTP(connection) }
            audio.newConnectionHandler = { [weak self] connection in self?.acceptAudio(connection) }
            http.stateUpdateHandler = { [weak self, weak http] newState in
                self?.listenerChanged(newState, port: http?.port, isHTTP: true)
            }
            audio.stateUpdateHandler = { [weak self, weak audio] newState in
                self?.listenerChanged(newState, port: audio?.port, isHTTP: false)
            }

            lock.lock()
            httpListener = http
            audioListener = audio
            lock.unlock()

            audio.start(queue: queue)
            http.start(queue: queue)
        } catch {
            stop()
            state.errorMessage = "No se pudo abrir el servidor: \(error.localizedDescription)"
        }
    }

    @MainActor
    public func stop() {
        lock.lock()
        running = false
        let listeners = [httpListener, audioListener].compactMap { $0 }
        httpListener = nil
        audioListener = nil
        let clients = Array(videoClients.values) + Array(audioClients.values)
        videoClients.removeAll()
        audioClients.removeAll()
        latestJPEG = nil
        audioBuffer.removeAll()
        sentSampleRate = 0
        lock.unlock()

        Self.muteLocalAudio = false
        listeners.forEach { $0.cancel() }
        clients.forEach { $0.connection.cancel() }

        let state = TVStreamState.shared
        state.isRunning = false
        state.address = nil
        state.viewers = 0
    }

    public func setFramesPerSecond(_ fps: Int) {
        lock.lock()
        frameInterval = 1.0 / Double(max(10, min(60, fps)))
        lock.unlock()
    }

    private static func makeListener(port: UInt16, websocket: Bool) throws -> NWListener {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        if websocket {
            let options = NWProtocolWebSocket.Options()
            options.autoReplyPing = true
            parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        }
        if let fixed = NWEndpoint.Port(rawValue: port), let listener = try? NWListener(using: parameters, on: fixed) {
            return listener
        }
        return try NWListener(using: parameters)
    }

    private func listenerChanged(_ newState: NWListener.State, port: NWEndpoint.Port?, isHTTP: Bool) {
        switch newState {
        case .ready:
            if !isHTTP {
                lock.lock()
                audioPort = port?.rawValue ?? 0
                lock.unlock()
                return
            }
            let address: String? = {
                guard let ip = WiFiTransferServer.wifiIPv4Address(), let port else { return nil }
                return "http://\(ip):\(port.rawValue)"
            }()
            Task { @MainActor in
                TVStreamState.shared.address = address
                if address == nil {
                    TVStreamState.shared.errorMessage = "Conecta el iPhone a una red Wi-Fi."
                }
            }
        case .failed(let error):
            Task { @MainActor in
                TVStreamState.shared.errorMessage = "El servidor se detuvo: \(error.localizedDescription)"
                self.stop()
            }
        default:
            break
        }
    }

    private func publishViewers() {
        lock.lock()
        let count = max(videoClients.count, audioClients.count) + (Date().timeIntervalSince1970 - lastPollTime < 2 ? 1 : 0)
        Self.muteLocalAudio = !audioClients.isEmpty
        lock.unlock()
        Task { @MainActor in TVStreamState.shared.viewers = count }
    }

    // MARK: - Video

    /// Cheap check from the render thread: is a browser waiting for the next frame?
    public func wantsFrame() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard running, !encoding else { return false }
        let now = Date().timeIntervalSince1970
        guard !videoClients.isEmpty || now - lastPollTime < 2 else { return false }
        return now - lastFrameTime >= frameInterval
    }

    /// Copies one BGRX frame (libretro XRGB8888 layout) and encodes it to JPEG off-thread.
    public func submitFrame(pixels: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int) {
        lock.lock()
        guard running, !encoding, width > 0, height > 0 else {
            lock.unlock()
            return
        }
        encoding = true
        lastFrameTime = Date().timeIntervalSince1970
        lock.unlock()

        let bytes = Data(bytes: pixels, count: bytesPerRow * height)
        encodeQueue.async { [weak self] in
            guard let self else { return }
            let jpeg = Self.encodeJPEG(bytes, width: width, height: height, bytesPerRow: bytesPerRow)
            self.lock.lock()
            self.encoding = false
            if let jpeg { self.latestJPEG = jpeg }
            let clients = Array(self.videoClients.values)
            self.lock.unlock()
            guard let jpeg else { return }
            var part = Data("--kpframe\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpeg.count)\r\n\r\n".utf8)
            part.append(jpeg)
            part.append(Data("\r\n".utf8))
            clients.forEach { $0.send(part) }
        }
    }

    /// Pixel art is upscaled with nearest-neighbour first so JPEG blur stays invisible on a TV.
    private static func encodeJPEG(_ bytes: Data, width: Int, height: Int, bytesPerRow: Int) -> Data? {
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let provider = CGDataProvider(data: bytes as CFData),
              let source = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
                space: colorSpace, bitmapInfo: bitmapInfo, provider: provider,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else { return nil }

        var image = source
        let scale = max(1, min(4, 960 / max(width, height)))
        if scale > 1,
           let context = CGContext(
            data: nil, width: width * scale, height: height * scale, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: bitmapInfo.rawValue
           ) {
            context.interpolationQuality = .none
            context.draw(source, in: CGRect(x: 0, y: 0, width: width * scale, height: height * scale))
            if let scaled = context.makeImage() { image = scaled }
        }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality as String: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    // MARK: - Audio

    /// Called from the core thread with interleaved stereo Int16 samples.
    public func submitAudio(_ samples: UnsafePointer<Int16>, frameCount: Int, sampleRate: Double) {
        lock.lock()
        guard running, !audioClients.isEmpty, frameCount > 0 else {
            lock.unlock()
            return
        }
        audioBuffer.append(contentsOf: UnsafeBufferPointer(start: samples, count: frameCount * 2))
        guard audioBuffer.count >= Self.audioChunkSamples else {
            lock.unlock()
            return
        }
        let chunk = audioBuffer
        audioBuffer.removeAll(keepingCapacity: true)
        let rateChanged = sentSampleRate != sampleRate
        sentSampleRate = sampleRate
        let clients = Array(audioClients.values)
        lock.unlock()

        let pcm = chunk.withUnsafeBufferPointer { Data(buffer: $0) }
        for client in clients {
            if rateChanged { client.sendText(Self.rateMessage(sampleRate)) }
            client.sendBinary(pcm)
        }
    }

    private static func rateMessage(_ rate: Double) -> String {
        "{\"rate\":\(rate > 1_000 ? rate : 44_100)}"
    }

    private func acceptAudio(_ connection: NWConnection) {
        let client = StreamClient(connection: connection, maxInFlight: 12)
        let id = ObjectIdentifier(client)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                guard let self else { return }
                self.lock.lock()
                self.audioClients[id] = client
                let rate = self.sentSampleRate
                self.lock.unlock()
                client.sendText(Self.rateMessage(rate))
                self.publishViewers()
            case .failed, .cancelled:
                self?.removeClient(id)
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveUntilClosed(connection, id: id)
    }

    private func receiveUntilClosed(_ connection: NWConnection, id: ObjectIdentifier) {
        connection.receiveMessage { [weak self] _, _, _, error in
            if error != nil {
                connection.cancel()
                self?.removeClient(id)
                return
            }
            self?.receiveUntilClosed(connection, id: id)
        }
    }

    private func removeClient(_ id: ObjectIdentifier) {
        lock.lock()
        let removed = videoClients.removeValue(forKey: id) != nil || audioClients.removeValue(forKey: id) != nil
        lock.unlock()
        if removed { publishViewers() }
    }

    // MARK: - HTTP

    private func acceptHTTP(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, error in
            guard let self, error == nil, let data, let request = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }
            let firstLine = request.split(separator: "\r\n", maxSplits: 1).first ?? ""
            let parts = firstLine.split(separator: " ")
            let rawPath = parts.count > 1 ? String(parts[1]) : "/"
            let path = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"
            self.route(path, connection: connection)
        }
    }

    private func route(_ path: String, connection: NWConnection) {
        switch path {
        case "/", "/index.html":
            lock.lock()
            let port = audioPort
            lock.unlock()
            let html = Self.playerPage.replacingOccurrences(of: "{{WSPORT}}", with: String(port))
            respond(connection, status: "200 OK", type: "text/html; charset=utf-8", body: Data(html.utf8))

        case "/stream.mjpg":
            let header = "HTTP/1.1 200 OK\r\nContent-Type: multipart/x-mixed-replace; boundary=kpframe\r\n"
                + "Cache-Control: no-cache, no-store\r\nPragma: no-cache\r\nConnection: close\r\n\r\n"
            let client = StreamClient(connection: connection, maxInFlight: 2)
            let id = ObjectIdentifier(client)
            connection.stateUpdateHandler = { [weak self] state in
                if case .failed = state { self?.removeClient(id) }
                if case .cancelled = state { self?.removeClient(id) }
            }
            connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
                guard let self, error == nil else {
                    connection.cancel()
                    return
                }
                self.lock.lock()
                self.videoClients[id] = client
                let last = self.latestJPEG
                self.lock.unlock()
                if let last {
                    var part = Data("--kpframe\r\nContent-Type: image/jpeg\r\nContent-Length: \(last.count)\r\n\r\n".utf8)
                    part.append(last)
                    part.append(Data("\r\n".utf8))
                    client.send(part)
                }
                self.publishViewers()
            })

        case "/frame.jpg":
            lock.lock()
            lastPollTime = Date().timeIntervalSince1970
            let jpeg = latestJPEG
            lock.unlock()
            if let jpeg {
                respond(connection, status: "200 OK", type: "image/jpeg", body: jpeg)
            } else {
                respond(connection, status: "503 Service Unavailable", type: "text/plain", body: Data("loading".utf8))
            }

        default:
            respond(connection, status: "404 Not Found", type: "text/plain", body: Data("not found".utf8))
        }
    }

    private func respond(_ connection: NWConnection, status: String, type: String, body: Data) {
        var response = Data("HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8)
        response.append(body)
        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
    }

    // MARK: - Player page

    private static let playerPage: String = #"""
    <!doctype html>
    <html lang="es"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1">
    <title>KernelPlay TV</title>
    <style>
    html,body{margin:0;height:100%;background:#000;overflow:hidden;color:#fff;font-family:-apple-system,"Segoe UI",Roboto,sans-serif}
    #v{position:absolute;top:0;left:0;width:100%;height:100%;object-fit:contain;image-rendering:pixelated;image-rendering:crisp-edges}
    #go{position:absolute;left:50%;bottom:7%;transform:translateX(-50%);padding:18px 36px;font-size:24px;font-weight:600;border:0;border-radius:40px;background:#4F8BFF;color:#fff;cursor:pointer;box-shadow:0 8px 30px rgba(0,0,0,.5)}
    #go:focus{outline:4px solid #fff}
    #hint{position:absolute;top:18px;left:0;right:0;text-align:center;font-size:18px;opacity:.65;transition:opacity 1s}
    </style></head><body>
    <img id="v" src="/stream.mjpg" alt="">
    <div id="hint">KernelPlay &middot; usa el iPhone como mando</div>
    <button id="go" autofocus>Activar sonido y pantalla completa</button>
    <script>
    (function(){
      var img=document.getElementById('v'),btn=document.getElementById('go'),hint=document.getElementById('hint');
      var polling=false;
      function poll(){
        polling=true;var n=new Image();
        n.onload=function(){img.src=n.src;setTimeout(poll,15);};
        n.onerror=function(){setTimeout(poll,500);};
        n.src='/frame.jpg?t='+Date.now();
      }
      img.onerror=function(){if(!polling){poll();}};
      setTimeout(function(){hint.style.opacity='0';},7000);

      var ctx=null,rate=44100,t=0;
      function connect(){
        var ws=new WebSocket('ws://'+location.hostname+':{{WSPORT}}/');
        ws.binaryType='arraybuffer';
        ws.onmessage=function(e){
          if(typeof e.data==='string'){try{rate=JSON.parse(e.data).rate||rate;}catch(x){}return;}
          var pcm=new Int16Array(e.data),n=pcm.length>>1;if(!n||!ctx){return;}
          var buf=ctx.createBuffer(2,n,rate),L=buf.getChannelData(0),R=buf.getChannelData(1);
          for(var i=0;i<n;i++){L[i]=pcm[2*i]/32768;R[i]=pcm[2*i+1]/32768;}
          var s=ctx.createBufferSource();s.buffer=buf;s.connect(ctx.destination);
          var now=ctx.currentTime;if(t<now+0.02||t>now+0.35){t=now+0.08;}
          s.start(t);t+=buf.duration;
        };
        ws.onclose=function(){setTimeout(connect,2000);};
      }
      btn.onclick=function(){
        var AC=window.AudioContext||window.webkitAudioContext;
        if(AC&&!ctx){ctx=new AC();connect();}
        if(ctx&&ctx.resume){ctx.resume();}
        var el=document.documentElement,fs=el.requestFullscreen||el.webkitRequestFullscreen;
        if(fs){try{fs.call(el);}catch(x){}}
        btn.style.display='none';
      };
    })();
    </script>
    </body></html>
    """#
}

/// One open socket with a small send window: when the network can't keep up, frames are
/// dropped instead of queued, so the TV never falls behind the game.
private final class StreamClient: @unchecked Sendable {
    let connection: NWConnection
    private let maxInFlight: Int
    private let lock = NSLock()
    private var inFlight = 0

    init(connection: NWConnection, maxInFlight: Int) {
        self.connection = connection
        self.maxInFlight = maxInFlight
    }

    func send(_ data: Data) {
        send(data, context: .defaultMessage)
    }

    func sendBinary(_ data: Data) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .binary)
        send(data, context: NWConnection.ContentContext(identifier: "pcm", metadata: [metadata]))
    }

    func sendText(_ text: String) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        send(Data(text.utf8), context: NWConnection.ContentContext(identifier: "meta", metadata: [metadata]))
    }

    private func send(_ data: Data, context: NWConnection.ContentContext) {
        lock.lock()
        guard inFlight < maxInFlight else {
            lock.unlock()
            return
        }
        inFlight += 1
        lock.unlock()
        connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.lock.lock()
            self.inFlight -= 1
            self.lock.unlock()
            if error != nil { self.connection.cancel() }
        })
    }
}
