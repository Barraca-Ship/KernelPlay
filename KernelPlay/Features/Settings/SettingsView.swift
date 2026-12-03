import SwiftUI

public struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppSettingsStore.self) private var settings
    @Environment(CatalogService.self) private var catalogService
    @Environment(JITDetector.self) private var jitDetector
    @Environment(SystemFilesManager.self) private var systemFilesManager

    @State private var showAddSourceSheet = false
    @State private var currentCacheBytes: Int64 = StorageLayout.currentStreamCacheBytes()

    public init() {}

    public var body: some View {
        @Bindable var settings = settings

        List {
            Section("Caché circular LRU (CloudStreamVFS)") {
                Picker("Tope máximo en disco", selection: $settings.circularCacheLimit) {
                    ForEach(VFSCacheLimitOption.allCases) { option in
                        Text(option.displayTitle).tag(option)
                    }
                }

                Picker("Tamaño de bloque por defecto", selection: $settings.defaultBlockSize) {
                    ForEach(VFSBlockSizeOption.allCases) { option in
                        Text(option.displayTitle).tag(option)
                    }
                }

                LabeledContent("ROMs en reposo (Library/Caches)", value: ByteCountFormatter.string(fromByteCount: currentCacheBytes, countStyle: .file))

                Button("Purgar caché residual ahora", role: .destructive) {
                    StorageLayout.purgeAllResidualStreamCaches()
                    currentCacheBytes = StorageLayout.currentStreamCacheBytes()
                }
            }

            Section("Archivos del sistema (Legal)") {
                NavigationLink {
                    SystemFilesView()
                } label: {
                    HStack {
                        Label("Importar Keys, Firmware y BIOS", systemImage: "key.fill")
                        Spacer()
                        Text("\(systemFilesManager.importedRecords.count) cargados")
                            .font(.system(size: 13))
                            .foregroundStyle(KernelTheme.secondaryText)
                    }
                }
            }

            Section("Fuentes de catálogo JSON remoto") {
                if catalogService.sources.isEmpty {
                    Text("Usando catálogo local de muestra (SampleCatalog.json). Añade la URL de tu manifiesto JSON para cargar tu nube sin escaneo masivo.")
                        .font(.system(size: 13))
                        .foregroundStyle(KernelTheme.secondaryText)
                } else {
                    ForEach(catalogService.sources) { source in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Toggle(isOn: Binding(
                                    get: { source.isEnabled },
                                    set: { catalogService.setSourceEnabled(id: source.id, isEnabled: $0) }
                                )) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(source.name)
                                                .font(.system(size: 15, weight: .semibold))
                                            Text(source.authType.rawValue.uppercased())
                                                .font(.system(size: 10, weight: .bold))
                                                .foregroundStyle(KernelTheme.secondaryText)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Capsule().fill(Color.white.opacity(0.08)))
                                        }
                                        Text(source.manifestURL.absoluteString)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(KernelTheme.secondaryText)
                                            .lineLimit(1)
                                        if source.lastGameCount > 0 {
                                            Text("\(source.lastGameCount) títulos cargados")
                                                .font(.system(size: 11))
                                                .foregroundStyle(KernelTheme.readyGreen)
                                        }
                                    }
                                }
                            }
                            if source.lastRejectedFormatCount > 0 {
                                Text("\(source.lastRejectedFormatCount) archivo(s) con formato sólido (.zip/.nsz) rechazado(s).")
                                    .font(.system(size: 11))
                                    .foregroundStyle(KernelTheme.warningAmber)
                            }
                        }
                    }
                    .onDelete { offsets in
                        for index in offsets {
                            catalogService.removeSource(catalogService.sources[index])
                        }
                    }
                }

                if let syncError = catalogService.lastSyncError {
                    Text(syncError)
                        .font(.system(size: 12))
                        .foregroundStyle(KernelTheme.alertRed)
                }

                Button {
                    showAddSourceSheet = true
                } label: {
                    Label("Añadir manifiesto JSON (LAN / Nube)", systemImage: "plus.circle.fill")
                }

                if !catalogService.sources.isEmpty {
                    Button {
                        Task { await catalogService.syncRemoteSources() }
                    } label: {
                        HStack {
                            Label("Recargar catálogos ahora", systemImage: "arrow.triangle.2.circlepath")
                            if catalogService.isSyncing {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                }
            }

            Section("Validación del catálogo actual") {
                LabeledContent("Juegos listos para streaming", value: "\(catalogService.validationSummary.streamableGames) / \(catalogService.validationSummary.totalGames)")
                if !catalogService.validationSummary.rejectedGames.isEmpty {
                    ForEach(catalogService.validationSummary.rejectedGames, id: \.gameID) { rejected in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(rejected.title)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(KernelTheme.warningAmber)
                            Text(rejected.message)
                                .font(.system(size: 12))
                                .foregroundStyle(KernelTheme.secondaryText)
                        }
                    }
                }
            }

            Section("Diagnóstico iOS, JIT y Jetsam") {
                LabeledContent("Estado JIT (csops)") {
                    Text(jitDetector.isJITEnabled ? "Activo (CS_DEBUGGED)" : "Inactivo")
                        .foregroundStyle(jitDetector.isJITEnabled ? KernelTheme.readyGreen : KernelTheme.warningAmber)
                }
                LabeledContent("CS_OPS_STATUS", value: jitDetector.csopsFlagsHex)
                LabeledContent("RAM física dispositivo", value: String(format: "%.1f GB", jitDetector.memoryProfile.physicalMemoryGB))
                LabeledContent("Techo efectivo Jetsam", value: String(format: "~%.1f GB", jitDetector.memoryProfile.effectiveJetsamLimitGB))
                LabeledContent("Perfil Switch", value: jitDetector.memoryProfile.is6GBJetsamProfile ? "Modo 6 GB (búfer 12 MB · 4 MB/bloque)" : "Modo 8 GB")
                Button("Actualizar diagnóstico") {
                    jitDetector.refresh()
                    currentCacheBytes = StorageLayout.currentStreamCacheBytes()
                }
            }

            Section("Persistencia de partidas y shaders") {
                Toggle("Conservar caché de shaders", isOn: $settings.persistShaderCache)
                Toggle("Sincronizar partidas con iCloud", isOn: $settings.iCloudSaveSyncEnabled)
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color(red: 0.05, green: 0.05, blue: 0.06))
        .navigationTitle("Ajustes")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Cerrar") { dismiss() }
            }
        }
        .sheet(isPresented: $showAddSourceSheet) {
            AddCatalogSourceSheet()
        }
        .onAppear {
            jitDetector.refresh()
            currentCacheBytes = StorageLayout.currentStreamCacheBytes()
        }
        .preferredColorScheme(.dark)
    }
}

private struct AddCatalogSourceSheet: View {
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
