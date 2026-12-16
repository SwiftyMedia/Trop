//
//  BeatGrid.swift
//  Trop
//
//  Created by 686udjie on 16/12/2026.
//

import Accelerate
import Foundation

/// A steady beat: one every `period` seconds, counted from `anchor`
struct BeatGrid: Sendable {
    let period: TimeInterval
    /// Song time of beat 0
    let anchor: TimeInterval
    /// Power around each found beat, by beat number, to tell strong beats from weak ones
    private let powers: [Int: Double]
    /// Share of the onset pattern that repeats one beat later, 0…1
    let clarity: Double
    /// RMS distance of the found beats from the grid, in beats
    let jitter: Double

    var tempo: Double { 60 / period }

    /// Whether there is a beat to match: the pattern repeats (plain noise scores under 0.25) and strays from the grid
    /// by less than listeners notice (2.5% of a beat; Friberg and Sundberg, 1995)
    var isSteady: Bool { clarity >= 0.3 && jitter <= 0.025 }

    func time(ofBeat index: Int) -> TimeInterval { anchor + Double(index) * period }

    /// Power of the beat closest to `time`
    func power(near time: TimeInterval) -> Double { powers[Int(((time - anchor) / period).rounded())] ?? 0 }

    /// Which end of the excerpt the transition touches; the grid is fitted to the beats nearest to it
    enum Edge { case start, end }
}

// MARK: - Beat tracking

/// Ellis, "Beat Tracking by Dynamic Programming" (2007)
extension BeatGrid {
    /// Eight bars of 4/4: enough to average out timing errors, short enough to follow a drummer's drift
    private static let fittedBeats = 32
    private static let minBeats = 8
    /// Weight of steady spacing against strong onsets, best value in the paper
    private static let tightness: Float = 680
    /// Center (120 BPM) and width in octaves of the tempo people tend to tap
    private static let preferredPeriod: TimeInterval = 0.5
    private static let preferredWidth = 0.9
    private static let longestLag: TimeInterval = 4
    private static let tempoRange: ClosedRange<Double> = 40...240

    init?(onsets: OnsetEnvelope, startTime: TimeInterval, edge: Edge) {
        guard let (lag, clarity) = Self.beatLag(of: onsets.strengths) else { return nil }
        let frames = Self.beatFrames(onsets.strengths, lag: lag)
        let near = Array(edge == .start ? frames.prefix(Self.fittedBeats) : frames.suffix(Self.fittedBeats))
        guard near.count >= Self.minBeats else { return nil }

        // Least-squares line through (beat number, time): its slope is the period
        let count = Double(near.count)
        let meanIndex = (count - 1) / 2
        let meanFrame = Double(near.reduce(0, +)) / count
        var covariance = 0 as Double
        var variance = 0 as Double
        for (index, frame) in near.enumerated() {
            covariance += (Double(index) - meanIndex) * (Double(frame) - meanFrame)
            variance += pow(Double(index) - meanIndex, 2)
        }
        let slope = covariance / variance
        let intercept = meanFrame - slope * meanIndex
        guard slope > 0 else { return nil }
        let squaredError = near.enumerated().reduce(0 as Double) { sum, beat in
            sum + pow(Double(beat.element) - intercept - slope * Double(beat.offset), 2)
        }

        period = slope * OnsetEnvelope.hop
        anchor = startTime + OnsetEnvelope.firstFrameTime + intercept * OnsetEnvelope.hop
        jitter = (squaredError / count).squareRoot() / slope
        self.clarity = clarity
        powers = Self.powers(of: onsets, slope: slope, intercept: intercept)
    }

    /// Beat spacing in frames: the autocorrelation peak, weighted towards tempos people tap (eq. 5–8)
    private static func beatLag(of onsets: [Float]) -> (lag: Int, clarity: Double)? {
        let maxLag = min(Int(longestLag / OnsetEnvelope.hop), onsets.count / 2)
        guard maxLag > 1 else { return nil }
        let raw = (0...maxLag).map { lag in
            Double(vDSP.dot(onsets[lag...], onsets[..<(onsets.count - lag)]))
        }
        guard raw[0] > 0 else { return nil }
        let weighted = raw.enumerated().map { lag, value -> Double in
            guard lag > 0 else { return 0 }
            let octaves = log2(Double(lag) * OnsetEnvelope.hop / preferredPeriod)
            return value * exp(-0.5 * pow(octaves / preferredWidth, 2))
        }
        func strength(_ lag: Int) -> Double { lag <= maxLag ? weighted[lag] : 0 }

        let shortest = Int(60 / tempoRange.upperBound / OnsetEnvelope.hop)
        let longest = min(maxLag, Int(60 / tempoRange.lowerBound / OnsetEnvelope.hop))
        guard shortest < longest else { return nil }
        // A true beat also repeats two or three beats later
        func score(_ lag: Int) -> Double {
            let duple = 0.5 * strength(2 * lag) + 0.25 * (strength(2 * lag - 1) + strength(2 * lag + 1))
            let triple = 0.33 * (strength(3 * lag) + strength(3 * lag - 1) + strength(3 * lag + 1))
            return strength(lag) + max(duple, triple)
        }
        guard let best = (shortest...longest).max(by: { score($0) < score($1) }), raw[best] > 0 else { return nil }
        // Undo the overlap lost to the shift, so a perfectly periodic pattern scores 1
        let overlap = Double(onsets.count - best) / Double(onsets.count)
        return (best, min(1, raw[best] / raw[0] / overlap))
    }

    /// The beat sequence with the best total of onset strength and steady spacing (eq. 1–4)
    private static func beatFrames(_ onsets: [Float], lag: Int) -> [Int] {
        let offsets = Array((lag / 2)...(2 * lag))
        let costs = offsets.map { -tightness * pow(log(Float($0) / Float(lag)), 2) }
        var best = onsets
        var previous = [Int](repeating: -1, count: onsets.count)
        for frame in onsets.indices where frame >= offsets[0] {
            var top = -Float.infinity
            for (index, offset) in offsets.enumerated() {
                guard offset <= frame else { break }
                let candidate = costs[index] + best[frame - offset]
                if candidate > top {
                    top = candidate
                    previous[frame] = frame - offset
                }
            }
            // Starting afresh beats following a losing path
            if top > 0 { best[frame] += top } else { previous[frame] = -1 }
        }

        var beats: [Int] = []
        var frame = best.indices.max { best[$0] < best[$1] } ?? -1
        while frame >= 0 {
            beats.append(frame)
            frame = previous[frame]
        }
        return beats.reversed()
    }

    /// Low-band power within 50 ms of each beat, as in Ishizaki et al. (2009), §5.3.2
    private static func powers(of onsets: OnsetEnvelope, slope: Double, intercept: Double) -> [Int: Double] {
        let reach = Int(0.05 / OnsetEnvelope.hop)
        let frames = onsets.lowPowers.indices
        let first = Int((-intercept / slope).rounded(.up))
        let last = Int((Double(frames.count - 1) - intercept) / slope)
        guard first <= last else { return [:] }
        return (first...last).reduce(into: [:]) { powers, beat in
            let center = Int((intercept + Double(beat) * slope).rounded())
            let window = max(0, center - reach)...min(frames.count - 1, center + reach)
            powers[beat] = Double(vDSP.mean(onsets.lowPowers[window]))
        }
    }
}
