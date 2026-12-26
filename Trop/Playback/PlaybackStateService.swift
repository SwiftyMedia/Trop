//
// PlaybackStateService.swift
// Trop
//
// Created by 686udjie on 30/06/2026.
//

import Combine
import Foundation
import GRDB

actor PlaybackStateService {
    nonisolated static let shared = PlaybackStateService()
    private let db = DatabaseService.shared

    private let historyDurationThreshold: TimeInterval = 10
    private var currentVideoId: String?
    /// Nil while paused, which doesn't count as listening
    private var playingSince: Date?
    private var playedBeforePause: TimeInterval = 0
    private var elapsed: TimeInterval { playedBeforePause + (playingSince.map { Date().timeIntervalSince($0) } ?? 0) }
    private var isTracking = false
    /// Song whose current play is in the history already
    private var recordedVideoId: String?
    private var hasRecordedPlayback: Bool { recordedVideoId != nil && recordedVideoId == currentVideoId }
    private var periodicCheckTask: Task<Void, Never>?
    private var bankedPlayTimeMs: Int64 = 0

    private init() {
        Task { await followPlayer() }
    }

    private func followPlayer() async {
        for await state in await PlayerController.shared.playState.values {
            playedBeforePause = elapsed
            playingSince = state == .playing ? Date() : nil
        }
    }

    /// `continuesPlay` is for a song whose stream broke off, which doesn't count as a second play
    func startTracking(videoId: String, continuesPlay: Bool = false) {
        if !continuesPlay { recordedVideoId = nil }
        currentVideoId = videoId
        playedBeforePause = 0
        if playingSince != nil { playingSince = Date() }
        isTracking = true
        bankedPlayTimeMs = 0
        Log.playbackState.debug("Started tracking videoId=\(videoId)")

        periodicCheckTask?.cancel()
        periodicCheckTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self, await self.isTracking else { return }
                let elapsed = await self.elapsed
                let current = await self.currentVideoId ?? ""
                // Bank every 5s chunk so skipped tracks still count toward Top 100.
                await self.bankPlayTime(videoId: current, elapsedMs: Int64(elapsed * 1000), minimumMs: 5_000)
                if elapsed >= self.historyDurationThreshold, !(await self.hasRecordedPlayback) {
                    await self.firePlayback(videoId: current, playTimeMs: Int64(elapsed * 1000))
                }
            }
        }
    }

    func stopTracking() async {
        periodicCheckTask?.cancel()
        periodicCheckTask = nil

        guard isTracking, let videoId = currentVideoId else {
            Log.playbackState.debug("stopTracking called but no active tracking")
            reset()
            return
        }
        let elapsed = self.elapsed
        Log.playbackState.debug("Stopped tracking videoId=\(videoId) totalElapsed=\(String(format: "%.1f", elapsed))s")
        defer { reset() }

        // Bank the remainder first (down to 1s) so short plays count.
        await bankPlayTime(videoId: videoId, elapsedMs: Int64(elapsed * 1000), minimumMs: 1_000)
        if elapsed >= historyDurationThreshold, !hasRecordedPlayback {
            await firePlayback(videoId: videoId, playTimeMs: Int64(elapsed * 1000))
        } else if elapsed < historyDurationThreshold {
            Log.playbackState.debug(
                "Elapsed \(String(format: "%.1f", elapsed))s below threshold \(self.historyDurationThreshold)s — skipping history recording"
            )
        }
    }

    private func firePlayback(videoId: String, playTimeMs: Int64) async {
        recordedVideoId = videoId
        await recordPlayback(videoId: videoId, playTimeMs: playTimeMs)
    }

    @discardableResult
    private func bankPlayTime(videoId: String, elapsedMs: Int64, minimumMs: Int64) async -> Int64 {
        guard SettingsStore.shared.trackPlayHistory else { return 0 }
        let delta = elapsedMs - bankedPlayTimeMs
        guard delta >= minimumMs, delta > 0, !videoId.isEmpty else { return 0 }
        do {
            await ensureSongEntity(videoId: videoId)
            try await db.incrementTotalPlayTime(songId: videoId, playTimeMs: delta)
            bankedPlayTimeMs = elapsedMs
            return delta
        } catch {
            Log.playbackState.error("Failed to bank play time: \(error)")
            return 0
        }
    }

    /// Inserts the song row when missing (title/artwork from the queue),
    /// so banking and history never hit a missing row. No-op when present.
    private func ensureSongEntity(videoId: String) async {
        let queueSong: SongItem? = await MainActor.run {
            NowPlaying.shared.queueSongs.first(where: { $0.videoId == videoId })
        }
        do {
            try await db.write { db in
                guard try SongEntity.fetchOne(db, key: videoId) == nil else { return }
                let entity = SongEntity(
                    id: videoId,
                    title: queueSong?.title ?? videoId,
                    artistName: queueSong.flatMap { $0.artists.first?.name ?? $0.artistNamesDisplay },
                    albumName: queueSong?.album,
                    duration: queueSong?.duration ?? 0,
                    thumbnailUrl: queueSong?.thumbnailUrl ?? ArtworkURLs.fallback(for: videoId),
                    liked: false,
                    totalPlayTime: 0,
                    inLibrary: nil,
                    libraryAddToken: "",
                    libraryRemoveToken: "",
                    isEpisode: queueSong?.musicVideoType == NowPlaying.podcastEpisodeType,
                    isUploaded: false,
                    isVideo: false,
                    createDate: Date(),
                    modifyDate: Date()
                )
                try entity.insert(db, onConflict: .ignore)
                Log.playbackState.debug("Ensured SongEntity for \(videoId)")
            }
        } catch {
            Log.playbackState.error("Failed to ensure song entity: \(error)")
        }
    }

    private func recordPlayback(videoId: String, playTimeMs: Int64) async {
        guard SettingsStore.shared.trackPlayHistory else {
            Log.playbackState.debug("Play history tracking disabled — skipping recording")
            return
        }
        Log.playbackState.debug("Recording playback videoId=\(videoId) playTimeMs=\(playTimeMs)")
        await ensureSongEntity(videoId: videoId)
        do {
            try await db.write { db in
                var event = Event(id: nil, songId: videoId, timestamp: Date(), playTime: playTimeMs)
                event = try event.inserted(db, onConflict: .ignore)
                Log.playbackState.debug("Local event recorded id=\(event.id ?? 0)")
            }

            let now = Date()
            let calendar = Calendar.current
            try await db.incrementPlayCount(songId: videoId, year: calendar.component(.year, from: now), month: calendar.component(.month, from: now))
            Log.playbackState.debug("Play count incremented")

            let banked = await bankPlayTime(videoId: videoId, elapsedMs: playTimeMs, minimumMs: 0)
            if banked > 0 {
                Log.playbackState.debug("Total play time incremented (+\(banked)ms)")
            }

            // History beacons only count when minted by the WEB_REMIX player —
            // VISIONOS/IOS stats URLs are accepted (204) but never recorded.
            // recordWatchAndTime fires both stats signals from one /player
            // fetch: api/stats/playback writes the FEmusic_history row and
            // api/stats/watchtime carries the real play time (verified live —
            // the watchtime beacon alone never lands in history).
            let watchedSeconds = max(1, Int(playTimeMs / 1000))
            Task {
                do {
                    try await InnerTubeClient.tropShared.recordWatchAndTime(
                        videoId: videoId,
                        watchedSeconds: watchedSeconds,
                        client: .webRemix
                    )
                    Log.registerPlayback.notice("YTM watch recorded for \(videoId) (\(watchedSeconds)s)")
                } catch {
                    Log.registerPlayback.error("YTM watch record failed for \(videoId): \(error)")
                }
            }
        } catch {
            Log.playbackState.error("Failed to record playback: \(error)")
        }
    }

    private func reset() {
        currentVideoId = nil
        isTracking = false
        bankedPlayTimeMs = 0
    }
}
