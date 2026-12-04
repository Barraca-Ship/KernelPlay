import SwiftUI

/// "Jugar en red local": host or join a two-player game with another iPhone/iPad on the same Wi-Fi.
struct NetplaySheet: View {
    let netplay: NetplayController
    let onStartPlaying: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                statusSection

                switch netplay.phase {
                case .idle, .failed:
                    Section {
                        Button {
                            netplay.startHosting()
                        } label: {
                            Label("Crear partida (jugador 1)", systemImage: "antenna.radiowaves.left.and.right")
                        }
                        Button {
                            netplay.startBrowsing()
                        } label: {
                            Label("Unirse a una partida (jugador 2)", systemImage: "person.2.fill")
                        }
                    } footer: {
                        Text("Los dos dispositivos deben estar en la misma Wi-Fi y tener abierto el mismo juego. Gratis y sin servidores: todo va por tu red local.")
                    }

                case .hosting:
                    Section {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Esperando a que otro jugador se una…")
                        }
                        Button("Cancelar", role: .cancel) { netplay.stop() }
                    } footer: {
                        Text("En el otro dispositivo abre este mismo juego y elige «Unirse a una partida».")
                    }

                case .browsing:
                    Section {
                        if netplay.hosts.isEmpty {
                            HStack(spacing: 12) {
                                ProgressView()
                                Text("Buscando partidas de este juego…")
                            }
                        }
                        ForEach(netplay.hosts) { host in
                            Button {
                                netplay.join(host)
                            } label: {
                                Label(host.name, systemImage: "iphone")
                            }
                        }
                        Button("Cancelar", role: .cancel) { netplay.stop() }
                    } header: {
                        Text("Partidas en tu red")
                    }

                case .connecting(let text):
                    Section {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text(text)
                        }
                        Button("Cancelar", role: .cancel) { netplay.stop() }
                    }

                case .syncing(let peer):
                    Section {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Sincronizando con \(peer)…")
                        }
                    }

                case .playing:
                    Section {
                        Button("Volver al juego") {
                            onStartPlaying()
                            dismiss()
                        }
                        Button("Salir del juego en red", role: .destructive) {
                            netplay.stop()
                        }
                    } footer: {
                        Text("Durante el juego en red se desactivan rebobinar, avance rápido y cargar estados para que los dos dispositivos vayan iguales.")
                    }
                }
            }
            .navigationTitle("Jugar en red local")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Cerrar") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        // The state sync runs on the emulation thread, so resume the game as soon as the peer joins.
        .onChange(of: netplay.phase) { _, phase in
            if case .syncing = phase {
                onStartPlaying()
                dismiss()
            }
        }
    }

    @ViewBuilder
    private var statusSection: some View {
        switch netplay.phase {
        case .playing(let peer, let isHost):
            Section {
                Label(
                    isHost ? "Conectado con \(peer). Tú eres el jugador 1." : "Conectado con \(peer). Tú eres el jugador 2.",
                    systemImage: "checkmark.circle.fill"
                )
                .foregroundStyle(.green)
            }
        case .failed(let message):
            Section {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        default:
            EmptyView()
        }
    }
}
