import Foundation

/// Static description of the device the optimizer tunes for: SoC generation, RAM and JIT.
public struct DeviceProfile: Equatable, Sendable {
    /// Coarse performance class used to pick the starting quality per console.
    public enum Tier: Int, Codable, Comparable, CaseIterable, Sendable {
        /// A12/A13 class (iPhone XS, 11, SE 2).
        case entry = 0
        /// A14/A15 class (iPhone 12, 13, 14, SE 3).
        case mid = 1
        /// A16/A17 Pro class (iPhone 14 Pro, 15, 15 Pro).
        case high = 2
        /// A18 and newer, M-series iPads.
        case flagship = 3

        public static func < (lhs: Tier, rhs: Tier) -> Bool { lhs.rawValue < rhs.rawValue }

        public var label: String {
            switch self {
            case .entry: return "Básico"
            case .mid: return "Medio"
            case .high: return "Alto"
            case .flagship: return "Tope de gama"
            }
        }
    }

    /// Hardware model identifier, e.g. `iPhone15,2`.
    public let machine: String
    public let tier: Tier
    public let memoryGB: Double
    public let performanceCores: Int

    public static let current: DeviceProfile = {
        let machine = Self.machineIdentifier()
        let memoryGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
        return DeviceProfile(
            machine: machine,
            tier: Self.tier(machine: machine, memoryGB: memoryGB),
            memoryGB: memoryGB,
            performanceCores: Self.performanceCoreCount()
        )
    }()

    /// JIT is only available while a debugger/enabler marked the process CS_DEBUGGED.
    public var jitAvailable: Bool { kp_is_jit_enabled() }

    static func tier(machine: String, memoryGB: Double) -> Tier {
        if machine.hasPrefix("iPhone"), let major = Self.majorVersion(machine, prefix: "iPhone") {
            switch major {
            case ..<13: return .entry          // iPhone11,x = A12, iPhone12,x = A13
            case 13: return .mid               // A14
            case 14: return .mid               // A15 (13 series, SE 3, 14/14 Plus)
            case 15: return .high              // A16 (14 Pro, 15/15 Plus)
            case 16: return .high              // A17 Pro (15 Pro)
            default: return .flagship          // A18+ (16 series and newer)
            }
        }
        if machine.hasPrefix("iPad"), let major = Self.majorVersion(machine, prefix: "iPad") {
            // iPad13,4+ are M1 or newer; iPad14,x are M2/A15; older iPads fall back to RAM.
            if major >= 13 && memoryGB >= 7.5 { return .flagship }
        }
        // Simulator, unknown or future models: classify by RAM.
        switch memoryGB {
        case 7.5...: return .flagship
        case 5.5...: return .high
        case 3.5...: return .mid
        default: return .entry
        }
    }

    private static func majorVersion(_ machine: String, prefix: String) -> Int? {
        let rest = machine.dropFirst(prefix.count)
        guard let comma = rest.firstIndex(of: ",") else { return nil }
        return Int(rest[rest.startIndex..<comma])
    }

    private static func machineIdentifier() -> String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] {
            return simulated
        }
        var systemInfo = utsname()
        uname(&systemInfo)
        return withUnsafeBytes(of: &systemInfo.machine) { buffer in
            let bytes = buffer.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    private static func performanceCoreCount() -> Int {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.perflevel0.physicalcpu", &value, &size, nil, 0) == 0, value > 0 {
            return Int(value)
        }
        return max(1, ProcessInfo.processInfo.activeProcessorCount / 2)
    }
}
