//
//  LikeStore.swift
//  Trop
//
//  Created by 686udjie on 28/08/2026.
//

import Combine
import Foundation
import GRDB

@MainActor
class LikeStore: ObservableObject {
    static let shared = LikeStore()

    @Published private(set) var liked: [String: Bool] = [:]

    private init() {
        Task { await refresh() }
    }

    func isLiked(videoId: String) -> Bool {
        liked[videoId] ?? false
    }

    func refresh() async {
        let songs = (try? await DatabaseService.shared.fetchAllLikedSongs()) ?? []
        var dict: [String: Bool] = [:]
        for song in songs where song.liked {
            dict[song.id] = true
        }
        liked = dict
    }

    /// Dislikes the song on YouTube to steer its recommendations, unliking it first as the two can't coexist
    func dislike(song: SongItem) async throws {
        let videoId = song.videoId
        if isLiked(videoId: videoId) {
            try await SyncBridge.mutations.unlikeSong(videoId: videoId)
            var updated = liked
            updated[videoId] = false
            liked = updated
        }
        _ = try await InnerTubeClient.tropShared.dislike(videoId: videoId)
    }

    func toggle(song: SongItem) async {
        let videoId = song.videoId
        let target = !isLiked(videoId: videoId)

        var updated = liked
        updated[videoId] = target
        liked = updated

        do {
            if target {
                try await SyncBridge.mutations.likeSong(videoId: videoId)
                if SettingsStore.shared.autoDownloadOnLike {
                    await DownloadManager.shared.download(song: song)
                }
            } else {
                try await SyncBridge.mutations.unlikeSong(videoId: videoId)
            }
        } catch {
            var reverted = liked
            reverted[videoId] = !target
            liked = reverted
            Log.sync.error("toggleLike failed for videoId=\(videoId) target=\(target) error: \(error) (\(error.localizedDescription))")
        }
    }
}
