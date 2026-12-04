import SwiftUI

/// Per-game cheat list: add codes (Game Genie, Action Replay, GameShark, Pro Action Replay…),
/// turn them on/off and apply them to the running core.
struct CheatsSheet: View {
    @Environment(\.dismiss) private var dismiss
    let game: Game
    /// Re-applies enabled cheats to the running core; returns how many were applied.
    let onApply: () -> Int
    let isLocked: Bool

    @State private var cheats: [CheatCode] = []
    @State private var editing: CheatCode?
    @State private var feedback: String?

    var body: some View {
        NavigationStack {
            List {
                if isLocked {
                    Label("Modo hardcore de RetroAchievements: los trucos están desactivados.", systemImage: "lock.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(KernelTheme.warningAmber)
                }

                Section {
                    if cheats.isEmpty {
                        Text("Aún no hay trucos. Pulsa + para añadir un código.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach($cheats) { $cheat in
                        Toggle(isOn: $cheat.enabled) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(cheat.name.isEmpty ? "Sin nombre" : cheat.name)
                                    .font(.system(size: 15, weight: .semibold))
                                Text(cheat.code)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        .contentShape(Rectangle())
                        .contextMenu {
                            Button("Editar", systemImage: "pencil") { editing = cheat }
                        }
                    }
                    .onDelete { cheats.remove(atOffsets: $0) }
                } footer: {
                    Text(footerText)
                }

                if let feedback {
                    Text(feedback)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(KernelTheme.readyGreen)
                }
            }
            .navigationTitle("Trucos")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        editing = CheatCode(name: "", code: "")
                    } label: {
                        Image(systemName: "plus")
                    }
                    .disabled(isLocked)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Aplicar") {
                        persist()
                        let count = onApply()
                        feedback = count == 0 ? "Trucos desactivados" : "\(count) truco(s) activos"
                    }
                    .disabled(isLocked)
                }
            }
            .onAppear {
                cheats = CheatStore.shared.cheats(console: game.console, gameID: game.id)
            }
            .onDisappear {
                persist()
                _ = onApply()
            }
            .sheet(item: $editing) { cheat in
                CheatEditor(cheat: cheat) { updated in
                    if let index = cheats.firstIndex(where: { $0.id == updated.id }) {
                        cheats[index] = updated
                    } else {
                        cheats.append(updated)
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private var footerText: String {
        switch game.console {
        case .snes, .megadrive, .gba, .nds:
            return "Formatos admitidos: Game Genie, Pro Action Replay / Action Replay y códigos RAM. Varios códigos en un truco: uno por línea."
        case .ps1, .n64:
            return "Formatos admitidos: GameShark / Xploder. Varios códigos en un truco: uno por línea."
        default:
            return "Usa el formato de códigos que admite el núcleo de esta consola. Varios códigos: uno por línea."
        }
    }

    private func persist() {
        CheatStore.shared.save(cheats, console: game.console, gameID: game.id)
    }
}

private struct CheatEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var cheat: CheatCode
    let onSave: (CheatCode) -> Void

    var body: some View {
        NavigationStack {
            Form {
                TextField("Nombre (p. ej. Vidas infinitas)", text: $cheat.name)
                Section("Código") {
                    TextEditor(text: $cheat.code)
                        .font(.system(size: 14, design: .monospaced))
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .frame(minHeight: 120)
                }
            }
            .navigationTitle("Truco")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancelar") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Guardar") {
                        onSave(cheat)
                        dismiss()
                    }
                    .disabled(cheat.normalizedCode.isEmpty)
                }
            }
        }
    }
}
