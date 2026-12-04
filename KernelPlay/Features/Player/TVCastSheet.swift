import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

/// "Ver en la TV": AirPlay / HDMI (native) or any TV browser (local URL). In both modes the
/// iPhone keeps the touch controls and works as the gamepad.
struct TVCastSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var display = ExternalDisplayManager.shared
        @Bindable var stream = TVStreamState.shared

        NavigationStack {
            List {
                Section {
                    SettingsRow(
                        title: airPlayTitle(display),
                        subtitle: airPlaySubtitle(display),
                        systemImage: "airplayvideo",
                        color: display.isConnected ? .green : .blue
                    )
                    SettingsTip(
                        title: "Cómo conectar",
                        detail: "Abre el Centro de control, toca Duplicar pantalla y elige tu TV (Apple TV, Samsung, LG, Sony… con AirPlay) o conecta un cable HDMI.",
                        systemImage: "1.circle.fill"
                    )
                    Toggle(isOn: $display.dedicatedEnabled) {
                        SettingsRow(
                            title: "Solo el juego en la TV",
                            subtitle: "La TV muestra el juego a pantalla completa y el iPhone es el mando",
                            systemImage: "tv.fill",
                            color: .indigo
                        )
                    }
                    .tint(.indigo)
                } header: {
                    Text("AirPlay o cable (mejor calidad)")
                } footer: {
                    Text("Imagen y sonido van directos a la TV con el menor retraso. Algunos sistemas que dibujan con su propio motor se ven duplicando la pantalla.")
                }

                Section {
                    Toggle(isOn: Binding(
                        get: { stream.isRunning },
                        set: { isOn in
                            Task { @MainActor in
                                if isOn { TVStreamServer.shared.start() } else { TVStreamServer.shared.stop() }
                            }
                        }
                    )) {
                        SettingsRow(
                            title: "Emitir al navegador",
                            subtitle: "Para cualquier TV, PC o consola con navegador en tu Wi-Fi",
                            systemImage: "globe",
                            color: .orange
                        )
                    }
                    .tint(.orange)

                    if stream.isRunning {
                        if let address = stream.address {
                            VStack(spacing: 14) {
                                Text("Escribe esta dirección en el navegador de la TV")
                                    .font(.system(size: 13))
                                    .foregroundStyle(KernelTheme.secondaryText)
                                Text(address.replacingOccurrences(of: "http://", with: ""))
                                    .font(.system(size: 28, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.white)
                                    .minimumScaleFactor(0.5)
                                    .lineLimit(1)
                                    .textSelection(.enabled)
                                if let qr = Self.qrCode(for: address) {
                                    Image(uiImage: qr)
                                        .interpolation(.none)
                                        .resizable()
                                        .frame(width: 150, height: 150)
                                        .padding(10)
                                        .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                }
                                Label(
                                    stream.viewers == 0 ? "Esperando a la TV…" : "\(stream.viewers) pantalla\(stream.viewers == 1 ? "" : "s") conectada\(stream.viewers == 1 ? "" : "s")",
                                    systemImage: stream.viewers == 0 ? "hourglass" : "checkmark.circle.fill"
                                )
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(stream.viewers == 0 ? KernelTheme.secondaryText : KernelTheme.readyGreen)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                        } else {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("Preparando la emisión…")
                                    .foregroundStyle(KernelTheme.secondaryText)
                            }
                        }

                        Picker("Fluidez", selection: $stream.framesPerSecond) {
                            Text("30 fps (ahorra Wi-Fi)").tag(30)
                            Text("60 fps (más fluido)").tag(60)
                        }
                        .pickerStyle(.segmented)
                    }

                    if let error = stream.errorMessage {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(KernelTheme.warningAmber)
                    }
                } header: {
                    Text("Navegador de la TV (cualquier TV)")
                } footer: {
                    Text("La TV y el iPhone deben estar en la misma Wi-Fi (las redes de invitados suelen bloquearlo). En la TV pulsa «Activar sonido»: el sonido pasa a la TV. Hay algo más de retraso que con AirPlay.")
                }
            }
            .kernelSettingsPage("Ver en la TV")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Listo") { dismiss() }
                }
            }
        }
    }

    private func airPlayTitle(_ display: ExternalDisplayManager) -> String {
        if display.isShowingGameOnTV { return "El juego se ve en la TV" }
        return display.isConnected ? "TV conectada" : "Ninguna TV conectada"
    }

    private func airPlaySubtitle(_ display: ExternalDisplayManager) -> String {
        if display.isShowingGameOnTV { return "Usa el iPhone o tus mandos para jugar" }
        return display.isConnected ? "Duplicando la pantalla del iPhone" : "Conecta por AirPlay o con cable"
    }

    private static func qrCode(for text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage,
              let cgImage = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
