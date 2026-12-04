import Foundation
import Observation

/// Where the player is with a game. Set automatically on first play, then by the player
/// (or by RetroAchievements "beaten"/"mastered" awards once an account is linked).
public enum GamePlayStatus: String, Codable, CaseIterable, Identifiable, Sendable {
    case unplayed
    case playing
    case backlog
    case finished
    case completed
    case abandoned

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .unplayed: return "Sin empezar"
        case .playing: return "Jugando"
        case .backlog: return "Pendiente"
        case .finished: return "Terminado"
        case .completed: return "Completado al 100%"
        case .abandoned: return "Abandonado"
        }
    }

    public var symbolName: String {
        switch self {
        case .unplayed: return "circle.dashed"
        case .playing: return "play.circle.fill"
        case .backlog: return "bookmark.fill"
        case .finished: return "flag.checkered"
        case .completed: return "checkmark.seal.fill"
        case .abandoned: return "xmark.circle"
        }
    }

    /// Statuses the player can pick by hand in the game detail menu.
    public static let selectable: [GamePlayStatus] = [.playing, .backlog, .finished, .completed, .abandoned, .unplayed]

    public var countsAsBeaten: Bool { self == .finished || self == .completed }
}

/// Local, real play data for one game. Nothing here is estimated or seeded.
public struct GamePlayRecord: Codable, Hashable, Sendable {
    public let gameID: String
    public var console: ConsoleID
    public var totalSeconds: Double
    public var sessionCount: Int
    public var firstPlayed: Date?
    public var lastPlayed: Date?
    public var status: GamePlayStatus

    public init(gameID: String, console: ConsoleID) {
        self.gameID = gameID
        self.console = console
        self.totalSeconds = 0
        self.sessionCount = 0
        self.firstPlayed = nil
        self.lastPlayed = nil
        self.status = .unplayed
    }

    public var hasBeenPlayed: Bool { sessionCount > 0 }
}

/// Persists play time, sessions, status and "first seen" dates in `Application Support`.
/// Session time only counts while the emulator is actually running (pause menu and background excluded).
@MainActor
@Observable
public final class PlayHistoryStore {
    public static let shared = PlayHistoryStore()

    private struct PersistedState: Codable {
        var records: [String: GamePlayRecord] = [:]
        var firstSeen: [String: Date] = [:]
        /// Calendar days (yyyy-MM-dd, local time) with at least one session, for streak milestones.
        var playDays: Set<String> = []
        /// One-off facts used by milestones (e.g. "night-owl").
        var flags: Set<String> = []
    }

    public private(set) var records: [String: GamePlayRecord] = [:]
    public private(set) var firstSeen: [String: Date] = [:]
    public private(set) var playDays: Set<String> = []
    public private(set) var flags: Set<String> = []

    /// Game currently running, if any.
    public private(set) var activeGameID: String?
    private var activeSince: Date?

    private let stateURL: URL

    private init() {
        StorageLayout.ensurePersistentDirectoriesExist()
        stateURL = StorageLayout.appDataDirectory.appendingPathComponent("play_records.json")
        load()
        // The old timestamp-only history mixed in seeded demo dates; it is not migrated.
        try? FileManager.default.removeItem(at: StorageLayout.appDataDirectory.appendingPathComponent("play_history.json"))
    }

    // MARK: - Queries

    public func record(for gameID: String) -> GamePlayRecord? {
        records[gameID]
    }

    public func status(for game: Game) -> GamePlayStatus {
        records[game.id]?.status ?? .unplayed
    }

    /// Played seconds including the running session, so live views stay accurate.
    public func totalSeconds(for gameID: String) -> Double {
        var total = records[gameID]?.totalSeconds ?? 0
        if gameID == activeGameID, let activeSince {
            total += Date().timeIntervalSince(activeSince)
        }
        return total
    }

    public func totalSeconds(for console: ConsoleID) -> Double {
        records.values.filter { $0.console == console }.reduce(0) { $0 + totalSeconds(for: $1.gameID) }
    }

    public var totalSecondsAllGames: Double {
        records.values.reduce(0) { $0 + totalSeconds(for: $1.gameID) }
    }

    public func lastPlayedRelativeString(for gameID: String) -> String? {
        guard let date = records[gameID]?.lastPlayed else { return nil }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "es_ES")
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: .now)
    }

    /// Games sorted by most recent session (only games that were actually played).
    public func recentlyPlayed(in games: [Game]) -> [Game] {
        games
            .filter { records[$0.id]?.lastPlayed != nil }
            .sorted { (records[$0.id]?.lastPlayed ?? .distantPast) > (records[$1.id]?.lastPlayed ?? .distantPast) }
    }

    public func mostPlayed(in games: [Game]) -> [Game] {
        games
            .filter { totalSeconds(for: $0.id) > 0 }
            .sorted { totalSeconds(for: $0.id) > totalSeconds(for: $1.id) }
    }

    public func games(_ games: [Game], withStatus status: GamePlayStatus) -> [Game] {
        games.filter { self.status(for: $0) == status }
    }

    /// Story-driven games that were started but not beaten, most recent first.
    public func unfinishedStoryGames(in games: [Game]) -> [Game] {
        recentlyPlayed(in: games).filter { game in
            let status = self.status(for: game)
            return (status == .playing || status == .backlog) && game.isStoryDriven
        }
    }

    /// Catalog order by the date each game first appeared on this device, newest first.
    public func recentlyAdded(in games: [Game]) -> [Game] {
        games.sorted { (firstSeen[$0.id] ?? .distantPast) > (firstSeen[$1.id] ?? .distantPast) }
    }

    public var currentStreakDays: Int {
        let calendar = Calendar.current
        var day = calendar.startOfDay(for: .now)
        if !playDays.contains(Self.dayKey(day)) {
            guard let yesterday = calendar.date(byAdding: .day, value: -1, to: day) else { return 0 }
            day = yesterday
        }
        var streak = 0
        while playDays.contains(Self.dayKey(day)) {
            streak += 1
            guard let previous = calendar.date(byAdding: .day, value: -1, to: day) else { break }
            day = previous
        }
        return streak
    }

    public var longestStreakDays: Int {
        let calendar = Calendar.current
        let days = playDays.compactMap { Self.dayFormatter.date(from: $0) }.sorted()
        var best = 0
        var run = 0
        var previous: Date?
        for day in days {
            if let previous, let next = calendar.date(byAdding: .day, value: 1, to: previous),
               calendar.isDate(next, inSameDayAs: day) {
                run += 1
            } else {
                run = 1
            }
            best = max(best, run)
            previous = day
        }
        return best
    }

    // MARK: - Catalog bookkeeping

    /// Records the first time each catalog game is seen, for the "Añadidos recientemente" shelf.
    public func noteCatalog(_ games: [Game]) {
        let now = Date()
        var changed = false
        for game in games where firstSeen[game.id] == nil {
            firstSeen[game.id] = now
            changed = true
        }
        if changed { persist() }
    }

    // MARK: - Session lifecycle

    public func beginSession(for game: Game) {
        if activeGameID != nil { endSession() }
        var record = records[game.id] ?? GamePlayRecord(gameID: game.id, console: game.console)
        let now = Date()
        record.console = game.console
        record.sessionCount += 1
        record.firstPlayed = record.firstPlayed ?? now
        record.lastPlayed = now
        if record.status == .unplayed || record.status == .backlog {
            record.status = .playing
        }
        records[game.id] = record
        playDays.insert(Self.dayKey(now))
        let hour = Calendar.current.component(.hour, from: now)
        if hour < 5 { flags.insert("night-owl") }
        if hour >= 5 && hour < 8 { flags.insert("early-bird") }
        activeGameID = game.id
        activeSince = now
        persist()
    }

    /// Stops the clock (pause menu, app in background) without ending the session.
    public func suspendSession() {
        guard let gameID = activeGameID, let activeSince else { return }
        records[gameID]?.totalSeconds += Date().timeIntervalSince(activeSince)
        records[gameID]?.lastPlayed = .now
        self.activeSince = nil
        persist()
    }

    public func resumeSession() {
        guard activeGameID != nil, activeSince == nil else { return }
        activeSince = .now
        playDays.insert(Self.dayKey(.now))
    }

    public func endSession() {
        suspendSession()
        activeGameID = nil
        activeSince = nil
        persist()
    }

    /// Flushes the running session into the record without stopping it (periodic checkpoint).
    public func checkpoint() {
        guard activeGameID != nil, activeSince != nil else { return }
        suspendSession()
        resumeSession()
    }

    public func setStatus(_ status: GamePlayStatus, for game: Game) {
        var record = records[game.id] ?? GamePlayRecord(gameID: game.id, console: game.console)
        record.status = status
        records[game.id] = record
        persist()
    }

    // MARK: - Formatting

    public static func formattedPlaytime(_ seconds: Double) -> String {
        let minutes = Int(seconds / 60)
        if minutes < 1 { return seconds > 0 ? "< 1 min" : "0 min" }
        if minutes < 60 { return "\(minutes) min" }
        let hours = minutes / 60
        let rest = minutes % 60
        return rest == 0 ? "\(hours) h" : "\(hours) h \(rest) min"
    }

    public static func shortPlaytime(_ seconds: Double) -> String {
        let hours = seconds / 3600
        if hours >= 10 { return "\(Int(hours)) h" }
        if hours >= 1 { return String(format: "%.1f h", hours) }
        return "\(max(1, Int(seconds / 60))) min"
    }

    // MARK: - Persistence

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private static func dayKey(_ date: Date) -> String {
        dayFormatter.string(from: date)
    }

    private func load() {
        guard let data = try? Data(contentsOf: stateURL),
              let state = try? JSONDecoder().decode(PersistedState.self, from: data) else { return }
        records = state.records
        firstSeen = state.firstSeen
        playDays = state.playDays
        flags = state.flags
    }

    private func persist() {
        let state = PersistedState(records: records, firstSeen: firstSeen, playDays: playDays, flags: flags)
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: stateURL, options: .atomic)
        }
    }
}

public extension Game {
    /// Heuristic for "has a story you can finish": narrative genres from the metadata resolvers.
    var isStoryDriven: Bool {
        let storyKeywords = ["rpg", "rol", "role", "aventura", "adventure", "acción-aventura", "action-adventure",
                             "historia", "story", "metroidvania", "plataformas", "platform", "survival horror", "visual novel"]
        let lowered = genres.map { $0.lowercased() }
        if lowered.contains(where: { genre in storyKeywords.contains(where: { genre.contains($0) }) }) {
            return true
        }
        return (estimatedPlaytimeHours ?? 0) >= 8
    }
}
