import CCoreAdapters
import Foundation
import Metal
import QuartzCore
import SwiftUI
import UIKit

/// Maps touch points inside the aspect-fitted Metal surface directly to libretro `RETRO_DEVICE_POINTER`
/// coordinates in `[-0x7fff, 0x7fff]` for Nintendo DS touchscreen emulation.
public enum NDSTouchCoordinateMapper {
    public struct PointerCoordinates: Equatable, Sendable {
        public let x: Int16
        public let y: Int16

        public init(x: Int16, y: Int16) {
            self.x = x
            self.y = y
        }
    }

    public static func displayedVideoRect(in containerSize: CGSize, aspectRatio: Float) -> CGRect {
        guard containerSize.width > 0, containerSize.height > 0 else {
            return .zero
        }
        let viewAspect = Float(containerSize.width / containerSize.height)
        let targetAspect = max(aspectRatio, 0.1)

        var scaleX: Float = 1.0
        var scaleY: Float = 1.0
        if viewAspect > targetAspect {
            scaleX = targetAspect / viewAspect
        } else {
            scaleY = viewAspect / targetAspect
        }

        let rectW = containerSize.width * CGFloat(scaleX)
        let rectH = containerSize.height * CGFloat(scaleY)
        let originX = (containerSize.width - rectW) * 0.5
        let originY = (containerSize.height - rectH) * 0.5
        return CGRect(x: originX, y: originY, width: rectW, height: rectH)
    }

    public static func mapToLibretroPointer(
        point: CGPoint,
        containerSize: CGSize,
        aspectRatio: Float
    ) -> PointerCoordinates? {
        let videoRect = displayedVideoRect(in: containerSize, aspectRatio: aspectRatio)
        guard videoRect.width > 1, videoRect.height > 1, videoRect.contains(point) else {
            return nil
        }

        let nx = min(1.0, max(0.0, (point.x - videoRect.minX) / videoRect.width))
        let ny = min(1.0, max(0.0, (point.y - videoRect.minY) / videoRect.height))
        let px = Int16((nx * 2.0 - 1.0) * 32767.0)
        let py = Int16((ny * 2.0 - 1.0) * 32767.0)
        return PointerCoordinates(x: px, y: py)
    }
}

public final class MetalRenderContainerView: UIView {
    public override class var layerClass: AnyClass {
        CAMetalLayer.self
    }

    public var metalLayer: CAMetalLayer {
        // swiftlint:disable:next force_cast
        layer as! CAMetalLayer
    }

    public weak var renderer: MetalVideoRenderer?
    public var pointerInputEnabled: Bool = false
    public var onPointerEvent: ((ControllerInputEvent) -> Void)?
    public var onLayerAttached: (@MainActor (CAMetalLayer) -> Void)?
    private var activeTouchID: ObjectIdentifier?
    private var lastPointerX: Int16 = 0
    private var lastPointerY: Int16 = 0

    public override init(frame: CGRect) {
        super.init(frame: frame)
        configureLayer()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureLayer()
    }

    private func configureLayer() {
        backgroundColor = .black
        isOpaque = true
        isMultipleTouchEnabled = false
        contentScaleFactor = UIScreen.main.scale
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.presentsWithTransaction = false
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let scale = max(window?.screen.scale ?? contentScaleFactor, 1.0)
        contentScaleFactor = scale
        let width = max(1, Int((bounds.width * scale).rounded(.down)))
        let height = max(1, Int((bounds.height * scale).rounded(.down)))
        metalLayer.contentsScale = scale
        let nextSize = CGSize(width: width, height: height)
        if metalLayer.drawableSize != nextSize {
            metalLayer.drawableSize = nextSize
        }
        renderer?.attach(layer: metalLayer)
        onLayerAttached?(metalLayer)
    }

    public override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard pointerInputEnabled, let touch = touches.first else {
            super.touchesBegan(touches, with: event)
            return
        }
        activeTouchID = ObjectIdentifier(touch)
        forwardTouch(touch, active: true)
    }

    public override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard pointerInputEnabled,
              let touch = touches.first(where: { ObjectIdentifier($0) == activeTouchID }) else {
            super.touchesMoved(touches, with: event)
            return
        }
        forwardTouch(touch, active: true)
    }

    public override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard pointerInputEnabled,
              let touch = touches.first(where: { ObjectIdentifier($0) == activeTouchID }) else {
            super.touchesEnded(touches, with: event)
            return
        }
        activeTouchID = nil
        forwardTouch(touch, active: false)
    }

    public override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard pointerInputEnabled,
              touches.contains(where: { ObjectIdentifier($0) == activeTouchID }) else {
            super.touchesCancelled(touches, with: event)
            return
        }
        activeTouchID = nil
        onPointerEvent?(.pointerChanged(pressed: false, x: lastPointerX, y: lastPointerY))
    }

    private func forwardTouch(_ touch: UITouch, active: Bool) {
        let loc = touch.location(in: self)
        let aspect = renderer?.currentAspectRatio ?? (256.0 / 384.0)
        if active, let mapped = NDSTouchCoordinateMapper.mapToLibretroPointer(
            point: loc,
            containerSize: bounds.size,
            aspectRatio: aspect
        ) {
            lastPointerX = mapped.x
            lastPointerY = mapped.y
            onPointerEvent?(.pointerChanged(pressed: true, x: mapped.x, y: mapped.y))
        } else {
            onPointerEvent?(.pointerChanged(pressed: false, x: lastPointerX, y: lastPointerY))
        }
    }
}

public struct MetalVideoSurfaceView: UIViewRepresentable {
    public let renderer: MetalVideoRenderer
    public var usesDirectMetalSurface: Bool
    public var pointerInputEnabled: Bool
    public var onLayerAttached: (@MainActor (CAMetalLayer) -> Void)?
    public var onPointerEvent: ((ControllerInputEvent) -> Void)?

    public init(
        renderer: MetalVideoRenderer,
        usesDirectMetalSurface: Bool = false,
        pointerInputEnabled: Bool = false,
        onLayerAttached: (@MainActor (CAMetalLayer) -> Void)? = nil,
        onPointerEvent: ((ControllerInputEvent) -> Void)? = nil
    ) {
        self.renderer = renderer
        self.usesDirectMetalSurface = usesDirectMetalSurface
        self.pointerInputEnabled = pointerInputEnabled
        self.onLayerAttached = onLayerAttached
        self.onPointerEvent = onPointerEvent
    }

    public func makeUIView(context: Context) -> MetalRenderContainerView {
        let view = MetalRenderContainerView(frame: .zero)
        view.renderer = usesDirectMetalSurface ? nil : renderer
        view.pointerInputEnabled = pointerInputEnabled
        view.onLayerAttached = onLayerAttached
        view.onPointerEvent = onPointerEvent
        if !usesDirectMetalSurface {
            renderer.attach(layer: view.metalLayer)
        }
        onLayerAttached?(view.metalLayer)
        return view
    }

    public func updateUIView(_ uiView: MetalRenderContainerView, context: Context) {
        uiView.renderer = usesDirectMetalSurface ? nil : renderer
        uiView.pointerInputEnabled = pointerInputEnabled
        uiView.onLayerAttached = onLayerAttached
        uiView.onPointerEvent = onPointerEvent
        if !usesDirectMetalSurface {
            renderer.attach(layer: uiView.metalLayer)
        }
        onLayerAttached?(uiView.metalLayer)
    }
}

public final class MetalVideoRenderer: @unchecked Sendable {
    private struct QuadUniforms {
        var scale: SIMD2<Float>
    }

    /// Matches `KPFilterUniforms` in MetalShaders.metal.
    private struct FilterUniforms {
        var mode: UInt32
        var sourceSize: SIMD2<Float>
        var outputSize: SIMD2<Float>
    }

    private let lock = NSLock()
    private var screenFilterMode: UInt32 = 0
    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let pipelineState: MTLRenderPipelineState?
    private let nearestSampler: MTLSamplerState?
    private let linearSampler: MTLSamplerState?

    private weak var metalLayer: CAMetalLayer?
    /// Second surface on an AirPlay / HDMI display (TV mode); drawn with the same frame.
    private weak var externalLayer: CAMetalLayer?
    private var texture: MTLTexture?
    private var textureWidth: Int = 0
    private var textureHeight: Int = 0
    private var scratchBGRA: [UInt32] = []

    private var aspectRatio: Float = 4.0 / 3.0
    private var useNearestFilter: Bool = true
    private var isPaused: Bool = false

    private static let rgb565LUT: [UInt32] = {
        var table = [UInt32](repeating: 0xFF000000, count: 65536)
        for raw in 0..<65536 {
            let r5 = UInt32((raw >> 11) & 0x1F)
            let g6 = UInt32((raw >> 5) & 0x3F)
            let b5 = UInt32(raw & 0x1F)
            let r = (r5 << 3) | (r5 >> 2)
            let g = (g6 << 2) | (g6 >> 4)
            let b = (b5 << 3) | (b5 >> 2)
            table[raw] = 0xFF000000 | (r << 16) | (g << 8) | b
        }
        return table
    }()

    private static let rgb1555LUT: [UInt32] = {
        var table = [UInt32](repeating: 0xFF000000, count: 65536)
        for raw in 0..<65536 {
            let r5 = UInt32((raw >> 10) & 0x1F)
            let g5 = UInt32((raw >> 5) & 0x1F)
            let b5 = UInt32(raw & 0x1F)
            let r = (r5 << 3) | (r5 >> 2)
            let g = (g5 << 3) | (g5 >> 2)
            let b = (b5 << 3) | (b5 >> 2)
            table[raw] = 0xFF000000 | (r << 16) | (g << 8) | b
        }
        return table
    }()

    public init(useNearestFilter: Bool = true) {
        self.useNearestFilter = useNearestFilter
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            self.device = nil
            self.commandQueue = nil
            self.pipelineState = nil
            self.nearestSampler = nil
            self.linearSampler = nil
            return
        }

        self.device = device
        self.commandQueue = queue

        if let library = device.makeDefaultLibrary(),
           let vertexFn = library.makeFunction(name: "kp_video_vertex"),
           let fragmentFn = library.makeFunction(name: "kp_video_fragment") {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vertexFn
            desc.fragmentFunction = fragmentFn
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            self.pipelineState = try? device.makeRenderPipelineState(descriptor: desc)
        } else {
            self.pipelineState = nil
        }

        let nearestDesc = MTLSamplerDescriptor()
        nearestDesc.minFilter = .nearest
        nearestDesc.magFilter = .nearest
        nearestDesc.sAddressMode = .clampToEdge
        nearestDesc.tAddressMode = .clampToEdge
        self.nearestSampler = device.makeSamplerState(descriptor: nearestDesc)

        let linearDesc = MTLSamplerDescriptor()
        linearDesc.minFilter = .linear
        linearDesc.magFilter = .linear
        linearDesc.sAddressMode = .clampToEdge
        linearDesc.tAddressMode = .clampToEdge
        self.linearSampler = device.makeSamplerState(descriptor: linearDesc)
    }

    public func attach(layer: CAMetalLayer) {
        lock.lock()
        if let device {
            layer.device = device
        }
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        self.metalLayer = layer
        lock.unlock()
    }

    /// Attaches (or detaches with nil) the TV surface shown on an external display.
    public func attachExternal(layer: CAMetalLayer?) {
        lock.lock()
        if let layer {
            if let device {
                layer.device = device
            }
            layer.pixelFormat = .bgra8Unorm
            layer.framebufferOnly = true
        }
        externalLayer = layer
        lock.unlock()
        redrawLastFrameIfPaused()
    }

    private static func usable(_ layer: CAMetalLayer?) -> CAMetalLayer? {
        guard let layer, layer.drawableSize.width >= 1, layer.drawableSize.height >= 1 else { return nil }
        return layer
    }

    public func setNearestFilter(_ enabled: Bool) {
        lock.lock()
        useNearestFilter = enabled
        lock.unlock()
        redrawLastFrameIfPaused()
    }

    /// Screen filter drawn by the fragment shader (see `ScreenFilter`).
    public func setScreenFilter(_ filter: ScreenFilter) {
        lock.lock()
        screenFilterMode = filter.shaderMode
        lock.unlock()
        redrawLastFrameIfPaused()
    }

    /// Last emulated frame as an image (screenshots and save-state thumbnails).
    public func captureCurrentFrame() -> UIImage? {
        lock.lock()
        defer { lock.unlock() }
        guard let texture, textureWidth > 0, textureHeight > 0 else { return nil }
        let width = textureWidth
        let height = textureHeight
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        pixels.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            texture.getBytes(base, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let cgImage = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: bytesPerRow,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: info),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ) else { return nil }
        // Stretch to the core's display aspect ratio (e.g. 4:3 for 256x224 SNES output).
        let targetWidth = max(CGFloat(height) * CGFloat(max(aspectRatio, 0.1)), 1)
        let size = CGSize(width: targetWidth.rounded(), height: CGFloat(height))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            ctx.cgContext.interpolationQuality = .none
            UIImage(cgImage: cgImage).draw(in: CGRect(origin: .zero, size: size))
        }
    }

    public func setPaused(_ paused: Bool) {
        lock.lock()
        isPaused = paused
        lock.unlock()
    }

    public func updateAspectRatio(_ ratio: Float) {
        guard ratio > 0.01 else { return }
        lock.lock()
        aspectRatio = ratio
        lock.unlock()
    }

    public var currentAspectRatio: Float {
        lock.lock()
        defer { lock.unlock() }
        return aspectRatio
    }

    public func renderFrame(
        data: UnsafeRawPointer,
        width: Int,
        height: Int,
        pitch: Int,
        pixelFormat: UInt32
    ) {
        guard width > 0, height > 0 else { return }

        lock.lock()
        defer { lock.unlock() }

        guard !isPaused,
              let device,
              let commandQueue,
              let pipelineState else {
            return
        }
        let phoneLayer = Self.usable(metalLayer)
        let tvLayer = Self.usable(externalLayer)
        let streamsToBrowser = TVStreamServer.shared.wantsFrame()
        guard phoneLayer != nil || tvLayer != nil || streamsToBrowser else { return }

        ensureTextureLocked(device: device, width: width, height: height)
        guard let texture else { return }

        let region = MTLRegionMake2D(0, 0, width, height)
        // Anonymous C enum constants import as Int; normalize so the match compiles either way.
        switch pixelFormat {
        case UInt32(KP_PIXEL_FORMAT_XRGB8888):
            texture.replace(region: region, mipmapLevel: 0, withBytes: data, bytesPerRow: pitch)
            if streamsToBrowser {
                TVStreamServer.shared.submitFrame(pixels: data, width: width, height: height, bytesPerRow: pitch)
            }

        case UInt32(KP_PIXEL_FORMAT_RGB565):
            convert16BitLocked(src: data, width: width, height: height, pitch: pitch, lut: Self.rgb565LUT)
            scratchBGRA.withUnsafeBytes { rawBuf in
                if let base = rawBuf.baseAddress {
                    texture.replace(region: region, mipmapLevel: 0, withBytes: base, bytesPerRow: width * 4)
                    if streamsToBrowser {
                        TVStreamServer.shared.submitFrame(pixels: base, width: width, height: height, bytesPerRow: width * 4)
                    }
                }
            }

        default: // KP_PIXEL_FORMAT_0RGB1555
            convert16BitLocked(src: data, width: width, height: height, pitch: pitch, lut: Self.rgb1555LUT)
            scratchBGRA.withUnsafeBytes { rawBuf in
                if let base = rawBuf.baseAddress {
                    texture.replace(region: region, mipmapLevel: 0, withBytes: base, bytesPerRow: width * 4)
                    if streamsToBrowser {
                        TVStreamServer.shared.submitFrame(pixels: base, width: width, height: height, bytesPerRow: width * 4)
                    }
                }
            }
        }

        if let phoneLayer {
            drawLocked(texture: texture, layer: phoneLayer, commandQueue: commandQueue, pipelineState: pipelineState)
        }
        if let tvLayer {
            drawLocked(texture: texture, layer: tvLayer, commandQueue: commandQueue, pipelineState: pipelineState)
        }
    }

    public func teardown() {
        lock.lock()
        texture = nil
        textureWidth = 0
        textureHeight = 0
        scratchBGRA.removeAll(keepingCapacity: false)
        metalLayer = nil
        externalLayer = nil
        lock.unlock()
    }

    private func redrawLastFrameIfPaused() {
        lock.lock()
        defer { lock.unlock() }
        guard let texture, let commandQueue, let pipelineState else { return }
        for layer in [Self.usable(metalLayer), Self.usable(externalLayer)].compactMap({ $0 }) {
            drawLocked(texture: texture, layer: layer, commandQueue: commandQueue, pipelineState: pipelineState)
        }
    }

    private func ensureTextureLocked(device: MTLDevice, width: Int, height: Int) {
        if texture != nil && textureWidth == width && textureHeight == height {
            return
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        texture = device.makeTexture(descriptor: desc)
        textureWidth = width
        textureHeight = height
    }

    private func convert16BitLocked(
        src: UnsafeRawPointer,
        width: Int,
        height: Int,
        pitch: Int,
        lut: [UInt32]
    ) {
        let count = width * height
        if scratchBGRA.count < count {
            scratchBGRA = [UInt32](repeating: 0xFF000000, count: count)
        }
        let srcBytes = src.assumingMemoryBound(to: UInt8.self)
        scratchBGRA.withUnsafeMutableBufferPointer { dst in
            lut.withUnsafeBufferPointer { lutPtr in
                guard let dstBase = dst.baseAddress, let lutBase = lutPtr.baseAddress else { return }
                for y in 0..<height {
                    let rowPtr = UnsafeRawPointer(srcBytes.advanced(by: y * pitch)).assumingMemoryBound(to: UInt16.self)
                    let dstRow = dstBase.advanced(by: y * width)
                    for x in 0..<width {
                        dstRow[x] = lutBase[Int(rowPtr[x])]
                    }
                }
            }
        }
    }

    private func drawLocked(
        texture: MTLTexture,
        layer: CAMetalLayer,
        commandQueue: MTLCommandQueue,
        pipelineState: MTLRenderPipelineState
    ) {
        autoreleasepool {
            guard let drawable = layer.nextDrawable(),
                  let commandBuffer = commandQueue.makeCommandBuffer() else {
                return
            }

            let passDesc = MTLRenderPassDescriptor()
            passDesc.colorAttachments[0].texture = drawable.texture
            passDesc.colorAttachments[0].loadAction = .clear
            passDesc.colorAttachments[0].storeAction = .store
            passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDesc) else {
                return
            }

            let dw = Float(max(layer.drawableSize.width, 1))
            let dh = Float(max(layer.drawableSize.height, 1))
            let viewAspect = dw / dh
            let targetAspect = max(aspectRatio, 0.1)

            var scaleX: Float = 1.0
            var scaleY: Float = 1.0
            if viewAspect > targetAspect {
                scaleX = targetAspect / viewAspect
            } else {
                scaleY = viewAspect / targetAspect
            }
            var uniforms = QuadUniforms(scale: SIMD2<Float>(scaleX, scaleY))

            encoder.setRenderPipelineState(pipelineState)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<QuadUniforms>.stride, index: 0)
            var filter = FilterUniforms(
                mode: screenFilterMode,
                sourceSize: SIMD2<Float>(Float(texture.width), Float(texture.height)),
                outputSize: SIMD2<Float>(dw * scaleX, dh * scaleY)
            )
            encoder.setFragmentBytes(&filter, length: MemoryLayout<FilterUniforms>.stride, index: 0)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.setFragmentSamplerState(useNearestFilter ? nearestSampler : linearSampler, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            encoder.endEncoding()

            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
    }
}
