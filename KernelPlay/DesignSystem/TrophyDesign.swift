import SwiftUI
import UIKit

// MARK: - Tiers

public extension MilestoneTier {
    /// Tier of a pack achievement that does not set one explicitly.
    static func forPoints(_ points: Int) -> MilestoneTier {
        switch points {
        case ..<10: return .bronze
        case ..<25: return .silver
        case ..<100: return .gold
        default: return .platinum
        }
    }

    /// Parses the `tier` field of a pack (`bronze`, `silver`, `gold`, `platinum`, or the Spanish names).
    init?(name: String) {
        switch name.trimmingCharacters(in: .whitespaces).lowercased() {
        case "bronze", "bronce": self = .bronze
        case "silver", "plata": self = .silver
        case "gold", "oro": self = .gold
        case "platinum", "platino": self = .platinum
        default: return nil
        }
    }

    /// Value written to packs.
    var name: String {
        switch self {
        case .bronze: return "bronze"
        case .silver: return "silver"
        case .gold: return "gold"
        case .platinum: return "platinum"
        }
    }

    /// Highlight, base and shadow of the metal, used for the medal ring and symbol.
    var metalColors: [Color] {
        switch self {
        case .bronze: return [Color(hex: "#F3C29B"), Color(hex: "#CD7F32"), Color(hex: "#6E3B12")]
        case .silver: return [Color(hex: "#FFFFFF"), Color(hex: "#C0C7D1"), Color(hex: "#5D6673")]
        case .gold: return [Color(hex: "#FFF3B0"), Color(hex: "#F5C542"), Color(hex: "#8A5A00")]
        case .platinum: return [Color(hex: "#F2FDFF"), Color(hex: "#9FE7FF"), Color(hex: "#5B6CFF")]
        }
    }

    var glowColor: Color { Color(hex: hex) }

    /// "Trofeo de oro".
    var trophyLabel: String { "Trofeo de \(label.lowercased())" }
}

// MARK: - Brand

/// KernelPlay brand colours and logo. Drop a `BrandLogo` image set into `Assets.xcassets`
/// to replace the built-in vector mark everywhere (toasts, medals, trophy case).
public enum KernelBrand {
    public static let primary = Color(hex: "#4F8BFF")
    public static let secondary = Color(hex: "#9B5CFF")
    public static let tertiary = Color(hex: "#22C7D6")

    public static var gradient: LinearGradient {
        LinearGradient(colors: [primary, secondary], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    public static var borderGradient: AngularGradient {
        AngularGradient(colors: [primary, secondary, tertiary, primary], center: .center)
    }

    public static let customLogo: UIImage? = UIImage(named: "BrandLogo")
}

/// The app logo: the custom `BrandLogo` asset when present, else a hexagonal "K" mark.
public struct KernelBrandMark: View {
    public var size: CGFloat

    public init(size: CGFloat = 24) {
        self.size = size
    }

    public var body: some View {
        Group {
            if let logo = KernelBrand.customLogo {
                Image(uiImage: logo)
                    .resizable()
                    .scaledToFit()
            } else {
                ZStack {
                    HexagonShape().fill(KernelBrand.gradient)
                    HexagonShape()
                        .stroke(Color.white.opacity(0.45), lineWidth: max(0.6, size * 0.04))
                    Text("K")
                        .font(.system(size: size * 0.52, weight: .black, design: .rounded))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.3), radius: size * 0.03, y: size * 0.02)
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Pointy-top hexagon with softly rounded corners.
public struct HexagonShape: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let radius = side / 2
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let corner = radius * 0.16
        let points: [CGPoint] = (0..<6).map { index in
            let angle = CGFloat(index) * .pi / 3 - .pi / 2
            return CGPoint(x: center.x + cos(angle) * radius, y: center.y + sin(angle) * radius)
        }
        var path = Path()
        for index in 0..<6 {
            let current = points[index]
            let next = points[(index + 1) % 6]
            let previous = points[(index + 5) % 6]
            let start = Self.point(from: current, toward: previous, distance: corner)
            let end = Self.point(from: current, toward: next, distance: corner)
            if index == 0 { path.move(to: start) } else { path.addLine(to: start) }
            path.addQuadCurve(to: end, control: current)
        }
        path.closeSubpath()
        return path
    }

    private static func point(from origin: CGPoint, toward target: CGPoint, distance: CGFloat) -> CGPoint {
        let dx = target.x - origin.x
        let dy = target.y - origin.y
        let length = max(0.001, sqrt(dx * dx + dy * dy))
        return CGPoint(x: origin.x + dx / length * distance, y: origin.y + dy / length * distance)
    }
}

// MARK: - Trophy artwork

/// Reference picture of a trophy. `ref` can be a `data:image/...;base64,` URI (self-contained
/// packs), an http(s) URL or the name of an image in the app bundle.
struct TrophyArtwork: View {
    let ref: String

    var body: some View {
        if let image = TrophyImageCache.image(for: ref) {
            Image(uiImage: image).resizable().scaledToFill()
        } else if let url = URL(string: ref), url.scheme == "https" || url.scheme == "http" {
            AsyncImage(url: url) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFill()
                } else {
                    Color.clear
                }
            }
        } else {
            Color.clear
        }
    }
}

@MainActor
enum TrophyImageCache {
    private static let cache = NSCache<NSString, UIImage>()

    /// Decoded image for a data URI or bundle name (nil for remote URLs).
    static func image(for ref: String) -> UIImage? {
        let key = ref as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let image: UIImage?
        if ref.hasPrefix("data:"), let comma = ref.firstIndex(of: ",") {
            let payload = String(ref[ref.index(after: comma)...])
            image = Data(base64Encoded: payload, options: .ignoreUnknownCharacters).flatMap(UIImage.init(data:))
        } else if !ref.contains("://") {
            image = UIImage(named: ref)
        } else {
            image = nil
        }
        if let image { cache.setObject(image, forKey: key) }
        return image
    }

    /// Square PNG data URI (max `side` px) so a pack carries its own trophy art when shared.
    static func dataURI(from image: UIImage, side: CGFloat = 256) -> String? {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let size = CGSize(width: side, height: side)
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            let scale = max(side / max(1, image.size.width), side / max(1, image.size.height))
            let drawSize = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            image.draw(in: CGRect(
                x: (side - drawSize.width) / 2,
                y: (side - drawSize.height) / 2,
                width: drawSize.width,
                height: drawSize.height
            ))
        }
        guard let data = rendered.pngData() else { return nil }
        return "data:image/png;base64," + data.base64EncodedString()
    }
}

// MARK: - Medal

/// KernelPlay trophy medal: metallic hexagon in the tier's colours with the trophy's own picture
/// (or symbol) inside and the brand mark at the bottom.
public struct TrophyBadge: View {
    let tier: MilestoneTier
    let symbol: String
    var imageRef: String?
    var locked: Bool
    var size: CGFloat
    var shimmer: Bool

    public init(
        tier: MilestoneTier,
        symbol: String,
        imageRef: String? = nil,
        locked: Bool = false,
        size: CGFloat = 64,
        shimmer: Bool = false
    ) {
        self.tier = tier
        self.symbol = symbol
        self.imageRef = imageRef
        self.locked = locked
        self.size = size
        self.shimmer = shimmer
    }

    private var metal: [Color] { tier.metalColors }

    public var body: some View {
        ZStack {
            // Metal ring.
            HexagonShape()
                .fill(AngularGradient(colors: [metal[0], metal[1], metal[2], metal[1], metal[0]], center: .center, angle: .degrees(-60)))
            HexagonShape()
                .stroke(Color.white.opacity(0.55), lineWidth: max(0.5, size * 0.012))
                .padding(size * 0.015)

            // Inner plate.
            HexagonShape()
                .fill(RadialGradient(
                    colors: [tier.glowColor.opacity(0.45), Color(hex: "#0B0D14")],
                    center: .init(x: 0.5, y: 0.35),
                    startRadius: 0,
                    endRadius: size * 0.55
                ))
                .padding(size * 0.085)

            content
                .padding(size * 0.12)

            if shimmer && !locked {
                TrophyShineSweep()
                    .clipShape(HexagonShape())
            }

            if size >= 56 {
                KernelBrandMark(size: size * 0.2)
                    .shadow(color: .black.opacity(0.5), radius: 2)
                    .offset(y: size * 0.44)
            }
        }
        .frame(width: size, height: size)
        .saturation(locked ? 0 : 1)
        .opacity(locked ? 0.5 : 1)
        .overlay {
            if locked {
                Image(systemName: "lock.fill")
                    .font(.system(size: size * 0.2, weight: .bold))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(size * 0.06)
                    .background(Circle().fill(.black.opacity(0.55)))
            }
        }
        .shadow(color: locked ? .clear : tier.glowColor.opacity(0.45), radius: size * 0.12)
        .accessibilityElement()
        .accessibilityLabel(locked ? "\(tier.trophyLabel), bloqueado" : tier.trophyLabel)
    }

    @ViewBuilder
    private var content: some View {
        if let imageRef, !imageRef.isEmpty {
            TrophyArtwork(ref: imageRef)
                .clipShape(HexagonShape())
                .overlay(HexagonShape().stroke(metal[1].opacity(0.7), lineWidth: max(0.5, size * 0.015)))
        } else {
            Image(systemName: symbol)
                .font(.system(size: size * 0.34, weight: .bold))
                .foregroundStyle(LinearGradient(colors: [metal[0], metal[1]], startPoint: .top, endPoint: .bottom))
                .shadow(color: .black.opacity(0.5), radius: size * 0.02, y: size * 0.015)
        }
    }
}

/// Diagonal glint that sweeps across a medal over and over.
struct TrophyShineSweep: View {
    @State private var phase: CGFloat = -1

    var body: some View {
        GeometryReader { geo in
            LinearGradient(colors: [.clear, .white.opacity(0.6), .clear], startPoint: .leading, endPoint: .trailing)
                .frame(width: geo.size.width * 0.45, height: geo.size.height * 1.6)
                .rotationEffect(.degrees(22))
                .offset(x: phase * geo.size.width * 1.3, y: -geo.size.height * 0.3)
        }
        .blendMode(.plusLighter)
        .allowsHitTesting(false)
        .onAppear {
            withAnimation(.easeInOut(duration: 1.3).delay(0.5).repeatForever(autoreverses: false)) {
                phase = 1.2
            }
        }
    }
}

/// One-shot burst of sparks and confetti around a freshly unlocked trophy.
struct TrophyParticleBurst: View {
    private struct Particle {
        let angle: Double
        let speed: Double
        let size: Double
        let life: Double
        let delay: Double
        let color: Color
        let isSpark: Bool
    }

    private let particles: [Particle]
    private let duration: Double
    @State private var start = Date()

    init(colors: [Color], count: Int = 36, spread: Double = 120, duration: Double = 1.8) {
        self.duration = duration
        let palette = colors.isEmpty ? [Color.white] : colors
        particles = (0..<count).map { index in
            Particle(
                angle: Double.random(in: 0..<(2 * .pi)),
                speed: Double.random(in: spread * 0.45...spread),
                size: Double.random(in: 2.5...6),
                life: Double.random(in: duration * 0.55...duration),
                delay: Double.random(in: 0...0.15),
                color: palette[index % palette.count],
                isSpark: index % 3 == 0
            )
        }
    }

    var body: some View {
        TimelineView(.animation) { timeline in
            Canvas { context, size in
                let elapsed = timeline.date.timeIntervalSince(start)
                guard elapsed < duration + 0.2 else { return }
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                for particle in particles {
                    let t = (elapsed - particle.delay) / particle.life
                    guard t > 0, t < 1 else { continue }
                    let eased = 1 - pow(1 - t, 3)
                    let distance = CGFloat(particle.speed * eased)
                    let angle = CGFloat(particle.angle)
                    let x: CGFloat = center.x + cos(angle) * distance
                    let y: CGFloat = center.y + sin(angle) * distance + CGFloat(50 * t * t)
                    context.opacity = 1 - t
                    let side = CGFloat(particle.size * (1 - t * 0.4))
                    let rect = CGRect(x: x - side / 2, y: y - side / 2, width: side, height: side)
                    if particle.isSpark {
                        context.fill(Path(ellipseIn: rect), with: .color(.white))
                    } else {
                        context.fill(Path(roundedRect: rect, cornerRadius: side * 0.25), with: .color(particle.color))
                    }
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Haptics for an unlock: stronger for the higher tiers.
@MainActor
enum TrophyHaptics {
    static func unlocked(_ tier: MilestoneTier) {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        guard tier >= .gold else { return }
        let style: UIImpactFeedbackGenerator.FeedbackStyle = tier == .platinum ? .heavy : .medium
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(280))
            UIImpactFeedbackGenerator(style: style).impactOccurred()
        }
    }
}
