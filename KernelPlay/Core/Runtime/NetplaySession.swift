import CryptoKit
import Foundation
import Network
import Observation
import UIKit

/// Two-player LAN netplay over Bonjour (`_kernelplay._tcp`). Free and fully local: no servers.
///
/// The host plays player 1 and the guest player 2. When the guest joins, the host sends its
/// save state; then both devices swap inputs every frame (lockstep with a short input delay),
/// so both emulators run exactly the same frames.
@MainActor
@Observable
final class NetplayController {
    enum Phase: Equatable {
        case idle
        case hosting
        case browsing
        case connecting(String)
        /// Peer joined; the game must be running (not paused) for the state sync to happen.
        case syncing(String)
        case playing(peer: String, isHost: Bool)
        case failed(String)
    }

    struct Host: Identifiable {
        let name: String
        let endpoint: NWEndpoint
        var id: String { name }
    }

    static let serviceType = "_kernelplay._tcp"

    let game: Game
    private(set) var phase: Phase = .idle
    private(set) var hosts: [Host] = []

    var isActive: Bool {
        if case .playing = phase { return true }
        return false
    }

    /// Called with `true` when lockstep starts and `false` when it ends.
    @ObservationIgnored var onActiveChange: ((Bool) -> Void)?
    @ObservationIgnored weak var core: LibretroCoreAdapter?
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var link: NetplayLink?

    init(game: Game) {
        self.game = game
    }

    /// Short tag so guests only see hosts running the same game.
    var gameTag: String {
        let digest = SHA256.hash(data: Data(game.id.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    var canUseNetplay: Bool { core?.supportsExtras ?? false }

    // MARK: Host

    func startHosting() {
        stop()
        guard canUseNetplay else {
            phase = .failed("Este núcleo no admite el juego en red.")
            return
        }
        do {
            let listener = try NWListener(using: Self.parameters())
            var txt = NWTXTRecord()
            txt["game"] = gameTag
            listener.service = NWListener.Service(name: UIDevice.current.name, type: Self.serviceType, domain: nil, txtRecord: txt)
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.accept(connection) }
            }
            listener.stateUpdateHandler = { [weak self] state in
                if case .failed(let error) = state {
                    Task { @MainActor in self?.fail("No se pudo crear la partida: \(error.localizedDescription)") }
                }
            }
            listener.start(queue: .main)
            self.listener = listener
            phase = .hosting
        } catch {
            phase = .failed("No se pudo crear la partida: \(error.localizedDescription)")
        }
    }

    private func accept(_ connection: NWConnection) {
        guard link == nil, case .hosting = phase else {
            connection.cancel()
            return
        }
        listener?.cancel()
        listener = nil
        phase = .connecting("Conectando con el invitado…")
        startLink(connection, isHost: true)
    }

    // MARK: Guest

    func startBrowsing() {
        stop()
        guard canUseNetplay else {
            phase = .failed("Este núcleo no admite el juego en red.")
            return
        }
        let tag = gameTag
        let parameters = NWParameters()
        parameters.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.serviceType, domain: nil), using: parameters)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let found: [Host] = results.compactMap { result in
                guard case .service(let name, _, _, _) = result.endpoint else { return nil }
                if case .bonjour(let txt) = result.metadata, txt["game"] != tag { return nil }
                return Host(name: name, endpoint: result.endpoint)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            Task { @MainActor in self?.hosts = found }
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state {
                Task { @MainActor in self?.fail("No se pudo buscar partidas: \(error.localizedDescription)") }
            }
        }
        browser.start(queue: .main)
        self.browser = browser
        hosts = []
        phase = .browsing
    }

    func join(_ host: Host) {
        browser?.cancel()
        browser = nil
        hosts = []
        phase = .connecting("Uniéndote a \(host.name)…")
        startLink(NWConnection(to: host.endpoint, using: Self.parameters()), isHost: false)
    }

    // MARK: Session

    private func startLink(_ connection: NWConnection, isHost: Bool) {
        guard let core else {
            connection.cancel()
            fail("El juego no está en marcha.")
            return
        }
        let link = NetplayLink(
            connection: connection,
            isHost: isHost,
            gameTag: gameTag,
            localName: UIDevice.current.name,
            core: core
        ) { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        self.link = link
        core.setPreFrameHandler { [weak link] in link?.preFrame() }
        link.start()
    }

    private func handle(_ event: NetplayLink.Event) {
        switch event {
        case .peerJoined(let peer):
            phase = .syncing(peer)
        case .started(let peer, let isHost):
            phase = .playing(peer: peer, isHost: isHost)
            onActiveChange?(true)
        case .closed(let reason):
            let wasActive = isActive
            tearDownLink()
            if wasActive { onActiveChange?(false) }
            phase = reason.map { .failed($0) } ?? .idle
        }
    }

    private func fail(_ message: String) {
        stop()
        phase = .failed(message)
    }

    /// Leaves netplay and returns to normal single-device play.
    func stop() {
        let wasActive = isActive
        listener?.cancel()
        listener = nil
        browser?.cancel()
        browser = nil
        hosts = []
        tearDownLink()
        if wasActive { onActiveChange?(false) }
        phase = .idle
    }

    private func tearDownLink() {
        core?.setPreFrameHandler(nil)
        link?.close(reason: nil, notify: false)
        link = nil
        core?.inputManager.setNetplayPads(nil)
    }

    private static func parameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.includePeerToPeer = true
        return parameters
    }
}

/// Wire protocol + lockstep engine. Network callbacks run on `queue`; `preFrame` runs on the
/// emulation thread before every frame and blocks until the peer's input for that frame arrives.
final class NetplayLink: @unchecked Sendable {
    enum Event {
        case peerJoined(String)
        case started(peer: String, isHost: Bool)
        case closed(String?)
    }

    private enum MessageType: UInt8 {
        case hello = 0
        case state = 1
        case input = 2
        case bye = 3
    }

    private struct Hello: Codable {
        let version: Int
        let tag: String
        let name: String
    }

    private static let protocolVersion = 1
    /// Frames of input delay: hides one LAN round trip at 60 fps.
    private static let inputDelay = 2
    private static let peerTimeout: TimeInterval = 20
    private static let maxMessageSize = 256 * 1024 * 1024

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "com.kernelplay.netplay")
    private let isHost: Bool
    private let gameTag: String
    private let localName: String
    private weak var core: LibretroCoreAdapter?
    private let onEvent: @Sendable (Event) -> Void

    private let condition = NSCondition()
    // Guarded by `condition`.
    private var closed = false
    private var peerName = ""
    private var needsHostSync = false
    private var pendingState: Data?
    private var lockstep = false
    private var frame = 0
    private var localInputs: [Int: NetplayPad] = [:]
    private var remoteInputs: [Int: NetplayPad] = [:]

    init(
        connection: NWConnection,
        isHost: Bool,
        gameTag: String,
        localName: String,
        core: LibretroCoreAdapter,
        onEvent: @escaping @Sendable (Event) -> Void
    ) {
        self.connection = connection
        self.isHost = isHost
        self.gameTag = gameTag
        self.localName = localName
        self.core = core
        self.onEvent = onEvent
        for f in 0..<Self.inputDelay {
            remoteInputs[f] = NetplayPad()
        }
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let hello = Hello(version: Self.protocolVersion, tag: self.gameTag, name: self.localName)
                if let data = try? JSONEncoder().encode(hello) {
                    self.send(.hello, data)
                }
                self.receiveHeader()
            case .failed(let error):
                self.close(reason: "Conexión perdida: \(error.localizedDescription)", notify: true)
            case .waiting(let error):
                self.close(reason: "No se pudo conectar: \(error.localizedDescription)", notify: true)
            case .cancelled:
                self.close(reason: "El otro jugador salió.", notify: true)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    func close(reason: String?, notify: Bool) {
        condition.lock()
        let wasClosed = closed
        closed = true
        lockstep = false
        condition.broadcast()
        condition.unlock()
        guard !wasClosed else { return }
        if !notify {
            send(.bye, Data())
        }
        connection.stateUpdateHandler = nil
        queue.asyncAfter(deadline: .now() + 0.2) { [connection] in connection.cancel() }
        core?.inputManager.setNetplayPads(nil)
        if notify {
            onEvent(.closed(reason))
        }
    }

    // MARK: Lockstep (emulation thread)

    func preFrame() {
        guard let core else { return }

        condition.lock()
        if closed {
            condition.unlock()
            return
        }
        if isHost, needsHostSync {
            needsHostSync = false
            condition.unlock()
            guard let state = core.copyState() else {
                close(reason: "Este núcleo no puede sincronizar partidas en red.", notify: true)
                return
            }
            condition.lock()
            beginLockstepLocked()
            condition.unlock()
            send(.state, state)
            onEvent(.started(peer: peerName, isHost: true))
            condition.lock()
        } else if !isHost, let state = pendingState {
            pendingState = nil
            condition.unlock()
            guard core.restoreState(state) else {
                close(reason: "No se pudo cargar la partida del anfitrión.", notify: true)
                return
            }
            condition.lock()
            beginLockstepLocked()
            condition.unlock()
            onEvent(.started(peer: peerName, isHost: false))
            condition.lock()
        }

        guard lockstep, !closed else {
            condition.unlock()
            return
        }

        let current = frame
        let local = core.inputManager.localPlayerPad()
        localInputs[current + Self.inputDelay] = local
        condition.unlock()
        send(.input, Self.encode(frame: current + Self.inputDelay, pad: local))

        condition.lock()
        let deadline = Date().addingTimeInterval(Self.peerTimeout)
        while remoteInputs[current] == nil, !closed {
            if !condition.wait(until: deadline) { break }
        }
        guard !closed, let remote = remoteInputs.removeValue(forKey: current) else {
            let timedOut = !closed
            condition.unlock()
            if timedOut {
                close(reason: "El otro jugador no responde.", notify: true)
            }
            return
        }
        let mine = localInputs.removeValue(forKey: current) ?? NetplayPad()
        frame = current + 1
        condition.unlock()

        core.inputManager.setNetplayPads(isHost ? [mine, remote] : [remote, mine])
    }

    /// Both sides start at frame 0 from the same state. Inputs already received are kept.
    private func beginLockstepLocked() {
        frame = 0
        lockstep = true
        localInputs.removeAll()
        for f in 0..<Self.inputDelay {
            localInputs[f] = NetplayPad()
            if remoteInputs[f] == nil { remoteInputs[f] = NetplayPad() }
        }
    }

    // MARK: Wire format: [UInt32 big-endian length][UInt8 type][payload]

    private func send(_ type: MessageType, _ payload: Data) {
        var packet = Data(capacity: payload.count + 5)
        var length = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &length) { packet.append(contentsOf: $0) }
        packet.append(type.rawValue)
        packet.append(payload)
        connection.send(content: packet, completion: .contentProcessed { _ in })
    }

    private func receiveHeader() {
        connection.receive(minimumIncompleteLength: 5, maximumLength: 5) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            guard error == nil, let data, data.count == 5 else {
                if isComplete || error != nil {
                    self.close(reason: "El otro jugador salió.", notify: true)
                }
                return
            }
            let bytes = [UInt8](data)
            let length = Int(bytes[0]) << 24 | Int(bytes[1]) << 16 | Int(bytes[2]) << 8 | Int(bytes[3])
            guard length <= Self.maxMessageSize, let type = MessageType(rawValue: bytes[4]) else {
                self.close(reason: "Datos de red no válidos.", notify: true)
                return
            }
            if length == 0 {
                self.handle(type, Data())
                self.receiveHeader()
            } else {
                self.receiveBody(type, length: length)
            }
        }
    }

    private func receiveBody(_ type: MessageType, length: Int) {
        connection.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] data, _, _, error in
            guard let self else { return }
            guard error == nil, let data, data.count == length else {
                self.close(reason: "Conexión perdida.", notify: true)
                return
            }
            self.handle(type, data)
            self.receiveHeader()
        }
    }

    private func handle(_ type: MessageType, _ payload: Data) {
        switch type {
        case .hello:
            guard let hello = try? JSONDecoder().decode(Hello.self, from: payload) else {
                close(reason: "Datos de red no válidos.", notify: true)
                return
            }
            guard hello.version == Self.protocolVersion else {
                close(reason: "El otro iPhone tiene otra versión de KernelPlay.", notify: true)
                return
            }
            guard hello.tag == gameTag else {
                close(reason: "El otro jugador tiene abierto otro juego.", notify: true)
                return
            }
            condition.lock()
            peerName = hello.name
            if isHost { needsHostSync = true }
            condition.unlock()
            onEvent(.peerJoined(hello.name))

        case .state:
            guard !isHost else { return }
            condition.lock()
            pendingState = payload
            condition.unlock()

        case .input:
            guard let decoded = Self.decode(payload) else { return }
            condition.lock()
            remoteInputs[decoded.frame] = decoded.pad
            condition.broadcast()
            condition.unlock()

        case .bye:
            close(reason: "El otro jugador salió.", notify: true)
        }
    }

    private static func encode(frame: Int, pad: NetplayPad) -> Data {
        var data = Data(capacity: 16)
        func append<T: FixedWidthInteger>(_ value: T) {
            var big = value.bigEndian
            withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
        }
        append(UInt32(truncatingIfNeeded: frame))
        append(pad.mask)
        append(pad.leftX)
        append(pad.leftY)
        append(pad.rightX)
        append(pad.rightY)
        return data
    }

    private static func decode(_ data: Data) -> (frame: Int, pad: NetplayPad)? {
        guard data.count == 16 else { return nil }
        let bytes = [UInt8](data)
        func u32(_ at: Int) -> UInt32 {
            UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16 | UInt32(bytes[at + 2]) << 8 | UInt32(bytes[at + 3])
        }
        func i16(_ at: Int) -> Int16 {
            Int16(bitPattern: UInt16(bytes[at]) << 8 | UInt16(bytes[at + 1]))
        }
        let pad = NetplayPad(mask: u32(4), leftX: i16(8), leftY: i16(10), rightX: i16(12), rightY: i16(14))
        return (frame: Int(u32(0)), pad: pad)
    }
}
