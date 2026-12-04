import Foundation
import Observation

/// In-game achievements from local packs: no account, no server, no network.
///
/// Maps the core memory through `KPRetroAchievementsBridge` (rcheevos runtime, MIT),
/// identifies the game by its rcheevos ROM hash (or title) and evaluates every locked achievement
/// of the matching packs once per emulated frame with rcheevos `rc_runtime`.
/// The mapped memory is also what Creator Mode searches.
@MainActor
@Observable
public final class LocalAchievementsRuntime {
    public static let shared = LocalAchievementsRuntime()

    public enum Phase: Equatable, Sendable {
        case inactive
        case starting
        /// Memory is mapped. `packs` can be empty (Creator Mode still works).
        case active
        case unavailable(String)
    }

    public private(set) var phase: Phase = .inactive
    public private(set) var activePacks: [AchievementPack] = []
    public private(set) var game: Game?
    public private(set) var romHash: String?
    /// Triggers that failed to parse, by "pack/achievement" key (shown in the pack screen).
    public private(set) var invalidTriggers: [String: Int32] = [:]

    private var sessionID = 0
    private var slots: [UInt32: (packID: String, achievement: PackAchievement)] = [:]
    private var nextSlot: UInt32 = 1

    private init() {}

    /// True when the running game has mapped memory (achievements and Creator Mode available).
    public var isMemoryReady: Bool { phase == .active }

    /// Starts evaluating the packs that match `game`. Safe to call when no pack matches.
    public func start(game: Game, core: LibretroCoreAdapter) async {
        stop()
        guard let consoleID = game.console.rcheevosConsoleID else {
            phase = .unavailable("Esta consola todavía no expone memoria para logros")
            return
        }
        guard core.supportsRetroAchievements else {
            phase = .unavailable("Este núcleo todavía no expone memoria para logros")
            return
        }

        sessionID &+= 1
        let session = sessionID
        self.game = game
        phase = .starting

        guard kp_local_ach_begin(UnsafeMutableRawPointer(bitPattern: session), { context, achievementID in
            let session = Int(bitPattern: context)
            Task { @MainActor in
                LocalAchievementsRuntime.shared.handleUnlock(slot: achievementID, session: session)
            }
        }) == 0 else {
            phase = .unavailable("No se pudo iniciar el motor de logros")
            return
        }

        // Some cores (Dolphin) only map RAM once the emulated system is running.
        var attached = core.attachLocalAchievements(consoleID: consoleID)
        var attempts = 0
        while attached == -2, attempts < 20 {
            attempts += 1
            try? await Task.sleep(for: .seconds(1))
            guard session == sessionID else { return }
            attached = core.attachLocalAchievements(consoleID: consoleID)
        }
        guard session == sessionID else { return }
        guard attached == 0 else {
            kp_local_ach_end()
            phase = .unavailable("El juego no expone memoria para logros")
            return
        }
        phase = .active

        // The ROM hash is only needed when a pack for this console identifies games by hash.
        let store = AchievementPackStore.shared
        if store.allPacks.contains(where: { $0.console == game.console && !$0.hashes.isEmpty }) {
            let hash = await core.retroAchievementsHash(consoleID: consoleID, fileExtension: game.fileExtension)
            guard session == sessionID else { return }
            romHash = hash
        }
        activateMatchingPacks()
    }

    /// Re-reads the packs (after importing or creating one mid-game) and restarts evaluation.
    public func reloadPacks() {
        guard phase == .active, game != nil else { return }
        // A fresh rc_runtime drops every active trigger; the memory map stays attached.
        _ = kp_local_ach_begin(UnsafeMutableRawPointer(bitPattern: sessionID), { context, achievementID in
            let session = Int(bitPattern: context)
            Task { @MainActor in
                LocalAchievementsRuntime.shared.handleUnlock(slot: achievementID, session: session)
            }
        })
        activateMatchingPacks()
    }

    /// Hit counts and deltas are meaningless after jumping to another point in time.
    public func didRestoreState() {
        guard phase == .active else { return }
        kp_local_ach_reset()
    }

    /// Ends the session. Call before the core is stopped.
    public func stop() {
        if phase != .inactive {
            kp_local_ach_end()
            AchievementCreator.shared.reset()
        }
        sessionID &+= 1
        phase = .inactive
        activePacks = []
        slots = [:]
        nextSlot = 1
        game = nil
        romHash = nil
        invalidTriggers = [:]
    }

    // MARK: - Private

    private func activateMatchingPacks() {
        guard let game else { return }
        let store = AchievementPackStore.shared
        slots = [:]
        nextSlot = 1
        invalidTriggers = [:]
        activePacks = store.packs(console: game.console, hash: romHash, title: game.title)
        for pack in activePacks {
            for achievement in pack.achievements where store.unlockDate(pack: pack, achievement: achievement) == nil {
                let slot = nextSlot
                nextSlot &+= 1
                let result = achievement.trigger.withCString { kp_local_ach_activate(slot, $0) }
                if result == 0 {
                    slots[slot] = (pack.id, achievement)
                } else {
                    invalidTriggers["\(pack.id)/\(achievement.id)"] = result
                }
            }
        }
    }

    private func handleUnlock(slot: UInt32, session: Int) {
        guard session == sessionID, let entry = slots.removeValue(forKey: slot) else { return }
        let store = AchievementPackStore.shared
        guard store.unlock(packID: entry.packID, achievementID: entry.achievement.id) else { return }
        AchievementToastCenter.shared.show(AchievementToast(
            title: entry.achievement.title,
            subtitle: entry.achievement.description,
            symbolName: entry.achievement.symbol ?? "trophy.fill",
            tier: entry.achievement.trophyTier,
            imageRef: entry.achievement.image,
            source: .pack(points: entry.achievement.points)
        ))
        if let pack = activePacks.first(where: { $0.id == entry.packID }),
           store.unlockedCount(pack) == pack.achievements.count {
            AchievementToastCenter.shared.show(AchievementToast(
                title: pack.title,
                subtitle: "Has conseguido todos los trofeos de este juego",
                symbolName: "crown.fill",
                tier: .platinum,
                source: .packComplete(points: pack.totalPoints)
            ))
        }
    }
}

// MARK: - Memory access for Creator Mode

/// Reads the mapped core memory (rcheevos address space). Usable from any thread.
public enum CoreMemoryReader {
    public static var size: Int { Int(kp_mem_total_size()) }

    /// Copies the whole mapped memory. nil when nothing is mapped.
    public static func snapshot() -> [UInt8]? {
        let total = size
        guard total > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: total)
        let chunk = 1 << 16
        var offset = 0
        let ok = bytes.withUnsafeMutableBufferPointer { buffer -> Bool in
            guard let base = buffer.baseAddress else { return false }
            while offset < total {
                let length = min(chunk, total - offset)
                let read = kp_mem_read(UInt32(offset), base + offset, UInt32(length))
                // Unmapped holes read as 0; only a fully failed first read means no memory.
                if read == 0, offset == 0, kp_mem_total_size() == 0 { return false }
                offset += length
            }
            return true
        }
        return ok ? bytes : nil
    }

    /// Little-endian value of 1, 2 or 4 bytes at `address`.
    public static func value(at address: Int, bytes: Int) -> UInt32? {
        var buffer = [UInt8](repeating: 0, count: 4)
        let count = max(1, min(4, bytes))
        let read = buffer.withUnsafeMutableBufferPointer { kp_mem_read(UInt32(address), $0.baseAddress, UInt32(count)) }
        guard read == count else { return nil }
        var value: UInt32 = 0
        for index in 0..<count { value |= UInt32(buffer[index]) << (8 * UInt32(index)) }
        return value
    }
}
