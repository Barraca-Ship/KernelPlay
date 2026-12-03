import Foundation

public struct TelegramDirectSyncResult: Equatable, Sendable {
    public let games: [Game]
    public let ignoredFiles: [TelegramIgnoredFileDTO]
    public let totalMessagesScanned: Int
}

/// Scans a Telegram channel via embedded user MTProto session, coalesces split `.001/.002` files,
/// detects console targets via `#hashtags` or extension, and prepares normalized `Game` entries for artwork enrichment.
public final class TelegramDirectCatalogProvider: Sendable {
    public init() {}

    public func syncCatalog(channelIDRaw: String, bridge: TelegramDirectBridge = .shared) async throws -> TelegramDirectSyncResult {
        guard let numericChannelID = TelegramDirectBridge.parseChannelNumericID(channelIDRaw) else {
            throw TelegramDirectError.invalidChannelID
        }

        let scan = try await bridge.scanChannel(channelID: numericChannelID)
        bridge.suspendIdleConnections()

        let converted = Self.buildGames(from: scan.entries, channelID: numericChannelID)
        return TelegramDirectSyncResult(
            games: converted.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending },
            ignoredFiles: scan.ignoredFiles,
            totalMessagesScanned: scan.totalMessages
        )
    }

    /// Pure mapping helper (unit-tested in XCTest without requiring live Telegram credentials).
    public static func buildGames(from entries: [TelegramVirtualFileDTO], channelID: Int64) -> [Game] {
        var games: [Game] = []
        games.reserveCapacity(entries.count)

        for entry in entries {
            guard let console = ConsoleID(rawValue: entry.consoleId),
                  let romURL = TelegramDirectTransport.makeVirtualURL(
                    channelID: channelID,
                    virtualID: entry.virtualId,
                    totalSize: entry.totalSize
                  ) else {
                continue
            }

            let cleanExt = URL(fileURLWithPath: entry.fileName).pathExtension.lowercased()
            let ext = cleanExt.isEmpty ? (console.spec.supportedFormats.first ?? "bin") : cleanExt
            let cleanTitle = RomTitleNormalizer.normalize(entry.fileName)
            let partBadge = entry.parts.count > 1 ? " · \(entry.parts.count) partes unificadas" : ""
            let gameID = "tgdirect-\(console.rawValue)-\(entry.virtualId)"

            games.append(Game(
                id: gameID,
                title: cleanTitle,
                console: console,
                releaseDate: "Telegram Directo",
                synopsis: "Streaming MTProto directo desde Telegram\(partBadge).",
                coverUrl: URL(string: "kernel-mock://cover/\(console.rawValue)")!,
                backdropUrl: URL(string: "kernel-mock://backdrop/\(console.rawValue)"),
                romUrl: romURL,
                format: ext,
                fileSizeBytes: max(0, entry.totalSize),
                requiresJIT: console.spec.jitRequirement == .mandatory,
                genres: ["Telegram MTProto", console.spec.shortName],
                developer: "Telegram Directo"
            ))
        }
        return games
    }

    /// Pure client-side helper validating hashtag priority + `.001/.002` extension fallback matching Go bridge rules.
    public static func detectConsole(fileName: String, caption: String = "", topicHeader: String = "") -> ConsoleID? {
        let combined = "\(caption) \(topicHeader)"
        let hashtagMap: [(String, ConsoleID)] = [
            ("#gba", .gba),
            ("#snes", .snes),
            ("#nds", .nds),
            ("#ps1", .ps1), ("#psx", .ps1),
            ("#psp", .psp),
            ("#3ds", .threeDS), ("#threeds", .threeDS),
            ("#gc", .gamecube), ("#gamecube", .gamecube),
            ("#wii", .wii),
            ("#switch", .switch), ("#nsw", .switch)
        ]
        let lowerCombined = combined.lowercased()
        for (tag, console) in hashtagMap where lowerCombined.contains(tag) {
            return console
        }

        // Strip trailing .001 / .part1 split segment before inspecting extension
        let cleanName = fileName.replacingOccurrences(
            of: #"(?i)(?:\.(?:\d{3,4}|part\d{1,3}))+$"#,
            with: "",
            options: .regularExpression
        )
        let ext = URL(fileURLWithPath: cleanName).pathExtension.lowercased()
        if ["zip", "rar", "7z", "nsz", "xcz"].contains(ext) {
            return nil
        }
        switch ext {
        case "gba", "agb": return .gba
        case "sfc", "smc": return .snes
        case "nds", "dsi": return .nds
        case "pbp", "m3u": return .ps1
        case "cso": return .psp
        case "3ds", "cci", "cxi", "zcci", "z3ds": return .threeDS
        case "gcm", "ciso", "gcz", "dol": return .gamecube
        case "wbfs", "wia", "rvz", "wad": return .wii
        case "xci", "nsp", "nro": return .switch
        case "chd":
            return lowerCombined.contains("psp") ? .psp : .ps1
        case "iso":
            if lowerCombined.contains("wii") { return .wii }
            if lowerCombined.contains("gamecube") || lowerCombined.contains("#gc") { return .gamecube }
            if lowerCombined.contains("ps1") || lowerCombined.contains("psx") { return .ps1 }
            return .psp
        default:
            return nil
        }
    }
}
