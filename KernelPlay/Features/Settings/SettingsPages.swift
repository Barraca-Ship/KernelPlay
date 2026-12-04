import SwiftUI

// MARK: - Performance

struct PerformanceSettingsPage: View {
    @Environment(AppSettingsStore.self) private var settings

    var body: some View {
        @Bindable var settings = settings

        List {
            Section {
                SettingsChoiceCard(
                    title: "Automático (recomendado)",
                    subtitle: "La app elige la calidad y el motor según tu iPhone y aprende de cada partida.",
                    systemImage: "sparkles",
                    color: .purple,
                    isSelected: settings.autoOptimizeEnabled
                ) { settings.autoOptimizeEnabled = true }
                SettingsChoiceCard(
                    title: "Manual",
                    subtitle: "Tú eliges la calidad. Nada cambia por su cuenta.",
                    systemImage: "slider.horizontal.3",
                    color: .blue,
                    isSelected: !settings.autoOptimizeEnabled
                ) { settings.autoOptimizeEnabled = false }
            } footer: {
                Text("Tu dispositivo: \(GameOptimizer.shared.deviceSummary)")
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 5, leading: 0, bottom: 5, trailing: 0))
            .listRowSeparator(.hidden)

            if settings.autoOptimizeEnabled {
                Section {
                    Toggle(isOn: $settings.liveTuningEnabled) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Ajustar durante la partida")
                            Text("Si el juego va lento o el iPhone se calienta, baja un poco la calidad sin parar el juego.")
                                .font(.system(size: 12))
                                .foregroundStyle(KernelTheme.secondaryText)
                        }
                    }
                    .tint(.purple)
                } footer: {
                    Text("Desactívalo si prefieres que nada cambie mientras juegas. También puedes cambiarlo desde el menú de pausa.")
                }
            } else {
                Section("Calidad de imagen") {
                    VStack(spacing: 10) {
                        HStack {
                            Text("Resolución")
                            Spacer()
                            Text(String(format: "×%.1f", settings.resolutionScale))
                                .font(.system(size: 15, weight: .semibold, design: .rounded))
                                .foregroundStyle(.blue)
                        }
                        Slider(value: $settings.resolutionScale, in: 1.0...3.0, step: 0.5)
                            .tint(.blue)
                        HStack {
                            Label("Más fluido", systemImage: "hare.fill")
                            Spacer()
                            Label("Más nítido", systemImage: "sparkle.magnifyingglass")
                        }
                        .font(.system(size: 12))
                        .foregroundStyle(KernelTheme.secondaryText)
                    }
                    .padding(.vertical, 4)
                }
            }

            Section {
                Picker("Motor", selection: $settings.ps1EngineChoice) {
                    ForEach(PS1EngineChoice.allCases) { choice in
                        Text(choice.displayName).tag(choice)
                    }
                }
                .pickerStyle(.segmented)
            } header: {
                Text("PlayStation")
            } footer: {
                Text("Rendimiento va más rápido en iPhones antiguos. Calidad permite subir la resolución y texturas más suaves.")
            }

            Section {
                Toggle("Recordar sombreadores", isOn: $settings.persistShaderCache)
            } footer: {
                Text("Evita tirones la segunda vez que juegas a un juego de GameCube, Wii o Switch.")
            }
        }
        .kernelSettingsPage("Rendimiento")
        .animation(.default, value: settings.autoOptimizeEnabled)
    }
}

// MARK: - Display and controls

struct DisplayControlsSettingsPage: View {
    @Environment(AppSettingsStore.self) private var settings
    @State private var controllers = ControllerConnectionMonitor()

    private static let playerColors: [Color] = [.blue, .red, .green, .orange]

    var body: some View {
        @Bindable var settings = settings

        List {
            Section {
                Toggle(isOn: $settings.videoFilterNearest) {
                    SettingsRow(title: "Píxeles nítidos", subtitle: "Bordes marcados, como en la consola original", systemImage: "square.grid.3x3.fill", color: .blue)
                }
            } footer: {
                Text("Desactívalo para una imagen más suave.")
            }

            Section {
                Toggle(isOn: $settings.touchControlsAutoHide) {
                    SettingsRow(title: "Ocultar botones con mando", subtitle: "Al conectar un mando se esconden los controles táctiles", systemImage: "gamecontroller.fill", color: .green)
                }
            } footer: {
                Text("Compatible con mandos de PlayStation, Xbox, Switch Pro y MFi por Bluetooth.")
            }

            Section {
                ForEach(0..<ControllerInputManager.maxPlayers, id: \.self) { slot in
                    let name = slot < controllers.playerNames.count ? controllers.playerNames[slot] : nil
                    SettingsRow(
                        title: "Jugador \(slot + 1)",
                        subtitle: name ?? (slot == 0 ? "Controles táctiles" : "Libre: conecta otro mando"),
                        systemImage: name == nil ? "person.crop.circle.badge.plus" : "gamecontroller.fill",
                        color: name == nil ? .gray : Self.playerColors[slot]
                    )
                }
            } header: {
                Text("Multijugador local")
            } footer: {
                Text("Cada mando Bluetooth es un jugador, en el orden en que se conectan. Funciona en juegos de NES, SNES, Mega Drive, N64, PS1 y otras consolas con varios jugadores.")
            }
        }
        .onAppear { controllers.refreshConnectionState() }
        .kernelSettingsPage("Imagen y controles")
    }
}

// MARK: - Saves

struct SavesSettingsPage: View {
    @Environment(AppSettingsStore.self) private var settings

    var body: some View {
        @Bindable var settings = settings

        List {
            Section {
                Toggle(isOn: $settings.iCloudSaveSyncEnabled) {
                    SettingsRow(title: "Copia en iCloud", subtitle: "Tus partidas en todos tus dispositivos", systemImage: "icloud.fill", color: .cyan)
                }
            }

            Section {
                TextField("https://mi-servidor/partidas/", text: $settings.webDAVSaveSyncURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("Copia en tu servidor (opcional)")
            } footer: {
                Text("Dirección WebDAV de tu NAS o Nextcloud. Déjalo vacío si no lo usas.")
            }

            Section("Dónde están") {
                SettingsTip(
                    title: "App Archivos",
                    detail: "En mi iPhone → KernelPlay → Saves. Puedes copiarlas o restaurarlas desde ahí.",
                    systemImage: "folder.fill"
                )
            }
        }
        .kernelSettingsPage("Partidas guardadas")
    }
}

// MARK: - Storage

struct StorageSettingsPage: View {
    @Environment(AppSettingsStore.self) private var settings
    @State private var cacheBytes: Int64 = StorageLayout.currentStreamCacheBytes()

    private let library = LocalLibrary.shared

    var body: some View {
        @Bindable var settings = settings

        List {
            Section {
                SettingsRow(title: "Juegos descargados", subtitle: "\(library.records.count) juego(s)", systemImage: "gamecontroller.fill", color: .green, value: LocalLibrary.format(library.totalBytes))
                SettingsRow(title: "Caché de streaming", subtitle: "Partes de juegos en la nube", systemImage: "arrow.down.circle.fill", color: .blue, value: LocalLibrary.format(cacheBytes))
            }

            Section {
                NavigationLink {
                    AddGamesView()
                } label: {
                    Label("Gestionar juegos descargados", systemImage: "list.bullet")
                }
                Button("Vaciar caché de streaming", role: .destructive) {
                    StorageLayout.purgeAllResidualStreamCaches()
                    cacheBytes = StorageLayout.currentStreamCacheBytes()
                }
            } footer: {
                Text("Vaciar la caché no borra juegos ni partidas; solo se volverán a descargar las partes al jugar.")
            }

            Section {
                Picker("Espacio máximo", selection: $settings.circularCacheLimit) {
                    ForEach(VFSCacheLimitOption.allCases) { option in
                        Text(option.displayTitle).tag(option)
                    }
                }
            } header: {
                Text("Streaming")
            } footer: {
                Text("Cuánto puede ocupar como mucho la caché. Al llenarse se borra lo más antiguo.")
            }
        }
        .kernelSettingsPage("Almacenamiento")
        .onAppear { cacheBytes = StorageLayout.currentStreamCacheBytes() }
    }
}

// MARK: - Artwork

struct ArtworkSettingsPage: View {
    @State private var steamGridKey: String = SourceCredentialStore.loadSteamGridDBKey() ?? ""
    @State private var saved = false

    var body: some View {
        List {
            Section {
                SettingsRow(title: "Portadas automáticas", subtitle: "Activas, sin configurar nada", systemImage: "checkmark.seal.fill", color: .green)
            } footer: {
                Text("Las portadas se buscan solas por el nombre del juego.")
            }

            Section {
                SecureField("Clave de SteamGridDB", text: $steamGridKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button {
                    SourceCredentialStore.saveSteamGridDBKey(steamGridKey)
                    saved = true
                } label: {
                    HStack {
                        Text("Guardar clave")
                        if saved {
                            Spacer()
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(KernelTheme.readyGreen)
                        }
                    }
                }
            } header: {
                Text("Portadas en alta calidad (opcional)")
            } footer: {
                Text("Crea una clave gratis en steamgriddb.com → Preferencias → API.")
            }

            Section {
                Button("Recargar portadas") {
                    ArtworkImageLoader.shared.purgeMemoryCache()
                }
            }
        }
        .kernelSettingsPage("Carátulas")
    }
}

// MARK: - Advanced

struct AdvancedSettingsPage: View {
    @Environment(AppSettingsStore.self) private var settings
    @Environment(CatalogService.self) private var catalogService
    @Environment(JITDetector.self) private var jitDetector

    var body: some View {
        @Bindable var settings = settings

        List {
            Section {
                Picker("Motor gráfico", selection: $settings.graphicsBackend) {
                    ForEach(GraphicsBackend.allCases) { backend in
                        Text(backend.displayName).tag(backend)
                    }
                }
                Picker("Bloque de lectura", selection: $settings.defaultBlockSize) {
                    ForEach(VFSBlockSizeOption.allCases) { option in
                        Text(option.displayTitle).tag(option)
                    }
                }
            } header: {
                Text("Técnico")
            } footer: {
                Text("Cambia esto solo si sabes lo que haces. Los valores por defecto son los recomendados.")
            }

            Section("Diagnóstico") {
                LabeledContent("JIT") {
                    Text(jitDetector.isJITEnabled ? "Activo" : "Inactivo")
                        .foregroundStyle(jitDetector.isJITEnabled ? KernelTheme.readyGreen : KernelTheme.warningAmber)
                }
                LabeledContent("CS_OPS_STATUS", value: jitDetector.csopsFlagsHex)
                LabeledContent("RAM", value: String(format: "%.1f GB", jitDetector.memoryProfile.physicalMemoryGB))
                LabeledContent("Límite de memoria (Jetsam)", value: String(format: "~%.1f GB", jitDetector.memoryProfile.effectiveJetsamLimitGB))
                LabeledContent("Perfil Switch", value: jitDetector.memoryProfile.is6GBJetsamProfile ? "6 GB" : "8 GB")
                Button("Actualizar") { jitDetector.refresh() }
            }

            Section("Catálogo") {
                LabeledContent("Juegos jugables", value: "\(catalogService.validationSummary.streamableGames) / \(catalogService.validationSummary.totalGames)")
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
        .kernelSettingsPage("Avanzado")
        .onAppear { jitDetector.refresh() }
    }
}

// MARK: - Streaming sources

struct CatalogSourcesView: View {
    @Environment(CatalogService.self) private var catalogService

    @State private var showTelegramDirectSheet = false
    @State private var showTeldriveSheet = false
    @State private var showJSONSheet = false

    var body: some View {
        List {
            if catalogService.sources.isEmpty {
                Section {
                    Text("Aún no tienes fuentes. Conecta un canal de Telegram o tu Teldrive para jugar sin descargar los juegos completos.")
                        .font(.system(size: 14))
                        .foregroundStyle(KernelTheme.secondaryText)
                }
            } else {
                Section {
                    ForEach(catalogService.sources) { source in
                        Toggle(isOn: Binding(
                            get: { source.isEnabled },
                            set: { catalogService.setSourceEnabled(id: source.id, isEnabled: $0) }
                        )) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(source.name).font(.system(size: 15, weight: .semibold))
                                if source.lastGameCount > 0 {
                                    Text("\(source.lastGameCount) juegos")
                                        .font(.system(size: 12))
                                        .foregroundStyle(KernelTheme.readyGreen)
                                }
                                if source.lastRejectedFormatCount > 0 {
                                    Text("\(source.lastRejectedFormatCount) archivo(s) comprimidos ignorados (.zip/.rar/.7z/.nsz)")
                                        .font(.system(size: 11))
                                        .foregroundStyle(KernelTheme.warningAmber)
                                }
                            }
                        }
                    }
                    .onDelete { offsets in
                        for index in offsets {
                            catalogService.removeSource(catalogService.sources[index])
                        }
                    }
                } header: {
                    Text("Conectadas")
                } footer: {
                    Text("Desliza a la izquierda para quitar una fuente.")
                }

                Section {
                    Button {
                        Task { await catalogService.syncRemoteSources() }
                    } label: {
                        HStack {
                            Label("Actualizar ahora", systemImage: "arrow.triangle.2.circlepath")
                            if catalogService.isSyncing {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    if let syncError = catalogService.lastSyncError {
                        Text(syncError)
                            .font(.system(size: 12))
                            .foregroundStyle(KernelTheme.alertRed)
                    }
                }
            }

            Section("Añadir") {
                Button { showTelegramDirectSheet = true } label: {
                    SettingsRow(title: "Telegram", subtitle: "Desde un canal, sin servidor", systemImage: "paperplane.fill", color: Color(red: 0.16, green: 0.6, blue: 0.9))
                }
                Button { showTeldriveSheet = true } label: {
                    SettingsRow(title: "Teldrive", subtitle: "Tu instancia de Teldrive", systemImage: "server.rack", color: .purple)
                }
                Button { showJSONSheet = true } label: {
                    SettingsRow(title: "Catálogo JSON", subtitle: "Red local o HTTPS", systemImage: "doc.text.fill", color: .brown)
                }
            }
        }
        .kernelSettingsPage("Fuentes en streaming")
        .sheet(isPresented: $showTelegramDirectSheet) { AddTelegramDirectSheet() }
        .sheet(isPresented: $showTeldriveSheet) { AddTeldriveSourceSheet() }
        .sheet(isPresented: $showJSONSheet) { AddCatalogSourceSheet() }
    }
}

// MARK: - Online play

struct OnlinePlaySettingsPage: View {
    @Environment(AppSettingsStore.self) private var settings

    var body: some View {
        @Bindable var settings = settings

        List {
            Section {
                SettingsTip(
                    title: "Juega con tus amigos por internet",
                    detail: "Funciona en juegos que ya tenían modo online o inalámbrico en la consola original. Todos los jugadores deben elegir el mismo servidor.",
                    systemImage: "person.2.wave.2.fill"
                )
            }

            Section {
                Toggle(isOn: $settings.pspOnlineEnabled) {
                    SettingsRow(
                        title: "PSP: modo ad hoc online",
                        subtitle: "Monster Hunter, Tekken, GTA y otros juegos con multijugador ad hoc",
                        systemImage: "wifi",
                        color: .indigo
                    )
                }
                .tint(.indigo)
                if settings.pspOnlineEnabled {
                    ForEach(AppSettingsStore.pspAdhocServers, id: \.value) { server in
                        SettingsChoiceCard(
                            title: server.label,
                            subtitle: server.value == "socom.cc" ? "El más usado por la comunidad." : "Servidor alternativo.",
                            systemImage: "server.rack",
                            color: .indigo,
                            isSelected: settings.pspAdhocServer == server.value
                        ) { settings.pspAdhocServer = server.value }
                        .listRowBackground(Color.clear)
                    }
                }
            } header: {
                Text("PSP")
            } footer: {
                Text("Dentro del juego, entra en su modo ad hoc o multijugador como en la PSP real.")
            }

            Section {
                ForEach(AppSettingsStore.dsOnlineServers, id: \.value) { server in
                    SettingsChoiceCard(
                        title: server.label,
                        subtitle: Self.dsDetail(server.value),
                        systemImage: server.value == "disabled" ? "wifi.slash" : "globe",
                        color: .red,
                        isSelected: settings.dsOnlineServer == server.value
                    ) { settings.dsOnlineServer = server.value }
                    .listRowBackground(Color.clear)
                }
            } header: {
                Text("Nintendo DS (Wi-Fi Connection)")
            } footer: {
                Text("Mario Kart DS, Pokémon y otros juegos con Nintendo Wi-Fi Connection. El cambio se aplica al reiniciar el juego.")
            }
        }
        .kernelSettingsPage("Juego online")
    }

    private static func dsDetail(_ value: String) -> String {
        switch value {
        case "178.62.43.212": return "Sustituto del servicio oficial, con más juegos compatibles."
        case "95.217.77.181": return "Muy popular para Mario Kart DS."
        case "172.104.88.237": return "Servidor alternativo de la comunidad."
        default: return "Los juegos de DS no se conectan a internet."
        }
    }
}
