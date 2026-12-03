import SwiftUI

public enum KernelTheme {
    // MARK: - Core OLED & Glass Palette
    public static let oledBackground = Color.black
    public static let cardSurface = Color(red: 0.11, green: 0.11, blue: 0.12)
    public static let collectionCardSurface = Color(red: 0.145, green: 0.14, blue: 0.15)
    public static let glassTint = Color.white.opacity(0.11)
    public static let glassDarkOverlay = Color.black.opacity(0.24)
    public static let glassBorder = Color.white.opacity(0.11)
    public static let subtleSeparator = Color.white.opacity(0.08)

    // MARK: - Text Hierarchy
    public static let primaryText = Color.white
    public static let secondaryText = Color(red: 0.557, green: 0.557, blue: 0.576) // #8E8E93
    public static let softBodyText = Color.white.opacity(0.84)
    public static let mutedMetadataText = Color.white.opacity(0.58)

    // MARK: - Radii & Spacing
    public static let horizontalPadding: CGFloat = 20
    public static let heroCornerRadius: CGFloat = 16
    public static let gridPosterCornerRadius: CGFloat = 12
    public static let gridSpacing: CGFloat = 10
    public static let detailPosterCornerRadius: CGFloat = 14
    public static let collectionCardCornerRadius: CGFloat = 20

    // MARK: - Status Accents
    public static let readyGreen = Color(red: 0.20, green: 0.84, blue: 0.45)
    public static let warningAmber = Color(red: 1.0, green: 0.72, blue: 0.22)
    public static let alertRed = Color(red: 1.0, green: 0.28, blue: 0.26)
}

public struct KernelGlassSurfaceModifier: ViewModifier {
    let cornerRadius: CGFloat
    let fillOpacity: Double
    let borderOpacity: Double

    public func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(Color.black.opacity(fillOpacity))
                    }
            }
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.white.opacity(borderOpacity), lineWidth: 0.8)
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

public extension View {
    func kernelGlassSurface(
        cornerRadius: CGFloat = 16,
        fillOpacity: Double = 0.22,
        borderOpacity: Double = 0.11
    ) -> some View {
        modifier(
            KernelGlassSurfaceModifier(
                cornerRadius: cornerRadius,
                fillOpacity: fillOpacity,
                borderOpacity: borderOpacity
            )
        )
    }
}

public extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        let r, g, b: UInt64
        switch cleaned.count {
        case 6:
            (r, g, b) = ((int >> 16) & 0xFF, (int >> 8) & 0xFF, int & 0xFF)
        default:
            (r, g, b) = (255, 255, 255)
        }
        self.init(
            .sRGB,
            red: Double(r) / 255.0,
            green: Double(g) / 255.0,
            blue: Double(b) / 255.0,
            opacity: 1.0
        )
    }
}
