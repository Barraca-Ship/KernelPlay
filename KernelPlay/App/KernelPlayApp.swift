import SwiftUI
import UIKit

@main
struct KernelPlayApp: App {
    @State private var catalogService = CatalogService.shared
    @State private var collectionStore = CollectionStore.shared
    @State private var systemFilesManager = SystemFilesManager.shared
    @State private var jitDetector = JITDetector.shared
    @State private var settingsStore = AppSettingsStore.shared
    @State private var coreLifecycleManager = CoreLifecycleManager.shared
    @State private var memoryDietManager = MemoryDietManager.shared
    @State private var playHistoryStore = PlayHistoryStore.shared
    @State private var milestoneEngine = MilestoneEngine.shared
    @State private var retroAchievements = RetroAchievementsAccount.shared

    init() {
        StorageLayout.ensurePersistentDirectoriesExist()
        // Crash-recovery purge: wipe any leftover streaming blocks so 0 bytes of ROMs remain at rest.
        _ = StorageLayout.purgeAllResidualStreamCaches()
    }

    var body: some Scene {
        WindowGroup {
            MainTabView()
                .environment(catalogService)
                .environment(collectionStore)
                .environment(systemFilesManager)
                .environment(jitDetector)
                .environment(settingsStore)
                .environment(coreLifecycleManager)
                .environment(memoryDietManager)
                .environment(playHistoryStore)
                .environment(milestoneEngine)
                .environment(retroAchievements)
                .task { await retroAchievements.refresh() }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)) { _ in
                    playHistoryStore.endSession()
                    _ = StorageLayout.purgeAllResidualStreamCaches()
                }
        }
    }
}
