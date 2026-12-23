//
//  AlbumDetailView.swift
//  Trop
//
//  Created by 686udjie on 03/07/2026.
//

import SwiftUI

// MARK: - View Model

@MainActor
@Observable
final class AlbumDetailViewModel {
    let browseId: String
    var album: AlbumDetailInfo?
    var isLoading = true
    var error: Error?
    var isSaved = false

    private let innerTube = InnerTubeClient.tropShared

    init(browseId: String) {
        self.browseId = browseId
    }

    /// Fetches album browse page from InnerTube and parses the response.
    func load() async {
        Log.albumDetailViewModel.debug("Loading album browseId=\(browseId)")
        isLoading = true
        error = nil

        do {
            let json = try await innerTube.browseNode(browseId: browseId)
            Log.albumDetailViewModel.debug("Got browse response, parsing...")
            let parsed = AlbumDetailInfo(YouTubeMusicAlbumParser.page(in: json), browseId: browseId)
            album = parsed
            Log.albumDetailViewModel.debug("Parsed album: \(parsed.title), \(parsed.songs.count) songs")
            isLoading = false
            await refreshSavedState()
        } catch {
            Log.albumDetailViewModel.error("Failed: \(error)")
            self.error = error
            isLoading = false
        }
    }

    func refreshSavedState() async {
        let entity = try? await DatabaseService.shared.fetchOne(AlbumEntity.self, key: browseId)
        isSaved = entity?.bookmarkedAt != nil
    }

    func toggleSave() async {
        guard let album else { return }
        let currentlySaved = isSaved
        isSaved = !currentlySaved
        do {
            if currentlySaved {
                try await SyncBridge.mutations.unsaveAlbum(browseId: browseId)
            } else {
                try await SyncBridge.mutations.saveAlbum(
                    browseId: browseId,
                    title: album.title,
                    thumbnailUrl: album.thumbnailUrl,
                    playlistId: album.playlistId,
                    songCount: album.songCount,
                    duration: album.duration
                )
            }
        } catch {
            Log.albumDetailViewModel.error("Toggle save failed: \(error)")
        }
        await refreshSavedState()
    }
}

// MARK: - View

struct AlbumDetailView: View {
    let browseId: String
    @State private var viewModel: AlbumDetailViewModel
    @State private var pendingRoute: DetailRoute?
    @State private var showMoreSheet = false
    @Environment(\.settingsStore) private var settings

    @Environment(\.dismiss) private var dismiss

    init(browseId: String) {
        self.browseId = browseId
        _viewModel = State(initialValue: AlbumDetailViewModel(browseId: browseId))
    }

    var body: some View {
        ScrollView {
            DetailStateContainer(
                isLoading: viewModel.isLoading,
                error: viewModel.error,
                data: viewModel.album,
                noun: "album",
                emptyIcon: "music.note"
            ) { album in
                albumContent(for: album)
            }
        }
        .scrollDisabled(viewModel.isLoading || viewModel.error != nil || viewModel.album == nil)
        .miniPlayerTracksScroll()
        .navigationTitle(viewModel.album?.title ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard viewModel.isLoading else { return }
            await viewModel.load()
        }
        .detailRouteSheet(item: $pendingRoute)
    }

    @ViewBuilder
    private func albumContent(for album: AlbumDetailInfo) -> some View {
        LazyVStack(spacing: 0) {
            header(for: album)
                .padding(.bottom, 8)

            if album.songs.isEmpty {
                VStack(spacing: 8) {
                    Spacer().frame(height: 40)
                    Text("No songs found")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            } else {
                songList(for: album)
            }
        }
    }

    @ViewBuilder
    private func header(for album: AlbumDetailInfo) -> some View {
        VStack(spacing: 12) {
            // Album artwork
            HeroArtworkView(url: album.thumbnailUrl)

            // Album title
            Text(album.title)
                .font(.title2)
                .fontWeight(.bold)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            // Clickable artist names
            if !album.artists.isEmpty {
                HStack(spacing: 4) {
                    ForEach(Array(album.artists.enumerated()), id: \.offset) { i, artist in
                        if i > 0 {
                            Text(", ")
                                .foregroundColor(.secondary)
                        }
                        if let artistId = artist.id {
                            NavigationLink(value: DetailRoute.artist(browseId: artistId)) {
                                Text(artist.name)
                                    .font(.title3)
                                    .foregroundStyle(settings.accentColor)
                            }
                            .buttonStyle(.plain)
                        } else {
                            Text(artist.name)
                                .font(.title3)
                                .foregroundStyle(settings.accentColor)
                        }
                    }
                }
            }

            // Metadata: year • song count • duration
            let metaParts = metaStrings(for: album)
            if !metaParts.isEmpty {
                Text(metaParts.joined(separator: " · "))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            // Action buttons: shuffle, play, more (matches playlist header)
            PlaybackControlsView(
                showsMore: true,
                onPlay: { playAll(album) },
                onShuffle: { shufflePlay(album) },
                onMore: { showMoreSheet = true }
            )
        }
        .padding(.vertical, 16)
        .sheet(isPresented: $showMoreSheet) {
            if let album = viewModel.album {
                AlbumMoreSheet(
                    album: album,
                    isSaved: viewModel.isSaved,
                    onToggleSave: { Task { await viewModel.toggleSave() } }
                )
            }
        }
    }

    @ViewBuilder
    private func songList(for album: AlbumDetailInfo) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(album.songs.enumerated()), id: \.offset) { index, song in
                SongRowView(
                    song: song,
                    onTap: { playSong(song, in: album) },
                    onNavigate: { pendingRoute = $0 }
                )

                if index < album.songs.count - 1 {
                    Divider()
                        .padding(.leading, 68)
                }
            }
        }
    }

    // MARK: - Actions

    private func playAll(_ album: AlbumDetailInfo) {
        PlaybackQueue.play(album.songs, log: Log.albumDetail, context: "Playing from album \(album.title)")
    }

    private func shufflePlay(_ album: AlbumDetailInfo) {
        PlaybackQueue.playShuffled(album.songs, log: Log.albumDetail, context: "Shuffle playing from album \(album.title)")
    }

    private func playSong(_ song: SongItem, in album: AlbumDetailInfo) {
        PlaybackQueue.play(song, in: album.songs, log: Log.albumDetail, context: "Playing \(song.title)")
    }

    // MARK: - Helpers

    /// Builds metadata strings like "2024 • 12 songs • 45:30"
    private func metaStrings(for album: AlbumDetailInfo) -> [String] {
        var parts: [String] = []
        if let year = album.year { parts.append("\(year)") }
        if album.songCount > 0 { parts.append("\(album.songCount) song\(album.songCount != 1 ? "s" : "")") }
        if album.duration > 0 { parts.append(album.duration.formattedDuration) }
        return parts
    }
}

// MARK: - Album More Sheet

/// Overflow menu matching PlaylistMoreSheet, with Save to Library as the
/// first row (mirrors album.bookmarked_at).
struct AlbumMoreSheet: View {
    let album: AlbumDetailInfo
    let isSaved: Bool
    var onToggleSave: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SheetChrome {
            MenuCard {
                MenuRow(
                    icon: isSaved ? "bookmark.fill" : "bookmark",
                    title: isSaved ? "Saved" : "Save to Library",
                    subtitle: isSaved ? "Remove from your library" : "Add to your library"
                ) {
                    onToggleSave?()
                    dismiss()
                }
                MenuDivider()
                MenuRow(
                    icon: "list.bullet",
                    title: "Add to Queue",
                    subtitle: "Add to the end of the queue"
                ) {
                    addToQueue()
                    dismiss()
                }
                MenuDivider()
                MenuRow(
                    icon: "square.and.arrow.down",
                    title: "Download",
                    subtitle: "Download all songs for offline playback"
                ) {
                    downloadAll()
                    dismiss()
                }
                MenuDivider()
                MenuRow(
                    icon: "square.and.arrow.up",
                    title: "Share",
                    subtitle: "Share this album with others"
                ) {
                    share()
                    dismiss()
                }
            }
        }
    }

    private func addToQueue() {
        let np = NowPlaying.shared
        np.queueSongs.append(contentsOf: album.songs)
        np.persistQueueState()
    }

    private func downloadAll() {
        for song in album.songs {
            Task { await DownloadManager.shared.download(song: song) }
        }
    }

    private func share() {
        guard let url = URL(string: "https://music.youtube.com/browse/\(album.browseId)") else { return }
        presentShareSheet(items: [url])
        dismiss()
    }
}
