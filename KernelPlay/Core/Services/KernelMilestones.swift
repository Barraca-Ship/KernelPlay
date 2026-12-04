import Foundation
import Observation

/// KernelPlay's own milestones: earned from real local play data (time, sessions, status, streaks).
/// They work for every console, including the ones without RetroAchievements sets (Switch, 3DS).
public enum MilestoneTier: Int, Codable, Comparable, Sendable {
    case bronze = 1
    case silver
    case gold
    case platinum

    public static func < (lhs: MilestoneTier, rhs: MilestoneTier) -> Bool { lhs.rawValue < rhs.rawValue }

    public var label: String {
        switch self {
        case .bronze: return "Bronce"
        case .silver: return "Plata"
        case .gold: return "Oro"
        case .platinum: return "Platino"
        }
    }

    public var hex: String {
        switch self {
        case .bronze: return "#CD7F32"
        case .silver: return "#C0C7D1"
        case .gold: return "#F5C542"
        case .platinum: return "#9FE7FF"
        }
    }

    public var points: Int {
        switch self {
        case .bronze: return 10
        case .silver: return 25
        case .gold: return 50
        case .platinum: return 100
        }
    }
}

public enum MilestoneScope: Hashable, Sendable {
    case global
    case console(ConsoleID)
    case game(String)
}

/// Snapshot of the data milestones are measured against.
public struct MilestoneContext {
    public let records: [String: GamePlayRecord]
    public let secondsByGame: [String: Double]
    public let librarySize: Int
    public let longestStreak: Int
    public let flags: Set<String>

    var playedRecords: [GamePlayRecord] { records.values.filter(\.hasBeenPlayed) }

    func seconds(console: ConsoleID? = nil) -> Double {
        records.values
            .filter { console == nil || $0.console == console }
            .reduce(0) { $0 + (secondsByGame[$1.gameID] ?? $1.totalSeconds) }
    }

    func playedCount(console: ConsoleID? = nil) -> Int {
        playedRecords.filter { console == nil || $0.console == console }.count
    }

    func beatenCount(console: ConsoleID? = nil) -> Int {
        records.values.filter { $0.status.countsAsBeaten && (console == nil || $0.console == console) }.count
    }
}

public struct KernelMilestone: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let detail: String
    public let symbolName: String
    public let tier: MilestoneTier
    public let scope: MilestoneScope
    public let target: Double
    /// Hidden milestones only reveal their title once unlocked.
    public let isSecret: Bool
    let measure: @Sendable (MilestoneContext) -> Double

    public func progress(in context: MilestoneContext) -> Double {
        min(1, max(0, measure(context) / target))
    }

    public func currentValue(in context: MilestoneContext) -> Double {
        measure(context)
    }
}

@MainActor
@Observable
public final class MilestoneEngine {
    public static let shared = MilestoneEngine()

    /// Unlock date per milestone id.
    public private(set) var unlocked: [String: Date] = [:]

    private let stateURL: URL
    private var hasPersistedState: Bool

    private init() {
        StorageLayout.ensurePersistentDirectoriesExist()
        stateURL = StorageLayout.appDataDirectory.appendingPathComponent("milestones.json")
        if let data = try? Data(contentsOf: stateURL),
           let decoded = try? JSONDecoder().decode([String: Date].self, from: data) {
            unlocked = decoded
            hasPersistedState = true
        } else {
            hasPersistedState = false
        }
    }

    // MARK: - Definitions

    public let globalMilestones: [KernelMilestone] = MilestoneEngine.makeGlobalMilestones()
    public let consoleMilestones: [ConsoleID: [KernelMilestone]] = Dictionary(
        uniqueKeysWithValues: ConsoleID.allCases.map { ($0, MilestoneEngine.makeConsoleMilestones($0)) }
    )

    public func gameMilestones(for game: Game) -> [KernelMilestone] {
        MilestoneEngine.makeGameMilestones(gameID: game.id, title: game.title)
    }

    /// Every milestone that can currently be earned (game ones only for games with play data).
    public func allMilestones(history: PlayHistoryStore = .shared) -> [KernelMilestone] {
        var all = globalMilestones
        for console in ConsoleID.allCases {
            all += consoleMilestones[console] ?? []
        }
        for record in history.records.values where record.hasBeenPlayed {
            all += MilestoneEngine.makeGameMilestones(gameID: record.gameID, title: nil)
        }
        return all
    }

    public func isUnlocked(_ milestone: KernelMilestone) -> Bool {
        unlocked[milestone.id] != nil
    }

    public var totalPoints: Int {
        let all = allMilestones()
        return all.filter { unlocked[$0.id] != nil }.reduce(0) { $0 + $1.tier.points }
    }

    public func context(history: PlayHistoryStore = .shared) -> MilestoneContext {
        var seconds: [String: Double] = [:]
        for gameID in history.records.keys {
            seconds[gameID] = history.totalSeconds(for: gameID)
        }
        return MilestoneContext(
            records: history.records,
            secondsByGame: seconds,
            librarySize: history.firstSeen.count,
            longestStreak: history.longestStreakDays,
            flags: history.flags
        )
    }

    // MARK: - Evaluation

    /// Checks every milestone and unlocks the ones reached. New unlocks raise a toast,
    /// except on the very first evaluation on this device (no retroactive flood).
    public func evaluate(history: PlayHistoryStore = .shared, gameTitles: [String: String] = [:]) {
        let snapshot = context(history: history)
        let announce = hasPersistedState
        var newlyUnlocked: [KernelMilestone] = []
        for milestone in allMilestones(history: history) where unlocked[milestone.id] == nil {
            if milestone.currentValue(in: snapshot) >= milestone.target {
                unlocked[milestone.id] = .now
                newlyUnlocked.append(milestone)
            }
        }
        guard !newlyUnlocked.isEmpty || !hasPersistedState else { return }
        hasPersistedState = true
        persist()
        guard announce else { return }
        for milestone in newlyUnlocked.sorted(by: { $0.tier > $1.tier }) {
            var subtitle = milestone.detail
            if case .game(let gameID) = milestone.scope, let title = gameTitles[gameID] {
                subtitle = "\(title) · \(milestone.detail)"
            }
            AchievementToastCenter.shared.show(
                AchievementToast(
                    title: milestone.title,
                    subtitle: subtitle,
                    symbolName: milestone.symbolName,
                    tintHex: milestone.tier.hex,
                    source: .kernel(points: milestone.tier.points)
                )
            )
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(unlocked) {
            try? data.write(to: stateURL, options: .atomic)
        }
    }

    // MARK: - Catalogue of milestones

    private static func makeGlobalMilestones() -> [KernelMilestone] {
        let hour = 3600.0
        return [
            KernelMilestone(id: "global.first-session", title: "Pulsa Start", detail: "Juega tu primera partida",
                            symbolName: "power", tier: .bronze, scope: .global, target: 1, isSecret: false,
                            measure: { Double($0.playedCount()) }),
            KernelMilestone(id: "global.hours-10", title: "Calentando motores", detail: "10 horas jugadas en total",
                            symbolName: "clock", tier: .bronze, scope: .global, target: 10 * hour, isSecret: false,
                            measure: { $0.seconds() }),
            KernelMilestone(id: "global.hours-50", title: "Jugador constante", detail: "50 horas jugadas en total",
                            symbolName: "clock.fill", tier: .silver, scope: .global, target: 50 * hour, isSecret: false,
                            measure: { $0.seconds() }),
            KernelMilestone(id: "global.hours-100", title: "Centenario", detail: "100 horas jugadas en total",
                            symbolName: "hourglass", tier: .gold, scope: .global, target: 100 * hour, isSecret: false,
                            measure: { $0.seconds() }),
            KernelMilestone(id: "global.hours-500", title: "Leyenda viva", detail: "500 horas jugadas en total",
                            symbolName: "crown.fill", tier: .platinum, scope: .global, target: 500 * hour, isSecret: false,
                            measure: { $0.seconds() }),
            KernelMilestone(id: "global.games-5", title: "Explorador", detail: "Juega 5 juegos distintos",
                            symbolName: "square.stack", tier: .bronze, scope: .global, target: 5, isSecret: false,
                            measure: { Double($0.playedCount()) }),
            KernelMilestone(id: "global.games-25", title: "Coleccionista", detail: "Juega 25 juegos distintos",
                            symbolName: "square.stack.3d.up.fill", tier: .silver, scope: .global, target: 25, isSecret: false,
                            measure: { Double($0.playedCount()) }),
            KernelMilestone(id: "global.games-100", title: "Museo del videojuego", detail: "Juega 100 juegos distintos",
                            symbolName: "building.columns.fill", tier: .gold, scope: .global, target: 100, isSecret: false,
                            measure: { Double($0.playedCount()) }),
            KernelMilestone(id: "global.consoles-3", title: "Multiplataforma", detail: "Juega en 3 consolas distintas",
                            symbolName: "gamecontroller", tier: .bronze, scope: .global, target: 3, isSecret: false,
                            measure: { Double(Set($0.playedRecords.map(\.console)).count) }),
            KernelMilestone(id: "global.consoles-all", title: "Historia del videojuego",
                            detail: "Juega en las \(ConsoleID.allCases.count) consolas",
                            symbolName: "gamecontroller.fill", tier: .platinum, scope: .global,
                            target: Double(ConsoleID.allCases.count), isSecret: false,
                            measure: { Double(Set($0.playedRecords.map(\.console)).count) }),
            KernelMilestone(id: "global.beaten-1", title: "Créditos finales", detail: "Termina tu primer juego",
                            symbolName: "flag.checkered", tier: .bronze, scope: .global, target: 1, isSecret: false,
                            measure: { Double($0.beatenCount()) }),
            KernelMilestone(id: "global.beaten-10", title: "Rompejuegos", detail: "Termina 10 juegos",
                            symbolName: "flag.checkered.2.crossed", tier: .gold, scope: .global, target: 10, isSecret: false,
                            measure: { Double($0.beatenCount()) }),
            KernelMilestone(id: "global.completed-1", title: "Perfeccionista", detail: "Completa un juego al 100%",
                            symbolName: "checkmark.seal.fill", tier: .silver, scope: .global, target: 1, isSecret: false,
                            measure: { ctx in Double(ctx.records.values.filter { $0.status == .completed }.count) }),
            KernelMilestone(id: "global.streak-7", title: "Semana gamer", detail: "Juega 7 días seguidos",
                            symbolName: "flame", tier: .silver, scope: .global, target: 7, isSecret: false,
                            measure: { Double($0.longestStreak) }),
            KernelMilestone(id: "global.streak-30", title: "Imparable", detail: "Juega 30 días seguidos",
                            symbolName: "flame.fill", tier: .gold, scope: .global, target: 30, isSecret: false,
                            measure: { Double($0.longestStreak) }),
            KernelMilestone(id: "global.marathon", title: "Maratón", detail: "Pasa 20 horas en un mismo juego",
                            symbolName: "figure.run", tier: .silver, scope: .global, target: 20 * hour, isSecret: false,
                            measure: { $0.secondsByGame.values.max() ?? 0 }),
            KernelMilestone(id: "global.library-50", title: "Estantería llena", detail: "Ten 50 juegos en tu biblioteca",
                            symbolName: "books.vertical.fill", tier: .bronze, scope: .global, target: 50, isSecret: false,
                            measure: { Double($0.librarySize) }),
            KernelMilestone(id: "global.night-owl", title: "Búho nocturno", detail: "Empieza una partida entre las 0:00 y las 5:00",
                            symbolName: "moon.stars.fill", tier: .bronze, scope: .global, target: 1, isSecret: true,
                            measure: { $0.flags.contains("night-owl") ? 1 : 0 }),
            KernelMilestone(id: "global.early-bird", title: "Madrugador", detail: "Empieza una partida entre las 5:00 y las 8:00",
                            symbolName: "sunrise.fill", tier: .bronze, scope: .global, target: 1, isSecret: true,
                            measure: { $0.flags.contains("early-bird") ? 1 : 0 })
        ]
    }

    private static func makeConsoleMilestones(_ console: ConsoleID) -> [KernelMilestone] {
        let name = console.spec.shortName
        let symbol = console.spec.symbolName
        let hour = 3600.0
        return [
            KernelMilestone(id: "console.\(console.rawValue).first", title: "Debut en \(name)",
                            detail: "Juega tu primer juego de \(name)", symbolName: symbol, tier: .bronze,
                            scope: .console(console), target: 1, isSecret: false,
                            measure: { Double($0.playedCount(console: console)) }),
            KernelMilestone(id: "console.\(console.rawValue).hours-10", title: "Fan de \(name)",
                            detail: "10 horas jugadas en \(name)", symbolName: "clock.fill", tier: .silver,
                            scope: .console(console), target: 10 * hour, isSecret: false,
                            measure: { $0.seconds(console: console) }),
            KernelMilestone(id: "console.\(console.rawValue).games-5", title: "Veterano de \(name)",
                            detail: "Juega 5 juegos de \(name)", symbolName: "square.stack.fill", tier: .silver,
                            scope: .console(console), target: 5, isSecret: false,
                            measure: { Double($0.playedCount(console: console)) }),
            KernelMilestone(id: "console.\(console.rawValue).beaten-3", title: "Maestro de \(name)",
                            detail: "Termina 3 juegos de \(name)", symbolName: "trophy.fill", tier: .gold,
                            scope: .console(console), target: 3, isSecret: false,
                            measure: { Double($0.beatenCount(console: console)) })
        ]
    }

    private static func makeGameMilestones(gameID: String, title: String?) -> [KernelMilestone] {
        let hour = 3600.0
        let base = "game.\(gameID)"
        return [
            KernelMilestone(id: "\(base).hours-1", title: "Enganchado", detail: "1 hora de juego",
                            symbolName: "clock", tier: .bronze, scope: .game(gameID), target: hour, isSecret: false,
                            measure: { $0.secondsByGame[gameID] ?? 0 }),
            KernelMilestone(id: "\(base).hours-10", title: "Dedicado", detail: "10 horas de juego",
                            symbolName: "clock.fill", tier: .silver, scope: .game(gameID), target: 10 * hour, isSecret: false,
                            measure: { $0.secondsByGame[gameID] ?? 0 }),
            KernelMilestone(id: "\(base).sessions-10", title: "Siempre vuelves", detail: "10 sesiones de juego",
                            symbolName: "arrow.clockwise", tier: .bronze, scope: .game(gameID), target: 10, isSecret: false,
                            measure: { Double($0.records[gameID]?.sessionCount ?? 0) }),
            KernelMilestone(id: "\(base).beaten", title: "Superado", detail: "Marca el juego como terminado",
                            symbolName: "flag.checkered", tier: .silver, scope: .game(gameID), target: 1, isSecret: false,
                            measure: { ($0.records[gameID]?.status.countsAsBeaten ?? false) ? 1 : 0 })
        ]
    }
}
