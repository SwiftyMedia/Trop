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
    private static let beatsPerBar = 4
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
        let essentialEnd = min(audibleEnd, ending?.essentialEnd ?? audibleEnd)
        let declineStart = min(audibleEnd, ending?.declineStart ?? audibleEnd - longest)
        let quietIntro = opening?.quietLength ?? 0

        let beats = matchesBeats ? BeatPair(outgoing: outgoing?.beats, incoming: incoming?.beats) : nil

        // The incoming song's quiet intro ends as the outgoing one starts to drop, so one of them is always full
        var length = min(longest, max(Self.shortestOverlap, audibleEnd - declineStart + quietIntro))
        if let beats {
            // Songs in time with each other can overlap longer: as many whole bars as fit
            let bar = beats.slowerPeriod * Double(Self.beatsPerBar)
            length = max(length, (longest * beats.speed / bar).rounded(.down) * bar)
        }
        // A fade-out longer than the overlap is cut short, but only past its essential part
        var start = min(max(declineStart - quietIntro, essentialEnd - length), audibleEnd - length)
        if let beats {
            start = beats.alignedStart(notAfter: start, length: length, incomingStart: opening?.start ?? 0)
        }
        guard start > 0 else { return nil }

        self.start = start
        end = start + length
        incomingStart = opening?.start
        outgoingSpeed = beats?.speed ?? 1
        beatPeriod = beats?.outgoing.period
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

    var summary: String {
        String(format: "%.1f–%.1fs, next song from %.1fs, ", start, end, incomingStart ?? 0)
            + (beatPeriod == nil ? "no beat match" : String(format: "beats matched at %.3f×", outgoingSpeed))
    }

    /// The same transition started late, on a later beat when beats are matched
    func delayed(to time: TimeInterval) -> SongTransition? {
        let delay = beatPeriod.map { (max(0, time - start) / $0).rounded(.up) * $0 } ?? max(0, time - start)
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
        outgoingLevel = other.outgoingLevel
        incomingLevel = other.incomingLevel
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

    /// Latest start at which the beats coincide, moved up to two beats earlier if that puts strong beats on strong
    /// ones: the highest mean product of beat powers (Ishizaki et al., eq. 6)
    func alignedStart(notAfter latest: TimeInterval, length: TimeInterval, incomingStart: TimeInterval) -> TimeInterval {
        let firstBeat = incoming.time(ofBeat: Int(((incomingStart - incoming.anchor) / incoming.period).rounded(.up)))
        let leadIn = (firstBeat - incomingStart) * speed
        let lastBeat = Int(((latest + leadIn - outgoing.anchor) / outgoing.period).rounded(.down))
        let beatCount = max(1, Int(length / slowerPeriod))

        func score(_ beat: Int) -> Double {
            (0..<beatCount).reduce(0 as Double) { sum, index in
                let offset = Double(index) * slowerPeriod
                let first = outgoing.power(near: outgoing.time(ofBeat: beat) + offset)
                return sum + first * incoming.power(near: firstBeat + offset / speed)
            }
        }
        let candidates = (0..<Int((2 * slowerPeriod / outgoing.period).rounded())).map { lastBeat - $0 }
        let best = candidates.max { score($0) < score($1) } ?? lastBeat
        return outgoing.time(ofBeat: best) - leadIn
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
