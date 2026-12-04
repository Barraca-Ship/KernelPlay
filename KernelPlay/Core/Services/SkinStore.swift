import CoreGraphics
import Foundation
import Observation
import UIKit

/// One input region of a controller skin, in the skin's mapping coordinates.
struct SkinItem {
    enum Kind {
        /// One or more inputs pressed together (e.g. ["a"], ["a", "b"]).
        case buttons([String])
        /// Four-way pad: input names for up/down/left/right.
        case dpad(up: String, down: String, left: String, right: String)
        /// Analog stick with an optional knob image.
        case thumbstick(image: String?, size: CGSize, isRight: Bool)
        /// DS touch screen area: touches pass through to the game view.
        case touchScreen
    }

    let kind: Kind
    let frame: CGRect
    let extendedEdges: UIEdgeInsets
}

/// Skin layout for one device type and orientation.
struct SkinRepresentation {
    let mappingSize: CGSize
    let assetURL: URL?
    let items: [SkinItem]
    /// Game screen frames (mapping coordinates); empty = default placement.
    let screenFrames: [CGRect]
    let translucent: Bool
}

/// A Delta-format controller skin (`.deltaskin`: a zip with `info.json` + PDF/PNG art).
struct ControllerSkin: Identifiable {
    let id: String
    let name: String
    let console: ConsoleID
    let directory: URL
    /// "edgeToEdge.portrait", "standard.landscape", …
    let representations: [String: SkinRepresentation]

    func representation(landscape: Bool, edgeToEdge: Bool) -> SkinRepresentation? {
        let orientation = landscape ? "landscape" : "portrait"
        let preferred = edgeToEdge ? ["edgeToEdge", "standard"] : ["standard", "edgeToEdge"]
        for display in preferred {
            if let rep = representations["\(display).\(orientation)"] { return rep }
        }
        return nil
    }

    static func console(forGameType identifier: String) -> ConsoleID? {
        let suffix = identifier.split(separator: ".").last.map(String.init)?.lowercased() ?? ""
        switch suffix {
        case "snes": return .snes
        case "gba": return .gba
        case "n64": return .n64
        case "ds", "nds": return .nds
        case "genesis", "megadrive", "md": return .megadrive
        case "psx", "ps1": return .ps1
        case "psp": return .psp
        case "3ds": return .threeDS
        default: return nil
        }
    }

    // MARK: - Parsing

    enum SkinError: LocalizedError {
        case missingInfo
        case invalidInfo
        case unsupportedConsole(String)
        case noIPhoneLayout

        var errorDescription: String? {
            switch self {
            case .missingInfo: return "El archivo no contiene info.json; no parece una skin de Delta."
            case .invalidInfo: return "El info.json de la skin no se puede leer."
            case .unsupportedConsole(let type): return "Esta skin es para una consola que KernelPlay no tiene (\(type))."
            case .noIPhoneLayout: return "La skin no tiene diseño para iPhone."
            }
        }
    }

    static func load(from directory: URL) throws -> ControllerSkin {
        let infoURL = directory.appendingPathComponent("info.json")
        guard let data = try? Data(contentsOf: infoURL) else { throw SkinError.missingInfo }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SkinError.invalidInfo
        }
        let name = json["name"] as? String ?? directory.lastPathComponent
        let identifier = json["identifier"] as? String ?? directory.lastPathComponent
        let gameType = json["gameTypeIdentifier"] as? String ?? ""
        guard let console = console(forGameType: gameType) else { throw SkinError.unsupportedConsole(gameType) }

        let reps = json["representations"] as? [String: Any] ?? [:]
        guard let iphone = reps["iphone"] as? [String: Any] else { throw SkinError.noIPhoneLayout }

        var parsed: [String: SkinRepresentation] = [:]
        for display in ["edgeToEdge", "standard"] {
            guard let displayDict = iphone[display] as? [String: Any] else { continue }
            for orientation in ["portrait", "landscape"] {
                guard let repDict = displayDict[orientation] as? [String: Any],
                      let rep = parseRepresentation(repDict, directory: directory) else { continue }
                parsed["\(display).\(orientation)"] = rep
            }
        }
        guard !parsed.isEmpty else { throw SkinError.noIPhoneLayout }
        return ControllerSkin(id: identifier, name: name, console: console, directory: directory, representations: parsed)
    }

    private static func parseRepresentation(_ dict: [String: Any], directory: URL) -> SkinRepresentation? {
        guard let mapping = size(dict["mappingSize"]), mapping.width > 0, mapping.height > 0 else { return nil }
        let defaultEdges = edges(dict["extendedEdges"]) ?? .zero

        var assetURL: URL?
        if let assets = dict["assets"] as? [String: String] {
            for key in ["resizable", "large", "medium", "small"] {
                if let file = assets[key], let url = resolve(file, in: directory) {
                    assetURL = url
                    break
                }
            }
        }

        var items: [SkinItem] = []
        for raw in dict["items"] as? [[String: Any]] ?? [] {
            guard let frame = rect(raw["frame"]) else { continue }
            let itemEdges = edges(raw["extendedEdges"]) ?? defaultEdges
            if let thumb = raw["thumbstick"] as? [String: Any] {
                let inputs = raw["inputs"] as? [String: String] ?? [:]
                let isRight = inputs.values.contains { $0.lowercased().contains("right") && $0.lowercased().contains("stick") && $0.lowercased().hasPrefix("right") }
                let knob = (thumb["name"] as? String).flatMap { resolve($0, in: directory) }?.lastPathComponent
                let knobSize = CGSize(width: number(thumb["width"]) ?? 0, height: number(thumb["height"]) ?? 0)
                items.append(SkinItem(kind: .thumbstick(image: knob, size: knobSize, isRight: isRight), frame: frame, extendedEdges: itemEdges))
            } else if let list = raw["inputs"] as? [String] {
                items.append(SkinItem(kind: .buttons(list), frame: frame, extendedEdges: itemEdges))
            } else if let map = raw["inputs"] as? [String: String] {
                if map["x"] != nil, map["y"] != nil {
                    items.append(SkinItem(kind: .touchScreen, frame: frame, extendedEdges: .zero))
                } else if let up = map["up"], let down = map["down"], let left = map["left"], let right = map["right"] {
                    if up.lowercased().contains("analogstick") {
                        items.append(SkinItem(kind: .thumbstick(image: nil, size: .zero, isRight: false), frame: frame, extendedEdges: itemEdges))
                    } else {
                        items.append(SkinItem(kind: .dpad(up: up, down: down, left: left, right: right), frame: frame, extendedEdges: itemEdges))
                    }
                }
            }
        }

        var screens: [CGRect] = []
        if let list = dict["screens"] as? [[String: Any]] {
            screens = list.compactMap { rect($0["outputFrame"]) }
        } else if let frame = rect(dict["gameScreenFrame"]) {
            screens = [frame]
        }

        return SkinRepresentation(
            mappingSize: mapping,
            assetURL: assetURL,
            items: items,
            screenFrames: screens,
            translucent: dict["translucent"] as? Bool ?? false
        )
    }

    /// Asset names in info.json may differ from the extracted (sanitized, flattened) file names.
    private static func resolve(_ name: String, in directory: URL) -> URL? {
        let fm = FileManager.default
        let leaf = (name as NSString).lastPathComponent
        for candidate in [leaf, LocalLibrary.safeFileName(leaf)] {
            let url = directory.appendingPathComponent(candidate)
            if fm.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    private static func number(_ value: Any?) -> CGFloat? {
        if let n = value as? NSNumber { return CGFloat(truncating: n) }
        return nil
    }

    private static func size(_ value: Any?) -> CGSize? {
        guard let d = value as? [String: Any], let w = number(d["width"]), let h = number(d["height"]) else { return nil }
        return CGSize(width: w, height: h)
    }

    private static func rect(_ value: Any?) -> CGRect? {
        guard let d = value as? [String: Any],
              let x = number(d["x"]), let y = number(d["y"]),
              let w = number(d["width"]), let h = number(d["height"]) else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private static func edges(_ value: Any?) -> UIEdgeInsets? {
        guard let d = value as? [String: Any] else { return nil }
        return UIEdgeInsets(
            top: number(d["top"]) ?? 0,
            left: number(d["left"]) ?? 0,
            bottom: number(d["bottom"]) ?? 0,
            right: number(d["right"]) ?? 0
        )
    }
}

extension SkinRepresentation {
    /// Where the skin art sits inside a container: aspect-fit, bottom-aligned.
    func skinRect(in container: CGSize) -> CGRect {
        let scale = min(container.width / mappingSize.width, container.height / mappingSize.height)
        let size = CGSize(width: mappingSize.width * scale, height: mappingSize.height * scale)
        return CGRect(x: (container.width - size.width) / 2, y: container.height - size.height, width: size.width, height: size.height)
    }

    /// Where the game picture goes inside a container.
    func screenRect(in container: CGSize, landscape: Bool) -> CGRect {
        let skin = skinRect(in: container)
        let scale = skin.width / mappingSize.width
        if let first = screenFrames.first {
            let union = screenFrames.dropFirst().reduce(first) { $0.union($1) }
            return CGRect(
                x: skin.minX + union.minX * scale,
                y: skin.minY + union.minY * scale,
                width: union.width * scale,
                height: union.height * scale
            )
        }
        if landscape {
            return CGRect(origin: .zero, size: container)
        }
        if skin.minY > container.height * 0.25 {
            return CGRect(x: 0, y: 0, width: container.width, height: skin.minY)
        }
        return CGRect(x: 0, y: 0, width: container.width, height: container.height * 0.5)
    }
}

/// Imported controller skins (`Documents/Skins/<id>/`) and the one selected per console.
@MainActor
@Observable
final class SkinStore {
    static let shared = SkinStore()

    private(set) var skins: [ControllerSkin] = []

    static var rootDirectory: URL {
        StorageLayout.documentsRoot.appendingPathComponent("Skins", isDirectory: true)
    }

    private init() {
        reload()
    }

    func reload() {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.rootDirectory, withIntermediateDirectories: true)
        let dirs = (try? fm.contentsOfDirectory(at: Self.rootDirectory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        skins = dirs
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .compactMap { try? ControllerSkin.load(from: $0) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func skins(for console: ConsoleID) -> [ControllerSkin] {
        skins.filter { $0.console == console }
    }

    func selectedSkin(for console: ConsoleID) -> ControllerSkin? {
        guard let id = GameplaySettingsStore.shared.prefs.selectedSkin[console.rawValue] else { return nil }
        return skins.first { $0.id == id && $0.console == console }
    }

    func select(_ skin: ControllerSkin?, for console: ConsoleID) {
        GameplaySettingsStore.shared.prefs.selectedSkin[console.rawValue] = skin?.id
    }

    /// Imports a `.deltaskin` (zip). Returns the imported skin.
    @discardableResult
    func importSkin(from archive: URL) throws -> ControllerSkin {
        let accessing = archive.startAccessingSecurityScopedResource()
        defer { if accessing { archive.stopAccessingSecurityScopedResource() } }

        let fm = FileManager.default
        let staging = Self.rootDirectory.appendingPathComponent(".import-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            do {
                _ = try ZipArchiveExtractor.extract(archive, into: staging, extensions: ["json", "pdf", "png", "jpg", "jpeg"])
            } catch ZipArchiveExtractor.ZipError.noGames {
                throw ControllerSkin.SkinError.missingInfo
            }
            let skin = try ControllerSkin.load(from: staging)
            let folder = LocalLibrary.safeFileName(skin.id).replacingOccurrences(of: " ", with: "_")
            let destination = Self.rootDirectory.appendingPathComponent(folder, isDirectory: true)
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: staging, to: destination)
            reload()
            let imported = try ControllerSkin.load(from: destination)
            if selectedSkin(for: imported.console) == nil {
                select(imported, for: imported.console)
            }
            return imported
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    func delete(_ skin: ControllerSkin) {
        if selectedSkin(for: skin.console)?.id == skin.id {
            select(nil, for: skin.console)
        }
        try? FileManager.default.removeItem(at: skin.directory)
        reload()
    }
}
