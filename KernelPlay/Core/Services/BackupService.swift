import Foundation

/// Backups of everything the player creates (saves, states, cheats, skins, gameplay and
/// controller settings) as a plain `.zip`. ROMs, BIOS and keys are never included.
/// Free destinations: the Files app (iCloud Drive, On My iPhone, USB) or a cloud drive the
/// user already connected (Google Drive, Dropbox, OneDrive) through their free APIs.
enum BackupService {
    static let manifestName = "kernelplay-backup.json"
    static let filePrefix = "KernelPlay-Backup-"
    static let remoteFolder = "KernelPlay/Backups"

    struct Manifest: Codable {
        var version = 1
        var created: Date
        var fileCount: Int
    }

    struct RestoreSummary {
        let files: Int
        let created: Date?
    }

    enum BackupError: LocalizedError {
        case notBackup
        case noBackupFound(String)
        case tooLargeForCloud(String, Int)

        var errorDescription: String? {
            switch self {
            case .notBackup:
                return "Este archivo no es una copia de KernelPlay."
            case .noBackupFound(let place):
                return "No hay copias de KernelPlay en \(place)."
            case let .tooLargeForCloud(place, limit):
                return "La copia es demasiado grande para subirla a \(place) (máximo \(limit) MB). Guárdala en Archivos."
            }
        }
    }

    // MARK: - Paths

    private static var savesRoot: URL {
        StorageLayout.documentsRoot.appendingPathComponent("Saves", isDirectory: true)
    }

    @MainActor
    private static var settingsFiles: [(String, URL)] {
        [
            ("Settings/gameplay_settings.json", GameplaySettingsStore.shared.storageURL),
            ("Settings/controller_mappings.json", ControllerMappingStore.shared.storageURL)
        ]
    }

    // MARK: - Create

    /// Writes a backup zip to the temporary folder and returns its URL.
    @MainActor
    static func makeBackup() async throws -> URL {
        let settings = settingsFiles
        let skins = SkinStore.rootDirectory
        let saves = savesRoot
        return try await Task.detached(priority: .userInitiated) {
            try writeBackup(saves: saves, skins: skins, settings: settings)
        }.value
    }

    static func backupFileName(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        return "\(filePrefix)\(formatter.string(from: date)).zip"
    }

    private static func writeBackup(saves: URL, skins: URL, settings: [(String, URL)]) throws -> URL {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(backupFileName())
        let writer = try ZipArchiveWriter(url: output)
        var count = 0
        do {
            for (name, url) in files(in: saves, prefix: "Saves") + files(in: skins, prefix: "Skins") {
                try writer.add(file: url, as: name)
                count += 1
            }
            for (name, url) in settings where FileManager.default.fileExists(atPath: url.path) {
                try writer.add(file: url, as: name)
                count += 1
            }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let manifest = try encoder.encode(Manifest(created: Date(), fileCount: count))
            try writer.add(data: manifest, as: manifestName)
            try writer.finish()
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }
        return output
    }

    /// Regular files under `root`, as (zip path, file URL). Temporary and hidden files are skipped.
    private static func files(in root: URL, prefix: String) -> [(String, URL)] {
        let base = root.resolvingSymlinksInPath().path
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var result: [(String, URL)] = []
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  url.pathExtension.lowercased() != "tmp" else { continue }
            let path = url.resolvingSymlinksInPath().path
            guard path.hasPrefix(base) else { continue }
            let relative = path.dropFirst(base.count).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !relative.isEmpty else { continue }
            result.append(("\(prefix)/\(relative)", url))
        }
        return result
    }

    // MARK: - Restore

    /// Merges a backup into the app: files in the backup replace the local copies, others stay.
    @MainActor
    static func restore(from archive: URL) async throws -> RestoreSummary {
        let accessing = archive.startAccessingSecurityScopedResource()
        defer { if accessing { archive.stopAccessingSecurityScopedResource() } }

        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("kp-restore-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        try await Task.detached(priority: .userInitiated) {
            _ = try ZipArchiveExtractor.extractPreservingPaths(archive, into: staging)
        }.value

        let manifestURL = staging.appendingPathComponent(manifestName)
        guard let manifestData = try? Data(contentsOf: manifestURL) else { throw BackupError.notBackup }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try? decoder.decode(Manifest.self, from: manifestData)

        var restored = 0
        restored += try merge(staging.appendingPathComponent("Saves"), into: savesRoot)
        restored += try merge(staging.appendingPathComponent("Skins"), into: SkinStore.rootDirectory)

        let prefsURL = staging.appendingPathComponent("Settings/gameplay_settings.json")
        if let data = try? Data(contentsOf: prefsURL),
           let prefs = try? JSONDecoder().decode(GameplayPrefs.self, from: data) {
            GameplaySettingsStore.shared.replace(with: prefs)
            restored += 1
        }
        let mappingsURL = staging.appendingPathComponent("Settings/controller_mappings.json")
        if fm.fileExists(atPath: mappingsURL.path) {
            let target = ControllerMappingStore.shared.storageURL
            try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: target)
            try fm.copyItem(at: mappingsURL, to: target)
            ControllerMappingStore.shared.reload()
            restored += 1
        }

        CheatStore.shared.reload()
        SkinStore.shared.reload()
        return RestoreSummary(files: restored, created: manifest?.created)
    }

    private static func merge(_ source: URL, into destination: URL) throws -> Int {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else { return 0 }
        var count = 0
        for (relative, url) in files(in: source, prefix: "") {
            let path = relative.hasPrefix("/") ? String(relative.dropFirst()) : relative
            let target = path.split(separator: "/").reduce(destination) { $0.appendingPathComponent(String($1)) }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: target.path) {
                try fm.removeItem(at: target)
            }
            try fm.copyItem(at: url, to: target)
            count += 1
        }
        return count
    }

    // MARK: - Cloud drives (free APIs, user's own account)

    static func upload(_ file: URL, to kind: CloudDriveKind) async throws {
        let token = try await CloudTokenClient.accessToken(for: kind)
        let name = file.lastPathComponent
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0

        switch kind {
        case .googleDrive:
            var start = URLRequest(url: URL(string: "https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable")!)
            start.httpMethod = "POST"
            start.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            start.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            start.setValue("application/zip", forHTTPHeaderField: "X-Upload-Content-Type")
            start.httpBody = try JSONSerialization.data(withJSONObject: ["name": name, "mimeType": "application/zip"])
            let (_, response) = try await URLSession.shared.data(for: start)
            try check(response)
            guard let location = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location"),
                  let uploadURL = URL(string: location) else { throw RemoteSourceError.badResponse(0) }
            var put = URLRequest(url: uploadURL)
            put.httpMethod = "PUT"
            put.setValue("application/zip", forHTTPHeaderField: "Content-Type")
            let (_, putResponse) = try await URLSession.shared.upload(for: put, fromFile: file)
            try check(putResponse)

        case .dropbox:
            guard size < 150 * 1024 * 1024 else { throw BackupError.tooLargeForCloud(kind.displayName, 150) }
            var request = URLRequest(url: URL(string: "https://content.dropboxapi.com/2/files/upload")!)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            let arg: [String: Any] = ["path": "/\(remoteFolder)/\(name)", "mode": "overwrite", "mute": true]
            request.setValue(try dropboxArg(arg), forHTTPHeaderField: "Dropbox-API-Arg")
            let (_, response) = try await URLSession.shared.upload(for: request, fromFile: file)
            try check(response)

        case .oneDrive:
            guard size < 250 * 1024 * 1024 else { throw BackupError.tooLargeForCloud(kind.displayName, 250) }
            let path = "\(remoteFolder)/\(name)".addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
            var request = URLRequest(url: URL(string: "https://graph.microsoft.com/v1.0/me/drive/root:/\(path):/content")!)
            request.httpMethod = "PUT"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/zip", forHTTPHeaderField: "Content-Type")
            let (_, response) = try await URLSession.shared.upload(for: request, fromFile: file)
            try check(response)
        }
    }

    /// Downloads the newest KernelPlay backup from a connected drive into the temporary folder.
    static func downloadLatest(from kind: CloudDriveKind) async throws -> URL {
        let token = try await CloudTokenClient.accessToken(for: kind)
        var download: URLRequest
        let name: String

        switch kind {
        case .googleDrive:
            var components = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
            components.queryItems = [
                URLQueryItem(name: "q", value: "name contains '\(filePrefix)' and trashed = false"),
                URLQueryItem(name: "orderBy", value: "createdTime desc"),
                URLQueryItem(name: "pageSize", value: "1"),
                URLQueryItem(name: "fields", value: "files(id,name)")
            ]
            var list = URLRequest(url: components.url!)
            list.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: list)
            try check(response)
            struct Files: Decodable { struct File: Decodable { let id: String; let name: String }; let files: [File] }
            guard let file = try JSONDecoder().decode(Files.self, from: data).files.first else {
                throw BackupError.noBackupFound(kind.displayName)
            }
            name = file.name
            download = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files/\(file.id)?alt=media")!)
            download.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        case .dropbox:
            var list = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/files/list_folder")!)
            list.httpMethod = "POST"
            list.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            list.setValue("application/json", forHTTPHeaderField: "Content-Type")
            list.httpBody = try JSONSerialization.data(withJSONObject: ["path": "/\(remoteFolder)"])
            let (data, response) = try await URLSession.shared.data(for: list)
            if let http = response as? HTTPURLResponse, http.statusCode == 409 {
                throw BackupError.noBackupFound(kind.displayName)
            }
            try check(response)
            struct Listing: Decodable {
                struct Entry: Decodable {
                    let tag: String
                    let name: String
                    let path_lower: String?
                    enum CodingKeys: String, CodingKey { case tag = ".tag", name, path_lower }
                }
                let entries: [Entry]
            }
            let newest = try JSONDecoder().decode(Listing.self, from: data).entries
                .filter { $0.tag == "file" && $0.name.hasPrefix(filePrefix) }
                .max { $0.name < $1.name }
            guard let newest, let path = newest.path_lower else { throw BackupError.noBackupFound(kind.displayName) }
            name = newest.name
            download = URLRequest(url: URL(string: "https://content.dropboxapi.com/2/files/download")!)
            download.httpMethod = "POST"
            download.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            download.setValue(try dropboxArg(["path": path]), forHTTPHeaderField: "Dropbox-API-Arg")

        case .oneDrive:
            let folder = remoteFolder.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remoteFolder
            var list = URLRequest(url: URL(string: "https://graph.microsoft.com/v1.0/me/drive/root:/\(folder):/children")!)
            list.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: list)
            if let http = response as? HTTPURLResponse, http.statusCode == 404 {
                throw BackupError.noBackupFound(kind.displayName)
            }
            try check(response)
            struct Children: Decodable { struct Item: Decodable { let id: String; let name: String }; let value: [Item] }
            let newest = try JSONDecoder().decode(Children.self, from: data).value
                .filter { $0.name.hasPrefix(filePrefix) }
                .max { $0.name < $1.name }
            guard let newest else { throw BackupError.noBackupFound(kind.displayName) }
            name = newest.name
            download = URLRequest(url: URL(string: "https://graph.microsoft.com/v1.0/me/drive/items/\(newest.id)/content")!)
            download.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let (temp, response) = try await URLSession.shared.download(for: download)
        try check(response)
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(LocalLibrary.safeFileName(name))
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temp, to: destination)
        return destination
    }

    private static func check(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw RemoteSourceError.badResponse(0) }
        guard (200..<300).contains(http.statusCode) else {
            throw http.statusCode == 401 ? RemoteSourceError.signedOut : RemoteSourceError.badResponse(http.statusCode)
        }
    }

    /// Dropbox wants the JSON argument header in ASCII; escape anything else.
    private static func dropboxArg(_ object: [String: Any]) throws -> String {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        return json.unicodeScalars.map { scalar in
            scalar.isASCII ? String(scalar) : String(format: "\\u%04x", scalar.value)
        }.joined()
    }

    // MARK: - Cartridge saves (.sav) for PKSM, Checkpoint and other emulators

    struct BatterySave: Identifiable {
        let game: Game
        let url: URL
        var id: String { game.id }
    }

    @MainActor
    static func batterySaves() -> [BatterySave] {
        LocalLibrary.shared.games.compactMap { game in
            let url = StorageLayout.savesDirectory(console: game.console, gameID: game.id).appendingPathComponent("save.srm")
            return FileManager.default.fileExists(atPath: url.path) ? BatterySave(game: game, url: url) : nil
        }
        .sorted { $0.game.title.localizedCaseInsensitiveCompare($1.game.title) == .orderedAscending }
    }

    /// Copy of a game's cartridge save named `<title>.sav`, ready to share.
    static func exportSav(_ save: BatterySave) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sav-export", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appendingPathComponent(LocalLibrary.safeFileName(save.game.title) + ".sav")
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.copyItem(at: save.url, to: destination)
        return destination
    }

    /// Replaces a game's cartridge save with an imported `.sav`/`.srm`; the old one is kept as `save.srm.bak`.
    static func importSav(from source: URL, console: ConsoleID, gameID: String) throws {
        let accessing = source.startAccessingSecurityScopedResource()
        defer { if accessing { source.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let folder = StorageLayout.savesDirectory(console: console, gameID: gameID)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent("save.srm")
        let backup = folder.appendingPathComponent("save.srm.bak")
        if fm.fileExists(atPath: target.path) {
            try? fm.removeItem(at: backup)
            try fm.moveItem(at: target, to: backup)
        }
        try fm.copyItem(at: source, to: target)
    }
}
