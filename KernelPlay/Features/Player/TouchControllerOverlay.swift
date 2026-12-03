import SwiftUI
import UIKit

public struct TouchControllerOverlay: UIViewRepresentable {
    public let console: ConsoleID
    public let onInput: (ControllerInputEvent) -> Void

    public init(console: ConsoleID, onInput: @escaping (ControllerInputEvent) -> Void) {
        self.console = console
        self.onInput = onInput
    }

    public func makeUIView(context: Context) -> MultiTouchGamepadView {
        let view = MultiTouchGamepadView(console: console, onInput: onInput)
        return view
    }

    public func updateUIView(_ uiView: MultiTouchGamepadView, context: Context) {
        uiView.console = console
        uiView.onInput = onInput
    }
}

public final class MultiTouchGamepadView: UIView {
    private struct ButtonControl {
        let button: ControllerButton
        let label: String
        let rect: CGRect
        let isCircular: Bool
        let layer: CAShapeLayer
        let textLayer: CATextLayer
    }

    public var console: ConsoleID {
        didSet {
            if oldValue != console {
                rebuildControls()
            }
        }
    }

    public var onInput: (ControllerInputEvent) -> Void

    private var dpadRect: CGRect = .zero
    private var dpadBaseLayer = CAShapeLayer()
    private var dpadDirLayers: [ControllerButton: CAShapeLayer] = [:]

    private var buttons: [ButtonControl] = []
    private var touchAssignments: [ObjectIdentifier: Set<ControllerButton>] = [:]
    private var currentlyPressed: Set<ControllerButton> = []
    private let haptics = UIImpactFeedbackGenerator(style: .light)

    private var lastLayoutBounds: CGRect = .zero
    private var lastSafeInsets: UIEdgeInsets = .zero

    public init(console: ConsoleID, onInput: @escaping (ControllerInputEvent) -> Void) {
        self.console = console
        self.onInput = onInput
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
        isOpaque = false
        haptics.prepare()
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        if bounds != lastLayoutBounds || safeAreaInsets != lastSafeInsets {
            lastLayoutBounds = bounds
            lastSafeInsets = safeAreaInsets
            rebuildControls()
        }
    }

    public override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }

    private func rebuildControls() {
        layer.sublayers?.forEach { $0.removeFromSuperlayer() }
        buttons.removeAll()
        dpadDirLayers.removeAll()

        guard bounds.width > 40, bounds.height > 40 else { return }

        let safe = safeAreaInsets
        let isLandscape = bounds.width > bounds.height
        let leftPad = max(safe.left, 18) + (isLandscape ? 8 : 2)
        let rightPad = max(safe.right, 18) + (isLandscape ? 8 : 2)
        let bottomPad = max(safe.bottom, 16) + 8
        let topSafe = max(safe.top, 14)

        // Left D-Pad circle geometry
        let dpadSize: CGFloat = isLandscape ? 128 : 134
        let dpadOrigin = CGPoint(x: leftPad, y: bounds.height - bottomPad - dpadSize)
        dpadRect = CGRect(origin: dpadOrigin, size: CGSize(width: dpadSize, height: dpadSize))

        dpadBaseLayer = CAShapeLayer()
        dpadBaseLayer.path = UIBezierPath(ovalIn: dpadRect).cgPath
        dpadBaseLayer.fillColor = UIColor.white.withAlphaComponent(0.07).cgColor
        dpadBaseLayer.strokeColor = UIColor.white.withAlphaComponent(0.18).cgColor
        dpadBaseLayer.lineWidth = 1.0
        layer.addSublayer(dpadBaseLayer)

        addDPadSectorIndicators(inside: dpadRect)

        // Face Buttons (Right cluster)
        let faceSize: CGFloat = isLandscape ? 48 : 50
        let rightCenterX = bounds.width - rightPad - (dpadSize * 0.5)
        let rightCenterY = dpadRect.midY

        if console == .ps1 {
            let offset: CGFloat = 40
            addButton(.x, label: "△", center: CGPoint(x: rightCenterX, y: rightCenterY - offset), size: CGSize(width: faceSize, height: faceSize), circular: true)
            addButton(.b, label: "✕", center: CGPoint(x: rightCenterX, y: rightCenterY + offset), size: CGSize(width: faceSize, height: faceSize), circular: true)
            addButton(.y, label: "□", center: CGPoint(x: rightCenterX - offset, y: rightCenterY), size: CGSize(width: faceSize, height: faceSize), circular: true)
            addButton(.a, label: "○", center: CGPoint(x: rightCenterX + offset, y: rightCenterY), size: CGSize(width: faceSize, height: faceSize), circular: true)

            let shoulderY = max(topSafe + 24, dpadRect.minY - 52)
            addButton(.l1, label: "L1", center: CGPoint(x: leftPad + 34, y: shoulderY), size: CGSize(width: 68, height: 32), circular: false)
            addButton(.l2, label: "L2", center: CGPoint(x: leftPad + 110, y: shoulderY), size: CGSize(width: 64, height: 32), circular: false)
            addButton(.r1, label: "R1", center: CGPoint(x: bounds.width - rightPad - 34, y: shoulderY), size: CGSize(width: 68, height: 32), circular: false)
            addButton(.r2, label: "R2", center: CGPoint(x: bounds.width - rightPad - 110, y: shoulderY), size: CGSize(width: 64, height: 32), circular: false)
        } else if console == .snes || console == .nds {
            let offset: CGFloat = 40
            addButton(.x, label: "X", center: CGPoint(x: rightCenterX, y: rightCenterY - offset), size: CGSize(width: faceSize, height: faceSize), circular: true)
            addButton(.b, label: "B", center: CGPoint(x: rightCenterX, y: rightCenterY + offset), size: CGSize(width: faceSize, height: faceSize), circular: true)
            addButton(.y, label: "Y", center: CGPoint(x: rightCenterX - offset, y: rightCenterY), size: CGSize(width: faceSize, height: faceSize), circular: true)
            addButton(.a, label: "A", center: CGPoint(x: rightCenterX + offset, y: rightCenterY), size: CGSize(width: faceSize, height: faceSize), circular: true)

            let shoulderY = max(topSafe + 24, dpadRect.minY - 52)
            addButton(.l1, label: "L", center: CGPoint(x: leftPad + 42, y: shoulderY), size: CGSize(width: 78, height: 32), circular: false)
            addButton(.r1, label: "R", center: CGPoint(x: bounds.width - rightPad - 42, y: shoulderY), size: CGSize(width: 78, height: 32), circular: false)
        } else {
            // GBA / Classic 2-button diagonal posture
            addButton(.b, label: "B", center: CGPoint(x: rightCenterX - 30, y: rightCenterY + 14), size: CGSize(width: 56, height: 56), circular: true)
            addButton(.a, label: "A", center: CGPoint(x: rightCenterX + 32, y: rightCenterY - 14), size: CGSize(width: 56, height: 56), circular: true)

            let shoulderY = max(topSafe + 24, dpadRect.minY - 52)
            addButton(.l1, label: "L", center: CGPoint(x: leftPad + 42, y: shoulderY), size: CGSize(width: 78, height: 32), circular: false)
            addButton(.r1, label: "R", center: CGPoint(x: bounds.width - rightPad - 42, y: shoulderY), size: CGSize(width: 78, height: 32), circular: false)
        }

        // SELECT & START bottom-center pills
        let centerX = bounds.midX
        let metaY = bounds.height - bottomPad - 14
        addButton(.select, label: "SELECT", center: CGPoint(x: centerX - 42, y: metaY), size: CGSize(width: 68, height: 26), circular: false)
        addButton(.start, label: "START", center: CGPoint(x: centerX + 42, y: metaY), size: CGSize(width: 68, height: 26), circular: false)

        updateVisualHighlights()
    }

    private func addDPadSectorIndicators(inside rect: CGRect) {
        let armW = rect.width * 0.28
        let armLen = rect.height * 0.36
        let cx = rect.midX
        let cy = rect.midY

        let defs: [(ControllerButton, CGRect)] = [
            (.dpadUp, CGRect(x: cx - armW * 0.5, y: rect.minY + 10, width: armW, height: armLen)),
            (.dpadDown, CGRect(x: cx - armW * 0.5, y: rect.maxY - armLen - 10, width: armW, height: armLen)),
            (.dpadLeft, CGRect(x: rect.minX + 10, y: cy - armW * 0.5, width: armLen, height: armW)),
            (.dpadRight, CGRect(x: rect.maxX - armLen - 10, y: cy - armW * 0.5, width: armLen, height: armW)),
        ]

        for (btn, r) in defs {
            let dirLayer = CAShapeLayer()
            dirLayer.path = UIBezierPath(roundedRect: r, cornerRadius: 7).cgPath
            dirLayer.fillColor = UIColor.white.withAlphaComponent(0.10).cgColor
            layer.addSublayer(dirLayer)
            dpadDirLayers[btn] = dirLayer
        }
    }

    private func addButton(
        _ button: ControllerButton,
        label: String,
        center: CGPoint,
        size: CGSize,
        circular: Bool
    ) {
        let rect = CGRect(
            x: center.x - size.width * 0.5,
            y: center.y - size.height * 0.5,
            width: size.width,
            height: size.height
        )

        let shape = CAShapeLayer()
        shape.path = circular
            ? UIBezierPath(ovalIn: rect).cgPath
            : UIBezierPath(roundedRect: rect, cornerRadius: size.height * 0.45).cgPath
        shape.fillColor = UIColor.white.withAlphaComponent(0.08).cgColor
        shape.strokeColor = UIColor.white.withAlphaComponent(0.18).cgColor
        shape.lineWidth = 1.0
        layer.addSublayer(shape)

        let text = CATextLayer()
        text.contentsScale = UIScreen.main.scale
        text.string = label
        text.alignmentMode = .center
        text.font = UIFont.systemFont(ofSize: circular ? 17 : 11, weight: .bold)
        text.fontSize = circular ? 17 : 11
        text.foregroundColor = UIColor.white.withAlphaComponent(0.76).cgColor
        let fontH = circular ? 22.0 : 15.0
        text.frame = CGRect(x: rect.minX, y: rect.midY - fontH * 0.5, width: rect.width, height: fontH)
        layer.addSublayer(text)

        buttons.append(ButtonControl(
            button: button,
            label: label,
            rect: rect,
            isCircular: circular,
            layer: shape,
            textLayer: text
        ))
    }

    // MARK: - Simultaneous Multi-Touch Handling

    public override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        !hitButtons(at: point).isEmpty
    }

    public override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let loc = touch.location(in: self)
            touchAssignments[ObjectIdentifier(touch)] = hitButtons(at: loc)
        }
        reconcilePressedState()
    }

    public override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let loc = touch.location(in: self)
            touchAssignments[ObjectIdentifier(touch)] = hitButtons(at: loc)
        }
        reconcilePressedState()
    }

    public override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            touchAssignments.removeValue(forKey: ObjectIdentifier(touch))
        }
        reconcilePressedState()
    }

    public override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            touchAssignments.removeValue(forKey: ObjectIdentifier(touch))
        }
        reconcilePressedState()
    }

    private func hitButtons(at point: CGPoint) -> Set<ControllerButton> {
        var result: Set<ControllerButton> = []

        // Generous circular D-Pad zone with 8-way diagonal smoothing
        let dpadHit = dpadRect.insetBy(dx: -16, dy: -16)
        if dpadHit.contains(point) {
            let dx = point.x - dpadRect.midX
            let dy = point.y - dpadRect.midY
            let deadzone: CGFloat = 10.0
            if hypot(dx, dy) >= deadzone {
                if dx < -14 { result.insert(.dpadLeft) }
                if dx > 14 { result.insert(.dpadRight) }
                if dy < -14 { result.insert(.dpadUp) }
                if dy > 14 { result.insert(.dpadDown) }
            }
        }

        for control in buttons {
            if control.rect.insetBy(dx: -8, dy: -8).contains(point) {
                result.insert(control.button)
            }
        }
        return result
    }

    private func reconcilePressedState() {
        var nextPressed: Set<ControllerButton> = []
        for set in touchAssignments.values {
            nextPressed.formUnion(set)
        }

        let newlyPressed = nextPressed.subtracting(currentlyPressed)
        let newlyReleased = currentlyPressed.subtracting(nextPressed)

        if !newlyPressed.isEmpty {
            haptics.impactOccurred(intensity: 0.45)
        }

        for btn in newlyPressed {
            onInput(.buttonChanged(btn, pressed: true, value: 1.0))
        }
        for btn in newlyReleased {
            onInput(.buttonChanged(btn, pressed: false, value: 0.0))
        }

        if currentlyPressed != nextPressed {
            currentlyPressed = nextPressed
            updateVisualHighlights()
        }
    }

    private func updateVisualHighlights() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for control in buttons {
            let active = currentlyPressed.contains(control.button)
            control.layer.fillColor = UIColor.white.withAlphaComponent(active ? 0.28 : 0.08).cgColor
            control.layer.strokeColor = UIColor.white.withAlphaComponent(active ? 0.55 : 0.18).cgColor
        }
        for (btn, dirLayer) in dpadDirLayers {
            let active = currentlyPressed.contains(btn)
            dirLayer.fillColor = UIColor.white.withAlphaComponent(active ? 0.36 : 0.10).cgColor
        }
        CATransaction.commit()
    }
}
