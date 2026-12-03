import SwiftUI

/// Modal sheet guiding the user to enable JIT via StikDebug when `CS_DEBUGGED == false`
/// for Tier 1/2 consoles (Switch, Wii, GameCube). Automatically re-checks on foreground return.
public struct JITActivationSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(JITDetector.self) private var jitDetector

    let game: Game
    let onJITConfirmedLaunch: () -> Void

    public init(game: Game, onJITConfirmedLaunch: @escaping () -> Void) {
        self.game = game
        self.onJITConfirmedLaunch = onJITConfirmedLaunch
    }

    public var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .fill(jitDetector.isJITEnabled ? KernelTheme.readyGreen.opacity(0.18) : KernelTheme.warningAmber.opacity(0.18))
                            .frame(width: 52, height: 52)
                        Image(systemName: jitDetector.isJITEnabled ? "bolt.shield.fill" : "cpu.fill")
                            .font(.system(size: 24, weight: .semibold))
                            .foregroundStyle(jitDetector.isJITEnabled ? KernelTheme.readyGreen : KernelTheme.warningAmber)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text(jitDetector.isJITEnabled ? "JIT Detectado (CS_DEBUGGED)" : "Requiere JIT activo")
                            .font(.system(size: 19, weight: .bold))
                            .foregroundStyle(.white)
                        Text("\(game.consoleSpec.displayName) · Flags \(jitDetector.csopsFlagsHex)")
                            .font(.system(size: 13))
                            .foregroundStyle(KernelTheme.secondaryText)
                    }
                }

                if game.consoleSpec.tier == .tier1 && jitDetector.memoryProfile.is6GBJetsamProfile {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "memorychip")
                            .foregroundStyle(KernelTheme.warningAmber)
                        Text("Perfil iPhone 6 GB RAM (\(String(format: "%.1f", jitDetector.memoryProfile.physicalMemoryGB)) GB físicos, techo Jetsam ~4 GB): KernelPlay aplica Dieta Extrema de RAM, bloques de 4 MB y tope de búfer de 12 MB para Switch.")
                            .font(.system(size: 13))
                            .foregroundStyle(Color.white.opacity(0.84))
                    }
                    .padding(14)
                    .kernelGlassSurface(cornerRadius: 14, fillOpacity: 0.30, borderOpacity: 0.14)
                }

                VStack(alignment: .leading, spacing: 12) {
                    Text("Cómo activarlo en iOS con StikDebug")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)

                    stepRow(number: "1", text: "Abre StikDebug en tu iPhone con el túnel VPN local activo.")
                    stepRow(number: "2", text: "Selecciona el proceso activo «KernelPlay» para adjuntar el depurador y marcar CS_DEBUGGED.")
                    stepRow(number: "3", text: "Vuelve a KernelPlay: la comprobación vía csops() se actualizará automáticamente.")
                }
                .padding(16)
                .kernelGlassSurface(cornerRadius: 16, fillOpacity: 0.25, borderOpacity: 0.10)

                Spacer()

                VStack(spacing: 10) {
                    if jitDetector.isJITEnabled {
                        KernelPrimaryPillButton(title: "Continuar y jugar ahora", systemImage: "play.fill") {
                            dismiss()
                            onJITConfirmedLaunch()
                        }
                        .frame(maxWidth: .infinity)
                    } else {
                        Button {
                            jitDetector.refresh()
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "arrow.clockwise")
                                Text("Re-comprobar estado JIT")
                            }
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Color.black)
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                            .background(Capsule().fill(Color.white))
                        }
                        .buttonStyle(.plain)
                    }

                    Button("Cerrar") {
                        dismiss()
                    }
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(KernelTheme.secondaryText)
                    .padding(.vertical, 6)
                }
            }
            .padding(20)
            .background(Color(red: 0.05, green: 0.05, blue: 0.06).ignoresSafeArea())
            .navigationTitle("Activación JIT")
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    jitDetector.refresh()
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func stepRow(number: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(number)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.black)
                .frame(width: 22, height: 22)
                .background(Circle().fill(Color.white.opacity(0.9)))

            Text(text)
                .font(.system(size: 14))
                .foregroundStyle(Color.white.opacity(0.84))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
