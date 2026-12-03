import Foundation
import GameController
import Observation

@MainActor
@Observable
public final class ControllerConnectionMonitor {
    public private(set) var hasPhysicalController: Bool = !GCController.controllers().isEmpty

    @ObservationIgnored
    private var observers: [NSObjectProtocol] = []

    public init() {
        refreshConnectionState()
        let center = NotificationCenter.default
        observers.append(
            center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refreshConnectionState() }
            }
        )
        observers.append(
            center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refreshConnectionState() }
            }
        )
    }

    deinit {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    public func refreshConnectionState() {
        hasPhysicalController = !GCController.controllers().isEmpty
    }
}

public final class ControllerInputManager: @unchecked Sendable {
    private let lock = NSLock()
    private var virtualPressedMask: UInt32 = 0
    private var physicalPressedMask: UInt32 = 0
    private var virtualLeftX: Int16 = 0
    private var virtualLeftY: Int16 = 0
    private var physicalLeftX: Int16 = 0
    private var physicalLeftY: Int16 = 0
    private var physicalRightX: Int16 = 0
    private var physicalRightY: Int16 = 0
    private var pointerPressed: Bool = false
    private var pointerX: Int16 = 0
    private var pointerY: Int16 = 0

    // RetroPad joypad IDs from libretro.h
    private static let retroBitB: UInt32 = 1 << 0
    private static let retroBitY: UInt32 = 1 << 1
    private static let retroBitSelect: UInt32 = 1 << 2
    private static let retroBitStart: UInt32 = 1 << 3
    private static let retroBitUp: UInt32 = 1 << 4
    private static let retroBitDown: UInt32 = 1 << 5
    private static let retroBitLeft: UInt32 = 1 << 6
    private static let retroBitRight: UInt32 = 1 << 7
    private static let retroBitA: UInt32 = 1 << 8
    private static let retroBitX: UInt32 = 1 << 9
    private static let retroBitL1: UInt32 = 1 << 10
    private static let retroBitR1: UInt32 = 1 << 11
    private static let retroBitL2: UInt32 = 1 << 12
    private static let retroBitR2: UInt32 = 1 << 13
    private static let retroBitL3: UInt32 = 1 << 14
    private static let retroBitR3: UInt32 = 1 << 15

    public init() {}

    public func handleVirtualInput(_ event: ControllerInputEvent) {
        lock.lock()
        defer { lock.unlock() }

        switch event {
        case .buttonChanged(let button, let pressed, _):
            let bit = Self.retroBitMask(for: button)
            if pressed {
                virtualPressedMask |= bit
            } else {
                virtualPressedMask &= ~bit
            }

        case .leftStickChanged(let x, let y):
            virtualLeftX = Self.clampAnalog(x)
            virtualLeftY = Self.clampAnalog(y)

        case .rightStickChanged:
            break

        case .pointerChanged(let pressed, let x, let y):
            pointerPressed = pressed
            pointerX = x
            pointerY = y
        }
    }

    public func pollPhysicalControllers() {
        var mask: UInt32 = 0
        var lx: Int16 = 0
        var ly: Int16 = 0
        var rx: Int16 = 0
        var ry: Int16 = 0

        if let pad = GCController.controllers().first(where: { $0.extendedGamepad != nil })?.extendedGamepad {
            // Positional RetroPad mapping: South->B(Cross), East->A(Circle), West->Y(Square), North->X(Triangle)
            if pad.buttonA.isPressed { mask |= Self.retroBitB }
            if pad.buttonB.isPressed { mask |= Self.retroBitA }
            if pad.buttonX.isPressed { mask |= Self.retroBitY }
            if pad.buttonY.isPressed { mask |= Self.retroBitX }

            if pad.leftShoulder.isPressed { mask |= Self.retroBitL1 }
            if pad.rightShoulder.isPressed { mask |= Self.retroBitR1 }
            if pad.leftTrigger.value > 0.25 { mask |= Self.retroBitL2 }
            if pad.rightTrigger.value > 0.25 { mask |= Self.retroBitR2 }
            if pad.leftThumbstickButton?.isPressed == true { mask |= Self.retroBitL3 }
            if pad.rightThumbstickButton?.isPressed == true { mask |= Self.retroBitR3 }

            if pad.buttonMenu.isPressed { mask |= Self.retroBitStart }
            if pad.buttonOptions?.isPressed == true { mask |= Self.retroBitSelect }

            if pad.dpad.up.isPressed || pad.leftThumbstick.yAxis.value > 0.35 { mask |= Self.retroBitUp }
            if pad.dpad.down.isPressed || pad.leftThumbstick.yAxis.value < -0.35 { mask |= Self.retroBitDown }
            if pad.dpad.left.isPressed || pad.leftThumbstick.xAxis.value < -0.35 { mask |= Self.retroBitLeft }
            if pad.dpad.right.isPressed || pad.leftThumbstick.xAxis.value > 0.35 { mask |= Self.retroBitRight }

            lx = Self.clampAnalog(pad.leftThumbstick.xAxis.value)
            ly = Self.clampAnalog(-pad.leftThumbstick.yAxis.value)
            rx = Self.clampAnalog(pad.rightThumbstick.xAxis.value)
            ry = Self.clampAnalog(-pad.rightThumbstick.yAxis.value)
        } else if let micro = GCController.controllers().first(where: { $0.microGamepad != nil })?.microGamepad {
            if micro.buttonA.isPressed { mask |= Self.retroBitB }
            if micro.buttonX.isPressed { mask |= Self.retroBitA }
            if micro.buttonMenu.isPressed { mask |= Self.retroBitStart }
            if micro.dpad.up.isPressed { mask |= Self.retroBitUp }
            if micro.dpad.down.isPressed { mask |= Self.retroBitDown }
            if micro.dpad.left.isPressed { mask |= Self.retroBitLeft }
            if micro.dpad.right.isPressed { mask |= Self.retroBitRight }
        }

        lock.lock()
        physicalPressedMask = mask
        physicalLeftX = lx
        physicalLeftY = ly
        physicalRightX = rx
        physicalRightY = ry
        lock.unlock()
    }

    public func readInputState(port: UInt32, device: UInt32, index: UInt32, id: UInt32) -> Int16 {
        guard port == 0 else { return 0 }

        lock.lock()
        let combinedMask = virtualPressedMask | physicalPressedMask
        let lx = physicalLeftX != 0 ? physicalLeftX : virtualLeftX
        let ly = physicalLeftY != 0 ? physicalLeftY : virtualLeftY
        let rx = physicalRightX
        let ry = physicalRightY
        let ptrPressed = pointerPressed
        let ptrX = pointerX
        let ptrY = pointerY
        lock.unlock()

        // Cores may query with a subclassed device id ((n << 8) | base, e.g. Dolphin's
        // Wiimote+Classic); the base type is the low byte (RETRO_DEVICE_MASK).
        switch device & 0xFF {
        case 1: // RETRO_DEVICE_JOYPAD
            if id == 256 { // RETRO_DEVICE_ID_JOYPAD_MASK
                return Int16(truncatingIfNeeded: combinedMask & 0xFFFF)
            }
            if id < 16 {
                return (combinedMask & (1 << id)) != 0 ? 1 : 0
            }
            return 0

        case 5: // RETRO_DEVICE_ANALOG
            switch (index, id) {
            case (0, 0): return lx
            case (0, 1): return ly
            case (1, 0): return rx
            case (1, 1): return ry
            default: return 0
            }

        case 6: // RETRO_DEVICE_POINTER
            guard index == 0 else { return 0 }
            switch id {
            case 0: return ptrPressed ? ptrX : 0 // RETRO_DEVICE_ID_POINTER_X
            case 1: return ptrPressed ? ptrY : 0 // RETRO_DEVICE_ID_POINTER_Y
            case 2: return ptrPressed ? 1 : 0    // RETRO_DEVICE_ID_POINTER_PRESSED
            default: return 0
            }

        default:
            return 0
        }
    }

    public func reset() {
        lock.lock()
        virtualPressedMask = 0
        physicalPressedMask = 0
        virtualLeftX = 0
        virtualLeftY = 0
        physicalLeftX = 0
        physicalLeftY = 0
        physicalRightX = 0
        physicalRightY = 0
        pointerPressed = false
        pointerX = 0
        pointerY = 0
        lock.unlock()
    }

    private static func clampAnalog(_ value: Float) -> Int16 {
        let scaled = Int((max(-1.0, min(1.0, value)) * 32767.0).rounded())
        return Int16(max(Int(Int16.min), min(Int(Int16.max), scaled)))
    }

    private static func retroBitMask(for button: ControllerButton) -> UInt32 {
        switch button {
        case .b: return retroBitB
        case .y: return retroBitY
        case .select: return retroBitSelect
        case .start: return retroBitStart
        case .dpadUp: return retroBitUp
        case .dpadDown: return retroBitDown
        case .dpadLeft: return retroBitLeft
        case .dpadRight: return retroBitRight
        case .a: return retroBitA
        case .x: return retroBitX
        case .l1: return retroBitL1
        case .r1: return retroBitR1
        case .l2: return retroBitL2
        case .r2: return retroBitR2
        case .l3: return retroBitL3
        case .r3: return retroBitR3
        case .home: return 0
        }
    }
}
