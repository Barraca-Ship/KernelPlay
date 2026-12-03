import CryptoKit
import Foundation
import Observation

public enum SystemFileValidationError: LocalizedError {
    case unreadableFile
    case fileTooSmall(expectedMin: Int64, actual: Int64)
    case unexpectedExactSize(expected: Int64, actual: Int64)
    case invalidKeyFileSyntax(String)

    public var errorDescription: String? {
        switch self {
        case .unreadableFile:
            return "No se pudo leer el archivo seleccionado."
        case .fileTooSmall(let expectedMin, let actual):
            return "El archivo es demasiado pequeño (\(actual) B; mínimo esperado \(expectedMin) B)."
        case .unexpectedExactSize(let expected, let actual):
            return "Tamaño incorrecto (\(actual) bytes). Se esperaban exactamente \(expected) bytes (512 KB)."
        case .invalidKeyFileSyntax(let detail):
            return "Estructura de claves inválida: \(detail)"
        }
    }
}

/// Manages legal user-supplied keys, firmware, and BIOS files inside `Documents/SystemFiles/`.
/// Never ships or embeds any proprietary assets.
@MainActor
@Observable
public final class SystemFilesManager {
    public static let shared = SystemFilesManager()

    public private(set) var importedRecords: [String: ImportedSystemFileRecord] = [:]

    private let manifestURL: URL
    private let fileManager = FileManager.default

    private init() {
        StorageLayout.ensurePersistentDirectoriesExist()
        self.manifestURL = StorageLayout.appDataDirectory.appendingPathComponent("system_files_index.json")
        loadRecords()
    }

    public func record(for requirementID: String) -> ImportedSystemFileRecord? {
        importedRecords[requirementID]
    }

    public func missingMandatoryRequirements(for consoleID: ConsoleID) -> [SystemKeyRequirement] {
        SystemKeyRequirement.requirements(for: consoleID).filter { req in
            guard req.isMandatory else { return false }
            guard let record = importedRecords[req.id] else { return true }
            return !record.isValid
        }
    }

    public func readiness(for consoleID: ConsoleID, jitEnabled: Bool, deviceMemory: DeviceMemoryProfile) -> CoreReadinessState {
        let missing = missingMandatoryRequirements(for: consoleID)
        if !missing.isEmpty {
            return .missingSystemFiles(missing.map(\.displayName))
        }

        let spec = consoleID.spec
        if spec.tier == .tier1 && !deviceMemory.meetsSwitchRAMRecommendation {
            if !jitEnabled {
                return .requiresJIT
            }
            return .lowRAMWarning(recommendedGB: spec.minimumRAMGB)
        }

        switch spec.jitRequirement {
        case .mandatory:
            return jitEnabled ? .ready : .requiresJIT
        case .recommended:
            return jitEnabled ? .ready : .recommendedJITWithFallback
        case .optional, .none:
            return .ready
        }
    }

    public func readiness(for game: Game, jitEnabled: Bool, deviceMemory: DeviceMemoryProfile) -> CoreReadinessState {
        if let formatWarning = game.formatValidation.warningMessage, !game.isStreamableFormat {
            return .unsupportedFormat(formatWarning)
        }

        let consoleState = readiness(for: game.console, jitEnabled: jitEnabled, deviceMemory: deviceMemory)
        if case .ready = consoleState, game.requiresJIT && !jitEnabled {
            return .requiresJIT
        }
        return consoleState
    }

    @discardableResult
    public func importSystemFile(from sourceURL: URL, for requirement: SystemKeyRequirement) throws -> ImportedSystemFileRecord {
        let didAccess = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        guard let data = try? Data(contentsOf: sourceURL, options: .alwaysMapped) else {
            throw SystemFileValidationError.unreadableFile
        }

        let byteCount = Int64(data.count)
        if let exact = requirement.exactByteCount, byteCount != exact {
            throw SystemFileValidationError.unexpectedExactSize(expected: exact, actual: byteCount)
        }
        if byteCount < requirement.minimumByteCount {
            throw SystemFileValidationError.fileTooSmall(expectedMin: requirement.minimumByteCount, actual: byteCount)
        }

        let validationDetail = try validateStructure(data: data, requirement: requirement)
        let digest = SHA256.hash(data: data)
        let sha256Hex = digest.map { String(format: "%02x", $0) }.joined()

        let consoleDir = StorageLayout.systemFilesDirectory(console: requirement.consoleID)
        try fileManager.createDirectory(at: consoleDir, withIntermediateDirectories: true)

        let targetFileName = requirement.expectedFileNames.first ?? sourceURL.lastPathComponent
        let destinationURL = consoleDir.appendingPathComponent(targetFileName)
        if fileManager.fileExists(atPath: destinationURL.path) {
            try fileManager.removeItem(at: destinationURL)
        }
        try data.write(to: destinationURL, options: .atomic)

        let record = ImportedSystemFileRecord(
            requirementID: requirement.id,
            consoleID: requirement.consoleID,
            originalFileName: sourceURL.lastPathComponent,
            storedRelativePath: "\(requirement.consoleID.rawValue)/\(targetFileName)",
            byteCount: byteCount,
            sha256: sha256Hex,
            importedAt: .now,
            isValid: true,
            validationDetail: validationDetail
        )

        importedRecords[requirement.id] = record
        persistRecords()
        return record
    }

    public func removeSystemFile(requirementID: String) {
        guard let existing = importedRecords.removeValue(forKey: requirementID) else { return }
        let fileURL = StorageLayout.documentsRoot
            .appendingPathComponent("SystemFiles", isDirectory: true)
            .appendingPathComponent(existing.storedRelativePath)
        try? fileManager.removeItem(at: fileURL)
        persistRecords()
    }

    private func validateStructure(data: Data, requirement: SystemKeyRequirement) throws -> String {
        switch requirement.category {
        case .keys:
            guard let text = String(data: data, encoding: .utf8) else {
                throw SystemFileValidationError.invalidKeyFileSyntax("El archivo debe ser texto UTF-8 legible.")
            }
            let validLines = text
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("#") && !$0.hasPrefix(";") }
                .filter { line in
                    let parts = line.split(separator: "=", maxSplits: 1)
                    guard parts.count == 2 else { return false }
                    let hexValue = parts[1].trimmingCharacters(in: .whitespaces)
                    return hexValue.count >= 16 && hexValue.allSatisfy(\.isHexDigit)
                }

            guard !validLines.isEmpty else {
                throw SystemFileValidationError.invalidKeyFileSyntax("No se encontraron pares `nombre_clave = hex` válidos.")
            }
            return "Estructura verificada (\(validLines.count) claves hex)"

        case .bios:
            return "BIOS verificada (\(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)))"

        case .firmware:
            if requirement.allowedExtensions == ["zip"] {
                guard data.starts(with: [0x50, 0x4B, 0x03, 0x04]) else {
                    throw SystemFileValidationError.invalidKeyFileSyntax("El firmware debe ser un archivo .zip (cabecera PK).")
                }
                return "Paquete de firmware .zip verificado (\(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)))"
            }
            return "Módulo de firmware verificado (\(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)))"
        }
    }

    private func loadRecords() {
        guard let data = try? Data(contentsOf: manifestURL),
              let decoded = try? JSONDecoder().decode([String: ImportedSystemFileRecord].self, from: data) else {
            return
        }
        // Verify stored files still exist on disk
        var verified: [String: ImportedSystemFileRecord] = [:]
        for (key, record) in decoded {
            let fullPath = StorageLayout.documentsRoot
                .appendingPathComponent("SystemFiles", isDirectory: true)
                .appendingPathComponent(record.storedRelativePath)
            if fileManager.fileExists(atPath: fullPath.path) {
                verified[key] = record
            }
        }
        importedRecords = verified
    }

    private func persistRecords() {
        guard let data = try? JSONEncoder().encode(importedRecords) else { return }
        try? data.write(to: manifestURL, options: .atomic)
    }
}
