//
//  PlaylistMoreSheet.swift
//  Trop
//
//  Created by 686udjie on 28/08/2026.
//

import SwiftUI

struct PlaylistMoreSheet: View {
    let playlist: PlaylistDetailInfo
    /// Every song of the playlist, even while its list is still loading
    let allSongs: () async -> [SongItem]
    var onSync: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var showEditAlert = false
    @State private var editedName = ""
    @State private var showOrganize = false
    @State private var showAddToPlaylist = false

    var body: some View {
        SheetChrome {
            MenuCard {
                // Built-in playlists only exist in Trop
                if !playlist.playlistId.isEmpty {
                    MenuRow(
                        icon: "pencil",
                        title: "Edit",
                        subtitle: "Edit playlist"
                    ) {
                        editedName = playlist.title
                        showEditAlert = true
                    }
                    MenuDivider()
                    MenuRow(
                        icon: "folder",
                        title: "Organize",
                        subtitle: "Cover, folder and visibility on this device"
                    ) {
                        showOrganize = true
                    }
                    MenuDivider()
                }
                MenuRow(
                    icon: "arrow.triangle.2.circlepath",
                    title: "Sync",
                    subtitle: "Sync this playlist with YouTube Music"
                ) {
                    onSync?()
                    dismiss()
                }
                MenuDivider()
                if !playlist.songs.isEmpty {
                    MenuRow(
                        icon: "text.badge.plus",
                        title: "Add to Playlist",
                        subtitle: "Add every song to another playlist"
                    ) {
                        showAddToPlaylist = true
                    }
                    MenuDivider()
                }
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
                if !playlist.playlistId.isEmpty {
                    MenuRow(
                        icon: "square.and.arrow.up",
                        title: "Share",
                        subtitle: "Share this playlist with others"
                    ) {
                        share()
                        dismiss()
                    }
                    MenuDivider()
                }
                MenuRow(
                    icon: "trash",
                    title: "Delete",
                    subtitle: "Remove all downloads",
                    destructive: true
                ) {
                    deleteAllDownloads()
                    dismiss()
                }
            }
        }
        .sheet(isPresented: $showOrganize) {
            PlaylistOrganizeSheet(playlistId: playlist.playlistId, playlistName: playlist.title)
        }
        .sheet(isPresented: $showAddToPlaylist) {
            AddSongToPlaylistSheet(songs: playlist.songs, sourcePlaylistId: playlist.playlistId)
        }
        .textPrompt(
            "Rename Playlist",
            isPresented: $showEditAlert,
            placeholder: "Playlist name",
            text: $editedName,
            okTitle: "Rename",
            onOK: renamePlaylist
        )
    }

    // MARK: - Actions

    private func renamePlaylist() {
        let name = editedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != playlist.title else { return }
        Task {
            try? await SyncBridge.mutations.renamePlaylist(
                playlistId: playlist.playlistId,
                newName: name
            )
        }
    }

    private func addToQueue() {
        Task {
            let np = NowPlaying.shared
            np.queueSongs.append(contentsOf: await allSongs())
            np.persistQueueState()
        }
    }

    private func downloadAll() {
        Task {
            for song in await allSongs() {
                Task { await DownloadManager.shared.download(song: song) }
            }
        }
    }

    private func share() {
        guard let url = URL.playlistShareURL(id: playlist.playlistId) else { return }
        presentShareSheet(items: [url])
        dismiss()
    }

    private func deleteAllDownloads() {
        let dm = DownloadManager.shared
        for song in playlist.songs {
            Task { await dm.delete(videoId: song.videoId) }
        }
    }
}
