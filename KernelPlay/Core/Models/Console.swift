import Foundation

public enum CoreTier: Int, Codable, Comparable, CaseIterable, Sendable {
    case tier1 = 1
    case tier2 = 2
    case tier3 = 3
    case tier4 = 4
    case tier5 = 5

    public static func < (lhs: CoreTier, rhs: CoreTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var label: String {
        "Tier \(rawValue)"
    }
}

public enum JITRequirement: String, Codable, Sendable {
    case mandatory
    case recommended
    case optional
    case none

    public var descriptionText: String {
        switch self {
        case .mandatory: return "JIT obligatorio"
        case .recommended: return "JIT recomendado (fallback intérprete)"
        case .optional: return "JIT opcional (fluido con IR)"
        case .none: return "Sin JIT"
        }
    }
}

public enum ConsoleID: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case `switch` = "switch"
    case wii = "wii"
    case gamecube = "gamecube"
    case threeDS = "3ds"
    case psp = "psp"
    case nds = "nds"
    case ps1 = "ps1"
    case n64 = "n64"
    case gba = "gba"
    case snes = "snes"
    case megadrive = "megadrive"

    public var id: String { rawValue }

    public var spec: ConsoleSpec {
        ConsoleSpec.catalog[self]!
    }
}

public struct ConsoleSpec: Identifiable, Hashable, Sendable {
    public let id: ConsoleID
    public let displayName: String
    public let shortName: String
    public let tier: CoreTier
    public let targetCoreName: String
    public let frameworkName: String
    public let ioHookDescription: String
    public let jitRequirement: JITRequirement
    public let minimumRAMGB: Int
    public let supportedFormats: [String]
    public let defaultBlockSizeBytes: Int
    public let maxRamBufferBytes: Int
    public let canUnloadCleanly: Bool
    public let symbolName: String
    public let accentHex: String

    public var defaultBlockSize: VFSBlockSizeOption {
        VFSBlockSizeOption(rawValue: defaultBlockSizeBytes) ?? .twoMB
    }

    public static let ordered: [ConsoleSpec] = [
        ConsoleSpec(
            id: .switch,
            displayName: "Nintendo Switch",
            shortName: "Switch",
            tier: .tier1,
            targetCoreName: "MeloVertex / MeloNX (Ryujinx)",
            frameworkName: "KernelCoreMeloVertex.framework",
            ioHookDescription: "CloudCircularStorage : LibHac.Fs.IStorage",
            jitRequirement: .mandatory,
            minimumRAMGB: 6,
            supportedFormats: ["xci", "nsp"],
            defaultBlockSizeBytes: VFSBlockSizeOption.fourMB.rawValue,
            maxRamBufferBytes: 12 * 1024 * 1024,
            canUnloadCleanly: false,
            symbolName: "switch.2",
            accentHex: "#FF3B30"
        ),
        ConsoleSpec(
            id: .wii,
            displayName: "Nintendo Wii",
            shortName: "Wii",
            tier: .tier2,
            targetCoreName: "Dolphin (OatmealDome/dolphin-ios, Vulkan/MoltenVK)",
            frameworkName: "KernelCoreDolphin.framework",
            ioHookDescription: "DiscIO::CloudBlobReader + File::IOFile → CSStreamVTable (CloudStream)",
            jitRequirement: .mandatory,
            minimumRAMGB: 4,
            supportedFormats: ["iso", "rvz", "wbfs", "gcz"],
            defaultBlockSizeBytes: VFSBlockSizeOption.twoMB.rawValue,
            maxRamBufferBytes: 24 * 1024 * 1024,
            canUnloadCleanly: true,
            symbolName: "tv.and.mediabox",
            accentHex: "#38BDF8"
        ),
        ConsoleSpec(
            id: .gamecube,
            displayName: "Nintendo GameCube",
            shortName: "GameCube",
            tier: .tier2,
            targetCoreName: "Dolphin (OatmealDome/dolphin-ios, Vulkan/MoltenVK)",
            frameworkName: "KernelCoreDolphin.framework",
            ioHookDescription: "DiscIO::CloudBlobReader + File::IOFile → CSStreamVTable (CloudStream)",
            jitRequirement: .mandatory,
            minimumRAMGB: 4,
            supportedFormats: ["iso", "rvz", "gcz"],
            defaultBlockSizeBytes: VFSBlockSizeOption.twoMB.rawValue,
            maxRamBufferBytes: 24 * 1024 * 1024,
            canUnloadCleanly: true,
            symbolName: "cube.fill",
            accentHex: "#7C5CFF"
        ),
        ConsoleSpec(
            id: .threeDS,
            displayName: "Nintendo 3DS",
            shortName: "3DS",
            tier: .tier3,
            targetCoreName: "Azahar 2127.1 (Vulkan / Dynarmic con JIT)",
            frameworkName: "KernelCoreLibretro.framework",
            ioHookDescription: "IOFile → libretro VFS v3 sobre caché circular",
            jitRequirement: .recommended,
            minimumRAMGB: 4,
            supportedFormats: ["zcci", "cci", "3ds"],
            defaultBlockSizeBytes: VFSBlockSizeOption.twoMB.rawValue,
            maxRamBufferBytes: 24 * 1024 * 1024,
            canUnloadCleanly: true,
            symbolName: "rectangle.split.1x2.fill",
            accentHex: "#F43F5E"
        ),
        ConsoleSpec(
            id: .psp,
            displayName: "PlayStation Portable",
            shortName: "PSP",
            tier: .tier4,
            targetCoreName: "PPSSPP (IR Interpreter / JIT)",
            frameworkName: "KernelCoreLibretro.framework",
            ioHookDescription: "Subclase FileLoader sobre caché circular",
            jitRequirement: .optional,
            minimumRAMGB: 3,
            supportedFormats: ["iso", "cso", "chd"],
            defaultBlockSizeBytes: VFSBlockSizeOption.twoMB.rawValue,
            maxRamBufferBytes: 24 * 1024 * 1024,
            canUnloadCleanly: true,
            symbolName: "gamecontroller.fill",
            accentHex: "#60A5FA"
        ),
        ConsoleSpec(
            id: .nds,
            displayName: "Nintendo DS",
            shortName: "NDS",
            tier: .tier5,
            targetCoreName: "libretro (melonDS DS)",
            frameworkName: "KernelCoreLibretro.framework",
            ioHookDescription: "retro_vfs_interface v3 -> CloudStreamVFS",
            jitRequirement: .none,
            minimumRAMGB: 2,
            supportedFormats: ["nds"],
            defaultBlockSizeBytes: VFSBlockSizeOption.oneMB.rawValue,
            maxRamBufferBytes: 24 * 1024 * 1024,
            canUnloadCleanly: true,
            symbolName: "rectangle.portrait.split.2x1",
            accentHex: "#A3E635"
        ),
        ConsoleSpec(
            id: .ps1,
            displayName: "PlayStation",
            shortName: "PS1",
            tier: .tier5,
            targetCoreName: "libretro (PCSX-ReARMed / SwanStation)",
            frameworkName: "KernelCoreLibretro.framework",
            ioHookDescription: "retro_vfs_interface v3 -> CloudStreamVFS",
            jitRequirement: .none,
            minimumRAMGB: 2,
            supportedFormats: ["chd", "iso", "pbp", "bin"],
            defaultBlockSizeBytes: VFSBlockSizeOption.oneMB.rawValue,
            maxRamBufferBytes: 24 * 1024 * 1024,
            canUnloadCleanly: true,
            symbolName: "opticaldisc.fill",
            accentHex: "#94A3B8"
        ),
        ConsoleSpec(
            id: .n64,
            displayName: "Nintendo 64",
            shortName: "N64",
            tier: .tier5,
            targetCoreName: "libretro (Mupen64Plus-Next)",
            frameworkName: "KernelCoreLibretro.framework",
            ioHookDescription: "Streaming por bloques / caché efímera",
            jitRequirement: .none,
            minimumRAMGB: 2,
            supportedFormats: ["z64", "n64", "v64"],
            defaultBlockSizeBytes: VFSBlockSizeOption.oneMB.rawValue,
            maxRamBufferBytes: 24 * 1024 * 1024,
            canUnloadCleanly: true,
            symbolName: "dpad.fill",
            accentHex: "#F59E0B"
        ),
        ConsoleSpec(
            id: .gba,
            displayName: "Game Boy Advance",
            shortName: "GBA",
            tier: .tier5,
            targetCoreName: "libretro / mGBA",
            frameworkName: "KernelCoreLibretro.framework",
            ioHookDescription: "Caché efímera en Library/Caches",
            jitRequirement: .none,
            minimumRAMGB: 2,
            supportedFormats: ["gba"],
            defaultBlockSizeBytes: VFSBlockSizeOption.oneMB.rawValue,
            maxRamBufferBytes: 24 * 1024 * 1024,
            canUnloadCleanly: true,
            symbolName: "rectangle.fill",
            accentHex: "#8B5CF6"
        ),
        ConsoleSpec(
            id: .snes,
            displayName: "Super Nintendo",
            shortName: "SNES",
            tier: .tier5,
            targetCoreName: "libretro (Snes9x)",
            frameworkName: "KernelCoreLibretro.framework",
            ioHookDescription: "retro_vfs_interface / lectura VFS CloudStreamVFS",
            jitRequirement: .none,
            minimumRAMGB: 2,
            supportedFormats: ["sfc", "smc", "swc", "fig"],
            defaultBlockSizeBytes: VFSBlockSizeOption.oneMB.rawValue,
            maxRamBufferBytes: 24 * 1024 * 1024,
            canUnloadCleanly: true,
            symbolName: "circle.grid.cross.fill",
            accentHex: "#EC4899"
        ),
        ConsoleSpec(
            id: .megadrive,
            displayName: "Sega Mega Drive",
            shortName: "Mega Drive",
            tier: .tier5,
            targetCoreName: "libretro (Genesis Plus GX)",
            frameworkName: "KernelCoreLibretro.framework",
            ioHookDescription: "Caché efímera en Library/Caches",
            jitRequirement: .none,
            minimumRAMGB: 2,
            supportedFormats: ["md", "gen", "smd"],
            defaultBlockSizeBytes: VFSBlockSizeOption.oneMB.rawValue,
            maxRamBufferBytes: 24 * 1024 * 1024,
            canUnloadCleanly: true,
            symbolName: "bolt.fill",
            accentHex: "#3B82F6"
        )
    ]

    public static let catalog: [ConsoleID: ConsoleSpec] = Dictionary(
        uniqueKeysWithValues: ordered.map { ($0.id, $0) }
    )
}

// MARK: - Streaming Format Validation

public enum FormatValidationResult: Equatable, Sendable {
    case valid
    case rejectedSolidCompression(format: String, explanation: String)
    case unsupportedForConsole(format: String, expected: [String])

    public var isValid: Bool {
        if case .valid = self { return true }
        return false
    }

    public var warningMessage: String? {
        switch self {
        case .valid:
            return nil
        case .rejectedSolidCompression(let format, let explanation):
            return "Formato .\(format) bloqueado en streaming: \(explanation)"
        case .unsupportedForConsole(let format, let expected):
            let allowed = expected.map { ".\($0)" }.joined(separator: ", ")
            return "El formato .\(format) no es válido para esta consola. Formatos soportados: \(allowed)."
        }
    }
}

public enum ROMFormatValidator {
    /// Solid compression formats explicitly prohibited for direct block streaming.
    public static let forbiddenSolidFormats: Set<String> = ["zip", "rar", "7z", "nsz"]

    /// Per-console containers that are installers, not bootable images, so they can never be
    /// streamed block by block.
    public static let nonBootableFormats: [ConsoleID: [String: String]] = [
        .threeDS: [
            "cia": "Los .cia son paquetes de instalación para la NAND de la 3DS, no imágenes arrancables. Conviértelo a .zcci o .cci descifrado."
        ]
    ]

    /// NKit images (`*.nkit.iso`, `*.nkit.gcz`) strip padding/update partitions and must be
    /// rebuilt before Dolphin can read them; their real extension is still iso/gcz, so the
    /// check needs the file name.
    public static let nkitExplanation =
        "Las imágenes NKit (.nkit.iso / .nkit.gcz) están recortadas y Dolphin no puede leerlas por bloques. Restáuralas a .iso con NKit o conviértelas a .rvz."

    public static func isNKitImage(fileName: String) -> Bool {
        fileName.lowercased().contains(".nkit.")
    }

    /// Validates using the file name too (catches NKit images, whose extension is iso/gcz).
    public static func validate(fileName: String, format rawFormat: String, for consoleID: ConsoleID) -> FormatValidationResult {
        if (consoleID == .gamecube || consoleID == .wii), isNKitImage(fileName: fileName) {
            return .rejectedSolidCompression(format: "nkit.iso", explanation: nkitExplanation)
        }
        return validate(format: rawFormat, for: consoleID)
    }

    public static func validate(format rawFormat: String, for consoleID: ConsoleID) -> FormatValidationResult {
        let normalized = rawFormat
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: ".", with: "")

        if forbiddenSolidFormats.contains(normalized) {
            return .rejectedSolidCompression(
                format: normalized,
                explanation: "Los archivos .\(normalized) usan compresión sólida secuencial sin índice aleatorio. Descomprímelo o conviértelo a un formato indexado por bloques (\(consoleID.spec.supportedFormats.map { ".\($0)" }.joined(separator: ", ")))."
            )
        }

        if let explanation = nonBootableFormats[consoleID]?[normalized] {
            return .rejectedSolidCompression(format: normalized, explanation: explanation)
        }

        let allowed = consoleID.spec.supportedFormats
        guard allowed.contains(normalized) else {
            return .unsupportedForConsole(format: normalized, expected: allowed)
        }

        return .valid
    }
}
