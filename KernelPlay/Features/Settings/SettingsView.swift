import SwiftUI

/// Settings hub: a device card on top and grouped, colored rows that each open one simple page.
public struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppSettingsStore.self) private var settings
    @Environment(CatalogService.self) private var catalogService
    @Environment(JITDetector.self) private var jitDetector
    @Environment(SystemFilesManager.self) private var systemFilesManager

    private let library = LocalLibrary.shared

    public init() {}

    public var body: some View {
        List {
            Section {
                deviceCard
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }

            Section {
                NavigationLink {
                    AddGamesView()
                } label: {
                    SettingsRow(
                        title: "Añadir juegos",
                        subtitle: "Archivos, Wi-Fi, enlace, Google Drive, Dropbox, NAS…",
                        systemImage: "plus",
                        color: KernelTheme.readyGreen
                    )
                }
                NavigationLink {
                    CatalogSourcesView()
                } label: {
                    SettingsRow(
                        title: "Fuentes en streaming",
                        subtitle: "Telegram, Teldrive y catálogos JSON",
                        systemImage: "dot.radiowaves.left.and.right",
                        color: Color(red: 0.16, green: 0.6, blue: 0.9),
                        value: catalogService.sources.isEmpty ? nil : "\(catalogService.sources.count)"
                    )
                }
            } header: {
                Text("Tus juegos")
            }

            Section {
                NavigationLink {
                    PerformanceSettingsPage()
                } label: {
                    SettingsRow(
                        title: "Rendimiento",
                        subtitle: settings.autoOptimizeEnabled ? "Automático: la app elige la mejor calidad" : "Manual",
                        systemImage: "bolt.fill",
                        color: .purple
                    )
                }
                NavigationLink {
                    DisplayControlsSettingsPage()
                } label: {
                    SettingsRow(title: "Imagen y controles", subtitle: "Filtro de píxeles y mandos", systemImage: "gamecontroller.fill", color: .blue)
                }
                NavigationLink {
                    GameplaySettingsPage()
                } label: {
                    SettingsRow(
                        title: "Partida",
                        subtitle: "Avance rápido, rebobinar, autoguardado, efectos CRT y vibración",
                        systemImage: "forward.fill",
                        color: .teal
                    )
                }
                NavigationLink {
                    ControllerSettingsPage()
                } label: {
                    SettingsRow(
                        title: "Mandos y atajos",
                        subtitle: "Cambiar botones por consola y atajos con Select",
                        systemImage: "l.joystick.tilt.left.fill",
                        color: .mint
                    )
                }
                NavigationLink {
                    SkinsSettingsPage()
                } label: {
                    SettingsRow(
                        title: "Skins de mando",
                        subtitle: "Importa skins .deltaskin para los controles táctiles",
                        systemImage: "paintpalette.fill",
                        color: .orange
                    )
                }
                NavigationLink {
                    BackupSettingsPage()
                } label: {
                    SettingsRow(
                        title: "Copia de seguridad",
                        subtitle: "Partidas, estados, trucos y ajustes en Google Drive o Dropbox",
                        systemImage: "externaldrive.fill.badge.icloud",
                        color: .green
                    )
                }
                NavigationLink {
                    OnlinePlaySettingsPage()
                } label: {
                    SettingsRow(
                        title: "Juego online",
                        subtitle: "Multijugador por internet en PSP y DS",
                        systemImage: "globe",
                        color: .indigo
                    )
                }
                NavigationLink {
                    SavesSettingsPage()
                } label: {
                    SettingsRow(
                        title: "Partidas guardadas",
                        subtitle: settings.iCloudSaveSyncEnabled ? "Copia en iCloud activada" : "Solo en este iPhone",
                        systemImage: "icloud.fill",
                        color: .cyan
                    )
                }
                NavigationLink {
                    TrophyCaseView()
                } label: {
                    SettingsRow(
                        title: "Trofeos",
                        subtitle: "Tu vitrina de KernelPlay",
                        systemImage: "trophy.fill",
                        color: .yellow
                    )
                }
            } header: {
                Text("Jugar")
            }

            Section {
                NavigationLink {
                    SystemFilesView()
                } label: {
                    SettingsRow(
                        title: "BIOS y firmware",
                        subtitle: "Necesarios para algunas consolas",
                        systemImage: "cpu.fill",
                        color: .orange,
                        value: "\(systemFilesManager.importedRecords.count)"
                    )
                }
                NavigationLink {
                    StorageSettingsPage()
                } label: {
                    SettingsRow(
                        title: "Almacenamiento",
                        subtitle: "Espacio usado y caché",
                        systemImage: "internaldrive.fill",
                        color: .gray,
                        value: LocalLibrary.format(library.totalBytes + StorageLayout.currentStreamCacheBytes())
                    )
                }
                NavigationLink {
                    ArtworkSettingsPage()
                } label: {
                    SettingsRow(title: "Carátulas", subtitle: "Portadas automáticas", systemImage: "photo.fill", color: .pink)
                }
            } header: {
                Text("Sistema")
            }

            Section {
                NavigationLink {
                    AdvancedSettingsPage()
                } label: {
                    SettingsRow(title: "Avanzado", subtitle: "Diagnóstico, JIT y ajustes técnicos", systemImage: "wrench.and.screwdriver.fill", color: Color(white: 0.35))
                }
                NavigationLink {
                    AboutLicensesView()
                } label: {
                    SettingsRow(title: "Acerca de", subtitle: "Versión, aviso legal y licencias", systemImage: "info.circle.fill", color: .blue)
                }
            }
        }
        .kernelSettingsPage("Ajustes")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Cerrar") { dismiss() }
            }
        }
        .onAppear { jitDetector.refresh() }
    }

    private var deviceCard: some View {
        let device = DeviceProfile.current
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                SettingsIcon(systemImage: "iphone.gen3", color: .purple, size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Tu \(UIDevice.current.model)")
                        .font(.system(size: 17, weight: .semibold))
                    Text("Potencia: \(device.tier.label) · \(String(format: "%.0f GB RAM", device.memoryGB.rounded()))")
                        .font(.system(size: 13))
                        .foregroundStyle(KernelTheme.secondaryText)
                }
            }
            HStack(spacing: 10) {
                statusPill(
                    title: jitDetector.isJITEnabled ? "JIT activo" : "Sin JIT",
                    systemImage: jitDetector.isJITEnabled ? "bolt.fill" : "bolt.slash.fill",
                    color: jitDetector.isJITEnabled ? KernelTheme.readyGreen : KernelTheme.warningAmber
                )
                statusPill(
                    title: "\(catalogService.games.count) juegos",
                    systemImage: "gamecontroller.fill",
                    color: .blue
                )
                statusPill(
                    title: settings.autoOptimizeEnabled ? "IA activa" : "Manual",
                    systemImage: "sparkles",
                    color: .purple
                )
            }
            if !jitDetector.isJITEnabled {
                Text("Sin JIT, Switch, Wii, GameCube y 3DS pueden ir lentos o no arrancar. El resto de consolas funcionan perfectamente.")
                    .font(.system(size: 12))
                    .foregroundStyle(KernelTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(LinearGradient(
                    colors: [Color.purple.opacity(0.28), Color.blue.opacity(0.12)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08))
        )
    }

    private func statusPill(title: String, systemImage: String, color: Color) -> some View {
        Label(title, systemImage: systemImage)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Capsule().fill(color.opacity(0.15)))
            .lineLimit(1)
    }
}

struct AddTeldriveSourceSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(CatalogService.self) private var catalogService

    @State private var name: String = "Mi Nube Telegram"
    @State private var baseURLString: String = ""
    @State private var rootPath: String = "/"
    @State private var authType: SourceAuthType = .cookie
    @State private var secret: String = ""

    @State private var isTesting: Bool = false
    @State private var testResult: TeldriveSyncResult?
    @State private var testError: String?

    private var parsedURL: URL? {
        guard let url = URL(string: baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            return nil
        }
        return url
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Instancia tgdrive/teldrive") {
                    TextField("Nombre (ej. Mi Nube Telegram)", text: $name)
                    TextField("https://teldrive.mi-servidor.com", text: $baseURLString)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Carpeta raíz (ej. / o /KernelPlay)", text: $rootPath)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section("Autenticación segura (Keychain)") {
                    Picker("Método", selection: $authType) {
                        Text("Cookie (access_token / teldrive_access)").tag(SourceAuthType.cookie)
                        Text("Bearer JWT").tag(SourceAuthType.bearer)
                        Text("Sin autenticación").tag(SourceAuthType.none)
                    }

                    if authType != .none {
                        SecureField(authType == .cookie ? "Valor de access_token / Cookie" : "Token JWT Bearer", text: $secret)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                Section {
                    Button {
                        Task { await runConnectionTest() }
                    } label: {
                        HStack {
                            Label("Probar conexión y sincronizar", systemImage: "checkmark.icloud.fill")
                            if isTesting {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(parsedURL == nil || isTesting)
                }

                if let testResult {
                    Section("Resultado de exploración") {
                        LabeledContent("API detectada", value: testResult.apiMode == .v2 ? "Teldrive v2 (/api/v1/files)" : "Teldrive v1 (/api/files)")
                        LabeledContent("Carpetas recorridas", value: "\(testResult.foldersScanned)")
                        LabeledContent("Juegos válidos", value: "\(testResult.games.count)")
                            .foregroundStyle(KernelTheme.readyGreen)

                        if !testResult.rejectedFiles.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(testResult.rejectedFiles.count) archivo(s) ignorados (formato sólido no streaming):")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(KernelTheme.warningAmber)
                                ForEach(Array(testResult.rejectedFiles.prefix(5).enumerated()), id: \.offset) { _, entry in
                                    Text("• \(entry.fileName) — \(entry.reason)")
                                        .font(.system(size: 11))
                                        .foregroundStyle(KernelTheme.secondaryText)
                                }
                            }
                        }
                    }
                }

                if let testError {
                    Section("Error de conexión") {
                        Text(testError)
                            .font(.system(size: 12))
                            .foregroundStyle(KernelTheme.alertRed)
                    }
                }
            }
            .navigationTitle("Conectar Teldrive")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancelar") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Guardar") {
                        guard let url = parsedURL else { return }
                        Task {
                            await catalogService.addTeldriveSource(
                                name: name,
                                baseURL: url,
                                rootPath: rootPath,
                                authType: authType,
                                secret: secret.isEmpty ? nil : secret
                            )
                            dismiss()
                        }
                    }
                    .disabled(parsedURL == nil || isTesting)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func runConnectionTest() async {
        guard let url = parsedURL else { return }
        isTesting = true
        testError = nil
        testResult = nil
        defer { isTesting = false }

        do {
            let result = try await catalogService.testTeldriveConnection(
                baseURL: url,
                rootPath: rootPath,
                authType: authType,
                secret: secret.isEmpty ? nil : secret
            )
            testResult = result
        } catch {
            testError = error.localizedDescription
        }
    }
}

struct AddCatalogSourceSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(CatalogService.self) private var catalogService

    @State private var name: String = ""
    @State private var urlString: String = ""
    @State private var authType: SourceAuthType = .none
    @State private var secret: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Servidor de manifiesto") {
                    TextField("Nombre (ej. Mi PC Windows)", text: $name)
                    TextField("http://192.168.1.X:8080/catalog.json", text: $urlString)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section("Autenticación") {
                    Picker("Tipo", selection: $authType) {
                        ForEach(SourceAuthType.allCases) { type in
                            Text(type.displayName).tag(type)
                        }
                    }

                    if authType != .none {
                        SecureField(authType == .basic ? "usuario:contraseña" : "Token / Credencial", text: $secret)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }
            }
            .navigationTitle("Nueva fuente JSON")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancelar") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Añadir") {
                        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                            return
                        }
                        Task {
                            await catalogService.addRemoteSource(
                                name: name,
                                manifestURL: url,
                                authType: authType,
                                secret: secret.isEmpty ? nil : secret
                            )
                            dismiss()
                        }
                    }
                    .disabled(URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines))?.scheme?.hasPrefix("http") != true)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
