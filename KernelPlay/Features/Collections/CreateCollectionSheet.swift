import SwiftUI

public struct CreateCollectionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(CollectionStore.self) private var collectionStore

    @State private var name: String = ""
    @State private var selectedSymbol: String = "rectangle.stack.fill"

    private let symbolOptions = [
        "rectangle.stack.fill",
        "heart.fill",
        "flame.fill",
        "sparkles",
        "gamecontroller.fill",
        "star.fill",
        "bolt.fill",
        "bookmark.fill"
    ]

    public init() {}

    public var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Nombre de la colección")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(KernelTheme.secondaryText)

                    TextField("Ej. Clásicos RPG", text: $name)
                        .font(.system(size: 17))
                        .foregroundStyle(Color.white)
                        .padding(14)
                        .kernelGlassSurface(cornerRadius: 14, fillOpacity: 0.25, borderOpacity: 0.12)
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("Icono")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(KernelTheme.secondaryText)

                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4), spacing: 12) {
                        ForEach(symbolOptions, id: \.self) { symbol in
                            Button {
                                selectedSymbol = symbol
                            } label: {
                                Image(systemName: symbol)
                                    .font(.system(size: 20, weight: .semibold))
                                    .foregroundStyle(selectedSymbol == symbol ? Color.black : Color.white)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 50)
                                    .background(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .fill(selectedSymbol == symbol ? Color.white : Color.white.opacity(0.08))
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Spacer()
            }
            .padding(20)
            .background(Color(red: 0.06, green: 0.06, blue: 0.07).ignoresSafeArea())
            .navigationTitle("Nueva colección")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancelar") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Crear") {
                        collectionStore.createCollection(name: name, iconSymbol: selectedSymbol)
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
