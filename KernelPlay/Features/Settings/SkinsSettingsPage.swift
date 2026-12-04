import SwiftUI
import UniformTypeIdentifiers

/// "Skins de mando": import Delta-format `.deltaskin` files and pick one per console.
struct SkinsSettingsPage: View {
    @State private var skins = SkinStore.shared
    @State private var prefs = GameplaySettingsStore.shared
    @State private var showImporter = false
    @State private var message: String?

    var body: some View {
        List {
            Section {
                Button {
                    showImporter = true
                } label: {
                    Label("Importar skin (.deltaskin)", systemImage: "square.and.arrow.down")
                }
            } footer: {
                Text("Compatibles con las skins de Delta (gratis en deltastyles.com y similares). También puedes abrir un .deltaskin desde Archivos o AirDrop.")
            }

            ForEach(ConsoleID.allCases.filter { $0 != .switch && $0 != .wii && $0 != .gamecube }) { console in
                let available = skins.skins(for: console)
                let selected = skins.selectedSkin(for: console)?.id
                Section {
                    Button {
                        skins.select(nil, for: console)
                    } label: {
                        row(title: "Estándar", isSelected: selected == nil)
                    }
                    ForEach(available) { skin in
                        Button {
                            skins.select(skin, for: console)
                        } label: {
                            row(title: skin.name, isSelected: selected == skin.id)
                        }
                        .swipeActions {
                            Button("Borrar", role: .destructive) { skins.delete(skin) }
                        }
                        .contextMenu {
                            Button("Borrar skin", systemImage: "trash", role: .destructive) { skins.delete(skin) }
                        }
                    }
                } header: {
                    Text(console.spec.displayName)
                }
            }
        }
        .kernelSettingsPage("Skins de mando")
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            importSkins(urls)
        }
        .alert("Skins", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(message ?? "")
        }
        .onAppear { skins.reload() }
    }

    private func row(title: String, isSelected: Bool) -> some View {
        HStack {
            Text(title).foregroundStyle(KernelTheme.primaryText)
            Spacer()
            if isSelected {
                Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
            }
        }
        .contentShape(Rectangle())
    }

    private func importSkins(_ urls: [URL]) {
        var imported: [String] = []
        var failures: [String] = []
        for url in urls {
            do {
                let skin = try skins.importSkin(from: url)
                imported.append("\(skin.name) (\(skin.console.spec.displayName))")
            } catch {
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        var lines: [String] = []
        if !imported.isEmpty { lines.append("Importadas: " + imported.joined(separator: ", ")) }
        lines.append(contentsOf: failures)
        message = lines.joined(separator: "\n")
    }
}
