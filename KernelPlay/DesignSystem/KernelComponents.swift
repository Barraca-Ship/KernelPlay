import SwiftUI
import UIKit

/// Pure cover artwork renderer for KernelPlay grids.
/// Strictly respects "Zero Visual Noise": no text, no thick borders, no overlaid badges on grid posters.
public struct KernelArtworkImage: View {
    private let url: URL
    private let cornerRadius: CGFloat
    private let contentMode: ContentMode
    private let onImageLoaded: ((UIImage) -> Void)?

    @State private var loadedImage: UIImage?

    public init(
        url: URL,
        cornerRadius: CGFloat = KernelTheme.gridPosterCornerRadius,
        contentMode: ContentMode = .fill,
        onImageLoaded: ((UIImage) -> Void)? = nil
    ) {
        self.url = url
        self.cornerRadius = cornerRadius
        self.contentMode = contentMode
        self.onImageLoaded = onImageLoaded
    }

    public var body: some View {
        ZStack {
            KernelTheme.cardSurface

            if let loadedImage {
                Image(uiImage: loadedImage)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .transition(.opacity.animation(.easeOut(duration: 0.22)))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .task(id: url) {
            if let image = await ArtworkImageLoader.shared.loadImage(from: url) {
                loadedImage = image
                onImageLoaded?(image)
            }
        }
    }
}

/// High-contrast Kernel primary action pill (white surface, black icon & label) for `▶ Jugar`.
public struct KernelPrimaryPillButton: View {
    let title: String
    let systemImage: String
    var isDisabledLook: Bool = false
    let action: () -> Void

    public init(
        title: String,
        systemImage: String = "play.fill",
        isDisabledLook: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.isDisabledLook = isDisabledLook
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.system(size: 14, weight: .bold))
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
            }
            .foregroundStyle(isDisabledLook ? Color.white.opacity(0.75) : Color.black)
            .padding(.horizontal, 22)
            .frame(height: 44)
            .background(
                Capsule(style: .continuous)
                    .fill(isDisabledLook ? Color.white.opacity(0.18) : Color.white)
            )
        }
        .buttonStyle(.plain)
    }
}

/// Dark translucent circular icon button matching Kernel's secondary detail controls.
public struct KernelGlassCircleButton: View {
    let systemImage: String
    var isActive: Bool = false
    var size: CGFloat = 44
    let action: () -> Void

    public init(
        systemImage: String,
        isActive: Bool = false,
        size: CGFloat = 44,
        action: @escaping () -> Void
    ) {
        self.systemImage = systemImage
        self.isActive = isActive
        self.size = size
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(isActive ? Color.black : Color.white)
                .frame(width: size, height: size)
                .background {
                    Circle()
                        .fill(isActive ? AnyShapeStyle(Color.white) : AnyShapeStyle(.ultraThinMaterial))
                        .overlay {
                            if !isActive {
                                Circle().fill(Color.black.opacity(0.24))
                            }
                        }
                }
                .overlay {
                    Circle()
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.8)
                }
        }
        .buttonStyle(.plain)
    }
}

/// Dark translucent bottom pill button (`▶ Tráiler`, `💾 Partidas`, `⚙️ Núcleo`).
public struct KernelGlassPillButton: View {
    let title: String
    let systemImage: String
    let action: () -> Void

    public init(title: String, systemImage: String, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .semibold))
                Text(title)
                    .font(.system(size: 14, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(Color.white.opacity(0.92))
            .frame(maxWidth: .infinity)
            .frame(height: 40)
            .background {
                Capsule(style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay {
                        Capsule(style: .continuous)
                            .fill(Color.black.opacity(0.26))
                    }
            }
            .overlay {
                Capsule(style: .continuous)
                    .strokeBorder(Color.white.opacity(0.11), lineWidth: 0.8)
            }
        }
        .buttonStyle(.plain)
    }
}

/// Discrete status pill used inside Consoles, Settings, and Detail metadata (never on cover grids).
public struct KernelReadinessChip: View {
    let state: CoreReadinessState

    public init(state: CoreReadinessState) {
        self.state = state
    }

    private var tintColor: Color {
        switch state {
        case .ready:
            return KernelTheme.readyGreen
        case .recommendedJITWithFallback, .lowRAMWarning:
            return KernelTheme.warningAmber
        case .missingSystemFiles, .requiresJIT, .unsupportedFormat:
            return KernelTheme.alertRed
        }
    }

    public var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(tintColor)
                .frame(width: 6, height: 6)
            Text(state.badgeLabel)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.86))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(
            Capsule(style: .continuous)
                .fill(Color.white.opacity(0.08))
                .overlay {
                    Capsule(style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.7)
                }
        )
    }
}
