import Foundation
import Observation
import ReplayKit
import SwiftUI
import UIKit

/// In-game extras of one play session: fast-forward, rewind, save-state slots with thumbnails,
/// autosave, screenshots, video recording, controller shortcuts, rumble, cheats and screen filter.
/// Lives as long as `GameSessionView`; `attach` runs once the core is running, `detach` on exit.
@MainActor
@Observable
final class GameplaySession {
    let game: Game

    private(set) var isAttached = false
    private(set) var fastForwardActive = false
    private(set) var rewindActive = false
    private(set) var isRecording = false
    private(set) var hardcore = false
    /// Short message shown over the game ("Guardado rápido", "Captura guardada"…).
    private(set) var toast: String?

    /// Asked to open the pause menu (controller shortcut).
    @ObservationIgnored var onMenuRequest: (() -> Void)?

    @ObservationIgnored private weak var core: LibretroCoreAdapter?
    @ObservationIgnored private var rumble: RumbleService?
    @ObservationIgnored private var autosaveTask: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var isSavingState = false
    @ObservationIgnored private var backgroundObserver: NSObjectProtocol?
    private static let idleTimerReason = "gameplay"

    /// Two-player LAN netplay (host = player 1, guest = player 2).
    let netplay: NetplayController

    init(game: Game) {
        self.game = game
        self.netplay = NetplayController(game: game)
    }

    private var prefs: GameplayPrefs { GameplaySettingsStore.shared.prefs }

    var supportsExtras: Bool { core?.supportsExtras ?? false }
    var canUseRewind: Bool { supportsExtras && !hardcore && prefs.rewindEnabled && !netplay.isActive }
    var canUseStates: Bool { core != nil && !hardcore && !netplay.isActive }
    var fastForwardSpeed: Double { GameplaySettingsStore.shared.fastForwardSpeed(for: game.id) }

    // MARK: - Lifecycle

    /// Global switches that must be set before the core starts (audio session, touch haptics).
    static func applyPreLaunchSettings() {
        let prefs = GameplaySettingsStore.shared.prefs
        CoreAudioOutput.mixWithOthers = prefs.mixAudioWithOthers
        RumbleService.touchHapticsEnabled = prefs.touchHaptics
    }

    func attach(core: LibretroCoreAdapter, hardcore: Bool) {
        self.core = core
        self.hardcore = hardcore
        isAttached = true
        fastForwardActive = false
        rewindActive = false
        SaveStateManager.prepare(console: game.console, gameID: game.id)
        netplay.core = core
        netplay.onActiveChange = { [weak self] active in self?.netplayChanged(active) }

        let prefs = self.prefs
        core.renderer.setScreenFilter(GameplaySettingsStore.shared.screenFilter(for: game.console))
        core.inputManager.setButtonMap(ControllerMappingStore.shared.map(for: game.console))
        core.inputManager.setHotkeys(enabled: prefs.hotkeysEnabled) { [weak self] hotkey, pressed in
            self?.handleHotkey(hotkey, pressed: pressed)
        }

        if core.supportsExtras {
            core.setSpeed(1)
            core.setRewindEnabled(!hardcore && prefs.rewindEnabled, bufferMB: UInt32(max(prefs.rewindBufferMB, 8)))
            core.setRunAhead(frames: UInt32(max(0, min(prefs.runAheadFrames, 4))))
            applyCheats()
            if prefs.rumbleEnabled {
                let service = RumbleService(phoneFallback: prefs.phoneRumbleFallback)
                rumble = service
                core.setRumbleHandler(Self.makeRumbleHandler(service))
            }
        }
        startAutosave()
        // Playing with a controller never touches the screen: keep it from dimming and locking.
        IdleTimerGuard.hold(Self.idleTimerReason)
        observeBackground()
    }

    /// Writes the auto state when the app moves to the background, so a later termination by
    /// iOS does not lose the progress made since the last periodic autosave.
    private func observeBackground() {
        if let backgroundObserver {
            NotificationCenter.default.removeObserver(backgroundObserver)
        }
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isAttached, self.prefs.autosaveEnabled, !self.hardcore else { return }
                BackgroundWork.run("KernelPlay.AutoState") { [weak self] in
                    await self?.writeState(.auto, silent: true)
                }
            }
        }
    }

    /// Autosaves (if enabled) and releases everything. Call before the core is unloaded.
    func detach() async {
        guard isAttached else { return }
        isAttached = false
        IdleTimerGuard.release(Self.idleTimerReason)
        if let backgroundObserver {
            NotificationCenter.default.removeObserver(backgroundObserver)
            self.backgroundObserver = nil
        }
        // Unblocks the emulation thread if it is waiting for the other player's input.
        netplay.stop()
        netplay.onActiveChange = nil
        netplay.core = nil
        autosaveTask?.cancel()
        autosaveTask = nil
        if isRecording {
            await stopRecording()
        }
        if let core {
            core.inputManager.setHotkeys(enabled: false, handler: nil)
            if core.supportsExtras {
                core.setRumbleHandler(nil)
                core.setRewinding(false)
                core.setSpeed(1)
            }
            if prefs.autosaveEnabled, !hardcore {
                await writeState(.auto, silent: true)
            }
        }
        rumble?.stopAll()
        rumble = nil
        core = nil
        fastForwardActive = false
        rewindActive = false
    }

    private nonisolated static func makeRumbleHandler(_ service: RumbleService) -> (UInt32, UInt32, UInt16) -> Void {
        { port, effect, strength in service.handle(port: port, effect: effect, strength: strength) }
    }

    // MARK: - Speed & rewind

    func toggleFastForward() {
        setFastForward(!fastForwardActive)
    }

    func setFastForward(_ active: Bool) {
        guard let core, core.supportsExtras, !netplay.isActive || !active else { return }
        fastForwardActive = active
        core.setSpeed(active ? fastForwardSpeed : 1)
        showToast(active ? "Avance rápido ×\(Self.speedLabel(fastForwardSpeed))" : nil)
    }

    func setFastForwardSpeed(_ speed: Double) {
        GameplaySettingsStore.shared.setFastForwardSpeed(speed, for: game.id)
        if fastForwardActive {
            core?.setSpeed(speed)
        }
    }

    func setRewinding(_ active: Bool) {
        guard canUseRewind, let core else { return }
        guard active != rewindActive else { return }
        rewindActive = active
        core.setRewinding(active)
    }

    /// Netplay needs both devices to run identical frames: no rewind, run-ahead or speed changes.
    private func netplayChanged(_ active: Bool) {
        guard let core, core.supportsExtras else { return }
        if active {
            fastForwardActive = false
            rewindActive = false
            core.setRewinding(false)
            core.setSpeed(1)
            core.setRewindEnabled(false)
            core.setRunAhead(frames: 0)
            showToast("Jugando en red local")
        } else {
            let prefs = self.prefs
            core.setRewindEnabled(!hardcore && prefs.rewindEnabled, bufferMB: UInt32(max(prefs.rewindBufferMB, 8)))
            core.setRunAhead(frames: UInt32(max(0, min(prefs.runAheadFrames, 4))))
            showToast("Juego en red terminado")
        }
    }

    static func speedLabel(_ speed: Double) -> String {
        speed == speed.rounded() ? String(Int(speed)) : String(format: "%.1f", speed)
    }

    // MARK: - Save states

    func entries() -> [SaveStateEntry] {
        SaveStateManager.entries(console: game.console, gameID: game.id)
    }

    @discardableResult
    func save(to slot: SaveSlot) async -> Bool {
        await writeState(slot, silent: false)
    }

    @discardableResult
    func load(from slot: SaveSlot) async -> Bool {
        guard canUseStates, let core else {
            showToast(netplay.isActive ? "No disponible jugando en red" : "Estados desactivados en modo hardcore")
            return false
        }
        let url = SaveStateManager.stateURL(slot, console: game.console, gameID: game.id)
        guard FileManager.default.fileExists(atPath: url.path) else {
            showToast("\(slot.title): vacío")
            return false
        }
        do {
            try await core.loadState(from: url)
            LocalAchievementsRuntime.shared.didRestoreState()
            showToast("\(slot.title) cargado")
            return true
        } catch {
            showToast(error.localizedDescription)
            return false
        }
    }

    func delete(_ slot: SaveSlot) {
        SaveStateManager.delete(slot, console: game.console, gameID: game.id)
    }

    @discardableResult
    private func writeState(_ slot: SaveSlot, silent: Bool) async -> Bool {
        guard canUseStates, let core, !isSavingState else {
            if !silent, hardcore { showToast("Estados desactivados en modo hardcore") }
            return false
        }
        isSavingState = true
        defer { isSavingState = false }
        let url = SaveStateManager.stateURL(slot, console: game.console, gameID: game.id)
        let thumbnail = core.renderer.captureCurrentFrame()
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try await core.saveState(to: url)
            SaveStateManager.writeThumbnail(thumbnail, slot: slot, console: game.console, gameID: game.id)
            if !silent { showToast("\(slot.title) guardado") }
            return true
        } catch {
            if !silent { showToast(error.localizedDescription) }
            return false
        }
    }

    private func startAutosave() {
        autosaveTask?.cancel()
        let prefs = self.prefs
        guard prefs.autosaveEnabled, !hardcore else { return }
        let minutes = max(1, prefs.autosaveIntervalMinutes)
        autosaveTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Double(minutes) * 60))
                guard !Task.isCancelled, let self else { break }
                if self.core?.lifecycleState == .running {
                    await self.writeState(.auto, silent: true)
                }
            }
        }
    }

    // MARK: - Cheats

    @discardableResult
    func applyCheats() -> Int {
        guard let core, core.supportsExtras else { return 0 }
        let codes = hardcore ? [] : CheatStore.shared.activeCodes(console: game.console, gameID: game.id)
        core.applyCheats(codes)
        return codes.count
    }

    // MARK: - Screen filter

    func setScreenFilter(_ filter: ScreenFilter) {
        GameplaySettingsStore.shared.setScreenFilter(filter, for: game.console)
        core?.renderer.setScreenFilter(filter)
    }

    // MARK: - Screenshots & recording

    func takeScreenshot() async {
        guard let image = core?.renderer.captureCurrentFrame() else {
            showToast("No se pudo capturar la pantalla")
            return
        }
        let outcome = await ScreenshotService.save(
            image,
            console: game.console,
            title: game.title,
            toPhotos: prefs.saveScreenshotsToPhotos
        )
        switch outcome {
        case .savedToPhotos: showToast("Captura guardada en Fotos")
        case .savedToFiles: showToast("Captura guardada en Archivos › Screenshots")
        case .failed: showToast("No se pudo guardar la captura")
        }
    }

    var canRecord: Bool { RPScreenRecorder.shared().isAvailable }

    func toggleRecording() async {
        if isRecording {
            await stopRecording()
        } else {
            await startRecording()
        }
    }

    private func startRecording() async {
        let recorder = RPScreenRecorder.shared()
        guard recorder.isAvailable else {
            showToast("La grabación no está disponible ahora")
            return
        }
        recorder.isMicrophoneEnabled = false
        do {
            try await recorder.startRecording()
            isRecording = true
            showToast("Grabando vídeo…")
        } catch {
            showToast("No se pudo grabar: \(error.localizedDescription)")
        }
    }

    private func stopRecording() async {
        let recorder = RPScreenRecorder.shared()
        isRecording = false
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("kernelplay_\(UUID().uuidString).mp4")
        do {
            try await recorder.stopRecording(withOutput: url)
        } catch {
            showToast("No se pudo guardar el vídeo")
            return
        }
        let dir = ScreenshotService.rootDirectory.appendingPathComponent(game.console.rawValue, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let keep = dir.appendingPathComponent("video_\(formatter.string(from: Date())).mp4")
        try? FileManager.default.copyItem(at: url, to: keep)
        let toPhotos = prefs.saveScreenshotsToPhotos ? await ScreenshotService.saveVideoToPhotos(url) : false
        try? FileManager.default.removeItem(at: url)
        showToast(toPhotos ? "Vídeo guardado en Fotos" : "Vídeo guardado en Archivos › Screenshots")
    }

    // MARK: - Controller shortcuts

    private func handleHotkey(_ hotkey: ControllerHotkey, pressed: Bool) {
        switch hotkey {
        case .fastForward:
            setFastForward(pressed)
        case .rewind:
            setRewinding(pressed)
        case .quickSave:
            if pressed { Task { await save(to: .quick) } }
        case .quickLoad:
            if pressed { Task { await load(from: .quick) } }
        case .screenshot:
            if pressed { Task { await takeScreenshot() } }
        case .menu:
            if pressed { onMenuRequest?() }
        }
    }

    // MARK: - Toast

    func showToast(_ message: String?) {
        toastTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) { toast = message }
        guard message != nil else { return }
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) { self?.toast = nil }
        }
    }
}
