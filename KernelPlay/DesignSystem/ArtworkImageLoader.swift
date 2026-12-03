import CryptoKit
import Foundation
import SwiftUI
import UIKit

/// Memory-aware artwork cache & loader.
/// - Lightweight thumbnail cache lives in `Application Support/ArtworkCache` (outside the circular ROM cache).
/// - In-memory `NSCache` responds to `didReceiveMemoryWarningNotification` to protect iOS Jetsam limits.
/// - Synthesizes crisp cinematic artwork for `kernel-mock://` demo URLs so Simulator & Previews render
///   rich artwork and real CoreImage color extraction without external dependencies.
public final class ArtworkImageLoader: @unchecked Sendable {
    public static let shared = ArtworkImageLoader()

    private let memoryCache = NSCache<NSString, UIImage>()
    private let diskDirectory: URL
    private let session: URLSession
    private var memoryWarningObserver: NSObjectProtocol?

    private init() {
        StorageLayout.ensurePersistentDirectoriesExist()
        self.diskDirectory = StorageLayout.artworkCacheDirectory
        self.memoryCache.totalCostLimit = 32 * 1024 * 1024 // 32 MB RAM cap for UI artwork

        let config = URLSessionConfiguration.default
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        self.session = URLSession(configuration: config)

        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleMemoryWarning()
        }
    }

    public func handleMemoryWarning() {
        purgeMemoryCache()
    }

    public func purgeMemoryCache() {
        memoryCache.removeAllObjects()
        Task {
            await ColorExtractor.shared.purgeMemoryCache()
        }
    }

    public func loadImage(from url: URL) async -> UIImage? {
        let key = url.absoluteString as NSString
        if let cached = memoryCache.object(forKey: key) {
            return cached
        }

        if url.scheme == "kernel-mock" {
            let slug = url.lastPathComponent
            let isBackdrop = url.host == "backdrop"
            let rendered = await Task.detached(priority: .userInitiated) {
                ProceduralCoverRenderer.render(slug: slug, isBackdrop: isBackdrop)
            }.value
            storeInMemory(rendered, key: key)
            return rendered
        }

        let diskURL = diskCacheURL(for: url)
        if let diskData = try? Data(contentsOf: diskURL),
           let diskImage = UIImage(data: diskData) {
            storeInMemory(diskImage, key: key)
            return diskImage
        }

        do {
            let (data, response) = try await session.data(from: url)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return nil
            }
            guard let image = UIImage(data: data) else { return nil }
            try? data.write(to: diskURL, options: .atomic)
            storeInMemory(image, key: key)
            return image
        } catch {
            return nil
        }
    }

    private func storeInMemory(_ image: UIImage, key: NSString) {
        let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        memoryCache.setObject(image, forKey: key, cost: max(1, cost))
    }

    private func diskCacheURL(for url: URL) -> URL {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return diskDirectory.appendingPathComponent("\(name).img")
    }
}

// MARK: - Procedural Cinematic Artwork Renderer (for offline Mock Catalog)

private enum ProceduralCoverRenderer {
    struct PaletteSpec: @unchecked Sendable {
        let top: UIColor
        let mid: UIColor
        let bottom: UIColor
        let accent: UIColor
        let emblem: String
    }

    static let presets: [String: PaletteSpec] = [
        "botw": PaletteSpec(
            top: UIColor(red: 0.08, green: 0.34, blue: 0.56, alpha: 1),
            mid: UIColor(red: 0.14, green: 0.54, blue: 0.62, alpha: 1),
            bottom: UIColor(red: 0.06, green: 0.15, blue: 0.22, alpha: 1),
            accent: UIColor(red: 0.93, green: 0.78, blue: 0.38, alpha: 1),
            emblem: "triangle.fill"
        ),
        "odyssey": PaletteSpec(
            top: UIColor(red: 0.76, green: 0.12, blue: 0.18, alpha: 1),
            mid: UIColor(red: 0.88, green: 0.28, blue: 0.22, alpha: 1),
            bottom: UIColor(red: 0.18, green: 0.06, blue: 0.12, alpha: 1),
            accent: UIColor(red: 1.0, green: 0.86, blue: 0.35, alpha: 1),
            emblem: "globe.americas.fill"
        ),
        "hollowknight": PaletteSpec(
            top: UIColor(red: 0.07, green: 0.11, blue: 0.22, alpha: 1),
            mid: UIColor(red: 0.15, green: 0.25, blue: 0.42, alpha: 1),
            bottom: UIColor(red: 0.03, green: 0.04, blue: 0.09, alpha: 1),
            accent: UIColor(red: 0.75, green: 0.88, blue: 1.0, alpha: 1),
            emblem: "moon.stars.fill"
        ),
        "metroidprime": PaletteSpec(
            top: UIColor(red: 0.48, green: 0.14, blue: 0.09, alpha: 1),
            mid: UIColor(red: 0.72, green: 0.34, blue: 0.10, alpha: 1),
            bottom: UIColor(red: 0.10, green: 0.05, blue: 0.07, alpha: 1),
            accent: UIColor(red: 0.35, green: 0.92, blue: 0.78, alpha: 1),
            emblem: "atom"
        ),
        "galaxy": PaletteSpec(
            top: UIColor(red: 0.12, green: 0.08, blue: 0.38, alpha: 1),
            mid: UIColor(red: 0.28, green: 0.22, blue: 0.64, alpha: 1),
            bottom: UIColor(red: 0.05, green: 0.05, blue: 0.16, alpha: 1),
            accent: UIColor(red: 1.0, green: 0.84, blue: 0.28, alpha: 1),
            emblem: "sparkles"
        ),
        "albw": PaletteSpec(
            top: UIColor(red: 0.14, green: 0.42, blue: 0.22, alpha: 1),
            mid: UIColor(red: 0.30, green: 0.58, blue: 0.28, alpha: 1),
            bottom: UIColor(red: 0.12, green: 0.10, blue: 0.18, alpha: 1),
            accent: UIColor(red: 0.96, green: 0.80, blue: 0.32, alpha: 1),
            emblem: "shield.lefthalf.filled"
        ),
        "peacewalker": PaletteSpec(
            top: UIColor(red: 0.22, green: 0.24, blue: 0.16, alpha: 1),
            mid: UIColor(red: 0.42, green: 0.40, blue: 0.24, alpha: 1),
            bottom: UIColor(red: 0.09, green: 0.10, blue: 0.08, alpha: 1),
            accent: UIColor(red: 0.95, green: 0.62, blue: 0.18, alpha: 1),
            emblem: "scope"
        ),
        "crisiscore": PaletteSpec(
            top: UIColor(red: 0.09, green: 0.18, blue: 0.28, alpha: 1),
            mid: UIColor(red: 0.20, green: 0.36, blue: 0.46, alpha: 1),
            bottom: UIColor(red: 0.06, green: 0.08, blue: 0.12, alpha: 1),
            accent: UIColor(red: 0.56, green: 0.92, blue: 0.88, alpha: 1),
            emblem: "wand.and.rays"
        ),
        "chronocross": PaletteSpec(
            top: UIColor(red: 0.08, green: 0.38, blue: 0.44, alpha: 1),
            mid: UIColor(red: 0.20, green: 0.58, blue: 0.56, alpha: 1),
            bottom: UIColor(red: 0.12, green: 0.08, blue: 0.22, alpha: 1),
            accent: UIColor(red: 0.98, green: 0.54, blue: 0.40, alpha: 1),
            emblem: "hourglass"
        ),
        "heartgold": PaletteSpec(
            top: UIColor(red: 0.56, green: 0.38, blue: 0.08, alpha: 1),
            mid: UIColor(red: 0.82, green: 0.58, blue: 0.16, alpha: 1),
            bottom: UIColor(red: 0.18, green: 0.10, blue: 0.05, alpha: 1),
            accent: UIColor(red: 1.0, green: 0.92, blue: 0.55, alpha: 1),
            emblem: "flame.fill"
        ),
        "mario64": PaletteSpec(
            top: UIColor(red: 0.14, green: 0.32, blue: 0.72, alpha: 1),
            mid: UIColor(red: 0.78, green: 0.20, blue: 0.22, alpha: 1),
            bottom: UIColor(red: 0.10, green: 0.10, blue: 0.22, alpha: 1),
            accent: UIColor(red: 1.0, green: 0.84, blue: 0.22, alpha: 1),
            emblem: "star.fill"
        ),
        "fusion": PaletteSpec(
            top: UIColor(red: 0.08, green: 0.26, blue: 0.48, alpha: 1),
            mid: UIColor(red: 0.16, green: 0.54, blue: 0.68, alpha: 1),
            bottom: UIColor(red: 0.12, green: 0.06, blue: 0.20, alpha: 1),
            accent: UIColor(red: 0.92, green: 0.90, blue: 0.28, alpha: 1),
            emblem: "bolt.circle.fill"
        ),
        "chronotrigger": PaletteSpec(
            top: UIColor(red: 0.26, green: 0.14, blue: 0.46, alpha: 1),
            mid: UIColor(red: 0.56, green: 0.28, blue: 0.52, alpha: 1),
            bottom: UIColor(red: 0.08, green: 0.08, blue: 0.18, alpha: 1),
            accent: UIColor(red: 0.44, green: 0.88, blue: 1.0, alpha: 1),
            emblem: "clock.fill"
        ),
        "sonic2": PaletteSpec(
            top: UIColor(red: 0.08, green: 0.28, blue: 0.76, alpha: 1),
            mid: UIColor(red: 0.18, green: 0.52, blue: 0.92, alpha: 1),
            bottom: UIColor(red: 0.05, green: 0.10, blue: 0.24, alpha: 1),
            accent: UIColor(red: 1.0, green: 0.80, blue: 0.16, alpha: 1),
            emblem: "wind"
        ),
        "nszdemo": PaletteSpec(
            top: UIColor(red: 0.46, green: 0.12, blue: 0.16, alpha: 1),
            mid: UIColor(red: 0.28, green: 0.12, blue: 0.20, alpha: 1),
            bottom: UIColor(red: 0.08, green: 0.06, blue: 0.09, alpha: 1),
            accent: UIColor(red: 1.0, green: 0.45, blue: 0.35, alpha: 1),
            emblem: "exclamationmark.triangle.fill"
        )
    ]

    static func render(slug: String, isBackdrop: Bool) -> UIImage {
        let size = isBackdrop ? CGSize(width: 640, height: 360) : CGSize(width: 340, height: 510)
        let palette = presets[slug] ?? PaletteSpec(
            top: UIColor(red: 0.18, green: 0.24, blue: 0.40, alpha: 1),
            mid: UIColor(red: 0.28, green: 0.36, blue: 0.56, alpha: 1),
            bottom: UIColor(red: 0.08, green: 0.10, blue: 0.16, alpha: 1),
            accent: UIColor(red: 0.72, green: 0.84, blue: 1.0, alpha: 1),
            emblem: "gamecontroller.fill"
        )

        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            let cg = ctx.cgContext
            let colorSpace = CGColorSpaceCreateDeviceRGB()

            let gradColors = [palette.top.cgColor, palette.mid.cgColor, palette.bottom.cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: colorSpace, colors: gradColors, locations: [0.0, 0.52, 1.0]) {
                cg.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: size.width * 0.2, y: 0),
                    end: CGPoint(x: size.width * 0.8, y: size.height),
                    options: []
                )
            }

            // Atmospheric luminous orb off-center for organic poster depth
            let orbCenter = isBackdrop
                ? CGPoint(x: size.width * 0.68, y: size.height * 0.38)
                : CGPoint(x: size.width * 0.5, y: size.height * 0.38)
            let orbRadius = min(size.width, size.height) * 0.65
            let orbColors = [
                palette.accent.withAlphaComponent(0.42).cgColor,
                palette.accent.withAlphaComponent(0.0).cgColor
            ] as CFArray
            if let orbGradient = CGGradient(colorsSpace: colorSpace, colors: orbColors, locations: [0.0, 1.0]) {
                cg.drawRadialGradient(
                    orbGradient,
                    startCenter: orbCenter,
                    startRadius: 4,
                    endCenter: orbCenter,
                    endRadius: orbRadius,
                    options: []
                )
            }

            // Subtle geometric horizon silhouette
            cg.setFillColor(UIColor.black.withAlphaComponent(0.24).cgColor)
            let wavePath = UIBezierPath()
            wavePath.move(to: CGPoint(x: 0, y: size.height * 0.78))
            wavePath.addCurve(
                to: CGPoint(x: size.width, y: size.height * 0.72),
                controlPoint1: CGPoint(x: size.width * 0.35, y: size.height * 0.64),
                controlPoint2: CGPoint(x: size.width * 0.65, y: size.height * 0.86)
            )
            wavePath.addLine(to: CGPoint(x: size.width, y: size.height))
            wavePath.addLine(to: CGPoint(x: 0, y: size.height))
            wavePath.close()
            wavePath.fill()

            // Crisp centered emblem symbol (no text clutter)
            let symConfig = UIImage.SymbolConfiguration(
                pointSize: min(size.width, size.height) * (isBackdrop ? 0.24 : 0.28),
                weight: .semibold
            )
            if let symbol = UIImage(systemName: palette.emblem, withConfiguration: symConfig)?
                .withTintColor(palette.accent.withAlphaComponent(0.88), renderingMode: .alwaysOriginal) {
                let symSize = symbol.size
                let origin = CGPoint(
                    x: (isBackdrop ? size.width * 0.66 : size.width * 0.5) - symSize.width * 0.5,
                    y: (isBackdrop ? size.height * 0.44 : size.height * 0.42) - symSize.height * 0.5
                )
                symbol.draw(in: CGRect(origin: origin, size: symSize))
            }
        }
    }
}
