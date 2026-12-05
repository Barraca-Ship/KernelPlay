import Foundation
import Observation

public extension StorageLayout {
    /// User-visible ROM library (Files app and Finder show it under "KernelPlay/ROMs").
    static var romsRoot: URL {
        documentsRoot.appendingPathComponent("ROMs", isDirectory: true)
    }

    static func romsDirectory(console: ConsoleID) -> URL {
        romsRoot.appendingPathComponent(console.rawValue, isDirectory: true)
    }

    /// Staging folder for files whose console is still unknown.
    static var romsStagingDirectory: URL {
        romsRoot.appendingPathComponent("_Pendientes", isDirectory: true)
    }

    /// Hidden work folder for copies and ZIP extractions in progress. Files only reach
    /// `_Pendientes` once complete, so a rescan (or a crash mid-copy) never registers half a file.
    static var romsIncomingDirectory: URL {
        romsStagingDirectory.appendingPathComponent(".incoming", isDirectory: true)
    }
}

/// A ROM stored on the device. `relativePath` is relative to `StorageLayout.romsRoot` because the
/// app container path changes between installs and updates.
public struct LocalRomRecord: Codable, Hashable, Sendable {
    public var relativePath: String
    public var game: Game
    public var addedAt: Date
}

/// A file imported whose console could not be told apart (e.g. an `.iso` that is not a
/// GameCube/Wii/PSP/PS1 image we can sniff).
public struct PendingRom: Identifiable, Hashable, Sendable {
    public var id: String { relativePath }
    public let relativePath: String
    public let fileName: String
    public let fileSizeBytes: Int64
    public let candidates: [ConsoleID]
}

public struct ImportProgress: Equatable, Sendable {
    public var title: String
    public var detail: String
    /// `nil` shows an indeterminate spinner.
    public var fraction: Double?
}

@MainActor
@Observable
public final class LocalLibrary {
    public static let shared = LocalLibrary()

    public private(set) var records: [LocalRomRecord] = []
    public private(set) var pending: [PendingRom] = []
    public private(set) var progress: ImportProgress?
    /// Human summary of the last import ("3 juegos añadidos · 1 ignorado").
    public private(set) var lastReport: String?

    public var games: [Game] { records.map(\.game) }

    public var totalBytes: Int64 {
        records.reduce(0) { $0 + $1.game.fileSizeBytes }
    }

    private let indexURL: URL
    /// Tail of the queue that runs imports and rescans one at a time. Without it a rescan
    /// triggered by returning to the app could pick up a file another import is still copying.
    private var pipelineTail: Task<Void, Never>?
    private var rescanQueued = false

    private init() {
        StorageLayout.ensurePersistentDirectoriesExist()
        indexURL = StorageLayout.appDataDirectory.appendingPathComponent("local_library.json")
        try? FileManager.default.createDirectory(at: StorageLayout.romsRoot, withIntermediateDirectories: true)
        load()
    }

    public func isLocal(_ game: Game) -> Bool {
        game.romUrl.isFileURL
    }

    /// Runs `work` after every import or rescan queued before it. Never call it from inside
    /// another serialized block (it would wait for itself).
    @discardableResult
    private func serialized<T: Sendable>(_ work: @escaping @MainActor () async -> T) async -> T {
        let previous = pipelineTail
        let task = Task { @MainActor () -> T in
            await previous?.value
            return await work()
        }
        pipelineTail = Task { _ = await task.value }
        return await task.value
    }

    // MARK: - Import entry points

    /// Files picker, share sheet ("Abrir con…"), AirDrop and drag & drop all end here.
    public func importFiles(_ urls: [URL]) async {
        guard !urls.isEmpty else { return }
        await serialized { [self] in
            await performImport(urls)
        }
    }

    private func performImport(_ urls: [URL]) async {
        var staged: [URL] = []
        var failures: [String] = []

        for (index, url) in urls.enumerated() {
            progress = ImportProgress(
                title: "Copiando juegos",
                detail: "\(index + 1) de \(urls.count): \(url.lastPathComponent)",
                fraction: Double(index) / Double(max(urls.count, 1))
            )
            do {
                staged += try await Task.detached(priority: .userInitiated) {
                    try Self.stage(url)
                }.value
            } catch {
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        await ingest(staged, extraFailures: failures)
    }

    /// Downloads a file from a URL (direct link, WebDAV, Google Drive, Dropbox, OneDrive) and imports it.
    public func download(
        from url: URL,
        headers: [String: String] = [:],
        suggestedName: String? = nil
    ) async throws {
        var request = URLRequest(url: url)
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        try await download(request, suggestedName: suggestedName)
    }

    public func download(_ original: URLRequest, suggestedName: String? = nil) async throws {
        var request = original
        request.timeoutInterval = 60
        let url = request.url ?? URL(fileURLWithPath: "/juego")
        let displayName = suggestedName ?? url.lastPathComponent
        progress = ImportProgress(title: "Descargando", detail: displayName, fraction: nil)

        let downloader = FileDownloader()
        let result: FileDownloader.Result
        do {
            result = try await downloader.download(request) { [weak self] written, expected in
                Task { @MainActor in
                    guard let self else { return }
                    let fraction = expected > 0 ? Double(written) / Double(expected) : nil
                    let sizes = expected > 0
                        ? "\(Self.format(written)) de \(Self.format(expected))"
                        : Self.format(written)
                    self.progress = ImportProgress(title: "Descargando", detail: "\(displayName) · \(sizes)", fraction: fraction)
                }
            }
        } catch {
            progress = nil
            throw error
        }

        let name = Self.safeFileName(suggestedName ?? result.suggestedFileName ?? url.lastPathComponent)
        let outcome: Result<Void, Error> = await serialized { [self] in
            do {
                let staged = try await Task.detached(priority: .userInitiated) {
                    try Self.stage(result.fileURL, preferredName: name, move: true)
                }.value
                await ingest(staged, extraFailures: [])
                return .success(())
            } catch {
                try? FileManager.default.removeItem(at: result.fileURL)
                progress = nil
                return .failure(error)
            }
        }
        try outcome.get()
    }

    /// A file already written to a temporary location (Wi-Fi transfer upload).
    public func importReceivedFile(at url: URL, name: String) async {
        await serialized { [self] in
            do {
                let staged = try await Task.detached(priority: .userInitiated) {
                    try Self.stage(url, preferredName: Self.safeFileName(name), move: true)
                }.value
                await ingest(staged, extraFailures: [])
            } catch {
                try? FileManager.default.removeItem(at: url)
                lastReport = "\(name): \(error.localizedDescription)"
            }
        }
    }

    /// Picks up files copied with Finder/iTunes File Sharing, the Files app, or "Open in" inbox.
    public func rescan() async {
        // Coming back to the app several times while an import runs needs only one rescan.
        guard !rescanQueued else { return }
        rescanQueued = true
        await serialized { [self] in
            rescanQueued = false
            await performRescan()
        }
    }

    private func performRescan() async {
        let knownPaths = Set(records.map(\.relativePath))
        let pendingPaths = Set(pending.map(\.relativePath))
        let found = await Task.detached(priority: .utility) {
            Self.collectLooseFiles(excluding: knownPaths.union(pendingPaths))
        }.value
        guard !found.isEmpty else {
            pruneMissing()
            return
        }
        await ingest(found, extraFailures: [], fromScan: true)
    }

    public func assign(_ item: PendingRom, to console: ConsoleID) async {
        pending.removeAll { $0.relativePath == item.relativePath }
        let source = StorageLayout.romsRoot.appendingPathComponent(item.relativePath)
        await serialized { [self] in
            do {
                let record = try await Task.detached(priority: .userInitiated) {
                    try Self.register(fileAt: source, console: console)
                }.value
                await add([record])
                lastReport = "\(record.game.title) añadido a \(console.spec.shortName)"
            } catch {
                lastReport = "No se pudo mover \(item.fileName): \(error.localizedDescription)"
            }
        }
    }

    public func discard(_ item: PendingRom) {
        pending.removeAll { $0.relativePath == item.relativePath }
        try? FileManager.default.removeItem(at: StorageLayout.romsRoot.appendingPathComponent(item.relativePath))
    }

    public func remove(_ game: Game) {
        guard let index = records.firstIndex(where: { $0.game.id == game.id }) else { return }
        let record = records.remove(at: index)
        try? FileManager.default.removeItem(at: StorageLayout.romsRoot.appendingPathComponent(record.relativePath))
        persist()
        publish()
    }

    public func reportImportError(_ message: String) {
        lastReport = "No se pudo abrir el archivo: \(message)"
    }

    public func clearReport() {
        lastReport = nil
    }

    // MARK: - Pipeline

    private func ingest(_ staged: [URL], extraFailures: [String], fromScan: Bool = false) async {
        var failures = extraFailures
        var newRecords: [LocalRomRecord] = []
        var newPending: [PendingRom] = []

        for (index, file) in staged.enumerated() {
            progress = ImportProgress(
                title: "Reconociendo consola",
                detail: file.lastPathComponent,
                fraction: Double(index) / Double(max(staged.count, 1))
            )
            let outcome = await Task.detached(priority: .userInitiated) { () -> IngestOutcome in
                Self.classify(file)
            }.value
            switch outcome {
            case .registered(let record):
                newRecords.append(record)
            case .needsConsole(let item):
                newPending.append(item)
            case .rejected(let reason):
                failures.append(reason)
            }
        }

        pending.append(contentsOf: newPending.filter { item in
            !pending.contains { $0.relativePath == item.relativePath }
        })
        if !newRecords.isEmpty {
            progress = ImportProgress(title: "Buscando carátulas", detail: "\(newRecords.count) juego(s)", fraction: nil)
            await add(newRecords)
        }
        progress = nil

        var parts: [String] = []
        if !newRecords.isEmpty { parts.append("\(newRecords.count) juego(s) añadido(s)") }
        if !newPending.isEmpty { parts.append("\(newPending.count) por clasificar") }
        if !failures.isEmpty { parts.append("\(failures.count) ignorado(s)") }
        if !parts.isEmpty || !fromScan {
            var report = parts.isEmpty ? "No se encontró ningún juego" : parts.joined(separator: " · ")
            if let firstFailure = failures.first {
                report += "\n" + firstFailure
            }
            lastReport = report
        }
        pruneMissing()
    }

    private func add(_ newRecords: [LocalRomRecord]) async {
        let resolved = await ArtworkMetadataResolver.shared.resolveMetadata(
            for: newRecords.map(\.game),
            steamGridDBApiKey: SourceCredentialStore.loadSteamGridDBKey()
        )
        let byID = Dictionary(resolved.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for var record in newRecords {
            if let enriched = byID[record.game.id] {
                record.game = enriched
            }
            records.removeAll { $0.game.id == record.game.id }
            records.append(record)
        }
        records.sort { $0.game.title.localizedCaseInsensitiveCompare($1.game.title) == .orderedAscending }
        persist()
        publish()
    }

    private func pruneMissing() {
        let before = records.count
        records.removeAll { !FileManager.default.fileExists(atPath: $0.game.romUrl.path) }
        if records.count != before {
            persist()
            publish()
        }
    }

    private func publish() {
        CatalogService.shared.setLocalGames(games)
    }

    private func load() {
        guard let stored = JSONFileStore.load([LocalRomRecord].self, from: indexURL) else {
            return
        }
        records = stored.compactMap { record in
            let url = StorageLayout.romsRoot.appendingPathComponent(record.relativePath)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            var fixed = record
            fixed.game = record.game.relocated(to: url)
            return fixed
        }
    }

    private func persist() {
        JSONFileStore.save(records, to: indexURL)
    }

    // MARK: - File work (off the main actor)

    private enum IngestOutcome: Sendable {
        case registered(LocalRomRecord)
        case needsConsole(PendingRom)
        case rejected(String)
    }

    /// Copies (or moves) a file into the staging folder. ZIP archives are expanded.
    nonisolated private static func stage(_ source: URL, preferredName: String? = nil, move: Bool = false) throws -> [URL] {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }

        let fm = FileManager.default
        try fm.createDirectory(at: StorageLayout.romsStagingDirectory, withIntermediateDirectories: true)

        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: source.path, isDirectory: &isDirectory), isDirectory.boolValue {
            // A whole folder: stage every file inside it.
            var staged: [URL] = []
            let items = fm.enumerator(at: source, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
            while let item = items?.nextObject() as? URL {
                if (try? item.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                    staged += try stage(item)
                }
            }
            return staged
        }

        let name = safeFileName(preferredName ?? source.lastPathComponent)
        if (name as NSString).pathExtension.lowercased() == "zip" {
            // Extract into a private folder first, then move the finished files into staging.
            let work = StorageLayout.romsIncomingDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: work) }
            let extracted = try ZipArchiveExtractor.extract(source, into: work)
            var placed: [URL] = []
            for file in extracted {
                let destination = uniqueURL(in: StorageLayout.romsStagingDirectory, name: file.lastPathComponent)
                try fm.moveItem(at: file, to: destination)
                placed.append(destination)
            }
            if move { try? fm.removeItem(at: source) }
            return placed
        }

        let destination = uniqueURL(in: StorageLayout.romsStagingDirectory, name: name)
        if move {
            // Same volume (tmp, Inbox, Documents): a rename, so the file appears complete at once.
            try fm.moveItem(at: source, to: destination)
        } else {
            try fm.createDirectory(at: StorageLayout.romsIncomingDirectory, withIntermediateDirectories: true)
            let partial = StorageLayout.romsIncomingDirectory.appendingPathComponent(UUID().uuidString + ".part")
            do {
                try fm.copyItem(at: source, to: partial)
                try fm.moveItem(at: partial, to: destination)
            } catch {
                try? fm.removeItem(at: partial)
                throw error
            }
        }
        return [destination]
    }

    nonisolated private static func classify(_ file: URL) -> IngestOutcome {
        let ext = file.pathExtension.lowercased()
        let name = file.lastPathComponent
        // .zip is extracted before classification; other solid archives can't be streamed.
        if ext != "zip", ROMFormatValidator.forbiddenSolidFormats.contains(ext) {
            try? FileManager.default.removeItem(at: file)
            return .rejected("\(name): descomprime los .\(ext) antes de importarlos (los .zip sí se aceptan)")
        }
        let candidates = RomConsoleDetector.candidates(for: file)
        if candidates.isEmpty {
            // Leave companion files (.cue, .m3u, saves) alone if they sit in the library already.
            if file.path.hasPrefix(StorageLayout.romsStagingDirectory.path) {
                try? FileManager.default.removeItem(at: file)
            }
            return .rejected("\(name): formato .\(ext.isEmpty ? "?" : ext) no compatible")
        }
        if candidates.count == 1 {
            do {
                return .registered(try register(fileAt: file, console: candidates[0]))
            } catch {
                return .rejected("\(name): \(error.localizedDescription)")
            }
        }
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0
        return .needsConsole(PendingRom(
            relativePath: relativePath(of: file),
            fileName: name,
            fileSizeBytes: size,
            candidates: candidates
        ))
    }

    /// Moves the file into `ROMs/<console>/` (if not already there) and builds its library entry.
    nonisolated private static func register(fileAt file: URL, console: ConsoleID) throws -> LocalRomRecord {
        let fm = FileManager.default
        let consoleDirectory = StorageLayout.romsDirectory(console: console)
        try fm.createDirectory(at: consoleDirectory, withIntermediateDirectories: true)

        var finalURL = file.standardizedFileURL
        if finalURL.deletingLastPathComponent().standardizedFileURL != consoleDirectory.standardizedFileURL {
            let destination = uniqueURL(in: consoleDirectory, name: file.lastPathComponent)
            try fm.moveItem(at: file, to: destination)
            finalURL = destination
        }

        let size = (try? finalURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0
        let relative = relativePath(of: finalURL)
        let ext = finalURL.pathExtension.lowercased()
        let game = Game(
            id: "local-\(console.rawValue)-\(stableHash(relative))",
            title: RomTitleNormalizer.normalize(finalURL.lastPathComponent),
            console: console,
            releaseDate: "Desconocida",
            synopsis: "",
            coverUrl: URL(string: "kernel-mock://cover/\(console.rawValue)")!,
            backdropUrl: URL(string: "kernel-mock://backdrop/\(console.rawValue)"),
            romUrl: finalURL,
            format: ext,
            fileSizeBytes: size,
            requiresJIT: console.spec.jitRequirement == .mandatory,
            genres: [],
            developer: nil
        )
        return LocalRomRecord(relativePath: relative, game: game, addedAt: .now)
    }

    /// Files dropped in Documents (Finder/iTunes File Sharing), Documents/Inbox ("Abrir con…")
    /// or anywhere under ROMs/ that are not in the library yet.
    nonisolated private static func collectLooseFiles(excluding known: Set<String>) -> [URL] {
        let fm = FileManager.default
        var found: [URL] = []

        // Leftovers of a copy or extraction cut short (the app was closed mid-import). Rescans
        // run in the import queue, so nothing is writing there now.
        try? fm.removeItem(at: StorageLayout.romsIncomingDirectory)

        // Top-level Documents files and the system "Open in" inbox are moved into staging first.
        let reserved: Set<String> = ["ROMs", "Saves", "SystemFiles", "System", "CatalogCache"]
        let inbox = StorageLayout.documentsRoot.appendingPathComponent("Inbox", isDirectory: true)
        var loose: [URL] = []
        if let top = try? fm.contentsOfDirectory(at: StorageLayout.documentsRoot, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
            // Only games and .zip archives: other files the user keeps in Documents stay untouched.
            loose += top.filter { url in
                !reserved.contains(url.lastPathComponent)
                    && (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
                    && (url.pathExtension.lowercased() == "zip" || !RomConsoleDetector.candidates(for: url).isEmpty)
            }
        }
        if let inboxItems = try? fm.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            loose += inboxItems
        }
        for url in loose {
            if let staged = try? stage(url, move: true) {
                found += staged
            }
        }

        // Files the user copied straight into ROMs/ with the Files app.
        if let items = fm.enumerator(at: StorageLayout.romsRoot, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
            while let url = items.nextObject() as? URL {
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
                let relative = relativePath(of: url)
                if known.contains(relative) || found.contains(url) { continue }
                if url.pathExtension.lowercased() == "zip", let extracted = try? stage(url, move: true) {
                    found += extracted
                    continue
                }
                // Only pick up files that look like games; ignore saves, cue sheets and notes.
                if !RomConsoleDetector.candidates(for: url).isEmpty {
                    found.append(url)
                }
            }
        }
        return found
    }

    nonisolated static func relativePath(of url: URL) -> String {
        let root = StorageLayout.romsRoot.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        if path.hasPrefix(root + "/") {
            return String(path.dropFirst(root.count + 1))
        }
        return url.lastPathComponent
    }

    nonisolated static func uniqueURL(in directory: URL, name: String) -> URL {
        let fm = FileManager.default
        var candidate = directory.appendingPathComponent(name)
        guard fm.fileExists(atPath: candidate.path) else { return candidate }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var counter = 2
        repeat {
            let next = ext.isEmpty ? "\(base) (\(counter))" : "\(base) (\(counter)).\(ext)"
            candidate = directory.appendingPathComponent(next)
            counter += 1
        } while fm.fileExists(atPath: candidate.path)
        return candidate
    }

    nonisolated static func safeFileName(_ raw: String) -> String {
        let decoded = raw.removingPercentEncoding ?? raw
        let cleaned = decoded
            .components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>"))
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "juego" : cleaned
    }

    /// FNV-1a, stable across launches (unlike `hashValue`).
    nonisolated static func stableHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }

    nonisolated static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

extension Game {
    /// Same game pointing at a new ROM location (the app container moves between installs).
    func relocated(to url: URL) -> Game {
        Game(
            id: id,
            title: title,
            console: console,
            releaseDate: releaseDate,
            synopsis: synopsis,
            coverUrl: coverUrl,
            backdropUrl: backdropUrl,
            trailerUrl: trailerUrl,
            romUrl: url,
            format: format,
            fileSizeBytes: fileSizeBytes,
            requiresJIT: requiresJIT,
            genres: genres,
            developer: developer,
            estimatedPlaytimeHours: estimatedPlaytimeHours,
            screenshotUrls: screenshotUrls
        )
    }
}

// MARK: - Console detection

/// Picks the console for a ROM from its extension, the folder it sits in, and the disc header.
public enum RomConsoleDetector {
    private static let folderAliases: [String: ConsoleID] = [
        "switch": .switch, "nsw": .switch,
        "wii": .wii,
        "gamecube": .gamecube, "gc": .gamecube, "ngc": .gamecube,
        "3ds": .threeDS, "n3ds": .threeDS,
        "psp": .psp,
        "nds": .nds, "ds": .nds,
        "ps1": .ps1, "psx": .ps1, "playstation": .ps1,
        "n64": .n64, "nintendo64": .n64,
        "gba": .gba,
        "snes": .snes, "sfc": .snes, "superfamicom": .snes,
        "megadrive": .megadrive, "genesis": .megadrive, "md": .megadrive
    ]

    public static func candidates(for url: URL) -> [ConsoleID] {
        let ext = url.pathExtension.lowercased()
        guard !ext.isEmpty else { return [] }
        let byExtension = ConsoleSpec.ordered.filter { $0.supportedFormats.contains(ext) }.map(\.id)
        guard byExtension.count > 1 else { return byExtension }

        let folder = url.deletingLastPathComponent().lastPathComponent
            .lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "-", with: "")
        if let hinted = folderAliases[folder], byExtension.contains(hinted) {
            return [hinted]
        }
        if let sniffed = sniff(url, ext: ext), byExtension.contains(sniffed) {
            return [sniffed]
        }
        return byExtension
    }

    /// Reads the disc header to tell GameCube, Wii, PSP and PS1 images apart.
    static func sniff(_ url: URL, ext: String) -> ConsoleID? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 0x9400), head.count >= 0x60 else { return nil }
        let bytes = [UInt8](head)

        func u32BE(_ offset: Int) -> UInt32 {
            guard offset + 4 <= bytes.count else { return 0 }
            return bytes[offset..<offset + 4].reduce(0) { ($0 << 8) | UInt32($1) }
        }
        func u32LE(_ offset: Int) -> UInt32 {
            guard offset + 4 <= bytes.count else { return 0 }
            return bytes[offset..<offset + 4].reversed().reduce(0) { ($0 << 8) | UInt32($1) }
        }
        func ascii(_ offset: Int, _ length: Int) -> String {
            guard offset + length <= bytes.count else { return "" }
            return String(decoding: bytes[offset..<offset + length], as: UTF8.self)
        }

        // Raw GameCube/Wii disc header.
        if u32BE(0x1C) == 0xC2339F3D { return .gamecube }
        if u32BE(0x18) == 0x5D1C9EA3 { return .wii }

        switch ext {
        case "gcz":
            // GCZ: magic 0xB10BC001 (LE), then sub type: 0 = GameCube, 1 = Wii.
            guard u32LE(0) == 0xB10BC001 else { return nil }
            return u32LE(4) == 1 ? .wii : .gamecube
        case "rvz", "wia":
            // WIA/RVZ header 2 starts at 0x48 with disc_type (BE): 1 = GameCube, 2 = Wii.
            let magic = ascii(0, 3)
            guard magic == "RVZ" || magic == "WIA" else { return nil }
            switch u32BE(0x48) {
            case 1: return .gamecube
            case 2: return .wii
            default: return nil
            }
        case "chd":
            return sniffCHD(handle: handle, header: bytes)
        default:
            break
        }

        // ISO 9660 system identifier: "PSP GAME" or "PLAYSTATION".
        for pvd in [0x8000, 0x9318] where ascii(pvd + 1, 5) == "CD001" {
            let system = ascii(pvd + 8, 32).uppercased()
            if system.hasPrefix("PSP GAME") { return .psp }
            if system.hasPrefix("PLAYSTATION") { return .ps1 }
        }
        return nil
    }

    /// CHD v5: the first metadata tag says whether it is a CD (PS1) or a DVD (PSP) image.
    private static func sniffCHD(handle: FileHandle, header: [UInt8]) -> ConsoleID? {
        guard header.count >= 0x38,
              String(decoding: header[0..<8], as: UTF8.self) == "MComprHD" else { return nil }
        let metaOffset = header[0x30..<0x38].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard metaOffset > 0,
              (try? handle.seek(toOffset: metaOffset)) != nil,
              let tagData = try? handle.read(upToCount: 4), tagData.count == 4 else { return nil }
        let tag = String(decoding: tagData, as: UTF8.self)
        if ["CHT2", "CHTR", "CHCD", "CHGD", "CHGT"].contains(tag) { return .ps1 }
        if tag == "DVD " { return .psp }
        return nil
    }
}

// MARK: - Download helper

/// Download task with byte progress. Moves the file out of the system temp location before
/// returning, since URLSession deletes it as soon as the delegate callback ends.
final class FileDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    struct Result: Sendable {
        let fileURL: URL
        let suggestedFileName: String?
    }

    private var continuation: CheckedContinuation<Result, Error>?
    private var onProgress: (@Sendable (Int64, Int64) -> Void)?
    private var session: URLSession?
    private let lock = NSLock()

    func download(
        _ request: URLRequest,
        progress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> Result {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            self.continuation = continuation
            self.onProgress = progress
            lock.unlock()
            let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
            self.session = session
            session.downloadTask(with: request).resume()
        }
    }

    private func finish(_ result: Swift.Result<Result, Error>) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(with: result)
        session?.finishTasksAndInvalidate()
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        onProgress?(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            finish(.failure(DownloadError.httpStatus(http.statusCode)))
            return
        }
        let kept = FileManager.default.temporaryDirectory.appendingPathComponent("kp-dl-\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: location, to: kept)
            finish(.success(Result(fileURL: kept, suggestedFileName: downloadTask.response?.suggestedFilename)))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(.failure(error))
        }
    }

    enum DownloadError: LocalizedError {
        case httpStatus(Int)

        var errorDescription: String? {
            switch self {
            case .httpStatus(401), .httpStatus(403): return "Acceso denegado (revisa usuario o permisos)"
            case .httpStatus(404): return "El archivo no existe en el servidor"
            case .httpStatus(let code): return "El servidor respondió \(code)"
            }
        }
    }
}
