//
//  SleepTimerController.swift
//  Trop
//
//  Stops playback after a chosen duration or at the end of the current track,
// Created by lawrence-millard  on 09/11/2026
//

import Combine
import Foundation
import Observation

@Observable
@MainActor
final class SleepTimerController {
    static let shared = SleepTimerController()

    enum Mode: Equatable {
        case off
        case duration(minutes: Int)
        case endOfTrack
    }

    /// Length of the fade-out applied before playback stops.
    nonisolated static let fadeDuration: TimeInterval = 60
    /// Valid duration range: 1 minute through 23 h 59 min.
    nonisolated static let durationRange = 1...(24 * 60 - 1)

    private(set) var mode: Mode = .off
    private(set) var remainingSeconds: TimeInterval = 0
    private(set) var isFading = false
    private(set) var finishCurrentSong = false
    private(set) var fadeOut = false

    var isActive: Bool { mode != .off }

    /// Subtitle for menu rows / indicators.
    var statusText: String {
        switch mode {
        case .off:
            return NSLocalizedString("Off", comment: "Sleep timer off")
        case .endOfTrack:
            return NSLocalizedString("End of Track", comment: "Sleep timer end of track")
        case .duration:
            return Self.formatRemaining(remainingSeconds)
        }
    }

    private var fireTask: Task<Void, Never>?
    private var fadeTask: Task<Void, Never>?
    private var isPerformingSleepStop = false
    private var fadeStartVolume: Double = 1
    private var fadeWindow: TimeInterval = SleepTimerController.fadeDuration

    private init() {}

    // MARK: - Public API

    nonisolated static func clamped(minutes: Int) -> Int {
        min(max(minutes, durationRange.lowerBound), durationRange.upperBound)
    }

    func turnOff() {
        cancelFade(restoreVolume: isFading)
        reset()
    }

    func start(minutes: Int, finishCurrentSong: Bool = false, fadeOut: Bool = true) {
        let clampedMinutes = Self.clamped(minutes: minutes)
        cancelFade(restoreVolume: isFading)
        reset()

        self.finishCurrentSong = finishCurrentSong
        self.fadeOut = fadeOut
        fadeWindow = min(Self.fadeDuration, TimeInterval(clampedMinutes * 60))
        mode = .duration(minutes: clampedMinutes)

        let deadline = Date().addingTimeInterval(TimeInterval(clampedMinutes * 60))
        remainingSeconds = deadline.timeIntervalSinceNow
        scheduleFire(at: deadline)

        Log.player.info(
            "Sleep timer set for \(clampedMinutes) minutes "
                + "(fadeOut: \(fadeOut), finishCurrentSong: \(finishCurrentSong))"
        )
    }

    func startEndOfTrack(fadeOut: Bool = false) {
        cancelFade(restoreVolume: isFading)
        reset()

        self.fadeOut = fadeOut
        mode = .endOfTrack
        if fadeOut {
            startTrackFade()
        }
        Log.player.info("Sleep timer set to end of track")
    }

    /// Called from `NowPlaying.stopped` on natural EOF. Returns `true` when
    /// auto-advance / repeat should be suppressed and playback left stopped.
    func handleTrackEnded() -> Bool {
        if isFading {
            stopPlayback(restoreVolume: true)
            return true
        }
        guard case .endOfTrack = mode else { return false }
        Log.player.info("Sleep timer stopped at end of track")
        stopPlayback(restoreVolume: true)
        return true
    }

    /// Aborts an in-progress fade when the user seeks, toggles playback, or
    /// changes volume. The timer is cleared because it already fired.
    func noteUserInteraction() {
        guard isFading, !isPerformingSleepStop else { return }
        Log.player.info("Sleep timer fade cancelled by user interaction")
        cancelFade(restoreVolume: true)
        reset()
    }

    // MARK: - Countdown

    private func scheduleFire(at date: Date) {
        fireTask?.cancel()
        fireTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let remaining = date.timeIntervalSinceNow
                self.remainingSeconds = max(0, remaining)

                if remaining <= 0 {
                    self.handleDurationElapsed()
                    return
                }

                if self.shouldFadeBeforeDeadline(remaining: remaining) {
                    self.isFading = true
                    self.fadeStartVolume = SettingsStore.shared.playerVolume
                }
                if self.isFading && !self.finishCurrentSong {
                    self.applyFade(remaining: remaining, window: self.fadeWindow)
                }

                let chunk = min(0.25, remaining)
                try? await Task.sleep(nanoseconds: UInt64(chunk * 1_000_000_000))
            }
        }
    }

    private func shouldFadeBeforeDeadline(remaining: TimeInterval) -> Bool {
        fadeOut && !finishCurrentSong && !isFading && remaining <= fadeWindow
    }

    private func handleDurationElapsed() {
        guard case .duration = mode else { return }
        fireTask?.cancel()
        fireTask = nil
        remainingSeconds = 0

        // Keep playing until the current song finishes, then stop there.
        if finishCurrentSong {
            Log.player.info("Sleep timer reached — waiting for end of track")
            mode = .endOfTrack
            if fadeOut {
                startTrackFade()
            }
            return
        }

        // Already paused: just clear the timer without a fade.
        if PlayerController.shared.playState.value != .playing {
            Log.player.info("Sleep timer fired while paused — clearing")
            reset()
            return
        }

        Log.player.info("Sleep timer fired — stopping")
        stopPlayback(restoreVolume: true)
    }

    // MARK: - Fading

    /// Fades the current track over its final minute after a timed sleep timer
    /// has elapsed and "stop at end of current song" is enabled.
    private func startTrackFade() {
        fadeTask?.cancel()

        let trackRemaining = max(0, NowPlaying.shared.duration - NowPlaying.shared.currentTime)
        let window = trackRemaining > 0
            ? min(Self.fadeDuration, trackRemaining)
            : Self.fadeDuration

        fadeTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.isActive else { return }

                let duration = NowPlaying.shared.duration
                guard duration > 0 else {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    continue
                }

                let remaining = max(0, duration - NowPlaying.shared.currentTime)
                if remaining <= window {
                    if !self.isFading {
                        self.isFading = true
                        self.fadeStartVolume = SettingsStore.shared.playerVolume
                    }
                    self.applyFade(remaining: remaining, window: window)
                } else if self.isFading {
                    self.isFading = false
                    PlayerController.shared.applyPlayerVolume()
                }

                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    private func applyFade(remaining: TimeInterval, window: TimeInterval) {
        let progress = window > 0 ? min(1, max(0, remaining / window)) : 0
        PlayerController.shared.setOutputVolume(fadeStartVolume * progress)
    }

    // MARK: - Teardown

    private func stopPlayback(restoreVolume: Bool) {
        isPerformingSleepStop = true
        defer { isPerformingSleepStop = false }

        fadeTask?.cancel()
        fadeTask = nil
        isFading = false

        PlayerController.shared.setPaused(true)
        if restoreVolume {
            PlayerController.shared.applyPlayerVolume()
        }
        reset()
    }

    private func cancelFade(restoreVolume: Bool) {
        fadeTask?.cancel()
        fadeTask = nil
        guard isFading else { return }
        isFading = false
        if restoreVolume {
            PlayerController.shared.applyPlayerVolume()
        }
    }

    private func cancelTasks() {
        fireTask?.cancel()
        fireTask = nil
        fadeTask?.cancel()
        fadeTask = nil
    }

    private func reset() {
        cancelTasks()
        mode = .off
        remainingSeconds = 0
        isFading = false
        finishCurrentSong = false
        fadeOut = false
        fadeWindow = Self.fadeDuration
        fadeStartVolume = 1
    }

    private static func formatRemaining(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
}
