import Foundation
import Observation

/// Live RetroAchievements session for the game being played.
///
/// Drives rcheevos `rc_client` through `KPRetroAchievementsBridge`: identifies the ROM with the
/// official RetroAchievements hash (computed on-device from the same stream the core reads),
/// logs in with the Keychain token, evaluates achievements every emulated frame against core
/// memory and shows a toast for every unlock. Only one session exists at a time.
@MainActor
@Observable
public final class RetroAchievementsRuntime {
    public static let shared = RetroAchievementsRuntime()

    public enum Phase: Equatable, Sendable {
        case inactive
        case identifying
        case loading
        case active(title: String)
        case unavailable(String)
    }

    public private(set) var phase: Phase = .inactive
    public private(set) var unlockedCount = 0
    public private(set) var totalCount = 0
    public private(set) var pointsUnlocked = 0
    public private(set) var pointsTotal = 0
    public private(set) var hardcore = false

    /// Changes on every start/stop; late callbacks from an older session are ignored.
    private var sessionID = 0
    private var idleTask: Task<Void, Never>?

    private init() {}

    /// RetroAchievements console id (`rc_consoles.h`). nil when RA has no sets for the console.
    public static func consoleID(for console: ConsoleID) -> UInt32? {
        switch console {
        case .megadrive: return 1
        case .n64: return 2
        case .snes: return 3
        case .gba: return 5
        case .ps1: return 12
        case .gamecube: return 16
        case .nds: return 18
        case .wii: return 19
        case .psp: return 41
        case .threeDS, .switch: return nil
        }
    }

    /// Starts a session for the running core. Safe to call without a linked account (no-op).
    public func start(game: Game, core: LibretroCoreAdapter) async {
        stop()
        let account = RetroAchievementsAccount.shared
        guard account.isLoggedIn, let username = account.profile?.username, let token = account.token else {
            return
        }
        guard let raConsole = Self.consoleID(for: game.console) else {
            phase = .unavailable("RetroAchievements no tiene logros para esta consola")
            return
        }
        guard core.supportsRetroAchievements else {
            phase = .unavailable("Este núcleo todavía no expone memoria para logros")
            return
        }

        sessionID &+= 1
        let session = sessionID
        hardcore = account.hardcoreEnabled
        RetroAchievementsHTTP.userAgent = RetroAchievementsAccount.userAgent
        phase = .identifying

        let created = kp_ra_create(
            UnsafeMutableRawPointer(bitPattern: session),
            { _, url, postData, contentType, request in
                RetroAchievementsHTTP.perform(
                    url: url.map { String(cString: $0) },
                    postData: postData.map { String(cString: $0) },
                    contentType: contentType.map { String(cString: $0) },
                    request: request
                )
            },
            { context, event in
                guard let event else { return }
                let session = Int(bitPattern: context)
                let payload = RetroAchievementsEventPayload(event.pointee)
                Task { @MainActor in
                    RetroAchievementsRuntime.shared.handle(payload, session: session)
                }
            },
            { context, status, result, message in
                let session = Int(bitPattern: context)
                let text = message.map { String(cString: $0) }
                Task { @MainActor in
                    RetroAchievementsRuntime.shared.handleStatus(status, result: result, message: text, session: session)
                }
            },
            hardcore ? 1 : 0
        )
        guard created == 0 else {
            phase = .unavailable("No se pudo iniciar RetroAchievements")
            return
        }

        // Some cores (Dolphin) boot asynchronously: RAM is only mapped once the emulated system is
        // running, so `-2` (no readable memory yet) is retried for a while before giving up.
        var attached = core.attachRetroAchievements(consoleID: raConsole)
        var attempts = 0
        while attached == -2, attempts < 20 {
            attempts += 1
            try? await Task.sleep(for: .seconds(1))
            guard session == sessionID else { return }
            attached = core.attachRetroAchievements(consoleID: raConsole)
        }
        guard attached == 0 else {
            kp_ra_destroy()
            phase = .unavailable("El juego no expone memoria para logros")
            return
        }

        let hash = await core.retroAchievementsHash(consoleID: raConsole, fileExtension: game.fileExtension)
        guard session == sessionID else { return }
        guard let hash, !hash.isEmpty else {
            kp_ra_destroy()
            phase = .unavailable("No se pudo identificar la ROM")
            return
        }

        phase = .loading
        username.withCString { userC in
            token.withCString { tokenC in
                hash.withCString { hashC in
                    kp_ra_begin(userC, tokenC, hashC)
                }
            }
        }

        idleTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                if Task.isCancelled || session != RetroAchievementsRuntime.shared.sessionID { break }
                kp_ra_idle()
            }
        }
    }

    /// Ends the session. Call before the core is stopped.
    public func stop() {
        idleTask?.cancel()
        idleTask = nil
        if phase != .inactive {
            kp_ra_destroy()
        }
        sessionID &+= 1
        phase = .inactive
        unlockedCount = 0
        totalCount = 0
        pointsUnlocked = 0
        pointsTotal = 0
    }

    // MARK: - Callbacks

    private func handleStatus(_ status: Int32, result: Int32, message: String?, session: Int) {
        guard session == sessionID else { return }
        switch Int(status) {
        case KP_RA_STATUS_LOGIN:
            if result != 0 {
                phase = .unavailable(message ?? "Sesión de RetroAchievements caducada: vuelve a iniciar sesión")
            }
        case KP_RA_STATUS_GAME_LOADED:
            if result == 0 {
                refreshSummary()
            } else {
                phase = .unavailable(message ?? "Juego no reconocido por RetroAchievements")
            }
        default:
            break
        }
    }

    private func handle(_ event: RetroAchievementsEventPayload, session: Int) {
        guard session == sessionID else { return }
        let toasts = AchievementToastCenter.shared
        switch Int(event.type) {
        case KP_RA_EVENT_ACHIEVEMENT_UNLOCKED:
            toasts.show(AchievementToast(
                title: event.title ?? "Logro desbloqueado",
                subtitle: event.description ?? "",
                symbolName: "trophy.fill",
                tintHex: "#F5C542",
                source: .retroAchievements(points: Int(event.points), hardcore: hardcore)
            ))
            refreshSummary()
        case KP_RA_EVENT_GAME_COMPLETED:
            refreshSummary()
            toasts.show(AchievementToast(
                title: hardcore ? "¡Juego dominado!" : "¡Juego completado!",
                subtitle: event.title ?? currentTitle,
                symbolName: "crown.fill",
                tintHex: "#9FE7FF",
                source: .retroAchievements(points: pointsUnlocked, hardcore: hardcore)
            ))
        case KP_RA_EVENT_SERVER_ERROR:
            if let message = event.message {
                print("[RetroAchievements] server error: \(message)")
            }
        default:
            break
        }
    }

    private var currentTitle: String {
        if case .active(let title) = phase { return title }
        return ""
    }

    private func refreshSummary() {
        var gameID: UInt32 = 0
        var unlocked: UInt32 = 0
        var total: UInt32 = 0
        var pointsDone: UInt32 = 0
        var pointsAll: UInt32 = 0
        guard kp_ra_game_summary(&gameID, &unlocked, &total, &pointsDone, &pointsAll) != 0 else { return }
        let titleCapacity = 256
        var titleBuffer = [CChar](repeating: 0, count: titleCapacity)
        kp_ra_game_title(&titleBuffer, titleCapacity)
        unlockedCount = Int(unlocked)
        totalCount = Int(total)
        pointsUnlocked = Int(pointsDone)
        pointsTotal = Int(pointsAll)
        if total == 0 {
            phase = .unavailable("Este juego no tiene logros oficiales")
        } else {
            phase = .active(title: String(cString: titleBuffer))
        }
    }
}

/// Copy of a `KPRAEvent`; the C strings are only valid during the callback.
private struct RetroAchievementsEventPayload: Sendable {
    let type: Int32
    let achievementID: UInt32
    let points: UInt32
    let title: String?
    let description: String?
    let message: String?

    init(_ event: KPRAEvent) {
        type = event.type
        achievementID = event.achievement_id
        points = event.points
        title = event.title.map { String(cString: $0) }
        description = event.description.map { String(cString: $0) }
        message = event.message.map { String(cString: $0) }
    }
}

/// HTTP transport for rc_client. Runs off the main actor; answers through `kp_ra_http_complete`.
private enum RetroAchievementsHTTP {
    nonisolated(unsafe) static var userAgent = "KernelPlay"

    private struct PendingRequest: @unchecked Sendable {
        let pointer: UnsafeMutableRawPointer?
    }

    static func perform(url: String?, postData: String?, contentType: String?, request: UnsafeMutableRawPointer?) {
        let pending = PendingRequest(pointer: request)
        guard let url, let endpoint = URL(string: url) else {
            kp_ra_http_complete(pending.pointer, nil, 0, Int32(KP_RA_HTTP_NETWORK_ERROR))
            return
        }
        var urlRequest = URLRequest(url: endpoint, timeoutInterval: 30)
        urlRequest.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let postData {
            urlRequest.httpMethod = "POST"
            urlRequest.httpBody = Data(postData.utf8)
            urlRequest.setValue(
                contentType ?? "application/x-www-form-urlencoded",
                forHTTPHeaderField: "Content-Type"
            )
        }
        URLSession.shared.dataTask(with: urlRequest) { data, response, error in
            guard error == nil, let data, let http = response as? HTTPURLResponse else {
                kp_ra_http_complete(pending.pointer, nil, 0, Int32(KP_RA_HTTP_NETWORK_ERROR))
                return
            }
            data.withUnsafeBytes { buffer in
                kp_ra_http_complete(
                    pending.pointer,
                    buffer.baseAddress?.assumingMemoryBound(to: CChar.self),
                    buffer.count,
                    Int32(http.statusCode)
                )
            }
        }.resume()
    }
}
