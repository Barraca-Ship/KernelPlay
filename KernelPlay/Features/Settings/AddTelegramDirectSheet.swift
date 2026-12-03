import SwiftUI

struct AddTelegramDirectSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(CatalogService.self) private var catalogService

    @State private var apiIDString: String = ""
    @State private var apiHash: String = ""
    @State private var apiSavedBanner: Bool = false

    @State private var phoneNumber: String = ""
    @State private var verificationCode: String = ""
    @State private var phoneCodeHash: String = ""
    @State private var twoFactorPassword: String = ""
    @State private var qrLoginURL: String = ""
    @State private var authStage: AuthStage = .idle
    @State private var authorizedUsername: String = ""

    @State private var channelIDString: String = ""
    @State private var sourceDisplayName: String = "Telegram Directo"
    @State private var availableChannels: [TelegramChannelOption] = []
    @State private var isLoadingChannels: Bool = false

    @State private var botTokensMultiline: String = ""
    @State private var botVerifySummary: TelegramBotVerifySummaryDTO?
    @State private var isVerifyingBots: Bool = false

    @State private var isBusy: Bool = false
    @State private var isSyncingCatalog: Bool = false
    @State private var statusError: String?
    @State private var syncSuccessBanner: String?

    private enum AuthStage {
        case idle
        case codeRequired
        case twoFactorRequired
        case authorized
    }

    private var parsedAPIID: Int32? {
        guard let v = Int32(apiIDString.trimmingCharacters(in: .whitespacesAndNewlines)), v > 0 else { return nil }
        return v
    }

    private var cleanAPIHash: String {
        apiHash.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSaveAPI: Bool {
        parsedAPIID != nil && !cleanAPIHash.isEmpty
    }

    private var parsedChannelID: Int64? {
        TelegramDirectBridge.parseChannelNumericID(channelIDString)
    }

    private var parsedBotTokens: [String] {
        TelegramDirectBridge.parseBotTokenLines(botTokensMultiline)
    }

    var body: some View {
        NavigationStack {
            Form {
                step1APISection
                step2UserSessionSection
                step3ChannelSection
                step4BotsSection
                syncSection

                if let statusError {
                    Section("Estado / Aviso") {
                        Text(statusError)
                            .font(.system(size: 12))
                            .foregroundStyle(KernelTheme.alertRed)
                    }
                }
            }
            .navigationTitle("Telegram Directo (MTProto)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cerrar") { dismiss() }
                }
            }
            .onAppear {
                loadInitialConfig()
            }
        }
        .preferredColorScheme(.dark)
    }

    private var step1APISection: some View {
        Section {
            TextField("API ID (de my.telegram.org)", text: $apiIDString)
                .keyboardType(.numberPad)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            SecureField("API Hash (32 caracteres hex)", text: $apiHash)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            Button {
                saveAPICredentials()
            } label: {
                HStack {
                    Label("Guardar API ID / Hash en Keychain", systemImage: "key.fill")
                    Spacer()
                    if apiSavedBanner {
                        Text("Guardado")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(KernelTheme.readyGreen)
                    }
                }
            }
            .disabled(!canSaveAPI || isBusy)
        } header: {
            Text("Paso 1 · Credenciales Telegram API")
        } footer: {
            Text("Se almacenan cifradas en el Keychain de iOS (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`). Obténlas gratis en my.telegram.org.")
                .font(.system(size: 11))
        }
    }

    private var step2UserSessionSection: some View {
        Section {
            if authStage == .authorized {
                HStack {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(KernelTheme.readyGreen)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(authorizedUsername.isEmpty ? "Sesión MTProto conectada" : "Conectado como @\(authorizedUsername)")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(KernelTheme.readyGreen)
                        Text("Indexado de canales activo sin PC ni servidores")
                            .font(.system(size: 11))
                            .foregroundStyle(KernelTheme.secondaryText)
                    }
                    Spacer()
                    Button("Salir", role: .destructive) {
                        Task { await performLogout() }
                    }
                    .font(.system(size: 12, weight: .semibold))
                }
            } else {
                TextField("Teléfono con prefijo (ej. +34600123456)", text: $phoneNumber)
                    .keyboardType(.phonePad)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                if authStage == .idle {
                    Button {
                        Task { await requestCode() }
                    } label: {
                        HStack {
                            Label("Enviar código por Telegram / SMS", systemImage: "message.badge.filled.fill")
                            if isBusy { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(!canSaveAPI || phoneNumber.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isBusy)
                }

                if authStage == .codeRequired {
                    TextField("Código de verificación (Telegram)", text: $verificationCode)
                        .keyboardType(.numberPad)
                    Button {
                        Task { await submitCode() }
                    } label: {
                        HStack {
                            Label("Confirmar código", systemImage: "checkmark.circle.fill")
                            if isBusy { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(verificationCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isBusy)
                }

                if authStage == .twoFactorRequired {
                    SecureField("Contraseña 2FA de Telegram", text: $twoFactorPassword)
                    Button {
                        Task { await submitPassword() }
                    } label: {
                        HStack {
                            Label("Verificar contraseña 2FA", systemImage: "lock.open.fill")
                            if isBusy { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(twoFactorPassword.isEmpty || isBusy)
                }

                Button {
                    Task { await pollQRLogin() }
                } label: {
                    Label(qrLoginURL.isEmpty ? "Alternativa: Iniciar sesión por enlace QR" : "Comprobar aceptación QR", systemImage: "qrcode")
                }
                .disabled(!canSaveAPI || isBusy)

                if !qrLoginURL.isEmpty, let url = URL(string: qrLoginURL) {
                    VStack(alignment: .leading, spacing: 4) {
                        Link("Abrir enlace QR en la app oficial de Telegram", destination: url)
                            .font(.system(size: 12, weight: .semibold))
                        Text("Tras aceptarlo en Telegram, pulsa «Comprobar aceptación QR».")
                            .font(.system(size: 11))
                            .foregroundStyle(KernelTheme.secondaryText)
                    }
                }
            }
        } header: {
            Text("Paso 2 · Sesión de usuario (Solo para listar/indexar)")
        }
    }

    private var step3ChannelSection: some View {
        Section {
            TextField("Nombre en biblioteca", text: $sourceDisplayName)

            TextField("ID del canal privado (ej. -1001234567890)", text: $channelIDString)
                .keyboardType(.numbersAndPunctuation)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            Button {
                Task { await loadUserChannels() }
            } label: {
                HStack {
                    Label("Elegir canal de mi cuenta", systemImage: "list.bullet.rectangle.fill")
                    if isLoadingChannels { Spacer(); ProgressView() }
                }
            }
            .disabled(authStage != .authorized || isLoadingChannels)

            if !availableChannels.isEmpty {
                Picker("Canal detectado", selection: $channelIDString) {
                    Text("Selecciona un canal…").tag(channelIDString)
                    ForEach(availableChannels) { ch in
                        Text("\(ch.title) (\(ch.id))").tag(ch.id)
                    }
                }
                .onChange(of: channelIDString) { _, newValue in
                    if let matched = availableChannels.first(where: { $0.id == newValue }) {
                        sourceDisplayName = matched.title
                        TelegramDirectBridge.shared.saveSelectedChannel(channelID: matched.id, title: matched.title)
                    }
                }
            }
        } header: {
            Text("Paso 3 · Canal almacén de ROMs")
        }
    }

    private var step4BotsSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text("Tokens de bots lectores (1 por línea, opcional):")
                    .font(.system(size: 12))
                    .foregroundStyle(KernelTheme.secondaryText)
                TextEditor(text: $botTokensMultiline)
                    .frame(minHeight: 88)
                    .font(.system(size: 12, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }

            Button {
                Task { await verifyBotPool() }
            } label: {
                HStack {
                    Label("Verificar bots en el canal", systemImage: "shield.checkered")
                    if isVerifyingBots { Spacer(); ProgressView() }
                }
            }
            .disabled(!canSaveAPI || parsedChannelID == nil || parsedBotTokens.isEmpty || isVerifyingBots)

            if let botVerifySummary {
                HStack {
                    Text("Bots operativos en el canal")
                    Spacer()
                    Text("\(botVerifySummary.valid) / \(botVerifySummary.total) válidos")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(botVerifySummary.valid > 0 ? KernelTheme.readyGreen : KernelTheme.alertRed)
                }
                ForEach(botVerifySummary.bots, id: \.index) { item in
                    HStack {
                        Text(item.username?.isEmpty == false ? "@\(item.username!)" : "Bot #\(item.index + 1)")
                            .font(.system(size: 12))
                        Spacer()
                        if item.valid {
                            Text("OK")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(KernelTheme.readyGreen)
                        } else {
                            Text(item.error ?? "Error")
                                .font(.system(size: 11))
                                .foregroundStyle(KernelTheme.alertRed)
                                .lineLimit(1)
                        }
                    }
                }
            }
        } header: {
            Text("Paso 4 · Pool paralelo de Bots (Descargas rápidas)")
        } footer: {
            Text("Añade de 1 a 5 bots como administradores del canal para repartir rangos MTProto de 512 KB en paralelo y evitar FloodWait en la cuenta principal.")
                .font(.system(size: 11))
        }
    }

    private var syncSection: some View {
        Section {
            Button {
                Task { await saveAndSyncCatalog() }
            } label: {
                HStack {
                    Label("Sincronizar catálogo", systemImage: "arrow.triangle.2.circlepath.circle.fill")
                        .font(.system(size: 15, weight: .semibold))
                    if isSyncingCatalog { Spacer(); ProgressView() }
                }
            }
            .disabled(authStage != .authorized || parsedChannelID == nil || isSyncingCatalog)

            if let syncSuccessBanner {
                Text(syncSuccessBanner)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(KernelTheme.readyGreen)
            }
        }
    }

    // MARK: - Actions

    private func loadInitialConfig() {
        let cfg = TelegramDirectBridge.shared.loadStoredConfig()
        if cfg.apiID > 0 { apiIDString = String(cfg.apiID) }
        if !cfg.apiHash.isEmpty { apiHash = cfg.apiHash }
        if !cfg.channelID.isEmpty { channelIDString = cfg.channelID }
        if !cfg.channelTitle.isEmpty { sourceDisplayName = cfg.channelTitle }
        if !cfg.botTokens.isEmpty { botTokensMultiline = cfg.botTokens.joined(separator: "\n") }

        if cfg.apiID > 0 && !cfg.apiHash.isEmpty {
            _ = TelegramDirectBridge.shared.ensureInitializedFromKeychain()
            Task { await refreshAuthStatus() }
        }
    }

    private func saveAPICredentials() {
        guard let apiID = parsedAPIID else { return }
        statusError = nil
        do {
            try TelegramDirectBridge.shared.saveAPICredentials(apiID: apiID, apiHash: cleanAPIHash)
            apiSavedBanner = true
            Task { await refreshAuthStatus() }
        } catch {
            statusError = error.localizedDescription
        }
    }

    private func refreshAuthStatus() async {
        do {
            let st = try await TelegramDirectBridge.shared.authStatus()
            if st.authorized {
                authorizedUsername = st.username.isEmpty ? st.displayName : st.username
                authStage = .authorized
            } else {
                authStage = .idle
            }
        } catch {
            // Do not surface noisy error before user signs in
        }
    }

    private func requestCode() async {
        saveAPICredentials()
        isBusy = true
        statusError = nil
        defer { isBusy = false }
        do {
            let res = try await TelegramDirectBridge.shared.startPhoneAuth(phone: phoneNumber)
            switch res.status {
            case "code_required":
                phoneCodeHash = res.phoneCodeHash ?? ""
                authStage = .codeRequired
            case "authorized":
                authorizedUsername = res.username ?? ""
                authStage = .authorized
            default:
                statusError = res.error ?? "No se pudo solicitar el código."
            }
        } catch {
            statusError = error.localizedDescription
        }
    }

    private func submitCode() async {
        isBusy = true
        statusError = nil
        defer { isBusy = false }
        do {
            let res = try await TelegramDirectBridge.shared.submitCode(
                phone: phoneNumber,
                code: verificationCode,
                phoneCodeHash: phoneCodeHash
            )
            switch res.status {
            case "authorized":
                authorizedUsername = res.username ?? ""
                authStage = .authorized
            case "2fa_required":
                authStage = .twoFactorRequired
            default:
                statusError = res.error ?? "Código incorrecto."
            }
        } catch {
            statusError = error.localizedDescription
        }
    }

    private func submitPassword() async {
        isBusy = true
        statusError = nil
        defer { isBusy = false }
        do {
            let res = try await TelegramDirectBridge.shared.submitPassword(twoFactorPassword)
            if res.status == "authorized" {
                authorizedUsername = res.username ?? ""
                authStage = .authorized
            } else {
                statusError = res.error ?? "Contraseña 2FA incorrecta."
            }
        } catch {
            statusError = error.localizedDescription
        }
    }

    private func pollQRLogin() async {
        saveAPICredentials()
        isBusy = true
        statusError = nil
        defer { isBusy = false }
        do {
            let res = try await TelegramDirectBridge.shared.pollQRAuth()
            switch res.status {
            case "authorized":
                authorizedUsername = res.username ?? ""
                authStage = .authorized
                qrLoginURL = ""
            case "2fa_required":
                authStage = .twoFactorRequired
            case "qr_token":
                qrLoginURL = res.qrURL ?? ""
            default:
                statusError = res.error ?? "Error generando token QR."
            }
        } catch {
            statusError = error.localizedDescription
        }
    }

    private func performLogout() async {
        isBusy = true
        defer { isBusy = false }
        await TelegramDirectBridge.shared.logout()
        authorizedUsername = ""
        verificationCode = ""
        twoFactorPassword = ""
        qrLoginURL = ""
        authStage = .idle
    }

    private func loadUserChannels() async {
        isLoadingChannels = true
        statusError = nil
        defer { isLoadingChannels = false }
        do {
            availableChannels = try await TelegramDirectBridge.shared.fetchChannels()
        } catch {
            statusError = error.localizedDescription
        }
    }

    private func verifyBotPool() async {
        guard let cid = parsedChannelID else { return }
        isVerifyingBots = true
        statusError = nil
        defer { isVerifyingBots = false }
        do {
            botVerifySummary = try await TelegramDirectBridge.shared.verifyBots(channelID: cid, tokens: parsedBotTokens)
        } catch {
            statusError = error.localizedDescription
        }
    }

    private func saveAndSyncCatalog() async {
        isSyncingCatalog = true
        statusError = nil
        syncSuccessBanner = nil
        defer { isSyncingCatalog = false }

        if !parsedBotTokens.isEmpty {
            TelegramDirectBridge.shared.saveBotTokens(parsedBotTokens)
        }
        await catalogService.addTelegramDirectSource(
            name: sourceDisplayName,
            channelID: channelIDString,
            channelTitle: availableChannels.first(where: { $0.id == channelIDString })?.title ?? sourceDisplayName
        )
        if let err = catalogService.lastSyncError {
            statusError = err
        } else {
            let total = catalogService.sources.first(where: { $0.sourceKind == .telegramDirect })?.lastGameCount ?? catalogService.games.count
            syncSuccessBanner = "Sincronización completa: \(total) ROM(s) listas en tu biblioteca."
        }
    }
}
