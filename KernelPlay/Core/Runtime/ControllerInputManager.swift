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

    /// Display names of connected controllers by player slot (nil = free slot).
    public private(set) var playerNames: [String?] = []

    public func refreshConnectionState() {
        let controllers = GCController.controllers()
        hasPhysicalController = !controllers.isEmpty
        let slots = ControllerInputManager.playerSlots(controllers)
        let indices: [GCControllerPlayerIndex] = [.index1, .index2, .index3, .index4]
        for (slot, controller) in slots.enumerated() {
            guard let controller, slot < indices.count else { continue }
            if controller.playerIndex != indices[slot] {
                controller.playerIndex = indices[slot]
            }
        }
        playerNames = slots.map { $0.map { $0.vendorName ?? "Mando" } }
    }
}

/// One player's input for one frame (lockstep netplay wire format).
public struct NetplayPad: Equatable, Sendable {
    public var mask: UInt32 = 0
    public var leftX: Int16 = 0
    public var leftY: Int16 = 0
    public var rightX: Int16 = 0
    public var rightY: Int16 = 0

    public init(mask: UInt32 = 0, leftX: Int16 = 0, leftY: Int16 = 0, rightX: Int16 = 0, rightY: Int16 = 0) {
        self.mask = mask
        self.leftX = leftX
        self.leftY = leftY
        self.rightX = rightX
        self.rightY = rightY
    }
}

public final class ControllerInputManager: @unchecked Sendable {
    /// Local multiplayer: one physical controller per player port (1-4). The on-screen
    /// touch controls always drive player 1.
    public static let maxPlayers = 4

    private struct PadState {
        var pressedMask: UInt32 = 0
        var leftX: Int16 = 0
        var leftY: Int16 = 0
        var rightX: Int16 = 0
        var rightY: Int16 = 0
    }

    private let lock = NSLock()
    private var virtualPressedMask: UInt32 = 0
    private var virtualLeftX: Int16 = 0
    private var virtualLeftY: Int16 = 0
    private var virtualRightX: Int16 = 0
    private var virtualRightY: Int16 = 0
    /// LAN netplay: when set, the core reads these per-port pads instead of local input.
    private var netplayPads: [NetplayPad]?
    private var physicalPads = [PadState](repeating: PadState(), count: ControllerInputManager.maxPlayers)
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

        case .rightStickChanged(let x, let y):
            virtualRightX = Self.clampAnalog(x)
            virtualRightY = Self.clampAnalog(y)

        case .pointerChanged(let pressed, let x, let y):
            pointerPressed = pressed
            pointerX = x
            pointerY = y
        }
    }

    /// Orders connected controllers into player slots: an explicit `playerIndex`
    /// (set by `ControllerConnectionMonitor`) wins, otherwise connection order.
    public static func playerSlots(_ controllers: [GCController]) -> [GCController?] {
        var slots = [GCController?](repeating: nil, count: maxPlayers)
        var unassigned: [GCController] = []
        for controller in controllers where controller.extendedGamepad != nil || controller.microGamepad != nil {
            let raw = controller.playerIndex.rawValue
            if raw >= 0, raw < maxPlayers, slots[raw] == nil {
                slots[raw] = controller
            } else {
                unassigned.append(controller)
            }
        }
        for controller in unassigned {
            guard let free = slots.firstIndex(where: { $0 == nil }) else { break }
            slots[free] = controller
        }
        return slots
    }

    // MARK: - Remapping & hotkeys

    private var buttonMap: [PhysicalButton: RetroButton] = PhysicalButton.defaultMap
    private var hotkeysEnabled = true
    private var activeHotkeys: Set<ControllerHotkey> = []
    private var hotkeyHandler: ((ControllerHotkey, Bool) -> Void)?

    /// Physical button -> game button for every controller (per console, from `ControllerMappingStore`).
    public func setButtonMap(_ map: [PhysicalButton: RetroButton]) {
        lock.lock()
        buttonMap = PhysicalButton.defaultMap.merging(map) { _, custom in custom }
        lock.unlock()
    }

    /// Hold Select/Options (or the View button) + another button to trigger `handler(hotkey, isPressed)`.
    /// The handler runs on the main queue.
    public func setHotkeys(enabled: Bool, handler: ((ControllerHotkey, Bool) -> Void)?) {
        lock.lock()
        hotkeysEnabled = enabled
        hotkeyHandler = handler
        activeHotkeys = []
        lock.unlock()
    }

    public func pollPhysicalControllers() {
        let slots = Self.playerSlots(GCController.controllers())
        lock.lock()
        let map = buttonMap
        let hotkeysOn = hotkeysEnabled && hotkeyHandler != nil
        lock.unlock()

        var pads = [PadState](repeating: PadState(), count: Self.maxPlayers)
        var hotkeys: Set<ControllerHotkey> = []
        for (port, controller) in slots.enumerated() {
            guard let controller else { continue }
            var pressed = Self.physicalButtons(controller)
            if hotkeysOn, pressed.contains(.options) {
                let combos = pressed.compactMap { ControllerHotkey.combo[$0] }
                if !combos.isEmpty {
                    hotkeys.formUnion(combos)
                    // The combo is a command, not game input.
                    pressed.remove(.options)
                    for (button, _) in ControllerHotkey.combo { pressed.remove(button) }
                }
            }
            pads[port] = Self.readPad(controller, pressed: pressed, map: map)
        }

        lock.lock()
        physicalPads = pads
        let previous = activeHotkeys
        activeHotkeys = hotkeys
        let handler = hotkeyHandler
        lock.unlock()

        guard let handler, hotkeys != previous else { return }
        let started = hotkeys.subtracting(previous)
        let ended = previous.subtracting(hotkeys)
        DispatchQueue.main.async {
            for hotkey in started { handler(hotkey, true) }
            for hotkey in ended { handler(hotkey, false) }
        }
    }

    private static func physicalButtons(_ controller: GCController) -> Set<PhysicalButton> {
        var set: Set<PhysicalButton> = []
        guard let pad = controller.extendedGamepad else { return set }
        if pad.buttonA.isPressed { set.insert(.south) }
        if pad.buttonB.isPressed { set.insert(.east) }
        if pad.buttonX.isPressed { set.insert(.west) }
        if pad.buttonY.isPressed { set.insert(.north) }
        if pad.leftShoulder.isPressed { set.insert(.l1) }
        if pad.rightShoulder.isPressed { set.insert(.r1) }
        if pad.leftTrigger.value > 0.25 { set.insert(.l2) }
        if pad.rightTrigger.value > 0.25 { set.insert(.r2) }
        if pad.leftThumbstickButton?.isPressed == true { set.insert(.l3) }
        if pad.rightThumbstickButton?.isPressed == true { set.insert(.r3) }
        if pad.buttonMenu.isPressed { set.insert(.menu) }
        if pad.buttonOptions?.isPressed == true { set.insert(.options) }
        return set
    }

    private static func readPad(_ controller: GCController, pressed: Set<PhysicalButton>, map: [PhysicalButton: RetroButton]) -> PadState {
        var state = PadState()
        var mask: UInt32 = 0
        if let pad = controller.extendedGamepad {
            // Default is positional: South->B(Cross), East->A(Circle), West->Y(Square), North->X(Triangle).
            for button in pressed {
                mask |= (map[button] ?? .none).bit
            }

            if pad.dpad.up.isPressed || pad.leftThumbstick.yAxis.value > 0.35 { mask |= retroBitUp }
            if pad.dpad.down.isPressed || pad.leftThumbstick.yAxis.value < -0.35 { mask |= retroBitDown }
            if pad.dpad.left.isPressed || pad.leftThumbstick.xAxis.value < -0.35 { mask |= retroBitLeft }
            if pad.dpad.right.isPressed || pad.leftThumbstick.xAxis.value > 0.35 { mask |= retroBitRight }

            state.leftX = clampAnalog(pad.leftThumbstick.xAxis.value)
            state.leftY = clampAnalog(-pad.leftThumbstick.yAxis.value)
            state.rightX = clampAnalog(pad.rightThumbstick.xAxis.value)
            state.rightY = clampAnalog(-pad.rightThumbstick.yAxis.value)
        } else if let micro = controller.microGamepad {
            if micro.buttonA.isPressed { mask |= retroBitB }
            if micro.buttonX.isPressed { mask |= retroBitA }
            if micro.buttonMenu.isPressed { mask |= retroBitStart }
            if micro.dpad.up.isPressed { mask |= retroBitUp }
            if micro.dpad.down.isPressed { mask |= retroBitDown }
            if micro.dpad.left.isPressed { mask |= retroBitLeft }
            if micro.dpad.right.isPressed { mask |= retroBitRight }
        }
        state.pressedMask = mask
        return state
    }

    /// Player 1's current local input (touch controls + first controller), sent to netplay peers.
    public func localPlayerPad() -> NetplayPad {
        lock.lock()
        defer { lock.unlock() }
        return localPadLocked(slot: 0)
    }

    /// Feeds lockstep netplay input for every port; nil returns to local input.
    public func setNetplayPads(_ pads: [NetplayPad]?) {
        lock.lock()
        netplayPads = pads
        lock.unlock()
    }

    private func localPadLocked(slot: Int) -> NetplayPad {
        let pad = physicalPads[slot]
        guard slot == 0 else {
            return NetplayPad(mask: pad.pressedMask, leftX: pad.leftX, leftY: pad.leftY, rightX: pad.rightX, rightY: pad.rightY)
        }
        return NetplayPad(
            mask: virtualPressedMask | pad.pressedMask,
            leftX: pad.leftX != 0 ? pad.leftX : virtualLeftX,
            leftY: pad.leftY != 0 ? pad.leftY : virtualLeftY,
            rightX: pad.rightX != 0 ? pad.rightX : virtualRightX,
            rightY: pad.rightY != 0 ? pad.rightY : virtualRightY
        )
    }

    public func readInputState(port: UInt32, device: UInt32, index: UInt32, id: UInt32) -> Int16 {
        guard port < UInt32(Self.maxPlayers) else { return 0 }
        let slot = Int(port)

        lock.lock()
        let combinedMask: UInt32
        let lx, ly, rx, ry: Int16
        let ptrPressed: Bool
        if let netplayPads {
            let remote = slot < netplayPads.count ? netplayPads[slot] : NetplayPad()
            combinedMask = remote.mask
            lx = remote.leftX
            ly = remote.leftY
            rx = remote.rightX
            ry = remote.rightY
            ptrPressed = false
        } else {
            let local = localPadLocked(slot: slot)
            combinedMask = local.mask
            lx = local.leftX
            ly = local.leftY
            rx = local.rightX
            ry = local.rightY
            ptrPressed = slot == 0 && pointerPressed
        }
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
        virtualLeftX = 0
        virtualLeftY = 0
        virtualRightX = 0
        virtualRightY = 0
        physicalPads = [PadState](repeating: PadState(), count: Self.maxPlayers)
        pointerPressed = false
        pointerX = 0
        pointerY = 0
        lock.unlock()
    }

    static func bit(for button: RetroButton) -> UInt32 {
        switch button {
        case .a: return retroBitA
        case .b: return retroBitB
        case .x: return retroBitX
        case .y: return retroBitY
        case .l1: return retroBitL1
        case .r1: return retroBitR1
        case .l2: return retroBitL2
        case .r2: return retroBitR2
        case .l3: return retroBitL3
        case .r3: return retroBitR3
        case .start: return retroBitStart
        case .select: return retroBitSelect
        case .none: return 0
        }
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
