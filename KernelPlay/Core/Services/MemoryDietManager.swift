import Foundation
import Observation
import UIKit

/// Extreme RAM Diet Manager designed for 6 GB iPhones (iPhone 14 Pro, ~4 GB Jetsam ceiling).
/// Immediately purges UI artwork caches, ColorExtractor caches, and `URLCache.shared`, and pauses
/// heavy SwiftUI backdrop effects right before launching a game and on system memory warnings.
@MainActor
@Observable
public final class MemoryDietManager {
    public static let shared = MemoryDietManager()

    public private(set) var isHeavyUIEffectsPaused: Bool = false
    public private(set) var memoryWarningCount: Int = 0
    public private(set) var lastPurgeAt: Date?
    public private(set) var lastMeasuredFootprintBytes: UInt64 = kp_get_process_memory_footprint()

    private weak var activeStreamVFS: (any StreamVFSProtocol)?
    private var memoryWarningObserver: NSObjectProtocol?

    private init() {
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.handleSystemMemoryWarning()
            }
        }
    }

    public func registerActiveVFS(_ vfs: (any StreamVFSProtocol)?) {
        activeStreamVFS = vfs
    }

    /// Invoked immediately when tapping `▶ Jugar` before loading any emulation core.
    public func engageGameDietMode(for vfs: (any StreamVFSProtocol)? = nil) async {
        if let vfs {
            activeStreamVFS = vfs
        }
        isHeavyUIEffectsPaused = true
        await purgeTransientCaches()
    }

    /// Invoked when exiting the game session back to Kernel UI.
    public func disengageGameDietMode() {
        activeStreamVFS = nil
        isHeavyUIEffectsPaused = false
        lastMeasuredFootprintBytes = kp_get_process_memory_footprint()
    }

    public func handleSystemMemoryWarning() async {
        memoryWarningCount += 1
        await purgeTransientCaches()
        await activeStreamVFS?.handleMemoryWarning()
    }

    public func purgeTransientCaches() async {
        URLCache.shared.removeAllCachedResponses()
        ArtworkImageLoader.shared.purgeMemoryCache()
        await ColorExtractor.shared.purgeMemoryCache()
        lastPurgeAt = .now
        lastMeasuredFootprintBytes = kp_get_process_memory_footprint()
    }
}
