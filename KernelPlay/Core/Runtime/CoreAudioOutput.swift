import AVFoundation
import Foundation

private final class AudioRingContext: @unchecked Sendable {
    let ring: OpaquePointer
    let sourceSampleRatePtr: UnsafeMutablePointer<Double>

    init(capacityFrames: Int, initialSourceRate: Double) {
        guard let rb = kp_audio_ring_create(capacityFrames) else {
            fatalError("Failed to allocate KPAudioRingBuffer")
        }
        self.ring = rb
        self.sourceSampleRatePtr = UnsafeMutablePointer<Double>.allocate(capacity: 1)
        self.sourceSampleRatePtr.initialize(to: initialSourceRate)
    }

    deinit {
        kp_audio_ring_destroy(ring)
        sourceSampleRatePtr.deallocate()
    }
}

public final class CoreAudioOutput: @unchecked Sendable {
    private let context: AudioRingContext
    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var outputSampleRate: Double = 48_000.0
    private var interruptionObserver: NSObjectProtocol?
    private var isStarted = false
    private var isPaused = false

    public init(capacityFrames: Int = 8192, initialSourceRate: Double = 44_100.0) {
        self.context = AudioRingContext(
            capacityFrames: capacityFrames,
            initialSourceRate: initialSourceRate
        )
    }

    public func setSourceSampleRate(_ sampleRate: Double) {
        guard sampleRate > 1_000.0 else { return }
        context.sourceSampleRatePtr.pointee = sampleRate
    }

    public func pushSamples(_ framesPtr: UnsafePointer<Int16>, frameCount: Int) {
        guard frameCount > 0 else { return }
        _ = kp_audio_ring_write(context.ring, framesPtr, frameCount)
        TVStreamServer.shared.submitAudio(framesPtr, frameCount: frameCount, sampleRate: context.sourceSampleRatePtr.pointee)
    }

    public func start() {
        lock.lock()
        defer { lock.unlock() }
        if isStarted { return }

        configureAudioSession()

        let hwRate = max(AVAudioSession.sharedInstance().sampleRate, 44_100.0)
        outputSampleRate = hwRate

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: hwRate,
            channels: 2,
            interleaved: false
        ) else {
            return
        }

        let ringBox = context
        let renderRate = hwRate

        let node = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard buffers.count >= 2,
                  let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) else {
                for buf in buffers {
                    if let data = buf.mData {
                        memset(data, 0, Int(buf.mDataByteSize))
                    }
                }
                return noErr
            }

            let sourceRate = ringBox.sourceSampleRatePtr.pointee
            _ = kp_audio_ring_read_resampled_float(
                ringBox.ring,
                left,
                right,
                Int(frameCount),
                sourceRate,
                renderRate
            )
            // A browser TV is playing the sound: keep draining the ring but stay silent here.
            if TVStreamServer.muteLocalAudio {
                memset(left, 0, Int(frameCount) * MemoryLayout<Float>.size)
                memset(right, 0, Int(frameCount) * MemoryLayout<Float>.size)
            }
            return noErr
        }

        let engine = AVAudioEngine()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)

        kp_audio_ring_reset(context.ring)

        do {
            try engine.start()
            self.engine = engine
            self.sourceNode = node
            self.isStarted = true
            self.isPaused = false
            installInterruptionObserver()
        } catch {
            engine.stop()
        }
    }

    public func pause() {
        lock.lock()
        defer { lock.unlock() }
        isPaused = true
        engine?.pause()
        kp_audio_ring_reset(context.ring)
    }

    public func resume() {
        lock.lock()
        defer { lock.unlock() }
        isPaused = false
        guard let engine else { return }
        if !engine.isRunning {
            try? AVAudioSession.sharedInstance().setActive(true)
            try? engine.start()
        }
    }

    public func stop() {
        lock.lock()
        let observer = interruptionObserver
        interruptionObserver = nil
        let runningEngine = engine
        engine = nil
        sourceNode = nil
        isStarted = false
        isPaused = false
        lock.unlock()

        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
        runningEngine?.stop()
        kp_audio_ring_reset(context.ring)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Plays over other apps' audio (Spotify, podcasts…) instead of stopping them.
    /// Set from `GameplayPrefs.mixAudioWithOthers` before a game starts.
    nonisolated(unsafe) public static var mixWithOthers = false

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: Self.mixWithOthers ? [.mixWithOthers] : [])
        try? session.setPreferredIOBufferDuration(0.01)
        try? session.setActive(true)
    }

    private func installInterruptionObserver() {
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let self,
                  let userInfo = notification.userInfo,
                  let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeValue) else {
                return
            }
            if type == .ended {
                self.lock.lock()
                let shouldResume = self.isStarted && !self.isPaused
                let eng = self.engine
                self.lock.unlock()
                if shouldResume, let eng, !eng.isRunning {
                    try? AVAudioSession.sharedInstance().setActive(true)
                    try? eng.start()
                }
            }
        }
    }
}
