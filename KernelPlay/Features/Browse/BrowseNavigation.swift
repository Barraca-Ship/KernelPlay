import SwiftUI

// MARK: - Navigation values

/// Predefined game lists that a "Ver todo" link or a console hub can open as a full grid.
public enum LibraryPreset: Hashable, Sendable {
    case all
    case recentlyPlayed
    case mostPlayed
    case recentlyAdded
    case unplayed
    case storyUnfinished
    case status(GamePlayStatus)
    case genre(String)
}

/// A full-screen library grid: a preset, optionally narrowed to one console.
public struct LibraryScope: Hashable, Sendable {
    public let title: String
    public let console: ConsoleID?
    public let preset: LibraryPreset

    public init(title: String, console: ConsoleID? = nil, preset: LibraryPreset) {
        self.title = title
        self.console = console
        self.preset = preset
    }
}

/// Opens the game detail and starts the session straight away (the "Continuar" button).
public struct PlayRoute: Hashable, Sendable {
    public let game: Game

    public init(game: Game) {
        self.game = game
    }
}

public extension View {
    /// Registers every browse destination (game, console hub, library grid) on a NavigationStack root.
    func kernelBrowseDestinations(backTitle: String) -> some View {
        self
            .navigationDestination(for: Game.self) { game in
                GameDetailView(game: game, backTitle: backTitle)
            }
            .navigationDestination(for: PlayRoute.self) { route in
                GameDetailView(game: route.game, backTitle: backTitle, autoStart: true)
            }
            .navigationDestination(for: ConsoleID.self) { console in
                ConsoleHubView(console: console)
            }
            .navigationDestination(for: LibraryScope.self) { scope in
                LibraryGridView(scope: scope)
            }
    }
}

// MARK: - Library queries

@MainActor
public enum LibraryQuery {
    /// Resolves a preset to an ordered list of games.
    public static func games(
        for scope: LibraryScope,
        catalog: CatalogService,
        history: PlayHistoryStore
    ) -> [Game] {
        let base = scope.console.map { catalog.games(for: $0) } ?? catalog.games
        switch scope.preset {
        case .all:
            return base.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .recentlyPlayed:
            return history.recentlyPlayed(in: base)
        case .mostPlayed:
            return history.mostPlayed(in: base)
        case .recentlyAdded:
            return history.recentlyAdded(in: base)
        case .unplayed:
            return base
                .filter { !(history.record(for: $0.id)?.hasBeenPlayed ?? false) && history.status(for: $0) == .unplayed }
                .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .storyUnfinished:
            return history.unfinishedStoryGames(in: base)
        case .status(let status):
            return history.recentlyPlayed(in: history.games(base, withStatus: status))
                + history.games(base, withStatus: status).filter { history.record(for: $0.id)?.lastPlayed == nil }
        case .genre(let genre):
            return base
                .filter { $0.genres.contains(genre) }
                .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
    }

    /// Most common genres in a list of games, for genre shelves and filters.
    public static func topGenres(in games: [Game], limit: Int) -> [String] {
        var counts: [String: Int] = [:]
        for game in games {
            for genre in game.genres where !genre.isEmpty {
                counts[genre, default: 0] += 1
            }
        }
        return counts
            .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .prefix(limit)
            .map(\.key)
    }
}

// MARK: - Poster tile

/// 2:3 cover with an optional caption underneath and an optional play-time bar.
/// Text never overlays the artwork itself.
public struct GamePosterTile: View {
    public enum Caption {
        case none
        case title
        case titleAndDetail(String)
    }

    let game: Game
    let width: CGFloat?
    let caption: Caption
    let showsConsole: Bool
    let progress: Double?

    public init(game: Game, width: CGFloat? = nil, caption: Caption = .title, showsConsole: Bool = false, progress: Double? = nil) {
        self.game = game
        self.width = width
        self.caption = caption
        self.showsConsole = showsConsole
        self.progress = progress
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            KernelArtworkImage(url: game.coverUrl, cornerRadius: KernelTheme.gridPosterCornerRadius, contentMode: .fill)
                .aspectRatio(2.0 / 3.0, contentMode: .fit)
                .overlay {
                    RoundedRectangle(cornerRadius: KernelTheme.gridPosterCornerRadius, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.07), lineWidth: 0.6)
                }

            if let progress {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.12))
                        Capsule()
                            .fill(Color(hex: game.consoleSpec.accentHex))
                            .frame(width: proxy.size.width * min(1, max(0, progress)))
                    }
                }
                .frame(height: 3)
            }

            switch caption {
            case .none:
                EmptyView()
            case .title:
                captionTitle
            case .titleAndDetail(let detail):
                VStack(alignment: .leading, spacing: 1) {
                    captionTitle
                    Text(detail)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(KernelTheme.mutedMetadataText)
                        .lineLimit(1)
                }
            }
        }
        .frame(width: width)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(game.title), \(game.consoleSpec.displayName)")
    }

    private var captionTitle: some View {
        HStack(spacing: 4) {
            if showsConsole {
                Text(game.consoleSpec.shortName)
                    .font(.system(size: 9, weight: .heavy))
                    .foregroundStyle(Color(hex: game.consoleSpec.accentHex))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color(hex: game.consoleSpec.accentHex).opacity(0.16)))
            }
            Text(game.title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(KernelTheme.softBodyText)
                .lineLimit(1)
        }
    }
}

// MARK: - Shelf

/// Titled horizontal row of posters with an optional "Ver todo" link to a full grid.
public struct ShelfRow<Tile: View>: View {
    let title: String
    let subtitle: String?
    let seeAll: LibraryScope?
    let games: [Game]
    let tileWidth: CGFloat
    let tile: (Game) -> Tile

    public init(
        title: String,
        subtitle: String? = nil,
        seeAll: LibraryScope? = nil,
        games: [Game],
        tileWidth: CGFloat = 112,
        @ViewBuilder tile: @escaping (Game) -> Tile
    ) {
        self.title = title
        self.subtitle = subtitle
        self.seeAll = seeAll
        self.games = games
        self.tileWidth = tileWidth
        self.tile = tile
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: title, subtitle: subtitle, seeAll: seeAll)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: KernelTheme.gridSpacing + 2) {
                    ForEach(games) { game in
                        NavigationLink(value: game) {
                            tile(game)
                                .frame(width: tileWidth)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .scrollTargetLayout()
            }
            .contentMargins(.horizontal, KernelTheme.horizontalPadding, for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
        }
    }
}

public struct SectionHeader: View {
    let title: String
    let subtitle: String?
    let seeAll: LibraryScope?

    public init(title: String, subtitle: String? = nil, seeAll: LibraryScope? = nil) {
        self.title = title
        self.subtitle = subtitle
        self.seeAll = seeAll
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(KernelTheme.primaryText)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(KernelTheme.secondaryText)
                }
            }
            Spacer()
            if let seeAll {
                NavigationLink(value: seeAll) {
                    HStack(spacing: 3) {
                        Text("Ver todo")
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .bold))
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(KernelTheme.secondaryText)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, KernelTheme.horizontalPadding)
    }
}

// MARK: - Small stat chip

public struct StatChip: View {
    let value: String
    let label: String
    let symbolName: String
    let tint: Color

    public init(value: String, label: String, symbolName: String, tint: Color = KernelTheme.primaryText) {
        self.value = value
        self.label = label
        self.symbolName = symbolName
        self.tint = tint
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Image(systemName: symbolName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tint)
            Text(value)
                .font(.system(size: 18, weight: .bold, design: .rounded))
                .foregroundStyle(KernelTheme.primaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(KernelTheme.secondaryText)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .kernelGlassSurface(cornerRadius: 14, fillOpacity: 0.20, borderOpacity: 0.08)
    }
}

extension Array where Element == Game {
    /// Keeps the first occurrence of each game id.
    func uniqued() -> [Game] {
        var seen = Set<String>()
        return filter { seen.insert($0.id).inserted }
    }

    /// Shuffle that is stable for the current launch and day, so shelves do not jump on every redraw.
    func shuffledStable() -> [Game] {
        let day = Calendar.current.ordinality(of: .day, in: .era, for: .now) ?? 0
        let keys = Dictionary(uniqueKeysWithValues: uniqued().map { game -> (String, Int) in
            var hasher = Hasher()
            hasher.combine(game.id)
            hasher.combine(day)
            return (game.id, hasher.finalize())
        })
        return uniqued().sorted { (keys[$0.id] ?? 0) < (keys[$1.id] ?? 0) }
    }
}

public extension Game {
    /// Play-time based progress against the HowLongToBeat-style estimate, when the catalog has one.
    /// This is an approximation of story progress, labelled as such in the UI.
    @MainActor
    func estimatedProgress(history: PlayHistoryStore) -> Double? {
        guard let hours = estimatedPlaytimeHours, hours > 0 else { return nil }
        if history.status(for: self).countsAsBeaten { return 1 }
        return min(0.99, history.totalSeconds(for: id) / (Double(hours) * 3600))
    }
}
