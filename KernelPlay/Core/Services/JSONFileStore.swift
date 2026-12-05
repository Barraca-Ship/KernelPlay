import Foundation
import os

/// Reads and writes the app's JSON data files without losing user data to a decoding error.
///
/// Before this helper every store did `try? decode` and, on failure, started empty; the next
/// save then overwrote the unreadable file, so one damaged file (or a model change that an
/// older file no longer matches) silently wiped the library, collections, history… Now a file
/// that exists but cannot be decoded is moved aside as `<name>.corrupt-<timestamp>` first, so
/// its contents can still be recovered.
enum JSONFileStore {
    private static let log = Logger(subsystem: "com.kernelplay.app", category: "persistence")
    /// Quarantined copies kept per file; older ones are deleted.
    private static let maxQuarantinedCopies = 3

    /// Decodes the file at `url`. Returns nil when the file does not exist, cannot be read or
    /// cannot be decoded; in the last case the file is quarantined before returning.
    static func load<T: Decodable>(_ type: T.Type, from url: URL, decoder: JSONDecoder = JSONDecoder()) -> T? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            if FileManager.default.fileExists(atPath: url.path) {
                log.error("Could not read \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
            return nil
        }
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            log.error("Could not decode \(url.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)")
            quarantine(url)
            return nil
        }
    }

    /// Encodes `value` and writes it atomically. Returns false (and logs) on failure.
    @discardableResult
    static func save<T: Encodable>(_ value: T, to url: URL, encoder: JSONEncoder = JSONEncoder()) -> Bool {
        do {
            let data = try encoder.encode(value)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            log.error("Could not save \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Moves an undecodable file aside so the next save cannot overwrite it.
    static func quarantine(_ url: URL) {
        let fm = FileManager.default
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let prefix = url.lastPathComponent + ".corrupt-"
        let target = url.deletingLastPathComponent()
            .appendingPathComponent(prefix + formatter.string(from: Date()))
        do {
            if fm.fileExists(atPath: target.path) {
                try fm.removeItem(at: target)
            }
            try fm.moveItem(at: url, to: target)
            log.error("Quarantined \(url.lastPathComponent, privacy: .public) as \(target.lastPathComponent, privacy: .public)")
        } catch {
            log.error("Could not quarantine \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return
        }

        // Keep only the newest copies (the timestamp suffix sorts chronologically).
        let siblings = (try? fm.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []
        let copies = siblings.filter { $0.hasPrefix(prefix) }.sorted()
        for name in copies.dropLast(maxQuarantinedCopies) {
            try? fm.removeItem(at: url.deletingLastPathComponent().appendingPathComponent(name))
        }
    }
}
