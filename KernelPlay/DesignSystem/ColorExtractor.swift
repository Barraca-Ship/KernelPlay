import CoreImage
import Foundation
import SwiftUI
import UIKit

public struct ExtractedColorPalette: Equatable, Sendable {
    public let primary: Color
    public let secondary: Color

    public static let neutralFallback = ExtractedColorPalette(
        primary: Color(red: 0.16, green: 0.22, blue: 0.34),
        secondary: Color(red: 0.08, green: 0.10, blue: 0.16)
    )
}

private final class PaletteCacheEntry: NSObject {
    let palette: ExtractedColorPalette
    init(palette: ExtractedColorPalette) {
        self.palette = palette
    }
}

/// Extracts the two dominant atmospheric colors from a game's cover artwork using CoreImage
/// downscaling + quantized RGB clustering, producing a cinematic backdrop glow that fades into #000000.
public actor ColorExtractor {
    public static let shared = ColorExtractor()

    private let ciContext = CIContext(options: [
        .workingColorSpace: NSNull(),
        .useSoftwareRenderer: false
    ])
    private let cache = NSCache<NSString, PaletteCacheEntry>()

    private init() {
        cache.countLimit = 120
    }

    public func purgeMemoryCache() {
        cache.removeAllObjects()
    }

    public func palette(for image: UIImage, cacheKey: String) -> ExtractedColorPalette {
        let key = cacheKey as NSString
        if let cached = cache.object(forKey: key) {
            return cached.palette
        }

        let extracted = extractTwoDominantColors(from: image)
        cache.setObject(PaletteCacheEntry(palette: extracted), forKey: key)
        return extracted
    }

    private func extractTwoDominantColors(from image: UIImage) -> ExtractedColorPalette {
        guard let cgImage = image.cgImage else {
            return .neutralFallback
        }

        let sampleSide = 36
        let ciImage = CIImage(cgImage: cgImage)
        let extent = ciImage.extent
        guard extent.width > 0, extent.height > 0 else {
            return .neutralFallback
        }

        let scale = min(CGFloat(sampleSide) / extent.width, CGFloat(sampleSide) / extent.height)
        let resized = ciImage.applyingFilter(
            "CILanczosScaleTransform",
            parameters: [
                kCIInputScaleKey: scale,
                kCIInputAspectRatioKey: 1.0
            ]
        )

        let targetRect = CGRect(x: 0, y: 0, width: sampleSide, height: sampleSide)
        var bitmap = [UInt8](repeating: 0, count: sampleSide * sampleSide * 4)

        ciContext.render(
            resized,
            toBitmap: &bitmap,
            rowBytes: sampleSide * 4,
            bounds: targetRect,
            format: .RGBA8,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )

        struct Bucket {
            var count: Int = 0
            var sumR: Double = 0
            var sumG: Double = 0
            var sumB: Double = 0
            var weightedScore: Double = 0
        }

        // 4-bit per channel quantization (4096 possible buckets, only populated ones stored)
        var buckets: [Int: Bucket] = [:]
        let totalPixels = sampleSide * sampleSide

        for pixelIdx in 0..<totalPixels {
            let offset = pixelIdx * 4
            let a = bitmap[offset + 3]
            if a < 128 { continue }

            let r = Double(bitmap[offset]) / 255.0
            let g = Double(bitmap[offset + 1]) / 255.0
            let b = Double(bitmap[offset + 2]) / 255.0

            let maxC = max(r, g, b)
            let minC = min(r, g, b)
            let saturation = maxC > 0 ? (maxC - minC) / maxC : 0

            // Skip near-pure black/white background padding unless we fall back later
            if maxC < 0.08 || (minC > 0.92 && saturation < 0.08) {
                continue
            }

            let qr = min(15, Int(r * 15.99))
            let qg = min(15, Int(g * 15.99))
            let qb = min(15, Int(b * 15.99))
            let bucketKey = (qr << 8) | (qg << 4) | qb

            var entry = buckets[bucketKey] ?? Bucket()
            entry.count += 1
            entry.sumR += r
            entry.sumG += g
            entry.sumB += b
            // Favor vivid atmospheric colors slightly over dull grays
            entry.weightedScore += 1.0 + (saturation * 2.2)
            buckets[bucketKey] = entry
        }

        if buckets.isEmpty {
            return areaAverageFallback(ciImage: ciImage)
        }

        let sortedBuckets = buckets.values.sorted { $0.weightedScore > $1.weightedScore }
        guard let top = sortedBuckets.first else {
            return areaAverageFallback(ciImage: ciImage)
        }

        let primaryRGB = (
            r: top.sumR / Double(top.count),
            g: top.sumG / Double(top.count),
            b: top.sumB / Double(top.count)
        )

        // Pick second dominant color that is perceptually distinct from primary
        var secondaryRGB = primaryRGB
        var foundDistinctSecondary = false
        for candidate in sortedBuckets.dropFirst() {
            let cr = candidate.sumR / Double(candidate.count)
            let cg = candidate.sumG / Double(candidate.count)
            let cb = candidate.sumB / Double(candidate.count)
            let distance = sqrt(
                pow(cr - primaryRGB.r, 2) +
                pow(cg - primaryRGB.g, 2) +
                pow(cb - primaryRGB.b, 2)
            )
            if distance >= 0.22 {
                secondaryRGB = (cr, cg, cb)
                foundDistinctSecondary = true
                break
            }
        }

        if !foundDistinctSecondary {
            secondaryRGB = (
                r: max(0.05, primaryRGB.r * 0.55),
                g: max(0.05, primaryRGB.g * 0.55),
                b: max(0.08, primaryRGB.b * 0.65)
            )
        }

        return ExtractedColorPalette(
            primary: tunedGlowColor(r: primaryRGB.r, g: primaryRGB.g, b: primaryRGB.b, minBrightness: 0.34, maxBrightness: 0.64),
            secondary: tunedGlowColor(r: secondaryRGB.r, g: secondaryRGB.g, b: secondaryRGB.b, minBrightness: 0.22, maxBrightness: 0.48)
        )
    }

    private func areaAverageFallback(ciImage: CIImage) -> ExtractedColorPalette {
        let avg = ciImage.applyingFilter(
            "CIAreaAverage",
            parameters: [kCIInputExtentKey: CIVector(cgRect: ciImage.extent)]
        )
        var pixel = [UInt8](repeating: 0, count: 4)
        ciContext.render(
            avg,
            toBitmap: &pixel,
            rowBytes: 4,
            bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            format: .RGBA8,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        let r = Double(pixel[0]) / 255.0
        let g = Double(pixel[1]) / 255.0
        let b = Double(pixel[2]) / 255.0

        return ExtractedColorPalette(
            primary: tunedGlowColor(r: r, g: g, b: b, minBrightness: 0.30, maxBrightness: 0.58),
            secondary: tunedGlowColor(r: r * 0.6, g: g * 0.6, b: b * 0.7, minBrightness: 0.18, maxBrightness: 0.40)
        )
    }

    private func tunedGlowColor(
        r: Double,
        g: Double,
        b: Double,
        minBrightness: CGFloat,
        maxBrightness: CGFloat
    ) -> Color {
        var hue: CGFloat = 0
        var sat: CGFloat = 0
        var bri: CGFloat = 0
        var alpha: CGFloat = 1

        let uiColor = UIColor(red: CGFloat(r), green: CGFloat(g), blue: CGFloat(b), alpha: 1.0)
        uiColor.getHue(&hue, saturation: &sat, brightness: &bri, alpha: &alpha)

        let tunedSat = sat > 0.08 ? min(max(sat * 1.15, 0.32), 0.88) : sat
        let tunedBri = min(max(bri, minBrightness), maxBrightness)

        return Color(UIColor(hue: hue, saturation: tunedSat, brightness: tunedBri, alpha: 1.0))
    }
}
