import SwiftUI
import UIKit

/// Save-state browser of the running game: quick slot, autosave and 9 numbered slots, each
/// with a thumbnail and date. Save overwrites a slot, Load restores it and resumes play.
struct SaveStateSlotsSheet: View {
    @Environment(\.dismiss) private var dismiss
    let session: GameplaySession
    /// Called after a state was loaded (the caller closes the pause menu).
    let onLoaded: () -> Void

    @State private var entries: [SaveStateEntry] = []
    @State private var busySlot: String?
    @State private var pendingOverwrite: SaveSlot?
    @State private var pendingDelete: SaveSlot?

    private let columns = [GridItem(.adaptive(minimum: 150), spacing: 12)]

    var body: some View {
        NavigationStack {
            ScrollView {
                if session.hardcore {
                    Label("Modo hardcore de RetroAchievements: los estados guardados están desactivados.", systemImage: "lock.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(KernelTheme.warningAmber)
                        .padding()
                }
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(entries) { entry in
                        slotCard(entry)
                    }
                }
                .padding(14)

                Text("Los estados se guardan en Archivos › KernelPlay › Saves y se incluyen en las copias de seguridad.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 20)
            }
            .navigationTitle("Partidas guardadas")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Listo") { dismiss() }
                }
            }
            .onAppear(perform: reload)
            .confirmationDialog(
                "¿Sobrescribir \(pendingOverwrite?.title ?? "")?",
                isPresented: Binding(get: { pendingOverwrite != nil }, set: { if !$0 { pendingOverwrite = nil } }),
                titleVisibility: .visible
            ) {
                Button("Sobrescribir", role: .destructive) {
                    if let slot = pendingOverwrite { save(slot) }
                    pendingOverwrite = nil
                }
            }
            .confirmationDialog(
                "¿Borrar \(pendingDelete?.title ?? "")?",
                isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                titleVisibility: .visible
            ) {
                Button("Borrar", role: .destructive) {
                    if let slot = pendingDelete {
                        session.delete(slot)
                        reload()
                    }
                    pendingDelete = nil
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func slotCard(_ entry: SaveStateEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.white.opacity(0.06))
                if entry.exists, let image = UIImage(contentsOfFile: entry.thumbnailURL.path) {
                    Image(uiImage: image)
                        .resizable()
                        .interpolation(.none)
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else {
                    Image(systemName: entry.exists ? "photo" : "plus.square.dashed")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(.white.opacity(0.35))
                }
                if busySlot == entry.id {
                    ProgressView().tint(.white)
                }
            }
            .aspectRatio(4 / 3, contentMode: .fit)
            .id("\(entry.id)-\(entry.date?.timeIntervalSince1970 ?? 0)")

            Label(entry.slot.title, systemImage: entry.slot.systemImage)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)

            Text(entry.date.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "Vacío")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            HStack(spacing: 6) {
                if entry.slot != .auto {
                    Button("Guardar") {
                        if entry.exists { pendingOverwrite = entry.slot } else { save(entry.slot) }
                    }
                    .buttonStyle(.bordered)
                }
                Button("Cargar") { load(entry.slot) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!entry.exists)
            }
            .font(.system(size: 12, weight: .semibold))
            .controlSize(.small)
            .disabled(session.hardcore || busySlot != nil)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.05)))
        .contextMenu {
            if entry.exists {
                Button("Borrar", systemImage: "trash", role: .destructive) { pendingDelete = entry.slot }
            }
        }
    }

    private func reload() {
        entries = session.entries()
    }

    private func save(_ slot: SaveSlot) {
        busySlot = slot.id
        Task {
            await session.save(to: slot)
            busySlot = nil
            reload()
        }
    }

    private func load(_ slot: SaveSlot) {
        busySlot = slot.id
        Task {
            let ok = await session.load(from: slot)
            busySlot = nil
            if ok {
                dismiss()
                onLoaded()
            }
        }
    }
}
