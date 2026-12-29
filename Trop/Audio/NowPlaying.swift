//
//  NowPlaying.swift
//  Trop
//
//  Created by 686udjie on 2/07/2026.
//

import AVFoundation
import Combine
import Foundation
import Observation
import Nuke
import SwiftUI

@Observable
@MainActor
final class NowPlaying {
    static let shared = NowPlaying()

    var title = ""
    var artist = ""
    var albumTitle = ""
    var videoId: String?
    var artists: [YTArtist] = []
    var isPlaying = false
    var currentTime: TimeInterval = 0
    var duration: TimeInterval = 0
    var progress: Float {
        duration > 0 ? Float(currentTime / duration) : 0
    }
    var thumbnailImage: Image?
    var thumbnailUIImage: UIImage?
    var thumbnailVersion = 0
    var dominantColors: [Color] = [Color(red: 0.15, green: 0.15, blue: 0.2), Color(red: 0.05, green: 0.05, blue: 0.08)]

    var accentColor: Color? {
        guard videoId != nil, let primary = dominantColors.first else { return nil }
        return primary
    }

    /// Theme seed picked per track, so replays and artwork upgrades keep the same colors
    @ObservationIgnored private var artworkSeedCache: [String: UIColor?] = [:]

    var queueSongs: [SongItem] = []
    var queueIndex = 0
    /// Adds the rest of a playlist that started playing before all of it had loaded
    @ObservationIgnored var queueSource: QueueSource?

    var isShuffleOn = false
    var isRepeatOn = false

    var hasVideo: Bool = false
    /// Podcast episode: gets the podcast speed and ±15/30 s controls
    private(set) var isPodcastEpisode = false
    var isVideoMode: Bool = false
    var isVideoReady: Bool = false
    /// The listener's Song/Video choice. Unlike `isVideoMode` (what the
    /// player shows right now) it survives track changes, so a queue of
    /// music videos keeps playing as video; only going back to the artwork
    /// player clears it.
    @ObservationIgnored var prefersVideoMode = false
    /// Track whose verdict `hasVideo` holds; nil while the current track's
    /// availability is still resolving (so `hasVideo == false` means unknown).
    @ObservationIgnored private(set) var videoAvailabilityVideoId: String?
    /// Video is only decoded while the full player is on screen.
    @ObservationIgnored var isFullPlayerVisible = false

    private var originalQueue: [SongItem]?

    var hasNext: Bool {
        queueIndex + 1 < queueSongs.count
    }

    var hasPrevious: Bool {
        queueIndex > 0
    }

    var isBarPresented: Bool {
        videoId != nil
    }

    private var timer: Timer?
    var lastManualSkipTime: Date? {
        didSet { failedSkips = 0 }
    }
    private var isResolvingNext = false
    /// Waits before each retry of a failing stream; YouTube can reject a song's URLs for a few seconds
    private static let streamRetryDelays: [Double] = [0, 0.5, 1, 2, 4]
    /// Counts the songs asked for, so a slower load of an earlier one can be dropped
    @ObservationIgnored private(set) var playRequest = 0
    /// Retries used up by the current song
    private var streamRetries = 0
    private var streamRetryTask: Task<Void, Never>?
    /// Songs in a row skipped because they wouldn't load
    @ObservationIgnored private var failedSkips = 0
    /// Held from one song's end until the next one opens
    @ObservationIgnored private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    /// When the player last opened the current song
    @ObservationIgnored private var streamOpenedAt: Date?
    /// Where the current song's stream broke off, to load it again from there
    @ObservationIgnored private(set) var streamResumeAt: TimeInterval?

    private static let queueKey = "nowPlaying.queue"
    private static let queueIndexKey = "nowPlaying.queueIndex"
    private static let shuffleKey = "nowPlaying.shuffle"
    private static let repeatKey = "nowPlaying.repeat"

    private init() {
        restoreQueueIfNeeded()
    }

    deinit {
        Task { @MainActor [weak self] in self?.stopTimer() }
    }

    // MARK: - Persistent queue

    private func restoreQueueIfNeeded() {
        guard SettingsStore.shared.persistQueue,
              let data = UserDefaults.standard.data(forKey: Self.queueKey),
              let songs = try? JSONDecoder().decode([SongItem].self, from: data),
              !songs.isEmpty else { return }
        queueSongs = songs
        // integer(forKey:) returns 0 even when key missing – distinguish via object(forKey:)
        let storedIndex: Int
        if UserDefaults.standard.object(forKey: Self.queueIndexKey) != nil {
            storedIndex = UserDefaults.standard.integer(forKey: Self.queueIndexKey)
        } else {
            storedIndex = 0
        }
        queueIndex = min(max(storedIndex, 0), songs.count - 1)
        isShuffleOn = UserDefaults.standard.bool(forKey: Self.shuffleKey)
        isRepeatOn = UserDefaults.standard.bool(forKey: Self.repeatKey)
        queueIndex = max(0, queueIndex)
    }

    func persistQueueState() {
        guard SettingsStore.shared.persistQueue else { return }
        if queueSongs.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.queueKey)
            UserDefaults.standard.removeObject(forKey: Self.queueIndexKey)
            UserDefaults.standard.removeObject(forKey: Self.shuffleKey)
            UserDefaults.standard.removeObject(forKey: Self.repeatKey)
            return
        }
        if let data = try? JSONEncoder().encode(queueSongs) {
            UserDefaults.standard.set(data, forKey: Self.queueKey)
        }
        UserDefaults.standard.set(queueIndex, forKey: Self.queueIndexKey)
        UserDefaults.standard.set(isShuffleOn, forKey: Self.shuffleKey)
        UserDefaults.standard.set(isRepeatOn, forKey: Self.repeatKey)
    }

    func setQueue(_ songs: [SongItem], startIndex: Int, source: QueueSource? = nil) {
        beginPlayRequest()
        failedSkips = 0
        queueSongs = songs
        queueIndex = min(max(startIndex, 0), max(songs.count - 1, 0))
        originalQueue = nil
        isShuffleOn = false
        persistQueueState()
        queueSource = source
        growQueue()
    }

    /// Ensures `queueIndex` points at a valid entry
    func repairQueueIndex() {
        if queueSongs.isEmpty {
            queueIndex = 0
            return
        }
        // Trust the index while it still points at the playing song: a queue
        // can hold the same song twice, and searching by videoId would jump
        // to the first copy. Callers that shift entries adjust it first.
        if queueSongs.indices.contains(queueIndex), queueSongs[queueIndex].videoId == videoId {
            return
        }
        if let videoId, let idx = queueSongs.firstIndex(where: { $0.videoId == videoId }) {
            queueIndex = idx
        } else {
            queueIndex = min(max(queueIndex, 0), queueSongs.count - 1)
        }
    }

    func upcomingSongs(prefixLimit: Int? = nil) -> [SongItem] {
        let next = queueIndex + 1
        guard queueSongs.indices.contains(next) else { return [] }
        let rest = Array(queueSongs[next...])
        guard let prefixLimit else { return rest }
        return Array(rest.prefix(prefixLimit))
    }

    /// Shuffles upcoming songs, keeping the current one; tapping again re-shuffles.
    func shuffleQueue() {
        guard queueSongs.count > 1 else {
            isShuffleOn = true
            return
        }
        if originalQueue == nil {
            originalQueue = queueSongs
        }
        let prefix = queueIndex > 0 ? Array(queueSongs[0..<queueIndex]) : []
        let current = queueSongs[queueIndex]
        var rest = queueIndex + 1 < queueSongs.count ? Array(queueSongs[(queueIndex + 1)...]) : []
        rest.shuffle()
        queueSongs = prefix + [current] + rest
        queueIndex = prefix.count
        isShuffleOn = true
        persistQueueState()
    }

    /// Restore the original (unshuffled) queue order.
    func disableShuffle() {
        guard queueSongs.indices.contains(queueIndex) else { return }
        if let orig = originalQueue {
            let currentVideoId = queueSongs[queueIndex].videoId
            queueSongs = orig
            // The shuffled index is meaningless against the original array
            // (radio appends, deletes and reorders change lengths).
            let restored = orig.firstIndex(where: { $0.videoId == currentVideoId }) ?? queueIndex
            queueIndex = min(restored, max(orig.count - 1, 0))
        }
        originalQueue = nil
        isShuffleOn = false
        persistQueueState()
    }

    func moveQueueSongs(from source: IndexSet, to destination: Int) {
        guard !source.isEmpty, queueSongs.indices.contains(source.first ?? -1) else { return }
        // Follow the current entry through the move by position, not videoId.
        var positions = Array(queueSongs.indices)
        positions.move(fromOffsets: source, toOffset: destination)
        queueSongs.move(fromOffsets: source, toOffset: destination)
        if let moved = positions.firstIndex(of: queueIndex) {
            queueIndex = moved
        }
        repairQueueIndex()
        persistQueueState()
    }

    func repeatCurrent() {
        guard queueSongs.indices.contains(queueIndex) else { return }
        playCurrentSong(logContext: "repeatCurrent") {
            self.isRepeatOn = false
        }
    }

    func playNext(automatic: Bool = false) {
        guard hasNext else { return }
        guard !isResolvingNext else { return }
        if !automatic {
            lastManualSkipTime = Date()
            SleepTimerController.shared.noteUserInteraction()
        }
        // Auto-advance skips blocked songs; tapping Next doesn't
        if automatic, let next = nextPlayableIndex(after: queueIndex) {
            queueIndex = next
        } else {
            queueIndex += 1
        }
        playCurrentSong(logContext: "playNext")
    }

    func playPrevious() {
        guard hasPrevious else { return }
        guard !isResolvingNext else { return }
        lastManualSkipTime = Date()
        SleepTimerController.shared.noteUserInteraction()
        queueIndex -= 1
        playCurrentSong(logContext: "playPrevious")
    }

    /// Starts the song at `queueIndex`: pushes metadata, persists the queue,
    /// and resolves the stream, clearing `isResolvingNext` afterwards.
    /// Shared by repeatCurrent/playNext/playPrevious and QueueView playback.
    func playCurrentSong(
        logContext: String,
        manageResolvingFlag: Bool = true,
        afterResolve: (() -> Void)? = nil
    ) {
        guard queueSongs.indices.contains(queueIndex) else { return }
        // Cancel an in-progress sleep fade as soon as a new track is requested
        // (next/prev/queue), before async resolve finishes.
        SleepTimerController.shared.noteUserInteraction()
        let song = queueSongs[queueIndex]
        update(with: song)
        isResolvingNext = manageResolvingFlag
        persistQueueState()
        growQueue()
        let request = playRequest
        Task {
            do {
                try await PlaybackManager.shared.resolveAndPlay(videoId: song.videoId, request: request)
            } catch {
                Log.nowPlaying.error("\(logContext) failed: \(error)")
            }
            // By now another song can be loading, after a skip
            if request == playRequest {
                isResolvingNext = false
            }
            afterResolve?()
        }
    }

    func update(title: String, artist: String?, videoId: String, album: String? = nil, artists: [YTArtist] = [], thumbnailUrl: String? = nil) {
        self.isPlaying = true
        self.title = title
        self.artists = artists
        self.artist = cleanArtistDisplay(artist ?? "")
        self.albumTitle = album ?? ""
        self.currentTime = 0
        self.duration = 0
        self.videoId = videoId
        beginPlayRequest()
        streamOpenedAt = nil
        self.hasVideo = false
        self.videoAvailabilityVideoId = nil
        resolvePodcastEpisodeFlag(videoId: videoId)
        // In video mode the stage stays up (showing artwork) until the new
        // track's verdict decides between its video and the artwork player.
        if !prefersVideoMode { self.isVideoMode = false }
        self.isVideoReady = false
        startTimer()
        loadThumbnail(videoId: videoId, thumbnailUrl: thumbnailUrl)
        preloadNextTrack()
        CanvasPrefetch.request(videoId: videoId, title: title, artist: self.artist, album: album)
    }

    /// Convenience pushing a `SongItem`'s metadata into the player state.
    func update(with song: SongItem) {
        update(
            title: song.title,
            artist: song.artists.map(\.name).joined(separator: ", "),
            videoId: song.videoId,
            album: song.album,
            artists: song.artists,
            thumbnailUrl: song.thumbnailUrl
        )
    }

    func updateResolvedMetadata(
        title: String?,
        artist: String?,
        videoId: String,
        duration: TimeInterval?,
        thumbnailUrl: String? = nil
    ) {
        guard self.videoId == videoId else { return }
        // The queued song's YouTube Music title and artists win; the stream's ("Release - Topic") only fill gaps
        if let title, !title.isEmpty, self.title.isEmpty { self.title = title }
        if let artist, !artist.isEmpty, self.artists.isEmpty, self.artist.isEmpty {
            let cleaned = cleanArtistDisplay(artist)
            self.artist = cleaned
            self.artists = cleaned
                .components(separatedBy: ",")
                .map { YTArtist(name: $0.trimmingCharacters(in: .whitespacesAndNewlines), id: nil) }
                .filter { !$0.name.isEmpty }
        }
        if let duration, duration > 0 { self.duration = duration }
        if thumbnailUrl != nil { loadThumbnail(videoId: videoId, thumbnailUrl: thumbnailUrl) }
        CanvasPrefetch.request(videoId: videoId, title: self.title, artist: displayArtist, album: albumTitle)
    }

    /// Records video availability: the watchable-video verdict comes from
    /// the shared availability check (row type preferred, authoritative
    /// lookup as fallback); this only stores it alongside the type and
    /// pre-warms when there is one to show.
    func updateVideoAvailability(videoId: String? = nil, musicVideoType: String? = nil, hasVideo: Bool = false) {
        // A verdict for a track the listener already skipped past.
        if let videoId, videoId != self.videoId { return }
        if musicVideoType == Self.podcastEpisodeType { setPodcastEpisode(true) }
        self.hasVideo = hasVideo
        videoAvailabilityVideoId = self.videoId
        if hasVideo {
            PlayerController.shared.preloadVideoURL()
        }
        continueVideoModeIfPreferred()
        if hasVideo { PlayerController.shared.warmVideoIfUseful() }
    }

    /// Carries the listener's video choice across tracks once the current
    /// track's verdict is in: its video when it has one, otherwise the
    /// artwork player. The video itself attaches once the audio is loaded.
    func continueVideoModeIfPreferred() {
        guard prefersVideoMode, !CastController.shared.isCasting, let videoId, videoAvailabilityVideoId == videoId else { return }
        guard hasVideo else {
            if isVideoMode {
                withAnimation(.easeInOut(duration: 0.35)) { isVideoMode = false }
            }
            return
        }
        guard isFullPlayerVisible else { return }
        if !isVideoMode {
            withAnimation(.easeInOut(duration: 0.35)) { isVideoMode = true }
        }
        PlayerController.shared.attachPreferredVideo(videoId: videoId)
    }

    /// Back to the artwork player at the listener's request.
    func leaveVideoMode() {
        prefersVideoMode = false
        isVideoMode = false
    }

    /// Pre-warms artwork for the previous and upcoming songs so swiping the
    /// mini player bar shows their art instantly.
    func preloadNeighborArtwork() {
        var urls = upcomingSongs(prefixLimit: 3)
            .compactMap(\.thumbnailUrl)
            .compactMap { URL(string: ArtworkURLs.highRes($0) ?? $0) }
        let neighborIds = queueSongs.indices.compactMap { index -> String? in
            guard index == queueIndex - 1 || (index > queueIndex && index <= queueIndex + 3) else { return nil }
            return queueSongs[index].videoId
        }
        urls.append(contentsOf: neighborIds.compactMap { URL(string: Self.artworkURL(for: $0)) })
        guard !urls.isEmpty else { return }
        Task { await ImagePreloader.shared.append(urls) }
    }

    /// Artist string from `artists`, falling back to `artist`.
    var displayArtist: String {
        let fromArray = artistDisplayString(from: artists)
        if !fromArray.isEmpty { return fromArray }
        return artist
    }

    func stopped(videoId: String?, isEof: Bool = true) {
        guard self.videoId == videoId else { return }
        guard isEof else {
            recoverFromPlaybackFailure(videoId: videoId)
            return
        }
        if let skipTime = lastManualSkipTime, Date().timeIntervalSince(skipTime) < 2, isResolvingNext {
            return
        }
        currentTime = duration
        failedSkips = 0
        markPlayedIfEpisode()
        // Sleep timer (end-of-track or mid-fade) wins over repeat / auto-advance.
        if SleepTimerController.shared.handleTrackEnded() {
            isPlaying = false
            stopTimer()
            PlayerController.shared.updateNowPlayingProgress()
            Task { await PlaybackStateService.shared.stopTracking() }
            return
        }
        if isRepeatOn {
            repeatCurrent()
            return
        }
        if nextPlayableIndex(after: queueIndex) != nil {
            playNext(automatic: true)
        } else if SettingsStore.shared.autoplaySimilar, let endedVideoId = videoId {
            autoplaySimilar(from: endedVideoId)
        } else {
            // End of queue, pause but keep the last song shown in the player.
            isPlaying = false
            stopTimer()
            PlayerController.shared.updateNowPlayingProgress()
            Task { await PlaybackStateService.shared.stopTracking() }
        }
    }

    /// Continues with the ended song's radio when the queue runs out and "Autoplay Similar" is on
    private func autoplaySimilar(from videoId: String) {
        holdBackgroundTime()
        Task {
            do {
                let radio = try await loadRadio(videoId: videoId)
                // Something else started while the radio loaded
                guard self.videoId == videoId else { return }
                // The radio opens with the song that just ended, so play on from the one after it
                let endedIndex = radio.songs.firstIndex { $0.videoId == videoId }
                let afterEnded = endedIndex.map { radio.songs[($0 + 1)...] } ?? radio.songs[...]
                let upcoming = BlockList.shared.filter(afterEnded.filter { $0.videoId != videoId })
                guard let next = upcoming.first else {
                    stopTrying()
                    return
                }
                // The ended song stays first, so Previous goes back to it
                let ended = queueSongs.dropFirst(queueIndex).prefix(1).filter { $0.videoId == videoId }
                self.queueSource = nil
                self.queueSongs = ended + upcoming
                self.queueIndex = ended.count
                self.isShuffleOn = false
                update(with: next)
                try await PlaybackManager.shared.resolveAndPlay(videoId: next.videoId)
                self.persistQueueState()
            } catch {
                Log.nowPlaying.error("Autoplay similar failed: \(error)")
                // Otherwise the radio's first song is current and has its own retries
                if self.videoId == videoId { stopTrying() }
            }
        }
    }

    private func loadRadio(videoId: String) async throws -> (songs: [SongItem], currentIndex: Int) {
        for delay in [1, 4] as [Double] {
            if let radio = try? await PersonalizationService.shared.fetchRadio(videoId: videoId) { return radio }
            try await Task.sleep(for: .seconds(delay))
            guard await NetworkStatus.shared.waitUntilOnline(limit: Self.offlineLimit),
                  self.videoId == videoId else { throw CancellationError() }
        }
        return try await PersonalizationService.shared.fetchRadio(videoId: videoId)
    }

    nonisolated static let podcastEpisodeType = "MUSIC_VIDEO_TYPE_PODCAST_EPISODE"

    /// Long tracks and episodes save their position and count as played at the end
    private var tracksEpisodeProgress: Bool {
        duration >= 600 || isPodcastEpisode
    }

    private func markPlayedIfEpisode() {
        guard let videoId, tracksEpisodeProgress else { return }
        Task { await EpisodePlaybackStore.shared.markPlayed(videoId: videoId) }
    }

    /// Song until the row type or stored episode list says it's an episode
    private func resolvePodcastEpisodeFlag(videoId: String) {
        let isEpisodeRow = queueSongs.first { $0.videoId == videoId }?.musicVideoType == Self.podcastEpisodeType
        setPodcastEpisode(isEpisodeRow)
        guard !isEpisodeRow else { return }
        Task {
            guard await EpisodePlaybackStore.shared.isKnownEpisode(videoId: videoId),
                  self.videoId == videoId else { return }
            setPodcastEpisode(true)
        }
    }

    private func setPodcastEpisode(_ value: Bool) {
        guard isPodcastEpisode != value else { return }
        isPodcastEpisode = value
        PlayerController.shared.applyContentKind()
    }

    static func artworkURL(for videoId: String) -> String {
        ArtworkURLs.fallback(for: videoId)
    }

    private var lastLoadedVideoId: String?

    private func preloadNextTrack() {
        guard hasNext else { return }
        let nextId = queueSongs[queueIndex + 1].videoId
        SponsorBlockIntegration.shared.warm(for: nextId)
        loggedTask(Log.nowPlaying, "Pre-resolve failed") {
            _ = try await PlaybackManager.shared.resolve(videoId: nextId)
            Log.nowPlaying.debug("Pre-resolved next track: \(nextId)")
        }
    }

    private func startTimer() {
        stopTimer()
        // Add to `.common` so progress keeps updating while the user scrolls
        // or drags the slider (the default mode pauses the timer).
        // Main-run-loop timer: already on the main thread, so run the tick
        // inline instead of allocating and scheduling a Task every 250 ms.
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.timerTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    @MainActor
    private func timerTick() {
        let player = PlayerController.shared
        let sample = player.playbackPosition()
        // After a skip or crossfade advance, mpv reports the previous song until the new one loads
        let cast = CastController.shared
        let isSampleStale = cast.isCasting
            ? cast.remoteVideoId != videoId
            : player.currentVideoId.map { $0 != videoId && player.pendingVideoId != videoId } ?? false
        if !isSampleStale {
            if sample.dur > 0 {
                player.updateNowPlayingProgress(sample: sample, force: false)
            } else if sample.pos > 0 || (streamOpenedAt == nil && streamResumeAt == nil) {
                // Otherwise the stream broke off; its place is needed to resume
                currentTime = sample.pos
                duration = sample.dur
            }
        }
        SponsorBlockIntegration.shared.tick()
        // The Cast device plays its queued songs back to back, with no crossfade
        if !cast.isCasting {
            CrossfadeController.shared.tick(position: sample.pos, duration: sample.dur)
        }
        if !isSampleStale, let videoId, tracksEpisodeProgress {
            let vid = videoId
            let pos = currentTime
            let dur = duration
            Task {
                await EpisodePlaybackStore.shared.savePosition(videoId: vid, position: pos, duration: dur)
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    @MainActor
    private func updateDominantColors(from uiImage: UIImage?, videoId: String) {
        guard videoId == lastLoadedVideoId else { return }
        updateArtworkSeed(from: uiImage, videoId: videoId)
        guard let uiImage = uiImage else {
            self.dominantColors = [Color(red: 0.15, green: 0.15, blue: 0.2), Color(red: 0.05, green: 0.05, blue: 0.08)]
            return
        }
        self.dominantColors = uiImage.extractDominantColors()
    }

    /// Hands the artwork's seed color to the settings store, which themes the app with it when enabled
    private func updateArtworkSeed(from image: UIImage?, videoId: String) {
        var seed: UIColor?
        if let image {
            if let cached = artworkSeedCache[videoId] {
                seed = cached
            } else {
                seed = image.extractThemeSeedColor()
                if artworkSeedCache.count >= 300 { artworkSeedCache.removeAll() }
                artworkSeedCache[videoId] = seed
            }
        }
        let settings = SettingsStore.shared
        guard seed !== settings.artworkSeedColor else { return }
        withAnimation(.easeInOut(duration: 0.5)) {
            settings.artworkSeedColor = seed
        }
    }
}

// MARK: - Stream recovery

extension NowPlaying {
    /// Called when the player has opened a song
    func didOpenStream(videoId: String?) {
        streamOpenedAt = Date()
        // Only lookups are left, which can outlast a short song; Next and the song's end mustn't wait for them
        if videoId == self.videoId { isResolvingNext = false }
        releaseBackgroundTime()
        let openFiles = OpenFiles.summary()
        // Normally about 60; more means something isn't closing them
        if openFiles.count > 150 { Log.nowPlaying.notice(openFiles.text) }
    }

    /// Another song, or this one from the top: loads and retries still running are for nothing
    private func beginPlayRequest() {
        playRequest += 1
        streamRetryTask?.cancel()
        streamRetryTask = nil
        streamRetries = 0
        streamResumeAt = nil
        isResolvingNext = false
        // A song handed back by Cast loads paused
        PlayerController.shared.desiredPlaying = PlayerController.shared.castHandBackAt == nil
        holdBackgroundTime()
    }

    /// From a stream breaking off until the player has opened it again
    var isRecoveringStream: Bool { streamRetries > 0 && streamOpenedAt == nil }

    /// A song asked for with `request` found no stream, or the player refused it
    func didFailToLoad(videoId: String, request: Int, error: Error? = nil) {
        // Two loads of the same song can fail together
        guard request == playRequest, streamRetryTask == nil else { return }
        // A private or removed song won't load later either
        let canRetry = (error as? StreamError)?.isTemporary ?? true
        recoverFromPlaybackFailure(videoId: videoId, canRetry: canRetry)
    }

    /// A stream that failed to open or died mid-play (not EOF): drop the possibly-expired cached URL and
    /// re-resolve, a limited number of times until the song has played for a while
    private func recoverFromPlaybackFailure(videoId: String?, canRetry: Bool = true) {
        guard let videoId else {
            isPlaying = false
            return
        }
        // The previous song plays on while a tapped one loads
        if self.videoId == videoId {
            isPlaying = false
            PlayerController.shared.handleVideoStreamFailure()
            if let openedAt = streamOpenedAt {
                if Date().timeIntervalSince(openedAt) > 30 {
                    streamRetries = 0
                    failedSkips = 0
                }
                // A live stream has no place to go back to
                streamResumeAt = PlayerController.shared.isLiveStream ? nil : currentTime
            }
            streamOpenedAt = nil
        }
        guard canRetry, streamRetries < Self.streamRetryDelays.count else {
            Log.nowPlaying.error("Giving up on \(videoId) after \(streamRetries) retries, \(OpenFiles.summary().text)")
            skipFailedSong()
            return
        }
        let delay = Self.streamRetryDelays[streamRetries]
        streamRetries += 1
        Log.nowPlaying.notice("Stream failed to open or mid-play, re-resolving \(videoId) in \(delay)s")
        holdBackgroundTime()
        let request = playRequest
        streamRetryTask?.cancel()
        streamRetryTask = Task {
            await PlayerConfigStore.shared.notifyStreamRejection()
            // Also stops trusting the client that gave the dead URL
            await StreamFallback.streamFailed(videoId: videoId, using: InnerTubeClient.tropShared)
            try? await Task.sleep(for: .seconds(delay))
            let canLoad = await waitForConnection(videoId: videoId)
            guard !Task.isCancelled else { return }
            streamRetryTask = nil
            guard request == playRequest else { return }
            guard canLoad else {
                Log.nowPlaying.notice("No connection for too long, stopped at \(videoId)")
                stopTrying()
                return
            }
            do {
                try await PlaybackManager.shared.resolveAndPlay(videoId: videoId, request: request)
            } catch {
                Log.nowPlaying.error("Stream recovery failed: \(error)")
            }
        }
    }

    /// Later than this, music starting by itself would surprise
    private static let offlineLimit: TimeInterval = 600

    /// False when the song still can't load; a downloaded one always can
    private func waitForConnection(videoId: String) async -> Bool {
        guard !NetworkStatus.shared.isOnline else { return true }
        if await DownloadManager.shared.localURL(for: videoId) != nil { return true }
        Log.nowPlaying.notice("Offline, waiting to load \(videoId)")
        return await NetworkStatus.shared.waitUntilOnline(limit: Self.offlineLimit)
    }

    /// Plays on after a song that won't load, at most three times in a row so a wider problem doesn't use up the queue
    private func skipFailedSong() {
        guard PlayerController.shared.desiredPlaying, !isRepeatOn, failedSkips < 3,
              nextPlayableIndex(after: queueIndex) != nil, !SleepTimerController.shared.handleTrackEnded()
        else {
            stopTrying()
            return
        }
        failedSkips += 1
        isResolvingNext = false
        playNext(automatic: true)
    }

    /// Leaves the song stopped until the listener does something
    private func stopTrying() {
        let player = PlayerController.shared
        // When a tapped song failed, the one still shown plays on
        if player.currentVideoId == videoId, player.playState.value == .playing {
            isPlaying = true
        } else {
            player.setPaused(true)
            isPlaying = false
        }
        isResolvingNext = false
        releaseBackgroundTime()
    }

    /// Without it iOS can suspend the app in the silence between two songs
    private func holdBackgroundTime() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "trop-next-song") { [weak self] in
            self?.releaseBackgroundTime()
        }
    }

    private func releaseBackgroundTime() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    /// Loads the current song again when its stream was given up on, as the player has nothing to unpause
    func restartIfUnloaded() -> Bool {
        let player = PlayerController.shared
        guard !isPlaying, streamRetryTask == nil, let videoId,
              player.currentVideoId != videoId, player.pendingVideoId == nil,
              queueSongs.indices.contains(queueIndex), queueSongs[queueIndex].videoId == videoId
        else { return false }
        let resumeAt = streamResumeAt
        playCurrentSong(logContext: "restart")
        streamResumeAt = resumeAt
        return true
    }

    /// Whether the song's stream ended well before the song. Ending twice at the same place means there is no more
    func isCutOff(videoId: String?) -> Bool {
        guard videoId == self.videoId, duration - currentTime > 5 else { return false }
        return streamResumeAt.map { abs(currentTime - $0) > 1 } ?? true
    }
}

// MARK: - Queue helpers

extension NowPlaying {
    /// Advances early so the next song fades in over this one's end
    func advanceForCrossfade() -> Bool {
        guard !isResolvingNext, videoId != nil, nextPlayableIndex(after: queueIndex) != nil else { return false }
        failedSkips = 0
        markPlayedIfEpisode()
        playNext(automatic: true)
        return true
    }

    /// Moves entries to play right after the current one, in order
    func moveQueueEntriesNext(_ indices: Set<Int>) {
        let picked = indices.filter { $0 != queueIndex && queueSongs.indices.contains($0) }.sorted()
        guard !picked.isEmpty else { return }
        let songs = picked.map { queueSongs[$0] }
        let removedBefore = picked.filter { $0 < queueIndex }.count
        for index in picked.reversed() { queueSongs.remove(at: index) }
        queueIndex -= removedBefore
        queueSongs.insert(contentsOf: songs, at: min(queueIndex + 1, queueSongs.count))
        persistQueueState()
    }

    /// Removes entries, keeping the playing one
    func removeQueueEntries(_ indices: Set<Int>) {
        let picked = indices.filter { $0 != queueIndex && queueSongs.indices.contains($0) }.sorted(by: >)
        guard !picked.isEmpty else { return }
        let removedBefore = picked.filter { $0 < queueIndex }.count
        for index in picked { queueSongs.remove(at: index) }
        queueIndex -= removedBefore
        persistQueueState()
    }

    /// Manual skip to an entry; doesn't wait out a resolve in flight, so the tap always lands
    func playQueueEntry(at index: Int) {
        guard queueSongs.indices.contains(index) else { return }
        lastManualSkipTime = Date()
        queueIndex = index
        playCurrentSong(logContext: "playQueueEntry", manageResolvingFlag: false)
    }

    /// Next entry not on the block list
    /// Song after `videoId` while it's the current one, for queuing on a Cast device
    func song(after videoId: String) -> SongItem? {
        guard queueSongs.indices.contains(queueIndex), queueSongs[queueIndex].videoId == videoId,
              let next = nextPlayableIndex(after: queueIndex) else { return nil }
        return queueSongs[next]
    }

    /// The Cast device moved on to its queued song; show it without loading it again
    func followCast(to videoId: String) {
        let next = nextPlayableIndex(after: queueIndex).flatMap { queueSongs[$0].videoId == videoId ? $0 : nil }
        guard let index = next ?? queueSongs.firstIndex(where: { $0.videoId == videoId }) else { return }
        queueIndex = index
        update(with: queueSongs[index])
        persistQueueState()
        PlayerController.shared.setNowPlayingMetadata()
        Task {
            await PlaybackStateService.shared.stopTracking()
            await PlaybackStateService.shared.startTracking(videoId: videoId)
        }
    }

    func nextPlayableIndex(after index: Int) -> Int? {
        var candidate = index + 1
        while queueSongs.indices.contains(candidate) {
            if !BlockList.shared.isBlocked(queueSongs[candidate]) { return candidate }
            candidate += 1
        }
        return nil
    }
}

// MARK: - Growing queue

extension NowPlaying {
    /// Adds the playlist's next songs, mixed in with the upcoming ones when shuffled
    private func growQueue() {
        guard let source = queueSource else { return }
        Task {
            let songs = await source.nextSongs(songsLeft: queueSongs.count - queueIndex - 1)
            // Something else can be playing by now
            guard queueSource === source else { return }
            if source.isUsedUp || queueSongs.isEmpty { queueSource = nil }
            guard !songs.isEmpty, !queueSongs.isEmpty else { return }
            originalQueue?.append(contentsOf: songs)
            if source.isShuffled || isShuffleOn {
                let upcoming = queueSongs.dropFirst(queueIndex + 1)
                queueSongs = queueSongs.prefix(queueIndex + 1) + Self.shuffled(songs, into: Array(upcoming))
            } else {
                queueSongs += songs
            }
            persistQueueState()
        }
    }

    /// Spreads `songs` at random between `upcoming`, which keeps its order
    private static func shuffled(_ songs: [SongItem], into upcoming: [SongItem]) -> [SongItem] {
        var added = songs.shuffled()[...], kept = upcoming[...]
        let isAdded = (Array(repeating: true, count: added.count) + Array(repeating: false, count: kept.count)).shuffled()
        return isAdded.compactMap { $0 ? added.popFirst() : kept.popFirst() }
    }
}

// MARK: - Artwork

extension NowPlaying {
    private func loadThumbnail(videoId: String, thumbnailUrl: String? = nil) {
        guard videoId != lastLoadedVideoId else { return }
        lastLoadedVideoId = videoId
        // Safety net: callers that resolve without song metadata pass nil.
        // The queue usually still knows this track's artwork — use it rather
        // than falling back to the low-res ytimg default.
        var thumb = thumbnailUrl
        if thumb == nil {
            thumb = queueSongs.first { $0.videoId == videoId }?.thumbnailUrl
        }

        Task {
            // For downloaded songs, try to extract embedded artwork from the local file first.
            if let localURL = await DownloadManager.shared.localURL(for: videoId) {
                loadArtworkFromLocalFile(localURL, videoId: videoId)
                return
            }
            loadThumbnailFromCDN(videoId: videoId, thumbnailUrl: thumb)
        }
    }

    private func loadArtworkFromLocalFile(_ fileURL: URL, videoId: String) {
        Task {
            let asset = AVURLAsset(url: fileURL)
            let metadata = try? await asset.load(.metadata)
            var artworkImage: UIImage?
            if let metadata {
                for item in metadata {
                    if let data = try? await item.load(.dataValue),
                       let image = UIImage(data: data) {
                        artworkImage = image
                        break
                    }
                }
            }

            await MainActor.run {
                guard lastLoadedVideoId == videoId else { return }
                if let artworkImage {
                    publishArtwork(artworkImage, videoId: videoId)
                } else {
                    loadThumbnailFromCDN(videoId: videoId)
                }
            }
        }
    }

    /// Publishes a loaded image as the current artwork (cropped square), if `videoId` is still the song loading
    private func publishArtwork(_ image: UIImage, videoId: String) {
        guard lastLoadedVideoId == videoId else { return }
        let cropped = image.centerCroppedSquare()
        thumbnailUIImage = cropped
        thumbnailImage = Image(uiImage: cropped)
        thumbnailVersion &+= 1
        updateDominantColors(from: cropped, videoId: videoId)
        PlayerController.shared.updateNowPlayingArtwork()
    }

    private func loadThumbnailFromCDN(videoId: String, thumbnailUrl: String? = nil) {
        // Callers get here after an await, by which time another song may be loading
        guard lastLoadedVideoId == videoId else { return }
        // Best source first: the track's own artwork upgraded to full
        // resolution, then ytimg step-downs, then the guaranteed hqdefault.
        var candidates: [String] = []
        if let upgraded = ArtworkURLs.highRes(thumbnailUrl) {
            if let maxRes = ArtworkURLs.maxResVariant(upgraded) {
                candidates.append(maxRes)
            }
            if let standard = ArtworkURLs.sdVariant(upgraded) {
                candidates.append(standard)
            }
            candidates.append(upgraded)
        }
        let fallback = Self.artworkURL(for: videoId)
        if !candidates.contains(fallback) {
            candidates.append(fallback)
        }
        let urls = candidates.compactMap(URL.init(string:))
        guard !urls.isEmpty else {
            thumbnailUIImage = nil
            thumbnailImage = Image(systemName: "music.note")
            thumbnailVersion &+= 1
            updateDominantColors(from: nil, videoId: videoId)
            return
        }

        // Phase 1: instant paint from the best cached candidate. A lesser
        // cached variant must not shadow a better one — Phase 2 upgrades.
        var paintedIndex: Int?
        for (index, url) in urls.enumerated() {
            if let cached = ArtworkLoader.cachedImage(for: url) {
                publishArtwork(cached, videoId: videoId)
                paintedIndex = index
                break
            }
        }

        // Phase 2: fetch candidates better than the painted one (or all of
        // them when nothing was painted). First success wins and swaps in.
        let fetchCount = paintedIndex ?? urls.count
        if fetchCount == 0 {
            return
        }
        if paintedIndex == nil {
            thumbnailImage = nil
        }
        Task {
            for url in urls.prefix(fetchCount) {
                guard lastLoadedVideoId == videoId else { return }
                do {
                    let platformImage = try await ArtworkLoader.image(for: url)
                    await MainActor.run {
                        guard self.lastLoadedVideoId == videoId else { return }
                        self.publishArtwork(platformImage, videoId: videoId)
                    }
                    return
                } catch {
                    continue
                }
            }
            if paintedIndex == nil {
                await MainActor.run {
                    guard self.lastLoadedVideoId == videoId else { return }
                    thumbnailImage = Image(systemName: "music.note")
                    thumbnailVersion &+= 1
                    updateDominantColors(from: nil, videoId: videoId)
                }
            }
        }
    }
}

// MARK: - Module-level artist name cleaner

/// Builds a clean, comma-separated artist string from an artist array, dropping
/// names that clean down to empty (junk/blank entries) so no dangling separator
/// is left behind.
func artistDisplayString(from artists: [YTArtist]) -> String {
    artists
        .map { cleanArtistDisplay($0.name) }
        .filter { !$0.isEmpty }
        .joined(separator: ", ")
}

func cleanArtistDisplay(_ name: String) -> String {
    var tempName = name

    // Strip " - Topic"
    for suffix in [" - Topic", " - topic", " - TOPIC"] where tempName.lowercased().hasSuffix(suffix.lowercased()) {
        tempName = String(tempName.dropLast(suffix.count))
    }

    // Strip trailing year "(2025)" / "[2025]"
    if let r = ArtistCleanerPatterns.trailingYear {
        tempName = r.stringByReplacingMatches(
            in: tempName,
            range: NSRange(tempName.startIndex..., in: tempName),
            withTemplate: ""
        )
    }

    // Split on commas, ampersands, and bullet separators (•, ·, |) then drop junk segments
    let parts = tempName
        .components(separatedBy: ArtistCleanerPatterns.separators)
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }

    let cleanParts = parts.filter { !_isJunkArtistSegment($0) }
    if cleanParts.isEmpty {
        return ""
    }
    return cleanParts.joined(separator: ", ")
}

private enum ArtistCleanerPatterns {
    static let trailingYear = try? NSRegularExpression(pattern: "\\s*[\\(\\[]\\d{4}[\\)\\]]\\s*$")
    static let separators = CharacterSet(charactersIn: ",&•·|")
    static let junkLabels: Set<String> = [
        "song", "video", "track", "music", "podcast", "episode",
        "album", "playlist", "released", "year", "plays", "views",
        "downloads", "listeners", "subscribers", "watchers", "likes"
    ]
    static let junkSegments: [NSRegularExpression] = [
        // Number optionally followed by K/M/B/T and an optional metric word
        "^[\\d,\\.]+[KMBT]?\\s*(views|downloads|listeners|subscribers|plays|watchers|likes?)?$",
        "^\\d{4}$",              // bare year
        "^[\\d,\\.\\s]+[KMBT]?$" // purely numeric / abbreviated counts
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
}

private func _isJunkArtistSegment(_ segment: String) -> Bool {
    let lower = segment.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if lower.isEmpty || lower == "•" || lower == "·" { return true }

    if ArtistCleanerPatterns.junkLabels.contains(lower) { return true }

    let range = NSRange(lower.startIndex..., in: lower)
    for regex in ArtistCleanerPatterns.junkSegments where regex.firstMatch(in: lower, range: range) != nil {
        return true
    }
    return false
}
