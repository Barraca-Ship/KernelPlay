import Foundation
import Observation
import UIKit

@MainActor
@Observable
public final class JITDetector {
    public static let shared = JITDetector()

    public private(set) var isJITEnabled: Bool = false
    public private(set) var csopsFlags: UInt32 = 0
    public private(set) var memoryProfile: DeviceMemoryProfile
    public private(set) var lastCheckedAt: Date = .now

    private var foregroundObserver: NSObjectProtocol?

    private init() {
        let phys = ProcessInfo.processInfo.physicalMemory
        let footprint = kp_get_process_memory_footprint()
        self.memoryProfile = DeviceMemoryProfile(
            physicalMemoryBytes: phys,
            currentFootprintBytes: footprint
        )
        refresh()

        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
    }

    public func refresh() {
        let flags = kp_get_csops_flags()
        let enabled = kp_is_jit_enabled()
        let footprint = kp_get_process_memory_footprint()

        self.csopsFlags = flags
        self.isJITEnabled = enabled
        self.memoryProfile = DeviceMemoryProfile(
            physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
            currentFootprintBytes: footprint
        )
        self.lastCheckedAt = .now
    }

    public func status(for console: ConsoleID) -> JITStatus {
        switch console.spec.jitRequirement {
        case .none:
            return .notRequired
        case .mandatory, .recommended, .optional:
            return isJITEnabled ? .available(csopsFlags: csopsFlags) : .unavailable(csopsFlags: csopsFlags)
        }
    }

    public var csopsFlagsHex: String {
        String(format: "0x%08X", csopsFlags)
    }
}
