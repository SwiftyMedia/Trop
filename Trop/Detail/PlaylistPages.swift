//
//  PlaylistPages.swift
//  Trop
//
//  Created by 686udjie on 28/12/2026.
//

import SwiftyTube

/// A YouTube Music playlist read page by page, shared by its screen and the play queue
@MainActor
final class PlaylistPages {
    private(set) var info: PlaylistDetailInfo
    private var page: YouTubeMusicPlaylistPage
    private var pageCount = 1
    private var loading: Task<Void, Error>?

    /// YouTube stops a playlist at 5,000 songs, half of this
    private static let maxPages = 100

    var songs: [SongItem] { info.songs }
    var hasMore: Bool { page.continuation != nil && (isMix || pageCount < Self.maxPages) }
    /// A mix can hold thousands of songs, so its pages load as they're needed
    var isMix: Bool { page.isEndless }

    init(playlistId: String) async throws {
        page = try await SyncBridge.playlistDetail.firstPlaylistPage(playlistId: playlistId)
        info = PlaylistDetailInfo(page, playlistId: playlistId)
    }

    /// Adds the next page; anyone asking meanwhile waits for the same one
    func loadMore() async throws {
        if let loading { return try await loading.value }
        guard hasMore else { return }
        let task = Task {
            defer { loading = nil }
            let next = try await SyncBridge.playlistDetail.nextPlaylistPage(after: page)
            info.songs += next.songs[page.songs.count...].map { SongItem($0) }
            info.songCount = next.songCount
            info.duration = next.duration
            page = next
            pageCount += 1
        }
        loading = task
        try await task.value
    }

    func loadAll() async throws {
        while hasMore {
            try Task.checkCancellation()
            try await loadMore()
        }
    }
}
