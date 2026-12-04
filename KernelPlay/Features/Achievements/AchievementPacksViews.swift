import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

private let packTint = Color(hex: "#7CE38B")

// MARK: - "Packs" section of the Logros tab

/// Achievement packs on this device: bundled, imported, downloaded from the community catalog
/// or made with Creator Mode. They run inside the game with no account.
struct AchievementPacksSection: View {
    @State private var showImporter = false
    @State private var importMessage: String?

    private var store: AchievementPackStore { .shared }

    var body: some View {
        let packs = store.allPacks
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                Label("Logros del juego", systemImage: "trophy.fill")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(KernelTheme.primaryText)
                Text("Se comprueban dentro del juego mientras juegas. Sin cuenta, sin servidor y sin conexión.")
                    .font(.system(size: 13))
                    .foregroundStyle(KernelTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Text("\(store.totalUnlocked) de \(store.totalAchievements) logros · \(packs.count) packs")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(packTint)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .kernelGlassSurface(cornerRadius: 16, fillOpacity: 0.20, borderOpacity: 0.08)

            HStack(spacing: 10) {
                NavigationLink {
                    AchievementCatalogView()
                } label: {
                    actionLabel("Catálogo", systemImage: "square.and.arrow.down.on.square")
                }
                .buttonStyle(.plain)

                Button {
                    showImporter = true
                } label: {
                    actionLabel("Importar", systemImage: "doc.badge.plus")
                }
                .buttonStyle(.plain)
            }

            if let importMessage {
                Text(importMessage)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(KernelTheme.secondaryText)
            }

            if packs.isEmpty {
                Text("Aún no hay packs. Descárgalos del catálogo, importa un archivo .kplogros o crea los tuyos desde el menú de pausa (Logros del juego > Modo creador).")
                    .font(.system(size: 13))
                    .foregroundStyle(KernelTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ForEach(packs) { pack in
                NavigationLink {
                    AchievementPackDetailView(packID: pack.id)
                } label: {
                    packRow(pack)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, KernelTheme.horizontalPadding)
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.json, .data], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            var imported = 0
            var lastError: String?
            for url in urls {
                do {
                    try store.importPack(from: url)
                    imported += 1
                } catch {
                    lastError = error.localizedDescription
                }
            }
            if imported > 0 { LocalAchievementsRuntime.shared.reloadPacks() }
            importMessage = lastError ?? "\(imported) pack(s) importado(s)."
        }
    }

    private func actionLabel(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(KernelTheme.primaryText)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .kernelGlassSurface(cornerRadius: 14, fillOpacity: 0.18, borderOpacity: 0.07)
    }

    private func packRow(_ pack: AchievementPack) -> some View {
        let done = store.unlockedCount(pack)
        let total = pack.achievements.count
        return HStack(spacing: 12) {
            Image(systemName: done == total && total > 0 ? "crown.fill" : "trophy")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(Color(hex: pack.console.spec.accentHex))
                .frame(width: 36)
            VStack(alignment: .leading, spacing: 4) {
                Text(pack.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(KernelTheme.primaryText)
                    .lineLimit(1)
                Text("\(pack.console.spec.shortName) · \(pack.author)\(store.isUserPack(pack) ? "" : " · incluido")")
                    .font(.system(size: 12))
                    .foregroundStyle(KernelTheme.secondaryText)
                    .lineLimit(1)
                ProgressView(value: total == 0 ? 0 : Double(done) / Double(total))
                    .tint(packTint)
            }
            Text("\(done)/\(total)")
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(KernelTheme.secondaryText)
        }
        .padding(10)
        .kernelGlassSurface(cornerRadius: 14, fillOpacity: 0.18, borderOpacity: 0.07)
    }
}

// MARK: - Pack detail

struct AchievementPackDetailView: View {
    let packID: String

    @State private var shareURL: URL?
    @State private var confirmReset = false
    @State private var confirmDelete = false

    private var store: AchievementPackStore { .shared }

    var body: some View {
        if let pack = store.allPacks.first(where: { $0.id == packID }) {
            content(pack)
        } else {
            ContentUnavailableView("Pack eliminado", systemImage: "trophy")
        }
    }

    private func content(_ pack: AchievementPack) -> some View {
        let done = store.unlockedCount(pack)
        return List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(pack.title)
                        .font(.system(size: 20, weight: .bold))
                    Text("\(pack.console.spec.shortName) · \(done)/\(pack.achievements.count) logros · \(store.unlockedPoints(pack))/\(pack.totalPoints) pts")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    ProgressView(value: pack.achievements.isEmpty ? 0 : Double(done) / Double(pack.achievements.count))
                        .tint(packTint)
                }
                .padding(.vertical, 4)
            }

            Section("Logros") {
                ForEach(pack.achievements) { achievement in
                    PackAchievementRow(achievement: achievement, unlockedAt: store.unlockDate(pack: pack, achievement: achievement))
                }
            }

            Section("Créditos") {
                LabeledContent("Autor", value: pack.author)
                LabeledContent("Versión", value: "\(pack.version)")
                if let source = pack.source {
                    Text(source).font(.system(size: 13))
                }
                if let license = pack.license {
                    LabeledContent("Licencia", value: license)
                }
                if let notes = pack.notes {
                    Text(notes).font(.system(size: 12)).foregroundStyle(.secondary)
                }
                if pack.hashes.isEmpty {
                    Text("Se reconoce por el título del juego.").font(.system(size: 12)).foregroundStyle(.secondary)
                } else {
                    Text("Versiones de ROM compatibles: \(pack.hashes.count)").font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }

            Section {
                if let shareURL {
                    ShareLink(item: shareURL) {
                        Label("Compartir pack", systemImage: "square.and.arrow.up")
                    }
                }
                Button("Reiniciar progreso", systemImage: "arrow.counterclockwise", role: .destructive) {
                    confirmReset = true
                }
                if store.isUserPack(pack) {
                    Button("Eliminar pack", systemImage: "trash", role: .destructive) {
                        confirmDelete = true
                    }
                }
            }
        }
        .navigationTitle(pack.title)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: pack.version) {
            shareURL = try? store.exportURL(for: pack)
        }
        .confirmationDialog("¿Reiniciar el progreso de este pack?", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Reiniciar", role: .destructive) {
                store.resetProgress(pack)
                LocalAchievementsRuntime.shared.reloadPacks()
            }
        }
        .confirmationDialog("¿Eliminar este pack?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Eliminar", role: .destructive) {
                store.delete(pack)
                LocalAchievementsRuntime.shared.reloadPacks()
            }
        } message: {
            Text("Se borra el archivo del pack. Los logros conseguidos se conservan si lo vuelves a instalar.")
        }
    }
}

struct PackAchievementRow: View {
    let achievement: PackAchievement
    let unlockedAt: Date?

    var body: some View {
        HStack(spacing: 12) {
            TrophyBadge(
                tier: achievement.trophyTier,
                symbol: achievement.symbol ?? "trophy.fill",
                imageRef: achievement.image,
                locked: unlockedAt == nil,
                size: 40
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(achievement.title)
                    .font(.system(size: 15, weight: .semibold))
                Text(achievement.description)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                if let unlockedAt {
                    Text(unlockedAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(packTint)
                }
            }
            Spacer(minLength: 8)
            Text("\(achievement.points)")
                .font(.system(size: 13, weight: .bold, design: .rounded))
                .foregroundStyle(.secondary)
        }
        .opacity(unlockedAt == nil ? 0.75 : 1)
    }
}

// MARK: - Community catalog

struct AchievementCatalogView: View {
    @State private var installError: String?

    private var catalog: AchievementCatalog { .shared }

    var body: some View {
        List {
            Section {
                Text("Packs creados por la comunidad. Se descargan una vez y funcionan sin conexión. Para publicar el tuyo, comparte el archivo .kplogros con un pull request en GitHub.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }

            if catalog.isLoading, catalog.entries.isEmpty {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
            }

            if let error = catalog.errorMessage {
                Label(error, systemImage: "wifi.exclamationmark")
                    .font(.system(size: 13))
                    .foregroundStyle(KernelTheme.warningAmber)
            }

            ForEach(ConsoleID.allCases) { console in
                let entries = catalog.entries.filter { $0.console == console }
                if !entries.isEmpty {
                    Section(console.spec.shortName) {
                        ForEach(entries) { entry in
                            entryRow(entry)
                        }
                    }
                }
            }
        }
        .navigationTitle("Catálogo de la comunidad")
        .navigationBarTitleDisplayMode(.inline)
        .task { await catalog.refresh() }
        .refreshable { await catalog.refresh() }
        .alert("No se pudo instalar", isPresented: Binding(
            get: { installError != nil },
            set: { if !$0 { installError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(installError ?? "")
        }
    }

    private func entryRow(_ entry: AchievementCatalog.Entry) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.title)
                    .font(.system(size: 15, weight: .semibold))
                Text("\(entry.achievements) logros · \(entry.points) pts · \(entry.author)")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                if let license = entry.license {
                    Text(license)
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 8)
            installControl(entry)
        }
    }

    @ViewBuilder
    private func installControl(_ entry: AchievementCatalog.Entry) -> some View {
        let installed = catalog.installedVersion(of: entry)
        if catalog.downloading.contains(entry.id) {
            ProgressView()
        } else if let installed, installed >= entry.version {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(packTint)
        } else {
            Button(installed == nil ? "Instalar" : "Actualizar") {
                Task {
                    do {
                        try await catalog.install(entry)
                    } catch {
                        installError = error.localizedDescription
                    }
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(packTint)
        }
    }
}

// MARK: - In-game sheet

/// Pause menu > "Logros del juego": progress of the running game and Creator Mode.
struct InGameAchievementsSheet: View {
    let game: Game
    @Environment(\.dismiss) private var dismiss

    private var runtime: LocalAchievementsRuntime { .shared }
    private var store: AchievementPackStore { .shared }

    var body: some View {
        NavigationStack {
            List {
                statusSection

                ForEach(runtime.activePacks) { pack in
                    Section {
                        ForEach(pack.achievements) { achievement in
                            PackAchievementRow(achievement: achievement, unlockedAt: store.unlockDate(pack: pack, achievement: achievement))
                        }
                    } header: {
                        Text("\(pack.title) · \(store.unlockedCount(pack))/\(pack.achievements.count)")
                    }
                }

                Section {
                    NavigationLink {
                        AchievementCreatorView(game: game)
                    } label: {
                        Label("Modo creador", systemImage: "wand.and.stars")
                    }
                    .disabled(!runtime.isMemoryReady)
                    NavigationLink {
                        AchievementCatalogView()
                    } label: {
                        Label("Catálogo de la comunidad", systemImage: "square.and.arrow.down.on.square")
                    }
                } footer: {
                    Text("Modo creador: busca en la memoria el valor que cambia (vidas, monedas, un jefe derrotado) y conviértelo en un logro. Se guarda en tu pack y puedes compartirlo.")
                }
            }
            .navigationTitle("Logros del juego")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Listo") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private var statusSection: some View {
        switch runtime.phase {
        case .inactive:
            Text("Los logros se activan al empezar la partida.")
                .foregroundStyle(.secondary)
        case .starting:
            HStack(spacing: 10) {
                ProgressView()
                Text("Preparando los logros…")
            }
        case .unavailable(let reason):
            Label(reason, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(KernelTheme.warningAmber)
        case .active:
            if runtime.activePacks.isEmpty {
                Text("Todavía no hay logros para este juego. Descárgalos del catálogo o créalos con el modo creador.")
                    .foregroundStyle(.secondary)
            }
            if !runtime.invalidTriggers.isEmpty {
                Label("\(runtime.invalidTriggers.count) logro(s) con condiciones no válidas se han omitido.", systemImage: "exclamationmark.triangle")
                    .font(.system(size: 12))
                    .foregroundStyle(KernelTheme.warningAmber)
            }
        }
    }
}

// MARK: - Creator Mode

struct AchievementCreatorView: View {
    let game: Game

    var body: some View {
        AchievementCreatorForm(creator: AchievementCreator.shared, game: game)
    }
}

private struct AchievementCreatorForm: View {
    @Bindable var creator: AchievementCreator
    let game: Game

    @State private var equalsText = ""
    @State private var manualAddress = ""
    @State private var title = ""
    @State private var details = ""
    @State private var points = 10
    @State private var trophyImage: String?
    @State private var imageItem: PhotosPickerItem?
    @State private var savedMessage: String?
    @State private var saveError: String?

    private static let pointChoices = [1, 2, 3, 5, 10, 25, 50, 100]

    var body: some View {
        let total = CoreMemoryReader.size
        List {
            Section {
                Picker("Tamaño del valor", selection: $creator.size) {
                    ForEach(AchievementCreator.ValueSize.allCases) { size in
                        Text(size.label).tag(size)
                    }
                }
                .pickerStyle(.segmented)

                if total > AchievementCreator.maxSearchBytes {
                    Picker("Zona de memoria", selection: $creator.rangeStart) {
                        ForEach(0..<((total + AchievementCreator.maxSearchBytes - 1) / AchievementCreator.maxSearchBytes), id: \.self) { slice in
                            Text(AchievementCreator.hex(slice * AchievementCreator.maxSearchBytes))
                                .tag(slice * AchievementCreator.maxSearchBytes)
                        }
                    }
                }

                Button {
                    Task { await creator.newSearch() }
                } label: {
                    Label(creator.hasSnapshot ? "Empezar de nuevo" : "Nueva búsqueda", systemImage: "camera.viewfinder")
                }
                .disabled(creator.isWorking || total == 0)
            } header: {
                Text("1 · Buscar")
            } footer: {
                Text("Memoria del juego: \(total) bytes. Toma una foto de la memoria, vuelve al juego, haz que cambie lo que buscas (pierde una vida, coge una moneda) y filtra. Repite hasta que queden pocas direcciones.")
            }

            if creator.hasSnapshot {
                Section {
                    Text("\(creator.candidateCount) direcciones posibles")
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                    HStack(spacing: 8) {
                        filterButton("Cambió", .changed)
                        filterButton("Igual", .unchanged)
                        filterButton("Subió", .increased)
                        filterButton("Bajó", .decreased)
                    }
                    HStack {
                        TextField("Valor exacto", text: $equalsText)
                            .keyboardType(.numberPad)
                        Button("Es igual a") {
                            if let value = UInt32(equalsText) {
                                Task { await creator.apply(.equals(value)) }
                            }
                        }
                        .disabled(UInt32(equalsText) == nil || creator.isWorking)
                    }
                    if creator.isWorking {
                        ProgressView()
                    }
                    if let message = creator.message {
                        Text(message)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("2 · Filtrar")
                }
            }

            if !creator.visible.isEmpty {
                Section("3 · Resultados") {
                    ForEach(creator.visible) { candidate in
                        HStack {
                            Text(AchievementCreator.hex(candidate.address))
                                .font(.system(size: 14, design: .monospaced))
                            Spacer()
                            Text("\(candidate.previous) → \(candidate.current)")
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Button {
                                creator.addCondition(for: candidate)
                            } label: {
                                Image(systemName: "plus.circle.fill")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }

            Section {
                HStack {
                    TextField("Dirección (hex, p. ej. 1F2E)", text: $manualAddress)
                        .font(.system(size: 14, design: .monospaced))
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    Button("Añadir") {
                        if let address = Self.parseHex(manualAddress) {
                            creator.addCondition(address: address, size: creator.size)
                            manualAddress = ""
                        }
                    }
                    .disabled(Self.parseHex(manualAddress) == nil)
                }
            } footer: {
                Text("Si ya conoces la dirección, añádela directamente.")
            }

            if !creator.conditions.isEmpty {
                Section {
                    ForEach($creator.conditions) { $condition in
                        VStack(alignment: .leading, spacing: 8) {
                            Text("\(AchievementCreator.hex(condition.address)) · \(condition.size.label)")
                                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                            HStack {
                                Picker("Comparación", selection: $condition.comparison) {
                                    ForEach(AchievementCreator.Comparison.allCases) { comparison in
                                        Text(comparison.rawValue).tag(comparison)
                                    }
                                }
                                .labelsHidden()
                                .pickerStyle(.menu)
                                TextField("Valor", value: $condition.value, format: IntegerFormatStyle<UInt32>())
                                    .keyboardType(.numberPad)
                                    .font(.system(size: 14, design: .monospaced))
                            }
                            Toggle("Solo en el momento en que cambia", isOn: $condition.onlyOnChange)
                                .font(.system(size: 13))
                        }
                    }
                    .onDelete { creator.conditions.remove(atOffsets: $0) }

                    Text(creator.trigger)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(isTriggerValid ? Color.secondary : KernelTheme.warningAmber)
                        .textSelection(.enabled)
                } header: {
                    Text("4 · Condición")
                } footer: {
                    Text("Se desbloquea cuando se cumplen todas las condiciones a la vez. Usa «solo en el momento en que cambia» para eventos (derrotar a un jefe) en lugar de estados.")
                }

                Section {
                    TextField("Nombre del logro", text: $title)
                    TextField("Descripción", text: $details)
                    Picker("Puntos", selection: $points) {
                        ForEach(Self.pointChoices, id: \.self) { value in
                            Text("\(value)").tag(value)
                        }
                    }
                    HStack(spacing: 14) {
                        TrophyBadge(
                            tier: .forPoints(points),
                            symbol: "trophy.fill",
                            imageRef: trophyImage,
                            size: 64,
                            shimmer: true
                        )
                        VStack(alignment: .leading, spacing: 6) {
                            Text(MilestoneTier.forPoints(points).trophyLabel)
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(MilestoneTier.forPoints(points).glowColor)
                            PhotosPicker(selection: $imageItem, matching: .images) {
                                Label(trophyImage == nil ? "Añadir imagen del trofeo" : "Cambiar imagen", systemImage: "photo.badge.plus")
                                    .font(.system(size: 13, weight: .semibold))
                            }
                            if trophyImage != nil {
                                Button(role: .destructive) { trophyImage = nil; imageItem = nil } label: {
                                    Label("Quitar imagen", systemImage: "trash")
                                        .font(.system(size: 12))
                                }
                            }
                        }
                    }
                    .padding(.vertical, 4)
                    .onChange(of: imageItem) { _, item in
                        guard let item else { return }
                        Task {
                            if let data = try? await item.loadTransferable(type: Data.self),
                               let image = UIImage(data: data) {
                                trophyImage = TrophyImageCache.dataURI(from: image)
                            }
                        }
                    }
                    Button {
                        save()
                    } label: {
                        Label("Guardar logro", systemImage: "trophy.fill")
                    }
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty || !isTriggerValid)
                    if let savedMessage {
                        Text(savedMessage)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(packTint)
                    }
                } header: {
                    Text("5 · Guardar")
                }
            }
        }
        .navigationTitle("Modo creador")
        .navigationBarTitleDisplayMode(.inline)
        .alert("No se pudo guardar", isPresented: Binding(
            get: { saveError != nil },
            set: { if !$0 { saveError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(saveError ?? "")
        }
    }

    private var isTriggerValid: Bool {
        let trigger = creator.trigger
        guard !trigger.isEmpty else { return false }
        return trigger.withCString { kp_local_ach_validate($0) } > 0
    }

    private func filterButton(_ label: String, _ filter: AchievementCreator.Filter) -> some View {
        Button(label) {
            Task { await creator.apply(filter) }
        }
        .buttonStyle(.bordered)
        .font(.system(size: 13, weight: .semibold))
        .frame(maxWidth: .infinity)
        .disabled(creator.isWorking)
    }

    private func save() {
        do {
            let pack = try creator.saveAchievement(
                title: title.trimmingCharacters(in: .whitespaces),
                description: details.trimmingCharacters(in: .whitespaces),
                points: points,
                image: trophyImage,
                trigger: creator.trigger,
                game: game,
                romHash: LocalAchievementsRuntime.shared.romHash
            )
            savedMessage = "Guardado en «\(pack.title)» (\(pack.achievements.count) logros). Compártelo desde la pestaña Logros > Packs."
            title = ""
            details = ""
            trophyImage = nil
            imageItem = nil
        } catch {
            saveError = error.localizedDescription
        }
    }

    private static func parseHex(_ text: String) -> Int? {
        var cleaned = text.trimmingCharacters(in: .whitespaces).lowercased()
        if cleaned.hasPrefix("0x") { cleaned.removeFirst(2) }
        if cleaned.hasPrefix("$") { cleaned.removeFirst() }
        guard !cleaned.isEmpty else { return nil }
        return Int(cleaned, radix: 16)
    }
}
