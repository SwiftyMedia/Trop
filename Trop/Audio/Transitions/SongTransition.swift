//
//  SongTransition.swift
//  Trop
//
//  Created by 686udjie on 16/12/2026.
//

import Foundation

/// When one song hands over to the next and how loud each is meanwhile, worked out from their audio
struct SongTransition: Sendable {
    /// Shortest fade the crossfade setting offers
    static let shortestOverlap: TimeInterval = 1
    /// Length of the outgoing song's change to the incoming one's tempo, as in Ishizaki et al. (2009)
    static let tempoGlide: TimeInterval = 5

    /// Outgoing song's time at which the incoming one starts, and at which it has taken over
    let start: TimeInterval
    let end: TimeInterval
    /// Where the incoming song starts, past any silence; nil plays it from the top
    let incomingStart: TimeInterval?
    /// Speed that gives the outgoing song the incoming one's tempo, 1 without a beat match. The incoming song
    /// always plays untouched: mpv can click when a stretched song returns to normal speed
    let outgoingSpeed: Double
    /// One beat of the outgoing song, when beats are matched
    let beatPeriod: TimeInterval?
    /// Outgoing song's time after which the matched beats meet in the same way again
    private let beatCycle: TimeInterval?
    private let outgoingLevel: LevelCurve
    private let incomingLevel: LevelCurve

    /// `longest` is the overlap the user allows; `songEnd` is the end of the outgoing song or of its music
    init?(
        outgoing: SongAnalysis?, incoming: SongAnalysis?,
        songEnd: TimeInterval, longest: TimeInterval, matchesBeats: Bool
    ) {
        guard outgoing != nil || incoming != nil else { return nil }
        let ending = outgoing.flatMap { Ending($0.loudness, longest: longest) }
        let opening = incoming.flatMap { Opening($0.loudness, longest: longest) }

        // With no reading of the ending, fade over the whole allowance as a plain crossfade does
        let audibleEnd = min(songEnd, ending?.end ?? songEnd)
        let limits = OverlapLimits(
            declineStart: min(audibleEnd, ending?.declineStart ?? audibleEnd - longest),
            essentialEnd: min(audibleEnd, ending?.essentialEnd ?? audibleEnd),
            audibleEnd: audibleEnd,
            quietIntro: opening?.quietLength ?? 0,
            longest: longest
        )

        var beats = matchesBeats ? BeatPair(outgoing: outgoing?.beats, incoming: incoming?.beats) : nil
        let matched = beats.flatMap { limits.overlap(matching: $0, incomingStart: opening?.start ?? 0) }
        if matched == nil { beats = nil }
        let overlap = matched ?? limits.overlap
        guard overlap.lowerBound > 0 else { return nil }

        start = overlap.lowerBound
        end = overlap.upperBound
        let length = end - start
        incomingStart = opening?.start
        outgoingSpeed = beats?.speed ?? 1
        beatPeriod = beats?.outgoing.period
        beatCycle = beats?.cycle
        outgoingLevel = ending?.levels(from: start) ?? .full
        incomingLevel = opening?.levels(after: length / outgoingSpeed) ?? .full
    }

    // MARK: - Volume

    /// The two songs are unrelated sound, so their powers add: each gets the power the other leaves free, counting
    /// what it already lost or lacks by itself. With both at full level this is the equal-power cos/sin crossfade
    func outgoingGain(at time: TimeInterval) -> Double {
        let progress = progress(at: time)
        let incoming = min(pow(sin(progress * .pi / 2), 2), incomingLevel[incomingTime(at: time)])
        return Self.gain(reaching: 1 - incoming, from: outgoingLevel[time])
    }

    func incomingGain(at time: TimeInterval) -> Double {
        let outgoingTime = start + (time - (incomingStart ?? 0)) * outgoingSpeed
        let progress = progress(at: outgoingTime)
        let outgoing = min(pow(cos(progress * .pi / 2), 2), outgoingLevel[outgoingTime])
        return Self.gain(reaching: 1 - outgoing, from: incomingLevel[time])
    }

    private static func gain(reaching power: Double, from level: Double) -> Double {
        power >= level ? (power > 0 ? 1 : 0) : (max(0, power) / level).squareRoot()
    }

    private func progress(at time: TimeInterval) -> Double {
        min(1, max(0, (time - start) / (end - start)))
    }

    /// Where the incoming song is when the outgoing one is at `time`
    func incomingTime(at time: TimeInterval) -> TimeInterval {
        (incomingStart ?? 0) + (time - start) / outgoingSpeed
    }

    /// The same transition started late, where the beats meet in the same way when they are matched
    func delayed(to time: TimeInterval) -> SongTransition? {
        let delay = beatCycle.map { (max(0, time - start) / $0).rounded(.up) * $0 } ?? max(0, time - start)
        guard delay > 0 else { return self }
        guard start + delay < end else { return nil }
        return SongTransition(self, start: start + delay)
    }

    private init(_ other: SongTransition, start: TimeInterval) {
        self.start = start
        end = other.end
        incomingStart = other.incomingStart
        outgoingSpeed = other.outgoingSpeed
        beatPeriod = other.beatPeriod
        beatCycle = other.beatCycle
        outgoingLevel = other.outgoingLevel
        incomingLevel = other.incomingLevel
    }
}

// MARK: - Overlap

/// What the overlap has to respect, in the outgoing song's time
private struct OverlapLimits {
    private static let beatsPerBar = 4

    let declineStart: TimeInterval
    let essentialEnd: TimeInterval
    let audibleEnd: TimeInterval
    let quietIntro: TimeInterval
    /// In seconds of playback, unlike the rest
    let longest: TimeInterval

    var overlap: ClosedRange<TimeInterval> {
        let length = length(atMost: longest)
        let start = latestStart(length: length)
        return start...start + length
    }

    /// nil when no beat lets the ending play out within `longest`
    func overlap(matching beats: BeatPair, incomingStart: TimeInterval) -> ClosedRange<TimeInterval>? {
        // At another speed the outgoing song gets through more or less of itself in the same time
        let allowance = longest * beats.speed
        // Songs in time with each other can overlap longer: as many whole bars as fit
        let bar = beats.slowerPeriod * Double(Self.beatsPerBar)
        var length = max(length(atMost: allowance), (allowance / bar).rounded(.down) * bar)
        // Starting any earlier would cut the ending short, so leave room to move to a beat
        let earliest = essentialEnd - allowance
        if latestStart(length: length) - earliest < beats.cycle {
            length = max(SongTransition.shortestOverlap, min(length, allowance - beats.cycle))
        }
        let window = earliest...max(earliest, latestStart(length: length))
        guard let start = beats.alignedStart(in: window, incomingStart: incomingStart) else { return nil }
        return start...max(start + length, essentialEnd)
    }

    /// The incoming song's quiet intro ends as the outgoing one starts to drop, so one of them is always full
    private func length(atMost allowance: TimeInterval) -> TimeInterval {
        min(allowance, max(SongTransition.shortestOverlap, audibleEnd - declineStart + quietIntro))
    }

    /// A fade-out longer than the overlap is cut short, but only past its essential part
    private func latestStart(length: TimeInterval) -> TimeInterval {
        min(max(declineStart - quietIntro, essentialEnd - length), audibleEnd - length)
    }
}

// MARK: - Beats

/// Two songs with steady beats whose tempos can be matched, after Ishizaki, Hoashi and Takishima, "Full-Automatic DJ
/// Mixing System with Optimal Tempo Adjustment based on Measurement Function of User Discomfort" (ISMIR 2009)
private struct BeatPair {
    /// Speeds that bothered few of the paper's listeners
    private static let comfortableSpeeds = 0.9...1.1

    let outgoing: BeatGrid
    let incoming: BeatGrid
    /// Brings the outgoing song to the incoming one's tempo
    let speed: Double

    init?(outgoing: BeatGrid?, incoming: BeatGrid?) {
        guard let outgoing, let incoming, outgoing.isSteady, incoming.isSteady else { return nil }
        // 70 and 140 BPM share a beat, so compare tempos at the closest octave (eq. 2–3)
        let ratio = incoming.tempo / outgoing.tempo
        speed = ratio / exp2(log2(ratio).rounded())
        guard Self.comfortableSpeeds.contains(speed) else { return nil }
        self.outgoing = outgoing
        self.incoming = incoming
    }

    /// Beat of the song that counts slower, when one tempo is double the other; in the outgoing song's time
    var slowerPeriod: TimeInterval { max(outgoing.period, incoming.period * speed) }

    /// Strong and weak beats alternate, so the songs meet in the same way every two beats
    var cycle: TimeInterval { 2 * slowerPeriod }

    /// Latest start in `window` at which the beats coincide, moved up to a cycle earlier if that puts strong onsets
    /// on strong ones (after Ishizaki et al., eq. 6). Songs are often counted at double their tempo, so the beats of
    /// one can also meet the halfway points of the other
    func alignedStart(in window: ClosedRange<TimeInterval>, incomingStart: TimeInterval) -> TimeInterval? {
        let outgoingStep = Int((slowerPeriod / outgoing.period).rounded())
        let incomingStep = Int((slowerPeriod / (incoming.period * speed)).rounded())

        /// How well the onsets agree when two beats meet, over a pattern of `length` slower beats
        func agreement(_ outgoingBeat: Int, _ incomingBeat: Int, length: Int) -> Double {
            (0..<length).reduce(0 as Double) { sum, index in
                let first = outgoing.strength(ofBeat: outgoingBeat + index * outgoingStep, inCycleOf: length * outgoingStep)
                let second = incoming.strength(ofBeat: incomingBeat + index * incomingStep, inCycleOf: length * incomingStep)
                return sum + first * second
            }
        }
        let firstBeat = Int(((incomingStart - incoming.anchor) / incoming.period).rounded(.up))
        let candidates = (firstBeat..<(firstBeat + incomingStep)).flatMap { beat in
            let leadIn = (incoming.time(ofBeat: beat) - incomingStart) * speed
            let lastBeat = Int(((window.upperBound + leadIn - outgoing.anchor) / outgoing.period).rounded(.down))
            return (0..<(2 * outgoingStep)).map { offset in
                // Beats on beats matter more than which of every two is the strong one
                let scores = [1, 2].map { agreement(lastBeat - offset, beat, length: $0) }
                return (start: outgoing.time(ofBeat: lastBeat - offset) - leadIn, scores: scores)
            }
        }
        return candidates
            .filter { $0.start >= window.lowerBound }
            .max { $0.scores.lexicographicallyPrecedes($1.scores) }?
            .start
    }
}

// MARK: - Edges of a song

/// Power over time
private struct LevelCurve: Sendable {
    static let full = LevelCurve(startTime: 0, values: [1])
    let startTime: TimeInterval
    let values: [Double]

    /// The same curve as a share of `full`, 0…1
    func relative(to full: Double) -> LevelCurve {
        LevelCurve(startTime: startTime, values: values.map { min(1, $0 / full) })
    }

    subscript(time: TimeInterval) -> Double {
        let position = min(Double(values.count - 1), max(0, (time - startTime) / LoudnessCurve.hop))
        let index = Int(position)
        guard index + 1 < values.count else { return values[index] }
        return values[index] + (values[index + 1] - values[index]) * (position - Double(index))
    }
}

/// Level below which a block is only silence or a dying tail, 42 LU under the song as in Liquidsoap's autocue
private func audibleThreshold(average: Double) -> Double {
    max(LoudnessCurve.silencePower, average * LoudnessCurve.ratio(decibels: -42))
}

/// How a song ends, by its own average level
private struct Ending {
    /// Last audible moment
    let end: TimeInterval
    /// Last moment a transition may not cut: within 10 LU of the average, BS.1770's line between foreground and
    /// background
    let essentialEnd: TimeInterval
    /// Last moment at the average; from here on the song only gets quieter
    let declineStart: TimeInterval
    /// Loudest still to come, which turns the uneven curve into a steady decline
    private let loudestAhead: LevelCurve
    private let average: Double

    init?(_ loudness: LoudnessCurve, longest: TimeInterval) {
        let powers = loudness.powers
        let curveEnd = loudness.startTime + Double(powers.count - 1) * LoudnessCurve.hop + LoudnessCurve.blockLength
        guard let average = loudness.gatedPower(),
              let last = powers.lastIndex(where: { $0 >= audibleThreshold(average: average) }),
              let decline = powers.lastIndex(where: { $0 >= average })
        else { return nil }
        self.average = average
        // The last audible block holds the sound's end in its oldest hop, unless the song stops there
        end = last == powers.count - 1 ? curveEnd : loudness.startTime + Double(last + 1) * LoudnessCurve.hop
        func lastTime(above threshold: Double) -> TimeInterval {
            let block = powers.lastIndex { $0 >= threshold } ?? decline
            return block == powers.count - 1 ? curveEnd : loudness.centerTime(ofBlock: block)
        }
        declineStart = lastTime(above: average)
        let foregroundEnd = lastTime(above: average * LoudnessCurve.ratio(decibels: -10))
        // Losing more than the overlap would cut a quiet ending, not a tail, so go 12 LU lower as autocue does
        essentialEnd = end - foregroundEnd > longest
            ? lastTime(above: average * LoudnessCurve.ratio(decibels: -22)) : foregroundEnd

        var loudest = 0 as Double
        let values = powers.reversed().map { power -> Double in
            loudest = max(loudest, power)
            return loudest
        }
        loudestAhead = LevelCurve(startTime: loudness.centerTime(ofBlock: 0), values: values.reversed())
    }

    /// Level relative to the average, or to where the song already is at `start` if that is less
    func levels(from start: TimeInterval) -> LevelCurve {
        loudestAhead.relative(to: min(average, loudestAhead[start]))
    }
}

/// How a song starts
private struct Opening {
    /// First audible moment
    let start: TimeInterval
    /// Time from there until the song is in the foreground
    let quietLength: TimeInterval
    private let loudestSoFar: LevelCurve
    private let foreground: Double

    init?(_ loudness: LoudnessCurve, longest: TimeInterval) {
        let powers = loudness.powers
        guard let average = loudness.gatedPower(),
              let first = powers.firstIndex(where: { $0 >= audibleThreshold(average: average) })
        else { return nil }
        // Judged by the music right after it, so a long calm intro counts as the song itself
        let window = first..<min(powers.count, first + Int(2 * longest / LoudnessCurve.hop))
        guard let nearby = loudness.gatedPower(in: window) else { return nil }
        foreground = nearby * LoudnessCurve.ratio(decibels: -10)
        guard let entrance = powers[window].firstIndex(where: { [foreground] in $0 >= foreground }) else { return nil }
        // The first audible block holds the sound's start in its newest hop, unless the song starts with it
        start = first == 0
            ? loudness.startTime
            : loudness.startTime + Double(first - 1) * LoudnessCurve.hop + LoudnessCurve.blockLength
        quietLength = min(longest, max(0, loudness.centerTime(ofBlock: entrance) - LoudnessCurve.blockLength / 2 - start))

        var loudest = 0 as Double
        loudestSoFar = LevelCurve(startTime: loudness.centerTime(ofBlock: 0), values: powers.map { power in
            loudest = max(loudest, power)
            return loudest
        })
    }

    /// Level relative to the foreground, or to what the song reaches by the end of the overlap if that is less
    func levels(after length: TimeInterval) -> LevelCurve {
        loudestSoFar.relative(to: min(foreground, loudestSoFar[start + length]))
    }
}
