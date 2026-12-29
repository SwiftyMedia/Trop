//
//  PlayerController.swift
//  Trop
//
//  Created by 686udjie on 28/06/2026.
//

import Foundation
import Libmpv
import MediaPlayer
import Combine
import AVFoundation
import UIKit
import Metal

// MARK: - DetectedCrop (parsed from mpv log)

struct DetectedCrop {
    let width: Int
    let height: Int
    let x: Int
    let y: Int
}

// MARK: - PlaybackRate

/// Speed and pitch as mpv takes them
struct PlaybackRate: Equatable, Sendable {
    var speed: Double
    /// Pitch factor on top of the speed; mpv resamples by it, then scaletempo2 puts the tempo back
    var pitch: Double
    /// Off resamples for the speed too, like a record played faster, so nothing is time-stretched
    var pitchCorrection: Bool
}

// MARK: - PlayerController

@MainActor
final class PlayerController {
    static let shared = PlayerController()

    nonisolated(unsafe) private var _mpv: OpaquePointer?
    /// Serial queue for all mpv property read/write calls
    let mpvAccessQueue = DispatchQueue(label: "com.686udjie.PlayerController.mpvAccess")
    /// Runs slow commands (see `withMpvAsync`) so they don't hold
    /// `mpvAccessQueue`, which the main thread reads every playback tick.
    let mpvSlowCommandQueue = DispatchQueue(label: "com.686udjie.PlayerController.mpvSlowCommand")

    nonisolated(unsafe) private var eventLoopThread: Thread?

    nonisolated(unsafe) var isRunning = false
    nonisolated(unsafe) var currentVideoId: String?
    nonisolated(unsafe) var pendingVideoId: String?
    private var lastDetectedCrop: String?
    private var detectedCropRepeatCount = 0
    var currentLoudnessDb: Double?
    var pendingURL: String?
    nonisolated(unsafe) var desiredPlaying = false
    private var wasPlayingBeforeInterruption = false

    /// Video-mode state. Reads happen on the event loop thread from event handlers;
    /// writes happen on the main actor from `setVideoMode` / `loadFileReplacing`.
    /// Cross-thread access is serialized by the event loop reading these values
    /// synchronously before dispatching work to the main actor.
    nonisolated(unsafe) var videoModeSwitchInFlight = false
    nonisolated(unsafe) var loadedMuxedURL: String?
    nonisolated(unsafe) var loadedVideoOnlyURL: String?
    nonisolated(unsafe) var voWarmedVideoId: String?
    nonisolated(unsafe) var muxedActive = false
    nonisolated(unsafe) var muxedVideoId: String?
    nonisolated(unsafe) var hasPresentedVideo = false
    nonisolated(unsafe) var voInitDrawableSize: CGSize = .zero
    private var lastGeometryRefreshAt = Date.distantPast
    nonisolated(unsafe) var videoFlipAwaitingRestart = false
    private var videoAttachTask: Task<Bool, Never>?
    private var videoAttachTaskId: String?
    /// Track the in-flight `setVideoMode` switch belongs to, so a stale
    /// switch finishing late doesn't clear the flag for the next track's.
    private var videoModeSwitchVideoId: String?
    /// mpv's `vo`/`wid` point at `videoLayer`; they persist across files.
    private var voConfigured = false
    /// While any attach (or reveal sync) runs, `setVideoMode` alone decides
    /// when the picture is ready: mpv's reconfig events fire before the
    /// synced frame exists. A count, because a stale track's attach can
    /// still be finishing when the next track's starts.
    private var videoAttachCount = 0
    private var videoAttachInFlight: Bool { videoAttachCount > 0 }
    /// Track loaded with its prefetched video already attached (see `play`).
    private var carryOverVideoId: String?
    /// Song whose video a warm-up attached in the background while the full
    /// player showed the artwork (see `warmVideoIfUseful`). Cleared once a
    /// flip takes the video over, or when the warm-up is dropped.
    private var warmVideoId: String?
    /// Resolved video-only stream URLs (googlevideo URLs live ~6 h) and
    /// in-flight resolves, so preload, attach and next-track prefetch share
    /// one request per track.
    private var videoOnlyURLCache: [String: (url: String, at: Date)] = [:]
    private var videoOnlyURLTasks: [String: Task<String, Error>] = [:]

    var videoLayer: CAMetalLayer = {
        let layer = CAMetalLayer()
        layer.device = MTLCreateSystemDefaultDevice()
        layer.framebufferOnly = true
        layer.isOpaque = false
        layer.contentsScale = 1
        layer.contentsGravity = .resizeAspect
        layer.backgroundColor = UIColor.clear.cgColor
        let bounds = CGRect(x: 0, y: 0, width: 320, height: 180)
        layer.frame = bounds
        layer.drawableSize = CGSize(
            width: bounds.width * layer.contentsScale,
            height: bounds.height * layer.contentsScale
        )
        return layer
    }()

    let playState = CurrentValueSubject<State, Never>(.stopped)
    var pendingResumeAt: TimeInterval = 0
    /// Where casting ended, so the next load starts there paused
    var castHandBackAt: TimeInterval?
    var nowPlayingInfo = [String: Any]()
    private var pendingSeek: (target: TimeInterval, deadline: Date)?
    private var lastPublishedProgress: PublishedProgress?
    private var appliedAudioFilterChain: String?
    private var appliedGapless: Bool?
    /// Loaded stream, for the crossfade tail
    private(set) var currentStream: (videoId: String?, url: String)?
    /// The loaded stream is live: mpv's duration is only what's buffered, so none is reported
    private(set) var isLiveStream = false
    var audioFilterChain: String { appliedAudioFilterChain ?? "" }
    private var metalCommandQueue: MTLCommandQueue?
    /// mpv `speed`, the real tempo
    private(set) var playbackSpeed: Double = 1
    /// mpv `pitch` factor on top of the speed; 1 while linked, as the speed then moves the pitch itself
    private(set) var playbackPitch: Double = 1
    /// Speed, pitch and pitch correction as last set on mpv
    private var appliedRate: PlaybackRate?
    static let podcastSpeeds: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3]
    static let songSpeedRange: ClosedRange<Double> = 0.5...2
    static let songSpeedStep = 0.05
    static let songPitchRange: ClosedRange<Int> = -12...12
    static let skipBackwardSeconds: TimeInterval = 15
    static let skipForwardSeconds: TimeInterval = 30

    private struct PublishedProgress {
        let elapsed: TimeInterval
        let at: Date
        let rate: Double
        let duration: TimeInterval
        let queueIndex: Int
        let queueCount: Int
    }

    var currentTime: TimeInterval {
        withMpv { mpv in
            var val = Double(0)
            mpv_get_property(mpv, "time-pos", MPV_FORMAT_DOUBLE, &val)
            return val
        } ?? 0
    }

    /// Position of the sound being heard, finer than `time-pos`
    var audioPosition: TimeInterval {
        withMpv { mpv -> TimeInterval? in
            var val = Double(0)
            return mpv_get_property(mpv, "audio-pts", MPV_FORMAT_DOUBLE, &val) >= 0 ? val : nil
        }.flatMap { $0 } ?? currentTime
    }

    var duration: TimeInterval {
        guard !isLiveStream else { return 0 }
        return withMpv { mpv in
            var val = Double(0)
            mpv_get_property(mpv, "duration", MPV_FORMAT_DOUBLE, &val)
            return val
        } ?? 0
    }

    /// Position and duration in one hop onto the mpv queue (the playback
    /// tick used to make three).
    func playbackPosition() -> (pos: TimeInterval, dur: TimeInterval) {
        if CastController.shared.isCasting { return CastController.shared.position() }
        let isLive = isLiveStream
        return withMpv { mpv in
            var dur = Double(0)
            if !isLive { mpv_get_property(mpv, "duration", MPV_FORMAT_DOUBLE, &dur) }
            var pos = Double(0)
            mpv_get_property(mpv, "time-pos", MPV_FORMAT_DOUBLE, &pos)
            return (pos, dur)
        } ?? (0, 0)
    }

    enum State: Equatable { case stopped, playing, paused }

    private init() {
        assertAudioSession()
        setupRemoteCommands()
        observeInterruptions()
        observeAudioSessionReset()
        // Start watching the network now so the first warm-up has a verdict.
        _ = VideoWarmPolicy.shared
        startMpv()
    }

    deinit {
        isRunning = false
        if let mpv = _mpv { mpv_wakeup(mpv) }
    }

    nonisolated func withMpv<T: Sendable>(_ body: @escaping @Sendable (OpaquePointer) -> T) -> T? {
        var result: T?
        mpvAccessQueue.sync {
            guard let handle = _mpv else { return }
            result = body(handle)
        }
        return result
    }

    /// `withMpv` without blocking the caller, for commands that can take a
    /// while (opening a stream, rebuilding the VO). Run synchronously from the
    /// main actor they stalled the video-mode animation for ~150-200 ms.
    /// The mpv client API is thread-safe; the event loop drains this queue
    /// before destroying the handle.
    nonisolated func withMpvAsync<T: Sendable>(_ body: @escaping @Sendable (OpaquePointer) -> T) async -> T? {
        await withCheckedContinuation { continuation in
            mpvSlowCommandQueue.async { [self] in
                guard let handle = mpvAccessQueue.sync(execute: { _mpv }) else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: body(handle))
            }
        }
    }

    // MARK: - Layer helper

    func clearVideoLayer() {
        guard let device = videoLayer.device else { return }
        if metalCommandQueue == nil { metalCommandQueue = device.makeCommandQueue() }
        guard let queue = metalCommandQueue,
              let commandBuffer = queue.makeCommandBuffer(),
              let drawable = videoLayer.nextDrawable() else { return }
        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = drawable.texture
        descriptor.colorAttachments[0].loadAction = .clear
        descriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) {
            encoder.endEncoding()
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    @MainActor
    func applyPendingResumeIfNeeded() {
        guard pendingResumeAt > 0 else { return }
        let target = pendingResumeAt
        pendingResumeAt = 0
        seek(to: target, isUserAction: false)
    }
}

// MARK: - Playback

extension PlayerController {
    @MainActor
    @discardableResult
    func play(
        url: String,
        title: String? = nil,
        artist: String? = nil,
        videoId: String? = nil,
        duration: TimeInterval? = nil,
        artists: [YTArtist] = [],
        loudnessDb: Double? = nil,
        thumbnailUrl: String? = nil,
        isLive: Bool = false,
        request: Int? = nil
    ) async -> Bool {
        var request = request ?? NowPlaying.shared.playRequest
        // Another song was picked while this one was loading
        guard request == NowPlaying.shared.playRequest else { return false }
        currentLoudnessDb = loudnessDb
        CrossfadeController.shared.willLoad(videoId: videoId)
        guard let url = URL(string: url) else {
            Log.player.error("Invalid URL: \(url)")
            return false
        }

        if let videoId, let title {
            if videoId == NowPlaying.shared.videoId {
                NowPlaying.shared.updateResolvedMetadata(
                    title: title,
                    artist: artist,
                    videoId: videoId,
                    duration: duration,
                    thumbnailUrl: thumbnailUrl
                )
            } else {
                NowPlaying.shared.update(title: title, artist: artist, videoId: videoId, artists: artists, thumbnailUrl: thumbnailUrl)
                request = NowPlaying.shared.playRequest
            }
        }

        let skipStart = await SponsorBlockIntegration.shared.preloadedStartOffset(for: videoId)
        guard NowPlaying.shared.videoId == videoId, request == NowPlaying.shared.playRequest else {
            return false
        }
        isLiveStream = isLive
        if CastController.shared.isCasting {
            await playOnCast(url: url, videoId: videoId, duration: duration, startAt: skipStart)
            return true
        }
        // Casting ended on another song: load it paused where the device left off
        let handBackAt = castHandBackAt
        castHandBackAt = nil
        // A pause while the stream broke off (sleep timer, remote) still counts when it is back
        let isRecovering = NowPlaying.shared.isRecoveringStream
        let startsPaused = handBackAt != nil || (isRecovering && !desiredPlaying)
        let streamResumeAt = NowPlaying.shared.streamResumeAt
        let resumeAt = handBackAt ?? streamResumeAt

        let prevVideoId = currentVideoId
        let isNewSong = prevVideoId != nil && videoId != prevVideoId

        desiredPlaying = !startsPaused
        assertAudioSession()
        loadedMuxedURL = nil
        loadedVideoOnlyURL = nil
        voWarmedVideoId = nil
        muxedActive = false
        muxedVideoId = nil
        pendingResumeAt = 0
        pendingSeek = nil
        videoModeSwitchInFlight = false
        videoModeSwitchVideoId = nil
        videoFlipAwaitingRestart = false
        carryOverVideoId = nil
        warmVideoId = nil
        // A carried-over video mode keeps its stage; NowPlaying decides once
        // the new track's verdict is in.
        if !NowPlaying.shared.prefersVideoMode { NowPlaying.shared.isVideoMode = false }
        NowPlaying.shared.isVideoReady = false
        if hasPresentedVideo { clearVideoLayer() }
        let isReady = withMpv { _ in true } ?? false
        guard isReady else {
            Log.player.info("mpv not ready yet, parking URL for deferred load")
            pendingURL = url.absoluteString
            pendingVideoId = videoId
            currentStream = (videoId, url.absoluteString)
            return true
        }

        applyPlaybackSettings()
        setVideoCrop(.none)

        pendingVideoId = videoId
        let loadStart = resumeAt?.rounded(.down)
            ?? CrossfadeController.shared.incomingStart(for: videoId)
            ?? skipStart.rounded(.up)
        var fileOptions: [String] = []
        if loadStart > 0 { fileOptions.append("start=\(String(format: "%.3f", loadStart))") }
        // Video mode carrying over with the next video already resolved:
        // load it as an external track of this file so picture and sound
        // start together, instead of attaching mid-song and seeking to sync
        // (which makes the audio skip).
        if let videoId, !url.isFileURL, let videoURL = carryOverVideoURL(videoId: videoId) {
            fileOptions.append("external-files-append=%\(videoURL.utf8.count)%\(videoURL)")
            loadedVideoOnlyURL = videoURL
            muxedVideoId = videoId
            muxedActive = true
            carryOverVideoId = videoId
        }
        let loadArguments = fileOptions.isEmpty
            ? ["loadfile", url.absoluteString, "replace"]
            : ["loadfile", url.absoluteString, "replace", "-1", fileOptions.joined(separator: ",")]
        Log.player.info(
            "TRANSITION play videoId=\(videoId ?? "nil") isNewSong=\(isNewSong) muxedActive=\(muxedActive) "
                + "url=\(url.absoluteString.prefix(80))"
        )
        let cmdResult = withMpv { mpv -> Int32 in
            mpv_set_property_string(mpv, "pause", startsPaused ? "yes" : "no")
            return loadArguments.withUnsafeCArg { mpv_command(mpv, $0) }
        } ?? -1
        if cmdResult != 0 {
            Log.player.error("mpv_command loadfile failed result=\(cmdResult)")
            muxedActive = false
            muxedVideoId = nil
            carryOverVideoId = nil
            pendingVideoId = nil
            if let videoId { NowPlaying.shared.didFailToLoad(videoId: videoId, request: request) }
            return false
        }
        currentStream = (videoId, url.absoluteString)
        if isNewSong {
            await PlaybackStateService.shared.stopTracking()
        }
        if let videoId {
            await PlaybackStateService.shared.startTracking(videoId: videoId, continuesPlay: isRecovering || streamResumeAt != nil)
        }
        playState.send(startsPaused ? .paused : .playing)
        NowPlaying.shared.isPlaying = !startsPaused
        NowPlaying.shared.currentTime = resumeAt ?? 0
        NowPlaying.shared.duration = max(0, duration ?? 0)
        setNowPlayingMetadata()
        return true
    }

    func seek(to time: TimeInterval, isUserAction: Bool = true) {
        // Only user seeks cancel a sleep fade. Automatic seeks (SponsorBlock,
        // resume offsets) must not abort the timer mid-fade.
        if isUserAction {
            SleepTimerController.shared.noteUserInteraction()
            CrossfadeController.shared.cancelFade()
        }
        pendingSeek = (time, Date().addingTimeInterval(1.5))
        NowPlaying.shared.currentTime = time
        if CastController.shared.isCasting {
            CastController.shared.seek(to: time)
            return
        }
        withMpv { mpv in
            var val = time
            let result = mpv_set_property(mpv, "time-pos", MPV_FORMAT_DOUBLE, &val)
            if result < 0 { Log.player.error("seek failed: mpv error \(result)") }
        }
    }

    func setPaused(_ paused: Bool) {
        SleepTimerController.shared.noteUserInteraction()
        if paused { CrossfadeController.shared.cancelFade() }
        desiredPlaying = !paused
        let currentlyPaused = playState.value != .playing
        if CastController.shared.isCasting {
            CastController.shared.setPaused(paused)
            playState.send(paused ? .paused : .playing)
            NowPlaying.shared.isPlaying = !paused
            updateNowPlayingProgress()
            return
        }
        if !paused, NowPlaying.shared.restartIfUnloaded() { return }
        guard currentlyPaused != paused else {
            updateNowPlayingProgress()
            return
        }
        withMpv { mpv in
            var flag: Int32 = paused ? 1 : 0
            mpv_set_property(mpv, "pause", MPV_FORMAT_FLAG, &flag)
        }
        playState.send(paused ? .paused : .playing)
        NowPlaying.shared.isPlaying = !paused
        if !paused { assertAudioSession() }
        updateNowPlayingProgress()
    }

    func togglePlayPause() {
        setPaused(playState.value == .playing)
    }

    /// Podcast ±15/30 s jump
    func skip(by seconds: TimeInterval) {
        let sample = playbackPosition()
        var target = max(0, sample.pos + seconds)
        // Stop short of the end rather than finish the episode
        if sample.dur > 1 { target = min(target, sample.dur - 1) }
        seek(to: target)
        updateNowPlayingProgress()
    }

    /// Podcast speed; songs have their own
    func setPodcastSpeed(_ speed: Double) {
        SettingsStore.shared.podcastPlaybackSpeed = min(3, max(0.5, speed))
        applyRate()
    }

    /// Song speed, snapped to the slider's step
    func setSongSpeed(_ speed: Double) {
        let range = Self.songSpeedRange
        // Dividing keeps steps such as 1.25 exact
        let stepsPerUnit = (1 / Self.songSpeedStep).rounded()
        let snapped = (speed * stepsPerUnit).rounded() / stepsPerUnit
        SettingsStore.shared.songPlaybackSpeed = min(range.upperBound, max(range.lowerBound, snapped))
        applySongRate()
    }

    /// Song pitch in semitones, kept apart from the speed unless they're linked
    func setSongPitch(_ semitones: Int) {
        let range = Self.songPitchRange
        SettingsStore.shared.songPitch = min(range.upperBound, max(range.lowerBound, semitones))
        applySongRate()
    }

    /// Links song pitch to speed, like a record played faster
    func setSongSpeedPitchLinked(_ linked: Bool) {
        SettingsStore.shared.songSpeedPitchLinked = linked
        applySongRate()
    }

    private func applySongRate() {
        let before = appliedRate
        applyRate()
        guard appliedRate != before else { return }
        CrossfadeController.shared.cancelFade()
    }

    /// Speed, pitch and lock-screen skip buttons for a song or an episode
    func applyContentKind() {
        let isEpisode = NowPlaying.shared.isPodcastEpisode
        applyRate()
        applyPlaybackSettings()
        let center = MPRemoteCommandCenter.shared()
        // iOS shows skip buttons instead of previous/next while these are on
        center.skipForwardCommand.isEnabled = isEpisode
        center.skipBackwardCommand.isEnabled = isEpisode
        center.changePlaybackRateCommand.isEnabled = isEpisode
    }

    /// Semitones as mpv's pitch factor
    static func pitchFactor(semitones: Double) -> Double {
        pow(2, semitones / 12)
    }

    /// The saved speed and pitch for what's playing; episodes keep their key
    private func currentRate() -> PlaybackRate {
        let settings = SettingsStore.shared
        if NowPlaying.shared.isPodcastEpisode {
            return PlaybackRate(speed: settings.podcastPlaybackSpeed, pitch: 1, pitchCorrection: true)
        }
        if settings.songSpeedPitchLinked {
            return PlaybackRate(speed: settings.songPlaybackSpeed, pitch: 1, pitchCorrection: false)
        }
        let pitch = Self.pitchFactor(semitones: Double(settings.songPitch))
        return PlaybackRate(speed: settings.songPlaybackSpeed, pitch: pitch, pitchCorrection: true)
    }

    /// Sets only what changed, so dragging a linked speed never passes through scaletempo2
    private func applyRate() {
        let rate = currentRate()
        guard rate != appliedRate else { return }
        let previous = appliedRate
        // nil until mpv starts; startMpv applies the content kind
        guard let result = withMpv({ mpv in Self.setRate(rate, over: previous, on: mpv) }) else { return }
        guard result.ok else {
            Log.player.error("Failed to set rate: \(result.readback)")
            appliedRate = nil
            return
        }
        Log.player.info("RATE \(result.readback)")
        appliedRate = rate
        playbackPitch = rate.pitch
        guard playbackSpeed != rate.speed else { return }
        playbackSpeed = rate.speed
        updateNowPlayingProgress()
    }

    /// Sets what changed and reads all three back for the log
    nonisolated private static func setRate(
        _ rate: PlaybackRate,
        over previous: PlaybackRate?,
        on mpv: OpaquePointer
    ) -> (ok: Bool, readback: String) {
        var ok = true
        if previous?.pitch != rate.pitch {
            var value = rate.pitch
            ok = mpv_set_property(mpv, "pitch", MPV_FORMAT_DOUBLE, &value) >= 0 && ok
        }
        if previous?.pitchCorrection != rate.pitchCorrection {
            let flag = rate.pitchCorrection ? "yes" : "no"
            ok = mpv_set_property_string(mpv, "audio-pitch-correction", flag) >= 0 && ok
        }
        if previous?.speed != rate.speed {
            var value = rate.speed
            ok = mpv_set_property(mpv, "speed", MPV_FORMAT_DOUBLE, &value) >= 0 && ok
        }
        let readback = ["speed", "pitch", "audio-pitch-correction"].map { name in
            guard let value = mpv_get_property_string(mpv, name) else { return "\(name)=?" }
            defer { mpv_free(value) }
            return "\(name)=\(String(cString: value))"
        }
        return (ok, readback.joined(separator: " "))
    }

    /// Speed factor that matches tempos in a crossfade, on top of the listener's speed
    func setTransitionSpeed(_ factor: Double) {
        let speed = playbackSpeed * factor
        // Linked songs play without pitch correction, but matching a tempo must not move their key
        let isLinked = appliedRate?.pitchCorrection == false
        withMpv { mpv in
            if isLinked, factor != 1 { mpv_set_property_string(mpv, "audio-pitch-correction", "yes") }
            var value = speed
            let result = mpv_set_property(mpv, "speed", MPV_FORMAT_DOUBLE, &value)
            if result < 0 { Log.player.error("Failed to set transition speed: mpv error \(result)") }
            if isLinked, factor == 1 { mpv_set_property_string(mpv, "audio-pitch-correction", "no") }
        }
    }

    /// Holds a loaded song back for a crossfade; the app still shows it as playing
    func setHeld(_ held: Bool) {
        withMpv { mpv in
            var flag: Int32 = held ? 1 : 0
            mpv_set_property(mpv, "pause", MPV_FORMAT_FLAG, &flag)
        }
    }

    /// Saved volume times the crossfade gain
    func applyPlayerVolume() {
        let vol = SettingsStore.shared.playerVolume
        setOutputVolume(vol * CrossfadeController.shared.mainVolumeFactor)
    }

    /// Reopens the audio output after the crossfade tail deactivated the session
    func restartAudioOutput() {
        assertAudioSession()
        guard playState.value == .playing else { return }
        let result = withMpv { mpv in
            ["ao-reload"].withUnsafeCArg { mpv_command(mpv, $0) }
        }
        if let result, result < 0 {
            Log.player.error("ao-reload failed: mpv error \(result)")
        }
    }

    /// Sets mpv output volume without changing the user's saved volume setting.
    /// Used by the sleep timer fade-out.
    func setOutputVolume(_ volume: Double) {
        let vol = volume.clamped01
        withMpv { mpv in
            var val = Double(vol * 100)
            mpv_set_property(mpv, "volume", MPV_FORMAT_DOUBLE, &val)
        }
    }

    func applyPlaybackSettings() {
        let settings = SettingsStore.shared
        let loudness = currentLoudnessDb
        let eqEnabled = settings.equalizerEnabled
        let eqGains = settings.equalizerGains
        // Crossfade needs the output kept open between songs
        let gapless = settings.gaplessPlayback || settings.crossfadeSeconds > 0
        let norm = settings.audioNormalization

        let chain: String = {
            var filters: [String] = []
            if eqEnabled {
                let entries = zip(equalizerFrequencies, eqGains)
                    .map { "entry(\(Self.fmt($0.0)),\(Self.fmt($0.1)))" }
                    .joined(separator: ";")
                if !entries.isEmpty {
                    filters.append("firequalizer=gain_entry=\"\(entries)\"")
                }
            }
            if norm, let loudness, loudness.isFinite {
                let gain = max(-12, min(12, -14 - loudness))
                filters.append("volume=\(Self.fmt(gain))dB")
            }
            return filters.joined(separator: ",")
        }()

        let gaplessChanged = appliedGapless != gapless
        let chainChanged = appliedAudioFilterChain != chain
        if gaplessChanged || chainChanged {
            let applied = withMpv { mpv -> (gapless: Bool, chain: Bool) in
                var gaplessOK = true
                if gaplessChanged {
                    gaplessOK = mpv_set_property_string(mpv, "gapless-audio", gapless ? "yes" : "no") >= 0
                }
                var chainOK = true
                if chainChanged {
                    let result = mpv_set_property_string(mpv, "af", chain.isEmpty ? "" : chain)
                    if result < 0 { Log.player.error("Failed to set af chain '\(chain)': mpv error \(result)") }
                    chainOK = result >= 0
                }
                return (gaplessOK, chainOK)
            }
            if let applied {
                if gaplessChanged, applied.gapless { appliedGapless = gapless }
                if chainChanged, applied.chain { appliedAudioFilterChain = chain }
            }
        }
        applyPlayerVolume()
    }

    private static func fmt(_ value: Double) -> String {
        String(format: "%.4f", value)
    }
}

// MARK: - mpv lifecycle & event loop

extension PlayerController {
    fileprivate func startMpv() {
        mpvAccessQueue.async { [weak self] in
            guard let self else { return }
            guard let mpv = mpv_create() else {
                Log.player.error("mpv_create failed")
                return
            }

            _ = setenv("MVK_CONFIG_LOG_LEVEL", "1", 1)

            mpv_request_log_messages(mpv, "warn")
            Self.applyMpvStartupOptions(mpv)

            Log.player.info("mpv initializing...")
            let initResult = mpv_initialize(mpv)
            guard initResult >= 0 else {
                let errStr = String(cString: mpv_error_string(initResult))
                Log.player.error("mpv_initialize failed: \(initResult) (\(errStr))")
                mpv_destroy(mpv)
                return
            }
            Log.player.info("mpv initialized successfully")

            Self.applyPostInitProperties(mpv)
            Self.applyObservedProperties(mpv)

            self._mpv = mpv
            Log.player.info("mpv handle published — event loop starting")

            Task { @MainActor [weak self] in
                guard let self else { return }
                // Also applies the audio filters
                self.applyContentKind()
                if let url = self.pendingURL {
                    self.pendingURL = nil
                    Log.player.info("mpv ready: loading deferred URL \(url.prefix(80))")
                    _ = self.withMpv { mpv in
                        mpv_set_property_string(mpv, "pause", "no")
                        return ["loadfile", url, "replace"].withUnsafeCArg { mpv_command(mpv, $0) }
                    }
                }
            }

            let thread = Thread { [weak self] in
                guard let self else { return }
                self.isRunning = true
                self.eventLoop(mpv)
            }
            self.eventLoopThread = thread
            thread.name = "com.686udjie.PlayerController.eventLoop"
            thread.start()
        }
    }

    nonisolated private static func applyMpvStartupOptions(_ mpv: OpaquePointer) {
        mpv_set_option_string(mpv, "vo", "null")
        mpv_set_option_string(mpv, "vid", "no")
        mpv_set_option_string(mpv, "force-window", "no")
        mpv_set_option_string(mpv, "msg-level", "all=error")

        #if targetEnvironment(simulator)
        mpv_set_option_string(mpv, "hwdec", "no")
        mpv_set_option_string(mpv, "audio-exclusive", "no")
        #else
        mpv_set_option_string(mpv, "hwdec", "videotoolbox")
        mpv_set_option_string(mpv, "audio-exclusive", "yes")
        #endif

        mpv_set_option_string(mpv, "keep-open", "no")
        mpv_set_option_string(mpv, "cache", "yes")
        mpv_set_option_string(mpv, "cache-secs", "120")
        mpv_set_option_string(mpv, "demuxer-max-bytes", "200M")
        mpv_set_option_string(mpv, "gapless-audio", "yes")
        // Keep compiled GPU shaders between video starts and launches
        // (~70 ms of SPIR-V translation on every VO init otherwise).
        if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let dir = caches.appendingPathComponent("mpv-shaders", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            mpv_set_option_string(mpv, "gpu-shader-cache-dir", dir.path)
        }
    }

    nonisolated static func applyPostInitProperties(_ mpv: OpaquePointer) {
        if let caPath = Bundle.main.path(forResource: "cacert", ofType: "pem") {
            mpv_set_property_string(mpv, "tls-ca-file", caPath)
            Log.player.info("mpv tls-ca-file set: \(caPath)")
        } else {
            Log.player.warning("mpv cacert.pem not found in main bundle")
        }
        let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15" +
            " (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
        mpv_set_property_string(mpv, "user-agent", userAgent)
        mpv_set_property_string(mpv, "video-unscaled", "no")
        mpv_set_property_string(mpv, "keepaspect", "no")
    }

    nonisolated private static func applyObservedProperties(_ mpv: OpaquePointer) {
        mpv_observe_property(mpv, 0, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(mpv, 1, "video-params/w", MPV_FORMAT_INT64)
        mpv_observe_property(mpv, 2, "video-out-params", MPV_FORMAT_NODE)
    }

    nonisolated fileprivate func eventLoop(_ mpv: OpaquePointer) {
        while isRunning {
            guard let event = mpv_wait_event(mpv, 0.2) else { continue }
            switch event.pointee.event_id {
            case MPV_EVENT_NONE:
                break
            case MPV_EVENT_LOG_MESSAGE:
                handleLogMessage(event)
            case MPV_EVENT_FILE_LOADED:
                handleFileLoaded(mpv)
            case MPV_EVENT_PROPERTY_CHANGE:
                handlePropertyChange(event)
            case MPV_EVENT_START_FILE:
                Log.player.debug("TRANSITION START_FILE")
            case MPV_EVENT_END_FILE:
                handleEndFile(event)
            case MPV_EVENT_VIDEO_RECONFIG:
                handleVideoReconfig()
            case MPV_EVENT_PLAYBACK_RESTART:
                handlePlaybackRestart()
            default:
                break
            }
        }
        mpvAccessQueue.sync { self._mpv = nil }
        mpvSlowCommandQueue.sync {}
        mpv_destroy(mpv)
    }

    nonisolated private func handleLogMessage(_ event: UnsafeMutablePointer<mpv_event>) {
        if let prop = event.pointee.data?.load(as: mpv_event_log_message.self),
           let textPtr = prop.text {
            let text = String(cString: textPtr)
            let prefix = prop.prefix.map { String(cString: $0) } ?? ""
            let level = prop.level.map { String(cString: $0) } ?? ""
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                if trimmed.range(of: "primitive restart", options: .caseInsensitive) != nil { return }
                Log.mpv.debug("[\(prefix)] [\(level)] \(trimmed)")
                if let crop = detectedCrop(from: trimmed) {
                    Task { @MainActor in self.applyDetectedCrop(crop) }
                }
            }
        }
    }

    nonisolated private func handleFileLoaded(_ mpv: OpaquePointer) {
        var pauseFlag = Int32(1)
        mpv_get_property(mpv, "pause", MPV_FORMAT_FLAG, &pauseFlag)
        if pauseFlag != 0, desiredPlaying {
            var unpause = Int32(0)
            mpv_set_property(mpv, "pause", MPV_FORMAT_FLAG, &unpause)
            mpv_get_property(mpv, "pause", MPV_FORMAT_FLAG, &pauseFlag)
        }
        let actuallyPlaying = pauseFlag == 0
        let pendingVideoId = self.pendingVideoId
        Task { @MainActor [weak self] in
            guard let self else { return }
            Log.player.debug("TRANSITION FILE_LOADED videoId=\(pendingVideoId ?? "nil") playing=\(actuallyPlaying)")
            self.playState.send(actuallyPlaying ? .playing : .paused)
            NowPlaying.shared.isPlaying = actuallyPlaying
            NowPlaying.shared.didOpenStream(videoId: pendingVideoId)
            self.currentVideoId = pendingVideoId
            self.pendingVideoId = nil
            CrossfadeController.shared.didLoadFile(videoId: pendingVideoId)
            self.assertAudioSession()
            self.setNowPlayingMetadata()
            self.applyPendingResumeIfNeeded()
            if let loadedId = pendingVideoId, self.carryOverVideoId == loadedId {
                self.carryOverVideoId = nil
                self.verifyCarriedOverVideo(videoId: loadedId)
            }
            NowPlaying.shared.continueVideoModeIfPreferred()
            self.warmVideoIfUseful()
            let checkId = pendingVideoId
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard self.currentVideoId == checkId else { return }
                self.updateNowPlayingArtwork()
                self.updateNowPlayingProgress()
            }
        }
    }

    nonisolated private func handlePropertyChange(_ event: UnsafeMutablePointer<mpv_event>) {
        guard let prop = event.pointee.data?.load(as: mpv_event_property.self),
              let namePtr = prop.name else { return }
        let name = String(cString: namePtr)

        if name == "duration", prop.format == MPV_FORMAT_DOUBLE {
            let newDur: Double = prop.data?.load(as: Double.self) ?? 0
            if newDur > 0 {
                Task { @MainActor in
                    guard !self.isLiveStream else { return }
                    NowPlaying.shared.duration = newDur
                    self.setNowPlayingMetadata()
                }
            }
        } else if name == "video-params/w", prop.format == MPV_FORMAT_INT64 {
            let width: Int64 = prop.data?.load(as: Int64.self) ?? 0
            if width > 0 {
                Task { @MainActor in
                    let ok = self.muxedActive && NowPlaying.shared.videoId == self.muxedVideoId
                    guard ok else { return }
                    // An off-screen layer (warm-up) has nothing to clear, and
                    // nextDrawable there can stall the main thread.
                    if self.hasPresentedVideo, self.isVideoLayerOnScreen { self.clearVideoLayer() }
                    // Only the flip owns the mount; background prerender must
                    // never pop the UI (ready is still recorded below).
                    if self.videoModeSwitchInFlight { NowPlaying.shared.isVideoMode = true }
                    self.hasPresentedVideo = true
                }
            }
        } else if name == "video-out-params", prop.format == MPV_FORMAT_NODE {
            Task { @MainActor in
                let ok = self.muxedActive && NowPlaying.shared.videoId == self.muxedVideoId
                guard ok else { return }
                if self.videoModeSwitchInFlight { NowPlaying.shared.isVideoMode = true }
                if !self.videoAttachInFlight { NowPlaying.shared.isVideoReady = true }
                self.hasPresentedVideo = true
            }
        }
    }

    nonisolated private func handleVideoReconfig() {
        Task { @MainActor in
            let ok = self.muxedActive && NowPlaying.shared.videoId == self.muxedVideoId
            guard ok else { return }
            if self.videoModeSwitchInFlight { NowPlaying.shared.isVideoMode = true }
            if !self.videoAttachInFlight { NowPlaying.shared.isVideoReady = true }
            self.hasPresentedVideo = true
        }
    }

    nonisolated private func handlePlaybackRestart() {
        let flipPending = self.videoFlipAwaitingRestart
        Task { @MainActor in
            guard flipPending else { return }
            let ok = self.muxedActive && NowPlaying.shared.videoId == self.muxedVideoId
            self.videoFlipAwaitingRestart = false
            guard ok else { return }
            if self.videoModeSwitchInFlight { NowPlaying.shared.isVideoMode = true }
            if !self.videoAttachInFlight { NowPlaying.shared.isVideoReady = true }
            self.hasPresentedVideo = true
        }
    }

    nonisolated private func handleEndFile(_ event: UnsafeMutablePointer<mpv_event>) {
        guard let data = event.pointee.data else { return }
        let endFile = data.load(as: mpv_event_end_file.self)
        let reason = endFile.reason
        let isEof = reason == MPV_END_FILE_REASON_EOF
        let isError = reason == MPV_END_FILE_REASON_ERROR
        // A file that fails to open ends before FILE_LOADED, so the error is the pending song's
        let failedToOpenId = isError ? self.pendingVideoId : nil
        let stoppedVideoId = failedToOpenId ?? self.currentVideoId
        Task { @MainActor [weak self] in
            guard let self else { return }
            let videoId = stoppedVideoId
            Log.player.debug(
                "TRANSITION END_FILE reason=\(reason.rawValue) isEof=\(isEof) isError=\(isError) stoppedVideoId=\(videoId ?? "nil")"
            )
            // mpv reports a dropped connection as the end of the file too
            let hasFailed = isError || (isEof && NowPlaying.shared.isCutOff(videoId: videoId))
            if hasFailed, videoId != nil {
                Task { await PlaybackStateService.shared.stopTracking() }
            }
            if hasFailed {
                self.currentVideoId = nil
                if let failedToOpenId, self.pendingVideoId == failedToOpenId { self.pendingVideoId = nil }
                self.playState.send(.stopped)
                NowPlaying.shared.stopped(videoId: videoId, isEof: false)
            } else if isEof {
                self.playState.send(.stopped)
                NowPlaying.shared.stopped(videoId: videoId, isEof: true)
            } else {
                Log.player.debug("END_FILE non-EOF ignored for auto-advance")
            }
        }
    }
}

// MARK: - Video mode

extension PlayerController {
    func setVideoMode() {
        // No real video (e.g. art-track): stay in the big player, do nothing.
        guard NowPlaying.shared.hasVideo else { return }
        guard let videoId = NowPlaying.shared.videoId else { return }
        NowPlaying.shared.prefersVideoMode = true
        // The flip takes the warm-up's video over: it stays for the song.
        let wasWarm = warmVideoId == videoId
        let warmAttaching = videoAttachTask != nil && videoAttachTaskId == videoId
        warmVideoId = nil
        if muxedActive {
            if wasWarm, muxedVideoId == videoId, warmAttaching || !videoInSync() {
                revealUnsyncedVideo(videoId: videoId)
                return
            }
            NowPlaying.shared.isVideoMode = true
            NowPlaying.shared.isVideoReady = true
            prefetchNextVideo()
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard NowPlaying.shared.videoId == videoId,
                      NowPlaying.shared.isVideoMode else { return }
                guard self.videoLayerDrifted() else { return }
                NowPlaying.shared.isVideoReady = false
                self.setVideoTrack()
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard NowPlaying.shared.videoId == videoId,
                      NowPlaying.shared.isVideoMode,
                      !NowPlaying.shared.isVideoReady else { return }
                NowPlaying.shared.isVideoReady = true
            }
            return
        }
        guard !videoModeSwitchInFlight else { return }
        videoModeSwitchInFlight = true
        videoModeSwitchVideoId = videoId
        NowPlaying.shared.isVideoMode = true
        NowPlaying.shared.isVideoReady = false
        Task {
            defer {
                if videoModeSwitchVideoId == videoId {
                    videoModeSwitchInFlight = false
                    videoModeSwitchVideoId = nil
                }
            }
            // Let the stage mount first so the VO starts at its final size
            // (a stage that is already up skips this).
            for _ in 0..<20 where !isVideoLayerOnScreen {
                try? await Task.sleep(nanoseconds: 16_000_000)
            }
            guard NowPlaying.shared.videoId == videoId else { return }
            do {
                guard await ensureVideoAttached(videoId: videoId) else {
                    throw StreamError.noSuitableFormat
                }
                // The attach returns once the synced frame is on screen, so
                // the artwork can cross-fade straight to it.
                guard NowPlaying.shared.videoId == videoId, NowPlaying.shared.isVideoMode else { return }
                Log.player.debug("TRANSITION video flipped videoId=\(videoId)")
                NowPlaying.shared.isVideoReady = true
                prefetchNextVideo()
                return
            } catch {
                Log.player.debug("video attach failed, falling back to EDL replace: \(error)")
            }
            do {
                videoFlipAwaitingRestart = false
                let resumeAt = currentTime
                let url: String
                if let loaded = loadedMuxedURL {
                    url = loaded
                } else {
                    url = try await PlaybackManager.shared.resolveMuxedURL(videoId: videoId)
                    guard NowPlaying.shared.videoId == videoId else { return }
                    loadedMuxedURL = url
                }
                guard NowPlaying.shared.videoId == videoId else { return }
                setVideoTrack()
                Log.player.debug("TRANSITION entering video mode videoId=\(videoId) url=\(url.prefix(80))")
                muxedVideoId = videoId
                pendingVideoId = videoId
                loadFileReplacing(url, startAt: resumeAt)
                muxedActive = true
            } catch {
                Log.player.error("setVideoMode failed: \(error)")
                NowPlaying.shared.isVideoMode = false
                NowPlaying.shared.isVideoReady = false
            }
        }
    }

    func ensureVideoAttached(videoId: String, background: Bool = false) async -> Bool {
        if muxedActive, muxedVideoId == videoId { return true }
        if let task = videoAttachTask, videoAttachTaskId == videoId {
            return await task.value
        }
        let task = Task<Bool, Never> { [weak self] in
            guard let self else { return false }
            return await self.attachVideoTrack(videoId: videoId, background: background)
        }
        videoAttachTask = task
        videoAttachTaskId = videoId
        let result = await task.value
        if videoAttachTaskId == videoId {
            videoAttachTask = nil
            videoAttachTaskId = nil
        }
        return result
    }

    /// `background`: a warm-up. It never pauses the music to sync (refresh
    /// only, however long the decoder takes) unless a flip starts waiting on
    /// it, which switches it to the flip's rules.
    private func attachVideoTrack(videoId: String, background: Bool = false) async -> Bool {
        videoAttachCount += 1
        defer { videoAttachCount -= 1 }
        let flipWaiting = { self.videoModeSwitchInFlight && self.videoModeSwitchVideoId == videoId }
        do {
            // vo/wid persist across files, so the VO only needs (re)pointing
            // at the layer the first time or after the layer was resized.
            if !voConfigured || videoLayerDrifted() {
                setVideoTrack()
            }
            let videoURL: String
            if let preloaded = loadedVideoOnlyURL {
                videoURL = preloaded
            } else {
                videoURL = try await videoOnlyURL(for: videoId)
                guard NowPlaying.shared.videoId == videoId else { return false }
                loadedVideoOnlyURL = videoURL
            }
            guard NowPlaying.shared.videoId == videoId else { return false }
            // Opens the stream over the network: keep it off the main thread.
            let addResult = await trackCommand(
                ["video-add", videoURL, "select"], onFile: mpvStringProperty("path")
            ) ?? -1
            guard addResult == 0 else { throw StreamError.noSuitableFormat }
            guard await waitForVideoTrack(videoId: videoId) else { throw StreamError.noSuitableFormat }
            guard NowPlaying.shared.videoId == videoId else { return false }
            muxedVideoId = videoId
            muxedActive = true
            voInitDrawableSize = videoLayer.drawableSize
            // The added track starts reading at 0. Re-selecting it makes mpv
            // seek just that track to the playback position while the music
            // keeps playing; a global seek silences the audio until the video
            // has caught up.
            if background, !flipWaiting() {
                // Warm-up: the listener is only hearing the song, so never
                // pause it. The decoder catches up as fast as it can.
                if await resyncVideoTrack(videoId: videoId, background: true) { return true }
                guard NowPlaying.shared.videoId == videoId else { return false }
                if !flipWaiting() { return true }
                // A flip started waiting while the warm-up synced: finish the
                // flip's way (a seek when decoding in software).
            }
            if await resyncVideoTrack(videoId: videoId) { return true }
            guard NowPlaying.shared.videoId == videoId else { return false }
            // Fallback: seek audio and video together (audio pauses briefly).
            guard await seekVideoIntoSync(videoId: videoId) else { throw StreamError.noSuitableFormat }
            return NowPlaying.shared.videoId == videoId
        } catch {
            videoFlipAwaitingRestart = false
            Log.player.debug("video attach failed videoId=\(videoId): \(error)")
            return false
        }
    }

    /// Deselects and reselects the just-added video track: mpv then
    /// "refresh seeks" that track alone to the current position (audio is
    /// untouched) and the picture joins in sync. Waits for the first frame.
    /// Returns false if no in-sync frame arrives, so the caller falls back to
    /// a seek.
    ///
    /// Hardware decoding only. The refreshed track decodes from the previous
    /// keyframe while playback keeps moving, so it needs a decoder much faster
    /// than realtime. Software decoding (the simulator, or a codec the device
    /// can't decode in hardware) can trail for seconds; a seek's fixed target
    /// is faster there, even though the music pauses for it.
    ///
    /// `background` (warm-up): any decoder, with a long budget, since nobody
    /// is watching yet and the alternative would pause the music. It gives up
    /// early only when a flip starts waiting and decoding is in software.
    private func resyncVideoTrack(videoId: String, background: Bool = false) async -> Bool {
        if !background {
            guard let configured = mpvStringProperty("hwdec"), configured != "no" else { return false }
        }
        let flipWaiting = { self.videoModeSwitchInFlight && self.videoModeSwitchVideoId == videoId }
        let trackId: Int64 = withMpv { mpv in
            var id = Int64(0)
            mpv_get_property(mpv, "vid", MPV_FORMAT_INT64, &id)
            return id
        } ?? 0
        guard trackId > 0 else { return false }
        // mpv skips the refresh seek for a video track whose demuxer hasn't
        // read a packet yet (demux.c refresh_track), and the track then
        // decodes from 0 and drops frames until it catches up with the audio.
        // The first decoded frame proves the read started. video-params
        // can't tell: it falls back to the codec size.
        var readStarted = false
        for _ in 0..<(background ? 400 : 150) {
            guard NowPlaying.shared.videoId == videoId else { return false }
            if decodedVideoWidth() > 0 {
                readStarted = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        guard readStarted else { return false }
        let decoder = mpvStringProperty("hwdec-current") ?? ""
        let softwareDecoding = decoder.isEmpty || decoder == "no"
        guard background || !softwareDecoding else { return false }
        // Re-selecting rebuilds the decoder and VO: keep it off the main thread.
        _ = await withMpvAsync { mpv in
            mpv_set_property_string(mpv, "vid", "no")
            var id = trackId
            mpv_set_property(mpv, "vid", MPV_FORMAT_INT64, &id)
        }
        // Covers the range request for the new position plus the catch-up;
        // past it, stop waiting and seek.
        for _ in 0..<(background ? 480 : 60) {
            guard NowPlaying.shared.videoId == videoId else { return false }
            if background, softwareDecoding, flipWaiting() { return false }
            let configured: Bool = withMpv { mpv in
                var flag = Int32(0)
                mpv_get_property(mpv, "vo-configured", MPV_FORMAT_FLAG, &flag)
                return flag != 0
            } ?? false
            if configured { return abs(avsyncSeconds()) < 0.5 }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return false
    }

    /// Seeks audio and video together to the playback position and waits
    /// for mpv's restart. The picture is then in sync, but the music pauses
    /// until the decoder has reached the position.
    private func seekVideoIntoSync(videoId: String) async -> Bool {
        guard NowPlaying.shared.videoId == videoId, muxedVideoId == videoId else { return false }
        let seekAt = currentTime
        videoFlipAwaitingRestart = true
        let seekResult = withMpv { mpv in
            ["seek", String(seekAt), "absolute"].withUnsafeCArg { mpv_command(mpv, $0) }
        } ?? -1
        guard seekResult == 0 else {
            videoFlipAwaitingRestart = false
            return false
        }
        _ = await waitForFlipRestart(videoId: videoId)
        videoFlipAwaitingRestart = false
        return true
    }

    /// The VO is showing video within 0.25 s of the audio.
    private func videoInSync() -> Bool {
        withMpv { mpv in
            var flag = Int32(0)
            mpv_get_property(mpv, "vo-configured", MPV_FORMAT_FLAG, &flag)
            guard flag != 0 else { return false }
            var drift = Double(0)
            guard mpv_get_property(mpv, "avsync", MPV_FORMAT_DOUBLE, &drift) >= 0 else { return false }
            return abs(drift) < 0.25
        } ?? false
    }

    /// A flip onto a warm-up that isn't in sync yet (still attaching, or the
    /// decoder still catching up): the stage shows the artwork while the
    /// sync finishes the flip's way, so it can take a seek.
    private func revealUnsyncedVideo(videoId: String) {
        videoModeSwitchInFlight = true
        videoModeSwitchVideoId = videoId
        NowPlaying.shared.isVideoMode = true
        NowPlaying.shared.isVideoReady = false
        Task {
            defer {
                if videoModeSwitchVideoId == videoId {
                    videoModeSwitchInFlight = false
                    videoModeSwitchVideoId = nil
                }
            }
            if let task = videoAttachTask, videoAttachTaskId == videoId {
                _ = await task.value
            }
            guard NowPlaying.shared.videoId == videoId, NowPlaying.shared.isVideoMode else { return }
            // The warm-up failed: attach now.
            if !(muxedActive && muxedVideoId == videoId) {
                guard await ensureVideoAttached(videoId: videoId) else {
                    NowPlaying.shared.isVideoMode = false
                    return
                }
            }
            videoAttachCount += 1
            defer { videoAttachCount -= 1 }
            if !videoInSync() {
                let decoder = mpvStringProperty("hwdec-current") ?? ""
                if !decoder.isEmpty, decoder != "no" {
                    for _ in 0..<60 where !videoInSync() {
                        try? await Task.sleep(nanoseconds: 25_000_000)
                    }
                }
                guard NowPlaying.shared.videoId == videoId, NowPlaying.shared.isVideoMode else { return }
                if !videoInSync() {
                    _ = await seekVideoIntoSync(videoId: videoId)
                }
            }
            guard NowPlaying.shared.videoId == videoId, NowPlaying.shared.isVideoMode else { return }
            NowPlaying.shared.isVideoReady = true
            prefetchNextVideo()
        }
    }

    // MARK: Warm-up

    /// Attaches the current song's video in the background while the full
    /// player shows the artwork, so the first flip is a reveal instead of a
    /// stream open, seek and decoder catch-up. Only while the full player is
    /// up, where the flip lives, and not in Low Power Mode, Low Data Mode or
    /// on cellular. Dropped again when the player closes without a flip
    /// (`coolWarmVideo`).
    func warmVideoIfUseful() {
        let np = NowPlaying.shared
        guard !CastController.shared.isCasting, let videoId = np.videoId, np.isFullPlayerVisible, !np.isVideoMode, !np.prefersVideoMode,
              np.hasVideo, np.videoAvailabilityVideoId == videoId else { return }
        // The audio file must be loaded: a video track joins a loaded file.
        // (currentVideoId alone can't tell when the queue repeats a song.)
        guard currentVideoId == videoId, pendingVideoId == nil else { return }
        guard !muxedActive, !videoModeSwitchInFlight, videoAttachTask == nil, carryOverVideoId == nil,
              warmVideoId == nil, VideoWarmPolicy.shared.allowsWarmUp else { return }
        warmVideoId = videoId
        if !isVideoLayerOnScreen { presizeVideoLayerForExpectedFrame() }
        Task {
            let ok = await ensureVideoAttached(videoId: videoId, background: true)
            if !ok, warmVideoId == videoId { warmVideoId = nil }
            coolWarmVideo()
        }
    }

    /// Drops a warm-up's video once the full player has closed without a
    /// flip, so no video streams that nobody can see.
    func coolWarmVideo() {
        guard let videoId = warmVideoId else { return }
        let np = NowPlaying.shared
        guard !np.isFullPlayerVisible, !np.isVideoMode, !videoModeSwitchInFlight else { return }
        // An attach in flight finishes first and calls back here.
        guard !(videoAttachTask != nil && videoAttachTaskId == videoId) else { return }
        warmVideoId = nil
        guard muxedActive, muxedVideoId == videoId else { return }
        muxedActive = false
        muxedVideoId = nil
        np.isVideoReady = false
        let trackId: Int64 = withMpv { mpv in
            var id = Int64(0)
            mpv_get_property(mpv, "vid", MPV_FORMAT_INT64, &id)
            return id
        } ?? 0
        guard trackId > 0 else { return }
        let path = mpvStringProperty("path")
        Task {
            _ = await trackCommand(["video-remove", String(trackId)], onFile: path)
        }
    }

    private func trackCommand(_ args: [String], onFile path: String?) async -> Int32? {
        guard let path else { return nil }
        return await withMpvAsync { mpv -> Int32? in
            guard let current = mpv_get_property_string(mpv, "path") else { return nil }
            defer { mpv_free(current) }
            guard String(cString: current) == path else { return nil }
            return args.withUnsafeCArg { mpv_command(mpv, $0) }
        } ?? nil
    }

    private func mpvStringProperty(_ name: String) -> String? {
        withMpv { mpv in
            guard let value = mpv_get_property_string(mpv, name) else { return nil }
            defer { mpv_free(value) }
            return String(cString: value)
        } ?? nil
    }

    /// Width of the last frame the video decoder produced; 0 before the first.
    private func decodedVideoWidth() -> Int64 {
        withMpv { mpv in
            var w = Int64(0)
            guard mpv_get_property(mpv, "video-dec-params/w", MPV_FORMAT_INT64, &w) >= 0 else { return 0 }
            return w
        } ?? 0
    }

    private func avsyncSeconds() -> Double {
        withMpv { mpv in
            var value = Double(0)
            mpv_get_property(mpv, "avsync", MPV_FORMAT_DOUBLE, &value)
            return value
        } ?? 0
    }

    // Short polls: these gate the picture, so 100 ms steps added up to
    // ~200 ms of dead time per switch. The overall timeouts are unchanged.
    private func waitForVideoTrack(videoId: String) async -> Bool {
        for _ in 0..<240 {
            guard NowPlaying.shared.videoId == videoId else { return false }
            if videoParamsWidth() > 0 { return true }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return false
    }

    private func waitForFlipRestart(videoId: String) async -> Bool {
        for _ in 0..<200 {
            guard NowPlaying.shared.videoId == videoId else { return false }
            if !videoFlipAwaitingRestart { return true }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return false
    }

    private func videoParamsWidth() -> Int64 {
        withMpv { mpv in
            var w = Int64(0)
            mpv_get_property(mpv, "video-params/w", MPV_FORMAT_INT64, &w)
            return w
        } ?? 0
    }

    private var isVideoLayerOnScreen: Bool {
        (videoLayer.superlayer?.delegate as? UIView)?.window != nil
    }

    func preloadVideoURL() {
        guard let videoId = NowPlaying.shared.videoId else { return }
        guard !isVideoPrerendered(videoId: videoId) else { return }
        Task {
            if loadedVideoOnlyURL == nil {
                do {
                    let url = try await videoOnlyURL(for: videoId)
                    guard NowPlaying.shared.videoId == videoId, loadedVideoOnlyURL == nil else { return }
                    loadedVideoOnlyURL = url
                } catch {
                    Log.player.error("Video preload failed: \(error)")
                    return
                }
            }
        }
    }

    /// One resolve per track, shared by preload, attach and prefetch.
    private func videoOnlyURL(for videoId: String) async throws -> String {
        if let saved = DownloadManager.shared.videoURL(for: videoId) { return saved.absoluteString }
        if let hit = videoOnlyURLCache[videoId], Date().timeIntervalSince(hit.at) < 3600 {
            return hit.url
        }
        if let task = videoOnlyURLTasks[videoId] {
            return try await task.value
        }
        let task = Task { try await PlaybackManager.shared.resolveVideoOnlyURL(videoId: videoId) }
        videoOnlyURLTasks[videoId] = task
        defer { videoOnlyURLTasks[videoId] = nil }
        let url = try await task.value
        if videoOnlyURLCache.count >= 16 {
            videoOnlyURLCache = videoOnlyURLCache.filter { Date().timeIntervalSince($0.value.at) < 3600 }
            if videoOnlyURLCache.count >= 16 { videoOnlyURLCache.removeAll() }
        }
        videoOnlyURLCache[videoId] = (url, Date())
        return url
    }

    /// Video mode only: resolves the next track's verdict and video stream
    /// while this one plays, so the next track can start with its picture
    /// attached (see `play`) and its verdict is a cache hit.
    private func prefetchNextVideo() {
        let np = NowPlaying.shared
        guard np.prefersVideoMode, np.hasNext else { return }
        let next = np.queueSongs[np.queueIndex + 1]
        // A downloaded song plays from its files, with or without a saved video
        guard videoOnlyURLCache[next.videoId] == nil, videoOnlyURLTasks[next.videoId] == nil,
              !DownloadManager.shared.isDownloaded(videoId: next.videoId) else { return }
        Task {
            guard let result = try? await PlaybackManager.shared.resolve(videoId: next.videoId) else { return }
            let hasVideo = await VideoAvailability.shared.hasVideo(
                videoId: next.videoId, rowType: next.musicVideoType, result: result, using: InnerTubeClient.tropShared
            )
            guard hasVideo, NowPlaying.shared.prefersVideoMode else { return }
            _ = try? await videoOnlyURL(for: next.videoId)
        }
    }

    /// The prefetched video URL to load alongside `videoId`'s audio, when
    /// video mode is carrying over onto a visible player with a ready VO.
    private func carryOverVideoURL(videoId: String) -> String? {
        let np = NowPlaying.shared
        guard np.prefersVideoMode, np.isFullPlayerVisible, voConfigured, !videoLayerDrifted() else { return nil }
        guard let hit = videoOnlyURLCache[videoId], Date().timeIntervalSince(hit.at) < 3600 else { return nil }
        return hit.url
    }

    /// Safety net for a carried-over video: if no frame size shows up
    /// (expired URL, open failure), fall back to a normal attach.
    private func verifyCarriedOverVideo(videoId: String) {
        Task {
            for _ in 0..<120 {
                guard NowPlaying.shared.videoId == videoId, muxedVideoId == videoId else { return }
                if videoParamsWidth() > 0 {
                    prefetchNextVideo()
                    return
                }
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
            guard NowPlaying.shared.videoId == videoId, muxedVideoId == videoId else { return }
            videoOnlyURLCache[videoId] = nil
            loadedVideoOnlyURL = nil
            muxedActive = false
            muxedVideoId = nil
            NowPlaying.shared.continueVideoModeIfPreferred()
        }
    }

    /// Attaches the current track's video when video mode carries over and
    /// nothing is attached yet; a video track can only join a loaded file.
    func attachPreferredVideo(videoId: String) {
        guard currentVideoId == videoId, !muxedActive, !videoModeSwitchInFlight else { return }
        setVideoMode()
    }

    private func isVideoPrerendered(videoId: String) -> Bool {
        loadedVideoOnlyURL != nil && voWarmedVideoId == videoId
            && muxedActive && muxedVideoId == videoId
    }

    func handleVideoStreamFailure() {
        guard muxedActive || videoModeSwitchInFlight else { return }
        if let id = muxedVideoId ?? videoModeSwitchVideoId { videoOnlyURLCache[id] = nil }
        loadedMuxedURL = nil
        loadedVideoOnlyURL = nil
        voWarmedVideoId = nil
        muxedActive = false
        muxedVideoId = nil
        videoModeSwitchInFlight = false
        videoModeSwitchVideoId = nil
        videoFlipAwaitingRestart = false
        carryOverVideoId = nil
        warmVideoId = nil
        NowPlaying.shared.isVideoMode = false
        NowPlaying.shared.isVideoReady = false
    }

    private func setVideoTrack() {
        lastDetectedCrop = nil
        detectedCropRepeatCount = 0
        if videoLayer.superlayer == nil {
            presizeVideoLayerForExpectedFrame()
        }
        voInitDrawableSize = videoLayer.drawableSize
        let wid: Int64 = unsafeBitCast(videoLayer, to: Int64.self)
        withMpv { mpv in
            mpv_set_property_string(mpv, "vo", "null")
            mpv_set_property_string(mpv, "vo", "gpu-next")
            mpv_set_property_string(mpv, "gpu-api", "vulkan")
            mpv_set_property_string(mpv, "gpu-context", "moltenvk")
            var widCopy = wid
            mpv_set_property(mpv, "wid", MPV_FORMAT_INT64, &widCopy)
            mpv_set_property_string(mpv, "vid", "auto")
        }
        voConfigured = true
        setVideoCrop(.none)
    }

    private func presizeVideoLayerForExpectedFrame() {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
        guard let window = windows.first(where: { $0.isKeyWindow }) ?? windows.first else { return }
        // The video stage spans the full width at 16:9 (FullPlayerView), so
        // a VO started off screen keeps its size once the stage mounts.
        let width = window.bounds.width
        guard width > 0 else { return }
        let height = width * 9 / 16
        let scale = window.screen.nativeScale > 0 ? window.screen.nativeScale : 3
        videoLayer.frame = CGRect(x: 0, y: 0, width: width, height: height)
        videoLayer.contentsScale = scale
        videoLayer.drawableSize = CGSize(width: (width * scale).rounded(), height: (height * scale).rounded())
    }

    func videoLayerDrifted() -> Bool {
        let baseline = voInitDrawableSize
        guard baseline.width > 0, baseline.height > 0 else { return false }
        let current = videoLayer.drawableSize
        return abs(current.width - baseline.width) > 2 || abs(current.height - baseline.height) > 2
    }

    func refreshVideoGeometryIfNeeded() {
        guard muxedActive || hasPresentedVideo else { return }
        guard videoLayerDrifted() else { return }
        guard Date().timeIntervalSince(lastGeometryRefreshAt) > 0.5 else { return }
        lastGeometryRefreshAt = Date()
        Log.player.debug("TRANSITION video VO restart for geometry")
        setVideoTrack()
    }

    nonisolated private func detectedCrop(from log: String) -> DetectedCrop? {
        guard let marker = log.range(of: "crop=") else { return nil }
        let values = log[marker.upperBound...]
            .split(whereSeparator: { $0 == Character(":") || $0 == Character(" ") || $0 == Character("\n") })
            .prefix(4)
            .compactMap { Int($0) }
        guard values.count == 4 else { return nil }
        return DetectedCrop(width: values[0], height: values[1], x: values[2], y: values[3])
    }

    private func applyDetectedCrop(_ crop: DetectedCrop) {
        guard crop.width > 0, crop.height > 0 else { return }
        let signature = "\(crop.width)x\(crop.height)+\(crop.x)+\(crop.y)"
        if lastDetectedCrop == signature {
            detectedCropRepeatCount += 1
        } else {
            lastDetectedCrop = signature
            detectedCropRepeatCount = 1
        }
        guard detectedCropRepeatCount >= 2 else { return }
        _ = withMpv { mpv in
            mpv_set_property_string(mpv, "video-crop", signature)
        }
    }

    enum VideoCropMode { case none, square }

    private struct VideoDims: Sendable {
        var width: Int64
        var height: Int64
        var hasVid: Bool
    }

    private func setVideoCrop(_ mode: VideoCropMode) {
        switch mode {
        case .none:
            _ = withMpv { mpv in
                mpv_set_property_string(mpv, "video-crop", "")
            }
        case .square:
            let dims: VideoDims = withMpv { mpv in
                var w = Int64(0), h = Int64(0)
                mpv_get_property(mpv, "video-params/w", MPV_FORMAT_INT64, &w)
                mpv_get_property(mpv, "video-params/h", MPV_FORMAT_INT64, &h)
                var vid: UnsafeMutablePointer<CChar>?
                defer { if let vid { mpv_free(vid) } }
                let hasVid = mpv_get_property(mpv, "vid", MPV_FORMAT_STRING, &vid) == 0
                    && vid.map { String(cString: $0) != "no" } ?? false
                return VideoDims(width: w, height: h, hasVid: hasVid)
            } ?? VideoDims(width: 0, height: 0, hasVid: false)
            if dims.width > 0, dims.height > 0 {
                let side = min(dims.width, dims.height)
                _ = withMpv { mpv in
                    mpv_set_property_string(mpv, "video-crop", "\(side)x\(side)")
                }
            } else if dims.hasVid {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    self.setVideoCrop(.square)
                }
            }
        }
    }

    private func loadFileReplacing(_ url: String, startAt: TimeInterval = 0) {
        pendingResumeAt = startAt
        Log.player.debug("TRANSITION loadFileReplacing startAt=\(startAt) url=\(url.prefix(80))")
        withMpv { mpv in
            let args = ["loadfile", url, "replace"]
            _ = args.withUnsafeCArg { mpv_command(mpv, $0) }
        }
    }
}

// MARK: - Audio session / interruption handling

extension PlayerController {
    func assertAudioSession() {
        guard !SongListener.isOn else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            if session.category != .playback || session.mode != .default {
                try session.setCategory(.playback, mode: .default, policy: .longFormAudio)
            }
            try session.setActive(true)
        } catch {
            Log.player.error("Failed to assert audio session: \(error)")
        }
    }

    private func observeInterruptions() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInterruption),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteChange),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
    }

    @objc private func handleInterruption(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }

        switch type {
        case .began:
            Log.player.info("AUDIO_INTERRUPTION began")
            wasPlayingBeforeInterruption = desiredPlaying || playState.value == .playing
            if playState.value == .playing {
                Task { @MainActor in
                    self.setPaused(true)
                    self.desiredPlaying = self.wasPlayingBeforeInterruption
                }
            }
        case .ended:
            let optionsValue = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
            let shouldResume = options.contains(.shouldResume) || wasPlayingBeforeInterruption
            Log.player.info("AUDIO_INTERRUPTION ended")
            Task { @MainActor in
                guard shouldResume else { return }
                self.assertAudioSession()
                if self.playState.value != .playing {
                    self.setPaused(false)
                }
                self.wasPlayingBeforeInterruption = false
            }
        @unknown default:
            break
        }
    }

    private func observeAudioSessionReset() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioSessionReset),
            name: AVAudioSession.mediaServicesWereResetNotification,
            object: nil
        )
    }

    @objc private func handleAudioSessionReset() {
        Log.player.notice("AUDIO_SESSION reset")
        Task { @MainActor in
            self.assertAudioSession()
            self.setNowPlayingMetadata()
            if self.desiredPlaying, self.playState.value != .playing {
                self.setPaused(false)
            }
        }
    }

    @objc private func handleRouteChange(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let reasonValue = userInfo[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else { return }

        Log.player.info("ROUTE_CHANGE reason=\(reason.rawValue)")
        if reason == .oldDeviceUnavailable, playState.value == .playing {
            Task { @MainActor in togglePlayPause() }
        }
    }
}

// MARK: - Now Playing info / lock-screen

extension PlayerController {
    func setNowPlayingMetadata() {
        assertAudioSession()
        let np = NowPlaying.shared
        nowPlayingInfo.removeAll()

        let liveDur: Double = isLiveStream ? 0 : (withMpv { mpv in
            var val = Double(0)
            mpv_get_property(mpv, "duration", MPV_FORMAT_DOUBLE, &val)
            return val
        } ?? 0)
        let duration = liveDur > 0 ? liveDur : np.duration
        if duration > 0 { np.duration = duration }

        let livePos = withMpv { mpv in
            var val = Double(0)
            mpv_get_property(mpv, "time-pos", MPV_FORMAT_DOUBLE, &val)
            return val
        } ?? 0
        let elapsed = livePos > 0 ? livePos : np.currentTime

        nowPlayingInfo[MPMediaItemPropertyTitle] = np.title
        nowPlayingInfo[MPMediaItemPropertyArtist] = np.artist
        nowPlayingInfo[MPMediaItemPropertyAlbumTitle] = np.albumTitle
        nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = np.isPlaying ? playbackSpeed : 0
        nowPlayingInfo[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.audio.rawValue
        nowPlayingInfo[MPNowPlayingInfoPropertyDefaultPlaybackRate] = 1
        if duration > 0 { nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] = duration }
        nowPlayingInfo[MPNowPlayingInfoPropertyIsLiveStream] = isLiveStream
        nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackQueueIndex] = np.queueIndex
        nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackQueueCount] = np.queueSongs.count
        if let image = np.thumbnailUIImage {
            nowPlayingInfo[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
        MPNowPlayingInfoCenter.default().playbackState = np.isPlaying ? .playing : .paused
        lastPublishedProgress = PublishedProgress(
            elapsed: elapsed,
            at: Date(),
            rate: np.isPlaying ? playbackSpeed : 0,
            duration: duration,
            queueIndex: np.queueIndex,
            queueCount: np.queueSongs.count
        )
        Log.player.info(
            "NOW_PLAYING_PUBLISH title='\(np.title)' artist='\(np.artist)' " +
            "duration=\(duration) rate=\(nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] ?? 0) " +
            "artwork=\(np.thumbnailUIImage != nil) keys=\(nowPlayingInfo.keys.count)"
        )
    }

    func updateNowPlayingArtwork() {
        let np = NowPlaying.shared
        if let image = np.thumbnailUIImage {
            nowPlayingInfo[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
        // The stored elapsed time is from the last progress publish:
        // republish with the live position so the lock screen doesn't jump
        // back (and the progress snapshot matches what it shows).
        let sample = playbackPosition()
        if sample.dur > 0 {
            updateNowPlayingProgress(sample: sample)
        } else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
        }
    }

    func updateNowPlayingProgress(sample: (pos: TimeInterval, dur: TimeInterval)? = nil, force: Bool = true) {
        var props = sample ?? playbackPosition()
        guard props.dur > 0 else { return }
        let np = NowPlaying.shared

        if let seek = pendingSeek {
            if abs(props.pos - seek.target) > 1, Date() < seek.deadline {
                props.pos = seek.target
            } else {
                pendingSeek = nil
            }
        }

        np.duration = props.dur
        np.currentTime = props.pos

        let rate: Double = np.isPlaying ? playbackSpeed : 0
        let now = Date()
        if !force, let last = lastPublishedProgress,
           last.rate == rate,
           abs(last.duration - props.dur) < 0.5,
           last.queueIndex == np.queueIndex,
           last.queueCount == np.queueSongs.count {
            let expected = last.elapsed + now.timeIntervalSince(last.at) * last.rate
            if abs(expected - props.pos) < 1 { return }
        }

        var info = nowPlayingInfo
        info[MPMediaItemPropertyPlaybackDuration] = props.dur
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = props.pos
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = np.queueIndex
        info[MPNowPlayingInfoPropertyPlaybackQueueCount] = np.queueSongs.count
        nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = np.isPlaying ? .playing : .paused
        lastPublishedProgress = PublishedProgress(
            elapsed: props.pos,
            at: now,
            rate: rate,
            duration: props.dur,
            queueIndex: np.queueIndex,
            queueCount: np.queueSongs.count
        )
    }
}

// MARK: - Remote commands

extension PlayerController {
    nonisolated static func registerRemoteControlSupport() {
        MainActor.assumeIsolated {
            UIApplication.shared.beginReceivingRemoteControlEvents()
            Log.player.info("REMOTE_COMMANDS launch-time beginReceivingRemoteControlEvents")
        }
    }

    fileprivate func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.removeTarget(nil)
        center.pauseCommand.removeTarget(nil)
        center.togglePlayPauseCommand.removeTarget(nil)
        center.nextTrackCommand.removeTarget(nil)
        center.previousTrackCommand.removeTarget(nil)
        center.changePlaybackPositionCommand.removeTarget(nil)
        center.skipForwardCommand.removeTarget(nil)
        center.skipBackwardCommand.removeTarget(nil)
        center.changePlaybackRateCommand.removeTarget(nil)

        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            Log.player.info("REMOTE_COMMAND play fired")
            Task { @MainActor [weak self] in self?.setPaused(false) }
            return .success
        }

        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            Log.player.info("REMOTE_COMMAND pause fired")
            Task { @MainActor [weak self] in self?.setPaused(true) }
            return .success
        }

        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Log.player.info("REMOTE_COMMAND togglePlayPause fired")
            Task { @MainActor [weak self] in self?.togglePlayPause() }
            return .success
        }

        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { _ in
            Log.player.info("REMOTE_COMMAND next fired")
            Task { @MainActor in NowPlaying.shared.playNext() }
            return .success
        }

        center.previousTrackCommand.isEnabled = true
        center.previousTrackCommand.addTarget { _ in
            Log.player.info("REMOTE_COMMAND previous fired")
            Task { @MainActor in NowPlaying.shared.playPrevious() }
            return .success
        }

        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = event.positionTime
            Log.player.info("REMOTE_COMMAND seek fired to=\(position)")
            Task { @MainActor [weak self] in
                self?.seek(to: position)
                self?.updateNowPlayingProgress()
            }
            return .success
        }

        // Podcast-only; `applyContentKind` turns them on per track
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: Self.skipForwardSeconds)]
        center.skipForwardCommand.isEnabled = false
        center.skipForwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? Self.skipForwardSeconds
            Log.player.info("REMOTE_COMMAND skipForward fired by=\(interval)")
            Task { @MainActor [weak self] in self?.skip(by: interval) }
            return .success
        }

        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: Self.skipBackwardSeconds)]
        center.skipBackwardCommand.isEnabled = false
        center.skipBackwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? Self.skipBackwardSeconds
            Log.player.info("REMOTE_COMMAND skipBackward fired by=\(interval)")
            Task { @MainActor [weak self] in self?.skip(by: -interval) }
            return .success
        }

        center.changePlaybackRateCommand.supportedPlaybackRates = Self.podcastSpeeds.map { NSNumber(value: $0) }
        center.changePlaybackRateCommand.isEnabled = false
        center.changePlaybackRateCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackRateCommandEvent else { return .commandFailed }
            let rate = Double(event.playbackRate)
            Log.player.info("REMOTE_COMMAND changePlaybackRate fired to=\(rate)")
            Task { @MainActor [weak self] in self?.setPodcastSpeed(rate) }
            return .success
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Keep the audio session alive while the screen is locked so
                // auto-advance can keep playing without user interaction.
                if self.desiredPlaying {
                    self.assertAudioSession()
                }
                self.setNowPlayingMetadata()
                self.updateNowPlayingProgress()
            }
            for delaySeconds in [0.6, 3] as [Double] {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
                    guard let self, UIApplication.shared.applicationState != .active else { return }
                    self.setNowPlayingMetadata()
                    self.updateNowPlayingProgress()
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.assertAudioSession()
                self.updateNowPlayingProgress()
            }
        }
    }
}
