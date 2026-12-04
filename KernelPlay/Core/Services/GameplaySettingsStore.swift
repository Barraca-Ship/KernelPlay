import Foundation
import Observation

/// Screen filter drawn by the Metal fragment shader (`KPFilterUniforms.mode`).
public enum ScreenFilter: String, Codable, CaseIterable, Identifiable, Sendable {
    case none
    case scanlines
    case crt
    case lcd

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .none: return "Ninguno"
        case .scanlines: return "Líneas de TV"
        case .crt: return "TV antigua (CRT)"
        case .lcd: return "Pantalla de portátil (LCD)"
        }
    }

    var shaderMode: UInt32 {
        switch self {
        case .none: return 0
        case .scanlines: return 1
        case .crt: return 2
        case .lcd: return 3
        }
    }

    /// Default look per console: LCD for handhelds, none otherwise.
    public static func suggested(for console: ConsoleID) -> ScreenFilter {
        switch console {
        case .gba: return .lcd
        default: return .none
        }
    }
}

/// In-game features: speed, rewind, run-ahead, autosave, vibration, filters, hotkeys.
/// Every field decodes with a default, so new options never reset the user's file.
public struct GameplayPrefs: Codable, Equatable, Sendable {
    public var fastForwardSpeed: Double = 2.0
    /// Fast-forward speed chosen for a game (game id -> multiplier).
    public var perGameSpeed: [String: Double] = [:]
    public var rewindEnabled: Bool = true
    public var rewindBufferMB: Int = 64
    public var runAheadFrames: Int = 0
    public var autosaveEnabled: Bool = true
    public var autosaveIntervalMinutes: Int = 5
    public var mixAudioWithOthers: Bool = false
    public var rumbleEnabled: Bool = true
    public var phoneRumbleFallback: Bool = true
    public var touchHaptics: Bool = true
    public var screenFilter: ScreenFilter = .none
    /// Filter chosen for a console (console raw value -> filter). Wins over `screenFilter`.
    public var perConsoleFilter: [String: ScreenFilter] = [:]
    public var hotkeysEnabled: Bool = true
    public var saveScreenshotsToPhotos: Bool = true
    /// Selected custom skin per console (console raw value -> skin id).
    public var selectedSkin: [String: String] = [:]
    /// Game screen at the top of the display when a controller hides the touch controls.
    public var controllerScreenAtTop: Bool = false

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = GameplayPrefs()
        fastForwardSpeed = try c.decodeIfPresent(Double.self, forKey: .fastForwardSpeed) ?? d.fastForwardSpeed
        perGameSpeed = try c.decodeIfPresent([String: Double].self, forKey: .perGameSpeed) ?? d.perGameSpeed
        rewindEnabled = try c.decodeIfPresent(Bool.self, forKey: .rewindEnabled) ?? d.rewindEnabled
        rewindBufferMB = try c.decodeIfPresent(Int.self, forKey: .rewindBufferMB) ?? d.rewindBufferMB
        runAheadFrames = try c.decodeIfPresent(Int.self, forKey: .runAheadFrames) ?? d.runAheadFrames
        autosaveEnabled = try c.decodeIfPresent(Bool.self, forKey: .autosaveEnabled) ?? d.autosaveEnabled
        autosaveIntervalMinutes = try c.decodeIfPresent(Int.self, forKey: .autosaveIntervalMinutes) ?? d.autosaveIntervalMinutes
        mixAudioWithOthers = try c.decodeIfPresent(Bool.self, forKey: .mixAudioWithOthers) ?? d.mixAudioWithOthers
        rumbleEnabled = try c.decodeIfPresent(Bool.self, forKey: .rumbleEnabled) ?? d.rumbleEnabled
        phoneRumbleFallback = try c.decodeIfPresent(Bool.self, forKey: .phoneRumbleFallback) ?? d.phoneRumbleFallback
        touchHaptics = try c.decodeIfPresent(Bool.self, forKey: .touchHaptics) ?? d.touchHaptics
        screenFilter = (try? c.decodeIfPresent(ScreenFilter.self, forKey: .screenFilter)) ?? d.screenFilter
        perConsoleFilter = (try? c.decodeIfPresent([String: ScreenFilter].self, forKey: .perConsoleFilter)) ?? d.perConsoleFilter
        hotkeysEnabled = try c.decodeIfPresent(Bool.self, forKey: .hotkeysEnabled) ?? d.hotkeysEnabled
        saveScreenshotsToPhotos = try c.decodeIfPresent(Bool.self, forKey: .saveScreenshotsToPhotos) ?? d.saveScreenshotsToPhotos
        selectedSkin = try c.decodeIfPresent([String: String].self, forKey: .selectedSkin) ?? d.selectedSkin
        controllerScreenAtTop = try c.decodeIfPresent(Bool.self, forKey: .controllerScreenAtTop) ?? d.controllerScreenAtTop
    }
}

@MainActor
@Observable
public final class GameplaySettingsStore {
    public static let shared = GameplaySettingsStore()

    public static let speedChoices: [Double] = [1.5, 2, 3, 4, 8]

    public var prefs: GameplayPrefs {
        didSet {
            guard prefs != oldValue else { return }
            persist()
        }
    }

    @ObservationIgnored
    private let fileURL: URL

    private init() {
        StorageLayout.ensurePersistentDirectoriesExist()
        fileURL = StorageLayout.appDataDirectory.appendingPathComponent("gameplay_settings.json")
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(GameplayPrefs.self, from: data) {
            prefs = decoded
        } else {
            prefs = GameplayPrefs()
        }
    }

    public func fastForwardSpeed(for gameID: String) -> Double {
        prefs.perGameSpeed[gameID] ?? prefs.fastForwardSpeed
    }

    public func setFastForwardSpeed(_ speed: Double, for gameID: String) {
        prefs.perGameSpeed[gameID] = speed
    }

    public func screenFilter(for console: ConsoleID) -> ScreenFilter {
        prefs.perConsoleFilter[console.rawValue] ?? prefs.screenFilter
    }

    public func setScreenFilter(_ filter: ScreenFilter, for console: ConsoleID) {
        prefs.perConsoleFilter[console.rawValue] = filter
    }

    /// Replaces everything (backup restore).
    public func replace(with newPrefs: GameplayPrefs) {
        prefs = newPrefs
    }

    public var storageURL: URL { fileURL }

    private func persist() {
        if let data = try? JSONEncoder().encode(prefs) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
