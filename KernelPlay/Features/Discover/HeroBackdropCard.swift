import SwiftUI

/// 16:9 panoramic Hero card with bottom gradient, overlaid mini 2:3 poster in bottom-left,
/// and concise title + streaming/recency status.
public struct HeroBackdropCard: View {
    let game: Game
    let statusText: String

    public init(game: Game, statusText: String) {
        self.game = game
        self.statusText = statusText
    }

    public var body: some View {
        ZStack(alignment: .bottomLeading) {
            KernelArtworkImage(
                url: game.effectiveBackdropURL,
                cornerRadius: KernelTheme.heroCornerRadius,
                contentMode: .fill
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            LinearGradient(
                colors: [
                    Color.clear,
                    Color.black.opacity(0.28),
                    Color.black.opacity(0.86)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            HStack(alignment: .bottom, spacing: 12) {
                KernelArtworkImage(
                    url: game.coverUrl,
                    cornerRadius: 8,
                    contentMode: .fill
                )
                .frame(width: 48, height: 72)
                .shadow(color: .black.opacity(0.55), radius: 10, x: 0, y: 6)

                VStack(alignment: .leading, spacing: 3) {
                    Text(game.title)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(KernelTheme.primaryText)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    Text(statusText)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.72))
                        .lineLimit(1)
                }

                Spacer(minLength: 0)
            }
            .padding(14)
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: KernelTheme.heroCornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: KernelTheme.heroCornerRadius, style: .continuous)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.7)
        }
    }
}
