import Foundation

/// Enforces strict filesystem separation on iOS:
/// - Ephemeral ROM blocks live strictly inside `Library/Caches/CloudStreamCache/<gameId>/` (0 bytes at rest).
/// - Persistent user saves, save states, legal keys/BIOS, shader caches, and lightweight cover thumbnails
///   live outside the circular cache so they are NEVER wiped when closing a game.
public enum StorageLayout {
    private static var fileManager: FileManager { .default }

    public static var libraryCachesRoot: URL {
        fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    }

    public static var documentsRoot: URL {
        fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    public static var applicationSupportRoot: URL {
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    // MARK: - Ephemeral Streaming Cache (Purged to 0 bytes on exit / crash sweep)

    public static var cloudStreamCacheRoot: URL {
        libraryCachesRoot.appendingPathComponent("CloudStreamCache", isDirectory: true)
    }

    public static func gameStreamCacheDirectory(gameID: String) -> URL {
        let sanitized = sanitizePathComponent(gameID)
        return cloudStreamCacheRoot.appendingPathComponent(sanitized, isDirectory: true)
    }

    // MARK: - Persistent User Data (Protected from Circular Cache Eviction & Purge)

    public static func savesDirectory(console: ConsoleID, gameID: String) -> URL {
        documentsRoot
            .appendingPathComponent("Saves", isDirectory: true)
            .appendingPathComponent(console.rawValue, isDirectory: true)
            .appendingPathComponent(sanitizePathComponent(gameID), isDirectory: true)
    }

    public static func systemFilesDirectory(console: ConsoleID) -> URL {
        documentsRoot
            .appendingPathComponent("SystemFiles", isDirectory: true)
            .appendingPathComponent(console.rawValue, isDirectory: true)
    }

    public static func shaderCacheDirectory(console: ConsoleID, gameID: String) -> URL {
        applicationSupportRoot
            .appendingPathComponent("ShaderCache", isDirectory: true)
            .appendingPathComponent(console.rawValue, isDirectory: true)
            .appendingPathComponent(sanitizePathComponent(gameID), isDirectory: true)
    }

    public static var artworkCacheDirectory: URL {
        applicationSupportRoot.appendingPathComponent("ArtworkCache", isDirectory: true)
    }

    public static var catalogCacheDirectory: URL {
        documentsRoot.appendingPathComponent("CatalogCache", isDirectory: true)
    }

    public static var appDataDirectory: URL {
        applicationSupportRoot.appendingPathComponent("KernelPlayData", isDirectory: true)
    }

    // MARK: - Helpers & Lifecycle Purge

    public static func ensurePersistentDirectoriesExist() {
        let dirs = [
            cloudStreamCacheRoot,
            documentsRoot.appendingPathComponent("Saves", isDirectory: true),
            documentsRoot.appendingPathComponent("SystemFiles", isDirectory: true),
            documentsRoot.appendingPathComponent("System", isDirectory: true),
            catalogCacheDirectory,
            applicationSupportRoot.appendingPathComponent("ShaderCache", isDirectory: true),
            artworkCacheDirectory,
            appDataDirectory
        ]
        for dir in dirs {
            try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    /// Removes `Library/Caches/CloudStreamCache/<gameId>/` immediately upon leaving a game.
    public static func purgeGameStreamCache(gameID: String) {
        let dir = gameStreamCacheDirectory(gameID: gameID)
        if fileManager.fileExists(atPath: dir.path) {
            try? fileManager.removeItem(at: dir)
        }
    }

    /// Runs at app startup to eliminate any residual streaming cache blocks left after an unexpected crash.
    /// Returns the total bytes reclaimed.
    @discardableResult
    public static func purgeAllResidualStreamCaches() -> Int64 {
        let root = cloudStreamCacheRoot
        guard fileManager.fileExists(atPath: root.path) else {
            try? fileManager.createDirectory(at: root, withIntermediateDirectories: true)
            return 0
        }

        let reclaimed = directorySizeBytes(at: root)
        try? fileManager.removeItem(at: root)
        try? fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        return reclaimed
    }

    public static func currentStreamCacheBytes() -> Int64 {
        directorySizeBytes(at: cloudStreamCacheRoot)
    }

    public static func directorySizeBytes(at url: URL) -> Int64 {
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileAllocatedSizeKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileAllocatedSizeKey, .fileSizeKey]),
                  values.isRegularFile == true else {
                continue
            }
            total += Int64(values.fileAllocatedSize ?? values.fileSize ?? 0)
        }
        return total
    }

    private static func sanitizePathComponent(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let mapped = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let result = String(mapped)
        return result.isEmpty ? "unknown" : result
    }
}
