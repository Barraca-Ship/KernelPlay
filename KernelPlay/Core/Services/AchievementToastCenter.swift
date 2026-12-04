import Foundation
import Observation
import SwiftUI

/// One unlock banner. KernelPlay milestones and RetroAchievements unlocks share the same queue.
public struct AchievementToast: Identifiable, Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        case kernel(points: Int)
        case retroAchievements(points: Int, hardcore: Bool)
        /// Local achievement pack (bundled or imported), evaluated on-device.
        case pack(points: Int)
    }

    public let id = UUID()
    public let title: String
    public let subtitle: String
    public let symbolName: String
    public let tintHex: String
    public let source: Source

    public init(title: String, subtitle: String, symbolName: String, tintHex: String, source: Source) {
        self.title = title
        self.subtitle = subtitle
        self.symbolName = symbolName
        self.tintHex = tintHex
        self.source = source
    }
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
            withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { current = nil }
            return
        }
        let next = queue.removeFirst()
        withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { current = next }
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_800_000_000)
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
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .onTapGesture { center.dismissCurrent() }
                    .padding(.top, 8)
                    .padding(.horizontal, 16)
            }
            Spacer(minLength: 0)
        }
        .allowsHitTesting(center.current != nil)
    }
}

private struct AchievementToastBanner: View {
    let toast: AchievementToast

    private var tint: Color { Color(hex: toast.tintHex) }

    private var sourceLabel: String {
        switch toast.source {
        case .kernel(let points): return "Hito KernelPlay · \(points) pts"
        case .retroAchievements(let points, let hardcore):
            return "RetroAchievements · \(points) pts" + (hardcore ? " · Hardcore" : "")
        case .pack(let points): return "Logro del juego · \(points) pts"
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(tint.opacity(0.22))
                Image(systemName: toast.symbolName)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(tint)
            }
            .frame(width: 44, height: 44)

            VStack(alignment: .leading, spacing: 2) {
                Text(sourceLabel.uppercased())
                    .font(.system(size: 10, weight: .bold))
                    .tracking(0.6)
                    .foregroundStyle(tint)
                Text(toast.title)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(KernelTheme.primaryText)
                    .lineLimit(1)
                Text(toast.subtitle)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(KernelTheme.mutedMetadataText)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
            Image(systemName: "trophy.fill")
                .foregroundStyle(tint)
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(tint.opacity(0.45), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.4), radius: 16, y: 6)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Logro desbloqueado: \(toast.title). \(toast.subtitle)")
    }
}
