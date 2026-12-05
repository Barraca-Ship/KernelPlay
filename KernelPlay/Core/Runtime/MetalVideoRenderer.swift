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

    /// What a draw needs, captured under the lock so presenting can run without it.
    private struct FrameToDraw {
        let texture: MTLTexture
        let layers: [CAMetalLayer]
        let aspectRatio: Float
        let filterMode: UInt32
        let sampler: MTLSamplerState?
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
    /// Frames are uploaded round-robin into these textures, so the CPU never overwrites one the
    /// GPU is still sampling for an earlier frame. `inFlight` holds one permit per texture: a
    /// permit is taken before an upload and returned when the GPU finishes that frame.
    private static let textureSlots = 3
    private var textures: [MTLTexture] = []
    private var currentSlot = 0
    private let inFlight = DispatchSemaphore(value: MetalVideoRenderer.textureSlots)
    private var textureWidth: Int = 0
    private var textureHeight: Int = 0
    /// Latest uploaded frame (screenshots, redraws while paused).
    private var texture: MTLTexture? { textures.isEmpty ? nil : textures[currentSlot] }
    private var scratchBGRA: [UInt32] = []

    private var aspectRatio: Float = 4.0 / 3.0
    private var useNearestFilter: Bool = true
    private var isPaused: Bool = false
    /// When the core last delivered a frame (`DispatchTime` uptime), to tell a running game from
    /// one whose core stopped sending frames (stalled, loading, duplicating frames).
    private var lastUploadUptime: UInt64 = 0
    private static let idleRedrawThresholdNanos: UInt64 = 100_000_000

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
        redrawLastFrameIfIdle()
    }

    private static func usable(_ layer: CAMetalLayer?) -> CAMetalLayer? {
        guard let layer, layer.drawableSize.width >= 1, layer.drawableSize.height >= 1 else { return nil }
        return layer
    }

    public func setNearestFilter(_ enabled: Bool) {
        lock.lock()
        useNearestFilter = enabled
        lock.unlock()
        redrawLastFrameIfIdle()
    }

    /// Screen filter drawn by the fragment shader (see `ScreenFilter`).
    public func setScreenFilter(_ filter: ScreenFilter) {
        lock.lock()
        screenFilterMode = filter.shaderMode
        lock.unlock()
        redrawLastFrameIfIdle()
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

        // Wait for a texture slot the GPU has finished with. If it is this far behind, drop the
        // frame instead of stalling emulation (and the audio it feeds).
        guard inFlight.wait(timeout: .now() + .milliseconds(100)) == .success else { return }

        lock.lock()
        let frame = uploadFrameLocked(data: data, width: width, height: height, pitch: pitch, pixelFormat: pixelFormat)
        lock.unlock()

        // Drawn without the lock: `nextDrawable()` can block for up to a second, and the main
        // thread takes the lock to pause, change filters or take screenshots.
        guard let frame, !frame.layers.isEmpty else {
            inFlight.signal()
            return
        }
        present(frame)
    }

    /// Copies the core's frame into the next texture slot. Returns what to draw, or nil when
    /// there is nothing to do (paused, or no surface and no browser TV).
    private func uploadFrameLocked(
        data: UnsafeRawPointer,
        width: Int,
        height: Int,
        pitch: Int,
        pixelFormat: UInt32
    ) -> FrameToDraw? {
        guard !isPaused,
              let device,
              commandQueue != nil,
              pipelineState != nil else {
            return nil
        }
        let phoneLayer = Self.usable(metalLayer)
        let tvLayer = Self.usable(externalLayer)
        let streamsToBrowser = TVStreamServer.shared.wantsFrame()
        guard phoneLayer != nil || tvLayer != nil || streamsToBrowser else { return nil }

        ensureTexturesLocked(device: device, width: width, height: height)
        guard !textures.isEmpty else { return nil }
        let slot = (currentSlot + 1) % textures.count
        let texture = textures[slot]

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

        currentSlot = slot
        lastUploadUptime = DispatchTime.now().uptimeNanoseconds
        return frameToDrawLocked(texture: texture, layers: [phoneLayer, tvLayer].compactMap { $0 })
    }

    private func frameToDrawLocked(texture: MTLTexture, layers: [CAMetalLayer]) -> FrameToDraw {
        FrameToDraw(
            texture: texture,
            layers: layers,
            aspectRatio: aspectRatio,
            filterMode: screenFilterMode,
            sampler: useNearestFilter ? nearestSampler : linearSampler
        )
    }

    public func teardown() {
        lock.lock()
        textures = []
        currentSlot = 0
        textureWidth = 0
        textureHeight = 0
        scratchBGRA.removeAll(keepingCapacity: false)
        metalLayer = nil
        externalLayer = nil
        lock.unlock()
    }

    /// Shows the last frame again after a filter or surface change. Only needed while paused or
    /// while the core sends no frames: a running game shows the change on its next frame, and
    /// skipping the redraw then avoids racing the emulation thread for texture slots.
    private func redrawLastFrameIfIdle() {
        // Runs on the main thread, so it never waits for a texture slot.
        guard inFlight.wait(timeout: .now()) == .success else { return }
        lock.lock()
        var frame: FrameToDraw?
        let sinceLastUpload = DispatchTime.now().uptimeNanoseconds &- lastUploadUptime
        if isPaused || sinceLastUpload > Self.idleRedrawThresholdNanos, let texture {
            frame = frameToDrawLocked(
                texture: texture,
                layers: [Self.usable(metalLayer), Self.usable(externalLayer)].compactMap { $0 }
            )
        }
        lock.unlock()
        guard let frame, !frame.layers.isEmpty else {
            inFlight.signal()
            return
        }
        present(frame)
    }

    private func ensureTexturesLocked(device: MTLDevice, width: Int, height: Int) {
        if !textures.isEmpty && textureWidth == width && textureHeight == height {
            return
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        var created: [MTLTexture] = []
        for _ in 0..<Self.textureSlots {
            guard let texture = device.makeTexture(descriptor: desc) else { break }
            created.append(texture)
        }
        currentSlot = 0
        // With fewer slots than permits the CPU could overwrite a texture the GPU is still
        // sampling. Keep none (frames are dropped) and try again on the next frame.
        guard created.count == Self.textureSlots else {
            textures = []
            textureWidth = 0
            textureHeight = 0
            return
        }
        // Command buffers still in flight keep the previous textures alive until they finish.
        textures = created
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

    /// Draws `frame` on each of its surfaces in one command buffer and returns the texture slot
    /// permit once the GPU is done with it.
    private func present(_ frame: FrameToDraw) {
        let slotRelease = inFlight
        guard let commandQueue,
              let pipelineState,
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            slotRelease.signal()
            return
        }
        commandBuffer.addCompletedHandler { _ in slotRelease.signal() }
        autoreleasepool {
            for layer in frame.layers {
                guard let drawable = layer.nextDrawable() else { continue }
                if encode(
                    frame,
                    into: drawable.texture,
                    drawableSize: layer.drawableSize,
                    commandBuffer: commandBuffer,
                    pipelineState: pipelineState
                ) {
                    commandBuffer.present(drawable)
                }
            }
            commandBuffer.commit()
        }
    }

    private func encode(
        _ frame: FrameToDraw,
        into target: MTLTexture,
        drawableSize: CGSize,
        commandBuffer: MTLCommandBuffer,
        pipelineState: MTLRenderPipelineState
    ) -> Bool {
        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = target
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].storeAction = .store
        passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDesc) else {
            return false
        }

        let dw = Float(max(drawableSize.width, 1))
        let dh = Float(max(drawableSize.height, 1))
        let viewAspect = dw / dh
        let targetAspect = max(frame.aspectRatio, 0.1)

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
            mode: frame.filterMode,
            sourceSize: SIMD2<Float>(Float(frame.texture.width), Float(frame.texture.height)),
            outputSize: SIMD2<Float>(dw * scaleX, dh * scaleY)
        )
        encoder.setFragmentBytes(&filter, length: MemoryLayout<FilterUniforms>.stride, index: 0)
        encoder.setFragmentTexture(frame.texture, index: 0)
        encoder.setFragmentSamplerState(frame.sampler, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        return true
    }
}
