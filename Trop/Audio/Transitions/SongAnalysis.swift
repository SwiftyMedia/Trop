//
//  SongAnalysis.swift
//  Trop
//
//  Created by 686udjie on 16/12/2026.
//

import Foundation

/// What a transition needs to know about the first or last part of a song
struct SongAnalysis: Sendable {
    let loudness: LoudnessCurve
    let beats: BeatGrid?

    /// nil when the excerpt is silent; `startTime` is where it starts in the song
    init?(samples: [Float], startTime: TimeInterval, edge: BeatGrid.Edge) {
        let sampleRate = OnsetEnvelope.sampleRate
        loudness = LoudnessCurve(samples: samples, sampleRate: sampleRate, startTime: startTime)
        guard let reference = loudness.gatedPower() else { return nil }

        // A fade-out or silence has no beats to find, so leave it out
        let threshold = reference * LoudnessCurve.ratio(decibels: -10)
        guard let first = loudness.powers.firstIndex(where: { $0 >= threshold }),
              let last = loudness.powers.lastIndex(where: { $0 >= threshold })
        else { return nil }
        let lower = Double(first) * LoudnessCurve.hop
        let upper = Double(last) * LoudnessCurve.hop + LoudnessCurve.blockLength
        let range = Int(lower * sampleRate)..<min(samples.count, Int(upper * sampleRate))
        beats = OnsetEnvelope(samples: samples[range]).flatMap {
            BeatGrid(onsets: $0, startTime: startTime + lower, edge: edge)
        }
    }
}
