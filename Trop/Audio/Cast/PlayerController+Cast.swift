//
//  PlayerController+Cast.swift
//  Trop
//
//  Created by 686udjie on 11/12/2026.
//

import Combine
import Foundation
import Libmpv

/// Playback while a Cast device plays in place of mpv
extension PlayerController {
    /// Sends a song to the Cast device instead of mpv; title and artist come from NowPlaying, set by `play`
    func playOnCast(url: URL, videoId: String?, duration: TimeInterval?, startAt: TimeInterval) async {
        let np = NowPlaying.shared
        guard let videoId else {
            Log.cast.error("Can't cast a song without a videoId")
            return
        }
        var streamURL = url
        if !url.isCastable {
            // Downloads and SABR streams live on the phone, so the device gets a network stream
            guard let result = try? await PlaybackManager.shared.resolve(videoId: videoId),
                  let network = URL(string: result.streamUrl), network.isCastable else {
                Log.cast.error("No stream the cast device can reach for videoId=\(videoId)")
                np.isPlaying = false
                return
            }
            streamURL = network
        }
        guard CastController.shared.isCasting, np.videoId == videoId else { return }
        let song = np.queueSongs.indices.contains(np.queueIndex) ? np.queueSongs[np.queueIndex] : nil
        let thumbnailUrl = song?.videoId == videoId ? song?.thumbnailUrl : nil
        let item = CastItem(
            videoId: videoId,
            url: streamURL,
            title: np.title,
            artist: np.artist,
            artworkURL: URL(string: thumbnailUrl ?? NowPlaying.artworkURL(for: videoId)),
            duration: duration
        )
        CastController.shared.load(item, startAt: startAt, autoplay: true)
        desiredPlaying = true
        playState.send(.playing)
        np.isPlaying = true
        np.currentTime = startAt
        np.duration = max(0, duration ?? 0)
        setNowPlayingMetadata()
        await PlaybackStateService.shared.stopTracking()
        await PlaybackStateService.shared.startTracking(videoId: videoId)
    }

    /// Loads NowPlaying's song on the Cast device
    func castCurrentSong(startAt: TimeInterval, autoplay: Bool) {
        let np = NowPlaying.shared
        guard np.queueSongs.indices.contains(np.queueIndex) else { return }
        let song = np.queueSongs[np.queueIndex]
        guard song.videoId == np.videoId else { return }
        Task {
            guard let item = await CastItem.resolve(song) else { return }
            guard CastController.shared.isCasting, np.videoId == song.videoId else { return }
            CastController.shared.load(item, startAt: startAt, autoplay: autoplay)
        }
    }

    /// Moves what's playing to the Cast device that just connected
    func handOffToCast() {
        let np = NowPlaying.shared
        let wasPlaying = np.isPlaying
        let position = np.currentTime
        CrossfadeController.shared.cancelFade(reason: "cast")
        withMpv { mpv in
            var flag: Int32 = 1
            mpv_set_property(mpv, "pause", MPV_FORMAT_FLAG, &flag)
        }
        if np.isVideoMode { np.leaveVideoMode() }
        guard np.videoId != nil else { return }
        castCurrentSong(startAt: position, autoplay: wasPlaying)
    }

    /// The device played or paused, by itself or from another sender
    func castStateChanged(isPlaying: Bool) {
        let state: State = isPlaying ? .playing : .paused
        guard playState.value != state || NowPlaying.shared.isPlaying != isPlaying else { return }
        desiredPlaying = isPlaying
        playState.send(state)
        NowPlaying.shared.isPlaying = isPlaying
        updateNowPlayingProgress()
    }

    /// Picks the song back up on the phone, paused where the device left off
    func takeBackFromCast(at position: TimeInterval) {
        let np = NowPlaying.shared
        desiredPlaying = false
        playState.send(.paused)
        np.isPlaying = false
        guard let current = np.videoId else { return }
        if currentVideoId == current, pendingVideoId == nil {
            // mpv still holds this song, paused since the hand-off
            seek(to: position, isUserAction: false)
            updateNowPlayingProgress()
        } else {
            castHandBackAt = position
            np.playCurrentSong(logContext: "castEnded")
        }
    }
}
