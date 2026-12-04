import Foundation
import Photos
import UIKit

/// Game screenshots: always kept in `Documents/Screenshots/<console>/` (visible in Files) and,
/// if enabled, added to the Photos library (add-only permission).
public enum ScreenshotService {
    public static var rootDirectory: URL {
        StorageLayout.documentsRoot.appendingPathComponent("Screenshots", isDirectory: true)
    }

    public enum Outcome {
        case savedToPhotos
        case savedToFiles
        case failed
    }

    @MainActor
    public static func save(_ image: UIImage, console: ConsoleID, title: String, toPhotos: Bool) async -> Outcome {
        let dir = rootDirectory.appendingPathComponent(console.rawValue, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let safeTitle = title.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>")).joined(separator: "_")
        let fileURL = dir.appendingPathComponent("\(safeTitle)_\(formatter.string(from: Date())).png")
        // Pixel art looks best enlarged without smoothing before it lands in Photos.
        let upscaled = upscale(image)
        guard let png = upscaled.pngData(), (try? png.write(to: fileURL, options: .atomic)) != nil else {
            return .failed
        }
        guard toPhotos else { return .savedToFiles }

        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return .savedToFiles }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: png, options: nil)
            }
            return .savedToPhotos
        } catch {
            return .savedToFiles
        }
    }

    /// Saves a recorded video file into Photos.
    public static func saveVideoToPhotos(_ url: URL) async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return false }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: url, options: nil)
            }
            return true
        } catch {
            return false
        }
    }

    private static func upscale(_ image: UIImage) -> UIImage {
        let factor = max(1, (1080 / max(image.size.height, 1)).rounded(.down))
        guard factor > 1 else { return image }
        let size = CGSize(width: image.size.width * factor, height: image.size.height * factor)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            ctx.cgContext.interpolationQuality = .none
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }
}
