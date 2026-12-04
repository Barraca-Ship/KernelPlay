import Foundation
import UIKit

/// Save-state slots of a game: quick slot, rolling autosave and 9 numbered slots, each with a
/// thumbnail. Files live in `Saves/<console>/<game>/States/` (part of the save backups).
public enum SaveSlot: Hashable, Identifiable, Sendable {
    case quick
    case auto
    case numbered(Int)

    public static let numberedCount = 9
    public static var all: [SaveSlot] { [.quick, .auto] + (1...numberedCount).map { .numbered($0) } }

    public var id: String {
        switch self {
        case .quick: return "quick"
        case .auto: return "auto"
        case .numbered(let n): return "\(n)"
        }
    }

    public var title: String {
        switch self {
        case .quick: return "Guardado rápido"
        case .auto: return "Autoguardado"
        case .numbered(let n): return "Ranura \(n)"
        }
    }

    public var systemImage: String {
        switch self {
        case .quick: return "bolt.fill"
        case .auto: return "clock.arrow.circlepath"
        case .numbered: return "square.stack.3d.up.fill"
        }
    }
}

public struct SaveStateEntry: Identifiable, Sendable {
    public let slot: SaveSlot
    public let stateURL: URL
    public let thumbnailURL: URL
    public let date: Date?

    public var id: String { slot.id }
    public var exists: Bool { date != nil }
}

public enum SaveStateManager {
    public static func directory(console: ConsoleID, gameID: String) -> URL {
        StorageLayout.savesDirectory(console: console, gameID: gameID)
            .appendingPathComponent("States", isDirectory: true)
    }

    public static func stateURL(_ slot: SaveSlot, console: ConsoleID, gameID: String) -> URL {
        directory(console: console, gameID: gameID).appendingPathComponent("\(slot.id).state")
    }

    public static func thumbnailURL(_ slot: SaveSlot, console: ConsoleID, gameID: String) -> URL {
        directory(console: console, gameID: gameID).appendingPathComponent("\(slot.id).jpg")
    }

    /// Creates the folder and moves the old single-slot file (`state_slot1.state`) into slot 1.
    public static func prepare(console: ConsoleID, gameID: String) {
        let fm = FileManager.default
        let dir = directory(console: console, gameID: gameID)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let legacy = StorageLayout.savesDirectory(console: console, gameID: gameID)
            .appendingPathComponent("state_slot1.state")
        let slot1 = stateURL(.numbered(1), console: console, gameID: gameID)
        if fm.fileExists(atPath: legacy.path), !fm.fileExists(atPath: slot1.path) {
            try? fm.moveItem(at: legacy, to: slot1)
        }
    }

    public static func entries(console: ConsoleID, gameID: String) -> [SaveStateEntry] {
        prepare(console: console, gameID: gameID)
        return SaveSlot.all.map { entry($0, console: console, gameID: gameID) }
    }

    public static func entry(_ slot: SaveSlot, console: ConsoleID, gameID: String) -> SaveStateEntry {
        let url = stateURL(slot, console: console, gameID: gameID)
        let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        return SaveStateEntry(
            slot: slot,
            stateURL: url,
            thumbnailURL: thumbnailURL(slot, console: console, gameID: gameID),
            date: FileManager.default.fileExists(atPath: url.path) ? date : nil
        )
    }

    /// Most recent existing state of the game (used by "Continuar").
    public static func latest(console: ConsoleID, gameID: String) -> SaveStateEntry? {
        entries(console: console, gameID: gameID)
            .filter(\.exists)
            .max { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
    }

    public static func writeThumbnail(_ image: UIImage?, slot: SaveSlot, console: ConsoleID, gameID: String) {
        let url = thumbnailURL(slot, console: console, gameID: gameID)
        guard let image else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let maxWidth: CGFloat = 360
        let scale = min(1, maxWidth / max(image.size.width, 1))
        let size = CGSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let thumb = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        try? thumb.jpegData(compressionQuality: 0.75)?.write(to: url, options: .atomic)
    }

    public static func delete(_ slot: SaveSlot, console: ConsoleID, gameID: String) {
        try? FileManager.default.removeItem(at: stateURL(slot, console: console, gameID: gameID))
        try? FileManager.default.removeItem(at: thumbnailURL(slot, console: console, gameID: gameID))
    }
}
