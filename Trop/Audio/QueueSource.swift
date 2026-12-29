//
//  QueueSource.swift
//  Trop
//
//  Created by 686udjie on 28/12/2026.
//

/// The playlist a queue was started from, while it still has songs the queue doesn't
@MainActor
final class QueueSource {
    let isShuffled: Bool
    private let pages: PlaylistPages
    private var takenCount: Int
    private var isLoading = false

    /// A mix loads more once this few songs are left to play
    private static let lowWater = 10

    var isUsedUp: Bool { !pages.hasMore && takenCount >= pages.songs.count }

    /// - Parameter takenCount: How many of the playlist's songs are in the queue already
    init(pages: PlaylistPages, takenCount: Int, isShuffled: Bool) {
        self.pages = pages
        self.takenCount = takenCount
        self.isShuffled = isShuffled
    }

    /// The rest of a playlist, or a mix's next page once the queue runs low
    func nextSongs(songsLeft: Int) async -> [SongItem] {
        guard !isLoading, !isUsedUp, !pages.isMix || songsLeft < Self.lowWater else { return [] }
        isLoading = true
        defer { isLoading = false }
        do {
            if !pages.isMix {
                try await pages.loadAll()
            } else if takenCount >= pages.songs.count {
                try await pages.loadMore()
            }
        } catch {
            Log.nowPlaying.error("Loading more songs for the queue failed: \(error)")
        }
        let songs = Array(pages.songs[takenCount...])
        takenCount = pages.songs.count
        return songs
    }
}
