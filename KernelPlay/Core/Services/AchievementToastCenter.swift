import Foundation
import Observation
import SwiftUI

/// One unlock banner. KernelPlay milestones and in-game trophies share the same queue.
public struct AchievementToast: Identifiable, Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        /// KernelPlay milestone (play time, streaks, games beaten...).
        case kernel(points: Int)
        /// In-game trophy from a local pack, evaluated on-device.
        case pack(points: Int)
        /// Every trophy of a pack unlocked.
        case packComplete(points: Int)
    }

    public let id = UUID()
    public let title: String
    public let subtitle: String
    public let symbolName: String
    public let tier: MilestoneTier
    /// Trophy picture (see `PackAchievement.image`); the symbol is used when nil.
    public let imageRef: String?
    public let source: Source

    public init(
        title: String,
        subtitle: String,
        symbolName: String,
        tier: MilestoneTier,
        imageRef: String? = nil,
        source: Source
    ) {
        self.title = title
        self.subtitle = subtitle
        self.symbolName = symbolName
        self.tier = tier
        self.imageRef = imageRef
        self.source = source
    }

    public var points: Int {
        switch source {
        case .kernel(let points), .pack(let points), .packComplete(let points): return points
        }
    }

    /// Big unlocks get the burst of particles and stay a bit longer on screen.
    public var isCelebration: Bool {
        if case .packComplete = source { return true }
        return tier >= .gold
    }

    var duration: TimeInterval { isCelebration ? 5.2 : 4.2 }
}

@MainActor
@Observable
public final class AchievementToastCenter {
    public static let shared = AchievementToastCenter()

    public private(set) var current: AchievementToast?
    private var queue: [AchievementToast] = []
    private var dismissTask: Task<Void, Never>?

    private init() {}

    public func show(_ toast: AchievementToast) {
        queue.append(toast)
        if current == nil { advance() }
    }

    public func dismissCurrent() {
        dismissTask?.cancel()
        advance()
    }

    private func advance() {
        guard !queue.isEmpty else {
            withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) { current = nil }
            return
        }
        let next = queue.removeFirst()
        withAnimation(.spring(response: 0.5, dampingFraction: 0.78)) { current = next }
        TrophyHaptics.unlocked(next.tier)
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(next.duration))
            guard !Task.isCancelled else { return }
            self?.advance()
        }
    }
}

/// Banner shown at the top of the screen (library and in-game).
public struct AchievementToastOverlay: View {
    private let center = AchievementToastCenter.shared

    public init() {}

    public var body: some View {
        VStack {
            if let toast = center.current {
                AchievementToastBanner(toast: toast)
                    .id(toast.id)
                    .transition(
                        .asymmetric(
                            insertion: .move(edge: .top).combined(with: .scale(scale: 0.85, anchor: .top)).combined(with: .opacity),
                            removal: .move(edge: .top).combined(with: .opacity)
                        )
                    )
                    .onTapGesture { center.dismissCurrent() }
                    .gesture(
                        DragGesture(minimumDistance: 12).onEnded { value in
                            if value.translation.height < -20 { center.dismissCurrent() }
                        }
                    )
                    .padding(.top, 8)
                    .padding(.horizontal, 14)
            }
            Spacer(minLength: 0)
        }
        .allowsHitTesting(center.current != nil)
    }
}

/// KernelPlay-branded unlock card: the medal flips in, sparks burst for the big ones,
/// the text slides in and a thin bar counts down until it leaves.
private struct AchievementToastBanner: View {
    let toast: AchievementToast

    @State private var badgeScale: CGFloat = 0.2
    @State private var badgeSpin: Double = 200
    @State private var textVisible = false
    @State private var showBurst = false
    @State private var countdown: CGFloat = 1
    @State private var borderRotation: Double = 0

    private var tierColor: Color { toast.tier.glowColor }

    private var headline: String {
        switch toast.source {
        case .kernel: return "Hito · \(toast.tier.trophyLabel)"
        case .pack: return toast.tier.trophyLabel
        case .packComplete: return "¡Juego completado al 100 %!"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                ZStack {
                    if showBurst {
                        TrophyParticleBurst(colors: toast.tier.metalColors + [KernelBrand.primary, KernelBrand.secondary], count: 40, spread: 90)
                            .frame(width: 220, height: 220)
                    }
                    Circle()
                        .fill(tierColor.opacity(0.35))
                        .blur(radius: 18)
                        .frame(width: 70, height: 70)
                        .scaleEffect(badgeScale)
                    TrophyBadge(
                        tier: toast.tier,
                        symbol: toast.symbolName,
                        imageRef: toast.imageRef,
                        size: 62,
                        shimmer: true
                    )
                    .scaleEffect(badgeScale)
                    .rotation3DEffect(.degrees(badgeSpin), axis: (x: 0, y: 1, z: 0), perspective: 0.6)
                }
                .frame(width: 66, height: 66)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        KernelBrandMark(size: 14)
                        Text("KERNELPLAY")
                            .font(.system(size: 10, weight: .heavy, design: .rounded))
                            .tracking(1.4)
                            .foregroundStyle(KernelTheme.mutedMetadataText)
                        Spacer(minLength: 4)
                        Text("+\(toast.points)")
                            .font(.system(size: 12, weight: .heavy, design: .rounded).monospacedDigit())
                            .foregroundStyle(tierColor)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(tierColor.opacity(0.16)))
                    }
                    Text(headline.uppercased())
                        .font(.system(size: 10, weight: .bold))
                        .tracking(0.8)
                        .foregroundStyle(LinearGradient(colors: [toast.tier.metalColors[0], tierColor], startPoint: .leading, endPoint: .trailing))
                    Text(toast.title)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(KernelTheme.primaryText)
                        .lineLimit(1)
                    Text(toast.subtitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(KernelTheme.mutedMetadataText)
                        .lineLimit(2)
                }
                .opacity(textVisible ? 1 : 0)
                .offset(x: textVisible ? 0 : 18)
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 10)

            GeometryReader { geo in
                Capsule()
                    .fill(LinearGradient(colors: [KernelBrand.primary, tierColor], startPoint: .leading, endPoint: .trailing))
                    .frame(width: geo.size.width * countdown, height: 3)
            }
            .frame(height: 3)
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
        }
        .background {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(LinearGradient(
                            colors: [Color(hex: "#0B0D14").opacity(0.92), tierColor.opacity(0.22)],
                            startPoint: .leading,
                            endPoint: .trailing
                        ))
                )
        }
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(
                    AngularGradient(
                        colors: [KernelBrand.primary, tierColor, KernelBrand.secondary, tierColor, KernelBrand.primary],
                        center: .center,
                        angle: .degrees(borderRotation)
                    ),
                    lineWidth: 1.4
                )
        )
        .shadow(color: tierColor.opacity(0.35), radius: 22, y: 8)
        .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(headline): \(toast.title). \(toast.subtitle). \(toast.points) puntos")
        .onAppear(perform: animateIn)
    }

    private func animateIn() {
        withAnimation(.spring(response: 0.65, dampingFraction: 0.55).delay(0.08)) {
            badgeScale = 1
            badgeSpin = 0
        }
        withAnimation(.easeOut(duration: 0.4).delay(0.3)) {
            textVisible = true
        }
        if toast.isCelebration {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                showBurst = true
            }
        }
        withAnimation(.linear(duration: 4).repeatForever(autoreverses: false)) {
            borderRotation = 360
        }
        withAnimation(.linear(duration: toast.duration)) {
            countdown = 0
        }
    }
}
