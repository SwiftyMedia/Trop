//
//  SongMenuSheet.swift
//  Trop
//
//  Created by 686udjie on 26/08/2026.
//

import SwiftUI

struct SongMenuSheet: View {
    let song: SongItem
    var onNavigate: ((DetailRoute) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var downloadManager = DownloadManager.shared
    @ObservedObject private var likeStore = LikeStore.shared

    enum Destination: Hashable {
        case details
        case similar
    }

    @State private var pin = PinState()
    @State private var showPlaylistPicker = false
    @State private var showArtistPicker = false
    @State private var showRadioOptions = false
    @State private var showShareDialog = false
    @State private var showComments = false
    @State private var isResolvingArtist = false
    /// Played state when the song is a known podcast episode, else nil
    @State private var isEpisodePlayed: Bool?
    /// Looked up when the song has no link to its album
    @State private var album: (id: String, title: String?)?

    private var isLiked: Bool {
        likeStore.isLiked(videoId: song.videoId)
    }
    var body: some View {
        SheetChrome {
            Group {
                headerCard
                actionGrid
                MenuCard {
                    MenuRow(
                        icon: isLiked ? "heart.slash" : "heart",
                        title: isLiked ? "Unlike" : "Like"
                    ) {
                        Task { await likeStore.toggle(song: song) }
                    }
                    MenuDivider()
                    downloadRow
                    if UploadLibrary.shared.canDelete(song) {
                        MenuDivider()
                        DeleteUploadRow(song: song) { dismiss() }
                    }
                    if let isEpisodePlayed {
                        MenuDivider()
                        MenuRow(
                            icon: isEpisodePlayed ? "circle" : "checkmark.circle",
                            title: isEpisodePlayed ? "Mark as Unplayed" : "Mark as Played"
                        ) { togglePlayed(isEpisodePlayed) }
                    }
                }
                MenuCard {
                    MenuRow(
                        icon: "text.insert",
                        title: "Play Next",
                        subtitle: "Add to the queue, next in line"
                    ) { playNext() }
                    MenuDivider()
                    MenuRow(
                        icon: "list.bullet",
                        title: "Add to Queue",
                        subtitle: "Add to the end of the queue"
                    ) { addToQueue() }
                    MenuDivider()
                    MenuRow(
                        icon: pin.isPinned ? "pin.fill" : "pin",
                        title: pin.isPinned ? "Unpin from Quick Picks" : "Pin to Quick Picks"
                    ) { Task { await pin.toggle(song: song) } }
                    MenuDivider()
                    MenuRow(
                        icon: "music.mic",
                        title: "View Artist",
                        subtitle: song.artistNamesDisplay
                    ) { handleViewArtist() }
                    if let albumId = song.firstAlbumBrowseId ?? album?.id {
                        MenuDivider()
                        MenuRow(
                            icon: "record.circle",
                            title: "View Album",
                            subtitle: song.album ?? album?.title
                        ) { navigate(.album(browseId: albumId)) }
                    }
                }
                MenuCard {
                    MenuRow(
                        icon: "bubble.left.and.bubble.right",
                        title: "Comments",
                        subtitle: "Top & newest from YouTube"
                    ) { showComments = true }
                    MenuDivider()
                    NavigationLink(value: Destination.details) {
                        MenuRowLabel(
                            icon: "info.circle",
                            title: "Details",
                            subtitle: "Metadata & stream information"
                        )
                    }
                    .buttonStyle(.plain)
                    MenuDivider()
                    NavigationLink(value: Destination.similar) {
                        MenuRowLabel(
                            icon: "dot.radiowaves.left.and.right",
                            title: "Similar to this song",
                            subtitle: "More like “\(song.title)”"
                        )
                    }
                    .buttonStyle(.plain)
                    MenuDivider()
                    MenuRow(
                        icon: "slider.horizontal.3",
                        title: "Customize Radio",
                        subtitle: "Style, size & explicit filter"
                    ) { showRadioOptions = true }
                }
                SongFeedbackCard(song: song, onDone: { dismiss() })
            }
            .navigationDestination(for: Destination.self) { dest in
                switch dest {
                case .details:
                    SongDetailsView(song: song)
                case .similar:
                    SimilarSongsView(
                        song: song,
                        onNavigate: onNavigate,
                        onPlaySong: { similar, songs in
                            playSimilarAndExpand(similar, in: songs)
                        }
                    )
                }
            }
        }
        .confirmationDialog("View Artist", isPresented: $showArtistPicker, titleVisibility: .visible) {
            ForEach(song.artists.filter { !$0.name.isEmpty }, id: \.self) { artist in
                Button(artist.name) {
                    openArtist(artist)
                }
            }
        }
        .sheet(isPresented: $showPlaylistPicker) {
            AddSongToPlaylistSheet(song: song)
        }
        .sheet(isPresented: $showRadioOptions) {
            RadioOptionsSheet(song: song)
        }
        .sheet(isPresented: $showComments) {
            CommentsSheet(
                videoId: song.videoId,
                songTitle: song.title,
                onNavigate: { route in
                    if onNavigate != nil {
                        navigate(route)
                    } else {
                        // No parent chain to forward to — close and push directly.
                        dismiss()
                        AppRouter.shared.open(route)
                    }
                }
            )
        }
        .confirmationDialog("Share", isPresented: $showShareDialog, titleVisibility: .visible) {
            Button("Copy Link") {
                UIPasteboard.general.string = song.webUrl
                dismiss()
            }
            Button("Share with Other Apps") {
                share()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(song.title)
        }
        .task {
            await pin.load(videoId: song.videoId)
            if let played = await EpisodePlaybackStore.shared.playedState(videoId: song.videoId) {
                isEpisodePlayed = played
            } else if song.musicVideoType == NowPlaying.podcastEpisodeType {
                isEpisodePlayed = false
            }
        }
        .task {
            guard song.firstAlbumBrowseId == nil else { return }
            do {
                album = try await PersonalizationService.shared.fetchAlbum(videoId: song.videoId)
            } catch {
                // Closing the menu cancels the lookup
                if !Task.isCancelled { Log.personalization.error("Finding the song's album failed: \(error)") }
            }
        }
    }

    private func togglePlayed(_ currentlyPlayed: Bool) {
        let song = song
        Task { await EpisodePlaybackStore.shared.setPlayed(!currentlyPlayed, episode: song) }
        dismiss()
    }

    // MARK: - Header

    private var headerCard: some View {
        SheetHeader(
            artworkURL: song.thumbnailUrl,
            title: song.title,
            subtitle: song.artistNamesDisplay
        )
    }

    // MARK: - Action Grid

    private var actionGrid: some View {
        SheetActionTiles {
            SheetActionTile(icon: "dot.radiowaves.left.and.right", label: "Start Radio") {
                startRadio()
            }
            SheetActionTile(icon: "music.note.list", label: "Playlist") {
                showPlaylistPicker = true
            }
            SheetActionTile(icon: "square.and.arrow.up", label: "Share") {
                showShareDialog = true
            }
        }
    }

    private var downloadRow: some View {
        let state = downloadManager.state(for: song.videoId)
        return Group {
            switch state {
            case .completed:
                MenuRow(icon: "checkmark.circle.fill", title: "Remove Download", destructive: true) {
                    Task { await downloadManager.delete(videoId: song.videoId) }
                }
            case .downloading:
                MenuRow(icon: "arrow.down.circle", title: "Downloading…") {}
                    .disabled(true)
            case .notStarted, .failed:
                MenuRow(icon: "arrow.down.circle", title: "Download") {
                    Task { await downloadManager.download(song: song, first: true) }
                }
            }
        }
    }

    // MARK: - Actions

    private func startRadio() {
        PlaybackQueue.startRadio(for: song)
        dismiss()
    }

    private func playNext() {
        let np = NowPlaying.shared
        let insertIndex = min(np.queueIndex + 1, np.queueSongs.count)
        np.queueSongs.insert(song, at: insertIndex)
        np.repairQueueIndex()
        np.persistQueueState()
        dismiss()
    }

    private func addToQueue() {
        let np = NowPlaying.shared
        np.queueSongs.append(song)
        np.persistQueueState()
        dismiss()
    }

    private func share() {
        shareSong(song, downloadManager: downloadManager, afterDismiss: { dismiss() })
    }

    private func navigate(_ route: DetailRoute) {
        dismiss()
        onNavigate?(route)
    }

    private func playSimilarAndExpand(_ similar: SongItem, in songs: [SongItem]) {
        dismiss()
        PlaybackQueue.play(similar, in: songs, log: Log.search, context: "SimilarTo tap")
        AppRouter.shared.expandPlayer()
    }

    private func handleViewArtist() {
        guard !isResolvingArtist else { return }
        let namedArtists = song.artists.filter { !$0.name.isEmpty }
        if namedArtists.count > 1 {
            showArtistPicker = true
            return
        }
        guard let artist = namedArtists.first else { return }
        openArtist(artist)
    }

    private func openArtist(_ artist: YTArtist) {
        if let id = artist.id {
            navigate(.artist(browseId: id))
            return
        }
        resolveArtistByName(artist.name)
    }

    private func resolveArtistByName(_ name: String) {
        guard !name.isEmpty else { return }
        isResolvingArtist = true
        Task {
            defer { isResolvingArtist = false }
            var browseId: String?
            do {
                let json = try await SearchService.shared.search(query: name)
                let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                browseId = SearchParser.parseSearchResults(from: json)
                    .flatMap(\.items)
                    .compactMap { item -> (String, String)? in
                        if case .artist(let artist) = item { return (artist.name, artist.browseId) }
                        return nil
                    }
                    .first {
                        $0.0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == wanted
                    }?.1
            } catch {
                browseId = nil
            }
            if let browseId {
                navigate(.artist(browseId: browseId))
            }
        }
    }
}
