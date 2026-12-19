//
//  AddToPlaylistSheet.swift
//  Trop
//
//  Created by 686udjie on 08/12/2026.
//

import GRDB
import SwiftUI

// MARK: - Membership

/// Reads and edits playlist membership from stored playlist rows (filled by library sync and opening a playlist)
enum PlaylistMembership {
    enum MembershipError: LocalizedError {
        case entryNotFound

        var errorDescription: String? {
            NSLocalizedString("This song could not be found in the playlist.", comment: "Removing a song from a playlist failed")
        }
    }

    /// Playlist ids whose stored rows contain every song in `songIds`
    static func playlistsContainingAll(_ songIds: [String]) async -> Set<String> {
        let unique = Array(Set(songIds))
        guard !unique.isEmpty else { return [] }
        do {
            return try await DatabaseService.shared.read { db in
                var counts: [String: Int] = [:]
                for chunk in DatabaseService.chunked(unique) {
                    // DISTINCT so a playlist holding a song twice doesn't count it twice
                    let ids = try String.fetchAll(
                        db,
                        sql: """
                            SELECT DISTINCT playlist_id, song_id FROM playlist_song_map
                            WHERE song_id IN (\(DatabaseService.placeholders(count: chunk.count)))
                            """,
                        arguments: StatementArguments(chunk)
                    )
                    for id in ids { counts[id, default: 0] += 1 }
                }
                return Set(counts.filter { $0.value >= unique.count }.keys)
            }
        } catch {
            Log.libraryOrganizer.error("Reading playlist membership failed: \(error)")
            return []
        }
    }

    /// `wholePlaylist` is the YouTube Music playlist `songs` came from, added in one edit when none of it is there yet
    static func add(_ songs: [SongItem], to playlistId: String, wholePlaylist: String? = nil) async throws {
        let present = try await storedSongIds(in: playlistId)
        let missing = songs.filter { !present.contains($0.videoId) }
        // Local playlists join on the song table, so songs from search or feeds need a row first
        try await ensureSongRows(missing)
        if let source = wholePlaylist, isYouTubePlaylist(source), missing.count == songs.count, songs.count > 1 {
            try await SyncBridge.mutations.addPlaylistToPlaylist(
                playlistId: playlistId, sourcePlaylistId: source, songIds: songs.map(\.videoId)
            )
            return
        }
        for song in missing {
            try await SyncBridge.mutations.addToPlaylist(playlistId: playlistId, songId: song.videoId)
        }
    }

    /// Playlists YouTube Music can add in one edit; not local ones or the automatic Liked, Downloads and Uploaded
    private static func isYouTubePlaylist(_ id: String) -> Bool {
        let bare = id.hasPrefix("VL") ? String(id.dropFirst(2)) : id
        return bare.hasPrefix("PL") || bare.hasPrefix("OLAK5uy_")
    }

    /// Inserts missing song rows, keeping existing ones
    private static func ensureSongRows(_ songs: [SongItem]) async throws {
        guard !songs.isEmpty else { return }
        let now = Date()
        try await DatabaseService.shared.write { db in
            for song in songs {
                let entity = SongEntity(
                    id: song.videoId,
                    title: song.title,
                    artistName: song.artists.first?.name ?? song.artistNamesDisplay,
                    albumName: song.album,
                    duration: song.duration,
                    thumbnailUrl: song.thumbnailUrl ?? ArtworkURLs.fallback(for: song.videoId),
                    liked: false,
                    totalPlayTime: 0,
                    inLibrary: nil,
                    libraryAddToken: "",
                    libraryRemoveToken: "",
                    isEpisode: false,
                    isUploaded: false,
                    isVideo: song.isMusicVideo,
                    createDate: now,
                    modifyDate: now
                )
                try entity.insert(db, onConflict: .ignore)
            }
        }
    }

    /// Removes each song; remote playlists need the entry's `setVideoId`, fetching the playlist once if the stored row lacks it
    /// The song's own `setVideoId` is used only when `songsAreFromPlaylist`, where it also picks the right duplicate
    static func remove(_ songs: [SongItem], from playlistId: String, songsAreFromPlaylist: Bool = false) async throws {
        let entity = try await DatabaseService.shared.fetchOne(PlaylistEntity.self, key: playlistId)
        let isLocal = entity.map { $0.browseId == nil } ?? false
        var remoteSetIds: [String: String]?
        for song in songs {
            if isLocal {
                try await SyncBridge.mutations.removeFromPlaylist(playlistId: playlistId, songId: song.videoId, setVideoId: "")
                continue
            }
            var setVideoId = songsAreFromPlaylist ? song.setVideoId : nil
            if setVideoId?.isEmpty ?? true {
                setVideoId = try await storedSetVideoId(playlistId: playlistId, songId: song.videoId)
            }
            if setVideoId?.isEmpty ?? true {
                if remoteSetIds == nil {
                    remoteSetIds = try await fetchRemoteSetVideoIds(playlistId: playlistId)
                }
                setVideoId = remoteSetIds?[song.videoId]
            }
            guard let setVideoId, !setVideoId.isEmpty else { throw MembershipError.entryNotFound }
            try await SyncBridge.mutations.removeFromPlaylist(
                playlistId: playlistId,
                songId: song.videoId,
                setVideoId: setVideoId
            )
        }
    }

    private static func storedSongIds(in playlistId: String) async throws -> Set<String> {
        try await DatabaseService.shared.read { db in
            Set(try String.fetchAll(
                db,
                sql: "SELECT song_id FROM playlist_song_map WHERE playlist_id = ?",
                arguments: [playlistId]
            ))
        }
    }

    private static func storedSetVideoId(playlistId: String, songId: String) async throws -> String? {
        try await DatabaseService.shared.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT set_video_id FROM playlist_song_map WHERE playlist_id = ? AND song_id = ? LIMIT 1",
                arguments: [playlistId, songId]
            )
        }
    }

    private static func fetchRemoteSetVideoIds(playlistId: String) async throws -> [String: String] {
        let (_, rows) = try await SyncBridge.playlistDetail.fetchPlaylistRows(playlistId: playlistId)
        var result: [String: String] = [:]
        for row in rows {
            guard let renderer = row["musicResponsiveListItemRenderer"] as? [String: Any],
                  let song = SongItem.from(renderer),
                  let setVideoId = song.setVideoId,
                  result[song.videoId] == nil else { continue }
            result[song.videoId] = setVideoId
        }
        return result
    }
}

// MARK: - Add to Playlist Picker

/// Pick or create playlists for songs; a checkmark marks one holding every song, and tapping it removes them
struct AddSongToPlaylistSheet: View {
    let songs: [SongItem]
    /// Set when `songs` are a whole playlist, so it can be added in one edit
    var sourcePlaylistId: String?
    @Environment(\.dismiss) private var dismiss

    @State private var playlists: [PlaylistEntity] = []
    @State private var isLoading = true
    @State private var containing: Set<String> = []
    @State private var working: Set<String> = []
    @State private var showNewPlaylistAlert = false
    @State private var newPlaylistTitle = ""
    @State private var isCreating = false
    @State private var errorMessage: String?

    init(song: SongItem) {
        self.songs = [song]
    }

    init(songs: [SongItem], sourcePlaylistId: String? = nil) {
        self.songs = songs
        self.sourcePlaylistId = sourcePlaylistId
    }

    private var promptMessage: Text {
        if songs.count == 1, let song = songs.first {
            return Text("Adds “\(song.title)” once created.")
        }
        return Text("Adds \(songs.count) songs once created.")
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if playlists.isEmpty {
                    ContentUnavailableView(
                        "No Playlists",
                        systemImage: "music.note.list",
                        description: Text("Create one below to start collecting songs.")
                    )
                } else {
                    playlistList
                }
            }
            .navigationTitle("Add to Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    SheetCloseButton { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        newPlaylistTitle = ""
                        showNewPlaylistAlert = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("New playlist")
                }
            }
            .textPrompt(
                "New Playlist",
                isPresented: $showNewPlaylistAlert,
                placeholder: "Playlist name",
                text: $newPlaylistTitle,
                okTitle: "Create",
                message: promptMessage
            ) {
                Task { await createAndAdd() }
            }
            .alert(
                "Couldn't Update Playlist",
                isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
            .task { await loadPlaylists() }
        }
        .appSheetChrome()
    }

    private var playlistList: some View {
        List(playlists, id: \.id) { playlist in
            Button {
                toggle(playlist)
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(playlist.name)
                            .foregroundStyle(.primary)
                        if let count = playlist.remoteSongCount {
                            Text("\(count) songs")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if working.contains(playlist.id) {
                        ProgressView()
                    } else if containing.contains(playlist.id) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .accessibilityLabel("In playlist")
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(working.contains(playlist.id))
            .accessibilityHint(containing.contains(playlist.id) ? Text("Removes from this playlist") : Text("Adds to this playlist"))
            .listRowBackground(SettingsStore.shared.palette?.groupedRow)
        }
        .themedBackground(grouped: true)
    }

    private func loadPlaylists() async {
        do {
            playlists = try await DatabaseService.shared.fetchPlaylists(limit: 500)
        } catch {
            Log.libraryOrganizer.error("Loading playlists failed: \(error)")
        }
        containing = await PlaylistMembership.playlistsContainingAll(songs.map(\.videoId))
        isLoading = false
    }

    private func toggle(_ playlist: PlaylistEntity) {
        guard !working.contains(playlist.id) else { return }
        let isMember = containing.contains(playlist.id)
        working.insert(playlist.id)
        Task {
            defer { working.remove(playlist.id) }
            do {
                if isMember {
                    try await PlaylistMembership.remove(songs, from: playlist.id)
                    containing.remove(playlist.id)
                } else {
                    try await PlaylistMembership.add(songs, to: playlist.id, wholePlaylist: sourcePlaylistId)
                    containing.insert(playlist.id)
                }
            } catch {
                Log.libraryOrganizer.error("Playlist membership change failed: \(error)")
                errorMessage = error.localizedDescription
                containing = await PlaylistMembership.playlistsContainingAll(songs.map(\.videoId))
            }
        }
    }

    private func createAndAdd() async {
        let title = newPlaylistTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !isCreating else { return }
        isCreating = true
        defer { isCreating = false }
        do {
            let playlistId = try await SyncBridge.mutations.createPlaylist(title: title)
            try await PlaylistMembership.add(songs, to: playlistId, wholePlaylist: sourcePlaylistId)
            await loadPlaylists()
        } catch {
            // Leave the sheet open so the user can retry
            Log.libraryOrganizer.error("Create playlist and add failed: \(error)")
            errorMessage = error.localizedDescription
        }
    }
}
