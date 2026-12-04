import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// "Copia de seguridad": full backups to Files / iCloud Drive / connected cloud drives,
/// restore, and `.sav` export/import for PKSM, Checkpoint and other emulators.
struct BackupSettingsPage: View {
    @State private var remote = RemoteSourcesStore.shared
    @State private var busy: String?
    @State private var message: String?
    @State private var shareItem: ShareItem?
    @State private var showImporter = false
    @State private var pendingRestore: URL?
    @State private var batterySaves: [BackupService.BatterySave] = []
    @State private var savImportTarget: BackupService.BatterySave?

    var body: some View {
        List {
            Section {
                Button {
                    run("Creando copia…") {
                        let url = try await BackupService.makeBackup()
                        shareItem = ShareItem(url: url)
                    }
                } label: {
                    Label("Crear copia y guardarla", systemImage: "square.and.arrow.up")
                }
                Button {
                    savImportTarget = nil
                    showImporter = true
                } label: {
                    Label("Restaurar una copia", systemImage: "arrow.counterclockwise")
                }
            } header: {
                Text("Copia completa")
            } footer: {
                Text("Incluye partidas, estados guardados, trucos, skins y ajustes de juego y mandos. No incluye juegos ni BIOS. Elige «Guardar en Archivos» para dejarla en iCloud Drive gratis.")
            }

            Section {
                let drives = CloudDriveKind.allCases.filter { remote.connectedDrives.contains($0) }
                if drives.isEmpty {
                    Text("Conecta Google Drive, Dropbox u OneDrive en Añadir juegos para subir copias automáticamente a tu cuenta.")
                        .font(.footnote)
                        .foregroundStyle(KernelTheme.secondaryText)
                }
                ForEach(drives) { kind in
                    Button {
                        run("Subiendo a \(kind.displayName)…") {
                            let url = try await BackupService.makeBackup()
                            defer { try? FileManager.default.removeItem(at: url) }
                            try await BackupService.upload(url, to: kind)
                            message = "Copia subida a \(kind.displayName) (carpeta KernelPlay/Backups)."
                        }
                    } label: {
                        Label("Subir copia a \(kind.displayName)", systemImage: "icloud.and.arrow.up")
                    }
                    Button {
                        run("Descargando de \(kind.displayName)…") {
                            let url = try await BackupService.downloadLatest(from: kind)
                            pendingRestore = url
                        }
                    } label: {
                        Label("Restaurar la última de \(kind.displayName)", systemImage: "icloud.and.arrow.down")
                    }
                }
            } header: {
                Text("En la nube")
            } footer: {
                Text("Usa tu propia cuenta gratuita. Si conectaste la cuenta antes de esta versión, desconéctala y vuelve a conectarla para dar permiso de escritura.")
            }

            Section {
                if batterySaves.isEmpty {
                    Text("Todavía no hay partidas de cartucho.")
                        .foregroundStyle(KernelTheme.secondaryText)
                }
                ForEach(batterySaves) { save in
                    Menu {
                        Button("Exportar .sav", systemImage: "square.and.arrow.up") {
                            do {
                                shareItem = ShareItem(url: try BackupService.exportSav(save))
                            } catch {
                                message = error.localizedDescription
                            }
                        }
                        Button("Importar .sav", systemImage: "square.and.arrow.down") {
                            savImportTarget = save
                            showImporter = true
                        }
                    } label: {
                        HStack {
                            Text(save.game.title).foregroundStyle(KernelTheme.primaryText)
                            Spacer()
                            Text(save.game.console.spec.displayName)
                                .font(.footnote)
                                .foregroundStyle(KernelTheme.secondaryText)
                        }
                    }
                }
            } header: {
                Text("Partidas de cartucho (.sav)")
            } footer: {
                Text("Pasa partidas a PKSM, Checkpoint u otros emuladores y tráelas de vuelta. Al importar, la partida anterior se guarda como save.srm.bak.")
            }
        }
        .kernelSettingsPage("Copia de seguridad")
        .disabled(busy != nil)
        .overlay {
            if let busy {
                VStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text(busy).font(.footnote.weight(.semibold)).foregroundStyle(.white)
                }
                .padding(20)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
        .onAppear { batterySaves = BackupService.batterySaves() }
        .sheet(item: $shareItem) { item in
            ActivityView(items: [item.url])
                .presentationDetents([.medium, .large])
        }
        // One importer for both uses: SwiftUI ignores all but one `.fileImporter` per view.
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.item]) { result in
            let target = savImportTarget
            savImportTarget = nil
            guard case .success(let url) = result else { return }
            guard let target else {
                pendingRestore = url
                return
            }
            do {
                try BackupService.importSav(from: url, console: target.game.console, gameID: target.game.id)
                message = "Partida importada en \(target.game.title)."
            } catch {
                message = error.localizedDescription
            }
            batterySaves = BackupService.batterySaves()
        }
        .confirmationDialog(
            "¿Restaurar esta copia?",
            isPresented: Binding(get: { pendingRestore != nil }, set: { if !$0 { pendingRestore = nil } }),
            titleVisibility: .visible
        ) {
            Button("Restaurar", role: .destructive) {
                guard let url = pendingRestore else { return }
                pendingRestore = nil
                run("Restaurando…") {
                    let summary = try await BackupService.restore(from: url)
                    batterySaves = BackupService.batterySaves()
                    var text = "Restaurados \(summary.files) archivos."
                    if let created = summary.created {
                        text += " Copia del \(created.formatted(date: .abbreviated, time: .shortened))."
                    }
                    message = text
                }
            }
            Button("Cancelar", role: .cancel) { pendingRestore = nil }
        } message: {
            Text("Las partidas y ajustes de la copia sustituyen a los actuales con el mismo nombre. Lo demás no se borra.")
        }
        .alert("Copia de seguridad", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(message ?? "")
        }
    }

    private func run(_ label: String, _ work: @escaping () async throws -> Void) {
        busy = label
        Task {
            do {
                try await work()
            } catch {
                message = error.localizedDescription
            }
            busy = nil
        }
    }
}

private struct ShareItem: Identifiable {
    let url: URL
    var id: String { url.path }
}

/// System share sheet ("Guardar en Archivos", AirDrop, other apps).
struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
