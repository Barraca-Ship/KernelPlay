import SwiftUI

public struct CoreSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppSettingsStore.self) private var settings

    let game: Game

    public init(game: Game) {
        self.game = game
    }

    public var body: some View {
        @Bindable var settings = settings

        NavigationStack {
            List {
                Section("Núcleo asignado (Aislamiento dinámico)") {
                    LabeledContent("Sistema", value: game.consoleSpec.displayName)
                    LabeledContent("Tier", value: game.consoleSpec.tier.label)
                    LabeledContent("Motor", value: game.consoleSpec.targetCoreName)
                    LabeledContent("Framework", value: game.consoleSpec.frameworkName)
                    LabeledContent("Descarga limpia (dlclose)", value: game.consoleSpec.canUnloadCleanly ? "Sí (C++)" : "No (.NET residente)")
                    LabeledContent("Hook E/S", value: game.consoleSpec.ioHookDescription)
                }

                Section("Gráficos y resolución") {
                    Picker("Backend gráfico", selection: $settings.graphicsBackend) {
                        ForEach(GraphicsBackend.allCases) { backend in
                            Text(backend.displayName).tag(backend)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Escala de resolución")
                            Spacer()
                            Text(String(format: "%.1fx", settings.resolutionScale))
                                .foregroundStyle(KernelTheme.secondaryText)
                        }
                        Slider(value: $settings.resolutionScale, in: 1.0...3.0, step: 0.5)
                    }

                    Toggle("Conservar caché de shaders", isOn: $settings.persistShaderCache)
                }

                Section("Motor CloudStreamVFS") {
                    Picker("Tope de caché circular", selection: $settings.circularCacheLimit) {
                        ForEach(VFSCacheLimitOption.allCases) { limit in
                            Text(limit.displayTitle).tag(limit)
                        }
                    }

                    Picker("Tamaño de bloque HTTP Range", selection: $settings.defaultBlockSize) {
                        ForEach(VFSBlockSizeOption.allCases) { block in
                            Text(block.displayTitle).tag(block)
                        }
                    }

                    LabeledContent("Bloque por defecto del núcleo", value: game.consoleSpec.defaultBlockSize.shortLabel)
                    LabeledContent("Búfer máx. RAM", value: "\(game.consoleSpec.maxRamBufferBytes / 1_048_576) MB (anti-Jetsam)")
                    LabeledContent("Read-Ahead secuencial", value: "2 bloques en cola baja")
                }

                Section("Mandos") {
                    Toggle("Ocultar controles táctiles con mando físico", isOn: $settings.touchControlsAutoHide)
                    LabeledContent("Perfiles", value: "DualSense / Xbox / Backbone / Joy-Con")
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color(red: 0.06, green: 0.06, blue: 0.07))
            .navigationTitle("Ajustes del núcleo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Listo") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
