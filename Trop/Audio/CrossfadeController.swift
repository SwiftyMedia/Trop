//
//  CrossfadeController.swift
//  Trop
//
//  Created by 686udjie on 08/12/2026.
//

import Combine
import Foundation
import Libmpv

/// Crossfades songs: a second, audio-only mpv player (the "tail") plays the outgoing song's end while the main
/// player starts the next; neither closes its audio output, as that deactivates the shared session
@MainActor
final class CrossfadeController {
    static let shared = CrossfadeController()

    /// Lead time for loading the tail
    private static let primeLead: TimeInterval = 15
    private static let rampInterval: TimeInterval = 0.05
    /// Extra wait for the next song before giving up
    private static let fadeTimeout: TimeInterval = 15

    /// Main player gain (0…1) during a fade-in
    private var mainGain: Double = 1
    /// Multiplier for mpv's cubic `volume`
    var mainVolumeFactor: Double { Self.volumeFactor(forGain: mainGain) }

    private struct Plan {
        let videoId: String
        let nextVideoId: String
        let url: String
        let fade: TimeInterval
        let fadeStart: TimeInterval
        let end: TimeInterval
    }

    private struct Prime {
        let videoId: String
        let nextVideoId: String
        let url: String
        let start: TimeInterval
        /// Main player's pitch when loaded, so a change reloads the tail
        let pitch: Double
        let token: Int
        var isLoaded = false
        /// Next song resolved, so it loads before the muted original ends
        var isNextReady = false
    }

    private struct Fade {
        let incomingId: String
        let end: TimeInterval
        let fade: TimeInterval
        let startedAt: Date
        /// Set on file load; until then a repeat of the same video looks started
        var isIncomingLoaded = false
        var incomingStart: TimeInterval?
    }

    private enum Phase {
        case idle
        case primed(Prime)
        case fading(Fade)
    }

    private var phase = Phase.idle
    private let tail = CrossfadeTail { event in
        Task { @MainActor in CrossfadeController.shared.handle(event) }
    }
    private var token = 0
    /// Song the fade was given up for (e.g. seeked past its start)
    private var skippedVideoId: String?
    private var triggerTask: Task<Void, Never>?
    private var rampTimer: Timer?

    private init() {}

    // MARK: - Hooks

    /// Called by NowPlaying's playback tick
    func tick(position: TimeInterval, duration: TimeInterval) {
        if case .fading = phase { return }
        guard let plan = plan(duration: duration) else {
            cancelTrigger()
            return
        }
        let lead = plan.fadeStart - position
        if lead < -1 {
            // Seeked past the fade start: let it end normally
            skippedVideoId = plan.videoId
            cancelTrigger()
            return
        }
        guard lead <= Self.primeLead else { return }
        guard isPrimed(for: plan) else {
            prime(plan)
            return
        }
        guard lead <= 1, triggerTask == nil else { return }
        triggerTask = Task { [weak self] in
            if lead > 0 {
                try? await Task.sleep(for: .seconds(lead))
            }
            guard !Task.isCancelled else { return }
            self?.trigger()
        }
    }

    /// Called when the main player starts loading a song
    func willLoad(videoId: String?) {
        skippedVideoId = nil
        guard case .fading(let fade) = phase, videoId != fade.incomingId else { return }
        cancelFade(reason: "another song started")
    }

    /// Called when the main player has opened a file
    func didLoadFile(videoId: String?) {
        guard case .fading(var fade) = phase, videoId == fade.incomingId else { return }
        fade.isIncomingLoaded = true
        phase = .fading(fade)
    }

    /// Ends a fade at once (pause, seek, another song)
    func cancelFade(reason: String) {
        cancelTrigger()
        guard case .fading = phase else { return }
        Log.crossfade.info("Fade cancelled: \(reason)")
        finish()
    }

    private func cancelTrigger() {
        triggerTask?.cancel()
        triggerTask = nil
    }

    // MARK: - Planning

    private func plan(duration: TimeInterval) -> Plan? {
        let settings = SettingsStore.shared
        let fade = settings.crossfadeSeconds
        guard fade >= 1 else { return nil }
        let nowPlaying = NowPlaying.shared
        let player = PlayerController.shared
        guard let videoId = nowPlaying.videoId,
              videoId != skippedVideoId,
              nowPlaying.isPlaying,
              !nowPlaying.isRepeatOn,
              !nowPlaying.isPodcastEpisode,
              !nowPlaying.isVideoMode,
              !nowPlaying.prefersVideoMode,
              player.currentVideoId == videoId,
              player.pendingVideoId == nil,
              !player.muxedActive,
              player.playbackSpeed == 1,
              let stream = player.currentStream,
              stream.videoId == videoId
        else { return nil }

        // The sleep timer stops at the song's end: nothing to fade into
        let sleepTimer = SleepTimerController.shared
        if sleepTimer.isFading || sleepTimer.finishCurrentSong || sleepTimer.mode == .endOfTrack {
            return nil
        }

        let queue = nowPlaying.queueSongs
        guard queue.indices.contains(nowPlaying.queueIndex),
              queue[nowPlaying.queueIndex].videoId == videoId,
              let nextIndex = nowPlaying.nextPlayableIndex(after: nowPlaying.queueIndex)
        else { return nil }
        if settings.crossfadeKeepAlbumsGapless,
           Self.isSameAlbum(queue[nowPlaying.queueIndex], queue[nextIndex]) {
            return nil
        }

        let end = SponsorBlockIntegration.shared.effectiveEnd(videoId: videoId, duration: duration)
        guard end >= fade * 2 + 10 else { return nil }
        return Plan(
            videoId: videoId, nextVideoId: queue[nextIndex].videoId, url: stream.url,
            fade: fade, fadeStart: end - fade, end: end
        )
    }

    private static func isSameAlbum(_ lhs: SongItem, _ rhs: SongItem) -> Bool {
        if let left = lhs.albumId, let right = rhs.albumId, !left.isEmpty, !right.isEmpty {
            return left == right
        }
        guard let left = lhs.album, let right = rhs.album, !left.isEmpty, !right.isEmpty else { return false }
        return left.caseInsensitiveCompare(right) == .orderedSame
            && lhs.artists.first?.name == rhs.artists.first?.name
    }

    private func isPrimed(for plan: Plan) -> Bool {
        guard case .primed(let prime) = phase else { return false }
        // Reload only if the start moved a lot (SponsorBlock segments arrived)
        return prime.videoId == plan.videoId && prime.nextVideoId == plan.nextVideoId
            && prime.url == plan.url && abs(prime.start - plan.fadeStart) < 3
            && prime.pitch == PlayerController.shared.playbackPitch
    }

    private func prime(_ plan: Plan) {
        token += 1
        let token = token
        let pitch = PlayerController.shared.playbackPitch
        phase = .primed(Prime(
            videoId: plan.videoId, nextVideoId: plan.nextVideoId, url: plan.url, start: plan.fadeStart,
            pitch: pitch, token: token
        ))
        Log.crossfade.info("Priming tail for \(plan.videoId) at \(Int(plan.fadeStart))s, fade \(Int(plan.fade))s")
        tail.load(
            url: plan.url,
            start: plan.fadeStart,
            sound: TailSound(filters: PlayerController.shared.audioFilterChain, pitch: pitch),
            volume: Self.mpvVolume(gain: 1),
            token: token
        )
        let nextId = plan.nextVideoId
        SponsorBlockIntegration.shared.warm(for: nextId)
        Task { [weak self] in
            do {
                _ = try await PlaybackManager.shared.resolve(videoId: nextId)
            } catch {
                Log.crossfade.notice("Resolving \(nextId) ahead of the fade failed: \(error.localizedDescription)")
                return
            }
            guard let self, case .primed(var prime) = self.phase, prime.token == token else { return }
            prime.isNextReady = true
            self.phase = .primed(prime)
        }
    }

    // MARK: - Fading

    private func trigger() {
        triggerTask = nil
        guard case .primed(let prime) = phase else { return }
        let player = PlayerController.shared
        let sample = player.playbackPosition()
        guard let plan = plan(duration: sample.dur), plan.videoId == prime.videoId else { return }
        guard prime.isLoaded, prime.isNextReady, plan.nextVideoId == prime.nextVideoId else {
            Log.crossfade.notice("Tail or next song not ready for \(plan.videoId); song ends without a fade")
            skippedVideoId = plan.videoId
            return
        }
        let position = sample.pos
        guard position < plan.end - 2 else {
            skippedVideoId = plan.videoId
            return
        }
        let fade = min(plan.fade, plan.end - position)

        // Silence the main player first so the old song never plays twice
        mainGain = 0
        player.applyPlayerVolume()
        tail.start(at: position, volume: Self.mpvVolume(gain: 1))

        guard NowPlaying.shared.advanceForCrossfade(), let incomingId = NowPlaying.shared.videoId else {
            Log.crossfade.notice("Could not advance for \(plan.videoId); fade skipped")
            tail.pause()
            mainGain = 1
            player.applyPlayerVolume()
            skippedVideoId = plan.videoId
            phase = .idle
            return
        }
        Log.crossfade.info("Fading \(plan.videoId) → \(incomingId) over \(String(format: "%.1f", fade))s")
        phase = .fading(Fade(incomingId: incomingId, end: plan.end, fade: fade, startedAt: Date()))
        startRamp()
    }

    private func startRamp() {
        rampTimer?.invalidate()
        let timer = Timer(timeInterval: Self.rampInterval, repeats: true) { _ in
            MainActor.assumeIsolated {
                CrossfadeController.shared.rampStep()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        rampTimer = timer
    }

    private func rampStep() {
        guard case .fading(var fade) = phase else {
            rampTimer?.invalidate()
            rampTimer = nil
            return
        }
        // A sleep-timer fade owns the main volume now
        if SleepTimerController.shared.isFading {
            mainGain = 1
            finish()
            return
        }

        // Outgoing volume follows the time left, so a slow next song doesn't cut the end short
        let tailState = tail.playbackState()
        let remaining = max(0, fade.end - (tailState.position ?? fade.end))
        let tailDone = remaining <= 0.05 || tailState.isAtEnd
        let outGain = tailDone ? 0 : sin(min(1, remaining / fade.fade) * .pi / 2)
        tail.setVolume(Self.mpvVolume(gain: outGain))

        // Incoming fades in from when it actually starts
        let player = PlayerController.shared
        var incomingDone = false
        if fade.incomingStart == nil,
           fade.isIncomingLoaded,
           player.currentVideoId == fade.incomingId,
           player.playState.value == .playing {
            fade.incomingStart = player.currentTime
        }
        if let start = fade.incomingStart {
            let progress = min(1, max(0, (player.currentTime - start) / fade.fade))
            mainGain = sin(progress * .pi / 2)
            player.applyPlayerVolume()
            incomingDone = progress >= 1
        }
        phase = .fading(fade)

        let elapsed = Date().timeIntervalSince(fade.startedAt)
        if (tailDone && incomingDone) || elapsed > fade.fade + Self.fadeTimeout {
            finish()
        }
    }

    private func finish() {
        rampTimer?.invalidate()
        rampTimer = nil
        tail.pause()
        phase = .idle
        if mainGain != 1 {
            mainGain = 1
            PlayerController.shared.applyPlayerVolume()
        }
    }

    // MARK: - Tail events

    private func handle(_ event: TailEvent) {
        switch event {
        case .loaded(let token):
            guard case .primed(var prime) = phase, prime.token == token else { return }
            prime.isLoaded = true
            phase = .primed(prime)
        case .failed(let token):
            guard case .primed(let prime) = phase, prime.token == token else { return }
            Log.crossfade.error("Tail failed to open \(prime.videoId); song ends without a fade")
            skippedVideoId = prime.videoId
            phase = .idle
        case .audioReconfigured:
            // Opening an mpv output resets the session mode; restore long-form playback
            PlayerController.shared.assertAudioSession()
        case .wentIdle:
            // The tail's output closed (failed file, mpv idle) and took the session down; restart the main output
            Log.crossfade.notice("Tail went idle; restoring the main player's audio")
            if case .fading = phase { finish() }
            phase = .idle
            PlayerController.shared.restartAudioOutput()
        }
    }

    // MARK: - Volume

    private static func mpvVolume(gain: Double) -> Double {
        100 * SettingsStore.shared.playerVolume.clamped01 * volumeFactor(forGain: gain)
    }

    /// mpv's volume is cubic: gain = (volume / 100)³
    private static func volumeFactor(forGain gain: Double) -> Double {
        cbrt(min(1, max(0, gain)))
    }
}

// MARK: - Tail player

private enum TailEvent: Sendable {
    case loaded(token: Int)
    case failed(token: Int)
    case audioReconfigured
    case wentIdle
}

/// The main player's filters and pitch, so the tail sounds the same (fades only run at 1×)
private struct TailSound: Sendable {
    let filters: String
    let pitch: Double
}

/// The second mpv instance; mpv calls go through a serial queue, events are read on their own thread
private final class CrossfadeTail: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.686udjie.Trop.crossfadeTail")
    private let onEvent: @Sendable (TailEvent) -> Void
    /// Written once on `queue`; the mpv client API is thread-safe
    private var handle: OpaquePointer?
    private var pendingToken = 0
    private var hasLoadedFile = false

    init(onEvent: @escaping @Sendable (TailEvent) -> Void) {
        self.onEvent = onEvent
    }

    /// Loads `url` paused at `start`
    func load(url: String, start: TimeInterval, sound: TailSound, volume: Double, token: Int) {
        queue.async { [weak self] in
            guard let self, let mpv = self.ensureHandle() else { return }
            self.pendingToken = token
            mpv_set_property_string(mpv, "pause", "yes")
            mpv_set_property_string(mpv, "af", sound.filters)
            var pitchValue = sound.pitch
            mpv_set_property(mpv, "pitch", MPV_FORMAT_DOUBLE, &pitchValue)
            var vol = volume
            mpv_set_property(mpv, "volume", MPV_FORMAT_DOUBLE, &vol)
            let args = ["loadfile", url, "replace", "-1", "start=\(String(format: "%.3f", start))"]
            let result = args.withUnsafeCArg { mpv_command(mpv, $0) }
            if result < 0 {
                Log.crossfade.error("Tail loadfile failed: mpv error \(result)")
                self.onEvent(.failed(token: token))
            }
        }
    }

    /// Plays from `position`, seeking exactly if the tail is elsewhere
    func start(at position: TimeInterval, volume: Double) {
        queue.async { [weak self] in
            guard let mpv = self?.handle else { return }
            var vol = volume
            mpv_set_property(mpv, "volume", MPV_FORMAT_DOUBLE, &vol)
            var current = Double(0)
            mpv_get_property(mpv, "time-pos", MPV_FORMAT_DOUBLE, &current)
            if abs(current - position) > 0.03 {
                let args = ["seek", String(format: "%.3f", position), "absolute+exact"]
                _ = args.withUnsafeCArg { mpv_command(mpv, $0) }
            }
            mpv_set_property_string(mpv, "pause", "no")
        }
    }

    func setVolume(_ volume: Double) {
        queue.async { [weak self] in
            guard let mpv = self?.handle else { return }
            var vol = volume
            mpv_set_property(mpv, "volume", MPV_FORMAT_DOUBLE, &vol)
        }
    }

    /// Pauses with the file loaded so the output stays open
    func pause() {
        queue.async { [weak self] in
            guard let mpv = self?.handle else { return }
            mpv_set_property_string(mpv, "pause", "yes")
        }
    }

    /// Position (nil while unknown) and end-of-file, in one hop onto the queue
    func playbackState() -> (position: TimeInterval?, isAtEnd: Bool) {
        queue.sync { () -> (position: TimeInterval?, isAtEnd: Bool) in
            guard let mpv = handle else { return (nil, true) }
            var position = Double(0)
            let hasPosition = mpv_get_property(mpv, "time-pos", MPV_FORMAT_DOUBLE, &position) >= 0
            var eof = Int32(0)
            mpv_get_property(mpv, "eof-reached", MPV_FORMAT_FLAG, &eof)
            return (hasPosition ? position : nil, eof != 0)
        }
    }

    // MARK: Setup

    /// Runs on `queue`
    private func ensureHandle() -> OpaquePointer? {
        if let handle { return handle }
        guard let mpv = mpv_create() else {
            Log.crossfade.error("Tail mpv_create failed")
            return nil
        }
        mpv_set_option_string(mpv, "vo", "null")
        mpv_set_option_string(mpv, "vid", "no")
        mpv_set_option_string(mpv, "audio-display", "no")
        mpv_set_option_string(mpv, "force-window", "no")
        mpv_set_option_string(mpv, "msg-level", "all=error")
        mpv_set_option_string(mpv, "hwdec", "no")
        #if targetEnvironment(simulator)
        mpv_set_option_string(mpv, "audio-exclusive", "no")
        #else
        mpv_set_option_string(mpv, "audio-exclusive", "yes")
        #endif
        // Never close the audio output (see CrossfadeController)
        mpv_set_option_string(mpv, "idle", "yes")
        mpv_set_option_string(mpv, "keep-open", "always")
        mpv_set_option_string(mpv, "gapless-audio", "yes")
        mpv_set_option_string(mpv, "hr-seek", "yes")
        mpv_set_option_string(mpv, "cache", "yes")
        mpv_set_option_string(mpv, "cache-secs", "30")
        mpv_set_option_string(mpv, "demuxer-max-bytes", "16MiB")
        mpv_set_option_string(mpv, "demuxer-max-back-bytes", "4MiB")
        let initResult = mpv_initialize(mpv)
        guard initResult >= 0 else {
            Log.crossfade.error("Tail mpv_initialize failed: \(initResult)")
            mpv_destroy(mpv)
            return nil
        }
        PlayerController.applyPostInitProperties(mpv)
        mpv_observe_property(mpv, 0, "idle-active", MPV_FORMAT_FLAG)
        handle = mpv

        let thread = Thread { [weak self] in
            self?.eventLoop(mpv)
        }
        thread.name = "com.686udjie.Trop.crossfadeTail.events"
        thread.start()
        Log.crossfade.info("Tail player ready")
        return mpv
    }

    private func eventLoop(_ mpv: OpaquePointer) {
        while true {
            guard let event = mpv_wait_event(mpv, 1) else { continue }
            switch event.pointee.event_id {
            case MPV_EVENT_FILE_LOADED:
                let token = queue.sync { () -> Int in
                    hasLoadedFile = true
                    return pendingToken
                }
                onEvent(.loaded(token: token))
            case MPV_EVENT_AUDIO_RECONFIG:
                onEvent(.audioReconfigured)
            case MPV_EVENT_END_FILE:
                guard let data = event.pointee.data else { break }
                let endFile = data.load(as: mpv_event_end_file.self)
                if endFile.reason == MPV_END_FILE_REASON_ERROR {
                    onEvent(.failed(token: queue.sync { pendingToken }))
                }
            case MPV_EVENT_PROPERTY_CHANGE:
                guard let prop = event.pointee.data?.load(as: mpv_event_property.self),
                      let name = prop.name, String(cString: name) == "idle-active",
                      prop.format == MPV_FORMAT_FLAG,
                      prop.data?.load(as: Int32.self) == 1
                else { break }
                let hadFile = queue.sync { () -> Bool in
                    let had = hasLoadedFile
                    hasLoadedFile = false
                    return had
                }
                if hadFile { onEvent(.wentIdle) }
            case MPV_EVENT_SHUTDOWN:
                return
            default:
                break
            }
        }
    }
}
