import SwiftUI

public struct SaveStatesSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppSettingsStore.self) private var settings

    let game: Game

    @State private var savedFiles: [URL] = []

    public init(game: Game) {
        self.game = game
    }

    private var savesDirectory: URL {
        StorageLayout.savesDirectory(console: game.console, gameID: game.id)
    }

    public var body: some View {
        @Bindable var settings = settings

        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: "externaldrive.badge.checkmark")
                            .font(.system(size: 22))
                            .foregroundStyle(KernelTheme.readyGreen)

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Almacenamiento persistente protegido")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                            Text("Las partidas viven en Documents/Saves/\(game.console.rawValue)/ fuera de la caché circular de streaming y nunca se borran al salir.")
                                .font(.system(size: 12))
                                .foregroundStyle(KernelTheme.secondaryText)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section("Sincronización en nube") {
                    Toggle("Sincronizar con iCloud Drive", isOn: $settings.iCloudSaveSyncEnabled)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Endpoint WebDAV (opcional)")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(KernelTheme.secondaryText)
                        TextField("https://nube.ejemplo.com/dav/saves", text: $settings.webDAVSaveSyncURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    }
                }

                Section("Ranuras locales (\(savedFiles.count))") {
                    if savedFiles.isEmpty {
                        Text("Aún no hay partidas ni save states guardados para \(game.title).")
                            .font(.system(size: 14))
                            .foregroundStyle(KernelTheme.secondaryText)
                    } else {
                        ForEach(savedFiles, id: \.self) { fileURL in
                            HStack {
                                Image(systemName: "doc.fill")
                                    .foregroundStyle(.white.opacity(0.75))
                                Text(fileURL.lastPathComponent)
                                    .font(.system(size: 14))
                                Spacer()
                            }
                        }
                    }

                    Button {
                        createPlaceholderQuickSave()
                    } label: {
                        Label("Crear directorio de partida listo", systemImage: "folder.badge.plus")
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color(red: 0.06, green: 0.06, blue: 0.07))
            .navigationTitle("Partidas")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Listo") { dismiss() }
                }
            }
            .onAppear(perform: reloadSaveFiles)
        }
        .preferredColorScheme(.dark)
    }

    private func reloadSaveFiles() {
        let items = (try? FileManager.default.contentsOfDirectory(
            at: savesDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        savedFiles = items.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func createPlaceholderQuickSave() {
        try? FileManager.default.createDirectory(at: savesDirectory, withIntermediateDirectories: true)
        reloadSaveFiles()
    }
}
