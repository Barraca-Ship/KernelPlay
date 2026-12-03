import Foundation

public enum SystemFileCategory: String, Codable, Sendable {
    case keys
    case firmware
    case bios
}

/// Describes a legal user-supplied system file (keys, firmware, BIOS).
/// KernelPlay NEVER bundles proprietary keys, firmware, or BIOS files.
public struct SystemKeyRequirement: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let consoleID: ConsoleID
    public let category: SystemFileCategory
    public let displayName: String
    public let expectedFileNames: [String]
    public let allowedExtensions: [String]
    public let isMandatory: Bool
    public let minimumByteCount: Int64
    public let exactByteCount: Int64?
    public let helpSummary: String

    public init(
        id: String,
        consoleID: ConsoleID,
        category: SystemFileCategory,
        displayName: String,
        expectedFileNames: [String],
        allowedExtensions: [String],
        isMandatory: Bool,
        minimumByteCount: Int64,
        exactByteCount: Int64? = nil,
        helpSummary: String
    ) {
        self.id = id
        self.consoleID = consoleID
        self.category = category
        self.displayName = displayName
        self.expectedFileNames = expectedFileNames
        self.allowedExtensions = allowedExtensions
        self.isMandatory = isMandatory
        self.minimumByteCount = minimumByteCount
        self.exactByteCount = exactByteCount
        self.helpSummary = helpSummary
    }

    public static let allRequirements: [SystemKeyRequirement] = [
        SystemKeyRequirement(
            id: "switch-prod-keys",
            consoleID: .switch,
            category: .keys,
            displayName: "Switch prod.keys",
            expectedFileNames: ["prod.keys", "title.keys"],
            allowedExtensions: ["keys", "txt"],
            isMandatory: true,
            minimumByteCount: 512,
            helpSummary: "Claves de descifrado extraídas legalmente de tu consola Nintendo Switch para LibHac."
        ),
        SystemKeyRequirement(
            id: "switch-firmware",
            consoleID: .switch,
            category: .firmware,
            displayName: "Switch Firmware (.nca / paquete)",
            expectedFileNames: ["firmware.nca", "boot.nca"],
            allowedExtensions: ["nca", "bin"],
            isMandatory: true,
            minimumByteCount: 65_536,
            helpSummary: "Módulos NCA del firmware del sistema dumpeados de tu Switch (se validan localmente)."
        ),
        SystemKeyRequirement(
            id: "3ds-aes-keys",
            consoleID: .threeDS,
            category: .keys,
            displayName: "3DS aes_keys.txt",
            expectedFileNames: ["aes_keys.txt"],
            allowedExtensions: ["txt", "keys"],
            isMandatory: false,
            minimumByteCount: 128,
            helpSummary: "Opcional para ROMs cifradas .3ds/.cci en Azahar/Citra."
        ),
        SystemKeyRequirement(
            id: "ps1-bios",
            consoleID: .ps1,
            category: .bios,
            displayName: "PS1 BIOS (scph5501.bin)",
            expectedFileNames: ["scph5501.bin", "scph5500.bin", "scph5502.bin", "scph1001.bin"],
            allowedExtensions: ["bin", "rom"],
            isMandatory: false,
            minimumByteCount: 524_288,
            exactByteCount: 524_288,
            helpSummary: "Opcional (PCSX-ReARMed incluye HLE BIOS integrada); importar tu scph5501.bin de 512 KB mejora la compatibilidad."
        ),
        SystemKeyRequirement(
            id: "nds-bios",
            consoleID: .nds,
            category: .bios,
            displayName: "NDS BIOS / Firmware",
            expectedFileNames: ["bios7.bin", "bios9.bin", "firmware.bin"],
            allowedExtensions: ["bin"],
            isMandatory: false,
            minimumByteCount: 4_096,
            helpSummary: "Opcional; mejora compatibilidad en MelonDS/libretro."
        )
    ]

    public static func requirements(for consoleID: ConsoleID) -> [SystemKeyRequirement] {
        allRequirements.filter { $0.consoleID == consoleID }
    }
}

public struct ImportedSystemFileRecord: Identifiable, Codable, Equatable, Sendable {
    public var id: String { requirementID }
    public let requirementID: String
    public let consoleID: ConsoleID
    public let originalFileName: String
    public let storedRelativePath: String
    public let byteCount: Int64
    public let sha256: String
    public let importedAt: Date
    public let isValid: Bool
    public let validationDetail: String

    public init(
        requirementID: String,
        consoleID: ConsoleID,
        originalFileName: String,
        storedRelativePath: String,
        byteCount: Int64,
        sha256: String,
        importedAt: Date,
        isValid: Bool,
        validationDetail: String
    ) {
        self.requirementID = requirementID
        self.consoleID = consoleID
        self.originalFileName = originalFileName
        self.storedRelativePath = storedRelativePath
        self.byteCount = byteCount
        self.sha256 = sha256
        self.importedAt = importedAt
        self.isValid = isValid
        self.validationDetail = validationDetail
    }
}
