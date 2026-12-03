import SwiftUI

public struct CollectionsView: View {
    @Environment(CatalogService.self) private var catalogService
    @Environment(CollectionStore.self) private var collectionStore

    @State private var showCreateSheet = false
    @State private var showSettingsSheet = false

    private let columns = [
        GridItem(.flexible(), spacing: 14),
        GridItem(.flexible(), spacing: 14)
    ]

    public init() {}

    public var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(alignment: .center) {
                        Text("Colecciones")
                            .font(.system(size: 34, weight: .bold))
                            .foregroundStyle(KernelTheme.primaryText)

                        Spacer()

                        KernelGlassCircleButton(systemImage: "gearshape.fill", size: 38) {
                            showSettingsSheet = true
                        }
                    }
                    .padding(.horizontal, KernelTheme.horizontalPadding)
                    .padding(.top, 10)

                    LazyVGrid(columns: columns, spacing: 14) {
                        createNewCard

                        ForEach(collectionStore.collections) { collection in
                            let games = collectionStore.resolvedGames(
                                for: collection,
                                in: catalogService.games
                            )
                            NavigationLink(value: collection) {
                                CollectionPlaylistCard(collection: collection, games: games)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                if collection.kind == .userCustom {
                                    Button("Eliminar colección", role: .destructive) {
                                        collectionStore.deleteCollection(id: collection.id)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, KernelTheme.horizontalPadding)
                    .padding(.bottom, 32)
                }
            }
            .background(KernelTheme.oledBackground.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: GameCollection.self) { collection in
                CollectionDetailView(collection: collection)
            }
            .navigationDestination(for: Game.self) { game in
                GameDetailView(game: game, backTitle: "Colecciones")
            }
            .sheet(isPresented: $showCreateSheet) {
                CreateCollectionSheet()
                    .presentationDetents([.medium])
                    .presentationDragIndicator(.visible)
            }
            .sheet(isPresented: $showSettingsSheet) {
                NavigationStack {
                    SettingsView()
                }
            }
        }
    }

    private var createNewCard: some View {
        Button {
            showCreateSheet = true
        } label: {
            VStack(spacing: 12) {
                Spacer()
                Image(systemName: "plus")
                    .font(.system(size: 34, weight: .regular))
                    .foregroundStyle(Color.white.opacity(0.92))
                Text("Crear nueva")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.92))
                Spacer()
            }
            .frame(maxWidth: .infinity)
            .aspectRatio(1.0, contentMode: .fit)
            .background(
                RoundedRectangle(cornerRadius: KernelTheme.collectionCardCornerRadius, style: .continuous)
                    .fill(KernelTheme.collectionCardSurface)
            )
            .overlay {
                RoundedRectangle(cornerRadius: KernelTheme.collectionCardCornerRadius, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.8)
            }
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Kernel Playlist-Style Collection Card

private struct CollectionPlaylistCard: View {
    let collection: GameCollection
    let games: [Game]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            collageArea
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            VStack(alignment: .leading, spacing: 2) {
                Text(collection.name)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(KernelTheme.primaryText)
                    .lineLimit(1)

                Text(games.count == 1 ? "1 juego" : "\(games.count) juegos")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(KernelTheme.secondaryText)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 14)
        }
        .frame(maxWidth: .infinity)
        .aspectRatio(1.0, contentMode: .fit)
        .background(
            RoundedRectangle(cornerRadius: KernelTheme.collectionCardCornerRadius, style: .continuous)
                .fill(KernelTheme.collectionCardSurface)
        )
        .overlay {
            RoundedRectangle(cornerRadius: KernelTheme.collectionCardCornerRadius, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.8)
        }
    }

    @ViewBuilder
    private var collageArea: some View {
        let previewGames = Array(games.prefix(4))
        if previewGames.isEmpty {
            VStack {
                Spacer()
                Image(systemName: collection.iconSymbol)
                    .font(.system(size: 38, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.white.opacity(0.75))
                Spacer()
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 10)
        } else {
            HStack(spacing: -12) {
                ForEach(Array(previewGames.enumerated()), id: \.element.id) { index, game in
                    KernelArtworkImage(
                        url: game.coverUrl,
                        cornerRadius: 7,
                        contentMode: .fill
                    )
                    .aspectRatio(2.0 / 3.0, contentMode: .fit)
                    .frame(height: 78)
                    .shadow(color: .black.opacity(0.45), radius: 6, x: 2, y: 4)
                    .zIndex(Double(previewGames.count - index))
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Collection Detail View

private struct CollectionDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(CatalogService.self) private var catalogService
    @Environment(CollectionStore.self) private var collectionStore

    let collection: GameCollection

    private let gridColumns = [
        GridItem(.flexible(), spacing: KernelTheme.gridSpacing),
        GridItem(.flexible(), spacing: KernelTheme.gridSpacing),
        GridItem(.flexible(), spacing: KernelTheme.gridSpacing)
    ]

    private var games: [Game] {
        let liveCollection = collectionStore.collections.first(where: { $0.id == collection.id }) ?? collection
        return collectionStore.resolvedGames(for: liveCollection, in: catalogService.games)
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Button {
                        dismiss()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 16, weight: .semibold))
                            Text("Colecciones")
                                .font(.system(size: 17, weight: .regular))
                        }
                        .foregroundStyle(Color.white.opacity(0.92))
                    }
                    .buttonStyle(.plain)

                    Spacer()
                }
                .padding(.horizontal, KernelTheme.horizontalPadding)
                .padding(.top, 8)

                VStack(alignment: .leading, spacing: 4) {
                    Text(collection.name)
                        .font(.system(size: 30, weight: .bold))
                        .foregroundStyle(KernelTheme.primaryText)
                    Text(games.count == 1 ? "1 juego en esta lista" : "\(games.count) juegos en esta lista")
                        .font(.system(size: 14))
                        .foregroundStyle(KernelTheme.secondaryText)
                }
                .padding(.horizontal, KernelTheme.horizontalPadding)

                if games.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: collection.iconSymbol)
                            .font(.system(size: 32, weight: .light))
                            .foregroundStyle(KernelTheme.secondaryText)
                        Text("Añade juegos desde su ficha para verlos aquí.")
                            .font(.system(size: 14))
                            .foregroundStyle(KernelTheme.secondaryText)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 60)
                } else {
                    LazyVGrid(columns: gridColumns, spacing: KernelTheme.gridSpacing) {
                        ForEach(games) { game in
                            NavigationLink(value: game) {
                                KernelArtworkImage(
                                    url: game.coverUrl,
                                    cornerRadius: KernelTheme.gridPosterCornerRadius,
                                    contentMode: .fill
                                )
                                .aspectRatio(2.0 / 3.0, contentMode: .fit)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, KernelTheme.horizontalPadding)
                }
            }
            .padding(.bottom, 32)
        }
        .background(KernelTheme.oledBackground.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }
}
