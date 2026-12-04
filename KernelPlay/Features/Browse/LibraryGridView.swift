import SwiftUI
import UIKit

/// Full library grid for any `LibraryScope`. Built for large libraries:
/// sort, filter by status / genre / JIT, in-place search and an A–Z index when sorted by title.
public struct LibraryGridView: View {
    public enum SortOrder: String, CaseIterable, Identifiable {
        case preset
        case title
        case lastPlayed
        case mostPlayed
        case recentlyAdded
        case releaseYear

        public var id: String { rawValue }

        var label: String {
            switch self {
            case .preset: return "Orden de la lista"
            case .title: return "Título (A–Z)"
            case .lastPlayed: return "Jugado recientemente"
            case .mostPlayed: return "Más jugado"
            case .recentlyAdded: return "Añadido recientemente"
            case .releaseYear: return "Año de lanzamiento"
            }
        }
    }

    @Environment(CatalogService.self) private var catalogService
    @Environment(PlayHistoryStore.self) private var history

    let scope: LibraryScope

    @State private var sortOrder: SortOrder = .preset
    @State private var statusFilter: GamePlayStatus?
    @State private var genreFilter: String?
    @State private var consoleFilter: ConsoleID?
    @State private var onlyWithoutJIT = false
    @State private var searchText = ""
    @AppStorage("library.columns") private var columnCount = 3

    public init(scope: LibraryScope) {
        self.scope = scope
    }

    private var baseGames: [Game] {
        LibraryQuery.games(for: scope, catalog: catalogService, history: history)
    }

    private var filteredGames: [Game] {
        var result = baseGames
        if let consoleFilter { result = result.filter { $0.console == consoleFilter } }
        if let statusFilter { result = result.filter { history.status(for: $0) == statusFilter } }
        if let genreFilter { result = result.filter { $0.genres.contains(genreFilter) } }
        if onlyWithoutJIT { result = result.filter { !$0.requiresJIT } }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty {
            result = result.filter { $0.matchesSearch(query) }
        }
        switch sortOrder {
        case .preset:
            break
        case .title:
            result.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .lastPlayed:
            result = history.recentlyPlayed(in: result) + result.filter { history.record(for: $0.id)?.lastPlayed == nil }
        case .mostPlayed:
            result.sort { history.totalSeconds(for: $0.id) > history.totalSeconds(for: $1.id) }
        case .recentlyAdded:
            result = history.recentlyAdded(in: result)
        case .releaseYear:
            result.sort { $0.releaseDate > $1.releaseDate }
        }
        return result
    }

    private var hasActiveFilters: Bool {
        statusFilter != nil || genreFilter != nil || consoleFilter != nil || onlyWithoutJIT
    }

    private var effectiveSortIsTitle: Bool {
        sortOrder == .title || (sortOrder == .preset && (scope.preset == .all || scope.preset == .unplayed))
    }

    public var body: some View {
        let games = filteredGames
        let anchors = effectiveSortIsTitle ? Self.letterAnchors(for: games) : [:]

        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    filterBar

                    Text(countLabel(games.count))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(KernelTheme.secondaryText)
                        .padding(.horizontal, KernelTheme.horizontalPadding)

                    if games.isEmpty {
                        emptyState
                    } else {
                        LazyVGrid(
                            columns: Array(repeating: GridItem(.flexible(), spacing: KernelTheme.gridSpacing, alignment: .top), count: columnCount),
                            spacing: 16
                        ) {
                            ForEach(games) { game in
                                NavigationLink(value: game) {
                                    GamePosterTile(
                                        game: game,
                                        caption: caption(for: game),
                                        showsConsole: scope.console == nil,
                                        progress: game.estimatedProgress(history: history)
                                    )
                                }
                                .buttonStyle(.plain)
                                .id(anchors[game.id].map { "letter-\($0)" } ?? game.id)
                            }
                        }
                        .padding(.horizontal, KernelTheme.horizontalPadding)
                        .padding(.trailing, anchors.isEmpty ? 0 : 10)
                    }
                }
                .padding(.vertical, 12)
            }
            .overlay(alignment: .trailing) {
                if anchors.count > 3 {
                    AlphabetScrubber(letters: Array(Set(anchors.values)).sorted()) { letter in
                        withAnimation(.easeOut(duration: 0.15)) {
                            proxy.scrollTo("letter-\(letter)", anchor: .top)
                        }
                    }
                    .padding(.trailing, 2)
                }
            }
        }
        .background(KernelTheme.oledBackground.ignoresSafeArea())
        .navigationTitle(scope.title)
        .navigationBarTitleDisplayMode(.large)
        .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Buscar en \(scope.title.lowercased())")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("Ordenar", selection: $sortOrder) {
                        ForEach(SortOrder.allCases) { order in
                            Text(order.label).tag(order)
                        }
                    }
                    Divider()
                    Picker("Columnas", selection: $columnCount) {
                        Label("3 columnas", systemImage: "square.grid.3x3").tag(3)
                        Label("4 columnas", systemImage: "square.grid.4x3.fill").tag(4)
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down.circle")
                }
            }
        }
    }

    // MARK: - Filters

    private var filterBar: some View {
        let genres = LibraryQuery.topGenres(in: baseGames, limit: 30)
        let consoles = Set(baseGames.map(\.console))
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if hasActiveFilters {
                    Button {
                        statusFilter = nil
                        genreFilter = nil
                        consoleFilter = nil
                        onlyWithoutJIT = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .bold))
                            .frame(width: 32, height: 32)
                            .kernelGlassSurface(cornerRadius: 16, fillOpacity: 0.3, borderOpacity: 0.1)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(KernelTheme.primaryText)
                }

                if scope.console == nil && consoles.count > 1 {
                    Menu {
                        Button("Todas") { consoleFilter = nil }
                        ForEach(ConsoleSpec.ordered.filter { consoles.contains($0.id) }) { spec in
                            Button(spec.displayName) { consoleFilter = spec.id }
                        }
                    } label: {
                        FilterChip(title: consoleFilter?.spec.shortName ?? "Consola", isActive: consoleFilter != nil)
                    }
                }

                Menu {
                    Button("Cualquiera") { statusFilter = nil }
                    ForEach(GamePlayStatus.selectable) { status in
                        Button {
                            statusFilter = status
                        } label: {
                            Label(status.label, systemImage: status.symbolName)
                        }
                    }
                } label: {
                    FilterChip(title: statusFilter?.label ?? "Estado", isActive: statusFilter != nil)
                }

                if !genres.isEmpty {
                    Menu {
                        Button("Todos") { genreFilter = nil }
                        ForEach(genres, id: \.self) { genre in
                            Button(genre) { genreFilter = genre }
                        }
                    } label: {
                        FilterChip(title: genreFilter ?? "Género", isActive: genreFilter != nil)
                    }
                }

                Button {
                    onlyWithoutJIT.toggle()
                } label: {
                    FilterChip(title: "Sin JIT", isActive: onlyWithoutJIT, showsChevron: false)
                }
                .buttonStyle(.plain)
            }
        }
        .contentMargins(.horizontal, KernelTheme.horizontalPadding, for: .scrollContent)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "square.stack.3d.up.slash")
                .font(.system(size: 36, weight: .semibold))
                .foregroundStyle(KernelTheme.secondaryText)
            Text(hasActiveFilters || !searchText.isEmpty ? "Ningún juego coincide con los filtros" : "Todavía no hay juegos aquí")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(KernelTheme.softBodyText)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }

    private func countLabel(_ count: Int) -> String {
        count == 1 ? "1 juego" : "\(count) juegos"
    }

    private func caption(for game: Game) -> GamePosterTile.Caption {
        if columnCount >= 4 { return .none }
        switch sortOrder == .preset ? defaultDetailForPreset : sortOrder {
        case .lastPlayed:
            return .titleAndDetail(history.lastPlayedRelativeString(for: game.id) ?? "Sin jugar")
        case .mostPlayed:
            return .titleAndDetail(PlayHistoryStore.formattedPlaytime(history.totalSeconds(for: game.id)))
        case .releaseYear:
            return .titleAndDetail(game.releaseYear)
        default:
            return .title
        }
    }

    private var defaultDetailForPreset: SortOrder {
        switch scope.preset {
        case .recentlyPlayed, .storyUnfinished: return .lastPlayed
        case .mostPlayed: return .mostPlayed
        default: return .title
        }
    }

    /// First game id for each initial letter ("#" for digits and symbols).
    private static func letterAnchors(for games: [Game]) -> [String: String] {
        var seen = Set<String>()
        var anchors: [String: String] = [:]
        for game in games {
            let letter = game.indexLetter
            if seen.insert(letter).inserted {
                anchors[game.id] = letter
            }
        }
        return anchors
    }
}

private struct FilterChip: View {
    let title: String
    let isActive: Bool
    var showsChevron = true

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
                .lineLimit(1)
            if showsChevron {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
            }
        }
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(isActive ? Color.black : KernelTheme.primaryText)
        .padding(.horizontal, 12)
        .frame(height: 32)
        .background {
            if isActive {
                Capsule().fill(Color.white)
            } else {
                Capsule().fill(Color.white.opacity(0.10))
            }
        }
        .overlay(Capsule().strokeBorder(Color.white.opacity(isActive ? 0 : 0.10), lineWidth: 0.7))
    }
}

/// Vertical letter index; tap or drag to jump.
private struct AlphabetScrubber: View {
    let letters: [String]
    let onSelect: (String) -> Void

    @State private var lastLetter: String?

    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                ForEach(letters, id: \.self) { letter in
                    Text(letter)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(KernelTheme.secondaryText)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard !letters.isEmpty else { return }
                        let slot = proxy.size.height / CGFloat(letters.count)
                        let index = min(letters.count - 1, max(0, Int(value.location.y / max(slot, 1))))
                        let letter = letters[index]
                        if letter != lastLetter {
                            lastLetter = letter
                            UISelectionFeedbackGenerator().selectionChanged()
                            onSelect(letter)
                        }
                    }
                    .onEnded { _ in lastLetter = nil }
            )
        }
        .frame(width: 16, height: min(CGFloat(letters.count) * 16, 420))
        .frame(maxHeight: .infinity)
    }
}

public extension Game {
    /// Search that ignores case and accents ("pokemon" finds "Pokémon"), over title, developer, console and genres.
    func matchesSearch(_ query: String) -> Bool {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        if title.range(of: query, options: options) != nil { return true }
        if let developer, developer.range(of: query, options: options) != nil { return true }
        if consoleSpec.displayName.range(of: query, options: options) != nil { return true }
        if consoleSpec.shortName.range(of: query, options: options) != nil { return true }
        return genres.contains { $0.range(of: query, options: options) != nil }
    }

    /// Initial used by the A–Z index.
    var indexLetter: String {
        let folded = title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        guard let first = folded.unicodeScalars.first(where: { CharacterSet.alphanumerics.contains($0) }) else { return "#" }
        let letter = String(first).uppercased()
        return letter.rangeOfCharacter(from: .letters) != nil ? letter : "#"
    }
}
