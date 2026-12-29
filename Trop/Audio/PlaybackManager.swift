//
//  PlaybackManager.swift
//  Trop
//
//  Created by 686udjie on 29/06/2026.
//

import Foundation
import UIKit

/// Resolves streams and hands off to PlayerController, trying the client fallback chain.
actor PlaybackManager {
    static let shared = PlaybackManager()

    private var inflightResolutions: [String: Task<PlaybackResult, Error>] = [:]
    /// `resolveAndPlay` calls in flight, kept apart so a plain resolve never counts as a play
    private var inflightPlays: [String: InflightPlay] = [:]

    private struct InflightPlay {
        let request: Int
        let task: Task<PlaybackResult, Error>
    }

    private func resolutionKey(videoId: String, forDownload: Bool) -> String {
        forDownload ? "\(videoId):download" : videoId
    }

    private init() {}

    /// Resolve a video and start playback, unless another song is picked meanwhile. Returns the result used, or throws.
    /// `request` is NowPlaying's `playRequest` this load is for, by default the current one
    /// NowPlaying retries or skips a song that fails to load
    @discardableResult
    func resolveAndPlay(videoId: String, request: Int? = nil) async throws -> PlaybackResult {
        let request = await MainActor.run {
            SponsorBlockIntegration.shared.warm(for: videoId)
            return request ?? NowPlaying.shared.playRequest
        }
        do {
            return try await load(videoId: videoId, request: request)
        } catch {
            await NowPlaying.shared.didFailToLoad(videoId: videoId, request: request, error: error)
            throw error
        }
    }

    private func load(videoId: String, request: Int) async throws -> PlaybackResult {
        if let localPath = await DownloadManager.shared.localURL(for: videoId) {
            let song = await MainActor.run { NowPlaying.shared.queueSongs.first { $0.videoId == videoId } }
            let artists = song?.artists ?? []
            await PlayerController.shared.play(
                url: localPath.absoluteString,
                title: song?.title,
                artist: song?.artists.map(\.name).joined(separator: ", "),
                videoId: videoId,
                duration: song.map { TimeInterval($0.duration) },
                artists: artists,
                thumbnailUrl: song?.thumbnailUrl,
                request: request
            )
            let hasVideo = await MainActor.run {
                let hasVideo = DownloadManager.shared.videoURL(for: videoId) != nil
                NowPlaying.shared.updateVideoAvailability(videoId: videoId, hasVideo: hasVideo)
                return hasVideo
            }
            return PlaybackResult(
                streamUrl: localPath.absoluteString,
                itag: 0,
                mimeType: "audio/mp4",
                bitrate: 0,
                audioQuality: "local",
                videoId: videoId,
                title: song?.title,
                author: song?.artists.map(\.name).joined(separator: ", "),
                duration: song?.duration,
                expiresInSeconds: Int.max,
                clientName: "local",
                musicVideoType: nil,
                hasVideoContent: hasVideo,
                muxedStreamUrl: nil,
                loudnessDb: nil
            )
        }

        if let cached = await StreamCache.shared.get(videoId: videoId) {
            let queueSong = await queueSong(for: videoId)
            await PlayerController.shared.play(
                url: cached.streamUrl,
                title: queueSong?.title ?? cached.title,
                artist: queueSong.flatMap(Self.artistLine) ?? cached.author,
                videoId: videoId,
                duration: cached.duration.flatMap { $0 > 0 ? TimeInterval($0) : nil },
                artists: queueSong?.artists ?? [],
                loudnessDb: cached.loudnessDb,
                thumbnailUrl: queueSong?.thumbnailUrl,
                isLive: cached.isLive,
                request: request
            )
            await publishVideoAvailability(result: cached, videoId: videoId, rowType: queueSong?.musicVideoType)
            return cached
        }

        let existing = inflightPlays[videoId]
        if let existing, existing.request == request {
            return try await existing.task.value
        }

        // A preload of this song may still be running (quick tap on Next), or an earlier request for it; play its result
        let pending = inflightResolutions[videoId] ?? existing?.task
        let task = Task { [self] in
            if let pending, let result = try? await pending.value {
                await playNetworkResult(result, videoId: videoId, request: request)
                return result
            }
            return try await resolveAndPlayFromNetwork(videoId: videoId, request: request)
        }
        inflightPlays[videoId] = InflightPlay(request: request, task: task)
        defer { clearInflightPlay(videoId: videoId, request: request) }
        return try await task.value
    }

    /// Runs the client fallback chain for playback. Only called once per
    /// videoId by `resolveAndPlay`, which owns the in-flight dedup entry.
    private func resolveAndPlayFromNetwork(videoId: String, request playRequest: Int) async throws -> PlaybackResult {
        var request = await streamRequest(videoId: videoId, forDownload: false)
        request.options.audioQuality = SettingsStore.shared.audioQuality
        // Skip the URL check for recently good clients; NowPlaying re-resolves a dead URL
        request.policy.trustRecentlyValidatedClients = true
        let result = try await StreamFallback.resolveFirstValid(
            request,
            using: InnerTubeClient.tropShared,
            providers: .tropLive
        )
        await playNetworkResult(result, videoId: videoId, request: playRequest)
        return result
    }

    private func playNetworkResult(_ result: PlaybackResult, videoId: String, request: Int) async {
        let queueSong = await queueSong(for: videoId)
        if let resolvedTitle = result.title,
           let queueSong,
           resolvedTitle.caseInsensitiveCompare(queueSong.title) != .orderedSame {
            Log.player.warning(
                "Resolved metadata mismatch videoId=\(videoId) "
                    + "queue=\(queueSong.title) by \(queueSong.artists.map(\.name).joined(separator: ", ")) "
                    + "resolved=\(resolvedTitle) by \(result.author ?? "")"
            )
        }
        let hasStarted = await PlayerController.shared.play(
            url: result.streamUrl,
            title: queueSong?.title ?? result.title,
            artist: queueSong.flatMap(Self.artistLine) ?? result.author,
            videoId: videoId,
            duration: result.duration.flatMap { $0 > 0 ? TimeInterval($0) : nil },
            artists: queueSong?.artists ?? [],
            loudnessDb: result.loudnessDb,
            thumbnailUrl: queueSong?.thumbnailUrl,
            isLive: result.isLive,
            request: request
        )
        // Only lookups are left; a retry after a dead URL must start over, not join this play
        clearInflightPlay(videoId: videoId, request: request)
        guard hasStarted else { return }
        await publishVideoAvailability(result: result, videoId: videoId, rowType: queueSong?.musicVideoType)
        await LyricsService.shared.refresh(videoId: videoId)
    }

    /// The normal chain, or the signed-in web client alone for the account's uploads
    private func streamRequest(videoId: String, forDownload: Bool) async -> StreamResolveRequest {
        var request = forDownload ? StreamResolveRequest.download(videoId: videoId) : .playback(videoId: videoId)
        let queued = await queueSong(for: videoId)
        let isUpload = await MainActor.run {
            UploadLibrary.isUploadedTrack(queued) || UploadLibrary.shared.isUploaded(videoId)
        }
        if isUpload { request.chain = ClientFallbackChain.uploads }
        return request
    }

    private func clearInflightPlay(videoId: String, request: Int) {
        if inflightPlays[videoId]?.request == request { inflightPlays.removeValue(forKey: videoId) }
    }

    private func clearInflight(key: String) {
        inflightResolutions.removeValue(forKey: key)
    }

    /// The queue song's artists as one line, nil when it has none; YouTube Music's credits beat the stream's channel ("Release - Topic")
    private static func artistLine(_ song: SongItem) -> String? {
        song.artists.isEmpty ? nil : song.artists.map(\.name).joined(separator: ", ")
    }

    /// Queue song for resolve-time metadata (artists, artwork, video type).
    /// One MainActor hop instead of one per field, so the snapshot is
    /// consistent even if the queue changes mid-resolve.
    private func queueSong(for videoId: String) async -> SongItem? {
        await MainActor.run {
            NowPlaying.shared.queueSongs.first { $0.videoId == videoId }
        }
    }

    /// Publishes video availability for a resolve result. The row type wins
    /// (resolve responses often omit it); unknown rows fall back to an
    /// authoritative lookup inside the shared availability check.
    private func publishVideoAvailability(result: PlaybackResult, videoId: String, rowType: String?) async {
        let type = result.musicVideoType ?? rowType
        let hasVideo = await VideoAvailability.shared.hasVideo(
            videoId: videoId, rowType: rowType, result: result, using: InnerTubeClient.tropShared
        )
        await MainActor.run {
            NowPlaying.shared.updateVideoAvailability(videoId: videoId, musicVideoType: type, hasVideo: hasVideo)
        }
    }

    /// Resolves a playable video stream URL for video mode. Prefers a muxed
    /// (audio+video) stream; when the video offers none, falls back to an EDL
    /// that combines a DASH video-only stream with a separate audio stream.
    func resolveVideoStream(videoId: String) async throws -> String {
        var request = StreamResolveRequest(videoId: videoId)
        request.options.audioQuality = SettingsStore.shared.audioQuality
        switch try await StreamFallback.resolveVideo(
            request,
            using: InnerTubeClient.tropShared,
            providers: .tropLive
        ) {
        case .muxed(let url):
            return url
        case .split(let videoURL, let audioURL, let duration):
            return StreamFallback.combineVideoAndAudio(
                videoURL: videoURL,
                audioURL: audioURL,
                duration: duration
            )
        case .hls(let url):
            return url
        }
    }

    /// Returns the muxed/video stream URL for video mode, preferring the cached one.
    func resolveMuxedURL(videoId: String) async throws -> String {
        if let cached = await StreamCache.shared.get(videoId: videoId),
           let muxed = cached.muxedStreamUrl {
            return muxed
        }
        return try await resolveVideoStream(videoId: videoId)
    }

    func resolveVideoOnlyURL(videoId: String) async throws -> String {
        var request = StreamResolveRequest(videoId: videoId)
        // The picture only ever fills the full-width 16:9 stage, so a taller
        // stream costs data and decode time for pixels nobody sees. Needs a
        // SwiftyTube that applies videoQuality to video-only streams; older
        // ones ignore it.
        request.options.videoQuality = await Self.stageVideoQuality()
        switch try await StreamFallback.resolveVideo(
            request,
            using: InnerTubeClient.tropShared,
            providers: .tropLive
        ) {
        case .muxed(let url):
            return url
        case .split(let videoURL, _, _):
            return videoURL
        case .hls(let url):
            return url
        }
    }

    /// The smallest standard height whose 16:9 width covers the video
    /// stage (the screen's width in pixels): 720p on most iPhones.
    @MainActor
    static func stageVideoQuality() -> VideoQuality {
        let screen = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first
        guard let screen else { return .p1080 }
        let stagePixels = Int((screen.bounds.width * screen.nativeScale).rounded())
        let fitting = VideoQuality.allCases
            .compactMap { quality in quality.height.map { (quality, $0) } }
            .sorted { $0.1 < $1.1 }
            .first { $0.1 * 16 / 9 >= stagePixels }
        return fitting?.0 ?? .p2160
    }

    /// Stable per-launch session id for PoToken minting.
    static let sessionId: String = UUID().uuidString
    /// Resolve a video without playing. Useful for previews / testing.
    func resolve(videoId: String, preferredFormat: Format? = nil, forDownload: Bool = false) async throws -> PlaybackResult {
        if !forDownload, let cached = await StreamCache.shared.get(videoId: videoId) {
            return cached
        }

        let key = resolutionKey(videoId: videoId, forDownload: forDownload)
        if let existing = inflightResolutions[key] {
            return try await existing.value
        }
        if !forDownload, let playing = inflightPlays[videoId] {
            return try await playing.task.value
        }

        let task = Task { [self] in
            try await resolveFromNetwork(videoId: videoId, preferredFormat: preferredFormat, forDownload: forDownload)
        }
        inflightResolutions[key] = task
        defer { clearInflight(key: key) }
        return try await task.value
    }

    private func resolveFromNetwork(videoId: String, preferredFormat: Format?, forDownload: Bool) async throws -> PlaybackResult {
        var request = await streamRequest(videoId: videoId, forDownload: forDownload)
        request.policy.trustRecentlyValidatedClients = !forDownload
        request.options.preferredFormat = preferredFormat
        request.options.audioQuality = SettingsStore.shared.audioQuality
        request.options.downloadQuality = SettingsStore.shared.downloadQuality
        return try await StreamFallback.resolveFirstValid(
            request,
            using: InnerTubeClient.tropShared,
            providers: .tropLive
        )
    }
}
