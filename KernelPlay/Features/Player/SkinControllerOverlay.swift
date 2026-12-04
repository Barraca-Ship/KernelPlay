import SwiftUI
import UIKit

/// App actions a skin button can trigger besides game buttons.
enum SkinAction: String {
    case menu, fastForward, toggleFastForward, quickSave, quickLoad, screenshot, rewind
}

/// Draws a Delta-format controller skin and turns touches into game input.
struct SkinControllerOverlay: UIViewRepresentable {
    let representation: SkinRepresentation
    let console: ConsoleID
    let onInput: (ControllerInputEvent) -> Void
    let onAction: (SkinAction, Bool) -> Void

    func makeUIView(context: Context) -> SkinGamepadView {
        SkinGamepadView(representation: representation, console: console, onInput: onInput, onAction: onAction)
    }

    func updateUIView(_ view: SkinGamepadView, context: Context) {
        view.onInput = onInput
        view.onAction = onAction
        view.update(representation: representation, console: console)
    }
}

final class SkinGamepadView: UIView {
    private enum Output: Hashable {
        case button(ControllerButton)
        case rightStick(x: Int, y: Int)
        case action(SkinAction)
    }

    var onInput: (ControllerInputEvent) -> Void
    var onAction: (SkinAction, Bool) -> Void

    private var representation: SkinRepresentation
    private var console: ConsoleID
    private let artLayer = CALayer()
    private var renderedSize: CGSize = .zero
    private var renderedAsset: URL?

    private var touchOutputs: [ObjectIdentifier: Set<Output>] = [:]
    private var activeOutputs: Set<Output> = []
    private var stickTouch: ObjectIdentifier?
    private var stickItem: SkinItem?
    private var knobLayer: CALayer?
    private let haptics = UIImpactFeedbackGenerator(style: .light)

    init(
        representation: SkinRepresentation,
        console: ConsoleID,
        onInput: @escaping (ControllerInputEvent) -> Void,
        onAction: @escaping (SkinAction, Bool) -> Void
    ) {
        self.representation = representation
        self.console = console
        self.onInput = onInput
        self.onAction = onAction
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
        isOpaque = false
        artLayer.contentsGravity = .resize
        artLayer.opacity = representation.translucent ? 0.7 : 1
        layer.addSublayer(artLayer)
        haptics.prepare()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(representation newRep: SkinRepresentation, console newConsole: ConsoleID) {
        let changed = newRep.assetURL != representation.assetURL || newRep.mappingSize != representation.mappingSize
        representation = newRep
        console = newConsole
        if changed {
            renderedAsset = nil
            artLayer.opacity = newRep.translucent ? 0.7 : 1
            releaseAll()
            setNeedsLayout()
        }
    }

    // MARK: - Layout & art

    private var skinRect: CGRect { representation.skinRect(in: bounds.size) }
    private var scale: CGFloat { skinRect.width / max(representation.mappingSize.width, 1) }

    override func layoutSubviews() {
        super.layoutSubviews()
        let rect = skinRect
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        artLayer.frame = rect
        CATransaction.commit()
        if rect.size != renderedSize || renderedAsset != representation.assetURL {
            renderedSize = rect.size
            renderedAsset = representation.assetURL
            artLayer.contents = Self.renderAsset(representation.assetURL, size: rect.size, scale: window?.screen.scale ?? 3)?.cgImage
        }
        layoutKnob()
    }

    static func renderAsset(_ url: URL?, size: CGSize, scale: CGFloat) -> UIImage? {
        guard let url, size.width > 1, size.height > 1 else { return nil }
        if url.pathExtension.lowercased() == "pdf" {
            guard let doc = CGPDFDocument(url as CFURL), let page = doc.page(at: 1) else { return nil }
            let box = page.getBoxRect(.mediaBox)
            let format = UIGraphicsImageRendererFormat()
            format.scale = scale
            format.opaque = false
            return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
                let cg = ctx.cgContext
                cg.translateBy(x: 0, y: size.height)
                cg.scaleBy(x: size.width / box.width, y: -size.height / box.height)
                cg.translateBy(x: -box.minX, y: -box.minY)
                cg.drawPDFPage(page)
            }
        }
        return UIImage(contentsOfFile: url.path)
    }

    private func layoutKnob() {
        guard let stick = representation.items.first(where: {
            if case .thumbstick = $0.kind { return true } else { return false }
        }) else {
            knobLayer?.removeFromSuperlayer()
            knobLayer = nil
            return
        }
        guard case let .thumbstick(image, size, _) = stick.kind, let image else { return }
        let knob = knobLayer ?? CALayer()
        if knobLayer == nil {
            let url = representation.assetURL?.deletingLastPathComponent().appendingPathComponent(image)
            let knobSize = CGSize(width: size.width * scale, height: size.height * scale)
            knob.contents = Self.renderAsset(url, size: knobSize, scale: window?.screen.scale ?? 3)?.cgImage
            knobLayer = knob
            layer.addSublayer(knob)
        }
        let center = viewRect(stick.frame)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        knob.bounds = CGRect(origin: .zero, size: CGSize(width: size.width * scale, height: size.height * scale))
        knob.position = CGPoint(x: center.midX, y: center.midY)
        CATransaction.commit()
    }

    private func viewRect(_ mapping: CGRect) -> CGRect {
        let origin = skinRect.origin
        return CGRect(
            x: origin.x + mapping.minX * scale,
            y: origin.y + mapping.minY * scale,
            width: mapping.width * scale,
            height: mapping.height * scale
        )
    }

    private func hitRect(_ item: SkinItem) -> CGRect {
        let e = item.extendedEdges
        let expanded = CGRect(
            x: item.frame.minX - e.left,
            y: item.frame.minY - e.top,
            width: item.frame.width + e.left + e.right,
            height: item.frame.height + e.top + e.bottom
        )
        return viewRect(expanded)
    }

    // MARK: - Hit testing

    /// Touches outside the skin's buttons (and on the DS touch screen) reach the game view below.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        representation.items.contains { item in
            if case .touchScreen = item.kind { return false }
            return hitRect(item).contains(point)
        }
    }

    // MARK: - Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let point = touch.location(in: self)
            if stickTouch == nil, let stick = stickItem(at: point) {
                stickTouch = ObjectIdentifier(touch)
                stickItem = stick
                updateStick(point)
                continue
            }
            touchOutputs[ObjectIdentifier(touch)] = outputs(at: point)
        }
        apply()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let id = ObjectIdentifier(touch)
            let point = touch.location(in: self)
            if id == stickTouch {
                updateStick(point)
                continue
            }
            touchOutputs[id] = outputs(at: point)
        }
        apply()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        end(touches)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        end(touches)
    }

    private func end(_ touches: Set<UITouch>) {
        for touch in touches {
            let id = ObjectIdentifier(touch)
            if id == stickTouch {
                releaseStick()
            }
            touchOutputs[id] = nil
        }
        apply()
    }

    private func releaseAll() {
        touchOutputs.removeAll()
        if stickTouch != nil { releaseStick() }
        apply()
    }

    private func stickItem(at point: CGPoint) -> SkinItem? {
        representation.items.first { item in
            if case .thumbstick = item.kind { return hitRect(item).contains(point) }
            return false
        }
    }

    private func updateStick(_ point: CGPoint) {
        guard let stickItem, case let .thumbstick(_, _, isRight) = stickItem.kind else { return }
        let rect = viewRect(stickItem.frame)
        let radius = max(min(rect.width, rect.height) / 2, 1)
        var dx = point.x - rect.midX
        var dy = point.y - rect.midY
        let dist = hypot(dx, dy)
        if dist > radius {
            dx *= radius / dist
            dy *= radius / dist
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        knobLayer?.position = CGPoint(x: rect.midX + dx, y: rect.midY + dy)
        CATransaction.commit()
        var nx = Float(dx / radius)
        var ny = Float(dy / radius)
        if abs(nx) < 0.08 { nx = 0 }
        if abs(ny) < 0.08 { ny = 0 }
        onInput(isRight ? .rightStickChanged(x: nx, y: ny) : .leftStickChanged(x: nx, y: ny))
    }

    private func releaseStick() {
        let isRight: Bool
        if let stickItem, case let .thumbstick(_, _, right) = stickItem.kind { isRight = right } else { isRight = false }
        stickTouch = nil
        stickItem = nil
        layoutKnob()
        onInput(isRight ? .rightStickChanged(x: 0, y: 0) : .leftStickChanged(x: 0, y: 0))
    }

    private func outputs(at point: CGPoint) -> Set<Output> {
        var result: Set<Output> = []
        for item in representation.items where hitRect(item).contains(point) {
            switch item.kind {
            case .buttons(let names):
                for name in names { result.formUnion(Self.outputs(for: name, console: console)) }
            case let .dpad(up, down, left, right):
                let rect = viewRect(item.frame)
                let nx = (point.x - rect.midX) / max(rect.width / 2, 1)
                let ny = (point.y - rect.midY) / max(rect.height / 2, 1)
                let threshold: CGFloat = 0.3
                if nx > threshold { result.formUnion(Self.outputs(for: right, console: console)) }
                if nx < -threshold { result.formUnion(Self.outputs(for: left, console: console)) }
                if ny > threshold { result.formUnion(Self.outputs(for: down, console: console)) }
                if ny < -threshold { result.formUnion(Self.outputs(for: up, console: console)) }
            case .thumbstick, .touchScreen:
                break
            }
        }
        return result
    }

    private func apply() {
        let newOutputs = touchOutputs.values.reduce(into: Set<Output>()) { $0.formUnion($1) }
        let pressed = newOutputs.subtracting(activeOutputs)
        let released = activeOutputs.subtracting(newOutputs)
        activeOutputs = newOutputs
        if !pressed.isEmpty, RumbleService.touchHapticsEnabled {
            haptics.impactOccurred(intensity: 0.7)
        }
        for output in released { emit(output, pressed: false) }
        for output in pressed { emit(output, pressed: true) }
        // C buttons share the right stick: resend the combined direction.
        let stickOutputs = activeOutputs.compactMap { output -> (Int, Int)? in
            if case let .rightStick(x, y) = output { return (x, y) } else { return nil }
        }
        if pressed.contains(where: Self.isRightStick) || released.contains(where: Self.isRightStick) {
            let x = stickOutputs.reduce(0) { $0 + $1.0 }
            let y = stickOutputs.reduce(0) { $0 + $1.1 }
            onInput(.rightStickChanged(x: Float(max(-1, min(1, x))), y: Float(max(-1, min(1, y)))))
        }
    }

    private static func isRightStick(_ output: Output) -> Bool {
        if case .rightStick = output { return true } else { return false }
    }

    private func emit(_ output: Output, pressed: Bool) {
        switch output {
        case .button(let button):
            onInput(.buttonChanged(button, pressed: pressed, value: pressed ? 1 : 0))
        case .action(let action):
            onAction(action, pressed)
        case .rightStick:
            break
        }
    }

    // MARK: - Delta input names -> RetroPad

    private static func outputs(for name: String, console: ConsoleID) -> Set<Output> {
        let key = name.lowercased()
        if let action = action(for: key) { return [.action(action)] }

        switch key {
        case "up": return [.button(.dpadUp)]
        case "down": return [.button(.dpadDown)]
        case "left": return [.button(.dpadLeft)]
        case "right": return [.button(.dpadRight)]
        case "start": return [.button(.start)]
        case "select": return [.button(.select)]
        default: break
        }

        switch console {
        case .n64:
            // Mupen64Plus-Next: A = RetroPad B, B = RetroPad Y, Z = L2, C buttons = right stick.
            switch key {
            case "a": return [.button(.b)]
            case "b": return [.button(.y)]
            case "z": return [.button(.l2)]
            case "l": return [.button(.l1)]
            case "r": return [.button(.r1)]
            case "cup": return [.rightStick(x: 0, y: -1)]
            case "cdown": return [.rightStick(x: 0, y: 1)]
            case "cleft": return [.rightStick(x: -1, y: 0)]
            case "cright": return [.rightStick(x: 1, y: 0)]
            default: return []
            }
        case .megadrive:
            // Genesis Plus GX: A = Y, B = B, C = A, X = L, Y = X, Z = R, Mode = Select.
            switch key {
            case "a": return [.button(.y)]
            case "b": return [.button(.b)]
            case "c": return [.button(.a)]
            case "x": return [.button(.l1)]
            case "y": return [.button(.x)]
            case "z": return [.button(.r1)]
            case "mode": return [.button(.select)]
            default: return []
            }
        default:
            switch key {
            case "a": return [.button(.a)]
            case "b": return [.button(.b)]
            case "x": return [.button(.x)]
            case "y": return [.button(.y)]
            case "l", "l1": return [.button(.l1)]
            case "r", "r1": return [.button(.r1)]
            case "l2", "zl": return [.button(.l2)]
            case "r2", "zr": return [.button(.r2)]
            case "l3": return [.button(.l3)]
            case "r3": return [.button(.r3)]
            default: return []
            }
        }
    }

    private static func action(for key: String) -> SkinAction? {
        switch key {
        case "menu": return .menu
        case "fastforward": return .fastForward
        case "togglefastforward": return .toggleFastForward
        case "quicksave": return .quickSave
        case "quickload": return .quickLoad
        case "screenshot": return .screenshot
        case "rewind": return .rewind
        default: return nil
        }
    }
}
