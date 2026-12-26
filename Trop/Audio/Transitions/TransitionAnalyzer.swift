//
//  TransitionAnalyzer.swift
//  Trop
//
//  Created by 686udjie on 16/12/2026.
//

import Foundation

/// Analyses the end of the playing song and the start of the next one ahead of a smart crossfade
@MainActor
final class TransitionAnalyzer {
    /// Covers the longest fade, some silence and enough music to find the beat
    static let endingLength: TimeInterval = 45
    private static let openingLength: TimeInterval = 30

    private struct Key: Hashable {
        let videoId: String
        let edge: BeatGrid.Edge
        var time = 0
        /// Whether SponsorBlock may have moved an opening past the song's intro
        var skipsIntro = false
    }

    enum State {
        case running
        /// nil when the song can't be read or is silent there
        case finished(SongAnalysis?)
        /// A live stream has no beginning to bring in
        case live
    }

    private var states: [Key: State] = [:]

    /// Analyses a song's last part up to `end`, once
    func ending(of videoId: String, url: String, end: TimeInterval) -> State {
        analysis(for: Key(videoId: videoId, edge: .end, time: Int(end.rounded()))) {
            .finished(await Self.analyze(
                url: url, start: max(0, end - Self.endingLength), length: min(end, Self.endingLength), edge: .end
            ))
        }
    }

    /// Analyses a song's first part, after any intro SponsorBlock skips, once
    func opening(of videoId: String) -> State {
        analysis(for: Key(videoId: videoId, edge: .start, skipsIntro: SponsorBlock.isEnabled)) {
            SponsorBlockIntegration.shared.warm(for: videoId)
            let start = await SponsorBlockIntegration.shared.preloadedStartOffset(for: videoId)
            do {
                let url: String
                if let file = await DownloadManager.shared.localURL(for: videoId) {
                    url = file.absoluteString
                } else {
                    let stream = try await PlaybackManager.shared.resolve(videoId: videoId)
                    guard !stream.isLive else { return .live }
                    url = stream.streamUrl
                }
                return .finished(await Self.analyze(url: url, start: start, length: Self.openingLength, edge: .start))
            } catch {
                Log.crossfade.notice("Resolving \(videoId) to analyse it failed: \(error.localizedDescription)")
                return .finished(nil)
            }
        }
    }

    private func analysis(for key: Key, run: @escaping @MainActor () async -> State) -> State {
        if let state = states[key] { return state }
        if states.count > 16 { states.removeAll() }
        states[key] = .running
        Task { [weak self] in
            let state = await run()
            self?.states[key] = state
        }
        return .running
    }

    private nonisolated static func analyze(
        url: String, start: TimeInterval, length: TimeInterval, edge: BeatGrid.Edge
    ) async -> SongAnalysis? {
        guard let samples = await AudioExcerpt.samples(
            url: url, start: start, length: length, sampleRate: OnsetEnvelope.sampleRate
        ) else { return nil }
        return SongAnalysis(samples: samples, startTime: start, edge: edge)
    }
}
