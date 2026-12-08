//
//  SongFeedbackCard.swift
//  Trop
//
//  Created by 686udjie on 08/12/2026.
//

import SwiftUI

/// Dislike, "never play this song" and block-artist rows shared by the song and player menus
struct SongFeedbackCard: View {
    let song: SongItem
    /// Closes the menu after an action
    let onDone: () -> Void

    @State private var showArtistPicker = false
    @State private var isDisliking = false

    private let blockList = BlockList.shared

    private var namedArtists: [YTArtist] {
        song.artists.filter { !$0.name.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    private var isSongBlocked: Bool {
        blockList.songs.contains { $0.videoId == song.videoId }
    }

    /// Exact stored block for this artist; `BlockList.isBlocked(artist:)` also matches joined-name parts with no entry to unblock
    private func storedBlock(for artist: YTArtist) -> BlockedArtistEntity? {
        let key = BlockedArtistEntity.key(for: artist.name)
        return blockList.artists.first { $0.nameKey == key || (artist.id != nil && $0.artistId == artist.id) }
    }

    private func isArtistBlocked(_ artist: YTArtist) -> Bool {
        storedBlock(for: artist) != nil
    }

    var body: some View {
        MenuCard {
            MenuRow(
                icon: "hand.thumbsdown",
                title: "Dislike",
                subtitle: "Tells YouTube Music to recommend less like this"
            ) { dislike() }
            .disabled(isDisliking)
            MenuDivider()
            if isSongBlocked {
                MenuRow(icon: "checkmark.circle", title: "Allow This Song Again") {
                    Task { await blockList.unblock(videoId: song.videoId) }
                    onDone()
                }
            } else {
                MenuRow(
                    icon: "nosign",
                    title: "Never Play This Song",
                    subtitle: "Kept out of radio, autoplay and Home",
                    destructive: true
                ) { blockSong() }
            }
            if !namedArtists.isEmpty {
                MenuDivider()
                artistRow
            }
        }
        .confirmationDialog("Block Artist", isPresented: $showArtistPicker, titleVisibility: .visible) {
            ForEach(namedArtists, id: \.self) { artist in
                if isArtistBlocked(artist) {
                    Button(String(format: NSLocalizedString("Unblock %@", comment: "Unblock artist button"), artist.name)) {
                        unblock(artist)
                    }
                } else {
                    Button(artist.name, role: .destructive) { block(artist) }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    @ViewBuilder
    private var artistRow: some View {
        if namedArtists.count == 1, let artist = namedArtists.first {
            if isArtistBlocked(artist) {
                MenuRow(icon: "person.crop.circle.badge.checkmark", title: "Unblock Artist", subtitle: artist.name) {
                    unblock(artist)
                }
            } else {
                MenuRow(
                    icon: "person.crop.circle.badge.xmark",
                    title: "Block Artist",
                    subtitle: artist.name,
                    destructive: true
                ) { block(artist) }
            }
        } else {
            MenuRow(
                icon: "person.crop.circle.badge.xmark",
                title: "Block Artist",
                subtitle: song.artistNamesDisplay,
                destructive: true
            ) { showArtistPicker = true }
        }
    }

    // MARK: - Actions

    private func dislike() {
        isDisliking = true
        Task {
            defer { isDisliking = false }
            do {
                try await LikeStore.shared.dislike(song: song)
                skipIfPlaying()
                onDone()
            } catch {
                Log.blockList.error("Dislike failed for \(song.videoId): \(error)")
            }
        }
    }

    private func blockSong() {
        Task {
            await blockList.block(song: song)
            skipIfPlaying()
        }
        onDone()
    }

    private func block(_ artist: YTArtist) {
        Task {
            await blockList.block(artist: artist)
            skipIfPlaying()
        }
        onDone()
    }

    private func unblock(_ artist: YTArtist) {
        if let stored = storedBlock(for: artist) {
            Task { await blockList.unblock(artistKey: stored.nameKey) }
        }
        onDone()
    }

    private func skipIfPlaying() {
        let nowPlaying = NowPlaying.shared
        guard nowPlaying.videoId == song.videoId else { return }
        if let next = nowPlaying.nextPlayableIndex(after: nowPlaying.queueIndex) {
            nowPlaying.playQueueEntry(at: next)
        } else if nowPlaying.hasNext {
            nowPlaying.playNext()
        }
    }
}
