import SwiftUI
import UniformTypeIdentifiers

/// One place for every way to get games into the app.
struct AddGamesView: View {
    var showsCloseButton = false

    @Environment(\.dismiss) private var dismiss
    @Environment(CatalogService.self) private var catalogService

    private let library = LocalLibrary.shared
    private let remote = RemoteSourcesStore.shared

    @State private var showFileImporter = false
    /// Folder mode needs its own picker: mixing `.folder` with files turns the iOS picker into
    /// folder-selection mode, where "Abrir" stays disabled for files.
    @State private var importsFolder = false
    @State private var showLinkSheet = false
    @State private var showWebDAVSheet = false
    @State private var showTelegramDirectSheet = false
    @State private var showTeldriveSheet = false
    @State private var showJSONSheet = false
    @State private var cloudError: String?
    @State private var connecting: CloudDriveKind?

    var body: some View {
        List {
            statusSection
            pendingSection

            Section {
                Button {
                    importsFolder = false
                    showFileImporter = true
                } label: {
                    SettingsRow(
                        title: "Desde Archivos",
                        subtitle: "En mi iPhone, iCloud Drive, USB o apps de nube instaladas",
                        systemImage: "doc.fill",
                        color: .blue
                    )
                }
                Button {
                    importsFolder = true
                    showFileImporter = true
                } label: {
                    SettingsRow(
                        title: "Carpeta completa",
                        subtitle: "Importa todos los juegos de una carpeta",
                        systemImage: "folder.fill",
                        color: .cyan
                    )
                }
                NavigationLink {
                    WiFiTransferView()
                } label: {
                    SettingsRow(
                        title: "Desde el ordenador (Wi-Fi)",
                        subtitle: "Arrastra juegos en el navegador del PC o Mac",
                        systemImage: "wifi",
                        color: .teal
                    )
                }
                Button { showLinkSheet = true } label: {
                    SettingsRow(
                        title: "Desde un enlace",
                        subtitle: "Pega un enlace de descarga directa, Drive o Dropbox",
                        systemImage: "link",
                        color: .indigo
                    )
                }
            } header: {
                Text("Copiar al iPhone")
            } footer: {
                Text("Se aceptan ROMs sueltas y .zip (se descomprimen solos). La consola se detecta automáticamente.")
            }

            Section {
                ForEach(CloudDriveKind.allCases) { kind in
                    cloudRow(kind)
                }
                ForEach(remote.webDAVServers) { server in
                    NavigationLink {
                        RemoteBrowserView(browser: remote.browser(for: server), folderID: nil, title: server.name)
                    } label: {
                        SettingsRow(
                            title: server.name,
                            subtitle: server.baseURL.host() ?? server.baseURL.absoluteString,
                            systemImage: "externaldrive.connected.to.line.below.fill",
                            color: .orange
                        )
                    }
                    .swipeActions {
                        Button("Quitar", role: .destructive) { remote.removeWebDAVServer(server) }
                    }
                }
                Button { showWebDAVSheet = true } label: {
                    SettingsRow(
                        title: "Añadir NAS o servidor WebDAV",
                        subtitle: "Synology, QNAP, Nextcloud, ownCloud…",
                        systemImage: "plus",
                        color: .gray
                    )
                }
                if let cloudError {
                    Text(cloudError)
                        .font(.system(size: 12))
                        .foregroundStyle(KernelTheme.alertRed)
                }
            } header: {
                Text("Nubes y servidores")
            } footer: {
                Text("Explora tus carpetas y toca un juego para descargarlo.")
            }

            Section {
                Button { showTelegramDirectSheet = true } label: {
                    SettingsRow(title: "Telegram", subtitle: "Juega directamente desde un canal, sin servidor", systemImage: "paperplane.fill", color: Color(red: 0.16, green: 0.6, blue: 0.9))
                }
                Button { showTeldriveSheet = true } label: {
                    SettingsRow(title: "Teldrive", subtitle: "Tu instancia de Teldrive", systemImage: "server.rack", color: .purple)
                }
                Button { showJSONSheet = true } label: {
                    SettingsRow(title: "Catálogo JSON", subtitle: "Manifiesto en tu red local o HTTPS", systemImage: "doc.text.fill", color: .brown)
                }
                if !catalogService.sources.isEmpty {
                    NavigationLink {
                        CatalogSourcesView()
                    } label: {
                        SettingsRow(
                            title: "Fuentes conectadas",
                            systemImage: "list.bullet",
                            color: .gray,
                            value: "\(catalogService.sources.count)"
                        )
                    }
                }
            } header: {
                Text("Jugar sin descargar (streaming)")
            } footer: {
                Text("El juego se lee por partes mientras juegas; no ocupa espacio completo.")
            }

            Section("Otras formas") {
                SettingsTip(
                    title: "Abrir con… o AirDrop",
                    detail: "Desde Mail, Safari o AirDrop, elige «KernelPlay» en el menú Compartir.",
                    systemImage: "square.and.arrow.up"
                )
                SettingsTip(
                    title: "Cable al ordenador",
                    detail: "En Finder (Mac) o iTunes (Windows) → Archivos → KernelPlay, arrastra los juegos.",
                    systemImage: "cable.connector"
                )
                SettingsTip(
                    title: "Carpeta compartida (SMB)",
                    detail: "App Archivos → ⋯ → Conectarse al servidor, y luego «Desde Archivos».",
                    systemImage: "network"
                )
                SettingsTip(
                    title: "Carpeta de KernelPlay",
                    detail: "Copia juegos a Archivos → En mi iPhone → KernelPlay y aparecerán solos.",
                    systemImage: "tray.and.arrow.down.fill"
                )
            }

            localGamesSection
        }
        .kernelSettingsPage("Añadir juegos")
        .toolbar {
            if showsCloseButton {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Cerrar") { dismiss() }
                }
            }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: importsFolder ? [.folder] : [.item],
            allowsMultipleSelection: !importsFolder
        ) { result in
            switch result {
            case .success(let urls):
                Task { await library.importFiles(urls) }
            case .failure(let error):
                library.reportImportError(error.localizedDescription)
            }
        }
        .sheet(isPresented: $showLinkSheet) { DownloadLinkSheet() }
        .sheet(isPresented: $showWebDAVSheet) { AddWebDAVServerSheet() }
        .sheet(isPresented: $showTelegramDirectSheet) { AddTelegramDirectSheet() }
        .sheet(isPresented: $showTeldriveSheet) { AddTeldriveSourceSheet() }
        .sheet(isPresented: $showJSONSheet) { AddCatalogSourceSheet() }
        .task { await library.rescan() }
    }

    // MARK: Sections

    @ViewBuilder
    private var statusSection: some View {
        if let progress = library.progress {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(progress.title).font(.system(size: 15, weight: .semibold))
                        Spacer()
                        if progress.fraction == nil { ProgressView() }
                    }
                    if let fraction = progress.fraction {
                        ProgressView(value: fraction).tint(KernelTheme.readyGreen)
                    }
                    Text(progress.detail)
                        .font(.system(size: 12))
                        .foregroundStyle(KernelTheme.secondaryText)
                }
                .padding(.vertical, 4)
            }
        } else if let report = library.lastReport {
            Section {
                HStack(alignment: .top) {
                    Image(systemName: "checkmark.seal.fill").foregroundStyle(KernelTheme.readyGreen)
                    Text(report).font(.system(size: 14))
                    Spacer()
                    Button {
                        library.clearReport()
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(KernelTheme.secondaryText)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder
    private var pendingSection: some View {
        if !library.pending.isEmpty {
            Section {
                ForEach(library.pending) { item in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.fileName).font(.system(size: 14, weight: .medium)).lineLimit(1)
                            Text(LocalLibrary.format(item.fileSizeBytes))
                                .font(.system(size: 12))
                                .foregroundStyle(KernelTheme.secondaryText)
                        }
                        Spacer()
                        Menu {
                            let options = item.candidates.isEmpty ? ConsoleID.allCases : item.candidates
                            ForEach(options) { console in
                                Button(console.spec.displayName) {
                                    Task { await library.assign(item, to: console) }
                                }
                            }
                        } label: {
                            Text("Elegir consola")
                                .font(.system(size: 13, weight: .semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Capsule().fill(KernelTheme.warningAmber.opacity(0.2)))
                                .foregroundStyle(KernelTheme.warningAmber)
                        }
                    }
                    .swipeActions {
                        Button("Descartar", role: .destructive) { library.discard(item) }
                    }
                }
            } header: {
                Text("¿De qué consola es?")
            } footer: {
                Text("Estos archivos valen para varias consolas. Elige una y se añadirán a tu biblioteca.")
            }
        }
    }

    @ViewBuilder
    private var localGamesSection: some View {
        if !library.records.isEmpty {
            Section {
                ForEach(library.games) { game in
                    HStack(spacing: 12) {
                        Text(game.console.spec.shortName)
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color(hex: game.console.spec.accentHex)))
                        Text(game.title).lineLimit(1)
                        Spacer()
                        Text(LocalLibrary.format(game.fileSizeBytes))
                            .font(.system(size: 12))
                            .foregroundStyle(KernelTheme.secondaryText)
                    }
                    .swipeActions {
                        Button("Borrar", role: .destructive) { library.remove(game) }
                    }
                }
            } header: {
                Text("En este iPhone · \(LocalLibrary.format(library.totalBytes))")
            } footer: {
                Text("Desliza a la izquierda para borrar un juego y liberar espacio.")
            }
        }
    }

    @ViewBuilder
    private func cloudRow(_ kind: CloudDriveKind) -> some View {
        let color = Self.color(for: kind)
        if remote.connectedDrives.contains(kind) {
            NavigationLink {
                RemoteBrowserView(browser: remote.browser(for: kind), folderID: nil, title: kind.displayName)
            } label: {
                SettingsRow(title: kind.displayName, subtitle: "Conectado · toca para explorar", systemImage: kind.systemImage, color: color)
            }
            .swipeActions {
                Button("Desconectar", role: .destructive) { remote.disconnect(kind) }
            }
        } else {
            Button {
                connect(kind)
            } label: {
                HStack {
                    SettingsRow(
                        title: kind.displayName,
                        subtitle: kind.isConfigured
                            ? "Toca para iniciar sesión"
                            : "No disponible en esta compilación · usa «Desde Archivos» con la app de \(kind.displayName)",
                        systemImage: kind.systemImage,
                        color: kind.isConfigured ? color : .gray
                    )
                    if connecting == kind { ProgressView() }
                }
            }
            .disabled(!kind.isConfigured || connecting != nil)
        }
    }

    private static func color(for kind: CloudDriveKind) -> Color {
        switch kind {
        case .googleDrive: return .green
        case .dropbox: return .blue
        case .oneDrive: return .cyan
        }
    }

    private func connect(_ kind: CloudDriveKind) {
        cloudError = nil
        connecting = kind
        Task {
            defer { connecting = nil }
            do {
                try await remote.connect(kind)
            } catch RemoteSourceError.cancelled {
                // User closed the login sheet.
            } catch {
                cloudError = error.localizedDescription
            }
        }
    }
}

// MARK: - Remote folder browser

struct RemoteBrowserView: View {
    let browser: any RemoteFileBrowser
    let folderID: String?
    let title: String

    private let library = LocalLibrary.shared

    @State private var items: [RemoteFileItem] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var onlyGames = true
    @State private var downloading: Set<String> = []
    @State private var finished: Set<String> = []

    private var visibleItems: [RemoteFileItem] {
        onlyGames ? items.filter { $0.isFolder || $0.looksLikeGame } : items
    }

    var body: some View {
        List {
            if let progress = library.progress {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(progress.title).font(.system(size: 14, weight: .semibold))
                        if let fraction = progress.fraction {
                            ProgressView(value: fraction).tint(KernelTheme.readyGreen)
                        } else {
                            ProgressView()
                        }
                        Text(progress.detail).font(.system(size: 12)).foregroundStyle(KernelTheme.secondaryText)
                    }
                }
            }

            Section {
                Toggle("Mostrar solo juegos", isOn: $onlyGames)
            }

            Section {
                if isLoading {
                    HStack { Spacer(); ProgressView(); Spacer() }
                } else if let errorMessage {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(errorMessage).foregroundStyle(KernelTheme.alertRed)
                        Button("Reintentar") { Task { await load() } }
                    }
                } else if visibleItems.isEmpty {
                    Text(onlyGames ? "No hay juegos en esta carpeta" : "Carpeta vacía")
                        .foregroundStyle(KernelTheme.secondaryText)
                } else {
                    ForEach(visibleItems) { item in
                        if item.isFolder {
                            NavigationLink {
                                RemoteBrowserView(browser: browser, folderID: item.id, title: item.name)
                            } label: {
                                Label(item.name, systemImage: "folder.fill")
                            }
                        } else {
                            fileRow(item)
                        }
                    }
                }
            }
        }
        .kernelSettingsPage(title)
        .refreshable { await load() }
        .task { await load() }
    }

    private func fileRow(_ item: RemoteFileItem) -> some View {
        Button {
            download(item)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: item.looksLikeGame ? "gamecontroller.fill" : "doc")
                    .foregroundStyle(item.looksLikeGame ? KernelTheme.readyGreen : KernelTheme.secondaryText)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name).lineLimit(2).foregroundStyle(KernelTheme.primaryText)
                    if let size = item.size {
                        Text(LocalLibrary.format(size)).font(.system(size: 12)).foregroundStyle(KernelTheme.secondaryText)
                    }
                }
                Spacer()
                if downloading.contains(item.id) {
                    ProgressView()
                } else if finished.contains(item.id) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(KernelTheme.readyGreen)
                } else {
                    Image(systemName: "arrow.down.circle").foregroundStyle(.blue)
                }
            }
        }
        .disabled(downloading.contains(item.id))
    }

    private func load() async {
        isLoading = items.isEmpty
        errorMessage = nil
        do {
            items = try await browser.list(folderID: folderID)
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func download(_ item: RemoteFileItem) {
        downloading.insert(item.id)
        Task {
            defer { downloading.remove(item.id) }
            do {
                let request = try await browser.downloadRequest(for: item)
                try await library.download(request, suggestedName: item.name)
                finished.insert(item.id)
            } catch {
                errorMessage = "\(item.name): \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - Wi-Fi transfer

struct WiFiTransferView: View {
    private let server = WiFiTransferServer.shared
    private let library = LocalLibrary.shared

    var body: some View {
        List {
            Section {
                VStack(spacing: 14) {
                    Image(systemName: server.isRunning ? "wifi" : "wifi.slash")
                        .font(.system(size: 44, weight: .semibold))
                        .foregroundStyle(server.isRunning ? KernelTheme.readyGreen : KernelTheme.secondaryText)
                        .symbolEffect(.pulse, isActive: server.isRunning && server.activeUpload != nil)
                    if let address = server.address {
                        Text("En el ordenador abre:")
                            .font(.system(size: 14))
                            .foregroundStyle(KernelTheme.secondaryText)
                        Text(address)
                            .font(.system(size: 26, weight: .bold, design: .monospaced))
                            .textSelection(.enabled)
                            .minimumScaleFactor(0.6)
                            .lineLimit(1)
                    } else if server.isRunning {
                        Text("Conéctate a una red Wi-Fi")
                            .font(.system(size: 16, weight: .semibold))
                    } else {
                        ProgressView("Iniciando…")
                    }
                    if let upload = server.activeUpload {
                        Label("Recibiendo \(upload)", systemImage: "arrow.down.circle.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(KernelTheme.readyGreen)
                    } else if server.receivedCount > 0 {
                        Text("\(server.receivedCount) archivo(s) recibidos")
                            .font(.system(size: 13))
                            .foregroundStyle(KernelTheme.readyGreen)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
            }

            if let error = server.errorMessage {
                Section {
                    Text(error).foregroundStyle(KernelTheme.alertRed)
                }
            }

            if let progress = library.progress {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(progress.title).font(.system(size: 14, weight: .semibold))
                        ProgressView(value: progress.fraction ?? 0).tint(KernelTheme.readyGreen)
                        Text(progress.detail).font(.system(size: 12)).foregroundStyle(KernelTheme.secondaryText)
                    }
                }
            } else if let report = library.lastReport {
                Section { Text(report).font(.system(size: 14)) }
            }

            Section("Cómo se hace") {
                SettingsTip(title: "1. Misma red Wi-Fi", detail: "El iPhone y el ordenador deben estar en la misma red.", systemImage: "wifi")
                SettingsTip(title: "2. Abre la dirección", detail: "Escríbela entera, con el código del final, en Chrome, Safari o Edge del ordenador. El código cambia cada vez que abres esta pantalla.", systemImage: "globe")
                SettingsTip(title: "3. Arrastra los juegos", detail: "ROMs o .zip. Deja esta pantalla abierta hasta que terminen.", systemImage: "hand.draw.fill")
            }
        }
        .kernelSettingsPage("Transferencia Wi-Fi")
        .onAppear { server.start() }
        .onDisappear { server.stop() }
    }
}

// MARK: - Direct link

struct DownloadLinkSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var errorMessage: String?
    @State private var isDownloading = false

    private let library = LocalLibrary.shared

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://…", text: $link, axis: .vertical)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button {
                        if let pasted = UIPasteboard.general.string { link = pasted }
                    } label: {
                        Label("Pegar", systemImage: "doc.on.clipboard")
                    }
                } footer: {
                    Text("Vale un enlace directo a la ROM o .zip, o un enlace compartido de Google Drive o Dropbox.")
                }

                if let progress = library.progress, isDownloading {
                    Section {
                        ProgressView(value: progress.fraction ?? 0) {
                            Text(progress.title)
                        } currentValueLabel: {
                            Text(progress.detail)
                        }
                    }
                }

                if let errorMessage {
                    Section { Text(errorMessage).foregroundStyle(KernelTheme.alertRed) }
                }
            }
            .navigationTitle("Descargar desde enlace")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cerrar") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Descargar") { start() }
                        .disabled(isDownloading || Self.resolve(link) == nil)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func start() {
        guard let url = Self.resolve(link) else { return }
        errorMessage = nil
        isDownloading = true
        Task {
            defer { isDownloading = false }
            do {
                try await library.download(from: url)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Turns share links into direct-download links.
    static func resolve(_ raw: String) -> URL? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = components.host?.lowercased() else { return nil }

        if host.hasSuffix("drive.google.com") {
            let parts = components.path.split(separator: "/")
            if let index = parts.firstIndex(of: "d"), index + 1 < parts.count {
                return URL(string: "https://drive.usercontent.google.com/download?id=\(parts[index + 1])&export=download&confirm=t")
            }
            if let id = components.queryItems?.first(where: { $0.name == "id" })?.value {
                return URL(string: "https://drive.usercontent.google.com/download?id=\(id)&export=download&confirm=t")
            }
        }
        if host.hasSuffix("dropbox.com") {
            var items = (components.queryItems ?? []).filter { $0.name != "dl" && $0.name != "raw" }
            items.append(URLQueryItem(name: "dl", value: "1"))
            components.queryItems = items
            return components.url
        }
        return components.url
    }
}

// MARK: - WebDAV server

struct AddWebDAVServerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var address = ""
    @State private var username = ""
    @State private var password = ""
    @State private var isTesting = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Nombre (p. ej. Mi NAS)", text: $name)
                    TextField("https://192.168.1.20:5006/juegos", text: $address)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Servidor")
                } footer: {
                    Text("Nextcloud: https://tu-servidor/remote.php/dav/files/USUARIO/")
                }
                Section("Cuenta (opcional)") {
                    TextField("Usuario", text: $username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Contraseña", text: $password)
                }
                if let errorMessage {
                    Section { Text(errorMessage).foregroundStyle(KernelTheme.alertRed) }
                }
            }
            .navigationTitle("Añadir WebDAV")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancelar") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isTesting {
                        ProgressView()
                    } else {
                        Button("Guardar") { save() }
                            .disabled(serverURL == nil)
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private var serverURL: URL? {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "https://" + text }
        if !text.hasSuffix("/") { text += "/" }
        guard let url = URL(string: text), url.host() != nil else { return nil }
        return url
    }

    private func save() {
        guard let url = serverURL else { return }
        let server = WebDAVServer(
            name: name.isEmpty ? (url.host() ?? "WebDAV") : name,
            baseURL: url,
            username: username.trimmingCharacters(in: .whitespaces)
        )
        isTesting = true
        errorMessage = nil
        Task {
            defer { isTesting = false }
            do {
                try await WebDAVBrowser(server: server, password: password).testConnection()
                RemoteSourcesStore.shared.addWebDAVServer(server, password: password)
                dismiss()
            } catch {
                errorMessage = "No se pudo conectar: \(error.localizedDescription)"
            }
        }
    }
}
