import Foundation
import Observation

/// Buttons of a physical controller, named by position (works for Xbox, PlayStation, MFi, Switch).
public enum PhysicalButton: String, Codable, CaseIterable, Identifiable, Sendable {
    case south, east, west, north
    case l1, r1, l2, r2, l3, r3
    case menu, options

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .south: return "Abajo (A / ✕)"
        case .east: return "Derecha (B / ○)"
        case .west: return "Izquierda (X / □)"
        case .north: return "Arriba (Y / △)"
        case .l1: return "L1 / LB"
        case .r1: return "R1 / RB"
        case .l2: return "L2 / LT"
        case .r2: return "R2 / RT"
        case .l3: return "L3 (stick izq.)"
        case .r3: return "R3 (stick der.)"
        case .menu: return "Menú / Options / Start"
        case .options: return "Vista / Share / Select"
        }
    }

    /// Positional RetroPad layout used until the user changes it.
    public static let defaultMap: [PhysicalButton: RetroButton] = [
        .south: .b, .east: .a, .west: .y, .north: .x,
        .l1: .l1, .r1: .r1, .l2: .l2, .r2: .r2, .l3: .l3, .r3: .r3,
        .menu: .start, .options: .select
    ]
}

/// RetroPad button the game receives.
public enum RetroButton: String, Codable, CaseIterable, Identifiable, Sendable {
    case a, b, x, y, l1, r1, l2, r2, l3, r3, start, select, none

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .a: return "A"
        case .b: return "B"
        case .x: return "X"
        case .y: return "Y"
        case .l1: return "L"
        case .r1: return "R"
        case .l2: return "L2 / ZL"
        case .r2: return "R2 / ZR"
        case .l3: return "L3"
        case .r3: return "R3"
        case .start: return "Start"
        case .select: return "Select"
        case .none: return "Nada"
        }
    }

    public var bit: UInt32 { ControllerInputManager.bit(for: self) }
}

/// Controller shortcuts: hold Select/Options and press the other button.
public enum ControllerHotkey: String, CaseIterable, Identifiable, Sendable {
    case quickSave, quickLoad, fastForward, rewind, screenshot, menu

    public var id: String { rawValue }

    public static let combo: [PhysicalButton: ControllerHotkey] = [
        .r1: .quickSave,
        .l1: .quickLoad,
        .r2: .fastForward,
        .l2: .rewind,
        .north: .screenshot,
        .menu: .menu
    ]

    public var title: String {
        switch self {
        case .quickSave: return "Guardado rápido"
        case .quickLoad: return "Cargar guardado rápido"
        case .fastForward: return "Avance rápido (mantener)"
        case .rewind: return "Rebobinar (mantener)"
        case .screenshot: return "Captura de pantalla"
        case .menu: return "Abrir menú"
        }
    }

    public var comboLabel: String {
        let button = Self.combo.first { $0.value == self }?.key
        return "Select + " + (button.map { $0.shortLabel } ?? "?")
    }
}

extension PhysicalButton {
    var shortLabel: String {
        switch self {
        case .south: return "A/✕"
        case .east: return "B/○"
        case .west: return "X/□"
        case .north: return "Y/△"
        case .l1: return "L1"
        case .r1: return "R1"
        case .l2: return "L2"
        case .r2: return "R2"
        case .l3: return "L3"
        case .r3: return "R3"
        case .menu: return "Start"
        case .options: return "Select"
        }
    }
}

/// Per-console custom controller layouts, saved in `controller_mappings.json`.
@MainActor
@Observable
public final class ControllerMappingStore {
    public static let shared = ControllerMappingStore()

    /// console raw value -> (physical raw value -> retro raw value)
    public private(set) var mappings: [String: [String: String]] {
        didSet { persist() }
    }

    @ObservationIgnored
    private let fileURL: URL

    private init() {
        StorageLayout.ensurePersistentDirectoriesExist()
        fileURL = StorageLayout.appDataDirectory.appendingPathComponent("controller_mappings.json")
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: [String: String]].self, from: data) {
            mappings = decoded
        } else {
            mappings = [:]
        }
    }

    public var storageURL: URL { fileURL }

    public func map(for console: ConsoleID) -> [PhysicalButton: RetroButton] {
        var result = PhysicalButton.defaultMap
        for (physical, retro) in mappings[console.rawValue] ?? [:] {
            if let p = PhysicalButton(rawValue: physical), let r = RetroButton(rawValue: retro) {
                result[p] = r
            }
        }
        return result
    }

    public func set(_ retro: RetroButton, for physical: PhysicalButton, console: ConsoleID) {
        var consoleMap = mappings[console.rawValue] ?? [:]
        if PhysicalButton.defaultMap[physical] == retro {
            consoleMap[physical.rawValue] = nil
        } else {
            consoleMap[physical.rawValue] = retro.rawValue
        }
        mappings[console.rawValue] = consoleMap.isEmpty ? nil : consoleMap
    }

    public func reset(console: ConsoleID) {
        mappings[console.rawValue] = nil
    }

    public func isCustomized(_ console: ConsoleID) -> Bool {
        !(mappings[console.rawValue] ?? [:]).isEmpty
    }

    /// Reloads from disk (after a backup restore).
    public func reload() {
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: [String: String]].self, from: data) {
            mappings = decoded
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(mappings) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
