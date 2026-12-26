//
//  SongRecognizer.swift
//  Trop
//
//  Created by 686udjie on 26/12/2026.
//

import AVFoundation
import Observation
import UIKit

/// Listens to a song playing nearby, names it and finds it on YouTube Music
@MainActor
@Observable
final class SongRecognizer {
    enum Phase: Equatable {
        case starting
        case listening
        case matched(RecognizedSong, Lookup)
        case noMatch
        case microphoneOff
        case offline
        case busy
        /// A call or Trop's own music took over the sound
        case stopped
        case failed
    }

    /// Where the matched song stands on YouTube Music
    enum Lookup: Equatable {
        case searching
        case found(SongMatcher.Match)
        case unclear
    }

    private(set) var phase: Phase = .starting
    /// The microphone hardly hears anything, such as while the song plays in headphones
    private(set) var isQuiet = false

    /// Seconds of listening while Trop is on screen; away from it, the user may still be finding the song to play
    private static let onScreenLimit = 12
    private static let awayLimit = 120

    @ObservationIgnored private var listener: SongListener?
    @ObservationIgnored private var wasPlaying = false
    @ObservationIgnored private let status = RecognitionStatus()
    @ObservationIgnored private var backgroundTask = UIBackgroundTaskIdentifier.invalid

    func run() async {
        defer { releaseBackgroundTime() }
        phase = .starting
        guard await AVAudioApplication.requestRecordPermission() else {
            phase = .microphoneOff
            return
        }
        guard !Task.isCancelled else { return }
        if let song = await listen() {
            phase = .matched(song, .searching)
            async let shown: Void = status.finish(with: song)
            // In its own task, as the song is also saved when the sheet closes during the lookup
            let match = await Task { await SongMatcher.find(song) }.value
            phase = .matched(song, match.map(Lookup.found) ?? .unclear)
            await save(song, match)
            await shown
        } else if !Task.isCancelled {
            await status.finish(with: phase.title)
        }
    }

    /// Turns the microphone off when the sheet closes
    func cancel() {
        stopMicrophone()
        status.clear()
    }

    private func save(_ song: RecognizedSong, _ match: SongMatcher.Match?) async {
        let entry = RecognizedSongEntry(
            title: song.title,
            artist: song.artist,
            coverUrl: song.coverUrl,
            song: match?.song,
            recognizedAt: .now
        )
        do {
            try await DatabaseService.shared.insertOrReplace(entry)
        } catch {
            Log.recognition.error("Saving the recognized song failed: \(error)")
        }
    }

    // MARK: - Listening

    private func listen() async -> RecognizedSong? {
        defer { stopMicrophone() }
        do {
            try startMicrophone()
        } catch {
            Log.recognition.error("Starting the microphone failed: \(error)")
            phase = .failed
            return nil
        }
        phase = .listening
        isQuiet = false
        status.start(limit: TimeInterval(Self.awayLimit) + 30)
        var outcome: Phase
        var tries: [Int] = []
        while true {
            // Clear songs match early; Shazam refuses a fifth request within a minute
            let seconds = max((tries.last ?? 0) + (UIApplication.shared.isAway ? 15 : 4), (tries.dropLast(3).last ?? -62) + 62)
            tries.append(seconds)
            let samples = await listener?.samples(seconds: seconds)
            guard !Task.isCancelled else { return nil }
            // Trop's own music would only find itself
            guard let samples, !NowPlaying.shared.isPlaying else {
                stopMicrophone(resumes: false)
                phase = .stopped
                return nil
            }
            let isLastTry = seconds >= (UIApplication.shared.isAway ? Self.awayLimit : Self.onScreenLimit)
            if isLastTry { stopMicrophone() }
            do {
                let song = try await ShazamClient.recognize(samples)
                guard !Task.isCancelled else { return nil }
                if let song { return song }
                outcome = .noMatch
            } catch {
                guard !Task.isCancelled else { return nil }
                outcome = Self.outcome(of: error)
            }
            if isLastTry || outcome == .offline { break }
            isQuiet = Self.isQuiet(samples)
            // The first try comes too soon to tell, as the user may still be starting the song
            if tries.count > 1, UIApplication.shared.isAway { await status.update(isQuiet: isQuiet) }
        }
        phase = outcome
        return nil
    }

    /// Below -50 dB, about as loud as an empty room; a faint song can still match, so this only leads to a hint
    private static func isQuiet(_ samples: [Float]) -> Bool {
        let power = samples.reduce(0) { $0 + $1 * $1 } / Float(max(samples.count, 1))
        return power < 1e-5
    }

    private static func outcome(of error: Error) -> Phase {
        if case ShazamClient.Failure.busy = error { return .busy }
        switch (error as? URLError)?.code {
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
            return .offline
        default:
            Log.recognition.error("Asking Shazam failed: \(error)")
            return .failed
        }
    }

    private func startMicrophone() throws {
        wasPlaying = NowPlaying.shared.isPlaying
        if wasPlaying { PlayerController.shared.setPaused(true) }
        let listener = SongListener()
        self.listener = listener
        try listener.start()
    }

    /// Also gives the audio session back to the player; music stays paused when a call or the user took over the sound
    private func stopMicrophone(resumes: Bool = true) {
        guard let listener else { return }
        holdBackgroundTime()
        self.listener = nil
        listener.stop()
        let player = PlayerController.shared
        // Sound the user started in another app meanwhile goes on
        if resumes, wasPlaying, !AVAudioSession.sharedInstance().isOtherAudioPlaying { player.setPaused(false) }
        if NowPlaying.shared.isPlaying {
            player.restartAudioOutput()
        } else {
            SongListener.releaseSession()
        }
    }

    // MARK: - Background time

    /// Recording keeps the app running, so without it iOS would suspend the app before the outcome shows
    private func holdBackgroundTime() {
        backgroundTask = UIApplication.shared.beginBackgroundTask { [weak self] in self?.releaseBackgroundTime() }
    }

    private func releaseBackgroundTime() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}

extension SongRecognizer.Phase {
    var title: LocalizedStringResource {
        switch self {
        case .offline: "No Internet Connection"
        case .busy: "Too Many Tries"
        case .stopped: "Listening Stopped"
        case .failed: "Couldn't Recognize the Song"
        default: "No Match Found"
        }
    }
}
