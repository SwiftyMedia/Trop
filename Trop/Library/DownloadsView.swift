//
//  DownloadsView.swift
//  Trop
//

import SwiftUI

struct DownloadsView: View {
    @Environment(SettingsStore.self) private var settings
    @ObservedObject private var downloadManager = DownloadManager.shared
    @State private var pendingRoute: DetailRoute?
    @State private var showMoreSheet = false
    @State private var isSelecting = false
    @State private var selection: Set<String> = []

    private var selectedSongs: [SongItem] {
        songs.filter { selection.contains($0.videoId) }
    }

    private var tracks: [DownloadedTrackEntity] { downloadManager.tracks }
    private var songs: [SongItem] { tracks.map { SongItem(entity: $0) } }
    private var activeDownloads: [DownloadManager.ActiveDownload] {
        downloadManager.activeDownloads
    }

    var body: some View {
        Group {
            if !downloadManager.isLoaded {
                LoadingStateView("Loading downloads…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if tracks.isEmpty && activeDownloads.isEmpty {
                emptyView
            } else {
                contentView
            }
        }
        .background(Color.themed(\.groupedBackground, else: Color(.systemGroupedBackground)))
        .navigationTitle(isSelecting ? SelectionTitle.text(count: selection.count) : Text("Downloads"))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await downloadManager.reload() }
        .task {
            if !downloadManager.isLoaded {
                await downloadManager.reload()
            }
        }
        .toolbar {
            if isSelecting {
                SelectionTopBarItems(selection: $selection, selectableIDs: tracks.map(\.id), onDone: endSelecting)
            }
        }
        .songSelectionToolbar(
            isSelecting: isSelecting,
            songs: selectedSongs,
            removeTitle: "Delete Downloads",
            onRemove: deleteSelected,
            onFinish: endSelecting
        )
        .detailRouteSheet(item: $pendingRoute)
    }

    private func startSelecting() {
        guard !tracks.isEmpty else { return }
        withAnimation(SelectionAnimation.swap) {
            selection = []
            isSelecting = true
        }
    }

    private func endSelecting() {
        withAnimation(SelectionAnimation.swap) {
            isSelecting = false
            selection = []
        }
    }

    private func deleteSelected() {
        let ids = selection
        endSelecting()
        Task {
            for id in ids {
                await downloadManager.delete(videoId: id)
            }
        }
    }

    private var emptyView: some View {
        ContentUnavailableView {
            Label("No Downloads Yet", systemImage: "arrow.down.circle")
        } description: {
            Text("Save songs for offline listening from the player menu, or enable auto-download when you like a track.")
        } actions: {
            NavigationLink {
                DownloadSettingsView()
            } label: {
                Text("Download Settings")
                    .font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .tint(settings.accentColor)
        }
        .miniPlayerTracksScroll()
    }

    private var contentView: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                header
                    .padding(.bottom, 8)

                if !activeDownloads.isEmpty {
                    activeDownloadsSection
                }

                if !songs.isEmpty {
                    songList
                }
            }
        }
        .scrollDisabled(!downloadManager.isLoaded)
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .miniPlayerTracksScroll()
        .twoFingerSelection(
            order: tracks.map(\.id),
            selection: $selection,
            isSelecting: isSelecting,
            onBegin: startSelecting
        )
    }

    private var header: some View {
        PlaylistHeaderView(
            title: "Downloads",
            thumbnails: Array(tracks.prefix(4).compactMap(\.thumbnailUrl)),
            songCount: tracks.count,
            duration: tracks.reduce(0) { $0 + $1.duration },
            accentColor: settings.accentColor,
            onPlay: playAll,
            onShuffle: shufflePlay,
            onMore: { showMoreSheet = true }
        )
        .sheet(isPresented: $showMoreSheet) {
            DownloadsMoreSheet(songs: songs)
        }
    }

    private var activeDownloadsSection: some View {
        VStack(spacing: 0) {
            SectionLabel(title: "Downloading", systemImage: "arrow.down.circle")
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            ForEach(activeDownloads, id: \.videoId) { item in
                ActiveDownloadRow(videoId: item.videoId, progress: item.progress, isVideo: item.isVideo)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 4)
            }
        }
        .padding(.bottom, 16)
    }

    private var songList: some View {
        // O(n²)
        let songs = songs
        let lastIndex = songs.count - 1
        return VStack(spacing: 0) {
            // By song, not position: a row's open menu must go with its song when a removal shifts the list
            ForEach(Array(songs.enumerated()), id: \.element.videoId) { index, song in
                if isSelecting {
                    SelectableRow(
                        isSelected: selection.contains(song.videoId),
                        onToggle: { selection.toggle(song.videoId) },
                        content: { SongRowView(song: song, artSize: 48, artRadius: 8, onTap: {}) }
                    )
                    .selectionRowFrame(song.videoId)
                } else {
                    SongRowView(
                        song: song,
                        artSize: 48,
                        artRadius: 8,
                        onTap: { playSong(song) },
                        onNavigate: { pendingRoute = $0 }
                    )
                    .selectionRowFrame(song.videoId)
                }

                if index < lastIndex {
                    Divider()
                        .padding(.leading, 76)
                }
            }
        }
    }

    private func playAll() {
        let songs = songs
        guard !songs.isEmpty else { return }
        NowPlaying.shared.setQueue(songs, startIndex: 0)
        NowPlaying.shared.update(with: songs[0])
        Task { await playLocal(songs[0]) }
    }

    private func shufflePlay() {
        let songs = songs.shuffled()
        guard !songs.isEmpty else { return }
        NowPlaying.shared.setQueue(songs, startIndex: 0)
        NowPlaying.shared.update(with: songs[0])
        Task { await playLocal(songs[0]) }
    }

    private func playSong(_ song: SongItem) {
        let songs = songs
        if let index = songs.firstIndex(where: { $0.videoId == song.videoId }) {
            NowPlaying.shared.setQueue(songs, startIndex: index)
        } else {
            NowPlaying.shared.setQueue([song], startIndex: 0)
        }
        NowPlaying.shared.update(with: song)
        Task { await playLocal(song) }
    }

    private func playLocal(_ song: SongItem) async {
        guard let localURL = await downloadManager.localURL(for: song.videoId) else { return }
        let artists = song.artists
        let displayArtist = artists.map(\.name).joined(separator: ", ")
        await PlayerController.shared.play(
            url: localURL.absoluteString,
            title: song.title,
            artist: displayArtist,
            videoId: song.videoId,
            duration: TimeInterval(song.duration),
            artists: artists
        )
        await MainActor.run {
            NowPlaying.shared.updateVideoAvailability(
                videoId: song.videoId,
                hasVideo: downloadManager.videoURL(for: song.videoId) != nil
            )
        }
    }
}
