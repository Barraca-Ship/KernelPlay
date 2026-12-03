import Foundation

public struct Game: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let console: ConsoleID
    public let releaseDate: String
    public let synopsis: String
    public let coverUrl: URL
    public let backdropUrl: URL?
    public let trailerUrl: URL?
    public let romUrl: URL
    public let format: String
    public let fileSizeBytes: Int64
    public let requiresJIT: Bool
    public let genres: [String]
    public let developer: String?
    public let estimatedPlaytimeHours: Int?
    /// Gameplay screenshots resolved by `ArtworkMetadataResolver` (Steam, libretro, Wikipedia).
    public let screenshotUrls: [URL]

    public init(
        id: String,
        title: String,
        console: ConsoleID,
        releaseDate: String,
        synopsis: String,
        coverUrl: URL,
        backdropUrl: URL? = nil,
        trailerUrl: URL? = nil,
        romUrl: URL,
        format: String,
        fileSizeBytes: Int64,
        requiresJIT: Bool,
        genres: [String] = [],
        developer: String? = nil,
        estimatedPlaytimeHours: Int? = nil,
        screenshotUrls: [URL] = []
    ) {
        self.id = id
        self.title = title
        self.console = console
        self.releaseDate = releaseDate
        self.synopsis = synopsis
        self.coverUrl = coverUrl
        self.backdropUrl = backdropUrl
        self.trailerUrl = trailerUrl
        self.romUrl = romUrl
        self.format = format
        self.fileSizeBytes = fileSizeBytes
        self.requiresJIT = requiresJIT
        self.genres = genres
        self.developer = developer
        self.estimatedPlaytimeHours = estimatedPlaytimeHours
        self.screenshotUrls = screenshotUrls
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, console, releaseDate, synopsis
        case coverUrl, backdropUrl, trailerUrl, romUrl
        case format, fileSizeBytes, requiresJIT
        case genres, developer, estimatedPlaytimeHours, screenshotUrls
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        console = try container.decode(ConsoleID.self, forKey: .console)
        releaseDate = try container.decodeIfPresent(String.self, forKey: .releaseDate) ?? "Desconocida"
        synopsis = try container.decodeIfPresent(String.self, forKey: .synopsis) ?? ""
        coverUrl = try container.decode(URL.self, forKey: .coverUrl)
        backdropUrl = try container.decodeIfPresent(URL.self, forKey: .backdropUrl)
        trailerUrl = try container.decodeIfPresent(URL.self, forKey: .trailerUrl)
        romUrl = try container.decode(URL.self, forKey: .romUrl)
        format = try container.decode(String.self, forKey: .format)
        fileSizeBytes = try container.decode(Int64.self, forKey: .fileSizeBytes)
        requiresJIT = try container.decodeIfPresent(Bool.self, forKey: .requiresJIT)
            ?? (console.spec.jitRequirement == .mandatory)
        genres = try container.decodeIfPresent([String].self, forKey: .genres) ?? []
        developer = try container.decodeIfPresent(String.self, forKey: .developer)
        estimatedPlaytimeHours = try container.decodeIfPresent(Int.self, forKey: .estimatedPlaytimeHours)
        screenshotUrls = try container.decodeIfPresent([URL].self, forKey: .screenshotUrls) ?? []
    }

    public var consoleSpec: ConsoleSpec {
        console.spec
    }

    public var formatValidation: FormatValidationResult {
        ROMFormatValidator.validate(
            fileName: romUrl.lastPathComponent.removingPercentEncoding ?? romUrl.lastPathComponent,
            format: format,
            for: console
        )
    }

    /// Lowercased extension without the dot (e.g. "iso", "chd"); used to build `csvfs://<id>.<ext>`.
    public var fileExtension: String {
        let declared = format.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return declared.isEmpty ? romUrl.pathExtension.lowercased() : declared
    }

    public var isStreamableFormat: Bool {
        formatValidation.isValid
    }

    public var effectiveBackdropURL: URL {
        backdropUrl ?? coverUrl
    }

    public var formattedCloudSize: String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = fileSizeBytes >= 1_000_000_000 ? [.useGB] : [.useMB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: fileSizeBytes)
    }

    public var releaseYear: String {
        String(releaseDate.prefix(4))
    }

    public var detailSubtitle: String {
        if !isStreamableFormat {
            return "\(consoleSpec.displayName) · .\(format.lowercased()) bloqueado"
        }
        return "\(consoleSpec.displayName) · \(formattedCloudSize) en nube"
    }

    public func heroStatusText(lastPlayedRelative: String?) -> String {
        if let lastPlayedRelative {
            return "Última partida · \(lastPlayedRelative)"
        }
        return "\(consoleSpec.shortName) · \(formattedCloudSize) en nube"
    }
}
