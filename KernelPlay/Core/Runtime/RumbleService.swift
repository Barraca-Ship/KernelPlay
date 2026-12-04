import CoreHaptics
import Foundation
import GameController

/// Game vibration: forwards the core's rumble requests to each player's controller motors
/// (DualShock / DualSense / Xbox / MFi with haptics) and, for player 1 without a controller,
/// to the iPhone's Taptic Engine.
public final class RumbleService: @unchecked Sendable {
    /// Light tap when a touch button is pressed (setting "Vibración al tocar").
    nonisolated(unsafe) public static var touchHapticsEnabled = true

    private struct Motor {
        let engine: CHHapticEngine
        var player: CHHapticAdvancedPatternPlayer?
    }

    private let queue = DispatchQueue(label: "com.kernelplay.rumble", qos: .userInteractive)
    private let phoneFallback: Bool
    private var strong = [UInt16](repeating: 0, count: ControllerInputManager.maxPlayers)
    private var weak = [UInt16](repeating: 0, count: ControllerInputManager.maxPlayers)
    private var lastIntensity = [Float](repeating: 0, count: ControllerInputManager.maxPlayers)
    private var motors: [Int: Motor] = [:]
    private var unavailablePorts: Set<Int> = []
    private var observers: [NSObjectProtocol] = []

    public init(phoneFallback: Bool) {
        self.phoneFallback = phoneFallback
        let center = NotificationCenter.default
        for name in [Notification.Name.GCControllerDidConnect, .GCControllerDidDisconnect] {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.queue.async { self?.resetMotorsLocked() }
            })
        }
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Called on the emulation thread. `effect` 0 = strong motor, 1 = weak motor.
    public func handle(port: UInt32, effect: UInt32, strength: UInt16) {
        let slot = Int(port)
        guard slot < ControllerInputManager.maxPlayers else { return }
        queue.async { [self] in
            if effect == 0 { strong[slot] = strength } else { weak[slot] = strength }
            applyLocked(slot)
        }
    }

    public func stopAll() {
        queue.async { [self] in
            strong = strong.map { _ in 0 }
            weak = weak.map { _ in 0 }
            resetMotorsLocked()
        }
    }

    private func resetMotorsLocked() {
        for (_, motor) in motors {
            try? motor.player?.stop(atTime: CHHapticTimeImmediate)
            motor.engine.stop(completionHandler: nil)
        }
        motors.removeAll()
        unavailablePorts.removeAll()
        lastIntensity = lastIntensity.map { _ in 0 }
    }

    private func applyLocked(_ slot: Int) {
        let intensity = max(Float(strong[slot]) / 65535, Float(weak[slot]) / 65535 * 0.6)
        // Cores resend the same value every frame: only act on real changes.
        guard abs(intensity - lastIntensity[slot]) > 0.03 || (intensity == 0) != (lastIntensity[slot] == 0) else { return }
        lastIntensity[slot] = intensity

        guard var motor = motorLocked(for: slot) else { return }
        if intensity < 0.03 {
            try? motor.player?.stop(atTime: CHHapticTimeImmediate)
            motor.player = nil
            motors[slot] = motor
            return
        }
        do {
            if motor.player == nil {
                let event = CHHapticEvent(
                    eventType: .hapticContinuous,
                    parameters: [
                        CHHapticEventParameter(parameterID: .hapticIntensity, value: 1),
                        CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.25)
                    ],
                    relativeTime: 0,
                    duration: 30
                )
                let player = try motor.engine.makeAdvancedPlayer(with: CHHapticPattern(events: [event], parameters: []))
                player.loopEnabled = true
                try motor.engine.start()
                try player.start(atTime: CHHapticTimeImmediate)
                motor.player = player
                motors[slot] = motor
            }
            try motor.player?.sendParameters(
                [CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: intensity, relativeTime: 0)],
                atTime: CHHapticTimeImmediate
            )
        } catch {
            motors[slot] = nil
        }
    }

    private func motorLocked(for slot: Int) -> Motor? {
        if let motor = motors[slot] { return motor }
        guard !unavailablePorts.contains(slot) else { return nil }

        var engine: CHHapticEngine?
        let slots = ControllerInputManager.playerSlots(GCController.controllers())
        if slot < slots.count, let controller = slots[slot] {
            engine = controller.haptics?.createEngine(withLocality: .default)
        } else if slot == 0, phoneFallback, CHHapticEngine.capabilitiesForHardware().supportsHaptics {
            engine = try? CHHapticEngine()
        }
        guard let engine else {
            unavailablePorts.insert(slot)
            return nil
        }
        engine.playsHapticsOnly = true
        engine.isAutoShutdownEnabled = true
        engine.resetHandler = { [weak self] in
            self?.queue.async { self?.motors[slot] = nil }
        }
        let motor = Motor(engine: engine, player: nil)
        motors[slot] = motor
        return motor
    }
}
