import CKernelTelegramBridge
import Darwin
import Foundation

// MARK: - Telegram Direct DTOs

public struct TelegramAuthStatus: Equatable, Sendable {
    public let authorized: Bool
    public let username: String
    public let displayName: String
    public let userID: Int64
    public let error: String?
}

public struct TelegramAuthStepResult: Equatable, Sendable {
    public let status: String
    public let phoneCodeHash: String?
    public let qrURL: String?
    public let expiresUnix: Int64?
    public let username: String?
    public let error: String?
}

public struct TelegramChannelOption: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let rawId: Int64
    public let title: String
    public let username: String?
}

public struct TelegramVirtualPartDTO: Codable, Equatable, Sendable {
    public let msgId: Int64
    public let partNumber: Int
    public let offsetStart: Int64
    public let size: Int64
}

public struct TelegramVirtualFileDTO: Codable, Equatable, Sendable {
    public let virtualId: String
    public let displayName: String
    public let fileName: String
    public let consoleId: String
    public let totalSize: Int64
    public let caption: String?
    public let topicHeader: String?
    public let parts: [TelegramVirtualPartDTO]
}

public struct TelegramIgnoredFileDTO: Codable, Equatable, Sendable {
    public let msgId: Int64
    public let fileName: String
    public let reason: String
}

public struct TelegramScanResultDTO: Codable, Equatable, Sendable {
    public let entries: [TelegramVirtualFileDTO]
    public let ignoredFiles: [TelegramIgnoredFileDTO]
    public let totalMessages: Int
    public let error: String?
}

public struct TelegramBotCheckItemDTO: Codable, Equatable, Sendable {
    public let index: Int
    public let username: String?
    public let valid: Bool
    public let error: String?
}

public struct TelegramBotVerifySummaryDTO: Codable, Equatable, Sendable {
    public let total: Int
    public let valid: Int
    public let bots: [TelegramBotCheckItemDTO]
    public let error: String?
}

public struct TelegramBridgeTelemetryDTO: Codable, Equatable, Sendable {
    public let poolSize: Int
    public let activeWorkers: Int
    public let floodWaitActive: Bool
    public let floodWaitRemainingSec: Int
    public let statusText: String?
}

public struct TelegramDirectConfig: Equatable, Sendable {
    public var apiID: Int32
    public var apiHash: String
    public var channelID: String
    public var channelTitle: String
    public var botTokens: [String]
}

public enum TelegramDirectError: LocalizedError {
    case missingAPICredentials
    case invalidChannelID
    case bridgeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .missingAPICredentials:
            return "Introduce tu API ID y API Hash de my.telegram.org antes de continuar."
        case .invalidChannelID:
            return "Introduce un ID de canal válido (ej. -1001234567890) o selecciónalo de la lista."
        case .bridgeFailed(let message):
            return message
        }
    }
}

// MARK: - Keychain C Callbacks for gotd session.Storage

private let kpTelegramSessionPrefix = "tgdirect-mtproto-"

private let kpTelegramSessionLoadCB: kp_tg_session_load_cb = { _, keyPtr, outData, outLen in
    guard let keyPtr, let outData, let outLen else { return -1 }
    let key = String(cString: keyPtr)
    guard let data = SourceCredentialStore.loadSecureData(for: kpTelegramSessionPrefix + key), !data.isEmpty else {
        outData.pointee = nil
        outLen.pointee = 0
        return 1 // session.ErrNotFound
    }
    guard let raw = malloc(data.count)?.assumingMemoryBound(to: UInt8.self) else {
        return -2
    }
    data.copyBytes(to: raw, count: data.count)
    outData.pointee = raw
    outLen.pointee = data.count
    return 0
}

private let kpTelegramSessionStoreCB: kp_tg_session_store_cb = { _, keyPtr, dataPtr, len in
    guard let keyPtr else { return -1 }
    let key = kpTelegramSessionPrefix + String(cString: keyPtr)
    if dataPtr == nil || len == 0 {
        SourceCredentialStore.deleteSecret(for: key)
        return 0
    }
    let data = Data(bytes: dataPtr!, count: len)
    SourceCredentialStore.saveSecureData(data, for: key)
    return 0
}

private let kpTelegramFreeBufCB: kp_tg_free_buf_cb = { ptr in
    if let ptr {
        free(ptr)
    }
}

// MARK: - Swift Bridge Wrapper around KernelTelegramBridge.xcframework

public final class TelegramDirectBridge: @unchecked Sendable {
    public static let shared = TelegramDirectBridge()

    private static let apiIDKey = "tgdirect-api-id"
    private static let apiHashKey = "tgdirect-api-hash"
    private static let channelIDKey = "tgdirect-channel-id"
    private static let channelTitleKey = "tgdirect-channel-title"
    private static let botTokensKey = "tgdirect-bot-tokens"
    private static let virtualRegistryKey = "tgdirect-virtual-registry"

    private let lock = NSLock()
    private var initializedKeypair: (Int32, String)?
    private var virtualRegistry: [String: PersistedVirtualFileRecord] = [:]

    private struct PersistedVirtualFileRecord: Codable, Sendable {
        let virtualId: String
        let channelId: Int64
        let totalSize: Int64
        let parts: [TelegramVirtualPartDTO]
    }

    private init() {
        loadPersistedRegistryFromKeychain()
    }

    // MARK: - Keychain Configuration Storage

    public func loadStoredConfig() -> TelegramDirectConfig {
        let apiID = Int32(SourceCredentialStore.loadSecret(for: Self.apiIDKey) ?? "") ?? 0
        let apiHash = SourceCredentialStore.loadSecret(for: Self.apiHashKey) ?? ""
        let channelID = SourceCredentialStore.loadSecret(for: Self.channelIDKey) ?? ""
        let channelTitle = SourceCredentialStore.loadSecret(for: Self.channelTitleKey) ?? ""

        var tokens: [String] = []
        if let raw = SourceCredentialStore.loadSecureData(for: Self.botTokensKey),
           let decoded = try? JSONDecoder().decode([String].self, from: raw) {
            tokens = decoded
        }
        return TelegramDirectConfig(
            apiID: apiID,
            apiHash: apiHash,
            channelID: channelID,
            channelTitle: channelTitle,
            botTokens: tokens
        )
    }

    public func saveAPICredentials(apiID: Int32, apiHash: String) throws {
        let cleanHash = apiHash.trimmingCharacters(in: .whitespacesAndNewlines)
        guard apiID > 0, !cleanHash.isEmpty else {
            throw TelegramDirectError.missingAPICredentials
        }
        SourceCredentialStore.saveSecret(String(apiID), for: Self.apiIDKey)
        SourceCredentialStore.saveSecret(cleanHash, for: Self.apiHashKey)
        try initializeBridge(apiID: apiID, apiHash: cleanHash)
    }

    public func saveSelectedChannel(channelID: String, title: String) {
        let cleanID = channelID.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanID.isEmpty {
            SourceCredentialStore.deleteSecret(for: Self.channelIDKey)
        } else {
            SourceCredentialStore.saveSecret(cleanID, for: Self.channelIDKey)
        }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanTitle.isEmpty {
            SourceCredentialStore.deleteSecret(for: Self.channelTitleKey)
        } else {
            SourceCredentialStore.saveSecret(cleanTitle, for: Self.channelTitleKey)
        }
    }

    public func saveBotTokens(_ rawTokens: [String]) {
        let cleaned = Self.parseBotTokenLines(rawTokens.joined(separator: "\n"))
        if let encoded = try? JSONEncoder().encode(cleaned) {
            SourceCredentialStore.saveSecureData(encoded, for: Self.botTokensKey)
        }
        configureBotsInBridge(cleaned)
    }

    public static func parseBotTokenLines(_ multiline: String) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for line in multiline.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            if seen.insert(trimmed).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    public static func parseChannelNumericID(_ raw: String) -> Int64? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return Int64(trimmed)
    }

    @discardableResult
    public func ensureInitializedFromKeychain() -> Bool {
        let cfg = loadStoredConfig()
        guard cfg.apiID > 0, !cfg.apiHash.isEmpty else { return false }
        do {
            try initializeBridge(apiID: cfg.apiID, apiHash: cfg.apiHash)
            configureBotsInBridge(cfg.botTokens)
            return true
        } catch {
            return false
        }
    }

    private func initializeBridge(apiID: Int32, apiHash: String) throws {
        lock.lock()
        defer { lock.unlock() }

        if let current = initializedKeypair, current.0 == apiID && current.1 == apiHash {
            return
        }
        // Reinforce JIT coexistence env before first Go call.
        setenv("GODEBUG", "asyncpreemptoff=1", 0)
        let rc = apiHash.withCString { hashPtr in
            kp_tg_init(apiID, hashPtr, kpTelegramSessionLoadCB, kpTelegramSessionStoreCB, kpTelegramFreeBufCB, nil)
        }
        guard rc == 0 else {
            throw TelegramDirectError.bridgeFailed("No se pudo inicializar el motor MTProto (código \(rc))")
        }
        initializedKeypair = (apiID, apiHash)
    }

    private func configureBotsInBridge(_ tokens: [String]) {
        guard ensureInitializedIfReadyOnly() else { return }
        guard let data = try? JSONEncoder().encode(tokens),
              let json = String(data: data, encoding: .utf8) else { return }
        json.withCString { ptr in
            _ = kp_tg_configure_bots(ptr)
        }
    }

    private func ensureInitializedIfReadyOnly() -> Bool {
        lock.lock()
        let ok = initializedKeypair != nil
        lock.unlock()
        return ok
    }

    // MARK: - Authentication

    public func authStatus() async throws -> TelegramAuthStatus {
        guard ensureInitializedFromKeychain() else {
            throw TelegramDirectError.missingAPICredentials
        }
        let rawJSON = await Task.detached(priority: .userInitiated) {
            Self.consumeCString(kp_tg_auth_status_json())
        }.value

        struct Payload: Decodable {
            let authorized: Bool
            let username: String?
            let displayName: String?
            let userId: Int64?
            let error: String?
        }
        let payload = try Self.decodeJSON(Payload.self, from: rawJSON)
        return TelegramAuthStatus(
            authorized: payload.authorized,
            username: payload.username ?? "",
            displayName: payload.displayName ?? "",
            userID: payload.userId ?? 0,
            error: payload.error
        )
    }

    public func startPhoneAuth(phone: String) async throws -> TelegramAuthStepResult {
        guard ensureInitializedFromKeychain() else {
            throw TelegramDirectError.missingAPICredentials
        }
        let clean = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawJSON = await Task.detached(priority: .userInitiated) {
            clean.withCString { ptr in
                Self.consumeCString(kp_tg_auth_start_phone(ptr))
            }
        }.value
        return try Self.decodeAuthStep(from: rawJSON)
    }

    public func submitCode(phone: String, code: String, phoneCodeHash: String) async throws -> TelegramAuthStepResult {
        guard ensureInitializedFromKeychain() else {
            throw TelegramDirectError.missingAPICredentials
        }
        let rawJSON = await Task.detached(priority: .userInitiated) {
            phone.withCString { pPtr in
                code.withCString { cPtr in
                    phoneCodeHash.withCString { hPtr in
                        Self.consumeCString(kp_tg_auth_submit_code(pPtr, cPtr, hPtr))
                    }
                }
            }
        }.value
        return try Self.decodeAuthStep(from: rawJSON)
    }

    public func submitPassword(_ password: String) async throws -> TelegramAuthStepResult {
        guard ensureInitializedFromKeychain() else {
            throw TelegramDirectError.missingAPICredentials
        }
        let rawJSON = await Task.detached(priority: .userInitiated) {
            password.withCString { ptr in
                Self.consumeCString(kp_tg_auth_submit_password(ptr))
            }
        }.value
        return try Self.decodeAuthStep(from: rawJSON)
    }

    public func pollQRAuth() async throws -> TelegramAuthStepResult {
        guard ensureInitializedFromKeychain() else {
            throw TelegramDirectError.missingAPICredentials
        }
        let rawJSON = await Task.detached(priority: .userInitiated) {
            Self.consumeCString(kp_tg_auth_poll_qr())
        }.value
        return try Self.decodeAuthStep(from: rawJSON)
    }

    public func logout() async {
        await Task.detached(priority: .userInitiated) {
            _ = kp_tg_auth_logout()
        }.value
        SourceCredentialStore.deleteSecret(for: kpTelegramSessionPrefix + "user_session")
    }

    // MARK: - Channel & Bot Pool Verification / Indexing

    public func fetchChannels() async throws -> [TelegramChannelOption] {
        guard ensureInitializedFromKeychain() else {
            throw TelegramDirectError.missingAPICredentials
        }
        let rawJSON = await Task.detached(priority: .userInitiated) {
            Self.consumeCString(kp_tg_get_channels_json())
        }.value

        struct Payload: Decodable {
            let channels: [TelegramChannelOption]
            let error: String?
        }
        let payload = try Self.decodeJSON(Payload.self, from: rawJSON)
        if let err = payload.error, !err.isEmpty {
            throw TelegramDirectError.bridgeFailed(err)
        }
        return payload.channels
    }

    public func verifyBots(channelID: Int64, tokens: [String]) async throws -> TelegramBotVerifySummaryDTO {
        guard ensureInitializedFromKeychain() else {
            throw TelegramDirectError.missingAPICredentials
        }
        let tokensJSON = String(data: try JSONEncoder().encode(tokens), encoding: .utf8) ?? "[]"
        let rawJSON = await Task.detached(priority: .userInitiated) {
            tokensJSON.withCString { tokPtr in
                Self.consumeCString(kp_tg_verify_bots_json(channelID, tokPtr))
            }
        }.value
        let result = try Self.decodeJSON(TelegramBotVerifySummaryDTO.self, from: rawJSON)
        saveBotTokens(tokens)
        return result
    }

    public func scanChannel(channelID: Int64, maxMessages: Int32 = 2000) async throws -> TelegramScanResultDTO {
        guard ensureInitializedFromKeychain() else {
            throw TelegramDirectError.missingAPICredentials
        }
        let rawJSON = await Task.detached(priority: .userInitiated) {
            Self.consumeCString(kp_tg_scan_channel_json(channelID, maxMessages))
        }.value

        let result = try Self.decodeJSON(TelegramScanResultDTO.self, from: rawJSON)
        if let err = result.error, !err.isEmpty {
            throw TelegramDirectError.bridgeFailed(err)
        }

        lock.lock()
        for entry in result.entries {
            virtualRegistry[entry.virtualId] = PersistedVirtualFileRecord(
                virtualId: entry.virtualId,
                channelId: channelID,
                totalSize: entry.totalSize,
                parts: entry.parts
            )
        }
        let snapshot = virtualRegistry
        lock.unlock()
        persistRegistryToKeychain(snapshot)
        return result
    }

    // MARK: - Virtual File Registry & Synchronous Range Streaming

    public func virtualFileTotalSize(virtualID: String, channelIDHint: Int64? = nil) -> Int64? {
        _ = ensureInitializedFromKeychain()
        lock.lock()
        let record = virtualRegistry[virtualID]
        lock.unlock()

        if let record {
            registerInGoIfNeeded(record)
            return record.totalSize
        }
        if let channelIDHint {
            loadPersistedRegistryFromKeychain()
            lock.lock()
            let reloaded = virtualRegistry[virtualID]
            lock.unlock()
            if let reloaded {
                registerInGoIfNeeded(reloaded)
                return reloaded.totalSize
            }
            _ = channelIDHint
        }
        return nil
    }

    public func readRangeSync(
        virtualID: String,
        channelID: Int64,
        offset: Int64,
        length: Int64,
        destination: UnsafeMutablePointer<UInt8>
    ) -> (statusCode: Int32, bytesRead: Int64, errorMessage: String?) {
        _ = ensureInitializedFromKeychain()
        if let record = lookupRecord(virtualID: virtualID) {
            registerInGoIfNeeded(record)
        }

        var bytesRead: Int64 = 0
        var errBuf = [CChar](repeating: 0, count: 256)
        let status = virtualID.withCString { vidPtr in
            kp_tg_read_range(
                vidPtr,
                offset,
                length,
                destination,
                &bytesRead,
                &errBuf,
                Int32(errBuf.count)
            )
        }
        let errMsg = String(cString: errBuf)
        _ = channelID
        return (status, bytesRead, errMsg.isEmpty ? nil : errMsg)
    }

    public func currentTelemetrySync() -> TelegramBridgeTelemetryDTO? {
        guard ensureInitializedIfReadyOnly() else { return nil }
        let json = Self.consumeCString(kp_tg_get_telemetry_json())
        return try? Self.decodeJSON(TelegramBridgeTelemetryDTO.self, from: json)
    }

    public func cancelAllActiveReads() {
        kp_tg_cancel_all()
    }

    public func suspendIdleConnections() {
        kp_tg_suspend_idle()
    }

    // MARK: - Helpers

    private func lookupRecord(virtualID: String) -> PersistedVirtualFileRecord? {
        lock.lock()
        defer { lock.unlock() }
        return virtualRegistry[virtualID]
    }

    private func registerInGoIfNeeded(_ record: PersistedVirtualFileRecord) {
        guard let partsData = try? JSONEncoder().encode(record.parts),
              let partsJSON = String(data: partsData, encoding: .utf8) else {
            return
        }
        record.virtualId.withCString { vidPtr in
            partsJSON.withCString { partsPtr in
                _ = kp_tg_register_virtual_file(vidPtr, record.channelId, partsPtr)
            }
        }
    }

    private func persistRegistryToKeychain(_ registry: [String: PersistedVirtualFileRecord]) {
        if let data = try? JSONEncoder().encode(registry) {
            SourceCredentialStore.saveSecureData(data, for: Self.virtualRegistryKey)
        }
    }

    private func loadPersistedRegistryFromKeychain() {
        guard let data = SourceCredentialStore.loadSecureData(for: Self.virtualRegistryKey),
              let decoded = try? JSONDecoder().decode([String: PersistedVirtualFileRecord].self, from: data) else {
            return
        }
        lock.lock()
        virtualRegistry = decoded
        lock.unlock()
    }

    private static func consumeCString(_ ptr: UnsafeMutablePointer<CChar>?) -> String {
        guard let ptr else { return "{}" }
        let str = String(cString: ptr)
        kp_tg_free_string(ptr)
        return str
    }

    private static func decodeJSON<T: Decodable>(_ type: T.Type, from json: String) throws -> T {
        guard let data = json.data(using: .utf8) else {
            throw TelegramDirectError.bridgeFailed("Respuesta UTF-8 inválida desde MTProto")
        }
        return try JSONDecoder().decode(type, from: data)
    }

    private static func decodeAuthStep(from rawJSON: String) throws -> TelegramAuthStepResult {
        struct Payload: Decodable {
            let status: String
            let phoneCodeHash: String?
            let qrUrl: String?
            let expires: Int64?
            let username: String?
            let error: String?
        }
        let p = try decodeJSON(Payload.self, from: rawJSON)
        return TelegramAuthStepResult(
            status: p.status,
            phoneCodeHash: p.phoneCodeHash,
            qrURL: p.qrUrl,
            expiresUnix: p.expires,
            username: p.username,
            error: p.error
        )
    }
}
