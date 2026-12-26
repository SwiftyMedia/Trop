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
    /// A smart fade can start this long before the end: its analysed part, plus time to analyse and prime
    private static let analysisLead = TransitionAnalyzer.endingLength * 2
    /// A smart fade hands over this early, so the next song is loaded and waiting when it has to start
    private static let loadLead: TimeInterval = 2

    /// Main player gain (0…1) during a fade-in
    private var mainGain: Double = 1
    /// Multiplier for mpv's cubic `volume`
    var mainVolumeFactor: Double { Self.volumeFactor(forGain: mainGain) }
    /// Main player speed while it eases into the next song's tempo
    private var mainSpeed: Double = 1
    /// Time from letting the held song go to hearing it, refined by each beat-matched fade
    private var startDelay: TimeInterval = 0.04
    private let analyzer = TransitionAnalyzer()

    private struct Plan {
        let videoId: String
        let nextVideoId: String
        let url: String
        let fade: TimeInterval
        /// Where the tail takes over; a smart fade is first heard `loadLead` later
        let handoff: TimeInterval
        let end: TimeInterval
        var transition: SongTransition?
        var tailSpeed: Double { transition?.outgoingSpeed ?? 1 }
    }

    private struct Prime {
        let videoId: String
        let nextVideoId: String
        let url: String
        let start: TimeInterval
        let speed: Double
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
        var transition: SongTransition?
        /// Position at which the held song was let go, at its place in the transition
        var releasedAt: TimeInterval?
        var sync = Sync.unchecked
    }

    /// Whether the beats of both songs coincide
    private enum Sync {
        case unchecked, catchingUp, inStep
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
    private var releaseTask: Task<Void, Never>?
    private var rampTimer: Timer?

    private init() {}

    // MARK: - Hooks

    /// Called by NowPlaying's playback tick
    func tick(position: TimeInterval, duration: TimeInterval) {
        if case .fading = phase { return }
        let plan = plan(position: position, duration: duration)
        glideMainSpeed(towards: plan, position: position)
        guard let plan else {
            cancelTrigger()
            return
        }
        let lead = plan.handoff - position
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
        if case .fading(let fade) = phase, videoId == fade.incomingId { return }
        cancelFade(reason: "another song started")
    }

    /// Where the main player starts the song a smart fade is bringing in
    func incomingStart(for videoId: String?) -> TimeInterval? {
        guard case .fading(let fade) = phase, videoId == fade.incomingId else { return nil }
        return fade.transition?.incomingStart
    }

    /// Called when the main player has opened a file
    func didLoadFile(videoId: String?) {
        guard case .fading(var fade) = phase, videoId == fade.incomingId else { return }
        fade.isIncomingLoaded = true
        phase = .fading(fade)
        if let transition = fade.transition { scheduleIncoming(transition) }
    }

    /// Ends a fade at once (pause, seek, another song)
    func cancelFade(reason: String) {
        cancelTrigger()
        if case .fading = phase {
            Log.crossfade.info("Fade cancelled: \(reason)")
            finish()
        }
        setMainSpeed(1)
    }

    private func cancelTrigger() {
        triggerTask?.cancel()
        triggerTask = nil
    }

    // MARK: - Planning

    private func plan(position: TimeInterval, duration: TimeInterval) -> Plan? {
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
        let nextVideoId = queue[nextIndex].videoId
        // An episode plays at its own speed, which a transition's timing doesn't know
        let isNextEpisode = queue[nextIndex].musicVideoType == NowPlaying.podcastEpisodeType
        if settings.crossfadeSmart, !isNextEpisode, end - position <= Self.analysisLead,
           let transition = smartTransition(from: stream.url, videoId: videoId, to: nextVideoId, end: end),
           transition.start - Self.loadLead > position - 1 {
            let handoff = transition.start - Self.loadLead
            return Plan(
                videoId: videoId, nextVideoId: nextVideoId, url: stream.url,
                fade: transition.end - handoff, handoff: handoff, end: transition.end, transition: transition
            )
        }
        return Plan(
            videoId: videoId, nextVideoId: nextVideoId, url: stream.url,
            fade: fade, handoff: end - fade, end: end
        )
    }

    /// nil while the songs are still being analysed, when neither could be, and ahead of a live stream
    private func smartTransition(from url: String, videoId: String, to nextVideoId: String, end: TimeInterval) -> SongTransition? {
        let settings = SettingsStore.shared
        // Ask for both first, so they are analysed together
        let ending = analyzer.ending(of: videoId, url: url, end: end)
        let opening = analyzer.opening(of: nextVideoId)
        guard case .finished(let outgoing) = ending, case .finished(let incoming) = opening else { return nil }
        return SongTransition(
            outgoing: outgoing, incoming: incoming,
            songEnd: end, longest: settings.crossfadeSeconds, matchesBeats: settings.crossfadeMatchBeats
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
            && prime.url == plan.url && abs(prime.start - plan.handoff) < 3
            && abs(prime.speed - plan.tailSpeed) < 0.0001
            && prime.pitch == PlayerController.shared.playbackPitch
    }

    private func prime(_ plan: Plan) {
        token += 1
        let token = token
        let pitch = PlayerController.shared.playbackPitch
        phase = .primed(Prime(
            videoId: plan.videoId, nextVideoId: plan.nextVideoId, url: plan.url,
            start: plan.handoff, speed: plan.tailSpeed, pitch: pitch, token: token
        ))
        Log.crossfade.info("Priming tail for \(plan.videoId) at \(Int(plan.handoff))s, fade \(Int(plan.fade))s")
        tail.load(
            TailCue(url: plan.url, start: plan.handoff, speed: plan.tailSpeed),
            sound: TailSound(filters: PlayerController.shared.audioFilterChain, pitch: pitch),
            volume: Self.mpvVolume(gain: 1),
            token: token
        )
        let nextId = plan.nextVideoId
        SponsorBlockIntegration.shared.warm(for: nextId)
        Task { [weak self] in
            do {
                // A downloaded song needs no stream, and has to fade in offline too
                if await DownloadManager.shared.localURL(for: nextId) == nil {
                    _ = try await PlaybackManager.shared.resolve(videoId: nextId)
                }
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
        guard let plan = plan(position: sample.pos, duration: sample.dur), plan.videoId == prime.videoId else { return }
        guard prime.isLoaded, prime.isNextReady, plan.nextVideoId == prime.nextVideoId else {
            Log.crossfade.notice("Tail or next song not ready for \(plan.videoId); song ends without a fade")
            skippedVideoId = plan.videoId
            return
        }
        let position = sample.pos
        guard position < plan.transition?.start ?? plan.end - 2 else {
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
        setMainSpeed(1)
        Log.crossfade.info("Fading \(plan.videoId) → \(incomingId) over \(String(format: "%.1f", fade))s")
        if let transition = plan.transition { Log.crossfade.info("Smart: \(transition.summary)") }
        phase = .fading(Fade(
            incomingId: incomingId, end: plan.end, fade: fade, startedAt: Date(), transition: plan.transition
        ))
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
        let outgoing = tailState.position ?? fade.end
        let remaining = max(0, fade.end - outgoing)
        let tailDone = remaining <= 0.05 || tailState.isAtEnd
        var outGain = tailDone ? 0 : sin(min(1, remaining / fade.fade) * .pi / 2)
        if let transition = fade.transition, !tailDone {
            outGain = fade.releasedAt == nil ? 1 : transition.outgoingGain(at: outgoing)
        }
        tail.setVolume(Self.mpvVolume(gain: outGain))

        // Incoming fades in from when it actually starts
        let player = PlayerController.shared
        var incomingDone = false
        if let transition = fade.transition {
            if fade.releasedAt != nil {
                let incoming = player.audioPosition
                mainGain = transition.incomingGain(at: incoming)
                player.applyPlayerVolume()
                incomingDone = incoming >= transition.incomingTime(at: fade.end)
                if !tailDone { matchBeats(&fade, transition: transition) }
            }
        } else if fade.incomingStart == nil,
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
        releaseTask?.cancel()
        releaseTask = nil
        tail.pause()
        if case .fading(let fade) = phase, fade.transition != nil, fade.isIncomingLoaded, fade.releasedAt == nil {
            PlayerController.shared.setHeld(false)
        }
        phase = .idle
        if mainGain != 1 {
            mainGain = 1
            PlayerController.shared.applyPlayerVolume()
        }
    }

    // MARK: - Smart fades

    /// Holds the loaded song back, silent, until the outgoing one reaches the point where it comes in
    private func scheduleIncoming(_ transition: SongTransition) {
        guard case .fading(var fade) = phase else { return }
        let player = PlayerController.shared
        player.setHeld(true)
        let speed = transition.outgoingSpeed
        // The song already moved on a little while loading
        let incoming = player.audioPosition
        let lead = (incoming - transition.incomingTime(at: transition.start) - startDelay) * speed
        guard let outgoing = tail.audioPosition(), let scheduled = transition.delayed(to: outgoing - lead) else {
            Log.crossfade.notice("\(fade.incomingId) loaded after the fade; starting it at once")
            finish()
            return
        }
        fade.transition = scheduled
        phase = .fading(fade)
        let wait = (scheduled.start + lead - outgoing) / speed
        // A song whose clock doesn't start at 0 would be held for minutes
        guard wait <= Self.loadLead * 2 else {
            Log.crossfade.notice("\(fade.incomingId) can't be timed; starting it at once")
            finish()
            return
        }
        Log.crossfade.info("Next song loaded; starts in \(String(format: "%.2f", wait))s")
        releaseTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait), tolerance: .zero)
            guard !Task.isCancelled, let self, case .fading(var fade) = self.phase else { return }
            PlayerController.shared.setHeld(false)
            fade.releasedAt = incoming
            self.phase = .fading(fade)
        }
    }

    /// Checks once that the beats coincide, and nudges the outgoing song's speed until they do. Both songs run on
    /// one audio clock, so they stay in step from there
    private func matchBeats(_ fade: inout Fade, transition: SongTransition) {
        guard fade.sync != .inStep, let beat = transition.beatPeriod,
              let releasedAt = fade.releasedAt, let outgoing = tail.audioPosition()
        else { return }
        let incoming = PlayerController.shared.audioPosition
        // Wait until it is really playing
        guard incoming > releasedAt + Self.rampInterval else { return }
        let drift = incoming - transition.incomingTime(at: outgoing)
        // Listeners notice 2.5% of a beat, or 6 ms in a fast one (Friberg and Sundberg, 1995)
        var tolerance = max(0.006, 0.025 * beat)
        if fade.sync == .catchingUp {
            tolerance = 0.003
        } else if abs(drift) < beat / 2 {
            startDelay = min(0.2, max(0, startDelay - drift / 2))
        }
        let nudged = transition.outgoingSpeed * (drift > 0 ? 1.02 : 0.98)
        // mpv can click when the speed comes this close to 1. More than half a beat isn't a timing error but a jump,
        // such as a skipped SponsorBlock segment
        let canNudge = [transition.outgoingSpeed, nudged].allSatisfy { abs($0 - 1) > 0.0025 } && abs(drift) < beat / 2
        if abs(drift) > tolerance, canNudge {
            fade.sync = .catchingUp
            tail.setSpeed(nudged)
        } else {
            fade.sync = .inStep
            tail.setSpeed(transition.outgoingSpeed)
            Log.crossfade.info("Beats \(Int((drift * 1000).rounded())) ms apart")
        }
    }

    /// Eases the main player into the next song's tempo ahead of the handoff, where the tail takes over
    private func glideMainSpeed(towards plan: Plan?, position: TimeInterval) {
        guard let plan, plan.tailSpeed != 1 else {
            setMainSpeed(1)
            return
        }
        let progress = 1 - (plan.handoff - position) / SongTransition.tempoGlide
        setMainSpeed(1 + (plan.tailSpeed - 1) * min(1, max(0, progress)))
    }

    private func setMainSpeed(_ speed: Double) {
        guard speed != mainSpeed else { return }
        mainSpeed = speed
        PlayerController.shared.setTransitionSpeed(speed)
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

private struct TailCue: Sendable {
    let url: String
    let start: TimeInterval
    let speed: Double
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

    /// Loads `cue` paused at its start
    func load(_ cue: TailCue, sound: TailSound, volume: Double, token: Int) {
        queue.async { [weak self] in
            guard let self, let mpv = self.ensureHandle() else { return }
            self.pendingToken = token
            mpv_set_property_string(mpv, "pause", "yes")
            mpv_set_property_string(mpv, "af", sound.filters)
            var pitchValue = sound.pitch
            mpv_set_property(mpv, "pitch", MPV_FORMAT_DOUBLE, &pitchValue)
            var rate = cue.speed
            mpv_set_property(mpv, "speed", MPV_FORMAT_DOUBLE, &rate)
            var vol = volume
            mpv_set_property(mpv, "volume", MPV_FORMAT_DOUBLE, &vol)
            let args = ["loadfile", cue.url, "replace", "-1", "start=\(String(format: "%.3f", cue.start))"]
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

    func setSpeed(_ speed: Double) {
        queue.async { [weak self] in
            guard let mpv = self?.handle else { return }
            var rate = speed
            mpv_set_property(mpv, "speed", MPV_FORMAT_DOUBLE, &rate)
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

    /// Position of the sound being heard, finer than `time-pos`
    func audioPosition() -> TimeInterval? {
        queue.sync { () -> TimeInterval? in
            guard let mpv = handle else { return nil }
            var position = Double(0)
            return mpv_get_property(mpv, "audio-pts", MPV_FORMAT_DOUBLE, &position) >= 0 ? position : nil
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
