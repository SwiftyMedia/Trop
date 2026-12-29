//
//  PlaybackQueue.swift
//  Trop
//
// Created by 686udjie on 12/09/2026.
//

import Foundation

/// Shared queue setup + resolve-and-play flows used by every tap-to-play site.
/// Each entry sets the queue on `NowPlaying` and resolves the stream via
/// `PlaybackManager`, logging failures instead of going silent.
@MainActor
enum PlaybackQueue {
    /// Plays `songs[startIndex]` (clamped). Used by detail play-all / play-song.
    /// `source` adds the songs of a playlist that haven't loaded yet.
    static func play(_ songs: [SongItem], startIndex: Int = 0, source: QueueSource? = nil, log: AppLogger, context: String) {
        guard !songs.isEmpty else { return }
        SleepTimerController.shared.noteUserInteraction()
        let index = min(max(startIndex, 0), songs.count - 1)
        let first = songs[index]
        NowPlaying.shared.setQueue(songs, startIndex: index, source: source)
        loggedTask(log, "\(context) failed") {
            try await PlaybackManager.shared.resolveAndPlay(videoId: first.videoId)
        }
    }

    /// Shuffled variant of `play(_:startIndex:)`.
    static func playShuffled(_ songs: [SongItem], source: QueueSource? = nil, log: AppLogger, context: String) {
        guard !songs.isEmpty else { return }
        play(songs.shuffled(), source: source, log: log, context: context)
    }

    /// Plays `song`, reusing `songs` as the queue when it contains it.
    static func play(_ song: SongItem, in songs: [SongItem], source: QueueSource? = nil, log: AppLogger, context: String) {
        if let index = songs.firstIndex(where: { $0.videoId == song.videoId }) {
            play(songs, startIndex: index, source: source, log: log, context: context)
        } else {
            play([song], log: log, context: context)
        }
    }

    /// Starts a radio queue for `song`: plays it first unless already current,
    /// then replaces the queue with the fetched radio. Used by the song and
    /// player "Start Radio" menu actions.
    static func startRadio(for song: SongItem, options: RadioOptions = .default) {
        let isCurrentSong = NowPlaying.shared.videoId == song.videoId
        if !isCurrentSong {
            SleepTimerController.shared.noteUserInteraction()
            NowPlaying.shared.setQueue([song], startIndex: 0)
            Task { try? await PlaybackManager.shared.resolveAndPlay(videoId: song.videoId) }
        }
        Task {
            guard let radio = try? await PersonalizationService.shared.fetchRadio(videoId: song.videoId, options: options),
                  radio.songs.count > 1 else { return }
            guard NowPlaying.shared.videoId == song.videoId else { return }
            adoptRadio(radio)
        }
    }

    /// Plays a single song, then continues with its radio queue when available.
    /// Used by Home/Search/Explore tap-to-play.
    static func playSingleWithRadio(_ song: SongItem, log: AppLogger) {
        SleepTimerController.shared.noteUserInteraction()
        NowPlaying.shared.setQueue([song], startIndex: 0)
        Task { @MainActor in
            do {
                try await PlaybackManager.shared.resolveAndPlay(videoId: song.videoId)
            } catch {
                log.error("Playback failed: \(error)")
                return
            }
            guard let radio = try? await PersonalizationService.shared.fetchRadio(videoId: song.videoId),
                  radio.songs.count > 1,
                  NowPlaying.shared.videoId == song.videoId else { return }
            adoptRadio(radio)
        }
    }

    /// Plays a song from a shared link, its radio after it; the radio also supplies the song's title and artist
    static func playLinkedSong(videoId: String, log: AppLogger) {
        SleepTimerController.shared.noteUserInteraction()
        Task { @MainActor in
            do {
                let radio = try await PersonalizationService.shared.fetchRadio(videoId: videoId)
                guard let index = radio.songs.firstIndex(where: { $0.videoId == videoId }) else {
                    log.error("The linked song wasn't in its radio")
                    return
                }
                let kept = BlockList.shared.filterRadio(radio.songs, currentIndex: index)
                NowPlaying.shared.setQueue(kept.songs, startIndex: kept.currentIndex)
                try await PlaybackManager.shared.resolveAndPlay(videoId: videoId)
            } catch {
                log.error("Playing the link failed: \(error)")
            }
        }
    }

    /// Swaps the radio in as the queue, minus blocked songs, keeping the playing song current
    private static func adoptRadio(_ radio: (songs: [SongItem], currentIndex: Int)) {
        let kept = BlockList.shared.filterRadio(radio.songs, currentIndex: radio.currentIndex)
        NowPlaying.shared.queueSource = nil
        NowPlaying.shared.queueSongs = preservingArtists(kept.songs, over: NowPlaying.shared.queueSongs)
        NowPlaying.shared.queueIndex = kept.currentIndex
    }

    private static func preservingArtists(_ songs: [SongItem], over current: [SongItem]) -> [SongItem] {
        guard !current.isEmpty else { return songs }
        // The queue can hold a song twice, which would trap `uniqueKeysWithValues`
        let existingById = Dictionary(current.map { ($0.videoId, $0) }, uniquingKeysWith: { first, _ in first })
        return songs.map { song in
            guard let old = existingById[song.videoId], old.artists.count > song.artists.count else { return song }
            var merged = song
            merged.artists = old.artists
            return merged
        }
    }
}
