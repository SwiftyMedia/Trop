//
//  BlockList.swift
//  Trop
//
//  Created by 686udjie on 08/12/2026.
//

import Foundation
import GRDB

/// Songs and artists never to play (this device only): kept out of radio, autoplay, Quick Picks and Home and
/// skipped when the queue advances on its own, though tapping a blocked song still plays it
@MainActor
@Observable
final class BlockList {
    static let shared = BlockList()

    private(set) var songs: [BlockedSongEntity] = []
    private(set) var artists: [BlockedArtistEntity] = []

    @ObservationIgnored private var songIds: Set<String> = []
    @ObservationIgnored private var artistKeys: Set<String> = []
    @ObservationIgnored private var artistIds: Set<String> = []

    private init() {}

    var isEmpty: Bool { songs.isEmpty && artists.isEmpty }

    func load() async {
        do {
            let loaded = try await DatabaseService.shared.read { db in
                (
                    try BlockedSongEntity.order(Column("blocked_at").desc).fetchAll(db),
                    try BlockedArtistEntity.order(Column("name").asc).fetchAll(db)
                )
            }
            apply(songs: loaded.0, artists: loaded.1)
        } catch {
            Log.blockList.error("Loading the block list failed: \(error)")
        }
    }

    // MARK: - Queries

    func isBlocked(_ song: SongItem) -> Bool {
        if songIds.contains(song.videoId) { return true }
        return song.artists.contains { isBlocked(artist: $0) }
    }

    func isBlocked(artist: YTArtist) -> Bool {
        guard !artistKeys.isEmpty else { return false }
        if let id = artist.id, artistIds.contains(id) { return true }
        // Some rows carry every artist in one name ("A, B & C")
        return Self.keys(forArtistName: artist.name).contains { artistKeys.contains($0) }
    }

    func filter(_ songs: [SongItem]) -> [SongItem] {
        guard !isEmpty else { return songs }
        return songs.filter { !isBlocked($0) }
    }

    /// Drops blocked songs from a radio queue but keeps the playing song at `currentIndex`, re-pointing the index
    func filterRadio(_ songs: [SongItem], currentIndex: Int) -> (songs: [SongItem], currentIndex: Int) {
        guard !isEmpty else { return (songs, currentIndex) }
        var kept: [SongItem] = []
        var newIndex = 0
        for (index, song) in songs.enumerated() {
            if index == currentIndex {
                newIndex = kept.count
                kept.append(song)
            } else if !isBlocked(song) {
                kept.append(song)
            }
        }
        return (kept, min(newIndex, max(kept.count - 1, 0)))
    }

    // MARK: - Editing

    func block(song: SongItem) async {
        let entity = BlockedSongEntity(
            videoId: song.videoId,
            title: song.title,
            artist: artistDisplayString(from: song.artists),
            blockedAt: Date()
        )
        do {
            try await DatabaseService.shared.insertOrReplace(entity)
        } catch {
            Log.blockList.error("Blocking song \(song.videoId) failed: \(error)")
            return
        }
        await reloadAndAnnounce()
    }

    func unblock(videoId: String) async {
        do {
            try await DatabaseService.shared.write { db in
                _ = try BlockedSongEntity.deleteOne(db, key: videoId)
            }
        } catch {
            Log.blockList.error("Unblocking song \(videoId) failed: \(error)")
            return
        }
        await reloadAndAnnounce()
    }

    func block(artist: YTArtist) async {
        let name = BlockedArtistEntity.displayName(for: artist.name)
        let key = BlockedArtistEntity.key(for: name)
        guard !key.isEmpty else { return }
        let entity = BlockedArtistEntity(nameKey: key, name: name, artistId: artist.id, blockedAt: Date())
        do {
            try await DatabaseService.shared.insertOrReplace(entity)
        } catch {
            Log.blockList.error("Blocking artist failed: \(error)")
            return
        }
        await reloadAndAnnounce()
    }

    func unblock(artistKey: String) async {
        do {
            try await DatabaseService.shared.write { db in
                _ = try BlockedArtistEntity.deleteOne(db, key: artistKey)
            }
        } catch {
            Log.blockList.error("Unblocking artist failed: \(error)")
            return
        }
        await reloadAndAnnounce()
    }

    // MARK: - Private

    private func reloadAndAnnounce() async {
        await load()
        NotificationCenter.default.post(name: .blockListDidChange, object: nil)
    }

    private func apply(songs: [BlockedSongEntity], artists: [BlockedArtistEntity]) {
        self.songs = songs
        self.artists = artists
        songIds = Set(songs.map(\.videoId))
        artistKeys = Set(artists.map(\.nameKey))
        artistIds = Set(artists.compactMap(\.artistId))
    }

    /// The whole name plus its comma-separated parts
    private static func keys(forArtistName name: String) -> [String] {
        let whole = BlockedArtistEntity.key(for: name)
        let parts = name
            .components(separatedBy: ",")
            .map { BlockedArtistEntity.key(for: $0) }
            .filter { !$0.isEmpty }
        return [whole] + parts
    }
}
