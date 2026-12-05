import AVFoundation
import Foundation
import os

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
    private static let log = Logger(subsystem: "com.kernelplay.app", category: "audio")
    /// Extra attempts after a failed engine start, 0.5 s, 1 s and 2 s apart.
    private static let maxStartRetries = 3

    private let context: AudioRingContext
    private let lock = NSLock()
    /// Runs the work triggered by system notifications, which arrive on arbitrary threads.
    private let controlQueue = DispatchQueue(label: "com.kernelplay.audio.control")
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var outputSampleRate: Double = 48_000.0
    private var observers: [NSObjectProtocol] = []
    /// Between `start()` and `stop()`: the game wants sound, even while the engine is down.
    private var isStarted = false
    private var isPaused = false
    /// A call, alarm or Siri owns the audio hardware until the interruption ends.
    private var isInterrupted = false
    private var startRetries = 0
    /// Bumped by `start()` and `stop()` so retries scheduled for an earlier session do nothing.
    private var sessionGeneration = 0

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

        isStarted = true
        isPaused = false
        isInterrupted = false
        startRetries = 0
        sessionGeneration &+= 1
        configureAudioSession()
        installObserversLocked()
        rebuildEngineLocked()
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
        // An interruption whose end was never delivered must not keep the game silent forever.
        isInterrupted = false
        startRetries = 0
        ensureRunningLocked()
    }

    public func stop() {
        lock.lock()
        let observers = self.observers
        self.observers = []
        let runningEngine = engine
        engine = nil
        sourceNode = nil
        isStarted = false
        isPaused = false
        isInterrupted = false
        sessionGeneration &+= 1
        lock.unlock()

        for observer in observers {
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

    // MARK: - Engine (all `…Locked` methods expect `lock` to be held)

    private static func currentHardwareRate() -> Double {
        max(AVAudioSession.sharedInstance().sampleRate, 44_100.0)
    }

    /// Builds a fresh engine for the current hardware sample rate and starts it if the game is
    /// playing. Used at start and whenever the output hardware changes (AirPods, HDMI, CarPlay,
    /// media services restarting): the old graph is tied to the previous format.
    private func rebuildEngineLocked() {
        guard isStarted else { return }
        engine?.stop()
        engine = nil
        sourceNode = nil

        let hwRate = Self.currentHardwareRate()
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

        let newEngine = AVAudioEngine()
        newEngine.attach(node)
        newEngine.connect(node, to: newEngine.mainMixerNode, format: format)
        engine = newEngine
        sourceNode = node
        outputSampleRate = hwRate
        startEngineLocked()
    }

    /// Starts the engine unless the game is paused or the hardware is taken. A failed start
    /// (hardware busy) is retried a few times; `resume()`, the end of an interruption and route
    /// changes try again too.
    private func startEngineLocked() {
        guard isStarted, !isPaused, !isInterrupted, let engine, !engine.isRunning else { return }
        kp_audio_ring_reset(context.ring)
        try? AVAudioSession.sharedInstance().setActive(true)
        do {
            try engine.start()
            startRetries = 0
        } catch {
            Self.log.error("Audio engine start failed: \(error.localizedDescription, privacy: .public)")
            scheduleRetryLocked()
        }
    }

    /// Restarts the engine if the game should be playing, rebuilding it when the hardware rate
    /// no longer matches the graph.
    private func ensureRunningLocked() {
        guard isStarted, !isPaused, !isInterrupted else { return }
        if engine == nil || Self.currentHardwareRate() != outputSampleRate {
            rebuildEngineLocked()
        } else {
            startEngineLocked()
        }
    }

    private func scheduleRetryLocked() {
        guard startRetries < Self.maxStartRetries else { return }
        let delay = 0.5 * pow(2.0, Double(startRetries))
        startRetries += 1
        let generation = sessionGeneration
        controlQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            guard generation == self.sessionGeneration else { return }
            self.ensureRunningLocked()
        }
    }

    // MARK: - System notifications

    /// Runs `work` with the lock held, on the control queue. Engine notifications must not be
    /// handled synchronously: the engine may still be reconfiguring on the posting thread.
    private func onControlQueue(_ work: @escaping (CoreAudioOutput) -> Void) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            work(self)
        }
    }

    private func installObserversLocked() {
        let center = NotificationCenter.default
        for observer in observers {
            center.removeObserver(observer)
        }
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] notification in
                self?.handleInterruption(notification)
            },
            // Headphones, AirPods or a dock appearing or disappearing.
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] _ in
                self?.onControlQueue { $0.ensureRunningLocked() }
            },
            // The audio daemon restarted: every engine object is invalid now.
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { [weak self] _ in
                self?.onControlQueue { output in
                    output.configureAudioSession()
                    output.rebuildEngineLocked()
                }
            },
            // The engine stopped itself because the hardware format changed.
            center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { [weak self] notification in
                guard let changed = notification.object as? AVAudioEngine else { return }
                let changedID = ObjectIdentifier(changed)
                self?.onControlQueue { output in
                    guard let current = output.engine, ObjectIdentifier(current) == changedID else { return }
                    output.rebuildEngineLocked()
                }
            },
        ]
    }

    private func handleInterruption(_ notification: Notification) {
        guard let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else {
            return
        }
        onControlQueue { output in
            switch type {
            case .began:
                // The system already stopped the engine. Route changes must not restart it
                // while the call or alarm holds the hardware.
                output.isInterrupted = true
            case .ended:
                output.isInterrupted = false
                output.startRetries = 0
                output.ensureRunningLocked()
            @unknown default:
                break
            }
        }
    }
}
