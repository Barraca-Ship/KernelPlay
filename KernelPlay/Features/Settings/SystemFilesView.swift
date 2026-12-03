import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Ajustes > Archivos del sistema:
/// Legal user-supplied importer via `UIDocumentPickerViewController` for Switch `prod.keys`/firmware,
/// 3DS `aes_keys.txt`, and PS1/NDS BIOS. Zero proprietary files exist in the bundle.
public struct SystemFilesView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(SystemFilesManager.self) private var systemFilesManager

    let filterConsole: ConsoleID?

    @State private var activeRequirementForImport: SystemKeyRequirement? = nil
    @State private var feedbackMessage: String? = nil
    @State private var feedbackIsError: Bool = false

    public init(filterConsole: ConsoleID? = nil) {
        self.filterConsole = filterConsole
    }

    private var displayedRequirements: [SystemKeyRequirement] {
        if let filterConsole {
            return SystemKeyRequirement.requirements(for: filterConsole)
        }
        return SystemKeyRequirement.allRequirements
    }

    public var body: some View {
        List {
            Section {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(KernelTheme.readyGreen)

                    Text("KernelPlay no incluye claves, firmware ni BIOS propietarios. Importa tus volcados legales desde Archivos o iCloud Drive; se validan localmente mediante SHA-256 y se guardan en Documents/SystemFiles/.")
                        .font(.system(size: 13))
                        .foregroundStyle(Color.white.opacity(0.82))
                }
                .padding(.vertical, 4)
            }

            if let feedbackMessage {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: feedbackIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(feedbackIsError ? KernelTheme.alertRed : KernelTheme.readyGreen)
                        Text(feedbackMessage)
                            .font(.system(size: 13))
                            .foregroundStyle(.white)
                    }
                }
            }

            ForEach(displayedRequirements) { requirement in
                let imported = systemFilesManager.record(for: requirement.id)
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(requirement.displayName)
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundStyle(.white)
                                    if requirement.isMandatory {
                                        Text("Obligatorio")
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundStyle(.black)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Capsule().fill(Color.white.opacity(0.88)))
                                    }
                                }
                                Text(requirement.consoleID.spec.displayName)
                                    .font(.system(size: 12))
                                    .foregroundStyle(KernelTheme.secondaryText)
                            }

                            Spacer()

                            Image(systemName: imported?.isValid == true ? "checkmark.seal.fill" : "doc.badge.plus")
                                .font(.system(size: 20))
                                .foregroundStyle(imported?.isValid == true ? KernelTheme.readyGreen : KernelTheme.secondaryText)
                        }

                        Text(requirement.helpSummary)
                            .font(.system(size: 13))
                            .foregroundStyle(Color.white.opacity(0.75))

                        if let imported {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(imported.originalFileName) · \(imported.validationDetail)")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(KernelTheme.readyGreen)
                                Text("SHA-256: \(imported.sha256)")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(KernelTheme.secondaryText)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.06)))
                        }

                        HStack(spacing: 10) {
                            Button {
                                activeRequirementForImport = requirement
                            } label: {
                                Label(imported == nil ? "Importar archivo" : "Reemplazar", systemImage: "folder")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 14)
                                    .frame(height: 36)
                                    .background(Capsule().fill(Color.white))
                            }
                            .buttonStyle(.plain)

                            if imported != nil {
                                Button(role: .destructive) {
                                    systemFilesManager.removeSystemFile(requirementID: requirement.id)
                                    feedbackMessage = "Se eliminó \(requirement.displayName)."
                                    feedbackIsError = false
                                } label: {
                                    Text("Eliminar")
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(KernelTheme.alertRed)
                                        .padding(.horizontal, 12)
                                        .frame(height: 36)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color(red: 0.05, green: 0.05, blue: 0.06))
        .navigationTitle("Archivos del sistema")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Listo") { dismiss() }
            }
        }
        .sheet(item: $activeRequirementForImport) { requirement in
            SystemFileDocumentPicker { url in
                do {
                    let record = try systemFilesManager.importSystemFile(from: url, for: requirement)
                    feedbackMessage = "Importado correctamente: \(record.originalFileName) (\(record.validationDetail))."
                    feedbackIsError = false
                } catch {
                    feedbackMessage = error.localizedDescription
                    feedbackIsError = true
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - UIDocumentPickerViewController Bridge

private struct SystemFileDocumentPicker: UIViewControllerRepresentable {
    let onPickedURL: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPickedURL: onPickedURL)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data, .item], asCopy: true)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPickedURL: (URL) -> Void

        init(onPickedURL: @escaping (URL) -> Void) {
            self.onPickedURL = onPickedURL
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else { return }
            onPickedURL(url)
        }
    }
}
