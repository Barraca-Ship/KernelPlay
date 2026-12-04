import CoreSpotlight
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
    @Environment(\.scenePhase) private var scenePhase
    @UIApplicationDelegateAdaptor(KernelPlayAppDelegate.self) private var appDelegate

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
                // "Open in…", AirDrop and Files share sheet hand ROMs/zips to the app.
                .onOpenURL { url in
                    guard url.isFileURL else { return }
                    if url.pathExtension.lowercased() == "deltaskin" {
                        _ = try? SkinStore.shared.importSkin(from: url)
                        return
                    }
                    if url.pathExtension.lowercased() == AchievementPack.fileExtension {
                        if (try? AchievementPackStore.shared.importPack(from: url)) != nil {
                            LocalAchievementsRuntime.shared.reloadPacks()
                        }
                        return
                    }
                    Task { await LocalLibrary.shared.importFiles([url]) }
                }
                // Spotlight results and Handoff open the game straight away.
                .onContinueUserActivity(CSSearchableItemActionType) { activity in
                    QuickLaunchCenter.shared.handle(activity: activity)
                }
                .onContinueUserActivity(QuickLaunchCenter.playActivityType) { activity in
                    QuickLaunchCenter.shared.handle(activity: activity)
                }
                // Picks up games copied via Finder/iTunes or the Files app while we were away.
                .onChange(of: scenePhase, initial: true) { _, phase in
                    if phase == .active {
                        Task { await LocalLibrary.shared.rescan() }
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)) { _ in
                    playHistoryStore.endSession()
                    _ = StorageLayout.purgeAllResidualStreamCaches()
                }
        }
    }
}
