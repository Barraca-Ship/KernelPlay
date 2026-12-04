import SwiftUI

/// "Partida": fast-forward, rewind, run-ahead, autosave, screen effects, vibration, audio, captures.
struct GameplaySettingsPage: View {
    @State private var store = GameplaySettingsStore.shared

    var body: some View {
        List {
            Section {
                Picker("Velocidad del avance rápido", selection: $store.prefs.fastForwardSpeed) {
                    ForEach(GameplaySettingsStore.speedChoices, id: \.self) { speed in
                        Text("×\(GameplaySession.speedLabel(speed))").tag(speed)
                    }
                }
                Toggle("Rebobinar", isOn: $store.prefs.rewindEnabled)
                if store.prefs.rewindEnabled {
                    Picker("Memoria para rebobinar", selection: $store.prefs.rewindBufferMB) {
                        Text("32 MB · corto").tag(32)
                        Text("64 MB · normal").tag(64)
                        Text("128 MB · largo").tag(128)
                    }
                }
                Picker("Menos retraso (run-ahead)", selection: $store.prefs.runAheadFrames) {
                    Text("Desactivado").tag(0)
                    Text("1 fotograma").tag(1)
                    Text("2 fotogramas").tag(2)
                    Text("3 fotogramas").tag(3)
                }
            } header: {
                Text("Velocidad y respuesta")
            } footer: {
                Text("Mantén el botón ◀◀ para rebobinar y pulsa ▶▶ para acelerar. Run-ahead quita retraso de entrada en consolas 2D (SNES, GBA, Mega Drive…) pero gasta más batería. El modo hardcore de logros desactiva rebobinar y estados.")
            }

            Section {
                Toggle("Autoguardado", isOn: $store.prefs.autosaveEnabled)
                if store.prefs.autosaveEnabled {
                    Picker("Cada", selection: $store.prefs.autosaveIntervalMinutes) {
                        Text("2 minutos").tag(2)
                        Text("5 minutos").tag(5)
                        Text("10 minutos").tag(10)
                        Text("Solo al salir").tag(10_000)
                    }
                }
            } header: {
                Text("Estados guardados")
            } footer: {
                Text("Se guarda en la ranura «Autoguardado» al salir del juego y cada cierto tiempo. Tienes además el guardado rápido y 9 ranuras con miniatura en el menú de pausa.")
            }

            Section {
                Picker("Efecto de pantalla", selection: $store.prefs.screenFilter) {
                    ForEach(ScreenFilter.allCases) { filter in
                        Text(filter.title).tag(filter)
                    }
                }
                NavigationLink {
                    PerConsoleFilterPage()
                } label: {
                    Text("Efecto por consola")
                }
            } header: {
                Text("Imagen")
            } footer: {
                Text("CRT y scanlines imitan una tele antigua; LCD imita la pantalla de las portátiles.")
            }

            Section {
                Toggle("Vibración del juego", isOn: $store.prefs.rumbleEnabled)
                if store.prefs.rumbleEnabled {
                    Toggle("Vibrar el iPhone sin mando", isOn: $store.prefs.phoneRumbleFallback)
                }
                Toggle("Vibración al tocar botones", isOn: $store.prefs.touchHaptics)
                Toggle("Juego arriba con mando conectado", isOn: $store.prefs.controllerScreenAtTop)
            } header: {
                Text("Mandos y vibración")
            } footer: {
                Text("La vibración funciona con mandos DualShock 4, DualSense, Xbox y MFi compatibles.")
            }

            Section {
                Toggle("Mezclar con música de otras apps", isOn: $store.prefs.mixAudioWithOthers)
                Toggle("Guardar capturas y vídeos en Fotos", isOn: $store.prefs.saveScreenshotsToPhotos)
            } header: {
                Text("Audio y capturas")
            } footer: {
                Text("Las capturas y vídeos también quedan en Archivos › KernelPlay › Screenshots.")
            }
        }
        .kernelSettingsPage("Partida")
    }
}

private struct PerConsoleFilterPage: View {
    @State private var store = GameplaySettingsStore.shared

    var body: some View {
        List {
            ForEach(ConsoleID.allCases) { console in
                Picker(console.spec.displayName, selection: Binding(
                    get: { store.screenFilter(for: console) },
                    set: { store.setScreenFilter($0, for: console) }
                )) {
                    ForEach(ScreenFilter.allCases) { filter in
                        Text(filter.title).tag(filter)
                    }
                }
            }
            Button("Usar el efecto recomendado en cada consola") {
                for console in ConsoleID.allCases {
                    store.setScreenFilter(ScreenFilter.suggested(for: console), for: console)
                }
            }
        }
        .kernelSettingsPage("Efecto por consola")
    }
}

/// "Mandos": per-console button remapping and controller shortcuts.
struct ControllerSettingsPage: View {
    @State private var mappings = ControllerMappingStore.shared
    @State private var store = GameplaySettingsStore.shared

    var body: some View {
        List {
            Section {
                ForEach(ConsoleID.allCases.filter { $0 != .switch }) { console in
                    NavigationLink {
                        ControllerRemapPage(console: console)
                    } label: {
                        SettingsRow(
                            title: console.spec.displayName,
                            systemImage: console.spec.symbolName,
                            color: Color(hex: console.spec.accentHex),
                            value: mappings.isCustomized(console) ? "Personalizado" : "Estándar"
                        )
                    }
                }
            } header: {
                Text("Botones por consola")
            } footer: {
                Text("Cambia qué botón del mando pulsa cada botón del juego. Funciona con mandos Xbox, PlayStation, Switch y MFi.")
            }

            Section {
                Toggle("Atajos con Select", isOn: $store.prefs.hotkeysEnabled)
                ForEach(ControllerHotkey.allCases) { hotkey in
                    HStack {
                        Text(hotkey.title)
                        Spacer()
                        Text(hotkey.comboLabel)
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .foregroundStyle(KernelTheme.secondaryText)
                    }
                    .opacity(store.prefs.hotkeysEnabled ? 1 : 0.4)
                }
            } header: {
                Text("Atajos del mando")
            } footer: {
                Text("Mantén Select (Vista / Share) y pulsa el otro botón. Mientras mantienes el atajo, el juego no recibe esos botones.")
            }
        }
        .kernelSettingsPage("Mandos")
    }
}

private struct ControllerRemapPage: View {
    let console: ConsoleID
    @State private var mappings = ControllerMappingStore.shared

    var body: some View {
        let current = mappings.map(for: console)
        List {
            Section {
                ForEach(PhysicalButton.allCases) { physical in
                    Picker(physical.title, selection: Binding(
                        get: { current[physical] ?? .none },
                        set: { mappings.set($0, for: physical, console: console) }
                    )) {
                        ForEach(RetroButton.allCases) { retro in
                            Text(retro.title).tag(retro)
                        }
                    }
                }
            } footer: {
                Text("Izquierda: botón del mando. Derecha: botón que recibe el juego. Las crucetas y sticks no cambian.")
            }

            if mappings.isCustomized(console) {
                Button("Restablecer botones", role: .destructive) {
                    mappings.reset(console: console)
                }
            }
        }
        .kernelSettingsPage(console.spec.displayName)
    }
}
