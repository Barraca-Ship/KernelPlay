import Foundation
import Observation

/// Creator Mode: find the memory address behind something on screen (lives, coins, a boss flag)
/// by comparing memory snapshots, then turn it into an achievement condition.
///
/// The search survives closing the sheet (you go back to the game between snapshots) and is
/// cleared when the game session ends.
@MainActor
@Observable
public final class AchievementCreator {
    public static let shared = AchievementCreator()

    public enum ValueSize: Int, CaseIterable, Identifiable, Sendable {
        case bits8 = 1
        case bits16 = 2
        case bits32 = 4

        public var id: Int { rawValue }

        public var label: String {
            switch self {
            case .bits8: return "8 bits"
            case .bits16: return "16 bits"
            case .bits32: return "32 bits"
            }
        }

        /// rcheevos memory size prefix.
        var prefix: String {
            switch self {
            case .bits8: return "0xH"
            case .bits16: return "0x"
            case .bits32: return "0xX"
            }
        }
    }

    public enum Filter: Hashable, Sendable {
        case changed
        case unchanged
        case increased
        case decreased
        case equals(UInt32)
    }

    public enum Comparison: String, CaseIterable, Identifiable, Sendable {
        case equal = "="
        case notEqual = "!="
        case greater = ">"
        case greaterOrEqual = ">="
        case less = "<"
        case lessOrEqual = "<="

        public var id: String { rawValue }

        var negated: Comparison {
            switch self {
            case .equal: return .notEqual
            case .notEqual: return .equal
            case .greater: return .lessOrEqual
            case .greaterOrEqual: return .less
            case .less: return .greaterOrEqual
            case .lessOrEqual: return .greater
            }
        }
    }

    public struct Candidate: Identifiable, Hashable, Sendable {
        public let address: Int
        public let previous: UInt32
        public let current: UInt32
        public var id: Int { address }
    }

    public struct Condition: Identifiable, Hashable, Sendable {
        public let id = UUID()
        public var address: Int
        public var size: ValueSize
        public var comparison: Comparison
        public var value: UInt32
        /// Only true on the frame the value changes into the target (not when it already was).
        public var onlyOnChange: Bool

        var memoryReference: String {
            let hex = String(address, radix: 16)
            let padded = String(repeating: "0", count: max(0, 4 - hex.count)) + hex
            return size.prefix + padded
        }

        var trigger: String {
            let current = "\(memoryReference)\(comparison.rawValue)\(value)"
            guard onlyOnChange else { return current }
            return "d\(memoryReference)\(comparison.negated.rawValue)\(value)_\(current)"
        }
    }

    /// Search window; consoles with huge memory (GameCube, Wii) are searched in slices.
    public nonisolated static let maxSearchBytes = 16 << 20
    private nonisolated static let maxCandidates = 4_000_000
    private nonisolated static let visibleLimit = 200

    public var size: ValueSize = .bits8
    public var rangeStart = 0
    public private(set) var rangeLength = 0
    public private(set) var memorySize = 0
    public private(set) var hasSnapshot = false
    public private(set) var candidateCount = 0
    public private(set) var visible: [Candidate] = []
    public private(set) var isWorking = false
    public private(set) var message: String?
    public var conditions: [Condition] = []

    private var snapshot: [UInt8] = []
    private var snapshotSize: ValueSize = .bits8
    /// Offsets (relative to `rangeStart`) still matching; nil means "every address".
    private var candidates: [UInt32]?

    private init() {}

    /// Generated rcheevos trigger for the current conditions (AND).
    public var trigger: String {
        conditions.map(\.trigger).joined(separator: "_")
    }

    public func reset() {
        snapshot = []
        candidates = nil
        hasSnapshot = false
        candidateCount = 0
        visible = []
        conditions = []
        message = nil
        rangeStart = 0
        rangeLength = 0
        memorySize = 0
    }

    /// Takes the first snapshot: every address is a candidate.
    public func newSearch() async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        memorySize = CoreMemoryReader.size
        guard memorySize > 0 else {
            message = "La memoria del juego no está disponible."
            return
        }
        rangeStart = min(max(0, rangeStart), max(0, memorySize - 1))
        rangeLength = min(Self.maxSearchBytes, memorySize - rangeStart)
        let start = rangeStart
        let length = rangeLength
        guard let bytes = await Task.detached(priority: .userInitiated, operation: {
            AchievementCreator.read(start: start, length: length)
        }).value else {
            message = "No se pudo leer la memoria."
            return
        }
        snapshot = bytes
        snapshotSize = size
        candidates = nil
        hasSnapshot = true
        candidateCount = length / size.rawValue
        visible = []
        message = memorySize > length
            ? "Buscando en \(Self.hex(start))–\(Self.hex(start + length - 1)) de \(Self.hex(memorySize - 1))."
            : nil
    }

    /// Takes a new snapshot and keeps only the addresses that pass `filter`.
    public func apply(_ filter: Filter) async {
        guard hasSnapshot, !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        let start = rangeStart
        let length = rangeLength
        let old = snapshot
        let previous = candidates
        let width = snapshotSize.rawValue
        let cap = Self.maxCandidates
        let result = await Task.detached(priority: .userInitiated) { () -> (bytes: [UInt8], matches: [UInt32], truncated: Bool)? in
            guard let fresh = AchievementCreator.read(start: start, length: length) else { return nil }
            let (matches, truncated) = AchievementCreator.filter(
                old: old, new: fresh, candidates: previous, width: width, filter: filter, cap: cap
            )
            return (fresh, matches, truncated)
        }.value
        guard let result else {
            message = "No se pudo leer la memoria."
            return
        }
        snapshot = result.bytes
        candidates = result.matches
        candidateCount = result.matches.count
        message = result.truncated ? "Demasiados resultados: se muestran los primeros. Filtra otra vez." : nil
        visible = result.matches.prefix(Self.visibleLimit).map { offset in
            Candidate(
                address: start + Int(offset),
                previous: Self.value(in: old, at: Int(offset), width: width),
                current: Self.value(in: result.bytes, at: Int(offset), width: width)
            )
        }
    }

    public func addCondition(for candidate: Candidate) {
        conditions.append(Condition(
            address: candidate.address,
            size: snapshotSize,
            comparison: .equal,
            value: candidate.current,
            onlyOnChange: false
        ))
    }

    public func addCondition(address: Int, size: ValueSize) {
        let value = CoreMemoryReader.value(at: address, bytes: size.rawValue) ?? 0
        conditions.append(Condition(address: address, size: size, comparison: .equal, value: value, onlyOnChange: false))
    }

    /// Saves the current conditions as a new achievement in the user's pack for `game`.
    public func saveAchievement(
        title: String,
        description: String,
        points: Int,
        image: String? = nil,
        trigger: String,
        game: Game,
        romHash: String?
    ) throws -> AchievementPack {
        let store = AchievementPackStore.shared
        let packID = "user.\(game.console.rawValue).\(AchievementPack.titleKey(game.title))"
        var pack = store.userPacks.first { $0.id == packID }
            ?? AchievementPack(
                id: packID,
                console: game.console,
                title: game.title,
                hashes: romHash.map { [$0] } ?? [],
                titles: [game.title],
                author: UIDeviceName.current,
                source: "Creado con el modo creador de KernelPlay"
            )
        if let romHash, !pack.hashes.contains(romHash) { pack.hashes.append(romHash) }
        let nextID = (pack.achievements.map(\.id).max() ?? 0) + 1
        pack.achievements.append(PackAchievement(
            id: nextID,
            title: title,
            description: description,
            points: points,
            trigger: trigger,
            image: image
        ))
        pack.version += 1
        try store.save(pack)
        conditions = []
        LocalAchievementsRuntime.shared.reloadPacks()
        return pack
    }

    // MARK: - Helpers

    public static func hex(_ value: Int) -> String {
        "0x" + String(value, radix: 16, uppercase: true)
    }

    private nonisolated static func read(start: Int, length: Int) -> [UInt8]? {
        guard length > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: length)
        let chunk = 1 << 16
        bytes.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < length {
                let count = min(chunk, length - offset)
                _ = kp_mem_read(UInt32(start + offset), base + offset, UInt32(count))
                offset += count
            }
        }
        return kp_mem_total_size() > 0 ? bytes : nil
    }

    private nonisolated static func value(in bytes: [UInt8], at offset: Int, width: Int) -> UInt32 {
        var value: UInt32 = 0
        var index = 0
        while index < width, offset + index < bytes.count {
            value |= UInt32(bytes[offset + index]) << (8 * UInt32(index))
            index += 1
        }
        return value
    }

    private nonisolated static func filter(
        old: [UInt8],
        new: [UInt8],
        candidates: [UInt32]?,
        width: Int,
        filter: Filter,
        cap: Int
    ) -> ([UInt32], Bool) {
        var matches: [UInt32] = []
        let limit = min(old.count, new.count) - width
        guard limit >= 0 else { return ([], false) }

        func passes(_ offset: Int) -> Bool {
            let before = value(in: old, at: offset, width: width)
            let after = value(in: new, at: offset, width: width)
            switch filter {
            case .changed: return after != before
            case .unchanged: return after == before
            case .increased: return after > before
            case .decreased: return after < before
            case .equals(let target): return after == target
            }
        }

        if let candidates {
            for offset in candidates where Int(offset) <= limit && passes(Int(offset)) {
                matches.append(offset)
            }
            return (matches, false)
        }
        var offset = 0
        while offset <= limit {
            if passes(offset) {
                if matches.count >= cap { return (matches, true) }
                matches.append(UInt32(offset))
            }
            offset += width
        }
        return (matches, false)
    }
}

/// Default author name for packs made on this device.
enum UIDeviceName {
    static let current = "Jugador de KernelPlay"
}
